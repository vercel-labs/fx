"""Checks scripts/check_boundaries.py through each scripts/check-<name>-boundary.sh,
in a repository of its own for each case: every rule reads a path as its exact
bytes, resolves it to the file Zig reads, and prints every finding safely."""

from __future__ import annotations

import ast
import dataclasses
import json
import os
import pathlib
import re
import resource
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

from scripts import check_boundaries, zig_facts, zig_text
from scripts.tests.git_env import PlainGitModule, run_git

ROOT = pathlib.Path(__file__).resolve().parents[2]
RAW_CONTROL = (b"\x1b", b"\x07", b"\x9b", b"\xff")
HOSTILE = "src/;touch pwned_marker|"

# Each boundary with a front door: its folder and the front door that code
# outside may import.
FRONT_DOORS = {
    "agent-mentions": ("src/core/agent_mentions", "agent_mentions.zig"),
    "agents": ("src/core/agents", "agents.zig"),
    "child-env": ("src/core/child_env", "child_env.zig"),
    "compactor": ("src/core/compactor", "compactor.zig"),
    "continuation": ("src/core/continuation", "continuation.zig"),
    "hooks": ("src/hooks", "hooks.zig"),
    "image-fit": ("src/core/images/image_fit", "image_fit.zig"),
    "indexer": ("src/core/indexer", "indexer.zig"),
    "live-steering": ("src/core/live_steering", "live_steering.zig"),
    "recovery": ("src/core/recovery", "recovery.zig"),
    "session-usage": ("src/core/session_usage", "session_usage.zig"),
    "task-snapshot": ("src/core/task_snapshot", "task_snapshot.zig"),
    "team-readiness": ("src/core/team_readiness", "team_readiness.zig"),
    "tool-bridge": ("src/core/tool_bridge", "tool_bridge.zig"),
    "transcript-derived": ("src/ui/transcript/derived", "derived.zig"),
}
# The boundaries whose files import only std and their own files, and the
# boundaries that scan their files for I/O.
OWN_ONLY = ("child-env", "continuation", "hooks", "indexer", "live-steering", "recovery", "session-usage", "task-snapshot", "team-readiness")
ACTING = ("continuation", "hooks", "live-steering", "recovery", "session-usage", "task-snapshot", "team-readiness")
# The files that the rules name one by one, which every case's tree holds.
NAMED_FILES = (
    "src/core/workspace/file_index.zig",
    "src/core/workspace/tool_files.zig",
    "src/core/workspace/grep_search.zig",
    "src/tools/filesystem/glob_files.zig",
    "src/tools/filesystem/grep_files.zig",
    "src/core/mods/store.zig",
    "src/core/mods/pins.zig",
    "src/core/mods/manifest.zig",
    "src/core/tooling/toolbox.zig",
    "src/core/shared/net_proxy.zig",
    "src/core/shared/ipv6_loopback.zig",
    "src/mcp/host.zig",
    "src/core/shared/net_connect.zig",
    "src/tools/web/http_fetch.zig",
    "src/core/session/session_adapter.zig",
    # The session log's owner, a folder the session-log-writer rule allows.
    "src/core/session_manager/api.zig",
    # GatewayRouting's own file, which the gateway-routing rule allows.
    "src/core/config/model_capabilities.zig",
    # The turn settings' owner, a file the turn-settings rule allows.
    "src/core/agent/worker_runtime.zig",
    # The catalog's owner, a file the capability-resolver rule allows.
    "src/core/gateway/gateway_provider.zig",
    # The process door's own files and the files its rule names.
    *dict.fromkeys(
        (*check_boundaries.RULES["process-door"][0].allowed, *(path for path, _function, _reason in check_boundaries.RULES["process-door"][0].exceptions))
    ),
    # The files whose raw thread starts the thread-start rule lists.
    *dict.fromkeys(path for path, _function in check_boundaries.THREAD_STARTS_BEFORE),
    # The files whose test fixtures a rule allows by their declaration.
    *dict.fromkeys(path for rules in check_boundaries.RULES.values() for rule in rules for path, _name in getattr(rule, "allowed_decls", ())),
    # A file of src/acp, the folder the session-store rule scans.
    "src/acp/server.zig",
    # The transcript's write door and the files the transcript-write rule allows.
    "src/ui/transcript/store.zig",
    "src/ui/transcript/command_output_runtime.zig",
    "src/ui/transcript/runtime_tests.zig",
    "src/ui/transcript/runtime.zig",
    "benchmarks/approval_review.zig",
    # The std-only regex front door that src/hooks/match.zig imports.
    "src/core/regex/regex.zig",
    # The files an own-imports rule allows besides its own, each of which
    # must be in the tree (#6216's review).
    *dict.fromkeys(path for rules in check_boundaries.RULES.values() for rule in rules if isinstance(rule, check_boundaries.OwnImports) for path in rule.paths),
)
# The files and folders the reach rules ban, each of which must be in the
# tree; a folder gets a placeholder file.
NO_REACH_PLACES = tuple(
    dict.fromkeys(
        place
        for rules in check_boundaries.RULES.values()
        for rule in rules
        if isinstance(rule, check_boundaries.NoReach)
        for place in (*rule.banned, *rule.step_banned)
    )
)
# Names an inner file may have that a pattern over the path's text left out:
# a digit, other punctuation, and a byte that is not UTF-8, as the literal
# writes it, the name of the file, and the name shown.
ODD_NAMES = (
    ("state2.zig", "state2.zig", "state2.zig"),
    ("odd-name.zig", "odd-name.zig", "odd-name.zig"),
    ("x:y.zig", "x:y.zig", "x:y.zig"),
    ("state\\xff.zig", "state\udcff.zig", "state\\xff.zig"),
)


# Each test runs git in a repository of its own; a GIT_DIR, GIT_INDEX_FILE or
# other repository variable from the developer's shell or a git hook would
# point git elsewhere (the review and the gate of #4560).
_PLAIN_GIT = PlainGitModule()


def setUpModule() -> None:
    _PLAIN_GIT.start()


def tearDownModule() -> None:
    _PLAIN_GIT.stop()


def git(cwd: pathlib.Path, *args: str) -> None:
    run_git(cwd, *args)


# Chains far past any limit the facts could keep, with the name that counts last.
LONG_IF_CHAIN = " else ".join(f'if (c{i}) "n{i}"' for i in range(100)) + ' else "agent_turn_settings"'
LONG_CAT_CHAIN = '"agent_turn_settings"' + ' ++ ""' * 1000
LONG_ORELSE_CHAIN = " orelse ".join(f"s{i}" for i in range(1000)) + " orelse sink"
# "agent_turn_settings" split into parts, each `++` inside the parentheses of
# the one before it, 100 deep.
RIGHT_NESTED_CAT = "".join(f'"{part}" ++ (' for part in ["agent_", "turn_"] + [""] * 98) + '"settings"' + ")" * 100
# Two names, one of them the field's, joined with 300 parts that each give
# the same empty name twice: 2^300 joinings, two of them distinct.
REPEATED_CAT = '(if (c) "x" else "agent_turn_settings")' + ' ++ (if (c) "" else "")' * 300

def in_sources(path: str, sources: str | tuple[str, ...]) -> bool:
    """Whether `path` is one of a rule's sources or inside one of them."""
    return any(check_boundaries.inside(path, place) for place in ((sources,) if isinstance(sources, str) else sources))


def test_only_declarations(facts: zig_facts.Facts) -> set[str]:
    """The names of the file's private top-level declarations that only its
    tests reach: some code uses one, and each use of it outside its own body
    is in a test or in another such declaration, a fixture or a helper of the
    tests, as `check_test_sleeps.parts_in_test_code` reads test code. The set
    grows from the tests, so two declarations that use only each other are
    not in it. A use is a name Zig's parser reads, so a method called as
    `self.helper()` is no use. It reads lines, not bytes: the tree passes zig
    fmt, which puts each top-level declaration on lines of its own."""
    spans: dict[str, list[tuple[int, int]]] = {}
    for first, last, is_test, public, name in facts.decls:
        if not is_test and not public and name is not None:
            spans.setdefault(name, []).append((first, last))

    def within(line: int, held: list[tuple[int, int]]) -> bool:
        return any(first <= line <= last for first, last in held)

    held = [(first, last) for first, last, _ in facts.tests]
    found: set[str] = set()
    grew = True
    while grew:
        grew = False
        for name, own in spans.items():
            if name in found:
                continue
            others = [line for line, used in facts.uses if used == name and not within(line, own)]
            if others and all(within(line, held) for line in others):
                found.add(name)
                held += own
                grew = True
    return found


class Repo:
    """A repository with the boundary checks and the files a case writes."""

    def __init__(self, case: unittest.TestCase, folder: str = "repo") -> None:
        temp = tempfile.TemporaryDirectory()
        case.addCleanup(temp.cleanup)
        self.case = case
        self.path = pathlib.Path(temp.name) / folder
        self.path.mkdir()
        git(self.path, "init", "-q")
        (self.path / "scripts").mkdir()
        for name in ("__init__.py", "child_process.py", "clean_git.py", "zig_imports.py", "zig_text.py", "zig_facts.py", "zig_facts.zig", "check_boundaries.py", "tmux_commands.json"):
            shutil.copy(ROOT / "scripts" / name, self.path / "scripts" / name)
        for check in (ROOT / "scripts").glob("check-*-boundary.sh"):
            shutil.copy(check, self.path / "scripts" / check.name)
        self.write({name: "" for name in NAMED_FILES})
        self.write({f"{folder}/{door}": "" for folder, door in FRONT_DOORS.values()})
        self.write({place if place.endswith(".zig") else f"{place}/placeholder.zig": "" for place in NO_REACH_PLACES})
        # The toolbox rule's constant, which its module must declare.
        self.write({"src/core/tooling/toolbox.zig": 'pub const tool_name = "toolbox";\n'})

    def write(self, files: dict[str, str | bytes]) -> None:
        """Writes each file; a name the file system refuses skips the case."""
        for name, text in files.items():
            target = self.path / name
            try:
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(text if isinstance(text, bytes) else text.encode("utf-8", "surrogateescape"))
            except (OSError, UnicodeEncodeError):
                self.case.skipTest("this file system refuses a name in this case")

    def check(self, name: str, env: dict[str, str] | None = None, add: bool = True) -> subprocess.CompletedProcess[bytes]:
        if add:
            git(self.path, "add", "-A")
        return subprocess.run(["bash", f"scripts/check-{name}-boundary.sh"], cwd=self.path, capture_output=True, env=env)


def zig_accepts(source: bytes) -> bool:
    """Whether Zig itself, `zig ast-check`, accepts the file `source`."""
    with tempfile.TemporaryDirectory() as folder:
        path = pathlib.Path(folder) / "source.zig"
        path.write_bytes(source)
        return subprocess.run(["zig", "ast-check", str(path)], capture_output=True).returncode == 0


def inner_import(folder: str, name: str) -> str:
    """The import path, from a file one folder under src/, of `name` in `folder`."""
    return f"../{folder.removeprefix('src/')}/{name}"


class BoundaryCheckTests(unittest.TestCase):
    def setUp(self) -> None:
        self.repo = Repo(self)

    def assert_safe(self, stderr: bytes) -> None:
        for raw in RAW_CONTROL:
            self.assertNotIn(raw, stderr)

    def test_every_check_passes_on_a_tree_that_keeps_its_rules(self) -> None:
        # Every rule in the table, so a new rule is checked by being there
        # and no pull request that adds one edits this line.
        for name in check_boundaries.RULES:
            with self.subTest(name):
                result = self.repo.check(name)
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertEqual(b"", result.stderr)

    def test_a_split_import_is_found_and_no_file_name_runs(self) -> None:
        self.repo.write({
            "src/core/compactor/checkpoint.zig": "",
            HOSTILE: 'const std = @import("std");\n',
            "src/app.zig": 'const inner = @import // note\n    ("core/compactor/checkpoint.zig");\n',
        })
        result = self.repo.check("compactor")
        self.assertFalse((self.repo.path / "pwned_marker").exists(), result.stderr)
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b'src/app.zig:1:@import("core/compactor/checkpoint.zig")', result.stderr)

    def test_paths_and_imports_are_printed_safely(self) -> None:
        self.repo.write({
            "src/core/compactor/checkpoint.zig": "",
            "src/app\x1b]0;x\x07.zig": 'const inner = @import("core/compactor/checkpoint.zig");\n',
            "src/core/compactor/reach.zig": 'const x = @import("../\\x9b\\xff.zig");\n',
        })
        result = self.repo.check("compactor")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assert_safe(result.stderr)
        self.assertIn(b'src/app\\x1b]0;x\\x07.zig:1:@import("core/compactor/checkpoint.zig")', result.stderr)
        self.assertIn(b'src/core/compactor/reach.zig:1:@import("../\\x9b\\xff.zig")', result.stderr)

    def test_a_source_line_with_bytes_that_are_not_utf8_is_found_and_printed_safely(self) -> None:
        self.repo.write({"src/core/recovery/plan.zig": b'const t = std.time.timestamp(); const s = "\x9b\xff"; // \x9b\xff\n'})
        result = self.repo.check("recovery")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assert_safe(result.stderr)
        self.assertIn(b'src/core/recovery/plan.zig:1: const t = std.time.timestamp(); const s = "\\x9b\\xff"; // \\x9b\\xff', result.stderr)

    def test_a_file_zig_cannot_parse_fails_the_check_and_is_named_safely(self) -> None:
        # Zig rejects a control byte in a comment, so the check reads no
        # facts from the file and fails on it, as Zig does.
        self.repo.write({"src/core/recovery/plan\x1b.zig": b"const t = 1; // \x1b]0;x\x07\n"})
        result = self.repo.check("recovery")
        self.assertEqual(2, result.returncode, result.stderr)
        self.assert_safe(result.stderr)
        self.assertIn(b"boundary check: src/core/recovery/plan\\x1b.zig: Zig cannot parse it: line 1: ", result.stderr)
        self.assertNotIn(b"Traceback", result.stderr)

    def test_a_source_path_that_is_not_utf8_is_found(self) -> None:
        self.repo.write({"src/core/compactor/checkpoint.zig": "", "src/app\udc9b\udcff.zig": 'const c = @import("core/compactor/checkpoint.zig");\n'})
        result = self.repo.check("compactor")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assert_safe(result.stderr)
        self.assertIn(b'src/app\\x9b\\xff.zig:1:@import("core/compactor/checkpoint.zig")', result.stderr)

    def test_a_check_works_with_cdpath_exported(self) -> None:
        # With CDPATH set, bash's cd prints the folder it enters.
        elsewhere = self.repo.path / "elsewhere"
        (elsewhere / "scripts").mkdir(parents=True)
        self.repo.write({"src/core/agents/a.zig": 'const helper = @import("../../helper.zig");\n', "src/helper.zig": 'const view = @import("ui/view.zig");\n', "src/ui/view.zig": ""})
        for cdpath in (None, ".", f".:{elsewhere}"):
            env = {k: v for k, v in os.environ.items() if k != "CDPATH"}
            if cdpath is not None:
                env["CDPATH"] = cdpath
            with self.subTest(cdpath=cdpath):
                result = self.repo.check("agents", env)
                self.assertEqual(1, result.returncode, result.stderr)
                self.assertIn(b'leads to src/helper.zig:1:@import("ui/view.zig")', result.stderr)

    def test_a_file_it_cannot_read_fails_the_check(self) -> None:
        self.repo.write({"src/locked.zig": 'const a = @import("a.zig");\n'})
        locked = self.repo.path / "src" / "locked.zig"
        git(self.repo.path, "add", "-A")
        locked.chmod(0)
        try:
            locked.read_bytes()
        except PermissionError:
            pass
        else:
            locked.chmod(0o644)
            self.skipTest("this user reads a file whatever its mode, as root does")
        try:
            result = self.repo.check("compactor", add=False)
        finally:
            locked.chmod(0o644)
        self.assertEqual(2, result.returncode, result.stderr)
        # Zig's parser reads each file first, and names the error as Zig does.
        self.assertIn(b"boundary check: src/locked.zig: cannot be read: AccessDenied", result.stderr)

    def test_a_tool_cache_that_cannot_be_made_fails_with_the_reason(self) -> None:
        # The test-review of #4260: a file where the tool's cache folder
        # goes ended the check with an OSError traceback and exit 1, which
        # reads as a broken boundary.
        cache = self.repo.path.parent / "zig-cache"
        cache.mkdir()
        (cache / "fx-zig-facts").write_text("")
        result = self.repo.check("agents", env={**os.environ, "ZIG_GLOBAL_CACHE_DIR": str(cache)})
        self.assertEqual(2, result.returncode, result.stderr)
        self.assertNotIn(b"Traceback", result.stderr)
        self.assertIn(b"boundary check: cannot build zig_facts.zig into ", result.stderr)

    def test_a_check_outside_a_repository_fails(self) -> None:
        # The callers found the root with git rev-parse, which exited 128.
        shutil.rmtree(self.repo.path / ".git")
        for name in FRONT_DOORS:
            with self.subTest(name):
                result = self.repo.check(name, add=False)
                self.assertEqual(2, result.returncode, result.stderr)
                self.assertIn(b"boundary check: git ls-files failed", result.stderr)

    def test_a_git_that_cannot_start_fails_with_the_reason(self) -> None:
        # The deep review of #4526: with no git that can start on PATH, such
        # as one whose interpreter is missing, the check ended with a
        # FileNotFoundError traceback and exit 1. Python tries each PATH
        # folder in turn, so PATH holds only the tools the check needs.
        tools = self.repo.path.parent / "tools"
        tools.mkdir()
        for name in ("bash", "python3", "zig"):
            found = shutil.which(name)
            assert found is not None, name
            (tools / name).symlink_to(found)
        (tools / "git").write_text("#!/no/such/interpreter/for/git\n")
        (tools / "git").chmod(0o755)
        git(self.repo.path, "add", "-A")
        result = self.repo.check("compactor", env={**os.environ, "PATH": str(tools)}, add=False)
        self.assertEqual(2, result.returncode, result.stderr)
        self.assertNotIn(b"Traceback", result.stderr)
        self.assertIn(b"boundary check: cannot run git ls-files: ", result.stderr)

    def test_a_git_failure_with_no_message_gives_its_status_alone(self) -> None:
        # The deep review of #4577: an empty stderr left ": " at the end.
        cases = {"no message": (b"", "git ls-files failed with status 128"), "a message": (b"fatal: x\n", "git ls-files failed with status 128: fatal: x")}
        for case, (stderr, message) in cases.items():
            with self.subTest(case):
                done = subprocess.CompletedProcess(["git"], 128, b"", stderr)
                with mock.patch.object(check_boundaries.child_process, "run", return_value=done):
                    with self.assertRaises(check_boundaries.CheckError) as raised:
                        check_boundaries.Tree(self.repo.path).files("src")
                self.assertEqual(message, str(raised.exception))

    def test_outside_a_repository_git_s_error_is_the_one_shown(self) -> None:
        # The gate of #4220: with the module folders gone too, the check named
        # a missing folder instead of the missing repository.
        shutil.rmtree(self.repo.path / ".git")
        shutil.rmtree(self.repo.path / "src" / "core")
        # The #5561 deep review: the reach, door and start rules needed their
        # named files before git was asked. Since #6286's review the tree
        # asks git before any rule path is checked, so every rule shows it,
        # mods-store too, which reads the files it names without git.
        for name in sorted(check_boundaries.RULES):
            with self.subTest(name):
                result = self.repo.check(name, add=False)
                self.assertEqual(2, result.returncode, result.stderr)
                self.assertIn(b"boundary check: git ls-files failed", result.stderr)

    def test_outside_a_repository_a_file_listed_before_a_folder_shows_git_s_error(self) -> None:
        # The #5671 deep review: in a rule's list, a missing file before a
        # folder was named before git was asked for the folder.
        shutil.rmtree(self.repo.path / ".git")
        with self.assertRaises(check_boundaries.CheckError) as raised:
            check_boundaries.Tree(self.repo.path).sources(("src/core/gone.zig", "src"))
        self.assertIn("git ls-files failed", str(raised.exception))

    def test_a_check_runs_in_a_repository_whose_folder_name_ends_in_a_line_break(self) -> None:
        # The callers' command substitution dropped the line break and
        # entered a folder that is not there.
        repo = Repo(self, "repo\n")
        for name in (*FRONT_DOORS, "mods-store"):
            with self.subTest(name):
                result = repo.check(name)
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertEqual(b"", result.stderr)
        repo.write({"src/core/agents/inner.zig": "", "src/app.zig": 'const inner = @import("core/agents/inner.zig");\n'})
        result = repo.check("agents")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b'src/app.zig:1:@import("core/agents/inner.zig")', result.stderr)

    def test_a_check_runs_from_any_folder(self) -> None:
        for cwd, script in ((self.repo.path / "src", "../scripts/check-agents-boundary.sh"), (self.repo.path / "scripts", "check-agents-boundary.sh")):
            with self.subTest(cwd=cwd.name):
                git(self.repo.path, "add", "-A")
                result = subprocess.run(["bash", script], cwd=cwd, capture_output=True)
                self.assertEqual(0, result.returncode, result.stderr)

    def test_a_folder_link_loop_fails_the_check(self) -> None:
        # The test-review and gate of #4220: Python 3.12 raised RuntimeError
        # with a traceback, and 3.14 passed the import.
        self.repo.write({"src/a.zig": 'const x = @import("loopdir/x.zig");\n'})
        try:
            (self.repo.path / "src" / "loopdir").symlink_to("loopdir")
        except OSError:
            self.skipTest("this file system makes no links")
        result = self.repo.check("agents")
        self.assertEqual(2, result.returncode, result.stderr)
        self.assertIn(b"boundary check: src/a.zig:1: src/loopdir/x.zig ", result.stderr)
        self.assertNotIn(b"Traceback", result.stderr)

    def test_an_unknown_boundary_is_refused(self) -> None:
        for argv in ([], ["nothing"]):
            with self.subTest(argv=argv):
                result = subprocess.run(["python3", "-B", "-m", "scripts.check_boundaries", *argv], cwd=self.repo.path, capture_output=True)
                self.assertEqual(2, result.returncode)
                self.assertIn(b"usage: python3 -B -m scripts.check_boundaries NAME...", result.stderr)

    def test_a_file_a_rule_names_that_is_gone_fails_the_check(self) -> None:
        # A rule about a file that moved would check nothing.
        (self.repo.path / "src" / "core" / "mods" / "pins.zig").unlink()
        result = self.repo.check("mods-store")
        self.assertEqual(2, result.returncode, result.stderr)
        self.assertIn(b"src/core/mods/pins.zig is named in a boundary rule but is not in the tree", result.stderr)

    def test_a_place_a_reach_rule_bans_that_is_gone_fails_the_check(self) -> None:
        # The #5542 deep review: a banned file or folder that moved left the
        # rule nothing to guard, and it passed.
        for name, gone in (("agents", "src/core/terminal"), ("agents", "src/main.zig"), ("session-store", "src/core/session/libfx_journal.zig")):
            with self.subTest(name, gone=gone):
                repo = Repo(self)
                target = repo.path / gone
                shutil.rmtree(target) if target.is_dir() else target.unlink()
                result = repo.check(name)
                self.assertEqual(2, result.returncode, result.stderr)
                self.assertIn(f"boundary check: {gone} is named in a boundary rule but is not in the tree".encode(), result.stderr)

    def test_a_module_folder_or_front_door_that_is_gone_fails_the_check(self) -> None:
        # The test-review of #4220: a rule about a module that moved checked
        # nothing and passed.
        for name, (folder, door) in FRONT_DOORS.items():
            for gone in (folder, f"{folder}/{door}"):
                with self.subTest(name, gone=gone):
                    repo = Repo(self)
                    target = repo.path / gone
                    shutil.rmtree(target) if target.is_dir() else target.unlink()
                    result = repo.check(name)
                    self.assertEqual(2, result.returncode, result.stderr)
                    self.assertIn(f"boundary check: {gone} is named in a boundary rule but is not in the tree".encode(), result.stderr)

    def test_a_link_loop_fails_the_check(self) -> None:
        try:
            (self.repo.path / "src" / "loop.zig").symlink_to("loop.zig")
        except OSError:
            self.skipTest("this file system makes no links")
        result = self.repo.check("recovery")
        self.assertEqual(2, result.returncode, result.stderr)
        self.assertIn(b"boundary check: cannot read src/loop.zig", result.stderr)

    def test_an_import_path_with_a_nul_byte_fails_the_check(self) -> None:
        for name, (folder, _) in FRONT_DOORS.items():
            with self.subTest(name):
                repo = Repo(self)
                repo.write({f"{folder}/inner.zig": 'const a = @import("a\\x00b.zig");\n'})
                result = repo.check(name)
                self.assertEqual(2, result.returncode, result.stderr)
                self.assertIn(f"boundary check: {folder}/inner.zig:1: an import path holds a NUL byte".encode(), result.stderr)
                self.assertNotIn(b"Traceback", result.stderr)


class FrontDoorTests(unittest.TestCase):
    """Code outside a module imports only its front door."""

    def test_a_crossing_into_an_inner_file_with_any_name_is_found(self) -> None:
        for name, (folder, _) in FRONT_DOORS.items():
            for literal, file, shown in ODD_NAMES:
                with self.subTest(name, file=shown):
                    repo = Repo(self)
                    repo.write({f"{folder}/{file}": "", "src/tools/bad.zig": f'const odd = @import("{inner_import(folder, literal)}");\n'})
                    result = repo.check(name)
                    self.assertEqual(1, result.returncode, result.stderr)
                    self.assertIn(f'src/tools/bad.zig:1:@import("{inner_import(folder, shown)}")'.encode(), result.stderr)

    def test_a_crossing_into_a_subfolder_of_the_module_is_found(self) -> None:
        # A pattern over the path's text took only a file right in the folder.
        for name, (folder, _) in FRONT_DOORS.items():
            with self.subTest(name):
                repo = Repo(self)
                repo.write({f"{folder}/sub/deep.zig": "", "src/tools/bad.zig": f'const deep = @import("{inner_import(folder, "sub/deep.zig")}");\n'})
                result = repo.check(name)
                self.assertEqual(1, result.returncode, result.stderr)
                self.assertIn(f'src/tools/bad.zig:1:@import("{inner_import(folder, "sub/deep.zig")}")'.encode(), result.stderr)

    def test_a_folder_whose_name_ends_with_the_module_s_is_not_the_module(self) -> None:
        # A pattern over the path's text took `my_recovery/plan.zig` for a file
        # of the recovery module (the #3949 deep review).
        for name, (folder, _) in FRONT_DOORS.items():
            last = folder.rsplit("/", 1)[1]
            with self.subTest(name):
                repo = Repo(self)
                repo.write({f"src/my_{last}/plan.zig": "", "src/a.zig": f'const plan = @import("my_{last}/plan.zig");\n'})
                result = repo.check(name)
                self.assertEqual(0, result.returncode, result.stderr)

    def test_a_link_to_an_inner_file_is_a_crossing(self) -> None:
        # FXC-2862: a link whose name hides its folder passed the checks that
        # matched names.
        for name, (folder, _) in FRONT_DOORS.items():
            with self.subTest(name):
                repo = Repo(self)
                repo.write({f"{folder}/inner.zig": "", "src/app.zig": 'const alias = @import("alias.zig");\n'})
                try:
                    (repo.path / "src" / "alias.zig").symlink_to(repo.path / folder / "inner.zig")
                except OSError:
                    self.skipTest("this file system makes no links")
                result = repo.check(name)
                self.assertEqual(1, result.returncode, result.stderr)
                self.assertIn(f'src/app.zig:1:@import("alias.zig"), a link to {folder}/inner.zig'.encode(), result.stderr)

    def test_code_outside_src_reaches_only_the_front_door_too(self) -> None:
        # The test-review of #4220: the rule read only src/.
        for name, (folder, door) in FRONT_DOORS.items():
            with self.subTest(name):
                repo = Repo(self)
                repo.write({f"{folder}/inner.zig": "", "build.zig": f'const door = @import("{folder}/{door}");\nconst inner = @import("{folder}/inner.zig");\n'})
                result = repo.check(name)
                self.assertEqual(1, result.returncode, result.stderr)
                self.assertIn(f'\nbuild.zig:2:@import("{folder}/inner.zig")\n'.encode(), result.stderr)
                self.assertNotIn(b"build.zig:1:", result.stderr)

    def test_the_test_roots_may_import_an_inner_file(self) -> None:
        # src/fuzz_targets.zig imports the very file that holds each fuzz
        # target (scripts/tests/test_fuzz_nightly.py), and
        # src/unit_test_files.zig imports every file with tests; neither is a
        # dependency, but any other file is still held to the front door.
        for name, (folder, _) in FRONT_DOORS.items():
            with self.subTest(name):
                repo = Repo(self)
                root = f'test {{\n    _ = @import("{folder.removeprefix("src/")}/inner.zig");\n}}\n'
                repo.write({
                    f"{folder}/inner.zig": "",
                    "src/fuzz_targets.zig": root,
                    "src/unit_test_files.zig": root,
                    "src/tools/bad.zig": f'const inner = @import("{inner_import(folder, "inner.zig")}");\n',
                })
                result = repo.check(name)
                self.assertEqual(1, result.returncode, result.stderr)
                self.assertIn(f'src/tools/bad.zig:1:@import("{inner_import(folder, "inner.zig")}")'.encode(), result.stderr)
                self.assertNotIn(b"fuzz_targets.zig", result.stderr)
                self.assertNotIn(b"unit_test_files.zig", result.stderr)

    def test_a_folder_name_that_holds_an_import_of_an_inner_file_is_no_crossing(self) -> None:
        for name, (folder, _) in FRONT_DOORS.items():
            last = folder.rsplit("/", 1)[1]
            with self.subTest(name):
                repo = Repo(self)
                repo.write({f'src/x:1:@import("{last}/inner.zig")/clean.zig': 'const std = @import("std");\n'})
                result = repo.check(name)
                self.assertEqual(0, result.returncode, result.stderr)

    def test_a_crossing_from_a_folder_or_file_with_an_odd_name_is_found_and_shown_on_one_line(self) -> None:
        for name, (folder, _) in FRONT_DOORS.items():
            for source, shown in (("src/sub:x/bad.zig", "src/sub:x/bad.zig"), ('src/odd:1:@import("std")/bad.zig', 'src/odd:1:@import("std")/bad.zig'), ("src/sub\nx/bad.zig", "src/sub\\x0ax/bad.zig")):
                with self.subTest(name, source=source):
                    repo = Repo(self)
                    target = inner_import(folder, "inner.zig")
                    repo.write({f"{folder}/inner.zig": "", source: f'const inner = @import("{target}");\n'})
                    result = repo.check(name)
                    self.assertEqual(1, result.returncode, result.stderr)
                    self.assertIn(f'\n{shown}:1:@import("{target}")\n'.encode(), result.stderr)


