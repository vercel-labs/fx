"""A path that a PGSO command is given and cannot read is a PgsoError that
names it, not a traceback. Before Python 3.14, `Path.is_file()` itself
raises PermissionError for a file in a folder without search permission,
and the PGSO workflows run the runner's python3 (the #4791 gate). The tests
make the check fail the way that Python does, for the one path, because the
sandbox user can read every file."""

from __future__ import annotations

import contextlib
import json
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


def failing_io(target: pathlib.Path, method: str, number: int, reason: str) -> contextlib.AbstractContextManager:
    """The file that model.copy_file opens at `target` raises OSError(number)
    from its `method` (read, write or close), as a disk or a full disk does."""
    import builtins
    import os

    from scripts.pgso import model

    real_open = builtins.open

    class Failing:
        def __init__(self, file):
            self._file = file

        def __getattr__(self, name):
            if name == method:
                def fail(*args, **kwargs):
                    if method == "close":
                        self._file.close()
                    raise OSError(number, reason)

                return fail
            return getattr(self._file, name)

        def __enter__(self):
            return self

        def __exit__(self, *exc):
            self._file.close()
            return False

    def fake(path, *args, **kwargs):
        file = real_open(path, *args, **kwargs)
        if isinstance(path, (str, os.PathLike)) and pathlib.Path(path) == target:
            return Failing(file)
        return file

    return mock.patch.object(model, "open", fake, create=True)


def full_disk(target: pathlib.Path) -> contextlib.AbstractContextManager:
    """A write to the copy at `target` fails as on a full disk (ENOSPC)."""
    return failing_io(target, "write", 28, "No space left on device")


def refused_open(target: pathlib.Path) -> contextlib.AbstractContextManager:
    """model.copy_file cannot open `target`: PermissionError, as for mode 000."""
    import builtins
    import os

    from scripts.pgso import model

    real_open = builtins.open

    def fake(path, *args, **kwargs):
        if isinstance(path, (str, os.PathLike)) and pathlib.Path(path) == target:
            raise PermissionError(13, "Permission denied", str(target))
        return real_open(path, *args, **kwargs)

    return mock.patch.object(model, "open", fake, create=True)


def mode_holds(attempt) -> bool:
    """Whether a permission mode the test set refuses `attempt`. A user that
    reads any file, such as root or the Linux sandbox's user with its read
    capability, gets through, and os.access() does not tell (it checks the
    real user)."""
    try:
        attempt()
    except PermissionError:
        return True
    return False


