#!/usr/bin/env node
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const repoRoot = fileURLToPath(new URL("../..", import.meta.url));
const scripts = [
  "test-core-output.mjs",
  "test-core-output-pressure.mjs",
  "test-native-core-ready.mjs",
  "test-native-core-misuse.mjs",
  "test-native-core-workers.mjs",
  "test-native-core-worker-termination.mjs",
  "test-native-core-security.mjs",
  "test-native-core-exit-code.mjs",
  "test-native-core.mjs",
  "test-native-core-config-isolation.mjs",
  "test-native-core-kernel-boundaries.mjs",
  "test-native-core-env-growth.mjs",
  "test-native-core-env-isolation.mjs",
  "test-agent-request-context.mjs",
  "test-agent-transport-retry.mjs",
  "test-agent-codex.mjs",
  "test-subscription-refresh.mjs",
  "test-chatgpt-sign-in.mjs",
  "test-agent-grok.mjs",
  "test-agent-google.mjs",
  "test-agent-custom.mjs",
  "test-grok-sign-in.mjs",
  "test-native-core-stream.mjs",
  "test-native-core-http-cleanup.mjs",
  "test-native-core-fetch-failure.mjs",
  "test-native-core-take-fetch-props.mjs",
  "test-native-core-image-framing.mjs",
  "test-native-core-frame-depth.mjs",
  "test-native-core-blocked-tool-intent.mjs",
  "test-native-core-image-caps.mjs",
  "test-native-host-tool-frame-limit.mjs",
  "test-native-core-host-tools-bounds.mjs",
  "test-native-core-cancel-before-fetch.mjs",
  "test-native-core-cancel.mjs",
  "test-native-core-cancel-mark.mjs",
  "test-native-core-journal-delta-scale.mjs",
  "test-native-core-journal-reload.mjs",
  "test-native-core-resume-sourceref.mjs",
  "test-native-core-yield-crash-count.mjs",
  "test-native-core-fold-yield.mjs",
  "test-native-core-steer-barrier-withdraw.mjs",
  "test-native-core-nongateway-checkpoint.mjs",
  "test-native-core-resume-rerun-guards.mjs",
  "test-native-core-session-replace.mjs",
  "test-native-core-replay-depth.mjs",
  "test-native-host-tool-late-settle.mjs",
  "test-default-import.mjs",
  "test-list-models.mjs",
  "test-libfx-loader.mjs",
  "test-browser-import.mjs",
  "test-agent-bootstrap.mjs",
  "test-agent-step-limit.mjs",
  "test-agent-model-text.mjs",
  "test-agent-effort.mjs",
  "test-agent-fast.mjs",
  "test-agent-ultrafast-options.mjs",
  "test-agent-prompt-cache.mjs",
  "test-agent-summary-signed-replay.mjs",
  "test-agent-images.mjs",
  "test-agent-tool-start.mjs",
  "test-agent-reserved-tool-names.mjs",
  "test-agent-provider-tools.mjs",
  "test-agent-steering.mjs",
  "test-instruction-limits.mjs",
  "test-mcp-adapter-bounds.mjs",
];
for (const script of scripts) {
  const args = [fileURLToPath(new URL(script, import.meta.url))];
  if (script === "test-native-core-workers.mjs") args.unshift("--expose-gc");
  const result = spawnSync(process.execPath, args, {
    cwd: repoRoot,
    stdio: "inherit",
    timeout: 30_000,
  });
  if (result.error) throw result.error;
  if (result.status !== 0) process.exit(result.status ?? 1);
}
console.log("Node + N-API SDK lane passed");
