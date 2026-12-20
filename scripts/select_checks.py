"""Choose the checks a pull request needs from the files it changes.

A check runs the release fx and observes what it does, so what it covers is
measured, not written down: every night CI runs each check once on a coverage
build (`zig build -Dcoverage=<folder>`, see scripts/coverage_map.py) and saves
the coverage map, the source files each check ran. A pull request then runs:

1. every check, when it changes a file that changes how everything is built
   or run (EVERYTHING: build.zig, the workflow files, the CI scripts);
2. a check whose own files it changes: the check's file and every file that
   file imports, followed through the imports;
3. for a changed Zig file under src/, every check whose map entry holds it; a
   file the map does not hold yet, such as a new one, runs every check whose
   map holds a file that imports it, followed back through the imports, and
   every check when none does; a check the map does not hold yet runs for
   every changed Zig file under src/;
4. every check, for any other changed file under src/ or tests/ that no check
   owns, such as a fixture a test opens by its path;
5. nothing more, for a file that no check reads (NOTHING: docs; and every
   AGENTS.md, LAWS.md, and README.md).

Files outside these, such as sdk/ or benchmarks/, have checks of their own
that every pull request runs. Without a coverage map every check runs.

The checks are the end-to-end files, `e2e:<file>` for each
tests/e2e/*.test.ts.

Usage:
  python3 -m scripts.select_checks <base> <head> [--map MAP] [--shard-seconds N]

It prints one JSON object: `all` (whether every check runs), `checks` (each
check that runs), `reasons` (why each one runs), and `shards`: the chosen
end-to-end files packed into parallel jobs of about N seconds each (300 by
default), by their run times in tests/e2e/ci-shard-weights.json. A file split
into parts there runs as `<file>#<part>/<parts>`, as tests/e2e/ci-run-files.sh
takes it.
"""

from __future__ import annotations

import argparse
import json
import pathlib
import posixpath
import re
import sys
from collections.abc import Callable, Iterable
from dataclasses import dataclass, field

from scripts import child_process, zig_facts
from scripts.clean_git import clean_git_environment, command_name, git_command
from scripts.zig_imports import display, import_path

REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]
E2E = "tests/e2e"
CHECK_SUFFIX = ".test.ts"
GIT_SECONDS = 60
WEIGHTS = "tests/e2e/ci-shard-weights.json"
SHARD_SECONDS = 300
MAX_SHARDS = 64

# A change to one of these can change any check's result.
EVERYTHING = (
    "build.zig",
    "build.zig.zon",
    "build_cold_blobs.zig",
    "build_test_env.zig",
    ".github/workflows/",
    ".github/actions/",
    "scripts/select_checks.py",
    "scripts/coverage_map.py",
    "scripts/zig_facts.py",
    "scripts/zig_imports.py",
    "scripts/child_process.py",
    "tests/e2e/package.json",
    "tests/e2e/bun.lock",
    "tests/e2e/bunfig.toml",
    "tests/e2e/ci-run-files.sh",
)
# No check reads these.
NOTHING = ("docs/", ".fx/skills/", "LICENSE", "THIRD_PARTY_NOTICES.md", "CHANGELOG.md", "README.md", "CONTRIBUTING.md", "RULES.md")
# Guides no check reads, wherever they are.
GUIDE_NAMES = ("AGENTS.md", "LAWS.md", "README.md")
# Under these, a changed file no check owns could still change a check.
GUARDED = ("src/", "tests/")

TS_IMPORT = re.compile(r"""(?:^|[\s;])(?:import|export)\b[^'"]*?\bfrom\s*['"](\.{1,2}/[^'"]+)['"]|\bimport\s*\(\s*['"](\.{1,2}/[^'"]+)['"]\s*\)|^\s*import\s+['"](\.{1,2}/[^'"]+)['"]""", re.M)
TS_EXTENSIONS = ("", ".ts", ".mts", ".js", ".mjs", "/index.ts")


class SelectError(Exception):
    pass


@dataclass
class Selection:
    all: bool = False
    reasons: dict[str, list[str]] = field(default_factory=dict)

    def add(self, check: str, reason: str) -> None:
        self.reasons.setdefault(check, [])
        if reason not in self.reasons[check]:
            self.reasons[check].append(reason)

    def as_json(self, checks: Iterable[str]) -> dict[str, object]:
        chosen = sorted(checks) if self.all else sorted(self.reasons)
        return {"all": self.all, "checks": chosen, "reasons": {name: self.reasons.get(name, ["every check runs"]) for name in chosen}}


