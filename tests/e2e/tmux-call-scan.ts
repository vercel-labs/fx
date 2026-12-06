// Finds tmux commands that a file runs itself, for the check in
// tmux-helpers.test.ts: every tmux command in tests/ and benchmarks/ goes
// through tmux-helpers.ts (`tmux`, `tmuxArgv`, `tmuxShellCommand`,
// `tmuxStatus`, or `TmuxSession`), which names a server of the caller's own,
// so nothing reaches the default server or the one TMUX names. It reads the
// source as text: a call whose program is a variable, or a command split
// across strings, is left to review. A line that starts a comment is
// skipped, so prose about tmux commands can name them.

import { readFileSync } from "node:fs";

// tmux's commands and their aliases, longest first, from the list that
// scripts/check_boundaries.py reads too (scripts/tmux_commands.json).
const TMUX_COMMANDS: string[] = (
  JSON.parse(readFileSync(new URL("../../scripts/tmux_commands.json", import.meta.url), "utf8")).commands as string[]
).toSorted((a, b) => b.length - a.length || (a < b ? -1 : a > b ? 1 : 0));

// The first words of the commands with a dash: tmux also takes a unique
// prefix of such a name, such as kill-ser.
const COMMAND_HEADS = [...new Set(TMUX_COMMANDS.filter((name) => name.includes("-")).map((name) => name.split("-")[0]))];

// A command's whole name, or a prefix of one with a dash.
const COMMAND = String.raw`(?:${TMUX_COMMANDS.join("|")}|(?:${COMMAND_HEADS.join("|")})-[a-z]*)(?=[^\w-]|$)`;

// tmux as a quoted program, by name or by path, such as "/usr/bin/tmux".
const PROGRAM = String.raw`["'\x60](?:[\w.-]*\/)*tmux["'\x60]`;

// A version query, -V, reaches no server.
const NOT_VERSION_ARGV = String.raw`(?!\s*["'\x60]-V["'\x60]\s*\])`;
const NOT_VERSION_ARGS = String.raw`(?!\s*,\s*\[\s*["'\x60]-V["'\x60]\s*\])`;

// A quoted word that is a tmux command or a tmux option, other than -V.
const QUOTED_COMMAND = String.raw`["'\x60](?:-(?!V["'\x60])[A-Za-z0-9]|${COMMAND})`;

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
  new RegExp(String.raw`${PROGRAM}\s*,\s*${QUOTED_COMMAND}`, "g"),
  // tmux in a shell command's text, by name or path, before an option other
  // than -V, alone or in a cluster, or one of its commands, such as
  // "tmux -2 ls", "tmux -Ldefault ls", "env -u TMUX tmux kill-server", or
  // "TMUX_TMPDIR=/tmp/x tmux kill-server".
  new RegExp(String.raw`(?<![\w.-])(?:[\w.-]*\/)*tmux[ \t]+(?:-(?!V\b)[A-Za-z0-9]|${COMMAND})`, "gm"),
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
