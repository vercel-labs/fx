// Outside behavior checks for PR 1 tool-row presentation while streaming,
// paused behind a running command, cancelled, or awaiting approval.
import { afterAll, describe, expect, test } from "bun:test";
import { chmodSync, existsSync, mkdirSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import {
  FX_BIN,
  cleanupIsolatedTestHome,
  createIsolatedTestHome,
  runFx,
} from "../evals/eval-helpers";
import {
  FAKE_GATEWAY_MODEL,
  RUNNING_ROW,
  TmuxSession,
  fakeGatewayFinalText,
  hasEmptyComposer,
  killLiveTmuxSessions,
  shellQuote,
  startDynamicFakeGateway,
  startFakeGateway,
  tmuxAvailable,
  toolRowLines,
} from "./tmux-helpers";
import {
  createHeldSseStream,
  gatewayFinishToolCalls,
  gatewayStreamedCall,
  sseData,
} from "./fixtures/tool-stream-parity";

const TIMEOUT = 20_000;
const ROWS = 30;
const TRACE_SCOPES = "sse,gateway,tool,render,agent,input";
const VIEWS = ["full", "collapsed"] as const;
type View = (typeof VIEWS)[number];

const FORBIDDEN_PENDING = [
  "Preparing",
  "preparing",
  "Queued",
  "queued",
  "Waiting to",
  "Next:",
  "tool call",
  "Tool call",
  "toolbox",
  "Toolbox",
  "Writing an edit",
] as const;

type FileSpec = string | { content: string; mode?: number };
type FakeGateway = ReturnType<typeof startFakeGateway> | ReturnType<typeof startDynamicFakeGateway>;

const createdHomes = new Set<string>();

afterAll(async () => {
  await killLiveTmuxSessions();
  for (const home of createdHomes) {
    cleanupIsolatedTestHome(home);
  }
  createdHomes.clear();
});

function makeFixture(
  collapse: boolean,
  files: Record<string, FileSpec>,
) {
  const home = createIsolatedTestHome();
  createdHomes.add(home);
  const workspace = join(home, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({
      auto_upgrade: false,
      sandbox: "none",
      collapse_tool_calls: collapse,
    }) + "\n",
  );
  for (const [rel, spec] of Object.entries(files)) {
    const full = join(workspace, rel);
    mkdirSync(dirname(full), { recursive: true });
    if (typeof spec === "string") {
      writeFileSync(full, spec);
    } else {
      writeFileSync(full, spec.content);
      if (spec.mode !== undefined) chmodSync(full, spec.mode);
    }
  }
  return {
    home,
    workspace: realpathSync(workspace),
    tracePath: join(home, "trace.log"),
    stderrPath: join(home, "stderr.log"),
  };
}

function makeEnv(
  home: string,
  tracePath: string,
  gateway: FakeGateway,
  permissionMode: "full-access" | "ask" = "full-access",
) {
  return {
    HOME: home,
    FX_SOUND: "0",
    FX_PERMISSION_MODE: permissionMode,
    FX_DISABLE_KEYCHAIN: "1",
    FX_TEST_SKIP_ONBOARDING: "1",
    FX_AUTO_UPGRADE: "0",
    AI_GATEWAY_API_KEY: "fake-rows-pr1-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_TRACE_LOG: tracePath,
    FX_TRACE_SCOPES: TRACE_SCOPES,
    NO_COLOR: "1",
  };
}

function countTrace(tracePath: string, needle: string): number {
  if (!existsSync(tracePath)) return 0;
  const text = readFileSync(tracePath, "utf8");
  let count = 0;
  let at = 0;
  while ((at = text.indexOf(needle, at)) >= 0) {
    count += 1;
    at += needle.length;
  }
  return count;
}

function foundWords(text: string, words: readonly string[]): string[] {
  return words.filter((word) => text.includes(word));
}

function expectNoForbidden(text: string, label: string, tracePath: string) {
  const hits = foundWords(text, FORBIDDEN_PENDING);
  if (hits.length > 0) {
    expect(hits, `${label}: forbidden words found (trace: ${tracePath})\n${text}`).toEqual([]);
  }
}

async function waitForSseAndSteady(
  session: TmuxSession,
  tracePath: string,
  eventType: string,
  minCount: number,
  extra: (pane: string) => boolean = () => true,
  steadyMs = 350,
): Promise<string> {
  const needle = `[sse] event type=${eventType}`;
  await session.waitForPane(() => countTrace(tracePath, needle) >= minCount, TIMEOUT);
  return await session.waitForSteadyPane(extra, TIMEOUT, steadyMs);
}

async function withTui(
  opts: {
    view: View;
    cols?: number;
    permissionMode?: "full-access" | "ask";
    files: Record<string, FileSpec>;
    gateway: FakeGateway;
    onFinally?: () => void;
  },
  run: (ctx: {
    session: TmuxSession;
    workspace: string;
    tracePath: string;
    stderrPath: string;
  }) => Promise<void>,
) {
  const fixture = makeFixture(opts.view === "collapsed", opts.files);
  let session: TmuxSession | null = null;
  let failed = false;
  try {
    session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      cwd: fixture.workspace,
      env: makeEnv(fixture.home, fixture.tracePath, opts.gateway, opts.permissionMode ?? "full-access"),
      width: opts.cols ?? 100,
      height: ROWS,
      stderrPath: fixture.stderrPath,
    });
    await session.waitForComposer(TIMEOUT);
    await run({
      session,
      workspace: fixture.workspace,
      tracePath: fixture.tracePath,
      stderrPath: fixture.stderrPath,
    });
  } catch (err) {
    failed = true;
    console.error(`withTui failed; preserved trace at ${fixture.tracePath} (stderr: ${fixture.stderrPath})`);
    throw err;
  } finally {
    if (session) {
      await session.kill();
    }
    try {
      opts.onFinally?.();
    } catch {}
    opts.gateway.stop();
    createdHomes.delete(fixture.home);
    if (!failed) {
      cleanupIsolatedTestHome(fixture.home);
    }
  }
}

