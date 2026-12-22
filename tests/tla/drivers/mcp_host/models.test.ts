// The fx-layer models through TLC (smoke with liveness, stress, every
// planted bug, the stated properties the code breaks, repair witnesses), and
// the trace bridge qualified both ways: a known-good trace per model is
// ACCEPTED and a known-bad one REJECTED at the record that breaks it.
// StoreLockBudget's and RefreshLease's traces are checked against rules, not
// steps, so their known-bad traces VIOLATE the rule they break.
import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { artifacts } from "../lib/context";
import { runModels } from "./model";
import { save } from "./driver";
import { runTlc, tlaDir } from "./tlc";
import { checkTrace, type TraceRecord } from "./trace";

// CI checks the catalog in parts beside the drivers job, because SignIn alone
// is half of the TLC time:
//   - FX_MCP_HOST_MODELS=SignIn runs full SignIn (nightly and ci.yml);
//   - FX_MCP_HOST_MODELS=SignIn:accept|refuse|fail|refuse-unrenewed runs one of
//     the four disjoint SignIn.stress partitions in pr.yml (SignIn:accept also
//     runs SignIn's smoke, mutants, findings, repair, and partition proof);
//   - FX_MCP_HOST_MODELS=-SignIn runs every other model and the bridge controls.
// Unset, one run checks all 18 models with their full stress configs.
const part = process.env.FX_MCP_HOST_MODELS;
const SIGNIN_PARTS = [
  { name: "accept", op: "FirstAccept", cfg: "SignIn.stress-accept.cfg" },
  { name: "refuse", op: "FirstRefuse", cfg: "SignIn.stress-refuse.cfg" },
  { name: "fail", op: "FirstFail", cfg: "SignIn.stress-fail.cfg" },
  { name: "refuse-unrenewed", op: "FirstRefuseUnrenewed", cfg: "SignIn.stress-refuse-unrenewed.cfg" },
] as const;
const SIGNIN_PART_FILTERS = SIGNIN_PARTS.map((p) => `SignIn:${p.name}`);
const ALLOWED_PARTS = [undefined, "SignIn", "-SignIn", ...SIGNIN_PART_FILTERS];
const SIGNIN = { smoke: 1, stress: 1, findings: 5, repairs: 1 };
const isSignInFullOrFirstPart = part === "SignIn" || part === "SignIn:accept";
const isSignInStressOnlyPart = SIGNIN_PART_FILTERS.slice(1).includes(part ?? "");
const expected = (all: number, signin: number, stressOnly = 0) =>
  part === undefined ? all : isSignInFullOrFirstPart ? signin : isSignInStressOnlyPart ? stressOnly : all - signin;

