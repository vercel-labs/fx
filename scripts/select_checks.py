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

Check groups, such as a TLA+ model and its drivers or the SDK jobs, are
declared in JSON files under scripts/ci_checks/, each with the code it covers,
its own files, labels, pr.yml job ids, and optionally how the nightly run
measures it (`measure`, plus `seconds` for packing). Groups never follow Zig
imports: fx's import graph has one large cycle, so import following would fire
most groups on every change. Instead, a pull request runs a group when it
changes:

- a file that changes how everything is built or run (EVERYTHING);
- one of the group's own files, or a TS/JS file one of them imports;
- a file under a folder it `covers`;
- a file in its measured `group:<name>` coverage map entry;
- any file under src/, when the group declares `measure` and has no map entry
  yet (reason "not measured yet");

or when it has one of the group's labels. A group without `measure` (such as a
pure TLA+ model) uses its own files, `covers`, and labels only. The special
group `e2e` runs when the plan chooses at least one end-to-end unit.

Usage:
  python3 -m scripts.select_checks <base> <head> [--map MAP] [--shard-seconds N] [--labels L1,L2]
  python3 -m scripts.select_checks --all [--shard-seconds N]

It prints one JSON object: `all` (whether every check runs), `checks` (each
check that runs), `reasons` (why each one runs), `groups` (each group that
runs, with its reasons), and `shards`: the chosen end-to-end files packed into
parallel jobs of about N seconds each (300 by default), by their run times in
tests/e2e/ci-shard-weights.json. A file split into parts there runs as
`<file>#<part>/<parts>`, as tests/e2e/ci-run-files.sh takes it.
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
E2E_GROUP = "e2e"
CHECK_SUFFIX = ".test.ts"
GIT_SECONDS = 60
WEIGHTS = "tests/e2e/ci-shard-weights.json"
GROUPS = "scripts/ci_checks"
SHARD_SECONDS = 300
DEFAULT_GROUP_SECONDS = 300
MAX_SHARDS = 64

# Supported kinds for a group's `measure` field.
# - "e2e": union of the named E2E files' map entries (list or JSON file path).
# - "commands": shell commands run from repo root against coverage zig-out/bin/fx.
# - "libfx": shell commands run from repo root against coverage zig-out/lib/libfx.node.
# - "zig-test": reserved for Zig test / fuzz target coverage measurement (not yet measured).
MEASURE_KINDS = ("e2e", "commands", "libfx", "zig-test")

