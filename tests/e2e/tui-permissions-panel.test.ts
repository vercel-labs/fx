// `/permissions` opens a read-only panel in the footer, like `/status`, and
// writes nothing to the transcript: the mode, the configured rules, the
// session grants, the open saved session's remembered rules, and how to
// change them. Its subcommands still confirm in the transcript. Each
// scenario drives the real binary in a terminal and reads every panel back
// from the recorded tape through fx's own virtual terminal (vt_emulator),
// then checks it against what fx was told and did.
import { expect, test } from "bun:test";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { userInfo } from "node:os";
import { basename, join } from "node:path";
import {
  closedAsBefore,
  closePanel,
  infoPanel,
  keystrokeFrames,
  lastTranscriptRow,
  PERMISSIONS_PANEL_LABELS,
  PERMISSIONS_WARNING_LABEL,
  replayGrids,
  submittedFrames,
  waitForPanel,
  type PanelReport,
} from "./info-panel";
import { SeededRng } from "./net-sandbox/prng";
import { parseCompleteJsonlLines, sessionDir } from "./saved-sessions";
import { Profile, type Shell } from "./shell-sessions";
import { fakeGatewayFinalText, fakeGatewayToolCall, tmuxAvailable } from "./tmux-helpers";
import { assertSingleFooter } from "./tui-render-assertions";

const TIMEOUT = 120_000;
const STEP = 30_000;

function scenario(name: string, body: (profile: Profile) => Promise<void>) {
  test.skipIf(!tmuxAvailable())(name, async () => {
    const profile = new Profile(name.replace(/[^A-Za-z0-9]+/g, "-").slice(0, 32));
    let passed = false;
    try {
      await body(profile);
      passed = true;
    } finally {
      await profile.close(!passed);
    }
  }, TIMEOUT);
}

/// `report`'s panel shows `mode` and how to change it, and closing it left
/// the shell as it was before `/permissions` was typed, with the composer's
/// footer drawn once: the transcript holds no row of it.
function expectPanel(report: PanelReport, mode: string) {
  expect(report.fields.Mode).toBe(mode);
  expect(report.labels.slice(-3)).toEqual(["Change mode", "Remember", "Revoke"]);
  expect(report.fields["Change mode"]).toBe("/permissions ask, auto, full-access, or reset");
  expect(report.fields.Remember).toBe("/permissions remember allow|deny <tool-name> <arguments-json>");
  expect(report.fields.Revoke).toBe("/permissions revoke <rule-id>");
  expect(infoPanel(report.closed, "Permissions")).toBeNull();
  if (!closedAsBefore(report)) {
    throw new Error(`the /permissions panel at tape frame ${report.frame} changed the shell:\n--- before\n${report.before.join("\n")}\n--- closed\n${report.closed.join("\n")}`);
  }
  const failures: string[] = [];
  assertSingleFooter(report.closed, failures, `the grid after the /permissions panel at tape frame ${report.frame} closed`);
  expect(failures).toEqual([]);
}

scenario("the panel shows the mode, each configured rule, and how to change them, and a mode change still confirms", async (profile) => {
  profile.settings({ permission: { edit: "deny", bash: { "git status *": "allow" } } });
  const shell = await profile.launch({ env: { FX_PERMISSION_MODE: "auto" } });
  await shell.permissions();
  await shell.command("/permissions ask");
  // The change confirms in the status line, and the transcript holds no notice of it.
  await shell.session.waitForText("permissions: mode set to ask", 5_000);
  expect(await shell.session.captureFullScrollback()).not.toContain("» permissions: mode set to ask");
  await shell.permissions();
  expect(await shell.quit()).toBeNull();
  expect(shell.stderrText()).toBe("");

  const [first, second] = shell.reports("Permissions");
  expectPanel(first!, "auto");
  expect(first!.labels).toEqual([...PERMISSIONS_PANEL_LABELS]);
  expect(first!.fields["Configured rules"]).toBe("2");
  expect(first!.items["Configured rules"]).toEqual(["deny edit → *", "allow bash → git status *"]);
  expect(first!.fields["Session grants"]).toBe("none");
  expect(first!.items["Session grants"]).toBeUndefined();
  expect(first!.fields["Saved rules"]).toBe("none");
  expectPanel(second!, "ask");
  expect(second!.items["Configured rules"]).toEqual(first!.items["Configured rules"]);
});