function startDelta(id: string, toolName: string, delta: string): string {
  return (
    sseData({ type: "tool-input-start", id, toolName }) +
    sseData({ type: "tool-input-delta", id, delta })
  );
}

function finishCall(id: string, toolName: string, tailDelta: string, input: Record<string, unknown>): string {
  return (
    (tailDelta ? sseData({ type: "tool-input-delta", id, delta: tailDelta }) : "") +
    sseData({ type: "tool-input-end", id }) +
    sseData({ type: "tool-call", toolCallId: id, toolName, input })
  );
}

function aboveApprovalDivider(pane: string): string {
  const lines = pane.split("\n");
  const divider = lines.findIndex((line) => /^─{20,}$/.test(line.trimEnd()));
  return (divider >= 0 ? lines.slice(0, divider) : lines).join("\n");
}

function mixedBatchCalls() {
  const ttyShell = { kind: "executable", path: "/bin/bash", clean_start: true };
  return [
    { id: "g1", name: "read_file", args: { path: "a.zig" } },
    { id: "g2", name: "read_file", args: { path: "b.zig" } },
    { id: "g3", name: "shell", args: { action: "run", command: "sh gate.sh", tty: true, shell: ttyShell } },
    { id: "g4", name: "subagent", args: { action: "message", agent: "agent-2", message: "Check trace", report: "never" } },
    { id: "g5", name: "monitor", args: { action: "start", command: "echo x", label: "watch" } },
    { id: "g6", name: "write_file", args: { path: "out.txt", content: "ok\n" } },
    { id: "g7", name: "edit_file", args: { path: "a.zig", old_string: "x", new_string: "y" } },
    { id: "g8", name: "grep_files", args: { pattern: "retry" } },
    { id: "g9", name: "subagent", args: { action: "message", agent: "agent-3", message: "Check logs", report: "never" } },
    { id: "g10", name: "read_file", args: { path: "d.zig" } },
    { id: "g11", name: "shell", args: { action: "run", command: "echo hi", tty: true, shell: ttyShell } },
    { id: "g12", name: "subagent", args: { action: "wait" } },
  ];
}

const GATE_SCRIPT = [
  "#!/bin/sh",
  "printf started > gate.started",
  "i=0",
  'while [ ! -f gate.release ] && [ "$i" -lt 600 ]; do',
  "  sleep 0.05",
  "  i=$((i + 1))",
  "done",
  "",
].join("\n");

