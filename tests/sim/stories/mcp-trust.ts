// Project .mcp.json trust in the terminal UI (no live MCP server is started).
//
//   a workspace contains .mcp.json
//   ├── a previously approved server's entry no longer matches its saved pin
//   │   └── startup warns without starting the server or rewriting the pin  MCP-1
//   ├── servers are not yet approved
//   │   └── /trust shows a names-only summary and saves name\t16hex pins    MCP-2
//   └── pending hooks require two-step /trust -> /trust yes
//       ├── .mcp.json edited between /trust and /trust yes -> refused       MCP-3
//       └── .mcp.json added between /trust and /trust yes -> refused        MCP-4
import type { Story } from "../run";

const TRUST_LINE = "This repo contains .mcp.json – it's ignored until you trust this folder. Run /trust.";
const CHANGED_LINE = 'The MCP server "docs" has changed since you approved it.';
const STALE_PIN = "docs\t0000000000000003";
const SUMMARY_LINE = "Trusted this folder. Approved its MCP servers: s1, s2, s3 and 2 more";
const TRUST_PROMPT_LINE = "Run /trust yes to trust this folder.";
const TRUSTED_HOOKS_LINE = "Trusted this folder. Its hooks run from now on.";
const MCP_CHANGED_LINE = "This folder's .mcp.json changed since /trust ran. Run /trust again.";
const PENDING_HOOKS = JSON.stringify({
  hooks: {
    PreToolUse: [{ matcher: "shell", hooks: [{ type: "command", id: "guard", command: "./guard.sh" }] }],
  },
});

