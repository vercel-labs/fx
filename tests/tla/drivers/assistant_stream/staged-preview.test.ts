// Code-to-spec driver for held response-language checks against
// StagedPreview.tla / StagedPreviewTrace.tla.
//
// Runs the built fx in tmux against a held fake Gateway across four scenarios:
//   (a) accept past 4 KiB at 155x79: undecided fenced code block stays off screen
//       while Generating + token progress show, then all 45x105 lines + trailing
//       prose commit once with zero truncation on accept
//   (b) language-mismatch rejection past 4 KiB: held CJK text is NEVER drawn on
//       screen (UI-3.6), then the clean English retry commits once
//   (c) double-Esc cancellation of eligible/undecided held text past 4 KiB at
//       155x79: held text stays off screen while streaming, then commits once
//       before Cancelled and leaves zero stale state
//   (d) double-Esc cancellation of wrong-language held CJK text past 4 KiB:
//       rejected text never appears before or after Cancelled
// and validates each observed runtime trace with TLC, plus self-checks proving
// TLC rejects preview-while-staging, trimmed accepted lines, and leaked rejection.
import { describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { artifacts, binary, targetHelpers } from "../lib/context";
import { TLA_ROOT, runTlc, writeJson } from "../lib/tlc";

const TIMEOUT_MS = 30_000;

type TraceEvent =
  | { type: "receive_line" }
  | { type: "receive_open" }
  | { type: "accept" }
  | { type: "reject" }
  | { type: "retry" }
  | { type: "cancel" }
  | { type: "cancel_rejected" }
  | { type: "check_visible"; lines: number; open: number; rejectedLeaked: number };

function toTlaSeq(events: TraceEvent[]): string {
  const items = events.map((ev) => {
    if (ev.type === "check_visible") {
      return `[type |-> "check_visible", lines |-> ${ev.lines}, open |-> ${ev.open}, rejectedLeaked |-> ${ev.rejectedLeaked}]`;
    }
    return `[type |-> "${ev.type}"]`;
  });
  return `<<\n  ${items.join(",\n  ")}\n>>`;
}

async function checkTraceWithTlc(name: string, events: TraceEvent[], maxLines: number) {
  const specDir = mkdtempSync(join(tmpdir(), `fx-staged-trace-${name}-`));
  try {
    writeFileSync(join(specDir, "StagedPreview.tla"), readFileSync(join(TLA_ROOT, "assistant_stream", "StagedPreview.tla"), "utf8"));
    writeFileSync(join(specDir, "StagedPreviewTrace.tla"), readFileSync(join(TLA_ROOT, "assistant_stream", "StagedPreviewTrace.tla"), "utf8"));
    writeFileSync(
      join(specDir, "StagedPreviewTraceObserved.tla"),
      [
        "------------------- MODULE StagedPreviewTraceObserved -------------------",
        "EXTENDS Naturals, Sequences",
        `Observed == ${toTlaSeq(events)}`,
        "=========================================================================",
        "",
      ].join("\n"),
    );
    writeFileSync(
      join(specDir, "StagedPreviewTrace.cfg"),
      [
        "SPECIFICATION TraceSpec",
        "CONSTANTS",
        '    Variant = "design"',
        `    MaxLines = ${maxLines}`,
        "    Threshold = 2",
        "    MaxAttempts = 2",
        "INVARIANTS",
        "    TypeOK",
        "    UnacceptedNeverShown",
        "    StagedNeverInHistory",
        "    NoRejectedCommit",
        "    NoStalePrefixAcrossRetry",
        "    AcceptMatchesAuthoritative",
        "    CancelRetainsOnceNoStale",
        "    TraceMatchesRuntime",
        "    NotAllMatched",
        "",
      ].join("\n"),
    );
    return await runTlc(
      join(artifacts, `tlc-staged-${name}`),
      "StagedPreviewTrace",
      "StagedPreviewTrace.cfg",
      ["StagedPreview.tla", "StagedPreviewTrace.tla", "StagedPreviewTraceObserved.tla", "StagedPreviewTrace.cfg"],
      specDir,
    );
  } finally {
    rmSync(specDir, { recursive: true, force: true });
  }
}

async function launchTui(
  name: string,
  responses: any[],
  size: { width: number; height: number },
) {
  const { startFakeGateway, FAKE_GATEWAY_MODEL, TmuxSession } = await targetHelpers();
  const root = realpathSync(mkdtempSync(join(tmpdir(), `fx-staged-driver-${name}-`)));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const stderrPath = join(root, "stderr.log");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ auto_upgrade: false }));
  writeFileSync(stderrPath, "");

  const gateway = startFakeGateway(responses);
  const session = await TmuxSession.create({
    isolated: true,
    cmd: binary,
    cwd: workspace,
    width: size.width,
    height: size.height,
    minimumHistoryLines: 200,
    stderrPath,
    env: {
      HOME: home,
      AI_GATEWAY_API_KEY: "fake-staged-driver-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_AUTO_UPGRADE: "0",
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_PERMISSION_MODE: "ask",
      FX_SOUND: "0",
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      NO_COLOR: "1",
    },
  });
  await session.waitForComposer(TIMEOUT_MS);
  return { root, home, stderrPath, gateway, session };
}