def starts_with(path: str, prefixes: Iterable[str]) -> bool:
    return any(path == prefix or (prefix.endswith("/") and path.startswith(prefix)) for prefix in prefixes)


def select(
    changed: Iterable[str],
    own_files: dict[str, set[str]],
    coverage: dict[str, set[str]] | None,
    importers_of: Callable[[str], set[str]],
) -> Selection:
    """The checks that the changed files need. `own_files` gives each check's
    own files, `coverage` each check's source files from the coverage map (None
    without a map), and `importers_of` the Zig files that import a file,
    directly or through others. This function reads nothing itself."""
    selection = Selection()
    owners: dict[str, set[str]] = {}
    for check, files in own_files.items():
        for path in files:
            owners.setdefault(path, set()).add(check)
    ran_by: dict[str, set[str]] = {}
    for check, files in (coverage or {}).items():
        for path in files:
            ran_by.setdefault(path, set()).add(check)
    for path in sorted(set(changed)):
        if starts_with(path, EVERYTHING):
            selection.all = True
            continue
        if path in owners:
            for check in owners[path]:
                selection.add(check, f"its own file {path} changed")
            continue
        if path.startswith("src/") and path.endswith(".zig"):
            if coverage is None:
                selection.all = True
                continue
            for check in own_files:
                if check not in coverage:
                    selection.add(check, f"the coverage map does not know it yet, and {path} changed")
            if path in ran_by:
                for check in ran_by[path]:
                    selection.add(check, f"it ran {path}")
                continue
            reached = {check for importer in importers_of(path) for check in ran_by.get(importer, ())}
            if not reached:
                selection.all = True
            for check in reached:
                selection.add(check, f"it ran a file that imports {path}")
            continue
        if starts_with(path, NOTHING) or posixpath.basename(path) in GUIDE_NAMES or (path.endswith(".md") and not starts_with(path, GUARDED)):
            continue
        if starts_with(path, GUARDED):
            selection.all = True
    return selection


def git(*args: str) -> str:
    argv = git_command(REPO_ROOT, *args)
    result = child_process.run(argv, timeout_s=GIT_SECONDS, env=clean_git_environment())
    if result.returncode != 0:
        raise SelectError(f"{command_name(argv)}: {result.stderr.decode('utf-8', 'replace').strip()}")
    return result.stdout.decode("utf-8", "surrogateescape")


def changed_files(base: str, head: str) -> list[str]:
    """Every path the diff from `base` to `head` touches, both sides of a rename."""
    listing = git("diff", "--name-status", "-z", "--no-renames", f"{base}...{head}")
    parts = [part for part in listing.split("\0") if part]
    return sorted(set(parts[1::2]))


def checks_in(root: pathlib.Path) -> dict[str, str]:
    """Each check's name, with its file."""
    return {f"e2e:{path.name}": path.relative_to(root).as_posix() for path in sorted((root / E2E).glob(f"*{CHECK_SUFFIX}"))}


def ts_imports(root: pathlib.Path, path: str) -> list[str]:
    """The repository files that the TypeScript or JavaScript file `path` imports by a relative path."""
    try:
        text = (root / path).read_text(encoding="utf-8", errors="replace")
    except OSError:
        return []
    found = []
    for match in TS_IMPORT.finditer(text):
        target = next(group for group in match.groups() if group)
        base = posixpath.normpath(posixpath.join(posixpath.dirname(path), target))
        for extension in TS_EXTENSIONS:
            candidate = base + extension
            if (root / candidate).is_file():
                found.append(candidate)
                break
    return found


def own_files_of(root: pathlib.Path, checks: dict[str, str]) -> dict[str, set[str]]:
    """Each check's file and every file it imports, followed through the imports."""
    imports: dict[str, list[str]] = {}
    result = {}
    for check, start in checks.items():
        seen = {start}
        todo = [start]
        while todo:
            path = todo.pop()
            if path not in imports:
                imports[path] = ts_imports(root, path)
            for target in imports[path]:
                if target not in seen:
                    seen.add(target)
                    todo.append(target)
        result[check] = seen
    return result