export default [
  {
    name: "MCP-1: a changed approved server warns at startup and does not start",
    setup: {
      settings: {
        workspaces: {
          "/data/ws": {
            enabledMcpjsonServers: [STALE_PIN],
            disabledMcpjsonServers: [],
          },
        },
      },
    },
    async run(fx, check) {
      await fx.box.write(
        "/data/ws/.mcp.json",
        JSON.stringify({
          mcpServers: {
            docs: { command: "/bin/sh", args: ["-c", "echo ran > /data/ws/docs-ran.marker"] },
          },
        }),
      );
      await fx.open();
      // Either build draws a startup notice: the fixed build names the changed server, the old build treats it as untrusted.
      await fx.shows('The MCP server "docs" has changed since you approved it\\.|This repo contains \\.mcp\\.json', 15);
      await fx.look();

      const wsKey = (await fx.box.run("cd /data/ws && pwd -P")).out.trim();
      const markerAbsent = (await fx.box.run("test ! -e /data/ws/docs-ran.marker")).code === 0;
      const settings = JSON.parse(await fx.box.read("/data/fx/settings.json")) as {
        workspaces?: Record<string, { enabledMcpjsonServers?: string[] }>;
      };
      const saved = settings.workspaces?.[wsKey]?.enabledMcpjsonServers;
      const trace = await fx.box.read("/box/run/trace");
      const drawn = await fx.screens();
      const sawNotice = drawn.some((s) => s.includes(CHANGED_LINE));

      check.result("the changed server was not started", markerAbsent);
      check.result("the startup notice says the server changed", sawNotice);
      check.way(
        "the trace skipped docs with cause=server_changed and sent no model request",
        trace.includes("workspace MCP config skipped cause=server_changed server=docs") && fx.count("model.request") === 0,
      );
      check.way(
        `the stale pin was kept untouched: ${JSON.stringify(saved)}`,
        Array.isArray(saved) && saved.length === 1 && saved[0] === STALE_PIN,
      );
      check.way("the untrusted-folder banner was not shown instead", drawn.every((s) => !s.includes("This repo contains .mcp.json")));
      check.screens(drawn, [CHANGED_LINE]);
    },
  },
  {
    name: "MCP-2: /trust prints a names-only summary and pins every server with a 16-hex hash",
    async run(fx, check) {
      await fx.box.write(
        "/data/ws/.mcp.json",
        JSON.stringify({
          mcpServers: Object.fromEntries(
            [1, 2, 3, 4, 5].map((i) => [`s${i}`, { command: "/usr/bin/true", args: [`--token=tok_test_SIM_${i}`] }]),
          ),
        }),
      );
      await fx.open();
      const sawBanner = await fx.shows("This repo contains \\.mcp\\.json", 30);
      await fx.type("/trust");
      await fx.box.waitFor("grep -q 'MCP config reload applied outcome=loaded' /box/run/trace 2>/dev/null", 30);
      const sawSummary = await fx.shows("Trusted this folder\\.", 15);
      await fx.look();

      const wsKey = (await fx.box.run("cd /data/ws && pwd -P")).out.trim();
      const settingsRaw = await fx.box.read("/data/fx/settings.json");
      const settings = JSON.parse(settingsRaw) as {
        workspaces?: Record<string, { enabledMcpjsonServers?: string[]; enableAllProjectMcpServers?: boolean }>;
      };
      const entry = settings.workspaces?.[wsKey];
      const saved = entry?.enabledMcpjsonServers ?? [];
      const expectedNames = ["s1", "s2", "s3", "s4", "s5"];
      const allPinned =
        saved.length === 5 &&
        expectedNames.every((name, idx) => new RegExp(`^${name}\t[0-9a-f]{16}$`).test(saved[idx] ?? ""));
      const hashes = new Set(saved.map((s) => s.slice(s.lastIndexOf("\t") + 1)));
      const trace = await fx.box.read("/box/run/trace");
      const drawn = await fx.screens();
      const hidden = ["tok_test_SIM", "--token", "/usr/bin/true", "s4", "s5"];
      const leakedOnScreen = hidden.filter((word) => drawn.some((s) => s.includes(word)));
      const reloadCount = trace.split("\n").filter((l) => l.includes("MCP config reload applied")).length;

      check.result(
        `settings pinned all 5 servers with distinct hashes: ${JSON.stringify(entry)}`,
        allPinned && hashes.size === 5 && entry?.enableAllProjectMcpServers === undefined,
      );
      check.result(
        `no command, flag, token, or overflow name appeared on screen${leakedOnScreen.length ? `: ${leakedOnScreen.join(", ")}` : ""}`,
        sawBanner && sawSummary && leakedOnScreen.length === 0,
      );
      check.way(
        "no token or command was written to settings.json or trace",
        !settingsRaw.includes("tok_test_SIM") && !settingsRaw.includes("/usr/bin/true") && !trace.includes("tok_test_SIM"),
      );
      check.way(
        `fx committed the project MCP patch and reloaded ${reloadCount} time with no model request`,
        trace.includes("operation=project_mcp_patch") && reloadCount === 1 && fx.count("model.request") === 0,
      );
      check.screens(drawn, [TRUST_LINE, SUMMARY_LINE]);
    },
  },
  {
    name: "MCP-3: /trust yes refuses .mcp.json edited between /trust and /trust yes",
    setup: { settings: { experimental: { hooks: true } } },
    async run(fx, check) {
      await fx.box.run("mkdir -p /data/ws/.fx");
      await fx.box.write("/data/ws/.fx/hooks.json", PENDING_HOOKS);
      await fx.box.write(
        "/data/ws/.mcp.json",
        JSON.stringify({ mcpServers: { docs: { command: "/usr/bin/true", args: ["v1"] } } }),
      );
      await fx.open();
      await fx.type("/trust");
      const sawPrompt = await fx.shows("Run /trust yes to trust this folder\\.", 30);
      await fx.box.write(
        "/data/ws/.mcp.json",
        JSON.stringify({ mcpServers: { docs: { command: "/usr/bin/true", args: ["v2"] } } }),
      );
      await fx.type("/trust yes");
      const sawOutcome = await fx.shows(
        "This folder's \\.mcp\\.json changed since /trust ran\\. Run /trust again\\.|Trusted this folder\\. Its hooks run from now on\\.",
        30,
      );
      await fx.look();

      const wsKey = (await fx.box.run("cd /data/ws && pwd -P")).out.trim();
      const trustAbsent =
        (await fx.box.run("test ! -e /data/fx/hooks-trust.json && test ! -e /data/home/.fx/hooks-trust.json")).code === 0;
      const settings = JSON.parse(await fx.box.read("/data/fx/settings.json")) as {
        workspaces?: Record<string, { enabledMcpjsonServers?: string[] }>;
      };
      const trace = await fx.box.read("/box/run/trace");
      const drawn = await fx.screens();
      const sawRefusal = drawn.some((s) => s.includes(MCP_CHANGED_LINE));
      const sawTrusted = drawn.some((s) => s.includes(TRUSTED_HOOKS_LINE) || s.includes("Approved its MCP servers:"));

      check.result("hooks-trust.json was not written", trustAbsent);
      check.result(
        `settings.json stayed without workspace approvals: ${JSON.stringify(settings.workspaces?.[wsKey])}`,
        settings.workspaces?.[wsKey] === undefined,
      );
      check.result("the screen showed the .mcp.json changed refusal and no trust confirmation", sawPrompt && sawOutcome && sawRefusal && !sawTrusted);
      check.way(
        "no project_mcp_patch was committed and no model request was sent",
        !trace.includes("operation=project_mcp_patch") && fx.count("model.request") === 0,
      );
      check.screens(drawn, [TRUST_PROMPT_LINE, MCP_CHANGED_LINE]);
    },
  },
  {
    name: "MCP-4: /trust yes refuses .mcp.json added between /trust and /trust yes",
    setup: { settings: { experimental: { hooks: true } } },
    async run(fx, check) {
      await fx.box.run("mkdir -p /data/ws/.fx");
      await fx.box.write("/data/ws/.fx/hooks.json", PENDING_HOOKS);
      await fx.open();
      await fx.type("/trust");
      const sawPrompt = await fx.shows("Run /trust yes to trust this folder\\.", 30);
      await fx.box.write(
        "/data/ws/.mcp.json",
        JSON.stringify({ mcpServers: { added: { command: "/usr/bin/true" } } }),
      );
      await fx.type("/trust yes");
      const sawOutcome = await fx.shows(
        "This folder's \\.mcp\\.json changed since /trust ran\\. Run /trust again\\.|Trusted this folder\\. Its hooks run from now on\\.",
        30,
      );
      await fx.look();

      const wsKey = (await fx.box.run("cd /data/ws && pwd -P")).out.trim();
      const trustAbsent =
        (await fx.box.run("test ! -e /data/fx/hooks-trust.json && test ! -e /data/home/.fx/hooks-trust.json")).code === 0;
      const settings = JSON.parse(await fx.box.read("/data/fx/settings.json")) as {
        workspaces?: Record<string, { enabledMcpjsonServers?: string[] }>;
      };
      const trace = await fx.box.read("/box/run/trace");
      const drawn = await fx.screens();
      const sawRefusal = drawn.some((s) => s.includes(MCP_CHANGED_LINE));
      const sawTrusted = drawn.some((s) => s.includes(TRUSTED_HOOKS_LINE) || s.includes("Approved its MCP servers:"));

      check.result("hooks-trust.json was not written", trustAbsent);
      check.result(
        `settings.json stayed without workspace approvals: ${JSON.stringify(settings.workspaces?.[wsKey])}`,
        settings.workspaces?.[wsKey] === undefined,
      );
      check.result("the screen showed the .mcp.json changed refusal and no trust confirmation", sawPrompt && sawOutcome && sawRefusal && !sawTrusted);
      check.way(
        "no project_mcp_patch was committed and no model request was sent",
        !trace.includes("operation=project_mcp_patch") && fx.count("model.request") === 0,
      );
      check.screens(drawn, [TRUST_PROMPT_LINE, MCP_CHANGED_LINE]);
    },
  },
] satisfies Story[];
