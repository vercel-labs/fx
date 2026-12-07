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


if __name__ == "__main__":
    unittest.main()