test("TLC: every model's smoke and stress pass, every planted bug is caught, stated-property findings and repair witnesses hold", async () => {
  expect(ALLOWED_PARTS).toContain(part);
  const results = await runModels(join(artifacts, "tlc"), part);
  save(join(artifacts, "gate-summary.json"), results.map(({ module, label, kind, verdict, expected, distinct, exit }) => ({ module, label, kind, verdict, expected, distinct, exit })));
  expect(results.filter((r) => r.verdict === "FAIL").map((r) => r.label)).toEqual([]);
  const count = (kind: string, verdict: string) => results.filter((r) => r.kind === kind && r.verdict === verdict).length;
  // SharedLogins, SubagentAccess, UrlRetry, MixedBuilds, StoreLockBudget,
  // RefreshLease, ErrorData, ConfigEdit, McpRules, Connect, SharedServers, OwnerWake,
  // HostSwap and MenuSelection joined the four.
  expect(count("smoke", "PASS")).toBe(expected(18, SIGNIN.smoke, 0));
  expect(count("stress", "PASS")).toBe(expected(18, SIGNIN.stress, 1));
  expect(count("mutant", "CAUGHT")).toBe(isSignInStressOnlyPart ? 0 : results.filter((r) => r.kind === "mutant").length);
  // Credentials' two findings and its repair witness became the code.
  // HostLifecycle's OneProcessPerServer did too: it
  // is now an invariant its smoke and stress configs check, leases included,
  // so it is no longer an expected finding and needs no separate witness.
  // SignIn's three did too, with the hold while another host is alive: its smoke and stress
  // configs now check IndicatorImpliesListener, OneSignInPerServer and
  // IndicatorClears. UrlRetry's finding is the code before the held call:
  // it ended the call at the -32042 error. HostLifecycle's AtMostOneOwner
  // became the code once a reload kept its host: its smoke and stress
  // configs check it. ErrorData's one is the code before the fix (a failed call's error data
  // never reached the model). Connect's two are std's retry of a connect after a stray signal: a connect the
  // kernel was completing is reported failed, and a connecting socket gets a second connect. McpRules' three are the code before the fix (each MCP
  // path picked its rule set on its own, so in full access toolbox search and the
  // open of a small server ignored deny rules, and every other MCP path still
  // applied them). SignIn's five findings are fx before the check request
  // (a login reported as signed in before the server took it, a refused login
  // saved, a refused login another fx takes), the branch for an unreadable
  // store answering a sign-in's check request first, and a failed refresh after a
  // 401 read as a check that couldn't be made; its repair witness is the code.
  // ConfigEdit's four are the code before the reader check (a save the reader
  // skips, a profile rewritten under a misspelled key) and the two designs fx
  // does not use for the check: its bounded load scan gives up on a big file,
  // and a dry run outside the lock does not see a change another fx makes. OwnerWake's one is the code before the
  // fix: the owner's nap read the count of retired runtimes again after drain held a start for it.
  // SharedServers' repair witness is two builds on one profile, each with its own owner.
  // MenuSelection's two are the /mcp menu before the fix (a tool filter that keeps no tool,
  // or tools that load after it, leave a choice selected) and the design fx does not use
  // (one index kept past the choices, which a login that adds a choice moves onto it).
  expect(count("finding", "FINDING")).toBe(expected(20, SIGNIN.findings, 0));
  // ConfigEdit's is the running terminal app's reload of a changed config (ConfigEdit.reload.cfg).
  expect(count("repair", "PASS")).toBe(expected(4, SIGNIN.repairs, 0));
  // Above one stress config's 30 minute limit in model.ts, and below the
  // 40 minute limit of its CI job, so a slow run fails here with a message.
}, 39 * 60_000);

// Proves that partitioning SignIn's Init by ck[1].srv \in FirstAnswers covers
// the exact same reachable states as the full config (zero overlap, zero loss)
// and that the four SignIn.stress-*.cfg files differ from SignIn.stress.cfg
// only by their FirstAnswers <- First... override.
test.skipIf(part !== undefined && !isSignInFullOrFirstPart)(
  "TLC: SignIn FirstAnswers partitions Init with exact state count",
  async () => {
    const out = join(artifacts, "tlc-signin-partition");
    const smokeCfg = readFileSync(join(tlaDir, "SignIn.cfg"), "utf8");
    const full = await runTlc({ outDir: out, label: "SignIn-smoke-full", module: "SignIn", cfgText: smokeCfg });
    expect(full.exit).toBe(0);
    expect(full.completed).toBe(true);
    expect(full.queued).toBe(0);
    expect(full.distinct).toBeGreaterThan(0);

    let sum = 0;
    for (const p of SIGNIN_PARTS) {
      const partCfg = smokeCfg.replace(/^CONSTANTS\s*$/m, `CONSTANTS\n    FirstAnswers <- ${p.op}`);
      const run = await runTlc({ outDir: out, label: `SignIn-smoke-${p.name}`, module: "SignIn", cfgText: partCfg });
      expect(run.exit).toBe(0);
      expect(run.completed).toBe(true);
      expect(run.queued).toBe(0);
      expect(run.distinct).toBeGreaterThan(0);
      sum += run.distinct!;
    }
    expect(sum).toBe(full.distinct!);

    const normalize = (text: string) =>
      text
        .split("\n")
        .map((line) => line.trim())
        .filter((line) => line && !line.startsWith("\\*"));
    const stressLines = normalize(readFileSync(join(tlaDir, "SignIn.stress.cfg"), "utf8"));
    for (const p of SIGNIN_PARTS) {
      const lines = normalize(readFileSync(join(tlaDir, p.cfg), "utf8"));
      const override = `FirstAnswers <- ${p.op}`;
      expect(lines.filter((line) => line === override).length).toBe(1);
      expect(lines.filter((line) => line !== override)).toEqual(stressLines);
    }
  },
  5 * 60_000,
);

