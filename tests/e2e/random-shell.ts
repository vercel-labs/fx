import { chmodSync, mkdirSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, FX_BIN } from "../evals/eval-helpers";
import { saveLargeSession } from "./large-session";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewaySse,
  hasEmptyComposer,
  isComposerLine,
  shellQuote,
  startDynamicFakeGateway,
  TmuxSession,
} from "./tmux-helpers";

const TIMEOUT = 30_000;
const SETTLE_TIMEOUT = 10_000;

type RandomCall = {
  id: string;
  command: string;
  token: string;
};

type RandomTurn = {
  prompt: string;
  done: string;
  calls: RandomCall[];
};

type RandomStep = {
  kind: string;
  turns: RandomTurn[];
  width?: number;
  height?: number;
};

function makeRandomRoot(): { root: string; home: string; workspace: string } {
  const root = realpathSync(createIsolatedTestHome());
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({
      session_titles: false,
      cache_warming: false,
      permission_mode: "full-access",
      yolo_acknowledged: true,
    }),
  );
  writeFileSync(
    join(workspace, "hold.sh"),
    "#!/bin/sh\nprintf 'HOLD_STARTED\\n'\nwhile [ ! -f \"$1\" ]; do sleep 0.05; done\nprintf 'HOLD_DONE\\n'\n",
  );
  return { root, home, workspace };
}

function randomEnv(home: string, gateway: { baseUrl: string; chatUrl: string }) {
  return {
    HOME: home,
    AI_GATEWAY_API_KEY: "fake-shell-history-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CREDITS_URL: "http://127.0.0.1:9/coding-agent/v1/credits",
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_PERMISSION_MODE: "full-access",
  };
}

function composerText(pane: string): string {
  const lines = pane.split("\n");
  let footer = lines.findLastIndex((line) => line.startsWith("full access · gpt-5"));
  if (footer < 0) {
    footer = lines.length;
  }
  let last = footer - 1;
  while (last >= 0 && (!lines[last]!.trim() || !isComposerLine(lines[last]!))) {
    last -= 1;
  }
  if (last < 0) {
    return "";
  }
  const out: string[] = [];
  for (let i = last; i >= 0; i -= 1) {
    if (isComposerLine(lines[i]!)) {
      out.unshift(lines[i]!.replace(/^\s*[┃❯>]\s?/, ""));
    } else if (out.length) {
      break;
    }
  }
  return out.join("");
}

