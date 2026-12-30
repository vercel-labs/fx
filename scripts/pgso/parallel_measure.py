"""Import separate-host comparison groups for a diagnostic run, never a production build."""
from __future__ import annotations

import json
import pathlib
import re
import tempfile
from collections.abc import Mapping, Sequence

from scripts.pgso.model import (
    PgsoError,
    checked_is_file,
    make_folder,
    matching_names,
    move_file,
    present,
    read_size,
    resolved,
    write_text,
)
from scripts.pgso.parallel_native import read_json_mapping

MAX_PROOF_BYTES = 8 * 1024 * 1024


def _load(path: pathlib.Path) -> dict[str, object]:
    label = "measurement evidence"
    if resolved(path, label) != path or not checked_is_file(path) or read_size(path, label) > MAX_PROOF_BYTES:
        raise PgsoError(f"missing, redirected or oversized {label}: {path}")
    return read_json_mapping(path, label)


def import_groups(
    source: pathlib.Path,
    destination: pathlib.Path,
    plan: Sequence[Mapping[str, object]],
    *,
    source_sha: str,
    target: str,
    candidate_sha256: str,
    control_sha256: str,
    run_id: str,
) -> None:
    """Copy only the assigned proofs. The ordinary aggregate still checks samples and profile linkage."""
    source = source.absolute()
    groups = {str(row["id"]) for row in plan}
    if len(groups) != len(plan) or len(groups) < 2 or matching_names(source, "*") != groups:
        raise PgsoError("measurement groups do not match the plan")
    if present(destination) or resolved(source, "measurement directory") != source:
        raise PgsoError("measurement import requires a new destination and a canonical source")
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,127}", run_id):
        raise PgsoError("invalid measurement run ID")
    expected = {
        "source_sha": source_sha, "target": target, "candidate_sha256": candidate_sha256,
        "control_sha256": control_sha256, "run_id": run_id,
    }
    hosts: set[str] = set()
    with tempfile.TemporaryDirectory(dir=destination.parent, prefix="measure-incoming-") as tmp:
        stage = pathlib.Path(tmp) / "groups"
        for row in plan:
            group = str(row["id"])
            root = source / group
            receipt = _load(root / "host.json")
            if receipt.get("shard_id") != group or any(receipt.get(k) != v for k, v in expected.items()):
                raise PgsoError(f"measurement run or artifacts do not match: {group}")
            host = receipt.get("host_id")
            if not isinstance(host, str) or not re.fullmatch(r"[a-zA-Z0-9_-]{1,128}", host) or host in hosts:
                raise PgsoError(f"expected a distinct host for each measurement group: {group}")
            hosts.add(host)
            make_folder(stage / group, "measurement group")
            write_text(stage / group / "host.json", json.dumps(receipt), "host receipt")
            for kind in ("startup", "heavy", "interactive"):
                raw_names = row.get(kind, "")
                names = str(raw_names).split(",") if raw_names else []
                if matching_names(root / kind, "*") != set(names):
                    raise PgsoError(f"{group}: wrong {kind} measurements")
                for item in names:
                    relative = pathlib.Path(group, kind, item, "manifest.json")
                    proof = _load(source / relative)
                    name = f"startup-{item}" if kind == "startup" else item
                    result = proof.get("measurement")
                    identity = proof.get("identity")
                    if (
                        proof.get("schema_version") != 1 or proof.get("status") != "passed"
                        or proof.get("phase") != kind or proof.get("shard_id") != name
                        or proof.get("artifact_sha256") != candidate_sha256
                        or not isinstance(result, dict) or result.get("name") != name
                        or not isinstance(identity, dict) or identity.get("source_sha") != source_sha
                        or identity.get("target") != target or identity.get("update_channel") != "stable"
                    ):
                        raise PgsoError(f"invalid measurement proof for {group}: {name}")
                    make_folder((stage / relative).parent, "measurement proof folder")
                    proof["diagnostic_run_id"] = run_id
                    write_text(stage / relative, json.dumps(proof), "measurement proof")
        move_file(stage, destination, "verified measurement groups")
