#!/usr/bin/env bun
// CLI entrypoint for the fx black-box network chaos sandbox.
import { listProfiles } from "./profiles";
import { runInteractive, runScenario } from "./runner";
import { listScenarios, loadScenarioFile, resolveScenario } from "./scenarios";
import type { SandboxMode, ScenarioReport } from "./types";

const USAGE = `Usage:
  bun tests/e2e/net-sandbox/cli.ts --list
  bun tests/e2e/net-sandbox/cli.ts --scenario <name> [options]
  bun tests/e2e/net-sandbox/cli.ts --scenario-file <path.json> [options]
  bun tests/e2e/net-sandbox/cli.ts --interactive [options] [-- <fx args>]

Options:
  --list                     List built-in link profiles and scenarios
  --scenario <name>          Run a built-in scenario
  --scenario-file <path>     Run a custom JSON scenario file
  --mode <mode>              fake-tls | fake-http | live (default: scenario default)
  --confirm-live             Required to allow egress in --mode live (billed calls)
  --profile <name>           Initial link profile (interactive mode or override)
  --seed <int>               Deterministic PRNG seed
  --time-scale <float>       Scale delays and timeline steps (default: 1)
  --bin <path>               Path to the fx binary (default: FX_BIN / zig-out/bin/fx)
  --prompt <text>            Override prompt text for ask scenarios
  --model <id>               Override model ID
  --control-port <port>      Start local HTTP control API (0 = ephemeral)
  --out <dir>                Write report.json, events.jsonl, and trace artifacts
  --json                     Print full JSON report to stdout
  --interactive              Launch fx interactively through the chaos proxy
  --use-current-home         Keep current HOME/keychain in interactive live mode
  --verbose                  Stream live sandbox events to stderr
  -h, --help                 Show this help
`;

function printSummary(r: ScenarioReport): void {
  const status = r.pass ? "PASS" : "FAIL";
  console.log(`${status}  ${r.scenario}  mode=${r.mode}  seed=${r.seed}  elapsed=${r.elapsedMs}ms  exit=${r.exitCode}`);
  console.log(`      binary=${r.binary}  sha256=${r.sha256.slice(0, 12)}`);
  console.log(
    `      conns=${r.stats.connectionsTotal}  reqs=${r.stats.upstreamRequests}  switches=${r.stats.phaseSwitches}  rst=${r.stats.rstSent}  stalls=${r.stats.connectStalls}  bytes=${r.stats.bytesUp}up/${r.stats.bytesDown}down`,
  );
  if (r.stats.rssStartKiB !== null && r.stats.rssPeakKiB !== null) {
    console.log(
      `      rss=${r.stats.rssStartKiB}->${r.stats.rssPeakKiB} KiB  vsz=${r.stats.vszStartKiB}->${r.stats.vszPeakKiB} KiB`,
    );
  }
  for (const c of r.checks) {
    console.log(`      [${c.pass ? "ok" : "FAIL"}] ${c.name}: ${c.detail}`);
  }
  if (r.artifactsDir) {
    console.log(`      artifacts=${r.artifactsDir}`);
  }
}

async function main(): Promise<void> {
  const rawArgs = process.argv.slice(2);
  const sep = rawArgs.indexOf("--");
  const args = sep >= 0 ? rawArgs.slice(0, sep) : rawArgs;
  const fxArgs = sep >= 0 ? rawArgs.slice(sep + 1) : [];

  let list = false;
  let scenarioName: string | undefined;
  let scenarioFile: string | undefined;
  let mode: SandboxMode | undefined;
  let confirmLive = false;
  let profile: string | undefined;
  let seed: number | undefined;
  let timeScale: number | undefined;
  let bin: string | undefined;
  let promptOverride: string | undefined;
  let modelOverride: string | undefined;
  let controlPort: number | undefined;
  let outDir: string | undefined;
  let asJson = false;
  let interactive = false;
  let useCurrentHome = false;
  let verbose = false;

  const take = (i: number, flag: string): string => {
    const val = args[i + 1];
    if (val === undefined) throw new Error(`Missing value for ${flag}`);
    return val;
  };

  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    if (a === "-h" || a === "--help") {
      console.log(USAGE);
      process.exit(0);
    } else if (a === "--list") list = true;
    else if (a === "--confirm-live") confirmLive = true;
    else if (a === "--json") asJson = true;
    else if (a === "--interactive" || a === "--tui") interactive = true;
    else if (a === "--use-current-home") useCurrentHome = true;
    else if (a === "--verbose") verbose = true;
    else if (a === "--scenario") scenarioName = take(i++, a);
    else if (a === "--scenario-file") scenarioFile = take(i++, a);
    else if (a === "--mode") {
      const m = take(i++, a);
      if (m !== "fake-tls" && m !== "fake-http" && m !== "live") {
        throw new Error(`Invalid --mode "${m}" (expected fake-tls, fake-http, or live)`);
      }
      mode = m;
    } else if (a === "--profile") profile = take(i++, a);
    else if (a === "--seed") seed = Number.parseInt(take(i++, a), 10);
    else if (a === "--time-scale") timeScale = Number.parseFloat(take(i++, a));
    else if (a === "--bin") bin = take(i++, a);
    else if (a === "--prompt") promptOverride = take(i++, a);
    else if (a === "--model") modelOverride = take(i++, a);
    else if (a === "--control-port") controlPort = Number.parseInt(take(i++, a), 10);
    else if (a === "--out") outDir = take(i++, a);
    else {
      throw new Error(`Unknown option: ${a}`);
    }
  }

  if (list) {
    if (asJson) {
      console.log(JSON.stringify({ profiles: listProfiles(), scenarios: listScenarios().map((s) => ({ name: s.name, defaultMode: s.defaultMode, tags: s.tags, description: s.description })) }, null, 2));
      return;
    }
    console.log("Link profiles:");
    for (const p of listProfiles()) {
      console.log(`  ${p.name.padEnd(22)} ${p.description ?? ""}`);
    }
    console.log("\nScenarios:");
    for (const s of listScenarios()) {
      console.log(`  ${s.name.padEnd(26)} [${s.defaultMode.padEnd(9)}] ${s.description}`);
    }
    return;
  }

  const scenario = scenarioFile
    ? loadScenarioFile(scenarioFile)
    : scenarioName
      ? resolveScenario(scenarioName)
      : undefined;

  if (interactive) {
    const code = await runInteractive({
      mode,
      confirmLive,
      profile,
      scenario,
      seed,
      timeScale,
      bin,
      controlPort,
      fxArgs,
      useCurrentHome,
    });
    process.exit(code);
  }

  if (!scenario) {
    console.error("Specify --list, --scenario <name>, --scenario-file <path>, or --interactive.\n");
    console.error(USAGE);
    process.exit(2);
  }
  if (profile) scenario.initialProfile = profile;

  const report = await runScenario(scenario, {
    mode,
    confirmLive,
    seed,
    timeScale,
    bin,
    outDir,
    controlPort,
    promptOverride,
    modelOverride,
    onEvent: verbose ? (ev) => console.error(`[+${ev.tMs}ms] ${ev.type} ${ev.detail ?? ev.profile ?? ""}`.trim()) : undefined,
  });

  if (asJson) {
    console.log(JSON.stringify(report, null, 2));
  } else {
    printSummary(report);
  }
  process.exit(report.pass ? 0 : 1);
}

main().catch((err) => {
  console.error(`net-sandbox error: ${(err as Error).message}`);
  process.exit(2);
});
