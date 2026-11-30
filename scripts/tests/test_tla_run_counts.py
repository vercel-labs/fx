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


ROLLOUT = load_runner("tests/tla/session_manager/rollout/run.py")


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
