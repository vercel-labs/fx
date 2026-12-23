import { afterEach, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import {
  cleanupIsolatedTestHome,
  createIsolatedTestHome,
  FX_BIN,
  runFx,
} from "../evals/eval-helpers";
import { saveLargeSession } from "./large-session";
import { sealLogLine } from "./saved-sessions";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewaySse,
  fakeShellRun,
  shellQuote,
  startDynamicFakeGateway,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const TIMEOUT = 30_000;
const SCROLL_TIMEOUT = 60_000;
const RESIZE_REPLY = "REPLY_BETWEEN_COMMANDS_ALPHA_BETA_GAMMA_DELTA_EPSILON_ZETA_ETA_THETA_IOTA_KAPPA";
const SCROLL_COMMANDS = 40;

// sha256 of each normalized capture saved from the base build. These pin
// the exact screen, scrollback, and Ctrl+O text.
const EXPECTED_SCREEN_HASHES: Record<string, string> = {
  "cancelled.full": "a1419e59f4c3d77faaa1816b2ec403fe7d13819eca215d45ef6da0cdb3405786",
  "cancelled.scrollback": "0c24779ffc40b09f114d75f75221c28160aff42581c324b0809d2232d32abf9e",
  "cancelled.visible": "0c24779ffc40b09f114d75f75221c28160aff42581c324b0809d2232d32abf9e",
  "failed-new-turn.full": "adb5f107eb0d8464203eae35599318491b4efb91cbe4b0cac39639db4b9ab350",
  "failed-new-turn.scrollback": "b2a57f9bdd09993b7d1b90d4232a141d5f9c820cb2876d4443e5b25e17ea4733",
  "failed-new-turn.visible": "b2a57f9bdd09993b7d1b90d4232a141d5f9c820cb2876d4443e5b25e17ea4733",
  "finished-turn-end.full": "4604cb2b219032ef11c728a0764c8fb16976ae447677d038fc816115f511dde7",
  "finished-turn-end.scrollback": "76db9b5fe8f518b8dc1462b40c66655050c6a99c2c548c58d1557187ab3ae469",
  "finished-turn-end.visible": "76db9b5fe8f518b8dc1462b40c66655050c6a99c2c548c58d1557187ab3ae469",
  "long-output-folded.full": "6ed2d6b304d2e5b6f0b7a8e215daf20626fa3da2904ffe66fa4383389418e43c",
  "long-output-folded.scrollback": "c9ef7edf29f02f5e0e416a72c9da2f9c73437d27a9980f9bef926a7ae743f95f",
  "long-output-folded.visible": "c9ef7edf29f02f5e0e416a72c9da2f9c73437d27a9980f9bef926a7ae743f95f",
  "reply-between-commands.full": "8cc1428310fd38dce38d6a0006c9ed1086b3f82d328cdafff8fa28784d82fc4c",
  "reply-between-commands.scrollback": "cb322d39b6d1154329fed25543c3c6944b8aa8e602721f87fc72edcfe7a184bd",
  "reply-between-commands.visible": "75c8e15965c54e111adf46f97484bd52a49aec5f2f038743565d313dec66b077",
  "resize-during-command.full": "afa81583be1d465b0ca9a9036ef4db855ba5e5b881fdff188fcb7339f4fb3762",
  "resize-during-command.scrollback": "cc43baa497a207860a80cb98ba19e1da31bd10631adf611669b2fba41be627ae",
  "resize-during-command.visible": "83a41c130f4a6bf4e424455eed21e147627cef58a88c10fb72a71769a883e9c0",
  "resume.full": "c938013ba8cdbf5980f77ea6ab621ea69f72090e6c734ddec448ef39d8a92d79",
  "resume.scrollback": "3bfa3ed6a8299be2f59f6b9cdccbfe0064803a438b633913ec5b74c233905cf4",
  "resume.visible": "174cc2435df6ef7e11cf2b4e37cc2e40b7cec77480e0fc34b2ffcb1e7d79b036",
  "running.full": "0f871af8fb156322c409e649093bbd0fec93a02dda851fcee1036f5d95c7c6ce",
  "running.scrollback": "deeac624d0affe33fefde4da4c9913811f99b5170a508dcf296cf00908b96916",
  "running.visible": "deeac624d0affe33fefde4da4c9913811f99b5170a508dcf296cf00908b96916",
  "scrollback-sliding.scrollback": "d3b428fe769acf0c72bf77f2041d77aeef3f12806cbf830f12516e65d28c490a",
  "scrollback-sliding.visible": "399c0f4529d2f4ed836478ca3c74c8a2bb7f51a62eccc8eee3461f5696fed23a",
  "theme-change.full": "879437e0c3e46aa28740e55417e7ddf64f9b48defd1bd344f6c62751d18d5b44",
  "theme-change.scrollback": "7036c997cd77d04f087eeee8ede70326756ca88a9fb98989c174dcb9df8f50cd",
  "theme-change.visible": "de9cd65bd4a0b066ed77740f1873584bf9918f1d0fd46ed8859e474fdd46dbd4",
};

const roots: string[] = [];
const sessions: TmuxSession[] = [];
const gateways: Array<{ stop(): void }> = [];

afterEach(async () => {
  for (const session of sessions.splice(0)) await session.kill();
  for (const gateway of gateways.splice(0)) gateway.stop();
  for (const root of roots.splice(0)) cleanupIsolatedTestHome(root);
});

function makeRoot(label: string): { root: string; home: string; workspace: string } {
  const root = realpathSync(createIsolatedTestHome());
  roots.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({ session_titles: false, cache_warming: false, permission_mode: "full-access" }),
  );
  writeFileSync(
    join(workspace, "hold.sh"),
    "#!/bin/sh\nprintf 'HOLD_STARTED\\n'\nwhile [ ! -f \"$1\" ]; do sleep 0.05; done\nprintf 'HOLD_DONE\\n'\n",
  );
  writeFileSync(
    join(workspace, "long.sh"),
    "i=1\nwhile [ $i -le 40 ]; do printf 'OUT_LINE_%02d\\n' \"$i\"; i=$((i+1)); done\n",
  );
  void label;
  return { root, home, workspace };
}

