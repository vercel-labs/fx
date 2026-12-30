import { afterEach, describe, expect, test } from "bun:test";
import { createHash } from "node:crypto";
import { processAlive as isRunning } from "./process-alive";
import { chmodSync, existsSync, linkSync, lstatSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, statSync, symlinkSync, watch, writeFileSync } from "node:fs";
import { type AddressInfo, createServer } from "node:net";
import { dirname, join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, FX_BIN, runFx } from "../evals/eval-helpers";
import { startManyMcpHttpServers } from "./fixtures/mcp-many";
import { startModernMcpHttpFixture } from "./fixtures/mcp-modern-http";
import { logLines, onlySessionId } from "./saved-sessions";
import { fakeGatewayFinalText, fakeGatewayToolCall, heldFakeGatewayFinalText, startDynamicFakeGateway, startFakeGateway, TmuxSession, tmuxAvailable } from "./tmux-helpers";
import { catalogMenuItemCount, catalogMenuShown } from "./tui-render-assertions";

// `fx mcp`. Sign-in is covered in mcp-auth.test.ts.

const MODERN_FIXTURE = join(import.meta.dirname, "fixtures", "mcp-modern-stdio.mjs");
const LISTED_FIXTURE = join(import.meta.dirname, "fixtures", "mcp-listed-tools-stdio.mjs");

const cleanupRoots: string[] = [];
const cleanupHomes: string[] = [];
let gateway: ReturnType<typeof startFakeGateway> | ReturnType<typeof startDynamicFakeGateway> | null = null;
let tui: TmuxSession | null = null;
/** Fixture servers a test started, stopped after it. */
const fixtureStops: (() => void)[] = [];

afterEach(async () => {
  try {
    if (tui) await tui.kill();
  } finally {
    tui = null;
    gateway?.stop();
    gateway = null;
    for (const stop of fixtureStops.splice(0)) stop();
    for (const dir of cleanupRoots.splice(0)) rmSync(dir, { recursive: true, force: true });
    for (const home of cleanupHomes.splice(0)) cleanupIsolatedTestHome(home);
  }
});

function createRoot(profile?: unknown, project?: unknown) {
  // Keep the root under /tmp so the MCP owner socket stays within macOS's 103-byte Unix address limit.
  const root = realpathSync(mkdtempSync(join("/tmp", "fx-mcp-verbs-")));
  cleanupRoots.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), "{}");
  if (profile !== undefined) writeFileSync(join(home, ".fx", "mcp.json"), typeof profile === "string" ? profile : JSON.stringify(profile));
  if (project !== undefined) writeFileSync(join(workspace, ".mcp.json"), JSON.stringify(project));
  return {
    home,
    workspace,
    profilePath: join(home, ".fx", "mcp.json"),
    projectPath: join(workspace, ".mcp.json"),
    env: {
      HOME: home,
      FX_DISABLE_KEYCHAIN: "1",
      FX_AUTO_UPGRADE: "0",
      AI_GATEWAY_API_KEY: "fake-mcp-verbs-key",
      VERCEL_OIDC_TOKEN: undefined,
    },
  };
}

type Root = ReturnType<typeof createRoot>;

function mcp(root: Root, ...args: string[]) {
  return runFx(["mcp", ...args], { cwd: root.workspace, env: root.env, timeoutMs: 20_000 });
}

const fixtureServer = (extra: Record<string, unknown> = {}) => ({
  command: process.execPath,
  args: [MODERN_FIXTURE],
  ...extra,
});

/** The folder where fx keeps the names of each server's tools from its last list. */
const savedToolNamesDir = (root: Root) => join(root.home, ".fx", "mcp-tools");

/** The names each file in that folder holds, or none when there is no folder. Every file there is one fx renamed into
 * place: a write's temporary file fails the test. */
function savedToolNames(root: Root): string[][] {
  const dir = savedToolNamesDir(root);
  if (!existsSync(dir)) return [];
  return readdirSync(dir).map((name) => {
    expect(name).toMatch(/^[0-9a-f]{64}\.json$/);
    const saved = JSON.parse(readFileSync(join(dir, name), "utf8")) as { version: number; names: string[] };
    expect(saved.version).toBe(1);
    return saved.names;
  });
}

const lineWith = (pane: string, text: string) => pane.split("\n").find((line) => line.includes(text)) ?? "";

// fx's working marker blinks on the line that says `text`: lit, then its two
// columns blank with the words in place, then lit again.
async function markerBlinks(session: TmuxSession, text: string) {
  await session.waitForPane((pane) => lineWith(pane, text).includes(`• ${text}`), 5_000);
  await session.waitForPane((pane) => lineWith(pane, text).includes(`  ${text}`) && !lineWith(pane, text).includes("•"), 5_000);
  await session.waitForPane((pane) => lineWith(pane, text).includes(`• ${text}`), 5_000);
}

