// The ownership exceptions of the direct-write audit (`audit-direct-writes.ts`),
// and the pure checks of them that its tests run without a scan.

export type Category =
  | "frame_commit"
  | "interactive_terminal_owner"
  | "initialization_teardown"
  | "crash_recovery"
  | "terminal_probe"
  | "noninteractive_output"
  | "acp_protocol_transport"
  | "subprocess_protocol_transport"
  | "tests";

export type AllowRule = {
  path: string;
  functionName: RegExp;
  /** The names a rule lists as plain names, such as `(?:a|b)` or `x(?:a|b)y`, or null (`ruleNames`). */
  names: string[] | null;
  primitive: RegExp;
  category: Category;
  reason: string;
};

export const allowlist: AllowRule[] = [
  rule("src/ui/transcript/io.zig", "writeFrameBytes", /stdio_write/, "frame_commit", "normal interactive frame delivery"),
  rule("src/ui/transcript/runtime.zig", "<top-level>", /stdio_acquisition/, "interactive_terminal_owner", "stored interactive stdout handle"),
  rule("src/ui/shell_runtime.zig", "enableThemeNotifications", /stdio_(?:acquisition|write)/, "initialization_teardown", "terminal theme notification control"),
  rule("src/ui/shell_runtime.zig", "enableBracketedPaste", /stdio_(?:acquisition|write)/, "initialization_teardown", "terminal bracketed paste control"),
  rule("src/ui/shell_runtime.zig", "disablePasteEvents", /stdio_(?:acquisition|write)/, "initialization_teardown", "terminal paste events session disable"),
  rule("src/core/app/app_lifecycle.zig", "abnormalExitHandlerWithRestore", /(?:fixed_descriptor|raw_fd_write)/, "crash_recovery", "async-signal-safe terminal restoration"),
  rule("src/core/app/app_lifecycle.zig", "writeExitScreen", /fixed_fd_write/, "crash_recovery", "restore the terminal and write the final lines when a signal or deadline cuts the exit"),
  rule("src/core/app/app_lifecycle.zig", "exitCutFinish", /^fixed_fd_write$/, "crash_recovery", "restart failure on stderr after the shutdown deadline and terminal restore"),
  rule("src/core/hosts/wasm_panic.zig", "panicToStderr", /debug_print/, "crash_recovery", "WASM panic message before trap"),
  rule("src/ui/shell_runtime.zig", "ensureInteractive", /fixed_descriptor/, "terminal_probe", "TTY capability probe"),
  rule("src/ui/shell_runtime.zig", "(?:query|requestResize)CursorPosition", /stdio_(?:acquisition|write)/, "terminal_probe", "cursor-position query"),
  rule("src/ui/shell_runtime.zig", "askLaunchCursor", /stdio_(?:acquisition|write)/, "terminal_probe", "launch cursor-position query before the shell has a writer"),
  rule("src/ui/shell_runtime.zig", "(?:requestThemeColorScheme|requestThemeResponseFence|requestThemeBackground)", /stdio_(?:acquisition|write)/, "terminal_probe", "terminal theme query"),
  rule("src/ui/shell_runtime.zig", "requestClipboardImage", /stdio_(?:acquisition|write)/, "terminal_probe", "terminal clipboard image request"),
  rule("src/ui/shell_runtime.zig", "requestImageSupport", /stdio_(?:acquisition|write)/, "terminal_probe", "terminal image support query"),
  rule("src/ui/shell_runtime.zig", "requestClipboardPasteRead", /stdio_(?:acquisition|write)/, "terminal_probe", "terminal clipboard paste-event read request"),
  rule("src/ui/terminal/theme_detection.zig", "queryTerminalBackground", /stdio_(?:acquisition|write)/, "terminal_probe", "terminal background query"),
  rule("src/ui/ask_presentation.zig", "init", /fixed_descriptor/, "terminal_probe", "ask stdout geometry probe"),
  rule("src/ui/ask_presentation.zig", "init", /stdio_acquisition/, "interactive_terminal_owner", "stored ask presenter stdout handle"),
  rule("src/ui/ask_presentation.zig", "giveBackTerminal", /fixed_fd_write/, "crash_recovery", "async-signal-safe ask terminal give-back on a close signal or a suspend"),
  rule("src/ui/ask_presentation.zig", "(?:initBare|initConfigured|publishColors|publishEnd|restoreTerminal)", /fixed_descriptor/, "initialization_teardown", "ask presenter arms and disarms the signal give-back only when its stdout is fd 1"),
  rule("src/ui/ask_presentation.zig", "settleOpenPasteAtExitOn", /fixed_descriptor/, "initialization_teardown", "ask exit reads a paste or a line it read part of to its end, and says what it waits for on its terminal, before the shell gets the terminal"),
  rule("src/ui/ask_presentation.zig", "readPromptPasteToEnd", /fixed_descriptor/, "initialization_teardown", "a [y/N] prompt outside fx ask reads a paste or a line it read part of to its end, and says what it waits for on its terminal, before the shell gets the terminal"),
  rule("src/acp/jsonrpc.zig", ".+", /stdio_(?:acquisition|write)/, "acp_protocol_transport", "ACP JSON-RPC transport"),
  rule("src/acp/prompt.zig", "sendStartupNotes", /^stdio_acquisition_write$/, "noninteractive_output", "ACP stderr fallback for startup warning notices when the client lacks session.notices, keeping stdout JSON-RPC framed"),
  rule("src/core/execution/command_runner.zig", "(?:runForegroundSessionBootstrap|writeForegroundSessionReplaceFailure)", /stdio_acquisition_write/, "subprocess_protocol_transport", "foreground command bootstrap protocol"),
  rule("src/core/terminal/native_session.zig", "(?:acceptMarker|runLauncher)", /fixed_descriptor/, "subprocess_protocol_transport", "private native launcher PTY and control descriptors"),
  rule("src/core/shared/darwin_process_spawn.zig", "process_spawn_inheriting_fd", /fixed_descriptor/, "subprocess_protocol_transport", "child stdio and witness file-action mapping"),
  rule("src/core/mcp_host/owner.zig", "serveInternal", /fixed_descriptor/, "subprocess_protocol_transport", "detached MCP owner ready byte on its spawn pipe"),
  rule("src/core/upgrade/upgrade_helpers.zig", "runCheckMode", /^stdio_acquisition_write$/, "subprocess_protocol_transport", "isolated background upgrade-check child writes the validated release payload to its stdout pipe before exiting"),
  rule("src/core/app/app_entry_runtime.zig", "(?:writeRealStdout|writeRealStderr)", /stdio_acquisition_write/, "noninteractive_output", "post-terminal handoff or failure output"),
  rule("src/core/runner/runner_main.zig", "runBuiltin", /stdio_acquisition/, "noninteractive_output", "built-in runner output: its stdout and stderr are pipes the calling fx reads"),
  rule("src/core/upgrade/upgrade_runtime.zig", "progressWait", /stdio_(?:acquisition|write)/, "noninteractive_output", "upgrade progress output"),
  rule("src/core/cli/cli_ask.zig", "(?:writeRealStdout|writeRealStderr)", /(?:stdio_acquisition_write|fixed_descriptor)/, "noninteractive_output", "workflow CLI output"),
  rule("src/core/cli/cli_ask.zig", "realStdoutIsTty", /stdio_acquisition/, "terminal_probe", "ask presentation TTY capability probe"),
  rule("src/core/cli/cli_ask.zig", "realStderrIsTty", /stdio_acquisition/, "terminal_probe", "notification fallback TTY capability probe"),
  rule("src/core/cli/cli_ask.zig", "realStdoutHungUp", /fixed_descriptor/, "terminal_probe", "fx ask hang-up probe of stdout before it writes an HTTP error line"),
  rule("src/core/cli/decision_line.zig", "pasteModeTerminal", /(?:stdio_acquisition|fixed_descriptor)/, "terminal_probe", "finds the terminal that gets bracketed paste mode while fx reads a decision line: fx ask's whole run, or one [y/N] prompt"),
  rule("src/core/mcp_host/mcp_call_client.zig", "stdoutIsTerminal", /stdio_acquisition/, "terminal_probe", "fx mcp call result summary TTY probe"),
  rule("src/core/cli/cli_replay.zig", "(?:writeStdout|writeStderr)", /(?:stdio_acquisition_write|fixed_descriptor)/, "noninteractive_output", "replay process output"),
  rule("src/core/cli/cli_surface.zig", "(?:writeRealStdout|writeRealStderr|writeFdAll)", /(?:stdio_acquisition_write|fixed_fd_write|raw_fd_write|delegated_fd_write|fixed_descriptor)/, "noninteractive_output", "top-level CLI output"),
  rule("src/core/cli/cli_surface.zig", "(?:setupTerminalAvailableDefault|enable)", /fixed_descriptor/, "terminal_probe", "masked setup prompt TTY and raw-mode setup"),
  rule("src/core/cli/cli_surface.zig", "stderrIsTerminal", /stdio_acquisition/, "terminal_probe", "fx doctor wait notice TTY probe"),
  rule("src/core/cli/cli_surface.zig", "failIfLoginTerminalHungUp", /fixed_descriptor/, "terminal_probe", "fx login hang-up probe of stdin and stdout before it sends kept sign-outs"),
  rule("src/core/cli/cli_surface.zig", "sawHangUp", /fixed_descriptor/, "terminal_probe", "fx login, fx logout, fx provider, fx models, fx teams, fx credits, fx usage, fx slack, fx mcp, and fx doctor hang-up probe of stdout before, while, and right after a request waits"),
  rule("src/core/auth/login_flow.zig", "(?:canUseInteractiveTeamPicker|enable)", /fixed_descriptor/, "terminal_probe", "auth login team-picker TTY probe"),
  rule("src/core/auth/login_flow.zig", "handle", /^fixed_fd_write$/, "crash_recovery", "async-signal-safe terminal restore outside the frame when a close signal ends the standalone login picker"),
  rule("src/core/auth/login_flow.zig", "writeStdout", /(?:stdio_acquisition_write|fixed_descriptor)/, "noninteractive_output", "CLI auth login output"),
  rule("src/core/auth/chatgpt_oauth.zig", "writeStdout", /(?:stdio_acquisition_write|fixed_descriptor)/, "noninteractive_output", "Codex CLI login output"),
  rule("src/core/auth/grok_oauth.zig", "writeStdout", /(?:stdio_acquisition_write|fixed_descriptor)/, "noninteractive_output", "Grok CLI login output"),
  rule("src/core/auth/google_oauth.zig", "writeStdout", /(?:stdio_acquisition_write|fixed_descriptor)/, "noninteractive_output", "Google CLI login output"),
  rule("src/core/auth/login_flow.zig", "(?:realTerminalHungUp|runLogin)", /fixed_descriptor/, "terminal_probe", "gateway login hang-up probe of stdin and stdout, at the start of the sign-in and in its wait"),
  rule("src/core/auth/login_flow.zig", "selectTeam", /fixed_descriptor/, "terminal_probe", "team choice hang-up probe of stdin and stdout"),
  rule("src/core/auth/login_flow.zig", "runTeams", /fixed_descriptor/, "terminal_probe", "fx teams hang-up probe of stdout between its steps"),
  rule("src/core/cli/doctor_probes.zig", "stoppingBeforeStart", /fixed_descriptor/, "terminal_probe", "fx doctor hang-up probe of stdout before each check starts"),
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
  rule("src/core/flight_recorder/lab.zig", ".+", /stdio_acquisition_write/, "noninteractive_output", "flight-recorder-lab test program output"),
  rule("src/core/flight_recorder/lab_script.zig", ".+", /(?:stdio_acquisition|stdio_acquisition_write|debug_print)/, "noninteractive_output", "flight-recorder-lab test program output"),
  rule("src/ci_test_runner.zig", "(?:main|log)", /debug_print/, "noninteractive_output", "cross-compiled CI unit test runner output (test-only binary, not linked into fx)"),
  rule("src/coverage_test_runner.zig", "(?:main|log)", /debug_print/, "noninteractive_output", "nightly fuzz coverage test runner output (test-only binary, not linked into fx)"),
  rule("src/core/indexer/scan.zig", "expectEntries", /debug_print/, "tests", "test diagnostics"),
  rule("src/core/mcp_host/owner_client.zig", "(?:expectStormWaitEnded|expectEndedBy)", /debug_print/, "tests", "test diagnostics"),
  rule("src/core/cli/decision_exit_fuzz.zig", "(?:printCase|checkInput)", /debug_print/, "tests", "test diagnostics"),
  rule("src/ui/render_engine/transcript_blocks.zig", "(?:expectToolStatusRowCells|expectRowsDrawAsMeasured|expectOnlyTableEscapes|noticeLastCells|expectPlainContinuationIndent)", /debug_print/, "tests", "test diagnostics"),
  rule("src/ui/render_engine/transcript_blocks.zig", "fuzzSgrEndsStyles", /debug_print/, "tests", "test diagnostics: names the fuzzed bytes and the SGR built from them, called only from a fuzz test"),
  rule("src/ui/render_engine/assistant_wrap.zig", "(?:expectPrefixOfFullWrap|expectTabRunSkipKeepsWraps|expectOpenDrawsClosedRows|expectProseWrapRules|expectTabRunSkipKeepsProseWraps|expectRetentionMapFindsLetters|expectRowsDrawAsTheirText)", /debug_print/, "tests", "test diagnostics: name the wrap, its text, and the rows that differ, called only from test blocks"),
  rule("src/ui/transcript/runtime.zig", "expectResetGetsNoAppendBase", /debug_print/, "tests", "test diagnostics: names the reset case that failed, called only from test blocks"),
  rule("src/ui/ask_presentation.zig", "expectNoStyleOpens", /debug_print/, "tests", "test diagnostics: names the style or link a neutral fx ask wrote, called only from test blocks"),
  rule("src/core/shell_command/safe_git.zig", "(?:plainOutput|ready|expectOk|expectFacts)", /debug_print/, "tests", "test diagnostics"),
  rule("src/core/workspace/capture_store.zig", "(?:gitEnv|expectRestores|printOutcome|expectExcluded)", /debug_print/, "tests", "test diagnostics"),
  rule("src/core/session/session_adapter.zig", "expectLines", /debug_print/, "tests", "test diagnostics"),
  rule("src/core/session/session_sink.zig", "visit", /debug_print/, "tests", "test diagnostics: a boundary test names each source line that goes past the sink, called only from test blocks"),
  rule("src/core/terminal/client.zig", "expectExitEndsLateChild", /debug_print/, "tests", "test diagnostics: the late-child exit tests name the check that failed, called only from test blocks"),
  rule("src/acp/server.zig", "(?:reply|expectErrorReply|expectResultReply|expectStopReason|expectNoHeldReadWaitedOut)", /debug_print/, "tests", "test diagnostics: the held keychain fixture's methods print the reply that a check did not expect, called only from test blocks"),
  rule("src/acp/acp_decode_fuzz.zig", "fuzzAcpDecode", /debug_print/, "tests", "test diagnostics: names the fuzzed JSON text, the message type and what it wrote, called only from a fuzz test"),
  rule("src/core/workspace/turn_capture.zig", "runGit", /debug_print/, "tests", "test diagnostics"),
  rule("src/core/app/trace_report.zig", "(?:parse|nth|fieldProblem|expectStartsWith|expectEndsWith|expectNotIn)", /debug_print/, "tests", "test diagnostics"),
  rule("src/core/shared/self_exe.zig", "requireInstalledForTest", /debug_print/, "tests", "test diagnostics: the build message runs only in test builds"),
  rule("src/main.zig", "expectSignInPickerClosesFooterPanel", /debug_print/, "tests", "test diagnostics: names the panel and opener that failed, called only from test blocks"),
  rule("src/core/auth/google_oauth.zig", "waitSignInTransition", /debug_print/, "tests", "test diagnostics: a test helper names its timeout, called only from test blocks"),
  rule("src/core/auth/command_helper.zig", "(?:expectHelperTrace|runCase)", /debug_print/, "tests", "test diagnostics: prints the helper probe output and trace slice when a test assertion fails, called only from test blocks"),
  rule("src/core/runner/vercel/stream.zig", "(?:checkConnect|expectOpenJobsDone|setupStep|expectEndedAtTotal)", /debug_print/, "tests", "test diagnostics: a V11 line prints only when a check or setup step fails"),
  rule("src/tools/shell/shell.zig", "(?:traceLineWith|decodeOrFail|expectSuccessText|startSteeredTty|expectState|caseFailsAfterStart|expectInvalidNulDecode)", /debug_print/, "tests", "test diagnostics: test helpers and test fixture methods, called only from test blocks"),
  rule("src/tools/web/url_policy.zig", "(?:expectReaderMatchesFetch|expectReaderLaws)", /debug_print/, "tests", "test diagnostics: names the URL that the reader and normalize disagree on, or that breaks a display law, called only from test blocks"),
  rule("src/core/subagent/managed_owner.zig", "waitRanOut", /debug_print/, "tests", "test diagnostics: a test wait names the state that no signal reported"),
  rule("src/core/subagent/tool_host.zig", "(?:waitForRuns|startBlocked|finish|waitInSettleGap|expectEndedWithoutReport|heldRunFailed|reportReleaseBroken|holdForTest|waitRanOut|waitUntilQuiet|countHookWait|expectAnswerHas|print|runAccountCell)", /debug_print/, "tests", "test diagnostics"),
  rule("src/protocol/spec/schemas.zig", "(?:parseSpecFile|checkRefs|expectMetaObjectKeys|printTableFailure|tableValues|requireField|requireStringField|checkBacktickedNames)", /debug_print/, "tests", "test diagnostics"),
  rule("src/ui/transcript/tool_group_projection.zig", "(?:expectNoRawMcpEscapesForTest|expectShortWithinBudget|checkSubagentStoryRows)", /debug_print/, "tests", "test diagnostics"),
  rule("src/fuzz_seed.zig", "(?:expectSavedSlices|expectSavedSlicesWithin|expectEqualEscaped|expectSeedsReadWhole)", /debug_print/, "tests", "test diagnostics: names the saved fuzz input that has no length in front, or one past its buffer, or a seed with bytes left unread, or prints both sides of a mismatch escaped"),
  rule("src/core/session_manager/testing_corpus.zig", "expectSavedSlicesWithin", /debug_print/, "tests", "test diagnostics: names the session manager's saved fuzz input that has no length in front, or one past its buffer"),
  rule("src/core/config/config_runtime.zig", "expectSettingForTest", /debug_print/, "tests", "test diagnostics"),
  rule("src/core/mcp/features/tools.zig", "expectRepair", /debug_print/, "tests", "test diagnostics"),
  rule("src/core/mcp/tool_result.zig", "(?:expect_peak_at_most|expectCause)", /debug_print/, "tests", "test diagnostics"),
  rule("src/core/mcp_host/config_file.zig", "fuzzAddReaderAgree", /debug_print/, "tests", "test diagnostics: names the fuzzed add that the loader disagrees on, called only from a fuzz test"),
  rule("src/core/mcp_host/model.zig", "expectPeakAtMost", /debug_print/, "tests", "test diagnostics"),
  rule("src/core/session_manager/api.zig", "expectWaitEndsAtBudget", /debug_print/, "tests", "test diagnostics: a helper of the test-only api_tests struct"),
  rule("src/core/tooling/tool_presentation.zig", "checkStreamedArguments", /debug_print/, "tests", "test diagnostics: names the fuzzed arguments, called only from a fuzz test"),
  rule("src/tools/capabilities/toolbox.zig", "expectScratchStaysOutOfTurn", /debug_print/, "tests", "test diagnostics"),
  rule("src/ui/assistant/pacer.zig", "(?:fuzzSgrState|expectOpensRestoreSgrState|expectPacedSpanRetints|expectSameCells|expectSameCellsOnRows|expectRestoreDrawsRetint)", /debug_print/, "tests", "test diagnostics: names the fuzzed SGR text, the restore bytes, or the first cell that differs, called only from test blocks"),
  rule("src/core/agent/presentation/block_render.zig", "(?:expectSameCellsOnRows|expectSameStylesInEveryThemeWithNotes)", /debug_print/, "tests", "test diagnostics: names the first cell, the words, or the themes that differ, called only from test blocks"),
  rule("src/ui/render_engine/transcript_blocks.zig", "expectNoticeLinksAtoF", /debug_print/, "tests", "test diagnostics: names the rendered notice rows, called only from test blocks"),
  rule("src/core/execution/command_runner.zig", "expectDrainStopReasonForTest", /debug_print/, "tests", "test diagnostics: shows the trace that holds no drain stop of the expected reason, called only from test blocks"),
  rule("src/core/tooling/command_output_content.zig", "expectPresentationSafe", /debug_print/, "tests", "test diagnostics: names the record that holds a control byte, called only from test blocks"),
  rule("src/core/shared/testing_timeout.zig", "doubleUntilStarted", /debug_print/, "tests", "test diagnostics: names the last timeout a timeout test tried, called only from test blocks"),
  rule("src/core/agent/runtime/tests/authority_check_fuzz.zig", "(?:auditStep|printInput|providerResolve|providerMode|failDenied|runCase|probeFreedAuthority)", /debug_print/, "tests", "test diagnostics: names the fuzzed input and the authority check that failed, called only from a fuzz test"),
  rule("src/core/agent/runtime/tests/authority_lifetime.zig", "checkLive", /debug_print/, "tests", "test diagnostics: names the call whose authority fields are wrong, called only from test blocks"),
  rule("src/core/agent/runtime/tests/decision_matrix.zig", "(?:runLabeled|runConfig)", /debug_print/, "tests", "test diagnostics: names the setup and the permission decision that differ, called only from test blocks"),
  rule("src/core/agent/runtime/tests/tool_flow.zig", "(?:expectSentinelsHeldInStep|expectNoSentinelFromEarlierStep|expectBackingFreedBeforeNextStep|request)", /debug_print/, "tests", "test diagnostics: names the step that still holds, or already freed, authority copies, called only from test blocks"),
  rule("src/core/shared/darwin_process_spawn.zig", "expect_spawn_bad_path_name", /debug_print/, "tests", "test diagnostics: names the NUL spawn case that spawned or returned an unexpected error, called only from test blocks"),
  rule("src/core/execution/managed_execution.zig", "expectSeq", /debug_print/, "tests", "test diagnostics: prints the missing trace marker and trace log when a lifecycle trace assertion fails, called only from test blocks"),
  rule("src/builtins/skills.zig", "dumpRecent", /debug_print/, "tests", "test diagnostics: prints the recent clone-temp-dir trace when a test assertion fails, called only from test blocks"),
];

