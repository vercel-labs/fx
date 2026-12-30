"""Checks the verdict table of every tests/tla check script that uses tlc_verdicts.

tests/tla/lib/tlc.sh reads one check per row: <Spec> <config> <expect> [flags].
A row with fewer fields, or one that names a spec or config with no file,
fails only when someone runs that script with no arguments, which CI does not
do for most models. This test reads each table without running TLC.
"""

from __future__ import annotations

import os
import pathlib
import re
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
TLA = ROOT / "tests" / "tla"

TABLE_START = re.compile(r"""^tlc_verdicts\b.*<<-?\s*(['"]?)(\w+)\1""")
WORK_DIR = re.compile(r"""^CDPATH='' cd -- "\$\(dirname -- "\$0"\)/([^"]*)"$""", re.MULTILINE)


def verdict_rows(script: pathlib.Path) -> list[tuple[int, list[str]]]:
    """Returns each table row's line number and fields, without blank and # lines."""
    rows: list[tuple[int, list[str]]] = []
    lines = script.read_text().splitlines()
    index = 0
    while index < len(lines):
        start = TABLE_START.match(lines[index])
        index += 1
        if not start:
            continue
        end_tag = start.group(2)
        while index < len(lines) and lines[index] != end_tag:
            fields = lines[index].split()
            if fields and not fields[0].startswith("#"):
                rows.append((index + 1, fields))
            index += 1
        index += 1
    return rows


def work_dir(script: pathlib.Path) -> pathlib.Path:
    """Returns the folder the script runs TLC from, as its cd line names it."""
    found = WORK_DIR.search(script.read_text())
    if found is None:
        raise AssertionError(f"{script.relative_to(ROOT)} has no cd to its own folder")
    return (script.parent / found.group(1)).resolve()


def table_scripts() -> list[pathlib.Path]:
    return sorted(path for path in TLA.rglob("*.sh") if path.parent.name != "lib" and verdict_rows(path))


class TlaVerdictTablesTest(unittest.TestCase):
    def test_the_tables_are_found(self) -> None:
        scripts = table_scripts()
        self.assertIn(TLA / "session" / "check.sh", scripts)
        self.assertGreater(len(verdict_rows(TLA / "session" / "check.sh")), 100)

    def test_every_row_names_a_spec_a_config_and_a_verdict(self) -> None:
        for script in table_scripts():
            folder = work_dir(script)
            for line, fields in verdict_rows(script):
                where = f"{script.relative_to(ROOT)}:{line}: {' '.join(fields)}"
                with self.subTest(row=where):
                    self.assertGreaterEqual(len(fields), 3, f"{where}: want <Spec> <config> <expect>")
                    spec, config = fields[0], fields[1]
                    self.assertTrue((folder / f"{spec}.tla").is_file(), f"{where}: no {spec}.tla")
                    self.assertTrue((folder / f"{config}.cfg").is_file(), f"{where}: no {config}.cfg")


class TlcDefaultWorkersTest(unittest.TestCase):
    def _default_workers(self, cfg_text: str, expect: str) -> str:
        tlc_sh = TLA / "lib" / "tlc.sh"
        with tempfile.TemporaryDirectory() as tmp:
            cfg = pathlib.Path(tmp) / "test.cfg"
            cfg.write_text(cfg_text, encoding="utf-8")
            result = subprocess.run(
                ["sh", "-eu", "-c", '. "$1"; tlc_default_workers "$2" "$3"', "_", str(tlc_sh), str(cfg), expect],
                check=True,
                capture_output=True,
                text=True,
            )
            return result.stdout.strip()

    def test_line_comment_with_open_block_marker_does_not_hide_later_invariants(self) -> None:
        cfg = (
            "INIT Init\n"
            "NEXT Next\n"
            "\\* note (* not a block comment\n"
            "INVARIANT Inv1\n"
            "INVARIANT Inv2\n"
        )
        self.assertEqual(self._default_workers(cfg, "Inv1"), "1")

    def test_block_comment_with_line_comment_marker_still_closes_before_invariant(self) -> None:
        cfg = (
            "INIT Init\n"
            "NEXT Next\n"
            "INVARIANT Inv1\n"
            "(* note \\* still inside block *) INVARIANT Inv2\n"
        )
        self.assertEqual(self._default_workers(cfg, "Inv1"), "1")

    def test_block_and_line_comments_do_not_force_single_worker(self) -> None:
        cfg = (
            "INIT Init\n"
            "NEXT Next\n"
            "(* INVARIANT IgnoredBlock1\n"
            "   IgnoredBlock2 *)\n"
            "INVARIANT (* inline *) TypeOK \\* INVARIANT IgnoredLine\n"
            "INVARIANT Inv1\n"
        )
        self.assertEqual(self._default_workers(cfg, "Inv1"), "auto")

    def test_single_vs_multi_and_special_verdicts(self) -> None:
        single_with_typeok = "INIT Init\nNEXT Next\nINVARIANT TypeOK\nINVARIANT Inv1\n"
        self.assertEqual(self._default_workers(single_with_typeok, "Inv1"), "auto")
        self.assertEqual(self._default_workers(single_with_typeok, "TypeOK"), "1")
        self.assertEqual(self._default_workers(single_with_typeok, "deadlock"), "1")
        self.assertEqual(self._default_workers(single_with_typeok, "temporal"), "auto")
        self.assertEqual(self._default_workers(single_with_typeok, "-"), "auto")
        self.assertEqual(self._default_workers("INIT Init\nNEXT Next\n", "deadlock"), "auto")