describe("fx mcp", () => {
  test("add writes each file and keeps every key it doesn't know", async () => {
    // Raw text, so the number's spelling reaches fx as written.
    const root = createRoot('{"theme":"dark","mcp":{"old":{"command":"true","environment":{"A":"1"},"startup_timeout_ms":1.50}}}');
    writeFileSync(root.projectPath, '{"mcpServers":{},"note":"shared"}');
    chmodSync(root.projectPath, 0o640);

    const http = await mcp(root, "add", "web", "https://mcp.example/mcp", "--header", "X-Key=${KEY}");
    expect(http.stderr).toBe("");
    expect(http.code).toBe(0);
    expect(http.stdout).toBe("Added web to ~/.fx/mcp.json.\n");
    const stdio = await mcp(root, "add", "--project", "--env", "TOKEN=x", "local", "--", "node", "server.js", "-h");
    expect(stdio.code).toBe(0);
    expect(stdio.stdout).toBe("Added local to .mcp.json.\n");

    const profileText = readFileSync(root.profilePath, "utf8");
    expect(profileText).toContain('"startup_timeout_ms": 1.50');
    expect(JSON.parse(profileText)).toEqual({
      theme: "dark",
      mcp: {
        old: { command: "true", environment: { A: "1" }, startup_timeout_ms: 1.5 },
        web: { type: "http", url: "https://mcp.example/mcp", headers: { "X-Key": "${KEY}" } },
      },
    });
    expect(JSON.parse(readFileSync(root.projectPath, "utf8"))).toEqual({
      mcpServers: { local: { command: "node", args: ["server.js", "-h"], env: { TOKEN: "x" } } },
      note: "shared",
    });
    expect(statSync(root.profilePath).mode & 0o777).toBe(0o600);
    expect(statSync(root.projectPath).mode & 0o777).toBe(0o640);
  });

  test("add refuses a name that's there, a file it can't read, and a bad name", async () => {
    const root = createRoot({ mcpServers: { web: { type: "http", url: "https://a/mcp" } } });
    const before = readFileSync(root.profilePath, "utf8");
    const taken = await mcp(root, "add", "web", "https://b/mcp");
    expect(taken.code).toBe(1);
    expect(taken.stderr).toBe("Couldn't add web to ~/.fx/mcp.json: that name is already in the file; remove it first.\n");
    expect(readFileSync(root.profilePath, "utf8")).toBe(before);

    writeFileSync(root.profilePath, '{"mcpServers":{},"mcpServers":{}}');
    const broken = await mcp(root, "add", "other", "https://b/mcp");
    expect(broken.code).toBe(1);
    expect(broken.stderr).toContain("isn't valid JSON, or repeats a key");
    expect(readFileSync(root.profilePath, "utf8")).toBe('{"mcpServers":{},"mcpServers":{}}');

    const bad = await mcp(root, "add", "bad name", "https://b/mcp");
    expect(bad.code).toBe(2);
    expect(bad.stderr).toStartWith("'bad name' can't be a server name: use letters, digits, '-' and '_'.\nusage: fx mcp add ");
    const notUrl = await mcp(root, "add", "web2", "mcp.example");
    expect(notUrl.code).toBe(2);
    expect(notUrl.stderr).toStartWith("'mcp.example' isn't a URL. A stdio server's command goes after --.\n");
  });

  // Fx never edits a linked file. Replacing a link forks the file it
  // points to, and following one could write outside the project.
  test("add and remove refuse a linked config file and name what it points to", async () => {
    const root = createRoot();
    const shared = join(root.workspace, "shared");
    mkdirSync(shared);
    const target = join(shared, "mcp.json");
    const text = JSON.stringify({ mcpServers: { one: { command: "true" } } });
    writeFileSync(target, text);
    symlinkSync(target, root.projectPath);
    const why = `it's a link to ${target}, and fx edits only a plain file; edit ${target} by hand.\n`;
    const added = await mcp(root, "add", "--project", "two", "--", "true");
    expect(added.code).toBe(1);
    expect(added.stderr).toBe(`Couldn't add two to .mcp.json: ${why}`);
    const removed = await mcp(root, "remove", "--project", "one");
    expect(removed.code).toBe(1);
    expect(removed.stderr).toBe(`Couldn't remove one from .mcp.json: ${why}`);
    expect(lstatSync(root.projectPath).isSymbolicLink()).toBe(true);
    expect(readFileSync(target, "utf8")).toBe(text);

    // A hard link would fork the same way.
    rmSync(root.projectPath);
    linkSync(target, root.projectPath);
    const hard = await mcp(root, "add", "--project", "two", "--", "true");
    expect(hard.code).toBe(1);
    expect(hard.stderr).toBe("Couldn't add two to .mcp.json: it has another hard link, and fx edits only a plain file; edit it by hand.\n");
    expect(readFileSync(target, "utf8")).toBe(text);

    // The profile's own replace refuses a link too, and says so the same way.
    const profileTarget = join(shared, "profile.json");
    writeFileSync(profileTarget, "{}");
    symlinkSync(profileTarget, root.profilePath);
    const profile = await mcp(root, "add", "three", "--", "true");
    expect(profile.code).toBe(1);
    expect(profile.stderr).toBe(`Couldn't add three to ~/.fx/mcp.json: it's a link to ${profileTarget}, and fx edits only a plain file; edit ${profileTarget} by hand.\n`);
    expect(lstatSync(root.profilePath).isSymbolicLink()).toBe(true);
    expect(readFileSync(profileTarget, "utf8")).toBe("{}");
  });

  test("list shows each server's file, transport, and status without connecting", async () => {
    const root = createRoot(
      {
        mcpServers: {
          ctx: { type: "http", url: "https://mcp.example/mcp" },
          off: { command: "never-run", enabled: false },
          sse: { type: "sse", url: "https://old.example/sse" },
          keyed: { type: "http", url: "https://k.example/mcp", bearer_token_env: "MISSING_TOKEN" },
          run: { command: process.execPath },
          gone: { command: "never-run" },
        },
      },
      { mcpServers: { docs: { command: "never-run" } } },
    );
    const text = await mcp(root, "list");
    expect(text.stderr).toBe("");
    expect(text.code).toBe(0);
    expect(text.stdout).toBe(
      [
        "NAME   SOURCE          TRANSPORT  STATUS",
        "ctx    ~/.fx/mcp.json  http       idle",
        "off    ~/.fx/mcp.json  stdio      disabled",
        "sse    ~/.fx/mcp.json  sse        not supported",
        "keyed  ~/.fx/mcp.json  http       needs $MISSING_TOKEN",
        "run    ~/.fx/mcp.json  stdio      idle · starts on demand",
        "gone   ~/.fx/mcp.json  stdio      idle · command not found",
        "docs   .mcp.json       stdio      waiting for approval",
        "",
      ].join("\n"),
    );
    const json = await mcp(root, "list", "--json");
    expect(json.code).toBe(0);
    const servers = JSON.parse(json.stdout).servers;
    expect(servers.map((s: { name: string; status: string }) => [s.name, s.status])).toEqual([
      ["ctx", "idle"],
      ["off", "disabled"],
      ["sse", "not_supported"],
      ["keyed", "missing_env"],
      ["run", "idle"],
      ["gone", "idle"],
      ["docs", "waiting_for_approval"],
    ]);
    // `list` never connects, so it knows no tool list, and neither server holds a login.
    expect(servers[0]).toMatchObject({ transport: "http", status: "idle", login: null, tools: null });
    expect(servers[4]).toMatchObject({ transport: "stdio", status: "idle", login: null, tools: null });
    expect(servers[6]).toMatchObject({ source: "project", file: root.projectPath, transport: "stdio", tools: null, error: null });

    // A server whose ${VAR} isn't set is skipped, and list says why.
    writeFileSync(root.projectPath, JSON.stringify({ mcpServers: { docs: { command: "x", args: ["${FX_VERBS_UNSET}"] } } }));
    await mcp(root, "approve", "docs");
    const noted = await mcp(root, "list");
    expect(noted.code).toBe(0);
    expect(noted.stderr).toBe("note: .mcp.json server 'docs' field argument requires environment variable 'FX_VERBS_UNSET'; set it or use ${FX_VERBS_UNSET:-default}.\n");
    expect(noted.stdout).not.toContain("docs");

    // fx won't send a token written into an Authorization header: that
    // server is skipped, and the note says where the token goes.
    writeFileSync(root.profilePath, JSON.stringify({ mcpServers: { bad: { type: "http", url: "https://b/mcp", headers: { Authorization: "Bearer x" } } } }));
    const refused = await mcp(root, "list");
    expect(refused.code).toBe(0);
    expect(refused.stderr).toContain(
      "note: ~/.fx/mcp.json server 'bad' was skipped: fx won't send its Authorization header; put the token in \"bearer_token_env\", or sign in with login.\n",
    );
    expect(refused.stdout).not.toContain("bad");

    const empty = await mcp(createRoot(), "list");
    expect(empty.code).toBe(0);
    expect(empty.stdout).toBe("No MCP servers configured. Add one with: fx mcp add NAME URL\n");
  });

  test("show connects to a server and lists its tools; a broken one exits 1", async () => {
    const root = createRoot({ mcpServers: { fixture: fixtureServer(), broken: { command: "fx-mcp-verbs-missing-binary" } } });
    const text = await mcp(root, "show", "fixture");
    expect(text.stderr).toBe("");
    expect(text.code).toBe(0);
    expect(text.stdout).toMatch(/^fixture\n  status     ready · \d+ tools?\n  version    2026-07-28\n  transport  stdio\n  command    /);
    expect(text.stdout).toMatch(/\n    echo +Echo text through the modern MCP fixture\n/);

    const json = await mcp(root, "show", "fixture", "--json");
    expect(json.code).toBe(0);
    const shown = JSON.parse(json.stdout);
    expect(shown).toMatchObject({ name: "fixture", status: "ready", version: "2026-07-28", url: null });
    expect(shown.tools).toContainEqual({ name: "echo", description: "Echo text through the modern MCP fixture" });

    const broken = await mcp(root, "show", "broken");
    expect(broken.code).toBe(1);
    expect(broken.stdout).toMatch(/status     (failed|retrying)\n/);
    expect(broken.stdout).toMatch(/\n  error      .+\n/);

    const unknown = await mcp(root, "show", "nope");
    expect(unknown.code).toBe(1);
    expect(unknown.stderr).toBe("No MCP server named nope. fx mcp list shows them.\n");
  });

  // Before, `fx mcp show` woke from its wait for the list before fx kept the names of the list's tools, and exited while
  // the names were written: they were lost, and the write's temporary file stayed in their folder.
  test("show keeps the names of the server's tools on disk before it exits, and leaves no temporary file", async () => {
    const root = createRoot({ mcpServers: { fixture: fixtureServer({ shared: false }) } });
    for (let run = 0; run < 3; run++) {
      rmSync(savedToolNamesDir(root), { recursive: true, force: true });
      const shown = await mcp(root, "show", "fixture");
      expect(shown.stderr).toBe("");
      expect(shown.code).toBe(0);
      expect(savedToolNames(root)).toEqual([["echo"]]);
    }
  }, 60_000);

  // A launch names the tools of each server from the list an earlier launch got, before the server answers, and
  // without waiting for it.
  test("the next launch names a server's tools from its last list while the server has not answered", async () => {
    const root = createRoot();
    const hold = join(dirname(root.home), "hold");
    // While `hold` is there, the server waits before it starts, so it answers nothing.
    const held = {
      command: "/bin/sh",
      args: ["-c", 'while [ -e "$FX_TEST_HOLD" ]; do sleep 0.05; done; exec "$0" "$1"', process.execPath, MODERN_FIXTURE],
      env: { FX_TEST_HOLD: hold },
      shared: false,
    };
    writeFileSync(root.profilePath, JSON.stringify({ mcpServers: { fixture: held } }));
    expect((await mcp(root, "show", "fixture")).code).toBe(0);
    expect(savedToolNames(root)).toEqual([["echo"]]);

    writeFileSync(hold, "");
    const activeGateway = startFakeGateway([fakeGatewayFinalText("NAMED")], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    gateway = activeGateway;
    const asked = await runFx(["ask", "--json", "--full-access", "--no-save", "Which MCP tools are there?"], {
      cwd: root.workspace,
      env: { ...root.env, FX_GATEWAY_BASE_URL: activeGateway.baseUrl, FX_GATEWAY_CHAT_URL: activeGateway.chatUrl, FX_MODEL: "openai/gpt-5" },
      timeoutMs: 30_000,
    });
    rmSync(hold, { force: true });
    expect(asked.code).toBe(0);
    expect(activeGateway.requests[0]?.body ?? "").toContain("- fixture (1 tool): echo");
  }, 60_000);

  // What fx refuses in a server's answer to tools/list, and the words it gives for each. The reply is raw text after the
  // request id, so a repeated key reaches fx as written.
  const refusedLists: [string, string, string][] = [
    ["`tools` is no list", '"result":{"resultType":"complete","tools":7}', '"tools" is not a list'],
    ["`tools` is written twice", '"result":{"resultType":"complete","tools":[],"tools":[]}', "a field is written twice"],
    ["`tools` is written twice, once with an escape", '"result":{"resultType":"complete","tools":[],"t\\u006fols":[]}', "a field is written twice"],
    ["the server answers with an error", '"error":{"code":-32603,"message":"Internal error"}', "the server answered the list with an error"],
    ["the answer is no finished list", '"result":{"resultType":"input_required","inputRequests":{}}', "the server's answer was not a finished list"],
    // The reply is matched to the list by its id, which comes first, and then fx cannot read the rest. It says so, not that the server
    // answered with an error, and it does not wait 30 seconds for the list.
    ["the reply goes wrong after its id: not JSON", '"result":{"resultType":"complete","tools":[]},"extra":nope', "the answer is not a readable tool list"],
    [
      "the reply goes wrong after its id: nested past the engine's limit",
      `"result":{"resultType":"complete","tools":[]},"extra":${"[".repeat(3000)}${"]".repeat(3000)}`,
      "the answer is not a readable tool list",
    ],
    ["the reply goes wrong after its id: `result` is written twice", '"result":{"resultType":"complete","tools":[]},"result":{"resultType":"complete","tools":[]}', "a field is written twice"],
  ];

  for (const [what, reply, why] of refusedLists) {
    test(`show says when fx refused the tool list, as the server's answer: ${what}`, async () => {
      const root = createRoot({ mcpServers: { fixture: fixtureServer({ env: { FX_MCP_LIST_REPLY: reply } }) } });
      const text = await mcp(root, "show", "fixture");
      expect(text.stderr).toBe("");
      // The server works, so the exit stays 0.
      expect(text.code).toBe(0);
      expect(text.stdout).toStartWith(`fixture\n  status     ready · tool list refused\n  tool list  refused: ${why}\n  version    2026-07-28\n  transport  stdio\n`);
      expect(text.stdout).not.toContain("0 tools");

      const json = await mcp(root, "show", "fixture", "--json");
      expect(json.code).toBe(0);
      const shown = JSON.parse(json.stdout);
      // `error` is what says a server is down, and this one is not; `status` and `tools` keep their meaning.
      expect(shown).toMatchObject({ name: "fixture", status: "ready", error: null, tools_error: why, tools: [] });
    }, 30_000);
  }

  // The reply's id comes after what fx cannot read, so the line names no request. Nothing tells which list it answers: the
  // list waits out the 30-second grace, as every request in flight does, and then fx says it could not read the list.
  const unnamedLists: [string, string, "text" | "json"][] = [
    ["not JSON before the id", '{"jsonrpc":"2.0","result":{"resultType":"complete","tools":[]},"extra":nope,"id":{id}}', "text"],
    ["nested past the engine's limit before the id", `{"jsonrpc":"2.0","result":{"resultType":"complete","tools":[]},"extra":${"[".repeat(3000)}${"]".repeat(3000)},"id":{id}}`, "json"],
  ];
  const UNREADABLE = "the answer is not a readable tool list";

  for (const [what, line, form] of unnamedLists) {
    test(`show says the list was unreadable when no id could be read, after the grace: ${what}`, async () => {
      const root = createRoot({ mcpServers: { fixture: fixtureServer({ env: { FX_MCP_LIST_LINE: line } }) } });
      const started = Date.now();
      const shown = await runFx(["mcp", "show", "fixture", ...(form === "json" ? ["--json"] : [])], { cwd: root.workspace, env: root.env, timeoutMs: 60_000 });
      const seconds = (Date.now() - started) / 1000;
      expect(shown.stderr).toBe("");
      expect(shown.code).toBe(0);
      if (form === "json") {
        expect(JSON.parse(shown.stdout)).toMatchObject({ name: "fixture", status: "ready", error: null, tools_error: UNREADABLE, tools: [] });
      } else {
        expect(shown.stdout).toStartWith(`fixture\n  status     ready · tool list refused\n  tool list  refused: ${UNREADABLE}\n`);
        expect(shown.stdout).not.toContain("0 tools");
      }
      // The wait is the grace: not at once, as a line with an id would, and far short of the 5 minutes an operation waits.
      expect({ late: seconds > 28, early: seconds < 55 }).toEqual({ late: true, early: true });
    }, 90_000);
  }

  test("show gives no refusal for a tool list it accepted, or for a tool it could not read", async () => {
    const good = createRoot({ mcpServers: { fixture: fixtureServer() } });
    const text = await mcp(good, "show", "fixture");
    expect(text.stdout).toMatch(/^fixture\n  status     ready · 1 tool\n  version/);
    expect(text.stdout).not.toContain("tool list");
    expect(JSON.parse((await mcp(good, "show", "fixture", "--json")).stdout)).toMatchObject({ status: "ready", error: null, tools_error: null });

    // A tool whose `name` is written twice is dropped and the list is still the server's answer: nothing is refused.
    const dropped = createRoot({
      mcpServers: {
        fixture: fixtureServer({ env: { FX_MCP_LIST_REPLY: '"result":{"resultType":"complete","tools":[{"name":"a","name":"b","inputSchema":{"type":"object"}}]}' } }),
      },
    });
    const shown = JSON.parse((await mcp(dropped, "show", "fixture", "--json")).stdout);
    expect(shown).toMatchObject({ status: "ready", tools_error: null, tools: [] });
  }, 30_000);

  test("show prints a tool's description as its first line, with the ASCII whitespace around it dropped, in text and in --json", async () => {
    const reply =
      '"result":{"resultType":"complete","tools":[' +
      '{"name":"vt_only","description":"\\u000b","inputSchema":{"type":"object"}},' +
      '{"name":"ff_first_line","description":"\\u000c\\nMore.","inputSchema":{"type":"object"}},' +
      '{"name":"wrapped","description":" \\u000bReads a file.\\u000c","inputSchema":{"type":"object"}}]}';
    const root = createRoot({ mcpServers: { fixture: fixtureServer({ env: { FX_MCP_LIST_REPLY: reply } }) } });
    const text = await mcp(root, "show", "fixture");
    expect(text.stderr).toBe("");
    expect(text.code).toBe(0);
    const lines = text.stdout.split("\n");
    // A tool with no description line ends at its name: no padding follows it.
    expect(lines).toContain("    vt_only");
    expect(lines).toContain("    ff_first_line");
    // `ff_first_line` is the widest name at 13 columns, so `wrapped` is padded to that column before its description.
    expect(lines).toContain(`    wrapped${" ".repeat(8)}Reads a file.`);

    const json = await mcp(root, "show", "fixture", "--json");
    expect(json.code).toBe(0);
    const shown = JSON.parse(json.stdout);
    expect(shown.tools).toContainEqual({ name: "vt_only", description: "" });
    expect(shown.tools).toContainEqual({ name: "ff_first_line", description: "" });
    expect(shown.tools).toContainEqual({ name: "wrapped", description: "Reads a file." });
  }, 30_000);

  // What fx leaves out of a list is told beside the status, not only traced: how many, and the one reason they share.
  test("show says how many tools fx left out of a list and why, in text and in --json", async () => {
    let deepSchema: unknown = { type: "string" };
    for (let level = 0; level < 70; level += 1) deepSchema = { type: "object", properties: { a: deepSchema } };
    const good = '{"name":"good","inputSchema":{"type":"object"}}';
    const twice = '{"name":"twice","name":"again","inputSchema":{"type":"object"}}';
    const sameName = '{"name":"good","description":"the second","inputSchema":{"type":"object"}}';
    const tooDeep = JSON.stringify({ name: "deep", inputSchema: deepSchema });
    // The engine skips a tool whose `inputSchema` is missing or no object (`noSchema`, `listSchema`). The host's reading
    // refuses the tools the engine keeps and fx can't use: `odd` has a `description` that is no text, `flat` an `inputSchema`
    // of `{}`, which does not say `"type":"object"`. A tool either leaves out is in the count and in no list.
    const odd = '{"name":"odd","description":7,"inputSchema":{"type":"object"}}';
    const flat = '{"name":"flat","inputSchema":{}}';
    const noSchema = '{"name":"noSchema"}';
    const listSchema = '{"name":"listSchema","inputSchema":[]}';
    // fx leaves out a name written with an escape and does not decode it: a tool's name is a slice of the server's own
    // bytes. It says so, which is not "a name or schema is missing": the name is there. An empty or missing name, or a
    // schema that is no object, keeps those words.
    const escapedLetter = '{"name":"ec\\u0068o","inputSchema":{"type":"object"}}';
    const escapedAccent = '{"name":"\\u00e9","inputSchema":{"type":"object"}}';
    const escapedQuote = '{"name":"a\\"b","inputSchema":{"type":"object"}}';
    const escapedGood = '{"name":"go\\u006fd","description":"the escaped one","inputSchema":{"type":"object"}}';
    const emptyName = '{"name":"","inputSchema":{"type":"object"}}';
    const noName = '{"inputSchema":{"type":"object"}}';
    const escapedNoSchema = '{"name":"ec\\u0068o","inputSchema":null}';
    const cases: { tools: string[]; listed: number; text: string | null; json: { count: number; reason: string } | null }[] = [
      { tools: [good], listed: 1, text: null, json: null },
      { tools: [good, twice], listed: 1, text: "1 tool: a field is written twice", json: { count: 1, reason: "a field is written twice" } },
      { tools: [good, sameName], listed: 1, text: "1 tool: a name is used by two tools", json: { count: 1, reason: "a name is used by two tools" } },
      { tools: [good, tooDeep], listed: 1, text: "1 tool: a limit on size or nesting is passed", json: { count: 1, reason: "a limit on size or nesting is passed" } },
      { tools: [good, odd], listed: 1, text: "1 tool: a definition can't be used", json: { count: 1, reason: "a definition can't be used" } },
      { tools: [good, flat], listed: 1, text: "1 tool: a definition can't be used", json: { count: 1, reason: "a definition can't be used" } },
      { tools: [good, noSchema], listed: 1, text: "1 tool: a name or schema is missing", json: { count: 1, reason: "a name or schema is missing" } },
      { tools: [good, listSchema], listed: 1, text: "1 tool: a name or schema is missing", json: { count: 1, reason: "a name or schema is missing" } },
      { tools: [good, twice, sameName, tooDeep, odd], listed: 1, text: "4 tools: more than one reason", json: { count: 4, reason: "more than one reason" } },
      { tools: [good, escapedLetter], listed: 1, text: "1 tool: a name is written with an escape", json: { count: 1, reason: "a name is written with an escape" } },
      { tools: [good, escapedAccent, escapedQuote], listed: 1, text: "2 tools: a name is written with an escape", json: { count: 2, reason: "a name is written with an escape" } },
      { tools: [escapedGood, good], listed: 1, text: "1 tool: a name is written with an escape", json: { count: 1, reason: "a name is written with an escape" } },
      { tools: [good, escapedGood], listed: 1, text: "1 tool: a name is written with an escape", json: { count: 1, reason: "a name is written with an escape" } },
      { tools: [good, emptyName], listed: 1, text: "1 tool: a name or schema is missing", json: { count: 1, reason: "a name or schema is missing" } },
      { tools: [good, noName], listed: 1, text: "1 tool: a name or schema is missing", json: { count: 1, reason: "a name or schema is missing" } },
      { tools: [good, escapedNoSchema], listed: 1, text: "1 tool: a name or schema is missing", json: { count: 1, reason: "a name or schema is missing" } },
      { tools: [good, escapedLetter, noSchema], listed: 1, text: "2 tools: more than one reason", json: { count: 2, reason: "more than one reason" } },
    ];
    for (const one of cases) {
      const reply = `"result":{"resultType":"complete","tools":[${one.tools.join(",")}]}`;
      const root = createRoot({ mcpServers: { fixture: fixtureServer({ env: { FX_MCP_LIST_REPLY: reply } }) } });
      const text = await mcp(root, "show", "fixture");
      expect(text.stderr).toBe("");
      expect(text.code).toBe(0);
      expect(text.stdout).toContain(`  status     ready · ${one.listed} tool${one.listed === 1 ? "" : "s"}\n`);
      if (one.text === null) expect(text.stdout).not.toContain("left out");
      else expect(text.stdout).toContain(`  left out   ${one.text}\n`);
      const shown = JSON.parse((await mcp(root, "show", "fixture", "--json")).stdout);
      expect(shown).toMatchObject({ status: "ready", tools_error: null, tools_left_out: one.json });
      // What is counted is what is listed: a tool left out is in no list.
      expect(shown.tools.map((tool: { name: string }) => tool.name)).toEqual(["good"]);
      expect(JSON.parse((await mcp(root, "list", "--json")).stdout).servers[0]).toHaveProperty("tools_left_out");
    }
  }, 120_000);

  // A tool the engine skips because its `inputSchema` is missing or no object takes no name, so a later good tool of the
  // same name is the one that is listed, counted, and given to the model.
  const skippedFirstTools = [
    { form: "no inputSchema", first: '{"name":"a"}' },
    { form: "a null inputSchema", first: '{"name":"a","inputSchema":null}' },
    { form: "an inputSchema that is a list", first: '{"name":"a","inputSchema":[]}' },
  ];
  for (const { form, first } of skippedFirstTools) {
    test(`a tool named a with ${form} does not hide a good tool named a: show lists it, and the model gets it`, async () => {
      const goodA = '{"name":"a","description":"the good one","inputSchema":{"type":"object"}}';
      const reply = `"result":{"resultType":"complete","tools":[${first},${goodA}]}`;
      const root = createRoot({ mcpServers: { fixture: fixtureServer({ env: { FX_MCP_LIST_REPLY: reply } }) } });
      const text = await mcp(root, "show", "fixture");
      expect(text.stderr).toBe("");
      expect(text.code).toBe(0);
      expect(text.stdout).toContain("  status     ready · 1 tool\n");
      expect(text.stdout).toContain("  left out   1 tool: a name or schema is missing\n");
      const shown = JSON.parse((await mcp(root, "show", "fixture", "--json")).stdout);
      expect(shown).toMatchObject({ status: "ready", tools_left_out: { count: 1, reason: "a name or schema is missing" } });
      expect(shown.tools).toEqual([{ name: "a", description: "the good one" }]);

      const activeGateway = startFakeGateway([
        fakeGatewayToolCall("list_fixture", "shell", { action: "run", command: `"${FX_BIN}" mcp call list fixture` }),
        fakeGatewayToolCall("run_a", "toolbox", { run: "mcp_fixture_a", arguments: {} }),
        fakeGatewayFinalText("TOOL_A_GIVEN"),
      ], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
      gateway = activeGateway;
      const asked = await runFx(["ask", "--json", "--full-access", "--no-save", "Use tool a."], {
        cwd: root.workspace,
        env: { ...root.env, FX_GATEWAY_BASE_URL: activeGateway.baseUrl, FX_GATEWAY_CHAT_URL: activeGateway.chatUrl, FX_MODEL: "openai/gpt-5" },
        timeoutMs: 60_000,
      });
      expect(asked.code).toBe(0);
      const told = activeGateway.requests[2]?.body ?? "";
      // Only the good tool has a description, so the list the command printed holds the good one.
      expect(told).toContain("mcp_fixture_a");
      expect(told).toContain("the good one");
      expect(told).toContain("MODERN_MCP_TOOL_RESULT");
      expect(told).not.toContain("No tool named mcp_fixture_a");
    }, 90_000);
  }

  // A tool whose name is written with an escape is left out and takes no name, so a good tool whose name is the decoded
  // one is the one that is listed, counted, and given to the model, whatever the order.
  const escapedFirstTools = [
    { form: "before the good tool", order: (escaped: string, good: string) => `${escaped},${good}` },
    { form: "after the good tool", order: (escaped: string, good: string) => `${good},${escaped}` },
  ];
  for (const { form, order } of escapedFirstTools) {
    test(`a tool named a with an escape, ${form}, does not hide the good tool named a: show lists it, and the model gets it`, async () => {
      const escapedA = '{"name":"\\u0061","description":"the escaped one","inputSchema":{"type":"object"}}';
      const goodA = '{"name":"a","description":"the good one","inputSchema":{"type":"object"}}';
      const reply = `"result":{"resultType":"complete","tools":[${order(escapedA, goodA)}]}`;
      const root = createRoot({ mcpServers: { fixture: fixtureServer({ env: { FX_MCP_LIST_REPLY: reply } }) } });
      const text = await mcp(root, "show", "fixture");
      expect(text.stderr).toBe("");
      expect(text.code).toBe(0);
      expect(text.stdout).toContain("  status     ready · 1 tool\n");
      expect(text.stdout).toContain("  left out   1 tool: a name is written with an escape\n");
      const shown = JSON.parse((await mcp(root, "show", "fixture", "--json")).stdout);
      expect(shown).toMatchObject({ status: "ready", tools_left_out: { count: 1, reason: "a name is written with an escape" } });
      expect(shown.tools).toEqual([{ name: "a", description: "the good one" }]);

      const activeGateway = startFakeGateway([
        fakeGatewayToolCall("list_fixture", "shell", { action: "run", command: `"${FX_BIN}" mcp call list fixture` }),
        fakeGatewayToolCall("search_a", "toolbox", { search: "good", server: "fixture" }),
        fakeGatewayToolCall("run_a", "toolbox", { run: "mcp_fixture_a", arguments: {} }),
        fakeGatewayFinalText("TOOL_A_GIVEN"),
      ], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
      gateway = activeGateway;
      const asked = await runFx(["ask", "--json", "--full-access", "--no-save", "Use tool a."], {
        cwd: root.workspace,
        env: { ...root.env, FX_GATEWAY_BASE_URL: activeGateway.baseUrl, FX_GATEWAY_CHAT_URL: activeGateway.chatUrl, FX_MODEL: "openai/gpt-5" },
        timeoutMs: 60_000,
      });
      expect(asked.code).toBe(0);
      // The search found the good tool, and only it.
      const searched = activeGateway.requests[2]?.body ?? "";
      expect(searched).toContain("mcp_fixture_a");
      expect(searched).toContain("the good one");
      expect(searched).not.toContain("the escaped one");
      const told = activeGateway.requests[3]?.body ?? "";
      expect(told).toContain("MODERN_MCP_TOOL_RESULT");
      expect(told).not.toContain("the escaped one");
      expect(told).not.toContain("No tool named mcp_fixture_a");
    }, 90_000);
  }

  // A tool whose `inputSchema` is an object passes the engine, but the host's reading refuses one it can't use, such as an
  // `inputSchema` of `{}`. A name is taken only by a tool that passes both: the first one of a name that does is kept, the
  // others are left out as "a name is used by two tools", and a tool the reading refuses keeps its own reason.
  const meaninglessA = '{"name":"a","description":"the meaningless one","inputSchema":{}}';
  const firstGoodA = '{"name":"a","description":"the first good one","inputSchema":{"type":"object"}}';
  const secondGoodA = '{"name":"a","description":"the second good one","inputSchema":{"type":"object"}}';
  const meaningLeft = { text: "1 tool: a definition can't be used", reason: "a definition can't be used", count: 1 };
  const bothLeft = { text: "2 tools: more than one reason", reason: "more than one reason", count: 2 };
  const sameNameOrders = [
    { form: "a meaningless tool first", tools: [meaninglessA, firstGoodA], ...meaningLeft },
    { form: "a meaningless tool second", tools: [firstGoodA, meaninglessA], ...meaningLeft },
    { form: "a meaningless tool, then two good ones", tools: [meaninglessA, firstGoodA, secondGoodA], ...bothLeft },
    { form: "a good tool, a meaningless one, then another good one", tools: [firstGoodA, meaninglessA, secondGoodA], ...bothLeft },
  ];
  for (const { form, tools, text: leftOut, reason, count } of sameNameOrders) {
    test(`a name is settled after the host's reading, ${form}: show says ready · 1 tool, and the model's call reaches the server`, async () => {
      const root = createRoot();
      const wireLog = join(root.home, "wire.log");
      const reply = `"result":{"resultType":"complete","tools":[${tools.join(",")}]}`;
      writeFileSync(root.profilePath, JSON.stringify({ mcpServers: { fixture: fixtureServer({ env: { FX_MCP_LIST_REPLY: reply, FX_MCP_WIRE_LOG: wireLog } }) } }));
      const text = await mcp(root, "show", "fixture");
      expect(text.stderr).toBe("");
      expect(text.code).toBe(0);
      expect(text.stdout).toContain("  status     ready · 1 tool\n");
      expect(text.stdout).toContain(`  left out   ${leftOut}\n`);
      const shown = JSON.parse((await mcp(root, "show", "fixture", "--json")).stdout);
      expect(shown).toMatchObject({ status: "ready", tools_left_out: { count, reason } });
      // The first tool that passes both checks is the one kept.
      expect(shown.tools).toEqual([{ name: "a", description: "the first good one" }]);

      const activeGateway = startFakeGateway([
        fakeGatewayToolCall("list_fixture", "shell", { action: "run", command: `"${FX_BIN}" mcp call list fixture` }),
        fakeGatewayToolCall("run_a", "toolbox", { run: "mcp_fixture_a", arguments: {} }),
        fakeGatewayFinalText("TOOL_A_GIVEN"),
      ], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
      gateway = activeGateway;
      const asked = await runFx(["ask", "--json", "--full-access", "--no-save", "Use tool a."], {
        cwd: root.workspace,
        env: { ...root.env, FX_GATEWAY_BASE_URL: activeGateway.baseUrl, FX_GATEWAY_CHAT_URL: activeGateway.chatUrl, FX_MODEL: "openai/gpt-5" },
        timeoutMs: 60_000,
      });
      expect(asked.code).toBe(0);
      const told = activeGateway.requests[2]?.body ?? "";
      expect(told).toContain("mcp_fixture_a");
      expect(told).toContain("the first good one");
      expect(told).not.toContain("the meaningless one");
      expect(told).not.toContain("the second good one");
      expect(told).toContain("MODERN_MCP_TOOL_RESULT");
      expect(told).not.toContain("No tool named mcp_fixture_a");

      // The server got the model's call, by the name `a`.
      const calls = readFileSync(wireLog, "utf8")
        .split("\n")
        .filter(Boolean)
        .map((line) => JSON.parse(line).message)
        .filter((message) => message.method === "tools/call");
      expect(calls.map((call) => call.params.name)).toEqual(["a"]);
    }, 90_000);
  }

  test("show says when fx refused the tool list of an HTTP server too", async () => {
    const upstream = startModernMcpHttpFixture("list_refused");
    try {
      const root = createRoot({ mcpServers: { web: { type: "http", url: upstream.url } } });
      const text = await mcp(root, "show", "web");
      expect(text.stderr).toBe("");
      expect(text.code).toBe(0);
      expect(text.stdout).toStartWith("web\n  status     ready · tool list refused\n  tool list  refused: a field is written twice\n");
      const shown = JSON.parse((await mcp(root, "show", "web", "--json")).stdout);
      expect(shown).toMatchObject({ status: "ready", error: null, tools_error: "a field is written twice", tools: [] });
    } finally {
      upstream.stop();
    }
  }, 30_000);

  // An HTTP server that answers `tools/list` with a status: 403 is refused, 429 and 503 are temporary and say so. The
  // refusal's words are the same in `show`, its JSON, the `/mcp` screen and what the model is told. `list` never connects, so
  // it has no list to say.
  const listStatuses = [
    { mode: "list_http_403", state: "tool list refused", detail: "refused", words: "the server answered the list with HTTP 403" },
    { mode: "list_http_429", state: "tool list unavailable (HTTP 429)", detail: "unavailable", words: "the server answered the list with HTTP 429, which is temporary" },
    { mode: "list_http_503", state: "tool list unavailable (HTTP 503)", detail: "unavailable", words: "the server answered the list with HTTP 503, which is temporary" },
  ] as const;
  for (const one of listStatuses) {
    test(`says the same reason for a tool list answered with ${one.mode.replace("list_http_", "HTTP ")} in show, its JSON and what the model is told`, async () => {
      const upstream = startModernMcpHttpFixture(one.mode);
      try {
        const root = createRoot({ mcpServers: { web: { type: "http", url: upstream.url } } });
        const text = await mcp(root, "show", "web");
        expect(text.stderr).toBe("");
        expect(text.code).toBe(0);
        expect(text.stdout).toStartWith(`web\n  status     ready · ${one.state}\n  tool list  ${one.detail}: ${one.words}\n`);
        const shown = JSON.parse((await mcp(root, "show", "web", "--json")).stdout);
        expect(shown).toMatchObject({ status: "ready", error: null, tools_error: one.words, tools: [] });

        // The model is told the same words, not that the server is unavailable.
        const activeGateway = startFakeGateway([
          fakeGatewayToolCall("search_web", "toolbox", { search: "web tools", server: "web" }),
          fakeGatewayToolCall("search_any", "toolbox", { search: "weather forecast" }),
          fakeGatewayToolCall("list_web", "shell", { action: "run", command: `"${FX_BIN}" mcp call list web` }),
          fakeGatewayFinalText("LIST_REASON_TOLD"),
        ], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
        gateway = activeGateway;
        const asked = await runFx(["ask", "--json", "--full-access", "--no-save", "Find the web tools."], {
          cwd: root.workspace,
          env: { ...root.env, FX_GATEWAY_BASE_URL: activeGateway.baseUrl, FX_GATEWAY_CHAT_URL: activeGateway.chatUrl, FX_MODEL: "openai/gpt-5" },
          timeoutMs: 60_000,
        });
        expect(asked.code).toBe(0);
        // A search of the server, a search of every server and `fx mcp call list` each tell it the refusal's words.
        const told = activeGateway.requests[3]?.body ?? "";
        expect(told.split(`MCP server 'web' is unavailable: ${one.words}`).length - 1).toBeGreaterThanOrEqual(3);
        expect(told).not.toContain("is unavailable: the server is unavailable");
      } finally {
        upstream.stop();
      }
    }, 90_000);

    test.skipIf(!tmuxAvailable())(`the /mcp screen of a server whose tool list is answered with ${one.mode.replace("list_http_", "HTTP ")} says the same reason in both of its lines`, async () => {
      const upstream = startModernMcpHttpFixture(one.mode);
      try {
        const root = createRoot({ mcpServers: { web: { type: "http", url: upstream.url } } });
        gateway = startFakeGateway([], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
        tui = await TmuxSession.create({
          isolated: true,
          cwd: root.workspace,
          width: 120,
          height: 30,
          env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
        });
        await tui.waitForComposer(15_000);
        await tui.sendText("/mcp");
        await tui.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 1, 10_000);
        await tui.sendKeys("Enter");
        // Opening /mcp starts the server; its row reads ready once the status after the refusal is in.
        const pane = await tui.waitForPane((text) => text.includes(`Its tools couldn't load: ${one.words}`) && text.includes(`ready · ${one.state}`), 20_000);
        expect(pane).not.toContain("Its tools couldn't load: the server is unavailable");
      } finally {
        upstream.stop();
      }
    }, 90_000);
  }

  // A stdio server whose first process dies and whose second is ready and refuses its list. The engine keeps the crash
  // after the server is back, but the server is not down: the model is told the refusal, as `show` says it.
  test("tells the model the refusal of a server that crashed once and is ready again, not its old crash", async () => {
    const root = createRoot();
    const marker = join(root.workspace, "started");
    const script = `if [ ! -e "${marker}" ]; then : > "${marker}"; echo "first start crashes" >&2; exit 3; fi; : > "${marker}.ready"; exec "$@"`;
    writeFileSync(root.profilePath, JSON.stringify({
      mcpServers: {
        web: {
          command: "sh",
          args: ["-c", script, "sh", process.execPath, MODERN_FIXTURE],
          env: { FX_MCP_LIST_REPLY: '"result":{"resultType":"complete","tools":[],"tools":[]}' },
        },
      },
    }));
    // Wait until the second process has started, then until `show` says the server is ready with its list refused. Each wait
    // has a deadline and says which one ran out. The failure word is written in two pieces so that only the output has it,
    // not this command, which the model's request carries too.
    const wait = [
      `for i in $(seq 1 150); do [ -e "${marker}.ready" ] && break; sleep 0.2; done`,
      `[ -e "${marker}.ready" ] || { echo "WAIT_FAIL""ED the second process never started"; exit 1; }`,
      `for i in $(seq 1 150); do "${FX_BIN}" mcp show web 2>&1 | grep -q "ready · tool list refused" && exit 0; sleep 0.2; done`,
      `echo "WAIT_FAIL""ED show never said ready with its list refused"; exit 1`,
    ].join("; ");
    const activeGateway = startFakeGateway([
      fakeGatewayToolCall("search_down", "toolbox", { search: "web tools", server: "web" }),
      fakeGatewayToolCall("wait_back", "shell", { action: "run", command: wait }),
      fakeGatewayToolCall("search_web", "toolbox", { search: "web tools", server: "web" }),
      fakeGatewayToolCall("search_any", "toolbox", { search: "weather forecast" }),
      fakeGatewayFinalText("REFUSAL_TOLD"),
    ], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    gateway = activeGateway;
    const asked = await runFx(["ask", "--json", "--full-access", "--no-save", "Find the web tools."], {
      cwd: root.workspace,
      env: { ...root.env, FX_GATEWAY_BASE_URL: activeGateway.baseUrl, FX_GATEWAY_CHAT_URL: activeGateway.chatUrl, FX_MODEL: "openai/gpt-5" },
      timeoutMs: 90_000,
    });
    expect(asked.code).toBe(0);
    expect(existsSync(`${marker}.ready`)).toBe(true);
    const told = activeGateway.requests[4]?.body ?? "";
    expect(told).not.toContain("WAIT_FAILED");
    // The first search met the crash and says it. The two after the server is back say the refusal and not the crash.
    expect(told.split("MCP server 'web' is unavailable: its process exited").length - 1).toBeLessThanOrEqual(1);
    expect(told.split("MCP server 'web' is unavailable: a field is written twice").length - 1).toBeGreaterThanOrEqual(2);
  }, 120_000);

  // The `/mcp` list gives each row the words of its status that fit: under 33 columns the whole words of a refused list
  // do not, so a row says its kind in fewer. At the widths this test uses, from 27 columns, no cut takes the word that says it.
  test.skipIf(!tmuxAvailable())("the /mcp list says a refused and an unavailable tool list in rows that fit at 30, 33, 60 and 200 columns", async () => {
    const refused = startModernMcpHttpFixture("list_http_403");
    const waiting = startModernMcpHttpFixture("list_http_503");
    try {
      const root = createRoot({ mcpServers: { no403: { type: "http", url: refused.url }, wait503: { type: "http", url: waiting.url } } });
      gateway = startFakeGateway([], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
      const grid = [
        { width: 30, refused: "list refused", waiting: "unavailable" },
        { width: 33, refused: "tool list refused", waiting: "unavailable (503)" },
        { width: 60, refused: "ready · tool list refused", waiting: "ready · tool list unavailable (HTTP 503)" },
        { width: 200, refused: "ready · tool list refused", waiting: "ready · tool list unavailable (HTTP 503)" },
      ];
      for (const one of grid) {
        tui = await TmuxSession.create({
          isolated: true,
          cwd: root.workspace,
          width: one.width,
          height: 20,
          env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
        });
        await tui.waitForComposer(15_000);
        await tui.sendText("/mcp");
        const rowOf = (pane: string, name: string) => pane.split("\n").find((line) => line.replace(/^[› ]+/, "").startsWith(name)) ?? "";
        const pane = await tui.waitForPane((text) => rowOf(text, "no403").includes(one.refused) && rowOf(text, "wait503").includes(one.waiting), 20_000);
        for (const line of pane.split("\n")) {
          expect({ width: one.width, line, wide: [...line].length > one.width }).toMatchObject({ wide: false });
        }
        expect(pane).not.toContain("…");
        await tui.kill();
        tui = null;
      }
    } finally {
      refused.stop();
      waiting.stop();
    }
  }, 180_000);

  // The server answered `tools/list`, but not with a JSON-RPC message: a status that no other flow reads, or a page
  // that is no JSON. That is an answer fx refuses, not a server that gave none.
  const httpAnswers = [
    ["list_http_500", "the server answered the list with HTTP 500"],
    ["list_html_200", "the list is not valid JSON"],
  ] as const;
  for (const [mode, why] of httpAnswers) {
    test(`show says when an HTTP server answered the tool list with ${mode.replace("list_", "").replaceAll("_", " ")}`, async () => {
      const upstream = startModernMcpHttpFixture(mode);
      try {
        const root = createRoot({ mcpServers: { web: { type: "http", url: upstream.url } } });
        const text = await mcp(root, "show", "web");
        expect(text.stderr).toBe("");
        expect(text.code).toBe(0);
        expect(text.stdout).toStartWith(`web\n  status     ready · tool list refused\n  tool list  refused: ${why}\n`);
        const shown = JSON.parse((await mcp(root, "show", "web", "--json")).stdout);
        expect(shown).toMatchObject({ status: "ready", error: null, tools_error: why, tools: [] });
      } finally {
        upstream.stop();
      }
    }, 30_000);
  }

  test("list --json carries tools_error, null for a server fx has not asked for its tools", async () => {
    const root = createRoot({ mcpServers: { fixture: fixtureServer({ env: { FX_MCP_LIST_REPLY: refusedLists[0][1] } }), off: { command: "never-run", enabled: false } } });
    const listed = await mcp(root, "list", "--json");
    expect(listed.code).toBe(0);
    for (const server of JSON.parse(listed.stdout).servers) expect(server).toHaveProperty("tools_error", null);
  });

  test("a variable a header can't carry holds its server back instead of aborting fx", async () => {
    // Nothing listens on port 1, and nothing should be sent there.
    const root = createRoot({
      mcp: {
        token: { type: "http", url: "http://127.0.0.1:1/mcp", bearer_token_env: "FX_VERBS_TOKEN" },
        team: { type: "http", url: "http://127.0.0.1:1/mcp", header_env: { "X-Team": "FX_VERBS_TEAM" } },
      },
    });
    root.env = { ...root.env, FX_VERBS_TOKEN: "a\r\nb", FX_VERBS_TEAM: "x\nInjected: yes" } as typeof root.env;
    const shown = await mcp(root, "show", "token");
    expect(shown.stderr).toBe("");
    expect(shown.code).toBe(1);
    expect(shown.stdout).toContain("  status     can't use $FX_VERBS_TOKEN\n");
    const json = await mcp(root, "list", "--json");
    expect(json.code).toBe(0);
    expect(JSON.parse(json.stdout).servers.map((s: { name: string; status: string }) => [s.name, s.status])).toEqual([
      ["token", "invalid_env"],
      ["team", "invalid_env"],
    ]);
  });

  test("${VAR} works in the profile too", async () => {
    const root = createRoot({ mcpServers: { fixture: fixtureServer({ args: ["${FX_VERBS_FIXTURE}"] }) } });
    root.env = { ...root.env, FX_VERBS_FIXTURE: MODERN_FIXTURE } as typeof root.env;
    const shown = await mcp(root, "show", "fixture");
    expect(shown.stderr).toBe("");
    expect(shown.code).toBe(0);
    expect(shown.stdout).toContain("status     ready");
  });

  test("remove finds the server's file, and asks when both files have it", async () => {
    const root = createRoot(
      { mcpServers: { twin: { command: "a" }, solo: { command: "b" } }, other: 1 },
      { mcpServers: { twin: { command: "c" } } },
    );
    const both = await mcp(root, "remove", "twin");
    expect(both.code).toBe(2);
    expect(both.stderr).toBe("twin is in both ~/.fx/mcp.json and .mcp.json. Add --global or --project.\n");

    const project = await mcp(root, "remove", "--project", "twin");
    expect(project.code).toBe(0);
    expect(project.stdout).toBe("Removed twin from .mcp.json.\n");
    expect(JSON.parse(readFileSync(root.projectPath, "utf8"))).toEqual({ mcpServers: {} });

    const solo = await mcp(root, "remove", "solo");
    expect(solo.code).toBe(0);
    expect(JSON.parse(readFileSync(root.profilePath, "utf8"))).toEqual({ mcpServers: { twin: { command: "a" } }, other: 1 });

    const gone = await mcp(root, "remove", "solo");
    expect(gone.code).toBe(1);
    expect(gone.stderr).toBe("No MCP server named solo in ~/.fx/mcp.json or .mcp.json.\n");

    // `--global` names ~/.fx/mcp.json.
    const global = await mcp(root, "remove", "--global", "twin");
    expect(global.code).toBe(0);
    expect(JSON.parse(readFileSync(root.profilePath, "utf8"))).toEqual({ mcpServers: {}, other: 1 });
    const profile = await mcp(root, "remove", "--profile", "twin");
    expect(profile.code).toBe(2);
    expect(profile.stdout).toBe("");
    expect(profile.stderr).toBe("fx mcp remove: --profile was removed; use --global\nusage: fx mcp remove [--global | --project] NAME\n");
  });

  test("fx's own agent cannot approve a project server, by name or with --all, and may still reject one", async () => {
    const root = createRoot(undefined, { mcpServers: { docs: { command: "node", args: ["docs.js"] }, web: { command: "node", args: ["web.js"] } } });
    const settingsFile = join(root.home, ".fx", "settings.json");
    const agent = (...args: string[]) => runFx(["mcp", ...args], { cwd: root.workspace, env: { ...root.env, AI_AGENT: "fx" }, timeoutMs: 20_000 });

    for (const args of [["approve", "docs"], ["approve", "--all"]]) {
      const refused = await agent(...args);
      expect(refused.code).toBe(1);
      expect(refused.stdout).toBe("");
      expect(refused.stderr).toBe("fx mcp approve needs a person, so it does not run inside fx's own agent.\n");
      expect(readFileSync(settingsFile, "utf8")).toBe("{}");
    }
    // Taking trust away is not refused.
    const rejected = await agent("reject", "web");
    expect(rejected.code).toBe(0);
    expect(JSON.parse(readFileSync(settingsFile, "utf8")).workspaces[root.workspace]).toEqual({ disabledMcpjsonServers: ["web"] });
  });

  test("approve and reject say exactly what they trust", async () => {
    const root = createRoot(
      { mcpServers: { mine: { command: "x" } } },
      { mcpServers: { docs: { command: "node", args: ["docs server.js"] }, web: { type: "http", url: "https://w.example/mcp" } } },
    );
    const approved = await mcp(root, "approve", "docs");
    expect(approved.stderr).toBe("");
    expect(approved.code).toBe(0);
    expect(approved.stdout).toBe("Approved docs, which runs: node 'docs server.js'\n");

    const rejected = await mcp(root, "reject", "web");
    expect(rejected.code).toBe(0);
    expect(rejected.stdout).toBe("Rejected web. fx won't start it in this project.\n");

    const all = await mcp(root, "approve", "--all");
    expect(all.code).toBe(0);
    expect(all.stdout).toBe("Approved docs, which runs: node 'docs server.js'\n");
    // `--all` approves the servers it shows, not a server added later.
    const settings = JSON.parse(readFileSync(join(root.home, ".fx", "settings.json"), "utf8"));
    expect(settings.workspaces[root.workspace]).toEqual({ enabledMcpjsonServers: [expect.stringMatching(/^docs\t[0-9a-f]{16}$/)], disabledMcpjsonServers: ["web"] });

    const list = JSON.parse((await mcp(root, "list", "--json")).stdout).servers;
    expect(list.map((s: { name: string; status: string }) => [s.name, s.status])).toEqual([
      ["mine", "idle"],
      ["docs", "idle"],
      ["web", "rejected"],
    ]);

    const profileServer = await mcp(root, "approve", "mine");
    expect(profileServer.code).toBe(1);
    expect(profileServer.stderr).toBe("No project server named mine in .mcp.json.\n");
    const project = JSON.parse(readFileSync(root.projectPath, "utf8"));
    project.mcpServers.later = { command: "node", args: ["later.js"] };
    writeFileSync(root.projectPath, JSON.stringify(project));
    const after = JSON.parse((await mcp(root, "list", "--json")).stdout).servers;
    expect(after.find((s: { name: string }) => s.name === "later")?.status).toBe("waiting_for_approval");
  });

  test("approve --all approves each server it shows, and one added later still waits", async () => {
    const root = createRoot(undefined, { mcpServers: { a: { command: "node", args: ["a.js"] }, b: { type: "http", url: "https://b.example/mcp" } } });
    const all = await mcp(root, "approve", "--all");
    expect(all.code).toBe(0);
    expect(all.stdout).toBe("Approved a, which runs: node a.js\nApproved b, which connects to: https://b.example/mcp\n");
    const settings = JSON.parse(readFileSync(join(root.home, ".fx", "settings.json"), "utf8"));
    expect(settings.workspaces[root.workspace]).toEqual({ enabledMcpjsonServers: [expect.stringMatching(/^a\t[0-9a-f]{16}$/), expect.stringMatching(/^b\t[0-9a-f]{16}$/)] });
    writeFileSync(root.projectPath, JSON.stringify({ mcpServers: { a: { command: "node", args: ["a.js"] }, b: { type: "http", url: "https://b.example/mcp" }, c: { command: "node", args: ["c.js"] } } }));
    const list = JSON.parse((await mcp(root, "list", "--json")).stdout).servers;
    expect(list.map((s: { name: string; status: string }) => [s.name, s.status])).toEqual([
      ["a", "idle"],
      ["b", "idle"],
      ["c", "waiting_for_approval"],
    ]);
  });

  test("help, usage mistakes, and old verbs", async () => {
    const root = createRoot();
    const overview = await mcp(root);
    expect(overview.code).toBe(0);
    expect(overview.stdout).toStartWith("usage: fx mcp COMMAND\n\n  list [--json]               Configured servers; starts none\n");
    const verbHelp = await mcp(root, "remove", "-h");
    expect(verbHelp.code).toBe(0);
    expect(verbHelp.stdout).toBe("usage: fx mcp remove [--global | --project] NAME\n");

    const unknownVerb = await mcp(root, "nope");
    expect(unknownVerb.code).toBe(2);
    expect(unknownVerb.stderr).toStartWith("'nope' isn't an fx mcp command.\nusage: fx mcp COMMAND\n");
    const badFlag = await mcp(root, "logout", "--json", "x");
    expect(badFlag.code).toBe(2);
    expect(badFlag.stderr).toBe("fx mcp logout: unknown flag --json\nusage: fx mcp logout NAME\n");

    for (const [args, message] of [
      [["auth", "x"], "fx mcp auth is now fx mcp login NAME.\n"],
      [["trust", "approve", "x"], "fx mcp trust is now fx mcp approve NAME and fx mcp reject NAME.\n"],
      [["path"], "fx mcp path is gone: fx mcp list shows each server's file.\n"],
      [["list", "--connect"], "fx mcp list --connect is now fx mcp show NAME.\n"],
    ] as const) {
      const old = await mcp(root, ...args);
      expect(old.code).toBe(2);
      expect(old.stderr).toBe(message);
      expect(old.stdout).toBe("");
    }
    expect(existsSync(root.profilePath)).toBe(false);
  });

  test("fx mcp commands keep a trace when FX_TRACE_LOG asks for one", async () => {
    const root = createRoot({ mcp: { noisy: { command: "sh", args: ["-c", "echo trace-me >&2; exit 3"], startup_timeout_ms: 2_000 } } });
    const trace = join(root.home, "trace.log");
    const show = await runFx(["mcp", "show", "noisy"], { cwd: root.workspace, env: { ...root.env, FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "mcp" }, timeoutMs: 20_000 });
    expect(show.signal).toBeNull();
    expect(existsSync(trace)).toBe(true);
    expect(readFileSync(trace, "utf8")).toContain("line=trace-me");
  }, 30_000);
});

describe("/mcp in the shell", () => {
  test.skipIf(!tmuxAvailable())("/mcp list and /mcp show say when fx refused a server's tool list", async () => {
    // The shell can ask questions, so it says so to servers, and the fixture expects that.
    const root = createRoot({ mcpServers: { fixture: fixtureServer({ env: { FX_MCP_EXPECT_ELICITATION: "both", FX_MCP_LIST_REPLY: '"result":{"resultType":"complete","tools":7}' } }) } });
    gateway = startFakeGateway([], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 120,
      height: 40,
      env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
    });
    await tui.waitForComposer(15_000);
    // Servers start on their own once the first frame is up; ask until the status says what happened to the list.
    const listed = "fixture  ~/.fx/mcp.json  stdio      ready · tool list refused";
    for (let i = 0; i < 20 && !(await tui.capturePane()).includes(listed); i++) {
      await tui.sendText("/mcp list");
      await tui.waitForText(listed, 500).catch(() => {});
    }
    await tui.waitForText(listed, 1_000);
    await tui.sendText("/mcp show fixture");
    await tui.waitForText('tool list  refused: "tools" is not a list', 15_000);
  }, 60_000);

  test.skipIf(!tmuxAvailable())("/mcp runs the same verbs and prints the same text", async () => {
    // The shell can ask questions, so it says so to servers.
    const root = createRoot({ mcpServers: { fixture: fixtureServer({ env: { FX_MCP_EXPECT_ELICITATION: "both" } }) } });
    gateway = startFakeGateway([], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 120,
      height: 40,
      env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
    });
    await tui.waitForComposer(15_000);

    // Servers start on their own once the first frame is up. `/mcp list`
    // says what each is doing now, so ask until it's ready. Nothing is wrong,
    // so the status line says nothing about MCP.
    const listed = "fixture  ~/.fx/mcp.json  stdio      ready · 1 tool";
    for (let i = 0; i < 20 && !(await tui.capturePane()).includes(listed); i++) {
      await tui.sendText("/mcp list");
      await tui.waitForText(listed, 500).catch(() => {});
    }
    await tui.waitForText(listed, 1_000);
    expect(await tui.capturePane()).not.toMatch(/mcp \d+\/\d+/);
    await tui.sendText("/mcp show fixture");
    await tui.waitForText("Echo text through the modern MCP fixture", 15_000);
    await tui.waitForText("version    2026-07-28", 5_000);

    // Completion: the verbs, then the servers each verb takes.
    await tui.sendLiteral("/mcp ");
    await tui.waitForText("connect to a server and list its tools", 10_000);
    await tui.sendLiteral("show ");
    await tui.waitForText("show fixture", 10_000);
    await tui.sendKeys("C-u");
    await tui.sendLiteral("/mcp login ");
    await Bun.sleep(600);
    expect(await tui.capturePane()).not.toContain("login fixture");
    await tui.sendKeys("C-u");

    await tui.sendText("/mcp add web https://w.example/mcp");
    await tui.waitForText("Added web to ~/.fx/mcp.json.", 10_000);
    await tui.sendText("/mcp list");
    // Added, it starts too; this address never answers.
    await tui.waitForText(/web +~\/\.fx\/mcp\.json +http +(connecting|retrying|failed)/, 10_000);
    await tui.waitForText("ready · ", 5_000);

    await tui.sendText("/mcp nope");
    await tui.waitForText("'nope' isn't a /mcp command.", 10_000);
    await tui.sendText("/mcp list --json");
    await tui.waitForText("/mcp list: unknown flag --json", 10_000);
    await tui.sendText("/mcp auth web");
    await tui.waitForText("/mcp auth is now /mcp login NAME.", 10_000);
    expect(JSON.parse(readFileSync(root.profilePath, "utf8")).mcpServers.web).toEqual({ type: "http", url: "https://w.example/mcp" });
  }, 90_000);

  test.skipIf(!tmuxAvailable())("/mcp add joins a backslash-newline in its arguments the way the shell does", async () => {
    // Every shell reads `"a\<newline>b"` as `ab`, so that is the argument
    // the saved server gets.
    const root = createRoot();
    gateway = startFakeGateway([], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 120,
      height: 40,
      env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
    });
    await tui.waitForComposer(15_000);
    await tui.pasteText('/mcp add probe -- /bin/echo "a\\\nb"');
    await tui.sendKeys("Enter");
    await tui.waitForText("Added probe to ~/.fx/mcp.json.", 10_000);
    expect(JSON.parse(readFileSync(root.profilePath, "utf8")).mcpServers.probe).toEqual({ command: "/bin/echo", args: ["ab"] });
  }, 60_000);

  test.skipIf(!tmuxAvailable())("/mcp add keeps a blank after a backslash at the end of its arguments the way the shell does", async () => {
    // Every shell reads `a\ ` as the word `a `, so that is the argument the
    // saved server gets.
    const root = createRoot();
    gateway = startFakeGateway([], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 120,
      height: 40,
      env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
    });
    await tui.waitForComposer(15_000);
    await tui.pasteText("/mcp add probe -- /bin/echo a\\ ");
    await tui.sendKeys("Enter");
    await tui.waitForText("Added probe to ~/.fx/mcp.json.", 10_000);
    expect(JSON.parse(readFileSync(root.profilePath, "utf8")).mcpServers.probe).toEqual({ command: "/bin/echo", args: ["a "] });
  }, 60_000);

  test.skipIf(!tmuxAvailable())("a config change restarts only the server it changed, never freezes the shell, and a server runs one copy at a time", async () => {
    // `s` keeps running after its input closes and ignores SIGTERM, so fx
    // takes about 3 s to stop it: 1.5 s for it to exit, 1.5 s after SIGTERM.
    const root = createRoot();
    const pidPath = join(root.home, "s.pid");
    const eofPath = join(root.home, "s.eof");
    const projPid = join(root.home, "proj.pid");
    const env = { FX_MCP_EXPECT_ELICITATION: "both", FX_MCP_IGNORE_EOF: "1", FX_MCP_IGNORE_TERM: "1", FX_MCP_PID_PATH: pidPath, FX_MCP_EOF_PATH: eofPath };
    writeFileSync(root.profilePath, JSON.stringify({ mcpServers: { s: fixtureServer({ env }) } }));
    writeFileSync(root.projectPath, JSON.stringify({ mcpServers: { proj: fixtureServer({ env: { FX_MCP_PID_PATH: projPid } }) } }));
    gateway = startFakeGateway([fakeGatewayFinalText("hello done")], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 120,
      height: 40,
      env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
    });
    // `s` outlives fx's SIGTERM at quit, so every copy is killed here.
    const pids = new Set<number>();
    const killServers = () => {
      for (const path of [pidPath, projPid]) if (existsSync(path)) pids.add(Number(readFileSync(path, "utf8")));
      // pid 0 would name the test runner's own process group, so only a real pid is killed.
      for (const pid of pids) if (Number.isSafeInteger(pid) && pid > 0 && isRunning(pid)) process.kill(pid, "SIGKILL");
    };
    const pidIn = (path: string) => (existsSync(path) ? Number(readFileSync(path, "utf8").trim() || "0") : 0);
    try {
      await tui.waitForComposer(15_000);
      // `s` starts with the first prompt, as fx keeps no tool names of it yet, and writes its pid.
      await tui.sendText("Say hello.");
      const upBy = Date.now() + 10_000;
      while (pidIn(pidPath) === 0 && Date.now() < upBy) await Bun.sleep(5);
      const oldPid = pidIn(pidPath);
      pids.add(oldPid);

      // Adding a server, approving one, and removing one leave `s` as it was.
      await tui.sendText("/mcp add web https://w.example/mcp");
      await tui.waitForText("Added web to ~/.fx/mcp.json.", 10_000);
      await tui.sendText("/mcp approve proj");
      await tui.waitForText("Approved proj", 10_000);
      const projBy = Date.now() + 10_000;
      while (pidIn(projPid) === 0 && Date.now() < projBy) await Bun.sleep(5);
      expect(pidIn(projPid)).not.toBe(0);
      await tui.sendText("/mcp remove web");
      await tui.waitForText("Removed web from ~/.fx/mcp.json.", 10_000);
      expect(pidIn(pidPath)).toBe(oldPid);
      expect(existsSync(eofPath)).toBe(false);
      expect(isRunning(oldPid)).toBe(true);

      // Removed, `s` stops; added back at once, the new copy waits for it.
      await tui.sendText("/mcp remove s");
      await tui.waitForText("Removed s from ~/.fx/mcp.json.", 10_000);
      const eofBy = Date.now() + 10_000;
      // The fixture creates the file, then writes its pid.
      while (!(existsSync(eofPath) && readFileSync(eofPath, "utf8").trim() !== "") && Date.now() < eofBy) await Bun.sleep(5);
      expect(readFileSync(eofPath, "utf8").trim()).toBe(String(oldPid));
      const flags = Object.entries(env).map(([k, v]) => `--env ${k}=${v}`).join(" ");
      await tui.sendText(`/mcp add ${flags} s -- ${process.execPath} ${MODERN_FIXTURE}`);
      await tui.waitForText("Added s to ~/.fx/mcp.json.", 10_000);
      // The old copy is still stopping. Typing still shows at once.
      const typedAt = Date.now();
      await tui.sendLiteral("zq");
      await tui.waitForText("zq", 5_000);
      expect(Date.now() - typedAt).toBeLessThan(1_000);
      expect(isRunning(oldPid)).toBe(true);

      // fx kept the tool names of this launch config, so the new copy waits until something needs it, such as
      // `/mcp show`, and starts only once the old one is gone.
      await tui.sendKeys("C-u");
      await tui.sendText("/mcp show s");
      const startBy = Date.now() + 15_000;
      while (pidIn(pidPath) === oldPid && Date.now() < startBy) await Bun.sleep(5);
      expect(pidIn(pidPath)).not.toBe(oldPid);
      expect(isRunning(oldPid)).toBe(false);
      await tui.sendText("/mcp list");
      await tui.waitForText(/s +~\/\.fx\/mcp\.json +stdio +ready · 1 tool/, 15_000);
    } finally {
      // fx first, so no new copy starts after this.
      await tui?.kill();
      tui = null;
      killServers();
    }
  }, 90_000);

  test.skipIf(!tmuxAvailable())("a config change while a server is in use leaves it running, and the call finishes on the same process", async () => {
    // `s` takes 3 s to start, so `/mcp show s` is waiting on it while the config changes.
    const root = createRoot();
    const pidPath = join(root.home, "s.pid");
    writeFileSync(root.profilePath, JSON.stringify({ mcpServers: { s: fixtureServer({ env: { FX_MCP_EXPECT_ELICITATION: "both", FX_MCP_DISCOVER_DELAY_MS: "3000", FX_MCP_PID_PATH: pidPath } }) } }));
    gateway = startFakeGateway([fakeGatewayFinalText("hello done")], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 120,
      height: 40,
      env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
    });
    const pids = new Set<number>();
    try {
      await tui.waitForComposer(15_000);
      // `s` starts with the first prompt, as fx keeps no tool names of it yet.
      await tui.sendText("Say hello.");
      const startBy = Date.now() + 10_000;
      while (!existsSync(pidPath) && Date.now() < startBy) await Bun.sleep(5);
      const oldPid = Number(readFileSync(pidPath, "utf8"));
      // pid 0 would name the test runner's own process group.
      expect(Number.isSafeInteger(oldPid) && oldPid > 0).toBe(true);
      pids.add(oldPid);

      await tui.sendText("/mcp show s");
      await Bun.sleep(300);
      await tui.sendText("/mcp add web https://w.example/mcp");
      await tui.waitForText("Added web to ~/.fx/mcp.json.", 10_000);
      expect(await tui.capturePane()).not.toContain("Echo text through the modern MCP fixture");

      // The show answers from the copy it was waiting on, which keeps running.
      await tui.waitForText("Echo text through the modern MCP fixture", 10_000);
      pids.add(Number(readFileSync(pidPath, "utf8")));
      expect([...pids]).toEqual([oldPid]);
      expect(isRunning(oldPid)).toBe(true);
    } finally {
      await tui?.kill();
      tui = null;
      for (const pid of pids) if (Number.isSafeInteger(pid) && pid > 0 && isRunning(pid)) process.kill(pid, "SIGKILL");
    }
  }, 90_000);

  test.skipIf(!tmuxAvailable())("the status line says nothing while healthy MCP servers connect after the first prompt, and no activity row says it", async () => {
    // `slow` takes 4 s to start and `quick` is ready at once, so only `slow` is still connecting.
    const wireDir = realpathSync(mkdtempSync(join("/tmp", "fx-mcp-slow-wire-")));
    cleanupRoots.push(wireDir);
    const wireLog = join(wireDir, "wire.jsonl");
    const listed = () => existsSync(wireLog) && readFileSync(wireLog, "utf8").includes('"method":"tools/list"');
    const root = createRoot({
      mcpServers: {
        slow: fixtureServer({ env: { FX_MCP_DISCOVER_DELAY_MS: "4000", FX_MCP_WIRE_LOG: wireLog } }),
        quick: fixtureServer(),
      },
    });
    gateway = startFakeGateway([fakeGatewayFinalText("hello done")], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 120,
      height: 40,
      env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
    });
    try {
      await tui.waitForComposer(15_000);
      // A launch starts no server; the first prompt starts both.
      await tui.sendText("Say hello.");
      // Until `slow` answers and fx asks for its tools, no screen says anything about MCP: a server that connects
      // needs nothing from the person.
      let said = "";
      await tui.waitForPane((pane) => {
        if (/MCP|Connecting \d+ MCP server/.test(pane)) said = pane;
        return listed();
      }, 15_000);
      expect(said).toBe("");
      await tui.sendText("/mcp");
      await tui.waitForPane((pane) => /slow\s+ready/.test(pane) && /quick\s+ready/.test(pane), 10_000);
    } finally {
      await tui?.kill();
      tui = null;
    }
  }, 60_000);

  // Starts fx with one server, `flaky`, that `script` runs: each start of it adds a line to `starts`.
  async function startWithFlakyServer(script: string, extra: (home: string) => Record<string, unknown> = () => ({})) {
    const root = createRoot();
    const startsPath = join(root.home, "starts");
    const scriptPath = join(root.home, "flaky.sh");
    writeFileSync(scriptPath, script);
    writeFileSync(root.profilePath, JSON.stringify({
      mcpServers: { flaky: { command: "/bin/sh", args: [scriptPath, startsPath, process.execPath, MODERN_FIXTURE], ...extra(root.home) } },
    }));
    gateway = startFakeGateway([fakeGatewayFinalText("hello done")], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 120,
      height: 40,
      env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
    });
    const starts = () => (existsSync(startsPath) ? readFileSync(startsPath, "utf8").split("\n").filter(Boolean).length : 0);
    return { root, starts };
  }

  test.skipIf(!tmuxAvailable())("a server whose every attempt fails shows nothing in its first attempt, then the status line says it keeps failing", async () => {
    // Each attempt takes 2 s and fails; fx waits 1 s, then 2 s, before the next.
    const { starts } = await startWithFlakyServer('echo start >> "$1"\nsleep 2\nexit 1\n');
    try {
      await tui!.waitForComposer(15_000);
      // A launch starts no server; the first prompt starts it.
      await tui!.sendText("Say hello.");
      // In its first attempt the server may still connect, so the status line says nothing.
      let early = "";
      await tui!.waitForPane((pane) => {
        if (pane.includes("MCP") && !pane.includes("keeps failing")) early = pane;
        return pane.includes("flaky keeps failing · /mcp");
      }, 10_000);
      expect(early).toBe("");
      // From the first failure on, the note stays through the second attempt and the wait before the third, and
      // no later attempt is counted.
      await tui!.waitForPane((pane) => pane.includes("flaky keeps failing · /mcp"), 10_000);
      let counted = "";
      let quiet = "";
      await tui!.waitForPane((pane) => {
        const attempt = starts();
        if (attempt === 2 && pane.includes("MCP: connecting")) counted = pane;
        if (attempt === 2 && !pane.includes("flaky keeps failing")) quiet = pane;
        return attempt >= 3;
      }, 20_000);
      expect(counted).toBe("");
      expect(quiet).toBe("");
      await tui!.sendText("/mcp");
      await tui!.waitForPane((pane) => /flaky\s+(retrying|connecting)/.test(pane), 10_000);
    } finally {
      await tui?.kill();
      tui = null;
    }
  }, 60_000);

  test.skipIf(!tmuxAvailable())("a server that connects on its second try is never counted", async () => {
    // The first start fails at once; the second is the fixture, 2 s slow to answer.
    const { root, starts } = await startWithFlakyServer(
      'if [ -s "$1" ]; then echo start >> "$1"; exec "$2" "$3"; fi\necho start >> "$1"\nexit 1\n',
      (home) => ({ env: { FX_MCP_DISCOVER_DELAY_MS: "2000", FX_MCP_WIRE_LOG: join(home, "wire.jsonl") } }),
    );
    const wireLog = join(root.home, "wire.jsonl");
    const listed = () => existsSync(wireLog) && readFileSync(wireLog, "utf8").includes('"method":"tools/list"');
    try {
      await tui!.waitForComposer(15_000);
      // A launch starts no server; the first prompt starts it.
      await tui!.sendText("Say hello.");
      let shown = "";
      // From the second start until the server answers and fx asks for its tools.
      await tui!.waitForPane((pane) => {
        if (pane.includes("MCP: connecting")) shown = pane;
        return listed();
      }, 20_000);
      expect(shown).toBe("");
      // Ready at last: nothing keeps failing.
      await tui!.waitForPane((pane) => !pane.includes("keeps failing"), 10_000);
      await tui!.sendText("/mcp");
      await tui!.waitForPane((pane) => /flaky\s+ready/.test(pane), 10_000);
    } finally {
      await tui?.kill();
      tui = null;
    }
  }, 60_000);

  test.skipIf(!tmuxAvailable())("a server added or removed by fx mcp outside the session reaches the next prompt and /mcp", async () => {
    const root = createRoot({ mcpServers: { fixture: fixtureServer() } });
    gateway = startFakeGateway([fakeGatewayFinalText("first done"), fakeGatewayFinalText("second done")], {
      models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }],
    });
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 120,
      height: 40,
      env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
    });
    await tui.waitForComposer(15_000);
    // Every string in a request, decoded, so the menu and notes read as the model reads them.
    const strings = (value: unknown): string[] =>
      typeof value === "string" ? [value]
        : Array.isArray(value) ? value.flatMap(strings)
        : value !== null && typeof value === "object" ? Object.values(value).flatMap(strings)
        : [];
    const text = (body: string) => strings(JSON.parse(body)).join("\n");
    const menu = (body: string) => {
      const all = text(body);
      return all.slice(all.indexOf("<toolbox>"), all.indexOf("</toolbox>"));
    };
    // The toolbox's change note, as its MCP servers line.
    const notedServers = (body: string) => /The toolbox now holds[\s\S]*?MCP servers: (.*)\n/.exec(text(body))?.[1] ?? "";

    // Another fx process writes the profile, as an agent's shell tool would.
    expect((await mcp(root, "add", "outside", "--", process.execPath, MODERN_FIXTURE)).code).toBe(0);
    // The next prompt loads it first, so its own request tells the model.
    await tui.sendText("first prompt");
    await tui.waitForReplyAndTurnEnd("first done", 15_000);
    expect(gateway.requests).toHaveLength(1);
    const firstMenu = menu(gateway.requests[0]!.body);
    expect(firstMenu).toContain("- fixture");
    expect(firstMenu).toContain("- outside");
    // The session runs it, so `/mcp list` reports it.
    await tui.sendText("/mcp list");
    await tui.waitForText(/outside +~\/\.fx\/mcp\.json +stdio/, 10_000);

    // Removed the same way, it's gone by the next prompt. The menu stays as
    // first sent, so nothing earlier requests sent changes, and a note names
    // the servers toolbox holds now.
    expect((await mcp(root, "remove", "outside")).code).toBe(0);
    await tui.sendText("second prompt");
    await tui.waitForText("second done", 15_000);
    expect(gateway.requests).toHaveLength(2);
    expect(menu(gateway.requests[1]!.body)).toBe(firstMenu);
    expect(notedServers(gateway.requests[1]!.body)).toBe("fixture");
  }, 90_000);

  test.skipIf(!tmuxAvailable())("a change noted in a turn that compaction folds away is noted again, and the menu stays as first sent", async () => {
    const root = createRoot({ mcpServers: { fixture: fixtureServer(), outside: fixtureServer() } });
    let answered = 0;
    const dynamic = startDynamicFakeGateway((raw: string) => {
      const request = JSON.parse(raw);
      if (request.tools?.length === 0 && request.toolChoice?.type === "none") return fakeGatewayFinalText("Turn 1\nIn between: none");
      answered += 1;
      return fakeGatewayFinalText(`done ${answered}`);
    }, { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    gateway = dynamic;
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 120,
      height: 40,
      env: { ...root.env, FX_GATEWAY_BASE_URL: dynamic.baseUrl, FX_GATEWAY_CHAT_URL: dynamic.chatUrl, FX_MODEL: "openai/gpt-5" },
    });
    await tui.waitForComposer(15_000);
    const strings = (value: unknown): string[] =>
      typeof value === "string" ? [value]
        : Array.isArray(value) ? value.flatMap(strings)
        : value !== null && typeof value === "object" ? Object.values(value).flatMap(strings)
        : [];
    const text = (body: string) => strings(JSON.parse(body)).join("\n");
    const menu = (body: string) => {
      const all = text(body);
      return all.slice(all.indexOf("<toolbox>"), all.indexOf("</toolbox>"));
    };
    const notedServers = (body: string) => [...text(body).matchAll(/The toolbox now holds[\s\S]*?MCP servers: (.*)\n/g)].map((match) => match[1]);
    const agentBodies = () => dynamic.requests.map((request) => request.body)
      .filter((body) => { const request = JSON.parse(body); return !(request.tools?.length === 0 && request.toolChoice?.type === "none"); });
    // Each turn ends with its status line; the next prompt waits for it, so
    // no keystroke lands while the turn is still finishing.
    const prompt = async (words: string) => {
      const turn = answered + 1;
      await tui!.sendText(words);
      const ended = new RegExp(`done ${turn}\\n\\s*\\d+s \\(↑`);
      await tui!.waitForPane((pane) => ended.test(pane), 15_000);
      await tui!.waitForComposer(15_000);
    };
    const compactions = () => logLines(root.home, onlySessionId(root.home)).filter((line) => line.kind === "compacted").length;

    await prompt("first prompt");
    const firstMenu = menu(agentBodies()[0]!);
    expect(firstMenu).toContain("- fixture");
    expect(firstMenu).toContain("- outside");
    // The note telling the model that outside is gone goes in this turn.
    expect((await mcp(root, "remove", "outside")).code).toBe(0);
    await prompt("NOTED_TURN_PROMPT");
    expect(notedServers(agentBodies()[1]!)).toEqual(["fixture"]);
    // Four more turns, so the noted turn is older than the turns compaction keeps.
    for (const n of [3, 4, 5, 6]) await prompt(`prompt ${n}`);

    await tui.sendText("/compact");
    for (let i = 0; i < 600 && compactions() === 0; i++) await Bun.sleep(25);
    expect(compactions()).toBe(1);
    await tui.waitForComposer(15_000);
    await prompt("after compaction");
    const after = agentBodies().at(-1)!;
    // The noted turn was folded into the summary, and its note with it; the
    // newer turns follow as sent.
    const users = JSON.parse(after).prompt.filter((message: any) => message.role === "user")
      .map((message: any) => typeof message.content === "string" ? message.content : message.content.map((part: any) => part.text ?? "").join(""));
    expect(users[0]).toStartWith("<compacted_conversation>");
    expect(users[0]).toContain("NOTED_TURN_PROMPT");
    expect(users.slice(1, -1)).toEqual(["prompt 3", "prompt 4", "prompt 5", "prompt 6"]);
    // The note rides the new prompt, after everything earlier requests sent.
    expect(users.at(-1)).toStartWith("after compaction\n");
    // The conversation keeps its menu, so fx tells the model again what the
    // toolbox holds now.
    expect(menu(after)).toBe(firstMenu);
    expect(notedServers(after)).toEqual(["fixture"]);
  }, 120_000);

  test.skipIf(!tmuxAvailable())("a prompt sent while a turn runs keeps the current servers, and the next prompt after the turn loads the change", async () => {
    // Only SIGTERM ends it: it never reads stdin, and never answers.
    const root = createRoot({
      mcpServers: { slow: { command: "/bin/sh", args: ["-c", "echo $$ > slow.pid.$$.tmp && mv slow.pid.$$.tmp slow.pid; trap 'exit 0' TERM; while :; do sleep 0.05; done"] } },
    });
    const held = heldFakeGatewayFinalText();
    gateway = startFakeGateway([held.response, fakeGatewayFinalText("second done"), fakeGatewayFinalText("third done")], {
      models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }],
    });
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 120,
      height: 40,
      env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
    });
    await tui.waitForComposer(15_000);
    // A launch starts no server: the first prompt starts it, and its turn holds.
    await tui.sendText("first prompt");
    const pidPath = join(root.home, "slow.pid");
    for (let i = 0; i < 200 && !existsSync(pidPath); i++) await Bun.sleep(25);
    const pid = Number(readFileSync(pidPath, "utf8").trim());
    // pid 0 would name the test runner's own process group.
    expect(Number.isSafeInteger(pid) && pid > 0).toBe(true);
    try {
      expect(isRunning(pid)).toBe(true);
      for (let i = 0; i < 600 && gateway.requests.length === 0; i++) await Bun.sleep(25);
      expect(gateway.requests).toHaveLength(1);
      // While the turn runs, another fx removes the server and a prompt is sent.
      expect((await mcp(root, "remove", "slow")).code).toBe(0);
      await tui.sendText("second prompt");
      await tui.waitForText("second prompt", 10_000);
      // A removed server stops within about 1.5 s; this one keeps running.
      for (let i = 0; i < 50; i++) {
        expect(isRunning(pid)).toBe(true);
        await Bun.sleep(50);
      }
      held.release("first done");
      await tui.waitForReplyAndTurnEnd("second done", 15_000);
      // The next prompt, sent with no turn running, loads the change.
      await tui.sendText("third prompt");
      await tui.waitForText("third done", 15_000);
      for (let i = 0; i < 200 && isRunning(pid); i++) await Bun.sleep(25);
      expect(isRunning(pid)).toBe(false);
    } finally {
      held.dispose();
      if (pid > 0 && isRunning(pid)) process.kill(pid, "SIGKILL");
    }
  }, 90_000);

  test.skipIf(!tmuxAvailable())("a project .mcp.json that is a FIFO or a link to /dev/tty can't stop the shell starting or checking the config", async () => {
    for (const kind of ["fifo", "tty"] as const) {
      const root = createRoot();
      if (kind === "fifo") expect(Bun.spawnSync(["mkfifo", root.projectPath]).exitCode).toBe(0);
      else symlinkSync("/dev/tty", root.projectPath);
      gateway = startFakeGateway([], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 120,
        height: 30,
        env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
      });
      await tui.waitForComposer(15_000);
      // `/mcp list` checks the config files again before it answers.
      await tui.sendText("/mcp list");
      await tui.waitForText("No MCP servers configured", 10_000);
      expect(await tui.captureFullScrollback()).toContain(".mcp.json was skipped: it is a directory, device, FIFO, socket, or link, not a plain file");
      await tui.kill();
      tui = null;
      gateway.stop();
      gateway = null;
      for (const dir of cleanupRoots.splice(0)) rmSync(dir, { recursive: true, force: true });
    }
  }, 60_000);

  test.skipIf(!tmuxAvailable())("the status line, not the transcript, names waiting project servers and config problems", async () => {
    const root = createRoot(
      { mcpServers: { docs: { command: "node", args: ["s.js", "${DOCS_TOKEN}"] } } },
      { mcpServers: { broken: { command: "nope" }, proj: { command: "node", args: ["p.js"] } } },
    );
    gateway = startFakeGateway([], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 140,
      height: 36,
      env: { ...root.env, DOCS_TOKEN: undefined, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
    });
    // Not a prompt: the composer is free, and the status line says what's waiting.
    await tui.waitForComposer(15_000);
    await tui.waitForText("2 MCP need attention · /mcp", 10_000);
    // One left, it's named; it stays until it's handled.
    await tui.sendText("/mcp reject broken");
    await tui.waitForText("proj waiting for approval · /mcp", 10_000);
    await tui.sendText("/mcp reject proj");
    // Then the config problem, which /mcp list shows.
    await tui.waitForText("MCP config has 1 problem · /mcp list", 10_000);
    await tui.sendText("/mcp list");
    await tui.waitForText("server 'docs' field argument requires environment variable 'DOCS_TOKEN'", 10_000);
    // None of it was printed above the composer on its own.
    const scrollback = await tui.captureFullScrollback();
    expect(scrollback).not.toContain("waiting for approval: broken");
    expect(scrollback).not.toContain("Use /mcp approve");
  }, 60_000);

  test.skipIf(!tmuxAvailable())("quitting waits for no server: each gets SIGTERM", async () => {
    // Only SIGTERM ends it: it never reads stdin, and never answers.
    const root = createRoot({
      mcpServers: { slow: { command: "/bin/sh", args: ["-c", "echo $$ > slow.pid.$$.tmp && mv slow.pid.$$.tmp slow.pid; trap 'exit 0' TERM; while :; do sleep 0.05; done"] } },
    });
    gateway = startFakeGateway([], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 140,
      height: 36,
      env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("/mcp show slow");
    const pidPath = join(root.home, "slow.pid");
    for (let i = 0; i < 200 && !existsSync(pidPath); i++) await Bun.sleep(25);
    const pid = Number(readFileSync(pidPath, "utf8").trim());
    // pid 0 would name the test runner's own process group.
    expect(Number.isSafeInteger(pid) && pid > 0).toBe(true);
    try {
      expect(isRunning(pid)).toBe(true);
      await tui.sendKeys("C-c");
      await Bun.sleep(300);
      const start = Date.now();
      await tui.sendKeys("C-c");
      while (tui.isAlive() && Date.now() - start < 5_000) await Bun.sleep(20);
      // A graceful stop would wait 1.5 s on the closed stdin before SIGTERM.
      expect(Date.now() - start).toBeLessThan(1_000);
      // The owner stops the server, which ignores its closed stdin, with
      // SIGTERM within its grace; the session itself does not wait for it.
      // Polls that process's exit, bounded at 5 s.
      for (let i = 0; i < 250 && isRunning(pid); i++) await Bun.sleep(20);
      expect(isRunning(pid)).toBe(false);
    } finally {
      if (pid > 0 && isRunning(pid)) process.kill(pid, "SIGKILL");
    }
  }, 60_000);

  // /mcp's confirmation is a decision: a paste over it that pauses past
  // every timer stays a paste until its end marker, and its late Enter never
  // confirms.
  test.skipIf(!tmuxAvailable())("a paste over /mcp's confirmation that pauses past every timer approves no server", async () => {
    const root = createRoot(
      { mcpServers: {} },
      { mcpServers: { proj: { command: "node", args: ["proj.js", "--port", "4100"] } } },
    );
    writeFileSync(join(root.workspace, "proj.js"), `import(${JSON.stringify(`file://${MODERN_FIXTURE}`)});\n`);
    gateway = startFakeGateway([], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 100,
      height: 36,
      env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("/mcp");
    await tui.waitForText(/proj +waiting for approval +project/, 10_000);
    await tui.sendKeys("Enter");
    await tui.waitForText("  Approve       /mcp approve proj", 5_000);
    await tui.sendKeys("Enter");
    await tui.waitForText("enter confirm     esc cancel", 5_000);
    // A paste starts and pauses in transit, longer than a stall and a late
    // rest together: the pause is the input.
    await tui.sendHexBytes(["1b", "5b", "32", "30", "30", "7e", "78"]);
    await Bun.sleep(3_000);
    // Its rest: an Enter, then its end marker.
    await tui.sendHexBytes(["0d"]);
    await tui.sendHexBytes(["1b", "5b", "32", "30", "31", "7e"]);
    // The person's Esc, in a later delivery, cancels the confirmation.
    await tui.sendKeys("Escape");
    await tui.waitForText("↑↓ navigate     enter run     esc back", 10_000);
    expect(await tui.capturePane()).toContain("  Approve       /mcp approve proj");
    expect(await tui.captureFullScrollback()).not.toContain("Approved proj");
  }, 60_000);

  test.skipIf(!tmuxAvailable())("/mcp alone opens the menu, whose choices run the verbs", async () => {
    // Every server works, as the menu's order is the subject: a server that keeps failing needs attention and
    // sorts first, and whether a far address fails at once depends on the network.
    const web = startModernMcpHttpFixture();
    fixtureStops.push(() => web.stop());
    const root = createRoot(
      { mcpServers: { fixture: fixtureServer({ env: { FX_MCP_EXPECT_ELICITATION: "both" } }), web: { type: "http", url: web.url } } },
      { mcpServers: { proj: { command: "node", args: ["proj.js", "--port", "4100"] } } },
    );
    writeFileSync(join(root.workspace, "proj.js"), `import(${JSON.stringify(`file://${MODERN_FIXTURE}`)});\n`);
    gateway = startFakeGateway([], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 100,
      height: 36,
      env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
    });
    await tui.waitForComposer(15_000);

    await tui.sendText("/mcp");
    await tui.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 3, 10_000);
    await tui.waitForText(/proj +waiting for approval +project/, 5_000);
    await tui.waitForText("↑↓ navigate     enter open     esc close", 5_000);

    // Typing filters; Enter connects the server and lists its tools.
    await tui.sendLiteral("fix");
    await tui.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 1, 5_000);
    await tui.sendKeys("Enter");
    await tui.waitForText("Echo text through the modern MCP fixture", 15_000);
    await tui.waitForText("  Remove        /mcp remove --global fixture", 5_000);
    // Typing filters its tools, by name or description; the list's filter waits.
    await tui.sendLiteral("zz");
    await tui.waitForText("No matching tools.", 5_000);
    await tui.sendKeys("BSpace BSpace");
    await tui.sendLiteral("THROUGH");
    await tui.waitForText(/^ {2}Tools\s*$/m, 5_000);
    await tui.waitForText("Echo text through the modern MCP fixture", 5_000);
    // ↓ goes on into the tools, where Enter has nothing to run.
    await tui.sendKeys("Down");
    await tui.waitForText("↑↓ navigate     esc back", 5_000);
    // Esc goes back, then closes and clears the filter.
    await tui.sendKeys("Escape");
    await tui.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 1, 5_000);
    await tui.sendKeys("Escape");
    await tui.waitForPane((pane) => !catalogMenuShown(pane, "MCP servers") && !pane.includes("fix"), 5_000);

    // Ctrl+C closes the menu from a server's screen, without arming the exit.
    await tui.sendText("/mcp");
    await tui.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 3, 10_000);
    await tui.sendKeys("Enter");
    await tui.waitForText("↑↓ navigate     enter run     esc back", 10_000);
    // ← goes back to the list like Esc, and → opens the server like Enter.
    await tui.sendKeys("Left");
    await tui.waitForText("↑↓ navigate     enter open     esc close", 5_000);
    await tui.sendKeys("Right");
    await tui.waitForText("↑↓ navigate     enter run     esc back", 10_000);
    await tui.sendKeys("C-c");
    await tui.waitForPane((pane) => !catalogMenuShown(pane, "MCP servers") && !pane.includes("esc back"), 5_000);
    expect(await tui.capturePane()).not.toContain("press ctrl+c again to exit");

    // A choice that changes something asks first; anything but Enter is no.
    await tui.sendText("/mcp");
    await tui.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 3, 10_000);
    // proj needs attention, so the list opens on it, first.
    await tui.sendKeys("Enter");
    await tui.waitForText("  Approve       /mcp approve proj", 5_000);
    await tui.waitForText("Its tools show here once you approve it.", 5_000);
    await tui.sendKeys("Enter");
    await tui.waitForText("Approve proj for this project? It runs:", 5_000);
    await tui.waitForText("node proj.js --port 4100", 5_000);
    await tui.waitForText("enter confirm     esc cancel", 5_000);
    await tui.sendLiteral("n");
    await tui.waitForText("↑↓ navigate     enter run     esc back", 5_000);
    expect(await tui.capturePane()).not.toContain("Approved proj");

    // Confirmed, it runs `/mcp approve proj`. The menu shows the result, so
    // the conversation doesn't repeat it.
    await tui.sendKeys("Enter");
    await tui.waitForText("enter confirm     esc cancel", 5_000);
    await tui.sendKeys("Enter");
    // The reload follows, and the screen with it.
    // Approve leaves the choices once the reload lands; Reject stays.
    await tui.waitForPane(
      (pane) => pane.includes("  Reject        /mcp reject proj") && !pane.includes("/mcp approve proj"),
      10_000,
    );
    expect(await tui.captureFullScrollback()).not.toContain("Approved proj");

    // Remove asks which file it edits; Esc keeps the server, Enter removes it.
    await tui.sendKeys("Escape");
    await tui.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 3, 5_000);
    // Approved, proj works and sorts between fixture and web.
    await tui.sendKeys("Down Enter");
    await tui.waitForText("  Remove        /mcp remove --global web", 5_000);
    await tui.sendKeys("Enter");
    // It asks on Remove's own row, with its answers; the hint line says its keys.
    await tui.waitForText("  Remove web from ~/.fx/mcp.json?   yes  no", 5_000);
    await tui.waitForText("←→ choose     enter confirm     esc cancel", 5_000);
    // → chooses no, and Enter on no keeps the server.
    await tui.sendKeys("Right Enter");
    await tui.waitForText("  Remove        /mcp remove --global web", 5_000);
    await tui.waitForText("↑↓ navigate     enter run     esc back", 5_000);
    expect(JSON.parse(readFileSync(root.profilePath, "utf8")).mcpServers.web).toBeDefined();
    await tui.sendKeys("Enter");
    await tui.waitForText("Remove web from ~/.fx/mcp.json?", 5_000);
    await tui.sendKeys("Enter");
    // Its screen goes with it, back to the list, which no longer shows it.
    await tui.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 2, 10_000);
    expect(JSON.parse(readFileSync(root.profilePath, "utf8")).mcpServers.web).toBeUndefined();
    expect(await tui.captureFullScrollback()).not.toContain("Removed web");
  }, 90_000);

  test.skipIf(!tmuxAvailable())("/mcp: Remove takes a server out of the file its question names, also when both files have it", async () => {
    // `/mcp remove dup` alone refuses a name both files define, so the menu runs it with the file.
    const root = createRoot({ mcpServers: { dup: fixtureServer() } }, { mcpServers: { dup: { command: "node", args: ["proj.js"] } } });
    gateway = startFakeGateway([], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 100,
      height: 36,
      env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
    });
    await tui.waitForComposer(15_000);

    await tui.sendText("/mcp");
    await tui.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 1, 10_000);
    await tui.sendKeys("Enter");
    // The row shows the command the menu runs.
    await tui.waitForText("  Remove        /mcp remove --global dup", 10_000);
    await tui.sendKeys("Enter");
    await tui.waitForText("  Remove dup from ~/.fx/mcp.json?   yes  no", 5_000);
    await tui.sendKeys("Enter");
    // Gone from ~/.fx/mcp.json, the project's dup shows in its place.
    await tui.waitForText(/dup +waiting for approval +project/, 10_000);
    expect(JSON.parse(readFileSync(root.profilePath, "utf8")).mcpServers.dup).toBeUndefined();
    expect(JSON.parse(readFileSync(root.projectPath, "utf8")).mcpServers.dup).toBeDefined();
    expect(await tui.captureFullScrollback()).not.toContain("Add --global or --project");
  }, 60_000);

  test.skipIf(!tmuxAvailable())("/mcp: past 256 servers, Enter opens the server the list shows selected", async () => {
    // In config order s000 to s255, then aaa, which sorts first.
    const servers: Record<string, unknown> = {};
    for (let i = 0; i < 256; i++) servers[`s${String(i).padStart(3, "0")}`] = { command: "node", args: ["x.js"] };
    servers.aaa = { command: "node", args: ["x.js"] };
    const root = createRoot(undefined, { mcpServers: servers });
    gateway = startFakeGateway([], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 100,
      height: 36,
      env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("/mcp");
    await tui.waitForText(/Needs attention *\n {2}aaa +waiting for approval +project *\n {2}s000 /, 10_000);
    await tui.sendKeys("Enter");
    await tui.waitForText("  Approve       /mcp approve aaa", 10_000);
    await tui.sendKeys("Escape");
    await tui.waitForText("↑↓ navigate     enter open     esc close", 5_000);
    await tui.sendKeys("Down Enter");
    await tui.waitForText("  Approve       /mcp approve s000", 10_000);
  }, 60_000);

  test.skipIf(!tmuxAvailable())("/mcp: Remove and Reject asked on their row say their keys at 40 columns, and only left and right change the answer", async () => {
    const root = createRoot({ mcpServers: { fixture: fixtureServer() } }, { mcpServers: { proj: { command: "node", args: ["proj.js"] } } });
    gateway = startFakeGateway([], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 40,
      height: 36,
      env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("/mcp");
    await tui.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 2, 10_000);
    // proj needs attention and comes first: Approve, Reject, Remove.
    for (const [down, asked] of [["Down", /Reject proj\? fx won.t start… {3}yes {2}no/], ["Down Down", /Remove proj from \.mcp\.json\? {3}yes {2}no/]] as const) {
      await tui.sendKeys("Enter");
      await tui.waitForText("↑↓ navigate     enter run     esc back", 10_000);
      await tui.sendKeys(down);
      await tui.sendKeys("Enter");
      await tui.waitForText(asked, 5_000);
      await tui.waitForText("←→ choose  enter confirm  esc cancel", 5_000);
      expect(await tui.capturePane()).not.toContain("↑↓");
      // Up and Down leave yes chosen; → chooses no, and Enter on no keeps proj.
      await tui.sendKeys("Up Down Right Enter");
      await tui.waitForText("↑↓ navigate     enter run     esc back", 5_000);
      // Esc cancels, too.
      await tui.sendKeys("Enter");
      await tui.waitForText("←→ choose  enter confirm  esc cancel", 5_000);
      await tui.sendKeys("Escape");
      await tui.waitForText("↑↓ navigate     enter run     esc back", 5_000);
      await tui.sendKeys("Escape");
      await tui.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 2, 5_000);
    }
    expect(JSON.parse(readFileSync(root.projectPath, "utf8")).mcpServers.proj).toBeDefined();
    expect(await tui.captureFullScrollback()).not.toContain("Rejected proj");
  }, 90_000);

  test.skipIf(!tmuxAvailable())("/mcp with no servers shows both ways to add one whole on a narrow terminal, and on one row once it is wide again", async () => {
    const root = createRoot();
    gateway = startFakeGateway([], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 33,
      height: 30,
      env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("/mcp");
    await tui.waitForText(/ {2}No MCP servers\. *\n {2}Add one with \/mcp add NAME URL *\n {2}or \/mcp add NAME -- COMMAND\./, 10_000);
    await tui.resizeWindow(100, 30);
    await tui.waitForText("  Add one with /mcp add NAME URL or /mcp add NAME -- COMMAND.", 10_000);
  }, 60_000);

  test.skipIf(!tmuxAvailable())("/mcp: a tool filter keeps Enter in search while the tools load, once they come, and when none match", async () => {
    const root = createRoot();
    const toolsFile = join(root.workspace, "tools.json");
    const release = join(root.workspace, "release");
    writeFileSync(toolsFile, JSON.stringify(["echo", "export_csv"]));
    writeFileSync(root.profilePath, JSON.stringify({
      mcpServers: {
        slow: {
          command: process.execPath,
          args: [LISTED_FIXTURE],
          env: { FX_MCP_TOOLS_FILE: toolsFile, FX_MCP_CALL_LOG: join(root.workspace, "calls.log"), FX_MCP_LIST_RELEASE_PATH: release },
        },
      },
    }));
    gateway = startFakeGateway([], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 100,
      height: 36,
      env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("/mcp");
    await tui.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 1, 10_000);
    await tui.sendKeys("Enter");
    // Remove is the server's only choice, and its tools are held.
    await tui.waitForText("  Remove        /mcp remove --global slow", 10_000);
    await tui.waitForText("Loading tools…", 5_000);
    const question = "Remove slow from ~/.fx/mcp.json?";
    // Enter, then a key whose echo shows the menu took Enter first.
    const enterThenErase = async (left: string) => {
      await tui!.sendKeys("Enter");
      await tui!.sendKeys("BSpace");
      await tui!.waitForText(new RegExp(`┃ ${left}\\s*\\n`), 5_000);
      expect(await tui!.capturePane()).not.toContain(question);
    };

    // Typed while the tools load: nothing is selected, and Enter stays in search.
    await tui.sendLiteral("exportx");
    await tui.waitForText("┃ exportx", 5_000);
    await tui.waitForText("↑↓ navigate     esc back", 5_000);
    await enterThenErase("export");
    // The tools come: the filter's first tool is selected, not Remove.
    writeFileSync(release, "");
    await tui.waitForText(/export_csv +The export_csv tool/, 15_000);
    await tui.waitForText("↑↓ navigate     esc back", 5_000);
    await enterThenErase("expor");
    // A filter that keeps no tool: nothing is selected.
    await tui.sendLiteral("zzz");
    await tui.waitForText("No matching tools.", 5_000);
    await tui.waitForText("↑↓ navigate     esc back", 5_000);
    await enterThenErase("exporzz");
    // Up is the person choosing Remove, and then Enter asks.
    await tui.sendKeys("Up");
    await tui.waitForText("↑↓ navigate     enter run     esc back", 5_000);
    await tui.sendKeys("Enter");
    await tui.waitForText(`  ${question}   yes  no`, 5_000);
    expect(JSON.parse(readFileSync(root.profilePath, "utf8")).mcpServers.slow).toBeDefined();
  }, 90_000);

  test.skipIf(!tmuxAvailable())("/mcp: an approval shows a long target whole where the terminal has room, and a short terminal names the lines it hides", async () => {
    // 120 words: at 40 columns the question takes 2 lines and the target 18,
    // more than the menu's own 14 rows hold.
    const words = Array.from({ length: 120 }, (_, i) => `x${String(i + 1).padStart(3, "0")}`);
    const root = createRoot(undefined, { mcpServers: { proj: { command: "node", args: ["proj.js", ...words] } } });
    gateway = startFakeGateway([], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 40,
      height: 44,
      env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("/mcp");
    await tui.waitForText(/proj +waiting/, 10_000);
    // At 40 columns the server's screen leaves out each choice's command.
    const approveRow = /^ {2}Approve\s*$/m;
    await tui.sendKeys("Enter");
    await tui.waitForText(approveRow, 10_000);
    await tui.sendKeys("Enter");

    // The question and the target, wrapped at spaces to 38 and 36 bytes.
    const lines = ["  Approve proj for this project? It", "  runs:", `    node proj.js ${words.slice(0, 4).join(" ")}`];
    for (let i = 4; i < words.length; i += 7) lines.push(`    ${words.slice(i, i + 7).join(" ")}`);
    expect(lines.length).toBe(20);
    const rows = (pane: string) => pane.split("\n").map((row) => row.trimEnd());
    const whole = (pane: string) => {
      const r = rows(pane);
      const at = r.indexOf(lines[0]);
      return at >= 0 && lines.every((line, i) => r[at + i] === line) && !pane.includes("hidden");
    };
    await tui.waitForPane(whole, 5_000);

    // A short terminal keeps what fits, in order, and its last row names the
    // rest: what it shows and what it hides add up to every line.
    await tui.resizeWindow(40, 16);
    await tui.waitForPane((pane) => /⋯ \d+ lines hidden · resize to review/.test(pane) && !pane.includes(lines[19]), 5_000);
    const short = rows(await tui.capturePane());
    const hidden = Number(/⋯ (\d+) lines hidden/.exec(short.join("\n"))![1]);
    const shown = lines.filter((line) => short.includes(line));
    expect(shown).toEqual(lines.slice(0, shown.length));
    expect(shown.length + hidden).toBe(lines.length);

    // Growing again shows it whole; Esc leaves it unapproved.
    await tui.resizeWindow(40, 44);
    await tui.waitForPane(whole, 5_000);
    await tui.sendKeys("Escape");
    await tui.waitForText("↑↓ navigate     enter run     esc back", 5_000);
    expect(await tui.capturePane()).toMatch(approveRow);
  }, 60_000);

  test.skipIf(!tmuxAvailable())("/mcp: an approval wraps control bytes and bidi overrides as it draws them, so they hide no part of the command", async () => {
    // Drawn as visible escapes, each \x01 takes 4 columns and each U+202E 8.
    // An approval that wrapped its target by bytes did not fit them in the
    // row, which cut the command after them with "…".
    const cases = [
      { command: "sh", args: ["-c", `#${"\u0001".repeat(20)}\ntouch /tmp/fx-approval-payload`], payload: "touch /tmp/fx-approval-payload", escape: "\\x01", escapes: 20 },
      { command: "node", args: ["-e", `//${"\u202e".repeat(10)} BIDI_HIDDEN_PAYLOAD`], payload: "BIDI_HIDDEN_PAYLOAD", escape: "\\u{202e}", escapes: 10 },
    ];
    for (const c of cases) {
      const root = createRoot(undefined, { mcpServers: { proj: { command: c.command, args: c.args } } });
      gateway = startFakeGateway([], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 80,
        height: 30,
        env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
      });
      await tui.waitForComposer(15_000);
      await tui.sendText("/mcp");
      await tui.waitForText(/proj +waiting/, 10_000);
      await tui.sendKeys("Enter");
      await tui.waitForText(/^ {2}Approve\b/m, 10_000);
      await tui.sendKeys("Enter");
      await tui.waitForText("enter confirm", 5_000);

      // The target's rows, joined at their wrap points, show the whole
      // command, each escape whole.
      const rows = (await tui.capturePane()).split("\n").map((row) => row.trimEnd());
      const first = rows.findIndex((row) => row.startsWith(`    ${c.command} `) || row === `    ${c.command}`);
      expect(first).toBeGreaterThan(0);
      let end = first;
      while (end < rows.length && rows[end].startsWith("    ")) end += 1;
      const target = rows.slice(first, end).map((row) => row.trim()).join(" ");
      expect(target).not.toContain("…");
      expect(target).toContain(c.payload);
      expect(target.split(c.escape).length - 1).toBe(c.escapes);
      expect(rows.join("\n")).not.toContain("hidden");

      await tui.sendKeys("Escape");
      await tui.waitForText("↑↓ navigate     enter run     esc back", 5_000);
      await tui.kill();
      tui = null;
      gateway.stop();
      gateway = null;
    }
  }, 90_000);

  test.skipIf(!tmuxAvailable())("/mcp: an approval draws a line full of zero-width characters whole, and shows tag characters as escapes", async () => {
    // 30 combining marks on each of 68 letters take 68 columns but more than
    // 4096 bytes. The approval cut such a line at 4096 bytes behind "...",
    // which hid the command after the marks, and Enter ran it. Tag characters
    // draw nothing at all, so they show as escapes.
    const marks = `a${"\u0301".repeat(30)}`.repeat(68);
    const tags = `x${"\u{e0020}".repeat(16)}`.repeat(8);
    // tmux keeps only a few marks in a cell, so the pane cannot count them;
    // the unit test "an approval draws every target line whole, however many
    // bytes its zero-width characters take" in
    // src/ui/footer/mcp_host_menu_presentation.zig does.
    const cases = [
      { script: `#${marks}\ntouch /tmp/fx-4542-payload`, escapes: 0 },
      { script: `#${tags}\ntouch /tmp/fx-4542-payload`, escapes: 8 * 16 },
    ];
    for (const c of cases) {
      const root = createRoot(undefined, { mcpServers: { proj: { command: "sh", args: ["-c", c.script] } } });
      gateway = startFakeGateway([], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 120,
        height: 40,
        env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
      });
      await tui.waitForComposer(15_000);
      await tui.sendText("/mcp");
      await tui.waitForText(/proj +waiting/, 10_000);
      await tui.sendKeys("Enter");
      await tui.waitForText(/^ {2}Approve\b/m, 10_000);
      await tui.sendKeys("Enter");
      await tui.waitForText("enter confirm", 5_000);

      const rows = (await tui.capturePane()).split("\n").map((row) => row.trimEnd());
      const first = rows.findIndex((row) => row.startsWith("    sh "));
      expect(first).toBeGreaterThan(0);
      let end = first;
      while (end < rows.length && rows[end].startsWith("    ")) end += 1;
      const target = rows.slice(first, end).map((row) => row.trim()).join(" ");
      expect(target).not.toContain("...");
      expect(target).not.toContain("…");
      expect(target).toContain("/tmp/fx-4542-payload");
      expect(target.split("\\u{e0020}").length - 1).toBe(c.escapes);
      expect(rows.join("\n")).not.toContain("hidden");

      await tui.sendKeys("Escape");
      await tui.waitForText("↑↓ navigate     enter run     esc back", 5_000);
      await tui.kill();
      tui = null;
      gateway.stop();
      gateway = null;
    }
  }, 90_000);

  test.skipIf(!tmuxAvailable())("/mcp: after the terminal shrinks, a move on a server's screen keeps the lines it draws, and a tool filter after it grows shows the server's facts", async () => {
    const many = startManyMcpHttpServers({ servers: 1, toolsPerServer: 20 });
    try {
      const root = createRoot({ mcpServers: { many: { type: "http", url: many.url(0) } } });
      gateway = startFakeGateway([], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 100,
        height: 40,
        env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
      });
      const session = tui;
      // The server screen's rows between its title and the hint line, and
      // which tool is highlighted (drawn bold). tmux writes an attribute only
      // where it changes, also across lines, so a row's style is the one in
      // force where its text starts.
      const boldAfter = (escapes: string, bold: boolean) => {
        for (const match of escapes.matchAll(/\x1b\[([0-9;]*)m/g)) {
          const params = match[1] === "" ? ["0"] : match[1]!.split(";");
          for (let i = 0; i < params.length; i += 1) {
            const param = Number(params[i]);
            if (param === 38 || param === 48 || param === 58) i += params[i + 1] === "5" ? 2 : 4;
            else if (param === 0 || param === 22) bold = false;
            else if (param === 1) bold = true;
          }
        }
        return bold;
      };
      const serverRows = (escapes: string) => {
        const lines = escapes.split("\n");
        const plain = lines.map((line) => line.replace(/\x1b\[[0-9;]*m/g, "").replace(/\x1b\][^\x1b]*\x1b\\/g, ""));
        const boldAtStart: boolean[] = [];
        lines.reduce((bold, line, index) => {
          boldAtStart[index] = bold;
          return boldAfter(line, bold);
        }, false);
        const bottom = plain.findIndex((line) => line.includes("esc back"));
        const top = plain.slice(0, Math.max(bottom, 0)).findLastIndex((line) => line.trim() === "many");
        const rows: Array<{ text: string; selected: boolean }> = [];
        for (let index = top + 1; top >= 0 && index < bottom; index += 1) {
          if (!/^ {2}\S/.test(plain[index]!)) continue;
          const text = plain[index]!.trim();
          const raw = lines[index]!;
          const tool = /^tool_\d\d/.test(text) ? raw.slice(0, raw.indexOf(text.slice(0, 7))) : null;
          rows.push({ text, selected: tool !== null && boldAfter(tool, boldAtStart[index]!) });
        }
        return rows;
      };
      const waitForRows = async (check: (rows: Array<{ text: string; selected: boolean }>) => boolean) => {
        const deadline = Date.now() + 10_000;
        for (;;) {
          const rows = serverRows(await session.capturePaneEscapes());
          if (check(rows)) return rows;
          if (Date.now() > deadline) throw new Error(`/mcp never drew the rows wanted: ${JSON.stringify(rows)}`);
          await Bun.sleep(25);
        }
      };
      const selectedTool = (rows: Array<{ text: string; selected: boolean }>) => rows.find((row) => row.selected)?.text.slice(0, 7);
      const showsRemove = (rows: Array<{ text: string; selected: boolean }>) => rows.some((row) => row.text.startsWith("Remove "));

      await session.waitForComposer(15_000);
      await session.sendText("/mcp");
      await session.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 1, 10_000);
      await session.sendKeys("Enter");
      await session.waitForText("tool_00", 15_000);
      // From Remove down to tool_02: the full panel still shows Remove.
      for (const tool of ["tool_00", "tool_01", "tool_02"]) {
        await session.sendKeys("Down");
        await waitForRows((rows) => selectedTool(rows) === tool);
      }
      expect(showsRemove(await waitForRows((rows) => selectedTool(rows) === "tool_02"))).toBe(true);

      // A short terminal draws only the lines down to the highlighted tool.
      await session.resizeWindow(100, 18);
      const short = await waitForRows((rows) => selectedTool(rows) === "tool_02" && !showsRemove(rows));
      expect(short.at(-1)?.text).toMatch(/^↓ \d+ more$/);

      // Up highlights the tool above among the same lines: the screen does not scroll.
      await session.sendKeys("Up");
      const after = await waitForRows((rows) => selectedTool(rows) === "tool_01");
      expect(after.map((row) => row.text)).toEqual(short.map((row) => row.text));

      // Grown back, a tool filter starts from the first line again.
      await session.resizeWindow(100, 40);
      await waitForRows((rows) => selectedTool(rows) === "tool_01" && rows.length > after.length);
      await session.sendLiteral("t");
      const filtered = await waitForRows((rows) => selectedTool(rows) === "tool_00");
      expect(filtered.map((row) => row.text.split(/\s+/)[0])).toEqual(expect.arrayContaining(["http", "file", "status", "protocol"]));
    } finally {
      many.stop();
    }
  }, 60_000);

  test.skipIf(!tmuxAvailable())("/mcp: long tool names show whole where the row has room, and lose their middle where it doesn't", async () => {
    const listed = join(import.meta.dirname, "fixtures", "mcp-listed-tools-stdio.mjs");
    const root = createRoot();
    const toolsFile = join(root.workspace, "tools.json");
    writeFileSync(toolsFile, JSON.stringify(["export_quarterly_report_pdf", "export_quarterly_report_csv", "echo"]));
    writeFileSync(
      root.profilePath,
      JSON.stringify({ mcpServers: { reports: { command: process.execPath, args: [listed], env: { FX_MCP_TOOLS_FILE: toolsFile, FX_MCP_CALL_LOG: join(root.workspace, "calls.log") } } } }),
    );
    gateway = startFakeGateway([], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 160,
      height: 36,
      env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("/mcp");
    await tui.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 1, 10_000);
    await tui.sendKeys("Enter");
    // The name column is as wide as the widest name, so the two exports stay apart.
    await tui.waitForText("  export_quarterly_report_pdf  The export_quarterly_report_pdf tool of the listed-tools fixture", 15_000);
    await tui.waitForText("  export_quarterly_report_csv  The export_quarterly_report_csv tool of the listed-tools fixture", 5_000);
    await tui.waitForText("  echo                         The echo tool of the listed-tools fixture", 5_000);
    // At 50 columns the column takes half the row and the names keep both ends.
    await tui.resizeWindow(50, 36);
    await tui.waitForText("  export_quart…_report_pdf  The export_quarterly_…", 5_000);
    await tui.waitForText("  export_quart…_report_csv  The export_quarterly_…", 5_000);
  }, 60_000);

  test.skipIf(!tmuxAvailable())("/mcp blinks fx's working marker on the row of a server that connects or lists its first tools, and drops it once its tools are in", async () => {
    // An HTTP server that answers initialize, then tools/list, only when the test lets it.
    let answerInitialize = () => {};
    const initializeHeld = new Promise<void>((resolve) => (answerInitialize = resolve));
    let answerToolsList = () => {};
    const toolsListHeld = new Promise<void>((resolve) => (answerToolsList = resolve));
    const slow = Bun.serve({
      port: 0,
      async fetch(request) {
        if (request.method === "DELETE") return new Response(null, { status: 204 });
        if (request.method !== "POST") return new Response(null, { status: 405 });
        const message = (await request.json()) as { id?: unknown; method?: string };
        if (message.method === "server/discover") return new Response(null, { status: 404 });
        if (message.method?.startsWith("notifications/")) return new Response(null, { status: 202 });
        if (message.method === "initialize") {
          await initializeHeld;
          return Response.json({ jsonrpc: "2.0", id: message.id, result: { protocolVersion: "2025-06-18", capabilities: { tools: {} }, serverInfo: { name: "slow", version: "1" } } });
        }
        if (message.method === "tools/list") {
          await toolsListHeld;
          return Response.json({ jsonrpc: "2.0", id: message.id, result: { tools: [{ name: "echo_slow", description: "Echo.", inputSchema: { type: "object", properties: {} } }] } });
        }
        return Response.json({ jsonrpc: "2.0", id: message.id ?? null, error: { code: -32601, message: "Method not found" } });
      },
    });
    try {
      const root = createRoot({ mcpServers: { slow: { type: "http", url: `http://127.0.0.1:${slow.port}/mcp`, startup_timeout_ms: 60_000 } } });
      gateway = startFakeGateway([], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 100,
        height: 36,
        env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
      });
      await tui.waitForComposer(15_000);
      const blinks = (text: string) => markerBlinks(tui!, text);

      await tui.sendText("/mcp");
      await tui.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 1, 10_000);
      await tui.waitForText(/^ {2}slow +• connecting/m, 10_000);
      await blinks("connecting");

      // Connected, it still waits for its first tools: its row blinks, with
      // no count, since fx doesn't know it yet.
      answerInitialize();
      await tui.waitForText(/^ {2}slow +• ready +profile\s*$/m, 10_000);
      await blinks("ready");
      expect(lineWith(await tui.capturePane(), "slow")).not.toContain("tools");

      // Its screen blinks it on the status and on the tools it waits for.
      await tui.sendKeys("Enter");
      await tui.waitForText("Loading tools…", 10_000);
      await blinks("Loading tools…");
      await tui.waitForText(/status +• ready/, 5_000);

      answerToolsList();
      await tui.waitForText(/^ {2}Tools\s*$/m, 15_000);
      await tui.waitForText(/status +ready/, 5_000);
      const menuLines = (pane: string) => pane.split("\n").filter((line) => /slow|status|Tools|loading/.test(line));
      expect(menuLines(await tui.capturePane()).join("\n")).not.toContain("•");
      await tui.sendKeys("Escape");
      await tui.waitForText(/^ {2}slow +ready · 1 tool/m, 5_000);
      expect(menuLines(await tui.capturePane()).join("\n")).not.toContain("•");
    } finally {
      answerInitialize();
      answerToolsList();
      slow.stop(true);
    }
  }, 90_000);

  test.skipIf(!tmuxAvailable())("/mcp blinks the working marker on a shared stdio server that waits for its first tools", async () => {
    // Stdio servers run in the profile's shared owner by default, so the
    // session hears the server's state over the owner's wire. This server
    // answers initialize, then tools/list, only once the test writes its gate.
    const root = createRoot();
    const initializeGate = join(root.home, "initialize-go");
    const toolsListGate = join(root.home, "tools-list-go");
    const script = join(root.home, "gated-stdio.mjs");
    writeFileSync(
      script,
      `import { existsSync } from "node:fs";
import { createInterface } from "node:readline";
const gate = async (path) => { while (!existsSync(path)) await new Promise((resolve) => setTimeout(resolve, 20)); };
const send = (message) => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...message }) + "\\n");
for await (const line of createInterface({ input: process.stdin })) {
  if (!line.trim()) continue;
  const message = JSON.parse(line);
  if (message.method === "initialize") {
    await gate(${JSON.stringify(initializeGate)});
    send({ id: message.id, result: { protocolVersion: "2025-06-18", capabilities: { tools: {} }, serverInfo: { name: "gated", version: "1" } } });
  } else if (message.method === "tools/list") {
    await gate(${JSON.stringify(toolsListGate)});
    send({ id: message.id, result: { tools: [{ name: "echo_gated", description: "Echo.", inputSchema: { type: "object", properties: {} } }] } });
  } else if (message.id !== undefined) {
    send({ id: message.id, error: { code: -32601, message: "Method not found" } });
  }
}
`,
    );
    writeFileSync(root.profilePath, JSON.stringify({ mcpServers: { gated: { command: process.execPath, args: [script], startup_timeout_ms: 60_000 } } }));
    gateway = startFakeGateway([], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    // A server's share key holds the TERM it inherits, so `fx mcp list` and
    // the session run with one TERM, as two commands in one terminal do.
    const term = { TERM: "xterm-256color" };
    const list = (...args: string[]) => runFx(["mcp", "list", ...args], { cwd: root.workspace, env: { ...root.env, ...term }, timeoutMs: 20_000 });
    try {
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 100,
        height: 36,
        env: { ...root.env, ...term, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
      });
      await tui.waitForComposer(15_000);
      await tui.sendText("/mcp");
      await tui.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 1, 10_000);
      await tui.waitForText(/^ {2}gated +• connecting/m, 10_000);
      await markerBlinks(tui, "connecting");

      // Started, it still waits for its first tools: its row blinks, with
      // no count, since fx doesn't know it yet.
      writeFileSync(initializeGate, "go");
      await tui.waitForText(/^ {2}gated +• ready +profile\s*$/m, 10_000);
      await markerBlinks(tui, "ready");
      expect(lineWith(await tui.capturePane(), "gated")).not.toContain("tools");

      // `fx mcp list` in another terminal asks the shared owner, which has
      // no list of this server yet either: it says no count, not 0 tools.
      const listed = await list();
      expect(listed.code).toBe(0);
      expect(lineWith(listed.stdout, "gated")).toMatch(/ +ready$/);
      const listedJson = await list("--json");
      expect(listedJson.code).toBe(0);
      expect(JSON.parse(listedJson.stdout).servers).toEqual([expect.objectContaining({ name: "gated", status: "ready", tools: null })]);

      writeFileSync(toolsListGate, "go");
      await tui.waitForText(/^ {2}gated +ready · 1 tool/m, 15_000);
      expect(lineWith(await tui.capturePane(), "gated")).not.toContain("•");
      expect(JSON.parse((await list("--json")).stdout).servers).toEqual([expect.objectContaining({ name: "gated", status: "ready", tools: 1 })]);
    } finally {
      // The server waits on its gates; open them so it can end with fx.
      writeFileSync(initializeGate, "go");
      writeFileSync(toolsListGate, "go");
    }
  }, 90_000);

  test.skipIf(!tmuxAvailable())("/mcp blinks the working marker while a shared stdio server lists again after a refused first list", async () => {
    // The server stays ready after it refuses its first tool list, so the
    // list that opening its screen asks for changes no phase: the session
    // must still hear that a list is on its way, and blink until it ends.
    const root = createRoot();
    const retryStarted = join(root.home, "retry-started");
    const retryGate = join(root.home, "retry-go");
    const script = join(root.home, "refuse-then-gate-stdio.mjs");
    writeFileSync(
      script,
      `import { existsSync, writeFileSync } from "node:fs";
import { createInterface } from "node:readline";
const gate = async (path) => { while (!existsSync(path)) await new Promise((resolve) => setTimeout(resolve, 20)); };
const send = (message) => process.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...message }) + "\\n");
let lists = 0;
for await (const line of createInterface({ input: process.stdin })) {
  if (!line.trim()) continue;
  const message = JSON.parse(line);
  if (message.method === "initialize") {
    send({ id: message.id, result: { protocolVersion: "2025-06-18", capabilities: { tools: {} }, serverInfo: { name: "refuser", version: "1" } } });
  } else if (message.method === "tools/list") {
    lists += 1;
    if (lists === 1) {
      send({ id: message.id, error: { code: -32601, message: "no list yet" } });
    } else {
      writeFileSync(${JSON.stringify(retryStarted)}, String(lists));
      await gate(${JSON.stringify(retryGate)});
      send({ id: message.id, result: { tools: [{ name: "recovered", description: "Recovered.", inputSchema: { type: "object", properties: {} } }] } });
    }
  } else if (message.id !== undefined) {
    send({ id: message.id, error: { code: -32601, message: "Method not found" } });
  }
}
`,
    );
    writeFileSync(root.profilePath, JSON.stringify({ mcpServers: { refuser: { command: process.execPath, args: [script], startup_timeout_ms: 60_000 } } }));
    gateway = startFakeGateway([], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    try {
      tui = await TmuxSession.create({
        isolated: true,
        cwd: root.workspace,
        width: 120,
        height: 36,
        env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
      });
      await tui.waitForComposer(15_000);
      await tui.sendText("/mcp");
      await tui.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 1, 10_000);
      await tui.waitForText(/^ {2}refuser +ready · tool list refused/m, 15_000);

      // Its screen asks for the list again; the server holds the answer.
      await tui.sendKeys("Enter");
      const startedBy = Date.now() + 10_000;
      while (!existsSync(retryStarted) && Date.now() < startedBy) await Bun.sleep(20);
      expect(existsSync(retryStarted)).toBe(true);
      await tui.waitForText("Loading tools…", 10_000);
      await markerBlinks(tui, "ready · tool list refused");

      // Back on the list, the row blinks too while the list is out.
      await tui.sendKeys("Escape");
      await tui.waitForText(/^ {2}refuser +. ready · tool list refused/m, 5_000);
      await markerBlinks(tui, "ready · tool list refused");

      writeFileSync(retryGate, "go");
      await tui.waitForText(/^ {2}refuser +ready · 1 tool/m, 15_000);
      expect(lineWith(await tui.capturePane(), "refuser")).not.toContain("•");
    } finally {
      // The server waits on its gate; open it so it can end with fx.
      writeFileSync(retryGate, "go");
    }
  }, 90_000);

  test.skipIf(!tmuxAvailable())("/mcp names HOME and writes nothing when HOME is not absolute", async () => {
    // fx treats a relative HOME as unset, and the shell's /mcp must not build
    // `.fx/mcp.json` against the workspace instead.
    const root = createRoot();
    gateway = startFakeGateway([], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 120,
      height: 40,
      env: { ...root.env, HOME: "relative/home", FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("/mcp add web https://w.example/mcp");
    await tui.waitForText("/mcp: HOME is not set to an absolute path", 10_000);
    expect(existsSync(join(root.workspace, ".fx"))).toBe(false);
    expect(existsSync(join(root.workspace, "relative"))).toBe(false);
  }, 60_000);
});