describe("T1: short_hidden_then_run", () => {
  for (const view of VIEWS) {
    test.skipIf(!tmuxAvailable())(`hides pending short calls until they run (${view})`, async () => {
      const held = createHeldSseStream();
      const req1 = Promise.withResolvers<void>();
      const gateway = startFakeGateway([
        () => {
          req1.resolve();
          return held.response;
        },
        fakeGatewayFinalText("DONE_T1"),
      ]);

      await withTui(
        {
          view,
          files: { "a.zig": "pub const needle = 1;\n" },
          gateway,
          onFinally: () => held.close(),
        },
        async ({ session, workspace, tracePath }) => {
          await session.sendText("Go.");
          await req1.promise;

          // Phase A: 7 short calls plus subagent close/stop held open before `}`, plus a write_file marker.
          held.sendRaw(
            startDelta("s1", "read_file", '{"path":"a.zig"') +
              startDelta("s2", "grep_files", '{"pattern":"needle"') +
              startDelta("s3", "glob_files", '{"pattern":"*.zig"') +
              startDelta("s4", "web_fetch", '{"url":"http://127.0.0.1:1/nope"') +
              sseData({ type: "tool-input-start", id: "s5", toolName: "web_search", providerExecuted: false }) +
              sseData({ type: "tool-input-delta", id: "s5", delta: '{"query":"alpha"' }) +
              startDelta("s6", "subagent", '{"action":"wait"') +
              startDelta("s7", "toolbox", '{"open":"') +
              startDelta("s8", "subagent", '{"action":"close","agent":"ghost"') +
              startDelta("s9", "subagent", '{"action":"stop","agent":"ghost"') +
              startDelta("m1", "write_file", '{"path":"marker.txt","content":"hi'),
          );

          const partialPane = await waitForSseAndSteady(
            session,
            tracePath,
            "tool-input-delta",
            10,
            (pane) => RUNNING_ROW.test(pane) && pane.includes("Writing marker.txt"),
          );

          // Phase B: close all short calls while still holding finish open.
          held.sendRaw(
            finishCall("s1", "read_file", "}", { path: "a.zig" }) +
              finishCall("s2", "grep_files", "}", { pattern: "needle" }) +
              finishCall("s3", "glob_files", "}", { pattern: "*.zig" }) +
              finishCall("s4", "web_fetch", "}", { url: "http://127.0.0.1:1/nope" }) +
              sseData({ type: "tool-input-delta", id: "s5", delta: "}" }) +
              sseData({ type: "tool-input-end", id: "s5" }) +
              sseData({
                type: "tool-call",
                toolCallId: "s5",
                toolName: "web_search",
                providerExecuted: false,
                input: { query: "alpha" },
              }) +
              finishCall("s6", "subagent", "}", { action: "wait" }) +
              finishCall("s7", "toolbox", 'missing-skill"}', { open: "missing-skill" }) +
              finishCall("s8", "subagent", "}", { action: "close", agent: "ghost" }) +
              finishCall("s9", "subagent", "}", { action: "stop", agent: "ghost" }),
          );

          const pendingPane = await waitForSseAndSteady(
            session,
            tracePath,
            "tool-call",
            9,
            (pane) =>
              pane.includes("Searching") &&
              (view === "collapsed" || (pane.includes("Searching alpha") && pane.includes("Writing marker.txt"))),
          );

          // Release marker and finish the turn so every call runs and settles.
          held.sendRaw(
            finishCall("m1", "write_file", '"}', { path: "marker.txt", content: "hi" }) +
              gatewayFinishToolCalls() +
              sseData("[DONE]"),
          );
          held.close();

          await session.waitForReplyAndTurnEnd("DONE_T1", TIMEOUT);
          const settledPane = await session.waitForStableComposer(TIMEOUT, 200);
          const settledScroll = await session.captureFullScrollback();

          // s1..s4, s6..s9 must stay hidden both while streaming and after tool-call.
          const hiddenAlways = ["a.zig", "needle", "*.zig", "127.0.0.1", "missing-skill", "ghost"];
          // assistant_stream.zig currently drops wire `providerExecuted: false` before
          // publishWithOrder, so web_search falls back to its built-in provider_executed = true
          // flag once tool-call arrives. Check "alpha" only during partial streaming before tool-call.
          expectNoForbidden(partialPane, `T1 ${view} partial`, tracePath);
          expect(
            foundWords(partialPane, [...hiddenAlways, "alpha"]),
            `T1 ${view} partial: short call leaked (trace: ${tracePath})\n${partialPane}`,
          ).toEqual([]);
          expect(
            toolRowLines(partialPane).filter((line) => !line.includes("Searching")),
            `T1 ${view} partial rows`,
          ).toEqual(["● Writing marker.txt"]);

          expectNoForbidden(pendingPane, `T1 ${view} pending`, tracePath);
          expect(
            foundWords(pendingPane, hiddenAlways),
            `T1 ${view} pending: short call leaked (trace: ${tracePath})\n${pendingPane}`,
          ).toEqual([]);
          expect(
            toolRowLines(pendingPane).filter((line) => !line.includes("alpha") && !line.includes("Searching")),
            `T1 ${view} pending rows`,
          ).toEqual(view === "full" ? ["└ Writing marker.txt"] : []);

          expect(existsSync(join(workspace, "marker.txt"))).toBe(true);
          expect(readFileSync(join(workspace, "marker.txt"), "utf8")).toBe("hi");
          expect(settledPane).toContain("DONE_T1");
          expectNoForbidden(settledScroll, `T1 ${view} settled`, tracePath);
          if (view === "full") {
            expect(settledScroll).toContain("Read");
            expect(settledScroll).toContain("Wrote");
          } else {
            expect(settledScroll).toMatch(/● .*(read|wrote|searched|edited|files?|calls?)/i);
            expect(settledScroll).toMatch(/\d+ (file|files|call|calls)/);
          }
        },
      );
    }, 45_000);
  }
});

