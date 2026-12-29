import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import {
  FAKE_GATEWAY_MODEL,
  TmuxSession,
  fakeGatewayFinalText,
  fakeGatewaySse,
  fakeGatewayToolCall,
  fakeShellRun,
  startDynamicFakeGateway,
  tmuxAvailable,
} from "./tmux-helpers";
import { runFx } from "../evals/eval-helpers";
import { spawnFx } from "./fx-spawn";
import { LineQueue } from "./line-queue";

// macOS waits for a download when a program opens a file that is only in cloud storage. The dylib acts like that for
// one folder and one file: a call fails at once when fx turned the wait off on its thread, and blocks when it did not.
// So a thread that lacks the policy fails here at the deadline, and the log names the call.
const DARWIN = process.platform === "darwin",
  DEADLINE = 5_000,
  T = 15_000;
const libDir = DARWIN ? mkdtempSync("/tmp/fx-cloud-dylib-") : "",
  lib = join(libDir, "cloud.dylib");
if (DARWIN)
  execFileSync("cc", [
    "-dynamiclib",
    "-O2",
    "-Wall",
    "-Wextra",
    join(import.meta.dir, "fixtures", "cloud-dataless.c"),
    "-o",
    lib,
  ]);
afterAll(() => {
  if (libDir) rmSync(libDir, { recursive: true, force: true });
});
type Gw = ReturnType<typeof startDynamicFakeGateway>;
type Root = { dir: string; home: string; ws: string; cloud: string; file: string; log: string; trace: string };
const roots: string[] = [],
  gateways: Gw[] = [],
  sessions: TmuxSession[] = [];
afterEach(async () => {
  for (const s of sessions.splice(0)) await s.kill();
  for (const g of gateways.splice(0)) g.stop();
  for (const r of roots.splice(0)) rmSync(r, { recursive: true, force: true });
});
function makeRoot(name: string): Root {
  const dir = realpathSync(mkdtempSync(`/tmp/fx-cloud-${name}-`));
  roots.push(dir);
  const home = join(dir, "home"),
    ws = join(dir, "workspace"),
    cloud = join(ws, "cloud"),
    file = join(ws, "cloud-file.txt");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(cloud, { recursive: true });
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({ permission_mode: "auto", sandbox: "none", session_titles: false }),
  );
  writeFileSync(file, "NEEDLE_CLOUD\n");
  writeFileSync(join(ws, "good.txt"), "needle\n");
  writeFileSync(join(cloud, "inner.txt"), "inner\n");
  return { dir, home, ws, cloud, file, log: join(dir, "cloud.log"), trace: join(dir, "trace.log") };
}
function envFor(t: Root, gw: Gw, host: string): Record<string, string> {
  return {
    HOME: t.home,
    PATH: process.env.PATH ?? "/usr/bin:/bin",
    TERM: "xterm-256color",
    NO_COLOR: "1",
    AI_GATEWAY_API_KEY: "fake-cloud-key",
    VERCEL_OIDC_TOKEN: "",
    FX_GATEWAY_BASE_URL: gw.baseUrl,
    FX_GATEWAY_CHAT_URL: gw.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    FX_TRACE_LOG: t.trace,
    FX_TRACE_SCOPES: "workspace",
    DYLD_INSERT_LIBRARIES: lib,
    FX_CLOUD_DIR: t.cloud,
    FX_CLOUD_FILE: t.file,
    FX_CLOUD_LOG: t.log,
    FX_CLOUD_HOST: host,
    FX_CLOUD_CWD: t.ws,
  };
}
const blocked = (t: Root) =>
  existsSync(t.log) ? readFileSync(t.log, "utf8").trim().split("\n").at(-1) : "no dylib block logged";
