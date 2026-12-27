// fx in the box: a real terminal, a fake model, and one timeline of what
// happened. fx itself has no change.
import { Box, type Options } from "./box";

export type Setup = Options & { settings?: object; mode?: "ask" | "auto" | "full-access"; env?: Record<string, string>; pingSeconds?: number;
  /// Signs in with a fake Vercel login, not with an API key.
  login?: boolean };
export type Seen = { at: number; room: string; name: string; data: Record<string, any> };
const quote = (s: string) => `'${s.replaceAll("'", `'\\''`)}'`;

export class Fx {
  timeline: Seen[] = [];
  private answers: object[] = [];
  private constructor(readonly box: Box, private readonly setup: Setup) {}

  static async start(setup: Setup = {}, id?: string): Promise<Fx> {
    // "planted:late-ping" is the build `planted` with that bug switched on.
    const [build, bug] = (setup.fx ?? "release").split(":");
    const fx = new Fx(await Box.start({ ...setup, fx: build }, id), { ...setup, env: { ...setup.env, ...(bug ? { FX_PLANTED: bug } : {}) } });
    await fx.box.run("mkdir -p /data/home /data/fx /data/ws && cd /data/ws && git init -q .; cd /");
    await fx.write("/data/fx/settings.json", JSON.stringify({ sandbox: "none", ...(setup.login ? { provider: "gateway", credential_source: "fx_login" } : {}), ...setup.settings }));
    if (setup.login) {
      const expires_at_ms = (await fx.box.now()) + 10 * 3600 * 1000;
      await fx.write("/data/fx/auth.json", JSON.stringify({ version: 1, issuer: "http://127.0.0.1:8080", client_id: "test-client", access_token: "token-one", refresh_token: "refresh-one", expires_at_ms, scope: "openid offline_access use:ai-gateway", token_type: "Bearer", team_id: "team_alpha", team_slug: "alpha-team" }));
      await fx.box.run("chmod 700 /data/fx; chmod 600 /data/fx/*.json");
    }
    return fx;
  }

  readonly model = {
    says: (say: string, seconds = 0) => void this.answers.push({ say, seconds }),
    subagentSays: (say: string) => void this.answers.push({ say, chat: "subagent" }),
    calls: (tool: string, input: object) => void this.answers.push({ tool, input }),
    runs: (command: string) => void this.answers.push({ tool: "shell", input: { request: { action: "run", command } } }),
  };

  async write(path: string, text: string) {
    const all = Buffer.from(text).toString("base64");
    await this.box.run(`: > ${path}.b64`);
    for (let i = 0; i < all.length; i += 2000) await this.box.run(`printf %s ${all.slice(i, i + 2000)} >> ${path}.b64`);
    await this.box.run(`base64 -d ${path}.b64 > ${path}; rm ${path}.b64`);
  }

  /// Opens fx in a terminal of 120 by 40.
  async open(args = "") {
    await this.box.run("mkdir -p /box/run; pkill -x bun; rm -f /box/run/seen /box/run/trace");
    await this.write("/box/run/answers.json", JSON.stringify({ answers: this.answers.splice(0), pingSeconds: this.setup.pingSeconds ?? 0 }));
    await this.box.run("(bun /box/model.ts > /box/run/model.log 2>&1 &)");
    if (!(await this.until("model.ready"))) throw new Error(`the fake model did not start: ${(await this.box.run("cat /box/run/model.log")).out}`);
    const env = {
      HOME: "/data/home", FX_HOME: "/data/fx", PATH: "/usr/bin:/bin", TERM: "xterm-256color", LANG: "C.UTF-8",
      ...(this.setup.login ? { FX_TEST_OAUTH_ISSUER_URL: "http://127.0.0.1:8080", FX_OAUTH_CLIENT_ID: "test-client" } : { AI_GATEWAY_API_KEY: "fake-key" }),
      FX_GATEWAY_BASE_URL: "http://127.0.0.1:8080", FX_GATEWAY_CHAT_URL: "http://127.0.0.1:8080/v4/ai/language-model",
      FX_MODEL: "anthropic/claude-opus-5.5", FX_PERMISSION_MODE: this.setup.mode ?? "full-access", FX_TRACE_LOG: "/box/run/trace",
      FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_DISABLE_KEYCHAIN: "1", FX_NO_OPEN_BROWSER: "1", FX_TEST_SKIP_ONBOARDING: "1", ...this.setup.env,
    };
    await this.write("/box/run/start.sh", `cd /data/ws; env -i ${Object.entries(env).map(([k, v]) => `${k}=${quote(v)}`).join(" ")} /fx/fx ${args}; code=$?; date +%s%3N > /box/run/ended; echo "FX ENDED $code"; sleep 99999\n`);
    await this.box.run("tmux -f /dev/null new-session -d -s fx -x 120 -y 40 'bash /box/run/start.sh'");
    if (!(await this.shows("❯|>|┃", 60))) throw new Error(`fx did not start:\n${await this.screen()}`);
  }

  async type(text: string) { await this.box.run(`tmux send-keys -t fx -l ${quote(text)}; sleep 0.3; tmux send-keys -t fx Enter`); }
  async press(key: string) { await this.box.run(`tmux send-keys -t fx ${key}`); }
  async screen() { return (await this.box.run("tmux capture-pane -p -t fx")).out; }
  /// Whether fx saved a crash report in this story.
  async crashed() { return (await this.box.run("test -e /data/fx/diagnostics/last-crash.jsonl")).code === 0; }
  async wait(seconds: number) { await this.box.run(`sleep ${seconds}`); }

  /// Waits, in box time, until the screen shows `pattern`.
  async shows(pattern: string, seconds = 120): Promise<boolean> {
    return (await this.box.run(`n=0; until tmux capture-pane -p -t fx | grep -qE ${quote(pattern)}; do n=$((n+1)); [ $n -gt 60 ] && break; sleep ${Math.max(0.5, seconds / 60)}; done; [ $n -le 60 ]`)).code === 0;
  }

  /// Waits, in box time, until an event happened `times` times.
  async until(event: string, times = 1, seconds = 120): Promise<boolean> {
    const [room, name] = event.split(".") as [string, string];
    const [file, text] = room === "trace" ? ["trace", `event=${name} `] : ["seen", `"name":"${name}"`];
    return (await this.box.run(`n=0; until [ "$(grep -cF -- ${quote(text)} /box/run/${file} 2>/dev/null)" -ge ${times} ] 2>/dev/null; do n=$((n+1)); [ $n -gt 100 ] && break; sleep ${Math.max(0.2, seconds / 100)}; done; [ $n -le 100 ]`)).code === 0;
  }

  /// The memory and the work of fx until now. `pages` counts each 4 KB of
  /// memory that fx used for the first time, so a copy always shows there. The box counts work in
  /// instructions, so it does not change with the speed of the machine.
  async cost(): Promise<{ peakMb: number; workMs: number; pages: number }> {
    const { out } = await this.box.run("p=$(pgrep -x fx | head -1); awk '/VmHWM/{print $2}' /proc/$p/status; awk '{print $14+$15, $10}' /proc/$p/stat");
    const [peak, ticks, pages] = out.trim().split(/\s+/).map(Number);
    return { peakMb: peak! / 1024, workMs: ticks! * 10, pages: pages! };
  }

  /// Brings what the model saw and what fx logged onto the timeline.
  async look() {
    const read = async (path: string) => (await this.box.read(path)).split("\n").filter(Boolean);
    this.timeline = [
      ...(await read("/box/run/seen")).map((l) => { const { at, room, name, ...data } = JSON.parse(l); return { at, room, name, data }; }),
      ...(await read("/box/run/trace")).flatMap((l) => {
        const name = /event=([a-z_]+)/.exec(l)?.[1] ?? /\[shutdown\] (stage_begin|stage|exit_ready)/.exec(l)?.[1];
        return name ? [{ at: Number(l.slice(0, 13)), room: "trace", name, data: Object.fromEntries([...l.matchAll(/([a-z_]+)=(\S*)/g)].map((m) => [m[1]!, m[2]!])) }] : [];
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
