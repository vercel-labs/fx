// ConfigEdit: the real `fx mcp add`, `remove` and `list --json`, each scenario
// in its own HOME and workspace, over the files the commands edit: the
// profile's ~/.fx/mcp.json and the workspace's .fx/mcp.json. The harness records
// what it saw of each command (its outcome from fx's own words, whether the
// file's bytes changed) and what `list` loads, and checked against
// ConfigEdit.tla. A test named "guard:" holds on the code before the reader
// check. "fault:", "crash:" and "stress:" tests drive the same commands at the
// edges and past normal size, and are not checked by TLC.
import { expect, test } from "bun:test";
import { createHash } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { artifacts, binary, targetHelpers } from "../lib/context";
import { fixture, fxEnv, runFx, save, waitFor, type Fixture, type Ran } from "./driver";
import { checkTrace, type TraceRecord, type Value } from "./trace";

type Cls = "ok" | "bad" | "auth";
type File = "profile" | "project";
const NAMES = ["a", "b", "c"];
const MODEL: Record<string, Value> = { ObsNames: NAMES, ObsClasses: ["ok", "bad", "auth"], ObsChecked: true, ObsKeyScan: "complete", ObsGuardRemove: true, ObsAtomic: true, ObsDeep: true };

const OK_URL = "https://ok.example/mcp";
const BAD_URL = "http://example.com/mcp";
const entryOf = (cls: Cls) => ({
  type: "http",
  url: cls === "bad" ? BAD_URL : OK_URL,
  ...(cls === "auth" ? { headers: { Authorization: "Bearer abc" } } : {}),
});
const argsOf = (cls: Cls) => (cls === "bad" ? [BAD_URL] : cls === "auth" ? [OK_URL, "--header", "Authorization=Bearer abc"] : [OK_URL]);

/** The files before a scenario's first command, as the model describes them. */
interface Spec {
  st: "absent" | "ok" | "deep" | "broken";
  ent?: Partial<Record<string, Cls>>;
  /** The profile's misspelled servers key: after the real one, after 70 other keys, or holding 64 entries that aren't servers first. */
  typo?: "key" | "last" | "wide";
  /** The server the misspelled key holds: a name of NAMES, or (by default) one that isn't. */
  holds?: string;
  both?: boolean;
  /** Over 64 top-level keys, with no misspelled key. */
  big?: boolean;
}

/** An unrelated key nested past the limit an edit writes back (64 levels) and past the 256 the JSON writer holds. */
const DEEP_LEVELS = 300;
const nested = (levels: number): unknown => Array.from({ length: levels }).reduce<unknown>((inner) => [inner], []);

const fillers = (count: number) => Object.fromEntries(Array.from({ length: count }, (_, i) => [`note${i}`, i]));

function documentOf(spec: Spec): Record<string, unknown> {
  const servers = Object.fromEntries(Object.entries(spec.ent ?? {}).map(([name, cls]) => [name, entryOf(cls!)]));
  const doc: Record<string, unknown> = {};
  if (spec.big || spec.typo === "last") Object.assign(doc, fillers(70));
  doc.mcpServers = servers;
  if (spec.both) doc.mcp = {};
  if (spec.typo === "key" || spec.typo === "last") doc.mcp_servers = { [spec.holds ?? "z"]: { command: "x" } };
  if (spec.st === "deep") doc.notes = nested(DEEP_LEVELS);
  if (spec.typo === "wide") doc.servers = { ...Object.fromEntries(Array.from({ length: 64 }, (_, i) => [`n${i}`, i])), [spec.holds ?? "real"]: { command: "y" } };
  return doc;
}

const sha = (path: string) => (existsSync(path) ? createHash("sha256").update(readFileSync(path)).digest("hex") : "absent");

