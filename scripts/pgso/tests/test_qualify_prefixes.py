from __future__ import annotations

import pathlib
import unittest

from scripts.pgso.qualify import BENCHMARK_PLANS, BenchmarkPlan

SRC = pathlib.Path(__file__).resolve().parents[3] / "src"


def prefixes_naming_no_source(
    plans: tuple[BenchmarkPlan, ...], src: pathlib.Path
) -> list[str]:
    """Each plan's function prefixes that name no Zig file or folder under `src`.

    Zig names a function in fx by its file's path from `src/`, so
    `core.output.diff.` names `src/core/output/diff.zig`, and `ui.transcript.`
    names the folder `src/ui/transcript/`. A prefix that names neither matches
    no symbol, and its plan carries no profile counts for that code.
    """
    missing = []
    for plan in plans:
        for prefix in plan.function_prefixes:
            path = src.joinpath(*prefix.removesuffix(".").split("."))
            if not (path.with_name(path.name + ".zig").is_file() or path.is_dir()):
                missing.append(f"{plan.selector}: {prefix}")
    return missing


class QualifyPrefixTests(unittest.TestCase):
    def test_each_function_prefix_names_a_source_file_or_folder(self) -> None:
        self.assertEqual([], prefixes_naming_no_source(BENCHMARK_PLANS, SRC))

    def test_a_prefix_whose_file_moved_is_reported(self) -> None:
        plan = BenchmarkPlan(
            selector="moved",
            profile_module="moved-bench",
            function_prefixes=("core.output.diff.", "core.output.no_such_file."),
            training_argvs=(),
            workloads=(),
        )
        self.assertEqual(
            ["moved: core.output.no_such_file."],
            prefixes_naming_no_source((plan,), SRC),
        )


if __name__ == "__main__":
    unittest.main()