const controls: { name: string; module: string; constants: Record<string, never> | Record<string, unknown>; good: TraceRecord[]; bad: TraceRecord[]; badAt: number }[] = [
  {
    name: "credentials", module: "Credentials",
    constants: { ObsNames: ["web"], ObsFaults: ["unreadable"], ObsInitKinds: ["absent"], ObsInitEntries: [], ObsInitV1: ["web"] },
    good: [
      { event: "observe", data: { kind: "absent", entries: [], v1: ["web"] } },
      { event: "run", data: { cmd: "get", server: "" } },
      { event: "observe", data: { kind: "absent", entries: [], v1: ["web"] } },
    ],
    // A read that took over v1's login.
    bad: [
      { event: "observe", data: { kind: "absent", entries: [], v1: ["web"] } },
      { event: "run", data: { cmd: "get", server: "" } },
      { event: "observe", data: { kind: "ok", entries: ["web"], v1: ["web"] } },
    ],
    badAt: 2,
  },
  {
    name: "host lifecycle", module: "HostLifecycle",
    constants: { ObsServers: ["a", "p"], ObsProject: ["p"], ObsReachable: ["a", "p"], ObsNeedsAuth: [], ObsListed: [], ObsMaxReloads: 1, ObsMaxLeases: 1 },
    good: [
      { event: "prompt" },
      { event: "spawn", data: { server: "a" } },
      { event: "ready", data: { server: "a" } },
      { event: "status", data: { k: "attn", who: "p", why: "waiting", r: 0, e: 0 } },
      { event: "quit" },
      { event: "term", data: { server: "a" } },
    ],
    // The project server waiting for approval starts anyway.
    bad: [
      { event: "spawn", data: { server: "a" } },
      { event: "spawn", data: { server: "p" } },
    ],
    badAt: 1,
  },
  {
    name: "sign-in", module: "SignIn",
    constants: { ObsMaxLogins: 1, ObsMaxHosts: 1, ObsMaxLeases: 0, ObsBridge: false, ObsCheckFirst: true },
    good: [
      { event: "login" }, { event: "authorize", data: { login: 1 } }, { event: "probe", data: { login: 1, result: "open" } },
      { event: "callback", data: { login: 1, state: 1, kind: "get" } }, { event: "redeem", data: { login: 1 } },
      { event: "check", data: { login: 1, result: "accept" } },
      { event: "signed_in", data: { login: 1 } }, { event: "probe", data: { login: 1, result: "closed" } },
    ],
    // A code redeemed for a callback whose state fx never made.
    bad: [
      { event: "login" }, { event: "authorize", data: { login: 1 } },
      { event: "callback", data: { login: 1, state: 0, kind: "get" } }, { event: "redeem", data: { login: 1 } },
    ],
    badAt: 3,
  },
  {
    name: "elicitation routing (2026)", module: "ElicitationRouting",
    constants: { ObsVersions: ["2026"], ObsMaxQ: 2, ObsSlots: 2, ObsGuard: false },
    good: [
      { event: "ask", data: { q: 1 } }, { event: "shown", data: { q: 1 } }, { event: "answer", data: { q: 1 } },
      { event: "delivered", data: { target: 1, from: 1 } }, { event: "call_end" },
    ],
    // A 2026 answer reaching another round: handles aren't reused, so no match.
    bad: [
      { event: "ask", data: { q: 1 } }, { event: "shown", data: { q: 1 } }, { event: "ask", data: { q: 2 } },
      { event: "answer", data: { q: 1 } }, { event: "delivered", data: { target: 2, from: 1 } },
    ],
    badAt: 4,
  },
  {
    name: "error data", module: "ErrorData",
    constants: { ObsCap: 8192, ObsMaxSize: 1_048_576, ObsMaxChar: 6, ObsCarry: "data" },
    good: [
      { event: "observed", data: { code: "invalid_params", kind: "text", size: 40, form: "whole", prefix: 40, extra: 0, marked: false, split: false, logged: false } },
      // 10,002 bytes of escaped quotes: 4,095 of them, written with 4,095 more bytes, fill the cap with the quotes around them.
      { event: "observed", data: { code: "invalid_params", kind: "text", size: 10002, form: "cut", prefix: 4095, extra: 4095, marked: true, split: false, logged: false } },
      { event: "observed", data: { code: "url_required", kind: "text", size: 50, form: "none", prefix: 0, extra: 0, marked: false, split: false, logged: false } },
    ],
    // The same quotes cut by their raw bytes: 8,190 of them are 16,380 bytes once written, twice the cap.
    bad: [
      { event: "observed", data: { code: "invalid_params", kind: "text", size: 40, form: "whole", prefix: 40, extra: 0, marked: false, split: false, logged: false } },
      { event: "observed", data: { code: "invalid_params", kind: "text", size: 10002, form: "cut", prefix: 8190, extra: 8190, marked: true, split: false, logged: false } },
    ],
    badAt: 1,
  },
  {
    name: "URL retry", module: "UrlRetry",
    constants: { ObsUrls: 2, ObsSlots: 4, ObsMaxCalls: 2, ObsGuard: true },
    good: [
      { event: "call", data: { n: 1 } }, { event: "required" }, { event: "consent_shown" }, { event: "accept" },
      { event: "waiting_shown" }, { event: "complete", data: { url: 1 } }, { event: "ignored" },
      { event: "complete", data: { url: 2 } }, { event: "call", data: { n: 2 } }, { event: "result" },
      { event: "end", data: { how: "result" } },
    ],
    // Calling again after only the first URL came: the signal waits for both.
    bad: [
      { event: "call", data: { n: 1 } }, { event: "required" }, { event: "consent_shown" }, { event: "accept" },
      { event: "waiting_shown" }, { event: "complete", data: { url: 1 } }, { event: "call", data: { n: 2 } },
    ],
    badAt: 6,
  },
  {
    name: "mixed builds", module: "MixedBuilds",
    constants: { ObsRevokeOnReplay: false },
    good: [
      { event: "observe", data: { v2kind: "v1", v2: true, v3: false } },
      { event: "run", data: { cmd: "get" } }, { event: "observe", data: { v2kind: "v1", v2: true, v3: false } },
      { event: "run", data: { cmd: "signin" } }, { event: "observe", data: { v2kind: "v1", v2: true, v3: true } },
      { event: "older", data: { op: "remove" } }, { event: "observe", data: { v2kind: "v1", v2: false, v3: true } },
    ],
    // A sign-in saved in the older build's store, as version 2.
    bad: [
      { event: "observe", data: { v2kind: "v1", v2: true, v3: false } },
      { event: "run", data: { cmd: "signin" } }, { event: "observe", data: { v2kind: "v2", v2: true, v3: false } },
    ],
    badAt: 2,
  },
  {
    name: "config edit", module: "ConfigEdit",
    constants: { ObsNames: ["a"], ObsClasses: ["ok", "bad", "auth"], ObsChecked: true, ObsKeyScan: "complete", ObsGuardRemove: true, ObsAtomic: true, ObsDeep: true },
    good: [
      { event: "init", data: { profile: { st: "ok", typo: "no-typo", both: false, big: false, ent: { a: "none" } }, project: { st: "absent", typo: "no-typo", both: false, big: false, ent: { a: "none" } } } },
      { event: "add", data: { file: "profile", name: "a", class: "bad", outcome: "refused", same: true } },
      { event: "add", data: { file: "profile", name: "a", class: "ok", outcome: "added", same: false } },
      { event: "list", data: { file: "profile", loaded: ["a"] } },
    ],
    // An add of an entry the reader skips that says "Added": the model refuses it.
    bad: [
      { event: "init", data: { profile: { st: "ok", typo: "no-typo", both: false, big: false, ent: { a: "none" } }, project: { st: "absent", typo: "no-typo", both: false, big: false, ent: { a: "none" } } } },
      { event: "add", data: { file: "profile", name: "a", class: "bad", outcome: "added", same: false } },
    ],
    badAt: 1,
  },
  {
    name: "config edit inspect", module: "ConfigEdit",
    constants: { ObsNames: ["a", "b"], ObsClasses: ["ok", "bad", "auth"], ObsChecked: true, ObsKeyScan: "complete", ObsGuardRemove: true, ObsAtomic: true, ObsDeep: true },
    good: [
      { event: "init", data: { profile: { st: "ok", typo: "no-typo", both: false, big: false, ent: { a: "ok", b: "bad" } }, project: { st: "absent", typo: "no-typo", both: false, big: false, ent: { a: "none", b: "none" } } } },
      { event: "inspect", data: { file: "profile", shown: ["a"], noted: ["b"] } },
    ],
    // The good entry hidden by the bad one, as `fx status` did before it read the profile as the runtime does: the model refuses it.
    bad: [
      { event: "init", data: { profile: { st: "ok", typo: "no-typo", both: false, big: false, ent: { a: "ok", b: "bad" } }, project: { st: "absent", typo: "no-typo", both: false, big: false, ent: { a: "none", b: "none" } } } },
      { event: "inspect", data: { file: "profile", shown: [], noted: [] } },
    ],
    badAt: 1,
  },
  {
    name: "config edit acp", module: "ConfigEdit",
    constants: { ObsNames: ["a", "b"], ObsClasses: ["ok", "bad", "auth"], ObsChecked: true, ObsKeyScan: "complete", ObsGuardRemove: true, ObsAtomic: true, ObsDeep: true },
    good: [
      { event: "init", data: { profile: { st: "ok", typo: "no-typo", both: false, big: false, ent: { a: "ok", b: "bad" } }, project: { st: "absent", typo: "no-typo", both: false, big: false, ent: { a: "none", b: "none" } } } },
      { event: "acp", data: { file: "profile", shown: ["a"] } },
    ],
    // The good entry hidden by the bad one, as an ACP session did before it read the profile as the terminal app does: the model refuses it.
    bad: [
      { event: "init", data: { profile: { st: "ok", typo: "no-typo", both: false, big: false, ent: { a: "ok", b: "bad" } }, project: { st: "absent", typo: "no-typo", both: false, big: false, ent: { a: "none", b: "none" } } } },
      { event: "acp", data: { file: "profile", shown: [] } },
    ],
    badAt: 1,
  },
  {
    name: "MCP rules", module: "McpRules",
    constants: { ObsTools: ["a", "b"], ObsOwnRules: [] },
    good: [
      { event: "init", data: { mode: "full", childMode: "full", denied: ["a"], view: ["a", "b"] } },
      { event: "ask", data: { path: "run", agent: "main", tool: "a", answer: "shown" } },
      { event: "mode", data: { mode: "auto" } },
      { event: "ask", data: { path: "run", agent: "main", tool: "a", answer: "hidden" } },
    ],
    // A tool a rule names, hidden on one path in full access.
    bad: [
      { event: "init", data: { mode: "full", childMode: "full", denied: ["a"], view: ["a", "b"] } },
      { event: "ask", data: { path: "open_tool", agent: "main", tool: "a", answer: "hidden" } },
    ],
    badAt: 1,
  },
  {
    name: "subagent access", module: "SubagentAccess",
    constants: { ObsServers: ["a", "b"], ObsMaxRuns: 1, ObsMaxViews: 1, ObsBridge: true, ObsDeniedFirst: ["a"] },
    good: [
      { event: "init", data: { usable: ["a", "b"] } },
      { event: "create", data: { scope: ["b"], mode: "full" } },
      { event: "bridge", data: { scope: ["b"], mode: "full", server: "a", n: 1, answer: "refused" } },
      { event: "bridge", data: { scope: ["b"], mode: "full", server: "b", n: 1, answer: "ran" } },
    ],
    // A call to a server outside the profile's scope that ran.
    bad: [
      { event: "init", data: { usable: ["a", "b"] } },
      { event: "create", data: { scope: ["b"], mode: "full" } },
      { event: "bridge", data: { scope: ["b"], mode: "full", server: "a", n: 1, answer: "ran" } },
    ],
    badAt: 2,
  },
  {
    name: "host swap", module: "HostSwap",
    constants: { ObsOps: [1], ObsMaxSwaps: 4 },
    good: [
      { event: "swap", data: { to: "host" } }, { event: "start" }, { event: "acquire", data: { op: 1 } }, { event: "swap", data: { to: "none" } },
      { event: "release", data: { op: 1 } }, { event: "exit" },
    ],
    // The old host's server exits while a call still holds the host it leased: no stop is owed until the release.
    bad: [
      { event: "swap", data: { to: "host" } }, { event: "start" }, { event: "acquire", data: { op: 1 } }, { event: "swap", data: { to: "none" } },
      { event: "exit" },
    ],
    badAt: 4,
  },
];