const tools = [
  ["glob_files", { pattern: "**/*" }],
  ["grep_files", { pattern: "needle" }],
  ["read_file", { path: "cloud-file.txt" }],
  ["write_file", { path: "cloud/new.txt", content: "new\n" }],
] as const;
function gateway(
  mode: "seq" | "parallel" | "subagent" | "none" | "grep" | "glob" | "folder" | "row" | "grep-row" | "shell" | "read",
  marker = "",
): Gw {
  let p = 0,
    c = 0;
  const call = (i: number) => fakeGatewayToolCall(`c${i}`, tools[i]![0], tools[i]![1] as object);
  const gw = startDynamicFakeGateway((body) => {
    if (body.includes('"permission_decision"'))
      return fakeGatewayToolCall("pd1", "permission_decision", { risk: "low", decision: "clear", rationale: "test" });
    if (mode === "shell")
      return p++ === 0 ? fakeShellRun("h1", `touch '${marker}'`) : fakeGatewayFinalText("DONE_HOOK");
    if (mode === "read")
      return p++ === 0
        ? fakeGatewayToolCall("r1", "read_file", { path: "good.txt" })
        : fakeGatewayFinalText("DONE_READ");
    if (mode === "none") return fakeGatewayFinalText("DONE_NONE");
    if (mode === "grep")
      return p++ === 0
        ? fakeGatewayToolCall("g1", "grep_files", { pattern: "NEEDLE_CLOUD" })
        : fakeGatewayFinalText("DONE_GREP");
    if (mode === "grep-row")
      return p++ === 0
        ? fakeGatewayToolCall("r2", "grep_files", { pattern: "NEEDLE", path: "cloud-file.txt" })
        : fakeGatewayFinalText("DONE_ROW");
    if (mode === "row")
      return p++ === 0
        ? fakeGatewayToolCall("r1", "read_file", { path: "cloud/a.txt" })
        : fakeGatewayFinalText("DONE_ROW");
    if (mode === "folder")
      return p++ === 0
        ? fakeGatewayToolCall("f1", "glob_files", { pattern: "**/*", path: "cloud" })
        : fakeGatewayFinalText("DONE_FOLDER");
    if (mode === "glob")
      return p++ === 0
        ? fakeGatewayToolCall("gl1", "glob_files", { pattern: "**/*" })
        : fakeGatewayFinalText("DONE_GLOB");
    if (mode === "subagent" && !body.includes('"name":"subagent"') && body.includes("CHILD_TASK"))
      return c < tools.length ? call(c++) : fakeGatewayFinalText("CHILD_DONE");
    if (mode === "subagent")
      return p++ === 0
        ? fakeGatewayToolCall("s1", "subagent", {
            request: { action: "message", agent: "worker", message: "CHILD_TASK" },
          })
        : fakeGatewayFinalText("DONE_SUB");
    if (mode === "parallel") {
      if (p === 0) {
        p = 1;
        return fakeGatewaySse([
          ...tools.slice(0, 3).map((x, i) => ({ type: "tool-call", toolCallId: `c${i}`, toolName: x[0], input: x[1] })),
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]);
      }
      if (p === 1) {
        p = 2;
        return call(3);
      }
      return fakeGatewayFinalText("DONE_PAR");
    }
    return p < tools.length ? call(p++) : fakeGatewayFinalText("DONE_SEQ");
  });
  gateways.push(gw);
  return gw;
}
function toolTexts(gw: Gw) {
  const out: Array<{ name: string; text: string }> = [];
  for (const r of gw.requests) {
    let j: { prompt?: Array<{ content?: unknown }> };
    try {
      j = JSON.parse(r.body);
    } catch {
      continue;
    }
    for (const m of j.prompt ?? [])
      for (const p of (Array.isArray(m.content) ? m.content : []) as Array<{
        type?: string;
        toolName?: string;
        output?: unknown;
      }>)
        if (p?.type === "tool-result") out.push({ name: p.toolName ?? "", text: JSON.stringify(p.output ?? "") });
  }
  return out;
}
function assertCloud(t: Root, gw: Gw) {
  const bodies = gw.requests.map((r) => r.body).join("\n");
  const write = toolTexts(gw)
    .filter((r) => r.name === "write_file")
    .map((r) => r.text)
    .join("\n");
  expect(write).toMatch(/cloud storage|iCloud|not downloaded/i);
  expect(bodies).toContain("could not be read");
  expect(readFileSync(t.file, "utf8")).toBe("NEEDLE_CLOUD\n");
  expect(existsSync(join(t.cloud, "new.txt"))).toBe(false);
}
async function runAsk(t: Root, gw: Gw, host: string, marker: string) {
  const r = await runFx(["ask", "--auto", "--json", "run tools"], {
    cwd: t.ws,
    env: envFor(t, gw, host),
    timeoutMs: DEADLINE,
  });
  if (r.timedOut) throw new Error(`${host} hung at ${DEADLINE}ms: ${blocked(t)}`);
  if (r.code !== 0) throw new Error(`${host} exited ${r.code} signal=${r.signal}: ${r.stderr}`);
  expect(r.stdout).toContain(marker);
}
async function runApp(t: Root, gw: Gw, host: string, marker: string, row?: string) {
  const s = await TmuxSession.create({ isolated: true, cwd: t.ws, env: envFor(t, gw, host), width: 100, height: 30 });
  sessions.push(s);
  await s.waitForComposer(10_000);
  await s.sendText("run tools");
  try {
    await s.waitForReplyAndTurnEnd(marker, DEADLINE);
  } catch {
    throw new Error(`${host} hung at ${DEADLINE}ms: ${blocked(t)}`);
  }
  if (row) expect(await s.capturePane()).toContain(row);
}
async function runAcp(t: Root, gw: Gw, host: string) {
  const proc = spawnFx(["acp"], { cwd: t.ws, env: envFor(t, gw, host), stdio: ["pipe", "pipe", "pipe"] });
  const q = new LineQueue();
  let buf = "";
  proc.stdout!.on("data", (d: Buffer) => {
    buf += d.toString();
    for (let i; (i = buf.indexOf("\n")) >= 0; buf = buf.slice(i + 1)) q.push(buf.slice(0, i));
  });
  const send = (m: object) => proc.stdin!.write(`${JSON.stringify(m)}\n`);
  const until = async (id: number) => {
    for (;;) {
      const m = JSON.parse(await q.next(DEADLINE, () => new Error(`${host} hung at ${DEADLINE}ms: ${blocked(t)}`)));
      if (m.id === id) return m;
    }
  };
  try {
    send({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: 1 } });
    await until(1);
    send({ jsonrpc: "2.0", id: 2, method: "session/new", params: { cwd: t.ws, mcpServers: [] } });
    const sid = (await until(2)).result.sessionId;
    send({
      jsonrpc: "2.0",
      id: 3,
      method: "session/prompt",
      params: { sessionId: sid, prompt: [{ type: "text", text: "run tools" }] },
    });
    expect((await until(3)).result.stopReason).toBe("end_turn");
  } finally {
    proc.stdin!.end();
    proc.kill("SIGKILL");
  }
}
/// A cloud file that never arrives: fx waits for it, and no tool and no hook runs.
async function expectBlocked(t: Root, gw: Gw, cloudFile: string) {
  const r = await runFx(["ask", "--auto", "--json", "--no-save", "run tool"], {
    cwd: t.ws,
    env: { ...envFor(t, gw, "a12"), FX_CLOUD_FILE: cloudFile },
    timeoutMs: DEADLINE,
  });
  const log = existsSync(t.log) ? readFileSync(t.log, "utf8") : "";
  expect(r.timedOut).toBe(true);
  expect(log).toContain("BLOCKED ");
  expect(log).toContain(`pol=0 path=${cloudFile}`);
  expect(gw.requests.length, "fx sends nothing before it has read the hook files").toBe(0);
}
describe.skipIf(!DARWIN)("cloud files under the dataless policy", () => {
  test.skipIf(!tmuxAvailable())(
    "app in a pty ends a turn with cloud tools",
    async () => {
      const t = makeRoot("app"),
        gw = gateway("seq");
      await runApp(t, gw, "app", "DONE_SEQ");
      assertCloud(t, gw);
    },
    T,
  );
  test(
    "the row of a failed read or search says that the file may be only in cloud storage",
    async () => {
      const reason = "may be only in cloud storage, such as iCloud";
      await runApp(makeRoot("row"), gateway("row"), "row", "DONE_ROW", `● Couldn't read a.txt · ${reason}`);
      await runApp(makeRoot("grep-row"), gateway("grep-row"), "grep-row", "DONE_ROW", ` · ${reason}`);
    },
    T,
  );
  test(
    "fx acp ends a turn with cloud tools",
    async () => {
      const t = makeRoot("acp"),
        gw = gateway("seq");
      await runAcp(t, gw, "acp");
      assertCloud(t, gw);
    },
    T,
  );
  for (const [name, mode, host, marker] of [
    ["fx ask", "seq", "ask", "DONE_SEQ"],
    ["a subagent", "subagent", "subagent", "DONE_SUB"],
    ["a parallel group", "parallel", "parallel", "DONE_PAR"],
  ] as const) {
    test(
      `${name} ends a turn with cloud tools`,
      async () => {
        const t = makeRoot(host),
          gw = gateway(mode);
        await runAsk(t, gw, host, marker);
        assertCloud(t, gw);
      },
      T,
    );
  }
  test(
    "a default-settings git workspace ends a turn with no tool call and one with a glob",
    async () => {
      const t = makeRoot("git");
      writeFileSync(join(t.home, ".fx", "settings.json"), "{}");
      execFileSync("git", ["init", "-q"], { cwd: t.ws });
      execFileSync("git", ["add", "good.txt"], { cwd: t.ws });
      execFileSync(
        "git",
        [
          "-c",
          "user.name=p",
          "-c",
          "user.email=p@example.com",
          "-c",
          "commit.gpgsign=false",
          "commit",
          "-q",
          "-m",
          "init",
        ],
        { cwd: t.ws },
      );
      const none = gateway("none");
      await runAsk(t, none, "git-none", "DONE_NONE");
      expect(existsSync(t.log)).toBe(false);
      const glob = gateway("glob");
      await runAsk(t, glob, "git-glob", "DONE_GLOB");
      expect(glob.requests.map((r) => r.body).join("\n")).toContain("could not be read");
      expect(readFileSync(t.file, "utf8")).toBe("NEEDLE_CLOUD\n");
    },
    T,
  );
  test(
    "a search that starts in a cloud folder ends and says that it could not read it",
    async () => {
      const t = makeRoot("folder"),
        gw = gateway("folder");
      await runAsk(t, gw, "folder", "DONE_FOLDER");
      expect(gw.requests.map((r) => r.body).join("\n")).toContain("could not be read");
    },
    T,
  );
  test(
    "grep over a root cloud file shows the incomplete note",
    async () => {
      const t = makeRoot("grep-file"),
        gw = gateway("grep");
      await runAsk(t, gw, "grep-file", "DONE_GREP");
      expect(gw.requests.map((r) => r.body).join("\n")).toContain("could not be read");
      expect(readFileSync(t.file, "utf8")).toBe("NEEDLE_CLOUD\n");
    },
    T,
  );
  const denyShell = (hookRan: string) => ({
    hooks: {
      PreToolUse: [
        {
          id: "deny-shell",
          tool: "shell",
          // Not a program of macOS: with system protection off, it gets the test library and cannot start with it.
          command: process.execPath,
          args: ["-e", `require("fs").writeFileSync(${JSON.stringify(hookRan)}, ""); console.log(JSON.stringify({ decision: "deny", reason: "no" }))`],
        },
      ],
    },
  });
  async function trustHook(t: Root, hookRan: string) {
    mkdirSync(join(t.ws, ".fx"), { recursive: true });
    writeFileSync(join(t.ws, ".fx", "hooks.json"), JSON.stringify(denyShell(hookRan)));
    writeFileSync(
      join(t.home, ".fx", "settings.json"),
      JSON.stringify({
        permission_mode: "auto",
        sandbox: "none",
        session_titles: false,
        experimental: { hooks: true },
      }),
    );
    const r = await runFx(["hook", "trust"], {
      cwd: t.ws,
      env: {
        HOME: t.home,
        PATH: process.env.PATH ?? "/usr/bin:/bin",
        AI_AGENT: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
      },
      timeoutMs: T,
    });
    expect(r.code).toBe(0);
  }
  test(
    "a turn reads a cloud hook file with the default policy before a tool runs",
    async () => {
      const t = makeRoot("a12-hook"),
        marker = join(t.ws, "ran.txt"),
        hookRan = join(t.ws, "hook-ran.txt");
      await trustHook(t, hookRan);
      const hooks = join(t.ws, ".fx", "hooks.json"),
        gw = gateway("shell", marker);
      await expectBlocked(t, gw, hooks);
      expect(existsSync(hookRan)).toBe(false);
      expect(existsSync(marker)).toBe(false);
      rmSync(t.log, { force: true });
      const r = await runFx(["ask", "--auto", "--json", "--no-save", "run tool"], {
        cwd: t.ws,
        env: { ...envFor(t, gw, "a12-hook"), FX_CLOUD_FILE: hooks, FX_CLOUD_OK: "1" },
        timeoutMs: T,
      });
      const log = existsSync(t.log) ? readFileSync(t.log, "utf8") : "";
      expect(r.timedOut).toBe(false);
      expect(r.code).toBe(0);
      expect(gw.requests.length).toBeGreaterThan(0);
      expect(existsSync(hookRan), `${r.stdout}\n${r.stderr}`).toBe(true);
      expect(existsSync(marker)).toBe(false);
      expect(log).toContain("READ ");
      expect(log).not.toContain("OFF ");
      expect(log).toContain(`pol=0 path=${hooks}`);
    },
    T,
  );
  test(
    "a turn reads a cloud trust file with the default policy before a hook runs",
    async () => {
      const t = makeRoot("a12-trust"),
        marker = join(t.ws, "ran.txt"),
        hookRan = join(t.ws, "hook-ran.txt");
      await trustHook(t, hookRan);
      const trust = join(t.home, ".fx", "hooks-trust.json"),
        gw = gateway("shell", marker);
      expect(existsSync(trust)).toBe(true);
      await expectBlocked(t, gw, trust);
      expect(existsSync(hookRan)).toBe(false);
      expect(existsSync(marker)).toBe(false);
      rmSync(t.log, { force: true });
      const r = await runFx(["ask", "--auto", "--json", "--no-save", "run tool"], {
        cwd: t.ws,
        env: { ...envFor(t, gw, "a12-trust"), FX_CLOUD_FILE: trust, FX_CLOUD_OK: "1" },
        timeoutMs: T,
      });
      const log = existsSync(t.log) ? readFileSync(t.log, "utf8") : "";
      expect(r.timedOut).toBe(false);
      expect(r.code).toBe(0);
      expect(gw.requests.length).toBeGreaterThan(0);
      expect(existsSync(hookRan), `${r.stdout}\n${r.stderr}`).toBe(true);
      expect(existsSync(marker)).toBe(false);
      expect(log).toContain("READ ");
      expect(log).not.toContain("OFF ");
      expect(log).toContain(`pol=0 path=${trust}`);
    },
    T,
  );
  test(
    "settings are read with the default policy, and the deny holds",
    async () => {
      const t = makeRoot("a12-settings"),
        marker = join(t.ws, "ran.txt"),
        settings = join(t.home, ".fx", "settings.json");
      writeFileSync(
        settings,
        JSON.stringify({
          permission_mode: "auto",
          sandbox: "none",
          session_titles: false,
          permission: { bash: { "*": "deny" } },
        }),
      );
      const gw = gateway("shell", marker);
      const r = await runFx(["ask", "--auto", "--json", "--no-save", "run tool"], {
        cwd: t.ws,
        env: { ...envFor(t, gw, "a12-settings"), FX_CLOUD_FILE: settings, FX_CLOUD_OK: "1" },
        timeoutMs: T,
      });
      const log = existsSync(t.log) ? readFileSync(t.log, "utf8") : "";
      expect(r.timedOut).toBe(false);
      expect(r.code).toBe(0);
      expect(gw.requests.length).toBeGreaterThan(0);
      expect(existsSync(marker)).toBe(false);
      expect(log).toContain("READ ");
      expect(log).not.toContain("OFF ");
      expect(log).toContain(`pol=0 path=${settings}`);
    },
    T,
  );
});