class Scenario {
  readonly f: Fixture;
  readonly records: TraceRecord[] = [];
  readonly paths: Record<File, string>;
  constructor(name: string, profile: Spec, project: Spec) {
    this.f = fixture(artifacts, name);
    this.paths = { profile: join(this.f.home, ".fx", "mcp.json"), project: join(this.f.workspace, ".fx/mcp.json") };
    const model = (file: File, spec: Spec) => ({
      st: spec.st,
      // What the misspelled key holds, as the model says it: nothing, a server of NAMES, or another one.
      typo: file === "profile" && spec.typo ? (spec.holds && NAMES.includes(spec.holds) ? spec.holds : "other") : "no-typo",
      both: file === "profile" && !!spec.both,
      big: file === "profile" && (!!spec.big || spec.typo === "last" || spec.typo === "wide"),
      ent: Object.fromEntries(NAMES.map((n) => [n, spec.ent?.[n] ?? "none"])),
    });
    for (const [file, spec] of [["profile", profile], ["project", project]] as const) {
      if (spec.st !== "absent") mkdirSync(dirname(this.paths[file]), { recursive: true });
      if (spec.st === "broken") writeFileSync(this.paths[file], "{ nope");
      if (spec.st === "ok" || spec.st === "deep") writeFileSync(this.paths[file], JSON.stringify(documentOf(spec)), { mode: file === "profile" ? 0o600 : 0o644 });
    }
    this.records.push({ event: "init", data: { profile: model("profile", profile), project: model("project", project) } });
  }

  run = (args: string[]): Promise<Ran> => runFx(binary, this.f, args, fxEnv(this.f), 60_000);

  async add(file: File, name: string, cls: Cls) {
    const before = sha(this.paths[file]);
    const ran = await this.run(["mcp", "add", "--no-login", ...(file === "project" ? ["--project"] : []), name, ...argsOf(cls)]);
    const outcome = ran.stdout.startsWith("Added ") ? "added" : ran.stderr.startsWith("Couldn't add ") ? "refused" : `unexpected: ${ran.stdout}${ran.stderr}`;
    expect(outcome === "added" ? ran.code === 0 : ran.code === 1).toBe(true);
    this.records.push({ event: "add", data: { file, name, class: cls, outcome, same: sha(this.paths[file]) === before } });
    return ran;
  }

  async remove(file: File, name: string) {
    const before = sha(this.paths[file]);
    const ran = await this.run(["mcp", "remove", file === "project" ? "--project" : "--global", name]);
    const outcome = ran.stdout.startsWith("Removed ") ? "removed" : ran.stderr.startsWith("Couldn't remove ") ? "refused" : ran.stderr.startsWith("No MCP server named ") ? (ran.stderr.trimEnd().includes("\n") ? "hinted" : "missing") : `unexpected: ${ran.stdout}${ran.stderr}`;
    expect(outcome === "removed" ? ran.code === 0 : ran.code === 1).toBe(true);
    // The hint is one more line, and it names the file and the key.
    if (outcome === "hinted") expect(ran.stderr.trimEnd().split("\n")[1]).toMatch(/^\S+ is in ~\/\.fx\/mcp\.json, but the key (that starts with )?"[^"]*"/);
    this.records.push({ event: "remove", data: { file, name, outcome, same: sha(this.paths[file]) === before } });
    return ran;
  }

  async list(file: File) {
    const ran = await this.run(["mcp", "list", "--json"]);
    expect(ran.code).toBe(0);
    const servers = JSON.parse(ran.stdout).servers as { name: string; source: string }[];
    const loaded = servers.filter((s) => s.source === file && NAMES.includes(s.name)).map((s) => s.name).sort();
    this.records.push({ event: "list", data: { file, loaded } });
    return loaded;
  }

