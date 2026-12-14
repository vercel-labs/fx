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


def is_target(path, target) -> bool:
    """Whether `path`, as open() got it, is `target`: a path, or a test of a
    path for a file whose name is not known before, such as a temporary one."""
    import os

    if not isinstance(path, (str, os.PathLike)):
        return False
    return target(pathlib.Path(path)) if callable(target) else pathlib.Path(path) == target


def failing_io(target, method: str, number: int, reason: str) -> contextlib.AbstractContextManager:
    """The file that model.copy_file opens at `target` (see is_target) raises
    OSError(number) from its `method` (read, write or close), as a disk or a
    full disk does."""
    import builtins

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
            # As IOBase.__exit__: a close that fails is seen here too.
            self.close()
            return False

    def fake(path, *args, **kwargs):
        file = real_open(path, *args, **kwargs)
        return Failing(file) if is_target(path, target) else file

    return mock.patch.object(model, "open", fake, create=True)


def full_disk(target) -> contextlib.AbstractContextManager:
    """A write to the copy at `target` (see is_target) fails as on a full
    disk (ENOSPC)."""
    return failing_io(target, "write", 28, "No space left on device")


def refused_open(target) -> contextlib.AbstractContextManager:
    """model.copy_file cannot open `target` (see is_target): PermissionError,
    as for mode 000."""
    import builtins

    from scripts.pgso import model

    real_open = builtins.open

    def fake(path, *args, **kwargs):
        if is_target(path, target):
            raise PermissionError(13, "Permission denied", str(path))
        return real_open(path, *args, **kwargs)

    return mock.patch.object(model, "open", fake, create=True)


def refused_chmod(target) -> contextlib.AbstractContextManager:
    """os.chmod refuses `target` (see is_target): PermissionError, as for a
    file of another user's or on a file system that keeps no modes."""
    import os

    real_chmod = os.chmod

    def fake(path, *args, **kwargs):
        if is_target(path, target):
            raise PermissionError(13, "Permission denied", str(path))
        return real_chmod(path, *args, **kwargs)

    return mock.patch.object(os, "chmod", fake)


def unlistable_folder(folder: pathlib.Path, when=lambda: True) -> contextlib.AbstractContextManager:
    """os.scandir refuses `folder` while `when()` is true: PermissionError,
    as for a folder at mode 000. Path.glob and os.walk list through it."""
    import os

    real_scandir = os.scandir

    def fake(path=".", *args, **kwargs):
        if isinstance(path, (str, os.PathLike)) and pathlib.Path(path) == folder and when():
            raise PermissionError(13, "Permission denied", os.fspath(path))
        return real_scandir(path, *args, **kwargs)

    return mock.patch.object(os, "scandir", fake)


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


SHUTIL_COPIES = ("copy", "copy2", "copyfile", "copyfileobj", "copytree")


def shutil_copies(source: str, name: str) -> list[str]:
    """Each place in `source` that names a copy of shutil's, as `name:line:
    what`: `shutil.copy*`, written out, through `import shutil as X`, or as
    `getattr(shutil, "copy*")` with the name written out, and a `from shutil
    import` of one, with or without `as`, or of `*`. A copy there names both
    files for one failure, so PGSO copies through model.copy_file."""
    import ast

    tree = ast.parse(source)
    modules = {"shutil"} | {
        alias.asname for node in ast.walk(tree) if isinstance(node, ast.Import) for alias in node.names if alias.name == "shutil" and alias.asname
    }
    found = []
    for node in ast.walk(tree):
        if isinstance(node, ast.ImportFrom) and node.module == "shutil":
            found += [f"{name}:{node.lineno}: from shutil import {alias.name}" for alias in node.names if alias.name in (*SHUTIL_COPIES, "*")]
        elif isinstance(node, ast.Attribute) and node.attr in SHUTIL_COPIES and isinstance(node.value, ast.Name) and node.value.id in modules:
            found.append(f"{name}:{node.lineno}: {ast.unparse(node)}")
        elif is_getattr_of_a_copy(node, modules):
            found.append(f"{name}:{node.lineno}: {ast.unparse(node)}")
    return sorted(found, key=lambda item: int(item.split(":")[1]))


