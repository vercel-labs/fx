"""A path that a PGSO command is given and cannot read is a PgsoError that
names it, not a traceback. Before Python 3.14, `Path.is_file()` itself
raises PermissionError for a file in a folder without search permission,
and the PGSO workflows run the runner's python3 (the #4791 gate). The tests
make the check fail the way that Python does, for the one path, because the
sandbox user can read every file."""

from __future__ import annotations

import contextlib
import pathlib
import tempfile
import unittest
from collections.abc import Iterator
from unittest import mock

from scripts.pgso import __main__ as pgso_main
from scripts.pgso import corpus, distributed, pipeline, repository_copy
from scripts.pgso.model import PgsoError
from scripts.zig_imports import display


@contextlib.contextmanager
def denied(method: str, target: pathlib.Path) -> Iterator[None]:
    """`pathlib.Path.<method>` raises PermissionError for `target` only."""
    real = getattr(pathlib.Path, method)

    def fake(path, *args, **kwargs):
        if path == target:
            raise PermissionError(13, "Permission denied", str(target))
        return real(path, *args, **kwargs)

    with mock.patch.object(pathlib.Path, method, fake):
        yield


class UnreadablePathTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary_directory = tempfile.TemporaryDirectory(prefix="fx-pgso-unreadable-")
        self.root = pathlib.Path(self.temporary_directory.name).resolve()

    def tearDown(self) -> None:
        self.temporary_directory.cleanup()

    def assert_named_error(self, raised: PgsoError, path: pathlib.Path) -> None:
        message = str(raised)
        self.assertIn(display(str(path)), message)
        self.assertIn("Permission denied", message)
        self.assertNotIn("\n", message)

    def test_a_required_file_that_cannot_be_checked(self) -> None:
        listed = self.root / "unsearchable\n[pgso] no-outline.txt"
        listed.write_text("main\n", encoding="utf-8")
        for method in ("is_file", "stat"):
            with self.subTest(method=method), denied(method, listed), self.assertRaises(PgsoError) as caught:
                pipeline._require_nonempty_file(listed, "no-outline function list")
            self.assertTrue(str(caught.exception).startswith("could not read no-outline function list: "))
            self.assert_named_error(caught.exception, listed)

    def test_an_output_directory_that_cannot_be_listed(self) -> None:
        output = self.root / "out"
        output.mkdir()
        for method in ("exists", "is_dir", "iterdir"):
            with self.subTest(method=method), denied(method, output), self.assertRaises(PgsoError) as caught:
                pgso_main.ensure_fresh_output(output)
            self.assertTrue(str(caught.exception).startswith("could not read PGSO output directory: "))
            self.assert_named_error(caught.exception, output)

    def test_a_report_manifest_that_cannot_be_checked(self) -> None:
        manifest = self.root / "manifest.json"
        manifest.write_text("{}", encoding="utf-8")
        with denied("is_file", manifest), self.assertRaises(PgsoError) as caught:
            pgso_main.load_read_only_manifest(self.root)
        self.assertTrue(str(caught.exception).startswith("could not read PGSO manifest: "))

    def test_a_corpus_manifest_that_cannot_be_checked(self) -> None:
        manifest = self.root / "corpus.json"
        manifest.write_text("{}", encoding="utf-8")
        with denied("is_file", manifest), self.assertRaises(PgsoError) as caught:
            corpus.load_corpus(manifest)
        self.assertTrue(str(caught.exception).startswith("could not read corpus manifest: "))

    def test_a_distributed_manifest_that_cannot_be_checked(self) -> None:
        manifest = self.root / "seed.json"
        manifest.write_text("{}", encoding="utf-8")
        with denied("is_file", manifest), self.assertRaises(PgsoError) as caught:
            distributed._read_json(manifest, "seed manifest")
        self.assertTrue(str(caught.exception).startswith("could not read seed manifest: "))

    def test_a_file_to_place_in_a_snapshot_that_cannot_be_checked(self) -> None:
        source = self.root / "unsearchable\n[pgso] control"
        source.write_bytes(b"binary")
        for method in ("is_file", "stat"):
            with self.subTest(method=method), denied(method, source), self.assertRaises(PgsoError) as caught:
                with repository_copy.repository_copy(self.root, "test", {"zig-out/bin/fx": source}):
                    self.fail("the snapshot must not be made")
            self.assertTrue(str(caught.exception).startswith("could not read the file to place at zig-out/bin/fx: "))
            self.assert_named_error(caught.exception, source)


    # The review of #4801: the helpers beside the ones above made the same
    # checks with no handler of their own, so only the command's net caught
    # the error, and it could not say which file or folder failed.

    def test_a_distributed_output_directory_that_cannot_be_listed_or_made(self) -> None:
        listed = self.root / "out"
        listed.mkdir()
        made = self.root / "new"
        for method, path in (("iterdir", listed), ("exists", listed), ("mkdir", made)):
            with self.subTest(method=method), denied(method, path), self.assertRaises(PgsoError) as raised:
                distributed._fresh_directory(path)
            self.assert_named_error(raised.exception, path)
        (listed / "x").write_text("x", encoding="utf-8")
        with self.assertRaises(PgsoError) as raised:
            distributed._fresh_directory(listed)
        self.assertEqual(f"output directory is not empty: {listed}", str(raised.exception))

    def test_an_addon_output_directory_that_cannot_be_listed_or_made(self) -> None:
        from scripts.pgso import addon

        listed = self.root / "out"
        listed.mkdir()
        made = self.root / "new"
        for method, path, target in (("iterdir", listed, listed), ("mkdir", made, made / "logs")):
            with self.subTest(method=method), denied(method, target), self.assertRaises(PgsoError) as raised:
                addon.fresh_output(path)
            self.assert_named_error(raised.exception, path)

    def test_a_hashed_artifact_that_cannot_be_checked_or_read(self) -> None:
        artifact = self.root / "seed.bc"
        artifact.write_bytes(b"bitcode")
        for method in ("is_file", "stat", "open"):
            with self.subTest(method=method), denied(method, artifact), self.assertRaises(PgsoError) as raised:
                distributed._require_hash(artifact, "0" * 64, "seed bitcode")
            self.assertIn("could not read seed bitcode: ", str(raised.exception))
            self.assert_named_error(raised.exception, artifact)
        with self.assertRaises(PgsoError) as raised:
            distributed._require_hash(self.root / "missing.bc", "0" * 64, "seed bitcode")
        self.assertEqual(f"seed bitcode is missing or empty: {self.root / 'missing.bc'}", str(raised.exception))

    def test_a_profile_that_cannot_be_checked_or_read(self) -> None:
        from scripts.pgso import model

        profile = self.root / "merged.profdata"
        profile.write_bytes(b"profile")
        for method in ("is_file", "stat", "open"):
            with self.subTest(method=method), denied(method, profile), self.assertRaises(PgsoError) as raised:
                model.profile_evidence(profile, merged_raw_profiles=1)
            self.assertIn("could not read profile: ", str(raised.exception))
            self.assert_named_error(raised.exception, profile)
        evidence = model.profile_evidence(profile, merged_raw_profiles=1)
        self.assertEqual(7, evidence["size_bytes"])

    def test_shard_artifacts_that_cannot_be_listed(self) -> None:
        shard = self.root / "shard-1"
        shard.mkdir()
        (shard / "manifest.json").write_text("{}", encoding="utf-8")
        for method, target in (("is_dir", self.root), ("iterdir", self.root)):
            with self.subTest(method=method), denied(method, target), self.assertRaises(PgsoError) as raised:
                distributed._artifact_document_paths(self.root)
            self.assertIn("could not read shard artifacts under ", str(raised.exception))
            self.assert_named_error(raised.exception, self.root)
        self.assertEqual((shard / "manifest.json",), distributed._artifact_document_paths(self.root))

    def test_a_shard_folder_that_cannot_be_listed_is_not_dropped(self) -> None:
        # The gate of #4820: Path.glob skips a folder it cannot list, so a
        # shard folder at mode 000 was dropped and the run failed later as a
        # missing scenario. The walk lists each folder with os.scandir, as
        # os.walk does, and a locked one is now an error that names the root.
        import os

        locked = self.root / "shard-2" / "nested"
        locked.mkdir(parents=True)
        (self.root / "shard-1").mkdir()
        (self.root / "shard-1" / "manifest.json").write_text("{}", encoding="utf-8")
        real = os.scandir

        def scandir(path=".", *args, **kwargs):
            if pathlib.Path(path) == locked:
                raise PermissionError(13, "Permission denied", str(locked))
            return real(path, *args, **kwargs)

        with mock.patch.object(os, "scandir", scandir), self.assertRaises(PgsoError) as raised:
            distributed._artifact_document_paths(self.root)
        self.assertIn("could not read shard artifacts under ", str(raised.exception))
        self.assert_named_error(raised.exception, self.root)

    def test_the_shard_walk_finds_what_glob_found(self) -> None:
        shard = self.root / "shard-1"
        for relative in ("manifest.json", "a/b/manifest.json", ".hidden/manifest.json"):
            (shard / relative).parent.mkdir(parents=True, exist_ok=True)
            (shard / relative).write_text("{}", encoding="utf-8")
        (shard / "d" / "manifest.json").mkdir(parents=True)
        other = self.root.parent / f"{self.root.name}-other"
        other.mkdir()
        self.addCleanup(lambda: (other / "manifest.json").unlink(missing_ok=True) or other.rmdir())
        (other / "manifest.json").write_text("{}", encoding="utf-8")
        (shard / "linked").symlink_to(other, target_is_directory=True)
        self.assertEqual(
            sorted(shard.glob("**/manifest.json")),
            sorted(distributed._artifact_document_paths(self.root)),
        )


