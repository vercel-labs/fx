"""Reads, compares, and runs the arch-v2 check files, ci/arch-v2/FXC-<n>.json.

A check file holds one ticket's "done" checks:

    {
      "ticket": "FXC-<n>",
      "state": "pending" or "enforced",
      "checks": [{"name": "...", "argv": ["cmd", "arg"], "passes": true}]
    }

A check passes when its command exits 0. In an `enforced` file every check
must pass. In a `pending` file only the checks marked `"passes": true` must
pass; the others run and show progress. So progress cannot go back.

A file can only become stricter than its copy on the base commit: it cannot be
deleted, go from `enforced` to `pending`, lose a check, change a check's
command, or turn a check's `passes` from true to false.

A check file in the tree must be a regular file, not a symlink, of at most
CHECK_FILE_MAX_BYTES.
"""

from __future__ import annotations

import dataclasses
import json
import os
import pathlib
import re
import stat
import subprocess

CHECK_DIR = "ci/arch-v2"
FILE_NAME = re.compile(r"FXC-[0-9]+\.json")
STATES = ("pending", "enforced")
FILE_KEYS = {"ticket", "state", "checks"}
CHECK_KEYS = {"name", "argv", "passes"}
CHECK_TIMEOUT_SECONDS = 30 * 60
# The largest check file holds under 1 KB.
CHECK_FILE_MAX_BYTES = 64 * 1024


class CheckFileError(Exception):
    pass


@dataclasses.dataclass(frozen=True)
class Check:
    name: str
    argv: tuple[str, ...]
    passes: bool


@dataclasses.dataclass(frozen=True)
class CheckFile:
    path: str
    ticket: str
    state: str
    checks: tuple[Check, ...]

    def must_pass(self, check: Check) -> bool:
        return self.state == "enforced" or check.passes


@dataclasses.dataclass(frozen=True)
class CheckResult:
    file: str
    name: str
    required: bool
    passed: bool
    output: str


def parse(path: str, text: str) -> CheckFile:
    """Parses one check file. Raises CheckFileError on any shape it does not
    know, so a typo cannot turn a check off."""
    try:
        data = json.loads(text)
    except json.JSONDecodeError as error:
        raise CheckFileError(f"{path}: not JSON: {error}") from None
    if not isinstance(data, dict) or set(data) != FILE_KEYS:
        raise CheckFileError(f"{path}: needs exactly the keys {sorted(FILE_KEYS)}")
    expected_ticket = pathlib.PurePosixPath(path).stem
    if data["ticket"] != expected_ticket:
        raise CheckFileError(f"{path}: ticket must be {expected_ticket!r}, the file name")
    if data["state"] not in STATES:
        raise CheckFileError(f"{path}: state must be one of {list(STATES)}")
    raw_checks = data["checks"]
    if not isinstance(raw_checks, list) or not raw_checks:
        raise CheckFileError(f"{path}: checks must be a list with at least one check")
    checks = tuple(parse_check(path, raw) for raw in raw_checks)
    names = [check.name for check in checks]
    if len(set(names)) != len(names):
        raise CheckFileError(f"{path}: two checks have the same name")
    return CheckFile(path=path, ticket=data["ticket"], state=data["state"], checks=checks)


def parse_check(path: str, raw: object) -> Check:
    if not isinstance(raw, dict) or not {"name", "argv"} <= set(raw) <= CHECK_KEYS:
        raise CheckFileError(f"{path}: each check needs name and argv, and may have passes")
    name, argv, passes = raw["name"], raw["argv"], raw.get("passes", False)
    if not isinstance(name, str) or not name.strip():
        raise CheckFileError(f"{path}: a check name must be a non-empty string")
    if not isinstance(argv, list) or not argv or not all(isinstance(arg, str) and arg for arg in argv):
        raise CheckFileError(f"{path}: {name}: argv must be a non-empty list of non-empty strings")
    if not isinstance(passes, bool):
        raise CheckFileError(f"{path}: {name}: passes must be true or false")
    return Check(name=name, argv=tuple(argv), passes=passes)