function screenEnv(home: string, gateway: { baseUrl: string; chatUrl: string }) {
  return {
    HOME: home,
    AI_GATEWAY_API_KEY: "fake-shell-history-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CREDITS_URL: "http://127.0.0.1:9/coding-agent/v1/credits",
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_PERMISSION_MODE: "full-access",
  };
}

function textAndShell(text: string, id: string, command: string) {
  return fakeGatewaySse([
    { type: "text-delta", id: "answer_1", delta: text },
    {
      type: "tool-call",
      toolCallId: id,
      toolName: "shell",
      input: { request: { yield_time_ms: 30_000, timeout_ms: 30_000, action: "run", command } },
    },
    { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
  ]);
}

function normalizeScreen(text: string): string {
  return text
    .replace(/\r\n/g, "\n")
    .replace(/^.*?Run \/help for commands$/m, "<banner>")
    .replace(/\b(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) \d{1,2} \d{2}:\d{2}:\d{2}\b/g, "<time>")
    .replace(/\b\d{2}:\d{2}:\d{2}\b/g, "<time>")
    .replace(/\b\d+(?:\.\d+)?\s?s\b/g, "<duration>")
    .split("\n")
    .map((line) => line.replace(/[ \t]+$/, ""))
    .join("\n")
    .trimEnd();
}

function sha256(text: string): string {
  return createHash("sha256").update(text).digest("hex");
}

function dumpDir(): string | null {
  const dir = process.env.FX_SHELL_SCREEN_DUMP;
  if (!dir) return null;
  mkdirSync(dir, { recursive: true });
  return dir;
}

function recordScreen(name: string, view: string, text: string, dir: string | null): void {
  const key = `${name}.${view}`;
  const expected = EXPECTED_SCREEN_HASHES[key];
  if (expected !== undefined) {
    expect(sha256(text), `screen snapshot ${key} changed`).toBe(expected);
  }
  if (dir) writeFileSync(join(dir, `${key}.txt`), `${text}\n`);
}

async function captureFullTranscript(session: TmuxSession): Promise<string> {
  const atTop = (pane: string) => pane.includes("session: provider:") || pane.includes("session resumed:");
  await session.sendKeys("C-o");
  await session.waitForText("esc close · pgup/pgdn scroll", TIMEOUT);
  const pages: string[] = [];
  let page = await session.capturePane();
  pages.push(page);
  for (let i = 0; i < 40 && !atTop(page); i++) {
    const previous = page;
    await session.sendKeys("PPage");
    page = await session.waitForPane((pane) => pane !== previous || atTop(pane), TIMEOUT);
    pages.push(page);
  }
  await session.sendKeys("C-o");
  await session.waitForComposer(TIMEOUT);
  return pages.reverse().join("\n<<<PAGE>>>\n");
}

async function captureViews(
  name: string,
  session: TmuxSession,
  dir: string | null,
  options: { full?: boolean } = {},
): Promise<{ visible: string; scrollback: string; full?: string }> {
  const visible = normalizeScreen(await session.capturePane());
  const scrollback = normalizeScreen(await session.captureFullScrollback());
  recordScreen(name, "visible", visible, dir);
  recordScreen(name, "scrollback", scrollback, dir);
  if (options.full === false) return { visible, scrollback };
  const fullText = normalizeScreen(await captureFullTranscript(session));
  recordScreen(name, "full", fullText, dir);
  return { visible, scrollback, full: fullText };
}

test.skipIf(!tmuxAvailable())(
  "shell command screens, scrollback, and Ctrl+O stay unchanged",
  async () => {
    const dir = dumpDir();
    const { home, workspace } = makeRoot("screens");
    const gateway = startFakeGateway([
      fakeShellRun("hold1", "sh hold.sh go_run"),
      fakeGatewayFinalText("TURN1_DONE"),
      fakeShellRun("fail1", "false"),
      fakeGatewayFinalText("TURN2_DONE"),
      fakeShellRun("cancel1", "sleep 8"),
      fakeShellRun("long1", "sh long.sh"),
      fakeGatewayFinalText("TURN4_DONE"),
      textAndShell(RESIZE_REPLY, "hold2", "sh hold.sh go_resize"),
      fakeGatewayFinalText("TURN5_DONE"),
    ]);
    gateways.push(gateway);
    const env = screenEnv(home, gateway);
    const session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      cwd: workspace,
      env,
      width: 120,
      height: 40,
      startupWaitMs: 0,
    });
    sessions.push(session);
    await session.waitForComposer(TIMEOUT);

    // Running command, then finished command with its reply and turn end.
    await session.sendText("RUN_TURN");
    await session.waitForPane((pane) => pane.includes("Running sh hold.sh go_run"), TIMEOUT);
    const running = await captureViews("running", session, dir);
    expect(running.visible).toContain("● Running sh hold.sh go_run");
    expect(running.visible).toContain("• Running (<duration>)");
    writeFileSync(join(workspace, "go_run"), "");
    await session.waitForReplyAndTurnEnd("TURN1_DONE", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    const finished = await captureViews("finished-turn-end", session, dir);
    expect(finished.visible).toContain("● Ran sh hold.sh go_run ✓");
    expect(finished.visible).toContain("TURN1_DONE");
    expect(finished.visible).toContain("Ran 1 command · <duration>");
    expect(finished.scrollback).toContain("TURN1_DONE");
    expect(finished.full).toContain("HOLD_DONE");

    // Failed command in a new turn.
    await session.sendText("FAIL_TURN");
    await session.waitForReplyAndTurnEnd("TURN2_DONE", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    const failed = await captureViews("failed-new-turn", session, dir);
    expect(failed.visible).toContain("● Exited 1 false");
    expect(failed.visible).toContain("TURN2_DONE");
    expect(failed.full).toContain("exit code 1");

    // Cancelled command.
    await session.sendText("CANCEL_TURN");
    await session.waitForPane((pane) => pane.includes("Running sleep 8"), TIMEOUT);
    await session.sendInterruptEscapePair(TIMEOUT);
    await session.waitForText("Cancelled sleep 8", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    const cancelled = await captureViews("cancelled", session, dir);
    expect(cancelled.visible).toContain("● Cancelled sleep 8");
    expect(cancelled.visible).toContain("▪ Cancelled · What can fx do differently?");
    expect(cancelled.full).toContain("▪ Cancelled sleep 8");

    // Long output folded on the compact screens, complete in Ctrl+O.
    await session.sendText("LONG_TURN");
    await session.waitForReplyAndTurnEnd("TURN4_DONE", TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    const longOutput = await captureViews("long-output-folded", session, dir);
    expect(longOutput.visible).toContain("● Ran sh long.sh ✓");
    expect(longOutput.visible).not.toContain("OUT_LINE_01");
    expect(longOutput.scrollback).not.toContain("OUT_LINE_01");
    for (let i = 1; i <= 40; i++) {
      expect(longOutput.full).toContain(`OUT_LINE_${String(i).padStart(2, "0")}`);
    }
    const outOrder = [...longOutput.full!.matchAll(/OUT_LINE_(\d\d)/g)].map((m) => Number(m[1]));
    expect(outOrder).toEqual(Array.from({ length: 40 }, (_, index) => index + 1));

    // Reply between commands, then a resize during the running command.
    await session.sendText("RESIZE_TURN");
    await session.waitForPane(
      (pane) => pane.includes(RESIZE_REPLY) && pane.includes("Running sh hold.sh go_resize"),
      TIMEOUT,
    );
    const replyBetween = await captureViews("reply-between-commands", session, dir);
    expect(replyBetween.visible).toContain(RESIZE_REPLY);
    expect(replyBetween.visible).toContain("● Running sh hold.sh go_resize");
    await session.resizeWindow(72, 24, 0);
    await session.waitForPane((pane) => {
      const lines = pane.split("\n");
      const base = lines.findIndex((line) => line.includes("REPLY_BETWEEN_COMMANDS"));
      const kappa = lines.findIndex((line) => line.includes("KAPPA"));
      return base >= 0 && kappa > base && pane.includes("Running sh hold.sh go_resize");
    }, TIMEOUT);
    const resized = await captureViews("resize-during-command", session, dir);
    expect(resized.visible).toContain("Running sh hold.sh go_resize");
    writeFileSync(join(workspace, "go_resize"), "");
    await session.waitForReplyAndTurnEnd("TURN5_DONE", TIMEOUT);
    await session.waitForComposer(TIMEOUT);

    // Theme change, then a resume.
    await session.sendText("/theme light");
    await session.waitForText("theme: light", TIMEOUT);
    const themed = await captureViews("theme-change", session, dir);
    expect(themed.visible).toContain("theme: light");
    await session.sendText("/quit");
    await session.waitForSessionEnd(10_000);
    await session.kill();
    sessions.splice(sessions.indexOf(session), 1);

    const resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume last`,
      cwd: workspace,
      env,
      width: 72,
      height: 24,
      startupWaitMs: 0,
    });
    sessions.push(resumed);
    await resumed.waitForComposer(TIMEOUT);
    await resumed.waitForText("TURN5_DONE", TIMEOUT);
    const resumedViews = await captureViews("resume", resumed, dir);
    expect(resumedViews.visible).toContain("TURN5_DONE");
    expect(resumedViews.scrollback).toContain("TURN5_DONE");
    expect(resumedViews.full).toContain("TURN5_DONE");
  },
  60_000,
);

const SPEED_MODEL_DELAY_MS = 500;
const SPEED_COMMANDS = 8;
// CPU ms per shell command, long history / short history. Expected after the
// fix from build C (abc-d500-results.jsonl, Linux, 18,001 entries):
// cpu_typing_ms 1000-2000 ms for about 5 commands gives 200-400 ms per
// command with 2-4 full rebuilds (about 140 ms each, 56-112 ms per command)
// still in it. Removing those leaves 88-344 ms of CPU per command, or
// 3.2x-12.5x the 27.5 ms short CI case. BASE measures 34.7x-55.2x on Linux CI
// (27.5 ms vs 955-1414 ms) and 45x-55x on macOS (6-8 ms vs 336-345 ms). The
// 20x limit is 1.6x above the highest expected fix ratio and 1.7x below the
// lowest BASE ratio; the two ranges do not overlap.
const SPEED_RATIO_LIMIT = 20;

function titleResponse(text: string) {
  return fakeGatewaySse([
    { type: "text-delta", id: "answer_1", delta: text },
    {
      type: "finish",
      finishReason: { unified: "stop", raw: "stop" },
      usage: { inputTokens: { total: 1 }, outputTokens: { total: 1 } },
    },
  ]);
}

function currentCpuMs(pid: number): number | null {
  try {
    const procStat = `/proc/${pid}/stat`;
    if (existsSync(procStat)) {
      const stat = readFileSync(procStat, "utf8");
      const rest = stat.slice(stat.lastIndexOf(")") + 2).split(" ");
      const ticks = Number(rest[11]) + Number(rest[12]);
      return (ticks * 1000) / 100;
    }
    const text = execFileSync("ps", ["-o", "time=", "-p", String(pid)], {
      encoding: "utf8",
      timeout: 5_000,
    }).trim();
    let seconds = 0;
    for (const part of text.split(":")) seconds = seconds * 60 + Number(part);
    return seconds * 1000;
  } catch {
    return null;
  }
}

async function saveShellHistorySession(
  home: string,
  workspace: string,
  gateway: { baseUrl: string; chatUrl: string },
  turns: number,
): Promise<string> {
  const env = screenEnv(home, gateway);
  let id = "";
  for (let t = 1; t <= 2; t++) {
    const run = await runFx(
      ["ask", "--json", "--auto", ...(id ? ["--resume", id] : []), `seed ${t}`],
      { cwd: workspace, env, timeoutMs: 60_000 },
    );
    if (run.code !== 0) throw new Error(`fx ask failed: ${run.stderr.slice(-500)}`);
    id ||= JSON.parse(run.stdout.trim().split("\n").pop()!).session_id;
  }
  const logPath = join(home, ".fx", "sessions", "v2", id, "log.jsonl");
  const lines = readFileSync(logPath, "utf8")
    .split("\n")
    .filter(Boolean)
    .map((text) => {
      const { crc: _crc, ...line } = JSON.parse(text);
      return line as Record<string, any>;
    })
    .filter((line) => line.kind !== "snapshot" && line.kind !== "closed");
  const firstTurn = lines.findIndex((line) => line.kind === "turn_started");
  const secondTurn = lines.findIndex((line, index) => index > firstTurn && line.kind === "turn_started");
  const header = lines.slice(0, firstTurn);
  const template = lines.slice(secondTurn);
  for (const line of header) {
    if (line.kind === "set" && line.key === "prefs" && line.value) {
      line.value = { ...line.value, provider: "gateway", model: FAKE_GATEWAY_MODEL };
    }
  }
  const settings: Record<string, unknown> = {};
  for (const line of [...header, ...template]) if (line.kind === "set") settings[line.key] = line.value;
  const out: string[] = [];
  let seq = 0;
  let bytes = 0;
  const push = (line: object) => {
    const text = sealLogLine(line);
    out.push(text);
    bytes += Buffer.byteLength(text);
  };
  for (const line of header) push({ ...line, seq: ++seq });
  let snapshotAt = bytes;
  for (let turn = 1; turn <= turns; turn++) {
    for (const line of template) {
      if (line.kind === "item" && (line.type === "tool_running" || line.type === "recovery")) continue;
      const copy: Record<string, any> = { ...line, seq: ++seq };
      if ("turn" in copy) copy.turn = turn;
      if (copy.kind === "item" && copy.type === "user") copy.data = { ...copy.data, text: `Question ${turn}.` };
      if (copy.kind === "item" && copy.type === "assistant") {
        copy.data = {
          ...copy.data,
          text: `Answer ${turn}: checked the history commands, the fixture output and the row layout for this renderer benchmark. The saved preview, folded command lines and reply text match the long session used for the typing latency check. Reply text stays near the reporter's compact source size.`,
        };
      }
      push(copy);
    }
    if (bytes - snapshotAt >= 64 * 1024) {
      push({
        v: 1,
        seq: ++seq,
        ts: Date.now(),
        kind: "snapshot",
        covers_seq: seq - 1,
        state: {
          open_turn: null,
          last_turn: turn,
          committed: turn,
          interrupted: 0,
          continued: 0,
          last_interrupted: null,
          ...settings,
          children: [],
          last_compaction_seq: null,
          compaction_offset: null,
          open_inputs: { last_id: 0, open: [] },
        },
      });
      snapshotAt = bytes;
    }
  }
  push({ v: 1, seq: ++seq, ts: Date.now(), kind: "closed" });
  writeFileSync(logPath, out.join(""));
  return id;
}