def is_getattr_of_a_copy(node, modules: set[str]) -> bool:
    """Whether `node` is `getattr(<shutil>, "<copy>")` or the same with a
    default, its name a string written out."""
    import ast

    if not (isinstance(node, ast.Call) and isinstance(node.func, ast.Name) and node.func.id == "getattr" and len(node.args) >= 2):
        return False
    module, attribute = node.args[0], node.args[1]
    return (
        isinstance(module, ast.Name)
        and module.id in modules
        and isinstance(attribute, ast.Constant)
        and attribute.value in SHUTIL_COPIES
    )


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
        for method, path in (("iterdir", listed), ("stat", listed), ("mkdir", made)):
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
        for name in ("opt", "llc", "llvm-mc", "llvm-profdata", "llvm-ar", "llvm-nm", "llvm-link", "llvm-split", "llvm-dis", "llvm-objdump", "clang"):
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
            ("ir_size", lambda: ir_size.main(["--libllvm", "/x", "cold-arm64-scheduling", source, output, "--exclude-functions", str(listed)]), "--exclude-functions"),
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

    @staticmethod
    def temporary_training_copy(path: pathlib.Path) -> bool:
        """Whether `path` is the temporary copy of the training binary in
        zig-out/bin, whose name is random."""
        return path.parent.name == "bin" and path.name.startswith(".fx.") and path.suffix == ".tmp"

    def test_a_training_binary_that_cannot_be_copied_or_hashed(self) -> None:
        # The deep review of #4898: the binary passed its stat check, then the
        # copy or the hash raised a raw PermissionError (a mode-000 binary).
        import re

        loaded = corpus.load_corpus(self.corpus_repo(), repo_root=self.root)
        binary = self.root / "fx\x1b[2J"
        binary.write_bytes(b"binary")
        canonical = self.root / "zig-out" / "bin" / "fx"
        with refused_open(binary), self.assertRaises(PgsoError) as raised:
            with corpus._installed_training_binary(loaded, binary):
                self.fail("the binary must not be installed")
        self.assert_could_not_read(raised.exception, "could not read training binary: ", binary)
        # The deep review of #4931: shutil's fast copy named both files for a
        # full disk; copy_file names the side that failed, the copy.
        with full_disk(self.temporary_training_copy), self.assertRaises(PgsoError) as raised:
            with corpus._installed_training_binary(loaded, binary):
                self.fail("the binary must not be installed")
        self.assertRegex(
            str(raised.exception),
            rf"^could not write canonical training binary: {re.escape(f'{canonical.parent}/.fx.')}[^/]+\.tmp: No space left on device$",
        )
        self.assertEqual([], list(canonical.parent.iterdir()))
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
        import shutil

        tool = self.root / "bin" / "bun"
        tool.parent.mkdir()
        tool.write_text("#!/bin/sh\n", encoding="utf-8")
        tool.chmod(0o755)
        for name, patch in (("is_file", denied("is_file", tool)), ("3.14", unsearchable_on_3_14(tool))):
            with self.subTest(case=name):
                with patch, mock.patch.object(shutil, "which", return_value=str(tool)), self.assertRaises(PgsoError) as raised:
                    pgso_main._resolve_runtime_executable(str(tool), "Bun")
                self.assert_could_not_read(raised.exception, "could not read runtime executable: Bun: ", tool)
        with denied("stat", tool), mock.patch.object(shutil, "which", return_value=None), self.assertRaises(PgsoError) as raised:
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

    # The deep review of #4926: `--bun`, `--hyperfine` and `--zig` paths in
    # a folder without search permission were "missing" in distributed and
    # toolchain, since which() gives None for a path it cannot check.

    def executable_resolvers(self) -> tuple:
        """Each resolver of an executable that a caller names, with its own
        words: (name, resolve, could-not-read prefix, missing message)."""
        from scripts.pgso import toolchain

        log = self.root / "version.json"
        version = mock.Mock(stdout="1.2.3\n", stderr="")

        def require_version(command: str) -> pathlib.Path:
            with mock.patch.object(distributed, "run_checked", return_value=version):
                return distributed._require_version(command, "1.2.3", "Bun", log)

        return (
            ("distributed", require_version, "could not read runtime executable: Bun: ", "missing runtime executable: Bun"),
            ("toolchain", lambda command: toolchain._resolve_executable(command, "zig"), "could not read executable: zig: ", "missing executable: zig"),
            ("main", lambda command: pgso_main._resolve_runtime_executable(command, "Bun"), "could not read runtime executable: Bun: ", "missing runtime executable: Bun"),
        )

    def test_an_executable_path_that_cannot_be_checked_is_not_missing(self) -> None:
        import os
        import shutil

        tool = self.root / "bin" / "tool"
        tool.parent.mkdir()
        tool.write_text("#!/bin/sh\n", encoding="utf-8")
        tool.chmod(0o755)
        for name, resolve, prefix, missing in self.executable_resolvers():
            for case, patch, found in (
                ("3.14", unsearchable_on_3_14(tool), None),
                ("stat", denied("stat", tool), None),
                ("found but not checkable", unsearchable_on_3_14(tool), str(tool)),
            ):
                which = mock.patch.object(shutil, "which", return_value=found) if found else contextlib.nullcontext()
                with self.subTest(resolver=name, case=case):
                    with patch, which, self.assertRaises(PgsoError) as raised:
                        resolve(str(tool))
                    self.assert_could_not_read(raised.exception, prefix, tool)
            tool.parent.chmod(0)
            try:
                if mode_holds(lambda: os.stat(tool)):
                    with self.subTest(resolver=name, case="mode 000 folder"):
                        with self.assertRaises(PgsoError) as raised:
                            resolve(str(tool))
                        self.assert_could_not_read(raised.exception, prefix, tool)
            finally:
                tool.parent.chmod(0o755)
            with self.subTest(resolver=name, case="found"):
                self.assertEqual(tool.resolve(), resolve(str(tool)))

    def test_an_executable_that_is_not_there_or_cannot_run_is_still_missing(self) -> None:
        not_executable = self.root / "bin" / "plain"
        not_executable.parent.mkdir()
        not_executable.write_text("text", encoding="utf-8")
        not_executable.chmod(0o644)
        (self.root / "bin" / "folder").mkdir()
        commands = ("fx-pgso-no-such-tool", str(self.root / "bin" / "gone"), str(self.root / "gone" / "tool"), str(not_executable), str(self.root / "bin" / "folder"))
        for name, resolve, _prefix, missing in self.executable_resolvers():
            for command in commands:
                with self.subTest(resolver=name, command=command):
                    with self.assertRaises(PgsoError) as raised:
                        resolve(command)
                    self.assertEqual(missing, str(raised.exception))

    # The deep review of #4926: the Zig libSystem stub and the macOS SDK
    # checks used a bare is_file() and is_dir().

    def zig_darwin_sdk(self) -> pathlib.Path:
        """A Zig lib folder with a Darwin SDK stub; returns the stub."""
        sdk = self.root / "zig-lib" / "libc" / "darwin"
        sdk.mkdir(parents=True)
        (sdk / "SDKSettings.json").write_text('{"Version": "15.0"}', encoding="utf-8")
        stub = sdk / "libSystem.tbd"
        stub.write_text("stub", encoding="utf-8")
        return stub

    def test_a_zig_libsystem_stub_that_cannot_be_checked(self) -> None:
        from scripts.pgso import macos

        stub = self.zig_darwin_sdk()
        environment = f'.{{\n    .lib_dir = {json.dumps(str(self.root / "zig-lib"))},\n}}\n'
        with mock.patch.object(macos, "_capture", return_value=environment):
            for name, patch in (("is_file", denied("is_file", stub)), ("stat", denied("stat", stub)), ("3.14", unsearchable_on_3_14(stub))):
                with self.subTest(case=name):
                    with patch, self.assertRaises(PgsoError) as raised:
                        macos._zig_darwin_sdk(pathlib.Path("zig"))
                    self.assert_could_not_read(raised.exception, "could not read Zig libSystem stub: ", stub)
            self.assertEqual((stub.parent, "15.0"), macos._zig_darwin_sdk(pathlib.Path("zig")))
            for name, make in (("empty", lambda: stub.write_bytes(b"")), ("missing", stub.unlink), ("a folder", stub.mkdir)):
                make()
                with self.subTest(case=name), self.assertRaises(PgsoError) as raised:
                    macos._zig_darwin_sdk(pathlib.Path("zig"))
                self.assertEqual(f"missing Zig libSystem stub: {stub}", str(raised.exception))

    def test_a_macos_sdk_that_cannot_be_checked(self) -> None:
        from scripts.pgso import macos

        sdk = self.root / "MacOSX.sdk"
        sdk.mkdir()
        answers = {
            "Apple linker path": "/usr/bin/ld",
            "Apple linker version": '{"version": "1100.0", "architectures": ["arm64"]}',
            "macOS SDK path": str(sdk),
            "macOS SDK version": "15.0",
        }
        patches = contextlib.ExitStack()
        patches.enter_context(mock.patch.object(macos, "_resolve_executable", side_effect=lambda command, _name: pathlib.Path(command)))
        patches.enter_context(mock.patch.object(macos, "_capture", side_effect=lambda _argv, stage: answers[stage]))
        patches.enter_context(mock.patch.object(macos, "_zig_darwin_sdk", return_value=(self.root, "15.0")))
        patches.enter_context(mock.patch.object(macos, "llvm_profile_runtime", return_value=self.root / "runtime.a"))

        def discover():
            return macos.discover_tools(pathlib.Path("zig"), pathlib.Path("clang"))

        with patches:
            for name, patch in (("is_dir", denied("is_dir", sdk)), ("stat", denied("stat", sdk)), ("3.14", unsearchable_on_3_14(sdk))):
                with self.subTest(case=name):
                    with patch, self.assertRaises(PgsoError) as raised:
                        discover()
                    self.assert_could_not_read(raised.exception, "could not read macOS SDK: ", sdk)
            self.assertEqual(sdk, discover()[0].sdk)
            sdk.rmdir()
            for name, make in (("missing", lambda: None), ("a file", lambda: sdk.write_text("x", encoding="utf-8"))):
                make()
                with self.subTest(case=name), self.assertRaises(PgsoError) as raised:
                    discover()
                self.assertEqual(f"macOS SDK does not exist: {sdk}", str(raised.exception))

    def test_a_startup_profile_that_cannot_be_checked_is_not_new(self) -> None:
        # The deep review of #4926: exists() is False on Python 3.14 for a
        # profile in a folder without search permission, or a link to one.
        import os

        raw = self.root / "raw.profraw"
        raw.write_bytes(b"raw")
        locked = self.root / "locked"
        locked.mkdir()
        (locked / "kept.profdata").write_bytes(b"profile")
        output = self.root / "startup.profdata"
        output.symlink_to(locked / "kept.profdata")

        def keep() -> None:
            pipeline.keep_startup_profile(mock.Mock(), [raw], output, self.root / "merge.json")

        with mock.patch.object(pipeline, "_merge_profiles") as merge:
            for name, patch in (("stat", denied("stat", output)), ("3.14", unsearchable_on_3_14(output))):
                with self.subTest(case=name):
                    with patch, self.assertRaises(PgsoError) as raised:
                        keep()
                    self.assert_could_not_read(raised.exception, "could not read startup profile: ", output)
            locked.chmod(0)
            try:
                if mode_holds(lambda: os.stat(output)):
                    with self.subTest(case="a link into a mode 000 folder"):
                        with self.assertRaises(PgsoError) as raised:
                            keep()
                        self.assertEqual(f"could not read startup profile: {output}: Permission denied", str(raised.exception))
            finally:
                locked.chmod(0o755)
            merge.assert_not_called()
            with self.assertRaises(PgsoError) as raised:
                keep()
            self.assertEqual(f"startup profile already exists: {output}", str(raised.exception))
            output.unlink()
            keep()
            merge.assert_called_once()

    # The deep review of #4926: in a zig-out/bin without write permission
    # (mode 555), the install and the restore of the training binary raised
    # raw errors, and an error in the restore hid the first error.

    @contextlib.contextmanager
    def refused_replace(self, refused) -> Iterator[None]:
        """os.replace refuses to move a path for which `refused(path)` is
        true, as a folder at mode 555 does."""
        import os

        real = os.replace

        def replace(moved, destination, *args, **kwargs):
            if refused(pathlib.Path(moved)):
                raise PermissionError(13, "Permission denied", str(moved), None, str(destination))
            return real(moved, destination, *args, **kwargs)

        with mock.patch.object(os, "replace", replace):
            yield

    def install(self, loaded, binary: pathlib.Path) -> None:
        with corpus._installed_training_binary(loaded, binary):
            pass

    def test_a_training_binary_that_cannot_be_installed(self) -> None:
        import re

        loaded = corpus.load_corpus(self.corpus_repo(), repo_root=self.root)
        binary = self.root / "fx"
        binary.write_bytes(b"new")
        canonical = self.root / "zig-out" / "bin" / "fx"
        folder = canonical.parent
        temporary = folder / ".fx.refused.tmp"
        prefix = f"could not install training binary: {canonical}: "
        refused_temporary = PermissionError(13, "Permission denied", str(temporary))
        cases = (
            (
                "temporary file",
                None,
                mock.patch.object(corpus.tempfile, "NamedTemporaryFile", side_effect=refused_temporary),
                rf"^{re.escape(f'{prefix}{temporary}: Permission denied')}$",
            ),
            (
                "move of the old binary",
                b"old",
                self.refused_replace(lambda moved: moved == canonical),
                rf"^{re.escape(f'{prefix}Permission denied')}$",
            ),
            # The copy is made, and its move to zig-out/bin/fx is refused.
            (
                "move of the copy",
                b"old",
                self.refused_replace(lambda moved: moved.suffix == ".tmp"),
                rf"^{re.escape(f'{prefix}{folder}/.fx.')}[^/]+\.tmp: Permission denied$",
            ),
        )
        for name, old, patch, pattern in cases:
            self.reset_canonical_folder(old)
            with self.subTest(case=name):
                with patch, self.assertRaises(PgsoError) as raised:
                    self.install(loaded, binary)
                self.assertRegex(str(raised.exception), pattern)
                self.assertEqual([old] if old else [], [path.read_bytes() for path in folder.iterdir()])

    def reset_canonical_folder(self, old: bytes | None) -> pathlib.Path:
        """An empty zig-out/bin, with `old` at zig-out/bin/fx when it is given."""
        import shutil

        folder = self.root / "zig-out" / "bin"
        shutil.rmtree(folder, ignore_errors=True)
        folder.mkdir(parents=True)
        canonical = folder / "fx"
        if old is not None:
            canonical.write_bytes(old)
        return canonical

    def test_an_installed_training_binary_that_cannot_be_hashed(self) -> None:
        loaded = corpus.load_corpus(self.corpus_repo(), repo_root=self.root)
        binary = self.root / "fx"
        binary.write_bytes(b"new")
        canonical = self.root / "zig-out" / "bin" / "fx"
        real_hash = corpus.sha256_file

        def hash_refused(path):
            if path == canonical:
                raise PermissionError(13, "Permission denied", str(canonical))
            return real_hash(path)

        with mock.patch.object(corpus, "sha256_file", hash_refused), self.assertRaises(PgsoError) as raised:
            self.install(loaded, binary)
        self.assertEqual(f"could not read canonical training binary: {canonical}: Permission denied", str(raised.exception))
        self.assertFalse(canonical.exists())

    def test_a_failed_restore_of_the_old_binary_is_named_and_keeps_the_first_error(self) -> None:
        loaded = corpus.load_corpus(self.corpus_repo(), repo_root=self.root)
        binary = self.root / "fx"
        binary.write_bytes(b"new")
        canonical = self.root / "zig-out" / "bin" / "fx"

        def backup() -> pathlib.Path:
            (found,) = canonical.parent.glob(".fx.pgso-backup-*")
            return found

        def refused_restore():
            return self.refused_replace(lambda moved: moved.name.startswith(".fx.pgso-backup-"))

        with self.subTest(case="after a first error"):
            self.reset_canonical_folder(b"old")
            first = RuntimeError("scenario failed")
            with self.assertRaises(RuntimeError) as raised:
                with refused_restore(), corpus._installed_training_binary(loaded, binary):
                    raise first
            self.assertIs(first, raised.exception)
            self.assertEqual(
                [f"could not restore canonical training binary: {canonical}: {backup()}: Permission denied; the old binary is at {backup()}"],
                raised.exception.__notes__,
            )
            self.assertEqual(b"old", backup().read_bytes())
        # With no first error, the restore's own error is the one raised.
        with self.subTest(case="with no first error"):
            self.reset_canonical_folder(b"old")
            with self.assertRaises(PgsoError) as raised:
                with refused_restore(), corpus._installed_training_binary(loaded, binary):
                    pass
            self.assertEqual(
                f"could not restore canonical training binary: {canonical}: {backup()}: Permission denied; the old binary is at {backup()}",
                str(raised.exception),
            )
        with self.subTest(case="hash of the restored binary"):
            self.reset_canonical_folder(b"old")
            real_hash = corpus.sha256_file
            hashed: list[pathlib.Path] = []

            def third_hash_refused(path):
                hashed.append(path)
                if hashed.count(canonical) == 3:
                    raise PermissionError(13, "Permission denied", str(canonical))
                return real_hash(path)

            with mock.patch.object(corpus, "sha256_file", third_hash_refused), self.assertRaises(PgsoError) as raised:
                self.install(loaded, binary)
            self.assertEqual(f"could not read canonical training binary: {canonical}: Permission denied", str(raised.exception))
            self.assertEqual(b"old", canonical.read_bytes())

    def test_a_training_binary_that_cannot_be_removed_after_the_run(self) -> None:
        loaded = corpus.load_corpus(self.corpus_repo(), repo_root=self.root)
        binary = self.root / "fx"
        binary.write_bytes(b"new")
        canonical = self.root / "zig-out" / "bin" / "fx"
        with denied("unlink", canonical), self.assertRaises(PgsoError) as raised:
            self.install(loaded, binary)
        self.assertEqual(f"could not remove training binary: {canonical}: Permission denied", str(raised.exception))
        self.assertEqual(b"new", canonical.read_bytes())
        canonical.unlink()
        self.install(loaded, binary)
        self.assertFalse(canonical.exists())

    def test_a_read_only_canonical_binary_folder(self) -> None:
        # A real zig-out/bin at mode 555, where the mode holds.
        loaded = corpus.load_corpus(self.corpus_repo(), repo_root=self.root)
        binary = self.root / "fx"
        binary.write_bytes(b"new")
        folder = self.root / "zig-out" / "bin"
        folder.mkdir(parents=True)
        canonical = folder / "fx"
        prefix = f"could not install training binary: {canonical}: "
        for name, old in (("empty folder", None), ("old binary", b"old")):
            if old is not None:
                canonical.write_bytes(old)
            folder.chmod(0o555)
            try:
                if not mode_holds(lambda: (folder / "probe").touch()):
                    self.skipTest("this user writes into a mode 555 folder")
                with self.subTest(case=name):
                    with self.assertRaises(PgsoError) as raised:
                        self.install(loaded, binary)
                    self.assertTrue(str(raised.exception).startswith(prefix), str(raised.exception))
                    self.assertTrue(str(raised.exception).endswith(": Permission denied"), str(raised.exception))
            finally:
                folder.chmod(0o755)
            with self.subTest(case=name, check="folder unchanged"):
                self.assertEqual([old] if old else [], [path.read_bytes() for path in folder.iterdir()])

    # The deep review of #4926: the runtime home's folder and tmux config
    # raised raw errors.

    def test_a_runtime_home_that_cannot_be_prepared(self) -> None:
        home = self.root / "runtime"
        config = home / ".tmux.conf"
        cases = (
            ("mkdir", denied("mkdir", home), f"{home}: Permission denied"),
            ("is_symlink", denied("is_symlink", config), f"{home}: {config}: Permission denied"),
            ("write_text", denied("write_text", config), f"{home}: {config}: Permission denied"),
        )
        for name, patch, reason in cases:
            with self.subTest(case=name):
                with patch, self.assertRaises(PgsoError) as raised:
                    corpus._prepare_runtime_home(home, allow_keychain=False)
                self.assertEqual(f"could not prepare runtime home: {reason}", str(raised.exception))
        home.mkdir(exist_ok=True)
        home.chmod(0o555)
        try:
            if mode_holds(lambda: config.write_text("x", encoding="utf-8")):
                with self.assertRaises(PgsoError) as raised:
                    corpus._prepare_runtime_home(home, allow_keychain=False)
                self.assertEqual(f"could not prepare runtime home: {home}: {config}: Permission denied", str(raised.exception))
        finally:
            home.chmod(0o755)
        # Where the mode does not hold, the probe wrote the config.
        config.unlink(missing_ok=True)
        config.symlink_to(self.root / "elsewhere")
        with self.assertRaises(PgsoError) as raised:
            corpus._prepare_runtime_home(home, allow_keychain=False)
        self.assertEqual(f"isolated tmux config cannot be a symlink: {config}", str(raised.exception))
        config.unlink()
        corpus._prepare_runtime_home(home, allow_keychain=False)
        self.assertEqual("set-option -g history-limit 100000\n", config.read_text(encoding="utf-8"))

    # The #4931 gate: copy_file(p, p) opened p for writing and emptied it, and
    # a partial copy that could not be removed was left without a word.

    def test_copy_file_refuses_to_copy_a_file_onto_itself(self) -> None:
        import os

        from scripts.pgso import model

        source = self.root / "source"
        source.write_bytes(b"data")
        hard_link = self.root / "hard-link"
        os.link(source, hard_link)
        soft_link = self.root / "soft-link"
        soft_link.symlink_to(source)
        for destination in (source, hard_link, soft_link):
            with self.subTest(destination=destination.name):
                with self.assertRaises(PgsoError) as raised:
                    model.copy_file(source, destination, "the source", "the copy")
                self.assertEqual(f"the copy is the same file as the source: {destination}", str(raised.exception))
            with self.subTest(destination=destination.name, case="not emptied"):
                self.assertEqual(b"data", source.read_bytes())
            source.write_bytes(b"data")
        other = self.root / "other"
        other.write_bytes(b"old")
        model.copy_file(source, other, "the source", "the copy")
        self.assertEqual(b"data", other.read_bytes())

    def test_copy_file_says_when_a_partial_copy_is_left(self) -> None:
        from scripts.pgso import model

        source = self.root / "source"
        source.write_bytes(b"data")
        destination = self.root / "destination"
        with full_disk(destination), denied("unlink", destination), self.assertRaises(PgsoError) as raised:
            model.copy_file(source, destination, "the source", "the copy")
        self.assertEqual(
            f"could not write the copy: {destination}: No space left on device; the partial copy {destination} could not be removed",
            str(raised.exception),
        )
        self.assertEqual(28, raised.exception.__cause__.errno)
        self.assertTrue(destination.exists())

    # The #4931 gate: the startup copy used shutil, which raised a raw
    # PermissionError for a binary that cannot be read.

    def test_a_startup_binary_that_cannot_be_copied(self) -> None:
        from scripts.pgso import qualify

        binary = self.root / "control" / "fx"
        binary.parent.mkdir()
        binary.write_bytes(b"binary")
        binary.chmod(0o755)
        directory = self.root / "binaries" / "control"
        copy = directory / "fx"
        cases = (
            ("open", refused_open(binary), directory, f"could not read startup binary: {binary}: Permission denied"),
            ("mode", refused_chmod(copy), directory, f"could not write startup copy: {copy}: Permission denied"),
            ("same file", contextlib.nullcontext(), binary.parent, f"startup copy is the same file as startup binary: {binary}"),
        )
        for name, patch, into, message in cases:
            with self.subTest(case=name):
                with patch, self.assertRaises(PgsoError) as raised:
                    qualify._fresh_copy(binary, into)
                self.assertEqual(message, str(raised.exception))
                self.assertEqual(b"binary", binary.read_bytes())
        binary.chmod(0)
        try:
            if mode_holds(lambda: binary.open("rb").close()):
                with self.subTest(case="mode 000 binary"):
                    with self.assertRaises(PgsoError) as raised:
                        qualify._fresh_copy(binary, directory)
                    self.assertEqual(f"could not read startup binary: {binary}: Permission denied", str(raised.exception))
        finally:
            binary.chmod(0o755)

    def test_a_startup_copy_is_written_fresh(self) -> None:
        # The copy must be written now, also over one from an earlier run, so
        # both binaries start from the same page-cache state (_fresh_copy).
        import os
        import time

        from scripts.pgso import qualify

        binary = self.root / "control" / "fx"
        binary.parent.mkdir()
        binary.write_bytes(b"new binary")
        binary.chmod(0o755)
        directory = self.root / "binaries" / "control"
        directory.mkdir(parents=True)
        stale = directory / "fx"
        stale.write_bytes(b"stale")
        stale.chmod(0o644)
        os.utime(stale, (1_000_000_000, 1_000_000_000))
        before = time.time() - 5
        self.assertEqual(stale, qualify._fresh_copy(binary, directory))
        self.assertEqual(b"new binary", stale.read_bytes())
        self.assertGreater(stale.stat().st_mtime, before)
        self.assertEqual(0o755, stale.stat().st_mode & 0o777)

    # The #4938 gate: the run failed, then zig-out/bin was 0555 at the
    # restore. main() printed only the run's error, the new binary stayed as
    # fx, and nothing said that the old one was in the backup.

    def mode_555_holds(self) -> bool:
        """Whether a folder at mode 555 refuses a new file for this user."""
        folder = self.root / "probe-555"
        folder.mkdir()
        folder.chmod(0o555)
        try:
            return mode_holds(lambda: (folder / "probe").touch())
        finally:
            folder.chmod(0o755)

    def test_a_failed_restore_after_a_failed_run_is_shown_with_the_backup(self) -> None:
        import io
        import types

        canonical = self.reset_canonical_folder(b"old")
        folder = canonical.parent
        binary = self.root / "new"
        binary.write_bytes(b"new")
        loaded = types.SimpleNamespace(repo_root=self.root)

        def run_command(_arguments):
            with corpus._installed_training_binary(loaded, binary):
                folder.chmod(0o555)
                raise PgsoError("first error from the run")

        # Where the mode does not hold, the restore's move is refused as the
        # mode refuses it.
        refused = contextlib.nullcontext() if self.mode_555_holds() else self.refused_replace(lambda moved: moved.name.startswith(".fx.pgso-backup-"))
        stderr = io.StringIO()
        with mock.patch.object(pgso_main, "run_command", side_effect=run_command), refused, contextlib.redirect_stderr(stderr):
            try:
                status = pgso_main.main(["build", "--llvm-bin", "x", "--output-dir", str(self.root / "out")])
            finally:
                folder.chmod(0o755)
        (backup,) = folder.glob(".fx.pgso-backup-*")
        self.assertEqual(1, status)
        self.assertEqual(
            [
                "PGSO failed: first error from the run",
                f"     | could not restore canonical training binary: {canonical}: {backup}: Permission denied; the old binary is at {backup}",
            ],
            stderr.getvalue().splitlines(),
        )
        self.assertEqual((b"new", b"old"), (canonical.read_bytes(), backup.read_bytes()))

    @contextlib.contextmanager
    def refused_unlink(self, refused) -> Iterator[None]:
        """Path.unlink refuses a path for which `refused(path)` is true, as a
        folder at mode 555 does."""
        real = pathlib.Path.unlink

        def unlink(path, *args, **kwargs):
            if refused(path):
                raise PermissionError(13, "Permission denied", str(path))
            return real(path, *args, **kwargs)

        with mock.patch.object(pathlib.Path, "unlink", unlink):
            yield

    def test_a_temporary_copy_that_cannot_be_removed(self) -> None:
        # The #4938 gate: the unlink of the temporary copy in a `finally`
        # replaced the named copy error with a raw PermissionError.
        import re

        loaded = corpus.load_corpus(self.corpus_repo(), repo_root=self.root)
        binary = self.root / "fx"
        binary.write_bytes(b"new")
        canonical = self.root / "zig-out" / "bin" / "fx"
        folder = canonical.parent

        def copy_error(left: pathlib.Path) -> str:
            # copy_file says that it could not remove its partial copy, and
            # the install step says the same of its temporary file.
            return f"could not write canonical training binary: {left}: No space left on device; the partial copy {left} could not be removed"

        with self.subTest(case="after a copy error"):
            self.reset_canonical_folder(b"old")
            with (
                full_disk(self.temporary_training_copy),
                self.refused_unlink(lambda path: path.suffix == ".tmp"),
                self.assertRaises(PgsoError) as raised,
            ):
                self.install(loaded, binary)
            (left,) = folder.glob(".fx.*.tmp")
            self.assertEqual(copy_error(left), str(raised.exception))
            self.assertEqual([f"the temporary copy {left} could not be removed"], raised.exception.__notes__)
            self.assertEqual(b"old", canonical.read_bytes())
        with self.subTest(case="after the move"):
            self.reset_canonical_folder(b"old")
            with self.refused_unlink(lambda path: path.suffix == ".tmp"), self.assertRaises(PgsoError) as raised:
                self.install(loaded, binary)
            self.assertRegex(str(raised.exception), rf"^{re.escape(f'could not install training binary: {canonical}: {folder}/.fx.')}[^/]+\.tmp: Permission denied$")
            self.assertEqual([canonical], list(folder.iterdir()))
            self.assertEqual(b"old", canonical.read_bytes())
        if not self.mode_555_holds():
            return
        with self.subTest(case="a real mode 555 folder after a copy error"):
            self.reset_canonical_folder(b"old")

            def lock_when_opened(path: pathlib.Path) -> bool:
                # The folder turns 0555 once the copy is open, so each later
                # removal and the restore are refused for real.
                opened = self.temporary_training_copy(path)
                if opened:
                    folder.chmod(0o555)
                return opened

            try:
                with full_disk(lock_when_opened), self.assertRaises(PgsoError) as raised:
                    self.install(loaded, binary)
            finally:
                folder.chmod(0o755)
            (left,) = folder.glob(".fx.*.tmp")
            (backup,) = folder.glob(".fx.pgso-backup-*")
            self.assertEqual(copy_error(left), str(raised.exception))
            self.assertEqual(
                [
                    f"the temporary copy {left} could not be removed",
                    f"could not restore canonical training binary: {canonical}: {backup}: Permission denied; the old binary is at {backup}",
                ],
                raised.exception.__notes__,
            )
            self.assertEqual(b"old", backup.read_bytes())

    def test_a_startup_copy_folder_that_cannot_be_made(self) -> None:
        # The #4938 gate: the mkdir in _fresh_copy raised raw.
        from scripts.pgso import qualify

        binary = self.root / "control" / "fx"
        binary.parent.mkdir()
        binary.write_bytes(b"binary")
        directory = self.root / "binaries" / "control"
        message = f"could not write startup copy: {directory / 'fx'}: {directory}: Permission denied"
        with self.subTest(case="mkdir"):
            with denied("mkdir", directory), self.assertRaises(PgsoError) as raised:
                qualify._fresh_copy(binary, directory)
            self.assertEqual(message, str(raised.exception))
        directory.parent.mkdir()
        directory.parent.chmod(0o555)
        try:
            if mode_holds(lambda: directory.mkdir()):
                with self.subTest(case="a real mode 555 parent"):
                    with self.assertRaises(PgsoError) as raised:
                        qualify._fresh_copy(binary, directory)
                    self.assertEqual(message, str(raised.exception))
        finally:
            directory.parent.chmod(0o755)

    def test_a_keychain_link_that_cannot_be_made(self) -> None:
        # The #4938 gate: the Keychain Library mkdir and link raised raw, for
        # example on a second prepare of the same home. A run prepares each
        # scenario's home once (a retry removes it first), so that is an
        # error, now a named one.
        keychains = self.root / "host" / "Library" / "Keychains"
        keychains.mkdir(parents=True)
        home = self.root / "runtime"
        with mock.patch.object(corpus.sys, "platform", "darwin"), mock.patch.object(pathlib.Path, "home", return_value=self.root / "host"):
            corpus._prepare_runtime_home(home, allow_keychain=True)
            self.assertEqual(keychains, (home / "Library" / "Keychains").readlink())
            with self.subTest(case="a second prepare"):
                with self.assertRaises(PgsoError) as raised:
                    corpus._prepare_runtime_home(home, allow_keychain=True)
                self.assertEqual(f"could not prepare runtime home: {home}: {home / 'Library'}: File exists", str(raised.exception))
            other = self.root / "other-runtime"
            link = other / "Library" / "Keychains"
            with self.subTest(case="a refused link"):
                with denied("symlink_to", link), self.assertRaises(PgsoError) as raised:
                    corpus._prepare_runtime_home(other, allow_keychain=True)
                self.assertEqual(f"could not prepare runtime home: {other}: {link}: Permission denied", str(raised.exception))

    # The #4938 gate (item B): an install whose context was closed without an
    # exit, by close() or by garbage collection, noted a failed restore on the
    # GeneratorExit, and close() dropped both without a word.

    def test_a_failed_restore_when_the_install_is_closed_without_an_exit(self) -> None:
        import gc
        import sys
        import types

        canonical = self.reset_canonical_folder(b"old")
        folder = canonical.parent
        binary = self.root / "new"
        binary.write_bytes(b"new")
        loaded = types.SimpleNamespace(repo_root=self.root)

        def backup() -> pathlib.Path:
            (found,) = folder.glob(".fx.pgso-backup-*")
            return found

        def restore_error() -> str:
            return f"could not restore canonical training binary: {canonical}: {backup()}: Permission denied; the old binary is at {backup()}"

        def refused_restore():
            return self.refused_replace(lambda moved: moved.name.startswith(".fx.pgso-backup-"))

        def entered():
            context = corpus._installed_training_binary(loaded, binary)
            self.assertEqual(canonical, context.__enter__())
            return context

        with self.subTest(case="closed by hand"):
            context = entered()
            with refused_restore(), self.assertRaises(PgsoError) as raised:
                context.gen.close()
            self.assertEqual(restore_error(), str(raised.exception))
            # It failed while the close ran: the refused move's context.
            self.assertIsInstance(raised.exception.__cause__.__context__, GeneratorExit)
            self.assertEqual((b"new", b"old"), (canonical.read_bytes(), backup().read_bytes()))
        with self.subTest(case="garbage collected"):
            self.reset_canonical_folder(b"old")
            unraisable: list[BaseException] = []
            context = entered()
            with refused_restore(), mock.patch.object(sys, "unraisablehook", lambda hook: unraisable.append(hook.exc_value)):
                del context
                gc.collect()
            self.assertEqual([restore_error()], [str(error) for error in unraisable])
        if self.mode_555_holds():
            with self.subTest(case="closed by hand at a real mode 555"):
                self.reset_canonical_folder(b"old")
                context = entered()
                folder.chmod(0o555)
                try:
                    with self.assertRaises(PgsoError) as raised:
                        context.gen.close()
                finally:
                    folder.chmod(0o755)
                self.assertEqual(restore_error(), str(raised.exception))
        with self.subTest(case="closed by hand, restored"):
            self.reset_canonical_folder(b"old")
            entered().gen.close()
            self.assertEqual([canonical], list(folder.iterdir()))
            self.assertEqual(b"old", canonical.read_bytes())

    # The deep review of #4931, FOLLOW-UP 1 and 3.

    def test_copy_file_names_a_source_that_cannot_be_closed(self) -> None:
        # The source's close was outside any handler, so its OSError
        # escaped raw.
        from scripts.pgso import model

        source = self.root / "source"
        source.write_bytes(b"data")
        destination = self.root / "destination"
        with failing_io(source, "close", 5, "Input/output error"), self.assertRaises(PgsoError) as raised:
            model.copy_file(source, destination, "the source", "the copy")
        self.assertEqual(f"could not read the source: {source}: Input/output error", str(raised.exception))
        self.assertFalse(destination.exists())

    def test_copy_file_copies_an_empty_file(self) -> None:
        from scripts.pgso import model

        source = self.root / "empty"
        source.write_bytes(b"")
        destination = self.root / "destination"
        destination.write_bytes(b"old")
        model.copy_file(source, destination, "the source", "the copy")
        self.assertEqual(b"", destination.read_bytes())

    def test_copy_file_lets_an_interrupt_through_and_removes_the_partial_copy(self) -> None:
        import builtins

        from scripts.pgso import model

        source = self.root / "source"
        source.write_bytes(b"x" * (2 * model.COPY_CHUNK_BYTES + 1))
        destination = self.root / "destination"
        real_open = builtins.open

        class InterruptedOnSecondWrite:
            def __init__(self, file):
                self._file = file
                self.writes = 0

            def __getattr__(self, name):
                return getattr(self._file, name)

            def write(self, chunk):
                self.writes += 1
                if self.writes == 2:
                    raise KeyboardInterrupt
                return self._file.write(chunk)

        def fake(path, *args, **kwargs):
            file = real_open(path, *args, **kwargs)
            return InterruptedOnSecondWrite(file) if is_target(path, destination) else file

        with mock.patch.object(model, "open", fake, create=True), self.assertRaises(KeyboardInterrupt):
            model.copy_file(source, destination, "the source", "the copy")
        self.assertFalse(destination.exists())

    # The deep review of #4931, FOLLOW-UP 2: the other copies in scripts/pgso
    # used shutil, which raised raw, or named both files for one failure.

    def test_every_pgso_copy_names_the_side_that_failed(self) -> None:
        found = []
        for path in sorted(pathlib.Path(corpus.__file__).parent.glob("*.py")):
            found += shutil_copies(path.read_text(encoding="utf-8"), path.name)
        self.assertEqual([], found, "copy through model.copy_file or model.copy_executable")

    def test_the_copy_scan_finds_every_way_to_name_a_shutil_copy(self) -> None:
        # FXC-3516: the scan saw only `shutil.copy*` written out, so an import
        # of the function or of the module under another name passed it.
        cases = {
            "import shutil\nshutil.copy2(a, b)\n": ["m.py:2: shutil.copy2"],
            "import shutil\nshutil.copytree(a, b)\n": ["m.py:2: shutil.copytree"],
            "import shutil\ncopy_function = shutil.copy\n": ["m.py:2: shutil.copy"],
            "import shutil as sh\nsh.copyfile(a, b)\n": ["m.py:2: sh.copyfile"],
            "import os, shutil as files\nfiles.copy(a, b)\n": ["m.py:2: files.copy"],
            "from shutil import copy\n": ["m.py:1: from shutil import copy"],
            "from shutil import copy2 as replicate\n": ["m.py:1: from shutil import copy2"],
            "from shutil import rmtree, copyfile\n": ["m.py:1: from shutil import copyfile"],
            "from shutil import copytree\n": ["m.py:1: from shutil import copytree"],
            "from shutil import *\n": ["m.py:1: from shutil import *"],
            "def f():\n    import shutil as s\n    s.copy2(a, b)\n": ["m.py:3: s.copy2"],
            # The deep review of #4948, FOLLOW-UP 2: copyfileobj in each form.
            "import shutil\nshutil.copyfileobj(a, b)\n": ["m.py:2: shutil.copyfileobj"],
            "import shutil as sh\nsh.copyfileobj(a, b)\n": ["m.py:2: sh.copyfileobj"],
            "from shutil import copyfileobj\n": ["m.py:1: from shutil import copyfileobj"],
            "from shutil import copyfileobj as stream_copy\n": ["m.py:1: from shutil import copyfileobj"],
            # The #4954 gate: getattr with the copy's name written out.
            "import shutil\ncopy = getattr(shutil, 'copy2')\n": ["m.py:2: getattr(shutil, 'copy2')"],
            "import shutil as sh\ngetattr(sh, 'copyfileobj', None)(a, b)\n": ["m.py:2: getattr(sh, 'copyfileobj', None)"],
        }
        for source, expected in cases.items():
            with self.subTest(source=source):
                self.assertEqual(expected, shutil_copies(source, "m.py"))
        for source in (
            "import shutil\nshutil.rmtree(a)\nshutil.which('zig')\n",
            "from shutil import rmtree, which\n",
            "import copy\ncopy.copy(a)\n",
            "data.copy()\nfiles.copy2(a)\n",
            "import shutil\ngetattr(shutil, 'which')\ngetattr(data, 'copy2')\n",
        ):
            with self.subTest(source=source):
                self.assertEqual([], shutil_copies(source, "m.py"))

    def test_the_control_addon_copy_names_its_side(self) -> None:
        import types

        from scripts.pgso import addon

        source = self.root / "control-prefix" / "lib" / "libfx.node"
        source.parent.mkdir(parents=True)
        source.write_bytes(b"addon")
        paths = types.SimpleNamespace(root=self.root, logs=self.root / "logs", control=self.root / "control" / "libfx.node")
        built = mock.Mock(stdout="", stderr="", stdout_truncated=False, stderr_truncated=False)
        patches = contextlib.ExitStack()
        patches.enter_context(mock.patch.object(addon, "zig_build_argv", return_value=("zig", "build")))
        patches.enter_context(mock.patch.object(addon, "run_checked", return_value=built))
        patches.enter_context(mock.patch.object(addon, "addon_compile_argv", return_value=["cc"]))

        def build():
            return addon.build_control(mock.Mock(), paths, (), "dev")

        cases = (
            ("read", refused_open(source), f"could not read control addon: {source}: Permission denied"),
            ("write", full_disk(paths.control), f"could not write control addon copy: {paths.control}: No space left on device"),
        )
        with patches:
            for name, patch, message in cases:
                with self.subTest(case=name):
                    with patch, self.assertRaises(PgsoError) as raised:
                        build()
                    self.assertEqual(message, str(raised.exception))
                    self.assertFalse(paths.control.exists())
            source.chmod(0)
            try:
                if mode_holds(lambda: source.open("rb").close()):
                    with self.subTest(case="a real mode 000 addon"):
                        with self.assertRaises(PgsoError) as raised:
                            build()
                        self.assertEqual(f"could not read control addon: {source}: Permission denied", str(raised.exception))
            finally:
                source.chmod(0o644)
            self.assertEqual(["cc"], build())
            self.assertEqual(b"addon", paths.control.read_bytes())

    def test_a_startup_profile_copy_names_its_side(self) -> None:
        import hashlib

        shard = self.root / "shard-1"
        profile = shard / "profiles" / "startup" / "direct-help.profdata"
        profile.parent.mkdir(parents=True)
        profile.write_bytes(b"profile")
        document = {"startup_profiles": {"direct-help": hashlib.sha256(b"profile").hexdigest()}}
        destination = self.root / "candidate" / "startup"
        copy = destination / "direct-help.profdata"

        def collect():
            return distributed.collect_startup_profiles((shard / "manifest.json",), (document,), ("direct-help",), destination)

        cases = (
            ("read", refused_open(profile), f"could not read direct-help startup profile: {profile}: Permission denied"),
            ("write", full_disk(copy), f"could not write direct-help startup profile copy: {copy}: No space left on device"),
        )
        for name, patch, message in cases:
            with self.subTest(case=name):
                with patch, self.assertRaises(PgsoError) as raised:
                    collect()
                self.assertEqual(message, str(raised.exception))
                self.assertFalse(copy.exists())
        destination.chmod(0o555)
        try:
            if mode_holds(lambda: copy.write_bytes(b"")):
                with self.subTest(case="a real mode 555 destination"):
                    with self.assertRaises(PgsoError) as raised:
                        collect()
                    self.assertEqual(f"could not write direct-help startup profile copy: {copy}: Permission denied", str(raised.exception))
        finally:
            destination.chmod(0o755)
        copy.unlink(missing_ok=True)
        self.assertEqual({"direct-help": document["startup_profiles"]["direct-help"]}, collect())
        self.assertEqual(b"profile", copy.read_bytes())

    # The deep review of #4938, FOLLOW-UP 1: the failure records kept only
    # str(error), so a note on it, such as where the old binary is, was lost.

    NOTED = "the old binary is at /b/.fx.pgso-backup-1"

    def test_a_failed_shard_record_keeps_the_notes(self) -> None:
        import argparse

        from scripts.pgso.model import BuildIdentity

        identity = BuildIdentity(
            source_sha="s", target="aarch64-linux", host_arch="aarch64", zig_version="0.17.1", llvm_version="22.1.8",
            bitcode_sha256="b" * 64, corpus_sha256="c" * 64, update_channel="dev", generation_flags=(),
        )
        failed = corpus.CorpusRunError("training corpus scenario failed: a: boom", corpus._result([], 0))
        failed.add_note(self.NOTED)
        selected = corpus.Corpus(
            repo_root=self.root,
            manifest_path=self.root / "corpus.json",
            manifest_sha256="c" * 64,
            scenarios=(corpus.Scenario(
                name="a", argv=("{binary}", "help"), cwd=".", env_set=(), env_unset=(), timeout_seconds=60.0,
                requires_tmux=False, allow_keychain=False, test_file=None,
            ),),
            intentional_exclusions=(),
        )

        def common():
            return (
                mock.patch.object(distributed, "load_corpus"),
                mock.patch.object(distributed, "_require_version", return_value=pathlib.Path("/bun")),
                mock.patch.object(distributed, "select_corpus", return_value=selected),
                mock.patch.object(distributed, "load_shard_weights", return_value=distributed.ShardWeights(scenarios={"a": 1}, measurements={})),
            )

        cases = (
            ("training", distributed.run_training_shard, lambda: (
                mock.patch.object(distributed, "_load_seed", return_value=(mock.Mock(), {"instrumented": {"sha256": "i" * 64}}, identity)),
                mock.patch.object(distributed.Toolchain, "discover", return_value=mock.Mock(platform=mock.Mock(STARTUP_SCENARIOS=()))),
                mock.patch.object(distributed, "_validate_toolchain"),
                mock.patch.object(distributed, "run_corpus", side_effect=failed),
            )),
            ("behavior", distributed.run_behavior_shard, lambda: (
                mock.patch.object(distributed, "_load_candidate", return_value=(mock.Mock(), {}, identity, "h" * 64)),
                mock.patch.object(distributed, "run_behavior_corpus", side_effect=failed),
            )),
        )
        for phase, run, patches in cases:
            with self.subTest(phase=phase):
                output = self.root / phase
                arguments = argparse.Namespace(
                    output_dir=output, corpus=self.root / "corpus.json", seed_dir=self.root / "seed", candidate_dir=self.root / "candidate",
                    zig="zig", llvm_bin="/llvm", bun="bun", scenarios="a", shard_id="1", weights=self.root / "weights.json",
                )
                with contextlib.ExitStack() as stack:
                    for patch in (*common(), *patches()):
                        stack.enter_context(patch)
                    with self.assertRaises(corpus.CorpusRunError):
                        run(arguments)
                record = json.loads((output / "manifest.json").read_text(encoding="utf-8"))
                self.assertEqual(("failed", f"1: training corpus scenario failed: a: boom\n{self.NOTED}"), (record["status"], record["error"]))

    def test_a_failed_stage_record_and_line_keep_the_notes(self) -> None:
        import io

        from scripts.pgso import qualify

        error = PgsoError("first error from the run")
        error.add_note(self.NOTED)
        error.add_note("forged\n::error::x ##[add-mask]y")
        manifest = self.root / "manifest.json"
        with contextlib.redirect_stdout(io.StringIO()):
            recorder = qualify.EvidenceRecorder(manifest, command="build", configuration={})
            recorder.stage("candidate-corpus", "running")
        stdout = io.StringIO()
        with contextlib.redirect_stdout(stdout):
            recorder.fail("candidate-corpus", error)
        record = json.loads(manifest.read_text(encoding="utf-8"))
        self.assertEqual(f"first error from the run\n{self.NOTED}\nforged\n::error::x ##[add-mask]y", record["error"])
        lines = stdout.getvalue().splitlines()
        self.assertRegex(lines[0], r"^\[pgso\] stage failed in \d+\.\d{3}s: candidate-corpus: first error from the run$")
        self.assertEqual([f"     | {self.NOTED}", "     | forged", "     | ::error::x ##\\x5badd-mask]y"], lines[1:])

    # The deep review of #4938, FOLLOW-UP 2: bare checks that Python 3.14
    # answers with False for a path in a folder without search permission.

    def test_a_merged_profile_accumulator_that_cannot_be_checked(self) -> None:
        # exists() said False, so the merge went on without the profiles
        # merged so far.
        import os

        raw = self.root / "a.profraw"
        merged = self.root / "locked" / "merged.profdata"
        merged.parent.mkdir()
        merged.write_bytes(b"merged")

        def merge_batch():
            raw.write_bytes(b"raw")
            return pipeline.merge_profile_batch(mock.Mock(), [raw], merged, self.root / "merge.json")

        with mock.patch.object(pipeline, "_merge_profiles") as merge:
            for name, patch in (("stat", denied("stat", merged)), ("3.14", unsearchable_on_3_14(merged))):
                with self.subTest(case=name):
                    with patch, self.assertRaises(PgsoError) as raised:
                        merge_batch()
                    self.assert_could_not_read(raised.exception, "could not read merged profile accumulator: ", merged)
            merged.parent.chmod(0)
            try:
                if mode_holds(lambda: os.stat(merged)):
                    with self.subTest(case="a real mode 000 folder"):
                        with self.assertRaises(PgsoError) as raised:
                            merge_batch()
                        self.assertEqual(f"could not read merged profile accumulator: {merged}: Permission denied", str(raised.exception))
            finally:
                merged.parent.chmod(0o755)
            with self.subTest(case="merges without the accumulator"):
                merge.assert_not_called()
            self.assertEqual(1, merge_batch())
            self.assertEqual([merged, raw], merge.call_args.args[1])
            merged.unlink()
            merge_batch()
            self.assertEqual([raw], merge.call_args.args[1])

    def test_an_ir_pass_script_that_cannot_be_checked(self) -> None:
        from scripts.pgso import platforms, toolchain

        llvm_bin = self.llvm_tree()
        host = mock.Mock(LIBLLVM_NAME="libLLVM.dylib")
        host.check_host.return_value = "arm64"
        patches = contextlib.ExitStack()
        patches.enter_context(mock.patch.object(platforms, "for_target", return_value=host))
        patches.enter_context(mock.patch.object(toolchain, "_resolve_executable", return_value=pathlib.Path("/zig")))
        patches.enter_context(mock.patch.object(toolchain, "_capture", return_value=toolchain.REQUIRED_ZIG_VERSION))
        patches.enter_context(mock.patch.object(toolchain, "require_llvm_version", return_value=toolchain.REQUIRED_LLVM_VERSION))

        def discover():
            return toolchain.Toolchain.discover("zig", str(llvm_bin), "aarch64-macos")

        scripts = (
            ("IR_SIZE_SCRIPT", "IR size passes"),
            ("IR_MERGE_SIMILAR_SCRIPT", "IR merge-similar pass"),
            ("IR_COLD_PRE_MINSIZE_SCRIPT", "IR cold pre-minsize pass"),
        )
        with patches:
            for attribute, what in scripts:
                script = getattr(toolchain, attribute)
                for name, patch in (("is_file", denied("is_file", script)), ("3.14", unsearchable_on_3_14(script))):
                    with self.subTest(script=attribute, case=name):
                        with patch, self.assertRaises(PgsoError) as raised:
                            discover()
                        self.assert_could_not_read(raised.exception, f"could not read {what}: ", script)
            for attribute, what in scripts:
                gone = self.root / f"{attribute}.py"
                with self.subTest(script=attribute, case="missing"):
                    with mock.patch.object(toolchain, attribute, gone), self.assertRaises(PgsoError) as raised:
                        discover()
                    self.assertEqual(f"missing {what}: {gone}", str(raised.exception))

    def test_an_external_o2_control_that_cannot_be_checked(self) -> None:
        import types

        from scripts.pgso import linux, qualify

        toolchain = types.SimpleNamespace(opt="opt", llc="llc", zig="zig", target="aarch64-linux", platform=linux, tools=None)

        def build(name: str, writes: bool, patch_for) -> tuple[pathlib.Path, PgsoError]:
            paths = pipeline.PipelinePaths.create(self.root / f"run-{name}", selector="ui_activity")
            binary = paths.root / "external-control" / paths.binary_name

            def run(argv, **_kwargs):
                if writes and "-o" in argv:
                    pathlib.Path(argv[argv.index("-o") + 1]).write_bytes(b"artifact")
                return mock.Mock(stdout="", stderr="")

            with mock.patch.object(qualify, "run_checked", side_effect=run), patch_for(binary), self.assertRaises(PgsoError) as raised:
                qualify.build_external_o2_control(toolchain, paths)
            return binary, raised.exception

        for name, patch_for in (("is_file", lambda binary: denied("is_file", binary)), ("3.14", unsearchable_on_3_14)):
            with self.subTest(case=name):
                binary, raised = build(name, True, patch_for)
                self.assert_could_not_read(raised, "could not read external O2 control: ", binary)
        with self.subTest(case="missing"):
            binary, raised = build("missing", False, lambda _binary: contextlib.nullcontext())
            self.assertEqual(f"external O2 control is missing or empty: {binary}", str(raised))

    def test_a_prebuilt_benchmark_binary_that_cannot_be_checked(self) -> None:
        from scripts.pgso import qualify

        control = self.root / "heavy" / "control"
        candidate = self.root / "heavy" / "candidate"
        control.parent.mkdir()
        for path in (control, candidate):
            path.write_bytes(b"executable")
        pair = qualify.BenchmarkPair(selector="ui_activity", control_binary=control, candidate_binary=candidate, bitcode_sha256="b" * 64, merged_raw_profiles=1)
        runs = iter(range(100))

        def measure():
            qualify.measure_heavy_workloads(
                toolchain=None, repo_root=self.root, output_dir=self.root / f"measure-{next(runs)}", samples=50, timeout_s=10,
                workload_names=("ui-activity",), prebuilt_pairs={"ui_activity": pair},
            )

        for label, binary in (("control", control), ("candidate", candidate)):
            for name, patch in (("is_file", denied("is_file", binary)), ("3.14", unsearchable_on_3_14(binary))):
                with self.subTest(label=label, case=name):
                    with patch, self.assertRaises(PgsoError) as raised:
                        measure()
                    self.assert_could_not_read(raised.exception, f"could not read prebuilt benchmark {label}: ", binary)
        # Both binaries are there: the check passes, and the next one stops it.
        with self.assertRaisesRegex(PgsoError, "^microbenchmark measurement requires Hyperfine: ui_activity$"):
            measure()
        candidate.unlink()
        with self.assertRaises(PgsoError) as raised:
            measure()
        self.assertEqual(f"prebuilt benchmark candidate is missing: {candidate}", str(raised.exception))

    # The deep review of #4938, FOLLOW-UP 3: the removal checked a link's
    # target before it checked for the link, so a link to a target in a
    # locked folder failed and stayed.

    def test_a_training_binary_link_is_removed_without_reading_its_target(self) -> None:
        import os

        canonical = self.reset_canonical_folder(None)
        target = self.root / "locked" / "fx"
        target.parent.mkdir()
        target.write_bytes(b"target")
        real_stat = pathlib.Path.stat

        def stat(path, *args, follow_symlinks=True, **kwargs):
            # A target in a locked folder: the link itself can be read.
            if path == canonical and follow_symlinks:
                raise PermissionError(13, "Permission denied", str(path))
            return real_stat(path, *args, follow_symlinks=follow_symlinks, **kwargs)

        canonical.symlink_to(target)
        with self.subTest(case="a target that cannot be read"):
            with mock.patch.object(pathlib.Path, "stat", stat):
                corpus._restore_canonical_binary(canonical, None, None)
            self.assertFalse(canonical.is_symlink())
            self.assertEqual(b"target", target.read_bytes())
        canonical.unlink(missing_ok=True)
        canonical.symlink_to(target)
        target.parent.chmod(0)
        try:
            if mode_holds(lambda: os.stat(canonical)):
                with self.subTest(case="a link into a real mode 000 folder"):
                    corpus._restore_canonical_binary(canonical, None, None)
                    self.assertFalse(canonical.is_symlink())
        finally:
            target.parent.chmod(0o755)
        canonical.unlink(missing_ok=True)
        canonical.write_bytes(b"training")
        corpus._restore_canonical_binary(canonical, None, None)
        self.assertFalse(canonical.exists())

    # The deep review of #4938, FOLLOW-UP 4: the hashes of the startup copy
    # had no handler.

    def test_a_startup_copy_that_cannot_be_hashed(self) -> None:
        from scripts.pgso import qualify

        binary = self.root / "control" / "fx"
        binary.parent.mkdir()
        binary.write_bytes(b"binary")
        binary.chmod(0o755)
        directory = self.root / "binaries" / "control"
        copy = directory / "fx"
        real_hash = qualify.sha256_file
        for side, refused in (("copy", copy), ("binary", binary)):

            def hash_refused(path, refused=refused):
                if path == refused:
                    raise PermissionError(13, "Permission denied", str(path))
                return real_hash(path)

            with self.subTest(side=side):
                with mock.patch.object(qualify, "sha256_file", hash_refused), self.assertRaises(PgsoError) as raised:
                    qualify._fresh_copy(binary, directory)
                self.assertEqual(f"could not read startup {side}: {refused}: Permission denied", str(raised.exception))
        real_copy = qualify.copy_executable

        def copy_then_lock(source, destination, read_what, write_what):
            # The copy keeps a mode that does not let its owner read it, as a
            # copy of another user's binary can.
            real_copy(source, destination, read_what, write_what)
            destination.chmod(0o311)

        copy.unlink(missing_ok=True)
        with mock.patch.object(qualify, "copy_executable", copy_then_lock):
            try:
                if mode_holds(lambda: (copy_then_lock(binary, copy, "", ""), copy.open("rb").close())):
                    with self.subTest(side="a real mode 311 copy"):
                        with self.assertRaises(PgsoError) as raised:
                            qualify._fresh_copy(binary, directory)
                        self.assertEqual(f"could not read startup copy: {copy}: Permission denied", str(raised.exception))
            finally:
                copy.chmod(0o755)
        self.assertEqual(copy, qualify._fresh_copy(binary, directory))

    # The deep review of #4948, FOLLOW-UP 1: copy_executable set the mode
    # with shutil.copymode from the source's path after the copy. A source
    # gone by then was "could not write", and a refused mode left a copy that
    # could not run.

    @staticmethod
    def mode_of(path: pathlib.Path) -> int:
        import stat

        return stat.S_IMODE(path.stat().st_mode)

    def test_copy_executable_gives_the_copy_the_mode_of_the_bytes_it_read(self) -> None:
        import builtins
        import os

        from scripts.pgso import model

        source = self.root / "tool"
        source.write_bytes(b"#!/bin/sh\n")
        source.chmod(0o750)
        destination = self.root / "copy"
        with self.subTest(case="the source's mode"):
            model.copy_executable(source, destination, "the tool", "the copy")
            self.assertEqual((0o750, b"#!/bin/sh\n"), (self.mode_of(destination), destination.read_bytes()))
        destination.unlink()
        real_open = builtins.open

        def open_then_remove(path, *args, **kwargs):
            file = real_open(path, *args, **kwargs)
            if is_target(path, source):
                source.unlink()
            return file

        with self.subTest(case="a source removed once it was opened"):
            with mock.patch.object(model, "open", open_then_remove, create=True):
                model.copy_executable(source, destination, "the tool", "the copy")
            self.assertFalse(source.exists())
            self.assertEqual((0o750, b"#!/bin/sh\n"), (self.mode_of(destination), destination.read_bytes()))
        # The deep review of #4956: with the destination already there, as
        # corpus's NamedTemporaryFile and qualify._fresh_copy over an older
        # copy leave it, the sameness check stated the source by its path,
        # and the copy failed with "could not write the copy: <source>: No
        # such file or directory".
        for name, copy in (
            ("copy_executable", lambda: model.copy_executable(source, destination, "the tool", "the copy")),
            ("copy_file", lambda: model.copy_file(source, destination, "the tool", "the copy")),
        ):
            with self.subTest(case=f"{name} over an older copy of a source removed once it was opened"):
                source.write_bytes(b"#!/bin/sh\n")
                source.chmod(0o750)
                destination.write_bytes(b"older copy")
                with mock.patch.object(model, "open", open_then_remove, create=True):
                    copy()
                self.assertFalse(source.exists())
                self.assertEqual(b"#!/bin/sh\n", destination.read_bytes())
                if name == "copy_executable":
                    self.assertEqual(0o750, self.mode_of(destination))
        source.write_bytes(b"#!/bin/sh\n")
        with self.subTest(case="a destination that cannot be checked"):
            with denied("stat", destination), self.assertRaises(PgsoError) as raised:
                model.copy_executable(source, destination, "the tool", "the copy")
            self.assertEqual(f"could not write the copy: {destination}: Permission denied", str(raised.exception))
        with self.subTest(case="a destination that is the source by a link"):
            link = self.root / "link"
            link.symlink_to(source)
            with self.assertRaises(PgsoError) as raised:
                model.copy_executable(source, link, "the tool", "the copy")
            self.assertEqual(f"the copy is the same file as the tool: {link}", str(raised.exception))
            self.assertEqual(b"#!/bin/sh\n", source.read_bytes())
        for path in (self.root / "missing" / "copy", source / "copy", self.root / "a\0b"):
            with self.subTest(case="a destination that is not there", path=str(path)):
                self.assertFalse(model._is_file_of(os.stat(source), path, lambda error: self.fail(f"not a write error: {error}")))

    def test_a_partial_copy_that_cannot_be_removed_keeps_the_copy_errors_notes(self) -> None:
        # FXC-3525: the error that names the partial copy was made from
        # str(error), so the copy error's notes were dropped.
        from scripts.pgso import model

        source = self.root / "tool"
        source.write_bytes(b"#!/bin/sh\n")
        destination = self.root / "copy"
        failed = PgsoError(f"could not write the copy: {destination}: No space left on device")
        failed.add_note("the disk had 0 bytes free")
        # The removal is refused, not mocked out, so the real cleanup still
        # closes the writer (the deep review of #5012: a ResourceWarning).
        opened = []

        def recorded_open(*args, **kwargs):
            stream = open(*args, **kwargs)
            opened.append(stream)
            return stream

        with mock.patch.object(model, "_copy_chunks", side_effect=failed), denied("unlink", destination), mock.patch.object(model, "open", recorded_open, create=True):
            with self.assertRaises(PgsoError) as raised:
                model.copy_file(source, destination, "the tool", "the copy")
        self.assertEqual(f"{failed}; the partial copy {destination} could not be removed", str(raised.exception))
        self.assertEqual(["the disk had 0 bytes free"], raised.exception.__notes__)
        self.assertTrue(destination.exists())
        self.assertEqual([True, True], [stream.closed for stream in opened])

    def test_copy_executable_removes_a_copy_whose_mode_cannot_be_set(self) -> None:
        from scripts.pgso import model

        source = self.root / "tool"
        source.write_bytes(b"#!/bin/sh\n")
        source.chmod(0o755)
        destination = self.root / "copy"

        def copy():
            model.copy_executable(source, destination, "the tool", "the copy")

        with self.subTest(case="a refused mode"):
            with refused_chmod(destination), self.assertRaises(PgsoError) as raised:
                copy()
            self.assertEqual(f"could not write the copy: {destination}: Permission denied", str(raised.exception))
            self.assertFalse(destination.exists())
        with self.subTest(case="a refused mode and a copy that cannot be removed"):
            with refused_chmod(destination), denied("unlink", destination), self.assertRaises(PgsoError) as raised:
                copy()
            self.assertEqual(
                f"could not write the copy: {destination}: Permission denied; the partial copy {destination} could not be removed",
                str(raised.exception),
            )
            self.assertTrue(destination.exists())
        destination.unlink(missing_ok=True)
        with self.subTest(case="a source whose mode cannot be read"):
            with mock.patch.object(model.os, "fstat", side_effect=OSError(5, "Input/output error")), self.assertRaises(PgsoError) as raised:
                copy()
            self.assertEqual(f"could not read the tool: {source}: Input/output error", str(raised.exception))
            self.assertFalse(destination.exists())

    def test_every_executable_copy_keeps_the_source_mode(self) -> None:
        # The callers of copy_executable that this test can reach: the
        # training binary and the startup copy. distributed's control binary
        # and aggregated candidate call the same function.
        from scripts.pgso import qualify

        loaded = corpus.load_corpus(self.corpus_repo(), repo_root=self.root)
        binary = self.root / "fx"
        binary.write_bytes(b"binary")
        binary.chmod(0o750)
        with corpus._installed_training_binary(loaded, binary) as canonical:
            self.assertEqual(0o750, self.mode_of(canonical))
        self.assertEqual(0o750, self.mode_of(qualify._fresh_copy(binary, self.root / "binaries")))

    # The #4954 gate: _fresh_directory still used a bare exists(), which is
    # False on Python 3.14 for a path in a folder without search permission.

    def test_a_distributed_output_directory_in_a_locked_folder(self) -> None:
        import os

        output = self.root / "locked" / "out"
        output.mkdir(parents=True)
        message = f"could not read output directory: {output}: Permission denied"
        for name, patch in (("stat", denied("stat", output)), ("3.14", unsearchable_on_3_14(output))):
            with self.subTest(case=name):
                with patch, self.assertRaises(PgsoError) as raised:
                    distributed._fresh_directory(output)
                self.assertEqual(message, str(raised.exception))
        output.parent.chmod(0)
        try:
            if mode_holds(lambda: os.stat(output)):
                with self.subTest(case="a real mode 000 folder"):
                    with self.assertRaises(PgsoError) as raised:
                        distributed._fresh_directory(output)
                    self.assertEqual(message, str(raised.exception))
        finally:
            output.parent.chmod(0o755)
        self.assertEqual(output, distributed._fresh_directory(output))
        self.assertEqual(self.root / "new", distributed._fresh_directory(self.root / "new"))
        (output / "kept").write_text("x", encoding="utf-8")
        file = self.root / "file"
        file.write_text("x", encoding="utf-8")
        for path, expected in ((output, f"output directory is not empty: {output}"), (file, f"output is not a directory: {file}")):
            with self.subTest(path=path.name), self.assertRaises(PgsoError) as raised:
                distributed._fresh_directory(path)
            self.assertEqual(expected, str(raised.exception))

    # The deep review of #4954: the hash of the aggregated candidate, right
    # after copy_executable gave it the source's mode, had no handler.

    def aggregate(self, source: pathlib.Path, output: pathlib.Path) -> pathlib.Path:
        """distributed.run_aggregate up to the copy of `source`, with every
        shard and the candidate manifest given, and a candidate hash that
        the copy never matches."""
        import argparse

        evidence = {
            "profile": {"sha256": "p" * 64, "supplements": {plan.selector: {} for plan in distributed.BENCHMARK_PLANS}},
            "training": {},
        }
        candidate = (mock.Mock(candidate_binary=source), evidence, object(), "h" * 64)
        arguments = argparse.Namespace(
            output_dir=output,
            corpus=self.root / "corpus.json",
            candidate_dir=self.root / "candidate",
            behavior_dir=self.root / "behavior",
            startup_dir=self.root / "startup",
            heavy_dir=self.root / "heavy",
        )
        with contextlib.ExitStack() as patches:
            patches.enter_context(mock.patch.object(distributed, "load_corpus", return_value=mock.Mock(candidate_scenarios=())))
            patches.enter_context(mock.patch.object(distributed, "_load_candidate", return_value=candidate))
            patches.enter_context(mock.patch.object(distributed, "_load_documents", return_value=()))
            patches.enter_context(mock.patch.object(distributed, "aggregate_scenario_shards", return_value={}))
            patches.enter_context(mock.patch.object(distributed, "aggregate_measurement_shards", return_value={}))
            return distributed.run_aggregate(arguments)

    def test_an_aggregated_candidate_that_cannot_be_hashed(self) -> None:
        import builtins
        import os

        from scripts.pgso import model

        source = self.root / "fx"
        source.write_bytes(b"candidate")
        source.chmod(0o755)
        outputs = iter(self.root / f"aggregate-{index}" for index in range(10))
        real_sha256 = model.sha256_file

        def refused_sha256(path):
            if path.name == "fx" and path.parent.name == "candidate":
                raise PermissionError(13, "Permission denied", str(path))
            return real_sha256(path)

        with self.subTest(case="a refused read"):
            output = next(outputs)
            destination = output / "candidate" / "fx"
            with mock.patch.object(model, "sha256_file", refused_sha256), mock.patch.object(distributed, "sha256_file", refused_sha256):
                with self.assertRaises(PgsoError) as raised:
                    self.aggregate(source, output)
            self.assertEqual(f"could not read aggregated candidate binary: {destination}: Permission denied", str(raised.exception))
        probe = self.root / "probe"
        probe.write_bytes(b"x")
        probe.chmod(0o311)
        if mode_holds(lambda: probe.open("rb").close()):
            # The source loses its read bit once it is open, so the copy
            # gets mode 0311 from it and cannot be read back.
            real_open = builtins.open

            def open_then_lock(path, *args, **kwargs):
                file = real_open(path, *args, **kwargs)
                if is_target(path, source):
                    os.chmod(source, 0o311)
                return file

            with self.subTest(case="a real mode 0311 copy"):
                output = next(outputs)
                destination = output / "candidate" / "fx"
                try:
                    with mock.patch.object(model, "open", open_then_lock, create=True), self.assertRaises(PgsoError) as raised:
                        self.aggregate(source, output)
                finally:
                    source.chmod(0o755)
                self.assertEqual(f"could not read aggregated candidate binary: {destination}: Permission denied", str(raised.exception))
                self.assertEqual(0o311, self.mode_of(destination))
        with self.subTest(case="a copy that can be read"):
            with self.assertRaises(PgsoError) as raised:
                self.aggregate(source, next(outputs))
            self.assertEqual("aggregated candidate hash changed during copy", str(raised.exception))

    # The deep review of #4956, FOLLOW-UP 2: addon.fresh_output and
    # PipelinePaths.create still used a bare exists(), which is False on
    # Python 3.14 for a path in a folder without search permission.

    def test_addon_and_pipeline_output_directories_in_a_locked_folder(self) -> None:
        import os

        from scripts.pgso import addon

        cases = (
            ("addon", addon.fresh_output, "could not read output directory: ", "output directory is not empty: "),
            ("pipeline", pipeline.PipelinePaths.create, "could not read pipeline output directory: ", "pipeline output directory is not empty: "),
        )
        for name, fresh, could_not_read, not_empty in cases:
            output = self.root / name / "locked" / "out"
            output.mkdir(parents=True)
            message = f"{could_not_read}{output}: Permission denied"
            for case, patch in (("stat", lambda: denied("stat", output)), ("3.14", lambda: unsearchable_on_3_14(output))):
                with self.subTest(command=name, case=case):
                    with patch(), self.assertRaises(PgsoError) as raised:
                        fresh(output)
                    self.assertEqual(message, str(raised.exception))
            output.parent.chmod(0)
            try:
                if mode_holds(lambda: os.stat(output)):
                    with self.subTest(command=name, case="a real mode 000 folder"):
                        with self.assertRaises(PgsoError) as raised:
                            fresh(output)
                        self.assertEqual(message, str(raised.exception))
            finally:
                output.parent.chmod(0o755)
            with self.subTest(command=name, case="the messages that stay"):
                plain = self.root / name / "plain"
                plain.mkdir()
                fresh(plain)
                fresh(self.root / name / "new")
                with self.assertRaises(PgsoError) as raised:
                    fresh(plain)
                self.assertEqual(f"{not_empty}{plain}", str(raised.exception))

    # The #4958 gate: run_candidate's sizes were a bare stat() right after
    # the named hash.

    def test_a_candidate_artifact_whose_size_cannot_be_read(self) -> None:
        import hashlib
        import inspect

        from scripts.pgso import model

        artifact = self.root / "fx"
        artifact.write_bytes(b"binary")
        self.assertEqual(
            {"sha256": hashlib.sha256(b"binary").hexdigest(), "size_bytes": 6},
            model.hash_and_size(artifact, "candidate control binary"),
        )
        with denied("stat", artifact), self.assertRaises(PgsoError) as raised:
            model.hash_and_size(artifact, "candidate control binary")
        self.assertEqual(f"could not read candidate control binary: {artifact}: Permission denied", str(raised.exception))
        source = inspect.getsource(distributed.run_candidate)
        self.assertNotIn(".stat().st_size", source)
        self.assertEqual(2, source.count("hash_and_size("))
        # The deep review of #4965 and FXC-3521: run_candidate's read of the
        # profile-use IR and its folder for the control binary were bare too.
        self.assertNotIn(".read_text(", source)
        self.assertNotIn(".mkdir(", source)
        self.assertIn('read_text(paths.profile_use_ir, "production profile-use IR"', source)
        self.assertIn('make_folder(paths.control_binary.parent, "candidate control binary folder")', source)

    def test_a_symlink_loop_is_a_named_error(self) -> None:
        # FXC-3521 and FXC-3508: Path.resolve() raises RuntimeError for a
        # symlink loop on Python 3.12, and it reached the caller as a
        # traceback. 3.13 and later return the path, and the next check
        # names the loop.
        from scripts.pgso import addon

        loop = self.root / "loop"
        loop.symlink_to(loop)
        real_resolve = pathlib.Path.resolve

        def looping(path, *args, **kwargs):
            if path == loop:
                raise RuntimeError(f"Symlink loop from {str(path)!r}")
            return real_resolve(path, *args, **kwargs)

        for prefix, run in (
            ("could not read output directory: ", lambda: addon.fresh_output(loop)),
            ("could not read scenario cwd: ", lambda: corpus._resolve_cwd(self.root, "loop")),
        ):
            with self.subTest(prefix=prefix, case="3.12"):
                with mock.patch.object(pathlib.Path, "resolve", looping), self.assertRaises(PgsoError) as raised:
                    run()
                self.assertEqual(f"{prefix}{loop}: symlink loop", str(raised.exception))
            with self.subTest(prefix=prefix, case="a real loop"):
                with self.assertRaises(PgsoError) as raised:
                    run()
                self.assertTrue(str(raised.exception).startswith(f"{prefix}{loop}: "), str(raised.exception))
                self.assertNotIn("\n", str(raised.exception))

    # FXC-3521: the folders, writes and moves that were a raw OSError.

    def test_a_folder_or_text_that_cannot_be_made_or_written_is_named(self) -> None:
        from scripts.pgso import model

        blocker = self.root / "file"
        blocker.write_text("x", encoding="utf-8")
        folder = blocker / "logs"
        with self.assertRaises(PgsoError) as raised:
            model.make_folder(folder, "corpus log folder")
        self.assertEqual(f"could not create corpus log folder: {folder}: Not a directory", str(raised.exception))
        made = self.root / "a" / "b"
        model.make_folder(made, "corpus log folder")
        model.make_folder(made, "corpus log folder")
        self.assertTrue(made.is_dir())
        target = self.root / "out.txt"
        target.mkdir()
        with self.assertRaises(PgsoError) as raised:
            model.write_text(target, "x", "profile supplement")
        self.assertEqual(f"could not write profile supplement: {target}: Is a directory", str(raised.exception))
        with denied("read_text", blocker), self.assertRaises(PgsoError) as raised:
            model.read_text(blocker, "candidate layout")
        self.assertEqual(f"could not read candidate layout: {blocker}: Permission denied", str(raised.exception))

    # The deep review of #4971, FOLLOW-UP 1: the bare Path.resolve() calls
    # left, each a RuntimeError traceback on Python 3.12 for a symlink loop.

    KEPT_RESOLVES = {
        # model.resolved itself. The deep review of #5043, FOLLOW-UP 3:
        # repository_copy's root and the linker map's objects now go through
        # it too.
        ("model.py", "resolved", "path.resolve()"),
    }

    @staticmethod
    def own_file_path(tree):
        """A test of whether an AST node is `Path(__file__)`: a call of
        pathlib.Path, by any name the imports of `tree` bind to it (`import
        pathlib [as p]` and `p.Path`, or `from pathlib import Path [as P]`),
        with `__file__` as its only argument. That names the module's own
        file, which Python has just read, so its resolve() cannot loop."""
        import ast

        modules: set[str] = set()
        classes: set[str] = set()
        for node in ast.walk(tree):
            if isinstance(node, ast.Import):
                modules.update(alias.asname or alias.name for alias in node.names if alias.name == "pathlib")
            elif isinstance(node, ast.ImportFrom) and node.module == "pathlib" and not node.level:
                classes.update(alias.asname or alias.name for alias in node.names if alias.name == "Path")

        def test(node) -> bool:
            if not (isinstance(node, ast.Call) and not node.keywords and len(node.args) == 1):
                return False
            argument, function = node.args[0], node.func
            if not (isinstance(argument, ast.Name) and argument.id == "__file__"):
                return False
            if isinstance(function, ast.Name):
                return function.id in classes
            return (
                isinstance(function, ast.Attribute) and function.attr == "Path"
                and isinstance(function.value, ast.Name) and function.value.id in modules
            )

        return test

    @classmethod
    def bare_resolves(cls) -> set[tuple[str, str, str]]:
        """Each Path.resolve() call in scripts/pgso outside the tests, as
        (file, enclosing function, call), but those of __file__."""
        import ast

        found = set()
        for module in sorted(pathlib.Path(pgso_main.__file__).parent.glob("*.py")):
            tree = ast.parse(module.read_text(encoding="utf-8"))
            own_file = cls.own_file_path(tree)
            for function in [None, *[node for node in ast.walk(tree) if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef))]]:
                body = tree if function is None else function
                for node in ast.walk(body):
                    if not (isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute) and node.func.attr == "resolve" and not node.args):
                        continue
                    if own_file(node.func.value):
                        continue
                    found.add((module.name, "<module>" if function is None else function.name, ast.unparse(node)))
        # A call inside a function is also seen at module level; keep the
        # innermost name.
        inner = {(module, call) for module, function, call in found if function != "<module>"}
        return {item for item in found if item[1] != "<module>" or (item[0], item[2]) not in inner}

    def test_every_resolve_of_a_user_path_names_a_symlink_loop(self) -> None:
        self.assertEqual(set(), self.bare_resolves() - self.KEPT_RESOLVES)

    def test_a_symlink_loop_at_each_entry_point_is_a_named_error(self) -> None:
        import shutil

        from scripts.pgso import addon, macos, model

        loop = self.root / "loop"
        loop.symlink_to(loop)
        real_resolve = pathlib.Path.resolve

        def looping_at(target: pathlib.Path):
            def resolve(path, *args, **kwargs):
                if path == target:
                    raise RuntimeError(f"Symlink loop from {str(path)!r}")
                return real_resolve(path, *args, **kwargs)

            return resolve

        def link_map(listed: pathlib.Path) -> str:
            return f"# Object files:\n[  0] {listed}\n# Sections:\n0x100 0x10 __TEXT __text\n# Symbols:\n"

        looping = looping_at(loop)
        manifest = self.corpus_repo()
        binary = self.root / "fx"
        binary.write_bytes(b"binary")
        loaded = corpus.load_corpus(manifest, repo_root=self.root)
        cases = (
            ("output directory", lambda: pgso_main.ensure_fresh_output(loop)),
            ("PGSO output directory", lambda: pgso_main.load_read_only_manifest(loop)),
            ("corpus manifest", lambda: corpus.load_corpus(loop)),
            ("repository root", lambda: corpus.load_corpus(manifest, repo_root=loop)),
            ("output directory", lambda: distributed._fresh_directory(loop)),
            ("pipeline output directory", lambda: pipeline.PipelinePaths.open(loop)),
            ("pipeline output directory", lambda: pipeline.PipelinePaths.create(loop)),
            ("LLVM bin folder", lambda: addon.Tools.discover("zig", str(loop))),
            ("repository root", lambda: repository_copy.repository_copy(loop, "test", {}).__enter__()),
            ("candidate object", lambda: macos.validate_temporal_link_map(link_map(binary), loop, ())),
            ("linker map object", lambda: macos.validate_temporal_link_map(link_map(loop), binary, ())),
        )
        for what, run in cases:
            with self.subTest(what=what, case="3.12"):
                with mock.patch.object(pathlib.Path, "resolve", looping), self.assertRaises(PgsoError) as raised:
                    run()
                self.assertEqual(f"could not read {what}: {loop}: symlink loop", str(raised.exception))
        with self.subTest(what="training binary", case="3.12"):
            with mock.patch.object(pathlib.Path, "resolve", looping_at(binary)), self.assertRaises(PgsoError) as raised:
                with corpus._installed_training_binary(loaded, binary):
                    self.fail("the binary must not be installed")
            self.assertEqual(f"could not read training binary: {binary}: symlink loop", str(raised.exception))
        with self.subTest(what="an executable that which() found", case="3.12"):
            with mock.patch.object(model.shutil, "which", return_value=str(loop)), mock.patch.object(pathlib.Path, "resolve", looping):
                with self.assertRaises(PgsoError) as raised:
                    model.resolve_executable("clang", "LLVM tool", "clang")
            self.assertEqual(f"could not read LLVM tool: clang: {loop}: symlink loop", str(raised.exception))
        # A real loop: Python 3.12 names it here; 3.13 and later return the
        # path, and the next check of it names the loop.
        for what, run in cases[:5]:
            with self.subTest(what=what, case="a real loop"):
                with self.assertRaises(PgsoError) as raised:
                    run()
                self.assertTrue(str(raised.exception).startswith("could not read "), str(raised.exception))
                self.assertIn(str(loop), str(raised.exception))
        with self.subTest(what="repository root", case="a real loop"):
            # 3.12 names the loop at the resolve; 3.13 and later at the
            # status read that follows.
            with self.assertRaises(PgsoError) as raised:
                repository_copy.repository_copy(loop, "test", {}).__enter__()
            self.assertTrue(str(raised.exception).startswith("could not read "), str(raised.exception))
        shutil.rmtree(self.root / "zig-out", ignore_errors=True)

    # The deep review of #4971, FOLLOW-UP 2: the adjacent folders, removals,
    # hashes, sizes and writes that were a raw OSError.

    ITEM_5_FUNCTIONS = {
        "corpus.py": ("run_behavior_corpus", "_reset_failed_tmux_e2e_attempt"),
        "distributed.py": ("run_training_shard",),
        "pipeline.py": ("validate_candidate_size", "verify_candidate"),
        "addon.py": ("train", "build_candidate", "measure", "write_manifest", "build"),
    }

    @staticmethod
    def bare_file_calls(source: str, names: tuple[str, ...]) -> list[str]:
        """Each Path mkdir, unlink, write_text, each sha256_file and each
        stat().st_size in the functions `names` of `source` that no handler
        of OSError guards. model's make_folder, write_text and read_sha256
        name their own errors."""
        import ast

        def catches_os_error(handler: ast.ExceptHandler) -> bool:
            kinds = handler.type.elts if isinstance(handler.type, ast.Tuple) else [handler.type]
            return any(isinstance(kind, ast.Name) and kind.id in ("OSError", "Exception", "BaseException") for kind in kinds)

        found: list[str] = []

        def visit(node: ast.AST, guarded: bool) -> None:
            if isinstance(node, ast.Try):
                handles = any(catches_os_error(handler) for handler in node.handlers)
                for child in node.body:
                    visit(child, guarded or handles)
                for child in (*node.handlers, *node.orelse, *node.finalbody):
                    visit(child, guarded)
                return
            if not guarded:
                if isinstance(node, ast.Call):
                    method = isinstance(node.func, ast.Attribute) and node.func.attr in ("mkdir", "unlink", "write_text")
                    if method or (isinstance(node.func, ast.Name) and node.func.id == "sha256_file"):
                        found.append(ast.unparse(node))
                if isinstance(node, ast.Attribute) and node.attr == "st_size" and isinstance(node.value, ast.Call):
                    found.append(ast.unparse(node))
            for child in ast.iter_child_nodes(node):
                visit(child, guarded)

        for node in ast.parse(source).body:
            if isinstance(node, ast.FunctionDef) and node.name in names:
                visit(node, False)
        return found

    def test_the_adjacent_file_sites_are_named(self) -> None:
        folder = pathlib.Path(pgso_main.__file__).parent
        for module, names in self.ITEM_5_FUNCTIONS.items():
            with self.subTest(module=module):
                self.assertEqual([], self.bare_file_calls((folder / module).read_text(encoding="utf-8"), names))

    # The deep review of #5012, FOLLOW-UP 3: the remaining bare file calls in
    # these modules were a raw OSError, now each names its file.

    @classmethod
    def bare_file_calls_in(cls, source: str) -> list[str]:
        """Each Path mkdir, unlink, read_text, read_bytes, write_text,
        write_bytes, open, rename and is_symlink, each Path.replace(target),
        each Path.resolve(), each open(), os.replace(), os.rename() and
        os.symlink(), each sha256_file and each stat().st_size anywhere in
        `source` that no handler of OSError around it in its own function
        guards, as `<function>: <call>`. A `with contextlib.suppress(OSError)`
        item counts as such a handler for the items after it and the body,
        not for the items before it. Each Path is_file(), is_dir() and
        exists() counts even inside a handler: on 3.14 they say False for a
        path in a folder that cannot be searched, and raise nothing, so a
        handler cannot name it (model.checked_is_file does). Each glob() and
        rglob() counts even inside a handler too: they give no names for a
        folder they cannot list, and raise nothing (model.matching_names
        and raw_profiles_under do). PipelinePaths.open opens no file. A
        replace with one positional argument and no keywords is
        Path.replace: str.replace takes two or three, and dataclasses.replace
        takes keywords. `Path(__file__).resolve()` (own_file_path) names
        the module's own file, which Python has just read."""
        import ast

        methods = ("mkdir", "unlink", "read_text", "read_bytes", "write_text", "write_bytes", "open", "rename", "is_symlink")
        tree = ast.parse(source)
        own_file = cls.own_file_path(tree)

        def is_file_call(call: ast.Call) -> bool:
            function = call.func
            if isinstance(function, ast.Name):
                return function.id in ("sha256_file", "open")
            if not isinstance(function, ast.Attribute):
                return False
            receiver = function.value
            if isinstance(receiver, ast.Name) and receiver.id == "os":
                return function.attr in ("replace", "rename", "symlink")
            if isinstance(receiver, ast.Name) and receiver.id in ("PipelinePaths", "dataclasses"):
                return False
            if function.attr == "replace":
                return len(call.args) == 1 and not call.keywords
            if function.attr == "resolve":
                return not call.args and not own_file(receiver)
            return function.attr in methods

        catching = ("OSError", "PermissionError", "Exception", "BaseException")

        def catches_os_error(handler: ast.ExceptHandler) -> bool:
            if handler.type is None:
                return True
            kinds = handler.type.elts if isinstance(handler.type, ast.Tuple) else [handler.type]
            return any(isinstance(kind, ast.Name) and kind.id in catching for kind in kinds)

        def suppresses_os_error(item: ast.withitem) -> bool:
            call = item.context_expr
            if not isinstance(call, ast.Call):
                return False
            function = call.func
            named = (
                isinstance(function, ast.Attribute) and function.attr == "suppress"
                and isinstance(function.value, ast.Name) and function.value.id == "contextlib"
            ) or (isinstance(function, ast.Name) and function.id == "suppress")
            return named and any(isinstance(kind, ast.Name) and kind.id in catching for kind in call.args)

        checks = ("is_file", "is_dir", "exists")
        listings = ("glob", "rglob")
        found: list[str] = []

        def visit(node: ast.AST, guarded: bool, function: str) -> None:
            if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
                for child in node.body:
                    visit(child, False, node.name)
                return
            if isinstance(node, ast.Try):
                handles = any(catches_os_error(handler) for handler in node.handlers)
                for child in node.body:
                    visit(child, guarded or handles, function)
                for child in (*node.handlers, *node.orelse, *node.finalbody):
                    visit(child, guarded, function)
                return
            if isinstance(node, (ast.With, ast.AsyncWith)):
                # The items run in order, so a suppress guards only what comes
                # after it.
                inner = guarded
                for item in node.items:
                    visit(item.context_expr, inner, function)
                    if item.optional_vars is not None:
                        visit(item.optional_vars, inner, function)
                    if suppresses_os_error(item):
                        inner = True
                for child in node.body:
                    visit(child, inner, function)
                return
            if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute) and node.func.attr in checks and not node.args:
                found.append(f"{function}: {ast.unparse(node)}")
            if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute) and node.func.attr in listings:
                found.append(f"{function}: {ast.unparse(node)}")
            if not guarded:
                if isinstance(node, ast.Call) and is_file_call(node):
                    found.append(f"{function}: {ast.unparse(node)}")
                if isinstance(node, ast.Attribute) and node.attr == "st_size" and isinstance(node.value, ast.Call):
                    found.append(f"{function}: {ast.unparse(node)}")
            for child in ast.iter_child_nodes(node):
                visit(child, guarded, function)

        for node in tree.body:
            visit(node, False, "<module>")
        return found

    def test_the_scan_finds_each_kind_of_bare_file_call(self) -> None:
        source = "\n".join([
            "import pathlib",
            "def f(path, other):",
            "    path.open('rb')",
            "    path.rename(other)",
            "    os.replace(path, other)",
            "    open(path)",
            "    PipelinePaths.open(path)",
            "    'a'.replace('a', 'b')",
            "    'a'.replace('a', 'b', 1)",
            "    path.replace(other)",
            "    dataclasses.replace(paths, root=other)",
            "    paths.replace(root=other)",
            "    os.symlink(path, other)",
            "    path.resolve()",
            "    pathlib.Path(__file__).resolve()",
            "    try:",
            "        path.open('rb')",
            "    except OSError:",
            "        pass",
            "    with contextlib.suppress(OSError):",
            "        path.unlink()",
            "    with contextlib.suppress(ValueError):",
            "        path.read_text()",
            "    path.is_symlink()",
        ])
        self.assertEqual(
            [
                "f: path.open('rb')", "f: path.rename(other)", "f: os.replace(path, other)", "f: open(path)",
                "f: path.replace(other)", "f: os.symlink(path, other)", "f: path.resolve()", "f: path.read_text()",
                "f: path.is_symlink()",
            ],
            self.bare_file_calls_in(source),
        )

    def test_the_scan_reads_with_items_in_order_and_path_checks_everywhere(self) -> None:
        # The deep review of #5081, FOLLOW-UP 3: a file call in a `with` item
        # before contextlib.suppress(OSError) was skipped. FOLLOW-UP 2: a bare
        # is_file() inside an OSError handler still said "missing" on 3.14.
        for body, wanted in (
            ("with open(path), contextlib.suppress(OSError):\n        pass", ["f: open(path)"]),
            ("with path.open('rb') as stream, contextlib.suppress(OSError):\n        path.unlink()", ["f: path.open('rb')"]),
            ("with contextlib.suppress(OSError), open(path):\n        path.unlink()", []),
            ("with contextlib.suppress(OSError):\n        path.unlink()", []),
            ("with open(path):\n        path.unlink()", ["f: open(path)", "f: path.unlink()"]),
            ("with contextlib.suppress(ValueError), open(path):\n        pass", ["f: open(path)"]),
            ("try:\n        found = path.is_file()\n    except OSError:\n        pass", ["f: path.is_file()"]),
            ("with contextlib.suppress(OSError):\n        path.is_dir()", ["f: path.is_dir()"]),
            ("path.exists()", ["f: path.exists()"]),
            ("os.path.exists(path)", []),
            ("checked_is_file(path)", []),
        ):
            with self.subTest(body=body):
                self.assertEqual(wanted, self.bare_file_calls_in(f"def f(path):\n    {body}\n"))

    def test_the_scan_finds_each_glob_also_inside_a_handler(self) -> None:
        # The deep review of #5154, FOLLOW-UP 1: the stale-profile cleanup's
        # probe_dir.glob(...) gave no names for a folder it could not list,
        # so the old profiles stayed and the probe ran before the error.
        for body, wanted in (
            ("for stale in path.glob('a-*.profraw'):\n        pass", ["f: path.glob('a-*.profraw')"]),
            ("found = sorted(path.rglob('*.profraw'))", ["f: path.rglob('*.profraw')"]),
            ("try:\n        found = list(path.glob('*'))\n    except OSError:\n        pass", ["f: path.glob('*')"]),
            ("with contextlib.suppress(OSError):\n        path.rglob('*')", ["f: path.rglob('*')"]),
            ("glob.glob(pattern)", ["f: glob.glob(pattern)"]),
            ("matching_names(path, 'a-*.profraw')", []),
            ("raw_profiles_under(path, 'raw profile folder')", []),
            ("fnmatch.fnmatchcase(name, 'a-*')", []),
        ):
            with self.subTest(body=body):
                self.assertEqual(wanted, self.bare_file_calls_in(f"def f(path, name, pattern):\n    {body}\n"))

    def test_the_scan_knows_the_modules_own_file_by_its_meaning(self) -> None:
        # The #5081 gate: only the text `pathlib.Path(__file__)` was taken
        # as the module's own file, so `from pathlib import Path` and
        # `Path(__file__).resolve()` was flagged.
        import ast

        for imports, call, own in (
            ("import pathlib", "pathlib.Path(__file__).resolve()", True),
            ("from pathlib import Path", "Path(__file__).resolve()", True),
            ("from pathlib import Path as P", "P(__file__).resolve()", True),
            ("import pathlib as pl", "pl.Path(__file__).resolve()", True),
            ("from pathlib import Path", "Path(other).resolve()", False),
            ("from pathlib import Path", "Path(__file__, 'x').resolve()", False),
            ("from pathlib import Path", "Path(__file__).parent.resolve()", False),
            ("import pathlib", "Path(__file__).resolve()", False),
            ("from other import Path", "Path(__file__).resolve()", False),
            ("from pathlib import PurePath as Path", "Path(__file__).resolve()", False),
        ):
            source = f"{imports}\ndef f(other):\n    {call}\n"
            with self.subTest(imports=imports, call=call):
                self.assertEqual([] if own else [f"f: {call}"], self.bare_file_calls_in(source))
                tree = ast.parse(source)
                resolve = next(node for node in ast.walk(tree) if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute) and node.func.attr == "resolve")
                self.assertEqual(own, self.own_file_path(tree)(resolve.func.value))

    # The bare is_symlink() calls that stay, with why each cannot give a raw
    # OSError to the user.
    KEPT_LINK_CHECKS = {
        # Its parent is /tmp, checked on the line before.
        ("corpus.py", "_cleanup_tmux: tmux_dir.is_symlink()"),
        # Their only caller, _artifact_document_paths, names any OSError:
        # "could not read shard artifacts under <root>: ...".
        ("distributed.py", "_root_document: direct.is_symlink()"),
        ("distributed.py", "_artifact_documents_under: entry.is_symlink()"),
        ("distributed.py", "_artifact_documents_under: directory.is_symlink()"),
    }
    # The bare is_file(), is_dir() and exists() calls that stay. Each comes
    # right after present(path), whose stat of the same path worked, so the
    # check cannot meet a folder that cannot be searched.
    KEPT_PATH_CHECKS = {
        ("__main__.py", "ensure_fresh_output: path.is_dir()"),
        ("addon.py", "fresh_output: path.is_dir()"),
        ("distributed.py", "_fresh_directory: path.is_dir()"),
    }

    def test_no_bare_file_call_is_left_in_the_reviewed_modules(self) -> None:
        # Every PGSO module but model.py, which holds the raw calls that its
        # named helpers wrap. ir_size.py and ir_merge_similar.py run by their
        # paths; their own handlers name each file, and main prints one
        # escaped line.
        folder = pathlib.Path(pgso_main.__file__).parent
        modules = sorted(path.name for path in folder.glob("*.py") if path.name != "model.py")
        for expected in ("__main__.py", "toolchain.py", "unit_tests.py", "platforms.py", "profile_supplement.py", "repository_copy.py"):
            self.assertIn(expected, modules)
        allowed = self.KEPT_LINK_CHECKS | self.KEPT_PATH_CHECKS
        kept = set()
        for module in modules:
            with self.subTest(module=module):
                found = self.bare_file_calls_in((folder / module).read_text(encoding="utf-8"))
                kept.update((module, call) for call in found if (module, call) in allowed)
                self.assertEqual([], [call for call in found if (module, call) not in allowed])
        # Each kept call is still there, so the list cannot go stale.
        self.assertEqual(allowed, kept)

    def refused_and_locked(self, path: pathlib.Path):
        """The ways `path` cannot be read, each as a name and a function that
        makes its context: an open refused as for mode 000, then, where the
        mode holds for this user, real mode 000."""
        yield "refused open", lambda: denied("open", path)
        path.chmod(0)
        try:
            if mode_holds(path.read_bytes):
                yield "mode 000", contextlib.nullcontext
        finally:
            path.chmod(0o644)

    def test_the_stream_helpers_name_each_failure(self) -> None:
        # The deep review of #5022, FOLLOW-UP 2: header reads, line reads and
        # moves of the sibling modules were a raw OSError.
        from scripts.pgso import model

        file = self.root / "file.bc"
        file.write_bytes(b"BC\xc0\xde and more\nsecond line\n")
        self.assertEqual(b"BC\xc0\xde", model.read_start(file, 4, "the bitcode"))
        self.assertEqual(["BC\ufffd\ufffd and more\n", "second line\n"], list(model.text_lines(file, "the IR", errors="replace")))
        for case, refusal in self.refused_and_locked(file):
            with self.subTest(case=case, helper="read_start"):
                with refusal(), self.assertRaises(PgsoError) as raised:
                    model.read_start(file, 4, "the bitcode")
                self.assertEqual(f"could not read the bitcode: {file}: Permission denied", str(raised.exception))
            with self.subTest(case=case, helper="text_lines"):
                with refusal(), self.assertRaises(PgsoError) as raised:
                    list(model.text_lines(file, "the IR"))
                self.assertEqual(f"could not read the IR: {file}: Permission denied", str(raised.exception))
        with self.subTest(helper="move_file"):
            taken = self.root / "taken"
            taken.mkdir()
            (taken / "kept").write_text("x", encoding="utf-8")
            with self.assertRaises(PgsoError) as raised:
                model.move_file(file, taken, "the output")
            self.assertRegex(str(raised.exception), rf"^could not write the output: {taken}: {file}: (Is a directory|Directory not empty|File exists)$")
            model.move_file(file, self.root / "moved.bc", "the output")
            self.assertEqual(b"BC", (self.root / "moved.bc").read_bytes()[:2])

    def test_a_left_temporary_is_noted_only_when_it_is_there(self) -> None:
        from scripts.pgso import model

        left = self.root / "left.tmp"
        for case, made in (("made and kept", True), ("never made", False)):
            with self.subTest(case=case):
                if made:
                    left.write_text("partial", encoding="utf-8")
                error = PgsoError("the step failed")
                with denied("unlink", left):
                    model.remove_left_file(left, "merged profile", error)
                notes = getattr(error, "__notes__", [])
                self.assertEqual([f"the temporary merged profile {left} could not be removed"] if made else [], notes)
                left.unlink(missing_ok=True)
        with self.subTest(case="removed"):
            left.write_text("partial", encoding="utf-8")
            error = PgsoError("the step failed")
            model.remove_left_file(left, "merged profile", error)
            self.assertFalse(left.exists())
            self.assertEqual([], getattr(error, "__notes__", []))

    def test_a_made_temporary_is_noted_in_a_folder_that_cannot_be_searched(self) -> None:
        # PR #5039's gate case c6: lexists cannot see a file in a folder that
        # lost its search permission, so a file the step made got no note.
        import os

        from scripts.pgso import model

        folder = self.root / "locked"
        folder.mkdir()
        left = folder / "left.tmp"
        note = f"the temporary merged profile {left} could not be removed"
        with self.subTest(case="refused, not to be seen"):
            for made in (False, True):
                left.write_text("partial", encoding="utf-8")
                error = PgsoError("the step failed")
                with denied("unlink", left), mock.patch.object(os.path, "lexists", return_value=False):
                    model.remove_left_file(left, "merged profile", error, made=made)
                self.assertEqual([note] if made else [], getattr(error, "__notes__", []), f"made={made}")
        for mode in (0o000, 0o444):
            left.write_text("partial", encoding="utf-8")
            folder.chmod(mode)
            try:
                if not mode_holds(lambda: os.stat(left)):
                    continue
                for made in (False, True):
                    with self.subTest(mode=oct(mode), made=made):
                        error = PgsoError("the step failed")
                        model.remove_left_file(left, "merged profile", error, made=made)
                        self.assertEqual([note] if made else [], getattr(error, "__notes__", []))
            finally:
                folder.chmod(0o755)
            self.assertTrue(left.exists())

    def test_a_left_temporary_note_is_escaped(self) -> None:
        from scripts.pgso import model

        left = self.root / "a\x1b[2Jb\nc.tmp"
        left.write_text("partial", encoding="utf-8")
        error = PgsoError("the step failed")
        with denied("unlink", left):
            model.remove_left_file(left, "merged profile", error, made=True)
        self.assertEqual([f"the temporary merged profile {display(str(left))} could not be removed"], error.__notes__)
        self.assertNotIn("\x1b", error.__notes__[0])
        self.assertNotIn("\n", error.__notes__[0])

    def test_a_merged_profile_made_before_its_folder_lost_search_is_noted(self) -> None:
        # The c6 case in _merge_profiles: llvm-profdata made the profile, and
        # then its folder went to 000, so the removal fails and lexists says
        # nothing is there.
        import os

        output = self.root / "profiles" / "merged.profdata"
        toolchain = mock.Mock(llvm_profdata="llvm-profdata")
        made: list[pathlib.Path] = []

        def merge_then_lock(argv, **_kwargs):
            temporary = pathlib.Path(argv[3])
            temporary.write_bytes(b"profile")
            made.append(temporary)
            if lock:
                temporary.parent.chmod(0)

        with self.subTest(case="refused, not to be seen"):
            lock = False
            real_unlink = pathlib.Path.unlink

            def refused(path, *args, **kwargs):
                if path.name.endswith(".tmp"):
                    raise PermissionError(13, "Permission denied", str(path))
                return real_unlink(path, *args, **kwargs)

            with mock.patch.object(pipeline, "run_checked", merge_then_lock), mock.patch.object(pipeline, "_require_nonempty_file", side_effect=PgsoError("temporary merged profile is missing")):
                with mock.patch.object(pathlib.Path, "unlink", refused), mock.patch.object(os.path, "lexists", return_value=False):
                    with self.assertRaises(PgsoError) as raised:
                        pipeline._merge_profiles(toolchain, (self.root / "a.profraw",), output, self.root / "merge.json")
            self.assertEqual([f"the temporary merged profile {made[-1]} could not be removed"], raised.exception.__notes__)
            made[-1].unlink()
        lock = True
        output.parent.mkdir(parents=True, exist_ok=True)
        probe = output.parent / "probe"
        probe.write_text("x", encoding="utf-8")
        output.parent.chmod(0)
        holds = mode_holds(lambda: os.stat(probe))
        output.parent.chmod(0o755)
        probe.unlink()
        if holds:
            with self.subTest(case="real mode 000"):
                try:
                    with mock.patch.object(pipeline, "run_checked", merge_then_lock), self.assertRaises(PgsoError) as raised:
                        pipeline._merge_profiles(toolchain, (self.root / "a.profraw",), output, self.root / "merge.json")
                finally:
                    output.parent.chmod(0o755)
                self.assertEqual([f"the temporary merged profile {made[-1]} could not be removed"], raised.exception.__notes__)
                self.assertTrue(made[-1].exists())

    def test_the_named_function_bitcode_is_removed_after_an_error_or_an_interrupt(self) -> None:
        # The deep review of #5035: the bare named.replace() was a raw
        # OSError, and the .named file stayed.
        from scripts.pgso import linux

        paths = mock.Mock(selector="fx", root=self.root, logs=self.root / "logs", profile_use_bitcode=self.root / "profile-use.bc")
        named = self.root / "profile-use.bc.named"
        toolchain = mock.Mock(ir_size="ir_size.py", libllvm="libLLVM")

        def name_then(failure):
            def run_checked(*_args, **_kwargs):
                named.write_bytes(b"BC\xc0\xdenamed")
                if failure is not None:
                    raise failure
            return run_checked

        with self.subTest(case="a move that fails"):
            paths.profile_use_bitcode.mkdir()
            (paths.profile_use_bitcode / "kept").write_text("x", encoding="utf-8")
            try:
                with mock.patch.object(linux, "run_checked", name_then(None)), self.assertRaises(PgsoError) as raised:
                    linux.prepare_candidate_bitcode(toolchain, paths)
                self.assertTrue(str(raised.exception).startswith(f"could not write profile-use bitcode: {paths.profile_use_bitcode}: "), str(raised.exception))
                self.assertFalse(named.exists())
            finally:
                (paths.profile_use_bitcode / "kept").unlink()
                paths.profile_use_bitcode.rmdir()
        with self.subTest(case="an interrupt"):
            with mock.patch.object(linux, "run_checked", name_then(KeyboardInterrupt())), self.assertRaises(KeyboardInterrupt):
                linux.prepare_candidate_bitcode(toolchain, paths)
            self.assertFalse(named.exists())

    def test_the_unoptimized_addon_bitcode_is_removed_after_an_error_or_an_interrupt(self) -> None:
        from scripts.pgso import addon

        paths = addon.AddonPaths(self.root / "addon")
        paths.root.mkdir()
        paths.logs.mkdir(parents=True, exist_ok=True)
        unoptimized = paths.root / "addon-unoptimized.bc"

        def emitted(*_args, **_kwargs):
            unoptimized.write_bytes(b"BC\xc0\xdeaddon")

        with self.subTest(case="a move that fails"):
            paths.bitcode.mkdir(parents=True)
            (paths.bitcode / "kept").write_text("x", encoding="utf-8")
            try:
                with mock.patch.object(addon, "run_checked", emitted), self.assertRaises(PgsoError) as raised:
                    addon.emit_bitcode(mock.Mock(), paths, ("zig", "build-lib"), outline_helpers=False)
                self.assertTrue(str(raised.exception).startswith(f"could not write addon bitcode: {paths.bitcode}: "), str(raised.exception))
                self.assertFalse(unoptimized.exists())
            finally:
                (paths.bitcode / "kept").unlink()
                paths.bitcode.rmdir()
        with self.subTest(case="an interrupt in the outline pass"):
            with mock.patch.object(addon, "run_checked", emitted), mock.patch.object(addon, "_ir_size", side_effect=KeyboardInterrupt), self.assertRaises(KeyboardInterrupt):
                addon.emit_bitcode(mock.Mock(), paths, ("zig", "build-lib"), outline_helpers=True)
            self.assertFalse(unoptimized.exists())

    def test_a_command_log_that_cannot_be_written_is_named(self) -> None:
        # The deep review of #5035: runner._write_log was a raw OSError.
        from scripts.pgso import runner

        def write(path: pathlib.Path) -> None:
            runner._write_log(path, argv=("tool",), elapsed_seconds=0.1, returncode=0, stdout="", stderr="", status="passed")

        blocker = self.root / "a-file"
        blocker.write_text("x", encoding="utf-8")
        with self.subTest(case="a folder in the way"):
            with self.assertRaises(PgsoError) as raised:
                write(blocker / "logs" / "tool.json")
            self.assertTrue(str(raised.exception).startswith(f"could not create command log folder: {blocker / 'logs'}: "), str(raised.exception))
        log = self.root / "logs" / "tool.json"
        log.parent.mkdir()
        with self.subTest(case="a refused write"):
            with denied("write_text", log), self.assertRaises(PgsoError) as raised:
                write(log)
            self.assertEqual(f"could not write command log: {log}: Permission denied", str(raised.exception))
        log.parent.chmod(0o555)
        try:
            if mode_holds(lambda: (log.parent / "probe").write_text("x")):
                with self.subTest(case="a folder at 555"):
                    with self.assertRaises(PgsoError) as raised:
                        write(log)
                    self.assertEqual(f"could not write command log: {log}: Permission denied", str(raised.exception))
        finally:
            log.parent.chmod(0o755)

    def test_a_snapshot_file_that_cannot_be_replaced_is_named(self) -> None:
        # The deep review of #5035: repository_copy._place's unlink was raw.
        snapshot = self.root / "snapshot"
        snapshot.mkdir()
        placed = snapshot / "a.txt"
        source = self.root / "source.txt"
        source.write_text("new", encoding="utf-8")
        for case in ("a refused removal", "a folder at 555"):
            placed.write_text("old", encoding="utf-8")
            if case == "a folder at 555":
                snapshot.chmod(0o555)
                if not mode_holds(lambda: (snapshot / "probe").write_text("x")):
                    snapshot.chmod(0o755)
                    continue
                refusal = contextlib.nullcontext()
            else:
                refusal = denied("unlink", placed)
            with self.subTest(case=case):
                try:
                    with refusal, self.assertRaises(PgsoError) as raised:
                        repository_copy._place(snapshot, ("a.txt",), source)
                finally:
                    snapshot.chmod(0o755)
                self.assertEqual(f"could not remove the snapshot's a.txt: {placed}: Permission denied", str(raised.exception))
                self.assertEqual("old", placed.read_text(encoding="utf-8"))

    def test_an_output_folder_that_cannot_be_checked_for_a_link_is_named(self) -> None:
        # The #5081 gate: (source / entry).is_symlink() in _link_outputs was a
        # raw PermissionError on 3.12 and 3.13 in an output folder that can be
        # listed but not searched; on 3.14 it said False.
        repo = self.root / "repo"
        outputs = repo / "zig-out"
        lib = outputs / "lib"
        (lib / "sub").mkdir(parents=True)
        (lib / "file").write_bytes(b"x")
        snapshot = self.root / "snapshot"
        # A real folder there, so the walk goes into lib.
        (snapshot / "zig-out" / "lib").mkdir(parents=True)
        message = f"could not read build outputs under {outputs}: {lib / 'sub'}: Permission denied"
        with self.subTest(case="a refused lstat"):
            with denied("lstat", lib / "sub"), self.assertRaises(PgsoError) as raised:
                repository_copy._link_outputs(repo, snapshot, "zig-out", set())
            self.assertEqual(message, str(raised.exception))
        for leftover in (snapshot / "zig-out" / "lib").iterdir():
            leftover.unlink()
        lib.chmod(0o444)
        try:
            if mode_holds(lambda: (lib / "file").lstat()):
                with self.subTest(case="a folder at 444"):
                    with self.assertRaises(PgsoError) as raised:
                        repository_copy._link_outputs(repo, snapshot, "zig-out", set())
                    self.assertEqual(message, str(raised.exception))
        finally:
            lib.chmod(0o755)
        for leftover in (snapshot / "zig-out" / "lib").iterdir():
            leftover.unlink()
        with self.subTest(case="a folder that can be searched"):
            repository_copy._link_outputs(repo, snapshot, "zig-out", set())
            self.assertEqual(lib / "sub", (snapshot / "zig-out" / "lib" / "sub").readlink())

    def test_a_snapshot_folder_that_cannot_be_checked_is_named(self) -> None:
        # The same is_symlink() and is_dir() check in _snapshot_folder: raw on
        # 3.12 and 3.13, and on 3.14 a later mkdir error that did not name it.
        snapshot = self.root / "snapshot"
        snapshot.mkdir()
        (snapshot / "probe").write_bytes(b"")
        first = snapshot / "zig-out"
        message = f"could not read the snapshot's zig-out/lib/x: {first}: Permission denied"
        with self.subTest(case="a refused lstat"):
            with denied("lstat", first), self.assertRaises(PgsoError) as raised:
                repository_copy._snapshot_folder(snapshot, ("zig-out", "lib"), "zig-out/lib/x")
            self.assertEqual(message, str(raised.exception))
        for mode in (0o000, 0o444):
            snapshot.chmod(mode)
            try:
                if not mode_holds(lambda: (snapshot / "probe").lstat()):
                    continue
                with self.subTest(case=f"a folder at {mode:o}"):
                    with self.assertRaises(PgsoError) as raised:
                        repository_copy._snapshot_folder(snapshot, ("zig-out", "lib"), "zig-out/lib/x")
                    self.assertEqual(message, str(raised.exception))
            finally:
                snapshot.chmod(0o755)
        with self.subTest(case="folders that can be made, a file and a link in the way"):
            self.assertEqual(first / "lib", repository_copy._snapshot_folder(snapshot, ("zig-out", "lib"), "zig-out/lib/x"))
            self.assertTrue((first / "lib").is_dir())
            (snapshot / "file").write_bytes(b"")
            (snapshot / "link").symlink_to(first)
            for name in ("file", "link"):
                with self.assertRaises(PgsoError) as raised:
                    repository_copy._snapshot_folder(snapshot, (name, "lib"), f"{name}/lib/x")
                self.assertEqual(f"{name}/lib/x goes through {name}, which is not a folder of the snapshot", str(raised.exception))

    HOSTILE = "bad\x1b[31m\n::error::forged"

    def assert_one_safe_line(self, message: str, *shown: str) -> None:
        """`message` is one line with no ESC, so a name in it cannot drive
        the terminal or start a `::error::` line of its own, and it holds
        each of `shown`, escaped."""
        self.assertNotIn("\n", message)
        self.assertNotIn("\x1b", message)
        for text in shown:
            self.assertIn(display(text), message)

    def test_repository_copy_messages_escape_outside_names(self) -> None:
        # The deep review of #5081, FOLLOW-UP 1: a zig-out name reached the
        # link error raw, and so did the names in the other messages of
        # repository_copy.py.
        import os

        name = self.HOSTILE
        with self.subTest(message="a link that cannot be made"):
            repo = self.root / "link-repo"
            (repo / "zig-out" / "bin").mkdir(parents=True)
            (repo / "zig-out" / "bin" / f"{name}.wasm").write_bytes(b"wasm")
            snapshot = self.root / "link-snapshot"
            links = snapshot / "zig-out" / "bin"
            links.mkdir(parents=True)
            refused = mock.patch.object(os, "symlink", side_effect=PermissionError(13, "Permission denied"))
            ways = [("a refused link", refused)]
            links.chmod(0o555)
            if mode_holds(lambda: (links / "probe").write_text("x")):
                ways.append(("a folder at 555", contextlib.nullcontext()))
            links.chmod(0o755)
            for how, way in ways:
                links.chmod(0o755 if how == "a refused link" else 0o555)
                try:
                    with way, self.assertRaises(PgsoError) as raised:
                        repository_copy._link_outputs(repo, snapshot, "zig-out", set())
                finally:
                    links.chmod(0o755)
                self.assertTrue(str(raised.exception).startswith(f"could not link the snapshot's zig-out/bin/{display(name)}.wasm: "), how)
                self.assert_one_safe_line(str(raised.exception), f"zig-out/bin/{name}.wasm")
        with self.subTest(message="a walked folder that a file stands in for"):
            repo = self.root / "walk-repo"
            (repo / "zig-out" / name).mkdir(parents=True)
            (repo / "zig-out" / name / "f").write_bytes(b"x")
            snapshot = self.root / "walk-snapshot"
            (snapshot / "zig-out").mkdir(parents=True)
            (snapshot / "zig-out" / name).write_bytes(b"in the way")
            with self.assertRaises(PgsoError) as raised:
                repository_copy._link_outputs(repo, snapshot, "zig-out", set())
            self.assertEqual(f"zig-out/{display(name)} goes through zig-out/{display(name)}, which is not a folder of the snapshot", str(raised.exception))
        with self.subTest(message="a placed file under a link"):
            repo = self.root / "placed-repo"
            (repo / "zig-out").mkdir(parents=True)
            (repo / "zig-out" / name).symlink_to(self.root)
            snapshot = self.root / "placed-snapshot"
            (snapshot / "zig-out").mkdir(parents=True)
            with self.assertRaises(PgsoError) as raised:
                repository_copy._link_outputs(repo, snapshot, "zig-out", {("zig-out", name, "x")})
            self.assertEqual(f"{display(str(repo / 'zig-out' / name))} is not a folder, so the snapshot cannot hold a placed file inside it", str(raised.exception))
        with self.subTest(message="a placed file with a folder in the way"):
            snapshot = self.root / "place-snapshot"
            (snapshot / "zig-out" / name).mkdir(parents=True)
            source = self.root / "source.txt"
            source.write_text("new", encoding="utf-8")
            with self.assertRaises(PgsoError) as raised:
                repository_copy._place(snapshot, ("zig-out", name), source)
            self.assertEqual(f"zig-out/{display(name)} is a folder in the snapshot", str(raised.exception))
        with self.subTest(message="a file to place that is missing"):
            gone = self.root / f"gone-{name}"
            with self.assertRaises(PgsoError) as raised:
                repository_copy.repository_copy(self.root, "test", {f"zig-out/{name}": gone}).__enter__()
            self.assertEqual(f"the file to place at zig-out/{display(name)} is missing or empty: {display(str(gone))}", str(raised.exception))
        with self.subTest(message="a repository root that git refuses"):
            root = self.root / f"not-a-repo-{name}"
            root.mkdir()
            with mock.patch.dict(os.environ, {"GIT_CEILING_DIRECTORIES": str(self.root)}), self.assertRaises(PgsoError) as raised:
                repository_copy._head(root)
            self.assertTrue(str(raised.exception).startswith(f"git rev-parse HEAD failed in {display(str(root))}"), str(raised.exception))
            self.assertNotIn("\x1b", str(raised.exception))
            self.assertNotIn("\n::error::", str(raised.exception))

    def test_a_snapshot_link_that_cannot_be_made_is_named(self) -> None:
        # The deep review of #5043, FOLLOW-UP 3: os.symlink in _link_outputs
        # was a raw OSError.
        import os

        repo = self.root / "repo"
        (repo / "zig-out" / "bin").mkdir(parents=True)
        (repo / "zig-out" / "bin" / "fx-core.wasm").write_bytes(b"wasm")
        snapshot = self.root / "snapshot"
        links = snapshot / "zig-out" / "bin"
        links.mkdir(parents=True)
        target = links / "fx-core.wasm"
        message = f"could not link the snapshot's zig-out/bin/fx-core.wasm: {target}: Permission denied"
        refused = mock.patch.object(os, "symlink", side_effect=PermissionError(13, "Permission denied", str(repo / "zig-out" / "bin" / "fx-core.wasm")))
        for case, mode in (("a refused link", None), ("a folder at 555", 0o555), ("a folder at 000", 0o000)):
            if mode is not None:
                links.chmod(mode)
                if not mode_holds(lambda: (links / "probe").write_text("x")):
                    links.chmod(0o755)
                    continue
            with self.subTest(case=case):
                try:
                    with refused if mode is None else contextlib.nullcontext(), self.assertRaises(PgsoError) as raised:
                        repository_copy._link_outputs(repo, snapshot, "zig-out", set())
                finally:
                    links.chmod(0o755)
                self.assertEqual(message, str(raised.exception))
                self.assertFalse(os.path.lexists(target))

    def test_a_file_to_place_in_a_snapshot_folder_that_cannot_be_searched_is_named(self) -> None:
        # The deep review of #5043, FOLLOW-UP 3: is_symlink() and is_file()
        # raised a raw PermissionError on Python 3.12 and 3.13 in a folder
        # without search permission, and on 3.14 said False, so the copy
        # failed later under another name.
        snapshot = self.root / "snapshot"
        snapshot.mkdir()
        destination = snapshot / "a.txt"
        source = self.root / "source.txt"
        source.write_text("new", encoding="utf-8")
        message = f"could not read the snapshot's a.txt: {destination}: Permission denied"
        with self.subTest(case="a refused lstat"):
            with denied("lstat", destination), self.assertRaises(PgsoError) as raised:
                repository_copy._place(snapshot, ("a.txt",), source)
            self.assertEqual(message, str(raised.exception))
        probe = snapshot / "probe"
        probe.write_text("", encoding="utf-8")
        for mode in (0o000, 0o444):
            snapshot.chmod(mode)
            try:
                if not mode_holds(lambda: probe.lstat()):
                    continue
                with self.subTest(case=f"a folder at {mode:o}"):
                    with self.assertRaises(PgsoError) as raised:
                        repository_copy._place(snapshot, ("a.txt",), source)
                    self.assertEqual(message, str(raised.exception))
            finally:
                snapshot.chmod(0o755)
        probe.unlink()
        with self.subTest(case="a link, a file and a folder in the way"):
            repository_copy._place(snapshot, ("a.txt",), source)
            self.assertEqual("new", destination.read_text(encoding="utf-8"))
            destination.unlink()
            destination.symlink_to(source)
            repository_copy._place(snapshot, ("a.txt",), source)
            self.assertFalse(destination.is_symlink())
            destination.unlink()
            destination.mkdir()
            with self.assertRaises(PgsoError) as raised:
                repository_copy._place(snapshot, ("a.txt",), source)
            self.assertEqual("a.txt is a folder in the snapshot", str(raised.exception))

    def test_the_ir_size_writes_name_their_files(self) -> None:
        # The deep review of #5035, FOLLOW-UP 4.
        from scripts.pgso import ir_size

        source = self.root / "in.bc"
        source.write_bytes(b"BC\xc0\xde")
        taken = self.root / "taken"
        taken.mkdir()
        (taken / "kept").write_text("x", encoding="utf-8")
        llvm = mock.Mock()
        llvm.load.return_value = (None, None)
        llvm.FirstFunction.return_value = None
        for name, run, message in (
            ("skipped pass output", lambda: ir_size._copy_unchanged(source, taken), f"could not write output bitcode: {taken}: "),
            ("minsize function list", lambda: ir_size.minsize_functions(llvm, source, taken), f"could not write minsize function list: {taken}: "),
        ):
            with self.subTest(write=name):
                with self.assertRaises(ir_size.PassError) as raised:
                    run()
                self.assertTrue(str(raised.exception).startswith(message), str(raised.exception))

    def test_a_merged_profile_temporary_is_removed_after_an_error_or_an_interrupt(self) -> None:
        # The deep review of #5022: _merge_profiles left the temporary
        # profile that llvm-profdata wrote when a later step failed.
        output = self.root / "profiles" / "merged.profdata"
        toolchain = mock.Mock(llvm_profdata="llvm-profdata")

        def merge_then(failure):
            def run_checked(argv, **_kwargs):
                pathlib.Path(argv[3]).write_bytes(b"profile")
                if failure is not None:
                    raise failure
            return run_checked

        def temporaries() -> list[str]:
            return sorted(path.name for path in output.parent.iterdir() if path.name.endswith(".tmp"))

        for case, failure in (("a failed merge", PgsoError("llvm-profdata merge failed")), ("an interrupt", KeyboardInterrupt())):
            with self.subTest(case=case):
                with mock.patch.object(pipeline, "run_checked", merge_then(failure)), self.assertRaises(type(failure)):
                    pipeline._merge_profiles(toolchain, (self.root / "a.profraw",), output, self.root / "merge.json")
                self.assertEqual([], temporaries())
        with self.subTest(case="a move that fails"):
            output.mkdir()
            (output / "kept").write_text("x", encoding="utf-8")
            with mock.patch.object(pipeline, "run_checked", merge_then(None)), self.assertRaises(PgsoError) as raised:
                pipeline._merge_profiles(toolchain, (self.root / "a.profraw",), output, self.root / "merge.json")
            self.assertTrue(str(raised.exception).startswith(f"could not write merged profile: {output}: "), str(raised.exception))
            self.assertEqual([], temporaries())
            (output / "kept").unlink()
            output.rmdir()
        with self.subTest(case="a temporary that cannot be removed"):
            real_unlink = pathlib.Path.unlink

            def refused(path, *args, **kwargs):
                if path.name.endswith(".tmp"):
                    raise PermissionError(13, "Permission denied", str(path))
                return real_unlink(path, *args, **kwargs)

            with mock.patch.object(pipeline, "run_checked", merge_then(PgsoError("llvm-profdata merge failed"))), mock.patch.object(pathlib.Path, "unlink", refused):
                with self.assertRaises(PgsoError) as raised:
                    pipeline._merge_profiles(toolchain, (self.root / "a.profraw",), output, self.root / "merge.json")
            [left] = temporaries()
            self.assertEqual([f"the temporary merged profile {output.parent / left} could not be removed"], raised.exception.__notes__)

    def test_the_sibling_reads_name_their_files(self) -> None:
        from scripts.pgso import ir_size, linux, macos

        bitcode = self.root / "module.bc"
        bitcode.write_bytes(b"BC\xc0\xde")
        ir = self.root / "module.ll"
        ir.write_text("define void @f() {\n}\n", encoding="utf-8")
        order = self.root / "startup.order"
        order.write_text("f\n", encoding="utf-8")
        cases = (
            ("bitcode header", bitcode, lambda: pipeline._require_bitcode_header(bitcode), PgsoError, f"could not read LLVM bitcode: {bitcode}: Permission denied"),
            ("ReleaseSafe IR", ir, lambda: pipeline.verify_release_safe_ir(ir), PgsoError, f"could not read ReleaseSafe check IR: {ir}: Permission denied"),
            ("startup order", order, lambda: linux.link_order_text(mock.Mock(startup_order=order), self.root / "missing.order"), PgsoError, f"could not read startup function order: {order}: Permission denied"),
            ("profile-use IR", ir, lambda: linux.append_outlined_helpers([], {"f": 0}, ir, set()), PgsoError, f"could not read profile-use IR: {ir}: Permission denied"),
            ("skipped pass input", bitcode, lambda: ir_size._copy_unchanged(bitcode, self.root / "out.bc"), ir_size.PassError, f"could not read input bitcode: {bitcode}: Permission denied"),
            ("macOS profile-use IR", ir, lambda: macos.order_outlined_ir_helpers((), "", ir), PgsoError, f"could not read profile-use IR: {ir}: Permission denied"),
        )
        for name, path, run, kind, message in cases:
            for case, refusal in self.refused_and_locked(path):
                with self.subTest(read=name, case=case):
                    with refusal(), self.assertRaises(kind) as raised:
                        run()
                    self.assertEqual(message, str(raised.exception))

    def test_the_file_helpers_name_each_failure(self) -> None:
        from scripts.pgso import model

        folder = self.root / "folder"
        folder.mkdir()
        file = folder / "file"
        file.write_bytes(b"bytes")
        with self.subTest(case="read_bytes"):
            self.assertEqual(b"bytes", model.read_bytes(file, "the file"))
            with denied("read_bytes", file), self.assertRaises(PgsoError) as raised:
                model.read_bytes(file, "the file")
            self.assertEqual(f"could not read the file: {file}: Permission denied", str(raised.exception))
        with self.subTest(case="remove_file"):
            with self.assertRaises(PgsoError) as raised:
                model.remove_file(folder / "missing", "the file")
            self.assertEqual(f"could not remove the file: {folder / 'missing'}: No such file or directory", str(raised.exception))
            model.remove_file(folder / "missing", "the file", missing_ok=True)
            with denied("unlink", file), self.assertRaises(PgsoError) as raised:
                model.remove_file(file, "the file")
            self.assertEqual(f"could not remove the file: {file}: Permission denied", str(raised.exception))
            self.assertTrue(file.exists())
        with self.subTest(case="make_folder without exist_ok"):
            with self.assertRaises(PgsoError) as raised:
                model.make_folder(folder, "the folder", exist_ok=False)
            self.assertEqual(f"could not create the folder: {folder}: File exists", str(raised.exception))
            with self.assertRaises(PgsoError) as raised:
                model.make_folder(self.root / "a" / "b", "the folder", parents=False)
            self.assertEqual(f"could not create the folder: {self.root / 'a' / 'b'}: No such file or directory", str(raised.exception))
        with self.subTest(case="write_text with errors"):
            model.write_text(file, "a\udcffb", "the file", errors="surrogateescape")
            self.assertEqual(b"a\xffb", file.read_bytes())
        with self.subTest(case="write_text_replacing"):
            record = folder / "deep" / "record.json"
            model.write_text_replacing(record, "new\n", "the record")
            self.assertEqual("new\n", record.read_text(encoding="utf-8"))
            self.assertEqual(["record.json"], [path.name for path in record.parent.iterdir()])
        with self.subTest(case="write_text_replacing over a folder"):
            record = folder / "taken"
            record.mkdir()
            with self.assertRaises(PgsoError) as raised:
                model.write_text_replacing(record, "new\n", "the record")
            # os.replace names its source, the temporary, which is removed.
            self.assertRegex(str(raised.exception), rf"^could not write the record: {record}: {folder}/\.taken\.[0-9a-f]+\.tmp: (Is a directory|File exists|Operation not permitted|Directory not empty)$")
            self.assertEqual(["taken"], sorted(path.name for path in folder.iterdir() if path.name == "taken" or path.name.startswith(".taken")))
        with self.subTest(case="write_text_replacing whose temporary stays"):
            record = folder / "kept.json"
            real_unlink = pathlib.Path.unlink

            def refused_temporary(path, *args, **kwargs):
                if path.name.startswith(".kept.json."):
                    raise PermissionError(13, "Permission denied", str(path))
                return real_unlink(path, *args, **kwargs)

            with mock.patch("os.replace", side_effect=PermissionError(13, "Permission denied", str(record))), mock.patch.object(pathlib.Path, "unlink", refused_temporary):
                with self.assertRaises(PgsoError) as raised:
                    model.write_text_replacing(record, "new\n", "the record")
            self.assertEqual(f"could not write the record: {record}: Permission denied", str(raised.exception))
            [temporary] = [path for path in folder.iterdir() if path.name.startswith(".kept.json.")]
            self.assertEqual([f"the temporary the record {temporary} could not be removed"], raised.exception.__notes__)
        for interrupt in (KeyboardInterrupt, SystemExit):
            with self.subTest(case=f"write_text_replacing stopped by {interrupt.__name__}"):
                # The ship gate of #5022: an interrupt during the move left
                # the temporary file behind. The record keeps its old text.
                record = folder / "stopped.json"
                record.write_text("old\n", encoding="utf-8")
                with mock.patch("os.replace", side_effect=interrupt()), self.assertRaises(interrupt):
                    model.write_text_replacing(record, "new\n", "the record")
                self.assertEqual("old\n", record.read_text(encoding="utf-8"))
                self.assertEqual([], [path.name for path in folder.iterdir() if path.name.startswith(".stopped.json.")])
        with self.subTest(case="write_text_replacing whose temporary cannot be made"):
            # The deep review of #5022: in a folder that cannot be searched the
            # temporary is never made, so its removal fails too, and a note
            # said that a temporary file was left. None is.
            record = folder / "blocked.json"
            real_open, real_unlink = pathlib.Path.open, pathlib.Path.unlink

            def refused(real):
                def fake(path, *args, **kwargs):
                    if path.name.startswith(".blocked.json."):
                        raise PermissionError(13, "Permission denied", str(path))
                    return real(path, *args, **kwargs)
                return fake

            with mock.patch.object(pathlib.Path, "open", refused(real_open)), mock.patch.object(pathlib.Path, "unlink", refused(real_unlink)):
                with self.assertRaises(PgsoError) as raised:
                    model.write_text_replacing(record, "new\n", "the record")
            self.assertRegex(str(raised.exception), rf"^could not write the record: {folder}/\.blocked\.json\.[0-9a-f]+\.tmp: Permission denied$")
            self.assertIsNone(getattr(raised.exception, "__notes__", None))
        with self.subTest(case="write_text_replacing stopped right after its open made the file"):
            # The ship gate of #5027: a Ctrl+C after io.open made the file,
            # while it set up the text wrapper, came before `made` was set,
            # and the temporary was left.
            record = folder / "opened.json"
            real_open = pathlib.Path.open

            def made_then_stopped(path, *args, **kwargs):
                if path.name.startswith(".opened.json."):
                    real_open(path, *args, **kwargs).close()
                    raise KeyboardInterrupt
                return real_open(path, *args, **kwargs)

            with mock.patch.object(pathlib.Path, "open", made_then_stopped), self.assertRaises(KeyboardInterrupt):
                model.write_text_replacing(record, "new\n", "the record")
            self.assertEqual([], [path.name for path in folder.iterdir() if path.name.startswith(".opened.json.")])
        with self.subTest(case="write_text_replacing stopped right after its open, with a refused removal"):
            # The deep review of #5043, FOLLOW-UP 2: the hand-made cleanup
            # noted only a file it knew was made, so this one, made before
            # `made` was set, stayed with no word. remove_left_file notes a
            # file that is still to be seen.
            record = folder / "opened-kept.json"
            real_open, real_unlink = pathlib.Path.open, pathlib.Path.unlink

            def made_then_stopped_here(path, *args, **kwargs):
                if path.name.startswith(".opened-kept.json."):
                    real_open(path, *args, **kwargs).close()
                    raise KeyboardInterrupt
                return real_open(path, *args, **kwargs)

            def refused_here(path, *args, **kwargs):
                if path.name.startswith(".opened-kept.json."):
                    raise PermissionError(13, "Permission denied", str(path))
                return real_unlink(path, *args, **kwargs)

            with mock.patch.object(pathlib.Path, "open", made_then_stopped_here), mock.patch.object(pathlib.Path, "unlink", refused_here):
                with self.assertRaises(KeyboardInterrupt) as stopped:
                    model.write_text_replacing(record, "new\n", "the record")
            [temporary] = [path for path in folder.iterdir() if path.name.startswith(".opened-kept.json.")]
            self.assertEqual([f"the temporary the record {temporary} could not be removed"], stopped.exception.__notes__)
            temporary.unlink()
        for mode in (0o000, 0o444):
            with self.subTest(case=f"write_text_replacing in a folder at {mode:o}"):
                locked = self.root / f"locked-{mode:o}"
                locked.mkdir()
                locked.chmod(mode)
                try:
                    if not mode_holds(lambda: (locked / "probe").write_text("")):
                        continue
                    with self.assertRaises(PgsoError) as raised:
                        model.write_text_replacing(locked / "record.json", "new\n", "the record")
                    self.assertRegex(str(raised.exception), rf"^could not write the record: {locked}/\.record\.json\.[0-9a-f]+\.tmp: Permission denied$")
                    self.assertIsNone(getattr(raised.exception, "__notes__", None))
                finally:
                    locked.chmod(0o700)
                self.assertEqual([], sorted(path.name for path in locked.iterdir() if path.name != "probe"))

    def test_a_corpus_manifest_whose_hash_cannot_be_read_is_named(self) -> None:
        # The manifest is read as text first, so only its hash read, which
        # opens it in binary mode, is refused.
        manifest = self.corpus_repo()
        real_open = pathlib.Path.open

        def refused_binary_read(path, mode="r", *args, **kwargs):
            if "b" in mode and path == manifest:
                raise PermissionError(13, "Permission denied", str(path))
            return real_open(path, mode, *args, **kwargs)

        with mock.patch.object(pathlib.Path, "open", refused_binary_read), self.assertRaises(PgsoError) as raised:
            corpus.load_corpus(manifest, repo_root=self.root)
        self.assertEqual(f"could not read corpus manifest: {manifest}: Permission denied", str(raised.exception))

    def test_a_compiler_runtime_archive_that_cannot_be_read_is_named(self) -> None:
        archive = self.root / "libclang_rt.a"
        archive.write_bytes(b"!<arch>\n")
        archive.chmod(0)
        try:
            if not mode_holds(archive.read_bytes):
                self.skipTest("this user reads any file")
            with self.assertRaises(PgsoError) as raised:
                pipeline.validate_archive_unchanged(archive, "0" * 64)
        finally:
            archive.chmod(0o644)
        self.assertEqual(f"could not read compiler runtime archive: {archive}: Permission denied", str(raised.exception))

    def test_an_evidence_manifest_that_cannot_be_written_is_named(self) -> None:
        from scripts.pgso import qualify

        folder = self.root / "evidence"
        folder.mkdir()
        folder.chmod(0o555)
        try:
            if not mode_holds(lambda: (folder / "probe").write_text("x")):
                self.skipTest("this user writes any folder")
            with self.assertRaises(PgsoError) as raised:
                qualify.EvidenceRecorder(folder / "evidence.json", command="qualify", configuration={})
            listed = sorted(path.name for path in folder.iterdir())
        finally:
            folder.chmod(0o755)
        self.assertRegex(str(raised.exception), rf"^could not write evidence manifest: {folder}/\.evidence\.json\.[0-9a-f]+\.tmp: Permission denied$")
        self.assertEqual([], listed)

    def test_a_behavior_corpus_folder_or_trace_that_cannot_be_made_or_removed(self) -> None:
        loaded = corpus.load_corpus(self.corpus_repo(), repo_root=self.root)
        binary = self.root / "fx"
        binary.write_bytes(b"binary")
        output = self.root / "behavior"
        for what, name, reason in (
            ("behavior corpus log folder", "logs", "File exists"),
            ("behavior trace folder", "traces", "File exists"),
            ("behavior corpus runtime home", "home", "File exists"),
        ):
            with self.subTest(what=what):
                import shutil

                shutil.rmtree(output, ignore_errors=True)
                output.mkdir()
                (output / name).write_text("a file in the way", encoding="utf-8")
                with self.assertRaises(PgsoError) as raised:
                    corpus.run_behavior_corpus(loaded, binary, output)
                self.assertEqual(f"could not create {what}: {output / name}: {reason}", str(raised.exception))
        import shutil

        shutil.rmtree(output, ignore_errors=True)
        scenario = loaded.candidate_scenarios[0]
        trace = output / "traces" / f"{scenario.name}.log"
        trace.parent.mkdir(parents=True)
        trace.write_text("old trace", encoding="utf-8")
        with denied("unlink", trace), self.assertRaises(corpus.CorpusRunError) as raised:
            corpus.run_behavior_corpus(loaded, binary, output)
        self.assertEqual(
            f"behavior corpus scenario failed: {scenario.name}: could not remove scenario trace: {trace}: Permission denied",
            str(raised.exception),
        )

    def test_a_candidate_executable_that_cannot_be_read_is_named(self) -> None:
        from scripts.pgso import model

        paths = pipeline.PipelinePaths.create(self.root / "run")
        paths.candidate_binary.write_bytes(b"candidate")
        with mock.patch.object(pipeline, "_require_nonempty_file"), denied("stat", paths.candidate_binary), self.assertRaises(PgsoError) as raised:
            pipeline.validate_candidate_size(paths.candidate_binary, 100.0)
        self.assertEqual(f"could not read candidate executable: {paths.candidate_binary}: Permission denied", str(raised.exception))
        toolchain = mock.Mock()
        toolchain.platform.SIZE_CEILING_MIB = 100.0

        def run(argv, **_kwargs):
            from scripts.pgso import runner

            stdout = "0.1\n" if argv[-1] == "--version" else "Usage: fx\n"
            return runner.CommandResult(argv=tuple(argv), returncode=0, stdout=stdout, stderr="", elapsed_seconds=0.1)

        with mock.patch.object(pipeline, "run_checked", run), denied("open", paths.candidate_binary), self.assertRaises(PgsoError) as raised:
            pipeline.verify_candidate(toolchain, paths, {})
        self.assertEqual(f"could not read candidate executable: {paths.candidate_binary}: Permission denied", str(raised.exception))
        self.assertTrue(model.read_sha256(paths.candidate_binary, "candidate executable"))

    def test_an_addon_manifest_or_home_that_cannot_be_written_is_named(self) -> None:
        from scripts.pgso import addon

        paths = addon.AddonPaths(self.root / "addon")
        paths.root.mkdir()
        paths.manifest.mkdir()
        (paths.manifest / "kept").write_text("x", encoding="utf-8")
        with self.assertRaises(PgsoError) as raised:
            addon.write_manifest(paths, {"command": "build"})
        self.assertTrue(str(raised.exception).startswith(f"could not write addon manifest: {paths.manifest}: "), str(raised.exception))
        # The deep review of #5022: the manifest goes through
        # write_text_replacing, so no staged copy is left after an error.
        self.assertEqual(["manifest.json"], sorted(path.name for path in paths.root.iterdir()))
        paths.home.write_text("a file in the way", encoding="utf-8")
        with self.assertRaises(PgsoError) as raised:
            addon.measure(paths, self.root / "control", self.root / "candidate", 1)
        self.assertEqual(f"could not create addon runtime home: {paths.home}: File exists", str(raised.exception))