def weaker_than_base(base: CheckFile, head: CheckFile | None) -> list[str]:
    """Every way `head` is weaker than `base`. None means the file is gone."""
    if head is None:
        return [f"{base.path}: deleted; a check file can only become stricter"]
    problems = []
    if base.state == "enforced" and head.state == "pending":
        problems.append(f"{base.path}: went from enforced to pending")
    head_checks = {check.name: check for check in head.checks}
    for old in base.checks:
        new = head_checks.get(old.name)
        if new is None:
            problems.append(f"{base.path}: check {old.name!r} was removed")
            continue
        if new.argv != old.argv:
            problems.append(f"{base.path}: check {old.name!r} changed its command")
        if old.passes and not new.passes:
            problems.append(f"{base.path}: check {old.name!r} went from passes true to false")
    return problems


def is_check_file(path: str) -> bool:
    folder, _, name = path.rpartition("/")
    return folder == CHECK_DIR and FILE_NAME.fullmatch(name) is not None


def git_bytes(repo: pathlib.Path, *args: str) -> bytes:
    return subprocess.run(
        ["git", "-c", "core.quotePath=false", *args],
        cwd=repo,
        check=True,
        capture_output=True,
    ).stdout


def decode(path: str, data: bytes) -> str:
    try:
        return data.decode("utf-8")
    except UnicodeDecodeError:
        raise CheckFileError(f"{path}: not UTF-8 text") from None


def base_files(repo: pathlib.Path, base: str) -> dict[str, CheckFile]:
    """The check files at the base commit, keyed by path."""
    found = {}
    listed = git_bytes(repo, "ls-tree", "--name-only", "--end-of-options", base, f"{CHECK_DIR}/")
    for path in listed.decode("utf-8", "surrogateescape").splitlines():
        if is_check_file(path):
            found[path] = parse(path, decode(path, git_bytes(repo, "show", "--end-of-options", f"{base}:{path}")))
    return found


def tree_files(repo: pathlib.Path) -> dict[str, CheckFile]:
    """The check files in the working tree, keyed by path."""
    folder = repo / CHECK_DIR
    if not folder.is_dir():
        return {}
    found = {}
    for file in sorted(folder.iterdir()):
        path = f"{CHECK_DIR}/{file.name}"
        if is_check_file(path):
            found[path] = parse(path, decode(path, read_tree_file(path, file)))
    return found


def read_tree_file(path: str, file: pathlib.Path) -> bytes:
    """The bytes of one check file in the tree. Refuses a symlink, anything
    else that is not a regular file, such as a FIFO, a device or a folder, and
    a file larger than CHECK_FILE_MAX_BYTES, so a planted file cannot make the
    runner block or read without a limit."""
    try:
        if file.is_symlink():
            raise CheckFileError(f"{path}: is a symlink; a check file must be a regular file")
        # O_NOFOLLOW and O_NONBLOCK keep a file swapped in after the check
        # above from being followed or blocking the open; fstat names what
        # was opened.
        fd = os.open(file, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                raise CheckFileError(f"{path}: is not a regular file")
            with open(fd, "rb", closefd=False) as handle:
                data = handle.read(CHECK_FILE_MAX_BYTES + 1)
        finally:
            os.close(fd)
    except OSError as error:
        raise CheckFileError(f"{path}: cannot be read: {error}") from None
    if len(data) > CHECK_FILE_MAX_BYTES:
        raise CheckFileError(f"{path}: is larger than {CHECK_FILE_MAX_BYTES:,} bytes, the most a check file may hold")
    return data


def run_check(repo: pathlib.Path, file: CheckFile, check: Check) -> CheckResult:
    try:
        done = subprocess.run(
            list(check.argv),
            cwd=repo,
            capture_output=True,
            text=True,
            errors="replace",
            timeout=CHECK_TIMEOUT_SECONDS,
        )
        passed, output = done.returncode == 0, done.stdout + done.stderr
    except OSError as error:
        passed, output = False, f"cannot start: {error}"
    except subprocess.TimeoutExpired:
        passed, output = False, f"did not finish in {CHECK_TIMEOUT_SECONDS} seconds"
    return CheckResult(file.path, check.name, file.must_pass(check), passed, output)


def run_all(repo: pathlib.Path, files: dict[str, CheckFile]) -> list[CheckResult]:
    return [run_check(repo, file, check) for file in files.values() for check in file.checks]
