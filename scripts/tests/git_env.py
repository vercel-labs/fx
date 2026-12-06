"""The environment for tests that run git in repositories of their own.

A developer's shell, or a git hook, can set variables that point git at
another repository, such as GIT_DIR, GIT_WORK_TREE or GIT_INDEX_FILE. A test
that inherits one writes to that repository instead of its own (the review
and the gate of #4560).
"""

from __future__ import annotations

import contextlib
import os
import subprocess
from collections.abc import Iterator
from unittest import mock

# Git's own list of the variables that point it at a repository, the list it
# clears for a submodule, read once with the real git, since a test may put a
# fake git on PATH later; and GIT_CEILING_DIRECTORIES, which changes where git
# looks for one.
LOCAL_VARIABLES = (
    *subprocess.run(["git", "rev-parse", "--local-env-vars"], capture_output=True, text=True, check=True).stdout.split(),
    "GIT_CEILING_DIRECTORIES",
)


@contextlib.contextmanager
def plain_git(**variables: str) -> Iterator[None]:
    """The environment with none of LOCAL_VARIABLES, git's messages in
    English, and `variables` on top; restored when it ends."""
    with mock.patch.dict(os.environ, {"LC_ALL": "C", **variables}):
        for name in LOCAL_VARIABLES:
            if name not in variables:
                os.environ.pop(name, None)
        yield


class PlainGitModule:
    """plain_git for a whole test module: start it in setUpModule and stop
    it in tearDownModule."""

    def __init__(self) -> None:
        self.stack = contextlib.ExitStack()

    def start(self) -> None:
        self.stack.enter_context(plain_git())

    def stop(self) -> None:
        self.stack.close()