async function waitForRequests(gateway: { requests: unknown[] }, count: number) {
  const deadline = Date.now() + TIMEOUT_MS;
  while (Date.now() < deadline) {
    if (gateway.requests.length >= count) return;
    await Bun.sleep(20);
  }
  throw new Error(`timed out waiting for ${count} gateway request(s), saw ${gateway.requests.length}`);
}

// Wait deterministically until fx has received and accounted for >4 KiB of
// streamed chunks in onStreamContentChunk (token counter reaches ≥1.0k).
function waitForHeldGeneratingPast4K(session: { waitForPane: (pred: (p: string) => boolean, ms: number) => Promise<string> }) {
  return session.waitForPane((pane) => pane.includes("Generating") && /↓[1-9]\.\dk/.test(pane), TIMEOUT_MS);
}

describe("StagedPreview runtime trace against StagedPreview.tla", () => {
  test("accept past 4 KiB at 155x79 withholds undecided code block while Generating and commits all 45x105 lines once", async () => {
    const { heldFakeGatewayFinalText } = await targetHelpers();
    const held = heldFakeGatewayFinalText();
    const ctx = await launchTui("accept", [() => held.response], { width: 155, height: 79 });
    try {
      await ctx.session.sendText("The lockfile is broken again. Say what you will inspect next.");
      await waitForRequests(ctx.gateway, 1);

      let sentBytes = 0;
      const send = (chunk: string) => {
        sentBytes += Buffer.byteLength(chunk);
        held.send(chunk);
      };
      send("```txt\n");
      const filler = "1234567890 ".repeat(8) + "12345678";
      for (let i = 1; i <= 45; i++) {
        send(`vis-${String(i).padStart(3, "0")} ${filler}\n`);
      }
      send("```\n");
      expect(sentBytes).toBeGreaterThan(4096);
      send("STAGED_ACCEPT_OPEN");

      const heldPane = await waitForHeldGeneratingPast4K(ctx.session);
      let visibleLines = 0;
      for (let i = 1; i <= 45; i++) {
        if (heldPane.includes(`vis-${String(i).padStart(3, "0")}`)) visibleLines += 1;
      }
      const openVisible = heldPane.includes("STAGED_ACCEPT_OPEN") ? 1 : 0;
      expect(visibleLines).toBe(0);
      expect(openVisible).toBe(0);

      held.release(" DONE_STAGED_ACCEPT.");
      await ctx.session.waitForReplyAndTurnEnd("DONE_STAGED_ACCEPT.", TIMEOUT_MS);
      await ctx.session.waitForComposer(TIMEOUT_MS);

      const scrollback = await ctx.session.captureFullScrollback();
      let committedLines = 0;
      for (let i = 1; i <= 45; i++) {
        if (scrollback.split(`vis-${String(i).padStart(3, "0")}`).length - 1 === 1) committedLines += 1;
      }
      expect(committedLines).toBe(45);
      expect(scrollback.split("STAGED_ACCEPT_OPEN").length - 1).toBe(1);
      expect(existsSync(ctx.stderrPath) ? readFileSync(ctx.stderrPath, "utf8") : "").toBe("");

      const abstractHeldLines = visibleLines === 0 ? 0 : Math.min(3, visibleLines);
      const abstractCommittedLines = committedLines === 45 ? 3 : Math.min(2, committedLines);
      const trace: TraceEvent[] = [
        { type: "receive_line" },
        { type: "receive_line" },
        { type: "receive_line" },
        { type: "receive_open" },
        { type: "check_visible", lines: abstractHeldLines, open: openVisible, rejectedLeaked: 0 },
        { type: "accept" },
        { type: "check_visible", lines: abstractCommittedLines, open: 0, rejectedLeaked: 0 },
      ];
      const tlc = await checkTraceWithTlc("accept", trace, 3);
      writeJson(join(artifacts, "staged-accept.json"), { visibleLines, committedLines, violated: tlc.violated });
      expect(tlc.violated).toBe("NotAllMatched");
    } finally {
      held.dispose();
      await ctx.session.kill();
      ctx.gateway.stop();
      rmSync(ctx.root, { recursive: true, force: true });
    }
  }, TIMEOUT_MS * 2);

  test("language-mismatch rejection past 4 KiB never draws held CJK text and retries cleanly", async () => {
    const { heldFakeGatewayFinalText, fakeGatewayFinalText } = await targetHelpers();
    const held = heldFakeGatewayFinalText();
    const retryLine1 = "RETRY_LINE_ONE_CLEAN.";
    const retryLine2 = "RETRY_LINE_TWO_CLEAN.";
    const ctx = await launchTui(
      "retry",
      [() => held.response, fakeGatewayFinalText(`${retryLine1}\n${retryLine2}`)],
      { width: 120, height: 36 },
    );
    try {
      await ctx.session.sendText("The lockfile is broken again. Say what you will inspect next.");
      await waitForRequests(ctx.gateway, 1);

      let sentBytes = 0;
      for (let i = 1; i <= 85; i++) {
        const line = `第${String(i).padStart(3, "0")}行：我会先检查锁文件和依赖清单配置。\n`;
        sentBytes += Buffer.byteLength(line);
        held.send(line);
      }
      expect(sentBytes).toBeGreaterThan(4096);
      held.send("末尾待检行继续检查锁文件。\n");

      const heldPane = await waitForHeldGeneratingPast4K(ctx.session);
      const heldTailVisible =
        (heldPane.includes("末尾待检行继续检查锁文件") ? 1 : 0) +
        (heldPane.includes("第001行") ? 1 : 0) +
        (heldPane.includes("第085行") ? 1 : 0);
      expect(heldTailVisible).toBe(0);

      held.release("");
      await ctx.session.waitForReplyAndTurnEnd(retryLine2, TIMEOUT_MS);
      await ctx.session.waitForComposer(TIMEOUT_MS);

      expect(ctx.gateway.requests).toHaveLength(2);
      const scrollback = await ctx.session.captureFullScrollback();
      const rejectedLeaked =
        (scrollback.includes("末尾待检行继续检查锁文件") ? 1 : 0) +
        (scrollback.includes("第001行") ? 1 : 0);
      const retryCommitted =
        (scrollback.split(retryLine1).length - 1 === 1 ? 1 : 0) +
        (scrollback.split(retryLine2).length - 1 === 1 ? 1 : 0);
      expect(rejectedLeaked).toBe(0);
      expect(retryCommitted).toBe(2);
      expect(existsSync(ctx.stderrPath) ? readFileSync(ctx.stderrPath, "utf8") : "").toBe("");

      const trace: TraceEvent[] = [
        { type: "receive_line" },
        { type: "receive_line" },
        { type: "receive_line" },
        { type: "check_visible", lines: heldTailVisible, open: 0, rejectedLeaked: 0 },
        { type: "reject" },
        { type: "retry" },
        { type: "receive_line" },
        { type: "receive_line" },
        { type: "accept" },
        { type: "check_visible", lines: retryCommitted, open: 0, rejectedLeaked },
      ];
      const tlc = await checkTraceWithTlc("retry", trace, 3);
      writeJson(join(artifacts, "staged-retry.json"), { heldTailVisible, retryCommitted, rejectedLeaked, violated: tlc.violated });
      expect(tlc.violated).toBe("NotAllMatched");
    } finally {
      held.dispose();
      await ctx.session.kill();
      ctx.gateway.stop();
      rmSync(ctx.root, { recursive: true, force: true });
    }
  }, TIMEOUT_MS * 2);

  test("cancel past 4 KiB at 155x79 commits eligible partial rows once before Cancelled and matches TLC", async () => {
    const { heldFakeGatewayFinalText, fakeGatewayFinalText } = await targetHelpers();
    const held = heldFakeGatewayFinalText();
    const nextReply = "STAGED_DRIVER_NEXT_TURN.";
    const ctx = await launchTui(
      "cancel",
      [() => held.response, fakeGatewayFinalText(nextReply)],
      { width: 155, height: 79 },
    );
    try {
      await ctx.session.sendText("The lockfile is broken again. Say what you will inspect next.");
      await waitForRequests(ctx.gateway, 1);

      let sentBytes = 0;
      const send = (chunk: string) => {
        sentBytes += Buffer.byteLength(chunk);
        held.send(chunk);
      };
      send("```txt\n");
      const filler = "1234567890 ".repeat(8) + "12345678";
      for (let i = 1; i <= 45; i++) {
        send(`can-${String(i).padStart(3, "0")} ${filler}\n`);
      }
      send("```\n");
      expect(sentBytes).toBeGreaterThan(4096);
      send("STAGED_CANCEL_OPEN");

      const heldPane = await waitForHeldGeneratingPast4K(ctx.session);
      let visibleLines = 0;
      for (let i = 1; i <= 45; i++) {
        if (heldPane.includes(`can-${String(i).padStart(3, "0")}`)) visibleLines += 1;
      }
      const openVisible = heldPane.includes("STAGED_CANCEL_OPEN") ? 1 : 0;
      expect(visibleLines).toBe(0);
      expect(openVisible).toBe(0);

      await ctx.session.sendInterruptEscapePair(TIMEOUT_MS);
      await ctx.session.waitForText("Cancelled", TIMEOUT_MS);
      held.dispose();
      await ctx.session.waitForComposer(TIMEOUT_MS);

      await ctx.session.sendText("Say hello in one word.");
      await ctx.session.waitForReplyAndTurnEnd(nextReply, TIMEOUT_MS);
      await ctx.session.waitForComposer(TIMEOUT_MS);

      const scrollback = await ctx.session.captureFullScrollback();
      let retainedOnce = 0;
      for (let i = 1; i <= 45; i++) {
        if (scrollback.split(`can-${String(i).padStart(3, "0")}`).length - 1 === 1) retainedOnce += 1;
      }
      expect(retainedOnce).toBe(45);
      expect(scrollback.split("STAGED_CANCEL_OPEN").length - 1).toBe(1);
      expect(scrollback.indexOf("STAGED_CANCEL_OPEN")).toBeLessThan(scrollback.indexOf("Cancelled"));
      expect(scrollback.split(nextReply).length - 1).toBe(1);
      expect(existsSync(ctx.stderrPath) ? readFileSync(ctx.stderrPath, "utf8") : "").toBe("");

      const abstractRetained = retainedOnce === 45 ? 3 : Math.min(2, retainedOnce);
      const trace: TraceEvent[] = [
        { type: "receive_line" },
        { type: "receive_line" },
        { type: "receive_line" },
        { type: "receive_open" },
        { type: "check_visible", lines: visibleLines, open: openVisible, rejectedLeaked: 0 },
        { type: "cancel" },
        { type: "check_visible", lines: abstractRetained, open: 0, rejectedLeaked: 0 },
      ];
      const tlc = await checkTraceWithTlc("cancel", trace, 3);
      writeJson(join(artifacts, "staged-cancel.json"), { visibleLines, retainedOnce, violated: tlc.violated });
      expect(tlc.violated).toBe("NotAllMatched");
    } finally {
      held.dispose();
      await ctx.session.kill();
      ctx.gateway.stop();
      rmSync(ctx.root, { recursive: true, force: true });
    }
  }, TIMEOUT_MS * 2);

  test("cancel of wrong-language held CJK text past 4 KiB never shows rejected text and matches TLC", async () => {
    const { heldFakeGatewayFinalText, fakeGatewayFinalText } = await targetHelpers();
    const held = heldFakeGatewayFinalText();
    const nextReply = "NEXT_TURN_AFTER_CJK_CANCEL.";
    const ctx = await launchTui(
      "cancel-rejected",
      [() => held.response, fakeGatewayFinalText(nextReply)],
      { width: 120, height: 36 },
    );
    try {
      await ctx.session.sendText("The lockfile is broken again. Say what you will inspect next.");
      await waitForRequests(ctx.gateway, 1);

      let sentBytes = 0;
      for (let i = 1; i <= 85; i++) {
        const line = `第${String(i).padStart(3, "0")}行：我会先检查锁文件和依赖清单配置。\n`;
        sentBytes += Buffer.byteLength(line);
        held.send(line);
      }
      expect(sentBytes).toBeGreaterThan(4096);

      const heldPane = await waitForHeldGeneratingPast4K(ctx.session);
      const heldVisible = (heldPane.includes("第001行") ? 1 : 0) + (heldPane.includes("第085行") ? 1 : 0);
      expect(heldVisible).toBe(0);

      await ctx.session.sendInterruptEscapePair(TIMEOUT_MS);
      await ctx.session.waitForText("Cancelled", TIMEOUT_MS);
      held.dispose();
      await ctx.session.waitForComposer(TIMEOUT_MS);

      await ctx.session.sendText("Say hello in one word.");
      await ctx.session.waitForReplyAndTurnEnd(nextReply, TIMEOUT_MS);
      await ctx.session.waitForComposer(TIMEOUT_MS);

      const scrollback = await ctx.session.captureFullScrollback();
      const rejectedLeaked = (scrollback.includes("第001行") ? 1 : 0) + (scrollback.includes("第085行") ? 1 : 0);
      expect(rejectedLeaked).toBe(0);
      expect(scrollback.split(nextReply).length - 1).toBe(1);
      expect(existsSync(ctx.stderrPath) ? readFileSync(ctx.stderrPath, "utf8") : "").toBe("");

      const trace: TraceEvent[] = [
        { type: "receive_line" },
        { type: "receive_line" },
        { type: "receive_line" },
        { type: "check_visible", lines: heldVisible, open: 0, rejectedLeaked: 0 },
        { type: "cancel_rejected" },
        { type: "check_visible", lines: 0, open: 0, rejectedLeaked },
      ];
      const tlc = await checkTraceWithTlc("cancel-rejected", trace, 3);
      writeJson(join(artifacts, "staged-cancel-rejected.json"), { heldVisible, rejectedLeaked, violated: tlc.violated });
      expect(tlc.violated).toBe("NotAllMatched");
    } finally {
      held.dispose();
      await ctx.session.kill();
      ctx.gateway.stop();
      rmSync(ctx.root, { recursive: true, force: true });
    }
  }, TIMEOUT_MS * 2);

  test("self-check: TLC rejects preview-while-staging, trimmed accepted lines, and leaked rejected text", async () => {
    const previewTrace: TraceEvent[] = [
      { type: "receive_line" },
      { type: "check_visible", lines: 1, open: 0, rejectedLeaked: 0 },
    ];
    const previewRun = await checkTraceWithTlc("selfcheck-preview", previewTrace, 3);
    expect(previewRun.violated).toBe("TraceMatchesRuntime");

    const trimmedTrace: TraceEvent[] = [
      { type: "receive_line" },
      { type: "receive_line" },
      { type: "receive_line" },
      { type: "accept" },
      { type: "check_visible", lines: 2, open: 0, rejectedLeaked: 0 },
    ];
    const trimmedRun = await checkTraceWithTlc("selfcheck-trimmed", trimmedTrace, 3);
    expect(trimmedRun.violated).toBe("TraceMatchesRuntime");

    const leakedTrace: TraceEvent[] = [
      { type: "receive_line" },
      { type: "reject" },
      { type: "retry" },
      { type: "receive_line" },
      { type: "accept" },
      { type: "check_visible", lines: 1, open: 0, rejectedLeaked: 1 },
    ];
    const leakedRun = await checkTraceWithTlc("selfcheck-leaked", leakedTrace, 3);
    expect(leakedRun.violated).toBe("TraceMatchesRuntime");
  }, TIMEOUT_MS * 2);
});