class OwnImportsTests(unittest.TestCase):
    """A module imports only what its rule lets it."""

    def test_a_file_inside_may_import_a_sibling_with_any_name(self) -> None:
        for name in OWN_ONLY:
            folder, _ = FRONT_DOORS[name]
            for literal, file, shown in ODD_NAMES:
                with self.subTest(name, file=shown):
                    repo = Repo(self)
                    repo.write({f"{folder}/{file}": "", f"{folder}/a.zig": f'const odd = @import("{literal}");\n'})
                    result = repo.check(name)
                    self.assertEqual(0, result.returncode, result.stderr)

    def test_a_file_whose_name_holds_import_text_may_import_std(self) -> None:
        for name, (folder, _) in FRONT_DOORS.items():
            with self.subTest(name):
                repo = Repo(self)
                repo.write({f'{folder}/odd:1:@import("x/a.zig': 'const std = @import("std");\n'})
                result = repo.check(name)
                self.assertEqual(0, result.returncode, result.stderr)

    def test_a_link_out_of_the_module_is_an_import_from_outside(self) -> None:
        for name in OWN_ONLY:
            folder, _ = FRONT_DOORS[name]
            with self.subTest(name):
                repo = Repo(self)
                repo.write({"src/core/app/screen.zig": "", f"{folder}/a.zig": 'const screen = @import("screen.zig");\n'})
                try:
                    (repo.path / folder / "screen.zig").symlink_to(repo.path / "src" / "core" / "app" / "screen.zig")
                except OSError:
                    self.skipTest("this file system makes no links")
                result = repo.check(name)
                self.assertEqual(1, result.returncode, result.stderr)
                self.assertIn(f'{folder}/a.zig:1:@import("screen.zig")'.encode(), result.stderr)

    def test_a_link_to_a_file_outside_the_repository_is_an_import_from_outside(self) -> None:
        # The test-review of #4220: a link whose file is outside the
        # repository has no repository path, and it passed as the module's own.
        outside = tempfile.TemporaryDirectory()
        self.addCleanup(outside.cleanup)
        (pathlib.Path(outside.name) / "outside.zig").write_text("")
        for name in (*OWN_ONLY, "mods-store"):
            folder = FRONT_DOORS[name][0] if name in FRONT_DOORS else "src/core/mods"
            source = "src/core/mods/store.zig" if name == "mods-store" else f"{folder}/a.zig"
            with self.subTest(name):
                repo = Repo(self)
                repo.write({source: 'const out = @import("out.zig");\n'})
                try:
                    (repo.path / folder / "out.zig").symlink_to(pathlib.Path(outside.name) / "outside.zig")
                except OSError:
                    self.skipTest("this file system makes no links")
                result = repo.check(name)
                self.assertEqual(1, result.returncode, result.stderr)
                self.assertIn(f'{source}:1:@import("out.zig")'.encode(), result.stderr)

    def test_the_mod_store_check_reads_each_target_whole(self) -> None:
        repo = Repo(self)
        repo.write({"src/core/mods/store.zig": 'const p = @import("pins.zig");\n'})
        self.assertEqual(0, repo.check("mods-store").returncode)
        repo.write({"src/core/mods/store.zig": r'const p = @import("std:1:@import(\"pins.zig");' + "\n"})
        result = repo.check("mods-store")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b'src/core/mods/store.zig:1:@import("std:1:@import("pins.zig")', result.stderr)

    def test_hooks_may_import_only_the_std_only_regex_front_door(self) -> None:
        repo = Repo(self)
        repo.write({
            "src/core/regex/regex.zig": 'const std = @import("std");\n',
            "src/core/regex/regex_fuzz.zig": "",
            "src/hooks/match.zig": 'const regex = @import("../core/regex/regex.zig");\n',
        })
        self.assertEqual(0, repo.check("hooks").returncode)

        # An inner file beside regex.zig is rejected.
        repo.write({"src/hooks/match.zig": 'const fuzz = @import("../core/regex/regex_fuzz.zig");\n'})
        result = repo.check("hooks")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b'src/hooks/match.zig:1:@import("../core/regex/regex_fuzz.zig")', result.stderr)

        # regex.zig itself may not pull in non-std imports or perform I/O.
        repo.write({
            "src/hooks/match.zig": 'const regex = @import("../core/regex/regex.zig");\n',
            "src/core/regex/regex.zig": 'const std = @import("std");\nconst other = @import("../shared/io.zig");\n',
            "src/core/shared/io.zig": "",
        })
        result = repo.check("hooks")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b'src/core/regex/regex.zig:2:@import("../shared/io.zig")', result.stderr)

        repo.write({
            "src/core/regex/regex.zig": 'const std = @import("std");\nfn f() void {\n    std.debug.print("x", .{});\n}\n',
        })
        result = repo.check("hooks")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b'src/core/regex/regex.zig:3:     std.debug.print("x", .{});', result.stderr)


class NoReachTests(unittest.TestCase):
    """An agent reaches no screen, also through one file it imports."""

    def setUp(self) -> None:
        self.repo = Repo(self)

    def one_step(self, files: dict[str, str], expected: str) -> None:
        self.repo.write({"src/ui/screen.zig": "", **files})
        result = self.repo.check("agents")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(expected.encode(), result.stderr)

    def test_a_folder_name_that_ends_in_a_line_break_still_leads_to_the_screen(self) -> None:
        # The #3949 deep review: the shell's command substitution dropped the
        # line break at the end of the folder's name, so the check looked for
        # a file that is not there and passed.
        self.one_step(
            {"src/core/agents/a.zig": 'const util = @import("../dir\\n/util.zig");\n', "src/core/dir\n/util.zig": 'const screen = @import("../../ui/screen.zig");\n'},
            'src/core/agents/a.zig:1:@import("../dir\\x0a/util.zig") leads to src/core/dir\\x0a/util.zig:1:@import("../../ui/screen.zig")',
        )

    def test_a_link_into_the_folder_is_followed_from_the_folder_it_is_in(self) -> None:
        # The gate of #4220: a link whose real file is in the folder was
        # skipped, but Zig reads its imports from the link's own folder.
        try:
            self.repo.write({"src/core/agents/a.zig": 'const x = @import("../x.zig");\n', "src/core/agents/y.zig": 'const z = @import("../ui/z.zig");\n', "src/ui/z.zig": "", "src/core/ui/z.zig": ""})
            (self.repo.path / "src" / "core" / "x.zig").symlink_to("agents/y.zig")
        except OSError:
            self.skipTest("this file system makes no links")
        result = self.repo.check("agents")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b'src/core/agents/a.zig:1:@import("../x.zig") leads to src/core/x.zig:1:@import("../ui/z.zig")', result.stderr)

    def test_an_import_that_is_not_a_regular_file_fails_the_check(self) -> None:
        # The deep review of #4326: an import of a named pipe or a folder
        # was skipped as a file that is not there, so its imports were never
        # checked.
        for case, make in {"a named pipe": os.mkfifo, "a folder": os.mkdir}.items():
            with self.subTest(case):
                repo = Repo(self)
                repo.write({"src/core/agents/a.zig": 'const x = @import("../x.zig");\n'})
                make(repo.path / "src" / "core" / "x.zig")
                result = repo.check("agents")
                self.assertEqual(2, result.returncode, result.stderr)
                self.assertEqual(b"boundary check: src/core/agents/a.zig:1 imports src/core/x.zig, which is not a regular file\n", result.stderr)

    def test_a_file_reached_through_a_link_to_a_folder_is_followed(self) -> None:
        # The deep review of #4220: agents/sub is a link to src/, so Zig
        # reads agents/sub/helper.zig, which is src/helper.zig, and its
        # imports from agents/sub. git lists no file under the link, and the
        # check skipped the file as one of the folder's own.
        try:
            self.repo.write({"src/core/agents/a.zig": 'const helper = @import("sub/helper.zig");\n', "src/helper.zig": 'const screen = @import("ui/screen.zig");\n', "src/ui/screen.zig": ""})
            (self.repo.path / "src" / "core" / "agents" / "sub").symlink_to("../..")
        except OSError:
            self.skipTest("this file system makes no links")
        result = self.repo.check("agents")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b'src/core/agents/a.zig:1:@import("sub/helper.zig") leads to src/core/agents/sub/helper.zig:1:@import("ui/screen.zig")', result.stderr)

    def test_an_import_from_a_folder_whose_name_has_a_colon_is_followed_from_its_folder(self) -> None:
        self.one_step(
            {"src/core/agents/sub:x/a.zig": 'const helper = @import("../../../helper.zig");\n', "src/helper.zig": 'const screen = @import("ui/screen.zig");\n'},
            'src/core/agents/sub:x/a.zig:1:@import("../../../helper.zig") leads to src/helper.zig:1:@import("ui/screen.zig")',
        )

    def test_a_target_named_with_import_text_a_quote_or_a_backslash_is_found(self) -> None:
        for literal, path in (("../../x:1:@import(/../helper.zig", "src/helper.zig"), (r"../../util\"z\".zig", 'src/util"z".zig'), (r"../../util\\z.zig", "src/util\\z.zig")):
            with self.subTest(path=path):
                repo = Repo(self)
                repo.write({"src/x:1:@import(/keep.zig": "", "src/ui/screen.zig": "", "src/core/agents/a.zig": f'const util = @import("{literal}");\n', path: 'const screen = @import("ui/screen.zig");\n'})
                result = repo.check("agents")
                self.assertEqual(1, result.returncode, result.stderr)
                self.assertIn(f'leads to {path}:1:@import("ui/screen.zig")'.encode(), result.stderr)

    def test_a_direct_import_of_the_screen_the_terminal_or_main_is_found(self) -> None:
        for target in ("../../ui/screen.zig", "../terminal/engine.zig", "../../main.zig"):
            with self.subTest(target):
                repo = Repo(self)
                repo.write({"src/ui/screen.zig": "", "src/core/terminal/engine.zig": "", "src/main.zig": "", "src/core/agents/a.zig": f'const x = @import("{target}");\n'})
                result = repo.check("agents")
                self.assertEqual(1, result.returncode, result.stderr)
                self.assertIn(f'src/core/agents/a.zig:1:@import("{target}")'.encode(), result.stderr)


class ScanTests(unittest.TestCase):
    """A module that decides never acts outside its tests."""

    def test_an_acting_line_prints_its_file_name_safely_on_one_line(self) -> None:
        acting = 'const std = @import("std");\nfn f() void {\n    std.debug.print("x", .{});\n}\n'
        for name in ACTING:
            folder, _ = FRONT_DOORS[name]
            for odd, shown in (("ctl\x1b[2J.zig", "ctl\\x1b[2J.zig"), ("line\nbreak.zig", "line\\x0abreak.zig"), ("c1\u0085.zig", "c1\\x85.zig")):
                with self.subTest(name, file=odd):
                    repo = Repo(self)
                    repo.write({f"{folder}/{odd}": acting})
                    result = repo.check(name)
                    self.assertEqual(1, result.returncode, result.stderr)
                    self.assertIn(f'\n{folder}/{shown}:3:     std.debug.print("x", .{{}});\n'.encode(), result.stderr)
                    self.assertFalse(any(byte < 0x20 and byte != 0x0A or byte == 0x7F for byte in result.stderr))

    def test_a_file_with_very_many_findings_is_reported_in_full(self) -> None:
        for name in ACTING:
            folder, _ = FRONT_DOORS[name]
            with self.subTest(name):
                repo = Repo(self)
                repo.write({f"{folder}/big.zig": "var a: u8 = 0;\n" * 60_000})
                result = repo.check(name)
                self.assertEqual(1, result.returncode, result.stderr[-2000:])
                self.assertIn(f"\n{folder}/big.zig:60000: var a: u8 = 0;\n".encode(), result.stderr)

    def test_a_thread_local_exported_or_extern_global_is_mutable_state(self) -> None:
        # The test-review of #4220: only `var` and `pub var` counted.
        for name in ACTING:
            folder, _ = FRONT_DOORS[name]
            for line in ("pub threadlocal var g: u8 = 0;", "threadlocal var g: u8 = 0;", "export var g: u8 = 0;", "pub extern var g: u8;"):
                with self.subTest(name, line=line):
                    repo = Repo(self)
                    repo.write({f"{folder}/state.zig": line + "\n"})
                    result = repo.check(name)
                    self.assertEqual(1, result.returncode, result.stderr)
                    self.assertIn(f"{folder}/state.zig:1: {line}".encode(), result.stderr)

    def test_an_extern_global_with_a_library_name_or_one_in_a_struct_is_mutable_state(self) -> None:
        # The deep review of #4220: `extern "c" var` was missed, and so was a
        # var declared in a struct, which a pattern for the line's start
        # never saw.
        for name in ACTING:
            folder, _ = FRONT_DOORS[name]
            for text, line, shown in (
                ('pub extern "c" var c_global: i32;\n', 1, 'pub extern "c" var c_global: i32;'),
                ("const S = struct {\n    var count: u8 = 0;\n};\n", 2, "    var count: u8 = 0;"),
                ("fn f() void {\n    const S = struct {\n        threadlocal var depth: u8 = 0;\n    };\n    _ = S;\n}\n", 3, "        threadlocal var depth: u8 = 0;"),
            ):
                with self.subTest(name, text=text):
                    repo = Repo(self)
                    repo.write({f"{folder}/state.zig": text})
                    result = repo.check(name)
                    self.assertEqual(1, result.returncode, result.stderr)
                    self.assertIn(f"{folder}/state.zig:{line}: {shown}\n".encode(), result.stderr)

    def test_a_local_var_a_string_or_a_comment_is_not_acting_code(self) -> None:
        # A var in a function is local state, and an action named in a
        # string or after code in a comment is not code.
        for name in ACTING:
            folder, _ = FRONT_DOORS[name]
            text = 'fn f() void {\n    var x: u8 = 0;\n    _ = &x;\n}\nconst doc = "std.debug.print and std.time";\nconst y = 1; // std.debug.print\n'
            with self.subTest(name):
                repo = Repo(self)
                repo.write({f"{folder}/plain.zig": text})
                result = repo.check(name)
                self.assertEqual(0, result.returncode, result.stderr)

    def test_the_session_usage_module_takes_an_allocator_but_makes_no_heap_and_does_no_io(self) -> None:
        repo = Repo(self)
        taken = 'const std = @import("std");\npub fn decode(arena: std.mem.Allocator) void {\n    _ = arena;\n}\n'
        formats = 'const std = @import("std");\npub fn format(buffer: []u8) void {\n    var writer: std.Io.Writer = .fixed(buffer);\n    _ = &writer;\n}\n'
        repo.write({"src/core/session_usage/session_usage.zig": taken, "src/core/session_usage/decimal.zig": formats})
        result = repo.check("session-usage")
        self.assertEqual(0, result.returncode, result.stderr)
        for path, text, line, shown in (
            ("src/core/session_usage/session_usage.zig", 'const std = @import("std");\nconst heap = std.heap.page_allocator;\n', 2, "const heap = std.heap.page_allocator;"),
            ("src/core/session_usage/decimal.zig", formats + "fn now() i64 {\n    return std.time.timestamp();\n}\n", 7, "    return std.time.timestamp();"),
            ("src/core/session_usage/session_usage.zig", 'const std = @import("std");\nfn read(io: std.Io) void {\n    _ = io;\n}\n', 2, "fn read(io: std.Io) void {"),
            ("src/core/session_usage/decimal.zig", 'const std = @import("std");\nfn open(file: std.Io.File) void {\n    _ = file;\n}\n', 2, "fn open(file: std.Io.File) void {"),
            ("src/core/session_usage/decimal.zig", 'const std = @import("std");\nconst W = std.Io.Writers;\n', 2, "const W = std.Io.Writers;"),
        ):
            with self.subTest(path=path, shown=shown):
                repo.write({"src/core/session_usage/session_usage.zig": taken, "src/core/session_usage/decimal.zig": formats, path: text})
                result = repo.check("session-usage")
                self.assertEqual(1, result.returncode, result.stderr)
                self.assertIn(f"\n{path}:{line}: {shown}\n".encode(), result.stderr)

    def test_the_scan_stops_at_the_first_test_and_skips_comments(self) -> None:
        for name in ACTING:
            folder, _ = FRONT_DOORS[name]
            with self.subTest(name):
                repo = Repo(self)
                repo.write({f"{folder}/plan.zig": '    // std.debug.print in a note\ntest "x" {\n    std.debug.print("x", .{});\n}\n'})
                self.assertEqual(0, repo.check(name).returncode)

    def test_code_before_the_first_test_on_its_line_is_above_the_tests(self) -> None:
        # The deep review of #4260: the scan dropped the whole line where the
        # first top-level test starts, so the code before it went unchecked.
        for name in ACTING:
            folder, _ = FRONT_DOORS[name]
            for text, shown in (
                ('var bad: u32 = 0; test "t" {}\n', 'var bad: u32 = 0; test "t" {}'),
                ('const std = @import("std");\nconst io = std.Io; test "t" {}\n', 'const io = std.Io; test "t" {}'),
            ):
                with self.subTest(name, text=text):
                    self.assertTrue(zig_accepts(text.encode()), text)
                    repo = Repo(self)
                    repo.write({f"{folder}/plan.zig": text})
                    result = repo.check(name)
                    self.assertEqual(1, result.returncode, result.stderr)
                    self.assertIn(f"\n{folder}/plan.zig:{text.count(chr(10))}: {shown}\n".encode(), result.stderr)
            # Code after the test on its last line is the module's too (the
            # deep review of #5368: under `// zig fmt: off`, a test's span
            # that ran to the end of its last line hid it).
            for text, shown in (
                ('const std = @import("std");\ntest "t" { _ = std.Io; } const io = std.Io;\n', 'test "t" { _ = std.Io; } const io = std.Io;'),
                ('test "t" {} var late: u8 = 0;\n', 'test "t" {} var late: u8 = 0;'),
            ):
                with self.subTest(name, text=text):
                    self.assertTrue(zig_accepts(text.encode()), text)
                    repo = Repo(self)
                    repo.write({f"{folder}/plan.zig": text})
                    result = repo.check(name)
                    self.assertEqual(1, result.returncode, result.stderr)
                    self.assertIn(f"\n{folder}/plan.zig:{text.count(chr(10))}: {shown}\n".encode(), result.stderr)
            # Code in the test is the test's. The test starts at a byte, so
            # text of many bytes for each character before it moves it on no
            # further.
            for text in (
                'const std = @import("std");\ntest "t" { _ = std.Io; }\n',
                'const std = @import("std");\nconst s = "' + "\u00e9" * 30 + '"; test "t" { _ = std.Io; }\n',
            ):
                with self.subTest(name, text=text):
                    self.assertTrue(zig_accepts(text.encode()), text)
                    repo = Repo(self)
                    repo.write({f"{folder}/plan.zig": text})
                    result = repo.check(name)
                    self.assertEqual(0, result.returncode, result.stderr)

    def test_code_after_the_first_test_outside_every_test_is_the_module_s(self) -> None:
        # FXC-3706: these rules read only the bytes before a file's first
        # top-level test, so code after it, outside every test, went
        # unchecked.
        files = [(name, f"{FRONT_DOORS[name][0]}/plan.zig") for name in ACTING] + [("hooks", "src/core/regex/regex.zig")]
        for name, path in files:
            for text, line, shown in (
                ('const std = @import("std");\ntest "t" {}\nconst io = std.Io;\n', 3, "const io = std.Io;"),
                ('test "t" {}\nvar bad: u32 = 0;\n', 2, "var bad: u32 = 0;"),
                ('const std = @import("std");\ntest "a" {}\nconst io = std.Io;\ntest "b" {}\n', 3, "const io = std.Io;"),
                ('test "a" {\n    var x: u8 = 0;\n    _ = &x;\n}\nvar bad: u32 = 0; test "b" {}\n', 5, 'var bad: u32 = 0; test "b" {}'),
            ):
                with self.subTest(name, path=path, text=text):
                    self.assertTrue(zig_accepts(text.encode()), text)
                    repo = Repo(self)
                    repo.write({path: text})
                    result = repo.check(name)
                    self.assertEqual(1, result.returncode, result.stderr)
                    self.assertIn(f"\n{path}:{line}: {shown}\n".encode(), result.stderr)
                    self.assertIn(b"outside its tests:", result.stderr)
            # A later test's own code and state are still the test's.
            text = 'const std = @import("std");\ntest "a" {}\ntest "b" {\n    const S = struct {\n        var n: u8 = 0;\n    };\n    _ = S;\n    _ = std.Io;\n}\n'
            with self.subTest(name, path=path, text=text):
                self.assertTrue(zig_accepts(text.encode()), text)
                repo = Repo(self)
                repo.write({path: text})
                result = repo.check(name)
                self.assertEqual(0, result.returncode, result.stderr)

    def test_the_listing_files_start_no_process_after_their_first_test(self) -> None:
        # FXC-3706: the rule read only the code above each file's first test.
        # The helpers that set up a git repository for the tests are allowed
        # by name, each in its own file.
        helper = 'test "t" {}\nfn runGitForTest() void {\n    _ = std.process.run;\n}\n'
        repo = Repo(self)
        repo.write(
            {
                "src/tools/filesystem/grep_files.zig": 'test "t" {}\nfn listByHand() void {\n    _ = std.process.run;\n}\n',
                "src/core/workspace/file_index.zig": helper,
                "src/core/workspace/grep_search.zig": helper,
                "src/tools/filesystem/glob_files.zig": helper,
                "src/core/workspace/tool_files.zig": helper,
            }
        )
        result = repo.check("indexer")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b"\nsrc/tools/filesystem/grep_files.zig:3:     _ = std.process.run;\n", result.stderr)
        # tool_files.zig's helper of that name is not one the rule allows.
        self.assertIn(b"\nsrc/core/workspace/tool_files.zig:3:     _ = std.process.run;\n", result.stderr)
        for allowed in ("src/core/workspace/file_index.zig", "src/core/workspace/grep_search.zig", "src/tools/filesystem/glob_files.zig"):
            self.assertNotIn(allowed.encode(), result.stderr)

    def test_the_indexer_never_starts_a_process(self) -> None:
        repo = Repo(self)
        repo.write({"src/core/indexer/walk.zig": 'test "x" {\n    // fork(\n}\n', "src/tools/filesystem/glob_files.zig": "const c = std.process.Child;\n"})
        result = repo.check("indexer")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b"src/core/indexer/walk.zig:2:     // fork(", result.stderr)
        self.assertIn(b"src/tools/filesystem/glob_files.zig:1: const c = std.process.Child;", result.stderr)


    def test_only_the_transcript_store_and_the_detail_door_change_a_notebook_s_lists(self) -> None:
        # The incremental transcript's spike missed a detail write that went
        # around toolDetailPtr: a change that passes no door is one that
        # nothing can know of.
        repo = Repo(self)
        repo.write(
            {
                "src/ui/transcript/runtime.zig": (
                    "const T = struct {\n"
                    "    fn toolDetailPtr(self: *T, id: u32) ?*D {\n"
                    "        return &self.notebook.tool_details.items[id];\n"
                    "    }\n"
                    "    fn nameMcpTool(self: *T, id: u32) void {\n"
                    "        const detail = self.toolDetailPtr(id) orelse return;\n"
                    "        detail.mcp_tool = null;\n"
                    "    }\n"
                    "    fn attachCommandOutputEntryForLifecycle(self: *T) void {\n"
                    "        for (self.notebook.tool_details.items) |*detail| detail.x = 1;\n"
                    "    }\n"
                    "    fn attachAroundTheDoor(self: *T) void {\n"
                    "        for (self.notebook.tool_details.items, 0..) |*detail, i| detail.x = i;\n"
                    "    }\n"
                    "    fn readsThenWrites(self: *T, id: u32) void {\n"
                    "        const detail = self.toolDetailPtr(id) orelse return;\n"
                    "        detail.x = 2;\n"
                    "    }\n"
                    "    fn sealFullToolGroup(self: *T, id: u32) void {\n"
                    "        const detail = self.toolDetailPtr(id) orelse return;\n"
                    "        detail.compact_sealed_group = id;\n"
                    "    }\n"
                    "};\n"
                    'test "t" {\n'
                    "    try runtime.notebook.entries.append(alloc, entry);\n"
                    "    _ = runtime.toolDetailPtr(1);\n"
                    "}\n"
                ),
                "src/ui/transcript/painter.zig": (
                    "fn drop(shell: *S, index: usize) void {\n"
                    "    var removed = shell.notebook.entries.orderedRemove(index);\n"
                    "    _ = &removed;\n"
                    "}\n"
                    "fn set(shell: *S) !void {\n"
                    '    shell.notebook.entries.items[0].raw_bytes.bytes = "";\n'
                    "    const block = &shell.notebook.command_output_blocks.items[0];\n"
                    "    _ = block;\n"
                    "    try shell.notebook.command_output_blocks\n"
                    "        .append(alloc, b);\n"
                    "}\n"
                    "fn read(shell: *S) usize {\n"
                    "    for (shell.notebook.entries.items) |entry| _ = entry;\n"
                    "    if (shell.notebook.tool_details.items[0].x == 1) return 0;\n"
                    "    return shell.notebook.tool_details.items.len;\n"
                    "}\n"
                    "// shell.notebook.entries.append(alloc, e) in a note\n"
                    'const note = "&shell.notebook.entries";\n'
                ),
                "src/ui/transcript/store.zig": "fn add(self: *S) !void {\n    try self.notebook.entries.append(alloc, e);\n}\n",
            }
        )
        result = repo.check("transcript-write")
        self.assertEqual(1, result.returncode, result.stderr)
        found = [line for line in result.stderr.splitlines() if line.startswith(b"src/")]
        self.assertEqual(
            [
                b"src/ui/transcript/painter.zig:2:     var removed = shell.notebook.entries.orderedRemove(index);",
                b'src/ui/transcript/painter.zig:6:     shell.notebook.entries.items[0].raw_bytes.bytes = "";',
                b"src/ui/transcript/painter.zig:7:     const block = &shell.notebook.command_output_blocks.items[0];",
                b"src/ui/transcript/painter.zig:9:     try shell.notebook.command_output_blocks",
                b"src/ui/transcript/runtime.zig:13:         for (self.notebook.tool_details.items, 0..) |*detail, i| detail.x = i;",
                b"src/ui/transcript/runtime.zig:16:         const detail = self.toolDetailPtr(id) orelse return;",
            ],
            found,
        )

    def test_a_write_through_a_local_name_for_a_notebook_list_fails_the_transcript_write_rule(self) -> None:
        # The ship gate of #5047: two writes went through a local name for
        # the entries, a pointer into them and a method that hides one, and
        # the rule saw neither.
        repo = Repo(self)
        repo.write(
            {
                "src/ui/ask_presentation.zig": (
                    "fn markTurnEnd(self: *R) void {\n"
                    "    const entries = self.shell.notebook.entries.items;\n"
                    "    entries[entries.len - 1].hideInline();\n"
                    "}\n"
                ),
                "src/ui/transcript/painter.zig": (
                    "fn mark(self: *T) void {\n"
                    "    const entries = self.notebook.entries.items;\n"
                    "    const last = &entries[entries.len - 1];\n"
                    "    last.operational = true;\n"
                    "}\n"
                    "fn forms(self: *T) void {\n"
                    "    var details = self.notebook.tool_details.items;\n"
                    "    details[0].x = 1;\n"
                    "    for (details) |*detail| detail.x = 2;\n"
                    "    @memset(details, undefined);\n"
                    "    const list = &self.notebook.command_output_blocks;\n"
                    "    list.clearRetainingCapacity();\n"
                    "    self.notebook.entries.items[0].assistant_turn.segments.text.appendSlice(alloc, t);\n"
                    "    self.notebook.entries.items[1].hideInline();\n"
                    "    self.notebook.entries.items.len = 0;\n"
                    "}\n"
                    "fn reads(self: *T, into: *O) !usize {\n"
                    "    const entries = self.notebook.entries.items;\n"
                    "    for (entries) |entry| _ = entry.id();\n"
                    "    try into.entries.appendSlice(alloc, entries);\n"
                    "    if (entries[0].id() == 1) return entries.len;\n"
                    "    return self.notebook.entries.items.len;\n"
                    "}\n"
                ),
                "src/ui/transcript/store.zig": (
                    "fn hide(self: *S) void {\n"
                    "    const entries = self.notebook.entries.items;\n"
                    "    entries[0].hideInline();\n"
                    "}\n"
                ),
                "benchmarks/approval_review.zig": "fn fill(r: *R) !void {\n    try r.notebook.entries.append(alloc, e);\n}\n",
                "benchmarks/other.zig": "fn fill(r: *R) !void {\n    const entries = &r.notebook.entries;\n    try entries.append(alloc, e);\n}\n",
            }
        )
        result = repo.check("transcript-write")
        self.assertEqual(1, result.returncode, result.stderr)
        found = [line for line in result.stderr.splitlines() if line.startswith((b"src/", b"benchmarks/"))]
        self.assertEqual(
            [
                b"src/ui/ask_presentation.zig:3:     entries[entries.len - 1].hideInline();",
                b"src/ui/transcript/painter.zig:3:     const last = &entries[entries.len - 1];",
                b"src/ui/transcript/painter.zig:8:     details[0].x = 1;",
                b"src/ui/transcript/painter.zig:9:     for (details) |*detail| detail.x = 2;",
                b"src/ui/transcript/painter.zig:10:     @memset(details, undefined);",
                b"src/ui/transcript/painter.zig:11:     const list = &self.notebook.command_output_blocks;",
                b"src/ui/transcript/painter.zig:12:     list.clearRetainingCapacity();",
                b"src/ui/transcript/painter.zig:13:     self.notebook.entries.items[0].assistant_turn.segments.text.appendSlice(alloc, t);",
                b"src/ui/transcript/painter.zig:14:     self.notebook.entries.items[1].hideInline();",
                b"src/ui/transcript/painter.zig:15:     self.notebook.entries.items.len = 0;",
                b"benchmarks/other.zig:2:     const entries = &r.notebook.entries;",
                b"benchmarks/other.zig:3:     try entries.append(alloc, e);",
            ],
            found,
        )

    def test_only_the_worker_reads_or_writes_its_turn_settings_outside_tests(self) -> None:
        # The deep review of #4531: hosts changed agent_turn_settings with no
        # lock while the worker thread read them, also in code below a test.
        repo = Repo(self)
        repo.write(
            {
                "src/core/agent/worker_runtime.zig": "fn fastMode(self: *W) bool {\n    return self.agent_turn_settings.fast_mode;\n}\n",
                "src/core/session/speed.zig": (
                    "fn set(agent: *Agent) void {\n"
                    "    agent.worker.agent_turn_settings.ultrafast_mode = false;\n"
                    "}\n"
                    'test "t" {\n'
                    "    agent.worker.agent_turn_settings.fast_mode = true;\n"
                    "}\n"
                    "fn later(agent: *Agent) bool {\n"
                    "    return agent.worker.agent_turn_settings.fast_mode;\n"
                    "}\n"
                    'const note = "agent.worker.agent_turn_settings";\n'
                    "// .agent_turn_settings in a note\n"
                    "const Fake = struct {\n"
                    "    agent_turn_settings: u8 = 0,\n"
                    "};\n"
                    # The field named by a string (the gate of #4615).
                    "fn byName(agent: *Agent) bool {\n"
                    '    return @field(agent.worker, "agent_turn_settings").fast_mode;\n'
                    "}\n"
                    "// @field(agent.worker, \"agent_turn_settings\") in a note\n"
                    'const field_note = "@field(worker, agent_turn_settings_name)";\n'
                    # A call in the first argument closes a parenthesis before the name.
                    "fn byCall(app: *App) bool {\n"
                    '    return @field(app.agent().worker, "agent_turn_settings").fast_mode;\n'
                    "}\n"
                    # The name after the statement ends is not the field's.
                    "fn other(app: *App) void {\n"
                    '    _ = @field(app, "foo"); const s = "agent_turn_settings";\n'
                    "}\n"
                    # Zig's parser reads each call whole (the deep review of
                    # #5055): split over lines by zig fmt, with a space before
                    # its parenthesis, or in a labeled block, and not a name
                    # beside the call.
                    "fn wrapped(app: *App) bool {\n"
                    "    return @field(\n"
                    "        app.agent().worker,\n"
                    '        "agent_turn_settings",\n'
                    "    ).fast_mode;\n"
                    "}\n"
                    "fn spaced(app: *App) bool {\n"
                    '    return @field (app.agent().worker, "agent_turn_settings").fast_mode;\n'
                    "}\n"
                    "fn tuple(other: anytype) void {\n"
                    '    _ = .{ @field(other, "foo"), "agent_turn_settings" };\n'
                    "}\n"
                    "fn labeled(app: *App) bool {\n"
                    "    return blk: {\n"
                    '        const s = @field(app.agent().worker, "agent_turn_settings");\n'
                    "        break :blk s.fast_mode;\n"
                    "    };\n"
                    "}\n"
                    'test "u" {\n'
                    '    _ = @field(worker, "agent_turn_settings");\n'
                    "}\n"
                    # The name through a constant, as Zig reads it.
                    "fn byConstant(app: *App) bool {\n"
                    '    const name = "agent_turn_settings";\n'
                    "    return @field(app.agent().worker, name).fast_mode;\n"
                    "}\n"
                    # A name given at comptime, as the old pattern found it.
                    "fn byComptime(w: anytype) void {\n"
                    '    _ = @field(w, comptime "agent_turn_settings");\n'
                    "}\n"
                    # Each name an argument can give: either branch, or the
                    # joined sides of `++`. A name it cannot give is not one.
                    "fn joined(w: anytype, c: bool) void {\n"
                    '    _ = @field(w, "agent_turn_settings" ++ "");\n'
                    '    _ = @field(w, if (c) "agent_turn_settings" else "x");\n'
                    '    _ = @field(w, "agent_" ++ "turn_settings");\n'
                    '    _ = @field(w, if (c) "x" else "y");\n'
                    "}\n"
                    # Chains longer than any limit, with the name last.
                    "fn chains(w: anytype) void {\n"
                    f"    _ = @field(w, {LONG_IF_CHAIN});\n"
                    f"    _ = @field(w, {LONG_CAT_CHAIN});\n"
                    "}\n"
                    # A test and production code on one line: only the code
                    # in the test is the test's.
                    'test "same line" {} fn sameLine(w: anytype) void { _ = @field(w, "agent_turn_settings"); }\n'
                    'fn before() void {} test "after" { _ = @field(w, "agent_turn_settings"); }\n'
                    # A constant bound to `++`, `comptime`, or `if`, a `++`
                    # nested to the right past any limit, and a `++` whose
                    # repeated names would fill its limit.
                    'const joined_name = "agent_" ++ "turn_settings";\n'
                    'const comptime_name = comptime "agent_turn_settings";\n'
                    'const picked_name = if (flag) "agent_turn_settings" else "x";\n'
                    "fn throughConstants(w: anytype) void {\n"
                    "    _ = @field(w, joined_name);\n"
                    "    _ = @field(w, comptime_name);\n"
                    "    _ = @field(w, picked_name);\n"
                    f"    _ = @field(w, {RIGHT_NESTED_CAT});\n"
                    f"    _ = @field(w, {REPEATED_CAT});\n"
                    "}\n"
                    # A constant with a quoted name, as Zig reads the name.
                    'const @"quoted name" = "agent_turn_settings";\n'
                    "fn byQuoted(w: anytype) void {\n"
                    '    _ = @field(w, @"quoted name");\n'
                    "}\n"
                ),
            }
        )
        result = repo.check("turn-settings")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b"src/core/session/speed.zig:2:     agent.worker.agent_turn_settings.ultrafast_mode = false;\n", result.stderr)
        self.assertIn(b"src/core/session/speed.zig:8:     return agent.worker.agent_turn_settings.fast_mode;\n", result.stderr)
        self.assertIn(b'src/core/session/speed.zig:16:     return @field(agent.worker, "agent_turn_settings").fast_mode;\n', result.stderr)
        self.assertIn(b'src/core/session/speed.zig:21:     return @field(app.agent().worker, "agent_turn_settings").fast_mode;\n', result.stderr)
        self.assertIn(b"src/core/session/speed.zig:27:     return @field(\n", result.stderr)
        self.assertIn(b'src/core/session/speed.zig:33:     return @field (app.agent().worker, "agent_turn_settings").fast_mode;\n', result.stderr)
        self.assertIn(b'src/core/session/speed.zig:40:         const s = @field(app.agent().worker, "agent_turn_settings");\n', result.stderr)
        self.assertIn(b"src/core/session/speed.zig:49:     return @field(app.agent().worker, name).fast_mode;\n", result.stderr)
        self.assertIn(b'src/core/session/speed.zig:52:     _ = @field(w, comptime "agent_turn_settings");\n', result.stderr)
        for line in (55, 56, 57, 61, 62, 64, 70, 71, 72, 73, 74, 78):
            self.assertIn(f"src/core/session/speed.zig:{line}: ".encode(), result.stderr)
        for line in (b"speed.zig:5:", b"speed.zig:10:", b"speed.zig:11:", b"speed.zig:13:", b"speed.zig:18:", b"speed.zig:19:", b"speed.zig:24:", b"speed.zig:36:", b"speed.zig:45:", b"speed.zig:58:", b"speed.zig:65:", b"worker_runtime.zig"):
            self.assertNotIn(line, result.stderr)

    def test_only_the_capability_resolver_reads_its_catalog_state(self) -> None:
        # The deep review of #4553: two ACP checks read `state == .failed`
        # where the others asked whether the catalog answered.
        repo = Repo(self)
        repo.write(
            {
                "src/core/gateway/gateway_provider.zig": "pub fn answered(self: *const R) bool {\n    return self.state == .loaded;\n}\n",
                "src/acp/speed.zig": (
                    "fn fast(state: *State) bool {\n"
                    "    if (state.capability_resolver.state == .failed) return true;\n"
                    "    return state.capability_resolver.answered();\n"
                    "}\n"
                    'test "t" {\n'
                    "    try expect(resolver.state == .idle);\n"
                    "}\n"
                    'const note = "capability_resolver.state";\n'
                    "// resolver.state in a note\n"
                    "const other = session.state;\n"
                ),
            }
        )
        result = repo.check("capability-resolver")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b"src/acp/speed.zig:2:     if (state.capability_resolver.state == .failed) return true;\n", result.stderr)
        # Tests ask the one rule too.
        self.assertIn(b"src/acp/speed.zig:6:     try expect(resolver.state == .idle);\n", result.stderr)
        for line in (b"speed.zig:3:", b"speed.zig:8:", b"speed.zig:9:", b"speed.zig:10:", b"gateway_provider.zig"):
            self.assertNotIn(line, result.stderr)

    def test_a_request_opened_past_net_proxy_open_is_found(self) -> None:
        repo = Repo(self)
        repo.write(
            {
                "src/gateway/send.zig": "fn send(client: *Client) !void {\n    var req = try client.request(.POST, uri, .{});\n    _ = try client.fetch(.{ .location = .{ .url = url } });\n    _ = posix.system.connect(fd, &addr, len);\n    try std.Io.net.HostName.lookup(host, io, &queue, .{});\n    try std.posix.connect(fd, addr, len);\n    var other = try client.request(verb, uri, .{}, .{});\n    _ = try writer.request(out, id, \"tools/list\", meta);\n}\n",
                "src/core/shared/net_proxy.zig": "    return client.request(method, uri, through);\n",
                "src/gateway/fake.zig": 'test "x" {\n    return client.request(method, uri, options);\n}\n',
            }
        )
        result = repo.check("request-door")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b"src/gateway/send.zig:2:     var req = try client.request(.POST, uri, .{});", result.stderr)
        self.assertIn(b"src/gateway/send.zig:3:     _ = try client.fetch(.{ .location = .{ .url = url } });", result.stderr)
        self.assertIn(b"src/gateway/send.zig:4:     _ = posix.system.connect(fd, &addr, len);", result.stderr)
        self.assertIn(b"src/gateway/send.zig:5:     try std.Io.net.HostName.lookup(host, io, &queue, .{});", result.stderr)
        self.assertIn(b"src/gateway/send.zig:6:     try std.posix.connect(fd, addr, len);", result.stderr)
        self.assertIn(b"src/gateway/send.zig:7:     var other = try client.request(verb, uri, .{}, .{});", result.stderr)
        # Another function named request, such as the MCP wire writer's, is no HTTP request.
        self.assertNotIn(b"send.zig:8:", result.stderr)
        self.assertNotIn(b"net_proxy.zig:", result.stderr)
        self.assertNotIn(b"fake.zig", result.stderr)

    def test_a_request_or_socket_split_over_lines_is_found(self) -> None:
        # The deep review of #4263 found a zig fmt-wrapped request and fetch,
        # and a connectTcp, missed: the check read lines, not calls.
        text = (
            "fn send(client: *Client, c: *Client) !void {\n"
            "    var req = try client.request(\n"
            "        .POST,\n"
            "        uri,\n"
            "        .{},\n"
            "    );\n"
            "    _ = try client.fetch(\n"
            "        .{ .location = .{ .url = url } },\n"
            "    );\n"
            "    const fresh = try c.http.connectTcp(host, port, .plain);\n"
            "    const open = try client.connectTcpOptions(.{ .host = host, .port = port, .protocol = .plain });\n"
            "    const direct = try client.connect(host, port, .tls);\n"
            "    var other = try client.request( // a note\n"
            "        verb,\n"
            "        target_uri,\n"
            "        .{},\n"
            "    );\n"
            "    var stream = try address.connect(io, .{ .mode = .stream });\n"
            "    _ = .{ req, fresh, open, direct, other, stream };\n"
            "}\n"
            "fn more(client: *Client, host_name: HostName, host: HostName, io: Io) !void {\n"
            "    var typed = try std.http.Client.request(client, .GET, uri, .{});\n"
            "    const named = try host_name.connect(io, 443, .{ .mode = .stream });\n"
            "    try host.lookup(io, &queue, .{ .family = null });\n"
            "    _ = .{ typed, named };\n"
            "}\n"
            "fn rest(client: *Client, host_name: HostName, fd: i32) !void {\n"
            "    _ = try host_name.connect(io_mod.getIo(), 443, .{ .mode = .stream });\n"
            "    _ = try client.connectProxied(proxy, host, port, .tls);\n"
            "    _ = std.os.linux.connect(fd, &addr, len);\n"
            "    _ = std.c.getnameinfo(&addr, len, &host_buf, host_len, null, 0, 0);\n"
            "}\n"
            'test "x" {\n'
            "    _ = try client.connectTcp(host, port, .plain);\n"
            "}\n"
        )
        repo = Repo(self)
        repo.write({"src/gateway/send.zig": text})
        result = repo.check("request-door")
        self.assertEqual(1, result.returncode, result.stderr)
        for line in (
            b"src/gateway/send.zig:2:     var req = try client.request(",
            b"src/gateway/send.zig:7:     _ = try client.fetch(",
            b"src/gateway/send.zig:10:     const fresh = try c.http.connectTcp(host, port, .plain);",
            b"src/gateway/send.zig:11:     const open = try client.connectTcpOptions(",
            b"src/gateway/send.zig:12:     const direct = try client.connect(host, port, .tls);",
            b"src/gateway/send.zig:13:     var other = try client.request( // a note",
            # Called on the type, and HostName's methods, which take io first.
            b"src/gateway/send.zig:22:     var typed = try std.http.Client.request(client, .GET, uri, .{});",
            b"src/gateway/send.zig:23:     const named = try host_name.connect(io, 443, .{ .mode = .stream });",
            b"src/gateway/send.zig:24:     try host.lookup(io, &queue, .{ .family = null });",
            # An Io from io_mod, connectProxied, Linux's connect(2), and a reverse lookup.
            b"src/gateway/send.zig:28:     _ = try host_name.connect(io_mod.getIo(), 443, .{ .mode = .stream });",
            b"src/gateway/send.zig:29:     _ = try client.connectProxied(proxy, host, port, .tls);",
            b"src/gateway/send.zig:30:     _ = std.os.linux.connect(fd, &addr, len);",
            b"src/gateway/send.zig:31:     _ = std.c.getnameinfo(&addr, len, &host_buf, host_len, null, 0, 0);",
        ):
            self.assertIn(line, result.stderr)
        # A local socket to fx's own listener, and a call in a test, open no
        # request.
        self.assertNotIn(b"send.zig:18:", result.stderr)
        self.assertNotIn(b"send.zig:34:", result.stderr)

    def test_only_session_write_held_appends_to_a_session_log(self) -> None:
        text = (
            "const Session = struct {\n"
            "    fn writeHeld(self: *Session, events: []const Event) !u64 {\n"
            "        return self.handle.append(events);\n"
            "    }\n"
            "    fn commitAround(self: *Session, events: []const Event) !u64 {\n"
            "        return self.handle.appendAt(\n"
            "            events,\n"
            "            ts,\n"
            "        );\n"
            "    }\n"
            "};\n"
            "fn importLines(handle: *sm.Session, events: []const Event) !u64 {\n"
            "    return handle.append(events);\n"
            "}\n"
            'test "x" {\n'
            "    _ = try s.handle.append(&.{});\n"
            "}\n"
        )
        repo = Repo(self)
        repo.write({"src/core/session/session_adapter.zig": text, "src/core/session_manager/api.zig": "fn f(h: *Handle) !void {\n    _ = try h.handle.append(&.{});\n}\n"})
        result = repo.check("session-log-writer")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b"src/core/session/session_adapter.zig:6:         return self.handle.appendAt(", result.stderr)
        # A handle in a plain name, such as a parameter, too.
        self.assertIn(b"src/core/session/session_adapter.zig:13:     return handle.append(events);", result.stderr)
        self.assertNotIn(b"session_adapter.zig:3:", result.stderr)
        self.assertNotIn(b"session_adapter.zig:16:", result.stderr)
        self.assertNotIn(b"api.zig", result.stderr)


