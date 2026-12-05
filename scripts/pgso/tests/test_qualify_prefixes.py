from __future__ import annotations

import pathlib
import unittest

from scripts.pgso.qualify import BENCHMARK_PLANS, BenchmarkPlan

SRC = pathlib.Path(__file__).resolve().parents[3] / "src"
# The root folders of the named modules that `build.zig` adds to fx, from `src/`.
NAMED_MODULE_ROOTS = ("core/shared",)


def prefixes_naming_no_source(
    plans: tuple[BenchmarkPlan, ...], src: pathlib.Path
) -> list[str]:
    """Each plan's function prefixes that name no Zig file or folder under `src`.

    Zig names a function in fx by its file's path from `src/`, so
    `core.output.output_contracts.` names `src/core/output/output_contracts.zig`,
    and `ui.transcript.` names the folder `src/ui/transcript/`. A function in a
    named module is named from the module's root folder instead, so `diff.`
    names `src/core/shared/diff.zig`. A prefix that names none of these matches
    no symbol, and its plan carries no profile counts for that code.
    """
    roots = (src, *(src / folder for folder in NAMED_MODULE_ROOTS))
    missing = []
    for plan in plans:
        for prefix in plan.function_prefixes:
            parts = prefix.removesuffix(".").split(".")
            if not any(names_source(root.joinpath(*parts)) for root in roots):
                missing.append(f"{plan.selector}: {prefix}")
    return missing


def names_source(path: pathlib.Path) -> bool:
    return path.with_name(path.name + ".zig").is_file() or path.is_dir()


class QualifyPrefixTests(unittest.TestCase):
    def test_each_function_prefix_names_a_source_file_or_folder(self) -> None:
        self.assertEqual([], prefixes_naming_no_source(BENCHMARK_PLANS, SRC))

    def test_a_prefix_whose_file_moved_is_reported(self) -> None:
        plan = BenchmarkPlan(
            selector="moved",
            profile_module="moved-bench",
            function_prefixes=(
                "core.output.output_contracts.",
                "diff.",
                "core.output.diff.",
                "core.output.no_such_file.",
            ),
            training_argvs=(),
            workloads=(),
        )
        self.assertEqual(
            ["moved: core.output.diff.", "moved: core.output.no_such_file."],
            prefixes_naming_no_source((plan,), SRC),
        )


if __name__ == "__main__":
    unittest.main()
