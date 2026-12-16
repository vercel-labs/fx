"""Checks the job rules of the workflows in .github/workflows.

Every job that runs steps, in every workflow, sets `timeout-minutes`, so a
hung step stops long before GitHub's 6-hour default. In ci.yml, each job that
downloads the `fx-linux-x86_64` build runs on the same runner image as the
`build` job that makes it, because that fx links the image's glibc.
"""

from __future__ import annotations

import fnmatch
import re
import time
import unittest

from scripts import zig_text
from scripts.tests.workflow_text import WORKFLOWS, has_line, header_line, key_value, workflow_files, workflow_job_span, workflow_jobs

CI = WORKFLOWS / "ci.yml"
MACOS = WORKFLOWS / "macos.yml"
BUILD_ZIG = WORKFLOWS.parents[1] / "build.zig"


def job_key(job: str, key: str) -> str | None:
    """The value of the job's own `key:` line, read with key_value, so a
    comment is never part of it and `key: # note` is empty. A `#` glued to
    the value is part of it, as YAML reads it."""
    return key_value(job, "    ", key)


FX_BUILD = "fx-linux-x86_64"

# The jobs that run the checks and model checks that need no fx binary.
CHECK_JOBS = ("checks", "checks-recovery-model", "checks-recovery-driver", "checks-models")


def downloads_fx_build(job: str) -> bool:
    """Whether a step of `job` names the fx build, as an artifact name or a
    download pattern, quoted or not, with or without a trailing comment."""
    for key, value in re.findall(r"(?m)^[ \t]+(name|pattern):[ \t]*(.+?)[ \t]*$", job):
        value = re.sub(r"[ \t]+#.*$", "", value).strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
            value = value[1:-1]
        if (key == "name" and value == FX_BUILD) or (key == "pattern" and fnmatch.fnmatchcase(FX_BUILD, value)):
            return True
    return False


def problems(workflow: str) -> list[str]:
    found = [f"{name} has no timeout-minutes" for name in unlimited_jobs(workflow)]
    all_jobs = workflow_jobs(workflow)
    build_image = job_key(all_jobs["build"], "runs-on")
    for name, job in all_jobs.items():
        if name != "build" and downloads_fx_build(job):
            image = job_key(job, "runs-on")
            if image != build_image:
                found.append(f"{name} downloads fx-linux-x86_64 on {image}, not on build's {build_image}")
    return found


def unlimited_jobs(workflow: str) -> list[str]:
    """Every job of `workflow` that runs steps and has no time limit. A job
    that calls a reusable workflow takes no `timeout-minutes`; its own
    workflow's jobs carry the limits."""
    found = []
    for name, job in workflow_jobs(workflow).items():
        if job_key(job, "uses") is not None:
            continue
        limit = job_key(job, "timeout-minutes")
        # isdigit() alone also accepts digits such as "²" or "١٠".
        if limit is None or not (limit.isascii() and limit.isdigit()) or int(limit) < 1:
            found.append(name)
    return found


# A `drivers` block outside `jobs:` with every line the drivers tests change,
# so a lookup that does not stay inside `jobs:` changes it instead.
DECOY_DRIVERS = (
    "  drivers:\n"
    "    runs-on: ubuntu-24.04\n"
    "    timeout-minutes: 5\n"
    "    steps:\n"
    "      - uses: actions/download-artifact@v4\n"
    "        with:\n"
    "          name: fx-linux-x86_64\n"
)


def with_decoy_drivers(workflow: str) -> dict[str, str]:
    """`workflow` as it is, with a decoy `drivers` block under a top-level key
    before `jobs:`, and with one after `jobs:`."""
    jobs = header_line("", "jobs").search(workflow)
    assert jobs is not None
    return {
        "as is": workflow,
        "decoy before jobs": workflow[: jobs.start()] + "decoy:\n" + DECOY_DRIVERS + workflow[jobs.start() :],
        "decoy after jobs": workflow + "decoy:\n" + DECOY_DRIVERS,
    }