class GatewayRoutingTests(unittest.TestCase):
    def test_routing_set_by_hand_is_found_in_code_and_tests_and_not_in_its_own_file(self) -> None:
        text = (
            "fn config(provider: ProviderId, settings: Settings) Config {\n"
            "    return .{\n"
            "        .provider_order = if (provider == .gateway) settings.provider_order else &.{},\n"
            "        .provider_strict = provider == .gateway and settings.provider_strict,\n"
            "        .gateway_routing = .on(provider, settings.provider_order, settings.provider_strict),\n"
            "    };\n"
            "}\n"
            "fn summary(provider_options: *Options, settings: Settings) void {\n"
            "    provider_options.provider_order = settings.provider_order;\n"
            "    if (provider_options.provider_strict == settings.provider_strict) return;\n"
            "}\n"
            "// provider_options.provider_order = settings.provider_order;\n"
            'test "x" {\n'
            "    if (job.provider == .gateway) options.provider_strict = true;\n"
            "}\n"
        )
        repo = Repo(self)
        repo.write({"src/core/app/agent.zig": text, "src/core/config/model_capabilities.zig": "fn apply(routed: *Options) void {\n    routed.provider_order = order;\n    options.provider_strict = strict;\n}\n"})
        result = repo.check("gateway-routing")
        self.assertEqual(1, result.returncode, result.stderr)
        for line in (3, 4, 9, 14):
            self.assertIn(f"src/core/app/agent.zig:{line}: ".encode(), result.stderr)
        # GatewayRouting.on, a comparison, and a comment are not hand routing,
        # and GatewayRouting's own file may route.
        for line in (5, 10, 12):
            self.assertNotIn(f"src/core/app/agent.zig:{line}: ".encode(), result.stderr)
        self.assertNotIn(b"model_capabilities.zig:", result.stderr)


class LiveSteeringTests(unittest.TestCase):
    """State.step is the live steering module's only operation."""

    DOOR = "src/core/live_steering/live_steering.zig"

    def check(self, files: dict[str, str]) -> subprocess.CompletedProcess[bytes]:
        repo = Repo(self)
        repo.write(files)
        return repo.check("live-steering")

    def test_the_one_operation_its_types_constants_and_tests_pass(self) -> None:
        door = (
            'const std = @import("std");\n'
            "const delivery = @import(\"delivery.zig\");\n"
            "pub const max_inputs: usize = 64;\n"
            "pub const max_effects: usize = max_inputs + 1;\n"
            "pub const Id = u64;\n"
            "pub const Event = union(enum) { accept: Id, close };\n"
            "pub const State = struct {\n"
            "    count: usize = 0,\n"
            "    pub fn step(self: *State, event: Event) usize {\n"
            "        return delivery.decide(self.count, event == .close);\n"
            "    }\n"
            "    fn helper() void {}\n"
            "};\n"
            "// pub fn second() void {}\n"
            'const text = "pub fn second() void {}";\n'
            'test "x" {\n'
            "    _ = std;\n"
            "}\n"
        )
        inner = "pub fn decide(count: usize, closing: bool) usize {\n    return if (closing) 0 else count;\n}\n"
        result = self.check({self.DOOR: door, "src/core/live_steering/delivery.zig": inner})
        self.assertEqual(0, result.returncode, result.stderr)

    def test_a_second_public_function_is_found_at_any_depth(self) -> None:
        door = (
            "pub const State = struct {\n"
            "    pub fn step(self: *State) void {\n"
            "        _ = self;\n"
            "    }\n"
            "    pub fn peek(self: *const State) usize {\n"
            "        _ = self;\n"
            "        return 0;\n"
            "    }\n"
            "};\n"
            "pub fn decide() void {}\n"
            "pub const Decision = struct {\n"
            "    pub inline fn effects() void {}\n"
            "};\n"
        )
        result = self.check({self.DOOR: door})
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b"State.step is the only operation", result.stderr)
        for line in (5, 10, 12):
            self.assertIn(f"{self.DOOR}:{line}: ".encode(), result.stderr)
        self.assertNotIn(f"{self.DOOR}:2: ".encode(), result.stderr)

    def test_a_re_export_is_a_second_operation(self) -> None:
        door = (
            "const delivery = @import(\"delivery.zig\");\n"
            "pub const State = struct {\n"
            "    pub fn step(self: *State) void {\n"
            "        _ = self;\n"
            "    }\n"
            "};\n"
            "pub const decide = State.step;\n"
            "pub const Queue = delivery.Queue;\n"
            "pub const inner = @import(\"delivery.zig\");\n"
            "pub const pointer = &State.step;\n"
        )
        result = self.check({self.DOOR: door, "src/core/live_steering/delivery.zig": "pub const Queue = struct {};\n"})
        self.assertEqual(1, result.returncode, result.stderr)
        for line in (7, 8, 9, 10):
            self.assertIn(f"{self.DOOR}:{line}: ".encode(), result.stderr)

    def test_a_method_on_a_type_in_a_private_file_is_found(self) -> None:
        inner = (
            "pub fn decide() void {}\n"
            "pub const Queue = struct {\n"
            "    pub fn push(queue: *Queue) void {\n"
            "        _ = queue;\n"
            "    }\n"
            "    pub inline fn pop() void {}\n"
            "};\n"
        )
        result = self.check({self.DOOR: "", "src/core/live_steering/delivery.zig": inner})
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b"has no public methods", result.stderr)
        self.assertIn(b"src/core/live_steering/delivery.zig:3: ", result.stderr)
        self.assertIn(b"src/core/live_steering/delivery.zig:6: ", result.stderr)
        self.assertNotIn(b"src/core/live_steering/delivery.zig:1: ", result.stderr)

    def test_an_import_of_a_private_file_from_outside_is_found(self) -> None:
        result = self.check({
            self.DOOR: "",
            "src/core/live_steering/delivery.zig": "",
            "src/core/app/host.zig": 'const delivery = @import("../live_steering/delivery.zig");\n',
        })
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b"src/core/app/host.zig:1:@import", result.stderr)

    def test_a_wait_or_a_clock_in_its_code_is_found(self) -> None:
        door = "fn wait(io: std.Io) void {\n    io.sleep(.fromMilliseconds(5), .awake) catch {};\n}\nconst t = std.time.Instant;\n"
        result = self.check({self.DOOR: door})
        self.assertEqual(1, result.returncode, result.stderr)
        for line in (1, 4):
            self.assertIn(f"{self.DOOR}:{line}: ".encode(), result.stderr)


class SessionStoreTests(unittest.TestCase):
    def test_the_rule_lists_no_site_that_reaches_a_store(self) -> None:
        # Sink PR 3a listed the snapshot store's sites, and sink PR 3b moved
        # them behind the sink: no site of src/acp may reach a store now.
        for check in check_boundaries.RULES["session-store"]:
            self.assertEqual((), getattr(check, "allowed_in", ()))
            self.assertEqual((), getattr(check, "allowed_decls", ()))

    def test_a_store_import_or_a_reach_into_the_session_log_in_src_acp_is_found(self) -> None:
        repo = Repo(self)
        repo.write(
            {
                "src/acp/new.zig": (
                    'const libfx_journal = @import("../core/session/libfx_journal.zig");\n'
                    "fn any(session: anytype) void {\n"
                    "    switch (session.sink) {\n"
                    "        inline else => |payload| _ = payload,\n"
                    "    }\n"
                    '    _ = @field(session.sink, "v2");\n'
                    "}\n"
                    "// switch (session.sink) in a comment\n"
                    "fn flush(state: anytype, session: anytype) void {\n"
                    "    _ = beginOutboundRequest(state, .journal);\n"
                    "    _ = session.sink.journal;\n"
                    "}\n"
                    'test "t" {\n'
                    "    switch (session.sink) {}\n"
                    "}\n"
                    'extern "fx" fn fx_session_load(id_ptr: [*]const u8, id_len: usize) i32;\n'
                    'const load = @extern(*const fn () callconv(.c) i32, .{ .name = "fx_session_load" });\n'
                    'extern "\\x66x" fn fx_session_list(response_ptr: [*]u8, response_cap: usize) i32;\n'
                    'extern "\\u{66}\\u{78}" fn fx_session_remove(id_ptr: [*]const u8, id_len: usize) i32;\n'
                    'const note = "an external store";\n'
                    "const store_pick = server.has_v2_session_store;\n"
                    "const log_pick = runtime_profile.host.durable_sessions;\n"
                    # A call before the sink, or in @field's first argument.
                    "fn bypass(app: anytype) void {\n"
                    "    switch (app.session().sink) {\n"
                    "        inline else => |x| _ = x,\n"
                    "    }\n"
                    '    _ = @field(getSink(a, b), "v2");\n'
                    "    switch (kind) { .a => keep(sink) }\n"
                    "}\n"
                    # Zig's parser reads each call and operand whole (the deep
                    # review of #5055): split over lines by zig fmt, with a
                    # comment in it, a struct literal in its operand, a deref,
                    # or a name escaped in its string. A "v2" beside a call, a
                    # switch in a string, or a sink past the operand is not.
                    "fn wrapped(app: anytype, other: anytype, ptr: anytype) void {\n"
                    "    _ = @field(\n"
                    "        session.sink,\n"
                    '        "v2",\n'
                    "    );\n"
                    "    _ = @field(\n"
                    "        getSink(a, b),\n"
                    '        "v2",\n'
                    "    );\n"
                    "    switch (\n"
                    "        session.sink\n"
                    "    ) {\n"
                    "        inline else => |x| _ = x,\n"
                    "    }\n"
                    "    switch (app\n"
                    "        .session() // the open session\n"
                    "        .sink) {\n"
                    "        inline else => |x| _ = x,\n"
                    "    }\n"
                    "    switch (app.session().sink) // the open session\n"
                    "    {\n"
                    "        inline else => |x| _ = x,\n"
                    "    }\n"
                    "    switch (pick(.{ .a = 1 }).sink) {\n"
                    "        inline else => |x| _ = x,\n"
                    "    }\n"
                    "    switch (ptr.sink.*) {\n"
                    "        inline else => |x| _ = x,\n"
                    "    }\n"
                    '    _ = @field (session.sink, "\\x762");\n'
                    '    _ = keep(@field(other, "id"), "v2");\n'
                    '    if (ok("switch (a)") or sink) {}\n'
                    '    _ = .{ @field(other, "foo"), "v2" };\n'
                    "}\n"
                    # An operand behind `try`, as the old pattern found it.
                    "fn tried(app: anytype) !void {\n"
                    "    switch (try app.session().sink) {\n"
                    "        inline else => |x| _ = x,\n"
                    "    }\n"
                    "}\n"
                    # Each value an operand or a name can be: either side of
                    # `orelse` or `catch`, either branch, or `++` joined.
                    "fn fallback(app: anytype, other: anytype, c: bool) !void {\n"
                    "    switch (other orelse app.sink) {\n"
                    "        inline else => |x| _ = x,\n"
                    "    }\n"
                    "    switch (app.open() catch sink) {\n"
                    "        inline else => |x| _ = x,\n"
                    "    }\n"
                    '    _ = @field(app, "v2" ++ "");\n'
                    '    _ = @field(app, if (c) "v2" else "x");\n'
                    "    switch (if (c) other else other) {\n"
                    "        else => {},\n"
                    "    }\n"
                    "}\n"
                    # A chain longer than any limit, with the sink last.
                    "fn chain() void {\n"
                    f"    switch ({LONG_ORELSE_CHAIN}) {{\n"
                    "        inline else => |x| _ = x,\n"
                    "    }\n"
                    "}\n"
                    # The names in a string are text, not code.
                    'const words = "extern @extern( durable_sessions has_v2_session_store";\n'
                    # An optional's payload, a quoted name, and a labeled switch.
                    "fn forms(app: anytype, ptr: anytype) void {\n"
                    "    switch (ptr.sink.?) {\n"
                    "        inline else => |x| _ = x,\n"
                    "    }\n"
                    '    switch (app.@"sink") {\n'
                    "        inline else => |x| _ = x,\n"
                    "    }\n"
                    "    blk: switch (app.sink) {\n"
                    "        inline else => |x| break :blk x,\n"
                    "    }\n"
                    "}\n"
                    # The store picks named by a string, which @field takes.
                    'const by_field = @field(runtime_profile.host, "durable_sessions");\n'
                    'const by_name = @field(server, "has_v2_session_store");\n'
                ),
                "src/acp/snapshot.zig": (
                    'const store = @import("../core/session/js_host_session_store.zig");\n'
                    "fn kept(session: anytype) bool {\n"
                    "    return session.sink.keeps(.whole_session);\n"
                    "}\n"
                    'const persistence = @import("../core/session/session_persistence.zig");\n'
                    'const journal_wait = @import("../core/hosts/js_host_journal.zig");\n'
                ),
                "src/core/session/session_sink.zig": "fn journalOf(sink: anytype) void {\n    switch (sink) {}\n}\n",
            }
        )
        result = repo.check("session-store")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b'src/acp/new.zig:1:@import("../core/session/libfx_journal.zig")', result.stderr)
        self.assertIn(b'src/acp/snapshot.zig:1:@import("../core/session/js_host_session_store.zig")', result.stderr)
        self.assertIn(b'src/acp/snapshot.zig:5:@import("../core/session/session_persistence.zig")', result.stderr)
        self.assertIn(b'src/acp/snapshot.zig:6:@import("../core/hosts/js_host_journal.zig")', result.stderr)
        for line in (3, 6, 16, 17, 18, 19, 21, 22, 24, 27, 31, 35, 39, 44, 49, 53, 56, 59, 65, 70, 73, 76, 77, 83, 89, 92, 95, 99, 100):
            self.assertIn(f"src/acp/new.zig:{line}: ".encode(), result.stderr)
        self.assertNotIn(b"src/acp/new.zig:20: ", result.stderr)
        # A comment, an outbound request's kind, a test, the fact a snapshot
        # keeps, and the sink itself are not. Nor is a reach into the
        # journal's or the snapshot store's case: those cases are opaque, so
        # the build refuses it.
        for line in (b"new.zig:8:", b"new.zig:10:", b"new.zig:11:", b"new.zig:14:", b"new.zig:28:", b"new.zig:60:", b"new.zig:61:", b"new.zig:62:", b"new.zig:78:", b"new.zig:87:", b"snapshot.zig:3:", b"session_sink.zig:"):
            self.assertNotIn(line, result.stderr)


class ThreadStartTests(unittest.TestCase):
    def test_a_raw_thread_start_or_detach_outside_the_list_is_found(self) -> None:
        listed_path, listed_function = check_boundaries.THREAD_STARTS_BEFORE[1]
        repo = Repo(self)
        repo.write(
            {
                "src/core/worker.zig": (
                    'const std = @import("std");\n'
                    "const Thread = std.Thread;\n"
                    "fn start() !void {\n"
                    "    const thread = try std.Thread.spawn(.{}, run, .{});\n"
                    "    thread.detach();\n"
                    "}\n"
                    "fn startAgain() !void {\n"
                    "    const t = try Thread.spawn(.{}, run, .{});\n"
                    "    t.join();\n"
                    "}\n"
                    "fn owned(io: std.Io) !void {\n"
                    "    var task = try io.concurrent(run, .{});\n"
                    "    task.await(io);\n"
                    "}\n"
                    'test "x" {\n'
                    "    const thread = try std.Thread.spawn(.{}, run, .{});\n"
                    "    thread.detach();\n"
                    "}\n"
                ),
                # A function the rule lists keeps its start until it moves.
                listed_path: f'const std = @import("std");\nfn {listed_function}() !void {{\n    _ = try std.Thread.spawn(.{{}}, run, .{{}});\n}}\n',
            }
        )
        result = repo.check("thread-start")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b"src/core/worker.zig:4:     const thread = try std.Thread.spawn(.{}, run, .{});", result.stderr)
        self.assertIn(b"src/core/worker.zig:5:     thread.detach();", result.stderr)
        self.assertIn(b"src/core/worker.zig:8:     const t = try Thread.spawn(.{}, run, .{});", result.stderr)
        self.assertNotIn(b"worker.zig:12:", result.stderr)
        self.assertNotIn(b"worker.zig:16:", result.stderr)
        self.assertNotIn(listed_path.encode(), result.stderr)

    def test_a_start_after_the_first_test_is_found_unless_a_test_holds_it(self) -> None:
        # FXC-3695: the rule read only the code above a file's first test, so
        # a start in a function after it, outside every test, was never seen.
        repo = Repo(self)
        repo.write(
            {
                "src/core/worker.zig": (
                    'const std = @import("std");\n'
                    'test "first" {}\n'
                    "fn later() !void {\n"
                    "    const thread = try std.Thread.spawn(.{}, run, .{});\n"
                    "    thread.detach();\n"
                    "}\n"
                    'test "second" {\n'
                    "    const thread = try std.Thread.spawn(.{}, run, .{});\n"
                    "    thread.detach();\n"
                    "}\n"
                ),
            }
        )
        result = repo.check("thread-start")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b"src/core/worker.zig:4:     const thread = try std.Thread.spawn(.{}, run, .{});", result.stderr)
        self.assertIn(b"src/core/worker.zig:5:     thread.detach();", result.stderr)
        self.assertNotIn(b"worker.zig:8:", result.stderr)
        self.assertNotIn(b"worker.zig:9:", result.stderr)


