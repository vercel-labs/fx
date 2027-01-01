"""Which files of a repository a GitHub Actions job runs and loads.

The detector guards read a workflow's jobs and follow every file their steps
name, and every file those load in turn, so a test can check that a change to
any of them starts the check that runs the job (`test_detect_ci_need.py`,
`test_detect_macos_need.py`), or the workflow's own trigger
(`scripts/pgso/tests/test_stale.py`).
"""

from __future__ import annotations

import ast
import functools
import json
import pathlib
import re

from scripts.tests.git_env import run_git

# A path a step or a shell script names: from the repository root, or from the
# script's folder with ./ or ../. It may be a file, a folder, or a glob.
PATH_TOKEN = re.compile(r"""(?:^|[\s"'=(])((?:\.\.?/|(?:benchmarks|scripts|sdk|tests)/)[\w./*-]*[\w*])""")
# A file name with no folder, which a step with a working-directory names.
BARE_FILE = re.compile(r"""(?:^|[\s"'])([\w-]+\.(?:ts|mjs|js|sh|py))\b""")
# A script beside the one that runs or sources it: "$(dirname "$0")/x.sh" or
# "${script%/*}/x.sh".
SCRIPT_BESIDE = re.compile(r"""(?:\$\(dirname\b[^)]*\)|\$\{\w+(?:\[\w+\])?%/\*\})/([\w.-]+\.sh)""")
# A script's move to a folder from its own: CDPATH='' cd -- "$(dirname -- "$0")/..".
# Only a cd that starts a line moves the script; one in $(...) does not.
SCRIPT_CD = re.compile(
    r"""(?m)^[ \t]*(?:CDPATH=\S*[ \t]+)?cd[ \t]+(?:--[ \t]+)?"\$\(dirname[ \t]+(?:--[ \t]+)?"\$0"\)((?:/[\w.-]+)*)"[ \t]*(?:\|\|.*)?$""")
# A package.json script, run with bun or npm, maybe from another folder.
PACKAGE_RUN = re.compile(r"""\b(?:bun|npm)\s+run\s+(?:--prefix\s+([\w./-]+)\s+)?([\w:-]+)""")
PYTHON_MODULE_RUN = re.compile(r"""\bpython3?\s+-m\s+(scripts(?:\.\w+)+)""")
# The arguments of `python3 -m unittest`: dotted module names and options.
UNITTEST_RUN = re.compile(r"""\bpython3?\s+-m\s+unittest((?:[ \t]+[\w.-]+)+)""")
DOTTED_MODULE = re.compile(r"""\w+(?:\.\w+)+""")
WORKING_DIRECTORY = re.compile(r"""(?m)^\s*working-directory:\s*["']?([^"'\s]+)["']?\s*$""")
STEPS_KEY = re.compile(r"""(?m)^\s*steps:(?:[ \t]+#.*)?\s*$""")
# The first item under `steps:`, whose indent every step's item shares; a
# line in a step's run block sits deeper, even when it starts with "- ".
FIRST_STEP = re.compile(r"""(?m)^( *)- """)
# Only relative specifiers: a package such as bun:test or node:fs is not a
# file of this repository.
RELATIVE_IMPORT = re.compile(r"""(?:\bfrom\s+|\bimport\s*\(\s*|\bimport\s+)["'](\.\.?/[^"']+)["']""")
# tests/tla/drivers/lib/context.ts loads these from tests/e2e/ by name.
E2E_MODULE = re.compile(r"""\btargetModule\(\s*["']([^"']+)["']\s*\)""")
E2E_HELPERS = re.compile(r"""\btargetHelpers\(\s*\)""")
IMPORT_SUFFIXES = ("", ".ts", ".mjs", ".js")
LOADABLE_SUFFIXES = (".ts", ".mjs", ".js", ".sh", ".py")
# Scripts that decide which checks run. They name paths as data in their
# rules, so only the programs they start count as files they load.
DECISION_SCRIPTS = frozenset({
    "scripts/detect-ci-need.sh",
    "scripts/detect-macos-need.sh",
    "scripts/detect-session-compat-need.sh",
})


@functools.cache
def files_git_would_track(root: pathlib.Path) -> frozenset[str]:
    """Every file of the repository at `root` that git tracks or would track:
    committed, staged, or new and not ignored by the repository's own
    .gitignore files. Ignored output, such as node_modules/, .zig-cache/, and
    zig-out/, is left out; a user's global or per-clone excludes are not
    read. Read once for each root."""
    listed = run_git(root, "ls-files", "-z", "--cached", "--others", "--exclude-per-directory=.gitignore")
    return frozenset(path for path in listed.split("\0") if path)


