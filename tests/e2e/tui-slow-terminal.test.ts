import { describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN, runFx } from "../evals/eval-helpers";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  shellQuote,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const TIMEOUT = 20_000;
const MARKER = "MARKER_ABOVE";
// Runs fx on a terminal that answers late (`fixtures/slowtty.py`).
const SLOWTTY = join(import.meta.dir, "fixtures", "slowtty.py");
// Later than fx used to wait for the launch cursor answer, and well within
// the time it waits now.
const ANSWER_DELAY_MS = 600;

function gatewayEnv(home: string, gateway: ReturnType<typeof startFakeGateway>) {
  return {
    HOME: home,
    AI_GATEWAY_API_KEY: "fake-tui-slow-terminal-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    NO_COLOR: "1",
  };
}

// The empty rows between the shell's marker line and the first row fx wrote.
function emptyRowsBelowMarker(scrollback: string): number {
  const rows = scrollback.split("\n");
  const marker = rows.findIndex((row) => row.includes(MARKER));
  if (marker < 0) throw new Error(`no ${MARKER} row in:\n${scrollback}`);
  let empty = 0;
  for (const row of rows.slice(marker + 1)) {
    if (row.trim() !== "") return empty;
    empty += 1;
  }
  return empty;
}

// The shell prints the marker, then starts fx through the slow terminal.
function slowLaunch(args: string): string {
  const launch = `printf '${MARKER}\\n'; exec python3 ${shellQuote(SLOWTTY)} --delay-ms ${ANSWER_DELAY_MS} -- ${shellQuote(FX_BIN)}${args}`;
  return `/bin/sh -c ${shellQuote(launch)}`;
}

describe("a terminal that answers fx's launch cursor query late", () => {
  test.skipIf(!tmuxAvailable())(
    "a fresh launch starts right below the shell's text, with no empty rows",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-slow-terminal-launch-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace);
      writeFileSync(stderrPath, "");
      const gateway = startFakeGateway([]);
      let session: TmuxSession | null = null;
      try {
        session = await TmuxSession.create({
          cmd: slowLaunch(""),
          cwd: workspace,
          env: gatewayEnv(home, gateway),
          stderrPath,
          width: 100,
          height: 40,
        });
        await session.waitForComposer(TIMEOUT);
        await session.waitForText("Run /help for commands", TIMEOUT);
        expect(emptyRowsBelowMarker(await session.captureFullScrollback())).toBe(0);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) await session.kill();
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );

  test.skipIf(!tmuxAvailable())(
    "a resume starts right below the shell's text, with no empty rows",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-slow-terminal-resume-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace);
      writeFileSync(stderrPath, "");
      const answer = "SLOW_TERMINAL_SAVED_ANSWER";
      const askGateway = startFakeGateway([fakeGatewayFinalText(answer)]);
      const resumeGateway = startFakeGateway([]);
      let session: TmuxSession | null = null;
      try {
        const ask = await runFx(["ask", "--json", "--auto", "Save this session."], {
          cwd: workspace,
          env: gatewayEnv(home, askGateway),
          timeoutMs: TIMEOUT,
        });
        expect(ask.code).toBe(0);

        session = await TmuxSession.create({
          cmd: slowLaunch(" --resume last"),
          cwd: workspace,
          env: gatewayEnv(home, resumeGateway),
          stderrPath,
          width: 100,
          height: 40,
        });
        await session.waitForComposer(TIMEOUT);
        await session.waitForText(answer, TIMEOUT);
        expect(emptyRowsBelowMarker(await session.captureFullScrollback())).toBe(0);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) await session.kill();
        askGateway.stop();
        resumeGateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );
});