class WorkerWaitTests(unittest.TestCase):
    def test_a_wait_on_the_worker_condition_outside_its_wait_methods_is_found(self) -> None:
        # FXC-3456: a permission wait on worker_cond spun in the browser
        # terminal, whose one thread no condition wait can wake.
        repo = Repo(self)
        repo.write(
            {
                "src/core/agent/worker_runtime.zig": (
                    'const std = @import("std");\n'
                    "fn waitForChange(self: *W) !void {\n"
                    "    try self.worker_cond.wait(io, &self.worker_mutex);\n"
                    "}\n"
                    "fn waitForChangeTimeout(self: *W, timeout: std.Io.Timeout) !void {\n"
                    "    try self.worker_cond.waitTimeout(io, &self.worker_mutex, timeout);\n"
                    "}\n"
                    "fn waitForChangeUntil(self: *W, timeout: std.Io.Timeout, ready: anytype) !bool {\n"
                    "    return cond_wait.waitUntil(io, &self.worker_cond, &self.worker_mutex, timeout, ready);\n"
                    "}\n"
                    "fn waitForAnswer(self: *W) void {\n"
                    "    self.worker_cond.wait(io, &self.worker_mutex) catch {};\n"
                    "}\n"
                    'test "x" {\n'
                    "    try runtime.worker_cond.wait(io, &runtime.worker_mutex);\n"
                    "}\n"
                ),
                "src/core/subagent/owner.zig": (
                    "fn waitForStop(worker: *W) void {\n"
                    "    worker.worker_cond.waitTimeout(io, &worker.worker_mutex, deadline) catch {};\n"
                    "    _ = cond_wait.waitUntil(io, &worker.worker_cond, &worker.worker_mutex, limit, Ready{});\n"
                    "    _ = cond_wait.waitUntil(io, &box.changed, &box.mutex, limit, Ready{});\n"
                    "    worker.worker_cond.broadcast(io);\n"
                    "}\n"
                ),
            }
        )
        result = repo.check("worker-wait")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b"src/core/agent/worker_runtime.zig:12:     self.worker_cond.wait(io, &self.worker_mutex) catch {};", result.stderr)
        self.assertIn(b"src/core/subagent/owner.zig:2:     worker.worker_cond.waitTimeout(io, &worker.worker_mutex, deadline) catch {};", result.stderr)
        self.assertIn(b"src/core/subagent/owner.zig:3:", result.stderr)
        for line in (b"worker_runtime.zig:3:", b"worker_runtime.zig:6:", b"worker_runtime.zig:9:", b"worker_runtime.zig:15:", b"owner.zig:4:", b"owner.zig:5:"):
            self.assertNotIn(line, result.stderr)


class CallRulesBelowTheFirstTestTests(unittest.TestCase):
    """#5335's review: request-door, session-log-writer, and worker-wait read
    only the calls above each file's first test, so production code after it
    was never checked."""

    def test_a_request_after_the_first_test_is_found_but_not_in_a_fixture_the_rule_lists(self) -> None:
        repo = Repo(self)
        repo.write(
            {
                "src/gateway/client.zig": (
                    "fn open(client: *Client) !void {\n"
                    "    _ = try client.request(.GET, uri, .{});\n"
                    "}\n"
                    'test "first" {\n'
                    "    _ = try client.request(.GET, uri, .{});\n"
                    "}\n"
                    "const RequestOpenProbe = struct {\n"
                    "    fn open(self: *@This(), client: *Client) !void {\n"
                    "        _ = try client.request(.GET, uri, .{});\n"
                    "    }\n"
                    "};\n"
                    "fn later(client: *Client) !void {\n"
                    "    _ = try client.request(.GET, uri, .{});\n"
                    "}\n"
                ),
            }
        )
        result = repo.check("request-door")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b"src/gateway/client.zig:13:     _ = try client.request(.GET, uri, .{});", result.stderr)
        # The listed fixture's method shares a name with the file's own open,
        # which the rule still checks.
        self.assertIn(b"src/gateway/client.zig:2:     _ = try client.request(.GET, uri, .{});", result.stderr)
        self.assertNotIn(b"client.zig:5:", result.stderr)
        self.assertNotIn(b"client.zig:9:", result.stderr)

    def test_a_call_or_a_pattern_beside_a_test_on_its_line_is_the_module_s(self) -> None:
        # The deep review of #5368: a door scan took a test's whole first and
        # last lines as the test's, so a call before the test on its first
        # line, or after it on its last, went unchecked.
        request = "_ = try client.request(.GET, uri, .{});"
        for text in (
            f'fn open(client: *Client) !void {{ {request} }} test "t" {{}}\n',
            f'test "t" {{}} fn late(client: *Client) !void {{ {request} }}\n',
        ):
            with self.subTest(text=text):
                repo = Repo(self)
                repo.write({"src/gateway/client.zig": text})
                result = repo.check("request-door")
                self.assertEqual(1, result.returncode, result.stderr)
                self.assertIn(f"src/gateway/client.zig:1: {text.rstrip()}".encode(), result.stderr)
        repo = Repo(self)
        repo.write({"src/gateway/client.zig": f'test "t" {{ {request} }}\n'})
        result = repo.check("request-door")
        self.assertEqual(0, result.returncode, result.stderr)
        # A rule's line patterns read the code outside the tests the same way.
        # The deep review of #5398: `orderedRemove` is a call the rule also
        # finds by its name, so a write that only a line pattern finds and one
        # through a local name, which only the alias patterns find, each check
        # the line view's test spans on their own.
        remove = "var removed = shell.notebook.entries.orderedRemove(index); _ = &removed;"
        assign = "shell.notebook.entries.items[0].kind = .text;"
        alias = "const entries = shell.notebook.entries.items; entries[0].kind = .text;"
        self.assertFalse(any(re.search(pattern, alias) for pattern in check_boundaries.TRANSCRIPT_WRITE_PATTERNS))
        for write in (remove, assign, alias):
            for text, code in (
                (f'fn drop(shell: *S, index: usize) void {{ {write} }} test "t" {{}}\n', 1),
                (f'test "t" {{}} fn drop(shell: *S, index: usize) void {{ {write} }}\n', 1),
                (f'test "t" {{ {write} }}\n', 0),
            ):
                with self.subTest(text=text):
                    repo = Repo(self)
                    repo.write({"src/ui/transcript/painter.zig": text})
                    result = repo.check("transcript-write")
                    self.assertEqual(code, result.returncode, result.stderr)

    def test_each_declaration_a_door_scan_lists_is_a_private_one_that_only_tests_use(self) -> None:
        # The deep review of #5354: a listed declaration that is gone, made
        # pub, or used by production code would let its rule pass code it
        # must check, and the checker itself only needs the file to exist.
        # The deep review of #5398: a Scan's `allowed_in` names the same kind
        # of test helper, such as the indexer rule's `runGitForTest`. The deep
        # review of #5480: each entry must also still allow something its rule
        # finds, as a door scan's `allowed_in` entries must.
        tree = check_boundaries.Tree(ROOT)
        checked = 0
        for name, rules in check_boundaries.RULES.items():
            for rule in rules:
                if isinstance(rule, check_boundaries.DoorScan):
                    field, run = "allowed_decls", check_boundaries.door_scan
                elif isinstance(rule, check_boundaries.Scan):
                    field, run = "allowed_in", check_boundaries.scan
                else:
                    continue
                listed = getattr(rule, field)
                if not listed:
                    continue
                read = zig_facts.read(ROOT, sorted({path for path, _ in listed}))
                for index, (path, decl) in enumerate(listed):
                    with self.subTest(name, path=path, decl=decl):
                        self.assertTrue(in_sources(path, rule.sources), f"{path} is outside the rule's sources")
                        facts = read[path]
                        found = [entry for entry in facts.decls if entry[4] == decl and not entry[2]]
                        self.assertTrue(found, f"{path} declares no {decl} at its top level")
                        self.assertFalse(any(entry[3] for entry in found), f"{path}: {decl} is pub")
                        self.assertIn(decl, test_only_declarations(facts), f"{path}: {decl} is unused, or code outside the tests uses it")
                        rest = tuple(entry for at, entry in enumerate(listed) if at != index)
                        unlisted = dataclasses.replace(rule, sources=(path,), **{field: rest})
                        self.assertTrue(run(tree, unlisted), f"{path}: the rule finds nothing that the entry for {decl} allows")
                        checked += 1
        self.assertGreater(checked, 3)

    def test_a_test_only_declaration_is_private_and_used_only_by_tests(self) -> None:
        # The deep review of #5398: the real-tree check above trusts this
        # helper, so each way a declaration can fail it is tested here.
        for source, expected in (
            # A helper that only a test calls, and one that only it calls.
            ('fn inner() void {}\nfn helper() void {\n    inner();\n}\ntest "t" {\n    helper();\n}\n', {"inner", "helper"}),
            # A helper that calls itself is still the test's.
            ('fn walk(n: u8) void {\n    if (n > 0) walk(n - 1);\n}\ntest "t" {\n    walk(2);\n}\n', {"walk"}),
            # Production code uses it, so it and what it alone reaches are not.
            ('fn inner() void {}\nfn helper() void {\n    inner();\n}\nfn run() void {\n    helper();\n}\ntest "t" {\n    helper();\n}\n', set()),
            # Code outside the file can reach it.
            ('pub fn helper() void {}\ntest "t" {\n    helper();\n}\n', set()),
            ('export fn helper() void {}\ntest "t" {\n    helper();\n}\n', set()),
            # Nothing uses it.
            ('fn helper() void {}\ntest "t" {}\n', set()),
            # Two declarations that use only each other.
            ('fn ping() void {\n    pong();\n}\nfn pong() void {\n    ping();\n}\ntest "t" {}\n', set()),
            # Two tests use it, or only the second test does.
            ('fn helper() void {}\ntest "a" {\n    helper();\n}\ntest "b" {\n    helper();\n}\n', {"helper"}),
            ('fn helper() void {}\ntest "a" {}\ntest "b" {\n    helper();\n}\n', {"helper"}),
            # A comment or a string that names it is no use: one in production
            # code leaves it the tests', and one in a test does not make it theirs.
            ('fn helper() void {}\nfn run() void {\n    // helper();\n}\ntest "t" {\n    helper();\n}\n', {"helper"}),
            ('fn helper() void {}\nfn run() void {\n    _ = "helper";\n}\ntest "t" {\n    helper();\n}\n', {"helper"}),
            ('fn helper() void {}\ntest "t" {\n    // helper();\n}\n', set()),
            ('fn helper() void {}\ntest "t" {\n    _ = "helper";\n}\n', set()),
        ):
            with self.subTest(source=source):
                self.assertEqual(expected, test_only_declarations(zig_facts.read_text(source)))

    def test_each_function_a_door_scan_allows_is_in_its_file(self) -> None:
        # The deep reviews of #5398 and #5442: a listed function that is gone,
        # renamed, or no longer does what the rule guards leaves an entry that
        # lets a later function of that name pass. So each entry must still
        # allow something the rule finds in its file: the rule, with only that
        # entry left out, finds code there. An empty name allows the file's
        # code that no function holds.
        tree = check_boundaries.Tree(ROOT)
        checked = 0
        for name, rules in check_boundaries.RULES.items():
            for rule in rules:
                if not isinstance(rule, check_boundaries.DoorScan) or not rule.allowed_in:
                    continue
                read = zig_facts.read(ROOT, sorted({path for path, _ in rule.allowed_in}), calls=True)
                for index, (path, function) in enumerate(rule.allowed_in):
                    with self.subTest(name, path=path, function=function):
                        self.assertTrue(in_sources(path, rule.sources), f"{path} is outside the rule's sources")
                        if function:
                            functions = read[path].functions or ()
                            self.assertIn(function, {named for _first, _last, named in functions}, f"{path} has no function {function}")
                        unlisted = dataclasses.replace(rule, sources=(path,), allowed_in=tuple(entry for at, entry in enumerate(rule.allowed_in) if at != index))
                        self.assertTrue(check_boundaries.door_scan(tree, unlisted), f"{path}: the rule finds nothing that the entry for {function or 'code outside its functions'} allows")
                        checked += 1
        self.assertGreater(checked, 100)

    def test_each_function_the_process_door_excepts_still_starts_a_process(self) -> None:
        # The deep review of #5442: an exception whose function is gone or no
        # longer starts a process lets a later start in a function of that
        # name pass, so each one must still allow a start the rule finds. Each
        # check leaves out only its own entry, so a second copy of an entry
        # fails it, as an entry that nothing needs does.
        tree = check_boundaries.Tree(ROOT)
        checked = 0
        for name, rules in check_boundaries.RULES.items():
            for rule in rules:
                if not isinstance(rule, check_boundaries.StartDoor) or not rule.exceptions:
                    continue
                for index, (path, function, _reason) in enumerate(rule.exceptions):
                    with self.subTest(name, path=path, function=function):
                        self.assertTrue(in_sources(path, rule.sources), f"{path} is outside the rule's sources")
                        unlisted = dataclasses.replace(rule, sources=(path,), exceptions=tuple(entry for at, entry in enumerate(rule.exceptions) if at != index))
                        self.assertTrue(check_boundaries.start_door(tree, unlisted), f"{path}: {function} starts no process the rule finds")
                        checked += 1
        self.assertGreater(checked, 0)

    def test_each_place_a_rule_allows_still_holds_what_the_rule_finds(self) -> None:
        # From #5480's ship gate (FXC-3783): an `allowed` file or folder, or an
        # import path or module name a rule allows, that holds nothing its rule
        # finds lets later code there pass. Each must be listed once, be inside
        # the rule's sources, and hold something the rule finds with only that
        # entry left out, but the doors below, which a rule allows on purpose
        # because they are the code it protects. `std` is every file's own and
        # is not checked.
        doors = {
            # GatewayRouting's own file: the rule makes it the one place that
            # sets a request's routing.
            ("gateway-routing", "Scan", "src/core/config/model_capabilities.zig"),
            # The session store below Session.writeHeld: its log writer
            # appends the lines that writeHeld lets through.
            ("session-log-writer", "DoorScan", "src/core/session_manager"),
            # The field's owner, as in the same rule's Scan of the field.
            ("turn-settings", "FieldSwitchScan", "src/core/agent/worker_runtime.zig"),
            # The mod store's three files may import each other.
            ("mods-store", "OwnImports", "src/core/mods/store.zig"),
        }
        run = {
            check_boundaries.Scan: check_boundaries.scan,
            check_boundaries.DoorScan: check_boundaries.door_scan,
            check_boundaries.FieldSwitchScan: check_boundaries.field_switch_scan,
            check_boundaries.StartDoor: check_boundaries.start_door,
        }
        tree = check_boundaries.Tree(ROOT)
        idle = set()
        checked = 0
        for name, rules in check_boundaries.RULES.items():
            for rule in rules:
                kind = type(rule).__name__
                if type(rule) in run:
                    self.assertEqual(len(set(rule.allowed)), len(rule.allowed), f"{name}: {kind} lists an allowed place twice")
                    for index, place in enumerate(rule.allowed):
                        self.assertTrue(in_sources(place, rule.sources), f"{name}: {kind} allows {place}, which is outside the rule's sources")
                        rest = tuple(entry for at, entry in enumerate(rule.allowed) if at != index)
                        sources = (place,) if place.endswith(".zig") else place
                        if not run[type(rule)](tree, dataclasses.replace(rule, sources=sources, allowed=rest)):
                            idle.add((name, kind, place))
                        checked += 1
                elif isinstance(rule, check_boundaries.OwnImports):
                    self.assertEqual(len(set(rule.paths)), len(rule.paths), f"{name}: {kind} lists an import path twice")
                    for index, path in enumerate(rule.paths):
                        rest = tuple(entry for at, entry in enumerate(rule.paths) if at != index)
                        if not check_boundaries.own_imports(tree, dataclasses.replace(rule, paths=rest)):
                            idle.add((name, kind, path))
                        checked += 1
                    for module in sorted(rule.names - {"std"}):
                        if not check_boundaries.own_imports(tree, dataclasses.replace(rule, names=rule.names - {module})):
                            idle.add((name, kind, module))
                        checked += 1
        self.assertGreater(checked, 20)
        # A door that holds code the rule finds no longer needs its place here.
        self.assertEqual(doors, idle)

    def test_each_front_door_is_imported_from_outside_its_module(self) -> None:
        # From #5512's ship gate (FXC-3808): a front door that no file outside
        # its module imports is stale, as an allowed place that holds nothing
        # its rule finds is: the module moved or lost its callers, and its rule
        # guards a door that nothing uses. Imports are read as the front-door
        # rule reads them, as written and as the file they really are, and the
        # test roots, which import every file with tests, do not count.
        tree = check_boundaries.Tree(ROOT)
        checked = 0
        for name, rules in check_boundaries.RULES.items():
            for rule in rules:
                if isinstance(rule, check_boundaries.FrontDoor):
                    module, door = rule.folder, f"{rule.folder}/{rule.door}"
                elif isinstance(rule, check_boundaries.NameFrontDoor):
                    module, door = rule.module, rule.module
                else:
                    continue
                excluded = (module, check_boundaries.UNIT_TEST_LIST, check_boundaries.FUZZ_ROOT)
                sources = tree.files(".", *(check_boundaries.pathspec(path, exclude=True) for path in excluded))
                tree.load(sources)
                with self.subTest(name, door=door):
                    imported = any(door in found.paths() for source in sources for found in tree.imports(source))
                    self.assertTrue(imported, f"{name}: no file outside the module imports its front door {door}")
                checked += 1
        self.assertGreater(checked, 10)

    def test_a_session_log_append_after_the_first_test_is_found(self) -> None:
        repo = Repo(self)
        repo.write(
            {
                "src/core/session/importer.zig": (
                    'test "first" {}\n'
                    "fn importLater(handle: *sm.Session, events: []const Event) !u64 {\n"
                    "    return handle.append(events);\n"
                    "}\n"
                ),
            }
        )
        result = repo.check("session-log-writer")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b"src/core/session/importer.zig:3:     return handle.append(events);", result.stderr)

    def test_a_worker_wait_after_the_first_test_is_found_but_not_in_a_helper_the_rule_lists(self) -> None:
        wait = "    worker.worker_cond.waitTimeout(io, &worker.worker_mutex, deadline) catch {};\n"
        repo = Repo(self)
        repo.write(
            {
                "src/core/subagent/owner.zig": 'test "first" {}\nfn waitLater(worker: *W) void {\n' + wait + "}\n",
                "src/core/subagent/tool_host.zig": 'test "first" {}\nfn waitForBlockedOnUser(worker: *W) void {\n' + wait + "}\n",
            }
        )
        result = repo.check("worker-wait")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b"src/core/subagent/owner.zig:3:     worker.worker_cond.waitTimeout(io, &worker.worker_mutex, deadline) catch {};", result.stderr)
        self.assertNotIn(b"tool_host.zig", result.stderr)

    def test_a_rule_that_reads_only_calls_reads_no_code_view(self) -> None:
        # #5335's review: the thread-start check read the code view of every
        # file of src/ and never used it, about 2 s and 175 MB on fx's tree.
        repo = Repo(self)
        repo.write({"src/core/worker.zig": 'const std = @import("std");\nfn f() void {}\n'})
        git(repo.path, "add", "-A")
        rule = check_boundaries.RULES["thread-start"][0]
        tree = check_boundaries.Tree(repo.path)
        self.assertEqual([], check_boundaries.door_scan(tree, rule))
        self.assertIsNone(tree.facts["src/core/worker.zig"].code)
        with_pattern = check_boundaries.Tree(repo.path)
        check_boundaries.door_scan(with_pattern, dataclasses.replace(rule, patterns=(r"never_here",)))
        self.assertIsNotNone(with_pattern.facts["src/core/worker.zig"].code)


class StartDoorTests(unittest.TestCase):
    def test_a_process_started_past_the_door_is_found(self) -> None:
        repo = Repo(self)
        repo.write(
            {
                "src/tools/run.zig": (
                    'const std = @import("std");\n'
                    "const process = std.process;\n"
                    "const c = std.c;\n"
                    "fn start(io: std.Io) !void {\n"
                    '    _ = try std.process.spawn(io, .{ .argv = &.{"x"} });\n'
                    '    _ = try process.run(gpa, io, .{ .argv = &.{"x"} });\n'
                    "    _ = c.fork();\n"
                    "    _ = std.posix.execveZ(path, argv, envp);\n"
                    "    _ = std.c.posix_spawnp(&pid, file, null, null, argv, envp);\n"
                    "}\n"
                    "fn spawnForTest(io: std.Io) !void {\n"
                    '    _ = try std.process.spawn(io, .{ .argv = &.{"x"} });\n'
                    "}\n"
                    "fn helper() !void {\n"
                    '    _ = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{"x"} });\n'
                    "}\n"
                    'test "x" {\n'
                    '    _ = try std.process.spawn(io, .{ .argv = &.{"x"} });\n'
                    "}\n"
                ),
                # The door itself, and a function the rule names.
                "src/core/shared/process_group.zig": 'const std = @import("std");\nfn spawn(io: std.Io) !void {\n    _ = try std.process.spawn(io, .{});\n}\n',
                "src/core/app/app_entry_runtime.zig": 'const std = @import("std");\nfn replaceProcessDefault(io: std.Io) !void {\n    return std.process.replace(io, .{});\n}\nfn other(io: std.Io) !void {\n    return std.process.replace(io, .{});\n}\n',
            }
        )
        result = repo.check("process-door")
        self.assertEqual(1, result.returncode, result.stderr)
        for line in (
            b'src/tools/run.zig:5: _ = try std.process.spawn(io, .{ .argv = &.{"x"} });',
            b'src/tools/run.zig:6: _ = try process.run(gpa, io, .{ .argv = &.{"x"} });',
            b"src/tools/run.zig:7: _ = c.fork();",
            b"src/tools/run.zig:8: _ = std.posix.execveZ(path, argv, envp);",
            b"src/tools/run.zig:9: _ = std.c.posix_spawnp(&pid, file, null, null, argv, envp);",
            # A named exception covers only its own function.
            b"src/core/app/app_entry_runtime.zig:6: return std.process.replace(io, .{});",
        ):
            self.assertIn(line, result.stderr)
        # A ForTest helper, a call on std.testing, a top-level test, the door,
        # and the function the rule names are not production starts.
        for line in (b"run.zig:12:", b"run.zig:15:", b"run.zig:18:", b"process_group.zig:", b"app_entry_runtime.zig:3:"):
            self.assertNotIn(line, result.stderr)


class TmuxDoorTests(unittest.TestCase):
    """No file under src/ runs tmux (FXC-3256): a unit test that ran tmux
    itself cleared a live pane's history on the developer's server."""

    def test_a_tmux_call_is_found_in_code_and_tests_in_every_file(self) -> None:
        repo = Repo(self)
        repo.write(
            {
                "src/ui/pane.zig": (
                    'const std = @import("std");\n'
                    "fn check(gpa: std.mem.Allocator, io: std.Io) !void {\n"
                    '    _ = try std.process.run(gpa, io, .{ .argv = &.{ "tmux", "capture-pane", "-p" } });\n'
                    "    const argv = [_][]const u8{\n"
                    '        "tmux",\n'
                    '        "clear-history",\n'
                    "    };\n"
                    "    _ = argv;\n"
                    '    const exe = "tmux";\n'
                    "    _ = exe;\n"
                    '    _ = try std.process.run(gpa, io, .{ .argv = &.{ "sh", "-c", "tmux kill-server" } });\n'
                    '    _ = try std.process.run(gpa, io, .{ .argv = &.{ "/usr/bin/tmux", "ls" } });\n'
                    "}\n"
                    'test "the pane clears" {\n'
                    '    _ = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "tmux", "clear-history", "-t", "%0" } });\n'
                    '    _ = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "sh", "-c", "tmux -L x ls" } });\n'
                    "}\n"
                ),
                # Names that are not a tmux command: a TERM value, a message,
                # and a test's name.
                "src/ui/term.zig": (
                    'const std = @import("std");\n'
                    'fn inTmux(term: []const u8) bool {\n'
                    '    return std.mem.startsWith(u8, term, "tmux");\n'
                    "}\n"
                    'const note = "tmux can\'t pass clipboard images to fx";\n'
                    'test "tmux history clear keeps pane modes" {\n'
                    '    try std.testing.expect(inTmux("tmux"));\n'
                    "}\n"
                ),
                # The file that once held fx's tmux door has no exception.
                "src/ui/tmux_command.zig": 'const argv = .{ "tmux", "-S", "s" };\n',
            }
        )
        result = repo.check("tmux-door")
        self.assertEqual(1, result.returncode, result.stderr)
        for line in (
            b'src/ui/pane.zig:3:     _ = try std.process.run(gpa, io, .{ .argv = &.{ "tmux", "capture-pane", "-p" } });',
            b'src/ui/pane.zig:5:         "tmux",',
            b'src/ui/pane.zig:9:     const exe = "tmux";',
            b'src/ui/pane.zig:11:     _ = try std.process.run(gpa, io, .{ .argv = &.{ "sh", "-c", "tmux kill-server" } });',
            b'src/ui/pane.zig:12:     _ = try std.process.run(gpa, io, .{ .argv = &.{ "/usr/bin/tmux", "ls" } });',
            # In a test too.
            b'src/ui/pane.zig:15:     _ = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "tmux", "clear-history", "-t", "%0" } });',
            b'src/ui/pane.zig:16:     _ = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "sh", "-c", "tmux -L x ls" } });',
            b'src/ui/tmux_command.zig:1: const argv = .{ "tmux", "-S", "s" };',
        ):
            self.assertIn(line, result.stderr)
        for line in (b"src/ui/term.zig:", b"pane.zig:6:"):
            self.assertNotIn(line, result.stderr)


    def test_more_forms_of_a_tmux_call_are_found_and_names_that_run_nothing_are_not(self) -> None:
        # The forms the test-review of #4482 found missed, and the names it
        # found flagged that run nothing.
        found = (
            'try argv.append(gpa, "tmux");',
            'argv.appendAssumeCapacity("tmux");',
            '_ = try runProgram("tmux", &.{"kill-server"});',
            'const exe = io_mod.getenv("FX_TMUX") orelse "tmux";',
            'if (ok) return "tmux";',
            'const exe = "tmux";',
            '_ = .{ "env", "-u", "TMUX", "tmux", "ls" };',
            '_ = .{ "sh", "-c", "tmux clearhist -t %0" };',
            '_ = .{ "sh", "-c", "tmux capturep -p -t %0" };',
            '_ = .{ "sh", "-c", "tmux ls" };',
            '_ = .{ "sh", "-c", "tmux attach" };',
            "_ = .{ \"sh\", \"-c\", \"tmux run 'clear-history'\" };",
            '_ = .{ "sh", "-c", "exec tmux kill-server" };',
            '_ = .{ "sh", "-c", "cd /tmp && tmux kill-server" };',
            '_ = .{ "sh", "-c", "TMUX= tmux kill-server" };',
            '_ = .{ "sh", "-c", "tmux -2 kill-server" };',
            '_ = .{ "sh", "-c", "/usr/bin/tmux kill-server" };',
            # The forms its second round found missed.
            '_ = .{ .argv = &.{ "/usr/bin/env", "tmux", "kill-server" } };',
            '_ = .{ .argv = &.{ "nice", "tmux", "kill-server" } };',
            'try runProgram(gpa, "tmux", &.{"kill-server"});',
            'try runCmd(.{ .program = "tmux", .args = &.{"kill-server"} });',
            'argv[0] = "tmux";',
            'exe = "tmux";',
            'const fallback = if (custom) |name| name else "tmux";',
            'const caught = getName() catch "tmux";',
            'try argv.insert(gpa, 0, "tmux");',
            # Shell operators right after the command, and a command in a
            # shell variable, from its third round.
            '_ = .{ "sh", "-c", "tmux kill-server; true" };',
            '_ = .{ "sh", "-c", "tmux kill-server>/dev/null 2>&1" };',
            '_ = .{ "sh", "-c", "tmux kill-server||true" };',
            '_ = .{ "sh", "-c", "(tmux kill-server)" };',
            '_ = .{ "sh", "-c", "echo $(tmux ls)" };',
            '_ = .{ "sh", "-c", "tmux ls|grep fx" };',
            '_ = .{ "sh", "-c", "tmux \\"$@\\"" };',
            '_ = .{ "sh", "-c", "tmux $cmd" };',
            "    \\\\tmux kill-server",
        )
        clean = (
            'const supported = std.mem.startsWith(u8, term, "tmux");',
            'const note = "tmux can\'t pass clipboard images to fx";',
            '_ = supportedFor(.{ .term = "tmux", .term_program = "ghostty" });',
            '_ = restore(.{ .tmux = "tmux" });',
            'const hint = "tmux allow-passthrough is off, so images do not show";',
            '_ = normalExitRestoreSequenceWithProgress("tmux", true);',
            # Prose that names tmux before an English word.
            'const has = "tmux has no clipboard here";',
            'const copy = "tmux set-clipboard is off, so copy may not reach the system";',
            'const narrow = "the tmux display is narrower than fx needs";',
            'const files = "tmux ls-files is not a tmux command";',
            # A comment after a string runs nothing (#4482 deep review F4),
            # nor does one on its own line.
            'const x = "ok"; // never runs tmux kill-server',
            '_ = .{ "a", "b" }; // "tmux", "ls"',
            '// _ = .{ "sh", "-c", "tmux kill-server" };',
        )
        lines = ['const std = @import("std");', "fn found() !void {"]
        lines += list(found[:-1]) + ["    const s =", found[-1], "    ;", "}", "fn clean() void {"] + list(clean) + ["}"]
        repo = Repo(self)
        repo.write({"src/ui/forms.zig": "\n".join(lines) + "\n"})
        result = repo.check("tmux-door")
        self.assertEqual(1, result.returncode, result.stderr)
        stderr = result.stderr.decode("utf-8", "surrogateescape")
        reported = {int(line.split(":")[1]) for line in stderr.splitlines() if line.startswith("src/ui/forms.zig:")}
        found_lines = set(range(3, 3 + len(found) - 1)) | {3 + len(found)}
        clean_start = 3 + len(found) + 4
        self.assertEqual(found_lines, reported, stderr)
        self.assertFalse(reported & set(range(clean_start, clean_start + len(clean))), stderr)

    def test_the_rule_catches_the_cases_the_test_call_scan_catches(self) -> None:
        # tests/e2e/tmux-helpers.test.ts runs the same cases through
        # tests/e2e/tmux-call-scan.ts; the #4557 deep review found the rule
        # missed "tmux -Ldefault" and "tmux -uS" that the scan caught.
        cases = json.loads((ROOT / "scripts" / "tmux_scan_cases.json").read_text(encoding="utf-8"))

        def zig_string(text: str) -> str:
            return '"' + text.replace("\\", "\\\\").replace('"', '\\"') + '"'

        lines = ['const std = @import("std");']
        expected: dict[int, str] = {}
        for kind in ("shell", "argv"):
            for verdict in ("catch", "pass"):
                for case in cases[kind][verdict]:
                    value = zig_string(case) if kind == "shell" else ".{ " + ", ".join(zig_string(word) for word in case) + " }"
                    lines.append(f"pub const {kind}_{len(lines)} = {value};")
                    expected[len(lines)] = verdict
        repo = Repo(self)
        repo.write({"src/ui/cases.zig": "\n".join(lines) + "\n"})
        result = repo.check("tmux-door")
        self.assertEqual(1, result.returncode, result.stderr)
        stderr = result.stderr.decode("utf-8", "surrogateescape")
        reported = {int(line.split(":")[1]) for line in stderr.splitlines() if line.startswith("src/ui/cases.zig:")}
        for number, verdict in expected.items():
            with self.subTest(line=lines[number - 1]):
                self.assertEqual(verdict == "catch", number in reported, stderr)