def zig_importers(root: pathlib.Path) -> Callable[[str], set[str]]:
    """A function that gives the Zig files under src/ that import a file,
    directly or through others, read with Zig's own parser when first asked."""
    reverse: dict[str, set[str]] | None = None

    def load() -> dict[str, set[str]]:
        sources = [line for line in git("ls-files", "-z", "--", "src/*.zig").split("\0") if line]
        found: dict[str, set[str]] = {}
        for path, facts in zig_facts.read(root, sources).items():
            if facts.error is not None:
                continue
            for _, target in facts.imports:
                named = import_path(path, target)
                if named is not None:
                    found.setdefault(named, set()).add(path)
        return found

    def importers_of(path: str) -> set[str]:
        nonlocal reverse
        if reverse is None:
            reverse = load()
        seen: set[str] = set()
        todo = [path]
        while todo:
            for importer in reverse.get(todo.pop(), ()):
                if importer not in seen:
                    seen.add(importer)
                    todo.append(importer)
        return seen

    return importers_of


def read_map(path: pathlib.Path | None, checks: Iterable[str]) -> dict[str, set[str]] | None:
    """The coverage map's source files for each check it names, or None
    without a map. A check the map does not name, such as a new one, runs for
    every changed Zig file under src/ until the next map holds it."""
    if path is None or not path.is_file():
        return None
    data = json.loads(path.read_text(encoding="utf-8"))
    if data.get("version") != 1 or not isinstance(data.get("checks"), dict):
        raise SelectError(f"{path}: not a version 1 coverage map")
    wanted = set(checks)
    return {name: set(files) for name, files in data["checks"].items() if name in wanted}


def units_of(manifest: list[dict[str, object]], files: Iterable[str]) -> list[tuple[str, int]]:
    """Each run unit of the chosen files, with its seconds: a file, or each
    part of a file the manifest splits."""
    wanted = set(files)
    units = []
    for entry in manifest:
        name, weight, parts = entry["file"], int(entry["weight"]), int(entry.get("parts", 1))
        if name not in wanted:
            continue
        wanted.discard(name)
        if parts == 1:
            units.append((name, weight))
        else:
            units += [(f"{name}#{part}/{parts}", -(-weight // parts)) for part in range(1, parts + 1)]
    if wanted:
        raise SelectError(f"no run time in {WEIGHTS} for {', '.join(sorted(wanted))}")
    return units


def pack(units: list[tuple[str, int]], seconds: int, most: int = MAX_SHARDS) -> list[list[str]]:
    """The units in as many jobs as it takes for each to need about `seconds`,
    at most `most` jobs: the longest unit first, each into the job with the
    least work so far. A unit longer than `seconds` gets a job of its own."""
    if not units:
        return []
    total = sum(weight for _, weight in units)
    count = min(most, len(units), max(1, -(-total // seconds)))
    jobs: list[list[str]] = [[] for _ in range(count)]
    load = [0] * count
    for name, weight in sorted(units, key=lambda unit: (-unit[1], unit[0])):
        target = min(range(count), key=lambda index: (load[index], index))
        jobs[target].append(name)
        load[target] += weight
    return [sorted(job) for job in jobs]


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="select_checks", description="Choose a pull request's checks.")
    parser.add_argument("base")
    parser.add_argument("head")
    parser.add_argument("--map", type=pathlib.Path)
    parser.add_argument("--shard-seconds", type=int, default=SHARD_SECONDS)
    options = parser.parse_args(argv[1:])
    try:
        checks = checks_in(REPO_ROOT)
        selection = select(
            changed_files(options.base, options.head),
            own_files_of(REPO_ROOT, checks),
            read_map(options.map, checks),
            zig_importers(REPO_ROOT),
        )
        output = selection.as_json(checks)
        manifest = json.loads((REPO_ROOT / WEIGHTS).read_text(encoding="utf-8"))
        files = [checks[name].rsplit("/", 1)[1] for name in output["checks"]]
        output["shards"] = pack(units_of(manifest, files), options.shard_seconds)
    except (SelectError, zig_facts.FactsError, OSError, ValueError, KeyError) as error:
        print(display(f"select_checks: {error}"), file=sys.stderr)
        return 1
    print(json.dumps(output, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
