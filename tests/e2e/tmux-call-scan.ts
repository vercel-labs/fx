// Finds tmux commands that a file runs itself, for the check in
// tmux-helpers.test.ts: every tmux command in tests/ and benchmarks/ goes
// through tmux-helpers.ts (`tmux`, `tmuxArgv`, `tmuxShellCommand`,
// `tmuxStatus`, or `TmuxSession`), which names a server of the caller's own,
// so nothing reaches the default server or the one TMUX names. It reads the
// source as text: a call whose program is a variable, or a command split
// across strings, is left to review. A line that starts a comment is
// skipped, so prose about tmux commands can name them.

import { readFileSync } from "node:fs";

// tmux's commands and their aliases, longest first, and the parts of the
// shell-text and argv patterns, from the file scripts/check_boundaries.py
// reads too (scripts/tmux_commands.json), so the two scans catch the same
// text (scripts/tmux_scan_cases.json, which both test suites run).
const TMUX = JSON.parse(readFileSync(new URL("../../scripts/tmux_commands.json", import.meta.url), "utf8")) as {
  commands: string[];
  shell_text: { tmux: string; after: string; argv_next: string; command: string };
};
// Each name and alias, and each prefix tmux takes of a name with a dash that
// keeps its first word and the dash, such as kill-ser, longest first.
function prefixesAfterDash(name: string): string[] {
  const dash = name.indexOf("-");
  const prefixes: string[] = [];
  if (dash < 0) return prefixes;
  for (let end = dash + 1; end < name.length; end++) prefixes.push(name.slice(0, end));
  return prefixes;
}
const TMUX_NAMES: string[] = [...new Set(TMUX.commands.flatMap((name) => [name, ...prefixesAfterDash(name)]))].toSorted(
  (a, b) => b.length - a.length || (a < b ? -1 : a > b ? 1 : 0),
);

// A command's whole name, or a prefix of one with a dash.
// A function replacement keeps a "$" in the text as it is.
const COMMAND = TMUX.shell_text.command.replace("{commands}", () => TMUX_NAMES.join("|"));

// tmux as a quoted program, by name or by path, such as "/usr/bin/tmux".
const PROGRAM = String.raw`["'\x60](?:[\w.-]*\/)*tmux["'\x60]`;

// A version query, -V, reaches no server.
const NOT_VERSION_ARGV = String.raw`(?!\s*["'\x60]-V["'\x60]\s*\])`;
const NOT_VERSION_ARGS = String.raw`(?!\s*,\s*\[\s*["'\x60]-V["'\x60]\s*\])`;

// After a quoted tmux in an argv, a quoted tmux option other than -V or one
// of its commands.
const ARGV_NEXT = TMUX.shell_text.argv_next.replace("{command}", () => COMMAND).replaceAll("{quote}", () => String.raw`["'\x60]`);

// The scan finds tmux wherever it starts as a word, whatever comes before it,
// so a wrapper such as env, nohup, timeout, or a VAR=value prefix needs no
// pattern of its own.
const PATTERNS = [
  // tmux as the program a call starts, such as execFileSync("tmux", ...).
  new RegExp(String.raw`\b(?:execFileSync|execFile|execSync|exec|spawnSync|spawn)\s*\(\s*${PROGRAM}${NOT_VERSION_ARGS}`, "g"),
  // tmux as the first word of an argv, such as Bun.spawn(["tmux", ...]).
  new RegExp(String.raw`\[\s*${PROGRAM}\s*(?:\]|,${NOT_VERSION_ARGV})`, "g"),
  // tmux as any word of an argv before a tmux command or option, such as
  // ["env", "-u", "TMUX", "tmux", "kill-server"].
  new RegExp(`${PROGRAM}${ARGV_NEXT}`, "g"),
  // tmux in a shell command's text, by name or path, before an option other
  // than -V, alone or in a cluster, one of its commands, or a shell
  // variable, such as "tmux -2 ls", "tmux -Ldefault ls", "env -u TMUX tmux
  // kill-server", or "TMUX_TMPDIR=/tmp/x tmux kill-server".
  new RegExp(TMUX.shell_text.tmux + TMUX.shell_text.after.replace("{command}", () => COMMAND), "gm"),
];

// A line that starts a comment, in TypeScript or in a shell script.
const COMMENT_LINE = /^\s*(?:\/\/|\/\*|\*|#(?!!))/;

/// The 1-based numbers of the lines of `source` where a tmux command starts.
export function directTmuxCalls(source: string): number[] {
  const kept = source
    .split("\n")
    .map((line) => (COMMENT_LINE.test(line) ? " ".repeat(line.length) : line))
    .join("\n");
  const lines = new Set<number>();
  for (const pattern of PATTERNS) {
    for (const match of kept.matchAll(pattern)) {
      lines.add(kept.slice(0, match.index).split("\n").length);
    }
  }
  return [...lines].sort((a, b) => a - b);
}
