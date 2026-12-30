"""Tests for scripts/check_key_spelling.py (RULES W7)."""

from __future__ import annotations

import pathlib
import random
import subprocess
import sys
import tempfile
import textwrap
import time
import unittest

from scripts import check_key_spelling as cks
from scripts.zig_imports import display

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]


def run_cli(*args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, "-B", "-m", "scripts.check_key_spelling", *args],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
    )


class TextRuleTests(unittest.TestCase):
    def test_non_canonical_modifier_chords(self) -> None:
        cases = (
            ("press Ctrl+G to cancel", [("Ctrl+G", "ctrl+g")]),
            ("press ctrl+G to cancel", [("ctrl+G", "ctrl+g")]),
            ("press CTRL+X to open", [("CTRL+X", "ctrl+x")]),
            ("press Ctrl-C to stop", [("Ctrl-C", "ctrl+c")]),
            ("press ctrl-c to stop", [("ctrl-c", "ctrl+c")]),
            ("press Alt+Shift+Left", [("Alt+Shift+Left", "alt+shift+left")]),
            ("press Shift+Tab to cycle", [("Shift+Tab", "shift+tab")]),
            ("press Shift-Tab to cycle", [("Shift-Tab", "shift+tab")]),
            ("press Alt-k to open", [("Alt-k", "alt+k")]),
            ("press Super+R to reload", [("Super+R", "super+r")]),
            ("press Control+C to stop", [("Control+C", "ctrl+c")]),
            ("press Option+K to edit", [("Option+K", "alt+k")]),
            ("press Opt+K to edit", [("Opt+K", "alt+k")]),
            ("press Cmd+C to copy", [("Cmd+C", "super+c")]),
            ("press Command+C to copy", [("Command+C", "super+c")]),
            ("press Meta+X to run", [("Meta+X", "alt+x")]),
            ("press ctrl+shift+C to copy", [("ctrl+shift+C", "ctrl+shift+c")]),
            ("press Shift+↑↓ to move", [("Shift+↑↓", "shift+↑↓")]),
            ("press Ctrl++ to zoom", [("Ctrl++", "ctrl++")]),
            ("press Ctrl+. for actions", [("Ctrl+.", "ctrl+.")]),
            ("press Ctrl+Return to submit", [("Ctrl+Return", "ctrl+enter")]),
            ("press Ctrl+Escape to abort", [("Ctrl+Escape", "ctrl+esc")]),
            ("press Ctrl+PageUp to scroll", [("Ctrl+PageUp", "ctrl+page_up")]),
            ("press shift+ctrl+c to copy", [("shift+ctrl+c", "ctrl+shift+c")]),
            ("press super+ctrl+a to run", [("super+ctrl+a", "ctrl+super+a")]),
            ("press ctrl+ctrl+c to stop", [("ctrl+ctrl+c", "ctrl+c")]),
            ("press Ctrl + G to reload", [("Ctrl + G", "ctrl+g")]),
            ("press ctrl + g to reload", [("ctrl + g", "ctrl+g")]),
            ("press Shift + Tab to cycle", [("Shift + Tab", "shift+tab")]),
            ("press ctrl - c to stop", [("ctrl - c", "ctrl+c")]),
            ("press Ctrl - C to stop", [("Ctrl - C", "ctrl+c")]),
            ("Esc/Ctrl+C cancels", [("Esc", "esc"), ("Ctrl+C", "ctrl+c")]),
            ("ctrl+g/Ctrl+H", [("Ctrl+H", "ctrl+h")]),
            ("Ctrl+G/Ctrl+H", [("Ctrl+G", "ctrl+g"), ("Ctrl+H", "ctrl+h")]),
            ("key:Ctrl+G", [("Ctrl+G", "ctrl+g")]),
            ("Ctrl+C-style interrupt", [("Ctrl+C", "ctrl+c")]),
            ("press Ctrl+! or Ctrl+: or Ctrl+~ or Ctrl+@", [("Ctrl+!", "ctrl+!"), ("Ctrl+:", "ctrl+:"), ("Ctrl+~", "ctrl+~"), ("Ctrl+@", "ctrl+@")]),
            ("press Ctrl+] or Ctrl+' or Ctrl+`", [("Ctrl+]", "ctrl+]"), ("Ctrl+'", "ctrl+'"), ("Ctrl+`", "ctrl+`")]),
            ("press Ctrl+]", [("Ctrl+]", "ctrl+]")]),
            ("press Ctrl+ G or Ctrl +G or Alt + K", [("Ctrl+ G", "ctrl+g"), ("Ctrl +G", "ctrl+g"), ("Alt + K", "alt+k")]),
            ("press shift + tab", [("shift + tab", "shift+tab")]),
            ("press Ctrl-- or Ctrl-. or Shift-↑↓ or ctrl-↑↓", [("Ctrl--", "ctrl+-"), ("Ctrl-.", "ctrl+."), ("Shift-↑↓", "shift+↑↓"), ("ctrl-↑↓", "ctrl+↑↓")]),
        )
        for text, expected in cases:
            with self.subTest(text=text):
                self.assertEqual(expected, cks.check_text(text))

    def test_alternate_key_spellings_and_symbols(self) -> None:
        cases = (
            ("press ^C to stop", [("^C", "ctrl+c")]),
            ("(^D) exits", [("^D", "ctrl+d")]),
            ("use ^G later", [("^G", "ctrl+g")]),
            ("use ^O to view", [("^O", "ctrl+o")]),
            ("use ^X or ^Z", [("^X", "ctrl+x"), ("^Z", "ctrl+z")]),
            ("press ^C/^D", [("^C", "ctrl+c"), ("^D", "ctrl+d")]),
            ("press ⌃G to reload", [("⌃G", "ctrl+g")]),
            ("press ⌥K", [("⌥K", "alt+k")]),
            ("press ⇧⇥", [("⇧⇥", "shift+tab")]),
            ("press ⌘C", [("⌘C", "super+c")]),
            ("press ⌘+C", [("⌘+C", "super+c")]),
            ("press ⌘+⇧+P", [("⌘+⇧+P", "shift+super+p")]),
            ("press ⇧↑", [("⇧↑", "shift+↑")]),
            ("press ↵", [("↵", "enter")]),
            ("press ⏎", [("⏎", "enter")]),
            ("press ↩", [("↩", "enter")]),
            ("press ⌤", [("⌤", "enter")]),
            ("press ⌫", [("⌫", "backspace")]),
            ("press ⌦", [("⌦", "delete")]),
            ("press ⎋", [("⎋", "esc")]),
            ("press ⇥", [("⇥", "tab")]),
            ("press ␣", [("␣", "space")]),
            ("toggle ⇪", [("⇪", "caps lock")]),
            ("press ⇞ or ⇟", [("⇞", "page_up"), ("⇟", "page_down")]),
            ("press the Escape key", [("Escape", "esc")]),
            ("press Return to confirm", [("Return", "enter")]),
            ("press return to confirm", [("return", "enter")]),
            ("press escape to cancel", [("escape", "esc")]),
            ("press Backspace to delete", [("Backspace", "backspace")]),
            ("press Spacebar to toggle", [("Spacebar", "space")]),
            ("press PgUp to scroll", [("PgUp", "pgup")]),
            ("press PgDn to scroll", [("PgDn", "pgdn")]),
            ("press PageUp to scroll", [("PageUp", "page_up")]),
            ("press PageDown to scroll", [("PageDown", "page_down")]),
            ("press Page Up to scroll", [("Page Up", "page_up")]),
            ("press Page Down to scroll", [("Page Down", "page_down")]),
            ("check CapsLock state", [("CapsLock", "caps lock")]),
            ("check Caps Lock state", [("Caps Lock", "caps lock")]),
            ("ESC to cancel", [("ESC", "esc")]),
            ("hold CTRL key", [("CTRL", "ctrl")]),
            ("hold ALT key", [("ALT", "alt")]),
            ("hold SHIFT key", [("SHIFT", "shift")]),
            ("press ENTER", [("ENTER", "enter")]),
            ("press TAB", [("TAB", "tab")]),
            ("press RET", [("RET", "enter")]),
            ("press BKSP", [("BKSP", "backspace")]),
            ("press DEL", [("DEL", "delete")]),
        )
        for text, expected in cases:
            with self.subTest(text=text):
                self.assertEqual(expected, cks.check_text(text))

    def test_capitalized_standalone_keys_in_key_context(self) -> None:
        cases = (
            ("press Esc to stop", [("Esc", "esc")]),
            ("Press Esc to cancel.", [("Esc", "esc")]),
            ("The team stays; Esc cancels.", [("Esc", "esc")]),
            ("Checking hooks… Esc twice stops it", [("Esc", "esc")]),
            ("Blocked · Esc, then rephrase", [("Esc", "esc")]),
            ("Esc to stop", [("Esc", "esc")]),
            ("Press Enter to go on.", [("Enter", "enter")]),
            ("End with a real newline to press Enter.", [("Enter", "enter")]),
            (
                "Enter chooses and saves it, and Esc goes back.",
                [("Enter", "Press enter ..."), ("Esc", "esc")],
            ),
            ("Not sent · Enter to send again", [("Enter", "enter")]),
            ("Not sent · Enter to send again, ↑ to edit, Esc to stop", [("Enter", "enter"), ("Esc", "esc")]),
            ("press Tab to retry", [("Tab", "tab")]),
            ("Down on an empty composer, Ctrl+X, or /agents", [("Down", "down"), ("Ctrl+X", "ctrl+x")]),
            ("press Up arrow", [("Up", "up")]),
            ("press Left arrow", [("Left", "left")]),
            ("press Right arrow", [("Right", "right")]),
            ("press Space to toggle", [("Space", "space")]),
            ("press Delete to remove", [("Delete", "delete")]),
            ("Space to toggle", [("Space", "space")]),
            ("press tab or Enter", [("Enter", "enter")]),
            ("press F1 for help", [("F1", "f1")]),
            ("hold Ctrl", [("Ctrl", "ctrl")]),
            ("press the Command key", [("Command", "super")]),
            ("press DELETE", [("DELETE", "delete")]),
            ("press `Enter`", [("Enter", "enter")]),
            ('press "Enter"', [("Enter", "enter")]),
            ("[Enter] to confirm", [("Enter", "enter")]),
            ("(Enter) to confirm", [("Enter", "enter")]),
            ("[Enter] confirms", [("Enter", "enter")]),
        )
        for text, expected in cases:
            with self.subTest(text=text):
                self.assertEqual(expected, cks.check_text(text))

    def test_sentence_initial_keys_including_lowercase(self) -> None:
        cases = (
            ("Tab completes commands, flags, and keys.", [("Tab", "Press tab ...")]),
            ("Ctrl+O shows that name in results.", [("Ctrl+O", "Press ctrl+o ...")]),
            ("ctrl+. opens actions.", [("ctrl+.", "Press ctrl+. ...")]),
            ("ctrl+? opens help.", [("ctrl+?", "Press ctrl+? ...")]),
            ("ctrl+c aborts.", [("ctrl+c", "Press ctrl+c ...")]),
            ("ctrl+l redraws the screen.", [("ctrl+l", "Press ctrl+l ...")]),
            ("Provider preparation is still in progress. ctrl+c cancels.", [("ctrl+c", "Press ctrl+c ...")]),
            ("A team change is still in progress. ctrl+c cancels.", [("ctrl+c", "Press ctrl+c ...")]),
            ("Files unavailable. tab to retry; esc to dismiss.", [("tab", "Press tab ...")]),
            ("Directory unavailable. tab to retry; esc to dismiss.", [("tab", "Press tab ...")]),
            ("Done! esc closes the dialog!", [("esc", "Press esc ...")]),
            ("Ready? enter submits?", [("enter", "Press enter ...")]),
        )
        for text, expected in cases:
            with self.subTest(text=text):
                self.assertEqual(expected, cks.check_text(text))

    def test_ordinary_words_and_safe_contexts_are_not_flagged(self) -> None:
        safe = (
            "Enter a name",
            "Enter value",
            "Enter your API key",
            "Return early on errors.",
            "Return to fx for details.",
            "Escape it as \\).",
            "Escape quotes, backslashes, and newlines.",
            "Left out, the whole line keeps its color.",
            "| Left | Center | Right |",
            "Up and down the list.",
            "Left and right margins.",
            "Delete the old fixtures?",
            "Control how much reasoning",
            "End with a real newline",
            "Option",
            "Return",
            "You can close this tab and return to fx.",
            "Cache-Control: no-store",
            "Access-Control-Allow-Origin: *",
            "command-line flags",
            "opt-in external control files",
            "opt-out telemetry",
            "--control-dir <path>",
            "meta-prefixed input",
            "alt-text description",
            "alt-screen buffer",
            "--super-prefix",
            "shift-jis encoding",
            "option-click",
            "shift-click",
            "meta-data",
            "DELETE /v1/items/1",
            "^[A-Za-z0-9]$",
            "[^A-Z]",
            "^A+",
            "PX^_",
            "!#$%&'*+-.^_`|~",
            "ESC[2K",
            "Run 'fx COMMAND -h' for flags.",
            "add NAME -- CMD [ARGS...]",
            "delete fx.lua",
            "enter confirm    esc cancel",
            "esc again to interrupt",
            "loading… enter when listed  esc close",
            "enter saves     esc cancels",
            "ctrl+c is reserved for fx: interrupts a running turn",
            "can't change ctrl+c; ctrl+c is reserved for fx",
            "Selection unavailable. navigate to choose; tab to retry.",
            "press esc to cancel",
            "· esc, then rephrase",
            "… esc twice stops it",
            "Press esc to cancel.",
            "press ctrl+r to retry",
            "shift+↑↓ options · tab questions · enter answer · esc cancel",
            "such as ctrl+f, ctrl++, ctrl+-, or ctrl+.",
            "couldn't load older history · pgup to retry · esc close",
            "esc close · pgup/pgdn scroll",
            "https://example.com/Ctrl-C",
            "https://example.com/Ctrl+C",
            "fx control -h",
            "fx control --foo",
            "control - a",
            "control--which",
            "shift--",
            "shift - 1",
            "alt - 1",
            "ctrl --foo",
            "ctrl--foo",
            "shift - ↑↓",
            "ctrl - ↑↓",
            "shift + 1",
            "opt + 1",
            "control + (a + b)",
            "meta + ...",
            "command + a",
            "Matches ^A?. Matches ^A|B. Matches ^A. ^A{2} ^A(b)",
            "Return to edit your settings.",
            "Return clears the cache.",
            "Escape sends you out of the loop.",
            "Delete removes the selected file.",
            "Space saves nothing when empty.",
            "Left shows the old version.",
            "Up to use the quota",
            "Down to run",
            "Tab shows the active file.",
            "F1, F2 in ledger",
            "Home directory",
            "Right: value",
        )
        for text in safe:
            with self.subTest(text=text):
                self.assertEqual([], cks.check_text(text))

    def test_linear_time_on_hostile_inputs(self) -> None:
        cases = (
            ("Tab * 4000", "Tab " * 4000, 0),
            ("spaces + Tab * 1000", " " * 10_000 + "Tab " * 1000, 0),
            ("Esc * 4000", "Esc " * 4000, 4000),
            ("ctrl+ * 10000", "ctrl+" * 10_000, 0),
            ("ctrl- * 10000", "ctrl-" * 10_000, 0),
            ("ctrl + * 10000", "ctrl + " * 10_000, 0),
            ("ctrl - * 10000", "ctrl - " * 10_000, 0),
            ("dots * 5000", ". " * 5000, 0),
            ("ctrl- x7 * 4000", ("ctrl-" * 7 + "  ") * 4000, 0),
        )
        for label, hostile, expected_count in cases:
            with self.subTest(label=label):
                start = time.perf_counter()
                self.assertEqual(expected_count, len(cks.check_text(hostile)))
                self.assertLess(time.perf_counter() - start, 0.5)
        for label, line in (("unclosed md link * 8000", "](" * 8000), ("leading ) + md link * 8000", ")" + "](" * 8000)):
            with self.subTest(label=label):
                start = time.perf_counter()
                self.assertEqual([], cks._scan_markdown("README.md", line))
                self.assertLess(time.perf_counter() - start, 0.5)


