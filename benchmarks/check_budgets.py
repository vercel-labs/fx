#!/usr/bin/env python3
"""Enforce raw per-command wall-clock latency budgets against hyperfine results."""

import argparse
import glob
import json
import os
import platform
import subprocess
import sys

LINUX_BUDGETS = {
    "fx (startup)": 0.002,
    "fx help": 0.002,
    "fx status --json": 0.002,
    "fx background --json": 0.002,
    "fx sessions --json": 0.002,
}
DEFAULT_LINUX_BUDGET = 0.002
REMEASURE_TIMEOUT_S = 120


def command_budget(system_name, command):
    if system_name != "Linux":
        return None
    return LINUX_BUDGETS.get(command, DEFAULT_LINUX_BUDGET)


def within_budget(mean, budget):
    return mean <= budget


def _format_row(tag, name, result, suffix):
    ms = result["mean"] * 1000
    median_ms = result["median"] * 1000
    min_ms = result["min"] * 1000
    return (
        f"  {tag}  {name:<25} mean={ms:>5.1f}ms  median={median_ms:>5.1f}ms  "
        f"min={min_ms:>5.1f}ms  ({suffix})"
    )


def make_hyperfine_remeasurer(manifest):
    runs = str(manifest["runs"])
    warmup = str(manifest["warmup"])
    hyperfine_bin = manifest.get("hyperfine", "hyperfine")
    commands = manifest.get("commands", {})

    def remeasure(name, result_file):
        spec = commands.get(name)
        if spec is None:
            raise KeyError(f"no re-measure command configured for {name!r}")
        env = os.environ.copy()
        for key, value in spec.get("env", {}).items():
            env[key] = str(value)
        argv = [
            hyperfine_bin,
            "-N",
            "--runs",
            runs,
            "--warmup",
            warmup,
            "--export-json",
            str(result_file),
            "--command-name",
            name,
            spec["cmd"],
        ]
        subprocess.run(argv, env=env, check=True, timeout=REMEASURE_TIMEOUT_S)
        with open(result_file, encoding="utf-8") as file:
            return json.load(file)["results"][0]

    return remeasure


def check_results(result_files, system_name, remeasure=None):
    filtered_files = [
        result_file
        for result_file in result_files
        if os.path.basename(result_file) != "summary.json"
    ]
    if not filtered_files:
        print("No benchmark result files found after excluding summary.json")
        return False

    failed = False
    for result_file in filtered_files:
        with open(result_file, encoding="utf-8") as file:
            data = json.load(file)
        result = data["results"][0]
        name = result["command"]
        if name == "process baseline":
            print(
                f"  BASE  {name:<25} median={result['median'] * 1000:>5.1f}ms  "
                f"min={result['min'] * 1000:>5.1f}ms  mean={result['mean'] * 1000:>5.1f}ms"
            )
            continue
        mean = result["mean"]
        budget = command_budget(system_name, name)
        if budget is None:
            print(_format_row("INFO", name, result, "Linux budget: 2ms"))
            continue
        limit_ms = budget * 1000
        first_recorded = data.get("first_measurement")
        if within_budget(mean, budget):
            if first_recorded is not None:
                first_ms = first_recorded["mean"] * 1000
                suffix = f"limit: {limit_ms:.0f}ms; passed on 2nd measurement, 1st was {first_ms:.1f}ms"
            else:
                suffix = f"limit: {limit_ms:.0f}ms"
            print(_format_row("PASS", name, result, suffix))
            continue

        if remeasure is None:
            print(_format_row("FAIL", name, result, f"limit: {limit_ms:.0f}ms"))
            failed = True
            continue

        first_ms = mean * 1000
        print(_format_row("WARN", name, result, f"limit: {limit_ms:.0f}ms; re-measuring once"))
        try:
            second = remeasure(name, result_file)
        except (subprocess.SubprocessError, OSError, KeyError, ValueError, RuntimeError) as error:
            print(f"  FAIL  {name:<25} re-measurement failed: {error}")
            failed = True
            continue

        updated = {"results": [second], "first_measurement": result}
        with open(result_file, "w", encoding="utf-8") as file:
            json.dump(updated, file, indent=2)
            file.write("\n")

        if within_budget(second["mean"], budget):
            suffix = f"limit: {limit_ms:.0f}ms; passed on 2nd measurement, 1st was {first_ms:.1f}ms"
            print(_format_row("PASS", name, second, suffix))
        else:
            suffix = f"limit: {limit_ms:.0f}ms; failed both measurements, 1st was {first_ms:.1f}ms"
            print(_format_row("FAIL", name, second, suffix))
            failed = True
    return not failed


def parse_args(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--remeasure-manifest",
        default=os.environ.get("FX_BENCH_REMEASURE_MANIFEST"),
        help="JSON manifest with hyperfine runs/warmup and per-command specs for one re-measurement on budget breach",
    )
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)
    system_name = platform.system()
    result_files = sorted(
        glob.glob(
            os.environ.get(
                "FX_BENCH_RESULTS_GLOB",
                "benchmarks/results/*.json",
            )
        )
    )
    remeasure = None
    if args.remeasure_manifest:
        with open(args.remeasure_manifest, encoding="utf-8") as file:
            manifest = json.load(file)
        remeasure = make_hyperfine_remeasurer(manifest)

    if check_results(result_files, system_name, remeasure=remeasure):
        if system_name != "Linux":
            print(
                f"\nLinux 2ms budget not evaluated on {system_name}; "
                "raw local means are informational"
            )
            return 0
        print("\nAll commands within budget")
        return 0
    print("\nLatency budget exceeded")
    return 1


if __name__ == "__main__":
    sys.exit(main())