# A change to one of these can change any check's result.
EVERYTHING = (
    "build.zig",
    "build.zig.zon",
    "build_cold_blobs.zig",
    "build_test_env.zig",
    ".github/workflows/",
    ".github/actions/",
    "scripts/select_checks.py",
    "scripts/ci_gate.py",
    "scripts/ci_checks/",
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
# Guides never read even inside a group's own folder (sdk tests read sdk/README.md).
ALWAYS_GUIDE_NAMES = ("AGENTS.md", "LAWS.md")
# Under these, a changed file no check owns could still change a check.
GUARDED = ("src/", "tests/")

# Groups whose jobs run on macos-15 runners.
MACOS_GROUPS = ("macos", "macos-sdk-native")

# Explicit allow list of paths that no macOS job in .github/workflows/pr.yml
# reads (macos-unit, macos-build, macos-e2e, macos-store-lock,
# macos-sdk-native) and that cannot change the macOS binary, native SDK addon,
# or macOS tests. Folder entries end with "/". Any changed file not on this
# list leaves macOS selection unchanged.
MACOS_SKIP_ALLOWLIST = (
    # Documentation, skills, and root prose/legal files.
    "docs/",
    ".fx/skills/",
    "AGENTS.md",
    "CHANGELOG.md",
    "CONTRIBUTING.md",
    "LICENSE",
    "README.md",
    "RULES.md",
    "THIRD_PARTY_NOTICES.md",
    # GitHub metadata and non-pr.yml workflows/actions that no pr.yml macOS job
    # reads (omits pr.yml, setup-zig, save-zig-cache, binary-size-report,
    # release-draft/, and every workflow/action read by test_macos_signing.py).
    ".github/CODEOWNERS",
    ".github/ISSUE_TEMPLATE/",
    ".github/pull_request_template.md",
    ".github/actions/pgso-bisect-plan/",
    ".github/actions/pgso-bisect-probe/",
    ".github/workflows/cdn-backfill.yml",
    ".github/workflows/maintenance.yml",
    ".github/workflows/pgso-bisect.yml",
    ".github/workflows/pgso-bisect-round.yml",
    ".github/workflows/release-dry-run.yml",
    # PGSO scripts and tests not imported by test_signed_macos.py (which
    # macos-unit shard 0 runs). Omits scripts/pgso/{__init__,ir_cold_pre_minsize,
    # linux,macos,model,outliner_suffix,pipeline,platforms,profile_supplement,
    # qualify,runner,toolchain}.py and scripts/compare_signed_macos.py.
    "scripts/pgso/tests/",
    "scripts/pgso/workloads/",
    "scripts/pgso/README.md",
    "scripts/pgso/__main__.py",
    "scripts/pgso/addon.py",
    "scripts/pgso/behavior_parts.py",
    "scripts/pgso/collect-crash-reports.sh",
    "scripts/pgso/corpus.json",
    "scripts/pgso/corpus.py",
    "scripts/pgso/distributed.py",
    "scripts/pgso/ir_merge_similar.py",
    "scripts/pgso/ir_size.py",
    "scripts/pgso/nightly_bisect.py",
    "scripts/pgso/parallel.py",
    "scripts/pgso/parallel_measure.py",
    "scripts/pgso/parallel_native.py",
    "scripts/pgso/repository_copy.py",
    "scripts/pgso/shard-weights.json",
    "scripts/pgso/stale.py",
    "scripts/pgso/unit_tests.py",
    "scripts/pgso_size_estimate.py",
    # Release, cache, and maintenance scripts not read by any macOS job.
    "scripts/release_artifact.py",
    "scripts/release_dry_run.py",
    "scripts/release_guard.py",
    "scripts/release_handoff.py",
    "scripts/release_inbox.py",
    "scripts/dev-channel-forward.sh",
    "scripts/green_main.py",
    "scripts/macos_e2e.py",
    "scripts/delete-older-caches.sh",
    "scripts/delete_stale_caches.py",
    "scripts/e2e_shard_weights.py",
    "scripts/fuzz_nightly.py",
    "scripts/gen_acp_types.py",
    "scripts/sdk-model-check.sh",
    "scripts/sdk-package-size-base.sh",
    # Linux-only static check scripts, baselines, and arch-v2 specs.
    "ci/arch-v2/",
    "scripts/alloc_literal_baseline.json",
    "scripts/arch-move.py",
    "scripts/arch_move_ci.py",
    "scripts/architecture_move_map.txt",
    "scripts/architecture_ratchet_baseline.json",
    "scripts/binary-size-ceilings.json",
    "scripts/check_alloc_literals.py",
    "scripts/check_architecture_lane.py",
    "scripts/check_architecture_ratchet.py",
    "scripts/check_boundaries.py",
    "scripts/check_cli_shape.py",
    "scripts/check_declaration_use.py",
    "scripts/check_libfx_boundary.py",
    "scripts/check_stable.py",
    "scripts/check_static_tls.py",
    "scripts/check_test_sleeps.py",
    "scripts/check_unused_imports.py",
    "scripts/ci_check_inventory.json",
    "scripts/ci_check_inventory.py",
    "scripts/cli_shape_registry.json",
    "scripts/count_baseline.py",
    "scripts/test_sleep_baseline.json",
    # Script tests run only on Linux (omits __init__.py, workflow_text.py,
    # test_macos_signing.py, test_signed_macos.py, test_binary_size.py, and
    # selector/gate tests).
    "scripts/tests/ci_modules.txt",
    "scripts/tests/test_arch_move.py",
    "scripts/tests/test_build_fuzz_extra_input.py",
    "scripts/tests/test_cdn_backfill.py",
    "scripts/tests/test_check_alloc_literals.py",
    "scripts/tests/test_check_architecture_lane.py",
    "scripts/tests/test_check_architecture_ratchet.py",
    "scripts/tests/test_check_boundaries.py",
    "scripts/tests/test_check_cli_shape.py",
    "scripts/tests/test_check_declaration_use.py",
    "scripts/tests/test_check_libfx_boundary.py",
    "scripts/tests/test_check_provider_versions.py",
    "scripts/tests/test_check_public_surface.py",
    "scripts/tests/test_check_static_tls.py",
    "scripts/tests/test_check_test_sleeps.py",
    "scripts/tests/test_check_unused_imports.py",
    "scripts/tests/test_child_process.py",
    "scripts/tests/test_ci_job_limits.py",
    "scripts/tests/test_ci_modules.py",
    "scripts/tests/test_clean_git.py",
    "scripts/tests/test_coverage_map.py",
    "scripts/tests/test_delete_older_caches.py",
    "scripts/tests/test_delete_stale_caches.py",
    "scripts/tests/test_detect_ci_need.py",
    "scripts/tests/test_detect_macos_need.py",
    "scripts/tests/test_detect_session_compat_need.py",
    "scripts/tests/test_dev_channel_forward.py",
    "scripts/tests/test_dev_release.py",
    "scripts/tests/test_download_verified.py",
    "scripts/tests/test_e2e_apt_install.py",
    "scripts/tests/test_e2e_shard_weights.py",
    "scripts/tests/test_fuzz_nightly.py",
    "scripts/tests/test_green_main.py",
    "scripts/tests/test_job_files.py",
    "scripts/tests/test_macos_e2e.py",
    "scripts/tests/test_pgso_concurrency.py",
    "scripts/tests/test_pgso_size_estimate.py",
    "scripts/tests/test_process_state.py",
    "scripts/tests/test_publish_libfx.py",
    "scripts/tests/test_release_dry_run.py",
    "scripts/tests/test_release_guard.py",
    "scripts/tests/test_release_handoff.py",
    "scripts/tests/test_release_inbox.py",
    "scripts/tests/test_release_production_inbox.py",
    "scripts/tests/test_sdk_model_check.py",
    "scripts/tests/test_sdk_package_sizes.py",
    "scripts/tests/test_shell_paths.py",
    "scripts/tests/test_shellcheck_list.py",
    "scripts/tests/test_themes.py",
    "scripts/tests/test_tla_auth_check.py",
    "scripts/tests/test_tla_verdict_tables.py",
    "scripts/tests/test_unit_test_shards.py",
    "scripts/tests/test_version_file.py",
    "scripts/tests/test_workflow_temp_paths.py",
    "scripts/tests/test_workflow_text.py",
    "scripts/tests/test_zig_cache.py",
    "scripts/tests/test_zig_cache_prune.py",
    "scripts/tests/test_zig_imports.py",
    "scripts/tests/test_zig_verbose.py",
    # Benchmark Python and Markdown files read by no macOS job (listed by name;
    # omits benchmarks/session_list_fixture.py executed by tests/e2e/cli.test.ts,
    # benchmarks/*.zig compiled by build.zig, and .ts/.js/.sh scanned by
    # tests/e2e/tmux-helpers.test.ts).
    "benchmarks/agent-capacity.md",
    "benchmarks/agent_capacity.py",
    "benchmarks/agent_capacity_test.py",
    "benchmarks/check_budgets.py",
    "benchmarks/check_budgets_test.py",
    "benchmarks/first_frame.py",
    "benchmarks/first_frame_test.py",
    "benchmarks/long-turn-memory.md",
    "benchmarks/long_turn_memory.py",
    "benchmarks/long_turn_memory_test.py",
    "benchmarks/mcp_tools_ready.py",
    "benchmarks/mcp_tools_ready_test.py",
    "benchmarks/process_state.py",
    "benchmarks/ps_deadline_test.py",
    "benchmarks/resume_first_page.py",
    "benchmarks/resume_first_page_stress.py",
    "benchmarks/session_list_pages.py",
    "benchmarks/session_list_pages_test.py",
    "benchmarks/shell_command_overhead.py",
    "benchmarks/shell_command_overhead_test.py",
    "benchmarks/startup_saved_sessions.py",
    "benchmarks/startup_saved_sessions_test.py",
    "benchmarks/summarize.py",
    # Non-code TLA+ index (omits mcp_host/, drivers/, and .sh/.ts files scanned
    # by tests/e2e/tmux-helpers.test.ts).
    "tests/tla/README.md",
)

# Events that may skip macOS via MACOS_SKIP_ALLOWLIST. push, merge_group,
# schedule, workflow_dispatch, and any other event always run macOS.
MACOS_SKIP_EVENTS = ("pull_request",)

TS_SOURCE_SUFFIXES = (".ts", ".mts", ".tsx", ".js", ".mjs", ".cjs", ".jsx")
TS_IMPORT = re.compile(r"""(?:^|[\s;])(?:import|export)\b[^'"]*?\bfrom\s*['"](\.{1,2}/[^'"]+)['"]|\bimport\s*\(\s*['"](\.{1,2}/[^'"]+)['"]\s*\)|^\s*import\s+['"](\.{1,2}/[^'"]+)['"]""", re.M)
TS_EXTENSIONS = ("", ".ts", ".mts", ".js", ".mjs", ".cjs", "/index.ts", "/index.js", "/index.mjs")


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


def is_macos_skip_allowed(path: str) -> bool:
    """Whether `path` is on the explicit macOS skip allow list. Pure allow list:
    any path not matched here leaves macOS selection unchanged."""
    if not path:
        return False
    if starts_with(path, MACOS_SKIP_ALLOWLIST):
        return True
    if posixpath.basename(path) in ALWAYS_GUIDE_NAMES:
        return True
    # Boundary and static check shell scripts run only in Linux static/shellcheck.
    if path.startswith("scripts/check-") and "/" not in path[len("scripts/") :] and path.endswith(".sh"):
        return True
    return False


def macos_skip_allowed(changed: Iterable[str]) -> bool:
    """Whether a pull request changing `changed` touches only paths on the
    explicit macOS skip allow list. An empty diff never qualifies."""
    paths = sorted(set(changed))
    return bool(paths) and all(is_macos_skip_allowed(path) for path in paths)


def event_allows_macos_skip(event: str) -> bool:
    """Only pull_request events may apply the macOS allow-list skip."""
    return event in MACOS_SKIP_EVENTS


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


@dataclass(frozen=True)
class Measure:
    """How the nightly run measures a group's source files under src/."""

    kind: str
    value: object


@dataclass(frozen=True)
class Group:
    """A group of checks that run together: the code they cover, their own
    files (folders end with a slash), labels that run them, the pr.yml job
    ids that belong to the group, and optionally how nightly measures it."""

    name: str
    covers: tuple[str, ...]
    own: tuple[str, ...]
    labels: tuple[str, ...] = ()
    jobs: tuple[str, ...] = ()
    measure: Measure | None = None
    seconds: int | None = None


def _string_list(entry: dict[str, object], key: str, source: str, name: str) -> tuple[str, ...]:
    value = entry.get(key, [])
    if not isinstance(value, list) or not all(isinstance(item, str) and item for item in value):
        raise SelectError(f"{source}: {name}.{key} must be a list of non-empty strings")
    return tuple(value)


def _valid_e2e_file(item: object) -> bool:
    return isinstance(item, str) and item.endswith(CHECK_SUFFIX) and "/" not in item


def _parse_measure(raw: object, source: str, name: str) -> Measure:
    if not isinstance(raw, dict) or len(raw) != 1:
        raise SelectError(f"{source}: {name}.measure must be an object with one kind key ({', '.join(MEASURE_KINDS)})")
    kind, value = next(iter(raw.items()))
    if kind not in MEASURE_KINDS:
        raise SelectError(f"{source}: {name}.measure has unknown kind {kind!r}")
    if kind == "e2e":
        if isinstance(value, str):
            if not value or value.startswith("/") or ".." in value.split("/") or not value.endswith(".json"):
                raise SelectError(f"{source}: {name}.measure.e2e file path must be a repo-relative .json path")
            return Measure(kind, value)
        if isinstance(value, list) and value and all(_valid_e2e_file(item) for item in value):
            return Measure(kind, tuple(value))
        raise SelectError(f"{source}: {name}.measure.e2e must be a non-empty list of *.test.ts names or a .json path")
    if kind in ("commands", "libfx"):
        if not isinstance(value, list) or not value or not all(isinstance(item, str) and item.strip() for item in value):
            raise SelectError(f"{source}: {name}.measure.{kind} must be a non-empty list of non-empty shell commands")
        return Measure(kind, tuple(value))
    if kind == "zig-test":
        if isinstance(value, str) and value.strip():
            return Measure(kind, value)
        raise SelectError(f"{source}: {name}.measure.zig-test must be a non-empty fuzz target name")
    raise SelectError(f"{source}: {name}.measure has unknown kind {kind!r}")


def resolve_e2e_measure(root: pathlib.Path, value: object, source: str = GROUPS) -> list[str]:
    """Resolve a `measure.e2e` value (list of filenames or repo-relative JSON
    list path) into validated tests/e2e/<file>.test.ts names at run time."""
    if isinstance(value, str):
        path = root / value
        try:
            loaded = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError) as error:
            raise SelectError(f"{source}: cannot read e2e list {value}: {error}") from error
        if not isinstance(loaded, list) or not loaded or not all(_valid_e2e_file(item) for item in loaded):
            raise SelectError(f"{source}: {value} must be a non-empty JSON list of *.test.ts names")
        return list(loaded)
    if isinstance(value, (list, tuple)) and value and all(_valid_e2e_file(item) for item in value):
        return list(value)
    raise SelectError(f"{source}: invalid e2e measure value {value!r}")