// A rule names an MCP tool by its permission name, mcp_<server>_<tool> in
// full, whatever the tool's alias is. An older fx cut a long name short or
// ended one with a number. A deny that names a tool that way still holds
// each tool an older fx could have given that name. The panel says so under
// the rules, and a rule for a plain name gets no warning, though a_b overlaps a
// and a's tools have hashed aliases.
scenario("only a rule that names an MCP tool the way an older fx did shows a warning under the configured rules", async (profile) => {
  const older = "mcp_alias-cut-repro-server-name-that-is-longer-than-sixty-bytes-";
  const fixture = join(import.meta.dirname, "fixtures", "mcp-listed-tools-stdio.mjs");
  const server = (index: number) => {
    const tools = join(profile.root, `panel-tools-${index}.json`);
    writeFileSync(tools, "[]");
    return { type: "local", command: [process.execPath, fixture], enabled: true, environment: { FX_MCP_TOOLS_FILE: tools, FX_MCP_CALL_LOG: join(profile.root, `panel-calls-${index}.jsonl`) } };
  };
  writeFileSync(join(profile.home, ".fx", "mcp.json"), JSON.stringify({ mcp: { a: server(0), a_b: server(1) } }));
  profile.settings({ permission: { [older]: "deny", mcp_a_b_c: "deny", mcp_fixture_echo: "deny" } });
  const shell = await profile.launch({ width: 200, env: { FX_PERMISSION_MODE: "auto" } });
  await shell.permissions();
  expect(await shell.quit()).toBeNull();
  expect(shell.stderrText()).toBe("");

  const [report] = shell.reports("Permissions");
  expectPanel(report!, "auto");
  expect(report!.labels).toEqual(["Mode", "Configured rules", PERMISSIONS_WARNING_LABEL, ...PERMISSIONS_PANEL_LABELS.slice(2)]);
  expect(report!.items["Configured rules"]).toEqual([`deny ${older} → *`, "deny mcp_a_b_c → *", "deny mcp_fixture_echo → *"]);
  expect(report!.fields[PERMISSIONS_WARNING_LABEL]).toBe(
    `The rule deny ${older} names an MCP tool the way an older fx did. If fx cut that name short or ended it with a number, this rule still denies each tool an older fx could have given that name. To deny only the tool you mean, add the rule again with mcp_, its server, _, and the tool's own name, in full.`,
  );
});

// An exact allow of a permission name that is no tool's alias, here because
// the servers a and a_b overlap and every tool of both is hashed, runs no tool
// without asking, so the panel says so and how to allow the tool again.
scenario("an exact allow of an MCP permission name that is no tool's alias shows that fx now asks for that tool", async (profile) => {
  const fixture = join(import.meta.dirname, "fixtures", "mcp-listed-tools-stdio.mjs");
  const server = (index: number, tools: string[]) => {
    const file = join(profile.root, `shared-tools-${index}.json`);
    writeFileSync(file, JSON.stringify(tools));
    return { type: "local", command: [process.execPath, fixture], enabled: true, environment: { FX_MCP_TOOLS_FILE: file, FX_MCP_CALL_LOG: join(profile.root, `shared-calls-${index}.jsonl`) } };
  };
  writeFileSync(join(profile.home, ".fx", "mcp.json"), JSON.stringify({ mcp: { a: server(0, ["b_c"]), a_b: server(1, ["c"]) } }));
  profile.settings({ permission: { mcp_a_b_c: "allow" } });
  const shell = await profile.launch({ width: 200, env: { FX_PERMISSION_MODE: "auto" } });
  await shell.permissions();
  expect(await shell.quit()).toBeNull();
  expect(shell.stderrText()).toBe("");

  const [report] = shell.reports("Permissions");
  expectPanel(report!, "auto");
  expect(report!.labels).toEqual(["Mode", "Configured rules", PERMISSIONS_WARNING_LABEL, ...PERMISSIONS_PANEL_LABELS.slice(2)]);
  expect(report!.fields[PERMISSIONS_WARNING_LABEL]).toBe(
    "The rule allow mcp_a_b_c names an MCP tool by its permission name, not by the name the agent calls it by, so fx now asks before it runs that tool. To allow it without asking, add the rule again with the name the agent calls it by. Press ctrl+o to see that name in the agent's search results, and fx mcp call list <server> prints it in a command fx's shell tool runs.",
  );
});

