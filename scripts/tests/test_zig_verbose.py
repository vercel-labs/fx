"""Checks scripts/zig_verbose.py, the one rule for reading the commands that
`zig build --verbose` printed, which the fuzz nightly and the PGSO pipeline use
(#6047)."""

from __future__ import annotations

import random
import types
import unittest

from scripts.zig_verbose import PREFIX, commands, without_color

# Zig 0.17's prefix under CLICOLOR_FORCE, with `info` and `(verbose): ` each
# colored.
COLORED_PREFIX = "\x1b[32m\x1b[1minfo\x1b[0m\x1b[2m\x1b[1m(verbose): \x1b[0m"
COMPILE = "/opt/zig/zig build-exe -Osafe -Mroot=src/main.zig -femit-llvm-bc --listen=-"
TEST_COMMAND = "TMUX_TMPDIR=.zig-cache ./.zig-cache/o/abc/fuzz --seed=0x1f --listen=-"


class CommandsTests(unittest.TestCase):
    def test_a_command_after_part_of_a_line_of_test_output_is_read(self) -> None:
        # A test printed part of a line, and the build runner printed its next
        # command right after it. A rule that reads only a line that starts
        # with the prefix misses that command, so the fuzz nightly would say
        # that a test that started did not.
        for prefix in (PREFIX, COLORED_PREFIX):
            output = f"{prefix}{COMPILE}\npartial test output {prefix}{TEST_COMMAND}\n"
            self.assertEqual([COMPILE, TEST_COMMAND], commands(output), repr(prefix))

    def test_a_line_without_the_whole_prefix_gives_no_command(self) -> None:
        output = "info(debug): a\n(verbose): b\ninfo (verbose): c\ninfo(verbose):d\n\n"
        self.assertEqual([], commands(output))

    def test_only_the_first_prefix_on_a_line_starts_its_command(self) -> None:
        self.assertEqual([f"{PREFIX}{TEST_COMMAND}"], commands(f"{PREFIX}{PREFIX}{TEST_COMMAND}\n"))
        self.assertEqual([f"b {PREFIX}c"], commands(f"a {COLORED_PREFIX}b {COLORED_PREFIX}c"))

    def test_an_output_cut_inside_the_next_prefix_keeps_the_commands_before_it(self) -> None:
        # A round that runs out of time can end its output in the middle of
        # the next line's colored prefix. That cut line is no command, and
        # each command before it stays.
        for cut in ("\x1b", "\x1b[", "\x1b[3", "\x1b[32m\x1b[1minf", COLORED_PREFIX[: COLORED_PREFIX.index("(")]):
            self.assertEqual([COMPILE], commands(f"{COLORED_PREFIX}{COMPILE}\n{cut}"), repr(cut))

    def test_a_command_cut_inside_an_escape_still_reads(self) -> None:
        for cut in ("\x1b", "\x1b[", "\x1b[0", "\x1b[0m"):
            found = commands(f"{COLORED_PREFIX}{COMPILE}{cut}")
            self.assertEqual(1, len(found), repr(cut))
            self.assertTrue(found[0].startswith(COMPILE), repr(found))

    def test_crlf_and_cr_end_a_line_as_lf_does(self) -> None:
        for end in ("\n", "\r\n", "\r"):
            output = end.join([f"{PREFIX}{COMPILE}", "test output", f"{COLORED_PREFIX}{TEST_COMMAND}", ""])
            self.assertEqual([COMPILE, TEST_COMMAND], commands(output), repr(end))


class WithoutColorTests(unittest.TestCase):
    def test_no_color_is_one_whatever_the_environment_holds(self) -> None:
        # NO_COLOR="" counts as unset to Zig, so it must become "1" too.
        for environment in ({}, {"NO_COLOR": ""}, {"NO_COLOR": "0"}, {"CLICOLOR_FORCE": "1", "PATH": "/usr/bin"}):
            self.assertEqual({**environment, "NO_COLOR": "1"}, without_color(environment), environment)

    def test_a_read_only_mapping_stays_as_it_was(self) -> None:
        source = {"NO_COLOR": "", "CLICOLOR_FORCE": "1"}
        result = without_color(types.MappingProxyType(source))
        self.assertEqual({"NO_COLOR": "", "CLICOLOR_FORCE": "1"}, source)
        self.assertEqual({"NO_COLOR": "1", "CLICOLOR_FORCE": "1"}, result)
        result["PATH"] = "/usr/bin"
        self.assertNotIn("PATH", source)


class GeneratedOutputTests(unittest.TestCase):
    """Outputs built from pieces, with a fixed seed. Each line's text, without
    its escapes, decides its command, so a colored prefix, other escapes
    between the pieces, and other line endings give the same commands."""

    ESCAPES = ("\x1b[0m", "\x1b[32m", "\x1b[1;31m", "\x1b[2K", "\x1b[?25l", "\x1b(B", "\x1b7")
    TEXTS = ("", "test output ", "partial ", "info(debug): x ", "info (verbose): y ", "a\tb ")
    COMMANDS = (COMPILE, TEST_COMMAND, "", f"x {PREFIX}y")

    def test_escapes_and_line_endings_do_not_change_the_commands(self) -> None:
        rng = random.Random(6047)
        for case in range(3000):
            # Each line: the text before the prefix, and the command after it,
            # or None for a line with no prefix.
            lines = [
                (rng.choice(self.TEXTS), rng.choice(self.COMMANDS) if rng.random() < 0.6 else None)
                for _ in range(rng.randint(0, 6))
            ]
            expected = [command for _, command in lines if command is not None]
            end = rng.choice(("\n", "\r\n", "\r"))

            def escape() -> str:
                return rng.choice(self.ESCAPES) if rng.random() < 0.5 else ""

            plain = end.join(text + (PREFIX + command if command is not None else "") for text, command in lines)
            colored = end.join(
                escape() + text + escape() + (COLORED_PREFIX + command if command is not None else "") + escape()
                for text, command in lines
            )
            self.assertEqual(expected, commands(plain), (case, plain))
            self.assertEqual(expected, commands(colored), (case, colored))


if __name__ == "__main__":
    unittest.main()
