"""Checks the mirror fallback of the `Install E2E system dependencies` step in pr.yml.

The step's run script is cut out of the workflow text and run with bash. Fake
sudo, timeout, apt-get, sleep, tmux, zsh and fish stand on PATH, and the mirror
list is a temporary file. Each case checks the exit code, the apt-get calls in
order with whether the Azure mirror was in the list during each call, and the
final list. The step uses GNU sed, so the cases run only where bash and GNU sed
exist.
"""

from __future__ import annotations

import os
import pathlib
import shlex
import shutil
import subprocess
import tempfile
import unittest
from typing import NamedTuple

from scripts.tests.workflow_text import WORKFLOWS, step_start, workflow_job, workflow_step

CI = WORKFLOWS / "pr.yml"
STEP = "      - name: Install E2E system dependencies\n"
RUN_LINE = "        run: |"
INDENT = "          "
MIRRORS = "/etc/apt/apt-mirrors.txt"
FISH_CHECK = "command -v fish"

AZURE = "http://azure.archive.ubuntu.com/ubuntu/\tpriority:1\n"
DIRECT = "http://archive.ubuntu.com/ubuntu/\tpriority:2\n"
SECURITY = "http://security.ubuntu.com/ubuntu/\tpriority:3\n"
FULL = AZURE + DIRECT + SECURITY
NO_AZURE = DIRECT + SECURITY

BASH = shutil.which("bash")


def gnu_sed() -> bool:
    sed = shutil.which("sed")
    if sed is None:
        return False
    probe = subprocess.run([sed, "--version"], capture_output=True, text=True)
    return probe.returncode == 0 and "GNU sed" in probe.stdout


RUNNABLE = BASH is not None and gnu_sed()

# A fake apt-get. It logs "<subcmd> <direct|azure>" for each call, where azure
# means the Azure mirror is in the list. Its exit code for the call comes from
# @CASES@, keyed by "<subcmd>-<state>": a list of codes used in order, with the
# last one repeated. Every other call succeeds.
APT_GET = r"""subcmd=""
for arg in "$@"; do
  case "$arg" in
    update|install) subcmd="$arg"; break ;;
  esac
done
state=direct
if [ -f @MIRRORS@ ] && grep -q '://azure\..*ubuntu\.com/' @MIRRORS@; then
  state=azure
fi
key="$subcmd-$state"
printf '%s %s\n' "$subcmd" "$state" >> @LOG@
count_file=@COUNTS@/"$key"
n=0
if [ -f "$count_file" ]; then n="$(cat "$count_file")"; fi
n=$((n + 1))
printf '%s' "$n" > "$count_file"
case "$key" in
@CASES@
  *) codes="0" ;;
esac
read -r -a codes_list <<< "$codes"
idx=$((n - 1))
last=$((${#codes_list[@]} - 1))
if [ "$idx" -gt "$last" ]; then idx=$last; fi
exit "${codes_list[$idx]}"
"""

# GNU timeout's options before the duration are dropped, then the command runs.
TIMEOUT = r"""while [ $# -gt 0 ]; do
  case "$1" in
    --kill-after=*) shift ;;
    [0-9]*s|[0-9]*m|[0-9]*) shift; break ;;
    *) break ;;
  esac
done
exec "$@"
"""


class Run(NamedTuple):
    exit_code: int
    calls: list[tuple[str, bool]]
    final: str | None
    stderr: str


def step_script(workflow: str) -> str:
    """The run script of the e2e job's step, with its 10-space indent removed."""
    job = workflow_job(workflow, "e2e")
    start = step_start(job, STEP)
    if start == -1 or step_start(job[start + len(STEP) :], STEP) != -1:
        raise AssertionError("pr.yml's e2e job must have exactly one Install E2E system dependencies step")
    lines = workflow_step(job, STEP).splitlines()
    start = lines.index(RUN_LINE)
    body = []
    for line in lines[start + 1 :]:
        if line and not line.startswith(INDENT):
            break
        body.append(line[len(INDENT) :])
    return "\n".join(body).rstrip("\n") + "\n"


def write_tool(path: pathlib.Path, body: str) -> None:
    path.write_text(f"#!{BASH}\n{body}", encoding="utf-8")
    path.chmod(0o755)


