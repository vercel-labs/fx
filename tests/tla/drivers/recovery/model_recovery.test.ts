// Replay the gateway calls of one terminal turn through ModelRecovery.tla.
import { expect, test } from "bun:test";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { createIsolatedTestHome, cleanupIsolatedTestHome } from "../../../evals/eval-helpers";
import { bearer, FX_LOGIN_TEAM_ID, startFakeIssuer, writeFxLogin } from "../../../e2e/fx-login-fakes";
import { artifacts, binary, shellQuote, targetHelpers } from "../lib/context";
import { runTlc, TLA_ROOT, writeJson } from "../lib/tlc";

const helpers = await targetHelpers();
const [alpha, beta, gamma] = ["openai/gpt-5", "openai/gpt-5-mini", "anthropic/claude-haiku-4.5"] as const;
const models = [alpha, beta, gamma];
const timeout = 15_000;
const login = "model-recovery-fixture";
const tag = (model: string) => `m${models.indexOf(model) + 1}`;

type Observation =
  | { op: "send"; model: string; users: number; step: number; toolRuns: number; team: string; account: string }
  | { op: "pick"; model: string }
  | { op: "ok" | "tool_call" | "model_not_found" | "rejected" | "wait_holds" | "cancel" };

async function checkTrace(dir: string, role: string, log: Observation[]) {
  writeJson(join(dir, "observations.json"), log);
  const rows = log.map((event) => {
    const fields = Object.entries(event).map(([key, value]) => `${key} |-> ${JSON.stringify(value)}`);
    return `[${fields.join(", ")}]`;
  });
  writeFileSync(join(dir, "ModelRecoveryObserved.tla"), `---- MODULE ModelRecoveryObserved ----
Role == "${role}"
Observed == <<${rows.join(",\n")}>>
====\n`);
  writeFileSync(join(dir, "trace.cfg"), `SPECIFICATION TraceSpec
CONSTANTS Bug = "none" MaxWaitGen = 3 MaxSends = 4
CHECK_DEADLOCK FALSE
INVARIANTS AllSafety NotAllMatched\n`);
  const tlc = await runTlc(dir, "ModelRecoveryTrace", "trace.cfg",
    ["ModelRecovery.tla", "ModelRecoveryTrace.tla"], join(TLA_ROOT, "recovery"));
  expect(tlc.violated, `See ${join(dir, "tlc.log")}`).toBe("NotAllMatched");
}

const cases = [
  { name: "typed", title: "a typed model continues the missing model's request", expected: [alpha, beta] },
  { name: "picker", title: "a second rejection waits for a second pick", expected: [alpha, beta, gamma] },
  { name: "tool", title: "a later instance continues after a tool without repeating it", expected: [alpha, alpha, beta] },
  { name: "ordinary", title: "a model change leaves an ordinary refusal waiting", expected: [alpha] },
  { name: "held", title: "a choice that waits on the catalog continues its own request", expected: [alpha, beta] },
  { name: "early", title: "a choice before the turn cannot answer a later rejection", expected: [alpha, beta] },
  { name: "retry", title: "a choice held across Enter cannot answer a second rejection", expected: [alpha, alpha, beta] },
];

