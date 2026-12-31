#!/usr/bin/env node
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const repoRoot = fileURLToPath(new URL("../..", import.meta.url));
const termScripts = [
  "test-xterm-adapter.mjs",
  "test-term-config-restore.mjs",
  "test-term-headless.mjs",
  "test-term-table-stream.mjs",
  "test-term-lifecycle.mjs",
  "test-term-compaction.mjs",
  "test-term-commit-order.mjs",
  "test-term-features.mjs",
  "test-term-history.mjs",
  "test-term-workspace.mjs",
  "test-term-agents-md.mjs",
  "test-term-usage.mjs",
  "test-term-launch-prompt.mjs",
];
const commands = [
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-wasm-jspi-tier-up.mjs", import.meta.url))]],
  [process.execPath, [fileURLToPath(new URL("test-core-output.mjs", import.meta.url))]],
  [process.execPath, [fileURLToPath(new URL("test-subscription-redaction.mjs", import.meta.url))]],
  [process.execPath, [fileURLToPath(new URL("test-mcp-adapter-bounds.mjs", import.meta.url))]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-core-output-pressure.mjs", import.meta.url)), "wasm"]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-native-core-input-control-lane.mjs", import.meta.url)), "wasm"]],
  [process.execPath, [fileURLToPath(new URL("test-wasm-memory.mjs", import.meta.url))]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-agent-bootstrap.mjs", import.meta.url)), "wasm"]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-agent-step-limit.mjs", import.meta.url)), "wasm"]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-agent-model-text.mjs", import.meta.url)), "wasm"]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-agent-effort.mjs", import.meta.url)), "wasm"]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-agent-fast.mjs", import.meta.url)), "wasm"]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-agent-ultrafast-options.mjs", import.meta.url)), "wasm"]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-agent-prompt-cache.mjs", import.meta.url)), "wasm"]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-agent-summary-signed-replay.mjs", import.meta.url)), "wasm"]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-agent-images.mjs", import.meta.url)), "wasm"]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-agent-tool-start.mjs", import.meta.url)), "wasm"]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-agent-reserved-tool-names.mjs", import.meta.url)), "wasm"]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-agent-provider-tools.mjs", import.meta.url)), "wasm"]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-agent-steering.mjs", import.meta.url)), "wasm"]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-wasm-steer-resume-ids.mjs", import.meta.url))]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-instruction-limits.mjs", import.meta.url)), "wasm"]],
  [process.execPath, ["--experimental-wasm-jspi", "--expose-gc", fileURLToPath(new URL("test-wasm-module-cache.mjs", import.meta.url))]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-agent-request-context.mjs", import.meta.url)), "wasm"]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-agent-transport-retry.mjs", import.meta.url)), "wasm"]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-agent-codex.mjs", import.meta.url)), "wasm"]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-subscription-refresh.mjs", import.meta.url)), "wasm"]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-agent-grok.mjs", import.meta.url)), "wasm"]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-agent-google.mjs", import.meta.url)), "wasm"]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-agent-custom.mjs", import.meta.url)), "wasm"]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-core.mjs", import.meta.url))]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-core-cancel.mjs", import.meta.url))]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-core-steer-id-turn-isolation.mjs", import.meta.url)), "wasm"]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-core-home-unavailable.mjs", import.meta.url))]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-core-session-store.mjs", import.meta.url))]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-core-session-store-env.mjs", import.meta.url))]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-core-session-store-speeds.mjs", import.meta.url))]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-core-backpressure-control.mjs", import.meta.url)), "wasm"]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-term.mjs", import.meta.url))]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-term-session-resume.mjs", import.meta.url))]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-term-reload-mid-turn.mjs", import.meta.url))]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-term-login.mjs", import.meta.url))]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-term-refused-turn.mjs", import.meta.url))]],
  [process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL("test-term-permission-prompt.mjs", import.meta.url))]],
];
if (process.versions.bun) {
  for (const script of termScripts) {
    commands.push([process.execPath, ["--experimental-wasm-jspi", fileURLToPath(new URL(`../node/${script}`, import.meta.url))]]);
  }
} else {
  commands.push(["npm", ["run", "--prefix", "sdk/node", "test:term"]]);
}

for (const [command, args] of commands) {
  const result = spawnSync(command, args, { cwd: repoRoot, stdio: "inherit" });
  if (result.error) throw result.error;
  if (result.status !== 0) process.exit(result.status ?? 1);
}
console.log(`${process.versions.bun ? "Bun" : "Node"} + WASM SDK lane passed`);