def run_step(
    *,
    mirrors: str | None,
    failing: dict[str, str] | None = None,
    runner_temp: str = "runner",
    base_dir: str | None = None,
) -> Run:
    failing = failing or {}
    with tempfile.TemporaryDirectory(dir=base_dir) as tmp:
        root = pathlib.Path(tmp)
        bin_dir = root / "bin"
        sys_dir = root / "sysbin"
        home = root / "home"
        counts = root / "counts"
        temp = root / runner_temp
        for folder in (bin_dir, sys_dir, home, counts, temp):
            folder.mkdir(parents=True)
        for name in ("cp", "cat", "grep", "sed"):
            os.symlink(shutil.which(name), sys_dir / name)

        mirror_file = root / "apt-mirrors.txt"
        if mirrors is not None:
            mirror_file.write_text(mirrors, encoding="utf-8")
        log = root / "apt.log"
        log.write_text("", encoding="utf-8")

        script = step_script(CI.read_text(encoding="utf-8"))
        if script.count(MIRRORS) != 1 or script.count(FISH_CHECK) != 1:
            raise AssertionError("the step's script changed shape; update the test's replacements")
        # Every path goes into shell text quoted, since the temp folder can have a space.
        script = script.replace(MIRRORS, shlex.quote(str(mirror_file)))
        # Make fish always missing, so the install always runs.
        script = script.replace(FISH_CHECK, "false")
        script_path = root / "step.sh"
        script_path.write_text(script, encoding="utf-8")

        cases = "\n".join(f"  {key}) codes='{codes}' ;;" for key, codes in failing.items())
        apt_get = (
            APT_GET.replace("@CASES@", cases)
            .replace("@MIRRORS@", shlex.quote(str(mirror_file)))
            .replace("@LOG@", shlex.quote(str(log)))
            .replace("@COUNTS@", shlex.quote(str(counts)))
        )
        write_tool(bin_dir / "apt-get", apt_get)
        write_tool(bin_dir / "timeout", TIMEOUT)
        write_tool(bin_dir / "sudo", 'exec "$@"\n')
        write_tool(bin_dir / "sleep", "exit 0\n")
        for tool in ("tmux", "zsh", "fish"):
            write_tool(bin_dir / tool, f'echo "{tool} 1.0"\n')

        env = {
            "PATH": f"{bin_dir}{os.pathsep}{sys_dir}",
            "HOME": str(home),
            "RUNNER_TEMP": str(temp),
        }
        result = subprocess.run(
            [BASH, "--noprofile", "--norc", "-eo", "pipefail", str(script_path)],
            env=env,
            cwd=tmp,
            capture_output=True,
            text=True,
            timeout=60,
        )
        calls = []
        for line in log.read_text(encoding="utf-8").splitlines():
            subcmd, state = line.split()
            calls.append((subcmd, state == "azure"))
        final = mirror_file.read_text(encoding="utf-8") if mirror_file.exists() else None
        return Run(result.returncode, calls, final, result.stderr)


UPDATE_DIRECT = ("update", False)
UPDATE_AZURE = ("update", True)
INSTALL_DIRECT = ("install", False)
INSTALL_AZURE = ("install", True)


class StepScriptTests(unittest.TestCase):
    # A deeper copy of the step's name line, as in a block scalar, is no
    # second step.
    DOC_STEP = "      - name: Doc\n        run: |\n" + "    " + STEP

    def setUp(self) -> None:
        self.workflow = CI.read_text(encoding="utf-8")

    def test_a_deeper_copy_of_the_name_line_is_not_a_second_step(self) -> None:
        decoy = self.workflow.replace(STEP, self.DOC_STEP + STEP, 1)
        self.assertNotEqual(self.workflow, decoy)
        self.assertEqual(step_script(self.workflow), step_script(decoy))

    def test_a_renamed_step_fails_even_with_a_deeper_copy_of_its_name(self) -> None:
        renamed = self.workflow.replace(STEP, self.DOC_STEP + "      - name: Install dependencies\n", 1)
        self.assertNotEqual(self.workflow, renamed)
        with self.assertRaisesRegex(AssertionError, "exactly one Install E2E system dependencies step"):
            step_script(renamed)

    def test_two_whole_steps_fail(self) -> None:
        e2e = workflow_job(self.workflow, "e2e")
        step = STEP + workflow_step(e2e, STEP)
        twice = self.workflow.replace(step, step + step, 1)
        with self.assertRaisesRegex(AssertionError, "exactly one Install E2E system dependencies step"):
            step_script(twice)