  /** What `fx status --json` lists from the file, and the entries of it that its configuration issues note as skipped. */
  async inspect(file: File) {
    const ran = await this.run(["status", "--json"]);
    expect(ran.code, ran.stderr).toBe(0);
    const mcp = JSON.parse(ran.stdout).mcp as { servers: { name: string; source: string }[]; configuration_issues: string[] };
    // The project's servers have the source "workspace".
    const source = file === "profile" ? "profile" : "workspace";
    const shown = mcp.servers.filter((server) => server.source === source && NAMES.includes(server.name)).map((server) => server.name).sort();
    const noted = mcp.configuration_issues
      .flatMap((issue) => {
        const found = /^(~\/\.fx\/mcp\.json|\.fx\/mcp\.json) server '([^']+)' was skipped/.exec(issue);
        return found && (found[1] === "~/.fx/mcp.json") === (file === "profile") ? [found[2]!] : [];
      })
      .sort();
    this.records.push({ event: "inspect", data: { file, shown, noted } });
    return { shown, noted };
  }

  /**
   * The servers a real `fx acp` session that asks for the profile's servers (`_meta.fx.profileMcpServers`) lists: the
   * names the model's first request holds in its list of MCP servers. The session's project servers are left out, as
   * a project server runs only once the person approves it.
   */
  async acp() {
    const { startFakeGateway, fakeGatewayFinalText } = await targetHelpers();
    const model = "openai/gpt-5";
    const gateway = startFakeGateway([fakeGatewayFinalText("ACP_LIST_DONE")], { models: [{ id: model, type: "language", tags: ["tool-use"] }] });
    const child = Bun.spawn([binary, "acp"], {
      cwd: this.f.workspace,
      env: fxEnv(this.f, { VERCEL_OIDC_TOKEN: "", FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: model }),
      stdin: "pipe",
      stdout: "pipe",
      stderr: "pipe",
    });
    const decoder = new TextDecoder();
    const reader = child.stdout.getReader();
    let buffer = "";
    const readLine = async (): Promise<string> => {
      while (!buffer.includes("\n")) {
        // A session that never answers ends with the test's own timeout, and the `finally` stops it.
        const next = await reader.read();
        if (next.done) throw new Error("fx acp ended before it answered");
        buffer += decoder.decode(next.value);
      }
      const at = buffer.indexOf("\n");
      const line = buffer.slice(0, at);
      buffer = buffer.slice(at + 1);
      return line;
    };
    const rpc = async (id: number, method: string, params: unknown): Promise<any> => {
      child.stdin.write(JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n");
      await child.stdin.flush();
      for (;;) {
        const message = JSON.parse(await readLine());
        if (message.id === id) return message;
      }
    };
    try {
      expect((await rpc(1, "initialize", { protocolVersion: 1 })).error).toBeUndefined();
      const created = await rpc(2, "session/new", { cwd: this.f.workspace, mcpServers: [], _meta: { fx: { profileMcpServers: true } } });
      expect(created.error).toBeUndefined();
      const prompt = rpc(3, "session/prompt", { sessionId: created.result.sessionId, prompt: [{ type: "text", text: "List the servers." }] });
      const body = await waitFor("the model's first request", () => gateway.requests[0]?.body, 30_000);
      await prompt;
      writeFileSync(join(this.f.base, "acp-model-request.json"), body);
      const strings: string[] = [];
      const walk = (value: unknown) => {
        if (typeof value === "string") strings.push(value);
        else if (Array.isArray(value)) value.forEach(walk);
        else if (value && typeof value === "object") Object.values(value).forEach(walk);
      };
      walk(JSON.parse(body));
      const shown = [...new Set(strings.flatMap((text) => [...text.matchAll(/^- ([a-z])$/gm)].map((found) => found[1]!)).filter((name) => NAMES.includes(name)))].sort();
      this.records.push({ event: "acp", data: { file: "profile", shown } });
      return shown;
    } finally {
      child.kill();
      gateway.stop();
    }
  }

  /** The harness edits a file itself, as an editor would, without fx's lock. */
  tamper(kind: string, file: File, name = "a", cls: Cls = "ok") {
    const path = this.paths[file];
    // Only the kinds that edit a document read it; the others replace the file.
    const replaces = ["breaks", "repairs", "deletes"].includes(kind);
    const doc = !replaces && existsSync(path) ? (JSON.parse(readFileSync(path, "utf8")) as Record<string, unknown>) : {};
    const write = () => writeFileSync(path, JSON.stringify(doc));
    switch (kind) {
      // The key holds the server `name` when that is one of NAMES, and a server that isn't one of them otherwise.
      case "typo_appears": doc.mcp_servers = { [NAMES.includes(name) ? name : "z"]: { command: "x" } }; write(); break;
      case "typo_fixed": for (const key of ["mcp_servers", "servers"]) delete doc[key]; write(); break;
      case "grows": Object.assign(doc, fillers(70)); write(); break;
      case "both_appear": doc.mcp = {}; write(); break;
      case "both_merged": delete doc.mcp; write(); break;
      case "hand": ((doc.mcpServers ??= {}) as Record<string, unknown>)[name] = entryOf(cls); write(); break;
      case "deepens": doc.notes = nested(DEEP_LEVELS); write(); break;
      case "flattens": delete doc.notes; write(); break;
      case "breaks": writeFileSync(path, "{ nope"); break;
      case "repairs": writeFileSync(path, "{}"); break;
      case "deletes": rmSync(path, { force: true }); break;
      default: throw new Error(`no tamper ${kind}`);
    }
    this.records.push({ event: "tamper", data: { kind, file, name, class: cls } });
  }

  async verify(): Promise<void> {
    const verdict = await checkTrace({ module: "ConfigEdit", records: this.records, dir: join(this.f.base, "trace"), constants: MODEL });
    save(join(this.f.base, "verdict.json"), verdict);
    expect(verdict.verdict).toBe("ACCEPTED");
  }
}