def repository_path(root: pathlib.Path, candidate: pathlib.Path) -> str | None:
    """`candidate`'s plain path relative to `root`, with no ./ and no //, and
    "" for `root` itself; None when it is outside `root`."""
    try:
        relative = candidate.resolve().relative_to(root.resolve()).as_posix()
    except ValueError:
        return None
    return "" if relative == "." else relative


def repository_file(root: pathlib.Path, candidate: pathlib.Path) -> str | None:
    """`candidate`'s plain path relative to `root` when it is a file of that
    repository (`files_git_would_track`)."""
    relative = repository_path(root, candidate)
    if relative is None or not candidate.is_file():
        return None
    return relative if relative in files_git_would_track(root) else None


def files_a_path_names(root: pathlib.Path, base: pathlib.Path, token: str) -> set[str]:
    """The files of the repository at `root` that `token`, read from `base`,
    names: the file itself, every loadable file under a folder, or the files
    a glob matches."""
    target = base / token
    folder = repository_path(root, target)
    if folder is None:
        return set()
    if "*" in token:
        matches = [path for path in base.glob(token) if path.is_file()]
    elif target.is_dir():
        prefix = f"{folder}/" if folder else ""
        matches = [root / path for path in files_git_would_track(root)
                   if path.startswith(prefix) and path.endswith(LOADABLE_SUFFIXES)]
    else:
        matches = [target]
    return {found for path in matches if (found := repository_file(root, path))}


def python_module_files(root: pathlib.Path, module: str) -> set[str]:
    """The files of the repository at `root` that importing `module` loads:
    each package's __init__.py on the way, and the module's own file."""
    parts = module.split(".")
    loaded: set[str] = set()
    for depth in range(1, len(parts) + 1):
        base = root.joinpath(*parts[:depth])
        for candidate in (base.with_suffix(".py"), base / "__init__.py"):
            if found := repository_file(root, candidate):
                loaded.add(found)
    return loaded


def files_shell_text_starts(root: pathlib.Path, folder: pathlib.Path, text: str) -> set[str]:
    """The files that shell `text` run from `folder` starts: scripts beside
    it, run or sourced, and Python modules run with `python3 -m`, also as
    the tests of `python3 -m unittest`."""
    started = {found for name in SCRIPT_BESIDE.findall(text) if (found := repository_file(root, folder / name))}
    modules = PYTHON_MODULE_RUN.findall(text)
    for arguments in UNITTEST_RUN.findall(text):
        modules += [word for word in arguments.split() if DOTTED_MODULE.fullmatch(word)]
    for module in modules:
        started |= python_module_files(root, module)
    return started


def files_shell_text_names(
    root: pathlib.Path,
    folder: pathlib.Path,
    text: str,
    started: set[tuple[pathlib.Path, str]] | None = None,
    cwd: pathlib.Path | None = None,
) -> set[str]:
    """The files that shell `text` run from `folder` names: paths from `cwd`,
    the folder it runs in, which is the repository root unless given, or
    from `folder` with ./ or ../, what it starts (`files_shell_text_starts`),
    and the `package.json` scripts it starts with `bun run` or `npm run`,
    from `folder` or the folder `--prefix` names there, when that folder is
    inside the repository. A package script runs in its package's folder.
    `started` holds the scripts already read, by resolved folder, so scripts
    that start each other are read once."""
    named = files_shell_text_starts(root, folder, text)
    for token in PATH_TOKEN.findall(text):
        base = folder if token.startswith(".") else cwd or root
        named |= files_a_path_names(root, base, token)
    started = set() if started is None else started
    for prefix, name in PACKAGE_RUN.findall(text):
        package_folder = (folder / prefix).resolve()
        package = package_folder / "package.json"
        if repository_path(root, package_folder) is None or not package.is_file():
            continue
        if (package_folder, name) in started:
            continue
        scripts = json.loads(package.read_text(encoding="utf-8")).get("scripts", {})
        if name in scripts:
            started.add((package_folder, name))
            named |= files_shell_text_names(root, package_folder, scripts[name], started, cwd=package_folder)
    return named


def files_shell_script_names(root: pathlib.Path, folder: pathlib.Path, text: str) -> set[str]:
    """The files that the shell script `text` in `folder` names
    (`files_shell_text_names`). After the script moves with
    cd "$(dirname "$0")/<path>", the rest of it is read from that folder."""
    move = SCRIPT_CD.search(text)
    if move is None:
        return files_shell_text_names(root, folder, text)
    moved = folder.joinpath(*move.group(1).split("/"))
    return files_shell_text_names(root, folder, text[: move.start()]) | files_shell_text_names(
        root, moved, text[move.end():])