describe("T2: long_body_writing_and_mixed_batch", () => {
  for (const view of VIEWS) {
    test.skipIf(!tmuxAvailable())(`streams long-body labels for write, edit, subagent, and shell (${view})`, async () => {
    const held1 = createHeldSseStream();
    const held2 = createHeldSseStream();
    const req1 = Promise.withResolvers<void>();
    const req2 = Promise.withResolvers<void>();
    let parentTurn = 0;

    const gateway = startDynamicFakeGateway((body) => {
      if (body.includes("You are the subagent")) {
        return fakeGatewayFinalText("SCOUT_OK");
      }
      parentTurn += 1;
      if (parentTurn === 1) {
        req1.resolve();
        return held1.response;
      }
      if (parentTurn === 2) {
        return fakeGatewayFinalText("DONE_T2_1");
      }
      if (parentTurn === 3) {
        req2.resolve();
        return held2.response;
      }
      return fakeGatewayFinalText("DONE_T2_2");
    });

    await withTui(
      {
        view,
        cols: 100,
        files: { "a.zig": "x\n" },
        gateway,
        onFinally: () => {
          held1.close();
          held2.close();
        },
      },
      async ({ session, tracePath }) => {
        // Turn 1: write_file, edit_file, subagent message (action before agent).
        await session.sendText("Turn one.");
        await req1.promise;

        held1.sendRaw(startDelta("w1", "write_file", '{"path":"out.txt","content":"hello'));
        const afterWrite = await waitForSseAndSteady(
          session,
          tracePath,
          "tool-input-delta",
          1,
          (pane) => pane.includes("Writing out.txt"),
        );

        held1.sendRaw(startDelta("e1", "edit_file", '{"path":"a.zig","old_string":"x","new_string":"y'));
        const afterEdit = await waitForSseAndSteady(
          session,
          tracePath,
          "tool-input-delta",
          2,
          (pane) => pane.includes("Writing edit for a.zig"),
        );

        held1.sendRaw(startDelta("sub1", "subagent", '{"action":"message"'));
        const afterSubAction = await waitForSseAndSteady(
          session,
          tracePath,
          "tool-input-delta",
          3,
          (pane) => pane.includes("Setting up a subagent"),
        );

        held1.sendRaw(sseData({ type: "tool-input-delta", id: "sub1", delta: ',"agent":"scout","message":"Check trace","report":"never"' }));
        const afterSubNamed = await waitForSseAndSteady(
          session,
          tracePath,
          "tool-input-delta",
          4,
          (pane) => pane.includes("Writing task for scout"),
        );

        held1.sendRaw(
          finishCall("w1", "write_file", '"}', { path: "out.txt", content: "hello" }) +
            finishCall("e1", "edit_file", '"}', { path: "a.zig", old_string: "x", new_string: "y" }) +
            finishCall("sub1", "subagent", "}", {
              action: "message",
              agent: "scout",
              message: "Check trace",
              report: "never",
            }) +
            gatewayFinishToolCalls() +
            sseData("[DONE]"),
        );
        held1.close();

        await session.waitForReplyAndTurnEnd("DONE_T2_1", TIMEOUT);
        await session.waitForStableComposer(TIMEOUT, 200);

        // Turn 2: existing subagent message, agent-before-action subagent, and shell.
        const deltasBeforeTurn2 = countTrace(tracePath, "[sse] event type=tool-input-delta");
        const callsBeforeTurn2 = countTrace(tracePath, "[sse] event type=tool-call");

        await session.sendText("Turn two.");
        await req2.promise;

        held2.sendRaw(startDelta("sub2", "subagent", '{"action":"message","agent":"scout","message":"Follow up'));
        const afterExisting = await waitForSseAndSteady(
          session,
          tracePath,
          "tool-input-delta",
          deltasBeforeTurn2 + 1,
          (pane) => pane.includes("Writing message to scout"),
        );

        held2.sendRaw(startDelta("sub3", "subagent", '{"agent":"scribe"'));
        const afterAgentOnly = await waitForSseAndSteady(session, tracePath, "tool-input-delta", deltasBeforeTurn2 + 2);

        held2.sendRaw(sseData({ type: "tool-input-delta", id: "sub3", delta: ',"action":"message","message":"Summarize","report":"never"' }));
        const afterScribeAction = await waitForSseAndSteady(
          session,
          tracePath,
          "tool-input-delta",
          deltasBeforeTurn2 + 3,
          (pane) => pane.includes("Writing task for scribe"),
        );

        held2.sendRaw(startDelta("sh1", "shell", '{"action":"run","command":"echo hi'));
        const afterShellPartial = await waitForSseAndSteady(session, tracePath, "tool-input-delta", deltasBeforeTurn2 + 4);

        held2.sendRaw(finishCall("sh1", "shell", '"}', { action: "run", command: "echo hi" }));
        const afterShellClosed = await waitForSseAndSteady(
          session,
          tracePath,
          "tool-call",
          callsBeforeTurn2 + 1,
          (pane) => pane.includes("Writing a command: echo"),
        );

        held2.sendRaw(
          finishCall("sub2", "subagent", '"}', {
            action: "message",
            agent: "scout",
            message: "Follow up",
          }) +
            finishCall("sub3", "subagent", "}", {
              agent: "scribe",
              action: "message",
              message: "Summarize",
              report: "never",
            }) +
            gatewayFinishToolCalls() +
            sseData("[DONE]"),
        );
        held2.close();

        await session.waitForReplyAndTurnEnd("DONE_T2_2", TIMEOUT);

        expect(afterWrite).toContain("Writing out.txt");
        expect(afterEdit).toContain("Writing edit for a.zig");
        expect(afterSubAction).toContain("Setting up a subagent");
        expect(afterSubNamed).toContain("Writing task for scout");
        expect(afterExisting).toContain("Writing message to scout");
        expect(afterAgentOnly).not.toContain("scribe");
        expect(afterScribeAction).toContain("Writing task for scribe");
        expect(afterShellPartial).not.toContain("Writing a command");
        expect(afterShellPartial).not.toContain("echo");
        expect(afterShellClosed).toContain("Writing a command: echo");

        for (const [label, pane] of [
          ["afterWrite", afterWrite],
          ["afterEdit", afterEdit],
          ["afterSubAction", afterSubAction],
          ["afterSubNamed", afterSubNamed],
          ["afterExisting", afterExisting],
          ["afterAgentOnly", afterAgentOnly],
          ["afterScribeAction", afterScribeAction],
          ["afterShellPartial", afterShellPartial],
          ["afterShellClosed", afterShellClosed],
        ] as const) {
          expectNoForbidden(pane, `T2a ${view} ${label}`, tracePath);
        }
      },
    );
  }, 60_000);
  }

  for (const view of VIEWS) {
    for (const cols of [100, 51] as const) {
      test.skipIf(!tmuxAvailable())(`mixed 12-call batch paused behind sh gate.sh (${view}/${cols})`, async () => {
        const payload = mixedBatchCalls().map((c) => gatewayStreamedCall(c)).join("") + gatewayFinishToolCalls() + sseData("[DONE]");
        let parentTurn = 0;
        const gateway = startDynamicFakeGateway((body) => {
          if (body.includes("You are the subagent")) return fakeGatewayFinalText("CHILD_OK");
          parentTurn += 1;
          if (parentTurn === 1) {
            return new Response(payload, { headers: { "content-type": "text/event-stream" } });
          }
          return fakeGatewayFinalText("DONE_T2B");
        });
        let releasePath = "";

        await withTui(
          {
            view,
            cols,
            files: {
              "a.zig": "x\n",
              "b.zig": "b\n",
              "d.zig": "d\n",
              "gate.sh": { content: GATE_SCRIPT, mode: 0o755 },
            },
            gateway,
            onFinally: () => {
              if (releasePath) {
                try {
                  writeFileSync(releasePath, "go\n");
                } catch {}
              }
            },
          },
          async ({ session, workspace, tracePath }) => {
            const startedPath = join(workspace, "gate.started");
            releasePath = join(workspace, "gate.release");

            await session.sendText("Go.");
            const pane = await session.waitForSteadyPane(
              (p) =>
                existsSync(startedPath) &&
                countTrace(tracePath, "[sse] event type=tool-call") >= 12 &&
                p.includes("Running sh gate.sh"),
              TIMEOUT,
              350,
            );

            expectNoForbidden(pane, `T2b ${view}/${cols}`, tracePath);
            expect(pane).not.toContain("· preparing");

            if (view === "full") {
              const header = toolRowLines(pane)[0] ?? "";
              expectNoForbidden(header, `T2b ${view}/${cols} header`, tracePath);
              expect(pane).toMatch(/Read a\.zig,\s*b\.zig/);
              expect(pane).toContain("Running sh gate.sh");
              expect(pane).not.toContain("· 3 of 12");
              expect(pane).toContain("Writing task for agent-2");
              expect(pane).toContain("Writing task for agent-3");
              expect(pane).toContain("Writing out.txt");
              expect(pane).toContain("Writing edit for a.zig");
              expect(pane).toContain("Writing a command: echo");
              expect(foundWords(pane, ["d.zig", "retry", "grep_files", "monitor", "watch"])).toEqual([]);
            } else {
              expect(pane).toMatch(/^[●• ] ?Running sh gate\.sh · 3 of 12( · still running)?$/m);
              expect(pane).not.toMatch(/Running sh gate\.sh · 3 of 12 · (?!still running)/);
            }

            // Release the gate so g4..g12 execute and settle cleanly.
            writeFileSync(releasePath, "go\n");
            const settled = await session.waitForReplyAndTurnEnd("DONE_T2B", TIMEOUT * 2);
            expectNoForbidden(settled, `T2b ${view}/${cols} settled`, tracePath);
            expect(readFileSync(join(workspace, "out.txt"), "utf8")).toBe("ok\n");
            expect(readFileSync(join(workspace, "a.zig"), "utf8")).toBe("y\n");
          },
        );
      }, 60_000);
    }
  }

  for (const view of VIEWS) {
    test.skipIf(!tmuxAvailable())(`4 pending subagents show count suffix only when collapsed (${view})`, async () => {
      const held = createHeldSseStream();
      const req1 = Promise.withResolvers<void>();
      let parentTurn = 0;
      const gateway = startDynamicFakeGateway((body) => {
        if (body.includes("You are the subagent")) return fakeGatewayFinalText("CHILD_OK");
        parentTurn += 1;
        if (parentTurn === 1) {
          req1.resolve();
          return held.response;
        }
        return fakeGatewayFinalText("DONE_T2C");
      });
      const agents = ["scout", "audit", "trace", "security"] as const;

      await withTui(
        {
          view,
          cols: 100,
          files: {},
          gateway,
          onFinally: () => held.close(),
        },
        async ({ session, tracePath }) => {
          await session.sendText("Fan out to four.");
          await req1.promise;

          held.sendRaw(
            agents
              .map((agent, index) =>
                startDelta(`sub_${index + 1}`, "subagent", `{"action":"message","agent":"${agent}","message":"Check ${agent}","report":"never"`),
              )
              .join(""),
          );

          const pendingPane = await waitForSseAndSteady(
            session,
            tracePath,
            "tool-input-delta",
            agents.length,
            (pane) => pane.includes("Writing task for security"),
          );

          expectNoForbidden(pendingPane, `T2c ${view} pending`, tracePath);
          if (view === "collapsed") {
            expect(toolRowLines(pendingPane), `T2c collapsed rows (trace: ${tracePath})`).toEqual([
              "● Writing task for security · 4 subagents",
            ]);
          } else {
            expect(pendingPane).toContain("Setting up subagents");
            expect(pendingPane).toContain("Writing task for security");
            expect(pendingPane).not.toContain("· 4 subagents");
          }

          held.sendRaw(
            agents
              .map((agent, index) =>
                finishCall(`sub_${index + 1}`, "subagent", "}", {
                  action: "message",
                  agent,
                  message: `Check ${agent}`,
                  report: "never",
                }),
              )
              .join("") +
              gatewayFinishToolCalls() +
              sseData("[DONE]"),
          );
          held.close();

          const settled = await session.waitForReplyAndTurnEnd("DONE_T2C", TIMEOUT * 2);
          expectNoForbidden(settled, `T2c ${view} settled`, tracePath);
          expect(settled).toContain("DONE_T2C");
        },
      );
    }, 60_000);
  }
});