// A rule written with a name fx no longer uses for toolbox opens, or with a name
// no tool of fx has, gets a warning under the rules that says what it does now.
scenario("a rule written with mcp_select_tool or for no tool shows what it does now under the configured rules", async (profile) => {
  profile.settings({ permission: { mcp_select_tool: { linear: "deny" }, read_fil: "deny", edit: "deny" } });
  const shell = await profile.launch({ width: 240, env: { FX_PERMISSION_MODE: "auto" } });
  await shell.permissions();
  expect(await shell.quit()).toBeNull();
  expect(shell.stderrText()).toBe("");

  const [report] = shell.reports("Permissions");
  expectPanel(report!, "auto");
  expect(report!.labels).toEqual(["Mode", "Configured rules", PERMISSIONS_WARNING_LABEL, PERMISSIONS_WARNING_LABEL, ...PERMISSIONS_PANEL_LABELS.slice(2)]);
  const rows = report!.rows.join(" ").replace(/\s+/g, " ");
  expect(rows).toContain("The rule deny mcp_select_tool for linear still stops the agent from opening server linear, but fx no longer uses the name mcp_select_tool. To keep server linear's tools from the agent, write deny mcp_linear_*: that hides them from search and refuses to run them. Or set enabled to false for linear in mcp.json.");
  expect(report!.fields[PERMISSIONS_WARNING_LABEL]).toBe("fx has no tool named read_fil, so the rule deny read_fil matches none of fx's tools. Did you mean read_file?");
});

scenario("a remembered rule shows with the id /permissions revoke takes, and is gone once revoked", async (profile) => {
  const shell = await profile.launch({ env: { FX_PERMISSION_MODE: "auto" } });
  const id = shell.current()!;
  await shell.prompt("Save this session first.", "SESSION_SAVED");
  const args = JSON.stringify({ action: "run", timeout_ms: 600_000, command: "touch remembered-marker" });
  await shell.session.sendText(`/permissions remember deny shell ${args}`);
  await shell.session.waitForText("Remember deny for this saved session", STEP);
  await shell.session.sendKeys("1");
  await shell.session.waitForText("saved-session permission rule updated", STEP);
  await shell.session.waitForStableComposer(STEP);

  const live = await shell.permissions();
  const ruleId = /^(\d+) deny /.exec(live.items["Saved rules"]?.[0] ?? "")?.[1];
  expect(ruleId).toBeDefined();
  await shell.session.sendText(`/permissions revoke ${ruleId}`);
  await shell.session.waitForText("Revoke this saved-session permission rule?", STEP);
  await shell.session.sendKeys("1");
  await shell.session.waitForStableComposer(STEP);
  await shell.permissions();
  expect(await shell.quit()).toBe(id);
  expect(shell.stderrText()).toBe("");

  const [remembered, revoked] = shell.reports("Permissions");
  expectPanel(remembered!, "auto");
  expect(remembered!.fields["Saved rules"]).toBe("1");
  expect(remembered!.items["Saved rules"]).toHaveLength(1);
  expect(remembered!.items["Saved rules"]![0]).toMatch(new RegExp(`^${ruleId} deny shell\\.run touch \\S*remembered-marker$`));
  expectPanel(revoked!, "auto");
  expect(revoked!.fields["Saved rules"]).toBe("none");
  expect(revoked!.items["Saved rules"]).toBeUndefined();
});