class NameFrontDoorTests(unittest.TestCase):
    """Only toolbox.zig compares a name with the toolbox tool's (the #3890
    deep review): everyone else asks isCall or isAdvertised."""

    # Each case is a file Zig accepts, so it names std and std.mem first.
    PRELUDE = 'const std = @import("std");\nconst mem = std.mem;\n'

    def found(self, text: str, path: str = "src/core/agent/pick.zig") -> subprocess.CompletedProcess[bytes]:
        source = (self.PRELUDE + text).encode("utf-8", "surrogateescape")
        self.assertTrue(zig_accepts(source), text)
        repo = Repo(self)
        repo.write({path: source})
        return repo.check("toolbox")

    def test_a_compare_with_the_toolbox_name_is_found(self) -> None:
        cases = {
            "through the import": 'const toolbox = @import("../tooling/toolbox.zig");\nfn f(n: []const u8) bool {\n    return std.mem.eql(u8, n, toolbox.tool_name);\n}\n',
            "through another name": 'const tb = @import("../tooling/toolbox.zig");\nfn f(n: []const u8) bool {\n    return mem.eql(u8, tb.tool_name, n);\n}\n',
            "through a bound constant": 'const toolbox = @import("../tooling/toolbox.zig");\nconst own_name = toolbox.tool_name;\nfn f(n: []const u8) bool {\n    return std.mem.eql(u8, n, own_name);\n}\n',
            "with the text": 'fn f(n: []const u8) bool {\n    return std.mem.eql(u8, n, "toolbox");\n}\n',
            "over lines, as zig fmt splits it": 'const toolbox = @import("../tooling/toolbox.zig");\nfn f(n: []const u8) bool {\n    return std.mem.eql(\n        u8,\n        n,\n        toolbox.tool_name,\n    );\n}\n',
            "after a test that holds braces in strings": 'test "x" {\n    const s = "{s}";\n    _ = s;\n}\nfn f(n: []const u8) bool {\n    return std.mem.eql(u8, n, "toolbox");\n}\n',
            # The test-review of #4227 found the ones below missed.
            "through a quoted name": 'const @"tb" = @import("../tooling/toolbox.zig");\nfn f(n: []const u8) bool {\n    return std.mem.eql(u8, n, @"tb".tool_name);\n}\n',
            "through an import on the next line": 'const tb =\n    @import("../tooling/toolbox.zig");\nfn f(n: []const u8) bool {\n    return std.mem.eql(u8, n, tb.tool_name);\n}\n',
            "through a constant bound to the import's field": 'const own_name = @import("../tooling/toolbox.zig").tool_name;\nfn f(n: []const u8) bool {\n    return std.mem.eql(u8, n, own_name);\n}\n',
            "through the import's field in the call": 'fn f(n: []const u8) bool {\n    return std.mem.eql(u8, n, @import("../tooling/toolbox.zig").tool_name);\n}\n',
            "with the text written with an escape": 'fn f(n: []const u8) bool {\n    return std.mem.eql(u8, n, "\\x74oolbox");\n}\n',
            "through a name for std.mem": 'const m = std.mem;\nfn f(n: []const u8) bool {\n    return m.eql(u8, n, "toolbox");\n}\n',
            "through a name for std.mem.eql": 'const same = std.mem.eql;\nfn f(n: []const u8) bool {\n    return same(u8, n, "toolbox");\n}\n',
            "with std.mem on its own line": 'fn f(n: []const u8) bool {\n    return std.mem\n        .eql(u8, n, "toolbox");\n}\n',
            # Its second run found the ones below missed.
            "with the text written with a long escape": 'fn f(n: []const u8) bool {\n    return std.mem.eql(u8, n, "\\u{' + "0" * 60 + '74}oolbox");\n}\n',
            "through a constant bound to a bound constant": 'const toolbox = @import("../tooling/toolbox.zig");\nconst a = toolbox.tool_name;\nconst b = a;\nfn f(n: []const u8) bool {\n    return std.mem.eql(u8, n, b);\n}\n',
            # The gate of #4227 found a var missed: only const counted.
            "through a var": 'const toolbox = @import("../tooling/toolbox.zig");\nfn f(n: []const u8) bool {\n    var own = toolbox.tool_name;\n    _ = &own;\n    return std.mem.eql(u8, n, own);\n}\n',
            # The type is not []const u8 here: with u8 the old check took u8
            # as the name, and every compare names u8, so it passed by chance.
            "through a typed var": 'const toolbox = @import("../tooling/toolbox.zig");\nconst Byte = u8;\nfn f(n: []const u8) bool {\n    var own: []const Byte = toolbox.tool_name;\n    _ = &own;\n    return std.mem.eql(u8, own, n);\n}\n',
            "through a comptime var": 'const toolbox = @import("../tooling/toolbox.zig");\nfn f(n: []const u8) bool {\n    comptime var own = toolbox.tool_name;\n    _ = &own;\n    return std.mem.eql(u8, n, own);\n}\n',
            "through a var bound to the import": 'fn f(n: []const u8) bool {\n    var tb = @import("../tooling/toolbox.zig");\n    _ = &tb;\n    return std.mem.eql(u8, n, tb.tool_name);\n}\n',
            # The deep review of #4227 found the ones below missed: the
            # second of two imports on one line, a chained constant in a
            # second function, quoted names, and a multiline string.
            "through the second of two imports on one line": 'const s = @import("std"); const tb = @import("../tooling/toolbox.zig");\nfn f(n: []const u8) bool {\n    return s.mem.eql(u8, n, tb.tool_name);\n}\n',
            "through a field of the second import on its line": 'const s = @import("std"); const tn = @import("../tooling/toolbox.zig").tool_name;\nfn f(n: []const u8) bool {\n    return s.mem.eql(u8, n, tn);\n}\n',
            "through an import in the call after an import in the function": 'fn f(n: []const u8) bool {\n    _ = @import("std");\n    return std.mem.eql(u8, n, @import("../tooling/toolbox.zig").tool_name);\n}\n',
            "through a chained constant in a second function": 'const toolbox = @import("../tooling/toolbox.zig");\nfn a(n: []const u8) bool {\n    const target = toolbox.tool_name;\n    return toolbox.isCall(n) and target.len > 0;\n}\nfn b(n: []const u8) bool {\n    const alias = toolbox.tool_name;\n    const target = alias;\n    return std.mem.eql(u8, n, target);\n}\n',
            "through a quoted name used plain": 'const @"tb" = @import("../tooling/toolbox.zig");\nfn f(n: []const u8) bool {\n    return std.mem.eql(u8, n, tb.tool_name);\n}\n',
            "through a plain name used quoted": 'const tb = @import("../tooling/toolbox.zig");\nfn f(n: []const u8) bool {\n    return std.mem.eql(u8, n, @"tb".tool_name);\n}\n',
            "through a quoted field": 'const tb = @import("../tooling/toolbox.zig");\nfn f(n: []const u8) bool {\n    return std.mem.eql(u8, n, tb.@"tool_name");\n}\n',
            "through a name for eql read from a name for std.mem": 'const m = std.mem;\nconst e = m.eql;\nfn f(n: []const u8) bool {\n    return e(u8, n, "toolbox");\n}\n',
            "with the text as a multiline string": 'fn f(n: []const u8) bool {\n    return std.mem.eql(u8, n,\n        \\\\toolbox\n    );\n}\n',
            # The deep review of #4234 found the ones below missed: a
            # declaration after a field or a tag, and one with an alignment.
            "through a constant after a struct field": 'const toolbox = @import("../tooling/toolbox.zig");\nconst S = struct {\n    a: u8,\n    const tn = toolbox.tool_name;\n    fn f(n: []const u8) bool {\n        return std.mem.eql(u8, n, tn);\n    }\n};\n',
            "through a constant after an enum tag": 'const toolbox = @import("../tooling/toolbox.zig");\nconst E = enum {\n    a,\n    const tn = toolbox.tool_name;\n    fn f(n: []const u8) bool {\n        return std.mem.eql(u8, n, tn);\n    }\n};\n',
            "through a constant after a union field": 'const toolbox = @import("../tooling/toolbox.zig");\nconst U = union {\n    a: u8,\n    const tn = toolbox.tool_name;\n    fn f(n: []const u8) bool {\n        return std.mem.eql(u8, n, tn);\n    }\n};\n',
            "through an import after a field of the file": 'a: u8,\nconst tb = @import("../tooling/toolbox.zig");\nfn f(n: []const u8) bool {\n    return std.mem.eql(u8, n, tb.tool_name);\n}\n',
            "through a var with an alignment": 'const toolbox = @import("../tooling/toolbox.zig");\nvar own align(8) = toolbox.tool_name;\nfn f(n: []const u8) bool {\n    return std.mem.eql(u8, n, own);\n}\n',
            # The deep review of #4260 found the ones below missed: a
            # destructuring declaration declared no names.
            "through the first name of a destructuring constant": 'const tb = @import("../tooling/toolbox.zig");\nfn f(n: []const u8) bool {\n    const a, const b = .{ tb.tool_name, "x" };\n    _ = b;\n    return std.mem.eql(u8, n, a);\n}\n',
            "through the last name of a destructuring var": 'const tb = @import("../tooling/toolbox.zig");\nfn f(n: []const u8) bool {\n    const a, var b = .{ "x", tb.tool_name };\n    _ = a;\n    _ = &b;\n    return std.mem.eql(u8, n, b);\n}\n',
            # The deep review of #4326 found the ones below missed: a list in
            # parentheses gave each name no value.
            "through a destructuring list in parentheses": 'const tb = @import("../tooling/toolbox.zig");\nfn f(n: []const u8) bool {\n    const a, const b = (.{ tb.tool_name, "x" });\n    _ = b;\n    return std.mem.eql(u8, n, a);\n}\n',
            "through a destructuring list in two parentheses": 'const tb = @import("../tooling/toolbox.zig");\nfn f(n: []const u8) bool {\n    const a, const b = ((.{ "x", tb.tool_name }));\n    _ = a;\n    return std.mem.eql(u8, n, b);\n}\n',
            "through a constant in parentheses": 'const tb = @import("../tooling/toolbox.zig");\nfn f(n: []const u8) bool {\n    const a = ((tb.tool_name));\n    return std.mem.eql(u8, n, a);\n}\n',
        }
        for case, text in cases.items():
            with self.subTest(case):
                result = self.found(text)
                self.assertEqual(1, result.returncode, result.stderr)
                self.assertIn(b"\nsrc/core/agent/pick.zig:", result.stderr)
                self.assertIn(b": return ", result.stderr)

    def test_what_is_no_compare_with_the_toolbox_name_passes(self) -> None:
        cases = {
            "isCall": 'const toolbox = @import("../tooling/toolbox.zig");\nfn f(n: []const u8) bool {\n    return toolbox.isCall(n);\n}\n',
            "a test": 'test "x" {\n    try std.testing.expect(std.mem.eql(u8, "toolbox", "toolbox"));\n}\n',
            "a comment": '// std.mem.eql(u8, n, "toolbox")\nfn f() void {}\n',
            "another text": 'fn f(n: []const u8) bool {\n    return std.mem.eql(u8, n, "toolbox_x");\n}\n',
            "another file's field of that name": 'fn f(call: anytype, n: []const u8) bool {\n    return std.mem.eql(u8, n, call.tool_name);\n}\n',
            "the name as data": 'const toolbox = @import("../tooling/toolbox.zig");\nconst names = [_][]const u8{toolbox.tool_name};\n',
            # The test-review of #4227 found the ones below flagged.
            "a comment in a call": 'const toolbox = @import("../tooling/toolbox.zig");\nfn f(a: []const u8, b: []const u8) bool {\n    return std.mem.eql(\n        u8,\n        a, // toolbox.tool_name is not compared here\n        b,\n    );\n}\n',
            "a call written in a string": 'const doc = "std.mem.eql(u8, n, toolbox.tool_name) and \\"toolbox\\"";\n',
            "a call written in a multiline string": 'const doc =\n    \\\\std.mem.eql(u8, n, "toolbox")\n;\n',
            # Its second run found the one below flagged: a constant bound in
            # one function holds only there.
            "a name bound in another function": 'const toolbox = @import("../tooling/toolbox.zig");\nfn a(n: []const u8) bool {\n    const tn = toolbox.tool_name;\n    return toolbox.isCall(n) and tn.len > 0;\n}\nfn b(tn: []const u8) bool {\n    return std.mem.eql(u8, tn, "x");\n}\n',
            # The gate of #4227 found the ones below flagged: in `[]const u8`
            # const qualifies the pointer, and the check took u8 as the name.
            "a typed constant, and a compare of other names": 'const toolbox = @import("../tooling/toolbox.zig");\nfn f(a: []const u8, b: []const u8) bool {\n    const own: []const u8 = toolbox.tool_name;\n    return toolbox.isCall(own) and std.mem.eql(u8, a, b);\n}\n',
            "a typed var, and a compare of other names": 'const toolbox = @import("../tooling/toolbox.zig");\nfn f(a: []const u8, b: []const u8) bool {\n    var own: []const u8 = toolbox.tool_name;\n    _ = &own;\n    return toolbox.isCall(own) and std.mem.eql(u8, a, b);\n}\n',
            # The deep review of #4227 found the ones below flagged: a name
            # bound in one function is a parameter in another.
            "an import bound in another function": 'fn a(n: []const u8) bool {\n    const tb = @import("../tooling/toolbox.zig");\n    return tb.isCall(n);\n}\nfn b(tb: anytype, n: []const u8) bool {\n    const target = tb.tool_name;\n    return std.mem.eql(u8, n, target);\n}\n',
            "a constant bound in another function": 'const toolbox = @import("../tooling/toolbox.zig");\nfn a(n: []const u8) bool {\n    const tn = toolbox.tool_name;\n    return toolbox.isCall(n) and tn.len > 0;\n}\nfn b(tn: []const u8, n: []const u8) bool {\n    const copy = tn;\n    return std.mem.eql(u8, n, copy);\n}\n',
            "an eql that is not std's": 'const other = struct {\n    fn eql(comptime T: type, a: []const T, b: []const T) bool {\n        return a.len == b.len;\n    }\n};\nfn f(n: []const u8) bool {\n    return other.eql(u8, n, "toolbox");\n}\n',
            # Each name of a destructuring declaration takes the element at
            # its place, and only that one.
            "another name of a destructuring constant": 'const tb = @import("../tooling/toolbox.zig");\nfn f(n: []const u8) bool {\n    const a, const b = .{ tb.tool_name, "x" };\n    _ = a;\n    return std.mem.eql(u8, n, b);\n}\n',
            "another name of a destructuring list in parentheses": 'const tb = @import("../tooling/toolbox.zig");\nfn f(n: []const u8) bool {\n    const a, const b = (.{ tb.tool_name, "x" });\n    _ = a;\n    return std.mem.eql(u8, n, b);\n}\n',
        }
        for case, text in cases.items():
            with self.subTest(case):
                result = self.found(text)
                self.assertEqual(0, result.returncode, result.stderr)
        result = self.found('pub const tool_name = "toolbox";\nfn f(n: []const u8) bool {\n    return std.mem.eql(u8, n, tool_name);\n}\n', "src/core/tooling/toolbox.zig")
        self.assertEqual(0, result.returncode, result.stderr)

    def test_hostile_text_is_read_in_linear_time(self) -> None:
        # The deep review of #4227: a string of 28 escapes like \\xbb hung
        # the old text search, and the one of #4234: a long string before
        # a `++` took seconds. One generous bound catches either.
        for case, text in {
            "hex escapes made of the name's letters": 'const s = "' + "\\xbb" * 28 + 'z";\n',
            "a long string before a concatenation": 'const x = "' + "a" * 8_000 + '" ++ "b";\n',
            "many compares": 'fn f(n: []const u8) bool {\n' + '    if (std.mem.eql(u8, n, "x")) return true;\n' * 5_000 + '    return false;\n}\n',
        }.items():
            with self.subTest(case):
                start = time.perf_counter()
                result = self.found(text)
                elapsed = time.perf_counter() - start
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertLess(elapsed, 20.0, f"{case} took {elapsed:.2f} s")

    def test_a_byte_that_is_not_utf8_in_a_string_or_a_path_is_read_as_a_byte(self) -> None:
        # The second test-review run of #4227: the decoder raised
        # UnicodeEncodeError and the check exited with a traceback.
        for text, code in (
            (b'const toolbox = @import("../tooling/toolbox.zig");\nconst s = "a\xffb";\n', 0),
            (b'const std = @import("std");\nconst toolbox = @import("../tooling/toolbox.zig");\nfn f(n: []const u8) bool {\n    return std.mem.eql(u8, n, toolbox.tool_name) and n[0] == "\xff"[0];\n}\n', 1),
            (b'const x = @import("a\xff.zig");\nconst toolbox = @import("../tooling/toolbox.zig");\n', 0),
        ):
            with self.subTest(text=text):
                repo = Repo(self)
                repo.write({"src/core/agent/pick.zig": text})
                result = repo.check("toolbox")
                self.assertEqual(code, result.returncode, result.stderr)
                self.assertNotIn(b"Traceback", result.stderr)

    def test_the_rule_needs_the_constant_it_names(self) -> None:
        # The #5542 deep review: a renamed constant left the rule nothing to
        # match, and it passed.
        # The #5561 deep review: a function of that name, or the constant
        # with another text, passed too.
        for text in (
            'pub const name = "toolbox";\n',
            'const tool_name = "toolbox";\n',
            'test "tool_name" {}\n',
            'pub fn tool_name() []const u8 {\n    return "toolbox";\n}\n',
            'export fn tool_name() void {}\n',
            'pub const tool_name = "other";\n',
            'pub var tool_name = "toolbox";\n',
            # The #5671 deep review: a line match read the text in a comment
            # or in the type, not the value Zig gives the constant.
            'pub const tool_name: // = "toolbox";\n[]const u8 = "other";\n',
            'pub const tool_name: struct {\n    const x = "toolbox";\n} = .{};\n',
            'export const tool_name = "toolbox";\n',
            # The #5722 deep review: Zig refuses `comptime` at container
            # level, and the rule took it.
            'pub const tool_name = comptime "toolbox";\n',
            'const name = comptime "toolbox";\npub const tool_name = name;\n',
            # The #5746 deep review: names that name each other, and
            # `comptime` in or around parentheses, give no text.
            'const a = b;\nconst b = a;\npub const tool_name = a;\n',
            'pub const tool_name = (comptime "toolbox");\n',
            'pub const tool_name = comptime ("toolbox");\n',
            # The #5722 gate: Zig rejects a constant that names a
            # container-level var, and the rule took it.
            'var name: []const u8 = "toolbox";\npub const tool_name = name;\n',
            'var name: []const u8 = "toolbox";\nconst alias = name;\npub const tool_name = alias;\n',
        ):
            with self.subTest(text=text):
                repo = Repo(self)
                repo.write({"src/core/tooling/toolbox.zig": text})
                result = repo.check("toolbox")
                self.assertEqual(2, result.returncode, result.stderr)
                self.assertIn(b'src/core/tooling/toolbox.zig does not declare pub const tool_name = "toolbox" that a boundary rule names', result.stderr)

    def test_the_rule_takes_the_constant_with_a_type_or_over_lines(self) -> None:
        for text in (
            'pub const tool_name: []const u8 = "toolbox";\n',
            'pub const tool_name =\n    "toolbox";\n',
            # The #5671 deep review: Zig gives each of these the value
            # "toolbox", and a line match refused them.
            'pub const built = true; pub const tool_name = "toolbox";\n',
            'pub const tool_name = // comment\n    "toolbox";\n',
            'pub const tool_name: []const u8 = "toolbox" // comment\n;\n',
            'pub const @"tool_name" = "toolbox";\n',
            'pub const tool_name =\n    \\\\toolbox\n;\n',
            'pub const tool_name = "\\x74oolbox";\n',
            'pub const tool_name: if (@sizeOf(u8) == 1) []const u8 else void = "toolbox";\n',
            'const name = "toolbox";\npub const tool_name = name;\n',
        ):
            with self.subTest(text=text):
                repo = Repo(self)
                repo.write({"src/core/tooling/toolbox.zig": text})
                result = repo.check("toolbox")
                self.assertEqual(0, result.returncode, result.stderr)

    def test_the_rule_needs_toolbox_zig(self) -> None:
        repo = Repo(self)
        (repo.path / "src" / "core" / "tooling" / "toolbox.zig").unlink()
        result = repo.check("toolbox")
        self.assertEqual(2, result.returncode, result.stderr)
        self.assertIn(b"src/core/tooling/toolbox.zig is named in a boundary rule but is not in the tree", result.stderr)


class RulesTests(unittest.TestCase):
    def test_every_check_script_runs_its_rule(self) -> None:
        scripts = {path.name for path in (ROOT / "scripts").glob("check-*-boundary.sh")} - {"check-libfx-boundary.sh"}
        self.assertEqual({f"check-{name}-boundary.sh" for name in check_boundaries.RULES}, scripts)
        for name in check_boundaries.RULES:
            with self.subTest(name):
                text = (ROOT / "scripts" / f"check-{name}-boundary.sh").read_text(encoding="utf-8")
                self.assertIn(f"exec python3 -B -m scripts.check_boundaries {name}\n", text)


class SameLineTestTests(unittest.TestCase):
    """A top-level test and production code on one line, which zig fmt
    keeps out of src/: FieldSwitchScan skips only what Zig's parser puts
    inside the test (#5165)."""

    def test_the_turn_settings_field_rule_skips_only_the_field_inside_a_test(self) -> None:
        repo = Repo(self)
        repo.write(
            {
                "src/core/agent/worker_runtime.zig": "fn fastMode(self: *W) bool {\n    return self.agent_turn_settings.fast_mode;\n}\n",
                "src/core/session/speed.zig": (
                    'fn before(w: anytype) void { _ = @field(w, "agent_turn_settings"); } test "t" {}\n'
                    'test "t2" {} fn after(w: anytype) void { _ = @field(w, "agent_turn_settings"); }\n'
                    'test "t3" { _ = @field(w, "agent_turn_settings"); } fn mixed(w: anytype) void { _ = @field(w, "agent_turn_settings"); }\n'
                    'test "t4" { _ = @field(w, "agent_turn_settings"); }\n'
                ),
            }
        )
        result = repo.check("turn-settings")
        self.assertEqual(1, result.returncode, result.stderr)
        for line in (1, 2, 3):
            self.assertIn(f"src/core/session/speed.zig:{line}: ".encode(), result.stderr)
        self.assertNotIn(b"speed.zig:4:", result.stderr)

    def test_the_session_store_switch_rule_skips_only_the_switch_inside_a_test(self) -> None:
        repo = Repo(self)
        repo.write(
            {
                "src/acp/new.zig": (
                    'fn before(s: anytype) void { switch (s.sink) {} } test "t" {}\n'
                    'test "t2" {} fn after(s: anytype) void { switch (s.sink) {} }\n'
                    'test "t3" { switch (s.sink) {} } fn mixed(s: anytype) void { switch (s.sink) {} }\n'
                    'test "t4" { switch (s.sink) {} }\n'
                ),
                "src/core/session/session_sink.zig": "fn journalOf(sink: anytype) void {\n    switch (sink) {}\n}\n",
            }
        )
        result = repo.check("session-store")
        self.assertEqual(1, result.returncode, result.stderr)
        for line in (1, 2, 3):
            self.assertIn(f"src/acp/new.zig:{line}: ".encode(), result.stderr)
        self.assertNotIn(b"new.zig:4:", result.stderr)


WORKER_RUNTIME = "fn fastMode(self: *W) bool {\n    return self.agent_turn_settings.fast_mode;\n}\n"


def lines_of(text: str, needle: str) -> list[int]:
    return [n for n, line in enumerate(text.splitlines(), 1) if needle in line]


class ConstantWalkTests(unittest.TestCase):
    """The constants and ++ an @field argument names, which form a graph
    (#5169's review): each branch is read however many constants the ones
    before it name, a cycle ends, a ++ shared by many constants is read
    once, and a file whose joins grow too large is an error, not a miss."""

    def test_a_later_branch_is_read_after_many_or_cyclic_constants(self) -> None:
        text = (
            'const target = "agent_turn_settings";\n'
            "const loop = loop;\n"
            + "".join(f'const c{i} = "x";\n' for i in range(65))
            + 'const k0 = "x";\n'
            + "".join(f"const k{i} = k{i - 1};\n" for i in range(1, 65))
            + "fn f(w: anytype, c: bool) void {\n"
            + "    _ = @field(w, " + " else ".join(f"if (c) c{i}" for i in range(65)) + " else target); // if chain\n"
            + "    _ = @field(w, " + " orelse ".join(f"c{i}" for i in range(65)) + " orelse target); // orelse chain\n"
            + "    _ = @field(w, if (c) k64 else target); // deep constant\n"
            + "    _ = @field(w, if (c) loop else target); // cyclic constant\n"
            + "}\n"
        )
        repo = Repo(self)
        repo.write({"src/core/agent/worker_runtime.zig": WORKER_RUNTIME, "src/core/session/speed.zig": text})
        result = repo.check("turn-settings")
        self.assertEqual(1, result.returncode, result.stderr)
        for line in lines_of(text, "@field"):
            self.assertIn(f"src/core/session/speed.zig:{line}: ".encode(), result.stderr)

    def test_the_session_store_rule_reads_a_branch_after_a_cyclic_constant(self) -> None:
        text = 'const loop = loop;\nconst target = "v2";\nfn f(s: anytype, c: bool) void {\n    _ = @field(s, if (c) loop else target);\n}\n'
        repo = Repo(self)
        repo.write(
            {
                "src/acp/new.zig": text,
                "src/core/session/session_sink.zig": "fn journalOf(sink: anytype) void {\n    switch (sink) {}\n}\n",
            }
        )
        result = repo.check("session-store")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b"src/acp/new.zig:4: ", result.stderr)

    def test_a_cycle_through_a_join_ends_and_keeps_its_other_names(self) -> None:
        text = (
            'const a = (if (c) "" else a) ++ (if (c) "" else a);\n'
            'const b = (if (c) "agent_turn_settings" else b) ++ "";\n'
            "// Each pass makes its names longer, until max_name_bytes.\n"
            'const g = (if (c) "agent_turn_settings" else g) ++ (if (c) "" else g);\n'
            "fn f(w: anytype) void {\n"
            '    _ = @field(w, a ++ "agent_turn_settings");\n'
            "    _ = @field(w, b);\n"
            "    _ = @field(w, g);\n"
            "}\n"
        )
        repo = Repo(self)
        repo.write({"src/core/agent/worker_runtime.zig": WORKER_RUNTIME, "src/core/session/speed.zig": text})
        result = repo.check("turn-settings")
        self.assertEqual(1, result.returncode, result.stderr)
        for line in (6, 7, 8):
            self.assertIn(f"src/core/session/speed.zig:{line}: ".encode(), result.stderr)

    def test_the_joins_of_a_cycle_give_the_same_names_whichever_is_read_first(self) -> None:
        joins = (
            "const flag = true;\n"
            'const n = (if (flag) "agent_turn_settings" else t) ++ "";\n'
            'const t = (if (flag) n else "q") ++ "";\n'
        )
        files = {
            f"src/core/session/{first}_first.zig": joins
            + "fn f(w: anytype) void {\n"
            + f"    _ = @field(w, {first});\n"
            + f"    _ = @field(w, {second});\n"
            + "}\n"
            for first, second in (("n", "t"), ("t", "n"))
        }
        # A decoy that reads n inside another join, first.
        files["src/core/session/decoy_first.zig"] = (
            joins + 'fn f(w: anytype) void {\n    _ = @field(w, n ++ "z");\n    _ = @field(w, t);\n}\n'
        )
        repo = Repo(self)
        repo.write({"src/core/agent/worker_runtime.zig": WORKER_RUNTIME, **files})
        result = repo.check("turn-settings")
        self.assertEqual(1, result.returncode, result.stderr)
        for path in files:
            for line in (5, 6) if "decoy" not in path else (6,):
                self.assertIn(f"{path}:{line}: ".encode(), result.stderr)

    def test_a_wide_join_graph_is_read_once_for_each_join(self) -> None:
        # d64 names d63 twice, d63 names d62 twice, and so on: 2**64 paths.
        text = (
            'const d0 = "";\n'
            + "".join(f"const d{i} = d{i - 1} ++ d{i - 1};\n" for i in range(1, 65))
            + "fn f(w: anytype) void {\n"
            + '    _ = @field(w, d64 ++ "agent_turn_settings");\n'
            + "}\n"
        )
        repo = Repo(self)
        repo.write({"src/core/agent/worker_runtime.zig": WORKER_RUNTIME, "src/core/session/speed.zig": text})
        result = repo.check("turn-settings")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(f"src/core/session/speed.zig:{lines_of(text, '@field')[0]}: ".encode(), result.stderr)

    def test_a_long_plain_join_is_read_without_an_error(self) -> None:
        # Its one name grows past max_name_bytes, which no field reaches.
        text = (
            "fn f(w: anytype) void {\n"
            + "    _ = @field(w, " + " ++ ".join(['"a"'] * 6000) + ");\n"
            + '    _ = @field(w, "agent_turn_settings");\n'
            + "}\n"
            # 256 names of 600 bytes joined to each other: 65536 names too long
            # to keep, each of which costs one byte of the budget.
            + "const half = "
            + " ++ ".join([f'(if (c) "{"a" * 75}" else "{"b" * 75}")'] * 8)
            + ";\n"
            + "fn g(w: anytype) void {\n    _ = @field(w, half ++ half);\n}\n"
        )
        repo = Repo(self)
        repo.write({"src/core/agent/worker_runtime.zig": WORKER_RUNTIME, "src/core/session/speed.zig": text})
        result = repo.check("turn-settings")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b"src/core/session/speed.zig:3: ", result.stderr)

    def test_a_file_whose_joins_build_too_much_is_an_error(self) -> None:
        # Eight two-way parts give 256 names, and each "a" after them makes
        # all 256 one byte longer, so each step builds more than the last.
        text = (
            "const c = true;\n"
            "fn f(w: anytype) void {\n"
            + "    _ = @field(w, " + " ++ ".join(['(if (c) "a" else "b")'] * 8 + ['"a"'] * 1000) + ");\n"
            + "}\n"
        )
        repo = Repo(self)
        repo.write({"src/core/agent/worker_runtime.zig": WORKER_RUNTIME, "src/core/session/speed.zig": text})
        result = repo.check("turn-settings")
        self.assertNotEqual(0, result.returncode, result.stderr)
        self.assertIn(b"src/core/session/speed.zig: its @field names join to more than 16777216 bytes", result.stderr)