for (const c of controls) {
  test(`bridge control (${c.name}): the known-good trace is ACCEPTED and the known-bad one REJECTED at record ${c.badAt}`, async () => {
    const dir = join(artifacts, "bridge", c.module);
    const good = await checkTrace({ module: c.module, records: c.good, constants: c.constants as never, dir: join(dir, "good") });
    const bad = await checkTrace({ module: c.module, records: c.bad, constants: c.constants as never, dir: join(dir, "bad") });
    expect(good.verdict).toBe("ACCEPTED");
    expect(bad.verdict).toBe("REJECTED");
    expect(bad.firstBad?.index).toBe(c.badAt);
  }, 300_000);
}

test("bridge control (store lock budget): the known-good trace is ACCEPTED, and a waiter giving up on holders taking turns VIOLATES", async () => {
  const constants = { ObsBudget: 10_000, ObsSlack: 2_000, ObsTolerance: 600 };
  const dir = join(artifacts, "bridge", "StoreLockBudget");
  const take = (p: string, at: number, started: number): TraceRecord => ({ event: "take", data: { p, at, started } });
  const release = (p: string, at: number): TraceRecord => ({ event: "release", data: { p, at } });
  // Three holders of 6 s in turn; the last waited 12 s, longer than its own 12 s would allow.
  const good = [take("a", 0, 0), release("a", 6_000), take("b", 6_010, 0), release("b", 12_000), take("c", 12_010, 0), release("c", 18_000)];
  // The capped wait the lease replaced: c gives up 12 s after its start while b holds the lock.
  const bad = [take("a", 0, 0), release("a", 6_000), take("b", 6_010, 0), { event: "giveup", data: { p: "c", at: 12_000, started: 0 } }, release("b", 12_100)];
  const g = await checkTrace({ module: "StoreLockBudget", records: good, constants, dir: join(dir, "good") });
  const b = await checkTrace({ module: "StoreLockBudget", records: bad, constants, dir: join(dir, "bad") });
  expect(g.verdict).toBe("ACCEPTED");
  expect(b.verdict).toBe("VIOLATES");
  expect(b.broken?.sort()).toEqual(["GiveUpOnTime", "NoGiveUpOnLiveHolder"]);
}, 300_000);