class CommandSafetyNetTests(unittest.TestCase):
    """An OSError that no step turned into a PgsoError ends each PGSO command
    with one escaped error line, not a traceback (the #4801 gate: a seed
    folder that cannot be searched failed in PipelinePaths.open, before any
    step's own handler)."""

    def run_command(self, label: str, patch: contextlib.AbstractContextManager, run) -> str:
        stderr, stdout = self.run_streams(patch, run)
        return stderr + stdout

    def run_streams(self, patch: contextlib.AbstractContextManager, run) -> tuple[str, str]:
        """What a failed run wrote to stderr, then to stdout."""
        import io

        stderr = io.StringIO()
        stdout = io.StringIO()
        with patch, contextlib.redirect_stderr(stderr), contextlib.redirect_stdout(stdout):
            self.assertEqual(1, run())
        return stderr.getvalue(), stdout.getvalue()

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
            ("Distributed PGSO failed: ", mock.patch.object(distributed, "run_plan", side_effect=error), lambda: distributed.main(["plan", "--phase", "training", "--target", "aarch64-macos"])),
            ("[pgso] error: ", mock.patch.object(addon, "_run_command", side_effect=error), lambda: addon.main(["build", "--llvm-bin", "/x", "--output-dir", "/y"])),
        )
        for label, patch, run in cases:
            with self.subTest(label=label):
                # The error is a diagnostic, so it goes to stderr (RULES.md R5.2).
                shown, stdout = self.run_streams(patch, run)
                self.assertEqual("", stdout)
                self.assert_one_entry(label, shown)

    @staticmethod
    def noted_error() -> PgsoError:
        error = PgsoError("first error from the run")
        error.add_note("could not restore canonical training binary: ...; the old binary is at /b/.fx.pgso-backup-1")
        error.add_note("forged\n::error::x ##[add-mask]y")
        return error

    def test_every_command_shows_the_notes_on_its_error(self) -> None:
        # The #4938 gate: each command printed only str(error), so a note,
        # such as where the old binary was left, never reached the person.
        from scripts.pgso import addon

        notes = [
            "     | could not restore canonical training binary: ...; the old binary is at /b/.fx.pgso-backup-1",
            "     | forged",
            "     | ::error::x ##\\x5badd-mask]y",
        ]
        cases = (
            ("PGSO failed: ", lambda: mock.patch.object(pgso_main, "parse_args", side_effect=self.noted_error()), lambda: pgso_main.main([])),
            ("PGSO corpus failed: ", lambda: mock.patch.object(corpus, "load_corpus", side_effect=self.noted_error()), lambda: corpus.main(["--manifest", "corpus.json", "--list"])),
            ("Distributed PGSO failed: ", lambda: mock.patch.object(distributed, "run_plan", side_effect=self.noted_error()), lambda: distributed.main(["plan", "--phase", "training", "--target", "aarch64-macos"])),
            ("[pgso] error: ", lambda: mock.patch.object(addon, "_run_command", side_effect=self.noted_error()), lambda: addon.main(["build", "--llvm-bin", "/x", "--output-dir", "/y"])),
        )
        for label, patch, run in cases:
            with self.subTest(label=label):
                shown, stdout = self.run_streams(patch(), run)
                self.assertEqual("", stdout)
                self.assertEqual([f"{label}first error from the run", *notes], shown.splitlines())

    def test_a_distributed_failure_record_keeps_the_notes(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-unreadable-") as tmp:
            output = pathlib.Path(tmp) / "out"
            arguments = ["train-shard", "--seed-dir", str(pathlib.Path(tmp) / "seed"), "--output-dir", str(output), "--shard-id", "1", "--scenarios", "a", "--llvm-bin", "/x"]
            patch = mock.patch.object(distributed, "run_training_shard", side_effect=self.noted_error())
            self.run_command("Distributed PGSO", patch, lambda: distributed.main(arguments))
            record = json.loads((output / "failure.json").read_text(encoding="utf-8"))
        self.assertEqual("\n".join(["first error from the run", *self.noted_error().__notes__]), record["error"])

    def test_a_distributed_failure_record_that_cannot_be_written_still_prints_the_error(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-unreadable-") as tmp:
            seed = pathlib.Path(tmp) / "seed"
            arguments = ["train-shard", "--seed-dir", str(seed), "--output-dir", str(pathlib.Path(tmp) / "out"), "--shard-id", "1", "--scenarios", "a", "--llvm-bin", "/x"]
            patches = contextlib.ExitStack()
            patches.enter_context(mock.patch.object(distributed, "run_training_shard", side_effect=PgsoError("seed manifest does not exist")))
            patches.enter_context(mock.patch.object(distributed, "_write_json", side_effect=PermissionError(13, "Permission denied", "failure.json")))
            shown = self.run_command("Distributed PGSO", patches, lambda: distributed.main(arguments))
        self.assertIn("Distributed PGSO could not record the failure: ", shown)
        self.assertIn("Distributed PGSO failed: seed manifest does not exist", shown)
        self.assertNotIn("Traceback", shown)

    def test_a_named_failure_record_error_still_prints_the_error(self) -> None:
        # The deep review of #5012: _write_json now names its own errors, so
        # the handler that writes failure.json must catch a PgsoError too.
        import os

        with tempfile.TemporaryDirectory(prefix="fx-pgso-unreadable-") as tmp:
            output = pathlib.Path(tmp) / "out"
            output.mkdir()
            arguments = ["train-shard", "--seed-dir", str(pathlib.Path(tmp) / "seed"), "--output-dir", str(output), "--shard-id", "1", "--scenarios", "a", "--llvm-bin", "/x"]
            failed = mock.patch.object(distributed, "run_training_shard", side_effect=PgsoError("seed manifest does not exist"))
            with self.subTest(case="a named error from the record write"):
                patches = contextlib.ExitStack()
                patches.enter_context(failed)
                patches.enter_context(mock.patch.object(distributed, "_write_json", side_effect=PgsoError("could not write failure.json: /out/failure.json: No space left on device")))
                shown = self.run_command("Distributed PGSO", patches, lambda: distributed.main(arguments))
                self.assertEqual(
                    [
                        "Distributed PGSO could not record the failure: could not write failure.json: /out/failure.json: No space left on device",
                        "Distributed PGSO failed: seed manifest does not exist",
                    ],
                    shown.splitlines(),
                )
            output.chmod(0o555)
            try:
                if mode_holds(lambda: (output / "probe").write_text("x")):
                    with self.subTest(case="an output folder that cannot be written"):
                        shown = self.run_command("Distributed PGSO", mock.patch.object(distributed, "run_training_shard", side_effect=PgsoError("seed manifest does not exist")), lambda: distributed.main(arguments))
                        self.assertRegex(
                            shown,
                            r"^Distributed PGSO could not record the failure: could not write failure\.json: .*/out/\.failure\.json\.[0-9a-f]+\.tmp: Permission denied\n"
                            r"Distributed PGSO failed: seed manifest does not exist\n$",
                        )
                        self.assertEqual([], os.listdir(output))
            finally:
                output.chmod(0o755)


if __name__ == "__main__":
    unittest.main()