let pathFault: string | null = null;
/** tests/tla/drivers/lib/path-fault.c, built once per run: fails every rename inside a folder, and records each hit. */
function pathFaultLibrary(): string {
  if (pathFault) return pathFault;
  const library = join(artifacts, "path-fault.dylib");
  const built = Bun.spawnSync(["clang", "-dynamiclib", "-O2", "-Wall", "-Wextra", join(import.meta.dirname, "../lib/path-fault.c"), "-o", library]);
  if (built.exitCode !== 0) throw new Error(`building the path fault failed: ${built.stderr.toString()}`);
  return (pathFault = library);
}

const NONE: Spec = { st: "absent" };
const EMPTY: Spec = { st: "ok" };

test("guard: entries the reader loads go in and out of clean files, and a name already there is refused", async () => {
  const s = new Scenario("config-edit-clean", EMPTY, NONE);
  await s.add("profile", "a", "ok");
  await s.list("profile");
  await s.add("profile", "a", "ok");
  await s.add("project", "c", "auth");
  await s.list("project");
  await s.remove("profile", "a");
  await s.remove("profile", "a");
  await s.list("profile");
  await s.verify();
}, 240_000);

test("guard: a profile that isn't JSON, or has both keys, refuses an add and finds nothing to remove, until it is fixed", async () => {
  const s = new Scenario("config-edit-unreadable", { st: "broken" }, EMPTY);
  await s.add("profile", "a", "ok");
  await s.remove("profile", "a");
  s.tamper("repairs", "profile");
  await s.add("profile", "a", "ok");
  s.tamper("both_appear", "profile");
  await s.add("profile", "b", "ok");
  await s.remove("profile", "a");
  s.tamper("both_merged", "profile");
  await s.add("profile", "b", "ok");
  await s.list("profile");
  await s.verify();
}, 240_000);

test("guard: an entry the reader skips, already in the file, doesn't stop an add, and a big profile without a misspelled key is edited", async () => {
  const s = new Scenario("config-edit-hand", { st: "ok", ent: { a: "bad" } }, NONE);
  await s.list("profile");
  s.tamper("grows", "profile");
  await s.add("profile", "b", "ok");
  await s.list("profile");
  await s.remove("profile", "a");
  await s.list("profile");
  await s.verify();
}, 240_000);

test("the profile refuses an entry the reader skips and one only .fx/mcp.json loads; .fx/mcp.json refuses only the first", async () => {
  const s = new Scenario("config-edit-refuses", NONE, NONE);
  await s.add("profile", "a", "bad");
  await s.add("profile", "b", "auth");
  await s.add("profile", "c", "ok");
  await s.list("profile");
  await s.add("project", "a", "bad");
  await s.add("project", "b", "auth");
  await s.list("project");
  await s.verify();
}, 240_000);

test("a profile whose servers key looks misspelled is never rewritten by add or remove, and .fx/mcp.json is not affected", async () => {
  const s = new Scenario("config-edit-typo", { st: "ok", ent: { a: "ok" }, typo: "key" }, EMPTY);
  await s.add("profile", "b", "ok");
  await s.remove("profile", "a");
  await s.add("project", "b", "ok");
  s.tamper("typo_fixed", "profile");
  await s.add("profile", "b", "ok");
  await s.list("profile");
  await s.verify();
}, 240_000);

test("a misspelled key that appears between two commands, with no lock taken, is found by the next one", async () => {
  const s = new Scenario("config-edit-typo-between", { st: "ok", ent: { a: "ok" } }, NONE);
  await s.add("profile", "b", "ok");
  s.tamper("typo_appears", "profile", "z");
  await s.add("profile", "c", "ok");
  await s.remove("profile", "b");
  s.tamper("typo_fixed", "profile");
  await s.remove("profile", "b");
  await s.list("profile");
  await s.verify();
}, 240_000);

test("a misspelled key after 70 others is found, though fx's load scan gives up on that file", async () => {
  const s = new Scenario("config-edit-typo-last", { st: "ok", ent: { a: "ok" }, typo: "last" }, NONE);
  await s.add("profile", "b", "ok");
  await s.remove("profile", "a");
  s.tamper("typo_fixed", "profile");
  await s.add("profile", "b", "ok");
  await s.list("profile");
  await s.verify();
}, 240_000);

