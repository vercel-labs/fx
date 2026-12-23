"""Behavior parts: one long E2E file runs as N isolated parts, merged into one proof.

`tests/e2e/ci-shard-weights.json` gives a file `"parts": N` when one run of it
is too long for a shard. Its test file imports from `tests/e2e/e2e-part.ts`,
which keeps each test in exactly one part. A behavior part runs one such
verification-only scenario with FX_E2E_PART=<i>/<N> in its environment, and its
manifest has phase `behavior-part`, so no aggregation reads it as a whole
scenario. `distributed.combine_behavior_parts` joins the verified results.
"""

from __future__ import annotations

import dataclasses
import json
import pathlib
import re
from collections.abc import Sequence

from scripts.pgso.corpus import Corpus, Scenario
from scripts.pgso.model import (
    PgsoError,
    checked_is_file,
    path_error,
)

PART_PHASE = "behavior-part"
ENV_PART = "FX_E2E_PART"
ENV_PART_LIST = "FX_E2E_PART_LIST"
CI_WEIGHTS_TEXT = "tests/e2e/ci-shard-weights.json"
MAX_SAFE_INTEGER = 2**53 - 1

_PART_SELECTOR = re.compile(r"([1-9][0-9]*)/([1-9][0-9]*)")
_E2E_PART_IMPORT = re.compile(r"""\bfrom\s+["']\./e2e-part["']""")


@dataclasses.dataclass(frozen=True)
class Part:
    index: int
    count: int

    @property
    def selector(self) -> str:
        return f"{self.index}/{self.count}"


@dataclasses.dataclass(frozen=True)
class PartRun:
    """A selected part: its scenario's environment carries FX_E2E_PART, and
    the rest of the corpus is the one a whole run would use."""

    part: Part
    scenario: str
    test_file: str
    corpus: Corpus

    def metadata(self) -> dict[str, object]:
        return {
            "index": self.part.index,
            "count": self.part.count,
            "selector": self.part.selector,
            "scenario": self.scenario,
            "test_file": self.test_file,
        }


def parse_part(raw: str) -> Part:
    match = _PART_SELECTOR.fullmatch(raw) if isinstance(raw, str) else None
    # Reject overlong numbers before Python applies its own digit limit.
    if match is None or max(len(match.group(1)), len(match.group(2))) > 16:
        raise PgsoError(f"part must be <part>/<parts>, such as 1/2: {raw}")
    index, count = int(match.group(1)), int(match.group(2))
    if count > MAX_SAFE_INTEGER or index > count:
        raise PgsoError(f"part must be <part>/<parts>, such as 1/2: {raw}")
    return Part(index=index, count=count)


def _ci_parts(repo_root: pathlib.Path) -> dict[str, int]:
    """The `parts` of each file in the CI weights, by file name."""
    path = repo_root / CI_WEIGHTS_TEXT
    try:
        if not checked_is_file(path):
            raise PgsoError(f"CI shard weights do not exist: {path}")
        text = path.read_text(encoding="utf-8")
    except OSError as error:
        raise PgsoError(f"could not read CI shard weights: {path_error(path, error)}") from error
    except UnicodeDecodeError as error:
        raise PgsoError(f"CI shard weights are not UTF-8: {path}: {error}") from error
    try:
        payload = json.loads(text)
    except ValueError as error:
        raise PgsoError(f"CI shard weights are not valid JSON: {path}: {error}") from error
    if not isinstance(payload, list):
        raise PgsoError("CI shard weights must be a list")
    seen: set[str] = set()
    parts: dict[str, int] = {}
    for entry in payload:
        file = entry.get("file") if isinstance(entry, dict) else None
        if not isinstance(file, str) or not file:
            raise PgsoError("CI shard weight entry must name a file")
        if file in seen:
            raise PgsoError(f"duplicate CI shard weight: {file}")
        seen.add(file)
        if "parts" not in entry:
            continue
        count = entry["parts"]
        if isinstance(count, bool) or not isinstance(count, int) or not 1 <= count <= MAX_SAFE_INTEGER:
            raise PgsoError(f"CI shard parts of {file} must be a positive integer")
        # One part is the whole file, so it is not a split.
        if count > 1:
            parts[file] = count
    return parts


def _imports_part_helper(repo_root: pathlib.Path, test_file: str) -> bool:
    path = repo_root / "tests" / "e2e" / test_file
    try:
        text = path.read_text(encoding="utf-8")
    except OSError as error:
        raise PgsoError(f"could not read E2E test file: {path_error(path, error)}") from error
    except UnicodeDecodeError as error:
        raise PgsoError(f"E2E test file is not UTF-8: {path}: {error}") from error
    return _E2E_PART_IMPORT.search(text) is not None


def split_counts(repo_root: pathlib.Path, corpus: Corpus) -> dict[str, int]:
    """The parts of each verification-only scenario whose test file the CI
    weights split. A split file must import `./e2e-part`, or every part would
    run every test."""
    parts_by_file = _ci_parts(repo_root)
    counts: dict[str, int] = {}
    for scenario in corpus.weekly_backstop_scenarios:
        if scenario.test_file is None or scenario.test_file not in parts_by_file:
            continue
        if not _imports_part_helper(repo_root, scenario.test_file):
            raise PgsoError(
                f"{scenario.test_file} has parts in {CI_WEIGHTS_TEXT} "
                "but does not import ./e2e-part"
            )
        counts[scenario.name] = parts_by_file[scenario.test_file]
    return counts


def bind_part_environment(scenario: Scenario, part: Part) -> Scenario:
    keys = {key for key, _value in scenario.env_set}
    for key in (ENV_PART, ENV_PART_LIST):
        if key in keys:
            raise PgsoError(f"{scenario.name} already sets {key}")
    env_set = tuple(sorted((*scenario.env_set, (ENV_PART, part.selector))))
    return dataclasses.replace(scenario, env_set=env_set)


def select_part(
    corpus: Corpus,
    selected: Corpus,
    names: Sequence[str],
    raw: str,
) -> PartRun:
    """Checks that `raw` is a part of the one verification-only scenario in
    `names`, which the CI weights split into as many parts, and binds it to
    that scenario's environment in `selected`."""
    part = parse_part(raw)
    if len(names) != 1:
        raise PgsoError(f"a part runs exactly one scenario, got {len(names)}")
    name = names[0]
    if name not in {item.name for item in corpus.weekly_backstop_scenarios}:
        raise PgsoError(f"{name} is not a verification-only scenario")
    counts = split_counts(corpus.repo_root, corpus)
    if name not in counts:
        raise PgsoError(f"{name} is not split into parts in {CI_WEIGHTS_TEXT}")
    if counts[name] != part.count:
        raise PgsoError(f"{name} has {counts[name]} parts in {CI_WEIGHTS_TEXT}, not {part.count}")
    matches = [item for item in selected.scenarios if item.name == name]
    if len(matches) != 1 or matches[0].test_file is None:
        raise PgsoError(f"{name} is not in the selected corpus")
    bound = bind_part_environment(matches[0], part)
    return PartRun(
        part=part,
        scenario=name,
        test_file=matches[0].test_file,
        corpus=dataclasses.replace(
            selected,
            scenarios=tuple(bound if item.name == name else item for item in selected.scenarios),
        ),
    )