describe("T3: esc_hidden_reads", () => {
  for (const view of VIEWS) {
    test.skipIf(!tmuxAvailable())(`cancelling 3 hidden pending reads settles cleanly (${view})`, async () => {
      const held = createHeldSseStream();
      const req1 = Promise.withResolvers<void>();
      const gateway = startFakeGateway([
        () => {
          req1.resolve();
          return held.response;
        },
      ]);

      await withTui(
        {
          view,
          files: { "a.zig": "a\n", "b.zig": "b\n", "c.zig": "c\n" },
          gateway,
          onFinally: () => held.close(),
        },
        async ({ session, tracePath }) => {
          await session.sendText("Read three.");
          await req1.promise;

          held.sendRaw(
            gatewayStreamedCall({ id: "r1", name: "read_file", args: { path: "a.zig" } }) +
              gatewayStreamedCall({ id: "r2", name: "read_file", args: { path: "b.zig" } }) +
              gatewayStreamedCall({ id: "r3", name: "read_file", args: { path: "c.zig" } }),
          );

          const beforePane = await waitForSseAndSteady(
            session,
            tracePath,
            "tool-call",
            3,
            (pane) => RUNNING_ROW.test(pane),
          );

          await session.sendInterruptEscapePair(TIMEOUT);
          const afterPane = await session.waitForPane(
            (pane) => pane.includes("Cancelled") && hasEmptyComposer(pane),
            TIMEOUT,
          );
          await session.waitForStableComposer(TIMEOUT, 200);
          held.close();

          expect(afterPane, `T3 ${view} after Esc (trace: ${tracePath})`).toContain("● 3 reads · 3 cancelled");
          expectNoForbidden(afterPane, `T3 ${view} after Esc`, tracePath);
          expectNoForbidden(beforePane, `T3 ${view} before Esc`, tracePath);
          expect(toolRowLines(beforePane), `T3 ${view} before Esc rows`).toEqual([]);
          expect(foundWords(beforePane, ["a.zig", "b.zig", "c.zig"])).toEqual([]);
        },
      );
    }, 45_000);
  }
});

