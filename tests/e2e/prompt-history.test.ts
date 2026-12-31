import { afterEach, describe, expect, test } from "bun:test";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  HELP_COMMAND_COUNT,
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  hasEmptyComposer,
  isComposerLine,
  lastComposerLine,
  shellQuote,
  startDynamicFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";
import { FX_BIN } from "../evals/eval-helpers";
import { withoutEscapes } from "./fixtures/shared-helpers";
import { rootSessionIds } from "./saved-sessions";

const TIMEOUT = 20_000;
const REJECTED_GATEWAY_AUTH = {
  AI_GATEWAY_API_KEY: "e2e-placeholder",
  VERCEL_OIDC_TOKEN: "",
  NO_COLOR: "1",
};

const serialTest = test.serial;

function rejectedGatewayEnv(
  home: string,
  gateway: ReturnType<typeof startDynamicFakeGateway>,
) {
  return {
    ...REJECTED_GATEWAY_AUTH,
    HOME: home,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
  };
}

function currentComposerLine(pane: string): string {
  return lastComposerLine(pane) ?? "";
}

function slashMenuRows(pane: string): string[] {
  return pane.split("\n").filter((line) =>
    !isComposerLine(line) && line.trimStart().startsWith("/")
  );
}

async function disablePromptHistory(
  session: TmuxSession,
  settingsPath: string,
): Promise<void> {
  await session.sendText("/settings");
  await session.waitForText("←→ change", TIMEOUT);
  await session.sendLiteral("prompt history");
  await session.waitForPane(
    (pane) => pane.includes("Prompt history") && !pane.includes("Status line context"),
    TIMEOUT,
  );
  await session.sendKeys("Left");
  const deadline = Date.now() + TIMEOUT;
  let enabled: unknown;
  while (Date.now() < deadline) {
    if (existsSync(settingsPath)) {
      enabled = JSON.parse(readFileSync(settingsPath, "utf8")).prompt_history?.enabled;
      if (enabled === false) break;
    }
    await Bun.sleep(25);
  }
  if (enabled !== false) throw new Error("Timed out disabling prompt history");
  await session.sendKeys("Escape");
  await session.waitForPane(
    (pane) => hasEmptyComposer(pane) && !pane.includes("←→ change"),
    TIMEOUT,
  );
}