class RepositoryScanTests(unittest.TestCase):
    def make_repo(self, files: dict[str, str | bytes]) -> pathlib.Path:
        root = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        for rel, content in files.items():
            target = root / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            if isinstance(content, bytes):
                target.write_bytes(content)
            else:
                target.write_text(content, encoding="utf-8")
        return root

    def test_skips_comments_tests_helpers_and_debug_trace(self) -> None:
        source = textwrap.dedent(
            """\
            const debug_trace = struct {
                pub fn log(_: []const u8, _: []const u8) void {}
                pub fn logf(_: []const u8, _: []const u8, _: anytype) void {}
                pub fn event(_: []const u8, _: []const u8) void {}
                pub fn eventf(_: []const u8, _: []const u8, _: anytype) void {}
            };

            // Press Ctrl+C in a line comment.
            /// Press Enter in a doc comment.
            pub fn prod() void {
                const ok = "Press esc to cancel · ctrl+g reloads";
                _ = ok;
                // Multibyte UTF-8 before debug_trace ensures byte-offset alignment.
                const label = "·…↑↓";
                _ = label;
                debug_trace.log("ui", "Press Ctrl+C");
                debug_trace.logf(
                    "input",
                    "file picker Enter consumed; Press Ctrl+G",
                    .{},
                );
                debug_trace.event("ui", "Press Shift+Tab");
                debug_trace.eventf("ui", "Press Alt+K", .{});
            }

            fn helperLeaf() []const u8 {
                return "Press Ctrl+C to cancel.";
            }

            fn helperMid() []const u8 {
                return helperLeaf();
            }

            test "Press Ctrl+C" {
                _ = helperMid();
                _ = "Press Enter";
            }
            """
        )
        root = self.make_repo(
            {
                "src/clean.zig": source,
                "src/foo_test.zig": 'pub const s = "Press Ctrl+C";\n',
                "src/foo_tests.zig": 'pub const s = "Press Ctrl+C";\n',
                "src/foo_testing.zig": 'pub const s = "Press Ctrl+C";\n',
                "src/foo_test_controls.zig": 'pub const s = "Press Ctrl+C";\n',
                "src/tests/x.zig": 'pub const s = "Press Ctrl+C";\n',
            }
        )
        self.assertEqual([], cks.check_root(root))

    def test_detects_unicode_escape_and_multiline_zig_strings(self) -> None:
        source = (
            'pub const a = "Blocked \\u{b7} Esc, then rephrase";\n'
            "pub const b =\n"
            "    \\\\Press Ctrl+G to reload\n"
            "    \\\\press esc to cancel\n"
            ";\n"
        )
        root = self.make_repo({"src/strings.zig": source})
        self.assertEqual(
            [
                cks.Violation("src/strings.zig", 1, "Esc", "esc"),
                cks.Violation("src/strings.zig", 3, "Ctrl+G", "ctrl+g"),
            ],
            cks.check_root(root),
        )

    def test_markdown_and_changelog_unreleased_only(self) -> None:
        root = self.make_repo(
            {
                "README.md": (
                    "Type text and press Enter.\n"
                    "```sh\n"
                    "echo Press Ctrl+C\n"
                    "```\n"
                    "```inline``` does not open a fence.\n"
                    "Press **Enter** or press ``Tab``.\n"
                    "See [docs](https://example.com/Ctrl-C) and press `esc`.\n"
                ),
                "src/builtins/system_prompt.md": "Use press `Tab` or press enter.\n",
                "docs/guide.md": "Press ctrl+g to reload.\n~~~\nPress Ctrl+X\n~~~\n",
                "docs/sub/nested.md": "Press Shift+Tab to cycle.\n",
                "CHANGELOG.md": (
                    "# fx\n\n"
                    "## Unreleased\n"
                    "- Press Ctrl+G to restart.\n\n"
                    "## [0.0.21]\n"
                    "- Press Ctrl+X in older release notes.\n"
                ),
            }
        )
        self.assertEqual(
            [
                cks.Violation("CHANGELOG.md", 4, "Ctrl+G", "ctrl+g"),
                cks.Violation("README.md", 1, "Enter", "enter"),
                cks.Violation("README.md", 6, "Enter", "enter"),
                cks.Violation("README.md", 6, "Tab", "tab"),
                cks.Violation("docs/sub/nested.md", 1, "Shift+Tab", "shift+tab"),
                cks.Violation("src/builtins/system_prompt.md", 1, "Tab", "tab"),
            ],
            cks.check_root(root),
        )

    def test_repository_is_clean(self) -> None:
        self.assertEqual([], cks.check_root(REPO_ROOT))


