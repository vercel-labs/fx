// Finds tmux commands that a test file runs itself, for the check in
// tmux-helpers.test.ts: every tmux command in tests/ goes through
// tmux-helpers.ts (`tmux`, `tmuxArgv`, `tmuxShell`, `tmuxStatus`, or
// `TmuxSession`), which names a server of the test's own, so no test reaches
// the default server or the one TMUX names. It reads the source as text: a
// call whose program is a variable, or a command split across strings, is
// left to review. A line that starts a comment is skipped, so prose about
// tmux commands can name them.

// tmux commands, by their full names, that a shell command line can run.
const TMUX_COMMANDS = [
  "attach-session", "bind-key", "capture-pane", "choose-tree", "clear-history", "copy-mode", "delete-buffer",
  "detach-client", "display-message", "has-session", "kill-pane", "kill-server", "kill-session", "kill-window",
  "list-buffers", "list-clients", "list-panes", "list-sessions", "list-windows", "load-buffer", "new-session",
  "new-window", "paste-buffer", "pipe-pane", "refresh-client", "rename-session", "rename-window", "resize-pane",
  "resize-window", "respawn-pane", "run-shell", "save-buffer", "select-pane", "select-window", "send-keys",
  "set-buffer", "set-environment", "set-hook", "set-option", "show-buffer", "show-environment", "show-options",
  "source-file", "split-window", "start-server", "switch-client", "unbind-key", "wait-for",
];

const PROGRAM = String.raw`["'\x60]tmux["'\x60]`;
const VERSION_ONLY = String.raw`\s*,\s*\[\s*["'\x60]-V["'\x60]\s*\]`;

const PATTERNS = [
  // tmux as the program a call starts, such as execFileSync("tmux", ...). A
  // version query, ["-V"], reaches no server.
  new RegExp(String.raw`\b(?:execFileSync|execFile|execSync|exec|spawnSync|spawn)\s*\(\s*${PROGRAM}(?!${VERSION_ONLY})`, "g"),
  // tmux as the first word of an argv, such as Bun.spawn(["tmux", ...]).
  new RegExp(String.raw`\[\s*${PROGRAM}\s*[,\]]`, "g"),
  // tmux at the start of a shell command: on a line of its own, in a string,
  // or after a shell operator, such as `tmux capture-pane ...`,
  // "tmux -L x ls", or "a && tmux wait-for x".
  new RegExp(
    String.raw`(?:^|["'\x60]|&&|\|\||;|\$\()[ \t]*(?:exec[ \t]+)?tmux[ \t]+(?:-[A-Za-z]\b|(?:${TMUX_COMMANDS.join("|")})\b)`,
    "gm",
  ),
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