class CiJobLimitTests(unittest.TestCase):
    def test_every_job_has_a_time_limit_and_the_fx_build_its_image(self) -> None:
        self.assertEqual([], problems(CI.read_text(encoding="utf-8")))

    def test_a_job_without_a_time_limit_is_found(self) -> None:
        for case, workflow in with_decoy_drivers(CI.read_text(encoding="utf-8")).items():
            with self.subTest(case):
                start, end = workflow_job_span(workflow, "drivers")
                limit = re.compile(r"(?m)^    timeout-minutes: [0-9]+\n")
                found = limit.search(workflow, start, end)
                self.assertIsNotNone(found)
                broken = workflow[: found.start()] + workflow[found.end() :]
                self.assertIn("drivers has no timeout-minutes", problems(broken))

    def test_an_fx_download_on_another_image_is_found(self) -> None:
        for case, workflow in with_decoy_drivers(CI.read_text(encoding="utf-8")).items():
            with self.subTest(case):
                start, end = workflow_job_span(workflow, "drivers")
                image = workflow.index("runs-on: ubuntu-24.04", start, end)
                broken = workflow[:image] + "runs-on: ubuntu-latest" + workflow[image + len("runs-on: ubuntu-24.04") :]
                self.assertIn("drivers downloads fx-linux-x86_64 on ubuntu-latest, not on build's ubuntu-24.04", problems(broken))

    def test_an_fx_download_written_another_way_is_found(self) -> None:
        line = "          name: fx-linux-x86_64\n"
        for case, workflow in with_decoy_drivers(CI.read_text(encoding="utf-8")).items():
            start, end = workflow_job_span(workflow, "drivers")
            image = workflow.index("runs-on: ubuntu-24.04", start, end)
            moved = workflow[:image] + "runs-on: ubuntu-latest" + workflow[image + len("runs-on: ubuntu-24.04") :]
            name = moved.index(line, *workflow_job_span(moved, "drivers"))
            for written in (
                '          name: "fx-linux-x86_64"\n',
                "          name: 'fx-linux-x86_64'\n",
                "          name: fx-linux-x86_64  # the shared build\n",
                "          pattern: fx-linux-*\n",
            ):
                with self.subTest(case=case, written=written.strip()):
                    broken = moved[:name] + written + moved[name + len(line) :]
                    self.assertIn("drivers downloads fx-linux-x86_64 on ubuntu-latest, not on build's ubuntu-24.04", problems(broken))

    def test_every_job_in_every_workflow_has_a_time_limit(self) -> None:
        self.assertGreater(len(workflow_files()), 10)
        for path in workflow_files():
            with self.subTest(path.name):
                self.assertEqual([], unlimited_jobs(path.read_text(encoding="utf-8")))

    def test_a_limit_that_is_not_a_positive_whole_number_is_found(self) -> None:
        # The deep review of #6161: `30#note`, which YAML reads as the string
        # "30#note", read as 30.
        for limit in ("0", "-5", "1.5", "ten", "²", "١٠", "30#note"):
            with self.subTest(limit=limit):
                workflow = f"on: push\njobs:\n  a:\n    runs-on: ubuntu-24.04\n    timeout-minutes: {limit}\n    steps: []\n"
                self.assertEqual(["a"], unlimited_jobs(workflow))

    def test_a_job_header_with_a_glued_hash_does_not_join_the_job_above(self) -> None:
        # The gate of #6193: `  lint-scripts:#note` joined the job above, so
        # that job's limit stood in for the one removed from lint-scripts.
        ci = CI.read_text(encoding="utf-8")
        start, end = workflow_job_span(ci, "lint-scripts")
        job = ci[start:end]
        self.assertTrue(has_line(job, "timeout-minutes: 10", "    "))
        broken = ci[:start].replace("\n  lint-scripts:\n", "\n  lint-scripts:#note\n") + job.replace("    timeout-minutes: 10\n", "", 1) + ci[end:]
        self.assertIn("\n  lint-scripts:#note\n", broken)
        with self.assertRaisesRegex(AssertionError, "no job header"):
            unlimited_jobs(broken)

    def test_a_limit_with_a_comment_after_whitespace_is_read(self) -> None:
        for line in ("timeout-minutes: 30 # note", "timeout-minutes: 30\t#note", "timeout-minutes: 30  "):
            with self.subTest(line=line):
                workflow = f"on: push\njobs:\n  a:\n    runs-on: ubuntu-24.04\n    {line}\n    steps: []\n"
                self.assertEqual([], unlimited_jobs(workflow))

    def test_the_job_key_reader_reads_no_comment_or_space_as_a_value(self) -> None:
        # The deep review of #6760: `    runs-on: # note` read as the image
        # "# note", and `    runs-on:   ` as " ". YAML reads no value there.
        for line in ("    runs-on: # note", "    runs-on:   ", "    runs-on:"):
            with self.subTest(line=line):
                self.assertEqual("", job_key(f"{line}\n    steps: []\n", "runs-on"))
        self.assertEqual("ubuntu-24.04", job_key("    runs-on:\tubuntu-24.04\t# tab\n", "runs-on"))
        self.assertIsNone(job_key("    steps:\n      - runs-on: x\n", "runs-on"))

    def test_a_top_level_key_after_jobs_ends_the_last_job(self) -> None:
        workflow = "on: push\njobs:\n  a:\n    runs-on: ubuntu-24.04\n    steps: []\nother:\n    timeout-minutes: 5\n"
        self.assertEqual(["a"], unlimited_jobs(workflow))

    def test_a_workflow_with_no_job_read_fails(self) -> None:
        for workflow in (
            "on: push\njobs:\n    a:\n        runs-on: ubuntu-24.04\n        steps: []\n",
            "on: push\n",
        ):
            with self.subTest(workflow=workflow):
                with self.assertRaises(AssertionError):
                    unlimited_jobs(workflow)

    def test_the_time_limit_rule_lives_in_one_place(self) -> None:
        # problems() takes its time limits from unlimited_jobs(), so a check
        # of its own cannot come back with another rule: it would let a "²"
        # limit raise, or flag a reusable workflow call.
        workflow = (
            "on:\n  pull_request:\njobs:\n"
            "  build:\n    runs-on: ubuntu-24.04\n    timeout-minutes: 30\n    steps:\n      - run: make\n"
            "  odd:\n    runs-on: ubuntu-24.04\n    timeout-minutes: \u00b2\n    steps:\n      - run: make\n"
            "  call:\n    uses: ./.github/workflows/other.yml\n"
        )
        self.assertEqual(["odd"], unlimited_jobs(workflow))
        self.assertEqual(["odd has no timeout-minutes"], problems(workflow))

    def test_a_reusable_workflow_call_needs_no_time_limit(self) -> None:
        workflow = "on: push\njobs:\n  gate:\n    uses: ./.github/workflows/ci.yml\n  run:\n    runs-on: ubuntu-24.04\n    steps: []\n"
        self.assertEqual(["run"], unlimited_jobs(workflow))

    def test_reading_a_job_for_the_fx_build_is_linear_on_blank_lines(self) -> None:
        # An indent that may cross lines retries every later blank line from
        # each line start, which is quadratic: seconds at this size.
        job = "    steps:\n" + " \n" * 40_000 + "      - uses: actions/download-artifact@v4\n        with:\n          name: fx-linux-x86_64\n"
        start = time.perf_counter()
        self.assertTrue(downloads_fx_build(job))
        elapsed = time.perf_counter() - start
        self.assertLess(elapsed, 2.0, f"took {elapsed:.2f} s")

    def test_build_and_test_requires_every_check_job(self) -> None:
        # The checks and model checks that need no fx binary run in these
        # jobs side by side, and a failure in any of them fails Build & Test.
        jobs = workflow_jobs(CI.read_text(encoding="utf-8"))
        gate = jobs["zig"]
        self.assertEqual("Build & Test", job_key(gate, "name"))
        needs = [name.strip() for name in job_key(gate, "needs").strip("[]").split(",")]
        for name in CHECK_JOBS:
            self.assertIn(name, jobs)
            self.assertIn(name, needs)
        counted = re.search(r"jq -e 'length == (\d+) and all\(\.\[\]; \. == \"success\"\)'", gate)
        self.assertIsNotNone(counted)
        self.assertEqual(len(needs), int(counted.group(1)))

    def test_build_and_test_requires_the_macos_compile_of_every_unit_test(self) -> None:
        # A pull request that the macOS detector skips still compiles its
        # macOS code, on Linux, with the optimize mode the macOS unit tests use.
        jobs = workflow_jobs(CI.read_text(encoding="utf-8"))
        needs = [name.strip() for name in job_key(jobs["zig"], "needs").strip("[]").split(",")]
        self.assertIn("macos-compile", needs)
        job = jobs["macos-compile"]
        self.assertEqual("ubuntu-latest", job_key(job, "runs-on"))
        # It runs on every pull request and push; only the dev gate leaves it out.
        self.assertEqual(["${{ !inputs.dev_gate }}"], re.findall(r"(?m)^\s+if:[ \t]+(.+?)[ \t]*$", job))
        self.assertIsNone(re.search(r"continue-on-error", job))
        self.assertTrue(has_line(job, "target: [aarch64-macos, x86_64-macos]"))
        self.assertTrue(has_line(job, "TARGET: ${{ matrix.target }}"))
        imports = "python3 -m scripts.unit_test_shards imports > src/unit_test_files.zig"
        self.assertTrue(has_line(job, imports))
        self.assertTrue(has_line(job, 'zig build test-compile -Dtarget="$TARGET" -Doptimize=ReleaseSafe --summary all'))
        unit = workflow_jobs(MACOS.read_text(encoding="utf-8"))["unit"]
        self.assertTrue(has_line(unit, imports))
        self.assertIn("-Doptimize=ReleaseSafe", unit)
        # The step compiles a twin of every binary that `zig build test` runs.
        build = zig_text.read(BUILD_ZIG)
        self.assertTrue(has_line(build, "addTestCompileStep(b, exe, test_step);"))
        self.assertEqual(1, build.count('b.step("test-compile",'))

    def test_the_build_job_still_makes_the_fx_build(self) -> None:
        build = workflow_jobs(CI.read_text(encoding="utf-8"))["build"]
        self.assertRegex(build, r"(?m)^[ \t]+name: fx-linux-x86_64[ \t]*$")
        self.assertEqual("ubuntu-24.04", job_key(build, "runs-on"))


if __name__ == "__main__":
    unittest.main()