/// The result the model got for tool call `id`, as JSON text, from the last
/// request that carried it.
function toolResult(profile: Profile, id: string): string {
  for (const body of profile.gateway.requests.map((request) => request.body).reverse()) {
    let prompt: Array<{ role?: string; content?: unknown }> = [];
    try {
      prompt = JSON.parse(body).prompt ?? [];
    } catch {}
    for (const message of prompt) {
      if (message.role !== "tool" || !Array.isArray(message.content)) continue;
      for (const part of message.content as Array<Record<string, unknown>>) {
        if (part.toolCallId === id) return JSON.stringify(part.output ?? part.result ?? part);
      }
    }
  }
  return "";
}

/// `/permissions remember <decision> shell` for the exact command, confirmed.
async function rememberCommand(shell: Shell, decision: "allow" | "deny", command: string) {
  await shell.session.sendText(`/permissions remember ${decision} shell ${JSON.stringify({ action: "run", command })}`);
  await shell.session.waitForText(`Remember ${decision} for this saved session`, STEP);
  await shell.session.sendKeys("1");
  await shell.session.waitForText("saved-session permission rule updated", STEP);
  await shell.session.waitForStableComposer(STEP);
}

// A fork takes every rule its source saved, allows and denies, as they stand
// when it forks, with their ids, and the person is not asked again for
// them (D116). A rule the source saves after the fork stays out of it.
scenario("a /fork keeps the source's saved rules, and a rule the source saves after the fork stays out of it", async (profile) => {
  const denied = "touch fork-denied-marker";
  const allowed = "touch fork-allowed-marker";
  profile.script("Run both commands.", [
    () => fakeGatewayToolCall("fork_denied", "shell", { action: "run", command: denied }),
    () => fakeGatewayToolCall("fork_allowed", "shell", { action: "run", command: allowed }),
    () => fakeGatewayFinalText("FORK_RULES_HELD"),
  ]);
  const first = await profile.launch({ env: { FX_PERMISSION_MODE: "ask" } });
  const source = first.current()!;
  await first.prompt("Save this session first.", "SESSION_SAVED");
  await rememberCommand(first, "deny", denied);
  await rememberCommand(first, "allow", allowed);
  const saved = (await first.permissions()).items["Saved rules"];
  expect(saved).toHaveLength(2);

  const fork = await first.fork(0);
  expect(fork).not.toBe(source);
  expect((await first.permissions()).items["Saved rules"]).toEqual(saved);
  // In ask mode a rule the fork lacked would ask; these run as saved.
  await first.session.sendText("Run both commands.");
  await first.session.waitForReplyAndTurnEnd("FORK_RULES_HELD", STEP);
  expect(toolResult(profile, "fork_denied")).toContain("policy_denied");
  expect(existsSync(join(profile.workspace, "fork-denied-marker"))).toBe(false);
  expect(existsSync(join(profile.workspace, "fork-allowed-marker"))).toBe(true);
  expect(await first.quit()).toBe(fork);
  expect(first.stderrText()).toBe("");

  const second = await profile.launch({ args: ["-r", source], env: { FX_PERMISSION_MODE: "ask" } });
  await rememberCommand(second, "deny", "touch saved-after-the-fork");
  expect((await second.permissions()).items["Saved rules"]).toHaveLength(3);
  expect(await second.quit()).toBe(source);
  expect(second.stderrText()).toBe("");

  const third = await profile.launch({ args: ["-r", fork], env: { FX_PERMISSION_MODE: "ask" } });
  expect((await third.permissions()).items["Saved rules"]).toEqual(saved);
  expect(await third.quit()).toBe(fork);
  expect(third.stderrText()).toBe("");
});