@unittest.skipUnless(RUNNABLE, "needs bash and GNU sed")
class E2eAptInstallTests(unittest.TestCase):
    def assert_run(
        self,
        run: Run,
        *,
        ok: bool,
        calls: list[tuple[str, bool]],
        final: str | None,
    ) -> None:
        if ok:
            self.assertEqual(0, run.exit_code, run.stderr)
        else:
            self.assertNotEqual(0, run.exit_code, run.stderr)
        self.assertEqual(calls, run.calls)
        self.assertEqual(final, run.final)

    def test_a_direct_mirror_down_falls_back_then_installs(self) -> None:
        run = run_step(mirrors=FULL, failing={"update-direct": "1"})
        self.assert_run(
            run,
            ok=True,
            calls=[UPDATE_DIRECT, UPDATE_AZURE, INSTALL_AZURE],
            final=FULL,
        )

    def test_b_direct_mirror_up_uses_only_the_direct_mirror(self) -> None:
        run = run_step(mirrors=FULL)
        self.assert_run(
            run,
            ok=True,
            calls=[UPDATE_DIRECT, INSTALL_DIRECT],
            final=NO_AZURE,
        )

    def test_c_install_fails_on_direct_mirror_then_falls_back(self) -> None:
        run = run_step(mirrors=FULL, failing={"install-direct": "1"})
        self.assert_run(
            run,
            ok=True,
            calls=[UPDATE_DIRECT, INSTALL_DIRECT, UPDATE_AZURE, INSTALL_AZURE],
            final=FULL,
        )

    def test_c_fallback_install_retries_after_one_failure(self) -> None:
        run = run_step(mirrors=FULL, failing={"install-direct": "1", "install-azure": "1 0"})
        self.assert_run(
            run,
            ok=True,
            calls=[UPDATE_DIRECT, INSTALL_DIRECT, UPDATE_AZURE, INSTALL_AZURE, INSTALL_AZURE],
            final=FULL,
        )

    def test_c_install_fails_on_direct_mirror_and_fallback_update_fails(self) -> None:
        run = run_step(mirrors=FULL, failing={"install-direct": "1", "update-azure": "1"})
        self.assert_run(
            run,
            ok=False,
            calls=[UPDATE_DIRECT, INSTALL_DIRECT, UPDATE_AZURE, UPDATE_AZURE],
            final=FULL,
        )

    def test_d_both_mirrors_down_fails_without_install(self) -> None:
        run = run_step(mirrors=FULL, failing={"update-direct": "1", "update-azure": "1"})
        self.assert_run(
            run,
            ok=False,
            calls=[UPDATE_DIRECT, UPDATE_AZURE, UPDATE_AZURE],
            final=FULL,
        )

    def test_e_fallback_update_retries_after_one_failure(self) -> None:
        run = run_step(
            mirrors=FULL,
            failing={"update-direct": "1", "update-azure": "1 0"},
        )
        self.assert_run(
            run,
            ok=True,
            calls=[UPDATE_DIRECT, UPDATE_AZURE, UPDATE_AZURE, INSTALL_AZURE],
            final=FULL,
        )

    def test_f_no_mirror_file_takes_the_else_path(self) -> None:
        run = run_step(mirrors=None)
        self.assert_run(
            run,
            ok=True,
            calls=[UPDATE_DIRECT, INSTALL_DIRECT],
            final=None,
        )

    def test_f_a_mirror_file_with_only_the_azure_line_takes_the_else_path(self) -> None:
        run = run_step(mirrors=AZURE)
        self.assert_run(
            run,
            ok=True,
            calls=[UPDATE_AZURE, INSTALL_AZURE],
            final=AZURE,
        )

    def test_g_a_runner_temp_with_a_space_works(self) -> None:
        run = run_step(
            mirrors=FULL,
            failing={"update-direct": "1"},
            runner_temp="runner temp with spaces",
        )
        self.assert_run(
            run,
            ok=True,
            calls=[UPDATE_DIRECT, UPDATE_AZURE, INSTALL_AZURE],
            final=FULL,
        )

    def test_h_a_temp_folder_with_a_space_works(self) -> None:
        # The mirror list, the apt-get log and the call counts all live under
        # the temp folder, as under a TMPDIR that has a space in it.
        with tempfile.TemporaryDirectory(prefix="tmp with spaces ") as base:
            run = run_step(mirrors=FULL, failing={"install-direct": "1"}, base_dir=base)
        self.assert_run(
            run,
            ok=True,
            calls=[UPDATE_DIRECT, INSTALL_DIRECT, UPDATE_AZURE, INSTALL_AZURE],
            final=FULL,
        )


if __name__ == "__main__":
    unittest.main()