def read_groups(data: dict[str, object], source: str = GROUPS) -> list[Group]:
    if not isinstance(data, dict) or data.get("version") != 1 or not isinstance(data.get("groups"), dict):
        raise SelectError(f"{source}: not a version 1 group list")
    groups: list[Group] = []
    seen_jobs: dict[str, str] = {}
    for name, entry in data["groups"].items():
        if not isinstance(name, str) or not name or not isinstance(entry, dict):
            raise SelectError(f"{source}: invalid group entry {name!r}")
        unknown = set(entry) - {"covers", "own", "labels", "jobs", "measure", "seconds", "why"}
        if unknown:
            raise SelectError(f"{source}: {name} has unknown fields {sorted(unknown)}")
        if "why" in entry and not isinstance(entry["why"], str):
            raise SelectError(f"{source}: {name}.why must be a string")
        seconds: int | None = None
        if "seconds" in entry:
            raw_seconds = entry["seconds"]
            if isinstance(raw_seconds, bool) or not isinstance(raw_seconds, int) or raw_seconds < 1:
                raise SelectError(f"{source}: {name}.seconds must be a positive integer")
            seconds = raw_seconds
        measure = _parse_measure(entry["measure"], source, name) if "measure" in entry else None
        covers = _string_list(entry, "covers", source, name)
        own = _string_list(entry, "own", source, name)
        labels = _string_list(entry, "labels", source, name)
        jobs = _string_list(entry, "jobs", source, name)
        if name != E2E_GROUP and not covers and not own and not labels and measure is None:
            raise SelectError(f"{source}: {name} names nothing that runs it")
        for path in covers:
            if not path.startswith("src/"):
                raise SelectError(f"{source}: {name} covers {path}, which is not under src/")
        for job in jobs:
            if job in seen_jobs:
                other = seen_jobs[job]
                if other == name:
                    raise SelectError(f"{source}: {name} lists job {job} more than once")
                raise SelectError(f"{source}: job {job} is in both {other} and {name}")
            seen_jobs[job] = name
        groups.append(Group(name, covers, own, labels, jobs, measure, seconds))
    return groups