def decoys(count: int, last: str) -> str:
    """An `if` chain of `count` other names, then `last` in its final else."""
    return " else ".join(f'if (flag) "d{i}"' for i in range(count)) + f" else {last}"


class CappedJoinTests(unittest.TestCase):
    """A ++ that could give more names than zig_facts keeps fails the check
    (vercel-labs/fx/85, RULES.md R4.2): the names past the cap could hold the
    one a rule looks for, so a capped result never reads as whole."""

    def cyclic_decoys(self, name: str) -> str:
        # n fills with 256 decoys before t, later in the file, gives the name:
        # flag picks t, so Zig reads no cycle.
        return (
            "const flag = true;\n"
            f"const n = ({decoys(256, 't')}) ++ \"\";\n"
            f'const t = (if (flag) "{name}" else n) ++ "";\n'
        )

    def assert_capped(self, result: subprocess.CompletedProcess[bytes], path: str) -> None:
        self.assertNotEqual(0, result.returncode, result.stderr)
        self.assertIn(f"{path}: a ++ in its @field names can give more than 256 names".encode(), result.stderr)

    def test_a_cycle_filled_with_decoys_before_the_field_name_fails_the_turn_settings_check(self) -> None:
        text = self.cyclic_decoys("agent_turn_settings") + "fn f(w: anytype) void {\n    _ = @field(w, n);\n}\n"
        repo = Repo(self)
        repo.write({"src/core/agent/worker_runtime.zig": WORKER_RUNTIME, "src/core/session/speed.zig": text})
        self.assert_capped(repo.check("turn-settings"), "src/core/session/speed.zig")

    def test_a_cycle_filled_with_decoys_before_the_field_name_fails_the_session_store_check(self) -> None:
        text = self.cyclic_decoys("v2") + "fn f(s: anytype) void {\n    _ = @field(s, n);\n}\n"
        repo = Repo(self)
        repo.write(
            {
                "src/acp/new.zig": text,
                "src/core/session/session_sink.zig": "fn journalOf(sink: anytype) void {\n    switch (sink) {}\n}\n",
            }
        )
        self.assert_capped(repo.check("session-store"), "src/acp/new.zig")

    def test_a_full_cycle_member_is_read_again_when_a_later_one_gives_a_name(self) -> None:
        # t gives only the field name: its way back to n joins n's names to
        # one too long to keep. So n, full after the first pass, must be
        # read again, and it then has 257 names.
        text = (
            "const flag = true;\n"
            f"const n = ({decoys(256, 't')}) ++ \"\";\n"
            f'const t = (if (flag) "agent_turn_settings" else (n ++ "{"x" * 1100}")) ++ "";\n'
            "fn f(w: anytype) void {\n    _ = @field(w, n);\n}\n"
        )
        repo = Repo(self)
        repo.write({"src/core/agent/worker_runtime.zig": WORKER_RUNTIME, "src/core/session/speed.zig": text})
        self.assert_capped(repo.check("turn-settings"), "src/core/session/speed.zig")

    def test_a_join_with_more_names_than_the_cap_fails_the_check(self) -> None:
        text = (
            "const flag = true;\n"
            + "fn f(w: anytype) void {\n"
            + "    _ = @field(w, (" + decoys(300, '"agent_turn_settings"') + ') ++ "");\n'
            + "}\n"
        )
        repo = Repo(self)
        repo.write({"src/core/agent/worker_runtime.zig": WORKER_RUNTIME, "src/core/session/speed.zig": text})
        self.assert_capped(repo.check("turn-settings"), "src/core/session/speed.zig")

    def test_every_field_name_a_rule_looks_for_is_shorter_than_a_dropped_join(self) -> None:
        # zig_facts drops a joined name longer than max_name_bytes, which is
        # safe only while no rule looks for a name that long.
        source = zig_text.read(ROOT / "scripts" / "zig_facts.zig")
        limit = int(re.search(r"^const max_name_bytes = (\d+);$", source, re.M).group(1))
        names = []
        for rules in check_boundaries.RULES.values():
            for rule in rules:
                if isinstance(rule, check_boundaries.FieldSwitchScan):
                    names += rule.fields
                elif isinstance(rule, check_boundaries.TargetPickScan):
                    # #5889's review, item 4: its names come from the same reader.
                    names += [*rule.picks, *rule.store_calls, *(name for pair in rule.store_fields for name in pair)]
        self.assertTrue(names)
        for name in names:
            self.assertLess(len(name.encode()), limit, name)


class ResolveWalkTests(unittest.TestCase):
    """zig_facts reads a name through the constants in scope in a loop, each
    node once (#5169's review, follow-up 1): a chain of any length is read
    whole, `comptime` is read through, and a name that names itself ends."""

    def test_a_process_start_through_many_constants_or_comptime_is_found(self) -> None:
        text = (
            'const std = comptime @import("std");\n'
            "const p0 = std.process;\n"
            + "".join(f"const p{i} = p{i - 1};\n" for i in range(1, 70))
            + "const loop = loop.spawn;\n"
            + "fn start(io: std.Io) !void {\n"
            + '    _ = try p69.spawn(io, .{ .argv = &.{"x"} });\n'
            + '    _ = try std.process.run(gpa, io, .{ .argv = &.{"x"} });\n'
            + "    _ = try loop(io);\n"
            + "}\n"
        )
        repo = Repo(self)
        repo.write(
            {
                "src/tools/run.zig": text,
                "src/core/shared/process_group.zig": 'const std = @import("std");\nfn spawn(io: std.Io) !void {\n    _ = try std.process.spawn(io, .{});\n}\n',
            }
        )
        result = repo.check("process-door")
        self.assertEqual(1, result.returncode, result.stderr)
        first = text.splitlines().index("fn start(io: std.Io) !void {") + 2
        self.assertIn(f'src/tools/run.zig:{first}: _ = try p69.spawn(io, .{{ .argv = &.{{"x"}} }});'.encode(), result.stderr)
        self.assertIn(f'src/tools/run.zig:{first + 1}: _ = try std.process.run(gpa, io, .{{ .argv = &.{{"x"}} }});'.encode(), result.stderr)
        self.assertNotIn(f"src/tools/run.zig:{first + 2}:".encode(), result.stderr)


class ConstStringsChainTests(unittest.TestCase):
    """zig_facts reads each constant of a chain once for the whole file
    (#5722's deep review): reading the chain again for every constant took
    16.6 s and 2.3 GB for 16,000 constants, in every check."""

    def test_every_constant_of_a_chain_written_last_first_gets_its_text(self) -> None:
        # The gate of #5746: the first constant reads the whole chain in one
        # walk, so a text written back only to the walk's first node left
        # every other constant of the chain with none.
        count = 50
        text = f"pub const tool_name = c{count - 1};\n" + "".join(f"const c{i} = c{i - 1};\n" for i in range(count - 1, 0, -1)) + 'const c0 = "toolbox";\n'
        found = {name: (public, value) for _line, public, name, value in zig_facts.read_text(text).const_strings}
        expected = {f"c{i}": (False, "toolbox") for i in range(count)} | {"tool_name": (True, "toolbox")}
        self.assertEqual(expected, found)

    @unittest.skipUnless(sys.platform.startswith("linux"), "the address-space limit is read on Linux")
    def test_a_long_chain_of_constants_is_read_within_a_memory_bound(self) -> None:
        count = 20_000
        text = 'const c0 = "toolbox";\n' + "".join(f"const c{i} = c{i - 1};\n" for i in range(1, count)) + f"pub const tool_name = c{count - 1};\n"
        program = zig_facts.tool()
        limit = 1 << 30
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            (root / "chain.zig").write_text(text)
            listing = root / "paths"
            listing.write_bytes(b"chain.zig\0")
            output = root / "facts"
            result = subprocess.run(
                [str(program), str(root), str(listing), str(output)],
                capture_output=True,
                timeout=300,
                preexec_fn=lambda: resource.setrlimit(resource.RLIMIT_AS, (limit, limit)),
            )
            self.assertEqual(0, result.returncode, result.stderr[-500:])
            entry = json.loads(output.read_bytes().splitlines()[0])
        found = {zig_facts.text(name): (bool(public), zig_facts.text(value)) for _line, public, name, value in entry["const_strings"]}
        self.assertEqual((True, "toolbox"), found["tool_name"])
        self.assertEqual(count + 1, len(found))


class NameChainLookupTests(unittest.TestCase):
    """zig_facts follows each name's chain of constants once for the whole
    file, whichever fact reads it first (#5746's deep review): eql, starts,
    and fields followed the chain again for every call that named it, so N
    calls through a chain of N constants took N times N lookups."""

    def test_calls_through_long_chains_look_each_name_up_at_most_twice(self) -> None:
        count = 1_000
        end = count - 1
        call = f"    _ = std.mem.eql(u8, n, s{end});\n    _ = @field(w, s{end});\n    _ = try p{end}.spawn(io, .{{}});\n"
        text = (
            'const std = @import("std");\n'
            'const s0 = "agent_turn_settings";\n'
            + "".join(f"const s{i} = s{i - 1};\n" for i in range(1, count))
            + "const p0 = std.process;\n"
            + "".join(f"const p{i} = p{i - 1};\n" for i in range(1, count))
            + "fn f(w: anytype, n: []const u8, io: std.Io) !void {\n"
            + call * count
            + "}\n"
        )
        program = zig_facts.tool()
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            (root / "chain.zig").write_text(text)
            listing = root / "paths"
            listing.write_bytes(b"chain.zig\0")
            output = root / "facts"
            result = subprocess.run([str(program), str(root), str(listing), str(output), "--lookups"], capture_output=True, timeout=300)
            self.assertEqual(0, result.returncode, result.stderr[-500:])
            entry = json.loads(output.read_bytes().splitlines()[0])
        # A name is looked up once to follow its chain and once more for
        # const_strings. Every word counts as a name here, so the bound is
        # generous; reading each chain again took about 4 times N times N.
        names = len(re.findall(r"[A-Za-z_]\w*", text))
        self.assertLessEqual(entry["lookups"], 2 * names)
        facts = zig_facts.read_text(text)
        self.assertEqual([("str", "agent_turn_settings")] * count, [eql.values[-1] for eql in facts.eql])
        self.assertEqual([("agent_turn_settings",)] * count, [names for _line, _in_test, names in facts.fields])
        self.assertEqual([("std", "process", "spawn")] * count, [start.path for start in facts.starts])


class QuotedNameTests(unittest.TestCase):
    """zig_facts reads a quoted name as the name it spells, as Zig does, so a
    constant declared one way and named the other is the same constant."""

    def test_a_quoted_constant_named_plain_and_a_plain_one_named_quoted_are_found(self) -> None:
        text = (
            'const @"quoted_alias" = "agent_turn_settings";\n'
            'const plain_alias = "agent_turn_settings";\n'
            "fn f(w: anytype) void {\n"
            "    _ = @field(w, quoted_alias);\n"
            '    _ = @field(w, @"plain_alias");\n'
            "}\n"
        )
        repo = Repo(self)
        repo.write({"src/core/agent/worker_runtime.zig": WORKER_RUNTIME, "src/core/session/speed.zig": text})
        result = repo.check("turn-settings")
        self.assertEqual(1, result.returncode, result.stderr)
        for line in (4, 5):
            self.assertIn(f"src/core/session/speed.zig:{line}: ".encode(), result.stderr)


class DestructureTests(unittest.TestCase):
    """zig_facts reads a destructured value through `comptime`, as it reads
    a constant's (#5518's review): `const a, const b = comptime .{ x, y };`
    binds a to x and b to y."""

    def test_a_field_name_and_a_process_start_through_a_comptime_destructure_are_found(self) -> None:
        text = (
            'const std = @import("std");\n'
            "fn f(w: anytype, io: std.Io) !void {\n"
            '    const p, const k = comptime .{ std.process, "agent_turn_settings" };\n'
            "    _ = @field(w, k);\n"
            '    _ = try p.spawn(io, .{ .argv = &.{"x"} });\n'
            "}\n"
        )
        repo = Repo(self)
        repo.write(
            {
                "src/core/agent/worker_runtime.zig": WORKER_RUNTIME,
                "src/core/session/speed.zig": text,
                "src/core/shared/process_group.zig": 'const std = @import("std");\nfn spawn(io: std.Io) !void {\n    _ = try std.process.spawn(io, .{});\n}\n',
            }
        )
        fields = repo.check("turn-settings")
        self.assertEqual(1, fields.returncode, fields.stderr)
        self.assertIn(b"src/core/session/speed.zig:4: ", fields.stderr)
        starts = repo.check("process-door")
        self.assertEqual(1, starts.returncode, starts.stderr)
        self.assertIn(b'src/core/session/speed.zig:5: _ = try p.spawn(io, .{ .argv = &.{"x"} });', starts.stderr)


class ResolveEdgeTests(unittest.TestCase):
    """What Source.resolve reads (#5518's review): for the eql facts, a chain
    past the old limit of 64 and a comptime value give the name, and two
    constants that name each other give none; a field of a string gives no
    @field name."""

    PRELUDE = NameFrontDoorTests.PRELUDE
    found = NameFrontDoorTests.found

    def test_a_compare_through_many_constants_or_comptime_is_found(self) -> None:
        cases = {
            "through 70 constants": 'const t0 = "toolbox";\n'
            + "".join(f"const t{i} = t{i - 1};\n" for i in range(1, 70))
            + "fn f(n: []const u8) bool {\n    return std.mem.eql(u8, n, t69);\n}\n",
            "through a comptime value": 'fn f(n: []const u8) bool {\n    const own = comptime "toolbox";\n    return std.mem.eql(u8, n, own);\n}\n',
        }
        for case, text in cases.items():
            with self.subTest(case):
                result = self.found(text)
                self.assertEqual(1, result.returncode, result.stderr)
                self.assertIn(b": return std.mem.eql(u8, n, ", result.stderr)

    def test_two_constants_that_name_each_other_are_no_name(self) -> None:
        text = "const a = b;\nconst b = a;\nfn f(n: []const u8) bool {\n    return std.mem.eql(u8, n, a);\n}\n"
        result = self.found(text)
        self.assertEqual(0, result.returncode, result.stderr)

    def test_a_field_of_a_string_is_no_field_name(self) -> None:
        # The eql facts read each string inside an argument by itself, so a
        # whole argument is read only as a @field name.
        text = (
            "fn f(w: anytype) void {\n"
            '    _ = @field(w, "agent_turn_settings".len);\n'
            "    _ = @field(w, (\n        \\\\agent_turn_settings\n    ).len);\n"
            "}\n"
        )
        self.assertTrue(zig_accepts(text.encode()), text)
        repo = Repo(self)
        repo.write({"src/core/agent/worker_runtime.zig": WORKER_RUNTIME, "src/core/session/speed.zig": text})
        result = repo.check("turn-settings")
        self.assertEqual(0, result.returncode, result.stderr)


# Starts the command it is given and prints its exit code and peak memory.
PEAK_SCRIPT = """
import os, subprocess, sys
child = subprocess.Popen(sys.argv[1:], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
_pid, status, usage = os.wait4(child.pid, 0)
print(os.waitstatus_to_exitcode(status), usage.ru_maxrss)
"""


def peak_kilobytes(command: list[str]) -> int:
    """The most memory the child `command` held, in KB. A small Python
    process starts it: a child started from this one can count this
    process's own peak from before its exec, which hides the child's."""
    result = subprocess.run([sys.executable, "-c", PEAK_SCRIPT, *command], capture_output=True, text=True, check=True)
    code, peak = map(int, result.stdout.split())
    # A raise, not an assert, so `python3 -O` keeps the check.
    if code != 0:
        raise AssertionError(f"{command} exited with status {code}")
    # Linux counts KB, macOS bytes.
    return peak // 1024 if sys.platform == "darwin" else peak


def facts_peak_kilobytes(folder: str, name: str, text: str, *flags: str) -> int:
    """The most memory zig_facts held, in KB, reading `text` as the file
    `name`.zig in `folder` with `flags`. Each fact record it writes must have
    no error: a run that stops at one of its limits, such as
    max_joined_bytes, reads less than the file, so its memory would pass a
    test that the whole run fails (#6116's review)."""
    path = pathlib.Path(folder) / f"{name}.zig"
    path.write_text(text)
    listing = pathlib.Path(folder) / f"{name}.list"
    listing.write_bytes(path.name.encode() + b"\0")
    out = pathlib.Path(folder) / f"{name}.out"
    peak = peak_kilobytes([str(zig_facts.tool()), folder, str(listing), str(out), *flags])
    records = [json.loads(line) for line in out.read_text().splitlines()]
    # Raises, not asserts, so `python3 -O` keeps the checks.
    if not records:
        raise AssertionError(f"zig_facts wrote no fact for {name}.zig")
    for record in records:
        if record["error"] is not None:
            raise AssertionError(f"zig_facts gave {name}.zig an error: {zig_facts.text(record['error'])}")
    return peak


class ResolveMemoryTests(unittest.TestCase):
    """Source.resolve reuses one visited set and one field list for a file
    (#5518's review), so a file that names one long chain many times holds
    about as much memory as one that names it once."""

    def test_a_long_chain_named_many_times_holds_no_more_memory(self) -> None:
        chain = 'const std = @import("std");\nconst p0 = std.process;\n' + "".join(f"const p{i} = p{i - 1};\n" for i in range(1, 2000))
        peaks = []
        with tempfile.TemporaryDirectory() as folder:
            for calls in (1, 1000):
                text = chain + "fn f(io: std.Io) !void {\n" + "    _ = try p1999.spawn(io, .{});\n" * calls + "}\n"
                peaks.append(facts_peak_kilobytes(folder, f"calls_{calls}", text))
        self.assertLess(peaks[1] - peaks[0], 16 * 1024, peaks)


# The cases of the check that was session_sink.zig's targetPicksBesideStore
# (#5215, #5704, #5812, #5814), as it read them: a pick in a function, a
# member, by an alias, an architecture check, or an @field name, but not in
# the allowed one, a test, a comment, or a string.
TARGET_PICK_FIXTURE = (
    'fn save(session: anytype) !void {\n'
    '    if (comptime host_target.is_wasm) try sessions.commitWasmSessionLocked(session);\n'
    '}\n'
    'fn dispatch(method: anytype) void {\n'
    '    if (comptime host_target.is_wasm) return handleNewWasmSession(method);\n'
    '}\n'
    'fn hostKind() bool {\n'
    '    return host_target.is_wasm;\n'
    '}\n'
    'fn store(sink: anytype) !void {\n'
    '    // host_target.is_wasm\n'
    '    _ = "is_wasm";\n'
    '    try sink.wholeSessionChanged(undefined, undefined);\n'
    '}\n'
    'test "x" {\n'
    '    if (host_target.is_wasm) try sink.createSnapshot(undefined, undefined, undefined);\n'
    '}\n'
    'const Nested = struct {\n'
    '    fn openStore(alloc: anytype) void {\n'
    '        if (comptime !host_target.is_wasm) _ = session_adapter.Store.open(alloc, "/h");\n'
    '    }\n'
    '};\n'
    'const gate_on_wasm = host_target.is_wasm;\n'
    'const no_logs = !gate_on_wasm;\n'
    'fn flush(state: anytype) !void {\n'
    '    if (comptime no_logs) return state.cfg.journal_flush.?();\n'
    '}\n'
    'fn arch(state: anytype) void {\n'
    '    if (comptime @import("builtin").target.cpu.arch.isWasm()) state.store = openLogStore(state.alloc, null);\n'
    '}\n'
    'const tools = if (host_target.is_wasm) @import("tools.zig") else struct {};\n'
    'fn useTools(sink: anytype) !void {\n'
    '    tools.run();\n'
    '    try sink.preferenceChosen(undefined, undefined, undefined, undefined);\n'
    '}\n'
    'fn open(file: anytype) void {\n'
    '    if (host_target.is_wasm) file.open();\n'
    '}\n'
    'fn byField(sink: anytype) !void {\n'
    '    if (comptime @field(host_target, "is_wasm")) try sink.wholeSessionChanged(undefined, undefined);\n'
    '}\n'
    'const field_pick = @field(host_target, "isW\\x61sm");\n'
    'fn byFieldAlias(state: anytype) !void {\n'
    '    if (comptime field_pick) return state.cfg.journal_flush.?();\n'
    '}\n'
    'fn byOtherField(sink: anytype) !void {\n'
    '    _ = @field(sink, "name");\n'
    '    try sink.wholeSessionChanged(undefined, undefined);\n'
    '}\n'
)
# A quoted name and a store call named by @field, as Zig reads them.
TARGET_PICK_QUOTED = (
    'fn quoted(sink: anytype) !void {\n'
    '    if (comptime host_target.@"is_wasm") try sink.wholeSessionChanged(undefined, undefined);\n'
    '}\n'
    'fn byFieldStore(sink: anytype) !void {\n'
    '    if (comptime host_target.is_wasm) try @field(sink, "wholeSessionChanged")(undefined, undefined);\n'
    '}\n'
    'const @"quoted_pick" = host_target.is_wasm;\n'
    'fn quotedAlias(sink: anytype) !void {\n'
    '    if (comptime quoted_pick) try sink.createSnapshot(undefined, undefined, undefined);\n'
    '}\n'
    'fn otherField(sink: anytype) void {\n'
    '    if (comptime host_target.is_wasm) _ = @field(sink, "name");\n'
    '}\n'
)
# A builtin call is an alias only when it is an @field call.
TARGET_PICK_ALIASES = (
    'const Chosen = @as(type, if (host_target.is_wasm) struct {} else struct {});\n'
    'fn useChosen(sink: anytype) !void {\n'
    '    _ = Chosen;\n'
    '    try sink.wholeSessionChanged(undefined, undefined);\n'
    '}\n'
    'const PickType = @TypeOf(host_target.is_wasm);\n'
    'fn useType(sink: anytype) !void {\n'
    '    _ = PickType;\n'
    '    try sink.wholeSessionChanged(undefined, undefined);\n'
    '}\n'
    'const by_field = @field(host_target, "is_wasm");\n'
    'fn useField(sink: anytype) !void {\n'
    '    if (comptime by_field) try sink.wholeSessionChanged(undefined, undefined);\n'
    '}\n'
)
# The forms the hand-made reader missed (#5812 review, FXC-4071): Store.open
# named by @field four ways, an @field name as a multiline string, joined
# with ++, through a constant, and from an if.
TARGET_PICK_FORMS = (
    'const c = true;\n'
    'const pick_name = "is_wasm";\n'
    'fn storeOpenByField(alloc: anytype) void {\n'
    '    if (comptime host_target.is_wasm) _ = @field(session_adapter.Store, "open")(alloc, "/h");\n'
    '}\n'
    'fn storeOpenByFieldPlain(alloc: anytype) void {\n'
    '    if (comptime host_target.is_wasm) _ = @field(Store, "open")(alloc, "/h");\n'
    '}\n'
    'fn storeByFieldThenOpen(alloc: anytype) void {\n'
    '    if (comptime host_target.is_wasm) _ = @field(session_adapter, "Store").open(alloc, "/h");\n'
    '}\n'
    'fn storeByFieldTwice(alloc: anytype) void {\n'
    '    if (comptime host_target.is_wasm) _ = @field(@field(session_adapter, "Store"), "open")(alloc, "/h");\n'
    '}\n'
    'fn multilinePick(sink: anytype) !void {\n'
    '    if (comptime @field(host_target,\n'
    '        \\\\is_wasm\n'
    '    )) try sink.wholeSessionChanged(undefined, undefined);\n'
    '}\n'
    'fn multilineStore(sink: anytype) !void {\n'
    '    if (comptime host_target.is_wasm) try @field(sink,\n'
    '        \\\\wholeSessionChanged\n'
    '    )(undefined, undefined);\n'
    '}\n'
    'fn joinedPick(sink: anytype) !void {\n'
    '    if (comptime @field(host_target, "is_" ++ "wasm")) try sink.wholeSessionChanged(undefined, undefined);\n'
    '}\n'
    'fn constantPick(sink: anytype) !void {\n'
    '    if (comptime @field(host_target, pick_name)) try sink.wholeSessionChanged(undefined, undefined);\n'
    '}\n'
    'fn branchPick(sink: anytype) !void {\n'
    '    if (comptime @field(host_target, if (c) "wasm32" else "is_wasm")) try sink.wholeSessionChanged(undefined, undefined);\n'
    '}\n'
    'fn noPick(sink: anytype) !void {\n'
    '    _ = @field(host_target, "is_" ++ "native");\n'
    '    try sink.wholeSessionChanged(undefined, undefined);\n'
    '}\n'
    # A function and an alias that a test holds are not checked.
    'test "t" {\n'
    '    const S = struct {\n'
    '        fn inTest(sink: anytype) !void {\n'
    '            if (comptime host_target.is_wasm) try sink.wholeSessionChanged(undefined, undefined);\n'
    '        }\n'
    '    };\n'
    '    const test_pick = host_target.is_wasm;\n'
    '    _ = .{ S, test_pick };\n'
    '}\n'
    'fn usesTestPick(sink: anytype) !void {\n'
    '    if (comptime test_pick) try sink.wholeSessionChanged(undefined, undefined);\n'
    '}\n'
)
TARGET_PICK_FORMS_FOUND = (
    "storeOpenByField",
    "storeOpenByFieldPlain",
    "storeByFieldThenOpen",
    "storeByFieldTwice",
    "multilinePick",
    "multilineStore",
    "joinedPick",
    "constantPick",
    "branchPick",
)
SESSION_SINK_STUB = "fn journalOf(sink: anytype) void {\n    switch (sink) {}\n}\n"


def function_lines(text: str, names: tuple[str, ...]) -> list[int]:
    """The line of each function of `names` in `text`."""
    return [number for number, line in enumerate(text.splitlines(), 1) for name in names if line.startswith(f"fn {name}(")]