test("bridge control (store lock budget): a hold of two 6 s calls stamped before each is ACCEPTED, and one stamped only when taken VIOLATES", async () => {
  const constants = { ObsBudget: 10_000, ObsSlack: 2_000, ObsTolerance: 600 };
  const dir = join(artifacts, "bridge", "StoreLockBudget-calls");
  const take = (p: string, at: number, started: number): TraceRecord => ({ event: "take", data: { p, at, started } });
  const good = [take("a", 0, 0), { event: "stamp", data: { p: "a", at: 6_000 } }, { event: "release", data: { p: "a", at: 12_000 } }, take("b", 12_010, 1_000)];
  const bad = [take("a", 0, 0), { event: "release", data: { p: "a", at: 12_000 } }];
  const g = await checkTrace({ module: "StoreLockBudget", records: good, constants, dir: join(dir, "good") });
  const b = await checkTrace({ module: "StoreLockBudget", records: bad, constants, dir: join(dir, "bad") });
  expect(g.verdict).toBe("ACCEPTED");
  expect(b.verdict).toBe("VIOLATES");
  expect(b.broken).toEqual(["HoldWithinBudget"]);
}, 300_000);

test("bridge control (refresh lease): going ahead behind a frozen holder on time is ACCEPTED, and going ahead 10 s in behind a live one VIOLATES", async () => {
  const constants = { ObsRefreshMax: 30_000, ObsBudget: 10_000, ObsSlack: 2_000, ObsTolerance: 600 };
  const dir = join(artifacts, "bridge", "RefreshLease");
  const ev = (event: string, p: string, at: number, started?: number): TraceRecord => ({ event, data: started === undefined ? { p, at } : { p, at, started } });
  // a sends its refresh at 100 and freezes; b, waiting since 50, goes ahead 2 s after a's 30 s step.
  const good = [ev("take", "a", 0), ev("stamp", "a", 100), ev("freeze", "a", 200), ev("goahead", "b", 32_100, 50)];
  // The fixed wait the lease replaced: b goes ahead 10 s after it started while a is still refreshing.
  const bad = [ev("take", "a", 0), ev("stamp", "a", 100), ev("goahead", "b", 10_050, 50)];
  const g = await checkTrace({ module: "RefreshLease", records: good, constants, dir: join(dir, "good") });
  const b = await checkTrace({ module: "RefreshLease", records: bad, constants, dir: join(dir, "bad") });
  expect(g.verdict).toBe("ACCEPTED");
  expect(b.verdict).toBe("VIOLATES");
  expect(b.broken?.sort()).toEqual(["GoAheadOnTime", "NoGoAheadPastLiveRefresher"]);
}, 300_000);