test("a misspelled key whose first 64 entries aren't servers is found", async () => {
  const s = new Scenario("config-edit-typo-wide", { st: "ok", ent: { a: "ok" }, typo: "wide" }, NONE);
  await s.add("profile", "b", "ok");
  await s.remove("profile", "a");
  s.tamper("typo_fixed", "profile");
  await s.add("profile", "b", "ok");
  await s.list("profile");
  await s.verify();
}, 240_000);

test("a name that only the misspelled key holds gets a hint with the key, a name nowhere gets none, and neither command touches the file", async () => {
  const s = new Scenario("config-edit-typo-hint", { st: "ok", ent: { a: "ok" }, typo: "key", holds: "b" }, NONE);
  const bytes = () => readFileSync(s.paths.profile, "utf8");
  const before = bytes();
  const hinted = await s.remove("profile", "b");
  expect(hinted.code).toBe(1);
  expect(hinted.stdout).toBe("");
  expect(hinted.stderr.split("\n")[0]).toBe("No MCP server named b in ~/.fx/mcp.json.");
  expect(hinted.stderr.split("\n")[1]).toContain('b is in ~/.fx/mcp.json, but the key "mcp_servers" looks like a misspelling of "mcpServers"');
  // An entry of the real key is refused, as before; a name that is nowhere is only "No MCP server named".
  await s.remove("profile", "a");
  const nowhere = await s.remove("profile", "c");
  expect(nowhere.stderr).toBe("No MCP server named c in ~/.fx/mcp.json.\n");
  expect(bytes()).toBe(before);
  // The key is fixed by hand: the name is a plain miss. A key that appears between two commands is found by the next one.
  s.tamper("typo_fixed", "profile");
  const plain = await s.remove("profile", "b");
  expect(plain.stderr).toBe("No MCP server named b in ~/.fx/mcp.json.\n");
  s.tamper("typo_appears", "profile", "c");
  const again = await s.remove("profile", "c");
  expect(again.code).toBe(1);
  expect(again.stderr.split("\n")[1]).toContain('c is in ~/.fx/mcp.json, but the key "mcp_servers"');
  await s.list("profile");
  await s.verify();
}, 240_000);

test("the hint reads every key, though fx's load scan gives up on that file: a misspelled key after 70 others, or after 64 entries that aren't servers", async () => {
  for (const typo of ["last", "wide"] as const) {
    const s = new Scenario(`config-edit-typo-hint-${typo}`, { st: "ok", ent: { a: "ok" }, typo, holds: "b" }, NONE);
    const before = readFileSync(s.paths.profile, "utf8");
    const hinted = await s.remove("profile", "b");
    expect(hinted.code).toBe(1);
    expect(hinted.stderr.split("\n")[1]).toContain("b is in ~/.fx/mcp.json, but the key ");
    expect(readFileSync(s.paths.profile, "utf8")).toBe(before);
    await s.list("profile");
    await s.verify();
  }
}, 240_000);

test("a file nested past the limit is read, and refused by add and remove, until it is flattened", async () => {
  const s = new Scenario("config-edit-deep", { st: "deep", ent: { a: "ok" } }, { st: "deep", ent: { b: "ok" } });
  const bytes = () => [s.paths.profile, s.paths.project].map(sha);
  const before = bytes();
  // The reader loads both files, so each server is listed, and a remove finds its name and says why it can't edit.
  expect(await s.list("profile")).toEqual(["a"]);
  const added = await s.add("profile", "c", "ok");
  expect(added.stderr).toContain("is nested more than 64 levels deep");
  const removed = await s.remove("profile", "a");
  expect(removed.stderr).toStartWith("Couldn't remove a from ~/.fx/mcp.json: the file is nested more than 64 levels deep");
  // A name the file doesn't hold is a plain miss, as in any file.
  await s.remove("profile", "c");
  await s.add("project", "c", "ok");
  await s.remove("project", "b");
  expect(await s.list("project")).toEqual(["b"]);
  expect(bytes()).toEqual(before);
  // Flattened by hand, the file is edited again; nested again, it is refused again.
  s.tamper("flattens", "profile");
  await s.add("profile", "c", "ok");
  await s.remove("profile", "a");
  s.tamper("deepens", "profile");
  await s.remove("profile", "c");
  await s.list("profile");
  await s.verify();
}, 240_000);

// ---- edges ----