describe("T4: approval_open_no_extra_waiting", () => {
  for (const view of VIEWS) {
    for (const withVisibleWrite of [false, true] as const) {
      const label = withVisibleWrite ? "with visible write" : "with hidden read only";
      test.skipIf(!tmuxAvailable())(`no Waiting/Preparing/tool call header while approval is open (${view}, ${label})`, async () => {
        const calls = [
          { id: "ap1", name: "write_file", args: { path: "secret.txt", content: "hi\n" } },
          { id: "ap2", name: "read_file", args: { path: "a.zig" } },
          ...(withVisibleWrite
            ? [{ id: "ap3", name: "write_file", args: { path: "other.txt", content: "ok\n" } }]
            : []),
        ];
        const payload = calls.map((c) => gatewayStreamedCall(c)).join("") + gatewayFinishToolCalls() + sseData("[DONE]");
        const gateway = startFakeGateway([
          () => new Response(payload, { headers: { "content-type": "text/event-stream" } }),
        ]);

        await withTui(
          {
            view,
            permissionMode: "ask",
            files: { "a.zig": "a\n" },
            gateway,
          },
          async ({ session, tracePath }) => {
            await session.sendText("Apply.");
            const pane = await session.waitForSteadyPane(
              (p) => p.includes("Permission needed") && p.includes("secret.txt"),
              TIMEOUT,
              350,
            );
            const above = aboveApprovalDivider(pane);

            expect(
              foundWords(above, [...FORBIDDEN_PENDING, "Waiting"]),
              `T4 ${view} ${label} (trace: ${tracePath})\n${above}`,
            ).toEqual([]);
            expect(above).not.toContain("a.zig");
            if (withVisibleWrite) {
              expect(above).toContain("Writing other.txt");
            } else {
              expect(toolRowLines(above)).toEqual([]);
            }

            await session.sendKeys("Escape");
          },
        );
      }, 45_000);
    }
  }
});

