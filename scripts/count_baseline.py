"""A JSON file that holds a count of 0 or more for each source file.

Checks that hold a number where it is and let it only go down, such as
scripts/check_test_sleeps.py and scripts/check_alloc_literals.py, keep their
counts in such a file, read and written here.
"""

from __future__ import annotations

import json
import pathlib


class BaselineError(Exception):
    """The baseline cannot be read, or holds something other than a count of
    0 or more for each file."""


def read(root: pathlib.Path, baseline: pathlib.Path) -> dict[str, int] | None:
    """The counts in root/baseline, or None when the file is missing."""
    path = root / baseline
    if not path.is_file():
        return None
    try:
        counts = json.loads(path.read_text(encoding="utf-8"))
    # ValueError covers JSONDecodeError and a count with more digits than
    # Python turns into an int; RecursionError, nesting deeper than the
    # parser goes.
    except (OSError, ValueError, RecursionError) as error:
        raise BaselineError(f"cannot read {baseline}: {error}") from None
    if not isinstance(counts, dict) or not all(isinstance(count, int) and not isinstance(count, bool) and count >= 0 for count in counts.values()):
        raise BaselineError(f"{baseline} must hold an object with a count of 0 or more for each file")
    return counts


def write(root: pathlib.Path, baseline: pathlib.Path, counts: dict[str, int]) -> None:
    (root / baseline).write_text(json.dumps(counts, indent=2, sort_keys=True) + "\n", encoding="utf-8")
