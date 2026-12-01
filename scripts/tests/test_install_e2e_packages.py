"""Checks how CI installs the system packages the E2E files need.

scripts/install-e2e-packages.sh installs tmux, zsh, and fish from the .deb
files CI restores, and reaches a package mirror only when it has none or apt
cannot install them. These tests run the script against stand-ins for sudo,
timeout, apt-get, and sleep, and check that the E2E job in ci.yml restores the
saved files before the install and saves them only on main.
"""

from __future__ import annotations

import pathlib
import re
import shutil
import subprocess
import tempfile
import unittest

from scripts.tests.workflow_text import has_line, workflow_job, workflow_step

ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "install-e2e-packages.sh"
CI = ROOT / ".github" / "workflows" / "ci.yml"
BASH = shutil.which("bash") or "/bin/bash"
COMMANDS = ("tmux", "zsh", "fish")

# sudo records the command and runs it, except for sed, which would edit the
# machine's real mirror list.
FAKE_SUDO = """\
printf 'sudo %s\\n' "$*" >> "$FAKE_LOG"
[ "$1" = sed ] && exit 0
exec "$@"
"""

# timeout drops its --kill-after option and its duration.
FAKE_TIMEOUT = """\
shift 2
exec "$@"
"""

# apt-get update exits with FAKE_UPDATE_STATUS. apt-get install of .deb files
# exits with FAKE_SAVED_STATUS, and of package names writes one .deb file for
# each into Dir::Cache::archives beside a lock file and a partial folder, as
# apt does. An install that succeeds puts FAKE_INSTALLS on PATH.
FAKE_APT_GET = """\
archives=""
saved=0
names=()
for argument in "$@"; do
  case "$argument" in
    Dir::Cache::archives=*) archives="${argument#*=}" ;;
    *.deb) saved=1 ;;
    update) exit "${FAKE_UPDATE_STATUS:-0}" ;;
    tmux | zsh | fish) names+=("$argument") ;;
  esac
done
if [ "$saved" = 1 ]; then
  [ "${FAKE_SAVED_STATUS:-0}" = 0 ] || exit "$FAKE_SAVED_STATUS"
else
  mkdir -p "$archives/partial"
  : > "$archives/lock"
  for name in "${names[@]}"; do
    : > "$archives/${name}_1_all.deb"
  done
fi
for name in $FAKE_INSTALLS; do
  printf '#!/bin/sh\\n' > "$FAKE_BIN/$name"
  chmod +x "$FAKE_BIN/$name"
done
"""