async function measureCpuPerCommand(turns: number): Promise<{
  entries: number;
  cpuMsPerCommand: number;
}> {
  const { home, workspace } = makeRoot("speed");
  let phase: "seed" | "live" = "seed";
  let seedRequests = 0;
  let liveMode = false;
  const gateway = startDynamicFakeGateway(async (body: string) => {
    if (body.includes("Generate a short title")) return titleResponse("title");
    if (phase === "seed") {
      seedRequests += 1;
      const perTurn = 5;
      const turn = Math.ceil(seedRequests / perTurn);
      const pos = ((seedRequests - 1) % perTurn) + 1;
      if (pos <= 4) {
        return shellCallResponse(
          `seed_${seedRequests}`,
          `for i in 1 2 3 4 5 6 7 8 9 10; do echo "history ${turn}-${pos} line $i abcdefghijklmnopqrstuvwxyz"; done`,
        );
      }
      return titleResponse(`seed reply ${turn}.`);
    }
    if (!liveMode) return titleResponse("idle");
    const n = liveCalls + 1;
    liveCalls += 1;
    await Bun.sleep(SPEED_MODEL_DELAY_MS);
    return shellCallResponse(`speed_${n}`, `printf 'tick ${n}\\n'`);
  });
  let liveCalls = 0;
  let session: TmuxSession | null = null;
  try {
    const id = await saveShellHistorySession(home, workspace, gateway, turns);
    phase = "live";
    session = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume ${id}`,
      cwd: workspace,
      env: screenEnv(home, gateway),
      width: 120,
      height: 40,
      startupWaitMs: 0,
    });
    await session.waitForComposer(TIMEOUT);
    const pid = session.processPid();
    liveMode = true;
    await session.sendText("SPEED_RUN");
    const finished = (n: number) =>
      session!.waitForPane(
        (pane) => pane.includes(`Ran printf 'tick ${n}\\n'`),
        TIMEOUT,
      );
    await finished(1);
    const cpuStart = currentCpuMs(pid);
    await finished(1 + SPEED_COMMANDS);
    const cpuEnd = currentCpuMs(pid);
    if (cpuStart === null || cpuEnd === null) throw new Error("could not read fx CPU time");
    return {
      entries: turns * 12 + 1,
      cpuMsPerCommand: (cpuEnd - cpuStart) / SPEED_COMMANDS,
    };
  } finally {
    await session?.kill().catch(() => {});
    gateway.stop();
  }
}

function shellCallResponse(id: string, command: string) {
  return fakeGatewaySse([
    {
      type: "tool-call",
      toolCallId: id,
      toolName: "shell",
      input: { request: { yield_time_ms: 30_000, timeout_ms: 30_000, action: "run", command } },
    },
    { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
  ]);
}

test.skipIf(!tmuxAvailable())(
  "shell commands in a long resumed history cost no more than in a short one",
  async () => {
    const short = await measureCpuPerCommand(1);
    const long = await measureCpuPerCommand(1500);
    const ratio = long.cpuMsPerCommand / short.cpuMsPerCommand;
    console.log(
      JSON.stringify({
        kind: "shell-cpu-per-command",
        short_entries: short.entries,
        short_cpu_ms_per_command: Math.round(short.cpuMsPerCommand * 10) / 10,
        long_entries: long.entries,
        long_cpu_ms_per_command: Math.round(long.cpuMsPerCommand * 10) / 10,
        ratio: Math.round(ratio * 10) / 10,
        limit: SPEED_RATIO_LIMIT,
      }),
    );
    expect(long.entries).toBe(18_001);
    expect(short.cpuMsPerCommand).toBeGreaterThan(0);
    expect(
      ratio,
      `long history used ${ratio.toFixed(1)}x the CPU per shell command of a short history; limit ${SPEED_RATIO_LIMIT}x`,
    ).toBeLessThanOrEqual(SPEED_RATIO_LIMIT);
  },
  60_000,
);

const TYPING_KEYS = "qzxjkvwpybfghlmntdcrsaeiou0123456789".repeat(4).slice(0, 100);
const TYPING_INTERVAL_MS = 30;

type HeldStream = {
  response: Response;
  deltas: () => number;
  finish: () => void;
};

function makeHeldStream(): HeldStream {
  let finished = false;
  let deltas = 0;
  const encoder = new TextEncoder();
  const stream = new ReadableStream<Uint8Array>({
    async start(controller) {
      const send = (event: object) => controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
      let n = 0;
      try {
        while (!finished) {
          send({ type: "text-delta", id: "answer_1", delta: `stream chunk ${n} ` });
          deltas += 1;
          n += 1;
          await Bun.sleep(40);
        }
        send({ type: "text-delta", id: "answer_1", delta: "STREAM_TYPING_DONE" });
        send({
          type: "finish",
          finishReason: { unified: "stop", raw: "stop" },
          usage: { inputTokens: { total: 3 }, outputTokens: { total: 5 } },
        });
        controller.enqueue(encoder.encode("data: [DONE]\n\n"));
        controller.close();
      } catch {
        try {
          controller.close();
        } catch {}
      }
    },
    cancel() {
      finished = true;
    },
  });
  return {
    response: new Response(stream, { headers: { "content-type": "text/event-stream" } }),
    deltas: () => deltas,
    finish: () => {
      finished = true;
    },
  };
}

async function typeKeys(session: TmuxSession, keys: string): Promise<void> {
  const start = performance.now();
  for (let i = 0; i < keys.length; i++) {
    const target = start + i * TYPING_INTERVAL_MS;
    const wait = target - performance.now();
    if (wait > 0) await Bun.sleep(wait);
    session.sendLiteralImmediate(keys[i]!);
  }
  await session.waitForPane((pane) => pane.includes(keys.slice(-24)), TIMEOUT);
}

async function measureTyping(turns: number): Promise<{
  entries: number;
  idleCpuMs: number;
  streamCpuMs: number;
  streamDeltasDuringTyping: number;
}> {
  const { home, workspace } = makeRoot("typing");
  let phase: "seed" | "live" = "seed";
  let seedRequests = 0;
  let streamMode = false;
  let activeStream: HeldStream | null = null;
  const gateway = startDynamicFakeGateway(async (body: string) => {
    if (body.includes("Generate a short title")) return titleResponse("title");
    if (phase === "seed") {
      seedRequests += 1;
      const perTurn = 5;
      const turn = Math.ceil(seedRequests / perTurn);
      const pos = ((seedRequests - 1) % perTurn) + 1;
      if (pos <= 4) {
        return shellCallResponse(
          `seed_${seedRequests}`,
          `for i in 1 2 3 4 5 6 7 8 9 10; do echo "history ${turn}-${pos} line $i abcdefghijklmnopqrstuvwxyz"; done`,
        );
      }
      return titleResponse(`seed reply ${turn}.`);
    }
    if (!streamMode) return titleResponse("idle");
    activeStream ??= makeHeldStream();
    return activeStream.response;
  });
  let session: TmuxSession | null = null;
  try {
    const id = await saveShellHistorySession(home, workspace, gateway, turns);
    phase = "live";
    session = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume ${id}`,
      cwd: workspace,
      env: screenEnv(home, gateway),
      width: 120,
      height: 40,
      startupWaitMs: 0,
    });
    await session.waitForComposer(TIMEOUT);
    const pid = session.processPid();

    const idleStart = currentCpuMs(pid);
    await typeKeys(session, TYPING_KEYS);
    const idleEnd = currentCpuMs(pid);
    if (idleStart === null || idleEnd === null) throw new Error("could not read idle typing CPU");
    await session.sendKeys("C-u");
    await session.waitForComposer(TIMEOUT);

    streamMode = true;
    await session.sendText("STREAM_TYPING");
    await session.waitForText("stream chunk 0", TIMEOUT);
    const deltasBefore = activeStream!.deltas();
    const streamStart = currentCpuMs(pid);
    await typeKeys(session, TYPING_KEYS);
    const streamEnd = currentCpuMs(pid);
    if (streamStart === null || streamEnd === null) throw new Error("could not read stream typing CPU");
    const deltasDuringTyping = activeStream!.deltas() - deltasBefore;
    activeStream!.finish();
    await session.waitForReplyAndTurnEnd("STREAM_TYPING_DONE", TIMEOUT);
    await session.sendKeys("C-u");
    await session.waitForComposer(TIMEOUT);
    return {
      entries: turns * 12 + 1,
      idleCpuMs: idleEnd - idleStart,
      streamCpuMs: streamEnd - streamStart,
      streamDeltasDuringTyping: deltasDuringTyping,
    };
  } finally {
    activeStream?.finish();
    await session?.kill().catch(() => {});
    gateway.stop();
  }
}