class TargetPickScanTests(unittest.TestCase):
    """The session-store rule's TargetPickScan, on zig_facts' names: no
    function in src/acp picks the build target beside store work, but the
    session/* dispatch in server.zig (FXC-4071)."""

    def found(self, files: dict[str, str]) -> dict[str, set[int]]:
        repo = Repo(self)
        repo.write({"src/acp/server.zig": "fn dispatch() void {}\n", **files, "src/core/session/session_sink.zig": SESSION_SINK_STUB})
        result = repo.check("session-store")
        lines: dict[str, set[int]] = {}
        for path, number in re.findall(rb"\n(src/acp/[\w.]+):(\d+): ", result.stderr):
            lines.setdefault(path.decode(), set()).add(int(number))
        self.assertEqual(1 if lines else 0, result.returncode, result.stderr)
        return lines

    def test_the_cases_of_the_old_check_give_the_same_lines(self) -> None:
        lines = self.found({"src/acp/server.zig": TARGET_PICK_FIXTURE, "src/acp/quoted.zig": TARGET_PICK_QUOTED, "src/acp/aliases.zig": TARGET_PICK_ALIASES})
        self.assertEqual({1, 19, 25, 28, 39, 43}, lines.get("src/acp/server.zig"))
        self.assertEqual({1, 4, 8}, lines.get("src/acp/quoted.zig"))
        self.assertEqual({12}, lines.get("src/acp/aliases.zig"))

    def test_store_open_and_picks_named_by_field_in_any_form_are_found(self) -> None:
        lines = self.found({"src/acp/forms.zig": TARGET_PICK_FORMS})
        self.assertEqual(set(function_lines(TARGET_PICK_FORMS, TARGET_PICK_FORMS_FOUND)), lines.get("src/acp/forms.zig"))

    def test_the_allowed_function_is_read_by_its_quoted_name_too(self) -> None:
        self.assertEqual({}, self.found({"src/acp/server.zig": 'fn @"dispatch"(method: anytype) void {\n    if (comptime host_target.is_wasm) return handleNewWasmSession(method);\n}\n'}))

    def test_the_allowed_function_is_allowed_only_in_its_own_file(self) -> None:
        dispatch = "fn dispatch(method: anytype) void {\n    if (comptime host_target.is_wasm) return handleNewWasmSession(method);\n}\n"
        self.assertEqual({"src/acp/other.zig": {1}}, self.found({"src/acp/server.zig": dispatch, "src/acp/other.zig": dispatch}))

    def test_an_alias_declared_before_the_one_it_names_is_an_alias(self) -> None:
        # Read in file order, last_pick names first_pick, which is not yet an
        # alias when last_pick is read: aliases are read until none is added.
        text = (
            "const last_pick = !first_pick;\n"
            "const first_pick = host_target.is_wasm;\n"
            "fn save(sink: anytype) !void {\n"
            "    if (comptime last_pick) try sink.wholeSessionChanged(undefined, undefined);\n"
            "}\n"
        )
        self.assertEqual({"src/acp/order.zig": {3}}, self.found({"src/acp/order.zig": text}))

    def test_an_alias_through_orelse_or_catch_is_an_alias(self) -> None:
        text = (
            "const on = maybe orelse host_target.is_wasm;\n"
            "const off = load() catch host_target.is_wasm;\n"
            "fn save(sink: anytype) !void {\n"
            "    if (comptime on) try sink.wholeSessionChanged(undefined, undefined);\n"
            "}\n"
            "fn load(sink: anytype) !void {\n"
            "    if (comptime off) try sink.createSnapshot(undefined, undefined, undefined);\n"
            "}\n"
        )
        self.assertEqual({"src/acp/sides.zig": {3, 6}}, self.found({"src/acp/sides.zig": text}))

    def test_a_wrapped_value_or_an_at_field_object_that_takes_a_pick_is_no_alias(self) -> None:
        # #5814's review: `comptime` or parentheses around @as, @TypeOf, or an
        # `if` that only takes the pick, and an @field call whose object takes
        # it, are no alias; an @field call named by the pick still is.
        text = (
            'const Chosen = comptime @as(type, if (host_target.is_wasm) struct {} else struct {});\n'
            'fn useChosen(sink: anytype) !void {\n'
            '    _ = Chosen;\n'
            '    try sink.wholeSessionChanged(undefined, undefined);\n'
            '}\n'
            'const PickType = (@TypeOf(host_target.is_wasm));\n'
            'fn useType(sink: anytype) !void {\n'
            '    _ = PickType;\n'
            '    try sink.wholeSessionChanged(undefined, undefined);\n'
            '}\n'
            'const Tools = (if (host_target.is_wasm) struct {} else struct {});\n'
            'fn useTools(sink: anytype) !void {\n'
            '    _ = Tools;\n'
            '    try sink.wholeSessionChanged(undefined, undefined);\n'
            '}\n'
            'const ChosenName = @field(if (host_target.is_wasm) struct { const name = 1; } else struct { const name = 2; }, "name");\n'
            'fn useName(sink: anytype) !void {\n'
            '    _ = ChosenName;\n'
            '    try sink.wholeSessionChanged(undefined, undefined);\n'
            '}\n'
            'const still_pick = comptime @field(host_target, "is_wasm");\n'
            'fn useStillPick(sink: anytype) !void {\n'
            '    if (comptime still_pick) try sink.wholeSessionChanged(undefined, undefined);\n'
            '}\n'
        )
        self.assertEqual({"src/acp/wrapped.zig": {22}}, self.found({"src/acp/wrapped.zig": text}))

    def test_a_switch_or_a_labeled_block_that_gives_the_pick_is_an_alias(self) -> None:
        # The old check took these through their comptime or parentheses; a
        # switch or a block can give the pick itself, so at any wrapping
        # each is an alias.
        text = (
            "const by_arch = comptime switch (builtin.target.cpu.arch) {\n"
            "    .wasm32 => true,\n"
            "    else => false,\n"
            "};\n"
            "const by_block = comptime blk: {\n"
            "    break :blk host_target.is_wasm;\n"
            "};\n"
            "const by_group = (blk: {\n"
            "    break :blk host_target.is_wasm;\n"
            "});\n"
            "fn byArch(sink: anytype) !void {\n"
            "    if (comptime by_arch) try sink.wholeSessionChanged(undefined, undefined);\n"
            "}\n"
            "fn byBlock(sink: anytype) !void {\n"
            "    if (comptime by_block) try sink.wholeSessionChanged(undefined, undefined);\n"
            "}\n"
            "fn byGroup(sink: anytype) !void {\n"
            "    if (comptime by_group) try sink.wholeSessionChanged(undefined, undefined);\n"
            "}\n"
        )
        self.assertEqual({"src/acp/branches.zig": {11, 14, 17}}, self.found({"src/acp/branches.zig": text}))

    def test_a_wrapped_value_that_holds_a_pick_is_an_alias_as_in_the_old_check(self) -> None:
        # The old check took any value in parentheses or `comptime` that held
        # a pick; so does this one, but for #5814's `if` and type-only
        # builtins. `@as(T, x)` is read as `x`.
        text = (
            'const by_compare = comptime @intFromBool(host_target.is_wasm) > 0;\n'
            'const by_arch_order = (@intFromEnum(builtin.cpu.arch) >= @intFromEnum(Arch.wasm32));\n'
            'const by_try = comptime (try detect(host_target.is_wasm));\n'
            'const by_index = comptime table[@intFromBool(host_target.is_wasm)];\n'
            'const by_as = comptime @as(bool, host_target.is_wasm);\n'
            'const by_builtin = comptime @intFromBool(host_target.is_wasm);\n'
            'fn use_by_compare(sink: anytype) !void {\n'
            '    if (comptime by_compare) try sink.wholeSessionChanged(undefined, undefined);\n'
            '}\n'
            'fn use_by_arch_order(sink: anytype) !void {\n'
            '    if (comptime by_arch_order) try sink.wholeSessionChanged(undefined, undefined);\n'
            '}\n'
            'fn use_by_try(sink: anytype) !void {\n'
            '    if (comptime by_try) try sink.wholeSessionChanged(undefined, undefined);\n'
            '}\n'
            'fn use_by_index(sink: anytype) !void {\n'
            '    if (comptime by_index) try sink.wholeSessionChanged(undefined, undefined);\n'
            '}\n'
            'fn use_by_as(sink: anytype) !void {\n'
            '    if (comptime by_as) try sink.wholeSessionChanged(undefined, undefined);\n'
            '}\n'
            'fn use_by_builtin(sink: anytype) !void {\n'
            '    if (comptime by_builtin) try sink.wholeSessionChanged(undefined, undefined);\n'
            '}\n'
        )
        self.assertEqual({"src/acp/wrapped_picks.zig": {7, 10, 13, 16, 19, 22}}, self.found({"src/acp/wrapped_picks.zig": text}))

    def test_each_allowed_function_still_picks_beside_store_work(self) -> None:
        # As for DoorScan's entries (#5889's review, item 4): an entry whose
        # function is gone, renamed, or no longer picks beside store work lets
        # a later function of that name pass. So the rule, with only that
        # entry left out, must find that function in its file, which must be
        # one the rule reads (#5997's review).
        tree = check_boundaries.Tree(ROOT)
        checked = 0
        for name, rules in check_boundaries.RULES.items():
            for rule in rules:
                if not isinstance(rule, check_boundaries.TargetPickScan):
                    continue
                checked += self.check_allowed_picks(tree, name, rule)
        self.assertGreater(checked, 0)

    def check_allowed_picks(self, tree: check_boundaries.Tree, name: str, rule: check_boundaries.TargetPickScan) -> int:
        checked = 0
        for index, (path, function) in enumerate(rule.picks_allowed_in):
            with self.subTest(name, path=path, function=function):
                self.assertTrue(in_sources(path, rule.sources), f"{path} is outside the rule's sources")
                self.assertTrue((ROOT / path).is_file(), path)
                spans = tree.facts_of(path, names=True).fn_spans or ()
                lines = {span.line for span in spans if span.name == function and not span.in_test}
                self.assertTrue(lines, f"{path} has no function {function}")
                rest = tuple(entry for at, entry in enumerate(rule.picks_allowed_in) if at != index)
                found = check_boundaries.target_pick_scan(tree, dataclasses.replace(rule, sources=(path,), picks_allowed_in=rest))
                self.assertTrue(
                    any(hit.startswith(f"{path}:{line}: ") for hit in found for line in lines),
                    f"{path}: the rule finds no pick beside store work in {function}",
                )
                checked += 1
        return checked


class FieldWalkMemoryTests(unittest.TestCase):
    """The field name walks reuse their lists for a file (#5680's review), so
    a file that names one long chain of branches in many @field calls holds
    about as much memory as one that names it once."""

    def test_a_long_branch_chain_named_by_many_fields_holds_no_more_memory(self) -> None:
        chain = "const c = true;\nconst b0 = 0;\n" + "".join(f"const b{i} = if (c) b{i - 1} else {i};\n" for i in range(1, 2000))
        peaks = []
        with tempfile.TemporaryDirectory() as folder:
            for calls in (1, 6000):
                text = chain + "fn f(w: anytype) void {\n" + "    _ = @field(w, b1999);\n" * calls + "}\n"
                peaks.append(facts_peak_kilobytes(folder, f"fields_{calls}", text))
        self.assertLess(peaks[1] - peaks[0], 16 * 1024, peaks)


class ResolveReuseTests(unittest.TestCase):
    """Source.resolve clears the visited set and field list it reuses at each
    name (#5680's review): a name read after a long chain, or after an early
    `other`, gets its own value, and a file that names one chain many times
    gets each of its facts."""

    def test_a_chain_named_many_times_gives_each_process_start(self) -> None:
        text = (
            'const std = @import("std");\nconst p0 = std.process;\n'
            + "".join(f"const p{i} = p{i - 1};\n" for i in range(1, 2000))
            + "fn f(io: std.Io) !void {\n"
            + "    _ = try p1999.spawn(io, .{});\n" * 1000
            + "}\n"
        )
        facts = zig_facts.read_text(text)
        self.assertIsNone(facts.error)
        self.assertEqual([("std", "process", "spawn")] * 1000, [start.path for start in facts.starts])

    def test_a_short_field_chain_after_a_long_one_gets_its_own_fields(self) -> None:
        fields = [f"a{i}" for i in range(200)]
        text = (
            'const std = @import("std");\n'
            "fn f(n: []const u8) bool {\n"
            f'    return std.mem.eql(u8, n, @import("x.zig").{".".join(fields)}) and\n'
            '        std.mem.eql(u8, n, @import("x.zig").b);\n'
            "}\n"
        )
        facts = zig_facts.read_text(text)
        self.assertIsNone(facts.error)
        self.assertEqual([3, 4], [call.line for call in facts.eql])
        long, short = facts.eql
        imports = [value for value in long.values if value[0] == "import"]
        self.assertEqual([("import", "x.zig", *fields[:count]) for count in range(201)], imports)
        self.assertIn(("import", "x.zig", "b"), short.values)

    def test_a_field_name_after_an_early_other_in_the_same_file_is_found(self) -> None:
        # `ts.len` reads ts's string, then gives other for the field; the
        # next name reads the same string again.
        text = (
            'const ts = "agent_turn_settings";\n'
            "fn f(w: anytype) void {\n"
            "    _ = @field(w, ts.len);\n"
            "    _ = @field(w, ts);\n"
            "}\n"
        )
        repo = Repo(self)
        repo.write({"src/core/agent/worker_runtime.zig": WORKER_RUNTIME, "src/core/session/speed.zig": text})
        result = repo.check("turn-settings")
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b"src/core/session/speed.zig:4: ", result.stderr)
        self.assertNotIn(b"src/core/session/speed.zig:3: ", result.stderr)


class TargetPickBypassTests(unittest.TestCase):
    """Forms that passed TargetPickScan and the check before it (#5889's
    review, item 3): a store opened through a branch, a wrapping inside
    @as, and an alias through `try` or `.?`."""

    def found(self, files: dict[str, str]) -> dict[str, set[int]]:
        return TargetPickScanTests.found(self, files)  # type: ignore[arg-type]

    def test_a_store_opened_through_a_branch_is_a_store_call(self) -> None:
        text = (
            "fn byIf(c: bool) !void {\n"
            "    if (comptime host_target.is_wasm) return;\n"
            "    _ = try (if (c) session_adapter.Store else session_adapter.Store).open(undefined);\n"
            "}\n"
            "fn byOrelse(maybe: ?type) !void {\n"
            "    if (comptime host_target.is_wasm) return;\n"
            "    _ = try (maybe orelse session_adapter.Store).open(undefined);\n"
            "}\n"
            "fn byCatch() !void {\n"
            "    if (comptime host_target.is_wasm) return;\n"
            "    _ = try (pick() catch session_adapter.Store).open(undefined);\n"
            "}\n"
            "fn notAStore(c: bool) !void {\n"
            "    if (comptime host_target.is_wasm) return;\n"
            "    _ = try (if (c) other.Shelf else other.Box).open(undefined);\n"
            "}\n"
        )
        self.assertEqual({"src/acp/branches.zig": {1, 5, 9}}, self.found({"src/acp/branches.zig": text}))

    def test_a_wrapping_inside_at_as_makes_a_wrapped_alias(self) -> None:
        text = (
            "const in_parens = @as(bool, (@intFromBool(host_target.is_wasm) > 0));\n"
            "const in_comptime = @as(bool, comptime @intFromBool(host_target.is_wasm) > 0);\n"
            "const a_type = @as(usize, comptime @sizeOf(@TypeOf(host_target.is_wasm)));\n"
            "fn save(sink: anytype) !void {\n"
            "    if (in_parens) try sink.wholeSessionChanged(undefined, undefined);\n"
            "}\n"
            "fn load(sink: anytype) !void {\n"
            "    if (in_comptime) try sink.createSnapshot(undefined, undefined, undefined);\n"
            "}\n"
            "fn size(sink: anytype) !void {\n"
            "    if (a_type > 0) try sink.createSnapshot(undefined, undefined, undefined);\n"
            "}\n"
        )
        self.assertEqual({"src/acp/as.zig": {4, 7}}, self.found({"src/acp/as.zig": text}))

    def test_an_alias_through_try_or_an_unwrapped_optional_is_an_alias(self) -> None:
        text = (
            "const by_try = try detect(host_target.is_wasm);\n"
            "const maybe_wasm: ?bool = host_target.is_wasm;\n"
            "const by_unwrap = maybe_wasm.?;\n"
            "fn save(sink: anytype) !void {\n"
            "    if (by_try) try sink.wholeSessionChanged(undefined, undefined);\n"
            "}\n"
            "fn load(sink: anytype) !void {\n"
            "    if (by_unwrap) try sink.createSnapshot(undefined, undefined, undefined);\n"
            "}\n"
        )
        self.assertEqual({"src/acp/unwrap.zig": {4, 7}}, self.found({"src/acp/unwrap.zig": text}))


class AllowedPickPairsTests(unittest.TestCase):
    """TargetPickScan's picks_allowed_in names (file, function) pairs, so two
    functions of one file can both be allowed (#5889's review, item 2)."""

    def test_two_allowed_functions_of_one_file_are_both_allowed(self) -> None:
        repo = Repo(self)
        body = "(method: anytype) void {\n    if (comptime host_target.is_wasm) return handleNewWasmSession(method);\n}\n"
        repo.write({"src/acp/server.zig": f"fn dispatchA{body}fn dispatchB{body}fn other{body}"})
        rule = next(rule for rule in check_boundaries.RULES["session-store"] if isinstance(rule, check_boundaries.TargetPickScan))
        both = dataclasses.replace(
            rule,
            picks_allowed_in=(("src/acp/server.zig", "dispatchA"), ("src/acp/server.zig", "dispatchB")),
        )
        found = check_boundaries.target_pick_scan(check_boundaries.Tree(repo.path), both)
        self.assertEqual(["src/acp/server.zig:7: fn other(method: anytype) void {"], found)


class JoinScratchMemoryTests(unittest.TestCase):
    """The `++` walks and the const string walk reuse their lists for a file
    too (#5866's review), so a file holds about as much memory as the same
    file with little or nothing for them to read."""

    def growth(self, small: str, large: str) -> int:
        with tempfile.TemporaryDirectory() as folder:
            return facts_peak_kilobytes(folder, "large", large) - facts_peak_kilobytes(folder, "small", small)

    def test_a_long_join_of_many_names_holds_no_more_memory(self) -> None:
        # Each part of a `++` built a new list of all the names so far.
        names = "const c = true;\nconst v = " + "".join(f'if (c) "a{i}" else ' for i in range(199)) + '"a199";\n'
        field = "fn f(w: anytype) void {{\n    _ = @field(w, v{});\n}}\n"
        self.assertLess(self.growth(names + field.format(' ++ ""'), names + field.format(' ++ ""' * 4000)), 16 * 1024)

    def test_members_of_a_cycle_that_stop_growing_hold_no_more_memory(self) -> None:
        # Each pass over a cycle copied every member's names, grown or not.
        # A ring of 100 `++` takes a pass for each member, while each hub
        # holds every name from the first pass on.
        def cycle(hubs: int) -> str:
            names = "".join(f'if (c) "n{i}" else ' for i in range(100))
            ring = "const j0 = if (c) \"n0\" else (if (c) j1 else h0) ++ \"\";\n"
            ring += "".join(f'const j{i} = if (c) "n{i}" else j{(i + 1) % 100} ++ "";\n' for i in range(1, 100))
            hub = "".join(f'const h{m} = ({names}if (c) j{m} else h{(m + 1) % hubs}) ++ "";\n' for m in range(hubs))
            return "const c = true;\n" + ring + hub + "fn f(w: anytype) void {\n    _ = @field(w, j0);\n}\n"

        self.assertLess(self.growth(cycle(1), cycle(100)), 16 * 1024)

    def test_many_joins_hold_no_more_memory_than_their_output(self) -> None:
        # Each `++` that a @field call names got its own Tarjan lists. The
        # same lines in a plain call parse the same and read no `++`; about
        # 300 bytes of names and memo stay for each call.
        def calls(call: str) -> str:
            lines = "".join(f'    _ = {call}"x{i}" ++ (if (c) "a" else "b") ++ "y");\n' for i in range(100000))
            return "const c = true;\nfn g(_: anytype, _: anytype) void {}\nfn f(w: anytype) void {\n" + lines + "}\n"

        self.assertLess(self.growth(calls("g(w, "), calls("@field(w, ")), 48 * 1024)

    def test_many_const_strings_hold_no_more_memory_than_vars(self) -> None:
        # constText got a new list for each top-level const; it skips a var,
        # which parses the same.
        def strings(kind: str) -> str:
            return "".join(f'{kind} s{i} = "x{i}";\n' for i in range(200000))

        self.assertLess(self.growth(strings("var"), strings("const")), 16 * 1024)


class TreeViewTests(unittest.TestCase):
    """Tree.load reads each view of a file once and keeps the views it read
    before (#5889's review, item 4)."""

    def test_a_later_load_reads_only_the_views_and_files_it_lacks(self) -> None:
        repo = Repo(self)
        repo.write({"src/a.zig": "const a = 1;\nfn f() void {}\n", "src/b.zig": "const b = 2;\n"})
        tree = check_boundaries.Tree(repo.path)
        asked: list[tuple[list[str], tuple[bool, ...]]] = []
        real = zig_facts.read

        def read(root: pathlib.Path, paths: list[str], *views: bool) -> dict[str, zig_facts.Facts]:
            asked.append((list(paths), views))
            return real(root, paths, *views)

        with mock.patch.object(zig_facts, "read", read):
            tree.load(["src/a.zig"], code=True)
            tree.load(["src/a.zig", "src/b.zig"], names=True)
            tree.load(["src/a.zig", "src/b.zig"], code=True, names=True)
            tree.load(["src/a.zig"], names=True)
        self.assertEqual(
            [
                (["src/a.zig"], (True, False, False, False)),
                (["src/a.zig", "src/b.zig"], (False, False, False, True)),
                # b has names, so only its code is read (#5997's review).
                (["src/b.zig"], (True, False, False, False)),
            ],
            asked,
        )
        a = tree.facts["src/a.zig"]
        self.assertIsNotNone(a.code)
        self.assertEqual(["f"], [span.name for span in a.fn_spans or ()])
        self.assertEqual(["a"], [binding.name for binding in a.bindings or ()])
        self.assertIsNone(a.calls)
        self.assertIsNotNone(tree.facts["src/b.zig"].code)


class FieldWalkReuseTests(unittest.TestCase):
    """The field name, `++`, switch, call text, and const string walks
    clear the lists they reuse for a file at each use (#5867's review), so
    each fact of a file that reads many of them in turn is its own."""

    def assert_each_field_is_its_own(self, constants: str, calls: list[str], expected: list[set[str]]) -> None:
        # Each call in one file gives the names, in order, that it gives read
        # alone; a name two leaves give is given twice either way.
        def fields(body: str) -> list[tuple[str, ...]]:
            facts = zig_facts.read_text(constants + "fn f(w: anytype) void {\n" + body + "}\n")
            self.assertIsNone(facts.error)
            return [names for _line, _in_test, names in facts.fields]

        together = fields("".join(f"    _ = @field(w, {call});\n" for call in calls))
        alone = [fields(f"    _ = @field(w, {call});\n")[0] for call in calls]
        self.assertEqual(alone, together)
        self.assertEqual(expected, [set(names) for names in together])

    def test_each_field_of_a_shared_branch_chain_gets_its_own_names(self) -> None:
        chain = 'const c = true;\nconst b0 = "s0";\n' + "".join(f'const b{i} = if (c) b{i - 1} else "s{i}";\n' for i in range(1, 2000))
        reads = (1999, 3, None, 1999, 0, 1999)
        calls = [f"b{at}" if at is not None else '"plain"' for at in reads]
        expected = [{f"s{i}" for i in range(at + 1)} if at is not None else {"plain"} for at in reads]
        self.assert_each_field_is_its_own(chain, calls, expected)

    def test_each_join_and_cycle_gets_its_own_names(self) -> None:
        constants = (
            'const c = true;\nconst b0 = "s0";\n'
            + "".join(f'const b{i} = if (c) b{i - 1} else "s{i}";\n' for i in range(1, 200))
            + 'const j0 = if (c) "n0" else j1 ++ "";\nconst j1 = if (c) "n1" else j0 ++ "";\n'
            + 'const k0 = if (c) "m0" else k1 ++ "";\nconst k1 = if (c) "m1" else k2 ++ "";\nconst k2 = if (c) "m2" else k0 ++ "";\n'
        )
        calls = ['b199 ++ "" ++ "x"', '"q" ++ "r"', "j0", "k1", '"y" ++ b1', "j1"]
        expected = [{f"s{i}x" for i in range(200)}, {"qr"}, {"n0", "n1"}, {"m0", "m1", "m2"}, {"ys0", "ys1"}, {"n0", "n1"}]
        self.assert_each_field_is_its_own(constants, calls, expected)

    def test_each_switch_and_call_gets_its_own_names_and_text(self) -> None:
        text = (
            "fn f(a: anytype, b: anytype) void {\n"
            "    switch (a.a_rather_long_field_name) { else => {} }\n"
            "    switch (b) { else => {} }\n"
            "    aRatherLongFunctionName(a.first_argument, a.second_argument);\n"
            "    g(b);\n"
            "}\n"
        )
        facts = zig_facts.read_text(text, calls=True)
        self.assertIsNone(facts.error)
        self.assertEqual([("a_rather_long_field_name",), ("b",)], [names for _line, _in_test, names in facts.switches])
        calls = [(call.callee, tuple(call.args)) for call in facts.calls or ()]
        self.assertEqual([("aRatherLongFunctionName", ("a.first_argument", "a.second_argument")), ("g", ("b",))], calls)

    def test_each_const_string_gets_its_own_text(self) -> None:
        # d names b's chain, read before c's: it keeps b's text.
        text = 'const a = "A";\nconst b = a;\nconst c = "C";\nconst d = b;\nconst e = (c);\n'
        facts = zig_facts.read_text(text)
        self.assertIsNone(facts.error)
        self.assertEqual([("a", "A"), ("b", "A"), ("c", "C"), ("d", "A"), ("e", "C")], [(name, value) for _line, _public, name, value in facts.const_strings])


class AllowedPickOrderTests(unittest.TestCase):
    """TargetPickScan needs each file that picks_allowed_in names once, in
    the rule's order, so a missing file is named the same way on every run
    (#5988's review)."""

    def rule(self, pairs: tuple[tuple[str, str], ...]) -> check_boundaries.TargetPickScan:
        rule = next(rule for rule in check_boundaries.RULES["session-store"] if isinstance(rule, check_boundaries.TargetPickScan))
        return dataclasses.replace(rule, picks_allowed_in=pairs)

    def test_each_allowed_file_is_needed_once_in_the_rule_order(self) -> None:
        repo = Repo(self)
        repo.write({"src/acp/a.zig": "fn x() void {}\nfn z() void {}\n", "src/acp/b.zig": "fn y() void {}\n"})
        tree = check_boundaries.Tree(repo.path)
        needed: list[str] = []
        real = tree.need

        def need(path: str, folder: bool = False) -> None:
            if not folder:
                needed.append(path)
            real(path, folder)

        with mock.patch.object(tree, "need", need):
            check_boundaries.target_pick_scan(tree, self.rule((("src/acp/b.zig", "y"), ("src/acp/a.zig", "x"), ("src/acp/b.zig", "z"), ("src/acp/a.zig", "z"))))
        self.assertEqual(["src/acp/b.zig", "src/acp/a.zig"], needed)

    def test_the_first_missing_allowed_file_is_the_one_named(self) -> None:
        repo = Repo(self)
        repo.write({"src/acp/c.zig": "fn c() void {}\n"})
        missing = tuple((f"src/acp/missing_{n}.zig", "f") for n in range(8))
        with self.assertRaisesRegex(check_boundaries.CheckError, "^src/acp/missing_0.zig is named in a boundary rule"):
            check_boundaries.target_pick_scan(check_boundaries.Tree(repo.path), self.rule(missing))


class ObjectScratchMemoryTests(unittest.TestCase):
    """objectNames reuses one work list for a file (#6008's review), so
    fields whose object is a branch hold no more memory than fields whose
    object is a name, in a file of the same tokens and names."""

    def test_many_branch_objects_hold_no_more_memory_than_name_objects(self) -> None:
        # `(a orelse a).x` and `(a).x orelse a` parse to the same nodes and
        # give the same names; only the first walks a branch for x's object.
        peaks = []
        with tempfile.TemporaryDirectory() as folder:
            for name, line in (("names", "    _ = (a).x orelse a;\n"), ("branches", "    _ = (a orelse a).x;\n")):
                peaks.append(facts_peak_kilobytes(folder, name, "fn f(a: anytype) void {\n" + line * 150000 + "}\n", "--names"))
        self.assertLess(peaks[1] - peaks[0], 8 * 1024, peaks)


class TreeViewKeepTests(unittest.TestCase):
    """Tree.load keeps every view it read before when a later load asks for
    another (#5997's review): names, fn_spans, bindings, calls, functions,
    and strings, as well as code."""

    def test_each_view_read_before_stays(self) -> None:
        repo = Repo(self)
        repo.write({"src/a.zig": 'const a = "s";\nfn f() void {\n    g(a);\n}\nfn g(_: anytype) void {}\n'})
        tree = check_boundaries.Tree(repo.path)
        for views in ({"names": True}, {"calls": True}, {"strings": True}, {"code": True}):
            tree.load(["src/a.zig"], **views)
        facts = tree.facts["src/a.zig"]
        self.assertIn("a", [name.name for name in facts.names or ()])
        self.assertEqual(["f", "g"], [span.name for span in facts.fn_spans or ()])
        self.assertEqual(["a"], [binding.name for binding in facts.bindings or ()])
        self.assertEqual(["g"], [call.callee for call in facts.calls or ()])
        self.assertTrue(facts.functions)
        self.assertIsNotNone(facts.strings)
        self.assertIsNotNone(facts.code)


# What each list of paths in a rule may hold, as each rule's docstring says
# and in the order the scans read them: "file", a file only, or "place", a
# folder or a file that ends in `.zig`. The test keeps its own copy, so a
# wrong kind in check_boundaries fails it (#6098's review).
RULE_PATH_KINDS = {
    check_boundaries.NoReach: (("banned", "place"), ("step_banned", "place")),
    check_boundaries.Scan: (("allowed", "place"), ("allowed_in", "file")),
    check_boundaries.DoorScan: (("allowed", "place"), ("allowed_in", "file"), ("allowed_decls", "file")),
    check_boundaries.FieldSwitchScan: (("allowed", "place"),),
    check_boundaries.TargetPickScan: (("picks_allowed_in", "file"),),
    check_boundaries.StartDoor: (("allowed", "file"), ("exceptions", "file")),
    check_boundaries.OwnImports: (("paths", "file"),),
}

# The scan of each kind of rule above.
RULE_SCANS = {
    check_boundaries.NoReach: check_boundaries.no_reach,
    check_boundaries.Scan: check_boundaries.scan,
    check_boundaries.DoorScan: check_boundaries.door_scan,
    check_boundaries.FieldSwitchScan: check_boundaries.field_switch_scan,
    check_boundaries.TargetPickScan: check_boundaries.target_pick_scan,
    check_boundaries.StartDoor: check_boundaries.start_door,
    check_boundaries.OwnImports: check_boundaries.own_imports,
}


def entry_path(entry: str | tuple[str, ...]) -> str:
    """The path of an entry of a list of paths: the entry, or its first item."""
    return entry if isinstance(entry, str) else entry[0]


class NeedOnceTests(unittest.TestCase):
    """Every scan needs each file and folder its rule's own lists name once,
    in the rule's order, each as its list may hold it (#6060's and #6098's
    reviews). The files of its sources are needed by Tree.sources, which this
    leaves out."""

    def test_each_scan_needs_each_path_once_as_its_list_holds_it(self) -> None:
        cb = check_boundaries
        tree = cb.Tree(ROOT)
        real = tree.need
        real_sources = tree.sources
        listing = False

        def sources(names: str | tuple[str, ...]) -> list[str]:
            nonlocal listing
            listing = True
            try:
                return real_sources(names)
            finally:
                listing = False

        seen: set[type] = set()
        for name, rules in cb.RULES.items():
            for rule in rules:
                if type(rule) not in RULE_PATH_KINDS:
                    continue
                kinds = RULE_PATH_KINDS[type(rule)]
                # Each list doubled: each path must still be needed once.
                doubled = dataclasses.replace(rule, **{field: getattr(rule, field) * 2 for field, _kind in kinds})
                expected = list(
                    dict.fromkeys(
                        (entry_path(entry), kind == "place" and not entry_path(entry).endswith(".zig"))
                        for field, kind in kinds
                        for entry in getattr(rule, field)
                    )
                )
                needed: list[tuple[str, bool]] = []

                def need(path: str, folder: bool = False) -> None:
                    if not listing:
                        needed.append((path, folder))
                    real(path, folder)

                with (
                    self.subTest(name, kind=type(rule).__name__),
                    mock.patch.object(tree, "need", need),
                    mock.patch.object(tree, "sources", sources),
                ):
                    RULE_SCANS[type(rule)](tree, doubled)
                    self.assertEqual(expected, needed)
                    seen.add(type(rule))
        self.assertEqual(set(RULE_PATH_KINDS), seen)


class PathKindTests(unittest.TestCase):
    """A folder in a list of a rule that names files only fails the check,
    as it did before #6098; a folder in a list that may hold folders does
    not (#6098's review)."""

    folder = "src/core/recovery"
    # The entries of these lists are (path, name) or (path, function,
    # reason); the others' entries are paths.
    widths = {"allowed_in": 2, "allowed_decls": 2, "picks_allowed_in": 2, "exceptions": 3}

    def with_folder(self, rule: object, field: str) -> object:
        width = self.widths.get(field, 1)
        entry = self.folder if width == 1 else (self.folder, *(["f"] * (width - 1)))
        return dataclasses.replace(rule, **{field: (entry,)})

    def rules(self) -> list[tuple[str, object]]:
        found = {}
        for name, rules in check_boundaries.RULES.items():
            for rule in rules:
                found.setdefault(type(rule), (name, rule))
        self.assertTrue(set(RULE_PATH_KINDS) <= set(found))
        return [found[kind] for kind in RULE_PATH_KINDS]

    def test_a_folder_in_a_list_of_files_fails_the_check(self) -> None:
        tree = check_boundaries.Tree(ROOT)
        checked = 0
        for name, rule in self.rules():
            for field, kind in RULE_PATH_KINDS[type(rule)]:
                if kind != "file":
                    continue
                checked += 1
                with self.subTest(name, field=f"{type(rule).__name__}.{field}"):
                    with self.assertRaisesRegex(check_boundaries.CheckError, f"^{self.folder} is named in a boundary rule"):
                        RULE_SCANS[type(rule)](tree, self.with_folder(rule, field))
        self.assertEqual(7, checked)

    def test_a_folder_named_as_a_place_and_as_a_file_fails_the_check(self) -> None:
        # The same folder in a list of places and a list of files of one
        # rule: it is needed once as each, and the file check fails.
        tree = check_boundaries.Tree(ROOT)
        checked = 0
        for name, rule in self.rules():
            kinds = RULE_PATH_KINDS[type(rule)]
            places = [field for field, kind in kinds if kind == "place"]
            files = [field for field, kind in kinds if kind == "file"]
            for place in places:
                for field in files:
                    checked += 1
                    both = self.with_folder(self.with_folder(rule, place), field)
                    with self.subTest(name, place=place, file=field):
                        with self.assertRaisesRegex(check_boundaries.CheckError, f"^{self.folder} is named in a boundary rule"):
                            RULE_SCANS[type(rule)](tree, both)
        self.assertEqual(3, checked)

    def test_a_folder_in_a_list_of_places_is_accepted(self) -> None:
        tree = check_boundaries.Tree(ROOT)
        checked = 0
        for name, rule in self.rules():
            for field, kind in RULE_PATH_KINDS[type(rule)]:
                if kind != "place":
                    continue
                checked += 1
                with self.subTest(name, field=f"{type(rule).__name__}.{field}"):
                    RULE_SCANS[type(rule)](tree, self.with_folder(rule, field))
        self.assertEqual(5, checked)


