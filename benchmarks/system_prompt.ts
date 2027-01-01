// Compare first-request bytes with the same fx binary and a local gateway. No live model or token estimate.
// bun benchmarks/system_prompt.ts --baseline path/to/old-prompt.md [--repeats 3]
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { parseArgs } from "node:util";
import { contentText } from "../tests/e2e/conditional-guidance-oracle";
import { FAKE_GATEWAY_MODEL, fakeGatewayFinalText, startFakeGateway } from "../tests/e2e/tmux-helpers";
import { cleanupIsolatedTestHome, createIsolatedTestHome, REPO_ROOT, runFx } from "../tests/evals/eval-helpers";

type Fixture = { name: string; git: boolean; files: Record<string, string> };
const code = { "src/math.ts": "export const add = (a: number, b: number) => a + b;\n" };
const rules = { "AGENTS.md": "Use the project formatter. Check any changed behavior.\n" };
export const CASES: Fixture[] = [
  { name: "blank", git: false, files: {} },
  { name: "code", git: true, files: code },
  { name: "rules", git: true, files: rules },
  { name: "code-and-rules", git: true, files: { ...code, ...rules } },
];

export function measureRequest(body: string) {
  const request = JSON.parse(body) as { prompt: { role: string; content: unknown }[]; tools?: unknown[] };
  const system = request.prompt.filter(m => m.role === "system").map(m => contentText(m.content));
  const base = system[0];
  if (!base) throw new Error("Missing base prompt");
  return {
    base_bytes: Buffer.byteLength(base),
    base_sha256: createHash("sha256").update(base).digest("hex"),
    system_bytes: system.reduce((sum, text) => sum + Buffer.byteLength(text), 0),
    request_bytes: Buffer.byteLength(body),
    messages: request.prompt.length,
    tools: request.tools?.length ?? 0,
  };
}

async function runOnce(root: string, fixture: Fixture, override?: string) {
  const home = join(root, "home");
  const cwd = join(root, fixture.name);
  for (const dir of [home, cwd]) {
    rmSync(dir, { recursive: true, force: true });
    mkdirSync(dir);
  }
  for (const [path, text] of Object.entries(fixture.files)) {
    mkdirSync(dirname(join(cwd, path)), { recursive: true });
    writeFileSync(join(cwd, path), text);
  }
  if (fixture.git) execFileSync("git", ["init", "-q"], { cwd });
  const gateway = startFakeGateway([fakeGatewayFinalText("bench-reply")]);
  try {
    const args = ["ask", "--no-save", "--json", ...(override === undefined ? [] : ["--system", override]), "Reply with one word."];
    const result = await runFx(args, { cwd, env: {
      HOME: home, AI_GATEWAY_API_KEY: "fake-prompt-bench", VERCEL_OIDC_TOKEN: undefined, VERCEL_TOKEN: undefined,
      FX_MODEL: FAKE_GATEWAY_MODEL, FX_DISABLE_KEYCHAIN: "1", FX_AUTO_UPGRADE: "0",
      FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    } });
    if (result.timedOut || result.code !== 0 || JSON.parse(result.stdout).output.trim() !== "bench-reply" || gateway.requests.length !== 1) {
      throw new Error(`Expected one successful request in ${fixture.name}, got ${gateway.requests.length}, exit ${result.code}`);
    }
    const body = gateway.requests[0]!.body;
    if (body.includes(rules["AGENTS.md"].trim()) !== ("AGENTS.md" in fixture.files)) {
      throw new Error(`Unexpected project rules in ${fixture.name}`);
    }
    return measureRequest(body);
  } finally {
    gateway.stop();
  }
}

if (import.meta.main) {
  const { values } = parseArgs({ options: { baseline: { type: "string" }, repeats: { type: "string", default: "3" } } });
  const repeats = Number(values.repeats);
  if (!values.baseline || !Number.isSafeInteger(repeats) || repeats < 1) {
    throw new Error("Usage: bun benchmarks/system_prompt.ts --baseline <old-prompt.md> [--repeats 3]");
  }
  const baseline = readFileSync(values.baseline, "utf8");
  const candidate = readFileSync(join(REPO_ROOT, "src/builtins/system_prompt.md"), "utf8");
  if (!baseline.trim()) throw new Error("Empty baseline");
  const root = realpathSync(createIsolatedTestHome());
  try {
    for (const fixture of CASES) {
      type Measurement = ReturnType<typeof measureRequest>;
      const runs: { before: Measurement; after: Measurement; request_bytes_saved: number }[] = [];
      const run = async (variant: "baseline" | "default") => {
        const override = variant === "baseline" ? baseline : undefined;
        const measured = await runOnce(root, fixture, override);
        const expected = createHash("sha256").update(override ?? candidate).digest("hex");
        if (measured.base_sha256 !== expected) throw new Error(`Wrong base prompt in ${fixture.name}. Rebuild fx.`);
        return measured;
      };
      for (let i = 0; i < repeats; i++) {
        const baselineFirst = i % 2 === 0;
        const first = await run(baselineFirst ? "baseline" : "default");
        const second = await run(baselineFirst ? "default" : "baseline");
        const before = baselineFirst ? first : second;
        const after = baselineFirst ? second : first;
        runs.push({ before, after, request_bytes_saved: before.request_bytes - after.request_bytes });
      }
      const stable = runs.every(run => JSON.stringify(run) === JSON.stringify(runs[0]));
      console.log(JSON.stringify({ fixture: fixture.name, repeats, stable, samples: stable ? runs.slice(0, 1) : runs }));
    }
  } finally {
    cleanupIsolatedTestHome(root);
  }
}