def read_groups_dir(folder: pathlib.Path) -> list[Group]:
    """Read every `*.json` group file in `folder`, sorted by name. Rejects
    duplicate group names across files and any job id listed in more than one
    group."""
    if not folder.is_dir():
        raise SelectError(f"{folder}: group folder not found")
    groups: list[Group] = []
    seen_groups: dict[str, str] = {}
    seen_jobs: dict[str, str] = {}
    for path in sorted(folder.glob("*.json")):
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError) as error:
            raise SelectError(f"{path.name}: {error}") from error
        for group in read_groups(data, source=path.name):
            if group.name in seen_groups:
                raise SelectError(f"{path.name}: duplicate group {group.name}, already in {seen_groups[group.name]}")
            seen_groups[group.name] = path.name
            for job in group.jobs:
                if job in seen_jobs:
                    raise SelectError(f"{path.name}: job {job} is in both {seen_jobs[job]} and {group.name}")
                seen_jobs[job] = group.name
            groups.append(group)
    return sorted(groups, key=lambda group: group.name)


def select_groups(
    changed: Iterable[str],
    groups: list[Group],
    own_files: dict[str, set[str]],
    coverage: dict[str, set[str]] | None = None,
    labels: Iterable[str] = (),
    *,
    event: str = "pull_request",
) -> dict[str, list[str]]:
    """The groups that the changed files and labels run, each with its
    reasons. `own_files` gives each group's own files with what they import;
    `coverage` maps `group:<name>` keys from the nightly coverage map to the
    src/ files they ran (or None without a map). Groups never follow Zig
    imports. This function reads nothing itself."""
    chosen: dict[str, list[str]] = {}
    label_chosen: set[str] = set()

    def add(name: str, reason: str) -> None:
        reasons = chosen.setdefault(name, [])
        if reason not in reasons:
            reasons.append(reason)

    label_set = set(labels)
    for group in groups:
        for label in group.labels:
            if label in label_set:
                add(group.name, f"the pull request has the label {label}")
                label_chosen.add(group.name)
    paths = sorted(set(changed))
    for path in paths:
        if starts_with(path, EVERYTHING):
            for group in groups:
                add(group.name, f"{path} changes how everything runs")
            continue
        base = posixpath.basename(path)
        if starts_with(path, NOTHING) or base in ALWAYS_GUIDE_NAMES:
            continue
        for group in groups:
            if path in own_files.get(group.name, ()) or starts_with(path, group.own):
                add(group.name, f"its own file {path} changed")
                continue
            if base in GUIDE_NAMES:
                continue
            if starts_with(path, group.covers):
                add(group.name, f"it covers {path}")
                continue
            if group.measure is not None and path.startswith("src/"):
                key = f"group:{group.name}"
                if coverage is None or key not in coverage:
                    add(group.name, "not measured yet")
                elif path in coverage[key]:
                    add(group.name, f"it ran {path}")

    # Selecting any `fuzz:<target>` group also runs the `fuzz` meta-group that
    # owns fuzz-plan and fuzz-search in pr.yml.
    group_names = {group.name for group in groups}
    if "fuzz" in group_names and any(name.startswith("fuzz:") for name in chosen):
        if "fuzz" not in chosen:
            add("fuzz", "a fuzz target group was chosen")

    # macOS allow-list skip: non-PR events and empty diffs always run macOS;
    # PR diffs touching only MACOS_SKIP_ALLOWLIST skip macOS unless requested
    # by a PR label.
    macos_groups_present = [name for name in MACOS_GROUPS if name in group_names]
    if not event_allows_macos_skip(event):
        for name in macos_groups_present:
            add(name, f"{event} always runs macOS")
    elif not paths:
        for name in macos_groups_present:
            add(name, "empty diff runs macOS")
    elif macos_skip_allowed(paths):
        for name in macos_groups_present:
            if name not in label_chosen:
                chosen.pop(name, None)

    return chosen