describe("T5: ctrl_o_and_non_tty_ask_unchanged", () => {
  test("fx ask plain and --json stay free of Preparing/tool call and keep JSON contract", async () => {
    const fixture = makeFixture(false, { "a.zig": "pub const x = 1;\n" });
    const toolPayload =
      gatewayStreamedCall({ id: "r1", name: "read_file", args: { path: "a.zig" } }) +
      gatewayFinishToolCalls() +
      sseData("[DONE]");
    const gateway = startFakeGateway([
      () => new Response(toolPayload, { headers: { "content-type": "text/event-stream" } }),
      fakeGatewayFinalText("ASK_JSON_OK"),
      () => new Response(toolPayload, { headers: { "content-type": "text/event-stream" } }),
      fakeGatewayFinalText("ASK_PLAIN_OK"),
    ]);

    try {
      const env = makeEnv(fixture.home, fixture.tracePath, gateway, "full-access");
      // Uses async runFx (via eval-helpers) so the in-process fake gateway is not blocked
      // and tests/e2e/ci-shards.test.ts's fx-spawn door invariant stays satisfied.
      const jsonRun = await runFx(["ask", "--json", "--no-save", "--full-access", "Read a.zig"], {
        cwd: fixture.workspace,
        env,
        timeoutMs: TIMEOUT,
      });
      expect(jsonRun.code).toBe(0);
      expect(jsonRun.stderr).not.toContain("Preparing");
      expect(jsonRun.stderr).not.toContain("tool call");
      const parsed = JSON.parse(jsonRun.stdout) as {
        output: string;
        final_output: string;
        exit_code: number;
        model: string;
        session_id: string;
        steps: number;
        tool_calls: Array<{ name: string; status: string; call_id: string; arguments: { path: string } }>;
        usage: { input_tokens: number | null; output_tokens: number | null };
        notices: unknown[];
      };
      expect(parsed.output).toBe("ASK_JSON_OK");
      expect(parsed.final_output).toBe("ASK_JSON_OK");
      expect(parsed.exit_code).toBe(0);
      expect(parsed.model).toBe(FAKE_GATEWAY_MODEL);
      expect(parsed.session_id).toBe("");
      expect(parsed.steps).toBe(1);
      expect(parsed.tool_calls).toHaveLength(1);
      expect(parsed.tool_calls[0]).toMatchObject({
        name: "read_file",
        status: "success",
        call_id: "r1",
        arguments: { path: "a.zig" },
      });
      expect(parsed.notices).toEqual([]);

      const plainRun = await runFx(["ask", "--no-save", "--full-access", "Read a.zig"], {
        cwd: fixture.workspace,
        env,
        timeoutMs: TIMEOUT,
      });
      expect(plainRun.code).toBe(0);
      expect(plainRun.stdout.trim()).toBe("ASK_PLAIN_OK");
      expect(plainRun.stdout + plainRun.stderr).not.toContain("Preparing");
      expect(plainRun.stdout + plainRun.stderr).not.toContain("tool call");
    } finally {
      gateway.stop();
      createdHomes.delete(fixture.home);
      cleanupIsolatedTestHome(fixture.home);
    }
  }, 30_000);

  test.skipIf(!tmuxAvailable())("Ctrl+O opens full transcript detail and closes back to composer", async () => {
    const toolPayload =
      gatewayStreamedCall({ id: "r1", name: "read_file", args: { path: "a.zig" } }) +
      gatewayFinishToolCalls() +
      sseData("[DONE]");
    const gateway = startFakeGateway([
      () => new Response(toolPayload, { headers: { "content-type": "text/event-stream" } }),
      fakeGatewayFinalText("DONE_CTRL_O"),
    ]);

    await withTui(
      {
        view: "collapsed",
        files: { "a.zig": "pub const ctrl_o_sentinel = 42;\n" },
        gateway,
      },
      async ({ session, stderrPath }) => {
        await session.sendText("Inspect a.zig.");
        await session.waitForReplyAndTurnEnd("DONE_CTRL_O", TIMEOUT);
        const before = await session.waitForStableComposer(TIMEOUT, 200);
        expect(before).not.toContain("ctrl_o_sentinel");

        await session.sendKeys("C-o");
        const expanded = await session.waitForText("ctrl_o_sentinel", TIMEOUT);
        expect(expanded).toContain("pub const ctrl_o_sentinel = 42;");

        await session.sendKeys("C-o");
        await session.waitForComposer(TIMEOUT);

        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(10_000)).toBe(true);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      },
    );
  }, 45_000);
});