@contextlib.contextmanager
def unsearchable_on_3_14(target: pathlib.Path) -> Iterator[None]:
    """What Python 3.14 shows for `target` in a folder without search
    permission: is_file(), is_dir(), exists() and os.access() say False, as if
    nothing were there, while stat() and listing it raise PermissionError."""
    import os

    def raising(real):
        def fake(path, *args, **kwargs):
            if isinstance(path, (str, os.PathLike)) and pathlib.Path(path) == target:
                raise PermissionError(13, "Permission denied", str(target))
            return real(path, *args, **kwargs)

        return fake

    def false(real):
        def fake(path, *args, **kwargs):
            if isinstance(path, (str, os.PathLike)) and pathlib.Path(path) == target:
                return False
            return real(path, *args, **kwargs)

        return fake

    with contextlib.ExitStack() as patches:
        for method in ("stat", "iterdir"):
            patches.enter_context(mock.patch.object(pathlib.Path, method, raising(getattr(pathlib.Path, method))))
        for method in ("is_file", "is_dir", "exists"):
            patches.enter_context(mock.patch.object(pathlib.Path, method, false(getattr(pathlib.Path, method))))
        patches.enter_context(mock.patch.object(os, "scandir", raising(os.scandir)))
        patches.enter_context(mock.patch.object(os, "access", false(os.access)))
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
        for method in ("stat", "is_dir", "iterdir"):
            with self.subTest(method=method), denied(method, output), self.assertRaises(PgsoError) as caught:
                pgso_main.ensure_fresh_output(output)
            self.assertTrue(str(caught.exception).startswith("could not read PGSO output directory: "))
            self.assert_named_error(caught.exception, output)
        # The deep review of #4879: on Python 3.14 exists() is False for a new
        # output path in a folder without search permission, so it passed.
        fresh = self.root / "locked" / "out"
        with unsearchable_on_3_14(fresh), self.assertRaises(PgsoError) as caught:
            pgso_main.ensure_fresh_output(fresh)
        self.assertTrue(str(caught.exception).startswith("could not read PGSO output directory: "))
        self.assertEqual(self.root / "missing-out", pgso_main.ensure_fresh_output(self.root / "missing-out"))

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

    # The gates of #4820 and #4825: the checks before them still said a path
    # was missing when it was there but could not be read, named the wrong
    # reason, or skipped a folder without a word.

    def assert_could_not_read(self, raised: BaseException, prefix: str, path: pathlib.Path) -> None:
        self.assertTrue(str(raised).startswith(prefix), str(raised))
        self.assert_named_error(raised, path)

    def test_the_path_check_tells_a_missing_path_from_one_it_cannot_read(self) -> None:
        from scripts.pgso import model

        listed = self.root / "functions.txt"
        listed.write_text("main\n", encoding="utf-8")
        for path in (self.root / "missing", listed / "child", self.root / "a\0b"):
            with self.subTest(path=path):
                self.assertFalse(model.present(path))
                self.assertFalse(model.checked_is_file(path))
                self.assertFalse(model.checked_is_dir(path))
        self.assertTrue(model.checked_is_file(listed))
        self.assertFalse(model.checked_is_dir(listed))
        self.assertTrue(model.checked_is_dir(self.root))
        self.assertFalse(model.checked_is_file(self.root))
        for check in (model.present, model.checked_is_file, model.checked_is_dir):
            with self.subTest(check=check.__name__), unsearchable_on_3_14(listed), self.assertRaises(PermissionError):
                check(listed)

    def test_guarded_checks_on_python_3_14_say_they_could_not_read(self) -> None:
        from scripts.pgso import linux, model

        def write(name: str, data: bytes = b"data") -> pathlib.Path:
            path = self.root / name
            path.write_bytes(data)
            return path

        pipeline_paths = pipeline.PipelinePaths.create(self.root / "pipeline")
        pipeline_paths.bitcode.write_bytes(b"BC\xc0\xdebitcode")
        pipeline_paths.merged_profile.write_bytes(b"profile")
        pipeline_paths.profile_use_bitcode.write_bytes(b"BC\xc0\xde")
        libc = write("libc.a")
        (pipeline_paths.logs / "control-link.json").write_text(
            json.dumps({"argv": ["ld.lld"], "zig_object": "fx_zcu.o", "inputs": {str(libc): "0" * 64}}),
            encoding="utf-8",
        )

        def run_checked(argv, **_kwargs):
            for argument in argv:
                if argument.startswith(str(pipeline_paths.root)) and not pathlib.Path(argument).exists():
                    pathlib.Path(argument).write_bytes(b"BC\xc0\xde")
            return mock.Mock(stdout='{"pass": "ok"}', stderr="")

        toolchain = mock.Mock(ir_size="ir_size.py", libllvm="libLLVM")
        cases = (
            (write("manifest.json"), "could not read PGSO manifest: ", lambda path: pgso_main.load_read_only_manifest(path.parent)),
            (write("corpus.json"), "could not read corpus manifest: ", lambda path: corpus.load_corpus(path)),
            (write("seed.json"), "could not read seed manifest: ", lambda path: distributed._read_json(path, "seed manifest")),
            (write("merged.profdata"), "could not read merged profile: ", lambda path: pipeline._require_nonempty_file(path, "merged profile")),
            (write("seed.bc"), "could not read seed bitcode: ", lambda path: distributed._require_hash(path, "0" * 64, "seed bitcode")),
            (write("profile.profdata"), "could not read profile: ", lambda path: model.profile_evidence(path, merged_raw_profiles=1)),
            (write("control"), "could not read the file to place at zig-out/bin/fx: ", lambda path: repository_copy.repository_copy(self.root, "test", {"zig-out/bin/fx": path}).__enter__()),
            (write("opt-size.txt"), "could not read opt-size function list: ", lambda path: pipeline.apply_profile(None, pipeline_paths, model.sha256_file(pipeline_paths.bitcode), opt_size_functions=path)),
            (write("no-merge.txt"), "could not read no-merge function list: ", lambda path: pipeline.rewrite_sparse_constants(toolchain, pipeline_paths, no_merge_functions=path)),
            (libc, "could not read control link input: ", lambda path: linux._control_link(pipeline_paths)),
        )
        for path, prefix, check in cases:
            with self.subTest(prefix=prefix):
                with (
                    mock.patch.object(pipeline, "run_checked", side_effect=run_checked),
                    unsearchable_on_3_14(path),
                    self.assertRaises(PgsoError) as raised,
                ):
                    check(path)
                self.assert_could_not_read(raised.exception, prefix, path)

    def test_a_pipeline_folder_that_cannot_be_read_or_made(self) -> None:
        root = self.root / "unsearchable\n[pgso] seed"
        root.mkdir()
        for name, patch in (("is_dir", denied("is_dir", root)), ("3.14", unsearchable_on_3_14(root))):
            with self.subTest(case=name):
                with patch, self.assertRaises(PgsoError) as raised:
                    pipeline.PipelinePaths.open(root)
                self.assert_could_not_read(raised.exception, "could not read pipeline output directory: ", root)
        probe = root / "candidate" / "profile-probe"
        for name, opened in (("create", pipeline.PipelinePaths.create), ("open", pipeline.PipelinePaths.open)):
            with self.subTest(case=name):
                with denied("mkdir", probe), self.assertRaises(PgsoError) as raised:
                    opened(root)
                self.assertEqual(
                    f"could not prepare pipeline output directory: {display(str(root))}: {display(str(probe))}: Permission denied",
                    str(raised.exception),
                )
        (root / "kept").write_text("x", encoding="utf-8")
        with denied("iterdir", root), self.assertRaises(PgsoError) as raised:
            pipeline.PipelinePaths.create(root)
        self.assertEqual(f"could not prepare pipeline output directory: {display(str(root))}: Permission denied", str(raised.exception))
        with self.assertRaises(PgsoError) as raised:
            pipeline.PipelinePaths.create(root)
        self.assertEqual(f"pipeline output directory is not empty: {root}", str(raised.exception))
        with self.assertRaises(PgsoError) as raised:
            pipeline.PipelinePaths.open(self.root / "missing")
        self.assertEqual(f"pipeline output directory does not exist: {self.root / 'missing'}", str(raised.exception))

    def llvm_tree(self) -> pathlib.Path:
        llvm_bin = self.root / "llvm" / "bin"
        llvm_bin.mkdir(parents=True)
        for name in ("opt", "llc", "llvm-profdata", "llvm-ar", "llvm-nm", "llvm-link", "llvm-split", "llvm-dis", "llvm-objdump", "clang"):
            (llvm_bin / name).write_text("#!/bin/sh\n", encoding="utf-8")
            (llvm_bin / name).chmod(0o755)
        (self.root / "llvm" / "lib").mkdir()
        for name in ("libLLVM.dylib", "libLLVM.so"):
            (self.root / "llvm" / "lib" / name).write_bytes(b"library")
        return llvm_bin

    def test_an_llvm_folder_tool_or_library_that_cannot_be_read(self) -> None:
        from scripts.pgso import platforms, toolchain

        llvm_bin = self.llvm_tree()
        libllvm = self.root / "llvm" / "lib" / "libLLVM.dylib"
        host = mock.Mock(LIBLLVM_NAME="libLLVM.dylib")
        host.check_host.return_value = "arm64"
        patches = contextlib.ExitStack()
        patches.enter_context(mock.patch.object(platforms, "for_target", return_value=host))
        patches.enter_context(mock.patch.object(toolchain, "_resolve_executable", return_value=pathlib.Path("/zig")))
        patches.enter_context(mock.patch.object(toolchain, "_capture", return_value=toolchain.REQUIRED_ZIG_VERSION))
        patches.enter_context(mock.patch.object(toolchain, "require_llvm_version", return_value=toolchain.REQUIRED_LLVM_VERSION))
        cases = (
            ("could not read LLVM bin root: ", llvm_bin, ("is_dir",)),
            ("could not read LLVM tool: ", llvm_bin / "llc", ("is_file",)),
            ("could not read LLVM C library: ", libllvm, ("is_file", "stat")),
        )
        with patches:
            for prefix, path, methods in cases:
                for method in (*methods, "3.14"):
                    patch = unsearchable_on_3_14(path) if method == "3.14" else denied(method, path)
                    with self.subTest(prefix=prefix, method=method):
                        with patch, self.assertRaises(PgsoError) as raised:
                            toolchain.Toolchain.discover("zig", str(llvm_bin), "aarch64-macos")
                        self.assert_could_not_read(raised.exception, prefix, path)
            (llvm_bin / "llc").unlink()
            with self.assertRaises(PgsoError) as raised:
                toolchain.Toolchain.discover("zig", str(llvm_bin), "aarch64-macos")
            self.assertEqual("missing executable: llc", str(raised.exception))

    # The gate of #4879: two checks of the same kind still called a path they
    # could not read missing on Python 3.14.

    def test_an_llvm_profile_runtime_that_cannot_be_read(self) -> None:
        from scripts.pgso import toolchain

        resource = self.root / "resource"
        relative = "triple/libclang_rt.profile.a"
        runtime = resource / "lib" / relative
        runtime.parent.mkdir(parents=True)
        runtime.write_bytes(b"archive")
        clang = self.root / "clang"
        with mock.patch.object(toolchain, "_capture", return_value=str(resource)):
            for name, patch in (("is_file", denied("is_file", runtime)), ("stat", denied("stat", runtime)), ("3.14", unsearchable_on_3_14(runtime))):
                with self.subTest(case=name):
                    with patch, self.assertRaises(PgsoError) as raised:
                        toolchain.llvm_profile_runtime(clang, relative)
                    self.assert_could_not_read(raised.exception, "could not read LLVM profile runtime: ", runtime)
            self.assertEqual(runtime, toolchain.llvm_profile_runtime(clang, relative))
            runtime.unlink()
            with self.assertRaises(PgsoError) as raised:
                toolchain.llvm_profile_runtime(clang, relative)
            self.assertEqual(f"missing LLVM profile runtime: {runtime}", str(raised.exception))

    def test_a_linux_llvm_tool_that_cannot_be_read_is_not_called_missing(self) -> None:
        from scripts.pgso import linux

        llvm_bin = self.root / "llvm" / "bin"
        llvm_bin.mkdir(parents=True)
        for name in ("clang", "ld.lld", "llvm-readelf"):
            (llvm_bin / name).write_text("#!/bin/sh\n", encoding="utf-8")
            (llvm_bin / name).chmod(0o755)
        tool = llvm_bin / "ld.lld"

        def discover() -> object:
            return linux.discover_tools(self.root / "zig", llvm_bin / "clang", "triple")

        for name, patch in (("is_file", denied("is_file", tool)), ("3.14", unsearchable_on_3_14(tool))):
            with self.subTest(case=name):
                with patch, self.assertRaises(PgsoError) as raised:
                    discover()
                self.assert_could_not_read(raised.exception, "could not read LLVM tool: ", tool)
        tool.chmod(0o644)
        with self.assertRaises(PgsoError) as raised:
            discover()
        self.assertEqual("missing executable: ld.lld", str(raised.exception))
        tool.unlink()
        with self.assertRaises(PgsoError) as raised:
            discover()
        self.assertEqual("missing executable: ld.lld", str(raised.exception))

    def test_a_control_link_input_that_cannot_be_hashed_when_recorded(self) -> None:
        # The deep review of #4825: record_control_build hashed each input
        # outside any OSError handler, so only the command's net caught it.
        import shlex

        from scripts.pgso import linux
        from scripts.pgso.runner import CommandResult

        paths = pipeline.PipelinePaths.create(self.root / "run")
        crt1 = self.root / "crt1.o"
        crt1.write_bytes(b"crt1")
        libc = self.root / "libc\x1b[2J\u202e.a"
        libc.write_bytes(b"libc")
        link = shlex.join(["ld.lld", str(crt1), "/cache/fx_zcu.o", str(libc), "-o", "/cache/fx"])
        result = CommandResult(argv=("zig", "build"), returncode=0, stdout="", stderr=link + "\n", elapsed_seconds=1.0)
        with denied("open", libc), self.assertRaises(PgsoError) as raised:
            linux.record_control_build(None, result, paths)
        self.assertEqual(f"could not read control link input: {display(str(libc))}: Permission denied", str(raised.exception))
        self.assertFalse((paths.logs / "control-link.json").exists())
        linux.record_control_build(None, result, paths)
        recorded = json.loads((paths.logs / "control-link.json").read_text(encoding="utf-8"))
        self.assertEqual({str(crt1), str(libc)}, set(recorded["inputs"]))

    def test_an_addon_llvm_tool_must_be_a_file(self) -> None:
        # The deep review of #4879: the tool check took any path that was
        # there, so a folder named `llc` passed as the tool.
        import shutil

        from scripts.pgso import addon

        llvm_bin = self.llvm_tree()
        (llvm_bin / "llc").unlink()
        (llvm_bin / "llc").mkdir()
        self.addCleanup(shutil.rmtree, llvm_bin / "llc", ignore_errors=True)
        with self.assertRaises(PgsoError) as raised:
            addon.Tools.discover("zig", str(llvm_bin))
        self.assertEqual(f"missing LLVM tool: {llvm_bin / 'llc'}", str(raised.exception))

    def test_an_addon_llvm_tool_that_cannot_be_read_is_not_called_missing(self) -> None:
        import sys

        from scripts.pgso import addon

        llvm_bin = self.llvm_tree()
        libllvm = self.root / "llvm" / "lib" / ("libLLVM.dylib" if sys.platform == "darwin" else "libLLVM.so")
        for prefix, path, patch in (
            ("could not read LLVM tool: ", llvm_bin / "llc", unsearchable_on_3_14(llvm_bin / "llc")),
            ("could not read LLVM C library: ", libllvm, denied("is_file", libllvm)),
            ("could not read LLVM C library: ", libllvm, unsearchable_on_3_14(libllvm)),
        ):
            with self.subTest(prefix=prefix):
                with patch, self.assertRaises(PgsoError) as raised:
                    addon.Tools.discover("zig", str(llvm_bin))
                self.assert_could_not_read(raised.exception, prefix, path)
        self.assertEqual(libllvm, addon.Tools.discover("zig", str(llvm_bin)).libllvm)
        (llvm_bin / "llc").unlink()
        with self.assertRaises(PgsoError) as raised:
            addon.Tools.discover("zig", str(llvm_bin))
        self.assertEqual(f"missing LLVM tool: {llvm_bin / 'llc'}", str(raised.exception))

    def test_a_function_list_the_standalone_passes_cannot_read(self) -> None:
        import io

        from scripts.pgso import ir_merge_similar, ir_size

        listed = self.root / "unreadable\n[pgso] functions.txt"
        listed.write_text("main\n", encoding="utf-8")
        with denied("read_text", listed), self.assertRaises(ir_size.PassError) as raised:
            ir_size._function_names(listed)
        self.assertEqual(f"could not read --functions list: {listed}: Permission denied", str(raised.exception))
        with denied("read_text", listed), self.assertRaises(RuntimeError) as raised:
            ir_merge_similar._read_exclude_functions(listed)
        self.assertEqual(f"could not read --exclude-functions list: {listed}: Permission denied", str(raised.exception))
        source, output = str(self.root / "in.bc"), str(self.root / "out.bc")
        for label, run, flag in (
            ("ir_size", lambda: ir_size.main(["--libllvm", "/x", "no-outline", source, output, "--functions", str(listed)]), "--functions"),
            ("ir_merge_similar", lambda: ir_merge_similar.main(["--libllvm", "/x", "--exclude-functions", str(listed), source, output]), "--exclude-functions"),
        ):
            stderr = io.StringIO()
            with self.subTest(label=label):
                with denied("read_text", listed), mock.patch.object(ir_size, "Llvm"), contextlib.redirect_stderr(stderr):
                    self.assertEqual(1, run())
                self.assertEqual(f"{label}: could not read {flag} list: {display(str(listed))}: Permission denied\n", stderr.getvalue())

    def test_a_seed_control_link_record_that_cannot_be_checked(self) -> None:
        seed_logs = self.root / "seed-logs"
        logs = self.root / "logs"
        seed_logs.mkdir()
        logs.mkdir()
        record = seed_logs / "control-link.json"
        distributed._copy_seed_control_link(seed_logs, logs)
        self.assertFalse((logs / "control-link.json").exists())
        record.write_text("{}", encoding="utf-8")
        for name, patch in (("is_file", denied("is_file", record)), ("3.14", unsearchable_on_3_14(record))):
            with self.subTest(case=name):
                with patch, self.assertRaises(PgsoError) as raised:
                    distributed._copy_seed_control_link(seed_logs, logs)
                self.assert_could_not_read(raised.exception, "could not read seed control link record: ", record)
        distributed._copy_seed_control_link(seed_logs, logs)
        self.assertEqual("{}", (logs / "control-link.json").read_text(encoding="utf-8"))

    def test_a_seed_control_link_record_that_cannot_be_copied(self) -> None:
        # The deep review of #4879: the copy ran outside the handler, so a
        # record that can be checked but not read (mode 000) raised a raw
        # PermissionError from shutil.copy2.
        seed_logs = self.root / "seed-logs"
        logs = self.root / "logs"
        seed_logs.mkdir()
        logs.mkdir()
        record = seed_logs / "control-link.json"
        record.write_text("{}", encoding="utf-8")
        copy = logs / "control-link.json"
        with refused_open(record), self.assertRaises(PgsoError) as raised:
            distributed._copy_seed_control_link(seed_logs, logs)
        self.assert_could_not_read(raised.exception, "could not read seed control link record: ", record)
        self.assertFalse(copy.exists())
        # The #4919 gate: a copy that logs/ refuses is a write, not a read.
        with refused_open(copy), self.assertRaises(PgsoError) as raised:
            distributed._copy_seed_control_link(seed_logs, logs)
        self.assertEqual(f"could not write seed control link copy: {copy}: Permission denied", str(raised.exception))
        # The deep review of #4919: a full disk during the copy was called a
        # read of the record, since shutil's fast copy names both files.
        with full_disk(copy), self.assertRaises(PgsoError) as raised:
            distributed._copy_seed_control_link(seed_logs, logs)
        self.assertEqual(f"could not write seed control link copy: {copy}: No space left on device", str(raised.exception))
        self.assertFalse(copy.exists())
        distributed._copy_seed_control_link(seed_logs, logs)
        self.assertEqual("{}", copy.read_text(encoding="utf-8"))

    def test_a_file_to_place_that_cannot_be_read_or_written(self) -> None:
        # The deep review of #4919: the file to place passed its stat check,
        # and then shutil.copyfile raised a raw PermissionError (mode 000).
        source = self.root / "addon\x1b[2J.node"
        source.write_bytes(b"addon")
        snapshot = self.root / "snapshot"
        snapshot.mkdir()
        destination = snapshot / "zig-out" / "lib" / "fx.node"
        parts = ("zig-out", "lib", "fx.node")
        with refused_open(source), self.assertRaises(PgsoError) as raised:
            repository_copy._place(snapshot, parts, source)
        self.assert_could_not_read(raised.exception, "could not read the file to place at zig-out/lib/fx.node: ", source)
        self.assertFalse(destination.exists())
        with full_disk(destination), self.assertRaises(PgsoError) as raised:
            repository_copy._place(snapshot, parts, source)
        self.assertEqual(
            f"could not write the snapshot's zig-out/lib/fx.node: {destination}: No space left on device", str(raised.exception)
        )
        self.assertFalse(destination.exists())
        source.chmod(0)
        try:
            if mode_holds(lambda: source.open("rb").close()):
                with self.assertRaises(PgsoError) as raised:
                    repository_copy._place(snapshot, parts, source)
                self.assert_could_not_read(raised.exception, "could not read the file to place at zig-out/lib/fx.node: ", source)
        finally:
            source.chmod(0o644)
        repository_copy._place(snapshot, parts, source)
        self.assertEqual(b"addon", destination.read_bytes())

    def test_copy_file_names_the_side_that_failed(self) -> None:
        from scripts.pgso import model

        source = self.root / "source"
        source.write_bytes(b"x" * (model.COPY_CHUNK_BYTES + 3))
        destination = self.root / "destination"
        cases = (
            ("open source", refused_open(source), f"could not read the source: {source}: Permission denied"),
            ("open destination", refused_open(destination), f"could not write the copy: {destination}: Permission denied"),
            ("read", failing_io(source, "read", 5, "Input/output error"), f"could not read the source: {source}: Input/output error"),
            ("write", full_disk(destination), f"could not write the copy: {destination}: No space left on device"),
            ("close", failing_io(destination, "close", 28, "No space left on device"), f"could not write the copy: {destination}: No space left on device"),
        )
        for name, patch, message in cases:
            with self.subTest(case=name):
                with patch, self.assertRaises(PgsoError) as raised:
                    model.copy_file(source, destination, "the source", "the copy")
                self.assertEqual(message, str(raised.exception))
                self.assertFalse(destination.exists())
        model.copy_file(source, destination, "the source", "the copy")
        self.assertEqual(source.read_bytes(), destination.read_bytes())

    def test_a_stray_link_in_the_shard_root_is_skipped(self) -> None:
        # The deep review of #4879: the root walk checked an entry's target
        # before it skipped links, so a stray symlink loop in the shard root
        # stopped the walk with an error; main skipped it.
        import os

        shard = self.root / "shard-1"
        shard.mkdir()
        (shard / "manifest.json").write_text("{}", encoding="utf-8")
        os.symlink(self.root / "loop-b", self.root / "loop-a")
        os.symlink(self.root / "loop-a", self.root / "loop-b")
        os.symlink(self.root / "gone", self.root / "dangling")
        self.assertEqual((shard / "manifest.json",), distributed._artifact_document_paths(self.root))
        # The #4919 gate: a root manifest.json that is a loop was the same
        # kind of stray link, but its check raised before any skip.
        os.symlink(self.root / "manifest.json", self.root / "manifest.json")
        self.assertEqual((shard / "manifest.json",), distributed._artifact_document_paths(self.root))
        # A root manifest.json that links to a file still counts, as it did.
        linked = self.root / "linked-root"
        linked.mkdir()
        (linked / "real.json").write_text("{}", encoding="utf-8")
        os.symlink(linked / "real.json", linked / "manifest.json")
        self.assertEqual((linked / "manifest.json",), distributed._artifact_document_paths(linked))

    def test_a_locked_folder_in_the_shard_root_is_named(self) -> None:
        import os

        locked = self.root / "shard-2" / "nested\n[pgso] fake"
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
        self.assertEqual(
            f"could not read shard artifacts under {display(str(self.root))}: {display(str(locked))}: Permission denied",
            str(raised.exception),
        )

    def test_shard_artifacts_on_python_3_14_are_not_called_missing_or_dropped(self) -> None:
        (self.root / "shard-1").mkdir()
        (self.root / "shard-1" / "manifest.json").write_text("{}", encoding="utf-8")
        (self.root / "shard-2").mkdir()
        (self.root / "shard-2" / "manifest.json").write_text("{}", encoding="utf-8")
        shard = self.root / "shard-2"
        # A root in a folder without search permission, and a root that can
        # be listed but not searched (mode 444), whose shards cannot be
        # checked: one must not be dropped for it.
        for locked, failed in ((self.root, ""), (shard, f"{display(str(shard))}: ")):
            with self.subTest(locked=locked.name):
                with unsearchable_on_3_14(locked), self.assertRaises(PgsoError) as raised:
                    distributed._artifact_document_paths(self.root)
                self.assertEqual(
                    f"could not read shard artifacts under {display(str(self.root))}: {failed}Permission denied",
                    str(raised.exception),
                )
        with self.assertRaises(PgsoError) as raised:
            distributed._artifact_document_paths(self.root / "missing")
        self.assertEqual(f"no shard manifests found under {self.root / 'missing'}", str(raised.exception))

    def test_build_outputs_that_cannot_be_listed_are_not_left_out_of_a_snapshot(self) -> None:
        import os

        repo = self.root / "repo"
        snapshot = self.root / "snapshot"
        outputs = repo / "zig-out"
        locked = outputs / "lib" / "unsearchable\n[pgso] fake"
        locked.mkdir(parents=True)
        (outputs / "bin").mkdir()
        (outputs / "bin" / "fx-core.wasm").write_bytes(b"wasm")
        (snapshot / "zig-out" / "lib").mkdir(parents=True)
        real = os.scandir

        def scandir(path=".", *args, **kwargs):
            if pathlib.Path(path) == locked:
                raise PermissionError(13, "Permission denied", str(locked))
            return real(path, *args, **kwargs)

        with self.subTest(case="a folder inside"):
            with mock.patch.object(os, "scandir", scandir), self.assertRaises(PgsoError) as raised:
                repository_copy._link_outputs(repo, snapshot, "zig-out", {("zig-out", "lib", locked.name, "libfx.node")})
            self.assertEqual(
                f"could not read build outputs under {display(str(outputs))}: {display(str(locked))}: Permission denied",
                str(raised.exception),
            )
        with self.subTest(case="the outputs folder on 3.14"):
            with unsearchable_on_3_14(outputs), self.assertRaises(PgsoError) as raised:
                repository_copy._link_outputs(repo, snapshot, "zig-out", set())
            self.assertEqual(f"could not read build outputs under {display(str(outputs))}: Permission denied", str(raised.exception))
        repository_copy._link_outputs(repo, snapshot, "missing", set())
        self.assertFalse((snapshot / "missing").exists())

    # The deep review of #4820: corpus.load_corpus listed tests/e2e with
    # Path.glob, which gives no files for a folder it cannot list, and the
    # scenario and training binary checks called a path they could not read
    # missing on Python 3.14.

    def corpus_repo(self, *e2e_files: str) -> pathlib.Path:
        """A repository with tests/e2e and a corpus manifest of the required
        direct commands and exclusions, plus one scenario for each file in
        `e2e_files`. Returns the manifest."""
        e2e = self.root / "tests" / "e2e"
        e2e.mkdir(parents=True)
        exclusions = {name: "excluded" for name in corpus.REQUIRED_EXCLUSIONS}
        for name in (*exclusions, *e2e_files):
            (e2e / name).write_text("test", encoding="utf-8")
        direct = [
            {"name": f"direct-{index}", "argv": ["{binary}", *command], "cwd": ".", "timeout_seconds": 30, "requires_tmux": False}
            for index, command in enumerate(corpus.REQUIRED_DIRECT_COMMANDS)
        ]
        tests = [
            {"name": f"e2e-{index}", "argv": ["bun", "test", "--max-concurrency", "1", f"./{name}"], "cwd": "tests/e2e", "timeout_seconds": 30, "requires_tmux": False, "test_file": name}
            for index, name in enumerate(e2e_files)
        ]
        manifest = self.root / "corpus.json"
        manifest.write_text(
            json.dumps({"version": 1, "intentional_exclusions": exclusions, "scenarios": direct + tests}),
            encoding="utf-8",
        )
        return manifest

    @contextlib.contextmanager
    def unlistable(self, folder: pathlib.Path) -> Iterator[None]:
        """`folder` has search but not read permission (mode 111), on every
        Python: os.scandir raises PermissionError, and Path.glob gives no
        entries, as it does for a folder it cannot list."""
        import os

        real_scandir, real_glob = os.scandir, pathlib.Path.glob

        def scandir(path=".", *args, **kwargs):
            if isinstance(path, (str, os.PathLike)) and pathlib.Path(path) == folder:
                raise PermissionError(13, "Permission denied", str(folder))
            return real_scandir(path, *args, **kwargs)

        def glob(path, *args, **kwargs):
            return iter(()) if path == folder else real_glob(path, *args, **kwargs)

        with mock.patch.object(os, "scandir", scandir), mock.patch.object(pathlib.Path, "glob", glob):
            yield

    def test_an_e2e_test_folder_that_cannot_be_listed(self) -> None:
        manifest = self.corpus_repo("a.test.ts")
        e2e = self.root / "tests" / "e2e"
        with self.unlistable(e2e), self.assertRaises(PgsoError) as raised:
            corpus.load_corpus(manifest, repo_root=self.root)
        self.assertEqual(f"could not read E2E test folder: {display(str(e2e))}: Permission denied", str(raised.exception))
        loaded = corpus.load_corpus(manifest, repo_root=self.root)
        self.assertEqual(["a.test.ts"], [scenario.test_file for scenario in loaded.scenarios if scenario.test_file])

    def test_a_missing_e2e_test_folder_still_has_no_test_files(self) -> None:
        import shutil

        manifest = self.corpus_repo()
        shutil.rmtree(self.root / "tests" / "e2e")
        with self.assertRaises(PgsoError) as raised:
            corpus.load_corpus(manifest, repo_root=self.root)
        self.assertEqual("excluded E2E test files do not exist: " + ", ".join(sorted(corpus.REQUIRED_EXCLUSIONS)), str(raised.exception))

    def test_the_e2e_listing_finds_what_glob_found(self) -> None:
        # Path.glob("*.test.ts") gives every entry directly in the folder
        # whose name matches, case and all: hidden names, folders, and links,
        # a broken one too, and nothing in a folder below.
        e2e = self.root / "e2e"
        (e2e / "sub").mkdir(parents=True)
        (e2e / "folder.test.ts").mkdir()
        other = self.root / "other"
        other.mkdir()
        (other / "real.ts").write_text("x", encoding="utf-8")
        for name in ("a.test.ts", ".hidden.test.ts", "B.TEST.TS", "c.test.tsx", "d.test.ts.bak", " space.test.ts", "line\nfeed.test.ts", "sub/nested.test.ts"):
            (e2e / name).write_text("x", encoding="utf-8")
        (e2e / "link.test.ts").symlink_to(other / "real.ts")
        (e2e / "broken.test.ts").symlink_to(other / "gone.ts")
        (e2e / "linked-folder.test.ts").symlink_to(other, target_is_directory=True)
        expected = {"a.test.ts", ".hidden.test.ts", " space.test.ts", "line\nfeed.test.ts", "folder.test.ts", "link.test.ts", "broken.test.ts", "linked-folder.test.ts"}
        self.assertEqual(expected, {path.name for path in e2e.glob("*.test.ts")})
        self.assertEqual(expected, corpus._e2e_test_files(e2e))
        self.assertEqual(set(), corpus._e2e_test_files(self.root / "missing"))

    def test_a_scenario_cwd_or_test_file_that_cannot_be_checked(self) -> None:
        manifest = self.corpus_repo("a.test.ts")
        e2e = self.root / "tests" / "e2e"
        test_file = e2e / "a.test.ts"
        for prefix, path, method in (
            ("could not read scenario cwd: ", e2e, "is_dir"),
            ("could not read E2E test file: ", test_file, "is_file"),
        ):
            for name, patch in ((method, denied(method, path)), ("3.14", unsearchable_on_3_14(path))):
                with self.subTest(prefix=prefix, case=name):
                    with patch, self.assertRaises(PgsoError) as raised:
                        corpus.load_corpus(manifest, repo_root=self.root)
                    self.assert_could_not_read(raised.exception, prefix, path)
        test_file.unlink()
        with self.assertRaises(PgsoError) as raised:
            corpus.load_corpus(manifest, repo_root=self.root)
        self.assertEqual("test file does not exist: a.test.ts", str(raised.exception))
        e2e.rename(self.root / "tests" / "moved")
        with self.assertRaises(PgsoError) as raised:
            corpus.load_corpus(manifest, repo_root=self.root)
        self.assertEqual("scenario cwd does not exist: tests/e2e", str(raised.exception))

    def test_a_training_binary_that_cannot_be_checked(self) -> None:
        loaded = corpus.load_corpus(self.corpus_repo(), repo_root=self.root)
        binary = self.root / "fx"
        binary.write_bytes(b"binary")
        for name, patch in (("is_file", denied("is_file", binary)), ("stat", denied("stat", binary)), ("3.14", unsearchable_on_3_14(binary))):
            with self.subTest(case=name):
                with patch, self.assertRaises(PgsoError) as raised:
                    with corpus._installed_training_binary(loaded, binary):
                        self.fail("the binary must not be installed")
                self.assert_could_not_read(raised.exception, "could not read training binary: ", binary)
        self.assertFalse((self.root / "zig-out").exists())
        binary.unlink()
        with self.assertRaises(PgsoError) as raised:
            with corpus._installed_training_binary(loaded, binary):
                self.fail("the binary must not be installed")
        self.assertEqual(f"training binary is missing or empty: {binary}", str(raised.exception))

    def test_a_training_binary_that_cannot_be_copied_or_hashed(self) -> None:
        # The deep review of #4898: the binary passed its stat check, then the
        # copy or the hash raised a raw PermissionError (a mode-000 binary).
        import os

        loaded = corpus.load_corpus(self.corpus_repo(), repo_root=self.root)
        binary = self.root / "fx\x1b[2J"
        binary.write_bytes(b"binary")
        canonical = self.root / "zig-out" / "bin" / "fx"
        refused = PermissionError(13, "Permission denied", str(binary))
        with mock.patch.object(corpus.shutil, "copy2", side_effect=refused), self.assertRaises(PgsoError) as raised:
            with corpus._installed_training_binary(loaded, binary):
                self.fail("the binary must not be installed")
        self.assert_could_not_read(raised.exception, "could not read training binary: ", binary)
        # A failure while the data is copied names both files: shutil's fast
        # copy cannot say which side failed.
        full = OSError(28, "No space left on device", str(binary), None, str(canonical.parent / ".fx.x.tmp"))
        with mock.patch.object(corpus.shutil, "copy2", side_effect=full), self.assertRaises(PgsoError) as raised:
            with corpus._installed_training_binary(loaded, binary):
                self.fail("the binary must not be installed")
        self.assertEqual(
            f"could not copy training binary: {display(str(binary))} to {canonical}: No space left on device",
            str(raised.exception),
        )
        real_hash = corpus.sha256_file

        def hash_refused(path):
            if path == binary:
                raise PermissionError(13, "Permission denied", str(binary))
            return real_hash(path)

        with mock.patch.object(corpus, "sha256_file", hash_refused), self.assertRaises(PgsoError) as raised:
            with corpus._installed_training_binary(loaded, binary):
                self.fail("the binary must not be installed")
        self.assert_could_not_read(raised.exception, "could not read training binary: ", binary)
        self.assertFalse(canonical.exists())
        # A real mode-000 binary, where the mode holds (not for a user that
        # reads any file, such as root or the CI sandbox's).
        binary.chmod(0)
        try:
            if mode_holds(lambda: binary.open("rb").close()):
                with self.assertRaises(PgsoError) as raised:
                    with corpus._installed_training_binary(loaded, binary):
                        self.fail("the binary must not be installed")
                self.assert_could_not_read(raised.exception, "could not read training binary: ", binary)
                self.assertFalse(canonical.exists())
        finally:
            binary.chmod(0o600)

    def test_an_installed_training_binary_that_cannot_be_checked(self) -> None:
        # The deep review of #4898: `canonical.exists()` raised on 3.12 and
        # said False on 3.14, so the copy went on over a file it could not see.
        loaded = corpus.load_corpus(self.corpus_repo(), repo_root=self.root)
        binary = self.root / "fx"
        binary.write_bytes(b"new")
        canonical = self.root / "zig-out" / "bin" / "fx"
        canonical.parent.mkdir(parents=True)
        canonical.write_bytes(b"old")
        for name, patch in (("stat", denied("stat", canonical)), ("3.14", unsearchable_on_3_14(canonical))):
            with self.subTest(case=name):
                with patch, self.assertRaises(PgsoError) as raised:
                    with corpus._installed_training_binary(loaded, binary):
                        self.fail("the binary must not be installed")
                self.assert_could_not_read(raised.exception, "could not read canonical training binary: ", canonical)
                self.assertEqual(b"old", canonical.read_bytes())
        # The #4926 gate: a zig-out/bin/fx that is there but cannot be read
        # (mode 000) raised raw from its hash, before the old one was kept.
        real_hash = corpus.sha256_file

        def hash_refused(path):
            if path == canonical:
                raise PermissionError(13, "Permission denied", str(canonical))
            return real_hash(path)

        with mock.patch.object(corpus, "sha256_file", hash_refused), self.assertRaises(PgsoError) as raised:
            with corpus._installed_training_binary(loaded, binary):
                self.fail("the binary must not be installed")
        self.assert_could_not_read(raised.exception, "could not read canonical training binary: ", canonical)
        self.assertEqual(b"old", canonical.read_bytes())
        canonical.chmod(0)
        try:
            if mode_holds(lambda: canonical.open("rb").close()):
                with self.assertRaises(PgsoError) as raised:
                    with corpus._installed_training_binary(loaded, binary):
                        self.fail("the binary must not be installed")
                self.assert_could_not_read(raised.exception, "could not read canonical training binary: ", canonical)
        finally:
            canonical.chmod(0o644)
        self.assertEqual(b"old", canonical.read_bytes())

    def test_a_canonical_binary_folder_that_cannot_be_made(self) -> None:
        # The #4926 gate: the mkdir of zig-out/bin raised raw for a zig-out
        # without write or search permission.
        loaded = corpus.load_corpus(self.corpus_repo(), repo_root=self.root)
        binary = self.root / "fx"
        binary.write_bytes(b"new")
        folder = self.root / "zig-out" / "bin"
        with denied("mkdir", folder), self.assertRaises(PgsoError) as raised:
            with corpus._installed_training_binary(loaded, binary):
                self.fail("the binary must not be installed")
        self.assertTrue(str(raised.exception).startswith("could not prepare canonical training binary folder: "), str(raised.exception))
        self.assert_named_error(raised.exception, folder)
        (self.root / "zig-out").mkdir()
        (self.root / "zig-out").chmod(0)
        try:
            if mode_holds(lambda: folder.mkdir()):
                with self.assertRaises(PgsoError) as raised:
                    with corpus._installed_training_binary(loaded, binary):
                        self.fail("the binary must not be installed")
                self.assert_named_error(raised.exception, folder)
        finally:
            (self.root / "zig-out").chmod(0o755)

    def test_a_host_keychains_folder_that_cannot_be_checked(self) -> None:
        # The deep review of #4898: a bare is_dir() raised on 3.12 and said
        # the folder does not exist on 3.14.
        keychains = self.root / "home" / "Library" / "Keychains"
        keychains.mkdir(parents=True)
        with mock.patch.object(corpus.sys, "platform", "darwin"), mock.patch.object(pathlib.Path, "home", return_value=self.root / "home"):
            for name, patch in (("is_dir", denied("is_dir", keychains)), ("3.14", unsearchable_on_3_14(keychains))):
                with self.subTest(case=name):
                    with patch, self.assertRaises(PgsoError) as raised:
                        corpus._prepare_runtime_home(self.root / f"runtime-{name}", allow_keychain=True)
                    self.assert_could_not_read(raised.exception, "could not read host Keychains directory: ", keychains)
            keychains.rmdir()
            with self.assertRaises(PgsoError) as raised:
                corpus._prepare_runtime_home(self.root / "runtime-missing", allow_keychain=True)
            self.assertEqual(f"host Keychains directory does not exist: {keychains}", str(raised.exception))

    def test_a_runtime_executable_that_cannot_be_checked(self) -> None:
        # The deep review of #4898: `--bun` / `--hyperfine` used a bare
        # is_file(), and a path that which() could not check was "missing".
        import os

        tool = self.root / "bin" / "bun"
        tool.parent.mkdir()
        tool.write_text("#!/bin/sh\n", encoding="utf-8")
        tool.chmod(0o755)
        for name, patch in (("is_file", denied("is_file", tool)), ("3.14", unsearchable_on_3_14(tool))):
            with self.subTest(case=name):
                with patch, mock.patch.object(pgso_main.shutil, "which", return_value=str(tool)), self.assertRaises(PgsoError) as raised:
                    pgso_main._resolve_runtime_executable(str(tool), "Bun")
                self.assert_could_not_read(raised.exception, "could not read runtime executable: Bun: ", tool)
        with denied("stat", tool), mock.patch.object(pgso_main.shutil, "which", return_value=None), self.assertRaises(PgsoError) as raised:
            pgso_main._resolve_runtime_executable(str(tool), "Bun")
        self.assert_could_not_read(raised.exception, "could not read runtime executable: Bun: ", tool)
        # A real folder without search permission, where the mode holds.
        tool.parent.chmod(0)
        try:
            if mode_holds(lambda: os.stat(tool)):
                with self.assertRaises(PgsoError) as raised:
                    pgso_main._resolve_runtime_executable(str(tool), "Bun")
                self.assert_could_not_read(raised.exception, "could not read runtime executable: Bun: ", tool)
        finally:
            tool.parent.chmod(0o755)
        # A name that is not on PATH, and a path that is not there, are missing.
        for command in ("fx-pgso-no-such-runtime", str(self.root / "bin" / "gone")):
            with self.subTest(command=command), self.assertRaises(PgsoError) as raised:
                pgso_main._resolve_runtime_executable(command, "Bun")
            self.assertEqual("missing runtime executable: Bun", str(raised.exception))
        self.assertEqual(tool.resolve(), pgso_main._resolve_runtime_executable(str(tool), "Bun"))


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
