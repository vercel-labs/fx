// One run of one case: its own folders, profile, tape, and trace, and the
// names fx gets in its environment. A run never reads the developer's ~/.fx.
import { mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FAKE_GATEWAY_MODEL } from "../../tmux-helpers";

export type Gateway = { baseUrl: string; chatUrl: string };

export class Run {
  readonly root: string;
  readonly home: string;
  readonly fxHome: string;
  readonly workspace: string;
  readonly tape: string;
  readonly trace: string;
  readonly stderr: string;

  constructor(readonly caseId: string, readonly split: string) {
    this.root = realpathSync(mkdtempSync(join(tmpdir(), `fx-corpus-${caseId.toLowerCase()}-`)));
    this.home = join(this.root, "home");
    this.fxHome = join(this.home, ".fx");
    this.workspace = join(this.root, "workspace");
    this.tape = join(this.root, "screen.fxtape");
    this.trace = join(this.root, "trace.log");
    this.stderr = join(this.root, "stderr.log");
    mkdirSync(this.fxHome, { recursive: true });
    mkdirSync(this.workspace, { recursive: true });
    writeFileSync(join(this.fxHome, "settings.json"), "{}\n");
    writeFileSync(this.stderr, "");
  }

  /// The names fx needs to run against `gateway` with this run's profile,
  /// tape, and trace. `extra` adds or overrides names; undefined unsets one.
  env(gateway: Gateway, extra: Record<string, string | undefined> = {}): Record<string, string | undefined> {
    return {
      HOME: this.home,
      FX_HOME: this.fxHome,
      AI_GATEWAY_API_KEY: "fake-real-path-corpus-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_AUTO_UPGRADE: "0",
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_RECORD: this.tape,
      FX_RECORD_INPUT: "1",
      FX_DEBUG_RECORD_SILENT_BANNER: "1",
      FX_TRACE_LOG: this.trace,
      COLORTERM: "truecolor",
      COLORFGBG: "15;0",
      ...extra,
    };
  }

  traceText(): string {
    try {
      return readFileSync(this.trace, "utf8");
    } catch {
      return "";
    }
  }

  stderrText(): string {
    try {
      return readFileSync(this.stderr, "utf8");
    } catch {
      return "";
    }
  }

  remove(): void {
    rmSync(this.root, { recursive: true, force: true });
  }
}