test("bridge control (connect): a stray signal that only ends a wait is ACCEPTED, and std's second connect after it VIOLATES", async () => {
  const dir = join(artifacts, "bridge", "Connect");
  const ev = (event: string, result?: string): TraceRecord => ({ event, data: result === undefined ? {} : { result } });
  const good = [ev("start"), ev("intr"), ev("intr"), ev("done", "ok")];
  // The second connect on the socket that was connecting: macOS answers ISCONN, and both systems fail it in std.
  const bad = [ev("start"), ev("intr"), ev("reissue"), ev("done", "unexpected")];
  const g = await checkTrace({ module: "Connect", records: good, constants: { ObsStd: false }, dir: join(dir, "good") });
  const b = await checkTrace({ module: "Connect", records: bad, constants: { ObsStd: true }, dir: join(dir, "bad") });
  expect(g.verdict).toBe("ACCEPTED");
  expect(b.verdict).toBe("VIOLATES");
  expect(b.broken?.sort()).toEqual(["NoFalseFailure", "NoReissue"]);
}, 300_000);

test("bridge control: an empty trace is INCONCLUSIVE, never a pass", async () => {
  const v = await checkTrace({ module: "SignIn", records: [], constants: { ObsMaxLogins: 1, ObsMaxHosts: 1, ObsMaxLeases: 0, ObsBridge: false, ObsCheckFirst: true }, dir: join(artifacts, "bridge", "empty") });
  expect(v.verdict).toBe("INCONCLUSIVE");
});
