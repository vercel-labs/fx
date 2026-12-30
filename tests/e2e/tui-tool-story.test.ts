// The compact transcript tells what each group of tool calls did and how it
// ended: a header that names the group's main event, one row for calls that
// repeat one task, a reason line under a failed call, and a recap on the turn
// summary.
import { afterEach, describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, readdirSync, readFileSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { userInfo } from "node:os";
import { basename, join } from "node:path";
import { FX_BIN, runFx } from "../evals/eval-helpers";
import { logLines, rootSessionIds, savedSessionIds } from "./saved-sessions";
import {
  CHILD_MARKER,
  createStoryRoot,
  sh,
  startStoryGateway,
  storyReply,
  type StoryRoot,
  type StoryStep,
} from "./fixtures/story-model";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewaySse,
  fakeGatewayToolCall,
  heldFakeGatewayFinalText,
  startDynamicFakeGateway,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
  shellQuote,
  RUNNING_ROW,
  toolRowLines,
} from "./tmux-helpers";
import { replayGrids } from "./info-panel";
import { createHeldSseStream, gatewayStreamedCall, sseData } from "./fixtures/tool-stream-parity";
import { completion as chatCompletion, createConfiguredProviderFixture } from "./fixtures/chat-completions";
import { findFooterBlocks } from "./tui-render-assertions";
import { writtenBytesHolding, writtenBytesThroughEcho } from "./tape-writes";

const TIMEOUT = 90_000;

const FAILING_BUILD: StoryStep[] = [
  {
    at: 0,
    text: "I will check the repo state, then run the build.",
    calls: [sh("sh check.sh status"), sh("sh check.sh remote"), sh("sh build.sh")],
  },
  {
    at: 3,
    text: "The build fails in src/main.ts: start() still passes three arguments.",
    calls: [
      { name: "grep_files", input: { pattern: "createWindow(", path: "desktop/src" } },
      { name: "read_file", input: { path: "desktop/src/window.ts" } },
    ],
  },
  {
    at: 5,
    calls: [{
      name: "edit_file",
      input: {
        path: "desktop/src/main.ts",
        old_string: "  const win = createWindow(url, 1280, 800);",
        new_string: "  const win = createWindow({ url, width: 1280, height: 800 });",
      },
    }],
  },
  { at: 6, calls: [sh("sh build.sh")] },
  { at: 7, text: "Fixed the build." },
];

const REPEATS: StoryStep[] = [
  { at: 0, text: "I will run the tests.", calls: [sh("sh test.sh")] },
  { at: 1, calls: [sh("sh test.sh")] },
  { at: 2, calls: [sh("sh test.sh")] },
  {
    at: 3,
    text: "One test is flaky. I will read the code it covers.",
    calls: [{ name: "read_file", input: { path: "desktop/src/main.ts", start_line: 1, line_count: 5 } }],
  },
  { at: 4, calls: [{ name: "read_file", input: { path: "desktop/src/main.ts", start_line: 6, line_count: 5 } }] },
  { at: 5, calls: [{ name: "read_file", input: { path: "desktop/src/main.ts", start_line: 11, line_count: 6 } }] },
  { at: 6, text: "The tests pass on the third run." },
];

// Two shell requests the tool refuses before running anything, as a model
// sends them, then the fixed request, which runs the same steps.
const REFUSED_REQUESTS: StoryStep[] = [
  {
    at: 0,
    calls: [{
      name: "shell",
      input: {
        command: "ls -l . 2>/dev/null && printf ok | head -1",
        profile: "clean",
        tty: true,
        shell: { kind: "executable", path: "/bin/sh", clean_start: true },
      },
    }],
  },
  {
    at: 1,
    calls: [{
      name: "shell",
      input: {
        command: "ls -l .; printf ok | head -1",
        shell: { kind: "executable", path: "/bin/sh", clean_start: true },
      },
    }],
  },
  { at: 2, calls: [sh("ls -l .; printf ok | head -1")] },
  { at: 3, text: "The folder is listed." },
];

// A turn that ends on a request the shell refused, which the model never
// fixed.
const REFUSED_LAST: StoryStep[] = [
  { at: 0, calls: [sh("printf done")] },
  { at: 1, calls: [REFUSED_REQUESTS[0].calls![0]] },
  // The reply's words show a second before its stream ends, so the row's
  // reason, which shows at the turn's end, comes after them.
  {
    at: 2,
    response: () => {
      const held = heldFakeGatewayFinalText();
      held.send("I could not list the folder.");
      setTimeout(() => held.release(""), 1_000);
      return held.response;
    },
  },
];

// Two commands fail, the last of them too.
const LAST_TWO_FAILED: StoryStep[] = [
  { at: 0, calls: [sh("printf ok"), sh("ls missing-one"), sh("cat missing-two")] },
  { at: 3, text: "Both files are missing." },
];

// A command whose here-document holds an apostrophe, which is no shell quote.
const HERE_DOCUMENT: StoryStep[] = [
  { at: 0, calls: [sh("cat > notes.md <<'EOF'\nThe model's notes\nEOF\nwc -l notes.md")] },
  { at: 1, text: "The notes are saved." },
];

// Commands that sh reads only once it removes their line continuations,
// and arithmetic in double quotes whose `$( )` has quotes of its own.
const JOINED_LINES: StoryStep[] = [
  { at: 0, calls: [sh('echo "$(( $(printf "\\\\\n" | wc -c) ))"\nls -la')] },
  { at: 1, text: "Next I save the notes.", calls: [sh("cat > notes.md <\\\n<'EOF'\nThe model's notes\nEOF\nwc -l notes.md")] },
  { at: 2, text: "The notes are saved." },
];

// Arithmetic whose `$( )` holds a comment with an apostrophe, and arithmetic
// in double quotes whose inner `$( )` opens quotes of its own.
const ARITHMETIC_SCRIPTS: StoryStep[] = [
  { at: 0, calls: [sh("echo $(( 1 + $(echo 2 # don't\n) ))\nls -la")] },
  { at: 1, text: "Next I count the bytes.", calls: [sh('echo "$(( $(echo "$(printf ")))" | wc -c)") ))"\nls -la')] },
  { at: 2, text: "Both sums are done." },
];

// Arithmetic whose `$( )` has a `#` inside a word, right after a `$( )`,
// quotes, or arithmetic that closes there.
const ARITHMETIC_WORDS: StoryStep[] = [
  { at: 0, calls: [sh("echo $(( 1 + $(printf %s $(echo 1)#2 | wc -c) ))\nls -la")] },
  { at: 1, text: "Case 2 next.", calls: [sh('echo $(( 1 + $(printf %s "$(echo 1)"#2 | wc -c) ))\nls -la')] },
  { at: 2, text: "Case 3 next.", calls: [sh("echo $(( 1 + $(printf %s $(( 1 + $(echo 2) ))#2 | wc -c) ))\nls -la")] },
  { at: 3, text: "All three sums are done." },
];

// Commands with a `#` right after a `<( )`, `>( )`, `$( )`, or `$(( ))` that
// closes inside a word, in arithmetic and outside it. The shell tool runs
// bash or zsh, which read each `#` as part of its word.
const PART_WORDS: StoryStep[] = [
  { at: 0, calls: [sh("echo $(( 1 + $(printf %s <(echo 1)#2 | wc -c) ))\nls -la")] },
  { at: 1, text: "Case 2 next.", calls: [sh("echo $(( 1 + $(printf %s >(cat >/dev/null)#2 | wc -c) ))\nls -la")] },
  { at: 2, text: "Case 3 next.", calls: [sh("echo $(echo 1)#2; ls -la")] },
  { at: 3, text: "Case 4 next.", calls: [sh("echo $(( 1 + 1 ))#2; ls -la")] },
  { at: 4, text: "Case 5 next.", calls: [sh("echo $(printf %s $(echo 1)#2 | wc -c)\nls -la")] },
  { at: 5, text: "Case 6 next.", calls: [sh("echo <(echo 1)#2; ls -la")] },
  { at: 6, text: "All six words are done." },
];

// Commands with a `#` right after a bash extglob pattern, in arithmetic and
// outside it. The shell tool runs bash or zsh; bash reads each `#` as part of
// its word once `shopt -s extglob` has run on a line before.
const PATTERN_WORDS: StoryStep[] = [
  { at: 0, calls: [sh("shopt -s extglob\necho @(a|b)#2; ls -la")] },
  { at: 1, text: "Case 2 next.", calls: [sh("shopt -s extglob\necho $(( 1 + $(printf %s @(a|b)#2 | wc -c) ))\nls -la")] },
  { at: 2, text: "Both patterns are done." },
];

// The shell tool runs the login shell when it is bash or zsh, and otherwise
// zsh on macOS and bash elsewhere (shell_resolver.zig). The two stories below
// need bash 4 or later: bash 3.2, the macOS /bin/bash, ends a comment inside
// `$( )` at its `)`, and zsh has no extglob. So they skip where that shell is
// not bash 4, such as on the macOS runner.
const SHELL_TOOL_SHELL = (() => {
  const login = userInfo().shell ?? "";
  if (["bash", "zsh"].includes(basename(login))) return login;
  if (process.platform === "darwin") return "/bin/zsh";
  return ["/bin/bash", "/usr/bin/bash", "/run/current-system/sw/bin/bash"].find(existsSync) ?? "";
})();
const SHELL_TOOL_RUNS_BASH_4 =
  basename(SHELL_TOOL_SHELL) === "bash" &&
  spawnSync(SHELL_TOOL_SHELL, ["-c", "((BASH_VERSINFO[0] >= 4))"]).status === 0;

// Commands whose `(` opens an array's words or a function's empty `( )` in
// arithmetic's `$( )`, where a `#` that starts a word starts a comment, and an
// extglob pattern with a `#` in it, which starts none. A line continuation
// before an array's `=` or `+=` joins its name. bash runs echo, then ls.
const ARRAY_AND_PATTERN_WORDS: StoryStep[] = [
  { at: 0, calls: [sh("echo $(( $(a=(\n 1 # don't\n 2\n); echo ${#a[@]}) ))\nls -la")] },
  { at: 1, text: "Case 2 next.", calls: [sh("echo $(( $(f( )# don't\n{ echo 2; }; f) ))\nls -la")] },
  { at: 2, text: "Case 3 next.", calls: [sh("shopt -s extglob\necho @(#a|b)#2; ls -la")] },
  { at: 3, text: "Case 4 next.", calls: [sh("echo $(( $(a+\\\n=(\n 1 # don't\n 2\n); echo ${#a[@]}) ))\nls -la")] },
  { at: 4, text: "Case 5 next.", calls: [sh("a\\\n=(\n 1 # don't\n 2\n); echo ${#a[@]}\nls -la")] },
  { at: 5, text: "All five are done." },
];

// `<<<-` is the here-string `<<<` with the word `-`, so the `a=(` after it
// opens an array whose `# don't` is a comment, in arithmetic's `$( )` and
// outside it. bash runs echo, then ls.
const HERE_STRING_ARRAYS: StoryStep[] = [
  { at: 0, calls: [sh("<<<- a=(\n 1 # don't\n 2\n); echo ${#a[@]}\nls -la")] },
  { at: 1, text: "Case 2 next.", calls: [sh("echo $(( $(<<<- a=(\n 1 # don't\n 2\n); echo ${#a[@]}) ))\nls -la")] },
  { at: 2, text: "Both arrays are done." },
];

// zsh with extendedglob reads `x\ a=` and `1a=` as no assignment, so the
// `(#qN)` after each is a glob qualifier whose `#` starts no comment, and ls
// runs after it. bash rejects both lines, so their rows may show a failure.
const NO_ARRAY_NAMES: StoryStep[] = [
  { at: 0, calls: [sh("echo x\\ a=(#qN); ls -la")] },
  { at: 1, text: "Case 2 next.", calls: [sh("echo 1a=(#qN); ls -la")] },
  { at: 2, text: "Both names are done." },
];

// A blank or an operator that a `\` quotes is part of the word, so the `#` of
// `x\ #y` and `x\;#y` starts no comment, and zsh with extendedglob reads the
// `(#qN)` after `x\ ` and `x\;` as a glob qualifier. ls runs after each; bash
// rejects the last two lines, so their rows may show a failure.
const ESCAPED_DELIMITERS: StoryStep[] = [
  { at: 0, calls: [sh("echo x\\ #notacomment; ls -la")] },
  { at: 1, text: "Case 2 next.", calls: [sh("echo x\\;#notacomment; ls -la")] },
  { at: 2, text: "Case 3 next.", calls: [sh("echo x\\ (#qN); ls -la")] },
  { at: 3, text: "Case 4 next.", calls: [sh("echo x\\;(#qN); ls -la")] },
  { at: 4, text: "All four words are done." },
];

// A `(` after a comment that ends in `\`, which opens a subshell in
// arithmetic's `$( )`, and bash extglob patterns that hold only a blank, whose
// `#` after the `)` starts no comment. bash runs echo, then ls.
const COMMENT_AND_BLANK_PATTERN_WORDS: StoryStep[] = [
  { at: 0, calls: [sh("echo $(( $( # x\\\n(echo 1 # don't\n) ) ))\nls -la")] },
  { at: 1, text: "Case 2 next.", calls: [sh("shopt -s extglob\necho @( )#2; ls -la")] },
  { at: 2, text: "Case 3 next.", calls: [sh("shopt -s extglob\necho ${x#@( )#2}; ls -la")] },
  { at: 3, text: "Case 4 next.", calls: [sh("shopt -s extglob\necho $(( $(printf %s @( )#2 | wc -c) ))\nls -la")] },
  { at: 4, text: "All four are done." },
];

// A `\` at the end of a comment or a here-document line joins no lines, so the
// `(` after `# a=\` opens a subshell, and `a=(` after `#\` or a `x-y\` delimiter
// opens an array whose `# don't` is a comment. bash runs every step.
const COMMENT_LINE_ENDS: StoryStep[] = [
  { at: 0, calls: [sh("# a=\\\n(echo subshell_ok)\nls -la")] },
  { at: 1, text: "Case 2 next.", calls: [sh("#\\\na=(\n 1 # don't\n 2\n); echo ${#a[@]}\nls -la")] },
  { at: 2, text: "Case 3 next.", calls: [sh("cat <<'a=\\'\nhi\na=\\\n(echo subshell_ok)\nls -la")] },
  {
    at: 3,
    text: "Case 4 next.",
    calls: [sh("cat <<'x-y\\'\nhi\nx-y\\\na=(\n 1 # don't\n 2\n); echo ${#a[@]}\nls -la")],
  },
  { at: 4, text: "All four lines are done." },
];

// A `\` before a ksh pattern's operator makes it a plain byte, so bash reads
// `f\@( )` and `f\*()` as a function's empty `()`, and the `#` after its `)`
// starts a comment. bash refuses the name `f\@` but runs echo, then ls.
const ESCAPED_PATTERN_OPERATORS: StoryStep[] = [
  { at: 0, calls: [sh("echo $(f\\@( )# don't\n{ echo 2; }; f@)\nls -la")] },
  { at: 1, text: "Case 2 next.", calls: [sh("echo $(( $(f\\*()# don't\n{ echo 2; }; f\\*) ))\nls -la")] },
  { at: 2, text: "Both functions are done." },
];

// A command with a space after it, as a real session's model sent it: first
// long enough that its run returns while it still runs, then quick. It
// searches the test's own saved sessions.
const SPACED_COMMAND = `cd ~/.fx/sessions/v2; grep -l -i "Chief Of Staff" */log.jsonl 2>/dev/null | head; `;
const SPACED_COMMANDS: StoryStep[] = [
  { at: 0, calls: [{ name: "shell", input: { action: "run", command: `sleep 2; ${SPACED_COMMAND}`, yield_time_ms: 0 } }] },
  { at: 1, calls: [{ name: "shell", input: { action: "interact", session_id: "shell-1", yield_time_ms: 30_000 } }] },
  { at: 2, text: "I will search once more.", calls: [{ name: "shell", input: { action: "run", command: SPACED_COMMAND, yield_time_ms: 120_000 } }] },
  { at: 3, text: "No session log names it." },
];

// Commands whose rows name only the programs they run: env unsets two
// variables, a loop runs over a `$( )`, and a here-document holds an
// apostrophe and a `#`.
const NAMES_ONLY: StoryStep[] = [
  { at: 0, calls: [sh("env -u FX_STORY_UNSET -u FX_STORY_OTHER sh check.sh status 2>&1 | head -5")] },
  {
    at: 1,
    text: "Next I save the notes.",
    calls: [sh("N=notes.md; for f in $(ls desktop/src); do printf '%s\\n' \"$f\"; done; cat > $N <<'EOF'\nThe model's notes # done\nEOF")],
  },
  { at: 2, text: "The notes are saved." },
];

// Twelve commands one after the other, of nine different steps. The last one,
// sh wait.sh, runs until the test lets it end.
const TWELVE_COMMANDS: StoryStep[] = [
  "ls desktop",
  "cat desktop/src/main.ts",
  "wc -l desktop/src/main.ts",
  "grep -c export desktop/src/window.ts",
  "ls desktop/src",
  "sed -n 1p desktop/src/main.ts",
  "head -1 desktop/src/window.ts",
  "sh check.sh status",
  "cat desktop/src/window.ts",
  "tail -1 desktop/src/main.ts",
  "sh check.sh remote",
  "sh wait.sh",
].map((command, at): StoryStep => ({ at, calls: [sh(command)] }));
TWELVE_COMMANDS.push({ at: TWELVE_COMMANDS.length, text: "The desktop app has two source files." });

// A command that nests `$( )` deeper than any stack, in a request the shell
// refuses before it runs anything, so fx draws its row and nothing runs.
const NESTED_WITHOUT_END: StoryStep[] = [
  {
    at: 0,
    calls: [{
      name: "shell",
      input: {
        command: `echo ${"$(".repeat(50_000)}x`,
        shell: { kind: "executable", path: "/bin/sh", clean_start: true },
      },
    }],
  },
  { at: 1, text: "The shell refused the request." },
];

// A command of twenty thousand steps that each set a variable from a `$( )`,
// in a request the shell refuses before it runs anything.
const MANY_SET_STEPS: StoryStep[] = [
  {
    at: 0,
    calls: [{
      name: "shell",
      input: {
        command: `${"a=$(b);".repeat(20_000)} echo done`,
        shell: { kind: "executable", path: "/bin/sh", clean_start: true },
      },
    }],
  },
  { at: 1, text: "The shell refused the long request." },
];

// Two commands whose steps read the same, with a read between them.
const SAID_AGAIN: StoryStep[] = [
  { at: 0, calls: [sh("sed -n 1,2p desktop/src/main.ts; grep -c export desktop/src/window.ts")] },
  { at: 1, calls: [{ name: "read_file", input: { path: "desktop/src/main.ts" } }] },
  { at: 2, calls: [sh("sed -n 3p desktop/src/window.ts; grep -c export desktop/src/main.ts")] },
  { at: 3, text: "Both files export their functions." },
];

// A command that prints code naming an error, then fails on its own.
const PRINTED_CODE_THEN_FAILED: StoryStep[] = [
  { at: 0, calls: [sh("printf 'const error_code = 1;\\nroot.get(\"error\")\\n'; ls missing-file")] },
  { at: 1, text: "The file is missing." },
];

// A check that prints two counts, then a heading and the lines it found
// under it, and fails because it found them.
const LISTED_THEN_FAILED: StoryStep[] = [
  {
    at: 0,
    calls: [sh("echo 'staged: 2' && echo 'left over: 0' && echo 'Tracked personal paths found:' && ! grep -rn createWindow desktop/src && echo surface-ok && sh build.sh && echo build-ok")],
  },
  { at: 1, text: "The check found the paths." },
];

// Three commands that fail with their messages between escape sequences: a
// style reset as `tput sgr0` writes it, and OSC 8 links that end with ST and
// with BEL.
const ESCAPED_MESSAGES: StoryStep[] = [
  { at: 0, calls: [sh("sh styled-build.sh"), sh("sh linked-check.sh"), sh("sh bel-linked-check.sh")] },
  { at: 3, text: "The build and both checks failed." },
];

const SUBAGENTS: StoryStep[] = [
  {
    at: 0,
    text: "I will ask two subagents to check the change.",
    calls: [
      { name: "subagent", input: { action: "message", agent: "reviewer", message: `${CHILD_MARKER} Review the createWindow change.` } },
      { name: "subagent", input: { action: "message", agent: "tester", message: `${CHILD_MARKER} Run the desktop tests.` } },
    ],
  },
  { at: 2, calls: [{ name: "subagent", input: { action: "wait" } }] },
  { at: 3, calls: [{ name: "subagent", input: { action: "wait" } }] },
  { at: 4, calls: [{ name: "subagent", input: { action: "status" } }] },
  { at: 5, text: "Both subagents finished." },
];

const SEARCHES: StoryStep[] = [
  {
    at: 0,
    text: "I will look for the createWindow callers.",
    calls: [
      { name: "grep_files", input: { pattern: "createWindow", path: "desktop/src" } },
      { name: "grep_files", input: { pattern: "createWindow", path: "desktop" } },
      { name: "glob_files", input: { pattern: "*.ts", path: "desktop" } },
    ],
  },
  { at: 3, text: "Two files use createWindow." },
];

const EXPLORE: StoryStep[] = [
  {
    at: 0,
    text: "I will read the window code and look for its callers.",
    calls: [
      { name: "read_file", input: { path: "desktop/src/window.ts", start_line: 1, line_count: 5 } },
      { name: "grep_files", input: { pattern: "createWindow", path: "desktop/src" } },
      { name: "read_file", input: { path: "desktop/src/main.ts" } },
      { name: "read_file", input: { path: "desktop/src/window.ts", start_line: 6, line_count: 5 } },
      { name: "grep_files", input: { pattern: "BrowserWindow", path: "desktop/src" } },
      sh("sh check.sh status"),
    ],
  },
  { at: 6, text: "createWindow builds the main window." },
];

const HOSTILE: StoryStep[] = [
  { at: 0, text: "I will run the script.", calls: [sh("sh hostile.sh")] },
  { at: 1, text: "The script failed." },
];

const roots: StoryRoot[] = [];
const sessions: TmuxSession[] = [];
const gateways: Array<{ stop(): void }> = [];

afterEach(async () => {
  for (const session of sessions.splice(0)) await session.kill();
  for (const gateway of gateways.splice(0)) gateway.stop();
  for (const root of roots.splice(0)) rmSync(root.root, { recursive: true, force: true });
});

function storyEnv(root: StoryRoot, gateway: { baseUrl: string; chatUrl: string }) {
  return {
    HOME: root.home,
    AI_GATEWAY_API_KEY: "fake-tool-story-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_PERMISSION_MODE: "full-access",
    NO_COLOR: "1",
  };
}

async function finishVisibleBatch(session: TmuxSession, batch: ReturnType<typeof createHeldSseStream>, visible: string) {
  try {
    await session.waitForText(visible, TIMEOUT);
    batch.sendRaw(sseData(TOOL_CALLS_FINISH) + sseData("[DONE]"));
  } finally {
    batch.close();
  }
}

async function runStory(
  steps: StoryStep[],
  options: {
    prompt: string;
    finalText: string;
    width?: number;
    height?: number;
    settings?: Record<string, unknown>;
    childReply?: (task: string) => string | Promise<string>;
    /** Record the bytes fx writes to the returned `tape`. */
    record?: boolean;
    /** Hold a batch until its group shows the last request. */
    showBatch?: { step: number; visible: string; completed?: string };
  },
) {
  const root = createStoryRoot(options.settings);
  roots.push(root);
  const held = options.showBatch;
  const batch = held ? createHeldSseStream() : null;
  const reply = held?.completed ? heldFakeGatewayFinalText() : null;
  const script = steps.map((step, index) => {
    if (reply && index === steps.length - 1) return { at: step.at, response: () => reply.response };
    if (!batch || index !== held?.step) return step;
    if (step.text) batch.sendRaw(sseData({ type: "text-delta", id: "intro", delta: step.text }));
    for (const [ordinal, call] of step.calls!.entries()) {
      batch.sendRaw(sseData({ type: "tool-call", toolCallId: `batch_${ordinal}`, toolName: call.name, input: call.input }));
    }
    return { at: step.at, response: () => batch.response };
  });
  const gateway = startStoryGateway(script, options.childReply);
  gateways.push(gateway);
  const tape = options.record ? join(root.root, "live.fxtape") : undefined;
  const session = await TmuxSession.create({
    cwd: root.workspace,
    env: tape ? { ...storyEnv(root, gateway), FX_RECORD: tape } : storyEnv(root, gateway),
    width: options.width ?? 110,
    height: options.height ?? 60,
  });
  sessions.push(session);
  await session.waitForComposer();
  await session.sendText(options.prompt);
  if (batch && held) await finishVisibleBatch(session, batch, held.visible);
  if (reply && held?.completed) {
    try {
      await session.waitForText(held.completed, TIMEOUT);
    } finally {
      reply.release(options.finalText);
    }
  }
  // The reply's last words show before its turn ends, and the turn-end rows
  // and the saved turn come after them.
  await session.waitForReplyAndTurnEnd(options.finalText, TIMEOUT);
  const pane = await session.waitForComposer(TIMEOUT);
  return { root, gateway, session, pane, tape };
}

function paneLines(pane: string): string[] {
  return pane.split("\n").map((line) => line.trimEnd());
}

/**
 * The steps each tool row names, in pane order: `● Ran <steps> ✓`, or
 * `● Exited <code> <steps> · <the shell's error>`. Which end a row has is the
 * login shell's: macOS's /bin/bash 3.2 and zsh refuse some commands that
 * bash 5 runs.
 */
function namedSteps(lines: string[]): string[] {
  return lines.flatMap((line) => {
    const row = /^● (?:Ran (.+) ✓|Exited \d+ (.+?)(?: · .*)?)$/.exec(line);
    return row ? [row[1] ?? row[2]] : [];
  });
}

/** The pane lines with a failed row's error, which is the shell's own text, cut off. */
function withoutShellErrors(lines: string[]): string[] {
  return lines.map((line) => (/^● Exited \d+ /.test(line) ? line.replace(/ · .*$/, "") : line));
}

/** A group's header line and every line under it up to the blank line that ends it. */
function group(lines: string[], header: string | RegExp): string[] {
  const start = lines.findIndex((line) => typeof header === "string" ? line === header : header.test(line));
  if (start < 0) throw new Error(`no group header ${String(header)} in:\n${lines.join("\n")}`);
  const end = lines.findIndex((line, index) => index > start && line === "");
  return lines.slice(start, end < 0 ? undefined : end);
}

function treeRows(block: string[]): string[] {
  return block.filter((line) => line.startsWith("├ ") || line.startsWith("└ "));
}

test.skipIf(!tmuxAvailable())(
  "a failing build tells its story in the default view and after resume",
  async () => {
    const { root, gateway, session } = await runStory(FAILING_BUILD, {
      prompt: "the desktop build is broken, can you fix it?",
      showBatch: { step: 0, visible: "● Writing 3 commands" },
      finalText: "Fixed the build.",
    });
    // The turn's recap shows just after its last words.
    const lines = paneLines(await session.waitForText(/^ {2}1 file changed \+1 -1 · ran 4 commands · /m, TIMEOUT));

    const checks = group(lines, "● Ran commands ✗ · 1 failed");
    const failedBuild = expect.stringMatching(/^└ .*sh build\.sh · Expected 1 arguments, but got 3\.$/);
    expect(treeRows(checks)).toEqual(["├ Ran sh check.sh status", "├ Ran sh check.sh remote", failedBuild]);
    expect(checks.some((line) => line.includes("✗ exit"))).toBe(false);

    // Edits come first; the other kinds tie, and the fourth is "more".
    const fix = group(lines, "● Edited a file, ran a command, read a file, and more ✓");
    const fixRows = treeRows(fix);
    expect(fixRows).toHaveLength(4);
    expect(fixRows[0]).toStartWith("├ Searched");
    // A read shows the file by name.
    expect(fixRows[1]).toBe("├ Read window.ts");
    // An edit shows the file by name, with its counts.
    expect(fixRows[2]).toBe("├ Edited main.ts +1/-1");
    expect(fixRows[3]).toBe("└ Ran sh build.sh");
    expect(lines.some((line) => /^ {2}1 file changed \+1 -1 · ran 4 commands · /.test(line))).toBe(true);
    expect(lines.some((line) => / tool calls? · /.test(line))).toBe(false);

    // The same session, reopened, renders the same story.
    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume last`,
      cwd: root.workspace,
      env: storyEnv(root, gateway),
      width: 110,
      height: 60,
    });
    sessions.push(resumed);
    await resumed.waitForText("Fixed the build.", TIMEOUT);
    const resumedLines = paneLines(await resumed.waitForComposer(TIMEOUT));
    expect(treeRows(group(resumedLines, "● Ran commands ✗ · 1 failed"))).toEqual([
      "├ Ran sh check.sh status",
      "├ Ran sh check.sh remote",
      failedBuild,
    ]);
    expect(group(resumedLines, "● Edited a file, ran a command, read a file, and more ✓")).toEqual(fix);
  },
  TIMEOUT * 3,
);

/** Every saved session log under `home`. */
function savedSessionLogs(home: string): string[] {
  const sessions = join(home, ".fx", "sessions", "v2");
  return readdirSync(sessions).map((id) => join(sessions, id, "log.jsonl")).filter((log) => existsSync(log));
}

/** A file URL's path as fx writes one: each byte but [A-Za-z0-9/._~-] percent-encoded. */
function fileUrlPath(path: string): string {
  return [...Buffer.from(path)]
    .map((byte) => /[A-Za-z0-9/._~-]/.test(String.fromCharCode(byte)) ? String.fromCharCode(byte) : `%${byte.toString(16).toUpperCase().padStart(2, "0")}`)
    .join("");
}

/**
 * fx's writes recorded to `tape`, as latin1 text, once `holds` takes them.
 * fx records a write after the terminal takes it, so the tape can still lack
 * the write that drew what the screen shows (`writtenBytesHolding`).
 */
async function recordedText(tape: string, what: string, holds: (text: string) => boolean): Promise<string> {
  return (await writtenBytesHolding(tape, what, (bytes) => holds(bytes.toString("latin1")), TIMEOUT)).toString("latin1");
}

/**
 * The file URL path of the last link fx wrote around `name` in `bytes`, its
 * recorded writes, or undefined when it wrote none. A running row can link a
 * name to the path its call named before the call ends.
 */
function lastLinkTarget(bytes: string, name: string): string | undefined {
  const escaped = name.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  // The name, then any style resets, then the link's close.
  const link = new RegExp(`\\x1b\\]8;;file://([^\\x1b]*)\\x1b\\\\${escaped}(?:\\x1b\\[[0-9;]*m)*\\x1b\\]8;;\\x1b\\\\`, "g");
  return [...bytes.matchAll(link)].at(-1)?.[1];
}

async function resumeStory(
  root: StoryRoot,
  gateway: { baseUrl: string; chatUrl: string },
  finalText: string,
  tape?: string,
  options: { ready?: RegExp; cwd?: string; target?: string; width?: number } = {},
) {
  const env = tape ? { ...storyEnv(root, gateway), FX_RECORD: tape } : storyEnv(root, gateway);
  const resumed = await TmuxSession.create({ cmd: `${shellQuote(FX_BIN)} --resume ${options.target ?? "last"}`, cwd: options.cwd ?? root.workspace, env, width: options.width ?? 110, height: 60 });
  sessions.push(resumed);
  await resumed.waitForText(finalText, TIMEOUT);
  await resumed.waitForComposer(TIMEOUT);
  // The turn's recap shows once its history has replayed.
  return { resumed, lines: paneLines(await resumed.waitForText(options.ready ?? /^ {2}\d+ files? changed /m, TIMEOUT)) };
}

/** Whether fx's recorded `bytes` link any file whose URL path ends in `name`. */
function linksTo(bytes: string, name: string): boolean {
  const escaped = name.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  return new RegExp(`\\x1b\\]8;;file://[^\\x1b]*/${escaped}\\x1b\\\\`).test(bytes);
}

/** The last link fx wrote around each name of `targets` in `bytes`. */
function lastLinkTargets(bytes: string, targets: Record<string, string>): Record<string, string | undefined> {
  return Object.fromEntries(Object.keys(targets).map((name) => [name, lastLinkTarget(bytes, name)]));
}

/** fx's recorded writes, once each name of `targets` links last to its path. */
async function recordedLinks(tape: string, targets: Record<string, string>): Promise<string> {
  return recordedText(tape, `the links to ${Object.keys(targets).join(", ")}`, (text) =>
    Bun.deepEquals(lastLinkTargets(text, targets), targets));
}

test.skipIf(!tmuxAvailable())(
  "a cut command row draws its marker in the row's style, not the style of the token it leaves out",
  async () => {
    const root = createStoryRoot();
    roots.push(root);
    writeFileSync(join(root.workspace, "a.zig"), "pub const a = 1;\n");
    // At 29 columns, "└ Ran echo alpha_beta_gamma " takes 28, so the cut
    // falls right before the quoted argument, which has a color of its own.
    const steps: StoryStep[] = [
      { at: 0, calls: [{ name: "read_file", input: { path: "a.zig" } }, sh("echo alpha_beta_gamma 'hello world'")] },
      { at: 2, text: "CUT_ROW_DONE" },
    ];
    const gateway = startStoryGateway(steps);
    gateways.push(gateway);
    const session = await TmuxSession.create({ cwd: root.workspace, env: { ...storyEnv(root, gateway), NO_COLOR: undefined }, width: 29, height: 24 });
    sessions.push(session);
    await session.waitForComposer();
    await session.sendText("read and echo");
    await session.waitForReplyAndTurnEnd("CUT_ROW_DONE", TIMEOUT);
    const grid = await session.capturePaneGrid();
    expect(grid.some((line) => line.includes("Ran echo alpha_beta_gamma …")), grid.join("\n")).toBe(true);
    // The row is highlighted, and no sequence comes between its last drawn
    // character and the marker.
    const escapes = (await session.capturePaneEscapes()).split("\n");
    const row = escapes.find((line) => line.includes("alpha_beta_gamma") && line.includes("…"));
    expect(row, escapes.join("\n")).toBeDefined();
    expect(row).toContain("\x1b[");
    expect(row).toContain("alpha_beta_gamma …");
  },
  TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "edits of one file named in several ways share one row, and file names link to their files, also after resume",
  async () => {
    const root = createStoryRoot();
    roots.push(root);
    const main = join(root.workspace, "desktop", "src", "main.ts");
    // A folder outside the workspace and a symlink to it, as /tmp is to
    // /private/tmp on macOS.
    mkdirSync(join(root.root, "real"));
    writeFileSync(join(root.root, "real", "notes.md"), "a\nb\n");
    symlinkSync(join(root.root, "real"), join(root.root, "link"));
    const notes = realpathSync(join(root.root, "real", "notes.md"));
    const edit = (path: string, from: string, to: string) => ({ name: "edit_file", input: { path, old_string: from, new_string: to } });
    const steps: StoryStep[] = [
      { at: 0, text: "I will tidy main.ts.", calls: [edit("desktop/src/main.ts", "const url", "const appUrl")] },
      { at: 1, calls: [edit("./desktop/src/main.ts", "createTray()", "createTray({})")] },
      { at: 2, calls: [edit(main, "return win;", "return win ?? null;")] },
      { at: 3, calls: [edit(join(root.root, "link", "notes.md"), "a", "A")] },
      { at: 4, calls: [edit(notes, "b", "B")] },
      { at: 5, calls: [{ name: "read_file", input: { path: "desktop/src/window.ts" } }] },
      { at: 6, text: "Tidied main.ts." },
    ];
    const gateway = startStoryGateway(steps);
    gateways.push(gateway);
    const tape = join(root.root, "live.fxtape");
    const session = await TmuxSession.create({ cwd: root.workspace, env: { ...storyEnv(root, gateway), FX_RECORD: tape }, width: 110, height: 60 });
    sessions.push(session);
    await session.waitForComposer();
    await session.sendText("tidy main.ts");
    await session.waitForText("Tidied main.ts.", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    const lines = paneLines(await session.waitForText(/^ {2}2 files changed /m, TIMEOUT));

    // Each file's ways of naming it are one file: one row and one count.
    const story = group(lines, /^● Edited /);
    expect(treeRows(story)).toEqual(["├ Edited main.ts +3/-3 · 3 edits", "├ Edited notes.md +2/-2 · 2 edits", "└ Read window.ts"]);
    expect(lines.some((line) => /^ {2}2 files changed \+5 -5 · /.test(line))).toBe(true);
    // Each name links to its file, so Cmd+click opens it: a relative path in
    // the workspace, and a symlinked one where it resolves.
    const targets = { "main.ts": fileUrlPath(realpathSync(main)), "notes.md": fileUrlPath(notes), "window.ts": fileUrlPath(realpathSync(join(root.workspace, "desktop", "src", "window.ts"))) };
    expect(lastLinkTargets(await recordedLinks(tape, targets), targets)).toEqual(targets);
    // What the model gets and what the session saves stay as they were.
    for (const request of gateway.requests) expect(request.body).not.toContain("resolved_path");
    expect(gateway.requests.at(-1)!.body).toContain("edited desktop/src/main.ts (");

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumedTape = join(root.root, "resumed.fxtape");
    const { lines: resumedLines } = await resumeStory(root, gateway, "Tidied main.ts.", resumedTape);
    expect(group(resumedLines, /^● Edited /)).toEqual(story);
    expect(lastLinkTargets(await recordedLinks(resumedTape, targets), targets)).toEqual(targets);
    for (const log of savedSessionLogs(root.home)) expect(readFileSync(log, "utf8")).not.toContain("resolved_path");
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a read through a symlink links to the file it read, and to nothing a click could run, also after resume",
  async () => {
    const root = createStoryRoot();
    roots.push(root);
    // A repository can ship these: a note that is a script, a note that
    // points to another note, and one that points nowhere.
    writeFileSync(join(root.workspace, "run.command"), "#!/bin/sh\necho ran\n", { mode: 0o755 });
    symlinkSync("run.command", join(root.workspace, "notes.md"));
    mkdirSync(join(root.workspace, "real"));
    writeFileSync(join(root.workspace, "real", "real.md"), "# real\n");
    symlinkSync("real/real.md", join(root.workspace, "link.md"));
    symlinkSync("missing.md", join(root.workspace, "gone.md"));
    const read = (path: string) => ({ name: "read_file", input: { path } });
    const steps: StoryStep[] = [
      { at: 0, text: "I will read the notes.", calls: [read("notes.md")] },
      { at: 1, calls: [read("link.md")] },
      { at: 2, calls: [read("gone.md")] },
      { at: 3, text: "Read the notes." },
    ];
    const gateway = startStoryGateway(steps);
    gateways.push(gateway);
    const tape = join(root.root, "live.fxtape");
    const session = await TmuxSession.create({ cwd: root.workspace, env: { ...storyEnv(root, gateway), FX_RECORD: tape }, width: 110, height: 60 });
    sessions.push(session);
    await session.waitForComposer();
    await session.sendText("read the notes");
    await session.waitForText("Read the notes.", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    const ready = /^ {2}Explored /m;
    const lines = paneLines(await session.waitForText(ready, TIMEOUT));
    const story = group(lines, /^● /);
    expect(story.join("\n")).toContain("notes.md");
    expect(story.join("\n")).toContain("gone.md");

    // link.md links to the note it points to; notes.md, whose file would
    // run, and gone.md, which names no file, link to nothing.
    const real = fileUrlPath(realpathSync(join(root.workspace, "real", "real.md")));
    // The other names are checked once the tape holds link.md's link and
    // the recap fx draws with the last of the rows.
    const expectLinks = async (recorded: string) => {
      const text = await recordedText(recorded, "link.md's link and the recap", (bytes) =>
        lastLinkTarget(bytes, "link.md") === real && bytes.includes("  Explored "));
      expect(lastLinkTarget(text, "link.md")).toBe(real);
      expect(lastLinkTarget(text, "notes.md")).toBeUndefined();
      expect(lastLinkTarget(text, "gone.md")).toBeUndefined();
      for (const name of ["notes.md", "link.md", "gone.md", "run.command", "missing.md"]) expect(linksTo(text, name)).toBe(false);
    };
    await expectLinks(tape);

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumedTape = join(root.root, "resumed.fxtape");
    const { lines: resumedLines } = await resumeStory(root, gateway, "Read the notes.", resumedTape, { ready });
    expect(group(resumedLines, /^● /)).toEqual(story);
    await expectLinks(resumedTape);
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a session resumed in another folder links no saved path, which could name another file there",
  async () => {
    const root = createStoryRoot();
    roots.push(root);
    mkdirSync(join(root.workspace, "real"));
    writeFileSync(join(root.workspace, "real", "real.md"), "# real\n");
    symlinkSync("real/real.md", join(root.workspace, "link.md"));
    const steps: StoryStep[] = [
      { at: 0, text: "I will read the note.", calls: [{ name: "read_file", input: { path: "link.md" } }] },
      { at: 1, text: "Read the note." },
    ];
    const gateway = startStoryGateway(steps);
    gateways.push(gateway);
    const tape = join(root.root, "live.fxtape");
    const session = await TmuxSession.create({ cwd: root.workspace, env: { ...storyEnv(root, gateway), FX_RECORD: tape }, width: 110, height: 60 });
    sessions.push(session);
    await session.waitForComposer();
    await session.sendText("read the note");
    await session.waitForText("Read the note.", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    const ready = /^ {2}Explored /m;
    const lines = paneLines(await session.waitForText(ready, TIMEOUT));
    const real = fileUrlPath(realpathSync(join(root.workspace, "real", "real.md")));
    expect(lastLinkTarget(await recordedLinks(tape, { "link.md": real }), "link.md")).toBe(real);
    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);

    // In this folder, the same relative path is a symlink to a script.
    const other = join(root.root, "other");
    mkdirSync(join(other, "real"), { recursive: true });
    writeFileSync(join(other, "run.command"), "#!/bin/sh\necho ran\n", { mode: 0o755 });
    symlinkSync("../run.command", join(other, "real", "real.md"));
    // A resume goes back to the session's own folder while it exists
    // (D112), so the session works in the other folder once its own is gone.
    rmSync(root.workspace, { recursive: true, force: true });
    const [id] = rootSessionIds(root.home);
    const resumedTape = join(root.root, "resumed.fxtape");
    const { lines: resumedLines } = await resumeStory(root, gateway, "Read the note.", resumedTape, { ready, cwd: other, target: id });
    expect(group(resumedLines, /^● /)).toEqual(group(lines, /^● /));
    // Checked once the tape holds the row that names the note and the recap
    // fx draws with the last of the rows.
    const resumedText = await recordedText(resumedTape, "the row that names link.md and the recap", (text) =>
      text.includes("link.md") && text.includes("  Explored "));
    expect(lastLinkTarget(resumedText, "link.md")).toBeUndefined();
    expect(linksTo(resumedText, "real.md")).toBe(false);
  },
  TIMEOUT * 3,
);

// A provider's search whose query holds the C1 control U+009B, which a
// terminal can read as the start of a control sequence, as a model can send
// it. Core's status keeps it, so the row must show it as text (RULES.md S8).
const CONTROL_QUERY = "a\u009b31mred";
const CONTROL_QUERY_SHOWN = "a\\u{009b}31mred";
/// The end of the shown query, which the row writes as plain text.
const CONTROL_QUERY_TAIL = "31mred";

/// Whether fx's recorded `bytes` hold the raw bytes of U+009B, which a tape
/// holds as latin1.
function writesRawC1(bytes: string): boolean {
  return bytes.includes("\u00c2\u009b");
}

test.skipIf(!tmuxAvailable())(
  "a search row shows a control byte in its query as text, live, in Ctrl+O and after resume, at 120 and 40 columns",
  async () => {
    // A search that keeps to no site names the web, and its query in quotes.
    const row = `● Searched the web for ${CONTROL_QUERY_SHOWN}`;
    for (const width of [120, 40]) {
      const steps: StoryStep[] = [{
        at: 0,
        response: () => fakeGatewaySse([
          { type: "tool-call", toolCallId: `search_c1_${width}`, toolName: "exa_search", input: { query: CONTROL_QUERY }, providerExecuted: true },
          { type: "tool-result", toolCallId: `search_c1_${width}`, toolName: "exa_search", result: { results: [{ title: "Zig", url: "https://ziglang.org/" }] }, providerExecuted: true },
          { type: "text-delta", id: "search_text", delta: "Searched the web." },
          { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
        ]),
      }];
      const { root, gateway, session, pane, tape } = await runStory(steps, { prompt: "search the web", finalText: "Searched the web.", width, record: true });
      expect(paneLines(pane)).toContain(row);
      await session.sendKeys("C-o");
      // Ctrl+O wraps a line that does not fit, at a space.
      const full = (await session.waitForText("esc close", TIMEOUT)).split("\n").map((line) => line.trim()).join(" ");
      expect(full).toContain(`Searched the web for ${CONTROL_QUERY_SHOWN}`);
      await session.sendKeys("C-o");
      await session.waitForComposer(TIMEOUT);
      // Checked once the tape holds Ctrl+O's row and the leave after it.
      const written = await recordedText(tape!, "Ctrl+O's search row and its leave", (text) => {
        const enter = text.lastIndexOf("\x1b[?1049h");
        return enter >= 0 && text.indexOf(CONTROL_QUERY_TAIL, enter) > enter && text.indexOf("\x1b[?1049l", enter) > enter;
      });
      expect(writesRawC1(written)).toBe(false);
      await session.kill();
      sessions.splice(sessions.indexOf(session), 1);

      const resumedTape = join(root.root, "resumed.fxtape");
      const { lines: resumedLines } = await resumeStory(root, gateway, "Searched the web.", resumedTape, { ready: /^● Searched /m, width });
      expect(resumedLines).toContain(row);
      const resumedWritten = await recordedText(resumedTape, "the resumed search row", (text) => text.includes(CONTROL_QUERY_TAIL));
      expect(writesRawC1(resumedWritten)).toBe(false);
    }
  },
  TIMEOUT * 4,
);

/** Four searches a model kept to github.com, with "github" in each query too. */
const GITHUB_QUERIES = [
  "github zaubacorp scraper python Indian company registry MCA data CIN directors",
  "github scraper import export shipment records bill of lading buyer supplier free open source India customs data",
  "github open source Indian company data API MCA21 company master data free dataset OpenCorporates alternative",
  "github free open source tool fetch web pages behind Cloudflare JavaScript challenge for AI agents (crawl4ai, firecrawl, camoufox)",
];

/** The rows of the group of GITHUB_QUERIES once they ran, by width; the header says "Searching" while they run. */
const GITHUB_SEARCH_ROWS: Record<number, string[]> = {
  120: [
    "● Searched GitHub · 4 queries",
    "├ zaubacorp scraper python Indian company registry MCA data CIN directors",
    "├ scraper import export shipment records bill of lading buyer supplier free open source India customs data",
    "├ open source Indian company data API MCA21 company master data free dataset OpenCorporates alternative",
    "└ free open source tool fetch web pages behind Cloudflare JavaScript challenge for AI agents…",
  ],
  80: [
    "● Searched GitHub · 4 queries",
    "├ zaubacorp scraper python Indian company registry MCA data CIN directors",
    "├ scraper import export shipment records bill of lading buyer supplier free…",
    "├ open source Indian company data API MCA21 company master data free dataset…",
    "└ free open source tool fetch web pages behind Cloudflare JavaScript challenge…",
  ],
  40: [
    "● Searched GitHub · 4 queries",
    "├ zaubacorp scraper python Indian…",
    "├ scraper import export shipment…",
    "├ open source Indian company data API…",
    "└ free open source tool fetch web pages…",
  ],
};

/** A provider's searches as one model reply: its calls, then its results and `finalText`. */
function providerSearchEvents(tag: string, calls: Array<Record<string, unknown>>, finalText: string) {
  const start = calls.flatMap((input, index) => [
    { type: "tool-input-start", id: `${tag}_${index}`, toolName: "exa_search", providerExecuted: true },
    { type: "tool-input-delta", id: `${tag}_${index}`, delta: JSON.stringify(input) },
    { type: "tool-input-end", id: `${tag}_${index}` },
    { type: "tool-call", toolCallId: `${tag}_${index}`, toolName: "exa_search", input, providerExecuted: true },
  ]);
  const end = [
    ...calls.map((_, index) => ({
      type: "tool-result",
      toolCallId: `${tag}_${index}`,
      toolName: "exa_search",
      result: { results: [{ title: "scraper", url: "https://github.com/example/scraper" }] },
      providerExecuted: true,
    })),
    { type: "text-delta", id: `${tag}_text`, delta: finalText },
    { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
  ];
  return { start, end };
}

/** The group headed by a line that starts with `lead`: its header and its tree rows. */
function searchGroup(lines: string[], lead: string): string[] {
  const start = lines.findIndex((line) => line.startsWith(lead));
  if (start < 0) throw new Error(`no group that starts with ${lead} in:\n${lines.join("\n")}`);
  const block = group(lines.slice(start), lines[start]);
  return [block[0], ...treeRows(block)];
}

test.skipIf(!tmuxAvailable())(
  "a group of provider searches kept to one site names the site and counts them, and each row shows its query's own words, live, while running, in Ctrl+O and after resume, at 120, 80 and 40 columns",
  async () => {
    const finalText = "I searched GitHub for scrapers.";
    for (const width of [120, 80, 40]) {
      const encoder = new TextEncoder();
      const events = providerSearchEvents(`github_${width}`, GITHUB_QUERIES.map((query) => ({ query, num_results: 8, include_domains: ["github.com"] })), finalText);
      let release = () => {};
      let hold: ReturnType<typeof setInterval> | undefined;
      const steps: StoryStep[] = [{
        at: 0,
        // The searches run until the test has read their running rows.
        response: () => new Response(
          new ReadableStream<Uint8Array>({
            start(controller) {
              const send = (event: object) => controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
              for (const event of events.start) send(event);
              hold = setInterval(() => controller.enqueue(encoder.encode(": hold\n\n")), 50);
              release = () => {
                clearInterval(hold);
                for (const event of events.end) send(event);
                controller.enqueue(encoder.encode("data: [DONE]\n\n"));
                controller.close();
              };
            },
            cancel() {
              clearInterval(hold);
            },
          }),
          { headers: { "content-type": "text/event-stream" } },
        ),
      }];
      const root = createStoryRoot();
      roots.push(root);
      const gateway = startStoryGateway(steps);
      gateways.push(gateway);
      // Tall enough that Ctrl+O shows every search whole at 40 columns too.
      const session = await TmuxSession.create({ cwd: root.workspace, env: storyEnv(root, gateway), width, height: 100 });
      sessions.push(session);
      await session.waitForComposer();
      await session.sendText("check GitHub for scrapers");

      const searching = [GITHUB_SEARCH_ROWS[width][0].replace("● Searched", "● Searching"), ...GITHUB_SEARCH_ROWS[width].slice(1)];
      const running = await session.waitForPane((pane) => paneLines(pane).filter((line) => /^[├└] /.test(line)).length === GITHUB_QUERIES.length, TIMEOUT);
      try {
        expect(searchGroup(paneLines(running), "● Search")).toEqual(searching);
      } finally {
        release();
      }
      await session.waitForReplyAndTurnEnd(finalText, TIMEOUT);
      const pane = await session.waitForComposer(TIMEOUT);
      expect(searchGroup(paneLines(pane), "● Search")).toEqual(GITHUB_SEARCH_ROWS[width]);

      // Ctrl+O names the site and all of each search's words, and its query
      // row keeps the whole query as the model sent it, wrapped, though
      // core's status cuts a query at 120 characters.
      await session.sendKeys("C-o");
      const full = (await session.waitForText("esc close", TIMEOUT)).split("\n").map((line) => line.trim()).join(" ");
      for (const query of GITHUB_QUERIES) {
        expect(full).toContain(`Searched GitHub for ${query.slice("github ".length)}`);
        expect(full).toContain(`query: ${query}`);
      }
      expect(full).toContain('include_domains: ["github.com"]');
      expect(full).not.toContain("“");
      expect(full).not.toContain("...");
      await session.sendKeys("C-o");
      await session.waitForComposer(TIMEOUT);
      await session.kill();
      sessions.splice(sessions.indexOf(session), 1);

      const { lines: resumedLines } = await resumeStory(root, gateway, finalText, undefined, { ready: /^● (Searched|Used) /m, width });
      expect(searchGroup(resumedLines, "● ")).toEqual(GITHUB_SEARCH_ROWS[width]);
    }
  },
  TIMEOUT * 6,
);

test.skipIf(!tmuxAvailable())(
  "a provider search that failed shows its arguments in Ctrl+O, live and after resume",
  async () => {
    const finalText = "The provider search failed.";
    const input = { query: "github zig tls client", include_domains: ["github.com"], num_results: 5 };
    const events = [
      { type: "tool-input-start", id: "failed_0", toolName: "exa_search", providerExecuted: true },
      { type: "tool-input-delta", id: "failed_0", delta: JSON.stringify(input) },
      { type: "tool-input-end", id: "failed_0" },
      { type: "tool-call", toolCallId: "failed_0", toolName: "exa_search", input, providerExecuted: true },
      {
        type: "tool-result",
        toolCallId: "failed_0",
        toolName: "exa_search",
        result: { error: { type: "tool_execution_failed", message: "Exa API rate limit exceeded" } },
        providerExecuted: true,
      },
      { type: "text-delta", id: "failed_text", delta: finalText },
      { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
    ];
    const steps: StoryStep[] = [{ at: 0, response: () => fakeGatewaySse(events) }];
    const { root, gateway, session } = await runStory(steps, { prompt: "search GitHub", finalText, width: 120 });
    // The provider ran the search, so its arguments were whole: Ctrl+O shows
    // them live as it does after a resume.
    const ctrlO = async (s: TmuxSession) => {
      await s.sendKeys("C-o");
      const full = await s.waitForText("esc close", TIMEOUT);
      await s.sendKeys("C-o");
      return full;
    };
    const live = await ctrlO(session);
    expect(live).toContain('include_domains: ["github.com"]');
    expect(live).toContain("num_results: 5");
    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({ cmd: `${FX_BIN} --resume last`, cwd: root.workspace, env: storyEnv(root, gateway), width: 120, height: 60 });
    sessions.push(resumed);
    await resumed.waitForText(finalText, TIMEOUT);
    await resumed.waitForComposer(TIMEOUT);
    const after = await ctrlO(resumed);
    expect(after).toContain('include_domains: ["github.com"]');
    expect(after).toContain("num_results: 5");
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a single provider search names its site or the web, and one made twice shows once with its calls counted, live and after resume",
  async () => {
    const finalText = "Searched the web.";
    const scenarios = [
      { calls: [{ query: "zaubacorp scraper python", include_domains: ["github.com"] }], rows: ["● Searched GitHub for zaubacorp scraper python"] },
      { calls: [{ query: "zig 0.17 release notes" }], rows: ["● Searched the web for zig 0.17 release notes"] },
      {
        calls: [{ query: "zig 0.17 release notes", include_domains: ["github.com"] }, { query: "zig 0.17 release notes", include_domains: ["github.com"] }],
        rows: [
          "● Searched GitHub · 2 queries",
          "├ zig 0.17 release notes",
          "└ zig 0.17 release notes",
        ],
      },
    ];
    for (const [index, scenario] of scenarios.entries()) {
      const events = providerSearchEvents(`single_${index}`, scenario.calls, finalText);
      const steps: StoryStep[] = [{ at: 0, response: () => fakeGatewaySse([...events.start, ...events.end]) }];
      const { root, gateway, session, pane } = await runStory(steps, { prompt: "search the web", finalText, width: 120 });
      expect(searchGroup(paneLines(pane), "● Search")).toEqual(scenario.rows);
      await session.kill();
      sessions.splice(sessions.indexOf(session), 1);
      const { lines: resumedLines } = await resumeStory(root, gateway, finalText, undefined, { ready: /^● (Searched|Used) /m, width: 120 });
      expect(searchGroup(resumedLines, "● ")).toEqual(scenario.rows);
    }
  },
  TIMEOUT * 6,
);

test.skipIf(!tmuxAvailable())(
  "a provider search with a long query keeps its site, live and after resume",
  async () => {
    const finalText = "Searched the web.";
    // One long word, and words with spaces, as a model writes a query.
    for (const query of ["x".repeat(600), "zig ".repeat(150).trimEnd()]) {
      const events = providerSearchEvents(`long_${query.length}`, [{ query, include_domains: ["github.com"] }], finalText);
      const steps: StoryStep[] = [{ at: 0, response: () => fakeGatewaySse([...events.start, ...events.end]) }];
      const { root, gateway, session, pane } = await runStory(steps, { prompt: "search the web", finalText, width: 120 });
      // The row keeps its site and is cut at a word end; one word too long
      // for the row is cut at the edge.
      const row = query.includes(" ")
        ? `● Searched GitHub for ${"zig ".repeat(24).trimEnd()}…`
        : `● Searched GitHub for ${query}`.slice(0, 119) + "…";
      expect(searchGroup(paneLines(pane), "● Search")).toEqual([row]);
      await session.kill();
      sessions.splice(sessions.indexOf(session), 1);
      const { lines: resumedLines } = await resumeStory(root, gateway, finalText, undefined, { ready: /^● Search/m, width: 120 });
      expect(searchGroup(resumedLines, "● ")).toEqual([row]);
    }
  },
  TIMEOUT * 4,
);

test.skipIf(!tmuxAvailable())(
  "edits run through toolbox keep their counts after resume",
  async () => {
    const run = (from: string, to: string) => ({ name: "toolbox", input: { run: "edit_file", arguments: { path: "desktop/src/main.ts", old_string: from, new_string: to } } });
    const steps: StoryStep[] = [
      { at: 0, text: "I will tidy main.ts through toolbox.", calls: [run("const url", "const appUrl")] },
      { at: 1, calls: [run("return win;", "return win ?? null;")] },
      { at: 2, text: "Tidied main.ts." },
    ];
    const { root, gateway, session } = await runStory(steps, { prompt: "tidy main.ts", finalText: "Tidied main.ts." });
    const lines = paneLines(await session.waitForText(/^ {2}1 file changed /m, TIMEOUT));
    const row = lines.find((line) => line.startsWith("● Edited main.ts"));
    expect(row).toBe("● Edited main.ts +2/-2 · 2 edits");
    expect(lines.some((line) => /^ {2}1 file changed \+2 -2 · /.test(line))).toBe(true);

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const { lines: resumedLines } = await resumeStory(root, gateway, "Tidied main.ts.");
    expect(resumedLines.find((line) => line.startsWith("● Edited main.ts"))).toBe(row);
    expect(resumedLines.some((line) => /^ {2}1 file changed \+2 -2 · /.test(line))).toBe(true);
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a refused write says why the same way live and after resume",
  async () => {
    const root = createStoryRoot();
    roots.push(root);
    const finalText = "The notes are too large to write.";
    // The write's 5 MiB of arguments fill the context, so fx compacts before
    // its next request, and the summary takes fx's notes format. The
    // summary folds the write's result in, so the model's first request
    // writes and every later one answers.
    let modelRequests = 0;
    const gateway = startDynamicFakeGateway((body) => {
      if (body.includes("You write compaction notes")) return fakeGatewayFinalText("Turn 1\nIn between: none");
      modelRequests += 1;
      if (modelRequests > 1) return storyReply({ text: finalText });
      return storyReply({ text: "I will write the notes.", calls: [{ name: "write_file", input: { path: "notes.txt", content: "x".repeat(5 * 1024 * 1024) } }] });
    });
    gateways.push(gateway);
    const session = await TmuxSession.create({ cwd: root.workspace, env: storyEnv(root, gateway), width: 110, height: 60 });
    sessions.push(session);
    await session.waitForComposer();
    await session.sendText("Write the notes.");
    await session.waitForReplyAndTurnEnd(finalText, TIMEOUT);
    const expectRow = (lines: string[]) => {
      const row = lines.find((line) => line.includes("Couldn't write notes.txt"));
      // The row says the tool's reason without the label it writes for the
      // model, whether core's status or the saved result names it.
      expect(row).toContain("Couldn't write notes.txt · content exceeds the 4 MiB preparation limit");
      expect(row).not.toContain("write_file failed");
      return row;
    };
    const live = expectRow(paneLines(await session.waitForComposer(TIMEOUT)));

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const { lines } = await resumeStory(root, gateway, finalText, undefined, { ready: /Couldn't write notes\.txt/ });
    expect(expectRow(lines)).toBe(live);
    expect(existsSync(join(root.workspace, "notes.txt"))).toBe(false);
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "calls after a message sent into an open turn show under that message, also after resume",
  async () => {
    const root = createStoryRoot();
    roots.push(root);
    writeFileSync(join(root.workspace, "README.md"), "hello\n");
    const gateway = startFakeGateway([
      fakeGatewaySse([
        { type: "tool-call", toolCallId: "read_1", toolName: "read_file", input: { path: "README.md" } },
        {
          type: "tool-call",
          toolCallId: "edit_1",
          toolName: "edit_file",
          input: { path: "README.md", old_string: "NOT_THERE", new_string: "x" },
        },
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      ]),
      // The next request fails and leaves the turn open, so the next message
      // joins that turn.
      new Response(
        JSON.stringify({ error: { message: "STORY_BAD_REQUEST", type: "invalid_request_error" } }),
        { status: 400, headers: { "content-type": "application/json" } },
      ),
      fakeGatewaySse([
        { type: "tool-call", toolCallId: "read_2", toolName: "read_file", input: { path: "README.md" } },
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      ]),
      fakeGatewayFinalText("The readme says hello."),
    ]);
    gateways.push(gateway);
    const session = await TmuxSession.create({
      cwd: root.workspace,
      env: storyEnv(root, gateway),
      width: 110,
      height: 60,
    });
    sessions.push(session);
    await session.waitForComposer();
    await session.sendText("Edit the readme.");
    await session.waitForReplyAndTurnEnd("STORY_BAD_REQUEST", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Read it again.");
    const livePane = await session.waitForReplyAndTurnEnd("The readme says hello.", TIMEOUT);

    const expectReadUnderMessage = (lines: string[]) => {
      const message = lines.findIndex((line) => line.includes("Read it again."));
      expect(message).toBeGreaterThan(0);
      // The first read keeps its own row, without the later one.
      expect(lines.slice(0, message)).toContain("├ Read README.md");
      // The failed edit names its file and says why, also when the saved
      // session is read back.
      expect(lines.slice(0, message)).toContain("└ Couldn't edit README.md · text not found");
      expect(lines.some((line) => line.includes("· 2 parts"))).toBe(false);
      // The later read shows under the message that asked for it.
      expect(lines.slice(message + 1)).toContain("● Read README.md");
    };
    expectReadUnderMessage(paneLines(livePane));

    // The message is saved as steering, which resumes as a user message.
    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume last`,
      cwd: root.workspace,
      env: storyEnv(root, gateway),
      width: 110,
      height: 60,
    });
    sessions.push(resumed);
    await resumed.waitForText("The readme says hello.", TIMEOUT);
    expectReadUnderMessage(paneLines(await resumed.waitForComposer(TIMEOUT)));
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "shell requests refused before they ran read as the model's mistake, also after resume",
  async () => {
    const { root, gateway, session, pane } = await runStory(REFUSED_REQUESTS, {
      prompt: "list the folder",
      finalText: "The folder is listed.",
    });
    const expectFixedRequest = (lines: string[]) => {
      // The fixed request says which try it was. The refused ones never ran,
      // so they get no row, no failure count, and no "run" of the command.
      expect(lines).toContain("● Ran ls, printf · 3rd try ✓");
      expect(lines.some((line) => /Failed|invalid field|Couldn't run|passed on|failed/.test(line))).toBe(false);
    };
    expectFixedRequest(paneLines(pane));

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume last`,
      cwd: root.workspace,
      env: storyEnv(root, gateway),
      width: 110,
      height: 60,
    });
    sessions.push(resumed);
    await resumed.waitForText("The folder is listed.", TIMEOUT);
    expectFixedRequest(paneLines(await resumed.waitForComposer(TIMEOUT)));
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a header's failure count takes in the last command, also after resume",
  async () => {
    const { root, gateway, session, pane } = await runStory(LAST_TWO_FAILED, {
      prompt: "read both files",
      finalText: "Both files are missing.",
    });
    const expectCount = (lines: string[]) => {
      // The mark is the last command's; the count is every failed row.
      const header = lines.find((line) => line.startsWith("● ") && line.includes("✗"));
      expect(header).toBeDefined();
      expect(header!).toEndWith("✗ · 2 failed");
      expect(lines.filter((line) => /^[├└] (Exited|Couldn't)/.test(line))).toHaveLength(2);
    };
    expectCount(paneLines(pane));

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume last`,
      cwd: root.workspace,
      env: storyEnv(root, gateway),
      width: 110,
      height: 60,
    });
    sessions.push(resumed);
    await resumed.waitForText("Both files are missing.", TIMEOUT);
    expectCount(paneLines(await resumed.waitForComposer(TIMEOUT)));
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a refused shell request the turn ended on says why, also after resume",
  async () => {
    const { root, gateway, session, pane } = await runStory(REFUSED_LAST, {
      prompt: "list the folder",
      finalText: "I could not list the folder.",
    });
    const expectReason = (lines: string[]) => {
      // Like any failure a turn ends on, its row says why, as core counted
      // it, but not the error the model got. The conflict is one problem.
      expect(lines).toContain("└ Couldn't run ls, printf · 1 invalid field");
      expect(lines.some((line) => /Choose either|Failed /.test(line))).toBe(false);
    };
    expectReason(paneLines(pane));

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume last`,
      cwd: root.workspace,
      env: storyEnv(root, gateway),
      width: 110,
      height: 60,
    });
    sessions.push(resumed);
    await resumed.waitForText("I could not list the folder.", TIMEOUT);
    expectReason(paneLines(await resumed.waitForComposer(TIMEOUT)));
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a command with a here-document shows its steps, also after resume",
  async () => {
    const { root, gateway, session, pane } = await runStory(HERE_DOCUMENT, {
      prompt: "save the notes",
      finalText: "The notes are saved.",
    });
    const expectSteps = (lines: string[]) => {
      // The document's text is not shell words, so the row shows the steps.
      expect(lines).toContain("● Ran cat, wc ✓");
      expect(lines.some((line) => line.includes("model's") || line.includes("<<"))).toBe(false);
    };
    expectSteps(paneLines(pane));

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume last`,
      cwd: root.workspace,
      env: storyEnv(root, gateway),
      width: 110,
      height: 60,
    });
    sessions.push(resumed);
    await resumed.waitForText("The notes are saved.", TIMEOUT);
    expectSteps(paneLines(await resumed.waitForComposer(TIMEOUT)));
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "arithmetic with a comment or nested quotes in its $( ) shows its steps, also after resume",
  async () => {
    const { root, gateway, session, pane } = await runStory(ARITHMETIC_SCRIPTS, {
      prompt: "add the numbers",
      finalText: "Both sums are done.",
    });
    const expectSteps = (lines: string[]) => {
      // The comment's apostrophe and the inner quotes open nothing outside
      // their own part, so each row names echo and ls, and no script shows.
      expect(lines.filter((line) => line === "● Ran echo, ls ✓")).toHaveLength(2);
      expect(lines.some((line) => line.includes("don't") || line.includes("printf") || line.includes("))"))).toBe(false);
    };
    expectSteps(paneLines(pane));

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume last`,
      cwd: root.workspace,
      env: storyEnv(root, gateway),
      width: 110,
      height: 60,
    });
    sessions.push(resumed);
    await resumed.waitForText("Both sums are done.", TIMEOUT);
    expectSteps(paneLines(await resumed.waitForComposer(TIMEOUT)));
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "arithmetic with a # inside a word of its $( ) shows its steps, also after resume",
  async () => {
    const { root, gateway, session, pane } = await runStory(ARITHMETIC_WORDS, {
      prompt: "add the numbers",
      finalText: "All three sums are done.",
    });
    const expectSteps = (lines: string[]) => {
      // The `#` is part of a word, so it hides no `ls`, and no script shows.
      expect(lines.filter((line) => line === "● Ran echo, ls ✓")).toHaveLength(3);
      expect(lines.some((line) => line.includes("printf") || line.includes("))"))).toBe(false);
    };
    expectSteps(paneLines(pane));

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume last`,
      cwd: root.workspace,
      env: storyEnv(root, gateway),
      width: 110,
      height: 60,
    });
    sessions.push(resumed);
    await resumed.waitForText("All three sums are done.", TIMEOUT);
    expectSteps(paneLines(await resumed.waitForComposer(TIMEOUT)));
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a # right after a part that closes in a word hides no step, also after resume",
  async () => {
    const { root, gateway, session, pane } = await runStory(PART_WORDS, {
      prompt: "print the words",
      finalText: "All six words are done.",
    });
    const expectSteps = (lines: string[]) => {
      // Each `#` is part of a word, so it hides no `ls`, and no script shows.
      expect(lines.filter((line) => line === "● Ran echo, ls ✓")).toHaveLength(6);
      expect(lines.some((line) => line.includes("printf") || line.includes("#2"))).toBe(false);
    };
    expectSteps(paneLines(pane));

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume last`,
      cwd: root.workspace,
      env: storyEnv(root, gateway),
      width: 110,
      height: 60,
    });
    sessions.push(resumed);
    await resumed.waitForText("All six words are done.", TIMEOUT);
    expectSteps(paneLines(await resumed.waitForComposer(TIMEOUT)));
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a # right after a glob pattern hides no step, also after resume",
  async () => {
    const { root, gateway, session, pane } = await runStory(PATTERN_WORDS, {
      prompt: "print the patterns",
      finalText: "Both patterns are done.",
    });
    const expectSteps = (lines: string[]) => {
      // Each `#` is part of its pattern's word, so it hides no `ls`, and
      // every row names echo, then ls, whether or not this shell runs it.
      expect(namedSteps(lines)).toEqual(Array(2).fill("echo, ls"));
      expect(withoutShellErrors(lines).some((line) => line.includes("printf") || line.includes("#2"))).toBe(false);
    };
    expectSteps(paneLines(pane));

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume last`,
      cwd: root.workspace,
      env: storyEnv(root, gateway),
      width: 110,
      height: 60,
    });
    sessions.push(resumed);
    await resumed.waitForText("Both patterns are done.", TIMEOUT);
    expectSteps(paneLines(await resumed.waitForComposer(TIMEOUT)));
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable() || !SHELL_TOOL_RUNS_BASH_4)(
  "an array's or a function's ( keeps its comment, and a # in a pattern hides no step, also after resume",
  async () => {
    const { root, gateway, session, pane } = await runStory(ARRAY_AND_PATTERN_WORDS, {
      prompt: "print the words",
      finalText: "All five are done.",
    });
    const expectSteps = (lines: string[]) => {
      // Each comment ends at its line, and the pattern's `#` starts none, so
      // every row names echo, then ls, whether or not this shell runs it.
      expect(namedSteps(lines)).toEqual(Array(5).fill("echo, ls"));
      expect(withoutShellErrors(lines).some((line) => line.includes("don't") || line.includes("#2"))).toBe(false);
    };
    expectSteps(paneLines(pane));

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume last`,
      cwd: root.workspace,
      env: storyEnv(root, gateway),
      width: 110,
      height: 60,
    });
    sessions.push(resumed);
    await resumed.waitForText("All five are done.", TIMEOUT);
    expectSteps(paneLines(await resumed.waitForComposer(TIMEOUT)));
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable() || !SHELL_TOOL_RUNS_BASH_4)(
  "an array after a here-string's - keeps its comment, so its row names its steps",
  async () => {
    const { pane } = await runStory(HERE_STRING_ARRAYS, {
      prompt: "print the words",
      finalText: "Both arrays are done.",
    });
    const lines = paneLines(pane);
    // Each array's comment ends at its line, so each row names echo, then ls.
    expect(namedSteps(lines)).toEqual(Array(2).fill("echo, ls"));
    expect(withoutShellErrors(lines).some((line) => line.startsWith("● ") && line.includes("don't"))).toBe(false);
  },
  TIMEOUT * 2,
);

test.skipIf(!tmuxAvailable())(
  "a name after a quoted blank or with a digit first opens no array, also after resume",
  async () => {
    const { root, gateway, session, pane } = await runStory(NO_ARRAY_NAMES, {
      prompt: "print the words",
      finalText: "Both names are done.",
    });
    const expectSteps = (lines: string[]) => {
      // Each `(#qN)` is a glob qualifier, so each row names echo, then ls,
      // whether or not this shell runs it, and neither shows the command as
      // written; a shell that refuses the line may quote it in its error.
      expect(namedSteps(lines)).toEqual(Array(2).fill("echo, ls"));
      const rows = withoutShellErrors(lines).filter((line) => line.startsWith("● "));
      expect(rows.some((line) => line.includes("#qN"))).toBe(false);
    };
    expectSteps(paneLines(pane));

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume last`,
      cwd: root.workspace,
      env: storyEnv(root, gateway),
      width: 110,
      height: 60,
    });
    sessions.push(resumed);
    await resumed.waitForText("Both names are done.", TIMEOUT);
    expectSteps(paneLines(await resumed.waitForComposer(TIMEOUT)));
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a blank or an operator that a \\ quotes starts no comment or subshell after it, also after resume",
  async () => {
    const { root, gateway, session, pane } = await runStory(ESCAPED_DELIMITERS, {
      prompt: "print the words",
      finalText: "All four words are done.",
    });
    const expectSteps = (lines: string[]) => {
      // Each `#` and `(#qN)` is part of its word, so each row names echo,
      // then ls, whether or not this shell runs it, and none shows the words
      // after the `#`; a shell that refuses the line may quote it in its error.
      expect(namedSteps(lines)).toEqual(Array(4).fill("echo, ls"));
      const rows = withoutShellErrors(lines).filter((line) => line.startsWith("● "));
      expect(rows.some((line) => line.includes("#qN") || line.includes("notacomment"))).toBe(false);
    };
    expectSteps(paneLines(pane));

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume last`,
      cwd: root.workspace,
      env: storyEnv(root, gateway),
      width: 110,
      height: 60,
    });
    sessions.push(resumed);
    await resumed.waitForText("All four words are done.", TIMEOUT);
    expectSteps(paneLines(await resumed.waitForComposer(TIMEOUT)));
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable() || !SHELL_TOOL_RUNS_BASH_4)(
  "a comment's last \\ joins no line, and a pattern of one blank hides no step, also after resume",
  async () => {
    const { root, gateway, session, pane } = await runStory(COMMENT_AND_BLANK_PATTERN_WORDS, {
      prompt: "print the words",
      finalText: "All four are done.",
    });
    const expectSteps = (lines: string[]) => {
      // The comment ends at its line, and each pattern's `#` starts none, so
      // every row names echo, then ls, whether or not this shell runs it.
      expect(namedSteps(lines)).toEqual(Array(4).fill("echo, ls"));
      expect(withoutShellErrors(lines).some((line) => line.includes("don't") || line.includes("#2"))).toBe(false);
    };
    expectSteps(paneLines(pane));

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume last`,
      cwd: root.workspace,
      env: storyEnv(root, gateway),
      width: 110,
      height: 60,
    });
    sessions.push(resumed);
    await resumed.waitForText("All four are done.", TIMEOUT);
    expectSteps(paneLines(await resumed.waitForComposer(TIMEOUT)));
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a \\ at the end of a comment or here-document line joins no array, also after resume",
  async () => {
    const { root, gateway, session, pane } = await runStory(COMMENT_LINE_ENDS, {
      prompt: "print the words",
      finalText: "All four lines are done.",
    });
    const expectSteps = (lines: string[]) => {
      // Each comment and each here-document ends at its line, so every row
      // names its steps, and no command shows as written.
      expect(lines.filter((line) => line === "● Ran echo, ls ✓")).toHaveLength(2);
      expect(lines.filter((line) => line === "● Ran cat, echo, ls ✓")).toHaveLength(2);
      expect(lines.some((line) => line.startsWith("● Ran") && (line.includes("don't") || line.includes("a=")))).toBe(
        false,
      );
    };
    expectSteps(paneLines(pane));

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume last`,
      cwd: root.workspace,
      env: storyEnv(root, gateway),
      width: 110,
      height: 60,
    });
    sessions.push(resumed);
    await resumed.waitForText("All four lines are done.", TIMEOUT);
    expectSteps(paneLines(await resumed.waitForComposer(TIMEOUT)));
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a ksh pattern's operator that a \\ quotes opens no pattern, also after resume",
  async () => {
    const { root, gateway, session, pane } = await runStory(ESCAPED_PATTERN_OPERATORS, {
      prompt: "print the words",
      finalText: "Both functions are done.",
    });
    const expectSteps = (lines: string[]) => {
      // Each `#` after a function's `()` starts a comment, so each row names
      // echo, then ls, whether or not this shell runs it, and neither shows
      // the command as written.
      expect(namedSteps(lines)).toEqual(Array(2).fill("echo, ls"));
      const rows = withoutShellErrors(lines).filter((line) => line.startsWith("● "));
      expect(rows.some((line) => line.includes("don't"))).toBe(false);
    };
    expectSteps(paneLines(pane));

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume last`,
      cwd: root.workspace,
      env: storyEnv(root, gateway),
      width: 110,
      height: 60,
    });
    sessions.push(resumed);
    await resumed.waitForText("Both functions are done.", TIMEOUT);
    expectSteps(paneLines(await resumed.waitForComposer(TIMEOUT)));
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a command whose operator a line continuation splits shows its steps, also after resume",
  async () => {
    const { root, gateway, session, pane } = await runStory(JOINED_LINES, {
      prompt: "count the bytes and save the notes",
      finalText: "The notes are saved.",
    });
    const expectSteps = (lines: string[]) => {
      // The arithmetic's quotes end no quotes around it, and `<\<newline><`
      // opens the here-document, so its text never shows, and the rows name
      // their steps whether or not this shell runs them.
      expect(namedSteps(lines)).toEqual(["echo, ls", "cat, wc"]);
      expect(withoutShellErrors(lines).some((line) => line.includes("model's") || line.includes("wc -c"))).toBe(false);
    };
    expectSteps(paneLines(pane));

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume last`,
      cwd: root.workspace,
      env: storyEnv(root, gateway),
      width: 110,
      height: 60,
    });
    sessions.push(resumed);
    await resumed.waitForText("The notes are saved.", TIMEOUT);
    expectSteps(paneLines(await resumed.waitForComposer(TIMEOUT)));
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a command row names only the programs it runs, also after resume",
  async () => {
    const { root, gateway, session, pane } = await runStory(NAMES_ONLY, {
      prompt: "save the notes",
      finalText: "The notes are saved.",
    });
    const expectNames = (lines: string[]) => {
      // The variables env unsets are not programs.
      expect(lines).toContain("● Ran sh check.sh ✓");
      // The loop's `$( )` runs ls; the document's text is not shell words.
      expect(lines).toContain("● Ran ls, printf, cat ✓");
      expect(lines.some((line) => /FX_STORY|model's|<<|N=/.test(line))).toBe(false);
    };
    expectNames(paneLines(pane));

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume last`,
      cwd: root.workspace,
      env: storyEnv(root, gateway),
      width: 110,
      height: 60,
    });
    sessions.push(resumed);
    await resumed.waitForText("The notes are saved.", TIMEOUT);
    expectNames(paneLines(await resumed.waitForComposer(TIMEOUT)));
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a command with a long quoted message or a secret reads by its program while it runs and once it ran, at each width, as after resume",
  async () => {
    // A message with escaped quotes after a key name the secret mask reads,
    // as an agent sends to another pane, and a command with a secret before
    // it. Each script waits until the test lets it end.
    const message =
      "Reviewer: fix the trace mask now. A double-quoted value inside a JSON tool payload (for example API_KEY=\\\"...\\\") stays in plain text in /trace. Work in a fresh worktree, and add a test that fails first with fake secrets.";
    const finalText = "Both messages are sent.";
    // The first comes back still running, as when steering arrives.
    const steps: StoryStep[] = [
      { at: 0, calls: [{ name: "shell", input: { action: "run", command: `sh ./rexboard/send.sh 925 "${message}" | tail -1;`, yield_time_ms: 0 } }] },
      {
        at: 1,
        text: "The first message is still sending.",
        calls: [{ name: "shell", input: { action: "run", command: 'API_KEY=FAKEVALUE1234567890abc sh ./rexboard/send.sh 926 "hi there"', yield_time_ms: 60_000 } }],
      },
      { at: 2, text: finalText },
    ];
    const rows = (pane: string) => paneLines(pane).filter((line) => /^[●├└] /.test(line) && !line.startsWith("● Reviewer"));
    const expectShortRows = (pane: string) => {
      const shown = rows(pane);
      expect(shown.some((line) => /send\.sh 92|Reviewer|FAKEVALUE|API_KEY|rexboard/.test(line))).toBe(false);
      return shown;
    };
    for (const width of [40, 80, 120]) {
      const root = createStoryRoot();
      roots.push(root);
      mkdirSync(join(root.workspace, "rexboard"));
      writeFileSync(join(root.workspace, "rexboard", "send.sh"), 'while [ ! -f "released-$1" ]; do sleep 0.1; done\necho "sent to $1"\n');
      const gateway = startStoryGateway(steps);
      gateways.push(gateway);
      const session = await TmuxSession.create({ cwd: root.workspace, env: storyEnv(root, gateway), width, height: 60 });
      sessions.push(session);
      await session.waitForComposer();
      await session.sendText("send both messages");

      // Each row names its program and script, not the message or the
      // secret: while the second command runs, and once it ran.
      const running = await session.waitForText(/^● Still running sh send\.sh$[\s\S]*^● Running sh send\.sh$/m, TIMEOUT);
      expect(expectShortRows(running)).toEqual(["● Still running sh send.sh", "● Running sh send.sh"]);
      writeFileSync(join(root.workspace, "released-926"), "");
      await session.waitForReplyAndTurnEnd(finalText, TIMEOUT);
      const live = expectShortRows(await session.waitForComposer(TIMEOUT));
      expect(live).toEqual(["● Still running sh send.sh", "● Ran sh send.sh ✓"]);
      await session.kill();
      sessions.splice(sessions.indexOf(session), 1);

      const resumed = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume last`,
        cwd: root.workspace,
        env: storyEnv(root, gateway),
        width,
        height: 60,
      });
      sessions.push(resumed);
      await resumed.waitForText(finalText, TIMEOUT);
      expect({ width, rows: expectShortRows(await resumed.waitForComposer(TIMEOUT)) }).toEqual({ width, rows: live });
      await resumed.kill();
      sessions.splice(sessions.indexOf(resumed), 1);
    }
  },
  TIMEOUT * 6,
);

test.skipIf(!tmuxAvailable())(
  "a row of several commands counts its calls while it runs, once it ran, at a narrow width, and after resume",
  async () => {
    const root = createStoryRoot();
    roots.push(root);
    writeFileSync(join(root.workspace, "wait.sh"), "while [ ! -f released ]; do sleep 0.1; done\n");
    const gateway = startStoryGateway(TWELVE_COMMANDS);
    gateways.push(gateway);
    const session = await TmuxSession.create({ cwd: root.workspace, env: storyEnv(root, gateway), width: 110, height: 60 });
    sessions.push(session);
    await session.waitForComposer();
    await session.sendText("look around the desktop app");

    // Distinct commands keep one row per call in call order under one header
    // while running, once completed, at a narrow width, and after resume (UI-4.2, UI-4.7).
    const runningLines = paneLines(await session.waitForText("└ Running sh wait.sh", TIMEOUT));
    expect(runningLines).toContain("● Ran commands");
    expect(treeRows(group(runningLines, "● Ran commands"))).toHaveLength(12);
    writeFileSync(join(root.workspace, "released"), "");
    await session.waitForReplyAndTurnEnd("The desktop app has two source files.", TIMEOUT);
    const expectedRows = [
      "├ Ran ls desktop",
      "├ Ran cat desktop/src/main.ts",
      "├ Ran wc -l desktop/src/main.ts",
      "├ Ran grep -c export desktop/src/window.ts",
      "├ Ran ls desktop/src",
      "├ Ran sed -n 1p desktop/src/main.ts",
      "├ Ran head -1 desktop/src/window.ts",
      "├ Ran sh check.sh status",
      "├ Ran cat desktop/src/window.ts",
      "├ Ran tail -1 desktop/src/main.ts",
      "├ Ran sh check.sh remote",
      "└ Ran sh wait.sh",
    ];
    const expectGroup = (pane: string, narrow: boolean) => {
      const rows = treeRows(group(paneLines(pane), "● Ran commands ✓"));
      expect(rows).toHaveLength(12);
      if (narrow) {
        expect(rows[0]).toBe("├ Ran ls desktop");
        expect(rows.at(-1)).toBe("└ Ran sh wait.sh");
      } else {
        expect(rows).toEqual(expectedRows);
      }
    };
    expectGroup(await session.waitForComposer(TIMEOUT), false);
    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);

    // After resume the group reads the same at wide and narrow widths.
    for (const width of [110, 40]) {
      const resumed = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume last`,
        cwd: root.workspace,
        env: storyEnv(root, gateway),
        width,
        height: 60,
      });
      sessions.push(resumed);
      await resumed.waitForText("The desktop app has two source files.", TIMEOUT);
      expectGroup(await resumed.waitForComposer(TIMEOUT), width === 40);
      await resumed.kill();
      sessions.splice(sessions.indexOf(resumed), 1);
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "commands that come one model step at a time never draw a check mark that goes away, and the row keeps Running",
  async () => {
    // Each command is its own model step, as a fast model sends them. The
    // second step's reply waits until the test has seen the screen between
    // the two steps, when the first command has ended and fx waits for the
    // model: the row's group is still open there.
    let modelAsked = () => {};
    const asked = new Promise<void>((resolve) => { modelAsked = resolve; });
    let releaseReply = () => {};
    const released = new Promise<void>((resolve) => { releaseReply = resolve; });
    const encoder = new TextEncoder();
    const heldStep = (): Response => {
      modelAsked();
      let keepAlive: ReturnType<typeof setInterval> | undefined;
      return new Response(new ReadableStream<Uint8Array>({
        async start(controller) {
          keepAlive = setInterval(() => controller.enqueue(encoder.encode(": hold\n\n")), 50);
          await released;
          clearInterval(keepAlive);
          controller.enqueue(new Uint8Array(await storyReply({ calls: [sh("printf two")] }).arrayBuffer()));
          controller.close();
        },
        cancel() {
          if (keepAlive) clearInterval(keepAlive);
        },
      }), { headers: { "content-type": "text/event-stream" } });
    };
    const steps: StoryStep[] = [
      { at: 0, calls: [sh("printf one")] },
      { at: 1, response: heldStep },
      { at: 2, calls: [sh("printf three")] },
      { at: 3, text: "The three checks passed." },
    ];
    const root = createStoryRoot();
    roots.push(root);
    const gateway = startStoryGateway(steps);
    gateways.push(gateway);
    const tape = join(root.root, "live.fxtape");
    const session = await TmuxSession.create({ cwd: root.workspace, env: { ...storyEnv(root, gateway), FX_RECORD: tape }, width: 100, height: 30 });
    sessions.push(session);
    await session.waitForComposer();
    await session.sendText("run the three checks");

    // The first command ended and its result went to the model. Once the
    // tape holds the echo of a marker typed after that, it holds the screen
    // fx drew for the ended command too.
    await asked;
    await writtenBytesThroughEcho(session, tape, "tapebarrier", TIMEOUT);
    const between = paneLines(await session.capturePane());
    expect(between).toContain("● Running printf one");
    expect(between.some((line) => line.includes("✓"))).toBe(false);
    expect(between.some((line) => /^[• ] ?Running \(/.test(line))).toBe(true);
    expect(between.some((line) => /^[• ] ?Working \(/.test(line))).toBe(false);

    releaseReply();
    await session.waitForReplyAndTurnEnd("The three checks passed.", TIMEOUT);
    const finalLines = paneLines(await session.waitForComposer(TIMEOUT));
    expect(treeRows(group(finalLines, "● Ran commands ✓"))).toEqual([
      "├ Ran printf one",
      "├ Ran printf two",
      "└ Ran printf three",
    ]);
    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);

    // On every frame fx drew: once the header showed a check mark, it never went
    // back to Running, and once a command ran, the row above the composer
    // never said Working.
    const grids = [...replayGrids(FX_BIN, tape, join(root.root, "replay")).values()];
    const rowOf = (grid: string[]) => grid.map((line) => line.trimEnd()).find((line) => /^● (Ran|Running) (printf|commands)/.test(line));
    const firstMark = grids.findIndex((grid) => rowOf(grid)?.endsWith("✓"));
    expect(firstMark).toBeGreaterThan(0);
    expect(grids.slice(firstMark).map(rowOf).filter((row) => row?.startsWith("● Running"))).toEqual([]);
    const firstRow = grids.findIndex((grid) => rowOf(grid) !== undefined);
    const working = grids.slice(firstRow).filter((grid) => grid.some((line) => /^[• ] ?Working \(/.test(line.trimEnd())));
    expect(working).toEqual([]);
  },
  TIMEOUT * 2,
);

test.skipIf(!tmuxAvailable())(
  "a command nested without end gets a row that names its program, also after resume",
  async () => {
    const { root, gateway, session, pane } = await runStory(NESTED_WITHOUT_END, {
      prompt: "echo it",
      finalText: "The shell refused the request.",
    });
    const expectRow = (lines: string[]) => {
      expect(lines.some((line) => line.startsWith("● Couldn't run echo"))).toBe(true);
      expect(lines.some((line) => line.includes("$($("))).toBe(false);
    };
    expectRow(paneLines(pane));

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume last`,
      cwd: root.workspace,
      env: storyEnv(root, gateway),
      width: 110,
      height: 60,
    });
    sessions.push(resumed);
    await resumed.waitForText("The shell refused the request.", TIMEOUT);
    expectRow(paneLines(await resumed.waitForComposer(TIMEOUT)));
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a command of twenty thousand steps gets its row within seconds, also after resume",
  async () => {
    // The short form takes time and memory in step with the command's
    // length, so the row shows as soon as the turn ends.
    const drawnWithinMs = 10_000;
    const liveStarted = Date.now();
    const { root, gateway, session, pane } = await runStory(MANY_SET_STEPS, {
      prompt: "set them",
      finalText: "The shell refused the long request.",
    });
    expect(Date.now() - liveStarted).toBeLessThan(drawnWithinMs);
    const expectRow = (lines: string[]) => {
      expect(lines.some((line) => line.startsWith("● Couldn't run b, echo"))).toBe(true);
    };
    expectRow(paneLines(pane));

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumeStarted = Date.now();
    const resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume last`,
      cwd: root.workspace,
      env: storyEnv(root, gateway),
      width: 110,
      height: 60,
    });
    sessions.push(resumed);
    await resumed.waitForText("The shell refused the long request.", TIMEOUT);
    const resumedPane = await resumed.waitForComposer(TIMEOUT);
    expect(Date.now() - resumeStarted).toBeLessThan(drawnWithinMs);
    expectRow(paneLines(resumedPane));
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a shell session's row names the programs of a launch command with a here-document, also after resume",
  async () => {
    const root = createStoryRoot();
    roots.push(root);
    let sessionId = "";
    const gateway = startFakeGateway([
      fakeGatewaySse([
        {
          type: "tool-call",
          toolCallId: "story_session_run",
          toolName: "shell",
          input: {
            action: "run",
            command: "cat > notes.md <<'EOF'\nThe model's notes # done\nEOF\nsleep 3; printf STORY_SESSION_DONE",
            profile: "clean",
            yield_time_ms: 0,
          },
        },
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      ]),
      (body) => {
        sessionId = /shell-[0-9A-Za-z_-]+/.exec(body)?.[0] ?? "";
        if (!sessionId) return new Response("missing session id", { status: 500 });
        return fakeGatewaySse([
          {
            type: "tool-call",
            toolCallId: "story_session_wait",
            toolName: "shell",
            input: { action: "interact", session_id: sessionId, yield_time_ms: 10_000 },
          },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]);
      },
      fakeGatewayFinalText("The session saved the notes."),
    ]);
    gateways.push(gateway);
    const session = await TmuxSession.create({
      cwd: root.workspace,
      env: storyEnv(root, gateway),
      width: 110,
      height: 60,
    });
    sessions.push(session);
    await session.waitForComposer();
    await session.sendText("save the notes in a session");
    // While the wait runs, its row names the same programs.
    await session.waitForText("Waiting for cat, sleep, printf", TIMEOUT);
    await session.waitForReplyAndTurnEnd("The session saved the notes.", TIMEOUT);
    const expectNames = (lines: string[]) => {
      // The session's row names the programs of its launch command, and says
      // it ran once the check found the command ended; the document's text
      // never shows.
      expect(lines.some((line) => line.startsWith("● Ran cat, sleep, printf · 2 calls"))).toBe(true);
      expect(lines.some((line) => /model's|<<|EOF/.test(line))).toBe(false);
    };
    expectNames(paneLines(await session.waitForComposer(TIMEOUT)));

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume last`,
      cwd: root.workspace,
      env: storyEnv(root, gateway),
      width: 110,
      height: 60,
    });
    sessions.push(resumed);
    await resumed.waitForText("The session saved the notes.", TIMEOUT);
    expectNames(paneLines(await resumed.waitForComposer(TIMEOUT)));
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a shell call the shell refuses for its action or its session fields names no command it would have run",
  async () => {
    // The shell refuses an action that is not "run", "interact", or "stop",
    // and a call with no action whose command sits beside a session field
    // (src/tools/shell/shell.zig inferAction), so none of these ran ls. Three
    // refused shell calls in a row stop the turn, so fx's notice ends it.
    const finalText = "Repeated shell validation failures stopped the tool loop.";
    const { pane } = await runStory(
      [
        { at: 0, calls: [{ name: "shell", input: { action: 7, command: "ls" } }] },
        { at: 1, calls: [{ name: "shell", input: { session_id: "shell-1", command: "ls" } }] },
        { at: 2, calls: [{ name: "shell", input: { session_id: 7, command: "ls" } }] },
      ],
      { prompt: "send refused shell calls", finalText, width: 100 },
    );
    const rows = paneLines(pane).filter((line) => /^[●├└] /.test(line));
    expect(rows.length).toBeGreaterThan(0);
    expect(rows.some((line) => /\bls\b/.test(line))).toBe(false);
  },
  TIMEOUT * 2,
);

test.skipIf(!tmuxAvailable())(
  "a refused run with a null placeholder command names only what the shell tool reads",
  async () => {
    // The shell drops a "null" command before it runs.
    const finalText = "The calls are done.";
    const { pane } = await runStory(
      [
        { at: 0, calls: [{ name: "shell", input: { action: "run", command: "sleep 30", yield_time_ms: 0 } }] },
        { at: 1, calls: [{ name: "shell", input: { action: "run", command: "null" } }] },
        { at: 2, text: finalText },
      ],
      { prompt: "run and refuse", finalText, width: 100 },
    );
    const rows = paneLines(pane).filter((line) => /^[●├└] /.test(line));
    expect(rows.some((line) => /\bnull\b/.test(line))).toBe(false);
    expect(rows.filter((line) => line.includes("sleep 30"))).toHaveLength(1);
  },
  TIMEOUT * 2,
);

describe("[dev-experiment:monitor]", () => {
  test.skipIf(!tmuxAvailable())(
    "a monitor stop with a stray session_id names only what its tool reads",
    async () => {
      // The monitor tool stops the monitor its id names, never the shell session
      // a stray session_id names.
      const finalText = "The calls are done.";
      const { pane } = await runStory(
        [
          { at: 0, calls: [{ name: "shell", input: { action: "run", command: "sleep 30", yield_time_ms: 0 } }] },
          { at: 1, calls: [{ name: "monitor", input: { action: "stop", id: "m1", session_id: "shell-1" } }] },
          { at: 2, text: finalText },
        ],
        { prompt: "run and stop", finalText, width: 100 },
      );
      const rows = paneLines(pane).filter((line) => /^[●├└] /.test(line));
      // The stop keeps a row of its own, named by its id, and joins no sleep row.
      expect(rows.some((line) => /\bm1\b/.test(line) && !line.includes("sleep"))).toBe(true);
      expect(rows.filter((line) => line.includes("sleep 30"))).toHaveLength(1);
    },
    TIMEOUT * 2,
  );
});

test.skipIf(!tmuxAvailable())(
  "a session's interact and stop that send a null or empty command name the session's program, live and after resume",
  async () => {
    // Strict-schema models send null, "" or "null" for the fields an action
    // does not use, and the shell tool drops them before it runs. The rows
    // still name the session's program, never its launch command or the
    // secret before it.
    const secret = "FAKEVALUE" + "1234567890".repeat(5);
    const finalText = "The sleep is stopped.";
    const { root, gateway, session, pane, tape } = await runStory(
      [
        { at: 0, calls: [{ name: "shell", input: { action: "run", command: `API_KEY=${secret} sleep 120`, yield_time_ms: 0 } }] },
        { at: 1, calls: [{ name: "shell", input: { action: "interact", session_id: "shell-1", command: null, yield_time_ms: 200 } }] },
        { at: 2, calls: [{ name: "shell", input: { action: "interact", session_id: "shell-1", command: "", yield_time_ms: 200 } }] },
        { at: 3, calls: [{ name: "shell", input: { action: "stop", session_id: "shell-1", command: "null" } }] },
        { at: 4, text: finalText },
      ],
      { prompt: "start a sleep, then stop it", finalText, width: 40, record: true },
    );
    const rows = (lines: string[]) => lines.filter((line) => /^[●├└] /.test(line));
    const live = rows(paneLines(pane));
    expect(live).toEqual(["● Stopped sleep · 4 calls ✓"]);
    expect(pane).not.toContain("FAKEVALUE");
    // No frame drew the secret while the calls ran.
    const frames = await runFx(["replay", tape!, "--frames"], { cwd: root.workspace, env: { HOME: root.home } });
    expect(frames.code).toBe(0);
    expect(frames.stdout).not.toContain("FAKEVALUE");

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const { lines } = await resumeStory(root, gateway, finalText, undefined, { ready: /The sleep is stopped\./, width: 40 });
    expect(rows(lines)).toEqual(live);
    expect(lines.join("\n")).not.toContain("FAKEVALUE");
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a call that carries a session_id it does not act on keeps its own row, live and after resume",
  async () => {
    // A strict-schema model sends "null" for a run's unused session_id, and
    // the shell drops it, so the run still starts session shell-1 and joins
    // its stop's row. read_file refuses the shell-1 it cannot act on, and
    // its row names the file, never the session's launch command.
    const secret = "FAKEVALUE" + "1234567890".repeat(5);
    const finalText = "The sleep is stopped.";
    const { root, gateway, session, pane } = await runStory(
      [
        { at: 0, calls: [{ name: "shell", input: { action: "run", command: `API_KEY=${secret} sleep 30`, session_id: "null", yield_time_ms: 0 } }] },
        { at: 1, calls: [{ name: "read_file", input: { path: "desktop/src/main.ts", session_id: "shell-1" } }] },
        { at: 2, calls: [{ name: "shell", input: { action: "stop", session_id: "shell-1" } }] },
        { at: 3, text: finalText },
      ],
      { prompt: "start a sleep, read main.ts, then stop the sleep", finalText, width: 40 },
    );
    const rows = (lines: string[]) => lines.filter((line) => /^[●├└] /.test(line));
    const live = rows(paneLines(pane));
    expect(live).toEqual(["● Ran a command ✗ · 1 failed", "├ Stopped sleep · 2 calls", "└ Couldn't read main.ts"]);
    expect(pane).not.toContain("FAKEVALUE");

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const { lines } = await resumeStory(root, gateway, finalText, undefined, { ready: /The sleep is stopped\./, width: 40 });
    expect(rows(lines)).toEqual(live);
    expect(lines.join("\n")).not.toContain("FAKEVALUE");
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a file outside the project shows by its name, also after resume",
  async () => {
    const root = createStoryRoot();
    roots.push(root);
    // A linked folder outside the workspace, which core names by its real
    // path, as macOS does for /tmp.
    mkdirSync(join(root.root, "outside", "a"), { recursive: true });
    mkdirSync(join(root.root, "outside", "b"), { recursive: true });
    symlinkSync(join(root.root, "outside"), join(root.root, "linked"));
    const linked = join(root.root, "linked");
    const write = (path: string, content: string) => ({ name: "write_file", input: { path: join(linked, path), content } });
    const gateway = startStoryGateway([
      {
        at: 0,
        calls: [
          write("steer-ab2.ts", "export const steer = 1;\nexport const ab = 2;\n"),
          write("a/notes.md", "one\n"),
          write("b/notes.md", "two\n"),
        ],
      },
      { at: 3, text: "The files are written." },
    ]);
    gateways.push(gateway);
    const session = await TmuxSession.create({
      cwd: root.workspace,
      env: storyEnv(root, gateway),
      width: 110,
      height: 60,
    });
    sessions.push(session);
    await session.waitForComposer();
    await session.sendText("write the files");
    await session.waitForReplyAndTurnEnd("The files are written.", TIMEOUT);
    const expectNames = (lines: string[]) => {
      // Each row names its file, and two files with one name stay two rows.
      expect(treeRows(group(lines, /^● Wrote files/))).toEqual([
        "├ Wrote steer-ab2.ts +2",
        "├ Wrote notes.md +1",
        "└ Wrote notes.md +1",
      ]);
      expect(lines.some((line) => line.includes(root.root))).toBe(false);
    };
    expectNames(paneLines(await session.waitForComposer(TIMEOUT)));

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume last`,
      cwd: root.workspace,
      env: storyEnv(root, gateway),
      width: 110,
      height: 60,
    });
    sessions.push(resumed);
    await resumed.waitForText("The files are written.", TIMEOUT);
    expectNames(paneLines(await resumed.waitForComposer(TIMEOUT)));
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a failed command says the error it reported, not code it printed",
  async () => {
    const { pane } = await runStory(PRINTED_CODE_THEN_FAILED, {
      prompt: "check the file",
      finalText: "The file is missing.",
    });
    const lines = paneLines(pane);
    // The reason is ls's own message, not a printed line that names "error",
    // without the words that say who spoke, and whole on a row with room.
    const row = lines.find((line) => /^● Exited \d+ printf, ls · /.test(line));
    expect(row).toBeDefined();
    const reason = row!.replace(/^● Exited \d+ printf, ls · /, "").replace(/ ✗$/, "");
    expect(reason).toMatch(/^(No such file or directory|cannot access 'missing-file': No such file or directory)$/);
    expect(lines.some((line) => line.includes("error_code") || line.includes('get("error")'))).toBe(false);
  },
  TIMEOUT * 2,
);

test.skipIf(!tmuxAvailable())(
  "a failed check says the heading of the list it printed, live and after resume",
  async () => {
    // On a narrow row the command names fewer of its steps so the reason
    // stays in view, and the reason clips at the edge.
    const rows: Array<[number, string]> = [
      [110, "● Exited 1 echo, grep, echo +2 more · Tracked personal paths found"],
      [48, "● Exited 1 echo +4 more · Tracked personal path…"],
    ];
    const failedRow = (pane: string) => paneLines(pane).find((line) => line.startsWith("● Exited 1 "));
    for (const [width, want] of rows) {
      const { root, gateway, session, pane } = await runStory(LISTED_THEN_FAILED, {
        prompt: "check the tracked paths",
        finalText: "The check found the paths.",
        width,
      });
      expect(failedRow(pane)).toBe(want);

      await session.kill();
      sessions.splice(sessions.indexOf(session), 1);
      const resumed = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume last`,
        cwd: root.workspace,
        env: storyEnv(root, gateway),
        width,
        height: 60,
      });
      sessions.push(resumed);
      await resumed.waitForText("The check found the paths.", TIMEOUT);
      expect(failedRow(await resumed.waitForComposer(TIMEOUT))).toBe(want);
    }
  },
  TIMEOUT * 4,
);

test.skipIf(!tmuxAvailable())(
  "a failed command's reason leaves out the escape sequences around its message, live and after resume",
  async () => {
    const finalText = "The build and both checks failed.";
    const { root, gateway, session, pane, tape } = await runStory(ESCAPED_MESSAGES, {
      prompt: "run the build and the checks",
      finalText,
      record: true,
    });
    const want = [
      "├ Exited 1 sh styled-build.sh · Build failed",
      "├ Exited 1 sh linked-check.sh · Problems found",
      "└ Exited 1 sh bel-linked-check.sh · Problems found",
    ];
    const failedRows = (lines: string[]) => lines.filter((line) => /^[├└] Exited 1 /.test(line));
    expect(failedRows(paneLines(pane))).toEqual(want);
    // None of the output's escapes reaches the terminal, not even as bytes
    // the terminal would hide. The tape has a frame header between two
    // writes, so fx's writes are searched joined, and the whole file too.
    const noOutputEscapes = async (recorded: string) => {
      const written = await recordedText(recorded, "each failed row's reason", (text) => {
        const after = (name: string, reason: string) => {
          const at = text.lastIndexOf(name);
          return at >= 0 && text.indexOf(reason, at) > at;
        };
        return after("styled-build.sh", "Build failed") && after(" linked-check.sh", "Problems found") && after("bel-linked-check.sh", "Problems found");
      });
      const file = readFileSync(recorded).toString("latin1");
      for (const escape of ["\x1b(B", "\x1b)0", "\x1b#8", "\x1b%G", "file:///x"]) {
        expect(written).not.toContain(escape);
        expect(file).not.toContain(escape);
      }
    };
    await noOutputEscapes(tape!);

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumedTape = join(root.root, "resumed.fxtape");
    const { lines } = await resumeStory(root, gateway, finalText, resumedTape, { ready: /^ {2}Ran 3 commands /m });
    expect(failedRows(lines)).toEqual(want);
    await noOutputEscapes(resumedTape);
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a second message to an agent keeps its visible row when the message finishes",
  async () => {
    const encoder = new TextEncoder();
    let timer: ReturnType<typeof setInterval> | undefined;
    let sendRest: (() => void) | undefined;
    const message = `${CHILD_MARKER} Look at the window change too.`;
    const held = () =>
      new Response(
        new ReadableStream<Uint8Array>({
          start(controller) {
            const send = (event: object) => controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
            send({ type: "tool-input-start", id: "second_message", toolName: "subagent" });
            // The agent is whole; its message is not.
            send({ type: "tool-input-delta", id: "second_message", delta: '{"action":"message","agent":"reviewer","message":"' });
            timer = setInterval(() => controller.enqueue(encoder.encode(": hold-message\n\n")), 50);
            sendRest = () => {
              clearInterval(timer);
              send({ type: "tool-input-delta", id: "second_message", delta: `${JSON.stringify(message).slice(1)}}` });
              send({ type: "tool-input-end", id: "second_message" });
              send({ type: "tool-call", toolCallId: "second_message", toolName: "subagent", input: { action: "message", agent: "reviewer", message } });
              send({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
              controller.enqueue(encoder.encode("data: [DONE]\n\n"));
              controller.close();
            };
          },
          cancel() {
            clearInterval(timer);
          },
        }),
        { headers: { "content-type": "text/event-stream" } },
      );
    const steps: StoryStep[] = [
      { at: 0, calls: [{ name: "subagent", input: { action: "message", agent: "reviewer", message: `${CHILD_MARKER} Review the createWindow change.` } }] },
      { at: 1, calls: [{ name: "read_file", input: { path: "desktop/src/main.ts" } }] },
      { at: 2, response: held },
      { at: 3, text: "Asked the reviewer twice." },
    ];
    const root = createStoryRoot();
    roots.push(root);
    const gateway = startStoryGateway(steps, () => "Reviewed.");
    gateways.push(gateway);
    const session = await TmuxSession.create({ cwd: root.workspace, env: storyEnv(root, gateway), width: 110, height: 60 });
    sessions.push(session);
    await session.waitForComposer();
    await session.sendText("ask the reviewer twice");
    const rowsOf = (pane: string) => paneLines(pane).filter((line) => /^(●|├|└) /.test(line));
    await session.waitForText("Read main.ts", TIMEOUT);
    // The second message updates the same agent row.
    await session.waitForText("├ Preparing a request for reviewer · 1 completed", TIMEOUT);
    const frames: string[][] = [];
    for (let i = 0; i < 15; i += 1) {
      frames.push(rowsOf(await session.capturePane()));
      await new Promise((resolve) => setTimeout(resolve, 50));
    }
    sendRest?.();
    for (let i = 0; i < 200; i += 1) {
      const pane = await session.capturePane();
      frames.push(rowsOf(pane));
      if (pane.includes("Asked the reviewer twice.")) break;
      await new Promise((resolve) => setTimeout(resolve, 30));
    }
    // The first group's tree rows, which sit right under its header.
    const firstGroupRows = (frame: string[]) => {
      const start = frame.findIndex((row) => row.startsWith("● "));
      const rows: string[] = [];
      for (const row of frame.slice(start + 1)) {
        if (!/^(├|└) /.test(row)) break;
        rows.push(row);
      }
      return rows;
    };
    for (const frame of frames) {
      const group = firstGroupRows(frame);
      expect(group).toHaveLength(2);
      expect(group[0]).toContain("reviewer");
      expect(group[1]).toBe("└ Read main.ts");
      expect(group.join("\n")).not.toContain("Pending");
    }
    expect(firstGroupRows(frames[0])[0]).toBe("├ Preparing a request for reviewer · 1 completed");
    expect(frames[frames.length - 1].some((row) => row.includes("Preparing"))).toBe(false);
  },
  TIMEOUT * 2,
);

test.skipIf(!tmuxAvailable())(
  "a report that joins a turn after its calls keeps a line of its own, also after resume",
  async () => {
    const encoder = new TextEncoder();
    let timer: ReturnType<typeof setInterval> | undefined;
    let sendRead: (() => void) | undefined;
    let readHeld = () => {};
    const readStarted = new Promise<void>((resolve) => (readHeld = resolve));
    // The read's reply waits until the reviewer's report has joined the
    // open turn, so the turn takes the report right after the read.
    const heldRead = () =>
      new Response(
        new ReadableStream<Uint8Array>({
          start(controller) {
            const send = (event: object) => controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
            timer = setInterval(() => controller.enqueue(encoder.encode(": hold-read\n\n")), 50);
            sendRead = () => {
              clearInterval(timer);
              send({ type: "tool-call", toolCallId: "held_read", toolName: "read_file", input: { path: "desktop/src/main.ts" } });
              send({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
              controller.enqueue(encoder.encode("data: [DONE]\n\n"));
              controller.close();
            };
            readHeld();
          },
          cancel() {
            clearInterval(timer);
          },
        }),
        { headers: { "content-type": "text/event-stream" } },
      );
    const steps: StoryStep[] = [
      { at: 0, calls: [{ name: "subagent", input: { action: "message", agent: "reviewer", message: `${CHILD_MARKER} Review the createWindow change.` } }] },
      { at: 1, response: heldRead },
      { at: 2, text: "The reviewer is done." },
    ];
    const root = createStoryRoot();
    roots.push(root);
    // The reviewer answers once main's read is open, so its report cannot
    // come before the read.
    const gateway = startStoryGateway(steps, () => readStarted.then(() => "Reviewed."));
    gateways.push(gateway);
    const tracePath = join(root.root, "trace.log");
    const trace = () => existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "";
    const env = { ...storyEnv(root, gateway), FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "worker" };
    const session = await TmuxSession.create({ cwd: root.workspace, env, width: 110, height: 60 });
    sessions.push(session);
    await session.waitForComposer();
    await session.sendText("ask the reviewer");
    await session.waitForPane(() => /event=mail_posted .*mail=report delivery=joined/.test(trace()), TIMEOUT);
    sendRead!();
    await session.waitForReplyAndTurnEnd("The reviewer is done.", TIMEOUT);

    const expectOwnLine = (lines: string[]) => {
      // Main's calls share a group; the report is a line of its own after
      // it, not a row of that group.
      const calls = treeRows(group(lines, /^● /));
      expect(calls).toEqual(["├ Started reviewer", "└ Read main.ts"]);
      expect(lines.filter((line) => /^● reviewer finished\b/.test(line))).toHaveLength(1);
      expect(lines.some((line) => /^(├|└) reviewer finished\b/.test(line))).toBe(false);
    };
    expectOwnLine(paneLines(await session.waitForComposer(TIMEOUT)));

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume last`,
      cwd: root.workspace,
      env: storyEnv(root, gateway),
      width: 110,
      height: 60,
    });
    sessions.push(resumed);
    await resumed.waitForText("The reviewer is done.", TIMEOUT);
    expectOwnLine(paneLines(await resumed.waitForComposer(TIMEOUT)));
  },
  TIMEOUT * 3,
);

type StoryPrompt = Array<{ role?: string; content?: unknown }>;

function storyPrompt(body: string): StoryPrompt {
  return (JSON.parse(body) as { prompt?: StoryPrompt }).prompt ?? [];
}

function storyText(content: unknown): string {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content.map((part) => (part && typeof part === "object" && (part as { type?: string }).type === "text" ? String((part as { text?: unknown }).text ?? "") : "")).join("");
}

/** The latest user message's text, without the list of subagents fx adds to it. */
function latestUserText(prompt: StoryPrompt): string {
  const latest = prompt.findLast((message) => message.role === "user");
  return storyText(latest?.content).replace(/\s*<fx-context-update>[\s\S]*?<\/fx-context-update>/g, "");
}

/** How many tool results come after the user message that holds `marker`; -1 when none holds it. */
function toolResultsAfter(prompt: StoryPrompt, marker: string): number {
  const start = prompt.findLastIndex((message) => message.role === "user" && storyText(message.content).includes(marker));
  if (start < 0) return -1;
  return JSON.stringify(prompt.slice(start + 1)).split('"type":"tool-result"').length - 1;
}

/** A reply that streams a tool call's first bytes, `head`, and holds there until `release`. */
function heldToolCall(id: string, name: string, input: Record<string, unknown>, head: string) {
  const encoder = new TextEncoder();
  const whole = JSON.stringify(input);
  if (!whole.startsWith(head)) throw new Error(`${head} does not start ${whole}`);
  let timer: ReturnType<typeof setInterval> | undefined;
  let sendRest: (() => void) | undefined;
  let opened = () => {};
  const streaming = new Promise<void>((resolve) => (opened = resolve));
  const response = () =>
    new Response(
      new ReadableStream<Uint8Array>({
        start(controller) {
          const send = (event: object) => controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
          send({ type: "tool-input-start", id, toolName: name });
          send({ type: "tool-input-delta", id, delta: head });
          timer = setInterval(() => controller.enqueue(encoder.encode(": hold\n\n")), 50);
          sendRest = () => {
            clearInterval(timer);
            send({ type: "tool-input-delta", id, delta: whole.slice(head.length) });
            send({ type: "tool-input-end", id });
            send({ type: "tool-call", toolCallId: id, toolName: name, input });
            send({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
            controller.enqueue(encoder.encode("data: [DONE]\n\n"));
            controller.close();
          };
          opened();
        },
        cancel() {
          clearInterval(timer);
        },
      }),
      { headers: { "content-type": "text/event-stream" } },
    );
  return { response, streaming, release: () => sendRest?.() };
}

/** The pane's tool lines, the ones that start with ●, ├, or └, at each frame until `done` holds. */
async function rowFrames(session: TmuxSession, done: (pane: string) => boolean, frames: string[][], minimum = 0) {
  for (let i = 0; i < 400; i += 1) {
    const pane = await session.capturePane();
    frames.push(paneLines(pane).filter((line) => /^(●|├|└) /.test(line)));
    if (i + 1 >= minimum && done(pane)) return;
    await new Promise((resolve) => setTimeout(resolve, 30));
  }
  throw new Error("the story never reached its end");
}

/** The tool lines of a frame after the line that holds `marker`, such as a prompt. */
function rowsAfter(frame: string[], pane: string[], marker: string): string[] {
  const at = pane.findIndex((line) => line.includes(marker));
  return at < 0 ? [] : frame.filter((line) => pane.indexOf(line, at) > at);
}

test.skipIf(!tmuxAvailable())(
  "a subagent row keeps one pair of verbs from its start to its end, and its header says what the rows did, also after resume",
  async () => {
    const head = '{"action":"message","agent":"scout","message":"';
    const start = heldToolCall("start_scout", "subagent", { action: "message", agent: "scout", message: `${CHILD_MARKER} Map the window code.` }, head);
    const again = heldToolCall("again_scout", "subagent", { action: "message", agent: "scout", message: `${CHILD_MARKER} Map the tray code too.` }, head);
    let openFirstReply = () => {};
    const firstReply = new Promise<void>((resolve) => (openFirstReply = resolve));
    let session: TmuxSession | undefined;
    let reports = 0;
    const gateway = startDynamicFakeGateway(async (body) => {
      const prompt = storyPrompt(body);
      if (body.includes("You are the subagent")) {
        if (latestUserText(prompt).includes("Map the window code")) {
          await firstReply;
          return fakeGatewayFinalText("Mapped the window.");
        }
        // The second work ends while main waits for it.
        await session?.waitForText("Waiting for scout", TIMEOUT);
        return fakeGatewayFinalText("Mapped the tray.");
      }
      const second = toolResultsAfter(prompt, "AGAIN_SCOUT");
      if (second === 0) return fakeGatewayToolCall("again_check", "shell", { action: "run", command: "sh check.sh status" });
      if (second === 1) return again.response();
      if (second === 2) return fakeGatewayToolCall("again_wait", "subagent", { action: "wait" });
      if (second >= 3) return fakeGatewayFinalText("AGAIN_DONE");
      if (latestUserText(prompt).startsWith("Subagent report")) {
        reports += 1;
        return fakeGatewayFinalText(`REPORT_READ_${reports}`);
      }
      if (toolResultsAfter(prompt, "START_SCOUT") === 0) return start.response();
      return fakeGatewayFinalText("SCOUT_STARTED");
    });
    gateways.push(gateway);
    const root = createStoryRoot();
    roots.push(root);
    session = await TmuxSession.create({ cwd: root.workspace, env: storyEnv(root, gateway), width: 110, height: 60 });
    sessions.push(session);
    await session.waitForComposer();

    // A message that makes its subagent: "Starting scout", then "Started scout".
    await session.sendText("START_SCOUT");
    await start.streaming;
    const started: string[][] = [];
    await rowFrames(session, () => true, started, 15);
    start.release();
    await rowFrames(session, (pane) => pane.includes("SCOUT_STARTED"), started);
    openFirstReply();
    await session.waitForReplyAndTurnEnd("REPORT_READ_1", TIMEOUT);
    const startRows = started.flat().filter((line) => line.includes("scout"));
    expect(startRows).toContain("● Preparing a request for scout");
    expect(startRows).toContain("└ Started scout");
    for (const row of startRows) {
      expect(["● Preparing a request for scout", "└ Preparing a request for scout", "└ Starting scout", "└ Started scout"]).toContain(row);
    }
    expect(started.at(-1)).toContain("● Started a subagent");
    expect(started.at(-1)).toContain("└ Started scout");

    // A message to the subagent that exists: pending while streaming, then
    // "Messaged scout", never back, under a header that says the same.
    await session.sendText("AGAIN_SCOUT");
    await again.streaming;
    const messaged: string[][] = [];
    const track = async (done: (pane: string) => boolean, minimum = 0) => {
      for (let i = 0; i < 400; i += 1) {
        const pane = paneLines(await session!.capturePane());
        messaged.push(rowsAfter(pane.filter((line) => /^(●|├|└) /.test(line)), pane, "AGAIN_SCOUT"));
        if (i + 1 >= minimum && done(pane.join("\n"))) return;
        await new Promise((resolve) => setTimeout(resolve, 30));
      }
      throw new Error("the second message never ended");
    };
    await track(() => true, 15);
    again.release();
    await track((pane) => pane.includes("AGAIN_DONE"));
    const lines = messaged.flat();
    expect(lines.some((line) => line === "└ Preparing a request for scout")).toBe(true);
    for (const line of lines) {
      expect(line).not.toContain("Managing");
      expect(line).not.toContain("scout working");
      expect(line).not.toMatch(/[Ss]tart/);
      expect(line).not.toContain("used a subagent");
    }
    const firstMessaged = messaged.findIndex((frame) => frame.some((line) => line.includes("Messaged scout")));
    expect(firstMessaged).toBeGreaterThan(0);
    expect(messaged.slice(firstMessaged).some((frame) => frame.some((line) => line.includes("Messaging scout")))).toBe(false);
    const finalPane = paneLines(await session.waitForReplyAndTurnEnd("AGAIN_DONE", TIMEOUT));
    const finalGroup = group(finalPane, /^● Messaged a subagent, ran a command ✓$/);
    expect(treeRows(finalGroup)).toEqual(["├ Ran sh check.sh status", "├ Messaged scout", "└ Waited for scout"]);
    const liveRows = finalPane.filter((line) => /^(●|├|└) /.test(line));
    expect(liveRows.filter((line) => line === "└ Started scout")).toHaveLength(1);

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({ cmd: `${shellQuote(FX_BIN)} --resume last`, cwd: root.workspace, env: storyEnv(root, gateway), width: 110, height: 60 });
    sessions.push(resumed);
    await resumed.waitForText("AGAIN_DONE", TIMEOUT);
    const resumedRows = paneLines(await resumed.waitForComposer(TIMEOUT)).filter((line) => /^(●|├|└) /.test(line));
    expect(resumedRows).toEqual(liveRows);
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a message to a subagent after a batch close shows Starting while running and the close turn tallies subagents",
  async () => {
    const head = '{"action":"message","agent":"alpha","message":"';
    const reopen = heldToolCall("reopen_alpha", "subagent", { action: "message", agent: "alpha", message: `${CHILD_MARKER} Second run.` }, head);
    let session: TmuxSession | undefined;
    let alphaCalls = 0;
    const gateway = startDynamicFakeGateway(async (body) => {
      const prompt = storyPrompt(body);
      if (body.includes("You are the subagent")) {
        alphaCalls += 1;
        return fakeGatewayFinalText(`CHILD_DONE_${alphaCalls}`);
      }
      if (latestUserText(prompt).startsWith("Subagent report")) {
        return fakeGatewayFinalText("REPORT_SEEN");
      }
      if (toolResultsAfter(prompt, "REOPEN_ALPHA") === 0 && latestUserText(prompt).includes("REOPEN_ALPHA")) {
        return reopen.response();
      }
      if (latestUserText(prompt).includes("REOPEN_ALPHA")) return fakeGatewayFinalText("REOPEN_DONE");
      if (latestUserText(prompt).includes("BATCH_CLOSE")) {
        const step = toolResultsAfter(prompt, "BATCH_CLOSE");
        if (step === 0) return fakeGatewayToolCall("check_ws", "read_file", { path: "desktop/src/main.ts" });
        if (step === 1) return fakeGatewayToolCall("close_both", "subagent", { action: "close", agents: ["alpha", "beta"] });
        return fakeGatewayFinalText("CLOSED_BOTH");
      }
      const startStep = toolResultsAfter(prompt, "START_BOTH");
      if (startStep === 0) {
        return fakeGatewayToolCall("start_a", "subagent", { action: "message", agent: "alpha", message: `${CHILD_MARKER} Task A.` });
      }
      if (startStep === 1) {
        return fakeGatewayToolCall("start_b", "subagent", { action: "message", agent: "beta", message: `${CHILD_MARKER} Task B.` });
      }
      if (startStep === 2) return fakeGatewayToolCall("wait_both", "subagent", { action: "wait" });
      return fakeGatewayFinalText("BOTH_READY");
    });
    gateways.push(gateway);
    const root = createStoryRoot();
    roots.push(root);
    session = await TmuxSession.create({ cwd: root.workspace, env: storyEnv(root, gateway), width: 110, height: 60 });
    sessions.push(session);
    await session.waitForComposer();

    await session.sendText("START_BOTH");
    await session.waitForText("beta finished", TIMEOUT);
    await session.waitForReplyAndTurnEnd("REPORT_SEEN", TIMEOUT);

    await session.sendText("BATCH_CLOSE");
    const closePane = paneLines(await session.waitForReplyAndTurnEnd("CLOSED_BOTH", TIMEOUT));
    const closeGroup = group(closePane, /^● Used subagents, read a file$/);
    expect(treeRows(closeGroup)).toEqual(["├ Read main.ts", "└ Closed alpha, beta"]);

    await session.sendText("REOPEN_ALPHA");
    await reopen.streaming;
    const reopenFrames: string[][] = [];
    await rowFrames(session, () => true, reopenFrames, 15);
    reopen.release();
    await rowFrames(session, (pane) => pane.includes("REOPEN_DONE"), reopenFrames);
    await session.waitForComposer(TIMEOUT);
    const alphaRows = reopenFrames.flat().filter((line) => line.includes("alpha"));
    expect(alphaRows).toContain("● Preparing a request for alpha");
    expect(alphaRows.filter((line) => line.includes("Messaging alpha"))).toEqual([]);
    expect(reopenFrames.at(-1)).toContain("● Started a subagent");
    expect(reopenFrames.at(-1)).toContain("└ Started alpha");
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a failed conflicting subagent close before messaging that agent stays visible without 2nd try, live and after resume",
  async () => {
    let alphaCalls = 0;
    const gateway = startDynamicFakeGateway(async (body) => {
      const prompt = storyPrompt(body);
      if (body.includes("You are the subagent")) {
        alphaCalls += 1;
        return fakeGatewayFinalText(`CHILD_DONE_${alphaCalls}`);
      }
      if (latestUserText(prompt).startsWith("Subagent report")) {
        return fakeGatewayFinalText("REPORT_SEEN");
      }
      const step = toolResultsAfter(prompt, "CONFLICT_CLOSE");
      if (step === 0) {
        return fakeGatewayToolCall("bad_close", "subagent", {
          action: "close",
          agent: "alpha",
          agents: ["alpha", "beta"],
        });
      }
      if (step === 1) {
        return fakeGatewayToolCall("start_alpha", "subagent", {
          action: "message",
          agent: "alpha",
          message: `${CHILD_MARKER} Task A.`,
        });
      }
      if (step === 2) return fakeGatewayToolCall("wait_alpha", "subagent", { action: "wait" });
      return fakeGatewayFinalText("CONFLICT_DONE");
    });
    gateways.push(gateway);
    const root = createStoryRoot();
    roots.push(root);
    const session = await TmuxSession.create({
      cwd: root.workspace,
      env: storyEnv(root, gateway),
      width: 110,
      height: 60,
    });
    sessions.push(session);
    await session.waitForComposer();

    await session.sendText("CONFLICT_CLOSE");
    await session.waitForText("alpha finished", TIMEOUT);
    const live = await session.waitForReplyAndTurnEnd("REPORT_SEEN", TIMEOUT);
    expect(live).toContain("Couldn't close alpha");
    expect(live).toContain("Started alpha");
    expect(live).not.toContain("2nd try");

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume last`,
      cwd: root.workspace,
      env: storyEnv(root, gateway),
      width: 110,
      height: 60,
    });
    sessions.push(resumed);
    await resumed.waitForText("REPORT_SEEN", TIMEOUT);
    const resumedPane = await resumed.waitForComposer(TIMEOUT);
    expect(resumedPane).toContain("Couldn't close alpha");
    expect(resumedPane).toContain("Started alpha");
    expect(resumedPane).not.toContain("2nd try");
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "waits and the messages a subagent sends while main waits read as one line, also after resume",
  async () => {
    const root = createStoryRoot();
    roots.push(root);
    const trace = join(root.root, "trace.log");
    const waitsBegun = () => (existsSync(trace) ? readFileSync(trace, "utf8").split("event=wait_begin").length - 1 : 0);
    const until = async (what: string, ready: () => boolean) => {
      for (let i = 0; i < 3000 && !ready(); i += 1) await new Promise((resolve) => setTimeout(resolve, 20));
      if (!ready()) throw new Error(`never: ${what}`);
    };
    const notes = ["On the model checks.", "Fixes pushed."];
    const gateway = startDynamicFakeGateway(async (body) => {
      const prompt = storyPrompt(body);
      if (body.includes("You are the subagent")) {
        const sent = toolResultsAfter(prompt, CHILD_MARKER);
        // Each message, and the report, goes while main waits for it.
        await until(`main's wait ${sent + 1}`, () => waitsBegun() > sent);
        if (sent < notes.length) {
          return fakeGatewayToolCall(`lander_note_${sent}`, "subagent", { request: { action: "message", agent: "parent", message: notes[sent] } });
        }
        return fakeGatewayFinalText("Landed block B.");
      }
      const step = toolResultsAfter(prompt, "LAND_IT");
      if (step === 0) return fakeGatewayToolCall("land", "subagent", { action: "message", agent: "lander", message: `${CHILD_MARKER} Land block B.` });
      if (step === 1) return storyReply({ text: "I will wait for lander.", calls: [{ name: "subagent", input: { action: "wait" } }] });
      if (step <= 3) return fakeGatewayToolCall(`wait_${step}`, "subagent", { action: "wait" });
      return fakeGatewayFinalText("LANDED");
    });
    gateways.push(gateway);
    const env = { ...storyEnv(root, gateway), FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "mailbox" };
    const session = await TmuxSession.create({ cwd: root.workspace, env, width: 110, height: 60 });
    sessions.push(session);
    await session.waitForComposer();
    await session.sendText("LAND_IT");
    await session.waitForReplyAndTurnEnd("LANDED", TIMEOUT);
    const live = paneLines(await session.waitForComposer(TIMEOUT)).filter((line) => /^(●|├|└) /.test(line));
    // One line for the waits and the messages they took; the report keeps
    // a line of its own.
    expect(live).toEqual(["● Started a subagent", "└ Started lander", "● Waited for lander · 2 messages", "● lander finished"]);
    expect(waitsBegun()).toBe(3);

    // Ctrl+O still shows each message.
    await session.sendKeys("C-o");
    await session.waitForText("esc close · pgup/pgdn scroll", TIMEOUT);
    let details = await session.capturePane();
    for (let page = 0; page < 12 && !notes.every((note) => details.includes(note)); page += 1) {
      await session.sendKeys("PPage");
      details += await session.capturePane();
    }
    for (const note of notes) expect(details).toContain(note);
    await session.sendKeys("C-o");

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({ cmd: `${shellQuote(FX_BIN)} --resume last`, cwd: root.workspace, env: storyEnv(root, gateway), width: 110, height: 60 });
    sessions.push(resumed);
    await resumed.waitForText("LANDED", TIMEOUT);
    expect(paneLines(await resumed.waitForComposer(TIMEOUT)).filter((line) => /^(●|├|└) /.test(line))).toEqual(live);
  },
  TIMEOUT * 3,
);

const LANDER_NOTES = ["On the model checks.", "Fixes pushed."];

/**
 * Sends `prompt`, and main makes `calls`, one for each step, with no text
 * between them, while lander sends both notes and then its report, each
 * during one of main's three waits. Returns main's tool lines live and after
 * resume, and what Ctrl+O showed live.
 */
async function landerWaitStory(prompt: string, calls: Array<() => Response>) {
  const root = createStoryRoot();
  roots.push(root);
  const trace = join(root.root, "trace.log");
  const waitsBegun = () => (existsSync(trace) ? readFileSync(trace, "utf8").split("event=wait_begin").length - 1 : 0);
  let session: TmuxSession | undefined;
  const gateway = startDynamicFakeGateway(async (body) => {
    const request = storyPrompt(body);
    if (body.includes("You are the subagent")) {
      const sent = toolResultsAfter(request, CHILD_MARKER);
      // Each message, and the report, goes while main waits for it.
      await session!.waitForPane(() => waitsBegun() > sent, TIMEOUT);
      if (sent < LANDER_NOTES.length) {
        return fakeGatewayToolCall(`lander_note_${sent}`, "subagent", { request: { action: "message", agent: "parent", message: LANDER_NOTES[sent] } });
      }
      return fakeGatewayFinalText("Landed block B.");
    }
    return calls[toolResultsAfter(request, prompt)]?.() ?? fakeGatewayFinalText("LANDED");
  });
  gateways.push(gateway);
  const env = { ...storyEnv(root, gateway), FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "mailbox" };
  session = await TmuxSession.create({ cwd: root.workspace, env, width: 110, height: 60 });
  sessions.push(session);
  await session.waitForComposer();
  await session.sendText(prompt);
  await session.waitForReplyAndTurnEnd("LANDED", TIMEOUT);
  const live = paneLines(await session.waitForComposer(TIMEOUT)).filter((line) => /^(●|├|└) /.test(line));
  expect(waitsBegun()).toBe(3);

  await session.sendKeys("C-o");
  await session.waitForText("esc close · pgup/pgdn scroll", TIMEOUT);
  let fullTranscript = await session.capturePane();
  for (let page = 0; page < 12 && !LANDER_NOTES.every((note) => fullTranscript.includes(note)); page += 1) {
    await session.sendKeys("PPage");
    fullTranscript += await session.capturePane();
  }
  await session.sendKeys("C-o");

  await session.kill();
  sessions.splice(sessions.indexOf(session), 1);
  const resumedSession = await TmuxSession.create({ cmd: `${shellQuote(FX_BIN)} --resume last`, cwd: root.workspace, env: storyEnv(root, gateway), width: 110, height: 60 });
  sessions.push(resumedSession);
  await resumedSession.waitForText("LANDED", TIMEOUT);
  const resumed = paneLines(await resumedSession.waitForComposer(TIMEOUT)).filter((line) => /^(●|├|└) /.test(line));
  return { live, resumed, fullTranscript };
}

const startLander = () => fakeGatewayToolCall("land", "subagent", { action: "message", agent: "lander", message: `${CHILD_MARKER} Land block B.` });
const bareWait = (id: string) => () => fakeGatewayToolCall(id, "subagent", { action: "wait" });
const waitForLander = () => fakeGatewayToolCall("wait_lander", "subagent", { action: "wait", agent: "lander" });

test.skipIf(!tmuxAvailable())(
  "a named wait between bare waits keeps the group it has live after resume, with the messages that came between them",
  async () => {
    const checkStatus = (id: string) => () => fakeGatewayToolCall(id, "shell", { action: "run", command: "sh check.sh status" });
    const { live, resumed } = await landerWaitStory("MIXED_WAITS", [checkStatus("check_0"), checkStatus("check_1"), startLander, bareWait("wait_3"), waitForLander, bareWait("wait_5")]);
    // The calls share one group, the start and the named wait share
    // lander's row, and the bare waits take both messages.
    expect(live).toEqual([
      "● Ran commands, waited for a subagent ✓",
      "├ Ran sh check.sh status ×2",
      "├ Waited for lander",
      "└ Waited for lander · 2 messages",
      "● lander finished",
    ]);
    expect(resumed).toEqual(live);
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "the last wait's row counts the message a named wait before it took, live and after resume",
  async () => {
    const { live, resumed, fullTranscript } = await landerWaitStory("NAMED_THEN_BARE", [startLander, waitForLander, bareWait("wait_2"), bareWait("wait_3")]);
    // No message keeps a line of its own; the report does.
    expect(live).toEqual([
      "● Waited for a subagent",
      "├ Waited for lander",
      "└ Waited for lander · 2 messages",
      "● lander finished",
    ]);
    expect(resumed).toEqual(live);
    // Ctrl+O still shows each message.
    for (const note of LANDER_NOTES) expect(fullTranscript).toContain(note);
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a wait the user stopped reads as stopping the wait, never as cancelling the subagent, live and after resume",
  async () => {
    const root = createStoryRoot();
    roots.push(root);
    const trace = join(root.root, "trace.log");
    const waitsBegun = () => (existsSync(trace) ? readFileSync(trace, "utf8").split("event=wait_begin").length - 1 : 0);
    let session: TmuxSession | undefined;
    let releaseReport = () => {};
    const reportHeld = new Promise<void>((release) => (releaseReport = release));
    let stopped = false;
    const calls = [startLander, bareWait("wait_1"), bareWait("wait_2")];
    const gateway = startDynamicFakeGateway(async (body) => {
      const request = storyPrompt(body);
      if (body.includes("You are the subagent")) {
        // One message during the first wait, and the report once the user
        // stopped the second.
        if (toolResultsAfter(request, CHILD_MARKER) === 0) {
          await session!.waitForPane(() => waitsBegun() >= 1, TIMEOUT);
          return fakeGatewayToolCall("lander_note_0", "subagent", { request: { action: "message", agent: "parent", message: LANDER_NOTES[0] } });
        }
        await reportHeld;
        return fakeGatewayFinalText("Landed block B.");
      }
      if (stopped) return fakeGatewayFinalText("LANDED");
      return calls[toolResultsAfter(request, "STOPPED_WAIT")]?.() ?? fakeGatewayFinalText("LANDED");
    });
    gateways.push(gateway);
    const env = { ...storyEnv(root, gateway), FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "mailbox,interrupt" };
    const toolLines = (pane: string) => paneLines(pane).filter((line) => /^(●|├|└|▪) /.test(line));
    const fullTranscriptOf = async (active: TmuxSession) => {
      await active.sendKeys("C-o");
      await active.waitForText("esc close · pgup/pgdn scroll", TIMEOUT);
      let text = await active.capturePane();
      for (let page = 0; page < 12 && !text.includes("Cancelled lander"); page += 1) {
        await active.sendKeys("PPage");
        text += await active.capturePane();
      }
      await active.sendKeys("C-o");
      return text;
    };
    session = await TmuxSession.create({ cwd: root.workspace, env, width: 110, height: 60 });
    sessions.push(session);
    await session.waitForComposer();
    await session.sendText("STOPPED_WAIT");
    await session.waitForPane(() => waitsBegun() >= 2, TIMEOUT);
    await session.waitForText("Waiting for lander", TIMEOUT);
    stopped = true;
    await session.sendInterruptEscapePair(TIMEOUT);
    await session.waitForPane(() => readFileSync(trace, "utf8").includes("event=interrupt_persisted"), TIMEOUT);
    releaseReport();
    await session.waitForReplyAndTurnEnd("LANDED", TIMEOUT);
    const live = toolLines(await session.waitForComposer(TIMEOUT));
    const liveTranscript = await fullTranscriptOf(session);

    // The row says main stopped waiting, and counts the message the wait
    // took; the notice under it names no subagent.
    expect(live).toEqual([
      "● Started a subagent · 1 cancelled",
      "├ Started lander",
      "└ Stopped waiting for lander · 1 message",
      "▪ Cancelled · What can fx do differently?",
      "● lander finished",
    ]);
    // Ctrl+O keeps core's words.
    expect(liveTranscript).toContain("Cancelled lander");

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    // The turn saved whom the wait waited for, in an item of its own (D102).
    const items = savedSessionIds(root.home)
      .flatMap((id) => logLines(root.home, id))
      .filter((line: any) => line.kind === "item" && line.type === "cancelled_wait");
    expect(items.map((line: any) => line.data)).toEqual([{ call_id: "wait_2", subagents: "lander" }]);

    const resumed = await TmuxSession.create({ cmd: `${shellQuote(FX_BIN)} --resume last`, cwd: root.workspace, env: storyEnv(root, gateway), width: 110, height: 60 });
    sessions.push(resumed);
    await resumed.waitForText("LANDED", TIMEOUT);
    expect(toolLines(await resumed.waitForComposer(TIMEOUT))).toEqual(live);
    expect(await fullTranscriptOf(resumed)).toContain("Cancelled lander");
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a message counts only on the wait row that waits for its sender, live and after resume",
  async () => {
    const root = createStoryRoot();
    roots.push(root);
    const trace = join(root.root, "trace.log");
    const waitsBegun = () => (existsSync(trace) ? readFileSync(trace, "utf8").split("event=wait_begin").length - 1 : 0);
    let session: TmuxSession | undefined;
    // Lander sends a message during the first wait and reports during the
    // third; scout sends one during the second and reports during the fourth.
    const childSteps: Record<string, Array<{ afterWaits: number; message?: string; report?: string }>> = {
      LANDER_JOB: [{ afterWaits: 1, message: "Lander one." }, { afterWaits: 3, report: "Landed." }],
      SCOUT_JOB: [{ afterWaits: 2, message: "Scout one." }, { afterWaits: 4, report: "Mapped." }],
    };
    const calls = [
      () => fakeGatewayToolCall("start_lander", "subagent", { action: "message", agent: "lander", message: "LANDER_JOB Land block B." }),
      () => fakeGatewayToolCall("start_scout", "subagent", { action: "message", agent: "scout", message: "SCOUT_JOB Map the tray." }),
      bareWait("wait_2"),
      bareWait("wait_3"),
      bareWait("wait_4"),
      bareWait("wait_5"),
    ];
    const gateway = startDynamicFakeGateway(async (body) => {
      const request = storyPrompt(body);
      if (body.includes("You are the subagent")) {
        const marker = Object.keys(childSteps).find((key) => body.includes(key))!;
        const step = childSteps[marker][toolResultsAfter(request, marker)];
        await session!.waitForPane(() => waitsBegun() >= step.afterWaits, TIMEOUT);
        if (step.message) {
          return fakeGatewayToolCall(`${marker}_note`, "subagent", { request: { action: "message", agent: "parent", message: step.message } });
        }
        return fakeGatewayFinalText(step.report!);
      }
      return calls[toolResultsAfter(request, "TWO_AGENTS")]?.() ?? fakeGatewayFinalText("LANDED");
    });
    gateways.push(gateway);
    const env = { ...storyEnv(root, gateway), FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "mailbox" };
    session = await TmuxSession.create({ cwd: root.workspace, env, width: 110, height: 60 });
    sessions.push(session);
    await session.waitForComposer();
    await session.sendText("TWO_AGENTS");
    await session.waitForReplyAndTurnEnd("LANDED", TIMEOUT);
    const live = paneLines(await session.waitForComposer(TIMEOUT)).filter((line) => /^(●|├|└) /.test(line));
    // The last wait's row waits for scout only, so it counts scout's
    // message, and lander's keeps its own line.
    expect(live).toContain("└ Waited for scout · 1 message");
    expect(live).toContain("● Message from lander");
    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({ cmd: `${shellQuote(FX_BIN)} --resume last`, cwd: root.workspace, env: storyEnv(root, gateway), width: 110, height: 60 });
    sessions.push(resumed);
    await resumed.waitForText("LANDED", TIMEOUT);
    expect(paneLines(await resumed.waitForComposer(TIMEOUT)).filter((line) => /^(●|├|└) /.test(line))).toEqual(live);
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "the collapsed view keeps one line per group",
  async () => {
    const { pane } = await runStory(FAILING_BUILD, {
      prompt: "the desktop build is broken, can you fix it?",
      finalText: "Fixed the build.",
      settings: { collapse_tool_calls: true },
    });
    const lines = paneLines(pane);
    expect(lines).toContain("● Ran 3 commands ✗ · 1 failed");
    // With no rows to show them, the header keeps the edit's counts and lists every kind.
    expect(lines).toContain("● Edited 1 file +1 -1, ran 1 command, read 1 file, searched ✓");
    expect(lines.filter((line) => line.startsWith("├ ") || line.startsWith("└ "))).toEqual([]);
  },
  TIMEOUT * 2,
);

test.skipIf(!tmuxAvailable())(
  "the collapsed header updates in place with the active tool and splits on text",
  async () => {
    const root = createStoryRoot();
    roots.push(root);
    writeFileSync(
      join(root.home, ".fx", "settings.json"),
      JSON.stringify({ auto_upgrade: false, collapse_tool_calls: true }),
    );
    writeFileSync(join(root.workspace, "main.zig"), "pub fn main() void {}\n");
    writeFileSync(join(root.workspace, "other.zig"), "pub const x = 1;\n");
    const gate = join(root.workspace, "gate");
    const ready = join(root.workspace, "ready.txt");
    expect(spawnSync("mkfifo", [gate]).status).toBe(0);
    writeFileSync(join(root.workspace, "step2.sh"), `printf ok > ${shellQuote(ready)}\nexec cat ${shellQuote(gate)}\n`);

    const tracePath = join(root.home, "trace.log");
    let step = 0;
    const deferPromise = () => {
      let resolve = () => {};
      const promise = new Promise<void>((r) => { resolve = r; });
      return { promise, resolve };
    };
    const allowStep1 = deferPromise();
    const allowStep2 = deferPromise();
    const allowStep3 = deferPromise();
    const gateway = startDynamicFakeGateway(async () => {
      const current = step++;
      if (current === 0) return fakeGatewayToolCall("c1", "shell", { action: "run", command: "echo alpha" });
      if (current === 1) {
        await allowStep1.promise;
        return fakeGatewayToolCall("c2", "shell", { action: "run", command: "sh step2.sh" });
      }
      if (current === 2) {
        await allowStep2.promise;
        return fakeGatewayToolCall("c3", "read_file", { path: "main.zig" });
      }
      if (current === 3) {
        await allowStep3.promise;
        return storyReply({ text: "Split here.", calls: [{ name: "read_file", input: { path: "other.zig" } }] });
      }
      return fakeGatewayFinalText("COLLAPSE_LIVE_DONE");
    });
    gateways.push(gateway);

    const session = await TmuxSession.create({
      cwd: root.workspace,
      env: { ...storyEnv(root, gateway), FX_PERMISSION_MODE: "yolo", FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "tool,render" },
      width: 100,
      height: 30,
    });
    sessions.push(session);
    try {
      await session.waitForComposer(TIMEOUT);
      await session.sendText("run live collapse");

      const afterFirst = await session.waitForText("● Ran echo alpha", TIMEOUT);
      expect(paneLines(afterFirst).filter((l) => /^[├└] /.test(l)), `trace: ${tracePath}`).toEqual([]);
      const headerRow = paneLines(afterFirst).findIndex((l) => l === "● Ran echo alpha");
      expect(headerRow, `trace: ${tracePath}`).toBeGreaterThanOrEqual(0);
      await session.waitForText("Thinking (", TIMEOUT);
      allowStep1.resolve();

      const duringSecond = await session.waitForText("● Running sh step2.sh", TIMEOUT);
      const duringLines = paneLines(duringSecond);
      expect(duringLines[headerRow], `trace: ${tracePath}`).toBe("● Running sh step2.sh");
      expect(duringLines[headerRow]!.includes("..."), `trace: ${tracePath}`).toBe(false);
      expect(duringLines.filter((l) => /^[├└] /.test(l)), `trace: ${tracePath}`).toEqual([]);
      await session.waitForText("Running (", TIMEOUT);
      await session.waitForPane(() => existsSync(ready), TIMEOUT);
      writeFileSync(gate, "go\n");

      const afterSecond = await session.waitForText("● Ran 2 commands", TIMEOUT);
      expect(paneLines(afterSecond)[headerRow], `trace: ${tracePath}`).toBe("● Ran 2 commands");
      await session.waitForText("Thinking (", TIMEOUT);
      allowStep2.resolve();

      const afterThird = await session.waitForText("● Ran 2 commands, read 1 file", TIMEOUT);
      expect(paneLines(afterThird)[headerRow], `trace: ${tracePath}`).toBe("● Ran 2 commands, read 1 file");
      allowStep3.resolve();

      const finalPane = await session.waitForReplyAndTurnEnd("COLLAPSE_LIVE_DONE", TIMEOUT);
      const finalLines = paneLines(finalPane);
      const firstHeader = finalLines.indexOf("● Ran 2 commands, read 1 file ✓");
      const splitIdx = finalLines.findIndex((l) => l.includes("Split here."));
      const secondHeader = finalLines.indexOf("● Read other.zig");
      expect(firstHeader, `trace: ${tracePath}\n${finalLines.join("\n")}`).toBeGreaterThanOrEqual(0);
      expect(splitIdx, `trace: ${tracePath}\n${finalLines.join("\n")}`).toBeGreaterThan(firstHeader);
      expect(secondHeader, `trace: ${tracePath}\n${finalLines.join("\n")}`).toBeGreaterThan(splitIdx);
      expect(finalLines.filter((l) => /^[├└] /.test(l)), `trace: ${tracePath}`).toEqual([]);
    } finally {
      allowStep1.resolve();
      allowStep2.resolve();
      allowStep3.resolve();
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "collapsed mode names the subagent when starting or messaging one subagent",
  async () => {
    const root = rowsRoot({ collapse_tool_calls: true });
    const tracePath = join(root.home, "trace.log");
    const gateway = startDynamicFakeGateway((body) => {
      if (body.includes("You are the subagent")) return fakeGatewayFinalText("SCOUT_DONE");
      const prompt = storyPrompt(body);
      if (latestUserText(prompt).includes("PROMPT_START")) {
        if (toolResultsAfter(prompt, "PROMPT_START") === 0) {
          return storyReply({
            calls: [{ name: "subagent", input: rowsMessage("scout", "Initial task", { report: "never" }) }],
          });
        }
        return fakeGatewayFinalText("REPLY_START");
      }
      if (latestUserText(prompt).includes("PROMPT_MSG")) {
        if (toolResultsAfter(prompt, "PROMPT_MSG") === 0) {
          return storyReply({
            calls: [{ name: "subagent", input: rowsMessage("scout", "Follow-up task", { report: "never" }) }],
          });
        }
        return fakeGatewayFinalText("REPLY_MSG");
      }
      return fakeGatewayFinalText("UNEXPECTED");
    });
    gateways.push(gateway);
    const env = { ...storyEnv(root, gateway), FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "tool,render" };
    const session = await TmuxSession.create({ cwd: root.workspace, env, width: 100, height: 40 });
    sessions.push(session);
    await session.waitForComposer(TIMEOUT);

    await session.sendText("PROMPT_START");
    const startPane = await session.waitForReplyAndTurnEnd("REPLY_START", TIMEOUT);
    const startRows = rowsBetweenPromptAndFinal(startPane, "PROMPT_START", "REPLY_START");
    expect(startRows, `trace: ${tracePath}`).toContain("● Started scout");
    expect(startRows.filter((l) => /^[├└] /.test(l)), `trace: ${tracePath}`).toEqual([]);

    await session.sendText("PROMPT_MSG");
    const msgPane = await session.waitForReplyAndTurnEnd("REPLY_MSG", TIMEOUT);
    const msgRows = rowsBetweenPromptAndFinal(msgPane, "PROMPT_MSG", "REPLY_MSG");
    expect(
      msgRows.some((l) => l === "● Messaged scout" || l === "● Sent feedback to scout"),
      `trace: ${tracePath}\nrows: ${msgRows.join("\n")}`,
    ).toBe(true);
    expect(msgRows.some((l) => l.includes("1 subagent")), `trace: ${tracePath}`).toBe(false);
    expect(msgRows.filter((l) => /^[├└] /.test(l)), `trace: ${tracePath}`).toEqual([]);
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "repeated calls share one row, and Ctrl+O still shows every call",
  async () => {
    const { session, pane } = await runStory(REPEATS, {
      prompt: "do the desktop tests pass?",
      finalText: "The tests pass on the third run.",
      height: 100,
    });
    const lines = paneLines(pane);
    expect(lines).toContain("● Ran sh test.sh ×3 · passed on the 3rd run ✓");
    expect(lines).toContain("● Read main.ts · 3 parts");
    expect(lines.filter((line) => line.includes("sh test.sh"))).toHaveLength(1);

    await session.sendKeys("C-o");
    const full = await session.waitForText("esc close", TIMEOUT);
    expect(full.split("sh test.sh").length - 1).toBeGreaterThanOrEqual(3);
    expect(full.split("Read desktop/src/main.ts").length - 1).toBeGreaterThanOrEqual(3);
  },
  TIMEOUT * 2,
);

test.skipIf(!tmuxAvailable())(
  "a repeated command label keeps each call in call order after a read, live and on resume",
  async () => {
    const { root, gateway, session, pane, tape } = await runStory(SAID_AGAIN, {
      width: 155,
      height: 14,
      record: true,
      showBatch: { step: 2, visible: "└ Writing a command: sed, grep" },
      prompt: "what do the files export?",
      finalText: "Both files export their functions.",
    });
    const header = /^● Ran commands, read a file/;
    expect(treeRows(group(paneLines(pane), header))).toEqual([
      "├ Ran sed, grep",
      "├ Read main.ts",
      "└ Ran sed, grep",
    ]);
    const frames = [...replayGrids(FX_BIN, tape!, join(root.root, "replay")).values()];
    const writing = frames.findIndex((frame) => treeRows(frame).some((line) => line.includes("Writing a command: sed, grep")));
    const ran = frames.findIndex((frame) => treeRows(frame).at(-1)?.trimEnd() === "└ Ran sed, grep");
    expect(writing).toBeGreaterThanOrEqual(0);
    expect(ran).toBeGreaterThan(writing);
    const readRow = frames[writing]!.findIndex((line) => line.includes("Read main.ts"));
    expect(readRow).toBeGreaterThan(0);
    const composer = findFooterBlocks(frames[writing]!).at(-1)!.input;
    for (const frame of frames.slice(writing, ran)) {
      expect(treeRows(frame)).toHaveLength(3);
      expect(frame[readRow]!.trimEnd()).toBe("├ Read main.ts");
      expect(findFooterBlocks(frame).at(-1)?.input).toBe(composer);
    }
    expect(treeRows(frames[ran]!).map((line) => line.trimEnd())).toEqual([
      "├ Ran sed, grep",
      "├ Read main.ts",
      "└ Ran sed, grep",
    ]);
    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const saved = await resumeStory(root, gateway, "Both files export their functions.", undefined, { ready: /Ran sed, grep/ });
    expect(treeRows(group(saved.lines, header))).toEqual(["├ Ran sed, grep", "├ Read main.ts", "└ Ran sed, grep"]);
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "a command sent with a space after it shows its short form while it runs, after it ends, and after resume",
  async () => {
    const { root, gateway, session, pane, tape } = await runStory(SPACED_COMMANDS, {
      prompt: "which session did I rename?",
      finalText: "No session log names it.",
      record: true,
    });
    const rows = (lines: string[]) => lines.filter((line) => /^(●|├|└) /.test(line));
    const live = rows(paneLines(pane));
    expect(live).toEqual(["● Ran sleep, grep · 2 calls ✓", "● Ran grep ✓"]);

    // Every frame fx drew names the command by its steps, also while it ran.
    const replay = await runFx(["replay", tape!, "--frames"], { cwd: root.workspace, env: { HOME: root.home } });
    expect(replay.code).toBe(0);
    const frameRows = rows(replay.stdout.split("\n").map((line) => line.replace(/^\|/, "").replace(/\|$/, "").trimEnd()));
    expect(frameRows.some((row) => /^● (Running|Still running|Waiting for) sleep, grep\b/.test(row))).toBe(true);
    expect(frameRows.filter((row) => row.includes("Chief Of Staff"))).toEqual([]);

    // Ctrl+O still shows the whole command.
    await session.sendKeys("C-o");
    const full = await session.waitForText("esc close", TIMEOUT);
    expect(full).toContain(`grep -l -i "Chief Of Staff" */log.jsonl 2>/dev/null | head;`);
    await session.sendKeys("C-o");

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume last`,
      cwd: root.workspace,
      env: storyEnv(root, gateway),
      width: 110,
      height: 60,
    });
    sessions.push(resumed);
    await resumed.waitForText("No session log names it.", TIMEOUT);
    expect(rows(paneLines(await resumed.waitForComposer(TIMEOUT)))).toEqual(live);
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "one pattern searched in two folders names both folders live and on resume",
  async () => {
    const { root, gateway, session, pane } = await runStory(SEARCHES, {
      showBatch: { step: 0, visible: "└ Preparing to match *.ts" },
      prompt: "who calls createWindow?",
      finalText: "Two files use createWindow.",
    });
    const lines = paneLines(pane);
    expect(treeRows(group(lines, "● Searched"))).toEqual([
      "├ Searched createWindow in src, desktop",
      "└ Matched *.ts",
    ]);

    await session.sendKeys("C-o");
    const full = await session.waitForText("esc close", TIMEOUT);
    expect(full.split("Searched createWindow").length - 1).toBeGreaterThanOrEqual(2);
    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const saved = await resumeStory(root, gateway, "Two files use createWindow.", undefined, { ready: /Matched/ });
    expect(treeRows(group(saved.lines, "● Searched"))).toEqual([
      "├ Searched createWindow in src, desktop",
      "└ Matched *.ts",
    ]);
  },
  TIMEOUT * 2,
);

test.skipIf(!tmuxAvailable())(
  "reads and searches share their rows live and on resume",
  async () => {
    const { root, gateway, session, pane } = await runStory(EXPLORE, {
      showBatch: { step: 0, visible: "└ Writing a command: sh" },
      prompt: "how is the main window made?",
      finalText: "createWindow builds the main window.",
    });
    const lines = paneLines(pane);
    const header = "● Read files, searched, ran a command ✓";
    expect(treeRows(group(lines, header))).toEqual([
      "├ Read main.ts, window.ts",
      "├ Searched createWindow, BrowserWindow",
      "└ Ran sh check.sh status",
    ]);

    // Ctrl+O still shows each call.
    await session.sendKeys("C-o");
    const full = await session.waitForText("esc close", TIMEOUT);
    expect(full.split("desktop/src/window.ts").length - 1).toBeGreaterThanOrEqual(2);

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const saved = await resumeStory(root, gateway, "createWindow builds the main window.", undefined, { ready: /Ran sh check.sh status/ });
    expect(treeRows(group(saved.lines, header))).toEqual([
      "├ Read main.ts, window.ts",
      "├ Searched createWindow, BrowserWindow",
      "└ Ran sh check.sh status",
    ]);
  },
  TIMEOUT * 2,
);

test.skipIf(!tmuxAvailable())(
  "subagent waits share one row live and on resume",
  async () => {
    const finalText = "Both subagents finished.";
    const { root, gateway, session, pane } = await runStory(SUBAGENTS, {
      showBatch: { step: 2, visible: "Preparing a subagent request · 1 completed" },
      prompt: "review the createWindow change with two subagents",
      finalText,
      childReply: (task) => task.includes("Review") ? "No bugs found." : "24 tests passed.",
    });
    const wait = expect.stringMatching(/^├ Waited for /);
    const starts = ["├ Started reviewer", "├ Started tester"];
    const status = expect.stringMatching(/^└ Checked /);
    const rows = (lines: string[]) => treeRows(group(lines, "● Started subagents"));
    expect(rows(paneLines(pane))).toEqual([...starts, wait, status]);
    expect(pane).not.toContain("Review the createWindow change");

    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
    const saved = await resumeStory(root, gateway, finalText, undefined, { ready: /└ Checked / });
    expect(rows(saved.lines)).toEqual([...starts, wait, status]);
    expect(saved.lines.join("\n")).not.toContain("Review the createWindow change");
  },
  TIMEOUT * 2,
);

test.skipIf(!tmuxAvailable())(
  "a narrow terminal and hostile command output stay on one line",
  async () => {
    const width = 64;
    const { pane } = await runStory(HOSTILE, {
      prompt: "run the script",
      finalText: "The script failed.",
      width,
    });
    const lines = paneLines(pane);
    // The failed call is its group's line, and the error's line follows it
    // there, clipped to the width.
    const row = lines.find((line) => /^● .*sh hostile\.sh · /.test(line));
    expect(row).toBeDefined();
    // The reason is the error's message alone, without its "error:".
    expect(row!).toContain(" · xxxx");
    expect(row!).not.toContain("error:");
    expect(row!).toEndWith("…");
    expect([...row!].length).toBeLessThanOrEqual(width);
    expect(lines.some((line) => line.startsWith("  ✗ "))).toBe(false);
    expect(lines.some((line) => line.includes("starting"))).toBe(false);
  },
  TIMEOUT * 2,
);

/** Sixty numbered lines; each edit below swaps seven of them for one, `+1/-7`. */
const G_TSE = Array.from({ length: 60 }, (_, i) => `g line ${i}`).join("\n") + "\n";
const TOOL_CALLS_FINISH = { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } };
const gEdit = (id: string, start: number) => ({
  type: "tool-call",
  toolCallId: id,
  toolName: "edit_file",
  input: { path: "g.tse", old_string: Array.from({ length: 7 }, (_, i) => `g line ${start + i}`).join("\n"), new_string: `g joined ${start}` },
});

/** The tool call and tool result ids in a Gateway request's prompt, in order. */
function promptCallIds(body: string): { calls: string[]; results: string[] } {
  const parts = JSON.parse(body).prompt.flatMap((message: { content: unknown }) => Array.isArray(message.content) ? message.content : []);
  const ids = (type: string) => parts.filter((part: { type: string }) => part.type === type).map((part: { toolCallId: string }) => part.toolCallId);
  return { calls: ids("tool-call"), results: ids("tool-result") };
}

// Three edits of one file whose replies reuse one call id across replies (F),
// repeat it in one reply (G), or leave it empty (H), and the ids fx keeps.
const CALL_ID_CASES: Array<[string, object[][], string[]]> = [
  ["one id in every reply", [[gEdit("dup", 1)], [gEdit("dup", 10)], [gEdit("dup", 20)]], ["dup", "fx_call_1", "fx_call_2"]],
  ["one id three times in one reply", [[gEdit("same", 1), gEdit("same", 10), gEdit("same", 20)]], ["same", "fx_call_1", "fx_call_2"]],
  ["empty ids", [[gEdit("", 1), gEdit("", 10), gEdit("", 20)]], ["fx_call_1", "fx_call_2", "fx_call_3"]],
];

for (const [label, replies, ids] of CALL_ID_CASES) {
  test.skipIf(!tmuxAvailable())(
    `edits whose calls have ${label} each run and count, live and after resume`,
    async () => {
      const root = createStoryRoot();
      roots.push(root);
      writeFileSync(join(root.workspace, "g.tse"), G_TSE);
      const finalText = "Joined three blocks of g.tse.";
      const batch = replies.length === 1 ? createHeldSseStream() : null;
      const gateway = startFakeGateway([
        ...replies.map((calls, index) => {
          const events = [
            ...(index === 0 ? [{ type: "text-delta", id: "text_edit", delta: "Joining three blocks." }] : []),
            ...calls,
          ];
          if (!batch) return fakeGatewaySse([...events, TOOL_CALLS_FINISH]);
          for (const event of events) batch.sendRaw(sseData(event));
          return batch.response;
        }),
        fakeGatewayFinalText(finalText),
      ]);
      gateways.push(gateway);
      const session = await TmuxSession.create({ cwd: root.workspace, env: storyEnv(root, gateway), width: 110, height: 60 });
      sessions.push(session);
      await session.waitForComposer();
      await session.sendText("Join three blocks of g.tse.");
      if (batch) await finishVisibleBatch(session, batch, "● Writing 3 edits for g.tse");
      await session.waitForText(finalText, TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      const live = paneLines(await session.waitForText(/^ {2}1 file changed /m, TIMEOUT));

      expect(readFileSync(join(root.workspace, "g.tse"), "utf8").match(/g joined/g)).toHaveLength(3);
      expect(live.join("\n")).not.toContain("malformed");
      expect(live.filter((line) => line.includes("Edited g.tse"))).toEqual(["● Edited g.tse +3/-21 · 3 edits"]);
      expect(live.find((line) => line.startsWith("  1 file changed"))).toStartWith("  1 file changed +3 -21");
      // The model gets each call back under the id fx keeps, with its result.
      expect(promptCallIds(gateway.requests.at(-1)!.body)).toEqual({ calls: ids, results: ids });

      await session.kill();
      sessions.splice(sessions.indexOf(session), 1);
      const { lines } = await resumeStory(root, gateway, finalText);
      expect(lines).toContain("● Edited g.tse +3/-21 · 3 edits");
      expect(lines.find((line) => line.startsWith("  1 file changed"))).toStartWith("  1 file changed +3 -21");
    },
    TIMEOUT,
  );
}

test.skipIf(!tmuxAvailable())(
  "TUI row, Ctrl+O, and resume show plain failure text while model, fx ask, and literal entities stay untouched",
  async () => {
    const root = createStoryRoot();
    roots.push(root);
    writeFileSync(join(root.home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission_mode: "auto", permission: {} }));
    writeFileSync(join(root.workspace, "sample.txt"), "hello\n");
    const finalText = "TST2245_TUI_DONE";
    const gateway = startFakeGateway([
      fakeGatewaySse([
        { type: "tool-call", toolCallId: "call_read_quote", toolName: "read_file", input: { path: 'nowhere"dir' } },
        TOOL_CALLS_FINISH,
      ]),
      fakeGatewayFinalText("TST2245_READ_DONE"),
      fakeGatewaySse([
        { type: "tool-call", toolCallId: "call_fetch_quote", toolName: "web_fetch", input: { url: "https://example.com", 'bad"field': 1 } },
        TOOL_CALLS_FINISH,
      ]),
      fakeGatewayFinalText("TST2245_FETCH_DONE"),
      fakeGatewaySse([
        {
          type: "tool-call",
          toolCallId: "call_edit_entity",
          toolName: "edit_file",
          input: {
            path: "sample.txt",
            old_string: "literal &quot; missing",
            new_string: "next",
          },
        },
        TOOL_CALLS_FINISH,
      ]),
      fakeGatewayFinalText(finalText),
    ]);
    gateways.push(gateway);

    const env = { ...storyEnv(root, gateway), FX_PERMISSION_MODE: "auto" };
    const session = await TmuxSession.create({
      cwd: root.workspace,
      env,
      width: 120,
      height: 60,
    });
    sessions.push(session);
    await session.waitForComposer();
    await session.sendText("Check missing read.");
    await session.waitForText("TST2245_READ_DONE", TIMEOUT);
    await session.waitForComposer(TIMEOUT);

    await session.sendText("Check bad fetch field.");
    await session.waitForText("TST2245_FETCH_DONE", TIMEOUT);
    await session.waitForComposer(TIMEOUT);

    await session.sendText("Check literal entity edit.");
    await session.waitForText(finalText, TIMEOUT);
    await session.waitForComposer(TIMEOUT);

    // Ctrl+O detail shows plain quote for read_file & web_fetch and leaves edit_file's literal &quot; untouched.
    await session.sendKeys("C-o");
    const detail = await session.waitForText("esc close", TIMEOUT);
    expect(detail).toContain('Path not found: nowhere"dir');
    expect(detail).toContain('web_fetch field "bad"field" is not allowed');
    expect(detail).not.toContain("nowhere&quot;dir");
    expect(detail).not.toContain("bad&quot;field");
    expect(detail).toContain("literal &quot; missing");

    // Model still receives scalar-encoded nowhere&quot;dir and bad&quot;field.
    expect(gateway.requests.length).toBeGreaterThanOrEqual(4);
    expect(gateway.requests[1]!.body).toContain("Path not found: nowhere&quot;dir");
    expect(gateway.requests[1]!.body).not.toContain('Path not found: nowhere"dir');
    expect(gateway.requests[3]!.body).toContain("web_fetch field \\\"bad&quot;field\\\" is not allowed");

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);

    // Resumed TUI Ctrl+O shows plain quote for read_file & web_fetch as well.
    const { resumed } = await resumeStory(root, gateway, finalText, undefined, {
      ready: /TST2245_TUI_DONE/,
      width: 120,
      height: 60,
    });
    await resumed.sendKeys("C-o");
    const resumedDetail = await resumed.waitForText("esc close", TIMEOUT);
    expect(resumedDetail).toContain('Path not found: nowhere"dir');
    expect(resumedDetail).toContain('web_fetch field "bad"field" is not allowed');
    expect(resumedDetail).not.toContain("nowhere&quot;dir");
    expect(resumedDetail).not.toContain("bad&quot;field");

    // fx ask output stays unchanged (same JSON summary; model still sees scalar-encoded nowhere&quot;dir).
    const askGateway = startFakeGateway([
      fakeGatewayToolCall("call_ask_read", "read_file", { path: 'nowhere"dir' }),
      fakeGatewayFinalText("TST2245_ASK_DONE"),
    ]);
    gateways.push(askGateway);
    const askRoot = createStoryRoot();
    roots.push(askRoot);
    const askRun = await runFx(["ask", "--json", "Run glob"], {
      cwd: askRoot.workspace,
      env: { ...storyEnv(askRoot, askGateway), FX_PERMISSION_MODE: "auto" },
    });
    expect(askRun.code).toBe(0);
    expect(JSON.parse(askRun.stdout)).toMatchObject({
      output: "TST2245_ASK_DONE",
      final_output: "TST2245_ASK_DONE",
      exit_code: 0,
      tool_calls: [{ name: "read_file", status: "error" }],
    });
    expect(askGateway.requests.length).toBeGreaterThanOrEqual(2);
    expect(askGateway.requests[1]!.body).toContain("Path not found: nowhere&quot;dir");
    expect(askGateway.requests[1]!.body).not.toContain('Path not found: nowhere"dir');
  },
  TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "a fetch's row and Ctrl+O lines show its URL as the one URL reader shows it, live and after a resume",
  async () => {
    const root = createStoryRoot({ permission_mode: "auto", permission: { web_fetch: { "domain:example.com": "deny" } } });
    roots.push(root);
    const deniedUrl = "https://example.com/p?a&token=tok_test_D1&b=1#x&y";
    const fragmentUrl = "https://example.com/cb#access_token=tok_test_D2&state=x";
    // A last path part of a known token shape, such as a webhook's key.
    const pathTokenUrl = `https://example.com/v1/ghp_tok_test_${"A".repeat(27)}`;
    // web_fetch refuses a URL with a password before it sends anything.
    const failedUrl = "https://user:tok_test_F1@docs.example.org/p";
    // No reader reads one host from it, so none of it shows.
    const unreadableUrl = "https://user:pw@host:tok_test_T3/x";
    // A URL inside a query value shows by the same rule.
    const nestedUrl = "https://example.com/n?next=https://user:tok_test_N1@other.com/x";
    // A host that holds a `;` or `,`, and nested user info that holds a `&`.
    const semicolonUrl = "https://example.com/s?a=https://a.com;token=tok_test_REG1";
    const ampersandUrl = "https://example.com/q?next=https://user:1234&tok_test_ADV4@other.com/x";
    const pathCommaUrl = "https://example.com/r/https://a.com,https://user:tok_test_ADV6@b.com/x";
    // Read with `a.com;b=https` as its host, its path would be `//user:...@b.com` and name the row.
    const topSemicolonUrl = "https://a.com;b=https://user:tok_test_ADV7@b.com";
    const finalText = "TST3024_DONE";
    const gateway = startFakeGateway([
      fakeGatewaySse([
        { type: "tool-call", toolCallId: "fetch_denied", toolName: "web_fetch", input: { url: deniedUrl } },
        { type: "tool-call", toolCallId: "fetch_fragment", toolName: "web_fetch", input: { url: fragmentUrl } },
        { type: "tool-call", toolCallId: "fetch_path_token", toolName: "web_fetch", input: { url: pathTokenUrl } },
        { type: "tool-call", toolCallId: "fetch_failed", toolName: "web_fetch", input: { url: failedUrl } },
        { type: "tool-call", toolCallId: "fetch_unreadable", toolName: "web_fetch", input: { url: unreadableUrl } },
        { type: "tool-call", toolCallId: "fetch_nested", toolName: "web_fetch", input: { url: nestedUrl } },
        // A url that is not a string shows none of it.
        { type: "tool-call", toolCallId: "fetch_nonstr_array", toolName: "web_fetch", input: { url: ["https://user:pw@host:tok_test_NONSTR1/x"] } },
        { type: "tool-call", toolCallId: "fetch_nonstr_object", toolName: "web_fetch", input: { url: { u: "https://user:pw@host:tok_test_NONSTR2/x" } } },
        { type: "tool-call", toolCallId: "fetch_semicolon", toolName: "web_fetch", input: { url: semicolonUrl } },
        { type: "tool-call", toolCallId: "fetch_ampersand", toolName: "web_fetch", input: { url: ampersandUrl } },
        { type: "tool-call", toolCallId: "fetch_path_comma", toolName: "web_fetch", input: { url: pathCommaUrl } },
        { type: "tool-call", toolCallId: "fetch_top_semicolon", toolName: "web_fetch", input: { url: topSemicolonUrl } },
        TOOL_CALLS_FINISH,
      ]),
      fakeGatewayFinalText(finalText),
    ]);
    gateways.push(gateway);
    const session = await TmuxSession.create({
      cwd: root.workspace,
      env: { ...storyEnv(root, gateway), FX_PERMISSION_MODE: "auto" },
      width: 120,
      height: 60,
    });
    sessions.push(session);
    await session.waitForComposer();
    await session.sendText("Fetch the pages.");
    await session.waitForReplyAndTurnEnd(finalText, TIMEOUT);
    await session.waitForComposer(TIMEOUT);

    const rows = [
      "Denied p · example.com",
      "Denied cb · example.com",
      "Denied [redacted] · example.com",
      "Couldn't fetch p · docs.example.org",
      "Couldn't fetch [redacted URL]",
      "Denied s · example.com",
    ];
    // Each Ctrl+O line shows the URL cut at the first redacted segment or parameter.
    const fullLines = [
      "Denied https://example.com/p?a&token=[redacted]",
      "Denied https://example.com/cb#access_token=[redacted]",
      "Denied https://example.com/v1/[redacted]",
      "Couldn't fetch https://[redacted]@docs.example.org/p",
      "Couldn't fetch [redacted URL]",
      "Denied https://example.com/[redacted]",
      "Denied https://example.com/s?a=[redacted]",
    ];
    const expectNoToken = (screen: string, lines: string[]) => {
      if (screen.includes("tok_test_")) throw new Error(`the screen shows a tok_test_ value:\n${screen}`);
      for (const line of lines) expect(screen).toContain(line);
    };
    // Both calls whose url is not a string show that url as unreadable in Ctrl+O.
    const expectFull = (screen: string) => {
      expectNoToken(screen, fullLines);
      expect(screen.split("url: [redacted URL]").length - 1).toBe(2);
    };
    expectNoToken(await session.captureFullScrollback(), rows);
    await session.sendKeys("C-o");
    expectFull(await session.waitForText("esc close", TIMEOUT));
    // The model gets its own calls back as it sent them.
    expect(gateway.requests[1]!.body).toContain(deniedUrl);
    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);

    const { resumed, lines } = await resumeStory(root, gateway, finalText, undefined, { ready: /TST3024_DONE/, width: 120 });
    expectNoToken(lines.join("\n"), rows);
    await resumed.sendKeys("C-o");
    expectFull(await resumed.waitForText("esc close", TIMEOUT));
  },
  TIMEOUT * 2,
);

test.skipIf(!tmuxAvailable())(
  "Ctrl+O hides a url nested in a fetch's other arguments, its own or a toolbox run's, as ACP does, live and after a resume",
  async () => {
    const root = createStoryRoot({ permission_mode: "auto", permission: { web_fetch: { "domain:example.com": "deny" } } });
    roots.push(root);
    const url = "https://example.com/ok";
    // The model's own JSON text, so `\u0075` and `\u0074` reach fx as escapes of `u` and `t`.
    const escapedExtra = String.raw`{"url":["https://\u0075ser:pw@host:\u0074ok_test_E3/x"]}`;
    const finalText = "TST3556_DONE";
    const gateway = startFakeGateway([
      fakeGatewaySse([
        { type: "tool-call", toolCallId: "fetch_nested_array", toolName: "web_fetch", input: { url, extra: { url: ["https://user:pw@host:tok_test_E1/x"] } } },
        { type: "tool-call", toolCallId: "fetch_nested_string", toolName: "web_fetch", input: { url, extra: { url: "https://user:pw@host:tok_test_E2/x" } } },
        { type: "tool-call", toolCallId: "fetch_nested_escape", toolName: "web_fetch", input: `{"url":"${url}","extra":${escapedExtra}}` },
        { type: "tool-call", toolCallId: "toolbox_nested_object", toolName: "toolbox", input: { run: "web_fetch", arguments: { url, extra: { url: { u: "https://user:pw@host:tok_test_E4/x" } } } } },
        { type: "tool-call", toolCallId: "toolbox_nested_escape", toolName: "toolbox", input: `{"run":"web_fetch","arguments":{"url":"${url}","extra":${escapedExtra}}}` },
        TOOL_CALLS_FINISH,
      ]),
      fakeGatewayFinalText(finalText),
    ]);
    gateways.push(gateway);
    const session = await TmuxSession.create({
      cwd: root.workspace,
      env: { ...storyEnv(root, gateway), FX_PERMISSION_MODE: "auto" },
      width: 120,
      height: 60,
    });
    sessions.push(session);
    await session.waitForComposer();
    await session.sendText("Fetch the pages.");
    await session.waitForReplyAndTurnEnd(finalText, TIMEOUT);
    await session.waitForComposer(TIMEOUT);

    const expectHidden = (screen: string) => {
      if (screen.includes("tok_test_") || screen.includes("user:pw")) throw new Error(`the screen shows a nested URL's secret:\n${screen}`);
    };
    // Every call's top-level URL stays readable, and each nested url shows as ACP shows it.
    // A toolbox run of web_fetch reads as a direct call of it (`toolbox.shownBuiltinRun`).
    const expectFull = (screen: string) => {
      expectHidden(screen);
      expect(screen).toContain(`Couldn't fetch ${url}`);
      expect(screen.split(`extra: {"url":"[redacted URL]"}`).length - 1).toBe(5);
    };
    expectHidden(await session.captureFullScrollback());
    await session.sendKeys("C-o");
    expectFull(await session.waitForText("esc close", TIMEOUT));
    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);

    const { resumed, lines } = await resumeStory(root, gateway, finalText, undefined, { ready: /TST3556_DONE/, width: 120 });
    expectHidden(lines.join("\n"));
    await resumed.sendKeys("C-o");
    expectFull(await resumed.waitForText("esc close", TIMEOUT));
  },
  TIMEOUT * 2,
);

for (const mode of ["streamed-start", "complete-call-only"] as const) {
  test.skipIf(!tmuxAvailable())(
    `held ${mode} tool calls show 1, 2, then 3 pending headers before finish without early execution or blank reply`,
    async () => {
      const encoder = new TextEncoder();
      const finalText = mode === "streamed-start" ? "THREE_PENDING_STREAMED_DONE" : "THREE_PENDING_COMPLETE_ONLY_DONE";
      let timer: ReturnType<typeof setInterval> | undefined;
      let sendEvent: ((event: object) => void) | undefined;
      let closeStream: (() => void) | undefined;
      let opened = () => {};
      const streamReady = new Promise<void>((resolve) => (opened = resolve));

      const root = createStoryRoot();
      roots.push(root);
      const outPath = join(root.workspace, "out.txt");
      writeFileSync(join(root.workspace, "README.md"), "alpha marker\n");

      const gateway = startFakeGateway([
        () =>
          new Response(
            new ReadableStream<Uint8Array>({
              start(controller) {
                const send = (event: object) =>
                  controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
                sendEvent = send;
                closeStream = () => {
                  clearInterval(timer);
                  controller.enqueue(encoder.encode("data: [DONE]\n\n"));
                  controller.close();
                };
                send({ type: "text-delta", id: "intro", delta: "Checking files now.\n" });
                send({ type: "text-end", id: "intro" });
                if (mode === "streamed-start") {
                  send({ type: "tool-input-start", id: "w1", toolName: "write_file" });
                } else {
                  send({
                    type: "tool-call",
                    toolCallId: "w1",
                    toolName: "write_file",
                    input: { content: "hello\n", path: "out.txt" },
                  });
                }
                timer = setInterval(() => controller.enqueue(encoder.encode(": hold\n\n")), 50);
                opened();
              },
              cancel() {
                clearInterval(timer);
              },
            }),
            { headers: { "content-type": "text/event-stream" } },
          ),
        fakeGatewayFinalText(finalText),
      ]);
      gateways.push(gateway);

      const session = await TmuxSession.create({
        cwd: root.workspace,
        env: { ...storyEnv(root, gateway), FX_PERMISSION_MODE: "full-access" },
        width: 120,
        height: 40,
      });
      sessions.push(session);
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Write, read, and search.");
      await streamReady;

      // 1st header: pending write before finish, never claiming execution or writing early.
      // Before its path arrives the write has no row and nothing counts it.
      if (mode === "streamed-start") {
        const oneBare = await session.waitForSteadyPane((pane) => pane.includes("Checking files now.") && RUNNING_ROW.test(pane), TIMEOUT);
        expect(toolRowLines(oneBare)).toEqual([]);
        expect(oneBare).not.toContain("Writing");
        expect(oneBare).not.toContain("Saving");
        expect(oneBare).not.toContain("Wrote");
        expect(existsSync(outPath)).toBe(false);

        sendEvent!({ type: "tool-input-delta", id: "w1", delta: '{"content":"hello\\n","path":"out.txt"}' });
        sendEvent!({ type: "tool-input-end", id: "w1" });
        sendEvent!({
          type: "tool-call",
          toolCallId: "w1",
          toolName: "write_file",
          input: { content: "hello\n", path: "out.txt" },
        });
      }
      const oneNamed = await session.waitForText("● Writing out.txt", TIMEOUT);
      expect(oneNamed).toContain("Checking files now.");
      expect(oneNamed).not.toContain("Saving out.txt");
      expect(oneNamed).not.toContain("Wrote out.txt");
      expect(oneNamed).not.toContain("hello");
      expect(existsSync(outPath)).toBe(false);

      // 2nd header: pending read arrives while finish is still held. Until
      // its path arrives it has no row and the header does not count it.
      if (mode === "streamed-start") {
        sendEvent!({ type: "tool-input-start", id: "r1", toolName: "read_file" });
        const twoHeld = await session.waitForSteadyPane((pane) => pane.includes("● Writing out.txt"), TIMEOUT);
        expect(toolRowLines(twoHeld)).toEqual(["● Writing out.txt"]);
        expect(twoHeld).toContain("Checking files now.");
        expect(twoHeld).not.toContain("Preparing");
        expect(twoHeld).not.toContain("Read a file");
        sendEvent!({ type: "tool-input-delta", id: "r1", delta: '{"path":"README.md"}' });
        sendEvent!({ type: "tool-input-end", id: "r1" });
      }
      sendEvent!({ type: "tool-call", toolCallId: "r1", toolName: "read_file", input: { path: "README.md" } });
      const twoNamed = await session.waitForPane(
        (pane) =>
          pane.includes("● Preparing 2 tool calls") &&
          pane.includes("├ Writing out.txt") &&
          pane.includes("└ Preparing to read README.md"),
        TIMEOUT,
      );
      expect(twoNamed).toContain("Checking files now.");
      expect(existsSync(outPath)).toBe(false);

      // 3rd header: pending search arrives while finish is still held. Until
      // its pattern arrives it has no row and the header does not count it.
      if (mode === "streamed-start") {
        sendEvent!({ type: "tool-input-start", id: "g1", toolName: "grep_files" });
        const threeHeld = await session.waitForSteadyPane((pane) => pane.includes("└ Preparing to read README.md"), TIMEOUT);
        expect(toolRowLines(threeHeld)).toEqual(["● Preparing 2 tool calls", "├ Writing out.txt", "└ Preparing to read README.md"]);
        expect(threeHeld).toContain("Checking files now.");
        expect(threeHeld).not.toContain("Preparing to search");
        expect(threeHeld).not.toContain("Searched");
        sendEvent!({ type: "tool-input-delta", id: "g1", delta: '{"pattern":"alpha"}' });
        sendEvent!({ type: "tool-input-end", id: "g1" });
      }
      sendEvent!({ type: "tool-call", toolCallId: "g1", toolName: "grep_files", input: { pattern: "alpha" } });
      const threeNamed = await session.waitForPane(
        (pane) =>
          pane.includes("● Preparing 3 tool calls") &&
          pane.includes("├ Writing out.txt") &&
          pane.includes("├ Preparing to read README.md") &&
          pane.includes("└ Preparing to search alpha"),
        TIMEOUT,
      );
      expect(threeNamed).toContain("Checking files now.");
      expect(existsSync(outPath)).toBe(false);

      // Release finish: all three execute and update their rows in place without dropping the intro or final reply.
      sendEvent!({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
      closeStream!();
      const doneRaw = await session.waitForReplyAndTurnEnd(finalText, TIMEOUT);
      expect(doneRaw).toContain("Checking files now.");
      expect(doneRaw).toContain(finalText);
      const donePane = paneLines(doneRaw);
      const toolRows = donePane.filter((line) => /^[●├└] /.test(line));
      expect(toolRows.some((line) => line.startsWith("├ Wrote out.txt +1"))).toBe(true);
      expect(toolRows.some((line) => line === "├ Read README.md")).toBe(true);
      expect(toolRows.some((line) => line === "└ Searched alpha")).toBe(true);
      expect(toolRows.some((line) => line.includes("Pending"))).toBe(false);
      expect(toolRows).toHaveLength(4);
      expect(existsSync(outPath)).toBe(true);

      await session.kill();
      sessions.splice(sessions.indexOf(session), 1);
      const { lines: resumedLines } = await resumeStory(root, gateway, finalText, undefined, {
        ready: new RegExp(finalText),
        width: 120,
      });
      const resumedRows = resumedLines.filter((line) => /^[●├└] /.test(line));
      expect(resumedRows.some((line) => line.startsWith("├ Wrote out.txt +1"))).toBe(true);
      expect(resumedRows.some((line) => line === "├ Read README.md")).toBe(true);
      expect(resumedRows.some((line) => line === "└ Searched alpha")).toBe(true);
    },
    TIMEOUT * 2,
  );
}

test.skipIf(!tmuxAvailable())(
  "a streamed edit updates its file row without losing counts or moving the composer",
  async () => {
    const root = createStoryRoot();
    roots.push(root);
    const path = "desktop/src/main.ts";
    const file = join(root.workspace, path);
    writeFileSync(file, "before\nnext\n");
    const stream = createHeldSseStream();
    const finalText = "Both changes applied.";
    const gateway = startFakeGateway([
      fakeGatewayToolCall("first", "edit_file", { path, old_string: "before", new_string: "after" }),
      stream.response,
      fakeGatewayFinalText(finalText),
    ]);
    gateways.push(gateway);
    const tape = join(root.root, "editing.fxtape");
    const session = await TmuxSession.create({
      cwd: root.workspace, env: { ...storyEnv(root, gateway), FX_RECORD: tape }, width: 80, height: 24,
    });
    sessions.push(session);
    const rows = (grid: string[]) => grid.filter((line) => /^[●├└] /.test(line)).map((line) => line.trimEnd());
    const before = "● Edited main.ts +1/-1";
    const writing = "● Writing an edit for main.ts +1/-1";
    const done = "● Edited main.ts +2/-2 · 2 edits";
    try {
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Apply two changes to main.ts.");
      await session.waitForText(before, TIMEOUT);
      const composer = findFooterBlocks(await session.capturePaneGrid()).at(-1)!.input;
      stream.sendRaw(sseData({ type: "tool-input-start", id: "second", toolName: "edit_file" }));
      // Before its path arrives the edit adds nothing, and the file's row stays as it was.
      const bare = await session.waitForSteadyPane((pane) => pane.includes(before), TIMEOUT);
      expect(rows(paneLines(bare))).toEqual([before]);
      expect(bare).not.toMatch(/Writing an edit|Pending edit/);
      stream.sendRaw(sseData({ type: "tool-input-delta", id: "second", delta: `{"path":"${path}",` }));
      const held = await session.waitForText(writing, TIMEOUT);
      expect(rows(paneLines(held))).toEqual([writing]);
      expect(readFileSync(file, "utf8")).toBe("after\nnext\n");
      const input = { path, old_string: "next", new_string: "last" };
      stream.sendRaw([
        { type: "tool-input-delta", id: "second", delta: '"old_string":"next","new_string":"last"}' },
        { type: "tool-input-end", id: "second" },
        { type: "tool-call", toolCallId: "second", toolName: "edit_file", input },
        TOOL_CALLS_FINISH,
        "[DONE]",
      ].map(sseData).join(""));
      stream.close();
      const finished = await session.waitForReplyAndTurnEnd(finalText, TIMEOUT);
      expect(rows(paneLines(finished))).toEqual([done]);
      expect(readFileSync(file, "utf8")).toBe("after\nlast\n");
      const frames = [...replayGrids(FX_BIN, tape, join(root.root, "replay")).values()];
      const start = frames.findIndex((frame) => rows(frame).includes(before));
      const end = frames.findIndex((frame) => rows(frame).includes(done));
      expect(start).toBeGreaterThanOrEqual(0);
      expect(end).toBeGreaterThan(start);
      expect(frames.slice(start, end).some((frame) => rows(frame).includes(writing))).toBe(true);
      for (const frame of frames.slice(start, end)) {
        expect(rows(frame)).toHaveLength(1);
        expect(rows(frame)[0]).not.toMatch(/Pending|…$|\.\.\.$/);
        expect(rows(frame)[0]).toContain("main.ts");
        expect(findFooterBlocks(frame).at(-1)?.input).toBe(composer);
      }
    } finally {
      stream.close();
    }
  },
  TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "a third request joins the read row and keeps the composer steady while tools finish",
  async () => {
    const root = createStoryRoot();
    roots.push(root);
    for (const name of ["one.md", "two.md"]) writeFileSync(join(root.workspace, name), "needle\n");
    const tape = join(root.root, "tool-rows.fxtape");
    const stream = createHeldSseStream();
    const reply = heldFakeGatewayFinalText();
    const executed = Promise.withResolvers<void>();
    const gateway = startFakeGateway([() => stream.response, () => {
      executed.resolve();
      return reply.response;
    }]);
    gateways.push(gateway);
    const session = await TmuxSession.create({
      cwd: root.workspace,
      env: { ...storyEnv(root, gateway), FX_RECORD: tape },
      width: 80,
      height: 24,
    });
    sessions.push(session);
    const children = (grid: string[]) => grid.filter((row) => /^[├└] /.test(row)).map((row) => row.trimEnd());
    try {
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Check both files and search.");
      stream.sendRaw(gatewayStreamedCall({ id: "one", name: "read_file", args: { path: "one.md" } }));
      stream.sendRaw(gatewayStreamedCall({ id: "search", name: "grep_files", args: { pattern: "needle" } }));
      stream.sendRaw(gatewayStreamedCall({ id: "two", name: "read_file", args: { path: "two.md" } }));
      await session.waitForText("├ Preparing to read one.md, two.md", TIMEOUT);
      const before = await session.capturePaneGrid();
      const composer = findFooterBlocks(before).at(-1)!.input;
      expect(children(before)).toEqual(["├ Preparing to read one.md, two.md", "└ Preparing to search needle"]);
      stream.sendRaw(sseData(TOOL_CALLS_FINISH) + sseData("[DONE]"));
      stream.close();
      await executed.promise;
      await session.sendLiteral("still-typing");
      await session.waitForText("still-typing", TIMEOUT);
      const after = await session.capturePaneGrid();
      expect(children(after)).toEqual(["├ Read one.md, two.md", "└ Searched needle"]);
      expect(findFooterBlocks(after).at(-1)!.input).toBe(composer);
      const grids = [...replayGrids(FX_BIN, tape, join(root.root, "replay")).values()];
      const first = grids.findIndex((grid) => children(grid).includes("├ Preparing to read one.md, two.md"));
      expect(first).toBeGreaterThanOrEqual(0);
      for (const grid of grids.slice(first)) {
        expect(children(grid)).toHaveLength(2);
        expect(findFooterBlocks(grid).at(-1)?.input).toBe(composer);
      }
      await session.sendKeys("C-u");
      reply.release("Both files checked.");
      const finished = await session.waitForReplyAndTurnEnd("Both files checked.", TIMEOUT);
      expect(children(paneLines(finished))).toEqual(children(after));
    } finally {
      stream.close();
      reply.dispose();
    }
  },
  TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "grouped reads count distinct ids once and update in place with sanitized targets",
  async () => {
    const encoder = new TextEncoder();
    const finalText = "SAME_TOOL_PENDING_DONE";
    let timer: ReturnType<typeof setInterval> | undefined;
    let sendEvent: ((event: object) => void) | undefined;
    let closeStream: (() => void) | undefined;
    let opened = () => {};
    const streamReady = new Promise<void>((resolve) => (opened = resolve));

    const root = createStoryRoot();
    roots.push(root);
    writeFileSync(join(root.workspace, "a.md"), "a\n");
    writeFileSync(join(root.workspace, "b.md"), "b\n");
    const tape = join(root.root, "sanitized-pending.fxtape");

    const gateway = startFakeGateway([
      () =>
        new Response(
          new ReadableStream<Uint8Array>({
            start(controller) {
              const send = (event: object) =>
                controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
              sendEvent = send;
              closeStream = () => {
                clearInterval(timer);
                controller.enqueue(encoder.encode("data: [DONE]\n\n"));
                controller.close();
              };
              send({ type: "tool-input-start", id: "read_1", toolName: "read_file" });
              send({ type: "tool-input-start", id: "read_2", toolName: "read_file" });
              timer = setInterval(() => controller.enqueue(encoder.encode(": hold\n\n")), 50);
              opened();
            },
            cancel() {
              clearInterval(timer);
            },
          }),
          { headers: { "content-type": "text/event-stream" } },
        ),
      fakeGatewayFinalText(finalText),
    ]);
    gateways.push(gateway);

    const session = await TmuxSession.create({
      cwd: root.workspace,
      env: { ...storyEnv(root, gateway), FX_PERMISSION_MODE: "full-access", FX_RECORD: tape },
      width: 120,
      height: 40,
    });
    sessions.push(session);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Read both files and search.");
    await streamReady;

    // Before their paths arrive the reads have no row, and nothing counts them.
    const twoBare = await session.waitForSteadyPane((pane) => RUNNING_ROW.test(pane), TIMEOUT);
    expect(toolRowLines(twoBare)).toEqual([]);
    expect(twoBare).not.toContain("Preparing");

    // A repeated start for read_1 updates in place without adding a duplicate row,
    // and a streamed search target carrying a C1 control byte is rendered as escaped text.
    sendEvent!({ type: "tool-input-delta", id: "read_1", delta: '{"path":"a.md"}' });
    sendEvent!({ type: "tool-input-start", id: "read_1", toolName: "read_file" });
    sendEvent!({ type: "tool-input-delta", id: "read_2", delta: '{"path":"b.md"}' });
    sendEvent!({ type: "tool-call", toolCallId: "read_1", toolName: "read_file", input: { path: "a.md" } });
    sendEvent!({ type: "tool-call", toolCallId: "read_2", toolName: "read_file", input: { path: "b.md" } });
    sendEvent!({ type: "tool-input-start", id: "grep_ctrl", toolName: "grep_files" });
    sendEvent!({ type: "tool-input-delta", id: "grep_ctrl", delta: JSON.stringify({ pattern: CONTROL_QUERY }) });
    sendEvent!({ type: "tool-input-end", id: "grep_ctrl" });
    sendEvent!({ type: "tool-call", toolCallId: "grep_ctrl", toolName: "grep_files", input: { pattern: CONTROL_QUERY } });
    const threeNamed = await session.waitForPane(
      (pane) =>
        pane.includes("● Preparing 3 tool calls") &&
        pane.includes("├ Preparing to read a.md, b.md") &&
        pane.includes(`└ Preparing to search ${CONTROL_QUERY_SHOWN}`),
      TIMEOUT,
    );
    expect(paneLines(threeNamed).filter((line) => /^[├└] /.test(line))).toHaveLength(2);

    sendEvent!({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
    closeStream!();
    const finalPane = paneLines(await session.waitForReplyAndTurnEnd(finalText, TIMEOUT));
    expect(finalPane.filter((line) => line.includes("a.md") || line.includes("b.md"))).toEqual([
      "├ Read a.md, b.md",
    ]);
    expect(finalPane).toContain(`└ Searched ${CONTROL_QUERY_SHOWN}`);
    expect(finalPane.some((line) => line.includes("Pending"))).toBe(false);
    const recorded = await recordedText(tape, "sanitized pending and completed search row", (text) =>
      text.includes(CONTROL_QUERY_TAIL),
    );
    expect(writesRawC1(recorded)).toBe(false);
  },
  TIMEOUT * 2,
);

test.skipIf(!tmuxAvailable())(
  "denied edit, failed read, and cancelled pending command, question, and toolbox preserve outcomes without phantom success",
  async () => {
    const encoder = new TextEncoder();
    const afterOutcome = "PENDING_OUTCOMES_DONE";
    let holdTimer: ReturnType<typeof setInterval> | undefined;
    let sendHeld: ((event: object) => void) | undefined;
    let openedCancel = () => {};
    const cancelReady = new Promise<void>((resolve) => (openedCancel = resolve));

    const root = createStoryRoot();
    roots.push(root);
    writeFileSync(join(root.workspace, "locked.txt"), "before\n");
    writeFileSync(
      join(root.home, ".fx", "settings.json"),
      JSON.stringify({ permission: { edit_file: { "*": "deny" } } }),
    );

    const gateway = startFakeGateway([
      // Turn 1: denied edit + failed read, both streamed with starts.
      fakeGatewaySse([
        { type: "tool-input-start", id: "edit_denied", toolName: "edit_file" },
        { type: "tool-input-delta", id: "edit_denied", delta: '{"path":"locked.txt","old_string":"before","new_string":"after"}' },
        { type: "tool-input-end", id: "edit_denied" },
        { type: "tool-call", toolCallId: "edit_denied", toolName: "edit_file", input: { path: "locked.txt", old_string: "before", new_string: "after" } },
        { type: "tool-input-start", id: "read_missing", toolName: "read_file" },
        { type: "tool-input-delta", id: "read_missing", delta: '{"path":"does-not-exist.txt"}' },
        { type: "tool-input-end", id: "read_missing" },
        { type: "tool-call", toolCallId: "read_missing", toolName: "read_file", input: { path: "does-not-exist.txt" } },
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      ]),
      fakeGatewayFinalText(afterOutcome),
      // Turn 2: held pending command, toolbox, and question cancelled via Esc before finish.
      () =>
        new Response(
          new ReadableStream<Uint8Array>({
            start(controller) {
              const send = (event: object) =>
                controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
              sendHeld = send;
              send({ type: "text-delta", id: "p2", delta: "Preparing actions.\n" });
              send({ type: "text-end", id: "p2" });
              send({ type: "tool-input-start", id: "cmd_1", toolName: "shell" });
              send({ type: "tool-input-start", id: "tb_1", toolName: "toolbox" });
              send({ type: "tool-input-start", id: "ask_1", toolName: "ask_user_question" });
              holdTimer = setInterval(() => controller.enqueue(encoder.encode(": hold\n\n")), 50);
              openedCancel();
            },
            cancel() {
              clearInterval(holdTimer);
            },
          }),
          { headers: { "content-type": "text/event-stream" } },
        ),
    ]);
    gateways.push(gateway);

    const session = await TmuxSession.create({
      cwd: root.workspace,
      env: { ...storyEnv(root, gateway), FX_PERMISSION_MODE: "auto" },
      width: 120,
      height: 45,
    });
    sessions.push(session);
    await session.waitForComposer(TIMEOUT);

    // Turn 1: denial and failure preserve accurate status and never report success.
    await session.sendText("Edit locked and read missing.");
    const t1 = paneLines(await session.waitForReplyAndTurnEnd(afterOutcome, TIMEOUT));
    expect(t1.some((line) => /Denied.*locked\.txt/.test(line))).toBe(true);
    expect(t1.some((line) => /Couldn't read does-not-exist\.txt/.test(line))).toBe(true);
    expect(t1.some((line) => /Edited locked\.txt/.test(line))).toBe(false);
    expect(t1.some((line) => /Read does-not-exist\.txt/.test(line))).toBe(false);

    // Turn 2: pending command, toolbox, and question appear before finish, then cancel cleanly on Esc.
    await session.sendText("Prepare command, toolbox, and question.");
    await cancelReady;
    // The turn's own rows, below its text.
    const turnRows = (pane: string) => toolRowLines(pane.slice(pane.lastIndexOf("Preparing actions.")));
    // Before their arguments arrive the command and the toolbox call have no
    // row and nothing counts them. A question keeps its own pending row.
    const bare = await session.waitForSteadyPane((pane) => pane.includes("Preparing actions.") && RUNNING_ROW.test(pane), TIMEOUT);
    expect(turnRows(bare)).toEqual(["● Writing a question"]);
    expect(bare).not.toContain("Writing a command");
    expect(bare).not.toContain("Preparing a tool call");
    expect(bare).not.toContain("Ran ");
    for (const [id, toolName, input] of [
      ["cmd_1", "shell", { action: "run", command: "printf PREPARED_ONLY" }],
      ["tb_1", "toolbox", { search: "release notes" }],
    ] as const) {
      sendHeld!({ type: "tool-input-delta", id, delta: JSON.stringify(input) });
      sendHeld!({ type: "tool-input-end", id });
      sendHeld!({ type: "tool-call", toolCallId: id, toolName, input });
    }
    const held = await session.waitForPane(
      (pane) => turnRows(pane).some((row) => row.includes("Writing a command: printf")) &&
        turnRows(pane).some((row) => row.includes("release notes")),
      TIMEOUT,
    );
    expect(held).toContain("Preparing actions.");
    expect(held).toContain("Writing a question");
    expect(held).not.toContain("Ran ");
    expect(held).not.toContain("PREPARED_ONLY");

    await session.sendInterruptEscapePair(TIMEOUT);
    await session.waitForStableComposer(TIMEOUT);
    const cancelledPane = await session.captureFullScrollback();
    expect(cancelledPane).toContain("Preparing actions.");
    expect(cancelledPane).toContain("Cancelled");
    expect(cancelledPane).not.toContain("Ran ");
    expect(cancelledPane).not.toContain("Tool was not executed");
  },
  TIMEOUT * 2,
);

test.skipIf(!tmuxAvailable())(
  "held unknown tool call does not delay later known pending headers and preserves final call order",
  async () => {
    const encoder = new TextEncoder();
    const unknownToolName = "mcp__missing__probe";
    const finalText = "MIXED_UNKNOWN_KNOWN_DONE";
    let timer: ReturnType<typeof setInterval> | undefined;
    let sendEvent: ((event: object) => void) | undefined;
    let closeStream: (() => void) | undefined;
    let opened = () => {};
    const streamReady = new Promise<void>((resolve) => (opened = resolve));

    const root = createStoryRoot();
    roots.push(root);
    writeFileSync(join(root.workspace, "a.md"), "alpha\n");

    const gateway = startFakeGateway([
      () =>
        new Response(
          new ReadableStream<Uint8Array>({
            start(controller) {
              const send = (event: object) =>
                controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
              sendEvent = send;
              closeStream = () => {
                clearInterval(timer);
                controller.enqueue(encoder.encode("data: [DONE]\n\n"));
                controller.close();
              };
              send({
                type: "tool-call",
                toolCallId: "unknown_0",
                toolName: unknownToolName,
                input: { path: "secret.txt" },
              });
              send({
                type: "tool-call",
                toolCallId: "read_1",
                toolName: "read_file",
                input: { path: "a.md" },
              });
              send({
                type: "tool-call",
                toolCallId: "shell_2",
                toolName: "shell",
                input: { action: "run", command: "printf MIXED_OK" },
              });
              timer = setInterval(() => controller.enqueue(encoder.encode(": hold\n\n")), 50);
              opened();
            },
            cancel() {
              clearInterval(timer);
            },
          }),
          { headers: { "content-type": "text/event-stream" } },
        ),
      fakeGatewayFinalText(finalText),
    ]);
    gateways.push(gateway);

    const session = await TmuxSession.create({
      cwd: root.workspace,
      env: { ...storyEnv(root, gateway), FX_PERMISSION_MODE: "full-access" },
      width: 120,
      height: 40,
    });
    sessions.push(session);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Run the unknown tool, then read and run a command.");
    await streamReady;

    // Known calls after an unknown tool show their pending rows immediately before finish,
    // without leaking the raw unknown tool name or claiming execution early.
    const held = await session.waitForPane(
      (pane) =>
        pane.includes("● Preparing 2 tool calls") &&
        pane.includes("├ Preparing to read a.md") &&
        pane.includes("└ Writing a command: printf"),
      TIMEOUT,
    );
    expect(held).not.toContain(unknownToolName);
    expect(held).not.toContain("MIXED_OK");
    expect(held).not.toContain("Read a.md");
    expect(held).not.toContain("Ran printf MIXED_OK");

    sendEvent!({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
    closeStream!();
    const donePane = paneLines(await session.waitForReplyAndTurnEnd(finalText, TIMEOUT));
    const childRows = donePane.filter((line) => /^[├└] /.test(line));
    expect(childRows).toEqual([
      `├ Couldn't run ${unknownToolName}`,
      "├ Read a.md",
      "└ Ran printf MIXED_OK",
    ]);
    expect(donePane.some((line) => line.includes("Pending"))).toBe(false);
  },
  TIMEOUT * 2,
);

test.skipIf(!tmuxAvailable())(
  "held pending command streams only safe program summaries and never exposes raw arguments or secrets in any compact frame",
  async () => {
    const encoder = new TextEncoder();
    const finalText = "PENDING_SUMMARY_SAFE_DONE.";
    const secret = "sk-test-9876543210fedcba987654";
    const fullCommand = `API_KEY=${secret} cd ~/.fx/sessions/v2; grep -l -i "Chief Of Staff" */log.jsonl 2>/dev/null | head; `;
    let sendEvent: ((event: object) => void) | null = null;
    let closeStream: (() => void) | null = null;
    let timer: ReturnType<typeof setInterval> | undefined;
    let opened!: () => void;
    const streamReady = new Promise<void>((resolve) => {
      opened = resolve;
    });

    const root = createStoryRoot();
    roots.push(root);
    const tape = join(root.root, "pending-command.tape");

    const gateway = startFakeGateway([
      () =>
        new Response(
          new ReadableStream<Uint8Array>({
            start(controller) {
              const send = (event: object) =>
                controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
              sendEvent = send;
              closeStream = () => {
                clearInterval(timer);
                controller.enqueue(encoder.encode("data: [DONE]\n\n"));
                controller.close();
              };
              send({ type: "tool-input-start", id: "cmd_safe_1", toolName: "shell" });
              send({
                type: "tool-input-delta",
                id: "cmd_safe_1",
                delta: `{"action":"run","command":"API_KEY=${secret} cd ~/.fx/sessions/v2; grep -l -i \\"Chief`,
              });
              timer = setInterval(() => controller.enqueue(encoder.encode(": hold\n\n")), 50);
              opened();
            },
            cancel() {
              clearInterval(timer);
            },
          }),
          { headers: { "content-type": "text/event-stream" } },
        ),
      fakeGatewayFinalText(finalText),
    ]);
    gateways.push(gateway);

    const session = await TmuxSession.create({
      cwd: root.workspace,
      env: { ...storyEnv(root, gateway), FX_PERMISSION_MODE: "full-access", FX_RECORD: tape },
      width: 120,
      height: 40,
    });
    sessions.push(session);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Check sessions safely.");
    await streamReady;

    // While partial JSON is held before finish, the command has no row at all.
    const partialHeld = await session.waitForSteadyPane((pane) => RUNNING_ROW.test(pane), TIMEOUT);
    expect(toolRowLines(partialHeld)).toEqual([]);
    expect(partialHeld).not.toContain("Writing a command");
    expect(partialHeld).not.toContain("Chief");
    expect(partialHeld).not.toContain(secret);
    expect(partialHeld).not.toContain("API_KEY");
    expect(partialHeld).not.toContain(".fx/sessions");

    // Delivering the full tool-call before finish keeps only the safe program summary.
    sendEvent!({
      type: "tool-input-delta",
      id: "cmd_safe_1",
      delta: ` Of Staff\\" */log.jsonl 2>/dev/null | head; ","yield_time_ms":5000}`,
    });
    sendEvent!({ type: "tool-input-end", id: "cmd_safe_1" });
    sendEvent!({
      type: "tool-call",
      toolCallId: "cmd_safe_1",
      toolName: "shell",
      input: { action: "run", command: fullCommand, yield_time_ms: 5000 },
    });
    const completeHeld = await session.waitForPane(
      (pane) => pane.includes("● Writing a command: grep"),
      TIMEOUT,
    );
    expect(completeHeld).not.toContain("Chief Of Staff");
    expect(completeHeld).not.toContain(secret);
    expect(completeHeld).not.toContain(".fx/sessions");

    sendEvent!({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
    closeStream!();
    const donePane = await session.waitForReplyAndTurnEnd(finalText, TIMEOUT);
    expect(donePane).toContain("● Ran grep");

    await session.sendText("/quit");
    await session.waitForSessionEnd(TIMEOUT);

    const replay = await runFx(["replay", tape, "--frames"], { cwd: root.workspace, env: { HOME: root.home } });
    expect(replay.code).toBe(0);
    const frameRows = replay.stdout
      .split("\n")
      .map((line) => line.replace(/^\|/, "").replace(/\|$/, "").trimEnd())
      .filter((line) => /^(●|├|└) /.test(line));
    expect(frameRows.some((row) => row.includes("Writing a command: grep"))).toBe(true);
    expect(frameRows.filter((row) => row === "● Writing a command")).toEqual([]);
    expect(frameRows.filter((row) => row.includes("Chief Of Staff"))).toEqual([]);
    expect(frameRows.filter((row) => row.includes("Chief"))).toEqual([]);
    expect(frameRows.filter((row) => row.includes(secret))).toEqual([]);
    expect(frameRows.filter((row) => row.includes(".fx/sessions"))).toEqual([]);
  },
  TIMEOUT * 2,
);

test.skipIf(!tmuxAvailable())(
  "same-turn repeated tool calls reconcile distinct step rows without crashing across stream shapes and resume",
  async () => {
    const shellArgs = (marker: string) =>
      JSON.stringify({
        request: {
          action: "run",
          command: `printf '${marker}\\n' >> effects; printf 'RESULT_${marker}\\n'`,
        },
      });
    const argsA = shellArgs("A");
    const argsB = shellArgs("B");
    const piece = (index: number, id: string | undefined, name: string | undefined, args?: string) => ({
      index,
      id,
      type: "function",
      function: { name, arguments: args },
    });
    const sse = (model: string, op: number, deltas: unknown[][], cut = false) => {
      const frame = (delta: unknown, finish_reason: string | null = null) =>
        `data: ${JSON.stringify({ id: `chat-${op}`, model, choices: [{ index: 0, delta, finish_reason }] })}\n\n`;
      const body =
        deltas.map((tool_calls) => frame({ tool_calls })).join("") +
        (cut ? "" : `${frame({}, "tool_calls")}data: [DONE]\n\n`);
      return new Response(body, { headers: { "content-type": "text/event-stream" } });
    };

    const waitForPaneExit = async (session: TmuxSession, timeoutMs: number): Promise<number | null> => {
      const deadline = Date.now() + timeoutMs;
      while (Date.now() < deadline) {
        const status = session.paneStatus();
        if (status.dead) return status.status;
        await Bun.sleep(25);
      }
      throw new Error(`Timed out waiting for pane to exit; last pane:\n${await session.capturePane()}`);
    };

    const modes = ["whole", "early", "late", "late-full", "contention", "changed", "retry-same-step"] as const;
    for (const mode of modes) {
      let op = 0;
      const toolHistories: [string, string][] = [];
      const fixture = createConfiguredProviderFixture(({ model, messages }) => {
        const has = (needle: string) =>
          messages.some((m) => m.role === "user" && JSON.stringify(m.content).includes(needle));
        if (!has("PROBE") && !has("NEXT_TURN")) return chatCompletion(model, "TITLE");
        op += 1;
        const toolResults = messages
          .filter((m) => m.role === "tool")
          .map((m): [string, string] => [
            String(m.tool_call_id ?? ""),
            /RESULT_[AB]/.exec(String(m.content ?? ""))?.[0] ?? "other",
          ]);
        if (toolResults.length > 0) toolHistories.push(...toolResults.slice(toolHistories.length));
        if (has("NEXT_TURN")) return chatCompletion(model, "SECOND_DONE");

        if (op === 1) return sse(model, op, [[piece(0, "same", "shell", argsA)]]);
        if (mode === "retry-same-step") {
          if (op === 2) {
            return new Response("service unavailable", { status: 503, headers: { "retry-after": "0" } });
          }
          if (op === 3) {
            return sse(model, op, [
              [piece(0, undefined, "shell", argsA.slice(0, 22))],
              [piece(0, "same", undefined, argsA.slice(22))],
            ]);
          }
          return chatCompletion(model, "FIRST_DONE");
        }
        if (op === 2) {
          if (mode === "whole") return sse(model, op, [[piece(0, "same", "shell", argsA)]]);
          if (mode === "early") {
            return sse(model, op, [
              [piece(0, "same", "shell", argsA.slice(0, 22))],
              [piece(0, undefined, undefined, argsA.slice(22))],
            ]);
          }
          if (mode === "late") {
            return sse(model, op, [
              [piece(0, undefined, "shell", argsA.slice(0, 22))],
              [piece(0, "same", undefined, argsA.slice(22))],
            ]);
          }
          if (mode === "late-full") {
            return sse(model, op, [
              [piece(0, undefined, "shell", argsA)],
              [{ index: 0, id: "same" }],
            ]);
          }
          if (mode === "contention") {
            return sse(model, op, [
              [piece(1, "same", "shell", argsB)],
              [piece(0, "same", "shell", argsA)],
            ]);
          }
          return sse(model, op, [[piece(0, "same", "shell", argsB)]]);
        }
        return chatCompletion(model, "FIRST_DONE");
      });

      const fxHome = join(fixture.home, ".fx");
      const stderr1 = join(fixture.home, "err1.log");
      const stderr2 = join(fixture.home, "err2.log");
      const env = {
        ...fixture.env,
        FX_DISABLE_KEYCHAIN: "1",
        FX_HOME: fxHome,
        FX_SOUND: "0",
        FX_PERMISSION_MODE: "full-access",
      };
      const effectsPath = join(fixture.workspace, "effects");
      const readEffects = () =>
        existsSync(effectsPath) ? readFileSync(effectsPath, "utf8").split("\n").filter(Boolean) : [];

      let pane: TmuxSession | undefined;
      try {
        pane = await TmuxSession.create({
          cmd: shellQuote(FX_BIN),
          cwd: fixture.workspace,
          env,
          isolated: true,
          width: 118,
          height: 42,
          startupWaitMs: 100,
          stderrPath: stderr1,
          remainOnExit: true,
        });
        await pane.waitForComposer(TIMEOUT);
        await pane.sendText("PROBE");
        const livePane = await pane.waitForReplyAndTurnEnd("FIRST_DONE", TIMEOUT);
        const expectedCount = mode === "contention" ? 3 : 2;
        const expectedBlock =
          mode === "contention"
            ? "● Ran commands ✓\n├ Ran printf ×2\n└ Ran printf"
            : mode === "changed"
              ? "● Ran commands ✓\n├ Ran printf\n└ Ran printf"
              : `● Ran printf ×${expectedCount}`;
        expect(livePane).toContain(expectedBlock);
        expect(livePane).toContain(`Ran ${expectedCount} commands`);
        await pane.sendText("/exit");
        expect(await waitForPaneExit(pane, TIMEOUT)).toBe(0);
        await pane.kill();
        pane = undefined;

        const err1 = existsSync(stderr1) ? readFileSync(stderr1, "utf8") : "";
        expect(err1).not.toContain("lifecycle reconciliation collision");

        const expectedEffects =
          mode === "contention" ? ["A", "A", "B"] : mode === "changed" ? ["A", "B"] : ["A", "A"];
        expect(readEffects().sort()).toEqual(expectedEffects.slice().sort());
        if (mode === "changed") {
          expect(toolHistories).toEqual([
            ["same", "RESULT_A"],
            ["fx_call_1", "RESULT_B"],
          ]);
        } else if (mode === "contention") {
          expect(toolHistories).toEqual([
            ["same", "RESULT_A"],
            ["same", "RESULT_A"],
            ["fx_call_1", "RESULT_B"],
          ]);
        } else {
          expect(toolHistories).toEqual([
            ["same", "RESULT_A"],
            ["same", "RESULT_A"],
          ]);
        }

        if (mode === "whole" || mode === "late") {
          const sessionId = rootSessionIds(fixture.home)[0];
          expect(sessionId).toBeDefined();
          pane = await TmuxSession.create({
            cmd: [FX_BIN, "--resume", sessionId!].map(shellQuote).join(" "),
            cwd: fixture.workspace,
            env,
            isolated: true,
            width: 118,
            height: 42,
            startupWaitMs: 100,
            stderrPath: stderr2,
            remainOnExit: true,
          });
          await pane.waitForComposer(TIMEOUT);
          expect(readEffects()).toEqual(["A", "A"]);
          await pane.sendText("NEXT_TURN");
          const resumedPane = await pane.waitForReplyAndTurnEnd("SECOND_DONE", TIMEOUT);
          expect(resumedPane).toContain("● Ran printf ×2");
          expect(resumedPane).toContain("Ran 2 commands");
          await pane.sendText("/exit");
          expect(await waitForPaneExit(pane, TIMEOUT)).toBe(0);
          expect(readEffects()).toEqual(["A", "A"]);
          const err2 = existsSync(stderr2) ? readFileSync(stderr2, "utf8") : "";
          expect(err2).not.toContain("lifecycle reconciliation collision");
        }
      } finally {
        if (pane) await pane.kill();
        fixture.close();
      }
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "gateway SSE same-turn repeated tool call keeps canonical id and two live rows",
  async () => {
    const root = createStoryRoot("fx-gateway-repeat-");
    roots.push(root);
    const argsA = JSON.stringify({
      action: "run",
      command: "printf 'G\\n' >> effects; printf 'GW_OK\\n'",
    });
    const seenToolIds: string[][] = [];
    let step = 0;
    const gateway = startDynamicFakeGateway((body) => {
      const parsed = JSON.parse(body);
      const prompt = Array.isArray(parsed.prompt) ? parsed.prompt : [];
      const hasProbe = prompt.some(
        (m: { role?: string; content?: unknown }) => m.role === "user" && JSON.stringify(m.content).includes("GW_PROBE"),
      );
      if (!hasProbe) return fakeGatewayFinalText("TITLE");
      step += 1;
      const results = prompt
        .filter((m: { role?: string }) => m.role === "tool")
        .flatMap((m: { content?: { toolCallId?: string }[] }) =>
          Array.isArray(m.content) ? m.content.map((part) => String(part.toolCallId ?? "")) : [],
        );
      if (results.length > 0) seenToolIds.push(results);
      if (step === 1) {
        return fakeGatewaySse([
          { type: "start" },
          { type: "tool-input-start", id: "same", toolName: "shell" },
          { type: "tool-input-delta", id: "same", delta: argsA },
          { type: "tool-input-end", id: "same" },
          { type: "tool-call", toolCallId: "same", toolName: "shell", input: JSON.parse(argsA) },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]);
      }
      if (step === 2) {
        // Truncated attempt in Step 2: publishes provisional row ("fx_call_1"), then drops before finish.
        return fakeGatewaySse([
          { type: "start" },
          { type: "tool-input-start", id: "same", toolName: "shell" },
          { type: "tool-input-delta", id: "same", delta: argsA.slice(0, 16) },
        ]);
      }
      if (step === 3) {
        // Same-step retry reuses the same provisional id and reconciles cleanly to canonical "same".
        return fakeGatewaySse([
          { type: "start" },
          { type: "tool-input-start", id: "same", toolName: "shell" },
          { type: "tool-input-delta", id: "same", delta: argsA },
          { type: "tool-input-end", id: "same" },
          { type: "tool-call", toolCallId: "same", toolName: "shell", input: JSON.parse(argsA) },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]);
      }
      return fakeGatewayFinalText("GW_DONE");
    });
    gateways.push(gateway);

    const stderrPath = join(root.home, "gw-err.log");
    const session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      cwd: root.workspace,
      env: {
        ...storyEnv(root, gateway),
        FX_SOUND: "0",
        FX_DISABLE_KEYCHAIN: "1",
      },
      isolated: true,
      width: 118,
      height: 42,
      startupWaitMs: 100,
      stderrPath,
      remainOnExit: true,
    });
    sessions.push(session);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("GW_PROBE");
    const pane = await session.waitForReplyAndTurnEnd("GW_DONE", TIMEOUT);
    expect(pane).toContain("● Ran printf ×2");
    expect(pane).toContain("Ran 2 commands");
    await session.sendText("/exit");
    const deadline = Date.now() + TIMEOUT;
    while (Date.now() < deadline && !session.paneStatus().dead) await Bun.sleep(25);
    expect(session.paneStatus().dead).toBe(true);
    expect(session.paneStatus().status).toBe(0);
    const stderr = existsSync(stderrPath) ? readFileSync(stderrPath, "utf8") : "";
    expect(stderr).not.toContain("lifecycle reconciliation collision");
    const effects = readFileSync(join(root.workspace, "effects"), "utf8").split("\n").filter(Boolean);
    expect(effects).toEqual(["G", "G"]);
    expect(seenToolIds).toEqual([["same"], ["same"], ["same", "same"]]);
  },
  TIMEOUT * 2,
);

test.skipIf(!tmuxAvailable())(
  "streamed write_file and edit_file preserve step_order across single, repeated, denied, cancelled, and resumed flows",
  async () => {
    type FileMode =
      | "single-write"
      | "single-edit"
      | "repeat-write"
      | "repeat-edit"
      | "deny-write"
      | "deny-edit"
      | "cancel-edit";
    const piece = (index: number, id: string | undefined, name: string | undefined, args: string) => ({
      index,
      ...(id !== undefined ? { id } : {}),
      type: "function",
      function: { ...(name !== undefined ? { name } : {}), arguments: args },
    });
    const sse = (model: string, op: number, chunks: unknown[][]) => {
      const f = (delta: unknown, finish_reason: string | null = null) =>
        `data: ${JSON.stringify({ id: `chat-${op}`, model, choices: [{ index: 0, delta, finish_reason }] })}\n\n`;
      const body = chunks.map((tool_calls) => f({ tool_calls })).join("") + f({}, "tool_calls") + "data: [DONE]\n\n";
      return new Response(body, { headers: { "content-type": "text/event-stream" } });
    };

    const runFileCase = async (mode: FileMode) => {
      let op = 0;
      const fixture = createConfiguredProviderFixture((body: any) => {
        const hasPrompt = (t: string) =>
          (body.messages ?? []).some((m: any) => m.role === "user" && JSON.stringify(m.content).includes(t));
        if (!hasPrompt("FILE_PROBE")) return chatCompletion(body.model, "TITLE");
        op += 1;
        if (mode === "single-write") {
          if (op === 1) {
            const args = JSON.stringify({ path: "hello.txt", content: "line 1\nline 2\n" });
            return sse(body.model, op, [[piece(0, "call-1", "write_file", args)]]);
          }
          return chatCompletion(body.model, "FILE_DONE");
        }
        if (mode === "deny-write") {
          if (op === 1) {
            const args = JSON.stringify({ path: "created.txt", content: "must not be written\n" });
            return sse(body.model, op, [[piece(0, "call-1", "write_file", args)]]);
          }
          return chatCompletion(body.model, "FILE_DONE");
        }
        if (mode === "single-edit" || mode === "deny-edit" || mode === "cancel-edit") {
          if (op === 1) {
            const args = JSON.stringify({ path: "hello.txt", old_string: "old", new_string: "new" });
            return sse(body.model, op, [[piece(0, "call-1", "edit_file", args)]]);
          }
          return chatCompletion(body.model, "FILE_DONE");
        }
        if (mode === "repeat-write") {
          if (op === 1) {
            const args1 = JSON.stringify({ path: "hello.txt", content: "step 1\n" });
            return sse(body.model, op, [[piece(0, "same", "write_file", args1)]]);
          }
          if (op === 2) {
            const args2 = JSON.stringify({ path: "hello.txt", content: "step 2\n" });
            return sse(body.model, op, [
              [piece(0, undefined, "write_file", args2.slice(0, 18))],
              [piece(0, "same", undefined, args2.slice(18))],
            ]);
          }
          return chatCompletion(body.model, "FILE_DONE");
        }
        if (op === 1) {
          const args1 = JSON.stringify({ path: "hello.txt", old_string: "old", new_string: "mid" });
          return sse(body.model, op, [[piece(0, "same", "edit_file", args1)]]);
        }
        if (op === 2) {
          const args2 = JSON.stringify({ path: "hello.txt", old_string: "mid", new_string: "final" });
          return sse(body.model, op, [
            [piece(0, undefined, "edit_file", args2.slice(0, 18))],
            [piece(0, "same", undefined, args2.slice(18))],
          ]);
        }
        return chatCompletion(body.model, "FILE_DONE");
      });

      try {
        writeFileSync(join(fixture.workspace, "hello.txt"), "old\n");
        const fxHome = join(fixture.home, ".fx");
        const tracePath = join(fixture.home, "trace.log");
        const stderrPath = join(fixture.home, "err.log");
        const needsPrompt = mode === "deny-write" || mode === "deny-edit" || mode === "cancel-edit";
        const env: Record<string, string | undefined> = {
          ...fixture.env,
          AI_GATEWAY_API_KEY: undefined,
          FX_TEST_PROVIDER_TOKEN: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_HOME: fxHome,
          FX_SOUND: "0",
          FX_PERMISSION_MODE: needsPrompt ? "ask" : "full-access",
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "ui_activity",
        };

        const pane = await TmuxSession.create({
          cmd: shellQuote(FX_BIN),
          cwd: fixture.workspace,
          env,
          isolated: true,
          width: 118,
          height: 36,
          startupWaitMs: 90,
          stderrPath,
        });
        sessions.push(pane);
        await pane.waitForComposer(TIMEOUT);
        await pane.sendText("FILE_PROBE");

        if (mode === "deny-write" || mode === "deny-edit") {
          await pane.waitForText("Don't apply", TIMEOUT);
          await pane.sendKeys("3");
          await pane.waitForReplyAndTurnEnd("FILE_DONE", TIMEOUT);
        } else if (mode === "cancel-edit") {
          await pane.waitForText("Don't apply", TIMEOUT);
          await pane.sendKeys("Escape");
          await pane.waitForText("Cancelled", TIMEOUT);
          await pane.waitForComposer(TIMEOUT);
        } else {
          await pane.waitForReplyAndTurnEnd("FILE_DONE", TIMEOUT);
        }

        const liveScreen = await pane.captureFullScrollback();
        await pane.sendKeys("C-o");
        const liveFull = await pane.waitForText("esc close", TIMEOUT);
        await pane.sendKeys("Escape");
        await pane.waitForComposer(TIMEOUT);

        await pane.sendText("/exit");
        await pane.waitForSessionEnd(TIMEOUT);

        const traceText = existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "";
        const stderrText = existsSync(stderrPath) ? readFileSync(stderrPath, "utf8") : "";
        expect(stderrText).not.toContain("lifecycle reconciliation collision");
        expect(traceText).not.toContain("LifecycleReconciliationCollision");
        expect(traceText).not.toContain("late lifecycle event ignored");
        expect(liveFull).not.toContain("Tool was not executed");
        expect(liveFull).not.toContain("Tool completion was not reported");

        const fileContent = readFileSync(join(fixture.workspace, "hello.txt"), "utf8");
        if (mode === "single-write") {
          expect(liveScreen).not.toMatch(/· 2 writes/);
          expect(traceText).not.toContain("kind=authoritative_started turn_id=1 records=2");
          expect(liveFull).toContain("+ line 1");
          expect(fileContent).toBe("line 1\nline 2\n");
        } else if (mode === "single-edit") {
          expect(liveScreen).not.toMatch(/· 2 edits/);
          expect(traceText).not.toContain("kind=authoritative_started turn_id=1 records=2");
          expect(liveFull).toContain("+ new");
          expect(fileContent).toBe("new\n");
        } else if (mode === "repeat-write") {
          expect(liveScreen).not.toMatch(/· [34] writes/);
          expect(traceText).not.toContain("kind=authoritative_started turn_id=1 records=3");
          expect(liveFull).toContain("+ step 1");
          expect(liveFull).toContain("+ step 2");
          expect(fileContent).toBe("step 2\n");
        } else if (mode === "repeat-edit") {
          expect(liveScreen).not.toMatch(/· [34] edits/);
          expect(traceText).not.toContain("kind=authoritative_started turn_id=1 records=3");
          expect(liveFull).toContain("+ mid");
          expect(liveFull).toContain("+ final");
          expect(fileContent).toBe("final\n");
        } else if (mode === "deny-write") {
          expect(liveScreen).not.toMatch(/· 2 writes/);
          expect(traceText).not.toContain("kind=authoritative_started turn_id=1 records=2");
          expect(existsSync(join(fixture.workspace, "created.txt"))).toBe(false);
        } else {
          expect(liveScreen).not.toMatch(/· 2 edits/);
          expect(traceText).not.toContain("kind=authoritative_started turn_id=1 records=2");
          expect(fileContent).toBe("old\n");
        }

        const sessionId = rootSessionIds(fixture.home)[0];
        expect(sessionId).toBeDefined();
        const resumed = await TmuxSession.create({
          cmd: [FX_BIN, "--resume", sessionId!].map(shellQuote).join(" "),
          cwd: fixture.workspace,
          env,
          isolated: true,
          width: 118,
          height: 36,
          startupWaitMs: 90,
          stderrPath: join(fixture.home, "err-resume.log"),
        });
        sessions.push(resumed);
        await resumed.waitForComposer(TIMEOUT);
        const resumedScreen = await resumed.captureFullScrollback();
        await resumed.sendKeys("C-o");
        const resumedFull = await resumed.waitForText("esc close", TIMEOUT);
        await resumed.sendKeys("Escape");
        await resumed.waitForComposer(TIMEOUT);
        await resumed.sendText("/exit");
        await resumed.waitForSessionEnd(TIMEOUT);

        expect(resumedFull).not.toContain("Tool was not executed");
        expect(resumedFull).not.toContain("Tool completion was not reported");
        if (mode === "single-write") {
          expect(resumedScreen).not.toMatch(/· 2 writes/);
          expect(resumedFull).toContain("+ line 1");
        } else if (mode === "single-edit") {
          expect(resumedScreen).not.toMatch(/· 2 edits/);
          expect(resumedFull).toContain("+ new");
        } else if (mode === "repeat-write") {
          expect(resumedScreen).not.toMatch(/· [34] writes/);
          expect(resumedFull).toContain("+ step 1");
          expect(resumedFull).toContain("+ step 2");
        } else if (mode === "repeat-edit") {
          expect(resumedScreen).not.toMatch(/· [34] edits/);
          expect(resumedFull).toContain("+ mid");
          expect(resumedFull).toContain("+ final");
        } else if (mode === "deny-write") {
          expect(resumedScreen).not.toMatch(/· 2 writes/);
        } else {
          expect(resumedScreen).not.toMatch(/· 2 edits/);
        }
      } finally {
        fixture.close();
      }
    };

    for (const mode of [
      "single-write",
      "single-edit",
      "repeat-write",
      "repeat-edit",
      "deny-write",
      "deny-edit",
      "cancel-edit",
    ] as const) {
      await runFileCase(mode);
    }
  },
  TIMEOUT * 7,
);

// Skill reads stream in before and after a command, after a plan long enough
// that fx paints between the events of each call.
test.skipIf(!tmuxAvailable())(
  "skill reads streamed around a command keep one blank line above the activity in a long transcript",
  async () => {
    const root = createStoryRoot();
    roots.push(root);
    for (const name of ["factory", "how-to-work", "map-first", "profile", "ste-english"]) {
      const directory = join(root.home, ".fx", "skills", name);
      mkdirSync(directory, { recursive: true });
      writeFileSync(join(directory, "SKILL.md"), `---\nname: ${name}\ndescription: Story skill\n---\n${name} body\n`);
    }
    const held = createHeldSseStream();
    const gateway = startStoryGateway([
      { at: 0, response: () => held.response },
      { at: 7, text: "Read the plan." },
    ]);
    gateways.push(gateway);
    const tape = join(root.root, "live.fxtape");
    const session = await TmuxSession.create({
      cwd: root.workspace,
      env: { ...storyEnv(root, gateway), FX_RECORD: tape },
      width: 155,
      height: 24,
    });
    sessions.push(session);
    await session.waitForComposer();
    await session.sendText("plan the release");
    const plan = Array.from({ length: 2499 }, (_, i) => `Plan line ${i + 1} of a long plan that keeps every update of the transcript slow.`);
    held.sendRaw(sseData({ type: "text-delta", id: "intro", delta: `${plan.join("\n")}\nPlan line 2500.` }));
    await session.waitForText("Plan line 2500.", TIMEOUT);
    const calls = [
      { id: "c_read", name: "read_file", args: { path: "desktop/src/main.ts" } },
      ...["factory", "how-to-work", "map-first"].map((name) => ({ id: `c_${name}`, name: "toolbox", args: { open: name } })),
      { id: "c_shell", name: "shell", args: { action: "run", command: "sleep 2; echo slept" } },
      ...["profile", "ste-english"].map((name) => ({ id: `c_${name}`, name: "toolbox", args: { open: name } })),
    ];
    // A model writes each call's arguments a few characters at a time.
    for (const call of calls) {
      const json = JSON.stringify(call.args);
      held.sendRaw(sseData({ type: "tool-input-start", id: call.id, toolName: call.name }));
      await Bun.sleep(20);
      for (let at = 0; at < json.length; at += 4) {
        held.sendRaw(sseData({ type: "tool-input-delta", id: call.id, delta: json.slice(at, at + 4) }));
        await Bun.sleep(40);
      }
      held.sendRaw(sseData({ type: "tool-input-end", id: call.id }));
      held.sendRaw(sseData({ type: "tool-call", toolCallId: call.id, toolName: call.name, input: call.args }));
      await Bun.sleep(40);
    }
    held.sendRaw(sseData(TOOL_CALLS_FINISH) + sseData("[DONE]"));
    held.close();
    await session.waitForReplyAndTurnEnd("Read the plan.", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/quit");
    expect(await session.waitForSessionEnd(10_000)).toBe(true);
    // A row that shows and then folds into the skill row scrolls the screen
    // once and leaves a second blank line above the activity line.
    const frames = [...replayGrids(FX_BIN, tape, join(root.root, "replay")).values()];
    const gaps: string[] = [];
    let checked = 0;
    for (const [index, frame] of frames.entries()) {
      const activity = frame.findIndex((line) => /^. ?(Working|Running) \(\d+s\)/.test(line));
      if (activity < 0) continue;
      checked += 1;
      const last = frame.slice(0, activity).findLastIndex((line) => line.trim() !== "");
      if (activity - last - 1 !== 1) gaps.push(`frame ${index}:\n${frame.slice(Math.max(0, last - 6), activity + 1).join("\n")}`);
      const tree = treeRows(frame.slice(0, activity));
      const skillRow = tree.findIndex((line) => line.includes("skill"));
      if (skillRow >= 0 && tree.slice(skillRow).some((line) => line.includes("Preparing a tool call"))) gaps.push(`frame ${index} folds a row:\n${tree.join("\n")}`);
    }
    expect(checked).toBeGreaterThan(0);
    expect(gaps).toEqual([]);
    expect(frames.some((frame) => frame.some((line) => line.trimEnd() === "├ Read skills factory, how-to-work, map-first, profile, ste-english"))).toBe(true);
  },
  TIMEOUT * 2,
);

test.skipIf(!tmuxAvailable())(
  "cancelling mid-group then resuming keeps one tool group and does not duplicate step prose",
  async () => {
    for (const collapse of [false, true]) {
      const root = createStoryRoot();
      roots.push(root);
      writeFileSync(
        join(root.home, ".fx", "settings.json"),
        JSON.stringify({ auto_upgrade: false, collapse_tool_calls: collapse }),
      );
      const tcEvents = (id: string, command: string) => {
        const input = JSON.stringify({ action: "run", command, yield_time_ms: 15_000 });
        return [
          { type: "tool-input-start", id, toolName: "shell" },
          { type: "tool-input-delta", id, delta: input },
          { type: "tool-input-end", id },
          { type: "tool-call", toolCallId: id, toolName: "shell", input },
        ];
      };
      const gateway = startFakeGateway([
        fakeGatewaySse([
          { type: "text-delta", id: "t1", delta: "Mixed cancel." },
          ...tcEvents("c1", "echo ok"),
          ...tcEvents("c2", "false"),
          ...tcEvents("c3", "sleep 8"),
          TOOL_CALLS_FINISH,
        ]),
        fakeGatewayFinalText("done"),
      ]);
      gateways.push(gateway);

      const env = { ...storyEnv(root, gateway), FX_PERMISSION_MODE: "yolo" };
      const live = await TmuxSession.create({ cwd: root.workspace, env, width: 100, height: 30 });
      sessions.push(live);
      await live.waitForComposer(TIMEOUT);
      await live.sendText("run mixed cancel");
      await live.waitForText(collapse ? "✗ · 1 failed" : "Running sleep 8", TIMEOUT);
      await live.sendInterruptEscapePair(TIMEOUT);
      await live.waitForText("▪ Cancelled · What can fx do differently?", TIMEOUT);
      const liveScrollback = await live.captureFullScrollback();
      const groupAndCancelLines = (text: string) =>
        paneLines(text).filter((line) => /^[●├└▪] /.test(line));
      const liveRows = groupAndCancelLines(liveScrollback);
      const expectedRows = collapse
        ? ["● Ran 2 commands ✗ · 1 failed · 1 cancelled", "▪ Cancelled · What can fx do differently?"]
        : [
            "● Ran commands ✗ · 1 failed · 1 cancelled",
            "├ Ran echo ok",
            "├ Exited 1 false",
            "└ Cancelled sleep 8",
            "▪ Cancelled · What can fx do differently?",
          ];
      expect(liveRows).toEqual(expectedRows);
      expect(liveScrollback.split("Mixed cancel.").length - 1).toBe(1);

      await live.sendText("/quit");
      expect(await live.waitForSessionEnd(10_000)).toBe(true);
      await live.kill();
      sessions.splice(sessions.indexOf(live), 1);

      const resumed = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume last`,
        cwd: root.workspace,
        env,
        width: 100,
        height: 30,
      });
      sessions.push(resumed);
      await resumed.waitForText("▪ Cancelled · What can fx do differently?", TIMEOUT);
      const resumedScrollback = await resumed.captureFullScrollback();
      expect(groupAndCancelLines(resumedScrollback)).toEqual(expectedRows);
      expect(resumedScrollback.split("Mixed cancel.").length - 1).toBe(1);
      await resumed.sendKeys("C-o");
      await resumed.waitForText("esc close", TIMEOUT);
      const resumedFull = await resumed.capturePane();
      expect(resumedFull.split("Mixed cancel.").length - 1).toBe(1);
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "cancelling before all calls run keeps every cancelled and queued row on resume across compact, collapsed, and Ctrl+O views without sending fake tool results",
  async () => {
    const tcEvents = (id: string, command: string) => {
      const input = JSON.stringify({ action: "run", command, yield_time_ms: 15_000 });
      return [
        { type: "tool-input-start", id, toolName: "shell" },
        { type: "tool-input-delta", id, delta: input },
        { type: "tool-input-end", id },
        { type: "tool-call", toolCallId: id, toolName: "shell", input },
      ];
    };
    const groupAndCancelLines = (text: string) =>
      paneLines(text).filter((line) => /^[●├└▪] /.test(line));

    const cases = [
      {
        name: "cancel before any call completes (expanded)",
        collapse: false,
        permissionMode: "yolo",
        prose: "Early cancel.",
        calls: [
          { id: "p1_c1", command: "sleep 8" },
          { id: "p1_c2", command: "sleep 9" },
          { id: "p1_c3", command: "sleep 10" },
        ],
        waitFor: "Running sleep 8",
        cancelBySingleEsc: false,
        expectRows: [
          "● 3 tool calls · 3 commands · 3 cancelled",
          "├ Cancelled sleep 8",
          "├ Cancelled sleep 9",
          "└ Cancelled sleep 10",
          "▪ Cancelled · What can fx do differently?",
        ],
        expectCtrlO: ["sleep 8", "sleep 9", "sleep 10"],
        // Deferred shell(run) calls in yolo mode start concurrently, so every started call must be reported as "aborted by user".
        forbiddenModelIds: [] as string[],
        abortedModelIds: ["p1_c1", "p1_c2", "p1_c3"],
      },
      {
        name: "cancel mid-group with queued sibling (expanded)",
        collapse: false,
        permissionMode: "yolo",
        prose: "Mid cancel.",
        calls: [
          { id: "p2_c1", command: "echo ok" },
          { id: "p2_c2", command: "sleep 8" },
          { id: "p2_c3", command: "sleep 9" },
        ],
        waitFor: "Running sleep 8",
        cancelBySingleEsc: false,
        expectRows: [
          "● Ran a command ✓ · 2 cancelled",
          "├ Ran echo ok",
          "├ Cancelled sleep 8",
          "└ Cancelled sleep 9",
          "▪ Cancelled · What can fx do differently?",
        ],
        expectCtrlO: ["echo ok", "sleep 8", "sleep 9"],
        // Deferred shell(run) calls in yolo mode start concurrently, so every started call must be reported as "aborted by user".
        forbiddenModelIds: [] as string[],
        abortedModelIds: ["p2_c2", "p2_c3"],
      },
      {
        name: "cancel mid-group with queued sibling (collapsed)",
        collapse: true,
        permissionMode: "yolo",
        prose: "Mid collapsed cancel.",
        calls: [
          { id: "p2c_c1", command: "echo ok" },
          { id: "p2c_c2", command: "sleep 8" },
          { id: "p2c_c3", command: "sleep 9" },
        ],
        waitFor: "Running",
        cancelBySingleEsc: false,
        expectRows: [
          "● Ran 1 command ✓ · 2 cancelled",
          "▪ Cancelled · What can fx do differently?",
        ],
        expectCtrlO: ["echo ok", "sleep 8", "sleep 9"],
        // Deferred shell(run) calls in yolo mode start concurrently, so every started call must be reported as "aborted by user".
        forbiddenModelIds: [] as string[],
        abortedModelIds: ["p2c_c2", "p2c_c3"],
      },
      {
        name: "cancel during approval prompt",
        collapse: false,
        permissionMode: "ask",
        prose: "Approval cancel.",
        calls: [
          { id: "p5_c1", command: "echo approved" },
          { id: "p5_c2", command: "echo pending" },
          { id: "p5_c3", command: "sleep 8" },
        ],
        waitFor: "echo approved",
        cancelBySingleEsc: true,
        expectRows: [
          "● 3 tool calls · 3 commands · 3 cancelled",
          "├ Cancelled echo approved",
          "├ Cancelled echo pending",
          "└ Cancelled sleep 8",
          "▪ Cancelled · What can fx do differently?",
        ],
        expectCtrlO: ["echo approved", "echo pending", "sleep 8"],
        forbiddenModelIds: ["p5_c2", "p5_c3"],
        abortedModelIds: ["p5_c1"],
      },
    ];

    for (const c of cases) {
      const root = createStoryRoot();
      roots.push(root);
      writeFileSync(
        join(root.home, ".fx", "settings.json"),
        JSON.stringify({ auto_upgrade: false, collapse_tool_calls: c.collapse }),
      );
      const gateway = startFakeGateway([
        fakeGatewaySse([
          { type: "text-delta", id: "t1", delta: c.prose },
          ...c.calls.flatMap((call) => tcEvents(call.id, call.command)),
          TOOL_CALLS_FINISH,
        ]),
        fakeGatewayFinalText("FOLLOWUP_OK"),
      ]);
      gateways.push(gateway);

      const env = { ...storyEnv(root, gateway), FX_PERMISSION_MODE: c.permissionMode };
      const live = await TmuxSession.create({ cwd: root.workspace, env, width: 100, height: 32 });
      sessions.push(live);
      await live.waitForComposer(TIMEOUT);
      await live.sendText(`run ${c.name}`);
      await live.waitForText(c.waitFor, TIMEOUT);
      if (c.cancelBySingleEsc) {
        await live.waitForPane((pane) => pane.includes("Allow") || pane.includes("allow") || pane.includes("esc"), TIMEOUT);
        await live.sendKeys("Escape");
      } else {
        await live.sendInterruptEscapePair(TIMEOUT);
      }
      await live.waitForText("▪ Cancelled · What can fx do differently?", TIMEOUT);
      const liveScrollback = await live.captureFullScrollback();
      const liveRows = groupAndCancelLines(liveScrollback);
      if (c.expectRows) {
        expect(liveRows).toEqual(c.expectRows);
      }
      expect(liveScrollback.split(c.prose).length - 1).toBe(1);

      await live.sendText("/quit");
      expect(await live.waitForSessionEnd(10_000)).toBe(true);
      await live.kill();
      sessions.splice(sessions.indexOf(live), 1);

      const resumed = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume last`,
        cwd: root.workspace,
        env,
        width: 100,
        height: 32,
      });
      sessions.push(resumed);
      await resumed.waitForText("▪ Cancelled · What can fx do differently?", TIMEOUT);
      const resumedScrollback = await resumed.captureFullScrollback();
      expect(groupAndCancelLines(resumedScrollback)).toEqual(liveRows);
      expect(resumedScrollback.split(c.prose).length - 1).toBe(1);

      await resumed.sendKeys("C-o");
      await resumed.waitForText("esc close", TIMEOUT);
      const resumedFull = await resumed.capturePane();
      expect(resumedFull.split(c.prose).length - 1).toBe(1);
      for (const token of c.expectCtrlO) {
        expect(resumedFull).toContain(token);
      }
      await resumed.sendKeys("Escape");
      await resumed.waitForComposer(TIMEOUT);

      // Follow-up turn must succeed with valid model context (1:1 paired calls/results, no fake results for queued siblings).
      await resumed.sendText("continue now");
      await resumed.waitForText("FOLLOWUP_OK", TIMEOUT);
      const followupBody = gateway.requests[gateway.requests.length - 1]?.body ?? "";
      for (const forbiddenId of c.forbiddenModelIds) {
        expect(followupBody).not.toContain(forbiddenId);
      }
      const prompt = (JSON.parse(followupBody) as {
        prompt?: Array<{
          role?: string;
          content?: Array<{ type?: string; toolCallId?: string; output?: { type?: string; value?: string } }>;
        }>;
      }).prompt ?? [];
      const toolCallIds = prompt.flatMap((m) =>
        m.role === "assistant" && Array.isArray(m.content)
          ? m.content.filter((p) => p.type === "tool-call").map((p) => p.toolCallId)
          : [],
      );
      const toolResults = prompt.flatMap((m) =>
        m.role === "tool" && Array.isArray(m.content)
          ? m.content.filter((p) => p.type === "tool-result")
          : [],
      );
      expect(toolResults.map((p) => p.toolCallId)).toEqual(toolCallIds);
      for (const abortedId of c.abortedModelIds) {
        expect(toolResults.find((p) => p.toolCallId === abortedId)?.output).toEqual({
          type: "error-text",
          value: "aborted by user",
        });
      }
    }
  },
  TIMEOUT * 4,
);

test.skipIf(!tmuxAvailable())(
  "held response-language prose never flashes and vanishes before tool calls and stays ahead of tool rows when accepted",
  async () => {
    const extractRecordedTranscriptFrames = async (tapePath: string, promptPrefix: string) => {
      const replay = await runFx(["replay", "--frames", tapePath]);
      expect(replay.code).toBe(0);
      const frames: string[][] = [];
      let curLines: string[] = [];
      let inFrame = false;
      const flush = () => {
        if (!inFrame) return;
        const rows = curLines.map((l) => l.slice(1, -1).trimEnd());
        const promptIdx = rows.findIndex((r) => r.startsWith(`┃ ${promptPrefix}`));
        const composerIdx =
          promptIdx >= 0 ? rows.findIndex((r, i) => i > promptIdx && r.startsWith("────")) : -1;
        if (promptIdx >= 0 && composerIdx > promptIdx) {
          frames.push(rows.slice(promptIdx, composerIdx).filter((r) => r.length > 0 && !r.startsWith("• ")));
        }
      };
      for (const line of replay.stdout.split("\n")) {
        if (/^--- frame \d+/.test(line)) {
          flush();
          curLines = [];
          inFrame = true;
        } else if (line.startsWith("|")) {
          curLines.push(line);
        }
      }
      flush();
      return frames;
    };

    const threeShellEvents = () => [
      { type: "tool-input-start", id: "c1", toolName: "shell" },
      { type: "tool-input-delta", id: "c1", delta: JSON.stringify({ action: "run", command: "echo ONE" }) },
      { type: "tool-input-end", id: "c1" },
      { type: "tool-call", toolCallId: "c1", toolName: "shell", input: JSON.stringify({ action: "run", command: "echo ONE" }) },
      { type: "tool-input-start", id: "c2", toolName: "shell" },
      { type: "tool-input-delta", id: "c2", delta: JSON.stringify({ action: "run", command: "echo TWO" }) },
      { type: "tool-input-end", id: "c2" },
      { type: "tool-call", toolCallId: "c2", toolName: "shell", input: JSON.stringify({ action: "run", command: "echo TWO" }) },
      { type: "tool-input-start", id: "c3", toolName: "shell" },
      { type: "tool-input-delta", id: "c3", delta: JSON.stringify({ action: "run", command: "echo THREE" }) },
      { type: "tool-input-end", id: "c3" },
      { type: "tool-call", toolCallId: "c3", toolName: "shell", input: JSON.stringify({ action: "run", command: "echo THREE" }) },
      TOOL_CALLS_FINISH,
    ];

    // Case A: mismatched CJK pre-tool prose (accept_without_prose) must NEVER
    // appear on any frame and transcript row count must never drop (UI-3.6).
    {
      const root = createStoryRoot("held-lang-reject");
      roots.push(root);
      const tapePath = join(root.root, "reject.fxtape");
      const gateway = startFakeGateway([
        fakeGatewaySse([
          {
            type: "text-delta",
            id: "t1",
            delta: "我现在检查一下仓库里的文件配置和日志信息，确认为什么会出现这个现象。\n",
          },
          ...threeShellEvents(),
        ]),
        fakeGatewayFinalText("REJECT_CASE_DONE."),
      ]);
      gateways.push(gateway);

      const env = { ...storyEnv(root, gateway), FX_PERMISSION_MODE: "yolo" };
      const live = await TmuxSession.create({
        cwd: root.workspace,
        env: { ...env, FX_RECORD: tapePath },
        width: 120,
        height: 36,
      });
      sessions.push(live);
      await live.waitForComposer(TIMEOUT);
      await live.sendText("Please inspect the repository logs and check three commands.");
      await live.waitForReplyAndTurnEnd("REJECT_CASE_DONE.", TIMEOUT);
      await live.waitForComposer(TIMEOUT);
      const livePane = await live.capturePane();
      await live.sendText("/quit");
      expect(await live.waitForSessionEnd(10_000)).toBe(true);
      await live.kill();
      sessions.splice(sessions.indexOf(live), 1);

      const frames = await extractRecordedTranscriptFrames(tapePath, "Please inspect");
      expect(frames.length).toBeGreaterThan(0);
      let maxRows = 0;
      for (const frame of frames) {
        expect(frame.some((line) => /[\u4e00-\u9fff]/.test(line))).toBe(false);
        expect(frame.length).toBeGreaterThanOrEqual(maxRows);
        maxRows = frame.length;
      }

      const resumed = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume last`,
        cwd: root.workspace,
        env,
        width: 120,
        height: 36,
      });
      sessions.push(resumed);
      await resumed.waitForText("REJECT_CASE_DONE.", TIMEOUT);
      const resumedPane = await resumed.waitForComposer(TIMEOUT);
      const toolLines = (text: string) => paneLines(text).filter((l) => /^[●├└] /.test(l));
      expect(toolLines(livePane)).toEqual(toolLines(resumedPane));
    }

    // Case B: valid English pre-tool prose after non-Latin tool output
    // (hold-until-completion) must resolve at beforeToolRow so live order
    // keeps Step 1's Read group, Step 2's English prose, and Step 2's shell
    // group separate and identical to --resume last.
    {
      const root = createStoryRoot("held-lang-order");
      roots.push(root);
      writeFileSync(
        join(root.workspace, "foreign.txt"),
        "这是一段很长的中文日志内容，用来模拟读取包含非拉丁文字的诊断记录文件，确保触发语言延迟检查机制。".repeat(3),
      );
      const tapePath = join(root.root, "order.fxtape");
      const proseLine = "Checking the three workspace commands in pure English.";
      const gateway = startFakeGateway([
        fakeGatewaySse([
          { type: "tool-input-start", id: "r1", toolName: "read_file" },
          { type: "tool-input-delta", id: "r1", delta: JSON.stringify({ path: "foreign.txt" }) },
          { type: "tool-input-end", id: "r1" },
          { type: "tool-call", toolCallId: "r1", toolName: "read_file", input: JSON.stringify({ path: "foreign.txt" }) },
          TOOL_CALLS_FINISH,
        ]),
        fakeGatewaySse([
          { type: "text-delta", id: "t2", delta: proseLine },
          ...threeShellEvents(),
        ]),
        fakeGatewayFinalText("ORDER_CASE_DONE."),
      ]);
      gateways.push(gateway);

      const env = { ...storyEnv(root, gateway), FX_PERMISSION_MODE: "yolo" };
      const live = await TmuxSession.create({
        cwd: root.workspace,
        env: { ...env, FX_RECORD: tapePath },
        width: 120,
        height: 40,
      });
      sessions.push(live);
      await live.waitForComposer(TIMEOUT);
      await live.sendText("Please inspect foreign.txt and then run three checks.");
      await live.waitForReplyAndTurnEnd("ORDER_CASE_DONE.", TIMEOUT);
      await live.waitForComposer(TIMEOUT);
      const livePane = await live.capturePane();
      await live.sendText("/quit");
      expect(await live.waitForSessionEnd(10_000)).toBe(true);
      await live.kill();
      sessions.splice(sessions.indexOf(live), 1);

      const frames = await extractRecordedTranscriptFrames(tapePath, "Please inspect");
      expect(frames.length).toBeGreaterThan(0);
      let maxRows = 0;
      for (const frame of frames) {
        expect(frame.length).toBeGreaterThanOrEqual(maxRows);
        maxRows = frame.length;
      }

      const expectChronologicalOrder = (text: string) => {
        const lines = paneLines(text);
        const readIdx = lines.findIndex((l) => l === "● Read foreign.txt");
        const proseIdx = lines.findIndex((l) => l.includes(proseLine));
        const shellHeaderIdx = lines.findIndex((l) => l === "● Ran commands ✓");
        const doneIdx = lines.findIndex((l) => l.includes("ORDER_CASE_DONE."));
        expect(readIdx).toBeGreaterThanOrEqual(0);
        expect(proseIdx).toBeGreaterThan(readIdx);
        expect(shellHeaderIdx).toBeGreaterThan(proseIdx);
        expect(doneIdx).toBeGreaterThan(shellHeaderIdx);
      };
      expectChronologicalOrder(livePane);

      const resumed = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume last`,
        cwd: root.workspace,
        env,
        width: 120,
        height: 40,
      });
      sessions.push(resumed);
      await resumed.waitForText("ORDER_CASE_DONE.", TIMEOUT);
      const resumedPane = await resumed.waitForComposer(TIMEOUT);
      expectChronologicalOrder(resumedPane);
    }
  },
  TIMEOUT * 3,
);

const ROWS_UNKNOWN_MODEL = "no-such/model";
// An open subagent refuses a report rule that does not exist.
const ROWS_REFUSED = { report: "sometimes" };

function rowsRoot(settings: Record<string, unknown> = {}): StoryRoot {
  const root = createStoryRoot(settings);
  roots.push(root);
  return root;
}

function rowsProfile(root: StoryRoot, name: string): void {
  const folder = join(root.home, ".fx", "agents", name);
  mkdirSync(folder, { recursive: true });
  writeFileSync(join(folder, "profile.json"), JSON.stringify({ description: `${name} helper` }));
}

function rowsMessage(agent: string, message: string, extra: Record<string, unknown> = {}): Record<string, unknown> {
  return { action: "message", agent, message, ...extra };
}

function rowsAfterPrompt(pane: string, marker: string): string[] {
  const lines = paneLines(pane);
  const at = lines.findLastIndex((line) => line.includes(marker));
  if (at < 0) return [];
  return toolRowLines(lines.slice(at + 1).join("\n"));
}

function rowsBetweenPromptAndFinal(pane: string, prompt: string, final: string): string[] {
  const lines = paneLines(pane);
  const at = lines.findLastIndex((line) => line.includes(prompt));
  const end = lines.findIndex((line, index) => index > at && line.includes(final));
  if (at < 0) return [];
  return lines.slice(at + 1, end < 0 ? undefined : end).map((line) => line.trimEnd()).filter((line) => line !== "");
}

const MESSAGE_TEXT_PARTS = ["report back", "do this", "do the next task", "refuse work", "first try", "second try"];
const MESSAGE_PART_STOPWORDS = new Set(["the", "and", "this", "that", "then", "next", "task", "work", "back", "open", "edit", "with", "from", "your"]);

function messageTextParts(message: string): string[] {
  const parts = new Set(MESSAGE_TEXT_PARTS);
  parts.add(message.trim().toLowerCase());
  for (const raw of message.split(/\s+/)) {
    const word = raw.replace(/^[^A-Za-z0-9]+|[^A-Za-z0-9]+$/g, "").toLowerCase();
    if (!word) continue;
    if (/[^a-z]/.test(word)) {
      parts.add(word);
    } else if (word.length >= 4 && !MESSAGE_PART_STOPWORDS.has(word)) {
      parts.add(word);
    }
  }
  return [...parts];
}

function expectRefusedRowSaysNotArrived(row: string): void {
  expect(row.toLowerCase(), `row should say the message did not arrive: ${row}`).toMatch(/not sent|couldn't message/);
}

function expectRefusedRowCauseAndHiddenMessage(row: string, agent: string, cause: string, message: string): void {
  const lower = row.toLowerCase();
  expect(lower, `row should name the cause "${cause}": ${row}`).toContain(cause.toLowerCase());
  const at = lower.indexOf(agent.toLowerCase());
  const tail = at >= 0 ? lower.slice(at + agent.length) : lower;
  for (const part of messageTextParts(message)) {
    expect(tail, `row should show no text of the message (${part}): ${row}`).not.toContain(part);
  }
}

function checkStillRefusedRows(rows: string[], agents: string[], cause: string, message: string): void {
  for (const agent of agents) {
    const row = rows.find((line) => line.includes(agent) && /not sent|couldn't message/i.test(line));
    expect(row, `${agent} should still show its refused message:\n${rows.join("\n")}`).toBeDefined();
    expectRefusedRowCauseAndHiddenMessage(row!, agent, cause, message);
    expectRefusedRowSaysNotArrived(row!);
  }
}

test.skipIf(!tmuxAvailable())(
  "subagent message rows: an unknown model refusal names the cause and says the message was not sent, not that the subagent failed",
  async () => {
    const root = rowsRoot();
    const gateway = startDynamicFakeGateway((body) => {
      if (body.includes("You are the subagent")) return fakeGatewayFinalText("ROWS_CHILD_DONE");
      const prompt = storyPrompt(body);
      if (latestUserText(prompt).includes("ROWS_R1_CREATE")) {
        if (toolResultsAfter(prompt, "ROWS_R1_CREATE") === 0) {
          return fakeGatewayToolCall("rows_r1_create", "subagent", rowsMessage("reviewer", "First task", { report: "never" }));
        }
        return fakeGatewayFinalText("ROWS_R1_CREATED");
      }
      if (toolResultsAfter(prompt, "ROWS_R1_REFUSE") === 0) {
        return fakeGatewayToolCall("rows_r1_refuse", "subagent", rowsMessage("tester", "Do the next task", { model: ROWS_UNKNOWN_MODEL }));
      }
      return fakeGatewayFinalText("ROWS_R1_DONE");
    });
    gateways.push(gateway);
    const session = await TmuxSession.create({ cwd: root.workspace, env: storyEnv(root, gateway), width: 110, height: 60 });
    sessions.push(session);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("ROWS_R1_CREATE");
    await session.waitForReplyAndTurnEnd("ROWS_R1_CREATED", TIMEOUT);
    await session.sendText("ROWS_R1_REFUSE");
    const pane = await session.waitForReplyAndTurnEnd("ROWS_R1_DONE", TIMEOUT);
    const rows = rowsAfterPrompt(pane, "ROWS_R1_REFUSE");
    const row = rows.find((line) => line.includes("tester"));
    expect(row, `rows after the refused message:\n${rows.join("\n")}`).toBeDefined();
    expectRefusedRowCauseAndHiddenMessage(row!, "tester", "unknown model", "Do the next task");
    expectRefusedRowSaysNotArrived(row!);
    expect(row!.toLowerCase(), `refused row: ${row}`).not.toContain("tester failed");
    expect(row!.toLowerCase(), `refused row: ${row}`).not.toContain("subagent failed");
  },
  TIMEOUT * 2,
);

test.skipIf(!tmuxAvailable())(
  "subagent message rows: a message that names other settings arrives, idle or working, and the subagent keeps its own",
  async () => {
    const root = rowsRoot();
    const childModel = "google/gemini-4-neon";
    const childBodies: string[] = [];
    const held = createHeldSseStream();
    const gateway = startDynamicFakeGateway((body) => {
      if (body.includes("You are the subagent")) {
        childBodies.push(body);
        return body.includes("KEPT_TASK_TWO") && !body.includes("KEPT_TASK_THREE") ? held.response : fakeGatewayFinalText("KEPT_CHILD_DONE");
      }
      const prompt = storyPrompt(body);
      const user = latestUserText(prompt);
      const step = (marker: string, input: Record<string, unknown>) =>
        toolResultsAfter(prompt, marker) === 0 ? fakeGatewayToolCall(marker.toLowerCase(), "subagent", input) : fakeGatewayFinalText(marker.replace("KEPT", "SENT"));
      if (user.includes("KEPT_ONE")) return step("KEPT_ONE", rowsMessage("reviewer", "KEPT_TASK_ONE", { model: childModel, effort: "low", report: "never" }));
      if (user.includes("KEPT_TWO")) return step("KEPT_TWO", rowsMessage("reviewer", "KEPT_TASK_TWO", { effort: "high" }));
      return step("KEPT_THREE", rowsMessage("reviewer", "KEPT_TASK_THREE", { model: ROWS_UNKNOWN_MODEL, profile: "no-such-profile" }));
    }, {
      models: [FAKE_GATEWAY_MODEL, childModel].map((id) => ({ id, type: "language", tags: ["tool-use", "reasoning"], reasoning_options: [{ type: "effort", values: ["low", "high"] }] })),
    });
    gateways.push(gateway);
    const session = await TmuxSession.create({ cwd: root.workspace, env: storyEnv(root, gateway), width: 110, height: 60 });
    sessions.push(session);
    await session.waitForComposer(TIMEOUT);
    for (const marker of ["KEPT_ONE", "KEPT_TWO", "KEPT_THREE"]) {
      await session.sendText(marker);
      const pane = await session.waitForReplyAndTurnEnd(marker.replace("KEPT", "SENT"), TIMEOUT);
      const rows = rowsAfterPrompt(pane, marker).join("\n");
      expect(rows, pane).toContain("reviewer");
      expect(rows, pane).not.toMatch(/failed|not sent|couldn't/i);
      const task = marker.replace("KEPT_", "KEPT_TASK_");
      if (marker !== "KEPT_THREE") await session.waitForPane(() => childBodies.some((body) => body.includes(task)), TIMEOUT);
      if (marker === "KEPT_ONE") await session.waitForPane((screen) => !screen.includes("1 subagent working"), TIMEOUT);
    }
    held.sendRaw(sseData({ type: "finish", finishReason: { unified: "stop", raw: "stop" } }) + sseData("[DONE]"));
    held.close();
    await session.waitForPane(() => childBodies.some((body) => body.includes("KEPT_TASK_THREE")), TIMEOUT);
    for (const request of gateway.requests.filter((sent) => sent.body.includes("You are the subagent"))) {
      expect(request.headers.get("ai-language-model-id")).toBe(childModel);
      expect((JSON.parse(request.body) as { reasoning?: string }).reasoning).toBe("low");
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "subagent message rows: an unknown profile refusal names the profile and never shows the message text",
  async () => {
    const root = rowsRoot();
    const agents = ["a1", "a2", "a3"];
    const messages = [
      "Do this: 1. `config.txt` and report back.",
      "Open https://example.com/secret and report back.",
      "Edit src/config.zig then report back.",
    ];
    const gateway = startDynamicFakeGateway((body) => {
      if (body.includes("You are the subagent")) return fakeGatewayFinalText("ROWS_CHILD_DONE");
      const prompt = storyPrompt(body);
      if (toolResultsAfter(prompt, "ROWS_R2_REFUSE") === 0) {
        return storyReply({ calls: agents.map((agent, index) => ({ name: "subagent", input: rowsMessage(agent, messages[index]!, { profile: "no-such-profile" }) })) });
      }
      return fakeGatewayFinalText("ROWS_R2_DONE");
    });
    gateways.push(gateway);
    const session = await TmuxSession.create({ cwd: root.workspace, env: storyEnv(root, gateway), width: 110, height: 60 });
    sessions.push(session);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("ROWS_R2_REFUSE");
    const pane = await session.waitForReplyAndTurnEnd("ROWS_R2_DONE", TIMEOUT);
    const rows = rowsAfterPrompt(pane, "ROWS_R2_REFUSE");
    for (const [index, agent] of agents.entries()) {
      const row = rows.find((line) => line.includes(agent));
      expect(row, `rows after the refused messages:\n${rows.join("\n")}`).toBeDefined();
      expectRefusedRowCauseAndHiddenMessage(row!, agent, "profile", messages[index]!);
      expectRefusedRowSaysNotArrived(row!);
    }
  },
  TIMEOUT * 2,
);

test.skipIf(!tmuxAvailable())(
  "subagent message rows: a refused message is not counted as completed while the next message is prepared",
  async () => {
    const root = rowsRoot();
    const retryHead = '{"action":"message","agent":"reviewer","message":"';
    const refusedRetry = heldToolCall("rows_r3_retry", "subagent", rowsMessage("reviewer", "Second try"), retryHead);
    const controlHead = '{"action":"message","agent":"ctrl","message":"';
    const controlHeld = heldToolCall("rows_r3_control", "subagent", rowsMessage("ctrl", "Second message"), controlHead);
    let openRetry = () => {};
    const retryAllowed = new Promise<void>((resolve) => { openRetry = resolve; });
    const gateway = startDynamicFakeGateway(async (body) => {
      if (body.includes("You are the subagent")) return fakeGatewayFinalText("ROWS_CHILD_DONE");
      const prompt = storyPrompt(body);
      if (latestUserText(prompt).includes("ROWS_R3_SETUP")) {
        if (toolResultsAfter(prompt, "ROWS_R3_SETUP") === 0) {
          return storyReply({ calls: [
            { name: "subagent", input: rowsMessage("reviewer", "First task", { report: "never" }) },
            { name: "subagent", input: rowsMessage("ctrl", "First message", { report: "never" }) },
          ] });
        }
        return fakeGatewayFinalText("ROWS_R3_READY");
      }
      if (latestUserText(prompt).includes("ROWS_R3_REFUSE")) {
        const step = toolResultsAfter(prompt, "ROWS_R3_REFUSE");
        if (step === 0) return fakeGatewayToolCall("rows_r3_refuse", "subagent", rowsMessage("reviewer", "Refused task", ROWS_REFUSED));
        if (step === 1) {
          await retryAllowed;
          return refusedRetry.response();
        }
        return fakeGatewayFinalText("ROWS_R3_REFUSE_DONE");
      }
      if (latestUserText(prompt).includes("ROWS_R3_CONTROL")) {
        const step = toolResultsAfter(prompt, "ROWS_R3_CONTROL");
        if (step === 0) return fakeGatewayToolCall("rows_r3_first", "subagent", rowsMessage("ctrl", "First message"));
        if (step === 1) return controlHeld.response();
        return fakeGatewayFinalText("ROWS_R3_CTRL_DONE");
      }
      return fakeGatewayFinalText("ROWS_R3_OTHER");
    });
    gateways.push(gateway);
    const session = await TmuxSession.create({ cwd: root.workspace, env: storyEnv(root, gateway), width: 110, height: 60 });
    sessions.push(session);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("ROWS_R3_SETUP");
    await session.waitForReplyAndTurnEnd("ROWS_R3_READY", TIMEOUT);

    await session.sendText("ROWS_R3_REFUSE");
    const refusedPane = await session.waitForPane(
      (pane) => rowsAfterPrompt(pane, "ROWS_R3_REFUSE").some((line) => /not sent|couldn't message/i.test(line)),
      TIMEOUT,
    );
    const refusedRow = rowsAfterPrompt(refusedPane, "ROWS_R3_REFUSE").find((line) => line.includes("reviewer"));
    expect(refusedRow, `rows after the refusal:\n${rowsAfterPrompt(refusedPane, "ROWS_R3_REFUSE").join("\n")}`).toBeDefined();
    openRetry();
    await refusedRetry.streaming;
    const preparedPane = await session.waitForText("Preparing a request for reviewer", TIMEOUT);
    const rows = rowsAfterPrompt(preparedPane, "ROWS_R3_REFUSE");
    const row = rows.find((line) => line.includes("reviewer") && line.includes("Preparing"));
    expect(row, `rows while the retry is prepared:\n${rows.join("\n")}`).toBeDefined();
    expect(row!, `row while the retry is prepared: ${row}`).not.toContain("1 completed");
    expectRefusedRowCauseAndHiddenMessage(refusedRow!, "reviewer", "invalid report", "Refused task");
    expectRefusedRowSaysNotArrived(refusedRow!);
    refusedRetry.release();
    await session.waitForReplyAndTurnEnd("ROWS_R3_REFUSE_DONE", TIMEOUT);

    await session.sendText("ROWS_R3_CONTROL");
    await controlHeld.streaming;
    const controlPane = await session.waitForText("Preparing a request for ctrl", TIMEOUT);
    const controlRows = rowsAfterPrompt(controlPane, "ROWS_R3_CONTROL");
    const controlRow = controlRows.find((line) => line.includes("ctrl") && line.includes("Preparing"));
    expect(controlRow, `rows while the second message is prepared:\n${controlRows.join("\n")}`).toBeDefined();
    expect(controlRow!, `row while the second message is prepared: ${controlRow}`).toContain("1 completed");
    controlHeld.release();
    await session.waitForReplyAndTurnEnd("ROWS_R3_CTRL_DONE", TIMEOUT);
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "subagent message rows: three refused messages keep three failures until each new message arrives",
  async () => {
    const root = rowsRoot();
    const agents = ["aa", "bb", "cc"];
    const retryHead = (agent: string) => `{"action":"message","agent":"${agent}","message":"`;
    const retryA = heldToolCall("rows_r4_a", "subagent", rowsMessage("aa", "Second try aa"), retryHead("aa"));
    const retryB = heldToolCall("rows_r4_b", "subagent", rowsMessage("bb", "Second try bb"), retryHead("bb"));
    const retryC = heldToolCall("rows_r4_c", "subagent", rowsMessage("cc", "Second try cc"), retryHead("cc"));
    let openRetryA = () => {};
    const retryAAllowed = new Promise<void>((resolve) => { openRetryA = resolve; });
    const gateway = startDynamicFakeGateway(async (body) => {
      if (body.includes("You are the subagent")) return fakeGatewayFinalText("ROWS_CHILD_DONE");
      const prompt = storyPrompt(body);
      if (latestUserText(prompt).includes("ROWS_R4_SETUP")) {
        if (toolResultsAfter(prompt, "ROWS_R4_SETUP") === 0) {
          return storyReply({ calls: agents.map((agent) => ({ name: "subagent", input: rowsMessage(agent, "First task", { report: "never" }) })) });
        }
        return fakeGatewayFinalText("ROWS_R4_READY");
      }
      const step = toolResultsAfter(prompt, "ROWS_R4");
      if (step === 0) {
        return storyReply({ calls: agents.map((agent) => ({ name: "subagent", input: rowsMessage(agent, "Refuse work", ROWS_REFUSED) })) });
      }
      if (step === 3) {
        await retryAAllowed;
        return retryA.response();
      }
      if (step === 4) return retryB.response();
      if (step === 5) return retryC.response();
      return fakeGatewayFinalText("R4_FINISHED");
    });
    gateways.push(gateway);
    const session = await TmuxSession.create({ cwd: root.workspace, env: storyEnv(root, gateway), width: 110, height: 60 });
    sessions.push(session);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("ROWS_R4_SETUP");
    await session.waitForReplyAndTurnEnd("ROWS_R4_READY", TIMEOUT);

    await session.sendText("ROWS_R4");
    const refusalPane = await session.waitForText("3 failed", TIMEOUT);
    const refusalRows = rowsAfterPrompt(refusalPane, "ROWS_R4");
    openRetryA();
    const stateAt = async (what: string) => {
      const pane = await session.waitForText(what, TIMEOUT);
      const rows = rowsAfterPrompt(pane, "ROWS_R4");
      return { rows, header: rows.find((line) => line.startsWith("● ")) };
    };
    await retryA.streaming;
    const stateA = await stateAt("Preparing a request for aa");
    expect(stateA.header, `header while the first new message is prepared:\n${stateA.rows.join("\n")}`).toBeDefined();
    expect(stateA.header!, `header while the first new message is prepared: ${stateA.header}`).toMatch(/\b3 failed\b/);
    checkStillRefusedRows(refusalRows, agents, "invalid report", "Refuse work");
    checkStillRefusedRows(stateA.rows, ["bb", "cc"], "invalid report", "Refuse work");
    retryA.release();

    await retryB.streaming;
    const stateB = await stateAt("Preparing a request for bb");
    expect(stateB.header, `header while the second new message is prepared:\n${stateB.rows.join("\n")}`).toBeDefined();
    expect(stateB.header!, `header while the second new message is prepared: ${stateB.header}`).toMatch(/\b2 failed\b/);
    checkStillRefusedRows(stateB.rows, ["cc"], "invalid report", "Refuse work");
    retryB.release();

    await retryC.streaming;
    const stateC = await stateAt("Preparing a request for cc");
    expect(stateC.header, `header while the third new message is prepared:\n${stateC.rows.join("\n")}`).toBeDefined();
    expect(stateC.header!, `header while the third new message is prepared: ${stateC.header}`).toMatch(/\b1 failed\b/);
    retryC.release();

    const finalPane = await session.waitForReplyAndTurnEnd("R4_FINISHED", TIMEOUT);
    const finalRows = rowsAfterPrompt(finalPane, "ROWS_R4");
    expect(finalRows.some((line) => /\b\d+ failed\b/.test(line)), `final rows:\n${finalRows.join("\n")}`).toBe(false);
    for (const agent of agents) {
      expect(
        finalRows.some((line) => new RegExp(`\\bMessaged ${agent}\\b`).test(line)),
        `final rows should have a Messaged ${agent} row:\n${finalRows.join("\n")}`,
      ).toBe(true);
    }
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "subagent message rows: a close does not hide a refused message's failure",
  async () => {
    const root = rowsRoot();
    const gateway = startDynamicFakeGateway((body) => {
      if (body.includes("You are the subagent")) return fakeGatewayFinalText("ROWS_CHILD_DONE");
      const prompt = storyPrompt(body);
      if (latestUserText(prompt).includes("ROWS_R5_SETUP")) {
        if (toolResultsAfter(prompt, "ROWS_R5_SETUP") === 0) {
          return fakeGatewayToolCall("rows_r5_create", "subagent", rowsMessage("reviewer", "First task", { report: "never" }));
        }
        return fakeGatewayFinalText("ROWS_R5_READY");
      }
      const step = toolResultsAfter(prompt, "ROWS_R5");
      if (step === 0) return fakeGatewayToolCall("rows_r5_refuse", "subagent", rowsMessage("reviewer", "Refused work", ROWS_REFUSED));
      if (step === 1) return fakeGatewayToolCall("rows_r5_close", "subagent", { action: "close", agent: "reviewer" });
      return fakeGatewayFinalText("R5_FINISHED");
    });
    gateways.push(gateway);
    const session = await TmuxSession.create({ cwd: root.workspace, env: storyEnv(root, gateway), width: 110, height: 60 });
    sessions.push(session);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("ROWS_R5_SETUP");
    await session.waitForReplyAndTurnEnd("ROWS_R5_READY", TIMEOUT);
    await session.sendText("ROWS_R5");
    await session.waitForReplyAndTurnEnd("R5_FINISHED", TIMEOUT);
    const pane = await session.waitForStableComposer(TIMEOUT, 300);
    const rows = rowsAfterPrompt(pane, "ROWS_R5");
    const causeRow = rows.find((line) => line.includes("reviewer") && line.toLowerCase().includes("invalid report"));
    expect(causeRow, `rows after the close:\n${rows.join("\n")}`).toBeDefined();
    expectRefusedRowCauseAndHiddenMessage(causeRow!, "reviewer", "invalid report", "Refused work");
    for (const row of rows.filter((line) => /not sent|couldn't message/i.test(line))) expectRefusedRowSaysNotArrived(row);
    expect(rows.some((line) => /\b1 failed\b/.test(line)), `rows after the close:\n${rows.join("\n")}`).toBe(true);
    expect(pane.toLowerCase(), `screen after the close:\n${pane}`).not.toContain("2nd try");
  },
  TIMEOUT * 2,
);

test.skipIf(!tmuxAvailable())(
  "subagent message rows: two refusals to one subagent stay one row with the latest cause and one failure",
  async () => {
    const root = rowsRoot();
    rowsProfile(root, "alpha");
    rowsProfile(root, "beta");
    const gateway = startDynamicFakeGateway((body) => {
      if (body.includes("You are the subagent")) return fakeGatewayFinalText("ROWS_CHILD_DONE");
      const prompt = storyPrompt(body);
      if (latestUserText(prompt).includes("ROWS_R6_SETUP")) {
        if (toolResultsAfter(prompt, "ROWS_R6_SETUP") === 0) {
          return fakeGatewayToolCall("rows_r6_create", "subagent", rowsMessage("reviewer", "First task", { profile: "alpha", report: "never" }));
        }
        return fakeGatewayFinalText("ROWS_R6_READY");
      }
      if (toolResultsAfter(prompt, "ROWS_R6") === 0) {
        return storyReply({ calls: [
          { name: "subagent", input: rowsMessage("reviewer", "First try: 1. alpha", ROWS_REFUSED) },
          { name: "subagent", input: rowsMessage("reviewer", "Second try: 2. beta", { instructions: "\u0000" }) },
        ] });
      }
      return fakeGatewayFinalText("R6_FINISHED");
    });
    gateways.push(gateway);
    const session = await TmuxSession.create({ cwd: root.workspace, env: storyEnv(root, gateway), width: 110, height: 60 });
    sessions.push(session);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("ROWS_R6_SETUP");
    await session.waitForReplyAndTurnEnd("ROWS_R6_READY", TIMEOUT);
    await session.sendText("ROWS_R6");
    const pane = await session.waitForReplyAndTurnEnd("R6_FINISHED", TIMEOUT);
    const rows = rowsAfterPrompt(pane, "ROWS_R6");
    const reviewerRows = rows.filter((line) => line.includes("reviewer"));
    expect(reviewerRows, `rows after the two refusals:\n${rows.join("\n")}`).toHaveLength(1);
    const row = reviewerRows[0]!;
    expectRefusedRowCauseAndHiddenMessage(row, "reviewer", "invalid instructions", "Second try: 2. beta");
    expectRefusedRowSaysNotArrived(row);
    expect(row.toLowerCase(), `refused row: ${row}`).not.toContain("invalid report");
    expect(rows.some((line) => /\b1 failed\b/.test(line)), `rows after the two refusals:\n${rows.join("\n")}`).toBe(true);
  },
  TIMEOUT * 2,
);

test.skipIf(!tmuxAvailable())(
  "subagent message rows: refused rows and their failed count are the same after resume",
  async () => {
    const root = rowsRoot();
    const agents = ["aa", "bb", "cc"];
    const gateway = startDynamicFakeGateway((body) => {
      if (body.includes("You are the subagent")) return fakeGatewayFinalText("ROWS_CHILD_DONE");
      const prompt = storyPrompt(body);
      if (latestUserText(prompt).includes("ROWS_R7_SETUP")) {
        if (toolResultsAfter(prompt, "ROWS_R7_SETUP") === 0) {
          return storyReply({ calls: agents.map((agent) => ({ name: "subagent", input: rowsMessage(agent, "First task", { report: "never" }) })) });
        }
        return fakeGatewayFinalText("ROWS_R7_READY");
      }
      if (toolResultsAfter(prompt, "ROWS_R7") === 0) {
        return storyReply({ calls: agents.map((agent) => ({ name: "subagent", input: rowsMessage(agent, "Refuse work", ROWS_REFUSED) })) });
      }
      return fakeGatewayFinalText("R7_FINISHED");
    });
    gateways.push(gateway);
    const session = await TmuxSession.create({ cwd: root.workspace, env: storyEnv(root, gateway), width: 110, height: 60 });
    sessions.push(session);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("ROWS_R7_SETUP");
    await session.waitForReplyAndTurnEnd("ROWS_R7_READY", TIMEOUT);
    await session.sendText("ROWS_R7");
    const livePane = await session.waitForReplyAndTurnEnd("R7_FINISHED", TIMEOUT);
    const liveRows = rowsAfterPrompt(livePane, "ROWS_R7");
    for (const agent of agents) {
      const row = liveRows.find((line) => line.includes(agent));
      expect(row, `rows after the refusals:\n${liveRows.join("\n")}`).toBeDefined();
      expectRefusedRowCauseAndHiddenMessage(row!, agent, "invalid report", "Refuse work");
      expectRefusedRowSaysNotArrived(row!);
    }
    expect(liveRows.some((line) => /\b3 failed\b/.test(line)), `rows after the refusals:\n${liveRows.join("\n")}`).toBe(true);

    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume last`,
      cwd: root.workspace,
      env: storyEnv(root, gateway),
      width: 110,
      height: 60,
    });
    sessions.push(resumed);
    await resumed.waitForText("R7_FINISHED", TIMEOUT);
    const resumedPane = await resumed.waitForComposer(TIMEOUT);
    const resumedRows = rowsAfterPrompt(resumedPane, "ROWS_R7");
    expect(resumedRows, `resumed rows:\n${resumedRows.join("\n")}`).toEqual(liveRows);
  },
  TIMEOUT * 3,
);

test.skipIf(!tmuxAvailable())(
  "subagent message rows: at 40 columns a refused row is cut on one line, and collapsed groups keep the failed count",
  async () => {
    const narrowAgents = ["r", "worker_with_a_very_long_name"];
    const narrowRoot = rowsRoot();
    const narrowGateway = startDynamicFakeGateway((body) => {
      if (body.includes("You are the subagent")) return fakeGatewayFinalText("ROWS_CHILD_DONE");
      const prompt = storyPrompt(body);
      if (latestUserText(prompt).includes("ROWS_R8_CREATE")) {
        if (toolResultsAfter(prompt, "ROWS_R8_CREATE") === 0) {
          return storyReply({ calls: narrowAgents.map((agent) => ({ name: "subagent", input: rowsMessage(agent, "First task", { report: "never" }) })) });
        }
        return fakeGatewayFinalText("ROWS_R8_CREATED");
      }
      if (toolResultsAfter(prompt, "ROWS_R8_REFUSE") === 0) {
        return storyReply({ calls: narrowAgents.map((agent) => ({ name: "subagent", input: rowsMessage(agent, "Refuse narrow", ROWS_REFUSED) })) });
      }
      return fakeGatewayFinalText("ROWS_R8_DONE");
    });
    gateways.push(narrowGateway);
    const narrow = await TmuxSession.create({ cwd: narrowRoot.workspace, env: storyEnv(narrowRoot, narrowGateway), width: 40, height: 40 });
    sessions.push(narrow);
    await narrow.waitForComposer(TIMEOUT);
    await narrow.sendText("ROWS_R8_CREATE");
    await narrow.waitForReplyAndTurnEnd("ROWS_R8_CREATED", TIMEOUT);
    await narrow.sendText("ROWS_R8_REFUSE");
    const narrowPane = await narrow.waitForReplyAndTurnEnd("ROWS_R8_DONE", TIMEOUT);
    const between = rowsBetweenPromptAndFinal(narrowPane, "ROWS_R8_REFUSE", "ROWS_R8_DONE");
    const shortRow = between.find((line) => /\br\b/.test(line) && !line.includes("worker_with"));
    expect(shortRow, `rows at 40 columns:\n${between.join("\n")}`).toBeDefined();
    expectRefusedRowCauseAndHiddenMessage(shortRow!, "r", "invalid report", "Refuse narrow");
    expectRefusedRowSaysNotArrived(shortRow!);
    const refused = between.filter((line) => /not sent|couldn't message/i.test(line));
    expect(refused, `refused rows at 40 columns:\n${between.join("\n")}`).toHaveLength(2);
    for (const row of refused) expectRefusedRowSaysNotArrived(row);
    expect(between.some((line) => /\b2 failed\b/.test(line)), `rows at 40 columns:\n${between.join("\n")}`).toBe(true);

    const collapsedRoot = rowsRoot({ collapse_tool_calls: true });
    const collapsedAgents = ["aa", "bb", "cc"];
    const retryHead = (agent: string) => `{"action":"message","agent":"${agent}","message":"`;
    const retryA = heldToolCall("rows_r8_a", "subagent", rowsMessage("aa", "Second try aa"), retryHead("aa"));
    const retryB = heldToolCall("rows_r8_b", "subagent", rowsMessage("bb", "Second try bb"), retryHead("bb"));
    const retryC = heldToolCall("rows_r8_c", "subagent", rowsMessage("cc", "Second try cc"), retryHead("cc"));
    let openRetryA = () => {};
    const retryAAllowed = new Promise<void>((resolve) => { openRetryA = resolve; });
    const collapsedGateway = startDynamicFakeGateway(async (body) => {
      if (body.includes("You are the subagent")) return fakeGatewayFinalText("ROWS_CHILD_DONE");
      const prompt = storyPrompt(body);
      if (latestUserText(prompt).includes("ROWS_R8C_SETUP")) {
        if (toolResultsAfter(prompt, "ROWS_R8C_SETUP") === 0) {
          return storyReply({ calls: collapsedAgents.map((agent) => ({ name: "subagent", input: rowsMessage(agent, "First task", { report: "never" }) })) });
        }
        return fakeGatewayFinalText("ROWS_R8C_READY");
      }
      const step = toolResultsAfter(prompt, "ROWS_R8C");
      if (step === 0) {
        return storyReply({ calls: collapsedAgents.map((agent) => ({ name: "subagent", input: rowsMessage(agent, "Refuse work", ROWS_REFUSED) })) });
      }
      if (step === 3) {
        await retryAAllowed;
        return retryA.response();
      }
      if (step === 4) return retryB.response();
      if (step === 5) return retryC.response();
      return fakeGatewayFinalText("R8C_FINISHED");
    });
    gateways.push(collapsedGateway);
    const collapsed = await TmuxSession.create({ cwd: collapsedRoot.workspace, env: storyEnv(collapsedRoot, collapsedGateway), width: 110, height: 60 });
    sessions.push(collapsed);
    await collapsed.waitForComposer(TIMEOUT);
    await collapsed.sendText("ROWS_R8C_SETUP");
    await collapsed.waitForReplyAndTurnEnd("ROWS_R8C_READY", TIMEOUT);
    await collapsed.sendText("ROWS_R8C");
    const groupHeaders = (pane: string) => rowsAfterPrompt(pane, "ROWS_R8C").filter((line) => line.startsWith("● "));
    const refusedPane = await collapsed.waitForText("3 failed", TIMEOUT);
    const refusedHeaders = groupHeaders(refusedPane);
    expect(
      refusedHeaders.some((line) => /\b3 failed\b/.test(line)),
      `collapsed headers after the refusals:\n${refusedHeaders.join("\n")}`,
    ).toBe(true);
    const waitPreparingHeader = (previous: string[]) =>
      collapsed.waitForPane((pane) => {
        const preparing = groupHeaders(pane).filter((line) => line.includes("preparing 1 call"));
        return preparing.length > 0 && preparing.some((line) => !previous.includes(line));
      }, TIMEOUT);
    const expectPreparingHeader = async (previous: string[], expected: number) => {
      const pane = await waitPreparingHeader(previous);
      const headers = groupHeaders(pane);
      const preparing = headers.filter((line) => line.includes("preparing 1 call"));
      expect(preparing.length, `collapsed preparing headers:\n${headers.join("\n")}`).toBeGreaterThan(0);
      for (const header of preparing) {
        expect(header, `collapsed preparing header: ${header}`).toMatch(new RegExp(`\\b${expected} failed\\b`));
      }
      return headers;
    };
    openRetryA();
    await retryA.streaming;
    let previousHeaders = await expectPreparingHeader(refusedHeaders, 3);
    retryA.release();
    await retryB.streaming;
    previousHeaders = await expectPreparingHeader(previousHeaders, 2);
    retryB.release();
    await retryC.streaming;
    previousHeaders = await expectPreparingHeader(previousHeaders, 1);
    retryC.release();

    const finalPane = await collapsed.waitForReplyAndTurnEnd("R8C_FINISHED", TIMEOUT);
    const finalLines = rowsBetweenPromptAndFinal(finalPane, "ROWS_R8C", "R8C_FINISHED");
    expect(finalLines.some((line) => /\b\d+ failed\b/.test(line)), `collapsed rows at the end:\n${finalLines.join("\n")}`).toBe(false);
    expect(finalLines.some((line) => line.includes("Messaged")), `collapsed rows at the end:\n${finalLines.join("\n")}`).toBe(true);
    expect(finalLines.every((line) => !/^[├└] /.test(line)), `collapsed rows should have no child rows:\n${finalLines.join("\n")}`).toBe(true);
  },
  TIMEOUT * 4,
);

test.skipIf(!tmuxAvailable())(
  "subagent message rows: a failed edit and a failed command written again look as they do today",
  async () => {
    const root = rowsRoot();
    writeFileSync(
      join(root.workspace, "flaky.sh"),
      "if [ -f flaky-ran ]; then\n  echo second-run-ok\n  exit 0\nfi\ntouch flaky-ran\necho first-run-failed >&2\nexit 1\n",
    );
    const gateway = startDynamicFakeGateway((body) => {
      if (body.includes("You are the subagent")) return fakeGatewayFinalText("ROWS_CHILD_DONE");
      const prompt = storyPrompt(body);
      if (latestUserText(prompt).includes("ROWS_R9_EDIT")) {
        const step = toolResultsAfter(prompt, "ROWS_R9_EDIT");
        if (step === 0) return fakeGatewayToolCall("rows_r9_bad_edit", "edit_file", { path: "desktop/src/main.ts", old_string: "not in the file", new_string: "x" });
        if (step === 1) return fakeGatewayToolCall("rows_r9_good_edit", "edit_file", {
          path: "desktop/src/main.ts",
          old_string: "  const win = createWindow(url, 1280, 800);",
          new_string: "  const win = createWindow({ url, width: 1280, height: 800 });",
        });
        return fakeGatewayFinalText("R9_EDIT_FINISHED");
      }
      const step = toolResultsAfter(prompt, "ROWS_R9_CMD");
      if (step === 0) return fakeGatewayToolCall("rows_r9_cmd_1", "shell", { action: "run", command: "sh flaky.sh" });
      if (step === 1) return fakeGatewayToolCall("rows_r9_cmd_2", "shell", { action: "run", command: "sh flaky.sh" });
      return fakeGatewayFinalText("R9_CMD_FINISHED");
    });
    gateways.push(gateway);
    const session = await TmuxSession.create({ cwd: root.workspace, env: storyEnv(root, gateway), width: 110, height: 60 });
    sessions.push(session);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("ROWS_R9_EDIT");
    await session.waitForReplyAndTurnEnd("R9_EDIT_FINISHED", TIMEOUT);
    await session.sendText("ROWS_R9_CMD");
    const cmdPane = await session.waitForReplyAndTurnEnd("R9_CMD_FINISHED", TIMEOUT);
    const cmdRows = rowsAfterPrompt(cmdPane, "ROWS_R9_CMD");
    expect(cmdRows, `command rows:\n${cmdRows.join("\n")}`).toEqual(["● Ran sh flaky.sh ×2 · passed on the 2nd run ✓"]);
    // Live, the failed edit keeps its own row when it was painted before the
    // next edit ran, so the edit rows are read after a resume.
    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);
    const resumed = await TmuxSession.create({ cmd: `${shellQuote(FX_BIN)} --resume last`, cwd: root.workspace, env: storyEnv(root, gateway), width: 110, height: 60 });
    sessions.push(resumed);
    await resumed.waitForText("R9_CMD_FINISHED", TIMEOUT);
    const editRows = rowsAfterPrompt(await resumed.waitForComposer(TIMEOUT), "ROWS_R9_EDIT");
    expect(editRows[0], `edit rows:\n${editRows.join("\n")}`).toBe("● Edited main.ts +1/-1 · 1 failed");
  },
  TIMEOUT * 2,
);

test.skipIf(!tmuxAvailable())(
  "subagent message rows: a status does not hide a refused message's failure",
  async () => {
    const root = rowsRoot();
    const gateway = startDynamicFakeGateway((body) => {
      if (body.includes("You are the subagent")) return fakeGatewayFinalText("ROWS_CHILD_DONE");
      const prompt = storyPrompt(body);
      if (latestUserText(prompt).includes("ROWS_R10_SETUP")) {
        if (toolResultsAfter(prompt, "ROWS_R10_SETUP") === 0) {
          return fakeGatewayToolCall("rows_r10_create", "subagent", rowsMessage("reviewer", "First task", { report: "never" }));
        }
        return fakeGatewayFinalText("ROWS_R10_READY");
      }
      const step = toolResultsAfter(prompt, "ROWS_R10");
      if (step === 0) return fakeGatewayToolCall("rows_r10_refuse", "subagent", rowsMessage("reviewer", "Refused work", ROWS_REFUSED));
      if (step === 1) return fakeGatewayToolCall("rows_r10_status", "subagent", { action: "status", agent: "reviewer" });
      return fakeGatewayFinalText("R10_FINISHED");
    });
    gateways.push(gateway);
    const session = await TmuxSession.create({ cwd: root.workspace, env: storyEnv(root, gateway), width: 110, height: 60 });
    sessions.push(session);
    await session.waitForComposer(TIMEOUT);
    await session.sendText("ROWS_R10_SETUP");
    await session.waitForReplyAndTurnEnd("ROWS_R10_READY", TIMEOUT);
    await session.sendText("ROWS_R10");
    await session.waitForReplyAndTurnEnd("R10_FINISHED", TIMEOUT);
    const pane = await session.waitForStableComposer(TIMEOUT, 300);
    const rows = rowsAfterPrompt(pane, "ROWS_R10");
    const causeRow = rows.find((line) => line.includes("reviewer") && line.toLowerCase().includes("invalid report"));
    expect(causeRow, `rows after the status:\n${rows.join("\n")}`).toBeDefined();
    expectRefusedRowCauseAndHiddenMessage(causeRow!, "reviewer", "invalid report", "Refused work");
    for (const row of rows.filter((line) => /not sent|couldn't message/i.test(line))) expectRefusedRowSaysNotArrived(row);
    expect(rows.some((line) => /\b1 failed\b/.test(line)), `rows after the status:\n${rows.join("\n")}`).toBe(true);
    expect(pane.toLowerCase(), `screen after the status:\n${pane}`).not.toContain("2nd try");
  },
  TIMEOUT * 2,
);


type FuzzCall = {
  id: string;
  kind: string;
  input: unknown;
  action: string | null;
  agentKey: string | null;
  isMessage: boolean;
  messageText?: string;
  marker?: string;
};

type FuzzResult = { raw: string; json?: Record<string, unknown> };

const FUZZ_FIRST_SEED = 0x5eed1224;
/** Fixed seeds for the subagent message fuzz test. */
const FUZZ_MESSAGE_RUNS = 16;

/** `count` fixed seeds, or only `FX_ROWS_FUZZ_SEED` to replay a failed run. */
function fuzzSeeds(count: number): number[] {
  const raw = process.env.FX_ROWS_FUZZ_SEED;
  if (raw === undefined || raw.trim() === "") return Array.from({ length: count }, (_, i) => FUZZ_FIRST_SEED + i);
  const value = Number(raw);
  if (!Number.isInteger(value)) throw new Error(`FX_ROWS_FUZZ_SEED must be an integer, got ${raw}`);
  return [value >>> 0];
}

function fuzzRng(seed: number) {
  let state = seed >>> 0 || 0x9e3779b9;
  return {
    next(): number {
      state ^= state << 13;
      state >>>= 0;
      state ^= state >>> 17;
      state ^= state << 5;
      state >>>= 0;
      return state;
    },
    int(bound: number): number {
      return this.next() % bound;
    },
    pick<T>(items: readonly T[]): T {
      return items[this.int(items.length)]!;
    },
  };
}

function fuzzCall(id: string, kind: string, input: unknown, marker?: string): FuzzCall {
  let action: string | null = null;
  let agentKey: string | null = null;
  let isMessage = false;
  let messageText: string | undefined;
  if (typeof input === "string") {
    if (/"action"\s*:\s*"message"/.test(input)) isMessage = true;
    messageText = input;
  } else if (input && typeof input === "object" && !Array.isArray(input)) {
    const obj = input as Record<string, unknown>;
    if (typeof obj.action === "string") action = obj.action;
    if (typeof obj.agent === "string" && obj.agent.length > 0) agentKey = obj.agent;
    if (action === "message") isMessage = true;
    if (typeof obj.message === "string") messageText = obj.message;
    else if (obj.message && typeof obj.message === "object") messageText = JSON.stringify(obj.message);
  }
  return { id, kind, input, action, agentKey, isMessage, messageText, marker };
}

function fuzzMessage(marker: string, tail?: string): string {
  return `Task: ${marker} ${tail ?? "do the next step"}.`;
}

function fuzzBuildCategory(kind: string, index: number, rng: ReturnType<typeof fuzzRng>, marker: string, open: string): FuzzCall {
  const id = `fuzz_cat_${index}`;
  const msg = fuzzMessage(marker);
  switch (kind) {
    case "valid_open":
      return fuzzCall(id, kind, rowsMessage(open, msg, { report: "never" }), marker);
    case "valid_new":
      return fuzzCall(id, kind, rowsMessage(`fz_new_${index}`, msg, { report: "never" }), marker);
    case "valid_closed":
      return fuzzCall(id, kind, rowsMessage("fz_closed", msg, { report: "never" }), marker);
    case "unknown_model":
      return fuzzCall(id, kind, rowsMessage(open, msg, { model: `no-such/model-${rng.int(1000)}`, report: "never" }), marker);
    case "different_effort":
      return fuzzCall(id, kind, rowsMessage(open, msg, { effort: "max", report: "never" }), marker);
    case "different_profile":
      return fuzzCall(id, kind, rowsMessage(open, msg, { profile: "beta", report: "never" }), marker);
    case "unknown_agent_unknown_model":
      return fuzzCall(id, kind, rowsMessage(`fz_unknown_${index}`, msg, { model: "no-such/model", report: "never" }), marker);
    case "wrong_model_type":
      return fuzzCall(id, kind, rowsMessage(open, msg, { model: rng.pick([7, ["x"], { bad: true }, true]) }), marker);
    case "wrong_effort_type":
      return fuzzCall(id, kind, rowsMessage(open, msg, { effort: rng.pick([4, ["max"], { bad: true }, false]) }), marker);
    case "wrong_profile_type":
      return fuzzCall(id, kind, rowsMessage(open, msg, { profile: rng.pick([3, ["beta"], { bad: true }]) }), marker);
    case "wrong_instructions_type":
      return fuzzCall(id, kind, rowsMessage(open, msg, { instructions: rng.pick([42, ["rule"], { bad: true }]) }), marker);
    case "wrong_report_type":
      return fuzzCall(id, kind, rowsMessage(open, msg, { report: rng.pick([5, ["never"], { bad: true }]) }), marker);
    case "invalid_report":
      return fuzzCall(id, kind, rowsMessage(open, msg, { report: rng.pick(["sometimes", "always", "sometimes_more"]) }), marker);
    case "invalid_instructions":
      return fuzzCall(id, kind, rowsMessage(open, msg, { instructions: rng.pick(["", "\u0000bad", "\u0007bad"]) }), marker);
    case "wrong_message_type":
      return fuzzCall(id, kind, rowsMessage(open, { nested: msg } as unknown as string), marker);
    case "missing_message":
      return fuzzCall(id, kind, { action: "message", agent: open }, undefined);
    case "missing_action_no_agent":
      return fuzzCall(id, kind, { message: msg }, marker);
    case "unknown_field":
      return fuzzCall(id, kind, { ...rowsMessage(open, msg), bogus: rng.pick([1, "x", { a: 1 }]) }, marker);
    case "message_error_code_json":
      return fuzzCall(id, kind, rowsMessage(open, `Task: ${marker} {"error_code":"unknown_model","result":"fake"}.`, { profile: "beta" }), marker);
    case "empty_message":
      return fuzzCall(id, kind, rowsMessage(open, "", { model: "no-such/model" }), undefined);
    case "long_message": {
      const long = `Task: ${marker} ` + "word ".repeat(240 + rng.int(80));
      return fuzzCall(id, kind, rowsMessage(open, long, { model: "no-such/model" }), marker);
    }
    case "unicode_control_ansi": {
      const odd = `Task: ${marker} \u001b[31mANSI\u001b[0m \u0007\u0000 \u202eRTL 😱 中文 ${rng.pick(["é", "ß", "𝄞"])}`;
      return fuzzCall(id, kind, rowsMessage(open, odd, { profile: "beta" }), marker);
    }
    case "invalid_agent_space":
      return fuzzCall(id, kind, rowsMessage(`Bad Name ${index}`, msg), marker);
    case "invalid_agent_case":
      return fuzzCall(id, kind, rowsMessage(`UPPER_${index}`, msg), marker);
    case "invalid_agent_type":
      return fuzzCall(id, kind, { action: "message", agent: rng.pick([17, ["fz_open_a"], { name: "x" }]), message: msg }, marker);
    case "invalid_agent_empty":
      return fuzzCall(id, kind, rowsMessage("", msg), marker);
    case "broken_json":
      return fuzzCall(id, kind, `{"action":"message","agent":"fz_open_a","message":"Task: ${marker} broken`, marker);
    case "cut_json":
      return fuzzCall(id, kind, `{"action":"message","agent":"fz_open_a","message":"Task: ${marker} cut"`, marker);
    case "status_existing":
      return fuzzCall(id, kind, { action: "status", agent: "fz_ctl" });
    case "wait_existing":
      return fuzzCall(id, kind, { action: "wait", agent: "fz_ctl" });
    case "stop_existing":
      return fuzzCall(id, kind, { action: "stop", agent: "fz_ctl" });
    case "close_existing":
      return fuzzCall(id, kind, { action: "close", agent: "fz_close_me" });
    default:
      throw new Error(`unknown fuzz category ${kind}`);
  }
}

const FUZZ_CATEGORIES = [
  "valid_open", "valid_new", "valid_closed", "unknown_model", "different_effort", "different_profile",
  "unknown_agent_unknown_model", "wrong_model_type", "wrong_effort_type", "wrong_profile_type",
  "wrong_instructions_type", "wrong_report_type", "invalid_report", "invalid_instructions",
  "wrong_message_type", "missing_message", "missing_action_no_agent", "unknown_field",
  "message_error_code_json", "empty_message", "long_message", "unicode_control_ansi",
  "invalid_agent_space", "invalid_agent_case", "invalid_agent_type", "invalid_agent_empty",
  "broken_json", "cut_json", "status_existing", "wait_existing", "stop_existing", "close_existing",
] as const;

/** Valid messages to an open subagent that name settings it does not have. */
const FUZZ_KEPT_KINDS: ReadonlySet<string> = new Set(["unknown_model", "different_effort", "different_profile", "message_error_code_json", "long_message"]);
const FUZZ_KEPT_REPLY = new RegExp(`The message was delivered, but fz_open_[ab] keeps its own settings: model ${FAKE_GATEWAY_MODEL.replaceAll(".", "\\.")}, effort low, profile alpha\\.`);

const FUZZ_GROUPS = 6;
const FUZZ_CALLS_PER_GROUP = 9;

function fuzzBuildGroups(seed: number) {
  const rng = fuzzRng(seed);
  const categories = [...FUZZ_CATEGORIES];
  for (let i = categories.length - 1; i > 0; i -= 1) {
    const j = rng.int(i + 1);
    [categories[i], categories[j]] = [categories[j]!, categories[i]!];
  }
  for (let i = 0; i < 36 - FUZZ_CATEGORIES.length; i += 1) categories.push(rng.pick(FUZZ_CATEGORIES));
  const flowActions = ["status", "stop", "wait", "status", "stop", "wait"] as const;
  const groups: FuzzCall[][] = [];
  let seq = 0;
  for (let g = 0; g < FUZZ_GROUPS; g += 1) {
    const flow = `fz_flow_${g % 2 === 0 ? "a" : "b"}`;
    const calls: FuzzCall[] = [];
    const marker0 = `FZM${seed.toString(36).toUpperCase()}P${seq++}`;
    calls.push(fuzzCall(`fuzz_g${g}_p0`, "flow_refuse_instructions", rowsMessage(flow, fuzzMessage(marker0, "new rules"), { instructions: "\u0000", report: "never" }), marker0));
    calls.push(fuzzCall(`fuzz_g${g}_p1`, "flow_follow", { action: flowActions[g]!, agent: flow }));
    const marker2 = `FZM${seed.toString(36).toUpperCase()}P${seq++}`;
    calls.push(fuzzCall(`fuzz_g${g}_p2`, "flow_refuse_report", rowsMessage(flow, fuzzMessage(marker2, "report change"), ROWS_REFUSED), marker2));
    for (let i = 0; i < FUZZ_CALLS_PER_GROUP - 3; i += 1) {
      const kind = categories[g * (FUZZ_CALLS_PER_GROUP - 3) + i]!;
      const marker = `FZM${seed.toString(36).toUpperCase()}C${seq++}`;
      const open = rng.pick(["fz_open_a", "fz_open_b"]);
      calls.push(fuzzBuildCategory(kind, seq, rng, marker, open));
    }
    groups.push(calls);
  }
  return groups;
}

function fuzzGatewayResponse(calls: readonly FuzzCall[]): Response {
  const events: object[] = [];
  for (const call of calls) {
    const text = typeof call.input === "string" ? call.input : JSON.stringify(call.input);
    events.push({ type: "tool-input-start", id: call.id, toolName: "subagent" });
    events.push({ type: "tool-input-delta", id: call.id, delta: text });
    events.push({ type: "tool-input-end", id: call.id });
  }
  for (const call of calls) events.push({ type: "tool-call", toolCallId: call.id, toolName: "subagent", input: call.input });
  events.push({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
  return fakeGatewaySse(events);
}

function fuzzOutputText(output: unknown): string {
  if (typeof output === "string") return output;
  if (Array.isArray(output)) return output.map(fuzzOutputText).join("");
  if (output && typeof output === "object") {
    const obj = output as Record<string, unknown>;
    return [fuzzOutputText(obj.text), fuzzOutputText(obj.value), fuzzOutputText(obj.content)].join("");
  }
  return "";
}

function fuzzParseResults(prompt: StoryPrompt): Map<string, FuzzResult> {
  const results = new Map<string, FuzzResult>();
  for (const message of prompt) {
    if (!Array.isArray(message.content)) continue;
    for (const part of message.content as Array<Record<string, unknown>>) {
      if (!part || part.type !== "tool-result") continue;
      const id = String(part.toolCallId ?? "");
      const raw = fuzzOutputText(part.output) || (typeof part.result === "string" ? part.result : JSON.stringify(part));
      let parsed: Record<string, unknown> | undefined;
      try {
        const value = JSON.parse(raw);
        if (value && typeof value === "object" && !Array.isArray(value)) parsed = value as Record<string, unknown>;
      } catch {
        parsed = undefined;
      }
      results.set(id, { raw, json: parsed });
    }
  }
  return results;
}

function fuzzResultOk(result: FuzzResult): boolean {
  return result.json?.ok === true;
}

function fuzzCauseForCode(code: string, call: FuzzCall): string {
  if (code === "override_after_create") {
    const obj = call.input && typeof call.input === "object" && !Array.isArray(call.input) ? (call.input as Record<string, unknown>) : {};
    const named = (key: string) => typeof obj[key] === "string" && (obj[key] as string).length > 0;
    return named("profile") && !named("model") && !named("effort") ? "different profile" : "different settings";
  }
  const special: Record<string, string> = {
    invalid_json: "invalid request",
    host_unavailable: "subagents unavailable",
    caller_unavailable: "not allowed",
    child_busy: "instructions refused",
    child_closing: "subagent closing",
    child_unavailable: "subagent unavailable",
    child_not_persistent: "not persistent",
    child_cancelled: "cancelled",
    child_restarting: "fx restarting",
    state_unavailable: "unavailable",
    operation_conflict: "conflicting retry",
    queue_full: "queue full",
    no_parent: "parent unavailable",
    host_failure: "host failure",
    feedback_capacity: "unread messages",
    start_failed: "start failed",
    profile_unavailable: "unknown profile",
    ambiguous_model: "ambiguous model",
    unknown_model: "unknown model",
    feedback_not_applied: "not applied",
    child_result_unavailable: "no result",
    child_failed: "subagent failed",
    child_interrupted: "interrupted",
    child_lost: "subagent lost",
    invalid_field_type: "invalid field",
    invalid_enum: "invalid action",
  };
  if (special[code]) return special[code]!;
  if (code.length === 0 || code.length > 32 || !/^[a-z_]+$/.test(code)) return "request refused";
  return code.split("_").join(" ");
}

function fuzzSuffix(row: string): string {
  const at = row.lastIndexOf(" · ");
  return at < 0 ? "" : row.slice(at + 3).trim();
}

function fuzzGroupRows(screen: string, promptMarker: string): string[] {
  const lines = paneLines(screen);
  const start = lines.findLastIndex((line) => line.includes(promptMarker));
  if (start < 0) return [];
  const rows: string[] = [];
  for (let i = start + 1; i < lines.length; i += 1) {
    const line = lines[i]!.trimEnd();
    if (/^┃/.test(line)) break;
    if (/^(●|├|└) /.test(line)) rows.push(line);
  }
  return rows;
}

type FuzzAgentState = {
  msgFailed: boolean;
  row1Failed: boolean;
  seenFailedMessage: boolean;
  followupFailed: boolean;
  lastRefused?: FuzzCall;
  lastRefusedResult?: FuzzResult;
};

function fuzzCheckGroup(screen: string, group: number, calls: readonly FuzzCall[], results: Map<string, FuzzResult>, markers: Map<string, string>, descriptor: string) {
  const prompt = `ROWS_FUZZ_G${group}`;
  const rows = fuzzGroupRows(screen, prompt);
  expect(rows.length, `${descriptor}: no rows for group ${group}:\n${paneLines(screen).join("\n")}`).toBeGreaterThan(0);
  const toolText = toolRowLines(screen).join("\n");
  for (const marker of markers.keys()) {
    if (toolText.includes(marker)) {
      throw new Error(`${descriptor}: showed message marker ${marker} from ${markers.get(marker)} in tool rows:\n${toolText}`);
    }
  }
  expect(screen.toLowerCase(), `${descriptor}: panic or internal error on screen`).not.toMatch(/\bpanic\b|internal error/);

  const states = new Map<string, FuzzAgentState>();
  const genericMessageCauses = new Map<string, number>();
  const genericUncodedMessages: FuzzCall[] = [];
  let genericFailed = 0;
  for (const call of calls) {
    const result = results.get(call.id);
    expect(result, `${descriptor}: missing tool result for ${call.id} (${call.kind})`).toBeDefined();
    const failed = !fuzzResultOk(result!);
    if (FUZZ_KEPT_KINDS.has(call.kind)) {
      expect(result!.raw, `${descriptor}: ${call.kind} ${call.id} must arrive and keep the settings`).toMatch(FUZZ_KEPT_REPLY);
      expect(failed, `${descriptor}: ${call.kind} ${call.id} was refused: ${result!.raw}`).toBe(false);
    }
    if (call.agentKey === null) {
      if (failed) genericFailed += 1;
      if (failed && (call.isMessage || call.kind === "missing_action_no_agent")) {
        const code = typeof result!.json?.error_code === "string" ? result!.json.error_code : "";
        if (code.length > 0) {
          const cause = fuzzCauseForCode(code, call);
          genericMessageCauses.set(cause, (genericMessageCauses.get(cause) ?? 0) + 1);
        } else {
          genericUncodedMessages.push(call);
        }
      }
      continue;
    }
    let state = states.get(call.agentKey);
    if (!state) {
      state = { msgFailed: false, row1Failed: false, seenFailedMessage: false, followupFailed: false };
      states.set(call.agentKey, state);
    }
    if (call.action === "message") {
      state.msgFailed = failed;
      state.row1Failed = failed;
      if (failed) {
        state.seenFailedMessage = true;
        state.lastRefused = call;
        state.lastRefusedResult = result;
      }
    } else if (call.action && ["status", "close", "stop", "wait", "approve", "deny"].includes(call.action)) {
      if (state.seenFailedMessage) state.followupFailed = failed;
      else {
        state.row1Failed = failed;
        state.msgFailed = false;
      }
    } else {
      state.row1Failed = state.msgFailed || failed;
    }
  }

  let expectedFailed = genericFailed;
  for (const state of states.values()) expectedFailed += (state.row1Failed ? 1 : 0) + (state.followupFailed ? 1 : 0);
  const failedMatch = rows.join("\n").match(/\b(\d+) failed\b/);
  const shownFailed = failedMatch ? Number(failedMatch[1]) : 0;
  expect(shownFailed, `${descriptor}: failed rows expected ${expectedFailed}:\n${rows.join("\n")}`).toBe(expectedFailed);

  const expectedCauses = new Map<string, number>(genericMessageCauses);
  const uncodedMessages: FuzzCall[] = [...genericUncodedMessages];
  for (const state of states.values()) {
    if (!state.msgFailed || !state.lastRefused || !state.lastRefusedResult) continue;
    const code = typeof state.lastRefusedResult.json?.error_code === "string" ? state.lastRefusedResult.json.error_code : "";
    if (code.length === 0) {
      if (state.lastRefused.isMessage) uncodedMessages.push(state.lastRefused);
      continue;
    }
    const cause = fuzzCauseForCode(code, state.lastRefused);
    expectedCauses.set(cause, (expectedCauses.get(cause) ?? 0) + 1);
  }
  const failedRows = rows.filter((row) => /not sent|couldn't|failed/i.test(row) && /^(?:├|└) /.test(row));
  for (const [cause, count] of expectedCauses) {
    const matching = failedRows.filter((row) => fuzzSuffix(row) === cause);
    expect(matching.length, `${descriptor}: expected latest cause '${cause}' for ${count} agent row(s):\n${rows.join("\n")}`).toBeGreaterThanOrEqual(count);
  }
  if (uncodedMessages.length > 0) {
    const codedCauses = new Set(expectedCauses.keys());
    const suffixes = failedRows.map((row) => fuzzSuffix(row)).filter((suffix) => {
      if (suffix.length === 0 || codedCauses.has(suffix)) return false;
      const lower = suffix.toLowerCase();
      for (const marker of markers.keys()) if (lower.includes(marker.toLowerCase())) return false;
      return true;
    });
    expect(suffixes.length, `${descriptor}: uncoded refused messages need causes after ' · ':\n${rows.join("\n")}`).toBeGreaterThanOrEqual(uncodedMessages.length);
    for (const call of uncodedMessages) {
      const message = (call.messageText ?? "").toLowerCase();
      const valid = suffixes.some((suffix) => !message.includes(suffix.toLowerCase()));
      expect(valid, `${descriptor}: cause for uncoded message ${call.kind} ${call.id} must not come from its text:\n${rows.join("\n")}`).toBe(true);
    }
  }
}

test.skipIf(!tmuxAvailable())(
  "subagent message rows: fuzz random and broken subagent messages show causes without message text",
  async () => {
    for (const seed of fuzzSeeds(FUZZ_MESSAGE_RUNS)) {
    const groups = fuzzBuildGroups(seed);
    const allMarkers = new Map<string, string>();
    for (const group of groups) for (const call of group) if (call.marker) allMarkers.set(call.marker, `${call.kind} ${call.id}`);
    const markerList = [...allMarkers.keys()];
    let currentCall = "setup";
    try {
      const root = rowsRoot();
      rowsProfile(root, "alpha");
      rowsProfile(root, "beta");
      const childBodies: string[] = [];
      const resultsByGroup = new Map<number, Map<string, FuzzResult>>();
      const sent = new Set<number>();
      const gateway = startDynamicFakeGateway((body) => {
        if (body.includes("You are the subagent")) {
          childBodies.push(body);
          return fakeGatewayFinalText("FUZZ_CHILD");
        }
        const prompt = storyPrompt(body);
        const user = latestUserText(prompt);
        if (user.includes("ROWS_FUZZ_SETUP")) {
          const step = toolResultsAfter(prompt, "ROWS_FUZZ_SETUP");
          if (step === 0) {
            const agents = ["fz_open_a", "fz_open_b", "fz_flow_a", "fz_flow_b", "fz_closed", "fz_close_me", "fz_ctl"];
            return storyReply({ calls: agents.map((agent) => ({
              name: "subagent",
              input: rowsMessage(agent, `First ${agent}`, { model: FAKE_GATEWAY_MODEL, effort: "low", profile: "alpha", report: "never" }),
            })) });
          }
          if (step === 7) return fakeGatewayToolCall("fuzz_setup_close", "subagent", { action: "close", agent: "fz_closed" });
          return fakeGatewayFinalText("FUZZ_SETUP_DONE");
        }
        for (let g = 0; g < FUZZ_GROUPS; g += 1) {
          if (!user.includes(`ROWS_FUZZ_G${g}`)) continue;
          currentCall = `group ${g} gateway`;
          if (!sent.has(g)) {
            sent.add(g);
            return fuzzGatewayResponse(groups[g]!);
          }
          resultsByGroup.set(g, fuzzParseResults(prompt));
          return fakeGatewayFinalText(`FUZZ_GROUP_DONE_${g}`);
        }
        if (user.includes("ROWS_FUZZ_NEXT")) return fakeGatewayFinalText("FUZZ_NEXT_OK");
        if (user.includes("ROWS_FUZZ_AFTER_RESUME")) return fakeGatewayFinalText("FUZZ_AFTER_RESUME_OK");
        return fakeGatewayFinalText("FUZZ_UNEXPECTED");
      });
      gateways.push(gateway);
      const session = await TmuxSession.create({ cwd: root.workspace, env: storyEnv(root, gateway), width: 200, height: 160 });
      sessions.push(session);
      await session.waitForComposer(TIMEOUT);
      await session.sendText("ROWS_FUZZ_SETUP");
      await session.waitForReplyAndTurnEnd("FUZZ_SETUP_DONE", TIMEOUT);
      for (let g = 0; g < FUZZ_GROUPS; g += 1) {
        currentCall = `send group ${g}`;
        await session.sendText(`ROWS_FUZZ_G${g}`);
        const pane = await session.waitForReplyAndTurnEnd(`FUZZ_GROUP_DONE_${g}`, TIMEOUT);
        currentCall = `check group ${g} live`;
        const results = resultsByGroup.get(g);
        expect(results, `seed ${seed}: no captured results for group ${g}`).toBeDefined();
        fuzzCheckGroup(pane, g, groups[g]!, results!, allMarkers, `seed ${seed} live group ${g}`);
      }
      currentCall = "live next prompt";
      await session.sendText("ROWS_FUZZ_NEXT");
      const liveNext = await session.waitForReplyAndTurnEnd("FUZZ_NEXT_OK", TIMEOUT);
      const liveFull = await session.captureFullScrollback();
      fuzzCheckGroup(liveNext, FUZZ_GROUPS - 1, groups[FUZZ_GROUPS - 1]!, resultsByGroup.get(FUZZ_GROUPS - 1)!, allMarkers, `seed ${seed} live after next`);
      const liveRowsText = toolRowLines(liveFull).join("\n");
      for (const marker of markerList) {
        if (liveRowsText.includes(marker)) {
          currentCall = `marker ${allMarkers.get(marker)}`;
          throw new Error(`seed ${seed}: live scrollback showed message marker ${marker} from ${allMarkers.get(marker)}`);
        }
      }
      expect(liveFull.toLowerCase(), `seed ${seed}: panic or internal error on live screen`).not.toMatch(/\bpanic\b|internal error/);

      currentCall = "messages that name other settings";
      const missing = () => groups.flat().filter((call) => FUZZ_KEPT_KINDS.has(call.kind) && !childBodies.some((body) => body.includes(call.marker!)));
      await session.waitForPane(() => missing().length === 0, TIMEOUT).catch(() => {
        throw new Error(`seed ${seed}: never reached the subagent: ${missing().map((call) => `${call.kind} ${call.id}`).join(", ")}`);
      });

      await session.kill();
      sessions.splice(sessions.indexOf(session), 1);
      currentCall = "resume";
      const resumed = await TmuxSession.create({ cmd: `${shellQuote(FX_BIN)} --resume last`, cwd: root.workspace, env: storyEnv(root, gateway), width: 200, height: 160 });
      sessions.push(resumed);
      await resumed.waitForText("FUZZ_NEXT_OK", TIMEOUT);
      const resumedPane = await resumed.waitForComposer(TIMEOUT);
      const resumedFull = await resumed.captureFullScrollback();
      for (let g = 0; g < FUZZ_GROUPS; g += 1) {
        currentCall = `check group ${g} resume`;
        fuzzCheckGroup(resumedFull, g, groups[g]!, resultsByGroup.get(g)!, allMarkers, `seed ${seed} resume group ${g}`);
      }
      const resumeRowsText = toolRowLines(resumedFull).join("\n");
      for (const marker of markerList) {
        if (resumeRowsText.includes(marker)) {
          currentCall = `resume marker ${allMarkers.get(marker)}`;
          throw new Error(`seed ${seed}: resumed scrollback showed message marker ${marker} from ${allMarkers.get(marker)}`);
        }
      }
      expect(resumedFull.toLowerCase(), `seed ${seed}: panic or internal error on resumed screen`).not.toMatch(/\bpanic\b|internal error/);
      expect(resumedPane.toLowerCase(), `seed ${seed}: panic or internal error on resumed pane`).not.toMatch(/\bpanic\b|internal error/);

      currentCall = "after resume prompt";
      await resumed.sendText("ROWS_FUZZ_AFTER_RESUME");
      const afterResume = await resumed.waitForReplyAndTurnEnd("FUZZ_AFTER_RESUME_OK", TIMEOUT);
      expect(afterResume.toLowerCase(), `seed ${seed}: panic or internal error after resume prompt`).not.toMatch(/\bpanic\b|internal error/);
    } catch (err) {
      console.error(`ROWS_FUZZ_FAIL seed=${seed} call=${currentCall} replay: FX_ROWS_FUZZ_SEED=${seed}`);
      throw err;
    }
    }
  },
  TIMEOUT * 6,
);

type ScreenCall = { name: string; args: Record<string, unknown> };
/** `resize` changes the window's rows before the step, one after another. */
type ScreenStep = { calls: ScreenCall[]; resize?: number[] };

const readLines = (path: string, start: number): ScreenCall => ({ name: "read_file", args: { path, start_line: start, line_count: 2 } });

/** The blank rows between the transcript's last row and the status line. */
function blankRowsAboveStatus(grid: string[]): number {
  const status = grid.findLastIndex((row) => /^[\s•]*(Running|Working|Thinking|Generating)\b.*\(/.test(row));
  expect(status, grid.join("\n")).toBeGreaterThan(0);
  let blank = 0;
  while (status - blank > 0 && grid[status - blank - 1]!.trim() === "") blank += 1;
  return blank;
}

/**
 * Fills the screen with one tool group, plays `steps` into it, and returns the
 * blank rows above the status line after each step. The turn never ends, so
 * the group stays open.
 */
async function blankRowsAfterSteps(steps: ScreenStep[], first: ScreenCall[]): Promise<number[]> {
  const root = createStoryRoot();
  roots.push(root);
  const lines = Array.from({ length: 20 }, (_, i) => `line ${String(i).padStart(2, "0")}\n`).join("");
  for (let i = 0; i < 48; i += 1) writeFileSync(join(root.workspace, `f${i}.md`), `old\n${lines}`);
  const fill = Array.from({ length: 40 }, (_, i): ScreenCall => ({ name: "edit_file", args: { path: `f${i}.md`, old_string: "old", new_string: "new" } }));
  const requests = Array.from({ length: steps.length + 2 }, () => Promise.withResolvers<void>());
  const streams = requests.map(() => createHeldSseStream());
  let request = 0;
  const gateway = startDynamicFakeGateway(() => {
    const at = request++;
    requests[at]!.resolve();
    return streams[at]!.response;
  });
  gateways.push(gateway);
  const session = await TmuxSession.create({ cwd: root.workspace, env: storyEnv(root, gateway), width: 143, height: 40 });
  sessions.push(session);
  const steady = () => session.waitForSteadyPane((pane) => /^[\s•]*(Running|Working|Thinking|Generating)\b.*\(/m.test(pane), TIMEOUT);
  const finish = (at: number) => {
    streams[at]!.sendRaw(sseData(TOOL_CALLS_FINISH) + sseData("[DONE]"));
    streams[at]!.close();
  };
  const blanks: number[] = [];
  try {
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Do the work.");
    await requests[0]!.promise;
    for (const [i, call] of [...first, ...fill].entries()) streams[0]!.sendRaw(gatewayStreamedCall({ id: `fill_${i}`, ...call }));
    finish(0);
    for (const [index, step] of steps.entries()) {
      const at = index + 1;
      await requests[at]!.promise;
      await steady();
      for (const rows of step.resize ?? []) {
        await session.resizeWindow(143, rows);
        await steady();
      }
      for (const [i, call] of step.calls.entries()) {
        streams[at]!.sendRaw(gatewayStreamedCall({ id: `step_${at}_${i}`, ...call }));
        // Paces the stream so fx paints between two calls.
        await Bun.sleep(150);
      }
      finish(at);
      // The next request says that every call of this step ran.
      await requests[at + 1]!.promise;
      blanks.push(blankRowsAboveStatus(paneLines(await steady())));
    }
  } finally {
    for (const stream of streams) stream.close();
    await session.kill();
  }
  return blanks;
}

const FOUR_READS = Array.from({ length: 4 }, (_, i) => readLines("f40.md", i * 2 + 1));
const FULL_SCREENS: { name: string; first: ScreenCall[]; step: ScreenStep }[] = [
  { name: "four reads that join an earlier read, after a resize", first: [readLines("f40.md", 1)], step: { calls: FOUR_READS, resize: [38, 40] } },
  { name: "eight reads that join an earlier read, after a resize", first: [readLines("f41.md", 1)], step: { calls: [...FOUR_READS, ...FOUR_READS], resize: [38, 40] } },
  { name: "four reads with no earlier read, after a resize", first: [], step: { calls: FOUR_READS, resize: [38, 40] } },
  { name: "four reads that join an earlier read, with no resize", first: [readLines("f40.md", 1)], step: { calls: FOUR_READS } },
];
for (const screen of FULL_SCREENS) {
  test.skipIf(!tmuxAvailable())(
    `a full screen keeps one blank row above the status line: ${screen.name}`,
    async () => {
      expect(await blankRowsAfterSteps([screen.step], screen.first)).toEqual([1]);
    },
    TIMEOUT,
  );
}

test.skipIf(!tmuxAvailable())(
  "a full screen never shows more than one blank row above the status line, for seeded calls and resizes",
  async () => {
    for (const seed of fuzzSeeds(3)) {
      const rng = fuzzRng(seed);
      const pick = (count: number) => rng.int(count);
      const randomCall = (id: string): ScreenCall => {
        const path = `f${40 + pick(8)}.md`;
        switch (pick(4)) {
          case 0: return readLines(path, 1 + pick(10));
          case 1: return { name: "edit_file", args: { path, old_string: `line ${String(pick(20)).padStart(2, "0")}`, new_string: `changed ${id}` } };
          case 2: return { name: "grep_files", args: { pattern: ["old", "line", "missing"][pick(3)]! } };
          default: return { name: "shell", args: { action: "run", command: `echo ${["one", "two"][pick(2)]}` } };
        }
      };
      const steps = Array.from({ length: 8 }, (_, at): ScreenStep => ({
        calls: Array.from({ length: 1 + pick(4) }, (_, i) => randomCall(`${at}_${i}`)),
        resize: at === 0 || pick(2) === 0 ? [30 + pick(8), 40] : [],
      }));
      const blanks = await blankRowsAfterSteps(steps, [readLines("f40.md", 1), randomCall("a"), randomCall("b")]);
      expect(Math.max(...blanks), `seed ${seed}: blank rows after each step: ${blanks.join(", ")}`).toBeLessThanOrEqual(1);
    }
  },
  TIMEOUT * 4,
);

test.skipIf(!tmuxAvailable())(
  "streaming file edits and writes show live line counts while pending, waiting, and collapsed",
  async () => {
    const WAIT_COUNT = 15_000;
    const writeBody = Array.from({ length: 140 }, (_, i) => `row-${i + 1}\n`).join("");
    const oldBody = "l1\nl2\nl3\nl4\n";
    const newBody = Array.from({ length: 18 }, (_, i) => `n${i + 1}\n`).join("");
    const initialMain = Array.from({ length: 10 }, (_, i) => `l${i + 1}\n`).join("");
    const writeJson = JSON.stringify({ path: "out.txt", content: writeBody });
    const splitAt = Math.floor(writeJson.length / 2);

    // 1. Full view at 100 and 51 cols, then held waiting behind a gated tty shell.
    {
      const root = rowsRoot();
      const traceLog = join(root.root, "trace-full.log");
      const outFile = join(root.workspace, "out.txt");
      const mainFile = join(root.workspace, "main.zig");
      const gateScript = join(root.workspace, "gate.sh");
      const gateReady = join(root.workspace, "gate.ready");
      const gateFifo = join(root.workspace, "gate.fifo");
      writeFileSync(mainFile, initialMain);
      writeFileSync(gateScript, "#!/bin/sh\nprintf 'ready\\n' > gate.ready\nread _ < gate.fifo\nprintf 'done\\n'\n");
      const mk = spawnSync("mkfifo", [gateFifo]);
      expect(mk.status).toBe(0);

      const stream = createHeldSseStream();
      const gateway = startFakeGateway([() => stream.response, fakeGatewayFinalText("ALL_DONE")]);
      gateways.push(gateway);
      const session = await TmuxSession.create({
        cwd: root.workspace,
        env: { ...storyEnv(root, gateway), FX_TRACE_LOG: traceLog },
        width: 100,
        height: 30,
      });
      sessions.push(session);
      try {
        await session.waitForComposer(TIMEOUT);
        await session.sendText("Gate then write and edit.");
        stream.sendRaw(gatewayStreamedCall({
          id: "g1",
          name: "shell",
          args: { action: "run", command: "sh gate.sh", tty: true, yield_time_ms: 30_000 },
        }));
        stream.sendRaw([
          { type: "tool-input-start", id: "w1", toolName: "write_file" },
          { type: "tool-input-delta", id: "w1", delta: writeJson.slice(0, splitAt) },
          { type: "tool-input-delta", id: "w1", delta: writeJson.slice(splitAt) },
          { type: "tool-input-end", id: "w1" },
          { type: "tool-call", toolCallId: "w1", toolName: "write_file", input: { path: "out.txt", content: writeBody } },
        ].map(sseData).join(""));
        await session.waitForText("Writing out.txt +140", WAIT_COUNT);

        stream.sendRaw([
          { type: "tool-input-start", id: "e1", toolName: "edit_file" },
          { type: "tool-input-delta", id: "e1", delta: `{"path":"main.zig","old_string":${JSON.stringify(oldBody)}` },
        ].map(sseData).join(""));
        await session.waitForText("Writing an edit for main.zig -4", WAIT_COUNT);

        stream.sendRaw([
          { type: "tool-input-delta", id: "e1", delta: `,"new_string":${JSON.stringify(newBody)}}` },
          { type: "tool-input-end", id: "e1" },
          { type: "tool-call", toolCallId: "e1", toolName: "edit_file", input: { path: "main.zig", old_string: oldBody, new_string: newBody } },
        ].map(sseData).join(""));
        const pendingWide = await session.waitForText("Writing an edit for main.zig +18/-4", WAIT_COUNT);
        expect(pendingWide).toContain("Writing out.txt +140");
        expect(existsSync(outFile)).toBe(false);

        await session.resizeWindow(51, 30);
        const pendingNarrow = await session.waitForSteadyPane(
          (pane) => pane.includes("Writing out.txt +140") && pane.includes("Writing an edit for main.zig +18/-4"),
          WAIT_COUNT,
        );
        expect(pendingNarrow).toContain("+140");
        expect(pendingNarrow).toContain("+18/-4");
        await session.resizeWindow(100, 30);

        stream.sendRaw(sseData(TOOL_CALLS_FINISH) + sseData("[DONE]"));
        stream.close();
        const waiting = await session.waitForSteadyPane(
          (pane) => existsSync(gateReady) && pane.includes("Writing out.txt +140"),
          TIMEOUT,
        );
        expect(existsSync(outFile)).toBe(false);
        expect(waiting).toContain("Writing out.txt +140");
        expect(waiting).toContain("Writing an edit for main.zig +18/-4");

        writeFileSync(gateFifo, "go\n");
        const finished = await session.waitForReplyAndTurnEnd("ALL_DONE", TIMEOUT);
        expect(finished).toContain("Wrote out.txt +140");
        expect(finished).toContain("Edited main.zig +18/-4");
        expect(readFileSync(outFile, "utf8")).toBe(writeBody);
        expect(readFileSync(mainFile, "utf8").split("\n").length - 1).toBe(24);
      } finally {
        stream.close();
      }
    }

    // 2. Collapsed view at 100 and 51 cols for lone streaming write and edit rows.
    {
      const root = rowsRoot({ collapse_tool_calls: true });
      const traceLog = join(root.root, "trace-collapsed.log");
      writeFileSync(join(root.workspace, "main.zig"), initialMain);
      const writeStream = createHeldSseStream();
      const editStream = createHeldSseStream();
      const gateway = startFakeGateway([
        () => writeStream.response,
        fakeGatewayFinalText("WROTE_DONE"),
        () => editStream.response,
        fakeGatewayFinalText("EDIT_DONE"),
      ]);
      gateways.push(gateway);
      const session = await TmuxSession.create({
        cwd: root.workspace,
        env: { ...storyEnv(root, gateway), FX_TRACE_LOG: traceLog },
        width: 100,
        height: 24,
      });
      sessions.push(session);
      try {
        await session.waitForComposer(TIMEOUT);
        await session.sendText("Write out.txt.");
        writeStream.sendRaw([
          { type: "tool-input-start", id: "cw1", toolName: "write_file" },
          { type: "tool-input-delta", id: "cw1", delta: writeJson.slice(0, splitAt) },
          { type: "tool-input-delta", id: "cw1", delta: writeJson.slice(splitAt) },
          { type: "tool-input-end", id: "cw1" },
          { type: "tool-call", toolCallId: "cw1", toolName: "write_file", input: { path: "out.txt", content: writeBody } },
        ].map(sseData).join(""));
        await session.waitForText("Writing out.txt +140", WAIT_COUNT);
        await session.resizeWindow(51, 24);
        await session.waitForSteadyPane((pane) => pane.includes("Writing out.txt +140"), WAIT_COUNT);
        writeStream.sendRaw(sseData(TOOL_CALLS_FINISH) + sseData("[DONE]"));
        writeStream.close();
        const wrote = await session.waitForReplyAndTurnEnd("WROTE_DONE", TIMEOUT);
        expect(wrote).toContain("Wrote out.txt +140");

        await session.sendText("Edit main.zig.");
        editStream.sendRaw([
          { type: "tool-input-start", id: "ce1", toolName: "edit_file" },
          { type: "tool-input-delta", id: "ce1", delta: `{"path":"main.zig","old_string":${JSON.stringify(oldBody)}` },
        ].map(sseData).join(""));
        await session.waitForText("Writing an edit for main.zig -4", WAIT_COUNT);
        editStream.sendRaw([
          { type: "tool-input-delta", id: "ce1", delta: `,"new_string":${JSON.stringify(newBody)}}` },
          { type: "tool-input-end", id: "ce1" },
          { type: "tool-call", toolCallId: "ce1", toolName: "edit_file", input: { path: "main.zig", old_string: oldBody, new_string: newBody } },
        ].map(sseData).join(""));
        await session.waitForText("Writing an edit for main.zig +18/-4", WAIT_COUNT);
        await session.resizeWindow(100, 24);
        await session.waitForSteadyPane((pane) => pane.includes("Writing an edit for main.zig +18/-4"), WAIT_COUNT);
        editStream.sendRaw(sseData(TOOL_CALLS_FINISH) + sseData("[DONE]"));
        editStream.close();
        const edited = await session.waitForReplyAndTurnEnd("EDIT_DONE", TIMEOUT);
        expect(edited).toContain("Edited main.zig +18/-4");
      } finally {
        writeStream.close();
        editStream.close();
      }
    }
  },
  TIMEOUT,
);
