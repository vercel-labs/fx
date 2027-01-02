// fx in the box: a real terminal, a fake model, and one timeline of what
// happened. fx itself has no change.
import type { Box as LinuxBox, Options, Usage } from "./box";

/// What a box must do. The Mac has one of its own, in mac/box.ts.
export type Box = Pick<LinuxBox, "run" | "read" | "write" | "wait" | "waitFor" | "now" | "usage" | "unplugDisk" | "cutPower" | "powerOn" | "stop" | "doing">;
const { Box: ThisBox } = process.platform === "darwin" ? await import("./mac/box") : await import("./box");

export type Setup = Options & { settings?: object; mode?: "ask" | "auto" | "full-access"; env?: Record<string, string>; pingSeconds?: number;
  /// The fake reviewer of auto mode stops a command and quotes this part of it
  /// as proof. When it is not set, it allows every command.
  reviewerQuotes?: string;
  /// Signs in with a fake Vercel login, not with an API key.
  login?: boolean;
  /// Records compact tool-result summaries and image part counts on model.request events.
  recordResults?: boolean;
  /// Writes each non-ping model request body to /box/run/req-<n>.json.
  saveRequests?: boolean };
export type AnswerOptions = { inputTokens?: number; encryptedReasoningBytes?: number; after?: string };
export type ModelSpec = string | { id: string; contextWindow?: number; maxTokens?: number; tags?: string[] };
export type Seen = { at: number; room: string; name: string; data: Record<string, any>; log?: string };
const quote = (s: string) => `'${s.replaceAll("'", `'\\''`)}'`;

export class Fx {
  timeline: Seen[] = [];
  private answers: object[] = [];
  private modelList: ModelSpec[] | null = null;
  private constructor(readonly box: Box, private readonly setup: Setup) {}

  static async start(setup: Setup = {}, id?: string): Promise<Fx> {
    // "planted:late-ping" is the build `planted` with that bug switched on.
    const [build, bug] = (setup.fx ?? "release").split(":");
    const fx = new Fx(await ThisBox.start({ ...setup, fx: build }, id), { ...setup, env: { ...setup.env, ...(bug ? { FX_PLANTED: bug } : {}) } });
    await fx.box.run("mkdir -p /data/home /data/fx /data/ws && cd /data/ws && git init -q .; cd /");
    await fx.box.write("/data/fx/settings.json", JSON.stringify({ sandbox: "none", ...(setup.login ? { provider: "gateway", credential_source: "fx_login" } : {}), ...setup.settings }));
    if (setup.login) {
      const expires_at_ms = (await fx.box.now()) + 10 * 3600 * 1000;
      await fx.box.write("/data/fx/auth.json", JSON.stringify({ version: 1, issuer: "http://127.0.0.1:8080", client_id: "test-client", access_token: "token-one", refresh_token: "refresh-one", expires_at_ms, scope: "openid offline_access use:ai-gateway", token_type: "Bearer", team_id: "team_alpha", team_slug: "alpha-team" }));
      await fx.box.run("chmod 700 /data/fx; chmod 600 /data/fx/*.json");
    }
    return fx;
  }

  readonly model = {
    says: (say: string, seconds = 0, opts?: AnswerOptions) => void this.answers.push({ say, seconds, ...opts }),
    subagentSays: (say: string, after?: string) => void this.answers.push({ say, chat: "subagent", ...(after ? { after } : {}) }),
    calls: (tool: string, input: object, providerMetadata?: Record<string, unknown>, opts?: AnswerOptions) => void this.answers.push({ tool, input, ...(providerMetadata ? { providerMetadata } : {}), ...opts }),
    subagentCalls: (tool: string, input: object) => void this.answers.push({ tool, input, chat: "subagent" }),
    callsBatch: (list: { tool: string; input: object; id?: string }[]) => void this.answers.push({ calls: list }),
    runs: (command: string, opts?: AnswerOptions) => void this.answers.push({ tool: "shell", input: { request: { action: "run", command } }, ...opts }),
    /// Answers the next request from `chat` with an HTTP error instead of a
    /// reply, as a provider refuses a request.
    refuses: (status: number, body: object = {}, chat: "main" | "subagent" = "main") => void this.answers.push({ chat, status, body }),
    /// Answers the next `count` requests from `chat` with the content filter's
    /// finish reason, as a provider blocks a reply.
    filters: (count = 1, chat: "main" | "subagent" = "subagent", opts?: { raw?: string; providerMetadata?: Record<string, unknown> }) => { for (let i = 0; i < count; i++) this.answers.push({ chat, finish: "content_filter", ...(opts?.raw ? { finishRaw: opts.raw } : {}), ...(opts?.providerMetadata ? { providerMetadata: opts.providerMetadata } : {}) }); },
    /// The models the gateway lists, in this order.
    models: (ids: ModelSpec[]) => void (this.modelList = ids),
  };

  /// Opens fx in a terminal of 120 by 40.
  async open(args = "") {
    await this.box.run("mkdir -p /box/run; if [ -f /box/run/model.pid ]; then kill $(cat /box/run/model.pid); fi; rm -f /box/run/seen /box/run/trace /box/run/tape /box/run/model.pid /box/run/code /box/run/req-*.json");
    await this.box.write("/box/run/answers.json", JSON.stringify({ answers: this.answers.splice(0), pingSeconds: this.setup.pingSeconds ?? 0, reviewerQuotes: this.setup.reviewerQuotes, ...(this.modelList ? { models: this.modelList } : {}), ...(this.setup.recordResults ? { recordResults: true } : {}), ...(this.setup.saveRequests ? { saveRequests: true } : {}) }));
    await this.box.run("(bun /box/model.ts > /box/run/model.log 2>&1 & echo $! > /box/run/model.pid)");
    if (!(await this.until("model.ready"))) throw new Error(`the fake model did not start: ${(await this.box.run("cat /box/run/model.log")).out}`);
    const env = {
      HOME: "/data/home", FX_HOME: "/data/fx", PATH: "/usr/bin:/bin", TERM: "xterm-256color", LANG: "C.UTF-8",
      ...(this.setup.login ? { FX_TEST_OAUTH_ISSUER_URL: "http://127.0.0.1:8080", FX_OAUTH_CLIENT_ID: "test-client" } : { AI_GATEWAY_API_KEY: "fake-key" }),
      FX_GATEWAY_BASE_URL: "http://127.0.0.1:8080", FX_GATEWAY_CHAT_URL: "http://127.0.0.1:8080/v4/ai/language-model",
      FX_MODEL: "anthropic/claude-opus-5.5", FX_PERMISSION_MODE: this.setup.mode ?? "full-access", FX_TRACE_LOG: "/box/run/trace", FX_RECORD: "/box/run/tape", FX_DEBUG_RECORD_SILENT_BANNER: "1",
      FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_DISABLE_KEYCHAIN: "1", FX_NO_OPEN_BROWSER: "1", FX_TEST_SKIP_ONBOARDING: "1", ...this.setup.env,
    };
    await this.box.write("/box/run/start.sh", `cd /data/ws; env -i ${Object.entries(env).map(([k, v]) => `${k}=${quote(v)}`).join(" ")} /fx/fx ${args}; code=$?; date +%s%3N > /box/run/ended; echo $code > /box/run/code; echo "FX ENDED $code"; sleep 99999\n`);
    await this.box.run("tmux kill-session -t fx 2>/dev/null || true; tmux -f /dev/null new-session -d -s fx -x 120 -y 40 'bash /box/run/start.sh'");
    if (!(await this.shows("❯|>|┃", 60))) throw new Error(`fx did not start:\n${await this.screen()}`);
  }

  async type(text: string) { await this.box.run(`tmux send-keys -t fx -l ${quote(text)}; sleep 0.3; tmux send-keys -t fx Enter`); }
  async typeThen(text: string, keys: string) { await this.box.run(`tmux send-keys -t fx -l ${quote(text)}; sleep 0.3; tmux send-keys -t fx Enter ${keys}`); }
  async press(key: string) { await this.box.run(`tmux send-keys -t fx ${key}`); }
  /// Presses `key`, and `next` as soon as the screen shows `text`. It is one
  /// command in the box, so the two come close together on a slow machine too.
  async pressThen(key: string, text: string, next: string) {
    await this.box.run(`tmux send-keys -t fx ${key}; for n in $(seq 100); do tmux capture-pane -p -t fx | grep -qF ${quote(text)} && break; sleep 0.01; done; tmux send-keys -t fx ${next}`);
  }
  async screen() { return (await this.box.run("tmux capture-pane -p -t fx")).out; }
  /// Every screen that fx drew until now, from the bytes that it wrote. fx's own
  /// terminal emulator makes them, so no screen is missed, however short.
  async screens(): Promise<string[]> {
    const { out, code } = await this.box.run("/fx/fx replay /box/run/tape --frames");
    if (code) throw new Error(`fx could not replay what it drew: ${out.slice(0, 300)}`);
    return out.split(/^--- frame .*$/m).slice(1).map((s) => s.split("\n").filter((l) => l.startsWith("|")).map((l) => l.slice(1, -1).trimEnd()).join("\n"));
  }
  /// Where `text` is on the last screen, and how it looks.
  async piece(text: string): Promise<{ row: number; col: number; fg?: number; bold?: boolean } | undefined> {
    const { lines } = JSON.parse((await this.box.run("/fx/fx replay /box/run/tape --cells")).out) as { lines: { runs?: { col: number; text: string }[] }[] };
    for (const [row, line] of lines.entries()) for (const run of line.runs ?? []) if (run.text.includes(text)) return { ...run, row };
  }

  /// Whether fx saved a crash report in this story, or a signal ended it. On a
  /// Mac, a fault that the C library finds leaves no report.
  async crashed() { return (await this.box.run('test -e /data/fx/diagnostics/last-crash.jsonl || [ "$(cat /box/run/code 2>/dev/null || echo 0)" -ge 128 ]')).code === 0; }
  wait(seconds: number) { return this.box.wait(seconds); }

  /// Waits, in box time, until the screen shows `pattern`.
  shows(pattern: string, seconds = 120): Promise<boolean> {
    return this.box.waitFor(`tmux capture-pane -p -t fx | grep -qE ${quote(pattern)}`, seconds);
  }

  /// Waits, in box time, until an event happened `times` times.
  until(event: string, times = 1, seconds = 120): Promise<boolean> {
    const [room, name] = event.split(".") as [string, string];
    const [file, text] = room === "trace" ? ["trace", `event=${name} `] : ["seen", `"name":"${name}"`];
    return this.box.waitFor(`[ "$(grep -cF -- ${quote(text)} /box/run/${file} 2>/dev/null)" -ge ${times} ] 2>/dev/null`, seconds, true);
  }

  /// The memory and the work of fx until now. `pages` counts each page of
  /// memory that fx used for the first time, so a copy always shows there.
  cost(): Promise<Usage> { return this.box.usage(); }

  /// Brings what the model saw and what fx logged onto the timeline.
  async look() {
    const read = async (path: string) => (await this.box.read(path)).split("\n").filter(Boolean);
    this.timeline = [
      ...(await read("/box/run/seen")).map((l) => { const { at, room, name, ...data } = JSON.parse(l); return { at, room, name, data }; }),
      ...(await read("/box/run/trace")).flatMap((l) => {
        const name = /event=([a-z_]+)/.exec(l)?.[1] ?? /\[shutdown\] (stage_begin|stage|exit_ready)/.exec(l)?.[1];
        return name ? [{ at: Number(l.slice(0, 13)), room: "trace", name, data: Object.fromEntries([...l.matchAll(/([a-z_]+)=(\S*)/g)].map((m) => [m[1]!, m[2]!])), log: l }] : [];
      }),
    ].sort((a, b) => a.at - b.at);
  }

  all(event: string, data: Record<string, any> = {}) {
    return this.timeline.filter((e) => `${e.room}.${e.name}` === event && Object.entries(data).every(([k, v]) => e.data[k] === v));
  }
  count(event: string, data = {}) { return this.all(event, data).length; }

  async cutPower() { await this.box.cutPower(); await this.box.powerOn(); }
  async stop() { await this.box.stop(); }
}