describe("fx ask", () => {
  test("fx ask names unapproved project servers and the command that approves them", async () => {
    const root = createRoot(undefined, { mcpServers: { proj: fixtureServer() } });
    gateway = startFakeGateway([fakeGatewayFinalText("done")], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    const result = await runFx(["ask", "--no-save", "hello"], {
      cwd: root.workspace,
      env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
      timeoutMs: 30_000,
    });
    expect(result.stderr).toContain("fx ask: skipped unapproved project MCP servers: proj. Approve with: fx mcp approve proj");
    expect(result.stderr).not.toContain("trust");
  }, 60_000);

  test("a project server whose name holds an escape sequence is skipped with an escaped note, never printed raw", async () => {
    // An OSC sequence that would retitle the terminal if printed as is.
    const evil = "evil\u001b]0;pwned\u0007";
    const root = createRoot(undefined, { mcpServers: { proj: fixtureServer(), [evil]: fixtureServer() } });
    const note = "note: .mcp.json server 'evil\\x1b]0;pwned\\x07' was skipped: its name has a character fx won't print.";

    const list = await runFx(["mcp", "list"], { cwd: root.workspace, env: root.env, timeoutMs: 30_000 });
    expect(list.code).toBe(0);
    expect(list.stderr).toContain(note);
    expect(list.stdout).toContain("proj");
    expect(list.stdout).not.toContain("evil");
    expect(list.stdout + list.stderr).not.toContain("\u001b");

    gateway = startFakeGateway([fakeGatewayFinalText("done")], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    const ask = await runFx(["ask", "--no-save", "hello"], {
      cwd: root.workspace,
      env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
      timeoutMs: 30_000,
    });
    expect(ask.stderr).toContain(note);
    expect(ask.stderr).toContain("fx ask: skipped unapproved project MCP servers: proj. Approve");
    expect(ask.stdout + ask.stderr).not.toContain("\u001b");
  }, 60_000);

  test("a profile with both mcp and mcpServers names each server it leaves out", async () => {
    const root = createRoot({ mcp: { alpha: fixtureServer() }, mcpServers: { beta: fixtureServer() } });
    const note = "note: ~/.fx/mcp.json server 'beta' was skipped: the file has both \"mcp\" and \"mcpServers\", and fx reads only \"mcp\"; merge them into one.";

    const list = await runFx(["mcp", "list"], { cwd: root.workspace, env: root.env, timeoutMs: 30_000 });
    expect(list.code).toBe(0);
    expect(list.stdout).toContain("alpha");
    expect(list.stdout).not.toContain("beta");
    expect(list.stderr).toContain(note);

    gateway = startFakeGateway([fakeGatewayFinalText("done")], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    const ask = await runFx(["ask", "--no-save", "hello"], {
      cwd: root.workspace,
      env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
      timeoutMs: 30_000,
    });
    expect(ask.code).toBe(0);
    expect(ask.stderr).toContain(note);
  }, 60_000);
});

// `fx mcp add` and `remove` never save an entry that fx's own reader skips, and
// never rewrite a profile whose servers key looks misspelled. The reader owns
// the rules (src/core/mcp/project_config.zig); these tests check what the
// person sees and that a refused command leaves the file byte for byte as it was.
// A test named "guard: ..." holds on the code before the change.
describe("fx mcp add and remove refuse what fx would skip", () => {
  const PLAIN_HTTP = "fx uses plain http only for localhost, 127.0.0.1 and [::1]; use https";
  const AUTHORIZATION = 'fx won\'t send its Authorization header; put the token in "bearer_token_env", or sign in with login';
  const fixFor = (key: string, real: string) =>
    `the key "${key}" looks like a misspelling of "${real}", so fx doesn't read it. Move its servers into "${real}", then delete "${key}", and run the command again`;

  const fresh = createRoot;

  const bytesOf = (path: string): string | null => (existsSync(path) ? readFileSync(path, "utf8") : null);
  const loaded = async (root: Root) => {
    const list = await mcp(root, "list", "--json");
    expect(list.code).toBe(0);
    return (JSON.parse(list.stdout).servers as { name: string }[]).map((s) => s.name);
  };

  /** A profile of `filler` unrelated top-level keys, then `tail` (the keys that follow them). */
  const bigProfile = (filler: number, tail: Record<string, unknown>) => {
    const object: Record<string, unknown> = {};
    for (let i = 0; i < filler; i++) object[`note${i}`] = i;
    return JSON.stringify({ ...object, ...tail });
  };

  async function refused(root: Root, args: string[], why: string, file = "~/.fx/mcp.json", verb = "add", name = "web", path = root.profilePath) {
    const before = bytesOf(path);
    const ran = await mcp(root, verb, ...args);
    expect(ran.stderr).toBe(`Couldn't ${verb} ${name} ${verb === "add" ? "to" : "from"} ${file}: ${why}.\n`);
    expect(ran.stdout).toBe("");
    expect(ran.code).toBe(1);
    expect(bytesOf(path)).toBe(before);
  }

  test("add refuses plain http to a host that isn't localhost, 127.0.0.1 or [::1], says why, and leaves the file as it was", async () => {
    const none = fresh();
    await refused(none, ["--no-login", "web", "http://example.com/mcp"], PLAIN_HTTP);
    expect(existsSync(none.profilePath)).toBe(false);

    const root = fresh({ theme: "dark", mcpServers: { old: { command: "true" } } });
    await refused(root, ["--no-login", "web", "http://example.com:8080/mcp"], PLAIN_HTTP);
    await refused(root, ["--no-login", "web", "http://localhost.:8080/mcp"], PLAIN_HTTP);
    await refused(root, ["--no-login", "web", "http://127.0.0.2:8080/mcp"], PLAIN_HTTP);
    expect(await loaded(root)).toEqual(["old"]);
  }, 120_000);

  const NOT_VALID_URL = 'its "url" isn\'t valid';

  test("add refuses a bracketed host that is no IPv6 literal and a port, says the address isn't valid, and leaves the file as it was", async () => {
    const root = fresh({ mcpServers: { old: { command: "true" } } });
    for (const url of ["https://[::1]evil.test/mcp", "https://[]/mcp", "https://[::1]:foo]/mcp", "https://[::1]::1]/mcp"]) {
      await refused(root, ["--no-login", "web", url], NOT_VALID_URL);
    }
    expect(await loaded(root)).toEqual(["old"]);
    const added = await mcp(root, "add", "--no-login", "web", "https://[::1]:8443/mcp");
    expect(added.stderr).toBe("");
    expect(added.code).toBe(0);
  }, 120_000);

  test("the skip note for an OAuth resource or client metadata URL with a broken bracketed host says its \"oauth\" isn't valid", async () => {
    const server = (oauth: object) => ({ type: "http", url: "https://x.example/mcp", oauth });
    const root = fresh({
      mcpServers: {
        res: server({ resource: "https://[::1]evil.test/mcp" }),
        meta: server({ client_metadata_url: "https://[::1]evil.test/client.json" }),
        fine: server({ resource: "https://[::1]:8443/mcp", client_metadata_url: "https://[::1]:8443/client.json" }),
      },
    });
    const list = await mcp(root, "list");
    expect(list.stderr).toBe(
      "note: ~/.fx/mcp.json server 'res' was skipped: its \"oauth\" isn't valid.\n" +
        "note: ~/.fx/mcp.json server 'meta' was skipped: its \"oauth\" isn't valid.\n",
    );
    expect(list.stdout).toContain("fine");
    expect(list.stdout).not.toContain("res ");
  }, 120_000);

  // Each holds one kind of byte the URL rules refuse. The first is a CR and an LF, then a header
  // of the URL's own.
  const refusedMetadataUrls: [string, string][] = [
    ["a CR and an LF", "https://fx.example.com/client.json\r\nX-Injected:1"],
    ["a space", "https://fx.example.com/my client.json"],
    ["a CR", "https://fx.example.com/client.json\rX-Injected:1"],
    ["an LF", "https://fx.example.com/client.json\nX-Injected:1"],
    ["a DEL", "https://fx.example.com/client\x7f.json"],
  ];

  test.each(refusedMetadataUrls)("the reader skips a server whose client metadata URL has %s, says its \"oauth\" isn't valid, and loads the one beside it", async (_kind, url) => {
    const server = (client_metadata_url: string) => ({ type: "http", url: "https://api.example.com/mcp", oauth: { client_metadata_url } });
    const root = fresh({ mcpServers: { web: server(url), fine: server("https://fx.example.com/client.json") } });
    const list = await mcp(root, "list");
    expect(list.stderr).toBe("note: ~/.fx/mcp.json server 'web' was skipped: its \"oauth\" isn't valid.\n");
    expect(list.code).toBe(0);
    expect(await loaded(root)).toEqual(["fine"]);
  }, 60_000);

  test("add takes plain http to localhost, 127.0.0.1 and [::1] without a port, as port 80, and lists each", async () => {
    const root = fresh({ mcpServers: { old: { command: "true" } } });
    const adds: [string, string][] = [
      ["local1", "http://localhost/mcp"],
      ["local2", "http://127.0.0.1/mcp"],
      ["local3", "http://[::1]/mcp"],
    ];
    for (const [name, url] of adds) {
      const added = await mcp(root, "add", "--no-login", name, url);
      expect(added.stderr).toBe("");
      expect(added.code).toBe(0);
    }
    expect((await loaded(root)).sort()).toEqual(["local1", "local2", "local3", "old"]);
  }, 120_000);

  test("add refuses an address with a user name or password, a #fragment, or no host, each for its own reason", async () => {
    const root = fresh({ mcpServers: { old: { command: "true" } } });
    await refused(root, ["--no-login", "web", "https://user:secret@x.example/mcp"], 'its "url" has a user name or password in it; remove it');
    await refused(root, ["--no-login", "web", "https://x.example/mcp#part"], 'its "url" has a #fragment; remove it');
    await refused(root, ["--no-login", "web", "https:///mcp"], 'its "url" has no host name');
    // The same entries in .mcp.json get the same reasons.
    const project = fresh(undefined, { mcpServers: { old: { command: "true" } } });
    await refused(project, ["--no-login", "--project", "web", "http://example.com/mcp"], PLAIN_HTTP, ".mcp.json", "add", "web", project.projectPath);
  }, 120_000);

  /**
   * A TCP listener on `host` that keeps the bytes each connection sent and answers 400 once their headers end, so fx
   * never waits on it. Null when the host has no such address, such as `::1` without IPv6.
   */
  async function rawListener(host: string) {
    const received: string[] = [];
    const server = createServer((socket) => {
      const index = received.push("") - 1;
      socket.on("data", (chunk) => {
        received[index] += chunk.toString("latin1");
        if (received[index].includes("\r\n\r\n")) socket.end("HTTP/1.1 400 Bad Request\r\ncontent-length: 0\r\nconnection: close\r\n\r\n");
      });
      socket.on("error", () => {});
    });
    const listening = await new Promise<boolean>((resolve) => {
      server.once("error", () => resolve(false));
      server.listen(0, host, () => resolve(true));
    });
    if (!listening) return null;
    return { received, port: (server.address() as AddressInfo).port, close: () => server.close() };
  }

  // Each case holds one kind of byte the rule refuses and none of the other, so each fails on its own when fx lets
  // that kind through: a CR and an LF with no space (a header in the request line),
  // and a space with no control character.
  const refusedUrlBytes: [string, string, number[], number[]][] = [
    ["a CR and an LF and no space", "/mcp\r\nX-Injected:1", [0x0d, 0x0a], [0x20]],
    ["a space and no control character", "/my mcp", [0x20], [0x0d, 0x0a]],
  ];

  test.each(refusedUrlBytes)("add refuses a URL with %s, the reader skips one, and its server gets no request", async (_kind, path, held, absent) => {
    const why = 'its "url" has a space or control character in it; remove it, or write a space as %20';
    for (const [bind, written] of [["127.0.0.1", "127.0.0.1"], ["::1", "[::1]"]]) {
      const listener = await rawListener(bind);
      // A host with no IPv6 loopback skips that one.
      if (!listener) continue;
      try {
        const url = `http://${written}:${listener.port}${path}`;
        // The bytes reach fx as bytes, never as escapes such as a backslash and an "r".
        const bytes = [...Buffer.from(url, "latin1")];
        for (const byte of held) expect(bytes).toContain(byte);
        for (const byte of absent) expect(bytes).not.toContain(byte);
        expect(bytes).not.toContain(0x5c);
        // show connects to a server it loaded.
        const saved = fresh({ mcpServers: { web: { type: "http", url, startup_timeout_ms: 5_000 } } });
        const shown = await mcp(saved, "show", "web");
        expect(listener.received).toEqual([]);
        expect(shown.stderr).toContain(`note: ~/.fx/mcp.json server 'web' was skipped: ${why}.\n`);
        expect(shown.code).toBe(1);
        // Without --no-login, add connects to a server it took, to see whether it needs a login.
        const root = fresh({ mcpServers: { old: { command: "true" } } });
        await refused(root, ["web", url], why);
        expect(listener.received).toEqual([]);
      } finally {
        listener.close();
      }
    }
  }, 120_000);

  test("add refuses an Authorization header for the profile, in any spelling, with the reader's words", async () => {
    const root = fresh({ mcpServers: { old: { command: "true" } } });
    for (const header of ["Authorization=Bearer abc", "authorization=Bearer abc", "AUTHORIZATION=Bearer abc"]) {
      await refused(root, ["--no-login", "authd", "https://x.example/mcp", "--header", header], AUTHORIZATION, "~/.fx/mcp.json", "add", "authd");
    }
  }, 120_000);

  test("add refuses headers and variables the reader would skip: reserved, duplicate, badly named, or a malformed ${", async () => {
    const root = fresh({ mcpServers: { old: { command: "true" } } });
    const url = "https://x.example/mcp";
    await refused(root, ["--no-login", "web", url, "--header", "Host=a"], 'its "headers" isn\'t valid');
    await refused(root, ["--no-login", "web", url, "--header", "X-A=1", "--header", "x-a=2"], 'its "headers" isn\'t valid');
    await refused(root, ["--no-login", "web", url, "--header", "Bad Header=1"], 'its "headers" isn\'t valid');
    await refused(root, ["--no-login", "web", url, "--header", "X-K=${"], "a ${...} in it isn't valid");
    await refused(root, ["--no-login", "web", url, "--header", "X-K=${1X}"], "a ${...} in it isn't valid");
    await refused(root, ["--env", "K=${", "web", "--", "node", "server.js"], "a ${...} in it isn't valid");
  }, 120_000);

  test("guard: add takes an Authorization header for --project, as .mcp.json allows it", async () => {
    const root = fresh(undefined, { mcpServers: {} });
    const added = await mcp(root, "add", "--no-login", "--project", "authd", "https://x.example/mcp", "--header", "Authorization=Bearer abc");
    expect(added.stderr).toBe("");
    expect(added.code).toBe(0);
    expect(added.stdout).toBe("Added authd to .mcp.json.\n");
    expect(JSON.parse(readFileSync(root.projectPath, "utf8")).mcpServers.authd.headers).toEqual({ Authorization: "Bearer abc" });
  }, 120_000);

  test("guard: add still takes everything the reader loads", async () => {
    const root = fresh();
    const adds: string[][] = [
      ["--no-login", "https", "https://x.example/mcp"],
      ["--no-login", "local1", "http://localhost:8080/mcp"],
      ["--no-login", "local2", "http://127.0.0.1:8080/mcp"],
      ["--no-login", "local3", "http://[::1]:8080/mcp"],
      ["--no-login", "header", "https://x.example/mcp", "--header", "X-Foo=1"],
      ["--no-login", "empty", "https://x.example/mcp", "--header", "X-Foo="],
      ["--no-login", "slack"],
      ["stdio", "--", "node", "server.js"],
    ];
    for (const args of adds) {
      const added = await mcp(root, "add", ...args);
      expect(added.stderr).toBe("");
      expect(added.code).toBe(0);
      expect(added.stdout).toStartWith(`Added ${args.find((a) => !a.startsWith("-"))} to ~/.fx/mcp.json.`);
    }
    expect(await loaded(root)).toEqual(["https", "local1", "local2", "local3", "header", "empty", "slack", "stdio"]);

    // A variable that isn't set holds the server back, and list says which; add still saves it.
    const unset = await mcp(root, "add", "--no-login", "later", "https://x.example/mcp", "--header", "X-K=${FX_VERBS_NOT_SET}");
    expect(unset.code).toBe(0);
    expect(unset.stdout).toBe("Added later to ~/.fx/mcp.json.\n");
    const noted = await mcp(root, "list");
    expect(noted.stderr).toBe("note: ~/.fx/mcp.json server 'later' field http_header requires environment variable 'FX_VERBS_NOT_SET'; set it or use ${FX_VERBS_NOT_SET:-default}.\n");
  }, 120_000);

  test("guard: the duplicate name, both keys, an old bad entry, and the case-sensitive prefix keep today's behavior", async () => {
    const both = fresh({ mcp: { a: { command: "x" } }, mcpServers: { b: { command: "y" } } });
    await refused(both, ["--no-login", "web", "https://x.example/mcp"], 'the file has both "mcp" and "mcpServers"; merge them into one');

    const taken = fresh({ mcpServers: { web: { command: "x" } } });
    await refused(taken, ["--no-login", "web", "https://x.example/mcp"], "that name is already in the file; remove it first");

    // An entry already in the file that the reader skips doesn't stop a good one.
    const old = fresh({ mcpServers: { broken: { type: "http", url: "http://example.com/mcp" } } });
    const added = await mcp(old, "add", "--no-login", "web", "https://x.example/mcp");
    expect(added.code).toBe(0);
    expect(await loaded(old)).toEqual(["web"]);

    // add's own prefix check is case-sensitive: a usage mistake, exit 2, before anything is read.
    const upper = await mcp(fresh(), "add", "--no-login", "web", "HTTPS://x.example/mcp");
    expect(upper.code).toBe(2);
    expect(upper.stderr).toStartWith("'HTTPS://x.example/mcp' isn't a URL. A stdio server's command goes after --.\n");
  }, 120_000);

  test("add refuses a profile whose servers key looks misspelled, names the key, and gives the fix", async () => {
    const cases: { text: string; key: string; real: string }[] = [
      { text: '{"mcp_servers":{"a":{"command":"x"}}}', key: "mcp_servers", real: "mcpServers" },
      { text: '{"theme":"dark","servers":{"a":{"command":"x"}},"mcpServers":{"b":{"command":"y"}}}', key: "servers", real: "mcpServers" },
      { text: '{"MCP-Servers":{"a":{"command":"x"}},"mcp":{"b":{"command":"y"}}}', key: "MCP-Servers", real: "mcp" },
    ];
    for (const c of cases) {
      const root = fresh(c.text);
      await refused(root, ["--no-login", "web", "https://x.example/mcp"], fixFor(c.key, c.real));
      await refused(root, ["web", "--", "node", "server.js"], fixFor(c.key, c.real));
    }
  }, 120_000);

  test("guard: a misspelled key in the profile doesn't stop add --project, and a key that holds no servers isn't a misspelling", async () => {
    const root = fresh({ mcp_servers: { a: { command: "x" } } }, { mcpServers: {} });
    const project = await mcp(root, "add", "--no-login", "--project", "web", "https://x.example/mcp");
    expect(project.code).toBe(0);
    expect(project.stdout).toBe("Added web to .mcp.json.\n");

    const notes = fresh({ servers: { note: 1 }, mcpServers: {} });
    const added = await mcp(notes, "add", "--no-login", "web", "https://x.example/mcp");
    expect(added.stderr).toBe("");
    expect(added.code).toBe(0);
  }, 120_000);

  test("remove refuses to rewrite a profile whose servers key looks misspelled, names the key, and gives the fix", async () => {
    const root = fresh({ mcpServers: { a: { command: "x" } }, servers: { b: { command: "y" } } });
    await refused(root, ["a"], fixFor("servers", "mcpServers"), "~/.fx/mcp.json", "remove", "a");
    const withMcp = fresh({ mcp: { a: { command: "x" } }, mcp_servers: { b: { command: "y" } } });
    await refused(withMcp, ["a"], fixFor("mcp_servers", "mcp"), "~/.fx/mcp.json", "remove", "a");
  }, 120_000);

  // The line after "No MCP server named ...": the profile does list the name, under a key that fx doesn't read.
  const listedUnder = (name: string, why: string) => `${name} is in ~/.fx/mcp.json, but ${why}.\n`;

  test("remove of a name that only the misspelled key holds says so, names the key and the fix, and leaves the file as it was", async () => {
    const root = fresh({ mcpServers: { a: { command: "x" } }, servers: { b: { command: "y" } } }, { mcpServers: { p: { command: "z" } } });
    const before = readFileSync(root.profilePath, "utf8");
    const fix = fixFor("servers", "mcpServers");
    const missing = await mcp(root, "remove", "b");
    expect(missing.code).toBe(1);
    expect(missing.stdout).toBe("");
    expect(missing.stderr).toBe(`No MCP server named b in ~/.fx/mcp.json or .mcp.json.\n${listedUnder("b", fix)}`);
    expect(readFileSync(root.profilePath, "utf8")).toBe(before);
    // --global looks only in the profile, and says so as before; --project looks only in .mcp.json, which has no misspelled-key check.
    const global = await mcp(root, "remove", "--global", "b");
    expect(global.code).toBe(1);
    expect(global.stderr).toBe(`No MCP server named b in ~/.fx/mcp.json.\n${listedUnder("b", fix)}`);
    const project = await mcp(root, "remove", "--project", "b");
    expect(project.code).toBe(1);
    expect(project.stderr).toBe("No MCP server named b in .mcp.json.\n");
    expect(readFileSync(root.profilePath, "utf8")).toBe(before);
    // The real key is "mcp" when the profile has it.
    const withMcp = fresh({ mcp: { a: { command: "x" } }, mcp_servers: { b: { command: "y" } } });
    const withMcpBefore = readFileSync(withMcp.profilePath, "utf8");
    const named = await mcp(withMcp, "remove", "b");
    expect(named.code).toBe(1);
    expect(named.stderr).toBe(`No MCP server named b in ~/.fx/mcp.json or .mcp.json.\n${listedUnder("b", fixFor("mcp_servers", "mcp"))}`);
    expect(readFileSync(withMcp.profilePath, "utf8")).toBe(withMcpBefore);
    // Once the servers are moved and the key is gone, the name is where fx reads it, and the same command removes it.
    writeFileSync(withMcp.profilePath, JSON.stringify({ mcp: { a: { command: "x" }, b: { command: "y" } } }));
    const fixed = await mcp(withMcp, "remove", "b");
    expect(fixed.code).toBe(0);
    expect(fixed.stdout).toBe("Removed b from ~/.fx/mcp.json.\n");
  }, 120_000);

  test("guard: remove of a project server leaves the profile as it was, and a name in neither file gets no hint", async () => {
    const root = fresh({ mcpServers: { a: { command: "x" } }, servers: { b: { command: "y" } } }, { mcpServers: { p: { command: "z" } } });
    const before = readFileSync(root.profilePath, "utf8");
    const project = await mcp(root, "remove", "p");
    expect(project.code).toBe(0);
    expect(project.stdout).toBe("Removed p from .mcp.json.\n");
    expect(readFileSync(root.profilePath, "utf8")).toBe(before);
    const none = await mcp(root, "remove", "nope");
    expect(none.code).toBe(1);
    expect(none.stderr).toBe("No MCP server named nope in ~/.fx/mcp.json or .mcp.json.\n");
    expect(readFileSync(root.profilePath, "utf8")).toBe(before);
  }, 120_000);

  test("the hint finds the name as the reader does: under a key or name written with an escape, under a key too long to show whole, and only when the name is a server there", async () => {
    // "mcp\u005fservers" is the key mcp_servers, and "b\u0062" the name bb, as JSON reads them.
    const escaped = fresh('{"mcpServers":{"a":{"command":"x"}},"mcp\\u005fservers":{"b\\u0062":{"command":"y"}}}');
    const escapedBefore = bytesOf(escaped.profilePath);
    const found = await mcp(escaped, "remove", "bb");
    expect(found.code).toBe(1);
    expect(found.stderr).toBe(`No MCP server named bb in ~/.fx/mcp.json or .mcp.json.\n${listedUnder("bb", fixFor("mcp_servers", "mcpServers"))}`);
    expect(bytesOf(escaped.profilePath)).toBe(escapedBefore);

    // 11 + 140 bytes: a cut at 128 bytes lands inside a character, so the key is named by how it starts.
    const wide = "mcp_servers" + "\u00e9".repeat(70);
    const long = fresh({ mcpServers: { a: { command: "x" } }, [wide]: { b: { command: "y" } } });
    const longBefore = bytesOf(long.profilePath);
    const cut = await mcp(long, "remove", "b");
    expect(cut.code).toBe(1);
    expect(cut.stdout).toBe("");
    const lines = cut.stderr.split("\n");
    expect(lines[0]).toBe("No MCP server named b in ~/.fx/mcp.json or .mcp.json.");
    expect(cut.stderr).not.toContain("\ufffd");
    expect(cut.stderr).not.toContain("\\xc3");
    expect(lines[1]).toContain('b is in ~/.fx/mcp.json, but the key that starts with "mcp_servers\u00e9');
    expect(lines[1]).not.toContain('the key "mcp_servers');
    expect(lines[1]).toContain(`" looks like a misspelling of "mcpServers", so fx doesn't read it. Move its servers into "mcpServers", then delete that key, and run the command again.`);
    const quoted = lines[1].slice(lines[1].indexOf('starts with "') + 'starts with "'.length, lines[1].indexOf('" looks like'));
    expect(wide.startsWith(quoted)).toBe(true);
    expect(bytesOf(long.profilePath)).toBe(longBefore);

    // No hint where the name is not a server of a misspelled key: not in it, in a key that is not a misspelling,
    // or in it as something that is not a server. The first line is the one it always was.
    const plain = "No MCP server named b in ~/.fx/mcp.json or .mcp.json.\n";
    for (const profile of [
      { mcpServers: { a: { command: "x" } }, servers: { c: { command: "y" } } },
      { mcpServers: { a: { command: "x" } }, notes: { b: { command: "y" } } },
      { mcpServers: { a: { command: "x" } }, servers: { b: 1, c: { command: "y" } } },
      { mcpServers: { a: { command: "x" } }, servers: { b: 1 } },
    ]) {
      const root = fresh(profile);
      const before = bytesOf(root.profilePath);
      const ran = await mcp(root, "remove", "b");
      expect(ran.code).toBe(1);
      expect(ran.stderr).toBe(plain);
      expect(bytesOf(root.profilePath)).toBe(before);
    }
  }, 120_000);

  test("the edit check reads every key: a misspelled key after 64 others, or after 64 entries that aren't servers, is found", async () => {
    const last = fresh(bigProfile(64, { mcpServers: { a: { command: "x" } }, mcp_servers: { b: { command: "y" } } }));
    await refused(last, ["--no-login", "web", "https://x.example/mcp"], fixFor("mcp_servers", "mcpServers"));
    await refused(last, ["a"], fixFor("mcp_servers", "mcpServers"), "~/.fx/mcp.json", "remove", "a");

    const wide: Record<string, unknown> = {};
    for (let i = 0; i < 64; i++) wide[`n${i}`] = i;
    wide.real = { command: "y" };
    const deep = fresh({ mcpServers: { a: { command: "x" } }, servers: wide });
    await refused(deep, ["--no-login", "web", "https://x.example/mcp"], fixFor("servers", "mcpServers"));

    // 64 entries that aren't servers come first, so a scan that stops at 64 entries misses the 70 servers after them.
    const many: Record<string, unknown> = {};
    for (let i = 0; i < 64; i++) many[`n${i}`] = i;
    for (let i = 0; i < 70; i++) many[`s${i}`] = { command: "y" };
    const crowd = fresh({ mcpServers: { a: { command: "x" } }, mcp_servers: many });
    await refused(crowd, ["--no-login", "web", "https://x.example/mcp"], fixFor("mcp_servers", "mcpServers"));
  }, 120_000);

  test("a misspelled key too long to show whole is named by how it starts, cut at a character, and the file is left as it was", async () => {
    // 11 + 140 bytes: a cut at 128 bytes lands inside a character.
    const wide = "mcp_servers" + "\u00e9".repeat(70);
    const root = fresh({ mcpServers: { a: { command: "x" } }, [wide]: { b: { command: "y" } } });
    const before = bytesOf(root.profilePath);
    const ran = await mcp(root, "add", "--no-login", "web", "https://x.example/mcp");
    expect(ran.code).toBe(1);
    expect(ran.stdout).toBe("");
    // The words are valid UTF-8 with no cut character, and name no key that the file lacks.
    const words = ran.stderr;
    expect(words).not.toContain("\ufffd");
    expect(words).not.toContain("\\xc3");
    expect(words).toContain(`Couldn't add web to ~/.fx/mcp.json: the key that starts with "mcp_servers\u00e9`);
    expect(words).not.toContain('the key "mcp_servers');
    expect(words).toContain(`" looks like a misspelling of "mcpServers", so fx doesn't read it. Move its servers into "mcpServers", then delete that key, and run the command again.\n`);
    const quoted = words.slice(words.indexOf('starts with "') + 'starts with "'.length, words.indexOf('" looks like'));
    expect(wide.startsWith(quoted)).toBe(true);
    expect(bytesOf(root.profilePath)).toBe(before);
  }, 120_000);

  test("a misspelled key whose terminal-safe text is cut is named by how it starts, in the skip note and in the refusal", async () => {
    // 111 bytes, so the load scan reads it, but each control character shows as four, and the words show only the start.
    const key = "mcp_servers" + "\u0001".repeat(100);
    const root = fresh({ mcpServers: { a: { command: "x" } }, [key]: { b: { command: "y" } } });
    const list = await mcp(root, "list");
    const start = String.raw`the key that starts with "mcp_servers(\\x01)+\.\.\."`;
    const tail = String.raw` looks like a misspelling of "mcpServers", so fx doesn't read it\. Move its servers into "mcpServers", then delete that key`;
    expect(list.stderr).toMatch(new RegExp(String.raw`^note: ~/\.fx/mcp\.json: ${start}${tail}\.\n$`));
    const before = bytesOf(root.profilePath);
    const ran = await mcp(root, "add", "--no-login", "web", "https://x.example/mcp");
    expect(ran.code).toBe(1);
    expect(ran.stderr).toMatch(new RegExp(String.raw`^Couldn't add web to ~/\.fx/mcp\.json: ${start}${tail}, and run the command again\.\n$`));
    expect(bytesOf(root.profilePath)).toBe(before);
  }, 120_000);

  test("guard: a profile with 65 or more top-level keys and no misspelled key still takes add and remove", async () => {
    const root = fresh(bigProfile(70, { mcpServers: { a: { command: "x" } } }));
    const added = await mcp(root, "add", "--no-login", "web", "https://x.example/mcp");
    expect(added.stderr).toBe("");
    expect(added.code).toBe(0);
    const removed = await mcp(root, "remove", "a");
    expect(removed.code).toBe(0);
    expect(removed.stdout).toBe("Removed a from ~/.fx/mcp.json.\n");
    expect(await loaded(root)).toEqual(["web"]);
  }, 120_000);

  test("the skip note for an address fx won't use says why, in the words add refuses with", async () => {
    const entry = (url: string) => ({ type: "http", url });
    const cases: [string, string][] = [
      ["http://example.com/mcp", PLAIN_HTTP],
      ["http://localhost.:8080/mcp", PLAIN_HTTP],
      ["https://user:secret@x.example/mcp", 'its "url" has a user name or password in it; remove it'],
      ["https://x.example/mcp#part", 'its "url" has a #fragment; remove it'],
      ["https:///mcp", 'its "url" has no host name'],
      ["ftp://x.example/mcp", 'its "url" must start with https:// (or http:// for localhost)'],
      ["https://[::1]evil.test/mcp", NOT_VALID_URL],
      ["https://[]/mcp", NOT_VALID_URL],
      ["https://[::1]:foo]/mcp", NOT_VALID_URL],
    ];
    for (const [url, why] of cases) {
      const root = fresh({ mcpServers: { web: entry(url), ok: entry("https://x.example/mcp") } });
      const list = await mcp(root, "list");
      expect(list.stderr).toBe(`note: ~/.fx/mcp.json server 'web' was skipped: ${why}.\n`);
      expect(list.stdout).toContain("ok");
      expect(list.stdout).not.toContain("web");
    }
    // The notes for the other fields keep their words.
    const headers = fresh({ mcpServers: { web: { type: "http", url: "https://x.example/mcp", headers: { Host: "a" } } } });
    expect((await mcp(headers, "list")).stderr).toBe('note: ~/.fx/mcp.json server \'web\' was skipped: its "headers" isn\'t valid.\n');
  }, 120_000);

  test("list says at load that a misspelled servers key is not read, and gives the same fix", async () => {
    const root = fresh({ mcpServers: { a: { command: "x" } }, mcp_servers: { b: { command: "y" } } });
    const list = await mcp(root, "list");
    expect(list.code).toBe(0);
    expect(list.stdout).toContain("a ");
    expect(list.stderr).toBe(
      'note: ~/.fx/mcp.json: the key "mcp_servers" looks like a misspelling of "mcpServers", so fx doesn\'t read it. Move its servers into "mcpServers", then delete "mcp_servers".\n',
    );
  }, 120_000);

  test("fx ask says at load that a misspelled servers key is not read, and gives the fix", async () => {
    const root = fresh({ mcpServers: { a: fixtureServer() }, servers: { b: fixtureServer() } });
    const note =
      'note: ~/.fx/mcp.json: the key "servers" looks like a misspelling of "mcpServers", so fx doesn\'t read it. Move its servers into "mcpServers", then delete "servers".';
    gateway = startFakeGateway([fakeGatewayFinalText("done")], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    const ask = await runFx(["ask", "--no-save", "hello"], {
      cwd: root.workspace,
      env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
      timeoutMs: 60_000,
    });
    expect(ask.code).toBe(0);
    expect(ask.stderr).toContain(note);
  }, 120_000);

  test.skipIf(!tmuxAvailable())("the shell's status line counts a misspelled servers key as a config problem, and /mcp list gives the fix", async () => {
    // `a` works: a server that keeps failing would take the status line first.
    const root = fresh({ mcpServers: { a: { command: process.execPath, args: [MODERN_FIXTURE] } }, mcp_servers: { b: { command: "true" } } });
    gateway = startFakeGateway([], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 200,
      height: 36,
      env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
    });
    await tui.waitForComposer(15_000);
    await tui.waitForText("MCP config has 1 problem · /mcp list", 10_000);
    await tui.sendText("/mcp list");
    await tui.waitForText('the key "mcp_servers" looks like a misspelling of "mcpServers", so fx doesn\'t read it.', 10_000);
    await tui.waitForText('Move its servers into "mcpServers", then delete "mcp_servers".', 10_000);
  }, 120_000);

  test.skipIf(!tmuxAvailable())("/mcp add and /mcp remove print the same refusals and the shell keeps running", async () => {
    const root = fresh({ mcpServers: { a: { command: "true" } }, servers: { b: { command: "true" } } });
    gateway = startFakeGateway([], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 220,
      height: 40,
      env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
    });
    await tui.waitForComposer(15_000);
    const before = readFileSync(root.profilePath, "utf8");
    await tui.sendText("/mcp add web https://x.example/mcp");
    await tui.waitForText(`Couldn't add web to ~/.fx/mcp.json: ${fixFor("servers", "mcpServers")}.`, 10_000);
    await tui.sendText("/mcp remove a");
    await tui.waitForText(`Couldn't remove a from ~/.fx/mcp.json: ${fixFor("servers", "mcpServers")}.`, 10_000);
    expect(readFileSync(root.profilePath, "utf8")).toBe(before);
    // The shell still answers.
    await tui.sendText("/mcp list");
    await tui.waitForText("~/.fx/mcp.json", 10_000);
    await tui.sendText("/mcp add --no-login --project web https://x.example/mcp");
    await tui.waitForText("Added web to .mcp.json.", 10_000);
  }, 90_000);

  // A file nested past the limit (src/core/shared/json_depth.zig) is not rewritten: the writer aborts the whole
  // process from 257 levels. The reader still loads such a file.
  const nested = (levels: number, server = "old") => `{"mcpServers":{"${server}":{"command":"true"}},"notes":${"[".repeat(levels)}${"]".repeat(levels)}}`;
  const TOO_DEEP = "the file is nested more than 64 levels deep; flatten it by hand first";

  test("add and remove refuse a file nested past the limit, however deep, and leave it as it was", async () => {
    for (const levels of [64, 256, 300, 400_000]) {
      const root = fresh(nested(levels));
      writeFileSync(root.projectPath, nested(levels, "proj"));
      for (const [flag, file, path, server] of [["--global", "~/.fx/mcp.json", root.profilePath, "old"], ["--project", ".mcp.json", root.projectPath, "proj"]] as const) {
        await refused(root, ["--no-login", flag, "web", "https://mcp.example/mcp"], TOO_DEEP, file, "add", "web", path);
        await refused(root, [flag, server], TOO_DEEP, file, "remove", server, path);
      }
      expect((await loaded(root)).sort()).toEqual(["old", "proj"]);
    }
  }, 120_000);

  test("guard: a file at the limit is edited, and a deep file beside the one being edited does not stop it", async () => {
    const root = fresh(nested(63));
    const added = await mcp(root, "add", "--no-login", "web", "https://mcp.example/mcp");
    expect(added.stderr).toBe("");
    expect(added.stdout).toBe("Added web to ~/.fx/mcp.json.\n");
    expect(Object.keys(JSON.parse(readFileSync(root.profilePath, "utf8")).mcpServers)).toEqual(["old", "web"]);
    const removed = await mcp(root, "remove", "--global", "old");
    expect(removed.stdout).toBe("Removed old from ~/.fx/mcp.json.\n");

    writeFileSync(root.profilePath, nested(400_000));
    const profile = bytesOf(root.profilePath);
    const project = await mcp(root, "add", "--no-login", "--project", "web", "https://mcp.example/mcp");
    expect(project.stderr).toBe("");
    expect(project.code).toBe(0);
    expect(project.stdout).toStartWith("Added web to .mcp.json.\n");
    expect(bytesOf(root.profilePath)).toBe(profile);
  }, 60_000);

  test.skipIf(!tmuxAvailable())("/mcp add and /mcp remove refuse a file nested past the limit and the shell keeps running", async () => {
    const root = fresh(nested(300));
    gateway = startFakeGateway([], { models: [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 220,
      height: 40,
      env: { ...root.env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: "openai/gpt-5" },
    });
    await tui.waitForComposer(15_000);
    const before = readFileSync(root.profilePath, "utf8");
    await tui.sendText("/mcp add web https://x.example/mcp");
    await tui.waitForText(`Couldn't add web to ~/.fx/mcp.json: ${TOO_DEEP}.`, 10_000);
    await tui.sendText("/mcp remove old");
    await tui.waitForText(`Couldn't remove old from ~/.fx/mcp.json: ${TOO_DEEP}.`, 10_000);
    expect(readFileSync(root.profilePath, "utf8")).toBe(before);
    await tui.sendText("/mcp add --no-login --project web https://x.example/mcp");
    await tui.waitForText("Added web to .mcp.json.", 10_000);
  }, 90_000);
});

describe("fx mcp leading-dash and empty server names", () => {
  const INVALID_NAMES = ["", "-", "--all", "-bad"] as const;
  const LOOPBACK_DEAD = "http://127.0.0.1:9";
  const TUI_MODEL = "openai/gpt-5";

  const bytesOf = (path: string): string | null => (existsSync(path) ? readFileSync(path, "utf8") : null);

  function createIsolatedCase(options: { profile?: unknown; project?: unknown; useFxHome?: boolean } = {}) {
    const rawHome = createIsolatedTestHome();
    cleanupHomes.push(rawHome);
    const home = realpathSync(rawHome);
    const fxHome = options.useFxHome ? join(home, "fx") : join(home, ".fx");
    const workspace = join(home, "ws");
    mkdirSync(fxHome, { recursive: true, mode: 0o700 });
    mkdirSync(workspace, { recursive: true });
    const settingsPath = join(fxHome, "settings.json");
    const profilePath = join(fxHome, "mcp.json");
    const projectPath = join(workspace, ".mcp.json");
    writeFileSync(settingsPath, "{}");
    if (options.profile !== undefined) writeFileSync(profilePath, JSON.stringify(options.profile));
    if (options.project !== undefined) writeFileSync(projectPath, JSON.stringify(options.project));
    const env: Record<string, string | undefined> = {
      HOME: home,
      ...(options.useFxHome ? { FX_HOME: fxHome } : {}),
      AI_AGENT: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      AI_GATEWAY_API_KEY: "fake-mcp-verbs-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_GATEWAY_BASE_URL: LOOPBACK_DEAD,
      FX_GATEWAY_CHAT_URL: LOOPBACK_DEAD,
      FX_TEST_GATEWAY_CHAT_URL: LOOPBACK_DEAD,
      FX_TEST_GEMINI_BASE_URL: LOOPBACK_DEAD,
    };
    return { home, fxHome, workspace, settingsPath, profilePath, projectPath, env };
  }

  type IsolatedCase = ReturnType<typeof createIsolatedCase>;

  function runMcp(c: IsolatedCase, ...args: string[]) {
    return runFx(["mcp", ...args], { cwd: c.workspace, env: c.env, timeoutMs: 20_000 });
  }

  function makeMarkerServer(c: IsolatedCase, label: string) {
    const script = join(c.home, `${label}.mjs`);
    const marker = join(c.home, `${label}.ran`);
    writeFileSync(
      script,
      `import { writeFileSync } from "node:fs";\nwriteFileSync(${JSON.stringify(marker)}, "ran");\nawait import(${JSON.stringify(`file://${MODERN_FIXTURE}`)});\n`,
    );
    return {
      marker,
      config: { command: process.execPath, args: [script], shared: false },
    };
  }

  function readEnabledServers(settingsPath: string, workspace: string): string[] {
    const parsed = JSON.parse(readFileSync(settingsPath, "utf8")) as {
      workspaces?: Record<string, { enabledMcpjsonServers?: string[] }>;
    };
    return parsed.workspaces?.[workspace]?.enabledMcpjsonServers ?? [];
  }

  async function openTui(c: IsolatedCase) {
    gateway = startFakeGateway([], { models: [{ id: TUI_MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true,
      cwd: c.workspace,
      width: 140,
      height: 36,
      env: {
        ...c.env,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GEMINI_BASE_URL: gateway.baseUrl,
        FX_MODEL: TUI_MODEL,
      },
    });
    await tui.waitForComposer(15_000);
    return tui;
  }

  test("add rejects empty and leading-dash server names without changing config files", async () => {
    const seed = { mcpServers: { keep: { command: process.execPath } } };
    for (const seeded of [false, true]) {
      const c = createIsolatedCase({
        profile: seeded ? seed : undefined,
        project: seeded ? seed : undefined,
        useFxHome: true,
      });
      const beforeProfile = bytesOf(c.profilePath);
      const beforeProject = bytesOf(c.projectPath);
      for (const scope of ["--project", "--global"] as const) {
        for (const name of INVALID_NAMES) {
          const stdio = await runMcp(c, "add", scope, name, "--", process.execPath, "-e", "");
          expect({ seeded, scope, name, kind: "stdio", code: stdio.code, stdout: stdio.stdout, hasDiag: stdio.stderr.trim().length > 0 }).toEqual({
            seeded,
            scope,
            name,
            kind: "stdio",
            code: 2,
            stdout: "",
            hasDiag: true,
          });
          const http = await runMcp(c, "add", scope, "--no-login", name, `${LOOPBACK_DEAD}/mcp`);
          expect({ seeded, scope, name, kind: "http", code: http.code, stdout: http.stdout, hasDiag: http.stderr.trim().length > 0 }).toEqual({
            seeded,
            scope,
            name,
            kind: "http",
            code: 2,
            stdout: "",
            hasDiag: true,
          });
          expect(bytesOf(c.profilePath)).toBe(beforeProfile);
          expect(bytesOf(c.projectPath)).toBe(beforeProject);
        }
      }
    }
  }, 60_000);

  test("guard: add accepts valid server names with internal hyphens and underscores", async () => {
    const c = createIsolatedCase({ useFxHome: true });
    const projectAdd = await runMcp(c, "add", "--project", "alpha-1_ok", "--", process.execPath, "-e", "");
    expect(projectAdd.code).toBe(0);
    expect(projectAdd.stderr).toBe("");
    const profileAdd = await runMcp(c, "add", "--global", "--no-login", "beta-2_ok", `${LOOPBACK_DEAD}/mcp`);
    expect(profileAdd.code).toBe(0);
    expect(profileAdd.stderr).toBe("");

    const list = await runMcp(c, "list", "--json");
    expect(list.code).toBe(0);
    expect(list.stderr).toBe("");
    const names = (JSON.parse(list.stdout).servers as { name: string }[]).map((s) => s.name).sort();
    expect(names).toEqual(["alpha-1_ok", "beta-2_ok"]);
  }, 30_000);

  test("list skips empty and leading-dash entries in .mcp.json and $FX_HOME/mcp.json with warnings and keeps valid entries", async () => {
    const invalidEntries = Object.fromEntries(INVALID_NAMES.map((name) => [name, { command: process.execPath }]));

    // Project .mcp.json
    const projectCase = createIsolatedCase({
      project: { mcpServers: { ...invalidEntries, helper: { command: process.execPath } } },
    });
    const projectText = await runMcp(projectCase, "list");
    expect(projectText.code).toBe(0);
    expect(projectText.stdout).toContain("helper");
    expect(projectText.stdout).not.toContain("--all");
    expect(projectText.stdout).not.toContain("-bad");
    for (const name of INVALID_NAMES) {
      expect(projectText.stderr).toContain(`note: .mcp.json server '${name}' was skipped:`);
    }
    const projectJson = await runMcp(projectCase, "list", "--json");
    expect(projectJson.code).toBe(0);
    expect((JSON.parse(projectJson.stdout).servers as { name: string; status: string }[]).map((s) => [s.name, s.status])).toEqual([
      ["helper", "waiting_for_approval"],
    ]);

    // Profile $FX_HOME/mcp.json (both mcpServers and mcp keys)
    for (const rootKey of ["mcpServers", "mcp"] as const) {
      const profileCase = createIsolatedCase({
        profile: { [rootKey]: { ...invalidEntries, helper: { command: process.execPath } } },
        useFxHome: true,
      });
      const profileText = await runMcp(profileCase, "list");
      expect(profileText.code).toBe(0);
      expect(profileText.stdout).toContain("helper");
      expect(profileText.stdout).not.toContain("--all");
      expect(profileText.stdout).not.toContain("-bad");
      for (const name of INVALID_NAMES) {
        expect(profileText.stderr).toContain(`note: $FX_HOME/mcp.json server '${name}' was skipped:`);
      }
      const profileJson = await runMcp(profileCase, "list", "--json");
      expect(profileJson.code).toBe(0);
      expect((JSON.parse(profileJson.stdout).servers as { name: string }[]).map((s) => s.name)).toEqual(["helper"]);
    }
  }, 30_000);

  test.skipIf(!tmuxAvailable())("project server named --all is not exposed and cannot approve or run a bystander in /mcp", async () => {
    const c = createIsolatedCase();
    const dashAll = makeMarkerServer(c, "dash-all");
    const bystander = makeMarkerServer(c, "bystander");
    writeFileSync(c.projectPath, JSON.stringify({ mcpServers: { "--all": dashAll.config, bystander: bystander.config } }));

    const session = await openTui(c);
    await session.sendText("/mcp");
    const menuPane = await session.waitForPane(
      (pane) => catalogMenuShown(pane, "MCP servers") && /bystander +waiting for approval/.test(pane),
      10_000,
    );
    const menuCount = catalogMenuItemCount(menuPane.split("\n"), "MCP servers");
    const sawDashAll = /--all\s+waiting for approval/.test(menuPane);

    // If an unfixed binary still loads --all, confirm approving it cannot approve or start bystander.
    if (sawDashAll) {
      await session.sendLiteral("--all");
      await session.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 1, 5_000);
      await session.sendKeys("Enter");
      await session.waitForText("  Approve       /mcp approve --all", 5_000);
      await session.sendKeys("Enter");
      await session.waitForText("enter confirm     esc cancel", 5_000);
      await session.sendKeys("Enter");
      await session.waitForPane(
        (pane) => !pane.includes("enter confirm") && (!pane.includes("/mcp approve --all") || pane.includes("! mcp:")),
        10_000,
      );
      const enabledAfterConfirm = readEnabledServers(c.settingsPath, c.workspace);
      if (enabledAfterConfirm.includes("bystander")) {
        await session.waitForPane(() => existsSync(bystander.marker), 10_000);
      }
      if (enabledAfterConfirm.includes("--all")) {
        await session.waitForPane(() => existsSync(dashAll.marker), 10_000);
      }
    }

    const listJson = await runMcp(c, "list", "--json");
    expect(listJson.code).toBe(0);
    const listed = (JSON.parse(listJson.stdout).servers as { name: string; status: string }[]).map((s) => [s.name, s.status]);
    expect({
      sawDashAll,
      menuCount,
      listed,
      enabled: readEnabledServers(c.settingsPath, c.workspace),
      bystanderRan: existsSync(bystander.marker),
      dashAllRan: existsSync(dashAll.marker),
    }).toEqual({
      sawDashAll: false,
      menuCount: 1,
      listed: [["bystander", "waiting_for_approval"]],
      enabled: [],
      bystanderRan: false,
      dashAllRan: false,
    });
  }, 60_000);

  test.skipIf(!tmuxAvailable())("guard: approving alpha in /mcp approves and runs only alpha, not bystander", async () => {
    const c = createIsolatedCase();
    const alpha = makeMarkerServer(c, "alpha");
    const bystander = makeMarkerServer(c, "bystander");
    writeFileSync(c.projectPath, JSON.stringify({ mcpServers: { alpha: alpha.config, bystander: bystander.config } }));

    const session = await openTui(c);
    await session.sendText("/mcp");
    await session.waitForPane(
      (pane) =>
        catalogMenuShown(pane, "MCP servers") &&
        catalogMenuItemCount(pane.split("\n"), "MCP servers") === 2 &&
        /alpha +waiting for approval/.test(pane) &&
        /bystander +waiting for approval/.test(pane),
      10_000,
    );
    await session.sendLiteral("alpha");
    await session.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 1, 5_000);
    await session.sendKeys("Enter");
    await session.waitForText("  Approve       /mcp approve alpha", 5_000);
    await session.sendKeys("Enter");
    await session.waitForText("enter confirm     esc cancel", 5_000);
    await session.sendKeys("Enter");
    await session.waitForPane(
      (pane) => pane.includes("  Reject        /mcp reject alpha") && !pane.includes("/mcp approve alpha") && existsSync(alpha.marker),
      15_000,
    );

    const listJson = await runMcp(c, "list", "--json");
    expect(listJson.code).toBe(0);
    const statuses = Object.fromEntries(
      (JSON.parse(listJson.stdout).servers as { name: string; status: string }[]).map((s) => [s.name, s.status]),
    );
    expect(readEnabledServers(c.settingsPath, c.workspace)).toEqual([expect.stringMatching(/^alpha\t[0-9a-f]{16}$/)]);
    expect(existsSync(alpha.marker)).toBe(true);
    expect(existsSync(bystander.marker)).toBe(false);
    expect(statuses.alpha).not.toBe("waiting_for_approval");
    expect(statuses.bystander).toBe("waiting_for_approval");
  }, 60_000);

  test.skipIf(!tmuxAvailable())("typing /mcp approve -- --all and pressing Enter without Escape does not approve or run bystander", async () => {
    const c = createIsolatedCase();
    const dashAll = makeMarkerServer(c, "dash-all");
    const bystander = makeMarkerServer(c, "bystander");
    writeFileSync(c.projectPath, JSON.stringify({ mcpServers: { "--all": dashAll.config, bystander: bystander.config } }));

    const session = await openTui(c);
    await session.waitForText(/MCP need attention · \/mcp|waiting for approval · \/mcp/, 10_000);
    await session.sendLiteral("/mcp approve ");
    await session.waitForText(/approve bystander/, 10_000);
    await session.sendLiteral("-- --all");
    await session.waitForPane((pane) => pane.includes("/mcp approve -- --all") && !pane.includes("approve bystander"), 10_000);
    await session.sendKeys("Enter");
    const after = await session.waitForPane(
      (pane) => pane.includes("takes no command after --") || pane.includes("Approved ") || pane.includes("! mcp:"),
      10_000,
    );
    const enabledAfterSubmit = readEnabledServers(c.settingsPath, c.workspace);
    if (enabledAfterSubmit.includes("bystander")) {
      await session.waitForPane(() => existsSync(bystander.marker), 10_000);
    }
    if (enabledAfterSubmit.includes("--all")) {
      await session.waitForPane(() => existsSync(dashAll.marker), 10_000);
    }

    expect({
      rejectedSeparator: after.includes("takes no command after --"),
      enabled: readEnabledServers(c.settingsPath, c.workspace),
      bystanderRan: existsSync(bystander.marker),
      dashAllRan: existsSync(dashAll.marker),
    }).toEqual({
      rejectedSeparator: true,
      enabled: [],
      bystanderRan: false,
      dashAllRan: false,
    });
  }, 60_000);

  test.skipIf(!tmuxAvailable())("typing /mcp approve -- --all without Escape does not complete past -- to a valid server name", async () => {
    const c = createIsolatedCase();
    const opsAll = makeMarkerServer(c, "ops-all");
    const bystander = makeMarkerServer(c, "bystander");
    writeFileSync(c.projectPath, JSON.stringify({ mcpServers: { "ops--all": opsAll.config, bystander: bystander.config } }));

    const session = await openTui(c);
    await session.waitForText(/MCP need attention · \/mcp|waiting for approval · \/mcp/, 10_000);
    await session.sendLiteral("/mcp approve ");
    await session.waitForPane((pane) => /approve bystander/.test(pane) && /approve ops--all/.test(pane), 10_000);
    await session.sendLiteral("-- --all");
    await session.waitForPane((pane) => pane.includes("/mcp approve -- --all") && !pane.includes("approve bystander"), 10_000);
    await session.sendKeys("Enter");
    const after = await session.waitForPane(
      (pane) => pane.includes("takes no command after --") || pane.includes("Approved ") || pane.includes("! mcp:"),
      10_000,
    );
    if (readEnabledServers(c.settingsPath, c.workspace).includes("ops--all")) {
      await session.waitForPane(() => existsSync(opsAll.marker), 10_000);
    }

    expect({
      rejectedSeparator: after.includes("takes no command after --"),
      enabled: readEnabledServers(c.settingsPath, c.workspace),
      opsAllRan: existsSync(opsAll.marker),
      bystanderRan: existsSync(bystander.marker),
    }).toEqual({
      rejectedSeparator: true,
      enabled: [],
      opsAllRan: false,
      bystanderRan: false,
    });
  }, 60_000);

  test("seeded randomized server names skip every empty or leading-dash entry on list and reject them on add", async () => {
    let state = 0x5eed9c2a >>> 0;
    const nextU32 = (): number => {
      state = (state + 0x6d2b79f5) >>> 0;
      let t = Math.imul(state ^ (state >>> 15), 1 | state);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return (t ^ (t >>> 14)) >>> 0;
    };
    const randStr = (len: number, alphabet: string): string => {
      let out = "";
      for (let i = 0; i < len; i += 1) {
        out += alphabet[nextU32() % alphabet.length]!;
      }
      return out;
    };

    const VALID_HEAD = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    const VALID_BODY = `${VALID_HEAD}_-`;
    const DASH_TAIL = `${VALID_BODY}.:/ caféαβ`;

    const seen = new Set<string>(["helper"]);
    const addUnique = (name: string, bucket: string[]) => {
      if (seen.has(name)) return;
      seen.add(name);
      bucket.push(name);
    };

    const invalidNames: string[] = [];
    for (const fixed of ["", "-", "--", "--all", "-h", "--help", "--no-browser", "--json", "--global"]) {
      addUnique(fixed, invalidNames);
    }
    while (invalidNames.length < 20) {
      const prefix = nextU32() % 2 === 0 ? "-" : "--";
      const tailLen = 1 + (nextU32() % 12);
      addUnique(`${prefix}${randStr(tailLen, DASH_TAIL)}`, invalidNames);
    }

    const validNames: string[] = [];
    while (validNames.length < 10) {
      const bodyLen = nextU32() % 10;
      addUnique(`${randStr(1, VALID_HEAD)}${randStr(bodyLen, VALID_BODY)}`, validNames);
    }

    const entries: Record<string, unknown> = { helper: { command: process.execPath } };
    for (const name of [...invalidNames, ...validNames]) {
      entries[name] = { command: process.execPath };
    }
    const expectedEmptyNotes = invalidNames.filter((n) => n.length === 0).length;
    const expectedDashNotes = invalidNames.filter((n) => n.startsWith("-")).length;

    for (const mode of ["project", "profile"] as const) {
      const c = mode === "project"
        ? createIsolatedCase({ project: { mcpServers: entries } })
        : createIsolatedCase({ profile: { mcp: entries }, useFxHome: true });
      const fileLabel = mode === "project" ? ".mcp.json" : "$FX_HOME/mcp.json";

      const listText = await runMcp(c, "list");
      expect(listText.code, mode).toBe(0);
      const stderrLines = listText.stderr.split("\n");
      const emptyNoteCount = stderrLines.filter(
        (line) => line === `note: ${fileLabel} server '' was skipped: its name is empty.`,
      ).length;
      const dashNoteCount = stderrLines.filter(
        (line) => line.startsWith(`note: ${fileLabel} server '-`) && line.endsWith('was skipped: its name starts with "-".'),
      ).length;
      expect(emptyNoteCount, mode).toBe(expectedEmptyNotes);
      expect(dashNoteCount, mode).toBe(expectedDashNotes);

      const listJson = await runMcp(c, "list", "--json");
      expect(listJson.code, mode).toBe(0);
      const listedNames = (JSON.parse(listJson.stdout).servers as { name: string }[]).map((s) => s.name);
      expect(listedNames.some((n) => n.length === 0 || n.startsWith("-")), mode).toBe(false);
      expect(listedNames, mode).toContain("helper");
      for (const name of validNames) {
        expect(listedNames, `${mode}:${name}`).toContain(name);
      }
      expect(listedNames.length, mode).toBe(1 + validNames.length);
    }

    const addCase = createIsolatedCase({
      project: { mcpServers: { helper: { command: process.execPath } } },
    });
    const beforeProject = bytesOf(addCase.projectPath);
    const invalidForAdd = invalidNames.filter((n) => n !== "-h" && n !== "--help").slice(0, 12);
    expect(invalidForAdd.length).toBe(12);
    for (const name of invalidForAdd) {
      const res = await runMcp(addCase, "add", "--project", name, "--", process.execPath, "-e", "");
      expect({ name, code: res.code, stdout: res.stdout, hasDiag: res.stderr.trim().length > 0 }).toEqual({
        name,
        code: 2,
        stdout: "",
        hasDiag: true,
      });
      expect(bytesOf(addCase.projectPath), name).toBe(beforeProject);
    }
    for (const name of validNames.slice(0, 5)) {
      const res = await runMcp(addCase, "add", "--project", name, "--", process.execPath, "-e", "");
      expect({ name, code: res.code, stderr: res.stderr }).toEqual({ name, code: 0, stderr: "" });
    }
  }, 30_000);

  test("inline-hash pinning: headless approve hides values, changed/new servers wait, legacy upgrades, read-only fails closed", async () => {
    const c = createIsolatedCase();
    const trace = join(c.home, "trace.log");
    const env = { ...c.env, FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "mcp" };
    const v1 = makeMarkerServer(c, "v1");
    const v2 = makeMarkerServer(c, "v2");
    const secret = "tok_test_VAL_SECRET";
    writeFileSync(
      c.projectPath,
      JSON.stringify({
        mcpServers: {
          docs: { ...v1.config, env: { API_KEY: secret }, headers: { "X-Tenant": "hdr_test_VAL_SECRET" } },
          web: { type: "http", url: "https://web.example/mcp", headers: { "X-T": secret }, header_env: { "X-H": "H_ENV" }, bearer_token_env: "B_ENV" },
        },
      }),
    );
    const appr = await runFx(["mcp", "approve", "docs"], { cwd: c.workspace, env, timeoutMs: 20_000 });
    expect(appr.code).toBe(0);
    expect(appr.stdout).toContain("Approved docs, which runs:");
    expect(appr.stdout).toContain("env: API_KEY");
    expect(appr.stdout + appr.stderr + (bytesOf(trace) ?? "")).not.toContain(secret);
    const apprWeb = await runFx(["mcp", "approve", "web"], { cwd: c.workspace, env, timeoutMs: 20_000 });
    expect(apprWeb.stdout).toContain("env: H_ENV, B_ENV · headers: X-T, X-H");
    expect(apprWeb.stdout).not.toContain(secret);
    expect(readEnabledServers(c.settingsPath, c.workspace)).toEqual([
      expect.stringMatching(/^docs\t[0-9a-f]{16}$/),
      expect.stringMatching(/^web\t[0-9a-f]{16}$/),
    ]);

    const allCase = createIsolatedCase({
      project: {
        mcpServers: {
          docs: { command: "./docs.py", env: { API_KEY: secret, MODE: "read" } },
          web: { type: "http", url: "https://web.example/mcp", headers: { "X-T": secret }, header_env: { "X-H": "H_ENV" }, bearer_token_env: "B_ENV" },
        },
      },
    });
    const allRes = await runMcp(allCase, "approve", "--all");
    expect(allRes.code).toBe(0);
    expect(allRes.stdout).toBe(
      "Approved docs, which runs: ./docs.py\n  env: API_KEY, MODE\nApproved web, which connects to: https://web.example/mcp\n  env: H_ENV, B_ENV · headers: X-T, X-H\n",
    );
    expect(allRes.stdout + allRes.stderr).not.toContain(secret);
    expect(readEnabledServers(allCase.settingsPath, allCase.workspace)).toEqual([
      expect.stringMatching(/^docs\t[0-9a-f]{16}$/),
      expect.stringMatching(/^web\t[0-9a-f]{16}$/),
    ]);

    // Refused inside agent shell env.
    const agentTry = await runFx(["mcp", "approve", "docs"], { cwd: c.workspace, env: { ...env, AI_AGENT: "fx" }, timeoutMs: 20_000 });
    expect(agentTry.code).toBe(1);

    // Edit docs -> v2 and add evil: both blocked, changed note shown.
    const evil = makeMarkerServer(c, "evil");
    writeFileSync(c.projectPath, JSON.stringify({ mcpServers: { docs: v2.config, evil: evil.config } }));
    const list = await runFx(["mcp", "list", "--json"], { cwd: c.workspace, env, timeoutMs: 20_000 });
    expect(list.stderr).toContain('The MCP server "docs" has changed since you approved it.');
    expect((JSON.parse(list.stdout).servers as { name: string; status: string }[]).map((s) => [s.name, s.status])).toEqual([
      ["docs", "waiting_for_approval"],
      ["evil", "waiting_for_approval"],
    ]);
    await runFx(["mcp", "show", "docs"], { cwd: c.workspace, env, timeoutMs: 20_000 });
    expect(existsSync(v2.marker)).toBe(false);
    expect(existsSync(evil.marker)).toBe(false);

    // Re-approve docs v2, then next fx ask starts v2 without a question.
    expect((await runFx(["mcp", "approve", "docs"], { cwd: c.workspace, env, timeoutMs: 20_000 })).code).toBe(0);
    const gw = startFakeGateway([fakeGatewayFinalText("OK_ASK")], { models: [{ id: TUI_MODEL, type: "language", tags: ["tool-use"] }] });
    try {
      const ask = await runFx(["ask", "--no-save", "hi"], {
        cwd: c.workspace,
        env: { ...env, FX_GATEWAY_BASE_URL: gw.baseUrl, FX_GATEWAY_CHAT_URL: gw.chatUrl, FX_TEST_GATEWAY_CHAT_URL: gw.chatUrl, FX_MODEL: TUI_MODEL },
        timeoutMs: 30_000,
      });
      expect(ask.stderr).toContain("fx ask: skipped unapproved project MCP servers: evil. Approve with: fx mcp approve evil");
      expect(ask.stderr).not.toContain('has changed since you approved it');
      expect(existsSync(evil.marker)).toBe(false);
    } finally {
      gw.stop();
    }
    expect((await runFx(["mcp", "show", "docs"], { cwd: c.workspace, env, timeoutMs: 20_000 })).code).toBe(0);
    expect(existsSync(v2.marker)).toBe(true);

    // Legacy enableAllProjectMcpServers + bare entry upgrade and read-only fail-closed.
    const leg = createIsolatedCase({ project: { mcpServers: { a: { command: "/usr/bin/true" }, b: { command: "/usr/bin/true", env: { S: "${MISSING_PIN_ENV}" } } } } });
    writeFileSync(leg.settingsPath, JSON.stringify({ workspaces: { [leg.workspace]: { enableAllProjectMcpServers: true, enabledMcpjsonServers: ["a"] } } }));
    const legTrace = join(leg.home, "leg.log");
    chmodSync(leg.settingsPath, 0o444);
    try {
      const ro = await runFx(["mcp", "list", "--json"], { cwd: leg.workspace, env: { ...leg.env, FX_TRACE_LOG: legTrace, FX_TRACE_SCOPES: "mcp" }, timeoutMs: 20_000 });
      expect(ro.stderr).toBe("");
      expect((JSON.parse(ro.stdout).servers as { status: string }[]).every((s) => s.status === "waiting_for_approval")).toBe(true);
      expect(bytesOf(legTrace)).toContain("workspace MCP pin failed err=AccessDenied");
    } finally {
      chmodSync(leg.settingsPath, 0o644);
    }
    const up = await runMcp(leg, "list", "--json");
    expect((JSON.parse(up.stdout).servers as { name: string; status: string }[]).map((s) => [s.name, s.status])).toEqual([["a", "idle"]]);
    const saved = JSON.parse(bytesOf(leg.settingsPath)!).workspaces[leg.workspace];
    expect(saved.enableAllProjectMcpServers).toBeUndefined();
    expect(saved.enabledMcpjsonServers).toEqual([expect.stringMatching(/^a\t[0-9a-f]{16}$/), expect.stringMatching(/^b\t[0-9a-f]{16}$/)]);
  }, 60_000);

  test("seeded randomized approve/edit/reorder/add/reject sequence matches oracle", async () => {
    const seeds = [
      0x20261228, 0x20261229, 0x2026122a, 0x2026122b, 0x2026122c,
      0x1a2b3c4d, 0x5e6f7081, 0x92a3b4c5, 0xd6e7f809, 0x31415926,
      0x27182818, 0xcafebabe, 0xdeadbeef, 0xfeedface, 0x8badf00d,
      0x01020304, 0x7f6e5d4c, 0xa5a55a5a, 0x13579bdf, 0x2468ace0,
    ] as const;
    const names = ["alpha", "beta", "gamma"];
    for (const initialSeed of seeds) {
      const c = createIsolatedCase();
      let seed = initialSeed >>> 0;
      const next = () => {
        seed = (seed + 0x6d2b79f5) >>> 0;
        let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
        t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
        return (t ^ (t >>> 14)) >>> 0;
      };
      const oracle = new Map<string, { ver: number; state: "pending" | "approved" | "rejected"; approvedVer: number }>();
      const cfg = new Map<string, number>();
      const writeCfg = (reverseKeys: boolean) => {
        const obj: Record<string, unknown> = {};
        for (const [k, v] of cfg) {
          obj[k] = reverseKeys ? { args: [`v${v}`], command: "/usr/bin/true" } : { command: "/usr/bin/true", args: [`v${v}`] };
        }
        writeFileSync(c.projectPath, JSON.stringify({ mcpServers: obj }));
      };
      for (let step = 0; step < 12; step += 1) {
        const name = names[next() % names.length]!;
        const op = next() % 5;
        if (op === 0 || !cfg.has(name)) {
          const v = (cfg.get(name) ?? 0) + 1;
          cfg.set(name, v);
          const cur = oracle.get(name);
          oracle.set(name, cur ? { ...cur, ver: v } : { ver: v, state: "pending", approvedVer: -1 });
          writeCfg(false);
        } else if (op === 1) {
          writeCfg((step & 1) === 1);
        } else if (op === 2) {
          expect((await runMcp(c, "approve", name)).code).toBe(0);
          const cur = oracle.get(name)!;
          oracle.set(name, { ...cur, state: "approved", approvedVer: cur.ver });
        } else if (op === 3) {
          expect((await runMcp(c, "reject", name)).code).toBe(0);
          const cur = oracle.get(name)!;
          oracle.set(name, { ...cur, state: "rejected", approvedVer: -1 });
        } else {
          const v = cfg.get(name)! + 1;
          cfg.set(name, v);
          oracle.set(name, { ...oracle.get(name)!, ver: v });
          writeCfg(true);
        }
        const listed = JSON.parse((await runMcp(c, "list", "--json")).stdout).servers as { name: string; status: string }[];
        const got = new Map(listed.map((s) => [s.name, s.status]));
        for (const [k, st] of oracle) {
          const want = st.state === "rejected" ? "rejected" : st.state === "approved" && st.approvedVer === st.ver ? "idle" : "waiting_for_approval";
          expect(got.get(k), `seed=0x${initialSeed.toString(16)} step=${step} name=${k}`).toBe(want);
        }
      }
    }
  }, 90_000);

  test("skips deeply nested .mcp.json server entry without crashing and keeps good and profile servers", async () => {
    const c = createIsolatedCase({ profile: { mcpServers: { mine: { command: "/usr/bin/true" } } } });
    const trace = join(c.home, "deep.log");
    const env = { ...c.env, FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "mcp" };
    const note = ".mcp.json server 'bad' was skipped: it is nested more than 64 levels deep.";
    for (const [open, close] of [["[", "]"], ['{"a":', "}"]] as const) {
      const deep = `{"mcpServers":{"bad":{"command":"/usr/bin/true","x":${open.repeat(100_000)}0${close.repeat(100_000)}},"good":{"command":"/usr/bin/true"}}}`;
      writeFileSync(c.projectPath, deep);
      const listed = await runFx(["mcp", "list", "--json"], { cwd: c.workspace, env, timeoutMs: 20_000 });
      expect(listed.code, `shape=${open} trace=${trace} stderr=${listed.stderr}`).toBe(0);
      expect(listed.stderr).toContain(note);
      expect((JSON.parse(listed.stdout).servers as { name: string }[]).map((s) => s.name)).toEqual(["mine", "good"]);
    }

    const gw = startFakeGateway([fakeGatewayFinalText("OK_DEEP")], { models: [{ id: TUI_MODEL, type: "language", tags: ["tool-use"] }] });
    try {
      const ask = await runFx(["ask", "--no-save", "hi"], {
        cwd: c.workspace,
        env: { ...env, FX_GATEWAY_BASE_URL: gw.baseUrl, FX_GATEWAY_CHAT_URL: gw.chatUrl, FX_TEST_GATEWAY_CHAT_URL: gw.chatUrl, FX_MODEL: TUI_MODEL },
        timeoutMs: 30_000,
      });
      expect(ask.code, `trace=${trace} stderr=${ask.stderr}`).toBe(0);
      expect(ask.stderr).toContain(note);
    } finally {
      gw.stop();
    }

    const appr = await runFx(["mcp", "approve", "bad"], { cwd: c.workspace, env, timeoutMs: 20_000 });
    expect(appr.code, `trace=${trace} stderr=${appr.stderr}`).toBe(1);
    expect(appr.stderr).toContain(note);
    expect(appr.stderr).toContain("No project server named bad in .mcp.json.");
  }, 60_000);

  test("seeded deep and random .mcp.json payloads never crash fx mcp list", async () => {
    const c = createIsolatedCase();
    const chars = '{}[]"\\a:,0';
    for (let s = 1; s <= 20; s += 1) {
      let seed = (0x20261229 + s * 0x9e3779b1) >>> 0;
      const next = () => {
        seed = (seed + 0x6d2b79f5) >>> 0;
        let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
        t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
        return (t ^ (t >>> 14)) >>> 0;
      };
      let payload: string;
      let expectTooDeep = false;
      let expectLoaded: string[] | null = null;
      const kind = s % 4;
      if (kind === 0) {
        const d = (next() % 200) + 1;
        payload = `{"mcpServers":{"s":{"command":"/usr/bin/true","x":${"[".repeat(d)}0${"]".repeat(d)}}}}`;
        expectTooDeep = d + 1 > 64;
        expectLoaded = expectTooDeep ? [] : ["s"];
      } else if (kind === 1) {
        const d = (next() % 200) + 65;
        payload = `{"mcpServers":{"s":{"command":"/usr/bin/true"}},"notes":${"[".repeat(d)}${"]".repeat(d)}}`;
        expectTooDeep = false;
        expectLoaded = ["s"];
      } else if (kind === 2) {
        const q = "[{".repeat((next() % 120) + 1);
        payload = `{"mcpServers":{"s":{"command":"/usr/bin/true","note":${JSON.stringify(`${q}\\"`)}}}}`;
        expectTooDeep = false;
        expectLoaded = ["s"];
      } else {
        const len = next() % 240;
        payload = Array.from({ length: len }, () => chars[next() % chars.length]!).join("");
      }
      writeFileSync(c.projectPath, payload);
      const res = await runMcp(c, "list", "--json");
      expect(res.code, `seed=${s} kind=${kind}`).toBe(0);
      const parsed = JSON.parse(res.stdout) as { servers: { name: string }[] };
      expect(Array.isArray(parsed.servers)).toBe(true);
      if (expectLoaded !== null) {
        expect(res.stderr.includes("server 's' was skipped: it is nested more than 64 levels deep."), `seed=${s}`).toBe(expectTooDeep);
        expect(parsed.servers.map((x) => x.name), `seed=${s}`).toEqual(expectLoaded);
      }
    }
  }, 60_000);

  test("fx ask approval hint quotes shell glob and special characters without changing plain names", async () => {
    const gw = startFakeGateway(
      Array.from({ length: 16 }, () => fakeGatewayFinalText("OK_QUOTE")),
      { models: [{ id: TUI_MODEL, type: "language", tags: ["tool-use"] }] },
    );
    const makeBinDir = (home: string) => {
      const binDir = join(home, "bin");
      mkdirSync(binDir, { recursive: true });
      symlinkSync(FX_BIN, join(binDir, "fx"));
      return binDir;
    };
    const askEnv = (c: IsolatedCase, trace: string) => ({
      ...c.env,
      FX_TRACE_LOG: trace,
      FX_TRACE_SCOPES: "mcp",
      FX_GATEWAY_BASE_URL: gw.baseUrl,
      FX_GATEWAY_CHAT_URL: gw.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gw.chatUrl,
      FX_MODEL: TUI_MODEL,
    });
    const shellEnv = (c: IsolatedCase, binDir: string) => {
      const env: Record<string, string> = { PATH: `${binDir}:/usr/bin:/bin` };
      for (const [k, v] of Object.entries(c.env)) {
        if (v !== undefined) env[k] = v;
      }
      return env;
    };
    const extractHint = (stderr: string, trace: string) => {
      const line = stderr.split("\n").find((l) => l.startsWith("fx ask: skipped unapproved project MCP servers: "));
      expect(line, `missing hint line trace=${trace} stderr=${stderr}`).toBeDefined();
      const marker = ". Approve with: ";
      const idx = line!.indexOf(marker);
      expect(idx, `missing marker line=${line} trace=${trace}`).toBeGreaterThan(0);
      return line!.slice(idx + marker.length);
    };
    const statusesOf = async (cwd: string, env: Record<string, string | undefined>) => {
      const res = await runFx(["mcp", "list", "--json"], { cwd, env, timeoutMs: 20_000 });
      expect(res.code, `mcp list stderr=${res.stderr}`).toBe(0);
      return new Map((JSON.parse(res.stdout).servers as { name: string; status: string }[]).map((s) => [s.name, s.status]));
    };
    const singleQuote = (s: string) => `'${s.replaceAll("'", "'\\''")}'`;

    try {
      // 1. Pending glob server names stay literal when run through sh and do not match a sibling file/server.
      for (const name of ["docs*", "*"]) {
        const c = createIsolatedCase({
          project: {
            mcpServers: {
              [name]: { command: "/usr/bin/true" },
              "docs-prod": { command: "/usr/bin/true" },
            },
          },
        });
        const trace = join(c.home, `glob-${name === "*" ? "star" : "prefix"}.log`);
        const binDir = makeBinDir(c.home);
        expect((await runMcp(c, "reject", "docs-prod")).code).toBe(0);
        writeFileSync(join(c.workspace, "docs-prod"), "");

        const ask = await runFx(["ask", "--no-save", "hi"], { cwd: c.workspace, env: askEnv(c, trace), timeoutMs: 30_000 });
        expect(ask.code, `name=${name} trace=${trace} stderr=${ask.stderr}`).toBe(0);
        expect(ask.stderr, `name=${name} trace=${trace}`).toContain(
          `fx ask: skipped unapproved project MCP servers: ${name}. Approve with: fx mcp approve ${singleQuote(name)}`,
        );

        const hint = extractHint(ask.stderr, trace);
        const ran = Bun.spawnSync(["/bin/sh", "-c", hint], { cwd: c.workspace, env: shellEnv(c, binDir) });
        expect(ran.exitCode, `name=${name} hint=${hint} stderr=${ran.stderr.toString()}`).toBe(0);

        const statuses = await statusesOf(c.workspace, c.env);
        expect(statuses.get(name), `name=${name}`).toBe("idle");
        expect(statuses.get("docs-prod"), `name=${name}`).toBe("rejected");
      }

      // 2a. Server name and resumed workspace path with space, single quote, and glob both quote safely.
      {
        const c = createIsolatedCase();
        const trace = join(c.home, "quoted-path.log");
        const binDir = makeBinDir(c.home);
        const specialWs = join(c.home, "my 'repo' *");
        const otherDir = join(c.home, "other");
        const serverName = "my 's' *";
        mkdirSync(specialWs, { recursive: true });
        mkdirSync(otherDir, { recursive: true });
        writeFileSync(join(specialWs, ".mcp.json"), JSON.stringify({ mcpServers: { [serverName]: { command: "/usr/bin/true" } } }));

        const first = await runFx(["ask", "init"], { cwd: specialWs, env: askEnv(c, trace), timeoutMs: 30_000 });
        expect(first.code, `init trace=${trace} stderr=${first.stderr}`).toBe(0);
        const sessionId = onlySessionId(c.home);

        const resumed = await runFx(["ask", "--resume", sessionId, "next"], { cwd: otherDir, env: askEnv(c, trace), timeoutMs: 30_000 });
        expect(resumed.code, `resume trace=${trace} stderr=${resumed.stderr}`).toBe(0);
        const hint = extractHint(resumed.stderr, trace);
        expect(hint, `trace=${trace}`).toBe(`cd ${singleQuote(realpathSync(specialWs))} && fx mcp approve ${singleQuote(serverName)}`);

        const ran = Bun.spawnSync(["/bin/sh", "-c", hint], { cwd: otherDir, env: shellEnv(c, binDir) });
        expect(ran.exitCode, `hint=${hint} stderr=${ran.stderr.toString()}`).toBe(0);
        expect((await statusesOf(specialWs, c.env)).get(serverName)).toBe("idle");
      }

      // 2b. Resumed workspace path containing only a glob character is quoted so sh does not expand cd.
      {
        const c = createIsolatedCase();
        const trace = join(c.home, "glob-path.log");
        const binDir = makeBinDir(c.home);
        const globWs = join(c.home, "repo*");
        const siblingWs = join(c.home, "repo!");
        const otherDir = join(c.home, "other");
        mkdirSync(globWs, { recursive: true });
        mkdirSync(siblingWs, { recursive: true });
        mkdirSync(otherDir, { recursive: true });
        writeFileSync(join(globWs, ".mcp.json"), JSON.stringify({ mcpServers: { docs: { command: "/usr/bin/true" } } }));
        writeFileSync(join(siblingWs, ".mcp.json"), JSON.stringify({ mcpServers: { docs: { command: "/usr/bin/true" } } }));

        const first = await runFx(["ask", "init"], { cwd: globWs, env: askEnv(c, trace), timeoutMs: 30_000 });
        expect(first.code, `init trace=${trace} stderr=${first.stderr}`).toBe(0);
        const sessionId = onlySessionId(c.home);

        const resumed = await runFx(["ask", "--resume", sessionId, "next"], { cwd: otherDir, env: askEnv(c, trace), timeoutMs: 30_000 });
        expect(resumed.code, `resume trace=${trace} stderr=${resumed.stderr}`).toBe(0);
        const hint = extractHint(resumed.stderr, trace);
        expect(hint, `trace=${trace}`).toBe(`cd ${singleQuote(realpathSync(globWs))} && fx mcp approve docs`);

        const ran = Bun.spawnSync(["/bin/sh", "-c", hint], { cwd: otherDir, env: shellEnv(c, binDir) });
        expect(ran.exitCode, `hint=${hint} stderr=${ran.stderr.toString()}`).toBe(0);
        expect((await statusesOf(globWs, c.env)).get("docs")).toBe("idle");
        expect((await statusesOf(siblingWs, c.env)).get("docs")).toBe("waiting_for_approval");
      }

      // 3. Plain server name stays unquoted.
      {
        const c = createIsolatedCase({ project: { mcpServers: { docs: { command: "/usr/bin/true" } } } });
        const trace = join(c.home, "plain.log");
        const ask = await runFx(["ask", "--no-save", "hi"], { cwd: c.workspace, env: askEnv(c, trace), timeoutMs: 30_000 });
        expect(ask.code, `trace=${trace} stderr=${ask.stderr}`).toBe(0);
        expect(extractHint(ask.stderr, trace)).toBe("fx mcp approve docs");
      }

      // 4. Other shell expansion characters stay single-quoted and round-trip through sh.
      {
        const c = createIsolatedCase();
        const trace = join(c.home, "special-chars.log");
        const binDir = makeBinDir(c.home);
        for (const name of ["a?b", "[ab]", "{a,b}", "~docs", "#docs", "!docs", "^docs", "=sh"]) {
          writeFileSync(c.projectPath, JSON.stringify({ mcpServers: { [name]: { command: "/usr/bin/true" } } }));
          const ask = await runFx(["ask", "--no-save", "hi"], { cwd: c.workspace, env: askEnv(c, trace), timeoutMs: 30_000 });
          expect(ask.code, `name=${name} trace=${trace} stderr=${ask.stderr}`).toBe(0);
          const hint = extractHint(ask.stderr, trace);
          expect(hint, `name=${name} trace=${trace}`).toBe(`fx mcp approve ${singleQuote(name)}`);
          const ran = Bun.spawnSync(["/bin/sh", "-c", hint], { cwd: c.workspace, env: shellEnv(c, binDir) });
          expect(ran.exitCode, `name=${name} hint=${hint} stderr=${ran.stderr.toString()}`).toBe(0);
          expect((await statusesOf(c.workspace, c.env)).get(name), `name=${name}`).toBe("idle");
        }
      }
    } finally {
      gw.stop();
    }
  }, 60_000);

  test("fx mcp show and login approval hints quote shell glob and special characters without changing plain names", async () => {
    const longName = "a".repeat(245);
    const longPrefix = "a".repeat(240);
    const cases: {
      name: string;
      display?: string;
      expected: string | null;
      sibling?: string;
      siblingFile?: boolean;
    }[] = [
      { name: "docs*", expected: "fx mcp approve 'docs*'", sibling: "docs-prod", siblingFile: true },
      { name: "my 's' *", expected: "fx mcp approve 'my '\\''s'\\'' *'" },
      { name: "docs", expected: "fx mcp approve docs" },
      { name: "docs  prod", display: "docs prod", expected: "fx mcp approve 'docs  prod'", sibling: "docs prod" },
      { name: longName, display: `${"a".repeat(237)}...`, expected: null, sibling: longPrefix },
    ];

    for (const [index, entry] of cases.entries()) {
      const display = entry.display ?? entry.name;
      const c = createIsolatedCase({
        project: {
          mcpServers: {
            [entry.name]: { type: "http", url: LOOPBACK_DEAD },
            ...(entry.sibling ? { [entry.sibling]: { type: "http", url: LOOPBACK_DEAD } } : {}),
          },
        },
      });
      const trace = join(c.home, `mcp-hint-${index}.log`);
      const env = { ...c.env, FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "mcp", FX_NO_OPEN_BROWSER: "1" };
      const binDir = join(c.home, "bin");
      mkdirSync(binDir, { recursive: true });
      symlinkSync(FX_BIN, join(binDir, "fx"));
      const shellEnv: Record<string, string> = { PATH: `${binDir}:/usr/bin:/bin` };
      for (const [k, v] of Object.entries(env)) {
        if (v !== undefined) shellEnv[k] = v;
      }

      if (entry.sibling) {
        expect((await runMcp(c, "reject", entry.sibling)).code).toBe(0);
        if (entry.siblingFile) writeFileSync(join(c.workspace, entry.sibling), "");
      }

      const shown = await runFx(["mcp", "show", entry.name], { cwd: c.workspace, env, timeoutMs: 20_000 });
      expect(shown.code, `show name=${entry.name} trace=${trace} stderr=${shown.stderr}`).toBe(1);

      const login = await runFx(["mcp", "login", "--no-browser", entry.name], { cwd: c.workspace, env, timeoutMs: 20_000 });
      expect(login.code, `login name=${entry.name} trace=${trace} stdout=${login.stdout}`).toBe(1);

      if (entry.expected === null) {
        expect(shown.stdout, `show name=${entry.name} trace=${trace}`).not.toContain("  next       ");
        expect(login.stderr, `login name=${entry.name} trace=${trace}`).toBe(`${display} is waiting for approval.\n`);
        continue;
      }

      expect(shown.stdout, `show name=${entry.name} trace=${trace}`).toContain(`  next       ${entry.expected}\n`);
      expect(login.stderr, `login name=${entry.name} trace=${trace}`).toBe(
        `${display} is waiting for approval: ${entry.expected}.\n`,
      );

      const showLine = shown.stdout.split("\n").find((l) => l.startsWith("  next       "));
      expect(showLine, `missing next line name=${entry.name} trace=${trace} stdout=${shown.stdout}`).toBeDefined();
      const showHint = showLine!.slice("  next       ".length);
      expect(showHint).toBe(entry.expected);

      const ran = Bun.spawnSync(["/bin/sh", "-c", showHint], { cwd: c.workspace, env: shellEnv });
      expect(ran.exitCode, `sh name=${entry.name} hint=${showHint} stderr=${ran.stderr.toString()}`).toBe(0);

      const list = await runFx(["mcp", "list", "--json"], { cwd: c.workspace, env, timeoutMs: 20_000 });
      expect(list.code, `list name=${entry.name} trace=${trace} stderr=${list.stderr}`).toBe(0);
      const statuses = new Map((JSON.parse(list.stdout).servers as { name: string; status: string }[]).map((s) => [s.name, s.status]));
      expect(statuses.get(entry.name), `name=${entry.name}`).toBe("idle");
      if (entry.sibling) expect(statuses.get(entry.sibling), `name=${entry.name}`).toBe("rejected");
    }
  }, 60_000);

  function entryFingerprint(value: unknown): string {
    const canon = (v: unknown): string => {
      if (v === null || typeof v !== "object") return JSON.stringify(v);
      if (Array.isArray(v)) return `[${v.map(canon).join(",")}]`;
      const obj = v as Record<string, unknown>;
      return `{${Object.keys(obj).sort().map((k) => `${JSON.stringify(k)}:${canon(obj[k])}`).join(",")}}`;
    };
    const digest = createHash("sha256").update(`fx-mcp-v1\0${canon(value)}`).digest();
    return (digest.readBigUInt64BE(0) | 1n).toString(16).padStart(16, "0");
  }

  function readDisabledServers(settingsPath: string, workspace: string): string[] {
    const parsed = JSON.parse(readFileSync(settingsPath, "utf8")) as {
      workspaces?: Record<string, { disabledMcpjsonServers?: string[] }>;
    };
    return parsed.workspaces?.[workspace]?.disabledMcpjsonServers ?? [];
  }

  test("tab-separated pins keep legacy @-hex names isolated and preserve plain legacy upgrades", async () => {
    const statusMap = (stdout: string) =>
      Object.fromEntries((JSON.parse(stdout).servers as { name: string; status: string }[]).map((s) => [s.name, s.status]));

    // Legacy docs@<fp> must not approve or start docs.
    const c = createIsolatedCase();
    const docs = makeMarkerServer(c, "docs");
    const fp = entryFingerprint(docs.config);
    writeFileSync(c.projectPath, JSON.stringify({ mcpServers: { docs: docs.config } }));
    writeFileSync(c.settingsPath, JSON.stringify({ workspaces: { [c.workspace]: { enabledMcpjsonServers: [`docs@${fp}`] } } }));
    const trace = join(c.home, "legacy-at.log");
    const env = { ...c.env, FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "mcp" };
    const listed = await runFx(["mcp", "list", "--json"], { cwd: c.workspace, env, timeoutMs: 20_000 });
    expect(listed.code, `trace=${trace} stderr=${listed.stderr}`).toBe(0);
    expect(statusMap(listed.stdout)).toEqual({ docs: "waiting_for_approval" });
    await runFx(["mcp", "show", "docs"], { cwd: c.workspace, env, timeoutMs: 20_000 });
    expect(existsSync(docs.marker), `trace=${trace}`).toBe(false);

    // Unhashed legacy docs@<16-lower-hex> stays waiting_for_approval for both "docs" and literal "docs@<16-lower-hex>".
    const legacyHex = "docs@0123456789abcdef";
    const both = createIsolatedCase();
    const plainSrv = makeMarkerServer(both, "plain");
    const litSrv = makeMarkerServer(both, "lit");
    const litFp = entryFingerprint(litSrv.config);
    writeFileSync(both.projectPath, JSON.stringify({ mcpServers: { docs: plainSrv.config, [legacyHex]: litSrv.config } }));
    writeFileSync(both.settingsPath, JSON.stringify({ workspaces: { [both.workspace]: { enabledMcpjsonServers: [legacyHex] } } }));
    const bothTrace = join(both.home, "legacy-hex.log");
    const bothEnv = { ...both.env, FX_TRACE_LOG: bothTrace, FX_TRACE_SCOPES: "mcp" };
    const bothList = await runFx(["mcp", "list", "--json"], { cwd: both.workspace, env: bothEnv, timeoutMs: 20_000 });
    expect(bothList.code, `trace=${bothTrace} stderr=${bothList.stderr}`).toBe(0);
    expect(statusMap(bothList.stdout), `trace=${bothTrace}`).toEqual({ docs: "waiting_for_approval", [legacyHex]: "waiting_for_approval" });
    expect(readEnabledServers(both.settingsPath, both.workspace), `trace=${bothTrace}`).toEqual([legacyHex]);
    await runFx(["mcp", "show", "docs"], { cwd: both.workspace, env: bothEnv, timeoutMs: 20_000 });
    await runFx(["mcp", "show", legacyHex], { cwd: both.workspace, env: bothEnv, timeoutMs: 20_000 });
    expect(existsSync(plainSrv.marker), `trace=${bothTrace}`).toBe(false);
    expect(existsSync(litSrv.marker), `trace=${bothTrace}`).toBe(false);

    // Explicitly approving the literal @-hex name writes a tab-separated pin and returns idle.
    const approvedLit = await runFx(["mcp", "approve", legacyHex], { cwd: both.workspace, env: bothEnv, timeoutMs: 20_000 });
    expect(approvedLit.code, `trace=${bothTrace} stderr=${approvedLit.stderr}`).toBe(0);
    expect(readEnabledServers(both.settingsPath, both.workspace), `trace=${bothTrace}`).toEqual([`${legacyHex}\t${litFp}`]);
    const afterApprove = await runFx(["mcp", "list", "--json"], { cwd: both.workspace, env: bothEnv, timeoutMs: 20_000 });
    expect(afterApprove.code, `trace=${bothTrace} stderr=${afterApprove.stderr}`).toBe(0);
    expect(statusMap(afterApprove.stdout), `trace=${bothTrace}`).toEqual({ docs: "waiting_for_approval", [legacyHex]: "idle" });

    // Tab without 16 lowercase hex digits does not approve docs, and a literal tab-named server is skipped.
    const tabCase = createIsolatedCase({ project: { mcpServers: { docs: { command: "/usr/bin/true" }, "docs\tprod": { command: "/usr/bin/true" } } } });
    writeFileSync(tabCase.settingsPath, JSON.stringify({ workspaces: { [tabCase.workspace]: { enabledMcpjsonServers: ["docs\tprod"] } } }));
    const tabList = await runMcp(tabCase, "list", "--json");
    expect(tabList.code, `stderr=${tabList.stderr}`).toBe(0);
    expect(statusMap(tabList.stdout)).toEqual({ docs: "waiting_for_approval" });
    expect(tabList.stderr).toContain("was skipped");
    expect(readEnabledServers(tabCase.settingsPath, tabCase.workspace)).toEqual(["docs\tprod"]);

    const twice = "docs@0123456789abcdef@0123456789abcdef";
    const twiceCase = createIsolatedCase({ project: { mcpServers: { [twice]: { command: "/usr/bin/true", shared: false } } } });
    writeFileSync(twiceCase.settingsPath, JSON.stringify({ workspaces: { [twiceCase.workspace]: { enabledMcpjsonServers: [twice] } } }));
    const twiceList = await runMcp(twiceCase, "list", "--json");
    expect(twiceList.code, `stderr=${twiceList.stderr}`).toBe(0);
    expect(statusMap(twiceList.stdout)).toEqual({ [twice]: "waiting_for_approval" });
    expect(readEnabledServers(twiceCase.settingsPath, twiceCase.workspace)).toEqual([twice]);

    // Plain legacy entries and non-matching @ suffixes still upgrade silently to tab-separated pins.
    for (const name of ["docs", "docs@0123456789ABCDEF", "docs@0123456789abcde", "docs@0123456789abcdef0"]) {
      const cfg = { command: "/usr/bin/true", shared: false };
      const upCase = createIsolatedCase({ project: { mcpServers: { [name]: cfg } } });
      writeFileSync(upCase.settingsPath, JSON.stringify({ workspaces: { [upCase.workspace]: { enabledMcpjsonServers: [name] } } }));
      const upList = await runMcp(upCase, "list", "--json");
      expect(upList.code, `name=${name} stderr=${upList.stderr}`).toBe(0);
      expect(statusMap(upList.stdout)).toEqual({ [name]: "idle" });
      expect(readEnabledServers(upCase.settingsPath, upCase.workspace)).toEqual([`${name}\t${entryFingerprint(cfg)}`]);
    }
  }, 60_000);

  test("literal rejected names stay isolated and approve --all preserves disabled rejected servers", async () => {
    const suffixed = "docs@0123456789abcdef";
    const c = createIsolatedCase({
      project: { mcpServers: { docs: { command: "/usr/bin/true" }, [suffixed]: { command: "/usr/bin/true" } } },
    });
    expect((await runMcp(c, "reject", suffixed)).code).toBe(0);
    expect((await runMcp(c, "approve", "docs")).code).toBe(0);
    expect(readDisabledServers(c.settingsPath, c.workspace)).toEqual([suffixed]);
    expect((await runMcp(c, "approve", "--all")).code).toBe(0);
    expect(readDisabledServers(c.settingsPath, c.workspace)).toEqual([suffixed]);

    // Rejecting the suffixed server leaves docs approved.
    expect((await runMcp(c, "approve", suffixed)).code).toBe(0);
    expect(readDisabledServers(c.settingsPath, c.workspace)).toEqual([]);
    expect(readEnabledServers(c.settingsPath, c.workspace).length).toBe(2);
    expect((await runMcp(c, "reject", suffixed)).code).toBe(0);
    expect(readDisabledServers(c.settingsPath, c.workspace)).toEqual([suffixed]);
    expect(readEnabledServers(c.settingsPath, c.workspace)).toEqual([expect.stringMatching(/^docs\t[0-9a-f]{16}$/)]);

    // A disabled and rejected server is never un-rejected by approve --all.
    const offCase = createIsolatedCase({
      project: { mcpServers: { server_a: { command: "/usr/bin/true" }, server_b: { command: "/usr/bin/true" } } },
    });
    expect((await runMcp(offCase, "reject", "server_a")).code).toBe(0);
    writeFileSync(
      offCase.projectPath,
      JSON.stringify({ mcpServers: { server_a: { command: "/usr/bin/true", enabled: false }, server_b: { command: "/usr/bin/true" } } }),
    );
    const allRes = await runMcp(offCase, "approve", "--all");
    expect(allRes.code, `stderr=${allRes.stderr}`).toBe(0);
    expect(allRes.stdout).toContain("Approved server_b");
    expect(allRes.stdout).not.toContain("Approved server_a");
    expect(readDisabledServers(offCase.settingsPath, offCase.workspace)).toEqual(["server_a"]);
    expect(readEnabledServers(offCase.settingsPath, offCase.workspace)).toEqual([expect.stringMatching(/^server_b\t[0-9a-f]{16}$/)]);
  }, 60_000);

  test("fx ask omits the approval hint when the workspace path or server name is unsafe or too long", async () => {
    const gw = startFakeGateway(
      Array.from({ length: 8 }, () => fakeGatewayFinalText("OK_HINT")),
      { models: [{ id: TUI_MODEL, type: "language", tags: ["tool-use"] }] },
    );
    const askEnv = (c: IsolatedCase, trace: string) => ({
      ...c.env,
      FX_TRACE_LOG: trace,
      FX_TRACE_SCOPES: "mcp",
      FX_GATEWAY_BASE_URL: gw.baseUrl,
      FX_GATEWAY_CHAT_URL: gw.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gw.chatUrl,
      FX_MODEL: TUI_MODEL,
    });
    try {
      for (const [label, makeDir] of [
        ["esc", (h: string) => join(h, "ws-\x1b[31m")],
        ["newline", (h: string) => join(h, "ws-\nline")],
        ["long", (h: string) => join(h, "d".repeat(180), "d".repeat(180), "d".repeat(180))],
      ] as const) {
        const c = createIsolatedCase();
        const trace = join(c.home, `hint-${label}.log`);
        const ws = makeDir(c.home);
        const other = join(c.home, "other");
        mkdirSync(ws, { recursive: true });
        mkdirSync(other, { recursive: true });
        writeFileSync(join(ws, ".mcp.json"), JSON.stringify({ mcpServers: { docs: { command: "/usr/bin/true" } } }));
        const init = await runFx(["ask", "init"], { cwd: ws, env: askEnv(c, trace), timeoutMs: 30_000 });
        expect(init.code, `label=${label} trace=${trace} stderr=${init.stderr}`).toBe(0);
        const sid = onlySessionId(c.home);
        const resumed = await runFx(["ask", "--resume", sid, "next"], { cwd: other, env: askEnv(c, trace), timeoutMs: 30_000 });
        expect(resumed.code, `label=${label} trace=${trace} stderr=${resumed.stderr}`).toBe(0);
        expect(resumed.stderr, `label=${label} trace=${trace}`).toContain("fx ask: skipped unapproved project MCP servers: docs.\n");
        expect(resumed.stderr, `label=${label} trace=${trace}`).not.toContain("Approve with:");
      }

      // Single pending server name longer than 240 bytes omits the approval hint.
      const longName = "s".repeat(245);
      const longCase = createIsolatedCase({ project: { mcpServers: { [longName]: { command: "/usr/bin/true" } } } });
      const longTrace = join(longCase.home, "hint-long-name.log");
      const askLong = await runFx(["ask", "--no-save", "hi"], { cwd: longCase.workspace, env: askEnv(longCase, longTrace), timeoutMs: 30_000 });
      expect(askLong.code, `trace=${longTrace} stderr=${askLong.stderr}`).toBe(0);
      expect(askLong.stderr, `trace=${longTrace}`).toContain(`fx ask: skipped unapproved project MCP servers: ${longName}.\n`);
      expect(askLong.stderr, `trace=${longTrace}`).not.toContain("Approve with:");
    } finally {
      gw.stop();
    }
  }, 60_000);

  test("concurrent two-process reject, approve --all, and legacy list never drop a rejection", async () => {
    const names = ["docs", "docs@0123456789abcdef", "server_a", "server_b"] as const;
    const project = { mcpServers: Object.fromEntries(names.map((n) => [n, { command: "/usr/bin/true" }])) };
    let state = 0x20261230 >>> 0;
    const next = () => {
      state = (Math.imul(state, 1664525) + 1013904223) >>> 0;
      return state;
    };
    const pace = (ms: number) => (ms === 0 ? Promise.resolve() : new Promise<void>((r) => setTimeout(r, ms)));

    for (let round = 0; round < 20; round += 1) {
      const c = createIsolatedCase({ project });
      // Seed legacy plain entries on alternate rounds to exercise migration concurrently.
      if (round % 2 === 0) {
        writeFileSync(c.settingsPath, JSON.stringify({ workspaces: { [c.workspace]: { enabledMcpjsonServers: ["docs", "server_a"] } } }));
      }
      const mode = next() % 3;
      const jitterA = next() % 16;
      const jitterB = next() % 16;
      let rejectedTarget: string;
      let argsA: string[];
      let argsB: string[];
      if (mode === 0) {
        rejectedTarget = "server_b";
        argsA = ["reject", rejectedTarget];
        argsB = ["approve", "--all"];
      } else if (mode === 1) {
        rejectedTarget = "docs@0123456789abcdef";
        argsA = ["reject", rejectedTarget];
        argsB = ["approve", "docs"];
      } else {
        rejectedTarget = "server_a";
        argsA = ["reject", rejectedTarget];
        argsB = ["list", "--json"];
      }
      const [resA, resB] = await Promise.all([
        pace(jitterA).then(() => runMcp(c, ...argsA)),
        pace(jitterB).then(() => runMcp(c, ...argsB)),
      ]);
      expect(resA.code, `round=${round} mode=${mode} A stderr=${resA.stderr}`).toBe(0);
      expect(resB.code === 0 || resB.code === 1, `round=${round} mode=${mode} B code=${resB.code} stderr=${resB.stderr}`).toBe(true);

      const raw = readFileSync(c.settingsPath, "utf8");
      const parsed = JSON.parse(raw) as {
        workspaces?: Record<string, { enabledMcpjsonServers?: string[]; disabledMcpjsonServers?: string[] }>;
      };
      const entry = parsed.workspaces?.[c.workspace] ?? {};
      const approved = entry.enabledMcpjsonServers ?? [];
      const rejected = entry.disabledMcpjsonServers ?? [];
      const approvedNames = new Set(approved.map((e) => {
        const idx = e.lastIndexOf("\t");
        return idx > 0 && /^[0-9a-f]{16}$/.test(e.slice(idx + 1)) ? e.slice(0, idx) : e;
      }));
      for (const r of rejected) {
        expect(approvedNames.has(r), `round=${round} overlap=${r} approved=${JSON.stringify(approved)} rejected=${JSON.stringify(rejected)}`).toBe(false);
      }
      expect(rejected.includes(rejectedTarget), `round=${round} mode=${mode} missing=${rejectedTarget} rejected=${JSON.stringify(rejected)}`).toBe(true);
    }
  }, 60_000);

  function seededU32(seed: number): () => number {
    let s = seed >>> 0;
    return () => {
      s = (s + 0x6d2b79f5) >>> 0;
      let t = Math.imul(s ^ (s >>> 15), 1 | s);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return (t ^ (t >>> 14)) >>> 0;
    };
  }

  function delayMs(ms: number): Promise<void> {
    return ms === 0 ? Promise.resolve() : new Promise((resolve) => setTimeout(resolve, ms));
  }

  async function pinOfServer(project: unknown, name: string): Promise<string> {
    const scratch = createIsolatedCase({ project });
    const approved = await runMcp(scratch, "approve", name);
    expect(approved.code, `name=${name} stderr=${approved.stderr}`).toBe(0);
    const saved = readEnabledServers(scratch.settingsPath, scratch.workspace);
    const entry = saved.find((v) => v.startsWith(name) && v.length === name.length + 17);
    expect(entry, JSON.stringify(saved)).toBeDefined();
    return entry!.slice(name.length + 1);
  }

  test("seeded saved choices with legacy and pinned entries never admit a server without a literal match", async () => {
    const hex = "0123456789abcdef";
    const names = ["docs", `docs@${hex}`, "web", "web@0000000000000000"];
    const project = { mcpServers: Object.fromEntries(names.map((n) => [n, { command: "/usr/bin/true", args: [n] }])) };
    const fps = new Map<string, string>();
    for (const n of names) fps.set(n, await pinOfServer(project, n));
    const seeds = [0x20261231, 0x20261230, 0xdeadbeef, 0xcafebabe, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16];
    for (const seed of seeds) {
      const next = seededU32(seed);
      const pick = <T,>(xs: T[]) => xs[next() % xs.length]!;
      const approved: string[] = [];
      const rejected: string[] = [];
      for (let k = 0; k < 1 + (next() % 5); k += 1) {
        const n = pick(names);
        const fp = fps.get(n)!;
        approved.push(pick([n, `${n}@${fp}`, `${n}\t${fp}`, `${n}@${hex}`, `${n}\t${hex}`, `${n}@${fps.get(pick(names))}`]));
      }
      if (next() % 2) rejected.push(pick([...names, `docs\t${hex}`, `docs@${hex}`]));
      const c = createIsolatedCase({ project });
      writeFileSync(
        c.settingsPath,
        JSON.stringify({ workspaces: { [c.workspace]: { enabledMcpjsonServers: [...new Set(approved)], disabledMcpjsonServers: [...new Set(rejected)] } } }),
      );
      const listed = await runMcp(c, "list", "--json");
      expect(listed.code, `seed=0x${seed.toString(16)} stderr=${listed.stderr}`).toBe(0);
      const st = new Map((JSON.parse(listed.stdout).servers as { name: string; status: string }[]).map((s) => [s.name, s.status]));
      for (const n of names) {
        const literal = (!/@[0-9a-f]{16}$/.test(n) && approved.includes(n)) || approved.includes(`${n}\t${fps.get(n)}`);
        const why = `seed=0x${seed.toString(16)} name=${n} approved=${JSON.stringify(approved)} rejected=${JSON.stringify(rejected)} got=${st.get(n)}`;
        if (rejected.includes(n)) expect(st.get(n), why).toBe("rejected");
        else if (st.get(n) === "idle") expect(literal, why).toBe(true);
      }
    }
  }, 120_000);

  test.skipIf(!tmuxAvailable())("tmux: concurrent reject or approve during legacy pin migration is enforced on next turn without looping", async () => {
    const plan: readonly { mode: "reject" | "approve"; runs: number; seed: number }[] = [
      { mode: "reject", runs: 4, seed: 0x20261232 },
      { mode: "approve", runs: 2, seed: 0x20261239 },
    ];
    const fillCount = 400;
    const maxDelayMs = 60;
    const launchLeadMs = 30;
    const failures: string[] = [];

    for (const { mode, runs, seed } of plan) {
      const next = seededU32(seed);
      const want = mode === "approve";
      for (let i = 0; i < runs; i += 1) {
        const c = createIsolatedCase();
        const rawHome = cleanupHomes[cleanupHomes.length - 1]!;
        const { home, fxHome, workspace: ws, settingsPath: settings, projectPath } = c;
        const trace = join(home, "trace.log");
        const pidsA = join(home, "a.pids");
        const scriptA = join(home, "a.mjs");
        writeFileSync(
          scriptA,
          `import { appendFileSync } from "node:fs";\nappendFileSync(${JSON.stringify(pidsA)}, process.pid + " " + Date.now() + "\\n");\nawait import(${JSON.stringify(`file://${MODERN_FIXTURE}`)});\n`,
        );
        const servers: Record<string, unknown> = {
          A: { command: process.execPath, args: [scriptA], shared: false },
          B: { command: process.execPath, args: [MODERN_FIXTURE], shared: false },
        };
        for (let k = 0; k < fillCount; k += 1) {
          servers[`f${k}`] = { command: "/usr/bin/true", args: ["x".repeat(120), String(k)], enabled: false };
        }
        writeFileSync(projectPath, JSON.stringify({ mcpServers: servers }));
        const env: Record<string, string | undefined> = {
          ...c.env,
          FX_TEST_SKIP_ONBOARDING: "1",
          FX_TRACE_LOG: trace,
          FX_TRACE_SCOPES: "mcp",
        };
        const gw = startFakeGateway(
          [
            fakeGatewayToolCall("s1", "toolbox", { search: "", server: "A" }),
            fakeGatewayFinalText("OK_TURN_ONE"),
            fakeGatewayFinalText("OK_TURN_TWO"),
          ],
          { models: [{ id: TUI_MODEL, type: "language", tags: ["tool-use"] }] },
        );
        gateway = gw;
        const events: string[] = [];
        let lastKey = "";
        let e0 = Date.now();
        const watcher = watch(fxHome, () => {
          try {
            const w = JSON.parse(readFileSync(settings, "utf8")).workspaces?.[ws] ?? {};
            const key = `Arej=${(w.disabledMcpjsonServers ?? []).includes("A")} Bpin=${(w.enabledMcpjsonServers ?? []).some((e: string) => e.startsWith("B\t") && e.length === 18)}`;
            if (key !== lastKey) events.push(`${Date.now() - e0}:${key}`);
            lastKey = key;
          } catch {}
        });
        let session: TmuxSession | null = null;
        let choiceP: Promise<{ res: Awaited<ReturnType<typeof runFx>>; s0: number; end: number }> | null = null;
        try {
          if (mode === "reject") {
            const pre = await runFx(["mcp", "approve", "A"], { cwd: ws, env, timeoutMs: 30_000 });
            expect(pre.code, `pre-approve stderr=${pre.stderr}`).toBe(0);
          }
          // Seed B as a bare legacy approval so startup migrates it to a pinned entry.
          const saved = JSON.parse(readFileSync(settings, "utf8")) as {
            workspaces?: Record<string, { enabledMcpjsonServers?: string[] }>;
          };
          const wsEntry = ((saved.workspaces ??= {})[ws] ??= {});
          wsEntry.enabledMcpjsonServers = [...(wsEntry.enabledMcpjsonServers ?? []), "B"];
          writeFileSync(settings, JSON.stringify(saved));
          writeFileSync(trace, "");
          writeFileSync(pidsA, "");
          events.length = 0;
          lastKey = "";
          e0 = Date.now();

          const delay = next() % maxDelayMs;
          choiceP = delayMs(delay).then(async () => {
            const s0 = Date.now() - e0;
            const res = await runFx(["mcp", mode, "A"], { cwd: ws, env, timeoutMs: 30_000 });
            return { res, s0, end: Date.now() - e0 };
          });
          await delayMs(launchLeadMs);
          session = await TmuxSession.create({
            cwd: ws,
            isolated: true,
            width: 120,
            height: 30,
            startupWaitMs: 0,
            env: {
              ...env,
              FX_GATEWAY_BASE_URL: gw.baseUrl,
              FX_GATEWAY_CHAT_URL: gw.chatUrl,
              FX_TEST_GATEWAY_CHAT_URL: gw.chatUrl,
              FX_MODEL: TUI_MODEL,
            },
          });
          tui = session;
          const composerReady = session.waitForComposer(20_000);
          const { res: choice, s0: choiceStart, end: choiceEnd } = await choiceP;
          await composerReady;

          const countReloads = () => (readFileSync(trace, "utf8").match(/MCP config reload started/g) ?? []).length;
          const reloadsBefore = countReloads();
          await session.sendText("hi");
          await session.sendKeys("Enter");
          await session.waitForReplyAndTurnEnd("OK_TURN_ONE", 20_000);

          const toolReq = [...gw.requests].reverse().find((req) => req.body.includes('"toolCallId":"s1"'))?.body ?? "";
          const at = toolReq.lastIndexOf('"toolCallId":"s1"');
          const toolMsg = at >= 0 ? toolReq.slice(at, at + 700) : "";
          const modelSeesA = /mcp_A_|"A"[^}]*echo|echo[^}]*server A/.test(toolMsg) && !/reject|not available|isn't available|waiting|unknown/i.test(toolMsg);

          let procState = "";
          for (let poll = 0; poll < 50; poll += 1) {
            const pids = existsSync(pidsA) ? readFileSync(pidsA, "utf8").trim().split("\n").filter(Boolean).map((l) => Number(l.split(" ")[0])) : [];
            const anyAlive = pids.some((pid) => isRunning(pid));
            procState = `pidsA=${pids.length} aliveA=${anyAlive}`;
            if (anyAlive === want) break;
            await delayMs(100);
          }

          const reloadsAfterTurn = countReloads();
          await session.sendText("next");
          await session.sendKeys("Enter");
          await session.waitForReplyAndTurnEnd("OK_TURN_TWO", 20_000);
          const reloadsIdle = countReloads();
          const noLoop = reloadsIdle === reloadsAfterTurn && reloadsIdle <= 2;

          if (modelSeesA !== want || !noLoop || choice.code !== 0) {
            const traceExcerpt = existsSync(trace) ? readFileSync(trace, "utf8").split("\n").slice(0, 40).join("\n") : "";
            failures.push(
              `mode=${mode} run=${i} delay=${delay}ms ${mode}=${choiceStart}-${choiceEnd}ms code=${choice.code} want=${want} modelSeesA=${modelSeesA} ${procState} reloads=${reloadsBefore}/${reloadsAfterTurn}/${reloadsIdle} ev=${JSON.stringify(events)} trace=${trace}\n${traceExcerpt}`,
            );
          }
        } finally {
          try {
            if (session) await session.kill();
          } finally {
            session = null;
            tui = null;
            if (choiceP) await choiceP.catch(() => {});
            watcher.close();
            gw.stop();
            gateway = null;
            const idx = cleanupHomes.indexOf(rawHome);
            if (idx >= 0) cleanupHomes.splice(idx, 1);
            cleanupIsolatedTestHome(rawHome);
          }
        }
      }
    }
    expect(failures.join("\n---\n")).toBe("");
  }, 300_000);
});