test("fault: add and remove fail cleanly when the project folder is read-only, or the file is past the read limit", async () => {
  const s = new Scenario("config-edit-fault", { st: "ok", ent: { a: "ok" } }, { st: "ok", ent: { a: "ok" } });
  const before = sha(s.paths.project);

  // The project's .fx folder is read-only: the project file can't be replaced. (fx makes ~/.fx private again itself, so only .fx/mcp.json shows this.)
  const projectFolder = dirname(s.paths.project);
  chmodSync(projectFolder, 0o500);
  try {
    const add = await s.run(["mcp", "add", "--no-login", "--project", "web", OK_URL]);
    expect(add.code, `${add.stdout}${add.stderr}`).toBe(1);
    expect(add.stderr).toStartWith("Couldn't add web to .fx/mcp.json: ");
    const remove = await s.run(["mcp", "remove", "--project", "a"]);
    expect(remove.code).toBe(1);
    expect(remove.stderr).toStartWith("Couldn't remove a from .fx/mcp.json: ");
  } finally {
    chmodSync(projectFolder, 0o700);
  }
  expect(sha(s.paths.project)).toBe(before);

  // A profile past the 1 MiB read limit is refused by name, not rewritten.
  writeFileSync(s.paths.profile, JSON.stringify({ mcpServers: {}, pad: "x".repeat(1_100_000) }));
  const large = sha(s.paths.profile);
  const tooBig = await s.run(["mcp", "add", "--no-login", "web", OK_URL]);
  expect(tooBig.code).toBe(1);
  expect(tooBig.stderr).toStartWith("Couldn't add web to ~/.fx/mcp.json: ");
  expect(sha(s.paths.profile)).toBe(large);
}, 240_000);

// The shim is built with macOS calls (F_GETPATH, renameatx_np), so this runs on macOS only; CI's TLA job is Linux.
test.skipIf(process.platform !== "darwin")("fault: a write the system refuses leaves the profile as it was, and an entry the reader skips never reaches the write", async () => {
  const s = new Scenario("config-edit-refused-write", { st: "ok", ent: { a: "ok" } }, NONE);
  const folder = realpathSync(join(s.f.home, ".fx"));
  const arm = join(s.f.base, "armed");
  const record = join(s.f.base, "hits.txt");
  writeFileSync(arm, "armed");
  const env = { ...fxEnv(s.f), DYLD_INSERT_LIBRARIES: pathFaultLibrary(), FX_PATH_FAULT_MODE: "refuse", FX_PATH_FAULT_ARM: arm, FX_PATH_FAULT_RECORD: record, FX_PATH_FAULT_TARGETS: folder };
  const hits = () => (existsSync(record) ? readFileSync(record, "utf8").split("\n").filter(Boolean).length : 0);
  const before = sha(s.paths.profile);

  const refused = await runFx(binary, s.f, ["mcp", "add", "--no-login", "web", OK_URL], env, 60_000);
  expect(refused.code).toBe(1);
  expect(refused.stderr).toStartWith("Couldn't add web to ~/.fx/mcp.json: ");
  expect(sha(s.paths.profile)).toBe(before);
  const reached = hits();
  expect(reached).toBeGreaterThan(0);

  // An entry the reader skips is refused before the write, so the system's refusal is never reached.
  const skipped = await runFx(binary, s.f, ["mcp", "add", "--no-login", "web2", BAD_URL], env, 60_000);
  expect(skipped.code).toBe(1);
  expect(sha(s.paths.profile)).toBe(before);
  expect(hits()).toBe(reached);
}, 240_000);

test("fault: twenty fx processes adding at once each keep their entry, and the entries the reader would skip are never written", async () => {
  const s = new Scenario("config-edit-parallel", EMPTY, NONE);
  const names = Array.from({ length: 20 }, (_, i) => `p${i}`);
  const ran = await Promise.all(names.map((name) => s.run(["mcp", "add", "--no-login", name, ...argsOf("ok")])));
  expect(ran.map((r) => r.code)).toEqual(names.map(() => 0));
  const saved = Object.keys(JSON.parse(readFileSync(s.paths.profile, "utf8")).mcpServers).sort();
  expect(saved).toEqual([...names].sort());

  // Half of them are entries the reader skips: those are refused, whatever the order the processes take the lock in.
  const mixed = await Promise.all(names.map((name, i) => s.run(["mcp", "add", "--no-login", `m${i}`, ...argsOf(i % 2 === 0 ? "ok" : "bad")])));
  const after = Object.keys(JSON.parse(readFileSync(s.paths.profile, "utf8")).mcpServers);
  expect(after.filter((n) => n.startsWith("m") && Number(n.slice(1)) % 2 === 1)).toEqual([]);
  expect(mixed.filter((r, i) => i % 2 === 0).map((r) => r.code)).toEqual(names.filter((_, i) => i % 2 === 0).map(() => 0));
  save(join(s.f.base, "parallel.json"), mixed.map((r) => ({ code: r.code, ms: r.ms })));
}, 240_000);