function callsResponse(turn: RandomTurn) {
  return fakeGatewaySse([
    ...turn.calls.map((call) => ({
      type: "tool-call",
      toolCallId: call.id,
      toolName: "shell",
      input: {
        request: {
          yield_time_ms: 30_000,
          timeout_ms: 30_000,
          action: "run",
          command: call.command,
        },
      },
    })),
    { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
  ]);
}

async function sendSplit(
  session: TmuxSession,
  text: string,
  rnd: () => number,
  submit: boolean,
) {
  const cuts = [
    0,
    ...Array.from({ length: 1 + Math.floor(rnd() * 4) }, () => Math.floor(rnd() * text.length)),
    text.length,
  ].sort((a, b) => a - b);
  for (let i = 1; i < cuts.length; i += 1) {
    if (cuts[i]! > cuts[i - 1]!) {
      await session.sendLiteralText(text.slice(cuts[i - 1]!, cuts[i]));
    }
  }
  if (submit) {
    session.sendKeysImmediate(["Enter"]);
  }
}

async function finishTurn(session: TmuxSession, reply: string): Promise<void> {
  await session.waitForReplyAndTurnEnd(reply, TIMEOUT);
  await session.waitForComposer(TIMEOUT);
}

function finishedRows(text: string, seed: number): (string | undefined)[] {
  const token = new RegExp(`K_${seed}_\\d+_\\d+`);
  return text
    .split("\n")
    .filter((line) => /^[●├└] (?:Ran|Exited \d+) /.test(line) && line.includes(`K_${seed}_`))
    .map((line) => line.match(token)?.[0]);
}

export function randomSeeds(): number[] {
  const one = process.env.FX_SHELL_HISTORY_SEED;
  if (one) {
    return [Number(one)];
  }
  const many = process.env.FX_SHELL_HISTORY_SEEDS;
  return many ? many.split(",").map(Number).filter(Number.isFinite) : [40, 58, 85];
}

export function randomSteps(seed: number): RandomStep[] {
  let state = seed >>> 0;
  const rnd = () => {
    state = (Math.imul(state, 1664525) + 1013904223) >>> 0;
    return state / 4294967296;
  };
  const kinds = ["turn", "queued", "draft", "resize", "esc", "ctrlO", "secondPrompt", "burst"];
  const extra = [
    "turn",
    "turn",
    "resize",
    "draft",
    "turn",
    "ctrlO",
    "queued",
    "turn",
    "draft",
    "resize",
    "ctrlO",
    "secondPrompt",
    "esc",
    "turn",
    "draft",
  ];
  while (kinds.length < 25 + Math.floor(rnd() * 16)) {
    kinds.push(extra[Math.floor(rnd() * extra.length)]!);
  }
  for (let i = kinds.length - 1; i > 0; i -= 1) {
    const j = Math.floor(rnd() * (i + 1));
    [kinds[i], kinds[j]] = [kinds[j]!, kinds[i]!];
  }
  let turnId = 0;
  const makeTurn = (calls: string[]): RandomTurn => {
    const id = turnId;
    turnId += 1;
    return {
      prompt: `R_${seed}_${id}_P`,
      done: `R_${seed}_${id}_DONE`,
      calls: calls.map((command, n) => ({
        id: `r_${seed}_${id}_${n}`,
        token: `K_${seed}_${id}_${n}`,
        command: command.replaceAll("@", `K_${seed}_${id}_${n}`),
      })),
    };
  };
  const shell = () => {
    const pick = Math.floor(rnd() * 4);
    if (pick === 0) {
      return "echo @";
    }
    if (pick === 1) {
      return "echo @; i=1; while [ $i -le 18 ]; do echo LONG_@_$i; i=$((i+1)); done";
    }
    if (pick === 2) {
      return "echo @; false";
    }
    return "echo @; sleep 0.15";
  };
  return kinds.map((kind) => {
    if (kind === "resize") {
      return {
        kind,
        turns: [],
        width: 40 + Math.floor(rnd() * 101),
        height: 10 + Math.floor(rnd() * 36),
      };
    }
    if (kind === "draft" || kind === "ctrlO") {
      return { kind, turns: [] };
    }
    if (kind === "turn") {
      const count = 1 + Math.floor(rnd() * 6);
      return { kind, turns: [makeTurn(Array.from({ length: count }, shell))] };
    }
    if (kind === "queued") {
      return { kind, turns: [makeTurn(["echo @; sleep 0.35", "echo @"])] };
    }
    if (kind === "esc") {
      return { kind, turns: [makeTurn(["sleep 5 # ESC_@"])] };
    }
    if (kind === "burst") {
      return { kind, turns: [makeTurn(["sh hold.sh go_@", "echo @", "echo @", "echo @"])] };
    }
    const first = makeTurn(["sh hold.sh go_@"]);
    const second = makeTurn(Array.from({ length: 1 + Math.floor(rnd() * 3) }, shell));
    return { kind: "secondPrompt", turns: [first, second] };
  });
}

export async function runRandomSeed(seed: number): Promise<void> {
  const { root, home, workspace } = makeRandomRoot();
  const steps = randomSteps(seed);
  const turns = steps.flatMap((step) => step.turns);
  const expected = turns.flatMap((turn) =>
    turn.calls.filter((call) => !call.command.includes("ESC_")).map((call) => call.token)
  );
  for (const call of turns.flatMap((turn) => turn.calls)) {
    const path = join(workspace, call.token);
    writeFileSync(path, `#!/bin/sh\n${call.command}\n`);
    chmodSync(path, 0o755);
    call.command = `./${call.token}`;
  }
  let rngState = seed ^ 0x9e3779b9;
  const rnd = () => {
    rngState = (Math.imul(rngState, 1664525) + 1013904223) >>> 0;
    return rngState / 4294967296;
  };
  const gateway = startDynamicFakeGateway(async (body) => {
    let latest: RandomTurn | null = null;
    let at = -1;
    for (const turn of turns) {
      const pos = body.lastIndexOf(turn.prompt);
      if (pos > at) {
        at = pos;
        latest = turn;
      }
    }
    if (!latest) {
      return fakeGatewayFinalText("IDLE");
    }
    if (latest.calls.some((call) => body.includes(call.id))) {
      return fakeGatewayFinalText(latest.done);
    }
    return callsResponse(latest);
  });
  const stderrPath = join(root, "stderr.log");
  const resumeStderr = join(root, "resume-stderr.log");
  writeFileSync(stderrPath, "");
  writeFileSync(resumeStderr, "");
  let session: TmuxSession | null = null;
  let resumed: TmuxSession | null = null;
  let width = 80;
  let height = 24;
  let tailMark = "";
  try {
    const saved = await saveLargeSession({
      home,
      workspace,
      turns: 25,
      answer: "Done.",
      fileLines: 4,
    });
    const env = randomEnv(home, gateway);
    session = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume ${saved.id}`,
      cwd: workspace,
      env,
      width,
      height,
      startupWaitMs: 0,
      stderrPath,
    });
    await session.waitForComposer(TIMEOUT);
    for (const [index, step] of steps.entries()) {
      if (step.kind === "resize") {
        width = step.width!;
        height = step.height!;
        await session.resizeWindow(width, height);
        let previous = "";
        await session.waitForPane((pane) => {
          const ok = pane === previous
            && hasEmptyComposer(pane)
            && session!.paneSize().cols === width
            && session!.paneSize().rows === height
            && pane.includes("full access · gpt-5");
          previous = pane;
          return ok;
        }, TIMEOUT);
      } else if (step.kind === "ctrlO") {
        session.sendKeysImmediate(["C-o"]);
        await session.waitForText("esc close · pgup/pgdn scroll", TIMEOUT);
        session.sendKeysImmediate(["C-o"]);
        await session.waitForComposer(TIMEOUT);
      } else if (step.kind === "draft") {
        const prefix = `draft_${seed}_${index}_`;
        const draft = prefix
          .repeat(Math.ceil((width + 20) / prefix.length))
          .slice(0, width + 20);
        await sendSplit(session, draft, rnd, false);
        const pane = await session.waitForPane((text) => composerText(text) === draft, TIMEOUT);
        expect(composerText(pane), `seed ${seed} step ${index} composer`).toBe(draft);
        expect(
          pane.split("\n").filter(isComposerLine).length,
          `seed ${seed} step ${index} wraps`,
        ).toBeGreaterThan(1);
        session.sendRepeatedKeyThenImmediate("BSpace", draft.length, "End");
        await session.waitForComposer(TIMEOUT);
        expect(
          composerText(await session.capturePane()),
          `seed ${seed} step ${index} deleted`,
        ).toBe("");
      } else if (step.kind === "esc") {
        const turn = step.turns[0]!;
        await sendSplit(session, turn.prompt, rnd, true);
        await session.waitForPane((text) => /Running \.\/K_/.test(text), TIMEOUT);
        await session.sendInterruptEscapePair(TIMEOUT);
        await session.waitForPane(
          (text) => text.includes("Cancelled ./K_"),
          TIMEOUT,
        );
        await session.waitForComposer(TIMEOUT);
        tailMark = turn.prompt;
      } else if (step.kind === "burst") {
        const turn = step.turns[0]!;
        width = 40;
        height = 19;
        await session.resizeWindow(width, height);
        let previous = "";
        await session.waitForPane((pane) => {
          const ok = pane === previous
            && hasEmptyComposer(pane)
            && session!.paneSize().cols === width
            && session!.paneSize().rows === height
            && pane.includes("full access · gpt-5");
          previous = pane;
          return ok;
        }, TIMEOUT);
        await sendSplit(session, turn.prompt, rnd, true);
        await session.waitForPane((text) => /Running \.\/K_/.test(text), TIMEOUT);
        await session.capturePane();
        height = 10;
        await session.resizeWindow(width, height);
        let resized = "";
        const stable = await session.waitForPane((pane) => {
          const ok = pane === resized
            && hasEmptyComposer(pane)
            && session!.paneSize().cols === width
            && session!.paneSize().rows === height
            && pane.includes("full access · gpt-5");
          resized = pane;
          return ok;
        }, TIMEOUT);
        const headerWaiting = Number(stable.match(/(?:^|\n)[●├└] .*· preparing (\d+) calls?/m)?.[1] ?? 0);
        let visibleWaiting = 0;
        for (const line of stable.split("\n")) {
          const many = line.match(/^\s*[├└]\s+Writing (\d+) commands?/);
          if (many) {
            visibleWaiting += Number(many[1]);
          } else if (/^\s*[├└]\s+Writing (?:a command|a file|an edit)\b/.test(line)) {
            visibleWaiting += 1;
          }
        }
        expect(headerWaiting + visibleWaiting, `seed ${seed} waiting calls`).toBe(Math.max(0, turn.calls.length - 16));
        writeFileSync(join(workspace, `go_${turn.calls[0]!.token}`), "");
        await finishTurn(session, turn.done);
        tailMark = turn.done;
      } else if (step.kind === "secondPrompt") {
        const [first, second] = step.turns as [RandomTurn, RandomTurn];
        await sendSplit(session, first.prompt, rnd, true);
        await session.waitForPane((text) => /Running \.\/K_/.test(text), TIMEOUT);
        await sendSplit(session, second.prompt, rnd, true);
        writeFileSync(join(workspace, `go_${first.calls[0]!.token}`), "");
        await finishTurn(session, second.done);
        tailMark = second.done;
      } else {
        const turn = step.turns[0]!;
        await sendSplit(session, turn.prompt, rnd, true);
        await finishTurn(session, turn.done);
        tailMark = turn.done;
      }
    }
    // fx draws a light frame at once and the whole transcript after the size
    // settles, so the rows are read until they are complete, then once more.
    let full = "";
    const liveRows = async () => {
      full = await session!.captureFullScrollback();
      return finishedRows(full, seed);
    };
    const deadline = Date.now() + SETTLE_TIMEOUT;
    while (!Bun.deepEquals(await liveRows(), expected) && Date.now() < deadline) {
      await Bun.sleep(50);
    }
    await Bun.sleep(250);
    expect(await liveRows(), `seed ${seed} live rows`).toEqual(expected);
    expect(
      full
        .split("\n")
        .some((line) => /^(?:[●├└•]\s*)?(?:Running|Writing)\b/.test(line)),
      `seed ${seed} live row left`,
    ).toBe(false);
    expect(composerText(await session.capturePane()), `seed ${seed} final composer`).toBe("");
    await session.sendText("/quit");
    await session.waitForSessionEnd(TIMEOUT);
    expect(session.recordedExitStatus(), `seed ${seed} live exit`).toBe(0);
    expect(readFileSync(stderrPath, "utf8"), `seed ${seed} live stderr`).toBe("");
    session = null;
    resumed = await TmuxSession.create({
      cmd: `${shellQuote(FX_BIN)} --resume last`,
      cwd: workspace,
      env,
      width,
      height,
      startupWaitMs: 0,
      stderrPath: resumeStderr,
    });
    await resumed.waitForComposer(TIMEOUT);
    await resumed.waitForText(tailMark, TIMEOUT);
    const resumedFull = await resumed.captureFullScrollback();
    expect(finishedRows(resumedFull, seed), `seed ${seed} resumed rows`).toEqual(expected);
    await resumed.sendText("/quit");
    await resumed.waitForSessionEnd(TIMEOUT);
    expect(resumed.recordedExitStatus(), `seed ${seed} resume exit`).toBe(0);
    expect(readFileSync(resumeStderr, "utf8"), `seed ${seed} resume stderr`).toBe("");
    resumed = null;
  } catch (err) {
    throw new Error(`random shell seed ${seed}: ${(err as Error).message}`);
  } finally {
    await session?.kill().catch(() => {});
    await resumed?.kill().catch(() => {});
    gateway.stop();
    cleanupIsolatedTestHome(root);
  }
}
