#!/usr/bin/env python3
"""Enforce raw per-command wall-clock latency budgets against hyperfine results."""

import glob
import json
import math
import os
import platform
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


def _is_finite_number(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def _validate_result_entry(entry, require_command=True):
    if not isinstance(entry, dict):
        raise ValueError("hyperfine result entry must be a JSON object")
    if require_command:
        command = entry.get("command")
        if not isinstance(command, str) or not command:
            raise ValueError("hyperfine result entry is missing a string 'command'")
    for field in ("mean", "median", "min"):
        if not _is_finite_number(entry.get(field)):
            raise ValueError(f"hyperfine result entry has non-numeric {field!r}")
    return entry


def _extract_hyperfine_result(data, require_command=True):
    if not isinstance(data, dict):
        raise ValueError("hyperfine JSON root must be an object")
    results = data.get("results")
    if not isinstance(results, list) or not results:
        raise ValueError("hyperfine JSON 'results' must be a non-empty list")
    return _validate_result_entry(results[0], require_command=require_command)


def _format_ms(seconds, budget=None, width=0):
    ms = seconds * 1000
    decimals = 3
    if budget is not None and seconds > budget:
        limit_ms = budget * 1000
        while decimals < 6 and f"{ms:.{decimals}f}" == f"{limit_ms:.{decimals}f}":
            decimals += 1
    text = f"{ms:.{decimals}f}"
    if width > 0:
        text = f"{text:>{width}}"
    return f"{text}ms"


def _format_row(tag, name, result, suffix, budget=None):
    mean_str = _format_ms(result["mean"], budget=budget, width=6)
    median_str = _format_ms(result["median"], width=6)
    min_str = _format_ms(result["min"], width=6)
    return (
        f"  {tag}  {name:<25} mean={mean_str}  median={median_str}  "
        f"min={min_str}  ({suffix})"
    )


def _recorded_first_mean(data):
    first = data.get("first_measurement")
    if isinstance(first, dict) and _is_finite_number(first.get("mean")):
        return first["mean"]
    return None


def _atomic_write_json(path, payload):
    import tempfile

    target = os.path.abspath(path)
    parent = os.path.dirname(target)
    tmp_path = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w",
            encoding="utf-8",
            dir=parent,
            prefix=".tmp-budget-",
            suffix=".json",
            delete=False,
        ) as tmp_file:
            tmp_path = tmp_file.name
            json.dump(payload, tmp_file, indent=2)
            tmp_file.write("\n")
        os.replace(tmp_path, target)
        tmp_path = None
    finally:
        if tmp_path is not None:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass


def build_startup_manifest(runs, warmup, fx_bin, general_home, session_home):
    return {
        "runs": int(runs),
        "warmup": int(warmup),
        "commands": {
            "fx (startup)": {"cmd": fx_bin, "env": {"HOME": general_home, "FX_BENCH": "1"}},
            "fx help": {"cmd": f"{fx_bin} help", "env": {"HOME": general_home}},
            "fx status --json": {"cmd": f"{fx_bin} status --json", "env": {"HOME": general_home}},
            "fx sessions --json": {"cmd": f"{fx_bin} sessions --json", "env": {"HOME": session_home}},
        },
    }