test.skipIf(!tmuxAvailable())(
  "typing when idle and while a reply streams does not get slower with a long history",
  async () => {
    const short = await measureTyping(1);
    const long = await measureTyping(1500);
    console.log(
      JSON.stringify({
        kind: "shell-typing-idle-stream",
        short_entries: short.entries,
        short_idle_cpu_ms: short.idleCpuMs,
        short_stream_cpu_ms: short.streamCpuMs,
        long_entries: long.entries,
        long_idle_cpu_ms: long.idleCpuMs,
        long_stream_cpu_ms: long.streamCpuMs,
        long_stream_deltas_during_typing: long.streamDeltasDuringTyping,
      }),
    );
    expect(long.entries).toBe(18_001);
    expect(long.streamDeltasDuringTyping).toBeGreaterThan(0);
    expect(long.idleCpuMs).toBeLessThanOrEqual(short.idleCpuMs * 8 + 200);
    expect(long.streamCpuMs).toBeLessThanOrEqual(short.streamCpuMs * 8 + 200);
  },
  60_000,
);

test.skipIf(!tmuxAvailable())(
  "short commands slide lines through scrollback in a long session without loss or repeats",
  async () => {
    const dir = dumpDir();
    const root = realpathSync(createIsolatedTestHome());
    roots.push(root);
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspace, { recursive: true });
    writeFileSync(
      join(home, ".fx", "settings.json"),
      JSON.stringify({ session_titles: false, cache_warming: false, permission_mode: "full-access" }),
    );
    const saved = await saveLargeSession({
      home,
      workspace,
      turns: 1000,
      answer: "Done.",
      fileLines: 6,
    });
    const responses = Array.from({ length: SCROLL_COMMANDS }, (_, index) => {
      const n = String(index + 1).padStart(3, "0");
      return fakeShellRun(`scroll_${n}`, `printf 'SCROLL_${n}\\n'`);
    });
    responses.push(fakeGatewayFinalText("SCROLL_DONE"));
    const gateway = startFakeGateway(responses);
    gateways.push(gateway);
    const env = screenEnv(home, gateway);
    const session = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume ${saved.id}`,
      cwd: workspace,
      env,
      width: 120,
      height: 24,
      startupWaitMs: 0,
    });
    sessions.push(session);
    await session.waitForComposer(TIMEOUT);
    const question = `Question ${saved.turns}.`;
    await session.waitForText(question, TIMEOUT);
    await session.sendText("RUN_SCROLL_COMMANDS");
    await session.waitForReplyAndTurnEnd("SCROLL_DONE", SCROLL_TIMEOUT);
    await session.waitForComposer(TIMEOUT);
    const views = await captureViews("scrollback-sliding", session, dir, { full: false });
    const lines = views.scrollback.split("\n");
    let lastIndex = -1;
    for (let index = 0; index < SCROLL_COMMANDS; index++) {
      const marker = `SCROLL_${String(index + 1).padStart(3, "0")}`;
      const matches = lines
        .map((line, at) => ({ line, at }))
        .filter(({ line }) => new RegExp(`\\b${marker}\\b`).test(line));
      expect(matches, `${marker} must appear once in scrollback`).toHaveLength(1);
      expect(matches[0]!.at, `${marker} must stay in order`).toBeGreaterThan(lastIndex);
      lastIndex = matches[0]!.at;
    }
    expect(views.visible).not.toContain("SCROLL_001");
    expect(views.visible).toContain(`SCROLL_${String(SCROLL_COMMANDS).padStart(3, "0")}`);
    expect(views.scrollback).toContain(question);
  },
  60_000,
);