for (const { name, title, expected } of cases) {
  test.skipIf(!helpers.tmuxAvailable())(title, async () => {
    const role = name === "tool" ? "instance" : "root";
    const dir = join(artifacts, name);
    const workspace = join(dir, "workspace");
    mkdirSync(workspace, { recursive: true });
    const ticks = join(workspace, "ticks.log");
    const toolRuns = () => existsSync(ticks) ? readFileSync(ticks, "utf8").trim().split("\n").length : 0;
    const home = createIsolatedTestHome();
    const issuer = startFakeIssuer();
    const log: Observation[] = [];
    const seen: string[] = [];
    const marker = `RECOVERY_${name.toUpperCase()}_PROMPT`;
    const reply = `RECOVERY_${name.toUpperCase()}_DONE`;
    const delay = ["held", "early", "retry"].includes(name);
    const catalog = Promise.withResolvers<void>();
    if (!delay) catalog.resolve();
    const gateway = helpers.startDynamicFakeGateway((body: string): Response => {
      const { headers } = gateway.requests.at(-1)!;
      const model = headers.get("ai-language-model-id") ?? "";
      seen.push(model);
      const prompt: {role: string; content: unknown}[] = JSON.parse(body).prompt;
      const users = prompt.filter(m => m.role === "user");
      const afterTool = prompt.some(m => m.role === "tool" && JSON.stringify(m.content).includes("tick_once"));
      log.push({
        op: "send", model: tag(model), users: users.length, step: afterTool ? 2 : 1, toolRuns: toolRuns(),
        account: bearer(headers) === login ? "X" : "other",
        team: headers.get("x-vercel-ai-gateway-team") === FX_LOGIN_TEAM_ID ? "A" : "other",
      });
      if (!JSON.stringify(users).includes(marker)) return helpers.fakeGatewayFinalText("Unexpected prompt");
      if (name === "ordinary") {
        log.push({ op: "rejected" });
        return Response.json({ error: { message: "unsupported parameter" } }, { status: 400 });
      }
      if (name === "tool" && !afterTool && seen.length === 1) {
        log.push({ op: "tool_call" });
        return helpers.fakeGatewayToolCall("tick_once", "shell", { action: "run", command: "printf '1\\n' >> ticks.log" });
      }
      if (model === alpha || (name === "picker" && model === beta)) {
        log.push({ op: "model_not_found" });
        return Response.json({ error: { message: `Model '${model}' not found (call ${seen.length})`, code: "model_not_found" } }, { status: 404 });
      }
      log.push({ op: "ok" });
      return helpers.fakeGatewayFinalText(reply);
    }, { models: async () => {
      await catalog.promise;
      return models.map(id => ({ id, type: "language", tags: ["tool-use"] }));
    } });
    let session: Awaited<ReturnType<typeof helpers.TmuxSession.create>> | undefined;
    try {
      writeFxLogin(home, issuer.issuerUrl, login);
      session = await helpers.TmuxSession.create({
        cmd: `${shellQuote(binary)} --model ${alpha}${role === "instance" ? " --instances 2" : ""}`,
        cwd: workspace, isolated: true, width: 120, height: 40, stderrPath: join(dir, "stderr.log"),
        env: {
          HOME: home, FX_MODEL: undefined, FX_SOUND: "0", FX_AUTO_UPGRADE: "0", FX_DISABLE_KEYCHAIN: "1",
          FX_TEST_SKIP_ONBOARDING: "1", FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl, FX_OAUTH_CLIENT_ID: "test-client", FX_PERMISSION_MODE: "full-access",
        },
      });
      await session.waitForComposer(timeout);
      if (role === "instance") {
        await session.sendKeys("C-x");
        await session.waitForText("enter switch", timeout);
        await session.sendKeys("Down");
        await session.sendKeys("Enter");
        await session.waitForPane((p: string) => p.includes("fx 2/2") && !p.includes("enter switch"), timeout);
      }
      const pane = session;
      const requestBeta = async () => {
        log.push({ op: "pick", model: tag(beta) });
        await pane.sendText(`/model ${beta}`);
        await pane.waitForText("Loading the model list to find", timeout);
      };
      if (name === "early") await requestBeta();
      await session.sendText(marker);
      await session.waitForText("The provider rejected this request", timeout);
      expect(toolRuns()).toBe(role === "instance" ? 1 : 0);
      if (delay) {
        if (name !== "early") await requestBeta();
        if (name === "retry") {
          await session.waitForComposer(timeout);
          await session.sendKeys("Enter");
          await session.waitForText(`Model '${alpha}' not found (call 2)`, timeout);
        }
        catalog.resolve();
        if (name !== "held") {
          await session.waitForPane((s: string) => s.includes(`Next turn will use ${beta}`) || s.includes("Model not changed:"), timeout);
          expect(seen).toEqual(expected.slice(0, -1));
          log.push({ op: "wait_holds" });
        }
      }
      if (name === "picker") {
        await session.sendText("/model");
        await session.waitForText(beta, timeout);
        await session.sendLiteral("gpt-5-mini");
        await session.waitForPane((p: string) => p.includes(beta) && !p.includes(gamma), timeout);
        log.push({ op: "pick", model: tag(beta) });
        await session.sendKeys("Enter");
        await session.waitForAllText([`Model '${beta}' not found`, "The provider rejected this request"], timeout);
        expect(seen).toEqual([alpha, beta]);
      }
      const selected = name === "picker" ? gamma : beta;
      if (name !== "held") {
        log.push({ op: "pick", model: tag(selected) });
        await session.sendText(`/model ${selected}`);
      }
      if (name === "ordinary") {
        await session.waitForAllText([`Next turn will use ${beta}`, "The provider rejected this request"], timeout);
        log.push({ op: "wait_holds" });
        await session.sendKeys("Escape");
        await session.waitForText("Cancelled", timeout);
        log.push({ op: "cancel" });
      } else {
        await session.waitForReplyAndTurnEnd(reply, timeout);
      }
      expect(seen).toEqual(expected);
      expect(toolRuns()).toBe(role === "instance" ? 1 : 0);
      await checkTrace(dir, role, log);
    } finally {
      catalog.resolve();
      await session?.kill();
      gateway.stop();
      issuer.stop();
      cleanupIsolatedTestHome(home);
    }
  }, 90_000);
}
