"""git run on one repository, whatever the shell around it set.

A developer's shell or a git hook can set variables that change what git
reads: GIT_DIR, GIT_WORK_TREE or GIT_INDEX_FILE point it at another
repository, and GIT_LITERAL_PATHSPECS makes it read `:(literal)` as part of a
file name, so it lists nothing and a check that reads its list passes on no
files. Personal config and ignore files can hide files too. A check and a
test that run git build its command and environment here.
"""

from __future__ import annotations

import os
from collections.abc import Mapping, Sequence


def clean_git_environment(environ: Mapping[str, str] = os.environ, **variables: str) -> dict[str, str]:
    """`environ` without any GIT_* variable, with no system or global git
    config, git's messages in English, and `variables` on top. Git run in it
    reads only the repository it is pointed at and that repository's own
    config, whatever a hook or the user's shell set."""
    clean = {name: value for name, value in environ.items() if not name.startswith("GIT_")}
    return {**clean, "LC_ALL": "C", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull, **variables}


# Git reads these personal files from HOME or XDG_CONFIG_HOME even with no
# global config: ~/.config/git/ignore hides files from `git add` and
# `ls-files`, and ~/.config/git/attributes can attach filters to them.
NO_PERSONAL_FILES = ("-c", f"core.excludesFile={os.devnull}", "-c", f"core.attributesFile={os.devnull}")


def git_command(root: str | os.PathLike[str], *args: str) -> list[str]:
    """The command that runs git with `args` on the repository at `root`,
    with no personal excludes or attributes file. Run it in
    `clean_git_environment`. A relative `root` is made absolute, so a caller
    that also starts git in `root` does not name it twice. The current
    folder stays `.`: making it absolute asks the system for it, which
    fails when it was deleted, while git names that itself."""
    path = os.fspath(root)
    folder = path if path == os.curdir else os.path.abspath(path)
    return ["git", "-C", folder, *NO_PERSONAL_FILES, *args]


def command_name(argv: Sequence[str]) -> str:
    """The program and its first word, as a message names a command: `git
    rev-list` for a command from `git_command`, not `git -C`."""
    words = list(argv)
    personal = len(NO_PERSONAL_FILES)
    if words[:2] == ["git", "-C"] and tuple(words[3 : 3 + personal]) == NO_PERSONAL_FILES:
        words = [words[0], *words[3 + personal :]]
    return " ".join(words[:2])