class InstallE2ePackagesTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        root = pathlib.Path(self.temp.name)
        self.bin = root / "bin"
        self.bin.mkdir()
        self.packages = root / "packages"
        self.log = root / "log"
        self.log.write_text("", encoding="utf-8")
        for name, body in (("sudo", FAKE_SUDO), ("timeout", FAKE_TIMEOUT), ("apt-get", FAKE_APT_GET), ("sleep", "")):
            self.add_command(name, body)
        # The script runs with only this folder on PATH, so no test depends on
        # which of tmux, zsh, and fish the machine has.
        for name in ("mkdir", "rm", "grep", "chmod"):
            (self.bin / name).symlink_to(shutil.which(name))

    def tearDown(self) -> None:
        self.temp.cleanup()

    def add_command(self, name: str, body: str = "") -> None:
        path = self.bin / name
        path.write_text(f"#!{BASH}\n{body}", encoding="utf-8")
        path.chmod(0o755)

    def save(self, *names: str) -> None:
        self.packages.mkdir(exist_ok=True)
        for name in names:
            (self.packages / name).write_text("", encoding="utf-8")

    def run_script(self, installs: str = " ".join(COMMANDS), **env: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [BASH, str(SCRIPT), str(self.packages)],
            env={"PATH": str(self.bin), "FAKE_LOG": str(self.log), "FAKE_BIN": str(self.bin), "FAKE_INSTALLS": installs, **env},
            capture_output=True, text=True,
        )

    def calls(self) -> list[str]:
        """What the script ran through sudo. The mirror list edit is left out:
        the script makes it only on a machine that has that list."""
        lines = self.log.read_text(encoding="utf-8").splitlines()
        return [line for line in lines if not line.startswith("sudo sed ")]

    def saved(self) -> list[str]:
        return sorted(path.name for path in self.packages.iterdir())

    def test_saved_packages_install_without_a_package_mirror(self) -> None:
        self.save("zsh_5_amd64.deb", "fish_3_amd64.deb")
        result = self.run_script()
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertIn("Installed tmux zsh fish from the saved packages", result.stdout)
        calls = self.calls()
        self.assertEqual(1, len(calls), calls)
        self.assertRegex(calls[0], r" install -y \S+/fish_3_amd64\.deb \S+/zsh_5_amd64\.deb$")
        self.assertEqual(["fish_3_amd64.deb", "zsh_5_amd64.deb"], self.saved())

    def test_without_saved_packages_apt_downloads_them_and_leaves_only_deb_files(self) -> None:
        result = self.run_script()
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertIn("Downloaded tmux zsh fish with apt", result.stdout)
        update, install, cleanup = self.calls()
        self.assertTrue(update.endswith(" update"), update)
        self.assertIn(f"-o Dir::Cache::archives={self.packages} ", install)
        self.assertTrue(install.endswith(" install -y tmux zsh fish"), install)
        self.assertTrue(cleanup.startswith("sudo rm -rf "), cleanup)
        self.assertEqual(["fish_1_all.deb", "tmux_1_all.deb", "zsh_1_all.deb"], self.saved())

    def test_saved_packages_apt_cannot_install_are_replaced_by_a_download(self) -> None:
        self.save("zsh_5_amd64.deb")
        result = self.run_script(FAKE_SAVED_STATUS="100")
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertIn("::warning title=E2E saved packages did not install::", result.stdout)
        self.assertIn("Downloaded tmux zsh fish with apt", result.stdout)
        self.assertEqual(["fish_1_all.deb", "tmux_1_all.deb", "zsh_1_all.deb"], self.saved())

    def test_saved_packages_that_leave_a_command_missing_are_replaced_by_a_download(self) -> None:
        # A copy saved before fish joined the list installs, but not fish.
        self.save("zsh_5_amd64.deb")
        self.add_command("tmux")
        result = self.run_script(installs="zsh")
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertIn("::warning title=E2E saved packages did not install::", result.stdout)
        self.assertTrue(self.calls()[-2].endswith(" install -y zsh fish"), self.calls())

    def test_a_download_that_fails_twice_fails_the_install(self) -> None:
        result = self.run_script(FAKE_UPDATE_STATUS="100")
        self.assertNotEqual(0, result.returncode)
        self.assertIn("Dependency install attempt 1 failed", result.stderr)
        calls = self.calls()
        self.assertEqual(2, len(calls), calls)
        self.assertTrue(all(call.endswith(" update") for call in calls), calls)

    def test_a_runner_with_every_command_installs_nothing(self) -> None:
        self.save("zsh_5_amd64.deb")
        for name in COMMANDS:
            self.add_command(name)
        result = self.run_script()
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertEqual([], self.calls())

    def test_the_package_folder_argument_is_required(self) -> None:
        result = subprocess.run([BASH, str(SCRIPT)], env={"PATH": str(self.bin)}, capture_output=True, text=True)
        self.assertEqual(2, result.returncode)
        self.assertEqual([], self.calls())


class E2eJobTests(unittest.TestCase):
    def setUp(self) -> None:
        self.workflow = CI.read_text(encoding="utf-8")
        self.job = workflow_job(self.workflow, "e2e_mode")

    def step(self, name: str) -> str:
        return workflow_step(self.job, f"      - name: {name}\n")

    def test_the_job_restores_the_saved_packages_before_it_installs(self) -> None:
        restore = self.job.index("      - name: Restore E2E system packages\n")
        install = self.job.index("      - name: Install E2E system dependencies\n")
        self.assertLess(restore, install)
        self.assertTrue(has_line(self.step("Restore E2E system packages"), "path: ${{ runner.temp }}/e2e-packages"))
        self.assertIn('scripts/install-e2e-packages.sh "$RUNNER_TEMP/e2e-packages"', self.step("Install E2E system dependencies"))

    def test_the_cache_key_names_the_runner_image_and_the_script(self) -> None:
        # Packages saved on one Ubuntu release must not install on another,
        # and the script holds the package list.
        image = re.search(r"(?m)^    runs-on: (\S+)$", self.job)
        self.assertIsNotNone(image)
        key = re.search(r"(?m)^          key: (.+)$", self.step("Restore E2E system packages"))
        self.assertIsNotNone(key)
        self.assertIn(f"-{image.group(1)}-", key.group(1))
        self.assertIn("hashFiles('scripts/install-e2e-packages.sh')", key.group(1))

    def test_one_shard_of_a_run_on_main_saves_the_packages(self) -> None:
        save = self.step("Save E2E system packages")
        self.assertLess(self.job.index("      - name: Install E2E system dependencies\n"), self.job.index("      - name: Save E2E system packages\n"))
        self.assertTrue(has_line(save, "if: matrix.shard.index == 0 && github.ref == 'refs/heads/main' && steps.e2e-packages.outputs.cache-hit != 'true'"))
        self.assertTrue(has_line(save, "path: ${{ runner.temp }}/e2e-packages"))
        self.assertTrue(has_line(save, "key: ${{ steps.e2e-packages.outputs.cache-primary-key }}"))

    def test_ci_runs_this_test(self) -> None:
        self.assertIn("scripts.tests.test_install_e2e_packages", self.workflow)


if __name__ == "__main__":
    unittest.main()