// How many adds a kill must end for the test to say anything about a kill mid-add, and how many adds it may make
// to get there. Under 16 busy loops on 8 CPUs it took 40 to 98 adds to end 5, so the limit leaves room for a runner
// that is slower still.
const KILLS_AT_LEAST = 5;
const ADDS_AT_MOST = 240;

test("crash: a kill at any moment of an add leaves the profile as it was or as the add made it, and the next fx takes the lock", async () => {
  const s = new Scenario("config-edit-crash", { st: "ok", ent: { a: "ok" } }, NONE);
  // Seeded, so a failure replays: the kill delays come from this generator.
  let state = 20261110;
  const next = () => ((state = (Math.imul(state, 1664525) + 1013904223) >>> 0) / 2 ** 32);
  const log: { i: number; cls: string; delayMs: number; exited: number | null }[] = [];
  let kills = 0;
  // An add takes a few milliseconds, so the delays scale with how long one takes here: a delay is up to one and a half times an add.
  // The first add of a run is slow (a cold binary, a busy runner), so one add warms up and the fastest of five more sets the span.
  const warm = await s.run(["mcp", "add", "--no-login", "warm", OK_URL]);
  expect(warm.code).toBe(0);
  const probes: number[] = [];
  for (let p = 0; p < 5; p++) {
    const probe = await s.run(["mcp", "add", "--no-login", `probe${p}`, OK_URL]);
    expect(probe.code).toBe(0);
    probes.push(probe.ms);
  }
  const probeMs = Math.min(...probes);
  const spanMs = Math.max(probeMs, 4) * 1.5;
  // A busy runner can still end many adds before their kill lands, so after 40 adds the test goes on until a kill
  // has ended KILLS_AT_LEAST of them, up to ADDS_AT_MOST adds.
  let adds = 0;
  for (let i = 0; i < ADDS_AT_MOST && (i < 40 || kills < KILLS_AT_LEAST); i++) {
    adds = i + 1;
    const cls: Cls = i % 2 === 0 ? "ok" : "bad";
    const before = readFileSync(s.paths.profile, "utf8");
    const child = Bun.spawn([binary, "mcp", "add", "--no-login", `k${i}`, ...argsOf(cls)], { cwd: s.f.workspace, env: fxEnv(s.f), stdin: "ignore", stdout: "ignore", stderr: "ignore" });
    const delayMs = Math.floor(next() * spanMs);
    await Bun.sleep(delayMs);
    child.kill("SIGKILL");
    const code = await child.exited;
    // A kill that lands after the add has finished ends nothing, and a refused add exits 1 by itself: only the SIGKILL counts.
    if (child.signalCode === "SIGKILL") kills += 1;
    log.push({ i, cls, delayMs, exited: code });
    const text = readFileSync(s.paths.profile, "utf8");
    const doc = JSON.parse(text) as { mcpServers: Record<string, unknown> };
    const names = Object.keys(doc.mcpServers);
    // Whole file: the old bytes, or the old entries and this one.
    if (text !== before) expect(names.filter((n) => n !== `k${i}` && !before.includes(`"${n}"`))).toEqual([]);
    // An entry the reader skips is never there, killed or not.
    expect(names.filter((n) => n.startsWith("k") && Number(n.slice(1)) % 2 === 1)).toEqual([]);
  }
  save(join(s.f.base, "kills.json"), { seed: 20261110, adds, kills, probes, log });
  console.log(`CRASH adds=${adds} killed_by_sigkill=${kills} span_ms=${spanMs} probe_ms=${probeMs} probes=${probes.join(",")}`);
  // The seeded delays must end a good share of the adds in the middle of their work.
  expect(kills).toBeGreaterThanOrEqual(KILLS_AT_LEAST);
  const next1 = await s.run(["mcp", "add", "--no-login", "after", OK_URL]);
  expect(next1.code).toBe(0);
  expect(Object.keys(JSON.parse(readFileSync(s.paths.profile, "utf8")).mcpServers)).toContain("after");
}, 600_000);

