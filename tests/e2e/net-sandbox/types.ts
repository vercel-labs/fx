// Declarative schema for the fx black-box network chaos sandbox.
// All scenario definitions are plain JSON-serializable objects so callers can
// run built-in scenarios or supply `--scenario-file custom.json`.

export type SandboxMode = "fake-tls" | "fake-http" | "live";

export type LinkBehavior =
  | "normal"
  | "refused"
  | "dns-fail"
  | "blackhole"
  | "captive-portal"
  | "proxy-auth";

export type HandoffAction =
  | "keep"
  | "rst"
  | "fin"
  | "blackhole"
  | "half-close-up"
  | "half-close-down";

export type Direction = "up" | "down";

export interface LinkProfile {
  name: string;
  description?: string;
  behavior?: LinkBehavior;
  /** Round-trip propagation delay in milliseconds (split evenly up/down). */
  rttMs: number;
  /** Symmetric jitter range (+/- ms) added to each hop. */
  jitterMs: number;
  /** Uplink bandwidth cap in kilobits per second (0 = unlimited). */
  upKbps: number;
  /** Downlink bandwidth cap in kilobits per second (0 = unlimited). */
  downKbps: number;
  /** Probability [0, 1] that a forwarded chunk triggers a micro-stall burst. */
  stallProb?: number;
  stallMinMs?: number;
  stallMaxMs?: number;
  /** Periodic handover spike interval (e.g. LEO satellite 15 s handovers). */
  handoverEveryMs?: number;
  handoverSpikeMs?: number;
  /** Periodic complete-blackhole obstruction window (e.g. obstructed sky/tunnel). */
  obstructionEveryMs?: number;
  obstructionMinMs?: number;
  obstructionMaxMs?: number;
}

export interface FaultMatch {
  /** 1-based connection number (inclusive). */
  connIndex?: number;
  /** Inclusive 1-based range `[min, max]`. */
  connRange?: [number, number];
  /** Only match connections whose target host includes this substring. */
  hostIncludes?: string;
  /** Trigger once cumulative bytes in this direction reach `afterBytes`. */
  direction?: Direction;
  afterBytes?: number;
  /** Skip the first HTTP header block before counting `afterBytes`. */
  afterHttpHeaders?: boolean;
}

export interface FaultRule {
  id?: string;
  match: FaultMatch;
  action:
    | "rst"
    | "fin"
    | "blackhole"
    | "stall-open"
    | "reject-connect"
    | "inject-bytes"
    | "sleep-fx";
  /** Duration for `stall-open`, `blackhole` (0 = forever), or `sleep-fx`. */
  durationMs?: number;
  /** HTTP status code for `reject-connect` (e.g. 407, 502, 503). */
  status?: number;
  /** Raw UTF-8 text or hex string (`hex:...`) for `inject-bytes`. */
  payload?: string;
  /** If true (default), fire at most once across the entire scenario. */
  once?: boolean;
  /** Delay before firing after match (ms). */
  delayMs?: number;
}

export interface TimelineStep {
  /** Milliseconds after the fx process starts (scaled by `timeScale`). */
  atMs: number;
  action: "switch" | "drop-all" | "blackhole-all" | "sleep-fx" | "note";
  profile?: string | LinkProfile;
  onExisting?: HandoffAction;
  how?: "rst" | "fin";
  durationMs?: number;
  text?: string;
}

export interface UpstreamResponseSpec {
  status?: number;
  headers?: Record<string, string>;
  /** Plain SSE assistant text; ignored when `rawBody` or `toolCall` is set. */
  text?: string;
  /** Single tool call returned in this response. */
  toolCall?: { id: string; name: string; input: Record<string, unknown> };
  /** Raw response body (for non-200 errors or malformed SSE). */
  rawBody?: string;
  /** Delay before sending headers (ms). */
  delayHeadersMs?: number;
  /** Split SSE body into chunks of this many bytes with `chunkDelayMs` pauses. */
  chunkSize?: number;
  chunkDelayMs?: number;
  /** Close connection abruptly right after sending the first `dropAfterBytes` of body. */
  dropAfterBytes?: number;
  dropHow?: "rst" | "fin";
  /** Write raw bytes onto the idle keep-alive socket after `poisonIdleAfterMs`. */
  poisonIdleAfterMs?: number;
  poisonPayload?: string;
  /** Keep TCP socket open after response (default true for HTTP/1.1). */
  keepAlive?: boolean;
  /** Optional `x-vercel-id` response header. */
  xVercelId?: string;
  /** Optional `Retry-After` response header. */
  retryAfter?: string;
}

export interface UpstreamSpec {
  model?: string;
  /** Default reply when `responses` is exhausted or omitted. */
  replyText?: string;
  /** Ordered responses for chat completion requests (0-indexed). */
  responses?: UpstreamResponseSpec[];
  /** Status for `/coding-agent/v1/models` (default 200). */
  modelsStatus?: number;
  modelsDelayMs?: number;
}

