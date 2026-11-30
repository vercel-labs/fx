from __future__ import annotations

import importlib.util
import pathlib
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]


def load_runner(relative_path: str):
    path = REPO_ROOT / relative_path
    spec = importlib.util.spec_from_file_location(path.parent.name + "_" + path.stem, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


MCP = load_runner("tests/tla/mcp/run.py")
ROLLOUT = load_runner("tests/tla/session_manager/rollout/run.py")
RUNNERS = (MCP, ROLLOUT)

PASS = "Model checking completed. No error has been found."
BARE_COMMA = ", states generated, , distinct states found, , states left on queue.\n"


def summary(generated: str, distinct: str, queued: str) -> str:
    return f"{generated} states generated, {distinct} distinct states found, {queued} states left on queue.\n"


class StatisticsTests(unittest.TestCase):
    def test_the_last_summary_is_read(self) -> None:
        output = summary("100", "90", "0") + summary("1,234", "1,000", "5")
        for runner in RUNNERS:
            with self.subTest(runner=runner.__name__):
                self.assertEqual(runner.statistics(output), {"generated": 1234, "distinct": 1000, "queued": 5})

    def test_comma_counts_lose_their_commas(self) -> None:
        output = summary("1,234,567", "1,000,000", "0")
        for runner in RUNNERS:
            with self.subTest(runner=runner.__name__):
                self.assertEqual(runner.statistics(output), {"generated": 1234567, "distinct": 1000000, "queued": 0})

    def test_a_bare_comma_gives_no_counts(self) -> None:
        for runner in RUNNERS:
            with self.subTest(runner=runner.__name__):
                self.assertEqual(runner.statistics(BARE_COMMA), {})

    def test_a_bare_comma_line_before_a_real_summary_is_skipped(self) -> None:
        output = BARE_COMMA + summary("7", "5", "0")
        for runner in RUNNERS:
            with self.subTest(runner=runner.__name__):
                self.assertEqual(runner.statistics(output), {"generated": 7, "distinct": 5, "queued": 0})

    def test_a_real_zero_is_kept(self) -> None:
        output = summary("0", "0", "0") + "The depth of the complete state graph search is 1.\n"
        for runner in RUNNERS:
            with self.subTest(runner=runner.__name__):
                self.assertEqual(runner.statistics(output), {"generated": 0, "distinct": 0, "queued": 0, "depth": 1})


class ClassifyTests(unittest.TestCase):
    def test_a_check_fails_when_its_last_summary_has_queued_states(self) -> None:
        output = summary("100", "90", "0") + PASS + "\n" + summary("1,234", "1,000", "5")
        self.assertEqual(MCP.classify(0, output, "check"), "FAIL")

    def test_a_check_passes_when_its_last_summary_has_an_empty_queue(self) -> None:
        output = summary("100", "90", "5") + PASS + "\n" + summary("1,234", "1,000", "0")
        self.assertEqual(MCP.classify(0, output, "check"), "PASS")

    def test_a_simulation_with_a_comma_progress_count_is_sampled(self) -> None:
        output = (
            "Running Random Simulation with seed 1\n"
            "Progress: 1,234 states checked.\n"
            "Finished in 1s\n"
        )
        self.assertEqual(ROLLOUT.classify(0, output, "simulate"), "SAMPLED")


class RolloutSimulateTests(unittest.TestCase):
    def test_a_progress_line_needs_digits_before_its_comma(self) -> None:
        output = (
            "Running Random Simulation with seed 1\n"
            "Progress: , states checked.\n"
            "Finished in 1s\n"
        )
        self.assertEqual(ROLLOUT.classify(0, output, "simulate"), "FAIL")


if __name__ == "__main__":
    unittest.main()