def group_own_files(root: pathlib.Path, groups: list[Group], tracked: list[str]) -> dict[str, set[str]]:
    """Each group's own files: the files it lists, the tracked files under
    the folders it lists, and every file those import, followed through the
    imports."""
    found = {}
    for group in groups:
        starts = {path for path in tracked if starts_with(path, group.own)}
        found[group.name] = set().union(*own_files_of(root, {path: path for path in starts}).values()) if starts else set()
    return found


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
    if not path.endswith(TS_SOURCE_SUFFIXES):
        return []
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

    cache: dict[str, set[str]] = {}

    def importers_of(path: str) -> set[str]:
        nonlocal reverse
        if path in cache:
            return cache[path]
        if reverse is None:
            reverse = load()
        seen: set[str] = set()
        todo = [path]
        while todo:
            for importer in reverse.get(todo.pop(), ()):
                if importer not in seen:
                    seen.add(importer)
                    todo.append(importer)
        cache[path] = seen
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
    parser.add_argument("base", nargs="?")
    parser.add_argument("head", nargs="?")
    parser.add_argument("--map", type=pathlib.Path)
    parser.add_argument("--shard-seconds", type=int, default=SHARD_SECONDS)
    parser.add_argument("--labels", default="")
    parser.add_argument("--event", default="pull_request")
    parser.add_argument("--all", action="store_true", help="Choose every check and every group.")
    parser.add_argument("--groups-dir", type=pathlib.Path, default=REPO_ROOT / GROUPS)
    options = parser.parse_args(argv[1:])
    if not options.all and (options.base is None or options.head is None):
        parser.error("base and head are required unless --all is given")
    try:
        checks = checks_in(REPO_ROOT)
        groups = read_groups_dir(options.groups_dir)
        macos_skip = False
        if options.all:
            selection = Selection(all=True)
            output = selection.as_json(checks)
            chosen_groups = {group.name: ["every group runs"] for group in groups}
        else:
            changed = changed_files(options.base, options.head)
            e2e_map = read_map(options.map, checks)
            group_map = read_map(options.map, [f"group:{group.name}" for group in groups])
            selection = select(changed, own_files_of(REPO_ROOT, checks), e2e_map, zig_importers(REPO_ROOT))
            output = selection.as_json(checks)
            tracked = [line for line in git("ls-files", "-z").split("\0") if line]
            chosen_groups = select_groups(
                changed,
                groups,
                group_own_files(REPO_ROOT, groups, tracked),
                group_map,
                [label for label in options.labels.split(",") if label],
                event=options.event,
            )
            macos_skip = (
                event_allows_macos_skip(options.event)
                and macos_skip_allowed(changed)
                and not any(name in chosen_groups for name in MACOS_GROUPS)
            )
        manifest = json.loads((REPO_ROOT / WEIGHTS).read_text(encoding="utf-8"))
        files = [checks[name].rsplit("/", 1)[1] for name in output["checks"]]
        output["shards"] = pack(units_of(manifest, files), options.shard_seconds)
        if output["shards"]:
            chosen_groups.setdefault(
                E2E_GROUP,
                ["every end-to-end file runs" if output["all"] else f"{len(output['checks'])} end-to-end files chosen"],
            )
        else:
            chosen_groups.pop(E2E_GROUP, None)
        output["groups"] = dict(sorted(chosen_groups.items()))
        output["macos_skip"] = macos_skip
    except (SelectError, zig_facts.FactsError, OSError, ValueError, KeyError) as error:
        print(display(f"select_checks: {error}"), file=sys.stderr)
        return 1
    print(json.dumps(output, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
