"""The one rule for reading the commands that `zig build --verbose` printed,
which the fuzz nightly (scripts/fuzz_nightly.py) and the PGSO pipeline
(scripts/pgso/pipeline.py and scripts/pgso/addon.py) use.

Zig 0.17 prints each command a build runs, before it runs it, on a line that
holds `info(verbose): ` and then the command. Under CLICOLOR_FORCE, Zig colors
`info` and `(verbose): ` even when its output is a pipe (Zig 0.17
`std.Io.Terminal.detect`), and the escapes split the prefix. So a script runs
the build with NO_COLOR=1 (`without_color`), which wins over CLICOLOR_FORCE,
and still reads each line with every terminal escape taken out (`commands`).
"""

from __future__ import annotations

import re
from collections.abc import Mapping

PREFIX = "info(verbose): "
# A CSI, whole, or any other ECMA-35 escape, such as ESC 7 or ESC ( B, so no
# escape, not only a color one, hides a command.
TERMINAL_ESCAPE = re.compile(r"\x1b(?:\[[0-?]*[ -/]*[@-~]|[ -/]*[0-~])")


def commands(output: str) -> list[str]:
    """Each command that `output` printed, in order: what follows the first
    `PREFIX` on each line that holds it, with every terminal escape taken out.
    The prefix need not start the line: a test can print part of a line, and
    the build runner then prints its next command on that same line."""
    found = []
    for line in output.splitlines():
        plain = TERMINAL_ESCAPE.sub("", line)
        _, prefix, command = plain.partition(PREFIX)
        if prefix:
            found.append(command)
    return found


def without_color(environment: Mapping[str, str]) -> dict[str, str]:
    """A copy of `environment` with NO_COLOR=1, for a `zig build --verbose`
    whose commands a script reads."""
    return {**environment, "NO_COLOR": "1"}
