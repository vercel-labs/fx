import { copyFileSync } from "node:fs";
import { join } from "node:path";
import { REPO_ROOT } from "../../../tests/evals/eval-helpers";
import {
  fakeGatewayFinalText,
  fakeGatewaySse,
  fakeGatewayToolCall,
  startDynamicFakeGateway,
} from "../../../tests/e2e/tmux-helpers";
import { assert, assertEqual, assertIncludes, runFxWorkload, runWorkload, workloadEnv } from "./lib/harness";

const ULTRA_MODEL = "openai/gpt-6-astra";
const VISION_MODEL = "google/gemini-2.5-flash";

function ultraCatalogModel() {
  return {
    id: ULTRA_MODEL,
    type: "language",
    owned_by: "openai",
    tags: ["tool-use", "reasoning"],
    context_window: 128_000,
    max_tokens: 8_192,
    pricing: {
      input: "0.000001",
      output: "0.000002",
      input_cache_read: "0.000001",
      service_tiers: {
        ultrafast: {
          input: "0.00006",
          output: "0.0003",
          input_cache_read: "0.000006",
        },
      },
    },
  };
}

function visionCatalogModel() {
  return {
    id: VISION_MODEL,
    type: "language",
    tags: ["tool-use", "vision"],
    context_window: 128_000,
    max_tokens: 8_192,
  };
}

await runWorkload("gateway-errors-vision", async (ctx) => {
  const root = ctx.createRoot("gateway-errors-vision");
  const logoDest = join(root.workspace, "logo.png");
  copyFileSync(join(REPO_ROOT, "tests/e2e/fixtures/placeholder-logo.png"), logoDest);

  let mode: "retry429" | "fatal500" | "ultrafast" | "vision" = "retry429";
  let retryAttempt = 0;
  let visionAttempt = 0;
  let sawUltrafastTier = false;
  let sawImagePart = false;

  const gateway = ctx.trackGateway(
    "gateway",
    startDynamicFakeGateway(
      (body) => {
        if (mode === "retry429") {
          retryAttempt += 1;
          if (retryAttempt === 1) {
            return new Response(JSON.stringify({ error: { message: "synthetic rate limit" } }), {
              status: 429,
              headers: { "content-type": "application/json", "retry-after": "0" },
            });
          }
          return fakeGatewayFinalText("RECOVERED_FROM_429_OK");
        }
        if (mode === "fatal500") {
          return new Response(JSON.stringify({ error: { message: "synthetic upstream bad request" } }), {
            status: 400,
            headers: { "content-type": "application/json" },
          });
        }
        if (mode === "ultrafast") {
          if (body.includes('"ultrafast"') || body.includes('"serviceTier"')) {
            sawUltrafastTier = true;
          }
          return fakeGatewaySse([
            { type: "text-delta", id: "u1", delta: "ULTRAFAST_ROUTE_OK" },
            {
              type: "finish",
              finishReason: { unified: "stop", raw: "stop" },
              providerMetadata: { openai: { serviceTier: "ultrafast" } },
              usage: { inputTokens: { total: 10 }, outputTokens: { total: 5 } },
            },
          ]);
        }
        visionAttempt += 1;
        if (visionAttempt === 1) {
          return fakeGatewayToolCall("read_logo", "read_file", { path: logoDest });
        }
        if (body.includes("data:image/png") || body.includes("iVBORw0")) {
          sawImagePart = true;
        }
        return fakeGatewayFinalText("VISION_ATTACHMENT_OK");
      },
      { models: [ultraCatalogModel(), visionCatalogModel()] },
    ),
  );

  // 1. Cold retry path: HTTP 429 with Retry-After: 0 recovers and completes.
  const retryRes = await runFxWorkload(
    ctx.bin,
    ["ask", "--json", "--auto", "Exercise HTTP 429 retry recovery."],
    { cwd: root.workspace, env: workloadEnv(root.home, gateway, { FX_MODEL: VISION_MODEL }), timeoutMs: 30_000 },
  );
  assertEqual(retryRes.code, 0, `retry429 exit (stderr: ${retryRes.stderr})`);
  assertIncludes(retryRes.stdout, "RECOVERED_FROM_429_OK", "retry429 output");
  assert(retryAttempt >= 2, "expected at least 2 attempts for 429 retry");

  // 2. Cold fatal HTTP 400 error path (exercises error formatting & cold rodata).
  mode = "fatal500";
  const errRes = await runFxWorkload(
    ctx.bin,
    ["ask", "--json", "--no-save", "--auto", "Exercise fatal HTTP 400 error path."],
    { cwd: root.workspace, env: workloadEnv(root.home, gateway, { FX_MODEL: VISION_MODEL }), timeoutMs: 30_000 },
  );
  assert(errRes.code !== 0, "HTTP 400 error exits non-zero");

  // 3. Ultrafast routing flag.
  mode = "ultrafast";
  const ultraRes = await runFxWorkload(
    ctx.bin,
    ["ask", "--json", "--auto", "--ultrafast", "Exercise ultrafast request routing."],
    { cwd: root.workspace, env: workloadEnv(root.home, gateway, { FX_MODEL: ULTRA_MODEL }), timeoutMs: 30_000 },
  );
  assertEqual(ultraRes.code, 0, `ultrafast exit (stderr: ${ultraRes.stderr})`);
  assertIncludes(ultraRes.stdout, "ULTRAFAST_ROUTE_OK", "ultrafast output");
  assert(sawUltrafastTier, "gateway request included ultrafast tier");

  // 4. Vision image attachment encoding (read_file on a PNG image).
  mode = "vision";
  const visionRes = await runFxWorkload(
    ctx.bin,
    ["ask", "--json", "--auto", `Inspect ${logoDest} and report status.`],
    { cwd: root.workspace, env: workloadEnv(root.home, gateway, { FX_MODEL: VISION_MODEL }), timeoutMs: 30_000 },
  );
  assertEqual(visionRes.code, 0, `vision exit (stderr: ${visionRes.stderr})`);
  assertIncludes(visionRes.stdout, "VISION_ATTACHMENT_OK", "vision output");
  assert(sawImagePart, "vision request included PNG image attachment data");
});