scenario("a session grant an approval adds while the panel is open shows when the panel comes back", async (profile) => {
  let release!: () => void;
  const released = new Promise<void>((resolve) => (release = resolve));
  profile.script("Write the note.", [
    async () => {
      await released;
      return fakeGatewayToolCall("write_note", "write_file", { path: "note.txt", content: "hi\n" });
    },
    () => fakeGatewayFinalText("WROTE_NOTE"),
  ]);
  const shell = await profile.launch({ env: { FX_PERMISSION_MODE: "ask" } });
  const before = profile.gateway.requests.length;
  await shell.session.sendText("Write the note.");
  await shell.session.waitForPane(() => profile.gateway.requests.length > before, STEP);
  await shell.session.sendText("/permissions");
  await waitForPanel(shell.session, "Permissions", STEP, (panel) => panel.fields["Session grants"] === "none");

  // The tool call arrives: its approval takes the footer over the panel.
  release();
  await shell.session.waitForText("Apply + allow workspace file access for this session", STEP);
  await shell.session.sendKeys("2");
  await shell.session.waitForReplyAndTurnEnd("WROTE_NOTE", STEP);
  await waitForPanel(shell.session, "Permissions", STEP, (panel) => panel.fields["Session grants"] !== "none");
  await closePanel(shell.session, "Permissions", STEP);
  await shell.session.sendKeys("C-u");
  expect(await shell.quit()).toBe(shell.current());
  expect(shell.stderrText()).toBe("");

  // Every grid from the submit to the Esc that closed the panel, in order.
  const grids = replayGrids(profile.bin, shell.tape, join(profile.root, "approval.frames"));
  const [{ submitted }] = submittedFrames(shell.tape, "/permissions");
  const answer = keystrokeFrames(shell.tape).find((index) => index > submitted)!;
  const close = keystrokeFrames(shell.tape).find((index) => index > answer)!;
  const painted = [...grids.keys()].filter((index) => index > submitted && index < close).sort((a, b) => a - b);
  const approvalShown = (grid: string[]) => grid.some((row) => row.includes("Apply + allow workspace file access for this session"));
  const states = painted.map((index) => {
    const grid = grids.get(index)!;
    const panel = infoPanel(grid, "Permissions");
    const wrote = grid.some((row) => row.includes("Wrote note.txt"));
    return { index, approval: approvalShown(grid), wrote, grants: panel?.fields["Session grants"], items: panel?.items["Session grants"] };
  });
  const lastApproval = states.findLastIndex((state) => state.approval);
  expect(lastApproval).toBeGreaterThan(0);
  // Before the tool call, the panel showed no grant.
  expect(states.slice(0, states.findIndex((state) => state.approval)).filter((state) => state.grants !== undefined).map((state) => state.grants)).toContain("none");
  // While the approval showed, the panel did not.
  for (const state of states.filter((state) => state.approval)) expect(state.grants).toBeUndefined();
  // The answer goes to the turn, which records the grants it made a moment
  // later; the panel may show the old count until then. Once it shows them,
  // it never shows the old count again, and it still shows them when Esc
  // closes it.
  const after = states.slice(lastApproval + 1).filter((state) => state.grants !== undefined);
  const shown = after.findIndex((state) => state.grants !== "none");
  expect(shown).toBeGreaterThanOrEqual(0);
  for (const state of after.slice(shown)) {
    expect(state.grants).toBe("4");
    expect(state.items).toEqual(["edit → **", "read → **", "glob → **", "grep → **"]);
  }
  // The approved write shows in the transcript after the approval.
  expect(states.slice(lastApproval + 1).some((state) => state.wrote)).toBe(true);
});