def files_python_file_imports(root: pathlib.Path, path: str) -> set[str]:
    """The files of the repository at `root` that the Python file `path`
    imports, read with Python's own parser: absolute imports from the
    repository's packages and relative imports. A file Python cannot parse
    imports nothing here; running it fails on its own."""
    try:
        tree = ast.parse((root / path).read_text(encoding="utf-8"))
    except (SyntaxError, UnicodeDecodeError):
        return set()
    package = list(pathlib.PurePosixPath(path).parent.parts)
    modules: list[str] = []
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            modules += [alias.name for alias in node.names]
        elif isinstance(node, ast.ImportFrom):
            # Python refuses a relative import above the top package.
            if node.level > len(package):
                continue
            base = package[: len(package) - node.level + 1] if node.level else []
            module = ".".join([*base, *([node.module] if node.module else [])])
            if module:
                modules += [module, *(f"{module}.{alias.name}" for alias in node.names)]
    loaded: set[str] = set()
    for module in modules:
        loaded |= python_module_files(root, module)
    return loaded


def files_one_file_loads(root: pathlib.Path, path: str) -> set[str]:
    """The files of the repository at `root` that `path` loads itself: a TS
    or JS file's relative imports and the tests/e2e/ helpers it loads by name,
    a Python file's imports, and what a shell script names
    (`files_shell_script_names`), or only what it starts when it is one of
    DECISION_SCRIPTS. Comment lines are left out."""
    source = root / path
    if path.endswith(".py"):
        return files_python_file_imports(root, path)
    lines = [line for line in source.read_text(encoding="utf-8", errors="replace").splitlines()
             if not line.lstrip().startswith(("#", "//", "*"))]
    text = "\n".join(lines)
    loaded: set[str] = set()
    if path.endswith(IMPORT_SUFFIXES[1:]):
        for specifier in RELATIVE_IMPORT.findall(text):
            for suffix in IMPORT_SUFFIXES:
                found = repository_file(root, source.parent / f"{specifier}{suffix}")
                if found:
                    loaded.add(found)
                    break
        e2e = root / "tests" / "e2e"
        names = E2E_MODULE.findall(text) + (["tmux-helpers.ts"] if E2E_HELPERS.search(text) else [])
        loaded |= {found for name in names if (found := repository_file(root, e2e / name))}
    if path in DECISION_SCRIPTS:
        loaded |= files_shell_text_starts(root, source.parent, text)
    elif path.endswith(".sh"):
        loaded |= files_shell_script_names(root, source.parent, text)
    return loaded


def files_and_what_they_load(root: pathlib.Path, named: set[str]) -> set[str]:
    """`named` and every file they load, and those load, in turn."""
    found = set(named)
    waiting = sorted(named)
    while waiting:
        for loaded in files_one_file_loads(root, waiting.pop()):
            if loaded not in found:
                found.add(loaded)
                waiting.append(loaded)
    return found


def files_job_steps_name(root: pathlib.Path, job: str) -> set[str]:
    """The files of the repository at `root` that the steps of `job`, a job's
    text, name: each step's paths read from its working-directory, and a
    plain file name there too. Comment lines and the working-directory key
    itself are left out."""
    text = "\n".join(line for line in job.splitlines() if not line.lstrip().startswith("#"))
    starts = [0]
    if (steps := STEPS_KEY.search(text)) and (first := FIRST_STEP.search(text, steps.end())):
        step_item = re.compile(rf"(?m)^{first.group(1)}- ")
        starts = [match.start() for match in step_item.finditer(text, first.start())]
    named: set[str] = set()
    for start, end in zip(starts, [*starts[1:], len(text)]):
        step = text[start:end]
        directory = WORKING_DIRECTORY.search(step)
        folder = root / directory.group(1) if directory else root
        commands = WORKING_DIRECTORY.sub("", step)
        named |= files_shell_text_names(root, folder, commands)
        if directory:
            named |= {found for name in BARE_FILE.findall(commands) if (found := repository_file(root, folder / name))}
    return named


def files_job_runs(root: pathlib.Path, job: str) -> set[str]:
    """Every file of the repository at `root` that `job`, a job's text, runs:
    what its steps name (`files_job_steps_name`) and what those load."""
    return files_and_what_they_load(root, files_job_steps_name(root, job))
