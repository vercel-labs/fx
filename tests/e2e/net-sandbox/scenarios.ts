// Built-in deterministic and live-ready network chaos scenarios.
// Every scenario is plain JSON-compatible data matching `Scenario` in types.ts.
import { readFileSync } from "node:fs";
import type { SandboxMode, Scenario } from "./types";

const VALID_SANDBOX_MODES = new Set<string>(["fake-tls", "fake-http", "live"]);

/** Validate a runtime sandbox mode string against the exact allowlist. */
export function parseSandboxMode(value: unknown, label = "mode"): SandboxMode {
  if (typeof value === "string" && VALID_SANDBOX_MODES.has(value)) {
    return value as SandboxMode;
  }
  throw new Error(`Invalid ${label} ${JSON.stringify(value)} (expected fake-tls, fake-http, or live).`);
}

export const SCENARIOS: Record<string, Scenario> = {
  "wifi-baseline": {
    name: "wifi-baseline",
    description: "Healthy Wi-Fi control over real TLS 1.3 + CONNECT proxy (zero retries).",
    tags: ["baseline", "ci", "tls"],
    defaultMode: "fake-tls",
    initialProfile: "wifi-good",
    seed: 101,
    client: {
      kind: "ask",
      prompt: "Reply with WIFI_BASELINE_OK.",
      timeoutMs: 20_000,
    },
    upstream: {
      replyText: "WIFI_BASELINE_OK",
      responses: [{ status: 200, text: "WIFI_BASELINE_OK", xVercelId: "iad1::sandbox-wifi-1" }],
    },
    expect: {
      exitCode: 0,
      stdoutContains: ["WIFI_BASELINE_OK"],
      minUpstreamRequests: 1,
      maxUpstreamRequests: 1,
      maxElapsedMs: 12_000,
    },
  },

  "stalled-tls-open-race": {
    name: "stalled-tls-open-race",
    description: "First CONNECT/TLS open stalls silently for 10 s; second opens cleanly and open_race wins fast.",
    tags: ["open-race", "ci", "tls"],
    defaultMode: "fake-tls",
    initialProfile: "wifi-good",
    seed: 102,
    client: {
      kind: "ask",
      prompt: "Reply with RACE_WON_OK.",
      timeoutMs: 20_000,
    },
    upstream: {
      replyText: "RACE_WON_OK",
    },
    // In fake-tls mode, fx opens up to 3 concurrent connections at startup
    // (`/credits`, `/models`, and model POST attempt 1). Stalling all three
    // guarantees the first model open is stalled regardless of startup order,
    // so open_race must launch conn 4 at ~2 s and win fast.
    faults: [
      {
        id: "stall-initial-connects",
        match: { connRange: [1, 3] },
        action: "stall-open",
        durationMs: 12_000,
        once: false,
      },
    ],
    expect: {
      exitCode: 0,
      stdoutContains: ["RACE_WON_OK"],
      minConnections: 4,
      minConnectStalls: 3,
      minElapsedMs: 1_800,
      maxElapsedMs: 10_000,
    },
  },

  "proxy-auth-407-fast-abort": {
    name: "proxy-auth-407-fast-abort",
    description: "Initial CONNECTs (incl. chat attempt 1) stall while chat attempt 2 returns HTTP 407; open_race aborts promptly without launching attempt 3.",
    tags: ["open-race", "proxy", "ci", "tls"],
    defaultMode: "fake-tls",
    initialProfile: "wifi-good",
    seed: 103,
    client: {
      kind: "ask",
      prompt: "Trigger proxy 407.",
      timeoutMs: 15_000,
    },
    upstream: {
      replyText: "SHOULD_NOT_REACH",
    },
    faults: [
      {
        id: "stall-initial-connects",
        match: { connRange: [1, 3] },
        action: "stall-open",
        durationMs: 15_000,
        once: false,
      },
      {
        id: "reject-chat-attempt-2-407",
        match: { connIndex: 4 },
        action: "reject-connect",
        status: 407,
        once: true,
      },
    ],
    expect: {
      expectNonZeroExit: true,
      minConnections: 4,
      maxConnections: 4,
      minConnectStalls: 3,
      minElapsedMs: 1_800,
      maxElapsedMs: 9_000,
    },
  },

  "wifi-to-lte-handoff": {
    name: "wifi-to-lte-handoff",
    description: "Active SSE stream on Wi-Fi gets severed via RST during handoff to LTE; fx recovers cleanly on LTE.",
    tags: ["handoff", "wifi", "lte", "ci"],
    defaultMode: "fake-http",
    initialProfile: "wifi-good",
    seed: 104,
    client: {
      kind: "ask",
      prompt: "Stream through handoff.",
      timeoutMs: 25_000,
    },
    upstream: {
      responses: [
        {
          status: 200,
          text: "FIRST_PARTIAL_BEFORE_HANDOFF",
          delayHeadersMs: 600,
          chunkSize: 16,
          chunkDelayMs: 80,
          keepAlive: false,
        },
        {
          status: 200,
          text: "LTE_RECOVERED_OK",
        },
      ],
    },
    timeline: [
      {
        atMs: 350,
        action: "switch",
        profile: "lte-good",
        onExisting: "rst",
      },
    ],
    expect: {
      exitCode: 0,
      stdoutContains: ["LTE_RECOVERED_OK"],
      minConnections: 2,
      minPhaseSwitches: 1,
      minRstSent: 1,
      maxElapsedMs: 15_000,
    },
  },

  "starlink-obstruction": {
    name: "starlink-obstruction",
    description: "Obstructed Starlink link with a timed 1.5 s obstruction blackhole and mid-stream cutoff recovers cleanly.",
    tags: ["starlink", "obstruction", "ci"],
    defaultMode: "fake-http",
    initialProfile: "starlink-clear",
    seed: 105,
    client: {
      kind: "ask",
      prompt: "Reply after obstruction.",
      timeoutMs: 30_000,
    },
    upstream: {
      responses: [
        {
          status: 200,
          text: "STARLINK_PARTIAL_DROPPED",
          chunkSize: 20,
          chunkDelayMs: 40,
          dropAfterBytes: 120,
          dropHow: "rst",
          keepAlive: false,
        },
        {
          status: 200,
          text: "STARLINK_RECOVERED_OK",
        },
      ],
    },
    timeline: [
      { atMs: 150, action: "switch", profile: "starlink-obstructed", onExisting: "keep" },
      { atMs: 400, action: "blackhole-all", durationMs: 1_200 },
      { atMs: 1_900, action: "switch", profile: "starlink-clear", onExisting: "rst" },
    ],
    expect: {
      exitCode: 0,
      stdoutContains: ["STARLINK_RECOVERED_OK"],
      minPhaseSwitches: 2,
      minUpstreamRequests: 2,
      maxElapsedMs: 20_000,
    },
  },

  "mid-upload-cutoff": {
    name: "mid-upload-cutoff",
    description: "200 KB prompt uploaded over weak LTE is hard-reset mid-upload twice before succeeding on attempt 3 with bounded memory.",
    tags: ["upload", "lte", "cutoff", "memory", "ci"],
    defaultMode: "fake-http",
    initialProfile: "lte-poor",
    seed: 106,
    client: {
      kind: "ask",
      prompt: "Confirm large upload received.",
      promptPaddingBytes: 200_000,
      timeoutMs: 40_000,
    },
    upstream: {
      replyText: "UPLOAD_RECOVERED_OK",
    },
    faults: [
      {
        id: "rst-upload-1",
        match: { connIndex: 1, direction: "up", afterBytes: 32_000 },
        action: "rst",
        once: true,
      },
      {
        id: "rst-upload-2",
        match: { connIndex: 2, direction: "up", afterBytes: 48_000 },
        action: "rst",
        once: true,
      },
    ],
    expect: {
      exitCode: 0,
      stdoutContains: ["UPLOAD_RECOVERED_OK"],
      minConnections: 3,
      minRstSent: 2,
      maxElapsedMs: 30_000,
    },
  },

  "extreme-flapping": {
    name: "extreme-flapping",
    description: "Rapid offline-refused -> 503 -> RST -> offline-refused -> wifi-good storm recovers without crashing or spinning.",
    tags: ["flapping", "offline", "backoff", "ci"],
    defaultMode: "fake-http",
    initialProfile: "offline-refused",
    seed: 107,
    client: {
      kind: "ask",
      prompt: "Survive flapping.",
      timeoutMs: 35_000,
    },
    upstream: {
      responses: [
        { status: 503, rawBody: "{\"error\":{\"message\":\"upstream busy\"}}", keepAlive: false },
        { status: 200, text: "FLAP_PARTIAL", dropAfterBytes: 60, dropHow: "rst", keepAlive: false },
        { status: 200, text: "FLAP_RECOVERED_OK" },
      ],
    },
    timeline: [
      { atMs: 1_400, action: "switch", profile: "wifi-good", onExisting: "keep" },
      { atMs: 4_200, action: "switch", profile: "offline-refused", onExisting: "rst" },
      { atMs: 6_200, action: "switch", profile: "wifi-good", onExisting: "keep" },
    ],
    expect: {
      exitCode: 0,
      stdoutContains: ["FLAP_RECOVERED_OK"],
      minPhaseSwitches: 3,
      minConnections: 4,
      maxElapsedMs: 30_000,
    },
  },

  "sleep-wake-recovery": {
    name: "sleep-wake-recovery",
    description: "Process is paused via SIGSTOP for 2.5 s during a 4 s Retry-After wait; .boot clock counts suspended time.",
    tags: ["sleep", "clock", "ci"],
    defaultMode: "fake-http",
    initialProfile: "wifi-good",
    seed: 108,
    client: {
      kind: "ask",
      prompt: "Wake after sleep.",
      timeoutMs: 25_000,
    },
    upstream: {
      responses: [
        { status: 429, retryAfter: "4", rawBody: "{\"error\":{\"message\":\"slow down\"}}", keepAlive: false },
        { status: 200, text: "WOKE_UP_OK" },
      ],
    },
    timeline: [
      { atMs: 600, action: "sleep-fx", durationMs: 2_500 },
    ],
    expect: {
      exitCode: 0,
      stdoutContains: ["WOKE_UP_OK"],
      minUpstreamRequests: 2,
      minElapsedMs: 3_500,
      maxElapsedMs: 6_800,
    },
  },

  "drain-and-pool-poison": {
    name: "drain-and-pool-poison",
    description: "Idle keep-alive socket is poisoned with unsolicited garbage between TUI turns; Turn 2 recovers on a fresh socket.",
    tags: ["pool", "tui", "ci"],
    defaultMode: "fake-http",
    initialProfile: "wifi-good",
    seed: 109,
    client: {
      kind: "tui",
      captureTrace: true,
      timeoutMs: 30_000,
      prompts: [
        { send: "first turn", waitFor: "TURN_ONE_OK", timeoutMs: 12_000 },
        { send: "second turn", waitFor: "TURN_TWO_OK", timeoutMs: 12_000 },
      ],
    },
    upstream: {
      responses: [
        {
          status: 200,
          text: "TURN_ONE_OK",
          keepAlive: true,
          poisonIdleAfterMs: 150,
          poisonPayload: "GARBAGE\r\n",
          xVercelId: "iad1::sandbox-pool-1",
        },
        {
          status: 200,
          text: "TURN_TWO_OK",
          keepAlive: true,
          xVercelId: "iad1::sandbox-pool-2",
        },
      ],
    },
    expect: {
      exitCode: 0,
      paneContains: ["TURN_ONE_OK", "TURN_TWO_OK"],
      minConnections: 2,
      minUpstreamRequests: 2,
      minTraceNetworkCalls: 2,
      minTraceNetSteps: 2,
      maxElapsedMs: 25_000,
    },
  },

  "mobile-commute-handoff": {
    name: "mobile-commute-handoff",
    description: "Full multi-link commute over real TLS 1.3 + CONNECT: Wi-Fi -> brief sleep + RST -> offline -> stalled open -> LTE -> Starlink -> tool call -> finish.",
    tags: ["commute", "tls", "handoff", "starlink", "lte", "wifi", "ci"],
    defaultMode: "fake-tls",
    initialProfile: "wifi-weak",
    seed: 110,
    client: {
      kind: "ask",
      prompt: "Read note.txt and report COMMUTE_DONE_OK.",
      yolo: true,
      timeoutMs: 40_000,
      workspaceFiles: {
        "note.txt": "commute payload verified\n",
      },
    },
    upstream: {
      responses: [
        {
          status: 200,
          toolCall: { id: "call_read_1", name: "read_file", input: { path: "note.txt" } },
          xVercelId: "sfo1::commute-1",
        },
        {
          status: 503,
          rawBody: "{\"error\":{\"message\":\"transient gateway error\"}}",
          keepAlive: false,
        },
        {
          status: 200,
          text: "COMMUTE_DONE_OK",
          xVercelId: "sfo1::commute-3",
        },
      ],
    },
    faults: [
      {
        id: "stall-lte-open",
        match: { connIndex: 5 },
        action: "stall-open",
        durationMs: 9_000,
        once: true,
      },
    ],
    timeline: [
      { atMs: 400, action: "switch", profile: "offline-refused", onExisting: "rst" },
      { atMs: 700, action: "sleep-fx", durationMs: 1_000 },
      { atMs: 1_900, action: "switch", profile: "lte-good", onExisting: "keep" },
      { atMs: 4_000, action: "switch", profile: "starlink-clear", onExisting: "keep" },
    ],
    expect: {
      exitCode: 0,
      stdoutContains: ["COMMUTE_DONE_OK"],
      minPhaseSwitches: 3,
      minConnections: 5,
      minConnectStalls: 1,
      maxElapsedMs: 35_000,
    },
  },

  "live-smoke-handoff": {
    name: "live-smoke-handoff",
    description: "Real live AI Gateway smoke test (requires --mode live --confirm-live and AI_GATEWAY_API_KEY). Stalls chat CONNECT #1 before TLS sends any prompt bytes, then answers over Starlink.",
    tags: ["live", "manual", "open-race"],
    defaultMode: "live",
    initialProfile: "wifi-good",
    seed: 201,
    client: {
      kind: "ask",
      prompt: "Reply with exactly: LIVE_SANDBOX_OK",
      timeoutMs: 45_000,
    },
    faults: [
      {
        id: "live-stall-first-connect",
        match: { connIndex: 3, hostIncludes: "ai-gateway.vercel.sh" },
        action: "stall-open",
        durationMs: 8_000,
        once: true,
      },
    ],
    timeline: [
      { atMs: 1_500, action: "switch", profile: "starlink-clear", onExisting: "keep" },
    ],
    expect: {
      exitCode: 0,
      stdoutContains: ["LIVE_SANDBOX_OK"],
      minConnections: 4,
      minConnectStalls: 1,
      maxElapsedMs: 35_000,
    },
  },
};