def make_hyperfine_remeasurer(manifest):
    runs = str(manifest["runs"])
    warmup = str(manifest["warmup"])
    hyperfine_bin = manifest.get("hyperfine", "hyperfine")
    commands = manifest.get("commands", {})

    def remeasure(name, _result_file):
        import subprocess
        import tempfile

        spec = commands.get(name)
        if spec is None:
            raise KeyError(f"no re-measure command configured for {name!r}")
        env = os.environ.copy()
        for key, value in spec.get("env", {}).items():
            env[key] = str(value)
        with tempfile.TemporaryDirectory(prefix="fx-bench-remeasure-") as tmp_dir:
            export_path = os.path.join(tmp_dir, "second.json")
            argv = [
                hyperfine_bin,
                "-N",
                "--runs",
                runs,
                "--warmup",
                warmup,
                "--export-json",
                export_path,
                "--command-name",
                name,
                spec["cmd"],
            ]
            subprocess.run(argv, env=env, check=True, timeout=REMEASURE_TIMEOUT_S)
            with open(export_path, encoding="utf-8") as file:
                data = json.load(file)
            return _extract_hyperfine_result(data, require_command=False)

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
        try:
            with open(result_file, encoding="utf-8") as file:
                data = json.load(file)
            result = _extract_hyperfine_result(data, require_command=True)
        except (OSError, ValueError, KeyError, IndexError, TypeError) as error:
            print(f"  FAIL  {os.path.basename(result_file):<25} invalid benchmark result: {error}")
            failed = True
            continue

        name = result["command"]
        if name == "process baseline":
            print(
                f"  BASE  {name:<25} median={_format_ms(result['median'], width=6)}  "
                f"min={_format_ms(result['min'], width=6)}  mean={_format_ms(result['mean'], width=6)}"
            )
            continue
        mean = result["mean"]
        budget = command_budget(system_name, name)
        if budget is None:
            print(_format_row("INFO", name, result, "Linux budget: 2ms"))
            continue
        limit_ms = budget * 1000
        first_recorded_mean = _recorded_first_mean(data)
        if within_budget(mean, budget):
            if first_recorded_mean is not None:
                first_str = _format_ms(first_recorded_mean, budget=budget)
                suffix = f"limit: {limit_ms:.0f}ms; passed on 2nd measurement, 1st was {first_str}"
            else:
                suffix = f"limit: {limit_ms:.0f}ms"
            print(_format_row("PASS", name, result, suffix, budget=budget))
            continue

        if remeasure is None:
            if first_recorded_mean is not None:
                first_str = _format_ms(first_recorded_mean, budget=budget)
                suffix = f"limit: {limit_ms:.0f}ms; failed both measurements, 1st was {first_str}"
            else:
                suffix = f"limit: {limit_ms:.0f}ms"
            print(_format_row("FAIL", name, result, suffix, budget=budget))
            failed = True
            continue

        first_str = _format_ms(mean, budget=budget)
        print(_format_row("WARN", name, result, f"limit: {limit_ms:.0f}ms; re-measuring once", budget=budget))
        import subprocess

        try:
            second = _validate_result_entry(remeasure(name, result_file), require_command=False)
        except (subprocess.SubprocessError, OSError, KeyError, ValueError, IndexError, TypeError, RuntimeError) as error:
            print(f"  FAIL  {name:<25} re-measurement failed: {error}")
            failed = True
            continue

        second_entry = dict(second)
        second_entry.setdefault("command", name)
        updated = {"results": [second_entry], "first_measurement": result}
        _atomic_write_json(result_file, updated)

        if within_budget(second_entry["mean"], budget):
            suffix = f"limit: {limit_ms:.0f}ms; passed on 2nd measurement, 1st was {first_str}"
            print(_format_row("PASS", name, second_entry, suffix, budget=budget))
        else:
            suffix = f"limit: {limit_ms:.0f}ms; failed both measurements, 1st was {first_str}"
            print(_format_row("FAIL", name, second_entry, suffix, budget=budget))
            failed = True
    return not failed


class _CliArgs:
    def __init__(self):
        self.remeasure_manifest = os.environ.get("FX_BENCH_REMEASURE_MANIFEST")
        self.runs = None
        self.warmup = None
        self.fx_bin = None
        self.general_home = None
        self.session_home = None


def parse_args(argv=None):
    raw = sys.argv[1:] if argv is None else list(argv)
    args = _CliArgs()
    flag_map = {
        "--remeasure-manifest": "remeasure_manifest",
        "--runs": "runs",
        "--warmup": "warmup",
        "--fx-bin": "fx_bin",
        "--general-home": "general_home",
        "--session-home": "session_home",
    }
    index = 0
    while index < len(raw):
        token = raw[index]
        if token in ("-h", "--help"):
            import argparse

            parser = argparse.ArgumentParser(description=__doc__)
            parser.add_argument(
                "--remeasure-manifest",
                default=os.environ.get("FX_BENCH_REMEASURE_MANIFEST"),
                help="JSON manifest with hyperfine runs/warmup and per-command specs for one re-measurement on budget breach",
            )
            parser.add_argument("--runs", help="hyperfine run count for startup.sh re-measurement")
            parser.add_argument("--warmup", help="hyperfine warmup count for startup.sh re-measurement")
            parser.add_argument("--fx-bin", help="fx binary path for startup.sh re-measurement")
            parser.add_argument("--general-home", help="general fixture HOME for startup.sh re-measurement")
            parser.add_argument("--session-home", help="session fixture HOME for startup.sh re-measurement")
            return parser.parse_args(raw)
        if "=" in token:
            flag, value = token.split("=", 1)
            attr = flag_map.get(flag)
            if attr is None:
                raise SystemExit(f"error: unrecognized argument: {token}")
            setattr(args, attr, value)
            index += 1
            continue
        attr = flag_map.get(token)
        if attr is None:
            raise SystemExit(f"error: unrecognized argument: {token}")
        if index + 1 >= len(raw):
            raise SystemExit(f"error: argument {token}: expected one argument")
        setattr(args, attr, raw[index + 1])
        index += 2
    return args


def _remeasurer_from_args(args):
    if args.remeasure_manifest:
        with open(args.remeasure_manifest, encoding="utf-8") as file:
            manifest = json.load(file)
        return make_hyperfine_remeasurer(manifest)
    direct = (args.runs, args.warmup, args.fx_bin, args.general_home, args.session_home)
    if any(value is not None for value in direct):
        if not all(value is not None for value in direct):
            raise SystemExit(
                "error: --runs, --warmup, --fx-bin, --general-home, and --session-home must all be provided together"
            )
        manifest = build_startup_manifest(*direct)
        return make_hyperfine_remeasurer(manifest)
    return None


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
    remeasure = _remeasurer_from_args(args)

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