scenario("a long rule wraps under its bullet in a narrow terminal and reads back whole", async (profile) => {
  const pattern = "npm run build -- --filter=packages/terminal/renderer/wrapping";
  profile.settings({ permission: { bash: { [pattern]: "allow" } } });
  const shell = await profile.launch({ width: 50, env: { FX_PERMISSION_MODE: "auto" } });
  await shell.permissions();
  expect(await shell.quit()).toBeNull();
  expect(shell.stderrText()).toBe("");

  const [report] = shell.reports("Permissions");
  expectPanel(report!, "auto");
  expect(report!.grid.every((row) => [...row].length <= 50)).toBe(true);
  expect(report!.items["Configured rules"]).toEqual([`allow bash → ${pattern}`]);
  // The rule's later lines start under its text, past the bullet.
  const bullet = report!.rows.findIndex((row) => row.trimStart().startsWith("• allow bash"));
  const column = report!.rows[bullet]!.indexOf("•");
  expect(report!.rows[bullet + 1]!.slice(0, column + 2).trim()).toBe("");
  expect(report!.rows[bullet + 1]![column + 2]).not.toBe(" ");
});

scenario("a short terminal keeps the transcript in view and ↓ scrolls the panel to its last line", async (profile) => {
  profile.settings({ permission: { edit: "deny", bash: { "git status *": "allow", "npm test": "allow" } } });
  const shell = await profile.launch({ width: 80, height: 14, env: { FX_PERMISSION_MODE: "auto" } });
  await shell.permissions({ scroll: 30 });
  expect(await shell.quit()).toBeNull();
  expect(shell.stderrText()).toBe("");

  const [report] = shell.reports("Permissions");
  const [first, ...scrolled] = report!.views;
  expect(first!.labels[0]).toBe("Mode");
  expect(first!.labels).not.toContain("Revoke");
  expect(first!.grid.some((row) => row.trimEnd() === "↑↓ scroll     esc close")).toBe(true);
  // The panel scrolls rather than cover the transcript, so the transcript's
  // last row stays in view while it is open.
  const kept = lastTranscriptRow(report!.before);
  for (const view of report!.views) {
    expect(view.grid.map((row) => row.trimEnd())).toContain(kept);
  }
  expect(scrolled.length).toBeGreaterThan(0);
  let previous = first!;
  for (const view of scrolled) {
    // One line further down, bullets included, as many lines showing.
    expect(view.rows.slice(0, -1)).toEqual(previous.rows.slice(1));
    expect(view.rows.length).toBe(first!.rows.length);
    previous = view;
  }
  // The last line is shown, and ↓ past it paints nothing.
  expect(previous.labels.at(-1)).toBe("Revoke");
  expect(scrolled.length).toBeLessThan(30);
  expect(infoPanel(report!.closed, "Permissions")).toBeNull();
  expect(closedAsBefore(report!)).toBe(true);
});

type DurableBytes = string | { encoding: "base64"; data: string };
type SavedPermRule = { id: number; kind: string; canonical: DurableBytes; decision: string };
type PermLogLine = { seq: number; kind: string; key?: string; value?: { rules?: SavedPermRule[] } };
type IdentityRule = { decision: "allow" | "deny"; command: string; extra?: Record<string, unknown> };
type IdentityCall = { id: string; command: string; denied: boolean; profile?: string; marker?: string };

const shellRun = (command: string, extra?: Record<string, unknown>) => ({ action: "run", command, ...extra });
const envPrefix = (prof: string, sh: string) => `@fx-terminal-env:${prof}:${sh.length}:${sh}::`;

function resolveLoginShell(): string {
  const login = userInfo().shell ?? "";
  if (login.startsWith("/") && ["bash", "zsh"].includes(basename(login))) return login;
  return existsSync("/bin/zsh") ? "/bin/zsh" : "/bin/bash";
}

