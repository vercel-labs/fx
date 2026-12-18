"""Exercise the production coordinator with two worker proofs in both completion orders."""
import itertools
import json
import pathlib
import tempfile

from scripts.pgso import distributed, parallel_measure
from scripts.pgso.model import PgsoError
from scripts.pgso.tests.test_behavior_parts import (
    combine_arguments,
    part_document,
    write_parts,
)
from scripts.pgso.tests.test_parallel_measure import (
    BINDING,
    PLAN,
    MeasurementImportTests,
)


def parts(left: str, right: str, reverse: bool) -> bool:
    with tempfile.TemporaryDirectory() as tmp:
        root = pathlib.Path(tmp)
        proofs = []
        for index, state in enumerate((left, right), 1):
            if state == "missing":
                continue
            document = part_document(index)
            if state == "failed":
                document["status"] = "failed"
            if state == "stale":
                document["artifact_sha256"] = "f" * 64
            proofs.append(document)
            if state == "duplicate":
                proofs.append(document)
        if reverse:
            proofs.reverse()
        paths = write_parts(root, proofs)
        destination = root / "result"
        try:
            distributed.combine_behavior_parts(paths, destination, **combine_arguments())
        except PgsoError:
            if (destination / "manifest.json").exists():
                raise RuntimeError("a refused combine left a manifest behind")
            return False
        merged = json.loads((destination / "manifest.json").read_bytes())
        return [item["index"] for item in merged["combined_parts"]["evidence"]] == [1, 2]


def groups(same_host: bool, stale: bool) -> bool:
    case = MeasurementImportTests()
    case.setUp()
    try:
        path = case.source / "measure-02/host.json"
        receipt = json.loads(path.read_text())
        if same_host:
            receipt["host_id"] = "sandbox-0"
        if stale:
            receipt["candidate_sha256"] = "e" * 64
        path.write_text(json.dumps(receipt))
        try:
            parallel_measure.import_groups(case.source, case.dest, PLAN, **BINDING)
        except PgsoError:
            if case.dest.exists():
                raise RuntimeError("a refused import left a destination behind")
            return False
        return case.dest.is_dir()
    finally:
        case.doCleanups()


states = ("valid", "missing", "failed", "stale", "duplicate")
print(json.dumps({
    "parts": [[a, b, reverse, parts(a, b, reverse)] for a, b, reverse in itertools.product(states, states, (True, False))],
    "groups": [[a, b, groups(a, b)] for a, b in itertools.product((True, False), repeat=2)],
}))