class TlcVerdictsLoggingTest(unittest.TestCase):
    FAKE_JAVA = (
        "#!/bin/sh\n"
        '[ "$1" = -version ] && exit 0\n'
        'cat "$FAKE_TLC_LOG"\n'
        'exit "${FAKE_TLC_CODE:-0}"\n'
    )

    def _run(
        self,
        table: str,
        tlc_output: str,
        *,
        code: int = 0,
        fx_tla_out: pathlib.Path | None = None,
    ) -> tuple[subprocess.CompletedProcess[str], pathlib.Path]:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = pathlib.Path(tmp.name)
        java_home = root / "jdk"
        (java_home / "bin").mkdir(parents=True)
        java = java_home / "bin" / "java"
        java.write_text(self.FAKE_JAVA, encoding="utf-8")
        java.chmod(0o755)
        jar = root / "tla2tools.jar"
        jar.write_text("", encoding="utf-8")
        log_src = root / "fake.log"
        log_src.write_text(tlc_output, encoding="utf-8")
        spec_dir = root / "area"
        spec_dir.mkdir()
        (spec_dir / "Spec.cfg").write_text("INIT Init\nNEXT Next\n", encoding="utf-8")
        tmpdir = root / "tmp"
        tmpdir.mkdir()
        env = {
            **os.environ,
            "JAVA_HOME": str(java_home),
            "TLA2TOOLS_JAR": str(jar),
            "FAKE_TLC_LOG": str(log_src),
            "FAKE_TLC_CODE": str(code),
            "TMPDIR": str(tmpdir),
        }
        env.pop("FX_TLA_OUT", None)
        if fx_tla_out is not None:
            env["FX_TLA_OUT"] = str(fx_tla_out)
        proc = subprocess.run(
            ["sh", "-eu", "-c", '. "$1"; tlc_verdicts', "_", str(TLA / "lib" / "tlc.sh")],
            cwd=spec_dir,
            env=env,
            input=table,
            capture_output=True,
            text=True,
        )
        return proc, root

    def test_fx_tla_out_creates_parent_and_stores_private_log_dir(self) -> None:
        out_tmp = tempfile.TemporaryDirectory()
        self.addCleanup(out_tmp.cleanup)
        nested = pathlib.Path(out_tmp.name) / "nested" / "logs"
        proc, _ = self._run(
            "Spec Spec -\n",
            "Model checking completed. No error has been found.\n",
            fx_tla_out=nested,
        )
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        first = proc.stdout.splitlines()[0]
        self.assertTrue(first.startswith("logs: "), first)
        log_dir = pathlib.Path(first.removeprefix("logs: "))
        self.assertEqual(log_dir.parent.resolve(), nested.resolve())
        self.assertTrue((log_dir / "Spec.log").is_file())

    def test_unexpected_failure_prints_last_200_lines_only(self) -> None:
        body = "".join(f"tlc-line-{i}\n" for i in range(1, 251))
        proc, _ = self._run("Spec Spec -\n", body, code=12)
        self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
        self.assertIn("FAIL  Spec: expected -, TLC exited 12", proc.stdout)
        self.assertIn("tlc-line-51\n", proc.stdout)
        self.assertIn("tlc-line-250\n", proc.stdout)
        self.assertNotIn("tlc-line-50\n", proc.stdout)

    def test_expected_violation_does_not_dump_log_and_missed_violation_does(self) -> None:
        expected_hit, _ = self._run(
            "Spec Spec MyInv\n",
            "Error: Invariant MyInv is violated.\nexpected-trace-marker\n",
            code=12,
        )
        self.assertEqual(expected_hit.returncode, 0, expected_hit.stdout + expected_hit.stderr)
        self.assertIn("ok    Spec: MyInv violated, as required", expected_hit.stdout)
        self.assertNotIn("expected-trace-marker", expected_hit.stdout)

        expected_miss, _ = self._run(
            "Spec Spec MyInv\n",
            "Model checking completed. No error has been found.\nmissed-violation-marker\n",
            code=0,
        )
        self.assertEqual(expected_miss.returncode, 1, expected_miss.stdout + expected_miss.stderr)
        self.assertIn("FAIL  Spec: expected MyInv, TLC exited 0", expected_miss.stdout)
        self.assertIn("missed-violation-marker", expected_miss.stdout)

    def test_unexpected_failure_with_empty_log_still_reports_fail(self) -> None:
        proc, _ = self._run("Spec Spec -\n", "", code=1)
        self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
        self.assertIn("FAIL  Spec: expected -, TLC exited 1", proc.stdout)


if __name__ == "__main__":
    unittest.main()
