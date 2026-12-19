"""Only a complete set of independent diagnostic measurements can reach aggregation."""
from __future__ import annotations

import json
import pathlib
import tempfile
import unittest

from scripts.pgso import parallel_measure
from scripts.pgso.model import PgsoError

PLAN = (
    {"id": "measure-01", "startup": "help", "heavy": ""},
    {"id": "measure-02", "startup": "", "heavy": "file-index-100k"},
)
BINDING = {
    "source_sha": "a" * 40, "target": "x86_64-linux", "candidate_sha256": "b" * 64,
    "control_sha256": "c" * 64, "run_id": "diagnostic-123",
}


class MeasurementImportTests(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = pathlib.Path(tmp.name).resolve()
        self.source = self.root / "incoming"
        self.dest = self.root / "saved"
        for index, row in enumerate(PLAN):
            shard = self.source / row["id"]
            shard.mkdir(parents=True)
            host = {**BINDING, "host_id": f"sandbox-{index}", "shard_id": row["id"]}
            (shard / "host.json").write_text(json.dumps(host))
            for kind in ("startup", "heavy"):
                if row[kind]:
                    folder = shard / kind / row[kind]
                    folder.mkdir(parents=True)
                    name = "startup-help" if kind == "startup" else row[kind]
                    (folder / "manifest.json").write_text(json.dumps({
                        "phase": kind, "shard_id": name, "status": "passed", "schema_version": 1,
                        "artifact_sha256": BINDING["candidate_sha256"], "measurement": {"name": name},
                        "identity": {"target": BINDING["target"], "source_sha": BINDING["source_sha"], "update_channel": "stable"},
                    }))

    def transfer(self) -> None:
        parallel_measure.import_groups(self.source, self.dest, PLAN, **BINDING)

    def test_copies_only_verified_groups_for_the_existing_aggregate_gate(self) -> None:
        self.transfer()
        self.assertEqual(2, len(list(self.dest.glob("*/*/*/manifest.json"))))
        self.assertEqual(2, len(list(self.dest.glob("*/host.json"))))
        for path in self.dest.glob("*/*/*/manifest.json"):
            self.assertEqual(BINDING["run_id"], json.loads(path.read_bytes())["diagnostic_run_id"])
            self.assertNotIn("diagnostic_run_id", json.loads((self.source / path.relative_to(self.dest)).read_bytes()))
        with self.assertRaises(PgsoError):
            self.transfer()

    def test_refuses_reused_host_and_mismatched_run_or_artifacts(self) -> None:
        path = self.source / "measure-02/host.json"
        original = json.loads(path.read_text())
        for field, value in (
            ("host_id", "sandbox-0"), ("host_id", ""), ("run_id", "older"), ("target", "aarch64-macos"),
            ("source_sha", "e" * 40), ("candidate_sha256", "e" * 64), ("control_sha256", "e" * 64),
            ("shard_id", "measure-01"),
        ):
            with self.subTest(field=field, value=value):
                path.write_text(json.dumps({**original, field: value}))
                with self.assertRaises(PgsoError):
                    self.transfer()
                self.assertFalse(self.dest.exists())

    def test_incomplete_extra_failed_or_redirected_results_are_not_imported(self) -> None:
        path = self.source / "measure-02/heavy/file-index-100k/manifest.json"
        original = json.loads(path.read_text())
        for field, value in (("status", "failed"), ("shard_id", "other"), ("artifact_sha256", "0" * 64)):
            path.write_text(json.dumps({**original, field: value}))
            with self.subTest(field=field), self.assertRaises(PgsoError):
                self.transfer()
        path.unlink()
        with self.assertRaises(PgsoError):
            self.transfer()
        outside = self.root / "outside"
        outside.write_text(json.dumps(original))
        path.symlink_to(outside)
        with self.assertRaises(PgsoError):
            self.transfer()
        path.unlink()
        path.write_text(json.dumps(original))
        (self.source / "measure-03").mkdir()
        with self.assertRaises(PgsoError):
            self.transfer()
        self.assertFalse(self.dest.exists())