function decodeCommandKeyV2(raw: DurableBytes): string[] {
  const buf = typeof raw === "string" ? Buffer.from(raw, "utf8") : Buffer.from(raw.data, "base64");
  const fields: string[] = [];
  for (let off = 0; off < buf.length; ) {
    const len = Number(buf.readBigUInt64BE(off));
    off += 8;
    fields.push(buf.subarray(off, off + len).toString("utf8"));
    off += len;
  }
  return fields;
}

function readSavedPermEntry(home: string, id: string): { seq: number; rules: SavedPermRule[] } {
  const file = join(sessionDir(home, id), "log.jsonl");
  if (!existsSync(file)) return { seq: 0, rules: [] };
  const last = parseCompleteJsonlLines<PermLogLine>(readFileSync(file, "utf8"))
    .filter((l) => l.kind === "set" && l.key === "permissions")
    .at(-1);
  return { seq: last?.seq ?? 0, rules: last?.value?.rules ?? [] };
}

async function rememberShellRule(shell: Shell, profile: Profile, id: string, rule: IdentityRule): Promise<void> {
  const prevSeq = readSavedPermEntry(profile.home, id).seq;
  const prompt = `Remember ${rule.decision} for this saved session`;
  const args = JSON.stringify(shellRun(rule.command, rule.extra));
  await shell.session.sendText(`/permissions remember ${rule.decision} shell ${args}`);
  const seen = await shell.session.waitForPane(
    (p) =>
      p.includes("fx did not save this allow") ||
      (p.includes(prompt) && (p.includes("Confirm this exact") || p.includes("Confirm replacement"))),
    STEP,
  );
  expect(seen, `trace=${profile.wiring}`).toContain(prompt);
  expect(seen, `trace=${profile.wiring}`).not.toContain("Confirm replacement");
  await shell.session.sendKeys("1");
  await shell.session.waitForPane(
    (p) => !p.includes(prompt) && readSavedPermEntry(profile.home, id).seq > prevSeq,
    STEP,
  );
  await shell.session.waitForStableComposer(STEP);
}

async function expectPermIdentityRun(
  profile: Profile,
  label: string,
  bashRules: Record<string, "allow">,
  remember: IdentityRule[],
  calls: IdentityCall[],
): Promise<void> {
  profile.settings({ permission: { bash: bashRules } });
  const callArgs = (c: IdentityCall) => shellRun(c.command, c.profile ? { profile: c.profile } : undefined);
  profile.script("Run identity checks.", [
    ...calls.map((c) => () => fakeGatewayToolCall(c.id, "shell", callArgs(c))),
    () => fakeGatewayFinalText("PERM_ID_DONE"),
  ]);
  const shell = await profile.launch({
    width: 240,
    env: { FX_PERMISSION_MODE: "ask", FX_TRACE_SCOPES: "wiring,permission,tool" },
  });
  const id = shell.current()!;
  await shell.prompt("Save session.", "SAVED");
  for (const r of remember) await rememberShellRule(shell, profile, id, r);
  await shell.session.sendText("Run identity checks.");
  await shell.session.waitForReplyAndTurnEnd("PERM_ID_DONE", STEP);
  expect(await shell.quit()).toBe(id);
  expect(shell.stderrText()).toBe("");

  const trace = existsSync(profile.wiring)
    ? readFileSync(profile.wiring, "utf8")
        .split("\n")
        .filter((l) => l.includes("perm_identity.") || l.includes("event=execution_result"))
    : [];
  const ctx = `${label} trace=${profile.wiring}\n${trace.slice(0, 16).join("\n")}`;
  const { rules } = readSavedPermEntry(profile.home, id);
  expect(rules, ctx).toHaveLength(remember.length);
  for (const [i, spec] of remember.entries()) {
    const fields = decodeCommandKeyV2(rules[i]!.canonical);
    const isDeny = spec.decision === "deny";
    expect(fields[3], ctx).toBe(isDeny ? "any-env:foreground" : "foreground");
    if (isDeny) expect(fields[1], ctx).toBe(`@fx-any-env:${spec.command}`);
    else expect(fields[1]?.endsWith(`::${spec.command}`), ctx).toBe(true);
  }
  const hasDenyKey = (kind: string) =>
    trace.some((l) => l.includes("event=perm_identity.deny_key v=1") && l.includes(`kind=${kind}`));
  expect(hasDenyKey("any_env"), ctx).toBe(true);
  expect(hasDenyKey("legacy"), ctx).toBe(false);
  for (const c of calls) {
    expect(toolResult(profile, c.id).includes("policy_denied"), `${c.id} ${ctx}`).toBe(c.denied);
    expect(
      trace.some((l) => l.includes(`call_id=${c.id}`) && l.includes("result_kind=permission_denied")),
      `${c.id} ${ctx}`,
    ).toBe(c.denied);
    if (c.marker) expect(existsSync(join(profile.workspace, c.marker)), `${c.marker} ${ctx}`).toBe(!c.denied);
  }
}