export interface ClientSpec {
  kind: "ask" | "ask-json" | "ask-stream" | "tui";
  /** Prompt for `ask*` modes (or first prompt for `tui`). */
  prompt?: string;
  /** Sequential prompts for multi-turn `tui` runs. */
  prompts?: { send: string; waitFor: string; timeoutMs?: number }[];
  /** Append this many bytes of deterministic filler text to the prompt. */
  promptPaddingBytes?: number;
  /** Extra CLI flags passed to fx. */
  args?: string[];
  /** Extra minimal environment overrides for fx. */
  env?: Record<string, string>;
  /** Overall client timeout in milliseconds. */
  timeoutMs?: number;
  /** If true, run `/trace` at the end of a `tui` run and inspect the saved JSONL. */
  captureTrace?: boolean;
  /** Files to pre-populate inside the isolated workspace (`relPath -> content`). */
  workspaceFiles?: Record<string, string>;
  /** `tui` pane dimensions (default 120x36). */
  cols?: number;
  rows?: number;
  /** If true, use `FX_PERMISSION_MODE=yolo` (default false / `auto`). */
  yolo?: boolean;
}

export interface ScenarioExpectations {
  exitCode?: number | null;
  expectNonZeroExit?: boolean;
  stdoutContains?: string[];
  stdoutNotContains?: string[];
  stderrContains?: string[];
  stderrNotContains?: string[];
  paneContains?: string[];
  paneNotContains?: string[];
  maxElapsedMs?: number;
  minElapsedMs?: number;
  minConnections?: number;
  maxConnections?: number;
  minUpstreamRequests?: number;
  maxUpstreamRequests?: number;
  minPhaseSwitches?: number;
  minRstSent?: number;
  minConnectStalls?: number;
  maxRssDeltaKiB?: number;
  maxVszDeltaKiB?: number;
  /** Substrings that must never appear in stdout, stderr, trace log, or `/trace`. */
  forbidLeaks?: string[];
  /** Minimum `network_call` entries in `/trace` (when `captureTrace` is true). */
  minTraceNetworkCalls?: number;
  /** Minimum `net_step` entries in `/trace`. */
  minTraceNetSteps?: number;
}

export interface Scenario {
  name: string;
  description: string;
  tags: string[];
  defaultMode: SandboxMode;
  initialProfile: string | LinkProfile;
  seed?: number;
  timeScale?: number;
  client: ClientSpec;
  upstream?: UpstreamSpec;
  timeline?: TimelineStep[];
  faults?: FaultRule[];
  expect?: ScenarioExpectations;
}

export interface SandboxEvent {
  seq: number;
  tMs: number;
  type:
    | "start"
    | "profile_switch"
    | "conn_open"
    | "conn_connect"
    | "conn_close"
    | "conn_error"
    | "conn_reject"
    | "fault"
    | "stall"
    | "obstruction"
    | "drop_all"
    | "blackhole_all"
    | "sleep_fx_start"
    | "sleep_fx_end"
    | "upstream_req"
    | "fx_spawn"
    | "fx_exit"
    | "note";
  connId?: number;
  host?: string;
  dir?: Direction;
  bytes?: number;
  profile?: string;
  detail?: string;
}

export interface SandboxStats {
  connectionsTotal: number;
  connectionsActive: number;
  connectRejected: number;
  connectStalls: number;
  bytesUp: number;
  bytesDown: number;
  rstSent: number;
  finSent: number;
  blackholes: number;
  phaseSwitches: number;
  stallsTriggered: number;
  sleepCount: number;
  sleepTotalMs: number;
  upstreamRequests: number;
  upstreamModelRequests: number;
  rssStartKiB: number | null;
  rssPeakKiB: number | null;
  rssEndKiB: number | null;
  vszStartKiB: number | null;
  vszPeakKiB: number | null;
  vszEndKiB: number | null;
  fdStart: number | null;
  fdEnd: number | null;
  traceNetworkCalls: number | null;
  traceNetSteps: number | null;
}

export interface CheckResult {
  name: string;
  pass: boolean;
  detail: string;
}

export interface ScenarioReport {
  pass: boolean;
  scenario: string;
  mode: SandboxMode;
  seed: number;
  timeScale: number;
  binary: string;
  sha256: string;
  startedAt: string;
  elapsedMs: number;
  exitCode: number | null;
  signal: string | null;
  timedOut: boolean;
  stdout: string;
  stderr: string;
  pane?: string;
  stats: SandboxStats;
  checks: CheckResult[];
  events: SandboxEvent[];
  traceLogPath?: string;
  traceReportPath?: string;
  artifactsDir?: string;
}