export function listScenarios(): Scenario[] {
  return Object.values(SCENARIOS);
}

export function resolveScenario(name: string): Scenario {
  const found = SCENARIOS[name];
  if (!found) {
    throw new Error(`Unknown scenario "${name}". Known scenarios: ${Object.keys(SCENARIOS).join(", ")}`);
  }
  return structuredClone(found);
}

export function loadScenarioFile(filePath: string): Scenario {
  const raw = readFileSync(filePath, "utf8");
  const parsed = JSON.parse(raw) as Partial<Scenario>;
  if (!parsed || typeof parsed !== "object") {
    throw new Error(`Scenario file ${filePath} must contain a JSON object.`);
  }
  if (!parsed.name || typeof parsed.name !== "string") {
    throw new Error(`Scenario file ${filePath} is missing string field "name".`);
  }
  if (!parsed.initialProfile) {
    throw new Error(`Scenario file ${filePath} is missing "initialProfile".`);
  }
  if (!parsed.client || typeof parsed.client !== "object" || !parsed.client.kind) {
    throw new Error(`Scenario file ${filePath} is missing "client.kind".`);
  }
  return {
    name: parsed.name,
    description: parsed.description ?? `Custom scenario from ${filePath}`,
    tags: Array.isArray(parsed.tags) ? parsed.tags : ["custom"],
    defaultMode:
      parsed.defaultMode === undefined
        ? "fake-http"
        : parseSandboxMode(parsed.defaultMode, `defaultMode in ${filePath}`),
    initialProfile: parsed.initialProfile,
    seed: parsed.seed ?? 42,
    timeScale: parsed.timeScale ?? 1,
    client: parsed.client,
    upstream: parsed.upstream,
    timeline: parsed.timeline ?? [],
    faults: parsed.faults ?? [],
    expect: parsed.expect ?? {},
  };
}