scenario("permission identity: remembered deny on reserved prefix preserves inner command", async (profile) => {
  const sh = resolveLoginShell();
  const spoofUser = `${envPrefix("user", sh)}touch victim-user.txt`;
  const spoofClean = `${envPrefix("clean", sh)}touch victim-clean.txt`;
  const revLit = "@fx-any-env:touch rev-victim.txt";
  await expectPermIdentityRun(
    profile,
    "deterministic",
    { "touch victim-user.txt": "allow", "touch victim-clean.txt": "allow" },
    [
      { decision: "deny", command: spoofUser, extra: { profile: "user" } },
      { decision: "deny", command: spoofClean, extra: { profile: "clean" } },
      { decision: "deny", command: "touch rev-victim.txt" },
      { decision: "allow", command: revLit },
    ],
    [
      { id: "vu", command: "touch victim-user.txt", profile: "user", denied: false, marker: "victim-user.txt" },
      { id: "vc", command: "touch victim-clean.txt", profile: "clean", denied: false, marker: "victim-clean.txt" },
      { id: "su", command: spoofUser, profile: "user", denied: true },
      { id: "sc", command: spoofClean, profile: "clean", denied: true },
      { id: "rev_allow", command: revLit, denied: false },
      { id: "rev_deny", command: "touch rev-victim.txt", denied: true, marker: "rev-victim.txt" },
    ],
  );
});

scenario(
  "permission identity: seeded fuzz of remembered reserved-prefix denies preserves inner runs",
  async (profile) => {
    const rng = new SeededRng(0x7a314c11);
    const sh = resolveLoginShell();
    const wrappers = [
      envPrefix("user", sh),
      envPrefix("clean", sh),
      "@fx-shell-mode:tty:",
      "@fx-placement:remote:prj_1:",
      "@fx-workspace-clean:",
      "@fx-any-env:",
    ] as const;
    const pick = () => wrappers[rng.int(0, wrappers.length - 1)]!;
    const cases = Array.from({ length: 8 }, (_, i) => {
      const prof = rng.chance(0.5) ? "user" : "clean";
      const marker = `fz-${i}-${rng.int(100, 999)}.txt`;
      const victim = `touch ${marker}`;
      const pfx = i % 2 === 0 ? envPrefix(prof, sh) : `${pick()}${rng.chance(0.5) ? pick() : ""}`;
      return { i, prof, tty: rng.chance(0.5), marker, victim, spoof: `${pfx}${victim}` };
    });
    await expectPermIdentityRun(
      profile,
      "seed=0x7a314c11",
      { "touch fz-*.txt": "allow" },
      cases.map((c) => ({ decision: "deny", command: c.spoof, extra: c.tty ? { tty: true } : { profile: c.prof } })),
      [
        ...cases.map((c) => ({ id: `fv${c.i}`, command: c.victim, profile: c.prof, denied: false, marker: c.marker })),
        ...cases.map((c) => ({ id: `fs${c.i}`, command: c.spoof, profile: c.prof, denied: true })),
      ],
    );
  },
);
