import { existsSync, readdirSync, readFileSync, realpathSync, statSync } from "node:fs";
import { join, relative } from "node:path";

type Category =
  | "frame_commit"
  | "interactive_terminal_owner"
  | "initialization_teardown"
  | "terminal_reset"
  | "crash_recovery"
  | "terminal_probe"
  | "noninteractive_output"
  | "acp_protocol_transport"
  | "subprocess_protocol_transport"
  | "tests";

type Site = {
  path: string;
  line: number;
  functionName: string;
  primitive: string;
  snippet: string;
  category: Category | "unclassified";
  reason: string;
};

type AllowRule = {
  path: string;
  functionName: RegExp;
  /** The names a rule lists as plain names, such as `(?:a|b)`, or null. */
  names: string[] | null;
  primitive: RegExp;
  category: Category;
  reason: string;
};

type StdioProvenance = {
  acquirers: Set<string>;
  handles: Set<string>;
};

const allowlist: AllowRule[] = [
  rule("src/ui/transcript/io.zig", "writeFrameBytes", /stdio_write/, "frame_commit", "normal interactive frame delivery"),
  rule("src/ui/transcript/runtime.zig", "<top-level>", /stdio_acquisition/, "interactive_terminal_owner", "stored interactive stdout handle"),
  rule("src/core/app/app_lifecycle.zig", "writeLifecycleTerminalBytes", /stdio_write/, "initialization_teardown", "interactive startup and teardown control"),
  rule("src/ui/shell_runtime.zig", "clearTmuxScreenAndHistory", /stdio_(?:acquisition|write)/, "terminal_reset", "tmux pane reset before history cleanup"),
  rule("src/ui/shell_runtime.zig", "enableThemeNotifications", /stdio_(?:acquisition|write)/, "initialization_teardown", "terminal theme notification control"),
  rule("src/ui/shell_runtime.zig", "enableBracketedPaste", /stdio_(?:acquisition|write)/, "initialization_teardown", "terminal bracketed paste control"),
  rule("src/ui/shell_runtime.zig", "disablePasteEvents", /stdio_(?:acquisition|write)/, "initialization_teardown", "terminal paste events session disable"),
  rule("src/core/app/app_lifecycle.zig", "abnormalExitHandlerWithRestore", /(?:fixed_descriptor|raw_fd_write)/, "crash_recovery", "async-signal-safe terminal restoration"),
  rule("src/core/hosts/wasm_panic.zig", "panicToStderr", /debug_print/, "crash_recovery", "WASM panic message before trap"),
  rule("src/ui/shell_runtime.zig", "ensureInteractive", /fixed_descriptor/, "terminal_probe", "TTY capability probe"),
  rule("src/ui/shell_runtime.zig", "(?:query|requestResize)CursorPosition", /stdio_(?:acquisition|write)/, "terminal_probe", "cursor-position query"),
  rule("src/ui/shell_runtime.zig", "(?:requestThemeColorScheme|requestThemeResponseFence|requestThemeBackground)", /stdio_(?:acquisition|write)/, "terminal_probe", "terminal theme query"),
  rule("src/ui/shell_runtime.zig", "requestClipboardImage", /stdio_(?:acquisition|write)/, "terminal_probe", "terminal clipboard image request"),
  rule("src/ui/shell_runtime.zig", "requestClipboardPasteRead", /stdio_(?:acquisition|write)/, "terminal_probe", "terminal clipboard paste-event read request"),
  rule("src/ui/terminal/theme_detection.zig", "queryTerminalBackground", /stdio_(?:acquisition|write)/, "terminal_probe", "terminal background query"),
  rule("src/ui/ask_presentation.zig", "init", /fixed_descriptor/, "terminal_probe", "ask stdout geometry probe"),
  rule("src/ui/ask_presentation.zig", "init", /stdio_acquisition/, "interactive_terminal_owner", "stored ask presenter stdout handle"),
  rule("src/ui/ask_presentation.zig", "writeTerminalBytes", /stdio_write/, "initialization_teardown", "ask terminal prepare and restore control"),
  rule("src/acp/jsonrpc.zig", ".+", /stdio_(?:acquisition|write)/, "acp_protocol_transport", "ACP JSON-RPC transport"),
  rule("src/core/execution/command_runner.zig", "(?:runForegroundSessionBootstrap|writeForegroundSessionReplaceFailure)", /stdio_acquisition_write/, "subprocess_protocol_transport", "foreground command bootstrap protocol"),
  rule("src/core/terminal/native_session.zig", "(?:acceptMarker|runLauncher)", /fixed_descriptor/, "subprocess_protocol_transport", "private native launcher PTY and control descriptors"),
  rule("src/core/shared/darwin_process_spawn.zig", "process_spawn_inheriting_fd", /fixed_descriptor/, "subprocess_protocol_transport", "child stdio and witness file-action mapping"),
  rule("src/core/mcp_host/owner.zig", "serveInternal", /fixed_descriptor/, "subprocess_protocol_transport", "detached MCP owner ready byte on its spawn pipe"),
  rule("src/core/app/app_entry_runtime.zig", "(?:writeRealStdout|writeRealStderr)", /stdio_acquisition_write/, "noninteractive_output", "post-terminal handoff or failure output"),
  rule("src/core/runner/runner_main.zig", "runBuiltin", /stdio_acquisition/, "noninteractive_output", "built-in runner output: its stdout and stderr are pipes the calling fx reads"),
  rule("src/core/upgrade/upgrade_runtime.zig", "progressWait", /stdio_(?:acquisition|write)/, "noninteractive_output", "upgrade progress output"),
  rule("src/core/cli/cli_ask.zig", "(?:writeRealStdout|writeRealStderr)", /(?:stdio_acquisition_write|fixed_descriptor)/, "noninteractive_output", "workflow CLI output"),
  rule("src/core/cli/cli_ask.zig", "realStdoutIsTty", /stdio_acquisition/, "terminal_probe", "ask presentation TTY capability probe"),
  rule("src/core/cli/cli_ask.zig", "realStderrIsTty", /stdio_acquisition/, "terminal_probe", "notification fallback TTY capability probe"),
  rule("src/core/mcp_host/mcp_call_client.zig", "stdoutIsTerminal", /stdio_acquisition/, "terminal_probe", "fx mcp call result summary TTY probe"),
  rule("src/core/cli/cli_replay.zig", "(?:writeStdout|writeStderr)", /(?:stdio_acquisition_write|fixed_descriptor)/, "noninteractive_output", "replay process output"),
  rule("src/core/cli/cli_surface.zig", "(?:writeRealStdout|writeRealStderr|writeFdAll)", /(?:stdio_acquisition_write|fixed_fd_write|raw_fd_write|delegated_fd_write|fixed_descriptor)/, "noninteractive_output", "top-level CLI output"),
  rule("src/core/cli/cli_surface.zig", "(?:setupTerminalAvailableDefault|enable)", /fixed_descriptor/, "terminal_probe", "masked setup prompt TTY and raw-mode setup"),
  rule("src/core/cli/cli_surface.zig", "stderrIsTerminal", /stdio_acquisition/, "terminal_probe", "fx doctor wait notice TTY probe"),
  rule("src/core/cli/cli_surface.zig", "failIfLoginTerminalHungUp", /fixed_descriptor/, "terminal_probe", "fx login hang-up probe of stdin and stdout before it sends kept sign-outs"),
  rule("src/core/cli/cli_surface.zig", "watchStdout", /fixed_descriptor/, "terminal_probe", "fx login, fx provider, fx models, fx teams, and fx credits hang-up probe of stdout while a request waits"),
  rule("src/core/auth/login_flow.zig", "(?:canUseInteractiveTeamPicker|enable)", /fixed_descriptor/, "terminal_probe", "auth login team-picker TTY probe"),
  rule("src/core/auth/login_flow.zig", "writeStdout", /(?:stdio_acquisition_write|fixed_descriptor)/, "noninteractive_output", "CLI auth login output"),
  rule("src/core/auth/chatgpt_oauth.zig", "writeStdout", /(?:stdio_acquisition_write|fixed_descriptor)/, "noninteractive_output", "Codex CLI login output"),
  rule("src/core/auth/grok_oauth.zig", "writeStdout", /(?:stdio_acquisition_write|fixed_descriptor)/, "noninteractive_output", "Grok CLI login output"),
  rule("src/core/auth/google_oauth.zig", "writeStdout", /(?:stdio_acquisition_write|fixed_descriptor)/, "noninteractive_output", "Google CLI login output"),
  rule("src/core/auth/login_flow.zig", "(?:realTerminalHungUp|runLogin)", /fixed_descriptor/, "terminal_probe", "gateway login hang-up probe of stdin and stdout, at the start of the sign-in and in its wait"),
  rule("src/core/auth/login_flow.zig", "selectTeam", /fixed_descriptor/, "terminal_probe", "team choice hang-up probe of stdin and stdout"),
  rule("src/core/auth/chatgpt_oauth.zig", "runLogin", /fixed_descriptor/, "terminal_probe", "Codex login hang-up probe of stdin and stdout"),
  rule("src/core/auth/google_oauth.zig", "runLoginWithOptions", /fixed_descriptor/, "terminal_probe", "Google login hang-up probe of stdout, and of stdin once it reached end of file"),
  rule("src/core/auth/grok_oauth.zig", "runLogin", /fixed_descriptor/, "terminal_probe", "Grok login hang-up probe of stdout, and of stdin once it reached end of file"),
  rule("src/core/auth/google_oauth.zig", "(?:point|restore)", /fixed_descriptor/, "tests", "test helper that points stdout at a pipe or closed PTY"),
  rule("src/core/slack/install.zig", "writeProgress", /(?:stdio_acquisition_write|fixed_descriptor)/, "noninteractive_output", "Slack CLI installation authorization prompt on stderr, and its hang-up and closed-reader classification"),
  rule("src/core/slack/install.zig", "failIfTerminalsHungUp", /fixed_descriptor/, "terminal_probe", "Slack install hang-up probe of stdin, stdout, and stderr"),
  rule("src/core/mcp_host/verbs.zig", "(?:waitForLogin|login|signInAfterAdd)", /fixed_descriptor/, "terminal_probe", "fx mcp login and add hang-up probe of stdin and stdout"),
  rule("src/core/shared/debug_trace.zig", "writeLine", /debug_print/, "noninteractive_output", "opt-in tracing"),
  rule("src/main.zig", "(?:writeStdoutFast|writeStderrFast)", /(?:stdio_acquisition_write|fixed_fd_write|raw_fd_write)/, "noninteractive_output", "top-level help and CLI validation output"),
  rule("src/core/shared/terminal_env.zig", "(?:stdoutIsTerminal|stdoutColumns|stderrColumns)", /fixed_descriptor/, "terminal_probe", "stdout and stderr terminal probes for top-level help, session lists, and doctor progress"),
  rule("src/core/shell_command/command_effect.zig", "(?:expectDirect|expectNativePrintfEquivalent)", /debug_print/, "tests", "test diagnostics"),
  rule("src/core/app/app_render_runtime.zig", "checkRewritePublicationRetry", /debug_print/, "tests", "test diagnostics"),
  rule("src/core/flight_recorder/lab.zig", ".+", /^stdio_acquisition_write$/, "noninteractive_output", "flight-recorder-lab test program output"),
  rule("src/core/flight_recorder/lab_script.zig", ".+", /^(?:stdio_acquisition|stdio_acquisition_write|debug_print)$/, "noninteractive_output", "flight-recorder-lab test program output"),
  rule("src/core/indexer/scan.zig", "expectEntries", /debug_print/, "tests", "test diagnostics"),
  rule("src/core/mcp_host/owner_client.zig", "expectStormWaitEnded", /debug_print/, "tests", "test diagnostics"),
  rule("src/core/indexer/wildmatch.zig", "expectCases", /debug_print/, "tests", "test diagnostics"),
  rule("src/core/shell_command/safe_git.zig", "(?:plainOutput|ready|expectOk|expectFacts)", /debug_print/, "tests", "test diagnostics"),
  rule("src/core/workspace/capture_store.zig", "(?:gitEnv|expectRestores|printOutcome|expectExcluded)", /debug_print/, "tests", "test diagnostics"),
  rule("src/core/session/session_adapter.zig", "expectLines", /debug_print/, "tests", "test diagnostics"),
  rule("src/core/workspace/turn_capture.zig", "runGit", /debug_print/, "tests", "test diagnostics"),
  rule("src/core/app/trace_report.zig", "(?:parse|nth|fieldProblem|expectStartsWith|expectEndsWith|expectNotIn)", /debug_print/, "tests", "test diagnostics"),
  rule("src/core/shared/self_exe.zig", "requireInstalledForTest", /debug_print/, "tests", "test diagnostics: the build message runs only in test builds"),
  rule("src/core/auth/google_oauth.zig", "waitSignInTransition", /debug_print/, "tests", "test diagnostics: a test helper names its timeout, called only from test blocks"),
  rule("src/core/runner/vercel/stream.zig", "(?:checkConnect|expectOpenJobsDone|setupStep)", /debug_print/, "tests", "test diagnostics: a V11 line prints only when a check or setup step fails"),
  rule("src/tools/shell/shell.zig", "traceLineWith", /debug_print/, "tests", "test diagnostics: a test helper that finds a trace line, called only from test blocks"),
  rule("src/main.zig", "waitUntilHostQuiet", /debug_print/, "tests", "test diagnostics: a test helper names its timeout, called only from test blocks"),
  rule("src/core/subagent/tool_host.zig", "(?:waitForRuns|startBlocked|finish|waitInSettleGap|expectEndedWithoutReport|heldRunFailed|reportReleaseBroken|holdForTest)", /debug_print/, "tests", "test diagnostics"),
  rule("src/protocol/spec/schemas.zig", "(?:parseSpecFile|checkRefs|expectMetaObjectKeys|printTableFailure|tableValues|requireField|requireStringField|checkBacktickedNames)", /debug_print/, "tests", "test diagnostics"),
  rule("src/ui/transcript/tool_group_projection.zig", "expectNoRawMcpEscapesForTest", /debug_print/, "tests", "test diagnostics"),
  rule("src/fuzz_seed.zig", "(?:expectSavedSlices|expectSavedSlicesWithin|expectEqualEscaped|expectSeedsReadWhole)", /debug_print/, "tests", "test diagnostics: names the saved fuzz input that has no length in front, or one past its buffer, or a seed with bytes left unread, or prints both sides of a mismatch escaped"),
  rule("src/core/session_manager/testing_corpus.zig", "expectSavedSlicesWithin", /debug_print/, "tests", "test diagnostics: names the session manager's saved fuzz input that has no length in front, or one past its buffer"),
];