describe.skipIf(!tmuxAvailable())("prompt history", () => {
  let session: TmuxSession | null = null;
  let gateway: ReturnType<typeof startDynamicFakeGateway> | null = null;

  afterEach(async () => {
    await session?.kill();
    session = null;
    gateway?.stop();
    gateway = null;
  });

  serialTest(
    "accepted prompts and slash commands survive restart",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-prompt-history-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        gateway = startDynamicFakeGateway(() =>
          new Response(JSON.stringify({ error: { message: "rejected" } }), {
            status: 401,
            headers: { "content-type": "application/json" },
          })
        );

        session = await TmuxSession.create({
          cwd: workspaceRoot,
          env: rejectedGatewayEnv(home, gateway),
        });
        await session.waitForText("Run /help", TIMEOUT);
        await session.sendText("PLAN10_PROMPT_HISTORY_SENTINEL");
        await session.waitForText("HTTP 401", TIMEOUT);
        await session.sendText("/help");
        await session.waitForText(`Commands ${HELP_COMMAND_COUNT}`, TIMEOUT);
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !pane.includes("enter open"), TIMEOUT);
        await session.sendText("/quit");
        await session.waitForSessionEnd(TIMEOUT);
        session = null;

        const historyPath = join(home, ".fx", "history.jsonl");
        const history = readFileSync(historyPath, "utf8");
        expect(history).toContain("PLAN10_PROMPT_HISTORY_SENTINEL");
        expect(history).toContain("/help");
        expect(history).toContain("/quit");

        session = await TmuxSession.create({
          cwd: workspaceRoot,
          env: rejectedGatewayEnv(home, gateway),
        });
        await session.waitForText("Run /help", TIMEOUT);

        await session.sendLiteral("/");
        await session.waitForPane((current) => slashMenuRows(current).length > 0, TIMEOUT);
        await session.sendKeys("C-u");
        await session.waitForPane(hasEmptyComposer, TIMEOUT);

        await session.sendKeys("Up");
        let pane = await session.waitForPane(
          (current) => currentComposerLine(current).includes("/quit"),
          TIMEOUT,
        );
        expect(currentComposerLine(pane)).toContain("/quit");
        expect(slashMenuRows(pane)).toEqual([]);

        await session.sendKeys("Up");
        await session.sendKeys("Up");
        pane = await session.waitForPane(
          (current) => currentComposerLine(current).includes("/help"),
          TIMEOUT,
        );
        expect(currentComposerLine(pane)).toContain("/help");
        expect(slashMenuRows(pane)).toEqual([]);

        await session.sendKeys("Up");
        await session.sendKeys("Up");
        pane = await session.waitForPane(
          (current) => currentComposerLine(current).includes("PLAN10_PROMPT_HISTORY_SENTINEL"),
          TIMEOUT,
        );
        expect(currentComposerLine(pane)).toContain("PLAN10_PROMPT_HISTORY_SENTINEL");

        await session.sendKeys("Down");
        pane = await session.waitForPane(
          (current) => currentComposerLine(current).includes("/help"),
          TIMEOUT,
        );
        expect(slashMenuRows(pane)).toEqual([]);

        await session.sendKeys("BSpace");
        pane = await session.waitForPane(
          (current) =>
            currentComposerLine(current).includes("/hel") &&
            slashMenuRows(current).length > 0,
          TIMEOUT,
        );
        expect(currentComposerLine(pane)).toContain("/hel");
        await session.sendKeys("C-u");
        await session.waitForPane(hasEmptyComposer, TIMEOUT);
        expect(session.isAlive()).toBe(true);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  serialTest(
    "read-only prompt-history bootstrap does not create state in an unwritable home",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-prompt-history-no-create-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);
        chmodSync(home, 0o500);

        try {
          session = await TmuxSession.create({
            cwd: realpathSync(workspace),
            env: {
              ...REJECTED_GATEWAY_AUTH,
              HOME: realpathSync(home),
            },
          });
          await session.waitForText("Run /help", TIMEOUT);
          expect(existsSync(join(home, ".fx"))).toBe(false);
        } finally {
          chmodSync(home, 0o700);
        }
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    30_000,
  );

  serialTest(
    "recording can be disabled from settings",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-prompt-history-scope-"));
      try {
        const home = join(root, "home");
        const workspaceA = join(root, "workspace-a");
        const workspaceB = join(root, "workspace-b");
        mkdirSync(home);
        mkdirSync(workspaceA);
        mkdirSync(workspaceB);
        gateway = startDynamicFakeGateway(() =>
          new Response(JSON.stringify({ error: { message: "rejected" } }), {
            status: 401,
            headers: { "content-type": "application/json" },
          })
        );

        for (const [workspace, prompt] of [
          [workspaceA, "PLAN10_HISTORY_WORKSPACE_A"],
          [workspaceB, "PLAN10_HISTORY_WORKSPACE_B"],
        ] as const) {
          session = await TmuxSession.create({
            cwd: realpathSync(workspace),
            env: rejectedGatewayEnv(home, gateway),
          });
          await session.waitForText("Run /help", TIMEOUT);
          await session.sendText(prompt);
          await session.waitForText("HTTP 401", TIMEOUT);
          await session.sendText("/quit");
          await session.waitForSessionEnd(TIMEOUT);
          session = null;
        }

        const historyPath = join(home, ".fx", "history.jsonl");
        expect(readFileSync(historyPath, "utf8")).toContain(
          "PLAN10_HISTORY_WORKSPACE_A",
        );
        expect(readFileSync(historyPath, "utf8")).toContain(
          "PLAN10_HISTORY_WORKSPACE_B",
        );

        session = await TmuxSession.create({
          cwd: realpathSync(workspaceA),
          env: rejectedGatewayEnv(home, gateway),
        });
        await session.waitForText("Run /help", TIMEOUT);
        await disablePromptHistory(session, join(home, ".fx", "settings.json"));
        await session.sendText("PLAN10_HISTORY_DISABLED");
        await session.waitForText("HTTP 401", TIMEOUT);
        await session.waitForPane(hasEmptyComposer, TIMEOUT);
        await session.sendKeys("Up");
        let recalled = await session.waitForPane(
          (pane) => {
            const composer = currentComposerLine(pane);
            return (
              composer.includes("/settings") ||
              composer.includes("PLAN10_HISTORY_DISABLED")
            );
          },
          TIMEOUT,
        );
        let composer = currentComposerLine(recalled);
        expect(composer).not.toContain("PLAN10_HISTORY_DISABLED");
        expect(composer).toContain("/settings");

        await session.sendKeys("Up");
        await session.sendKeys("Up");
        recalled = await session.waitForPane(
          (pane) => {
            const current = currentComposerLine(pane);
            return (
              current.includes("/quit") ||
              current.includes("PLAN10_HISTORY_DISABLED")
            );
          },
          TIMEOUT,
        );
        composer = currentComposerLine(recalled);
        expect(composer).not.toContain("PLAN10_HISTORY_DISABLED");
        expect(composer).toContain("/quit");

        await session.sendKeys("Up");
        await session.sendKeys("Up");
        recalled = await session.waitForPane(
          (pane) => {
            const current = currentComposerLine(pane);
            return (
              current.includes("PLAN10_HISTORY_WORKSPACE_A") ||
              current.includes("PLAN10_HISTORY_DISABLED")
            );
          },
          TIMEOUT,
        );
        composer = currentComposerLine(recalled);
        expect(composer).not.toContain("PLAN10_HISTORY_DISABLED");
        expect(composer).toContain("PLAN10_HISTORY_WORKSPACE_A");
        await session.sendKeys("C-u");
        await session.waitForPane(hasEmptyComposer, TIMEOUT);
        await session.kill();
        session = null;

        const history = readFileSync(historyPath, "utf8");
        expect(history).toContain("PLAN10_HISTORY_WORKSPACE_A");
        expect(history).toContain("PLAN10_HISTORY_WORKSPACE_B");
        expect(history).toContain("/settings");
        expect(history).not.toContain("PLAN10_HISTORY_DISABLED");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    90_000,
  );

  serialTest(
    "startup scans beyond one mebibyte of newer interleaved workspace records",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-prompt-history-large-"));
      try {
        const home = join(root, "home");
        const workspaceA = join(root, "workspace-a");
        const workspaceB = join(root, "workspace-b");
        mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
        mkdirSync(workspaceA);
        mkdirSync(workspaceB);
        const workspaceARoot = realpathSync(workspaceA);
        const workspaceBRoot = realpathSync(workspaceB);

        const records: string[] = [];
        for (let index = 0; index < 100; index += 1) {
          records.push(JSON.stringify({
            schema_version: 1,
            timestamp_ms: index,
            workspace_root: workspaceARoot,
            text: `PLAN10_HISTORY_KEPT_${index.toString().padStart(3, "0")}`,
          }));
        }
        const filler = "x".repeat(2048);
        for (let index = 0; records.join("\n").length < 1_200 * 1024; index += 1) {
          records.push(JSON.stringify({
            schema_version: 1,
            timestamp_ms: 1000 + index,
            workspace_root: workspaceBRoot,
            text: filler,
          }));
        }
        writeFileSync(
          join(home, ".fx", "history.jsonl"),
          records.join("\n") + "\n",
          { mode: 0o600 },
        );
        writeFileSync(join(home, ".fx", "sessions"), "blocked\n", {
          mode: 0o600,
        });

        session = await TmuxSession.create({
          cwd: workspaceARoot,
          env: {
            ...REJECTED_GATEWAY_AUTH,
            HOME: home,
          },
        });
        await session.waitForText("Run /help", TIMEOUT);
        await session.sendKeys("Up");
        const pane = await session.waitForText("PLAN10_HISTORY_KEPT_099", TIMEOUT);
        expect(pane).toContain("PLAN10_HISTORY_KEPT_099");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  function replyGatewayEnv(
    home: string,
    gateway: ReturnType<typeof startDynamicFakeGateway>,
    traceLog: string,
  ) {
    return {
      HOME: home,
      AI_GATEWAY_API_KEY: "e2e-placeholder",
      VERCEL_OIDC_TOKEN: "",
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
      FX_TRACE_LOG: traceLog,
      FX_TRACE_SCOPES: "session,input",
      NO_COLOR: "1",
    };
  }

  function composerText(pane: string): string {
    return withoutEscapes(currentComposerLine(pane)).replace(/^┃\s?/, "").trimEnd();
  }

  function startReplyGateway() {
    let seq = 0;
    const fmt = (n: number) => `HIST_REPLY_${String(n).padStart(3, "0")}_END`;
    const gw = startDynamicFakeGateway(() => fakeGatewayFinalText(fmt(++seq)));
    let expected = 0;
    return {
      gateway: gw,
      async send(s: TmuxSession, prompt: string): Promise<string> {
        const tag = fmt(++expected);
        await s.sendText(prompt);
        await s.waitForReplyAndTurnEnd(tag, TIMEOUT);
        await s.waitForComposer(TIMEOUT);
        return tag;
      },
    };
  }

  async function readRecallOrder(s: TmuxSession, count: number): Promise<string[]> {
    await s.waitForPane(hasEmptyComposer, TIMEOUT);
    const recalled: string[] = [];
    let prev = "";
    for (let k = 0; k < count; k += 1) {
      await s.sendKeys("Up");
      if (k > 0) await s.sendKeys("Up");
      const pane = await s.waitForPane((p) => {
        const text = composerText(p);
        return text.length > 0 && text !== prev;
      }, TIMEOUT);
      prev = composerText(pane);
      recalled.push(prev);
    }
    await s.sendKeys("C-u");
    await s.waitForPane(hasEmptyComposer, TIMEOUT);
    return recalled;
  }

  async function switchViaResume(
    s: TmuxSession,
    filterText: string,
    expectedMarker: string,
  ): Promise<void> {
    await s.sendText("/resume");
    await s.waitForPane((pane) => {
      const plain = withoutEscapes(pane);
      return plain.includes("Sessions") &&
        (plain.includes("[Current workspace]") || plain.includes("[All workspaces]"));
    }, TIMEOUT);
    await s.sendLiteralText(filterText);
    await s.waitForPane((pane) => {
      const plain = withoutEscapes(pane);
      return /Sessions 1\b/.test(plain) && plain.includes(filterText);
    }, TIMEOUT);
    await s.sendKeys("Enter");
    await s.waitForPane((pane) => {
      const plain = withoutEscapes(pane);
      return !plain.includes("Sessions") &&
        plain.includes(expectedMarker) &&
        hasEmptyComposer(plain);
    }, TIMEOUT);
  }

  function modelRecord(entries: string[], text: string, cap = 100): string[] {
    if (entries.at(-1) === text) return entries;
    const next = [...entries, text];
    return next.length > cap ? next.slice(next.length - cap) : next;
  }

  function modelPromote(entries: string[], texts: string[], cap = 100): string[] {
    if (texts.length === 0) return entries;
    const rev: string[] = [];
    for (let i = texts.length - 1; i >= 0 && rev.length < cap; i -= 1) {
      if (!rev.includes(texts[i]!)) rev.push(texts[i]!);
    }
    const promoted = new Set(rev);
    const promotedLen = rev.length;
    for (let i = entries.length - 1; i >= 0 && rev.length < cap; i -= 1) {
      const text = entries[i]!;
      if (promoted.has(text)) continue;
      if (rev.length > promotedLen && rev.at(-1) === text) continue;
      rev.push(text);
    }
    rev.reverse();
    return rev;
  }

  serialTest(
    "resumed session recalls its own prompts first on startup, in-session switch, and deduplicates shared prompts",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-prompt-history-resume-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        const traceLog = join(home, "trace.log");
        const server = startReplyGateway();
        gateway = server.gateway;
        const env = replyGatewayEnv(home, gateway, traceLog);

        // Chat A
        session = await TmuxSession.create({ cwd: workspaceRoot, env });
        await session.waitForText("Run /help", TIMEOUT);
        await server.send(session, "CHAT_A_1");
        await server.send(session, "SHARED_DUP");
        await server.send(session, "CHAT_A_2");
        const [chatAId] = rootSessionIds(home);
        expect(chatAId).toBeDefined();
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;

        // Chat B in the same folder
        session = await TmuxSession.create({ cwd: workspaceRoot, env });
        await session.waitForText("Run /help", TIMEOUT);
        await server.send(session, "CHAT_B_1");
        await server.send(session, "SHARED_DUP");
        await server.send(session, "CHAT_B_2");
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        session = null;

        // Fresh new chat in the same folder keeps newest folder prompt first.
        session = await TmuxSession.create({ cwd: workspaceRoot, env });
        await session.waitForText("Run /help", TIMEOUT);
        expect(await readRecallOrder(session, 4)).toEqual([
          "/quit",
          "CHAT_B_2",
          "SHARED_DUP",
          "CHAT_B_1",
        ]);
        await session.kill();
        session = null;

        // Startup resume of Chat A promotes Chat A newest-first and deduplicates SHARED_DUP.
        session = await TmuxSession.create({
          cmd: `${shellQuote(FX_BIN)} --resume ${shellQuote(chatAId!)}`,
          cwd: workspaceRoot,
          env,
        });
        await session.waitForPane(
          (pane) => pane.includes("CHAT_A_2") && hasEmptyComposer(pane),
          TIMEOUT,
        );
        expect(await readRecallOrder(session, 6)).toEqual([
          "CHAT_A_2",
          "SHARED_DUP",
          "CHAT_A_1",
          "/quit",
          "CHAT_B_2",
          "CHAT_B_1",
        ]);

        // In-session /resume switch to Chat B promotes Chat B ahead of Chat A.
        await switchViaResume(session, "CHAT_B_1", "CHAT_B_2");
        expect(await readRecallOrder(session, 6)).toEqual([
          "CHAT_B_2",
          "SHARED_DUP",
          "CHAT_B_1",
          "/resume",
          "CHAT_A_2",
          "CHAT_A_1",
        ]);

        // Round-trip back to Chat A via /resume brings Chat A back without duplicates.
        await switchViaResume(session, "CHAT_A_1", "CHAT_A_2");
        expect(await readRecallOrder(session, 6)).toEqual([
          "CHAT_A_2",
          "SHARED_DUP",
          "CHAT_A_1",
          "/resume",
          "CHAT_B_2",
          "CHAT_B_1",
        ]);

        await session.kill();
        session = null;
        expect(existsSync(traceLog)).toBe(true);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    120_000,
  );

  serialTest(
    "fork leaves prompt history order unchanged",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-prompt-history-fork-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        const traceLog = join(home, "trace.log");
        const server = startReplyGateway();
        gateway = server.gateway;
        const env = replyGatewayEnv(home, gateway, traceLog);

        session = await TmuxSession.create({ cwd: workspaceRoot, env });
        await session.waitForText("Run /help", TIMEOUT);
        await server.send(session, "FORK_A_1");
        await server.send(session, "FORK_A_2");
        const beforeCount = rootSessionIds(home).length;

        await session.sendText("/fork");
        await session.waitForPane((pane) => pane.includes("enter fork"), TIMEOUT);
        await session.sendKeys("Enter");
        await session.waitForPane(
          (pane) =>
            !pane.includes("enter fork") &&
            hasEmptyComposer(pane) &&
            rootSessionIds(home).length > beforeCount,
          TIMEOUT,
        );

        // /fork did not promote FORK_A_2 ahead of the /fork command.
        expect(await readRecallOrder(session, 3)).toEqual([
          "/fork",
          "FORK_A_2",
          "FORK_A_1",
        ]);
        await session.kill();
        session = null;
        expect(existsSync(traceLog)).toBe(true);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    60_000,
  );

  serialTest(
    "fuzz: randomized prompt, resume, and new-session steps match Up-arrow recall model",
    async () => {
      const root = mkdtempSync(join(tmpdir(), "fx-prompt-history-fuzz-"));
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        mkdirSync(home);
        mkdirSync(workspace);
        const workspaceRoot = realpathSync(workspace);
        const traceLog = join(home, "trace.log");
        const server = startReplyGateway();
        gateway = server.gateway;
        const env = replyGatewayEnv(home, gateway, traceLog);

        let seed = 0x51a7beef >>> 0;
        const nextU32 = () => {
          seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
          return seed;
        };
        const overlap = ["OV_ALPHA", "OV_BETA", "OV_GAMMA", "OV_DELTA", "OV_EPSILON"];

        type Chat = { root: string; prompts: string[]; lastReply: string };
        const chats: Chat[] = [];
        let active: Chat | null = null;
        let model: string[] = [];

        session = await TmuxSession.create({ cwd: workspaceRoot, env });
        await session.waitForText("Run /help", TIMEOUT);

        const startNewChat = async (rootPrompt: string) => {
          if (active !== null) {
            const prevReply = active.lastReply;
            await session!.sendText("/new");
            await session!.waitForPane(
              (pane) =>
                !withoutEscapes(pane).includes(prevReply) &&
                hasEmptyComposer(pane),
              TIMEOUT,
            );
            model = modelRecord(model, "/new");
            active = null;
          }
          const reply = await server.send(session!, rootPrompt);
          model = modelRecord(model, rootPrompt);
          const chat: Chat = { root: rootPrompt, prompts: [rootPrompt], lastReply: reply };
          chats.push(chat);
          active = chat;
        };

        // Seed 3 sessions with distinct root prompts for unambiguous picker filtering.
        for (let i = 0; i < 3; i += 1) {
          await startNewChat(`FUZZ_ROOT_${i}_END`);
        }

        let uniqueCounter = 0;
        for (let step = 0; step < 20; step += 1) {
          const roll = nextU32() % 10;
          if (roll < 5 && active !== null) {
            const prompt = (nextU32() % 3 === 0)
              ? overlap[nextU32() % overlap.length]!
              : `FUZZ_STEP_${String(uniqueCounter++).padStart(2, "0")}_END`;
            active.lastReply = await server.send(session, prompt);
            model = modelRecord(model, prompt);
            active.prompts.push(prompt);
          } else if (roll < 9) {
            const candidates = chats.filter((c) => c !== active);
            const target = candidates[nextU32() % candidates.length]!;
            await switchViaResume(session, target.root, target.lastReply);
            model = modelRecord(model, "/resume");
            model = modelPromote(model, target.prompts);
            active = target;
          } else {
            await startNewChat(`FUZZ_NEW_${String(uniqueCounter++).padStart(2, "0")}_END`);
          }

          const checkLen = Math.min(6, model.length);
          const expected = model.slice(model.length - checkLen).reverse();
          const actual = await readRecallOrder(session, checkLen);
          expect(actual).toEqual(expected);
        }

        await session.kill();
        session = null;
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
    180_000,
  );
});
