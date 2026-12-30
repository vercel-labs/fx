import { chmodSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { completion, createConfiguredProviderFixture } from "../../../tests/e2e/fixtures/chat-completions";
import { fakeGatewayFinalText, startFakeGateway } from "../../../tests/e2e/tmux-helpers";
import { assert, assertEqual, assertIncludes, runFxWorkload, runWorkload, workloadEnv } from "./lib/harness";

await runWorkload("auth-providers", async (ctx) => {
  // 1. Configured OpenAI-compatible provider with bearer token file + model discovery.
  const configured = createConfiguredProviderFixture(
    () => completion("CONFIGURED_PROVIDER_OK"),
    {
      "/v1/models": () => Response.json({ data: [{ id: "pgso-local-model" }] }),
    },
  );
  ctx.defer("close(configured)", () => configured.close());

  const tokenPath = join(configured.home, ".fx", "provider.key");
  writeFileSync(tokenPath, "pgso-bearer-token-0123456789", { mode: 0o600 });
  chmodSync(tokenPath, 0o600);
  Object.assign(configured.settings.providers.local, {
    auth: { type: "bearer", file: "provider.key" },
    fetch_models: true,
  });
  configured.save();

  const modelsRes = await runFxWorkload(ctx.bin, ["models", "--json"], {
    cwd: configured.workspace,
    env: configured.env,
    timeoutMs: 30_000,
  });
  assertEqual(modelsRes.code, 0, `configured models --json exit (stderr: ${modelsRes.stderr})`);
  assertIncludes(modelsRes.stdout, "pgso-local-model", "discovered configured model");

  const askConfigured = await runFxWorkload(
    ctx.bin,
    ["ask", "--json", "--auto", "Confirm configured provider route."],
    {
      cwd: configured.workspace,
      env: configured.env,
      timeoutMs: 30_000,
    },
  );
  assertEqual(askConfigured.code, 0, `configured ask exit (stderr: ${askConfigured.stderr})`);
  assertIncludes(askConfigured.stdout, "CONFIGURED_PROVIDER_OK", "configured provider reply");

  // 2. Cold permission error path: world-readable bearer key file refused without calling server.
  const beforeCount = configured.requests.length;
  chmodSync(tokenPath, 0o644);
  const refused = await runFxWorkload(ctx.bin, ["ask", "Should refuse world-readable token."], {
    cwd: configured.workspace,
    env: configured.env,
    timeoutMs: 20_000,
  });
  assertEqual(refused.code, 1, "world-readable token exits 1");
  assertIncludes(refused.stderr, "chmod 600", "world-readable token guidance");
  assertEqual(configured.requests.length, beforeCount, "refused request sent no HTTP traffic");

  // 3. Gateway endpoint override with custom base URL + fake gateway.
  const root = ctx.createRoot("auth-gateway-override");
  const gateway = ctx.trackGateway(
    "gateway",
    startFakeGateway([fakeGatewayFinalText("GATEWAY_OVERRIDE_OK")]),
  );
  const gwEnv = workloadEnv(root.home, gateway);
  const gwRes = await runFxWorkload(
    ctx.bin,
    ["ask", "--json", "--auto", "Confirm gateway endpoint override."],
    {
      cwd: root.workspace,
      env: gwEnv,
      timeoutMs: 30_000,
    },
  );
  assertEqual(gwRes.code, 0, `gateway override ask exit (stderr: ${gwRes.stderr})`);
  assertIncludes(gwRes.stdout, "GATEWAY_OVERRIDE_OK", "gateway override reply");
  assert(gateway.requests.length >= 1, "gateway received request");
});
