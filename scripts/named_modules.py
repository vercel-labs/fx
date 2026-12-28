"""The folders of src/ that build.zig makes Zig modules of their own.

A file outside such a folder reaches the files in it only through the
module's name, as in `@import("protocol").jsonrpc_codec`, and Zig runs the
tests of its files only in the module's own test build. So
scripts/arch-move.py imports a file that it moves into the folder by the
module's name and adds the file to the front door, and
scripts/unit_test_shards.py leaves the folder's files out of fx's own test
binary. A folder that becomes a module adds one row here.
"""

from __future__ import annotations

import dataclasses
from collections.abc import Callable, Iterable


@dataclasses.dataclass(frozen=True)
class NamedModule:
    name: str  # the name build.zig gives the module, which `@import` takes
    folder: str  # from the repository root, without a trailing `/`
    door: str  # the module's root source file, from the repository root

    def holds(self, path: str) -> bool:
        """`path`, from the repository root, is inside the folder."""
        return path.startswith(self.folder + "/")


NAMED_MODULES = (
    NamedModule("protocol", "src/protocol", "src/protocol/protocol.zig"),
    NamedModule("libfx_hooks", "src/libfx/hooks", "src/libfx/hooks/hooks.zig"),
)


def present(exists: Callable[[str], bool]) -> tuple[NamedModule, ...]:
    """The rows whose front door `exists` finds. A tree without the door,
    such as a test's small repository, has no such module."""
    return tuple(module for module in NAMED_MODULES if exists(module.door))


def module_of(path: str, modules: Iterable[NamedModule]) -> NamedModule | None:
    """The module of `modules` whose folder holds `path`, if one does."""
    return next((module for module in modules if module.holds(path)), None)