test("stress: add and remove on a profile with 1,000 servers stay fast, and the profile keeps every server", async () => {
  const servers = Object.fromEntries(Array.from({ length: 1000 }, (_, i) => [`s${i}`, { type: "http", url: `https://s${i}.example/mcp` }]));
  const s = new Scenario("config-edit-stress", NONE, NONE);
  mkdirSync(join(s.f.home, ".fx"), { recursive: true });
  writeFileSync(s.paths.profile, JSON.stringify({ mcpServers: servers }), { mode: 0o600 });
  const timings: Record<string, number> = {};
  const add = await s.run(["mcp", "add", "--no-login", "new", OK_URL]);
  timings.add_ms = add.ms;
  expect(add.code).toBe(0);
  const refused = await s.run(["mcp", "add", "--no-login", "bad", BAD_URL]);
  timings.refused_add_ms = refused.ms;
  expect(refused.code).toBe(1);
  const remove = await s.run(["mcp", "remove", "--global", "s500"]);
  timings.remove_ms = remove.ms;
  expect(remove.code).toBe(0);
  const list = await s.run(["mcp", "list", "--json"]);
  timings.list_ms = list.ms;
  const names = (JSON.parse(list.stdout).servers as { name: string }[]).map((x) => x.name);
  expect(names.length).toBe(1000);
  expect(names).toContain("new");
  expect(names).not.toContain("s500");
  save(join(s.f.base, "timings.json"), timings);
  console.log(`STRESS servers=1000 ${Object.entries(timings).map(([k, v]) => `${k}=${v}`).join(" ")}`);
  // Parsing the file a few times per command must stay far inside a second or two on a busy machine.
  for (const [what, ms] of Object.entries(timings)) expect({ what, ok: ms < 8000 }).toEqual({ what, ok: true });
}, 240_000);

test("status skips a bad entry of the profile with a note, and still shows its good entries and the project's servers (trace ACCEPTED)", async () => {
  const s = new Scenario("config-edit-inspect", { st: "ok", ent: { a: "ok", b: "bad" } }, { st: "ok", ent: { c: "ok" } });
  expect(await s.inspect("profile")).toEqual({ shown: ["a"], noted: ["b"] });
  expect(await s.inspect("project")).toEqual({ shown: ["c"], noted: [] });
  s.tamper("hand", "profile", "b", "ok");
  expect(await s.inspect("profile")).toEqual({ shown: ["a", "b"], noted: [] });
  await s.verify();
}, 240_000);

test("status skips what each file's reader skips: an Authorization header is skipped from the profile and loads from .fx/mcp.json (trace ACCEPTED)", async () => {
  const s = new Scenario("config-edit-inspect-classes", { st: "ok", ent: { a: "auth", b: "ok", c: "bad" } }, { st: "ok", ent: { a: "auth", b: "bad" } });
  expect(await s.inspect("profile")).toEqual({ shown: ["b"], noted: ["a", "c"] });
  expect(await s.inspect("project")).toEqual({ shown: ["a"], noted: ["b"] });
  await s.verify();
}, 240_000);

test("status reads a profile nested past the edit's limit like any other: its bad entry is noted and its good one shows (trace ACCEPTED)", async () => {
  const s = new Scenario("config-edit-inspect-deep", { st: "deep", ent: { a: "ok", b: "bad" } }, NONE);
  expect(await s.inspect("profile")).toEqual({ shown: ["a"], noted: ["b"] });
  await s.verify();
}, 240_000);

test("a profile that isn't JSON hides no server of the project: the project's servers still show beside the error (trace ACCEPTED)", async () => {
  const s = new Scenario("config-edit-inspect-broken", { st: "broken" }, { st: "ok", ent: { c: "ok" } });
  expect(await s.inspect("profile")).toEqual({ shown: [], noted: [] });
  expect(await s.inspect("project")).toEqual({ shown: ["c"], noted: [] });
  s.tamper("repairs", "profile");
  expect(await s.inspect("project")).toEqual({ shown: ["c"], noted: [] });
  await s.verify();
}, 240_000);

test("an ACP session that asks for the profile's servers lists the good entries beside a bad one, as the terminal app does (trace ACCEPTED)", async () => {
  const s = new Scenario("config-edit-acp", { st: "ok", ent: { a: "ok", b: "bad", c: "auth" } }, NONE);
  const terminal = await s.inspect("profile");
  expect(terminal.shown).toEqual(["a"]);
  expect(await s.acp()).toEqual(terminal.shown);
  await s.verify();
}, 240_000);

test("an ACP session goes on without the servers of a profile that isn't JSON (trace ACCEPTED)", async () => {
  const s = new Scenario("config-edit-acp-broken", { st: "broken" }, NONE);
  expect(await s.acp()).toEqual([]);
  await s.verify();
}, 240_000);