class CommandSafetyNetTests(unittest.TestCase):
    """An OSError that no step turned into a PgsoError ends each PGSO command
    with one escaped error line, not a traceback (the #4801 gate: a seed
    folder that cannot be searched failed in PipelinePaths.open, before any
    step's own handler)."""

    def run_command(self, label: str, patch: contextlib.AbstractContextManager, run) -> str:
        import io

        stderr = io.StringIO()
        stdout = io.StringIO()
        with patch, contextlib.redirect_stderr(stderr), contextlib.redirect_stdout(stdout):
            self.assertEqual(1, run())
        return stderr.getvalue() + stdout.getvalue()

    def assert_one_entry(self, label: str, shown: str) -> None:
        lines = shown.splitlines()
        self.assertTrue(lines[0].startswith(label), shown)
        self.assertIn("Permission denied", shown)
        self.assertNotIn("Traceback", shown)
        for line in lines[1:]:
            self.assertTrue(line.startswith(("     | ", label)), shown)

    def test_every_command_ends_an_os_error_with_one_entry(self) -> None:
        from scripts.pgso import addon

        error = PermissionError(13, "Permission denied", "/runner/temp/seed\n[pgso] fake")
        cases = (
            ("PGSO failed: ", mock.patch.object(pgso_main, "parse_args", side_effect=error), lambda: pgso_main.main([])),
            ("PGSO corpus failed: ", mock.patch.object(corpus, "load_corpus", side_effect=error), lambda: corpus.main(["--manifest", "corpus.json", "--list"])),
            ("Distributed PGSO failed: ", mock.patch.object(distributed, "run_plan", side_effect=error), lambda: distributed.main(["plan", "--phase", "training"])),
            ("[pgso] error: ", mock.patch.object(addon, "_run_command", side_effect=error), lambda: addon.main(["build", "--llvm-bin", "/x", "--output-dir", "/y"])),
        )
        for label, patch, run in cases:
            with self.subTest(label=label):
                self.assert_one_entry(label, self.run_command(label, patch, run))

    def test_a_distributed_failure_record_that_cannot_be_written_still_prints_the_error(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-unreadable-") as tmp:
            seed = pathlib.Path(tmp) / "seed"
            arguments = ["train-shard", "--seed-dir", str(seed), "--output-dir", str(pathlib.Path(tmp) / "out"), "--shard-id", "1", "--scenarios", "a", "--llvm-bin", "/x"]
            patches = contextlib.ExitStack()
            patches.enter_context(mock.patch.object(distributed, "run_training_shard", side_effect=PgsoError("seed manifest does not exist")))
            patches.enter_context(mock.patch.object(distributed, "_write_json", side_effect=PermissionError(13, "Permission denied", "failure.json")))
            shown = self.run_command("Distributed PGSO", patches, lambda: distributed.main(arguments))
        self.assertIn("Distributed PGSO could not write failure.json: ", shown)
        self.assertIn("Distributed PGSO failed: seed manifest does not exist", shown)
        self.assertNotIn("Traceback", shown)


if __name__ == "__main__":
    unittest.main()