function rule(
  path: string,
  functionName: string,
  primitive: RegExp,
  category: Category,
  reason: string,
): AllowRule {
  const list = /^\(\?:([A-Za-z0-9_]+(?:\|[A-Za-z0-9_]+)+)\)$/.exec(functionName);
  return { path, functionName: new RegExp(`^${functionName}$`), names: list ? list[1]!.split("|") : null, primitive, category, reason };
}

function listZigFiles(root: string, directory = "src"): string[] {
  const absolute = join(root, directory);
  if (!existsSync(absolute)) return [];
  const files: string[] = [];
  for (const entry of readdirSync(absolute)) {
    const path = join(directory, entry);
    const metadata = statSync(join(root, path));
    if (metadata.isDirectory()) files.push(...listZigFiles(root, path));
    else if (entry.endsWith(".zig")) files.push(path);
  }
  return files;
}

function braceDelta(line: string): number {
  let delta = 0;
  for (const character of line) {
    if (character === "{") delta += 1;
    else if (character === "}") delta -= 1;
  }
  return delta;
}

function assignment(line: string): { target: string; expression: string } | null {
  const match = /\b(?:const|var)\s+([A-Za-z_][A-Za-z0-9_]*)(?:\s*:[^=;]+)?\s*=\s*([^;]+);/.exec(line);
  return match ? { target: match[1]!, expression: match[2]!.trim() } : null;
}