/**
 * The names a rule's function pattern lists as plain names, each once, or null
 * for a pattern that is not such a list. A list may share a prefix or a
 * suffix: `(?:query|requestResize)CursorPosition` lists `queryCursorPosition`
 * and `requestResizeCursorPosition`.
 */
export function ruleNames(functionName: string): string[] | null {
  const list = /^([A-Za-z0-9_]*)\(\?:([A-Za-z0-9_]+(?:\|[A-Za-z0-9_]+)+)\)([A-Za-z0-9_]*)$/.exec(functionName);
  if (!list) return null;
  const [, prefix, alternatives, suffix] = list;
  return [...new Set(alternatives!.split("|").map((name) => `${prefix}${name}${suffix}`))];
}

function rule(
  path: string,
  functionName: string,
  primitive: RegExp,
  category: Category,
  reason: string,
): AllowRule {
  // A pattern names whole primitives, as it names whole functions:
  // `stdio_write` never takes `buffered_stdio_write`.
  return {
    path,
    functionName: new RegExp(`^${functionName}$`),
    names: ruleNames(functionName),
    primitive: new RegExp(`^(?:${primitive.source})$`),
    category,
    reason,
  };
}

/**
 * The rules that classified no site, and the listed names of the other rules
 * that classified none. A rule with no site is reported whole, not name by
 * name.
 */
export function unusedRuleFindings(
  rules: readonly AllowRule[],
  usedRules: ReadonlySet<AllowRule>,
  usedNames: ReadonlyMap<AllowRule, ReadonlySet<string>>,
): { rules: AllowRule[]; names: { entry: AllowRule; name: string }[] } {
  return {
    rules: rules.filter((entry) => !usedRules.has(entry)),
    names: rules.flatMap((entry) =>
      usedRules.has(entry) ? (entry.names ?? []).filter((name) => !usedNames.get(entry)?.has(name)).map((name) => ({ entry, name })) : []
    ),
  };
}