class ScratchListMemoryTests(unittest.TestCase):
    """The last lists zig_facts made for each call and dropped in the file's
    arena (#6072's review): resolve's list of an import's parts, the `++`
    each visit of a join names, each pass's copy of a cycle member's names,
    and each pass's copies of the names a cycle joins again. Each file is
    compared with one of the same size that does not use the list."""

    def growth(self, base: str, variant: str) -> int:
        with tempfile.TemporaryDirectory() as folder:
            return facts_peak_kilobytes(folder, "variant", variant) - facts_peak_kilobytes(folder, "base", base)

    def test_many_calls_through_an_import_hold_no_more_memory(self) -> None:
        # Each call's callee is resolved; through an import, to a list of
        # its parts, which resolve made for each call.
        calls = "fn f() void {\n" + '    std.debug.print("", .{});\n' * 150000 + "}\n"
        self.assertLess(self.growth("const std = struct {};\n" + calls, 'const std = @import("std");\n' + calls), 8 * 1024)

    def test_joins_that_name_a_join_hold_no_more_memory(self) -> None:
        # Each visit of a `++` whose part names another `++` made a list of
        # them.
        lines = "".join(f'    _ = @field(w, b ++ "x{i}");\n' for i in range(150000))
        body = "fn f(w: anytype) void {\n" + lines + "}\n"
        self.assertLess(self.growth('const b = "";\n' + body, 'const b = "" ++ "";\n' + body), 4 * 1024)

    def test_a_ring_of_joins_holds_no_more_memory(self) -> None:
        # Each pass over a ring of 140 `++` copied each member's names.
        def ring(size: int) -> str:
            joins = "".join(f'const j{i} = if (c) "n{i}" else j{(i + 1) % size} ++ "";\n' for i in range(size))
            return "const c = true;\n" + joins + "fn f(w: anytype) void {\n    _ = @field(w, j0);\n}\n"

        self.assertLess(self.growth(ring(2), ring(140)), 8 * 1024)

    def test_names_a_cycle_joins_again_hold_no_more_memory(self) -> None:
        # Each pass over a cycle copied again every name its hubs join,
        # though each hub has them all from the first pass.
        def cycle(hubs: int) -> str:
            names = "".join(f'if (c) "n{i}" else ' for i in range(100))
            ring = 'const j0 = if (c) "n0" else (if (c) j1 else h0) ++ "";\n'
            ring += "".join(f'const j{i} = if (c) "n{i}" else j{(i + 1) % 100} ++ "";\n' for i in range(1, 100))
            hub = "".join(f'const h{m} = ({names}if (c) j{m % 100} else h{(m + 1) % hubs}) ++ "";\n' for m in range(hubs))
            return "const c = true;\n" + ring + hub + "fn f(w: anytype) void {\n    _ = @field(w, j0);\n}\n"

        self.assertLess(self.growth(cycle(1), cycle(130)), 4 * 1024)


class PlainRulePathTests(unittest.TestCase):
    """A rule path written so that `inside` can never match it, such as one
    that ends in `/`, fails the check: it guarded nothing while the folder
    it names was there (#6145's gate, item 18)."""

    def scan_rule(self) -> check_boundaries.Scan:
        return next(rule for rule in check_boundaries.RULES["indexer"] if isinstance(rule, check_boundaries.Scan))

    def test_a_place_that_ends_in_a_slash_fails_the_check(self) -> None:
        tree = check_boundaries.Tree(ROOT)
        rule = dataclasses.replace(self.scan_rule(), allowed=("src/core/recovery/",))
        with self.assertRaisesRegex(check_boundaries.CheckError, "^src/core/recovery/ is named in a boundary rule"):
            check_boundaries.scan(tree, rule)

    def test_each_path_inside_cannot_match_fails_wherever_a_rule_names_it(self) -> None:
        tree = check_boundaries.Tree(ROOT)
        scan = self.scan_rule()
        front = next(rule for rule in check_boundaries.RULES["recovery"] if isinstance(rule, check_boundaries.FrontDoor))
        for written in ("src/core/recovery/", "./src/core/recovery", "src/core//recovery", "src/core/agents/../recovery"):
            cases = {
                "Scan.allowed": (check_boundaries.scan, dataclasses.replace(scan, allowed=(written,))),
                "Scan.sources": (check_boundaries.scan, dataclasses.replace(scan, sources=written)),
                "FrontDoor.folder": (check_boundaries.front_door, dataclasses.replace(front, folder=written)),
            }
            for where, (run, rule) in cases.items():
                with self.subTest(written=written, where=where):
                    with self.assertRaisesRegex(check_boundaries.CheckError, f"^{re.escape(written)} is named in a boundary rule but no path matches it as written: write src/core/recovery$"):
                        run(tree, rule)

    def test_the_same_folder_written_plainly_is_accepted(self) -> None:
        tree = check_boundaries.Tree(ROOT)
        check_boundaries.scan(tree, dataclasses.replace(self.scan_rule(), allowed=("src/core/recovery",)))


class PlainRulePathAllowTests(unittest.TestCase):
    """A rule may name a path only when each part between its slashes is a
    name other than `.` and `..`: the spelling git, import_path, and
    real_path give each file. `.`, `..`, `../x`, `/x`, and `//x` are each
    their own normal form, and each named a folder or a file that is there,
    but no file of the tree matches them, so the rule guarded nothing
    (#6170's review)."""

    # Each form, for a list of folders or files and for a list of files.
    place_forms = (".", "..", f"../{ROOT.name}/src/ui", str(ROOT / "src/ui"), "/" + str(ROOT / "src/ui"))
    file_forms = (".", "..", f"../{ROOT.name}/src/main.zig", str(ROOT / "src/main.zig"), "/" + str(ROOT / "src/main.zig"))

    # Each path field of each kind of rule: whether it holds files only, and
    # the shape of its value: a path, a list of paths, or a list of tuples
    # whose first item is the path, with this many items.
    fields = {
        check_boundaries.NoReach: (("folder", "place", 0), ("banned", "place", 1), ("step_banned", "place", 1)),
        check_boundaries.FrontDoor: (("folder", "place", 0), ("door", "file", 0)),
        check_boundaries.NameFrontDoor: (("module", "file", 0),),
        check_boundaries.OwnImports: (("sources", "place", 0), ("paths", "file", 1)),
        check_boundaries.Scan: (("sources", "place", 0), ("allowed", "place", 1), ("allowed_in", "file", 2)),
        check_boundaries.DoorScan: (("sources", "place", 0), ("allowed", "place", 1), ("allowed_in", "file", 2), ("allowed_decls", "file", 2)),
        check_boundaries.FieldSwitchScan: (("sources", "place", 0), ("allowed", "place", 1)),
        check_boundaries.TargetPickScan: (("sources", "place", 0), ("picks_allowed_in", "file", 2)),
        check_boundaries.StartDoor: (("sources", "place", 0), ("allowed", "file", 1), ("exceptions", "file", 3)),
    }
    scans = {
        **RULE_SCANS,
        check_boundaries.FrontDoor: check_boundaries.front_door,
        check_boundaries.NameFrontDoor: check_boundaries.name_front_door,
        check_boundaries.OwnImports: check_boundaries.own_imports,
    }

    def value(self, written: str, width: int) -> object:
        if width == 0:
            return written
        if width == 1:
            return (written,)
        return ((written, *(["f"] * (width - 1))),)

    def test_each_form_fails_in_each_path_field_of_each_kind_of_rule(self) -> None:
        tree = check_boundaries.Tree(ROOT)
        rules = {}
        for rules_of_name in check_boundaries.RULES.values():
            for rule in rules_of_name:
                rules.setdefault(type(rule), rule)
        self.assertEqual(set(self.fields), set(rules) & set(self.fields))
        checked = 0
        for kind, fields in self.fields.items():
            for field, holds, width in fields:
                for written in self.place_forms if holds == "place" else self.file_forms:
                    checked += 1
                    rule = dataclasses.replace(rules[kind], **{field: self.value(written, width)})
                    with self.subTest(f"{kind.__name__}.{field}", written=written):
                        with self.assertRaisesRegex(check_boundaries.CheckError, f"^{re.escape(written)} is named in a boundary rule but no path matches it as written$"):
                            self.scans[kind](tree, rule)
        self.assertEqual(5 * 22, checked)

    def test_a_hint_is_given_only_when_it_passes_the_rule(self) -> None:
        tree = check_boundaries.Tree(ROOT)
        for written, hint in (
            ("src/core/recovery/", ": write src/core/recovery"),
            ("src/core/agents/../recovery", ": write src/core/recovery"),
            ("./", ""),
            ("src/core/../..", ""),
            ("/" + str(ROOT / "src/ui") + "/", ""),
        ):
            with self.subTest(written=written):
                with self.assertRaisesRegex(check_boundaries.CheckError, f"^{re.escape(written)} is named in a boundary rule but no path matches it as written{re.escape(hint)}$"):
                    tree.need(written, folder=True)

    def test_an_empty_path_fails_and_is_shown_quoted(self) -> None:
        with self.assertRaisesRegex(check_boundaries.CheckError, '^"" is named in a boundary rule but no path matches it as written$'):
            check_boundaries.Tree(ROOT).need("", folder=True)


class RulePathAsWrittenTests(unittest.TestCase):
    """git reads a rule path as written, a rule path that leads through a
    link fails the check, and so does one with a NUL byte (#6216's
    test-review: each passed before and guarded nothing, or crashed)."""

    def test_a_path_with_a_nul_byte_fails_the_check(self) -> None:
        with self.assertRaisesRegex(check_boundaries.CheckError, "is named in a boundary rule but no path matches it as written$"):
            check_boundaries.Tree(ROOT).need("src/ui\0x", folder=True)

    def test_git_lists_a_folder_named_with_a_colon_as_written(self) -> None:
        # git reads a pathspec that starts with `:` as magic, which listed
        # no file here.
        repo = Repo(self)
        repo.write({":ui/a.zig": "", "a/c.zig": ""})
        self.assertEqual([":ui/a.zig"], check_boundaries.Tree(repo.path).sources(":ui"))

    def test_a_rule_path_that_leads_through_a_link_fails_the_check(self) -> None:
        repo = Repo(self)
        repo.write({"src/core/agents/a.zig": ""})
        os.symlink("src/core/agents", repo.path / "link_agents")
        os.symlink("src/core/agents/a.zig", repo.path / "link_a.zig")
        tree = check_boundaries.Tree(repo.path)
        for written, folder, real in (("link_agents", True, "src/core/agents"), ("link_a.zig", False, "src/core/agents/a.zig")):
            with self.subTest(written=written):
                with self.assertRaisesRegex(check_boundaries.CheckError, f"^{written} is named in a boundary rule but leads through a link, so no path matches it as written: write {re.escape(real)}$"):
                    tree.need(written, folder=folder)
        tree.need("src/core/agents", folder=True)


class PeakHelperTests(unittest.TestCase):
    """The memory helpers fail when the run they measure fails, also under
    `python3 -O`, which drops an `assert` statement (#6167's review)."""

    def test_an_error_record_fails_the_measure(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            with self.assertRaisesRegex(AssertionError, "^zig_facts gave bad.zig an error: "):
                facts_peak_kilobytes(folder, "bad", "const a = ;\n")

    def test_a_run_that_writes_no_record_fails_the_measure(self) -> None:
        def writes_nothing(command: list[str]) -> int:
            pathlib.Path(command[3]).write_text("")
            return 0

        with tempfile.TemporaryDirectory() as folder, mock.patch(f"{__name__}.peak_kilobytes", writes_nothing):
            with self.assertRaisesRegex(AssertionError, "^zig_facts wrote no fact for empty.zig$"):
                facts_peak_kilobytes(folder, "empty", "const a = 1;\n")

    def test_a_command_that_fails_fails_the_measure(self) -> None:
        with self.assertRaisesRegex(AssertionError, "exited with status 3"):
            peak_kilobytes([sys.executable, "-c", "raise SystemExit(3)"])

    def test_each_failure_holds_under_python_dash_o(self) -> None:
        # Under -O an assert statement is not run, so each check must raise
        # on its own. Each script exits 0 only when the helper raises, and
        # prints the message it raised with.
        calls = (
            ("with tempfile.TemporaryDirectory() as folder:\n    t.facts_peak_kilobytes(folder, 'bad', 'const a = ;\\n')", r"^zig_facts gave bad\.zig an error: "),
            ("t.peak_kilobytes([sys.executable, '-c', 'raise SystemExit(3)'])", r"exited with status 3$"),
            # A run that writes no record: the stub writes an empty out file.
            (
                "t.peak_kilobytes = lambda command: pathlib.Path(command[3]).write_text('')\n"
                "with tempfile.TemporaryDirectory() as folder:\n    t.facts_peak_kilobytes(folder, 'empty', 'const a = 1;\\n')",
                r"^zig_facts wrote no fact for empty\.zig$",
            ),
        )
        for call, message in calls:
            script = (
                "import pathlib, sys, tempfile\n"
                "from scripts.tests import test_check_boundaries as t\n"
                "try:\n" + "".join(f"    {line}\n" for line in call.splitlines()) + "except AssertionError as error:\n"
                "    print(error)\n"
                "    sys.exit(0)\n"
                "sys.exit(1)\n"
            )
            with self.subTest(call=call):
                result = subprocess.run([sys.executable, "-O", "-B", "-c", script], cwd=ROOT, capture_output=True, text=True, timeout=600)
                self.assertEqual(0, result.returncode, result.stdout + result.stderr)
                self.assertRegex(result.stdout.strip(), message)


class RulePathAsWrittenGapTests(unittest.TestCase):
    """The two cases #6216's gate found untested: a folder named with a colon
    in a list of sources, which git lists through the other branch of
    Tree.sources, and a link that leads out of the repository, which has no
    real path a rule may name, so it gets no hint."""

    def test_git_lists_a_colon_folder_in_a_list_of_sources_as_written(self) -> None:
        repo = Repo(self)
        repo.write({":ui/a.zig": "", "b.zig": ""})
        self.assertEqual([":ui/a.zig", "b.zig"], check_boundaries.Tree(repo.path).sources((":ui", "b.zig")))

    def test_a_link_out_of_the_repository_fails_with_no_hint(self) -> None:
        repo = Repo(self)
        repo.write({"src/a.zig": ""})
        outside = repo.path.parent / "outside"
        outside.mkdir()
        os.symlink(outside, repo.path / "out_link")
        with self.assertRaisesRegex(check_boundaries.CheckError, "^out_link is named in a boundary rule but leads through a link, so no path matches it as written$"):
            check_boundaries.Tree(repo.path).need("out_link", folder=True)


class PathspecDoorTests(unittest.TestCase):
    """Every git pathspec the check builds comes from `pathspec`, which reads
    a rule path as written, to list it or to leave it out (#6216's review:
    an exclude without `literal` read `src/a*` as a pattern and left out
    other folders, so their crossings were not read)."""

    def test_no_code_but_pathspec_builds_a_pathspec(self) -> None:
        source = (ROOT / "scripts" / "check_boundaries.py").read_text()
        tree = ast.parse(source)
        door = next(node for node in tree.body if isinstance(node, ast.FunctionDef) and node.name == "pathspec")
        found = [
            f"{number}: {line.strip()}"
            for number, line in enumerate(source.splitlines(), 1)
            if re.search(r"[\"']:\(", line) and not door.lineno <= number <= door.end_lineno
        ]
        self.assertEqual([], found)

    def test_git_reads_only_pathspecs(self) -> None:
        # A pathspec built some other way, by `+`, `%`, `format`, or a
        # constant, or a path given to git as it is, is caught by its call:
        # git lists files only through Tree.listing, and every argument it
        # gets is a pathspec() call or ".", the whole tree.
        tree = ast.parse((ROOT / "scripts" / "check_boundaries.py").read_text())
        methods = next(node for node in ast.walk(tree) if isinstance(node, ast.ClassDef) and node.name == "Tree").body
        method = {node.name: {id(inner) for inner in ast.walk(node)} for node in methods if isinstance(node, ast.FunctionDef)}
        found = []
        for node in ast.walk(tree):
            if not isinstance(node, ast.Call) or not isinstance(node.func, ast.Attribute):
                continue
            owner = node.func.value.id if isinstance(node.func.value, ast.Name) else None
            # Tree.files hands its own pathspecs on to Tree.listing.
            if node.func.attr in ("files", "listing") and id(node) not in method["files"]:
                for argument in node.args:
                    whole_tree = isinstance(argument, ast.Constant) and argument.value == "."
                    built = isinstance(argument, ast.Call) and isinstance(argument.func, ast.Name) and argument.func.id == "pathspec"
                    if not whole_tree and not built:
                        found.append(f"{node.lineno}: {node.func.attr}() gets {ast.unparse(argument)}")
                self.assertEqual([], node.keywords, f"{node.lineno}: {node.func.attr}() takes only pathspecs")
            starts = owner in ("child_process", "subprocess") or (owner == "os" and node.func.attr.startswith(("system", "popen", "exec", "spawn", "posix_spawn")))
            if starts and id(node) not in method["listing"]:
                found.append(f"{node.lineno}: {ast.unparse(node.func)} runs a process outside Tree.listing")
        self.assertEqual([], found)

    def test_a_front_door_with_a_pattern_in_its_folder_reads_every_other_folder(self) -> None:
        repo = Repo(self)
        repo.write({"src/a*/door.zig": "", "src/a*/inner.zig": "", "src/ab/bad.zig": 'const inner = @import("../a*/inner.zig");\n'})
        found = check_boundaries.front_door(check_boundaries.Tree(repo.path), check_boundaries.FrontDoor("src/a*", "door.zig", "only the door"))
        self.assertEqual(1, len(found), found)
        self.assertTrue(found[0].startswith("src/ab/bad.zig:1:"), found)

    def test_a_name_door_with_a_pattern_in_its_module_reads_every_other_file(self) -> None:
        repo = Repo(self)
        repo.write(
            {
                "mod*.zig": 'pub const tool_name = "v";\n',
                "modx.zig": 'fn f(x: []const u8) bool {\n    return @import("std").mem.eql(u8, x, "v");\n}\n',
            }
        )
        rule = check_boundaries.NameFrontDoor("mod*.zig", "tool_name", "v", "use the constant")
        found = check_boundaries.name_front_door(check_boundaries.Tree(repo.path), rule)
        self.assertEqual(1, len(found), found)
        self.assertTrue(found[0].startswith("modx.zig:"), found)


class RulePathDoorTests(unittest.TestCase):
    """Every path field of every kind of rule goes through Tree.need, which
    checks a rule path's form, a NUL byte, that it is there, and that it does
    not lead through a link (#6216's review: OwnImports.paths skipped the
    link check). A field that skips a check fails here."""

    # The path each check gets, for a list of folders or files and for a
    # list of files, and the message it must fail with.
    checks = {
        "form": (("src/ui/", "src/main.zig/"), "no path matches it as written"),
        "nul": (("src/ui\0x", "src/main.zig\0"), "no path matches it as written"),
        "missing": (("src/no_such_folder", "src/no_such_file.zig"), "is not in the tree"),
        "link": (("src/ui", "src/main.zig"), "leads through a link"),
    }

    def test_each_check_fails_in_each_path_field_of_each_kind_of_rule(self) -> None:
        forms = PlainRulePathAllowTests()
        tree = check_boundaries.Tree(ROOT)
        real = tree.real
        rules = {}
        for rules_of_name in check_boundaries.RULES.values():
            for rule in rules_of_name:
                rules.setdefault(type(rule), rule)
        checked = 0
        for kind, fields in forms.fields.items():
            for field, holds, width in fields:
                for check, (paths, message) in self.checks.items():
                    written = paths[0] if holds == "place" else paths[1]
                    linked = written
                    if kind is check_boundaries.FrontDoor and field == "door":
                        # The door is a name in its folder.
                        folder = rules[kind].folder
                        written = {"form": "door.zig/", "nul": "door.zig\0", "missing": "no_such.zig", "link": rules[kind].door}[check]
                        linked = f"{folder}/{written}"
                    rule = dataclasses.replace(rules[kind], **{field: forms.value(written, width)})

                    def leads_away(path: str, linked: str = linked) -> str | None:
                        # Only the path under test leads through a link.
                        return f"{path}_real" if check == "link" and path == linked else real(path)

                    checked += 1
                    with self.subTest(f"{kind.__name__}.{field}", check=check), mock.patch.object(tree, "real", leads_away):
                        with self.assertRaisesRegex(check_boundaries.CheckError, re.escape(message)):
                            forms.scans[kind](tree, rule)
        self.assertEqual(4 * 22, checked)

    # The fields of each kind of rule that name no path. Every other field
    # must be in the path fields' table, so a new field is one or the other.
    not_paths = {
        check_boundaries.NoReach: {"message", "step_message"},
        check_boundaries.FrontDoor: {"message"},
        check_boundaries.NameFrontDoor: {"constant", "value", "message"},
        check_boundaries.OwnImports: {"message", "names", "own"},
        check_boundaries.Scan: {"patterns", "message", "view", "globals", "outside_tests", "multiline"},
        check_boundaries.DoorScan: {"matches", "patterns", "message", "alias", "alias_writes"},
        check_boundaries.FieldSwitchScan: {"message", "fields", "switch_on"},
        check_boundaries.TargetPickScan: {"message", "picks", "alias_kinds", "store_calls", "store_fields", "wrapped_not_alias_kinds", "field_name_kinds"},
        check_boundaries.StartDoor: {"message"},
    }

    def test_every_field_of_every_kind_of_rule_is_in_the_path_table_or_names_no_path(self) -> None:
        table = PlainRulePathAllowTests.fields
        kinds = {type(rule) for rules in check_boundaries.RULES.values() for rule in rules}
        self.assertEqual(kinds, set(table))
        self.assertEqual(kinds, set(self.not_paths))
        for kind in kinds:
            paths = {field for field, _holds, _width in table[kind]}
            with self.subTest(kind.__name__):
                self.assertEqual({field.name for field in dataclasses.fields(kind)}, paths | self.not_paths[kind])
                self.assertEqual(set(), paths & self.not_paths[kind])
                self.assertLessEqual({field for field, _kind in check_boundaries.RULE_PATHS.get(kind, ())}, paths)

    def test_an_allowed_import_path_that_leads_through_a_link_fails_the_check(self) -> None:
        repo = Repo(self)
        repo.write({"src/real/ok.zig": "", "src/mod/x.zig": 'const ok = @import("../link_ok.zig");\n'})
        os.symlink("real/ok.zig", repo.path / "src/link_ok.zig")
        rule = check_boundaries.OwnImports("src/mod", "only its own files", paths=("src/link_ok.zig",))
        with self.assertRaisesRegex(check_boundaries.CheckError, "^src/link_ok.zig is named in a boundary rule but leads through a link, so no path matches it as written: write src/real/ok.zig$"):
            check_boundaries.own_imports(check_boundaries.Tree(repo.path), rule)


class GitFirstTests(unittest.TestCase):
    """Outside a repository every rule shows git's error, whatever the order
    it checks its paths in: the tree asks git before any rule path is
    checked (#6286's review: own_imports needed its allowed paths before it
    asked git, so it named a missing file)."""

    def test_own_imports_outside_a_repository_shows_git_s_error(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            rule = check_boundaries.OwnImports("src/hooks", "only its own files", paths=("src/core/regex/regex.zig",))
            with self.assertRaisesRegex(check_boundaries.CheckError, "^git ls-files failed"):
                check_boundaries.own_imports(check_boundaries.Tree(pathlib.Path(folder)), rule)

    def test_every_rule_of_every_kind_outside_a_repository_shows_git_s_error(self) -> None:
        scans = PlainRulePathAllowTests.scans
        kinds = set()
        with tempfile.TemporaryDirectory() as folder:
            for name, rules in check_boundaries.RULES.items():
                for rule in rules:
                    kinds.add(type(rule))
                    with self.subTest(name, kind=type(rule).__name__):
                        with self.assertRaisesRegex(check_boundaries.CheckError, "^git ls-files failed"):
                            scans[type(rule)](check_boundaries.Tree(pathlib.Path(folder)), rule)
        self.assertEqual(set(scans), kinds)

    def test_no_code_but_tree_plain_checks_a_rule_path_s_form(self) -> None:
        # Tree.plain asks git first, so a form check anywhere else could
        # come before git's error again.
        tree = ast.parse((ROOT / "scripts" / "check_boundaries.py").read_text())
        door = next(node for node in ast.walk(tree) if isinstance(node, ast.ClassDef) and node.name == "Tree")
        door = next(node for node in door.body if isinstance(node, ast.FunctionDef) and node.name == "plain")
        inside = {id(node) for node in ast.walk(door)}
        found = [
            f"{node.lineno}: {ast.unparse(node)}"
            for node in ast.walk(tree)
            if isinstance(node, ast.Call) and isinstance(node.func, ast.Name) and node.func.id == "need_plain" and id(node) not in inside
        ]
        self.assertEqual([], found)


    def test_outside_a_repository_a_bad_rule_path_still_shows_git_s_error(self) -> None:
        # However a form check is written, it cannot come before git's
        # error: each path field of each kind of rule, with a path no file
        # matches or a NUL byte, still shows git's error.
        forms = PlainRulePathAllowTests()
        rules = {}
        for rules_of_name in check_boundaries.RULES.values():
            for rule in rules_of_name:
                rules.setdefault(type(rule), rule)
        written = {"place": ("src/ui/", "src/ui\0x"), "file": ("src/main.zig/", "src/main.zig\0")}
        checked = 0
        with tempfile.TemporaryDirectory() as folder:
            for kind, fields in forms.fields.items():
                for field, holds, width in fields:
                    bad = ("door.zig/", "door.zig\0") if (kind, field) == (check_boundaries.FrontDoor, "door") else written[holds]
                    for path in bad:
                        checked += 1
                        rule = dataclasses.replace(rules[kind], **{field: forms.value(path, width)})
                        with self.subTest(f"{kind.__name__}.{field}", path=path):
                            with self.assertRaisesRegex(check_boundaries.CheckError, "^git ls-files failed"):
                                forms.scans[kind](check_boundaries.Tree(pathlib.Path(folder)), rule)
        self.assertEqual(2 * 22, checked)

    def test_a_file_that_cannot_be_read_elsewhere_fails_only_a_rule_that_reads_it(self) -> None:
        # Asking git first reads nothing in the tree: a link loop outside a
        # rule's files does not fail a rule that names only its files
        # (#6321's test review).
        repo = Repo(self)
        repo.write({"src/mod/a.zig": 'const std = @import("std");\n'})
        (repo.path / "src/loop").mkdir()
        os.symlink("a.zig", repo.path / "src/loop/a.zig")
        rule = check_boundaries.OwnImports(("src/mod/a.zig",), "only its own files")
        self.assertEqual([], check_boundaries.own_imports(check_boundaries.Tree(repo.path), rule))


class CleanGitTests(unittest.TestCase):
    """The check's git lists this tree alone, whatever the shell set
    (#6286's review): GIT_LITERAL_PATHSPECS made git read `:(literal)` as
    part of a name and list nothing, so a rule passed on no files, and
    GIT_DIR or a personal ignore file would list other files than the
    tree's."""

    def test_git_literal_pathspecs_lists_a_folder_s_files(self) -> None:
        repo = Repo(self)
        repo.write({"src/a*/inner.zig": "", "src/ab/other.zig": ""})
        with mock.patch.dict(os.environ, {"GIT_LITERAL_PATHSPECS": "1"}):
            self.assertEqual(["src/a*/inner.zig"], check_boundaries.Tree(repo.path).sources("src/a*"))

    def test_git_dir_at_another_repository_lists_this_tree(self) -> None:
        repo = Repo(self)
        repo.write({"src/probe/mine.zig": ""})
        other = repo.path.parent / "other"
        other.mkdir()
        git(other, "init", "-q")
        (other / "src" / "probe").mkdir(parents=True)
        (other / "src" / "probe" / "theirs.zig").write_text("")
        git(other, "add", "-A")
        with mock.patch.dict(os.environ, {"GIT_DIR": str(other / ".git")}):
            self.assertEqual(["src/probe/mine.zig"], check_boundaries.Tree(repo.path).listing(check_boundaries.pathspec("src/probe")))

    def test_a_personal_ignore_file_hides_no_file(self) -> None:
        repo = Repo(self)
        repo.write({"src/probe/mine.zig": ""})
        config = repo.path.parent / "config"
        (config / "git").mkdir(parents=True)
        (config / "git" / "ignore").write_text("mine.zig\n")
        with mock.patch.dict(os.environ, {"XDG_CONFIG_HOME": str(config)}):
            self.assertEqual(["src/probe/mine.zig"], check_boundaries.Tree(repo.path).files(check_boundaries.pathspec("src/probe")))


class RepositoryExcludeTests(unittest.TestCase):
    """The check reads a file that only the clone's own .git/info/exclude
    hides: that file is personal to one clone, so a rule would pass there on
    a file it never read (#6308's review). A committed .gitignore still
    applies."""

    def test_a_file_only_the_clone_s_own_exclude_hides_is_read(self) -> None:
        repo = Repo(self)
        repo.write({"src/probe/hidden.zig": "", "src/probe/ignored.zig": "", "src/probe/.gitignore": "ignored.zig\n"})
        (repo.path / ".git" / "info").mkdir(parents=True, exist_ok=True)
        (repo.path / ".git" / "info" / "exclude").write_text("hidden.zig\n")
        self.assertEqual(["src/probe/hidden.zig"], check_boundaries.Tree(repo.path).files(check_boundaries.pathspec("src/probe")))


class TestGitHelperTests(unittest.TestCase):
    """The tests' own git stages every file a case writes, whatever the
    developer's config holds (#6334's review: a personal ignore file kept a
    fixture out of `git add`)."""

    def test_a_file_a_personal_ignore_names_is_staged(self) -> None:
        repo = Repo(self)
        repo.write({"src/probe/x.zig": ""})
        config = repo.path.parent / "config"
        (config / "git").mkdir(parents=True)
        (config / "git" / "ignore").write_text("x.zig\n")
        with mock.patch.dict(os.environ, {"XDG_CONFIG_HOME": str(config)}):
            git(repo.path, "add", "-A")
        self.assertEqual("src/probe/x.zig", run_git(repo.path, "ls-files", "--cached", "--", "src/probe").strip())


if __name__ == "__main__":
    unittest.main()
