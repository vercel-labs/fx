// Finds tmux commands that a file runs itself, for the check in
// tmux-helpers.test.ts: every tmux command in tests/ and benchmarks/ goes
// through tmux-helpers.ts (`tmux`, `tmuxArgv`, `tmuxShell`, `tmuxStatus`, or
// `TmuxSession`), which names a server of the caller's own, so nothing
// reaches the default server or the one TMUX names. It reads the source as
// text: a call whose program is a variable, or a command split across
// strings, is left to review. A line that starts a comment is skipped, so
// prose about tmux commands can name them.

// tmux's commands and their aliases, longest first, as
// scripts/check_boundaries.py lists them. Aliases that are plain English
// words, such as has, display, new, or set, are left out, so a message such
// as "tmux has no clipboard here" is not a command; ls, attach, and run stay.
const TMUX_COMMANDS = [
  "show-window-options", "set-window-option", "show-environment", "display-message", "set-environment",
  "attach-session", "refresh-client", "rename-session", "respawn-window", "clear-history", "delete-buffer",
  "detach-client", "display-panes", "list-commands", "list-sessions", "rename-window", "resize-window",
  "rotate-window", "select-layout", "select-window", "show-messages", "switch-client", "unlink-window",
  "capture-pane", "kill-session", "list-buffers", "list-clients", "list-windows", "paste-buffer", "respawn-pane",
  "show-options", "split-window", "start-server", "choose-tree", "find-window", "has-session", "kill-server",
  "kill-window", "last-window", "link-window", "load-buffer", "lock-server", "move-window", "new-session",
  "resize-pane", "save-buffer", "select-pane", "show-buffer", "source-file", "break-pane", "list-panes",
  "new-window", "set-buffer", "set-option", "unbind-key", "clearhist", "copy-mode", "join-pane", "kill-pane",
  "last-pane", "list-keys", "move-pane", "pipe-pane", "run-shell", "send-keys", "bind-key", "capturep", "displayp",
  "respawnp", "respawnw", "set-hook", "showmsgs", "wait-for", "deleteb", "renamew", "resizep", "resizew", "rotatew",
  "selectl", "selectp", "selectw", "showenv", "switchc", "unlinkw", "attach", "breakp", "pasteb", "setenv", "splitw",
  "findw", "joinp", "killp", "killw", "lastp", "linkw", "loadb", "movep", "movew", "pipep", "saveb", "showb",
  "showw", "lscm", "neww", "setb", "setw", "lsb", "lsc", "lsk", "lsp", "lsw", "run", "ls",
];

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

const PATTERNS = [
  // tmux as the program a call starts, such as execFileSync("tmux", ...).
  new RegExp(String.raw`\b(?:execFileSync|execFile|execSync|exec|spawnSync|spawn)\s*\(\s*${PROGRAM}${NOT_VERSION_ARGS}`, "g"),
  // tmux as the first word of an argv, such as Bun.spawn(["tmux", ...]).
  new RegExp(String.raw`\[\s*${PROGRAM}\s*(?:\]|,${NOT_VERSION_ARGV})`, "g"),
  // tmux at the start of a shell command, before a flag other than -V or one
  // of its commands: on a line of its own, in a string, or after a shell
  // operator, exec, command, or env, such as `tmux capture-pane ...`,
  // "tmux -L x ls", "a && tmux wait-for x", or "env A=1 /usr/bin/tmux ls".
  new RegExp(
    String.raw`(?:^|["'\x60]|&&|\|\|?|;|\$\()[ \t]*(?:(?:exec|command)[ \t]+|env(?:[ \t]+[A-Za-z_]\w*=\S*)*[ \t]+)?(?:[\w.-]*\/)*tmux[ \t]+(?:-(?!V\b)[A-Za-z]\b|${COMMAND})`,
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