class CliTests(unittest.TestCase):
    def test_cli_clean_exit_0(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            (root / "src").mkdir()
            (root / "src" / "ok.zig").write_text('pub const s = "Press esc to cancel.";\n', encoding="utf-8")
            result = run_cli("--root", str(root))
            self.assertEqual(0, result.returncode, result.stderr)
            self.assertEqual("", result.stderr)

    def test_cli_dirty_exit_1_and_escapes_control_bytes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            (root / "src").mkdir()
            (root / "src" / "bad\x1b[31m.zig").write_text('pub const s = "Press Ctrl+G";\n', encoding="utf-8")
            result = run_cli("--root", str(root))
            self.assertEqual(1, result.returncode)
            self.assertNotIn("\x1b", result.stderr)
            self.assertIn("src/bad\\x1b[31m.zig:1: Ctrl+G -> ctrl+g", result.stderr)

    def test_cli_parse_error_and_missing_root_exit_1(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            (root / "src").mkdir()
            (root / "src" / "broken.zig").write_text('pub const s = "unclosed\n', encoding="utf-8")
            result = run_cli("--root", str(root))
            self.assertEqual(1, result.returncode)
            self.assertIn("check_key_spelling:", result.stderr)
            missing = run_cli("--root", str(root / "does-not-exist"))
            self.assertEqual(1, missing.returncode)

    def test_cli_bad_flag_exit_2(self) -> None:
        result = run_cli("--unknown-flag")
        self.assertEqual(2, result.returncode)


class FuzzTests(unittest.TestCase):
    def test_fixed_seed_structured_and_random_inputs(self) -> None:
        rng = random.Random(20261230)
        safe_words = ("alpha", "beta", "message", "status", "window", "picker", "item", "opt-in", "command-line", "fx")
        safe_seps = (" ", "  ", ", ", "; ", " · ", " | ")
        ctrl_bytes = ("\x1b", "\x1b[31m", "\x07", "\x00", "\r", "\x7f", "\u202e")

        bad_modifiers = ("Ctrl", "CTRL", "Alt", "ALT", "Shift", "SHIFT", "Super", "Control", "Option", "Opt", "Cmd", "Command", "Meta")
        bad_chords = (
            lambda: f"{rng.choice(bad_modifiers)}+{rng.choice('cgoxrt')}",
            lambda: f"{rng.choice(('ctrl', 'alt', 'shift', 'super'))}+{rng.choice('CGOXRT')}",
            lambda: f"{rng.choice(('ctrl', 'alt', 'shift', 'super'))}-{rng.choice('cgoxrt')}",
            lambda: f"{rng.choice(bad_modifiers)}-{rng.choice('CGOXRT')}",
            lambda: f"^{rng.choice('CDGOXZ')}",
            lambda: f"⌃{rng.choice('CGOX')}",
            lambda: rng.choice(("press Esc", "Press Enter", "Escape key", "press Return", "Spacebar", "Backspace", "ESC to cancel")),
        )
        canonical_phrases = (
            "press esc to cancel",
            "press ctrl+r to retry",
            "press ctrl+g later",
            "press shift+tab to cycle",
            "press alt+k",
            "press enter",
            "press tab",
            "press space",
            "press delete",
            "enter confirm    esc cancel",
            "shift+↑↓ options",
            "pgup/pgdn scroll",
        )

        # 600 iterations with injected bad tokens: every injection is detected and
        # display() escapes every raw ESC byte.
        for _ in range(600):
            prefix = rng.choice(safe_words) + rng.choice(safe_seps)
            noise = rng.choice(ctrl_bytes) if rng.random() < 0.35 else ""
            bad = rng.choice(bad_chords)()
            suffix = rng.choice((" ", ", ", "; ", " · ")) + rng.choice(safe_words)
            sample = f"{noise}{prefix}{bad}{suffix}"
            found = cks.check_text(sample)
            self.assertTrue(found, f"missed injected bad token {bad!r} in {sample!r}")
            for token, suggestion in found:
                rendered = display(cks.Violation(f"src/{noise}f.zig", 1, token, suggestion).format())
                self.assertNotIn("\x1b", rendered)

        # 600 iterations of canonical lowercase phrases in safe contexts: 0 findings.
        for _ in range(600):
            left = " ".join(rng.choices(safe_words, k=rng.randint(1, 3)))
            right = " ".join(rng.choices(safe_words, k=rng.randint(1, 3)))
            phrase = rng.choice(canonical_phrases)
            sample = f"{left}{rng.choice(safe_seps)}{phrase}{rng.choice((' ', ', ', '; '))}{right}"
            self.assertEqual([], cks.check_text(sample), f"unexpected finding in {sample!r}")

        # 400 iterations of unconstrained random tokens: never crashes, no raw ESC.
        alphabet = (
            "Ctrl", "ctrl", "Alt", "alt", "Shift", "Esc", "ESC", "Enter", "Tab",
            "Return", "Escape", "Delete", "DELETE", "Up", "Down", "Left", "Right",
            "Space", "opt-in", "+", "-", "^", "[", "]", ".", "!", "?", ";", ":",
            "·", "…", " ", "\t", "\n", "\r", "\x1b", "\x07", "⌃", "⌘", "↵", "A", "a",
            "cancels", "to", "retry", "press", "key", "fx.lua", "`", "(", ")",
        )
        for _ in range(400):
            sample = "".join(rng.choices(alphabet, k=rng.randint(0, 30)))
            for token, suggestion in cks.check_text(sample, markdown=rng.random() < 0.5):
                rendered = display(cks.Violation("src/fuzz.zig", 1, token, suggestion).format())
                self.assertNotIn("\x1b", rendered)


if __name__ == "__main__":
    unittest.main()