function hasVisibleName(
  local: Set<string>,
  topLevel: Set<string>,
  name: string,
): boolean {
  return local.has(name) || topLevel.has(name);
}

function callsVisibleName(
  line: string,
  isVisible: (name: string) => boolean,
): boolean {
  for (const match of line.matchAll(/\b([A-Za-z_][A-Za-z0-9_]*)\s*\(/g)) {
    if (isVisible(match[1]!)) return true;
  }
  return false;
}

function recordStdioProvenance(
  line: string,
  scope: StdioProvenance,
  topLevel: StdioProvenance,
): boolean {
  const value = assignment(line);
  if (!value) return false;

  if (/^std\.Io\.File\.(?:stdout|stderr)$/.test(value.expression)) {
    scope.acquirers.add(value.target);
    return true;
  }
  if (/^std\.Io\.File\.(?:stdout|stderr)\s*\(\s*\)$/.test(value.expression)) {
    scope.handles.add(value.target);
    return true;
  }

  const called = /^([A-Za-z_][A-Za-z0-9_]*)\s*\(\s*\)$/.exec(value.expression)?.[1];
  if (called && hasVisibleName(scope.acquirers, topLevel.acquirers, called)) {
    scope.handles.add(value.target);
    return true;
  }

  const source = /^([A-Za-z_][A-Za-z0-9_]*)$/.exec(value.expression)?.[1];
  if (!source) return false;
  if (hasVisibleName(scope.acquirers, topLevel.acquirers, source)) {
    scope.acquirers.add(value.target);
    return true;
  }
  if (hasVisibleName(scope.handles, topLevel.handles, source)) {
    scope.handles.add(value.target);
  }
  return false;
}

function detectPrimitive(
  path: string,
  line: string,
  functionName: string,
  isStdioAcquirer: (name: string) => boolean,
  isStdioHandle: (name: string) => boolean,
  aliasedAcquisition: boolean,
): string | null {
  const snippet = line.trim();

  const stdio = /std\.Io\.File\.(?:stdout|stderr)\b(?:\s*\(\s*\))?/.test(snippet);
  const acquirerCall = callsVisibleName(snippet, isStdioAcquirer);
  const streamingWrite = /\.writeStreaming(?:All)?\(/.test(snippet);
  if (stdio || aliasedAcquisition || acquirerCall) {
    return streamingWrite ? "stdio_acquisition_write" : "stdio_acquisition";
  }

  if (/std\.posix\.(?:STDOUT|STDERR)_FILENO/.test(snippet)) {
    return /std\.c\.write\(|\bwriteFdAll\(/.test(snippet)
      ? "fixed_fd_write"
      : "fixed_descriptor";
  }
  if (/std\.debug\.print\(/.test(snippet)) return "debug_print";
  if (/std\.c\.write\(/.test(snippet) && functionName === "writeFdAll") return "raw_fd_write";
  if (/\bwriteFdAll\(/.test(snippet)) return "delegated_fd_write";
  if (/\bflush_writer\(/.test(snippet)) return "buffered_stdio_write";

  if (/\.initStreaming\(/.test(snippet)) {
    const source = /\.initStreaming\(\s*([A-Za-z_][A-Za-z0-9_]*)/.exec(snippet)?.[1];
    if (source && isStdioHandle(source)) return "buffered_stdio_acquisition";
  }
  if (/\.(?:stdout|stderr)\s*=\s*&[A-Za-z_][A-Za-z0-9_.]*\.interface/.test(snippet)) {
    return "writer_delegation";
  }
  if (streamingWrite) {
    const receiver = /([A-Za-z_][A-Za-z0-9_.?]*)\.writeStreaming(?:All)?\(/.exec(snippet)?.[1];
    const name = receiver?.split(".").at(-1);
    if (name && (isStdioHandle(name) || /^(?:stdout|stderr|stdout_file|stderr_file)$/.test(name))) {
      return "stdio_write";
    }
  }
  return null;
}

const usedRules = new Set<AllowRule>();
/** The names of a rule's list that classified a site. */
const usedNames = new Map<AllowRule, Set<string>>();

function classify(path: string, functionName: string, primitive: string): Pick<Site, "category" | "reason"> {
  const match = allowlist.find((entry) =>
    entry.path === path &&
    entry.functionName.test(functionName) &&
    entry.primitive.test(primitive)
  );
  if (match) {
    usedRules.add(match);
    if (match.names) {
      const names = usedNames.get(match) ?? new Set<string>();
      names.add(functionName);
      usedNames.set(match, names);
    }
  }
  return match
    ? { category: match.category, reason: match.reason }
    : { category: "unclassified", reason: "no matching ownership exception" };
}

function scanFile(root: string, path: string): Site[] {
  if (/(?:^|\/)[^/]*_tests\.zig$/.test(path)) return [];
  const lines = readFileSync(join(root, path), "utf8").split(/\r?\n/);
  const sites: Site[] = [];
  let depth = 0;
  let testDepth: number | null = null;
  let pendingFunction: string | null = null;
  const topLevel: StdioProvenance = { acquirers: new Set(), handles: new Set() };
  let activeFunction: { name: string; depth: number; provenance: StdioProvenance } | null = null;

  for (let index = 0; index < lines.length; index += 1) {
    const line = lines[index]!;
    if (testDepth === null && /^\s*test(?:\s+"[^"]*"|\s*)\s*\{/.test(line)) {
      testDepth = depth;
    }
    if (testDepth !== null) {
      depth += braceDelta(line);
      if (depth <= testDepth) testDepth = null;
      continue;
    }

    const functionMatch = /^\s*(?:pub\s+)?fn\s+([A-Za-z_][A-Za-z0-9_]*)/.exec(line);
    if (functionMatch) pendingFunction = functionMatch[1]!;
    if (pendingFunction && line.includes("{")) {
      activeFunction = {
        name: pendingFunction,
        depth,
        provenance: { acquirers: new Set(), handles: new Set() },
      };
      pendingFunction = null;
    }
    const functionName = activeFunction?.name ?? "<top-level>";
    const provenance = activeFunction?.provenance ?? topLevel;
    const aliasedAcquisition = recordStdioProvenance(line, provenance, topLevel);
    const isStdioAcquirer = (name: string) =>
      hasVisibleName(provenance.acquirers, topLevel.acquirers, name);
    const isStdioHandle = (name: string) =>
      hasVisibleName(provenance.handles, topLevel.handles, name);

    const primitive = detectPrimitive(
      path,
      line,
      functionName,
      isStdioAcquirer,
      isStdioHandle,
      aliasedAcquisition,
    );
    if (primitive) {
      sites.push({
        path,
        line: index + 1,
        functionName,
        primitive,
        snippet: line.trim(),
        ...classify(path, functionName, primitive),
      });
    }

    depth += braceDelta(line);
    if (activeFunction && depth <= activeFunction.depth) activeFunction = null;
  }
  return sites;
}

function parseRepoRoot(): string {
  const index = process.argv.indexOf("--repo-root");
  return index >= 0 ? process.argv[index + 1] ?? "." : ".";
}

const root = parseRepoRoot();
const sites = listZigFiles(root).flatMap((path) => scanFile(root, path));
const failures = sites.filter((site) => site.category === "unclassified");
for (const site of failures) {
  console.error(
    `unclassified_direct_write ${site.path}:${site.line} ` +
      `function=${site.functionName} primitive=${site.primitive}: ${site.snippet}`,
  );
}
if (failures.length > 0) {
  throw new Error(`direct-write audit found ${failures.length} unclassified site(s)`);
}

// Every rule must classify a site in this repository, and so must every name
// of a rule that lists names. A rule or a name left behind by deleted code
// would otherwise quietly allow a later write in its place. A fixture tree
// holds only a few files, so this applies to the repository.
const repositoryRoot = join(import.meta.dir, "..", "..", "..");
if (realpathSync(root) === realpathSync(repositoryRoot)) {
  const unused = allowlist.filter((entry) => !usedRules.has(entry));
  for (const entry of unused) {
    console.error(`unused_direct_write_rule ${entry.path} function=${entry.functionName.source}`);
  }
  const unusedNames = allowlist.flatMap((entry) =>
    usedRules.has(entry) ? (entry.names ?? []).filter((name) => !usedNames.get(entry)?.has(name)).map((name) => ({ entry, name })) : []
  );
  for (const { entry, name } of unusedNames) {
    console.error(`unused_direct_write_rule_name ${entry.path} function=${name}`);
  }
  if (unused.length > 0) {
    throw new Error(`direct-write audit found ${unused.length} rule(s) that classify no site`);
  }
  if (unusedNames.length > 0) {
    throw new Error(`direct-write audit found ${unusedNames.length} rule name(s) that classify no site`);
  }
}

const frameCommits = sites.filter((site) => site.category === "frame_commit");
if (frameCommits.length !== 1) {
  console.error(`frame_commit expected=1 actual=${frameCommits.length}`);
  throw new Error("direct-write audit requires exactly one normal interactive frame commit");
}

if (process.argv.includes("--inventory")) {
  for (const site of sites) {
    if (site.category === "tests") continue;
    console.log(
      `direct_write path=${site.path} line=${site.line} function=${site.functionName} ` +
        `primitive=${site.primitive} category=${site.category} reason=${JSON.stringify(site.reason)}`,
    );
  }
}

console.log(
  `direct-write audit passed ${relative(process.cwd(), root) || "."} ` +
    `frame_commit=1 classified=${sites.length} unclassified=0`,
);
