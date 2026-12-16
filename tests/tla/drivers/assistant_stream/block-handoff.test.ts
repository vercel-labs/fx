// Code-to-spec driver for oversized table and code block preview pausing and
// atomic handoff (src/ui/render_engine/transcript_blocks.zig,
// src/ui/transcript/runtime.zig) against BlockHandoffTrace.tla.
//
// Runs the built fx binary in tmux at 80x24 and 155x79 against a held fake
// Gateway with FX_RECORD enabled, replays every synchronized paint frame with
// `fx replay --frames-dir`, feeds those observed frames and final scrollback
// into TLC, and verifies that the checker rejects synthetic bad traces.
import { describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { artifacts, binary, targetHelpers, targetModule } from "../lib/context";
import { TLA_ROOT, runTlc } from "../lib/tlc";

const TIMEOUT_MS = 60_000;

const helpers = await targetHelpers();
const { waitForFileState } = await targetModule("fixtures/shared-helpers.ts");
const { readTapeFrames, readWholeTape } = await targetModule("render-lab/tape.ts");
const { FRAME_END, frameIndexAt, joinStdout, sequenceOffsets } = await targetModule("render-lab/joined-stdout.ts");
const { execFxSync } = await targetModule("fx-spawn.ts");

const SKIP_TMUX = !helpers.tmuxAvailable();

type TraceEvent =
  | { kind: "open"; preview: number; maxRows: number; paused: boolean; hasPrior: boolean }
  | { kind: "handoff"; committed: number; hasBlock: boolean }
  | { kind: "final"; historyRows: number[]; screenRows: number[]; expectedRows: number };

function tlaBool(value: boolean): string {
  return value ? "TRUE" : "FALSE";
}

function tlaNatSeq(values: number[]): string {
  return `<<${values.join(", ")}>>`;
}

function toTlaSeq(events: TraceEvent[]): string {
  const items = events.map((ev) => {
    switch (ev.kind) {
      case "open":
        return `[kind |-> "open", preview |-> ${ev.preview}, maxRows |-> ${ev.maxRows}, paused |-> ${tlaBool(ev.paused)}, hasPrior |-> ${tlaBool(ev.hasPrior)}]`;
      case "handoff":
        return `[kind |-> "handoff", committed |-> ${ev.committed}, hasBlock |-> ${tlaBool(ev.hasBlock)}]`;
      case "final":
        return `[kind |-> "final", historyRows |-> ${tlaNatSeq(ev.historyRows)}, screenRows |-> ${tlaNatSeq(ev.screenRows)}, expectedRows |-> ${ev.expectedRows}]`;
    }
  });
  return `<<\n  ${items.join(",\n  ")}\n>>`;
}

async function checkTraceWithTlc(name: string, events: TraceEvent[]) {
  const specDir = mkdtempSync(join(tmpdir(), `fx-block-handoff-trace-${name}-`));
  try {
    const spec = readFileSync(join(TLA_ROOT, "assistant_stream", "BlockHandoffTrace.tla"), "utf8");
    writeFileSync(join(specDir, "BlockHandoffTrace.tla"), spec);
    writeFileSync(
      join(specDir, "BlockHandoffTraceObserved.tla"),
      [
        "---------------------- MODULE BlockHandoffTraceObserved ----------------------",
        "EXTENDS Naturals, Sequences",
        `Observed == ${toTlaSeq(events)}`,
        "==============================================================================",
        "",
      ].join("\n"),
    );
    writeFileSync(
      join(specDir, "BlockHandoffTrace.cfg"),
      [
        "SPECIFICATION TraceSpec",
        "INVARIANTS",
        "    TracePreviewFitsArea",
        "    TracePausedStaysPaused",
        "    TraceAtomicHandoffNoBlank",
        "    TraceHistoryExactlyOnce",
        "    NotAllMatched",
        "",
      ].join("\n"),
    );
    return await runTlc(
      join(artifacts, `tlc-block-handoff-${name}`),
      "BlockHandoffTrace",
      "BlockHandoffTrace.cfg",
      ["BlockHandoffTrace.tla", "BlockHandoffTraceObserved.tla", "BlockHandoffTrace.cfg"],
      specDir,
    );
  } finally {
    rmSync(specDir, { recursive: true, force: true });
  }
}

function extractMarkerNumbers(text: string, prefix: string): number[] {
  const re = new RegExp(`${prefix}(\\d{2})`, "g");
  const out: number[] = [];
  for (const match of text.matchAll(re)) {
    out.push(Number(match[1]));
  }
  return out;
}

function createGate(): { wait: () => Promise<void>; release: () => void } {
  let done = false;
  let resolveFn!: () => void;
  const promise = new Promise<void>((resolve) => {
    resolveFn = resolve;
  });
  return {
    wait: () => promise,
    release: () => {
      if (done) return;
      done = true;
      resolveFn();
    },
  };
}

describe("BlockHandoffTrace checker", () => {
  test("rejects a blank handoff frame", async () => {
    const run = await checkTraceWithTlc("mutant-blank", [
      { kind: "open", preview: 6, maxRows: 17, paused: true, hasPrior: true },
      { kind: "handoff", committed: 0, hasBlock: false },
      { kind: "final", historyRows: [1, 2, 3], screenRows: [4, 5, 6], expectedRows: 6 },
    ]);
    expect(run.exitCode).not.toBe(0);
    expect(run.output).toContain("Invariant TraceAtomicHandoffNoBlank is violated");
  }, TIMEOUT_MS);

  test("rejects duplicated history rows", async () => {
    const run = await checkTraceWithTlc("mutant-dup", [
      { kind: "open", preview: 4, maxRows: 17, paused: true, hasPrior: true },
      { kind: "handoff", committed: 6, hasBlock: true },
      { kind: "final", historyRows: [1, 2, 1, 2, 3], screenRows: [4, 5, 6], expectedRows: 6 },
    ]);
    expect(run.exitCode).not.toBe(0);
    expect(run.output).toContain("Invariant TraceHistoryExactlyOnce is violated");
  }, TIMEOUT_MS);

  test("rejects an overflowing preview and an unpausing resize", async () => {
    const overflow = await checkTraceWithTlc("mutant-overflow", [
      { kind: "open", preview: 22, maxRows: 17, paused: false, hasPrior: true },
    ]);
    expect(overflow.exitCode).not.toBe(0);
    expect(overflow.output).toContain("Invariant TracePreviewFitsArea is violated");

    const unpause = await checkTraceWithTlc("mutant-unpause", [
      { kind: "open", preview: 6, maxRows: 17, paused: true, hasPrior: true },
      { kind: "open", preview: 12, maxRows: 72, paused: true, hasPrior: true },
    ]);
    expect(unpause.exitCode).not.toBe(0);
    expect(unpause.output).toContain("Invariant TracePausedStaysPaused is violated");
  }, TIMEOUT_MS);
});

describe.skipIf(SKIP_TMUX)("BlockHandoff real-binary driver", () => {
  const scenarios = [
    { name: "table-80x24", kind: "table" as const, width: 80, height: 24, prefix: "HTBL" },
    { name: "code-155x79", kind: "code" as const, width: 155, height: 79, prefix: "HCOD" },
  ];

  for (const scenario of scenarios) {
    test(`validates ${scenario.name} synchronized paint frames across pause and handoff with TLC`, async () => {
      const { FAKE_GATEWAY_MODEL, TmuxSession, hasEmptyComposer, startFakeGateway, turnSettled } = helpers;

      const root = realpathSync(mkdtempSync(join(tmpdir(), `fx-bh-${scenario.name}-`)));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const tracePath = join(root, "trace.log");
      const tapePath = join(root, "session.fxtape");
      const replayDir = join(root, "replay");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      writeFileSync(tracePath, "");
      writeFileSync(stderrPath, "");

      const overflowGate = createGate();
      const closeGate = createGate();

      const makeRow = (i: number) =>
        scenario.kind === "table"
          ? `| ${scenario.prefix}${String(i).padStart(2, "0")} | ${i} |\n`
          : `const ${scenario.prefix}${String(i).padStart(2, "0")} = ${i};\n`;

      const encoder = new TextEncoder();
      const gateway = startFakeGateway([
        () => {
          let closed = false;
          const stop = () => {
            closed = true;
            overflowGate.release();
            closeGate.release();
          };
          return new Response(
            new ReadableStream<Uint8Array>({
              start(controller) {
                const send = (delta: string) => {
                  if (closed) return;
                  try {
                    controller.enqueue(
                      encoder.encode(`data: ${JSON.stringify({ type: "text-delta", id: "bh_1", delta })}\n\n`),
                    );
                  } catch {
                    stop();
                  }
                };
                void (async () => {
                  const opener =
                    scenario.kind === "table"
                      ? "Intro line.\n\n| id | n |\n| --- | --- |\n"
                      : "Intro line.\n\n```zig\n";
                  send(opener);
                  for (let i = 1; i <= 4; i++) send(makeRow(i));
                  await overflowGate.wait();
                  if (closed) return;
                  for (let i = 5; i <= 80; i++) send(makeRow(i));
                  await closeGate.wait();
                  if (closed) return;
                  for (let i = 81; i <= 95; i++) send(makeRow(i));
                  send(scenario.kind === "table" ? "\nHANDOFF_DONE\n" : "```\n\nHANDOFF_DONE\n");
                  if (!closed) {
                    closed = true;
                    controller.enqueue(
                      encoder.encode(
                        `data: ${JSON.stringify({
                          type: "finish",
                          finishReason: { unified: "stop", raw: "stop" },
                          usage: { inputTokens: { total: 4 }, outputTokens: { total: 95 } },
                        })}\n\ndata: [DONE]\n\n`,
                      ),
                    );
                    controller.close();
                  }
                })().catch(() => stop());
              },
              cancel() {
                stop();
              },
            }),
            { headers: { "content-type": "text/event-stream" } },
          );
        },
      ]);

      let session: InstanceType<typeof TmuxSession> | null = null;
      try {
        session = await TmuxSession.create({
          isolated: true,
          cmd: binary,
          cwd: workspace,
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: "fake-bh-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_DISABLE_KEYCHAIN: "1",
            FX_TEST_SKIP_ONBOARDING: "1",
            FX_AUTO_UPGRADE: "0",
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_PERMISSION_MODE: "ask",
            FX_SOUND: "0",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
            FX_TRACE_LOG: tracePath,
            FX_TRACE_SCOPES: "transcript",
            FX_RECORD: tapePath,
            FX_SYNC_UPDATES: "1",
            NO_COLOR: "1",
          },
          width: scenario.width,
          height: scenario.height,
          stderrPath,
        });

        await session.waitForComposer(15_000);
        await session.sendText("Stream the tall block.");

        // Phase 1: wait for initial fitting preview.
        await session.waitForText(`${scenario.prefix}04`, 15_000);

        // Phase 2: release overflow and wait for runtime pause trace signal.
        overflowGate.release();
        await waitForFileState(tracePath, (text: string) => text.includes("tail block preview paused"), 15_000);
        const pauseMatch = /tail block preview paused .*max_rows=(\d+)/.exec(readFileSync(tracePath, "utf8"));
        expect(pauseMatch).not.toBeNull();
        const parsedMax = Number(pauseMatch![1]);
        const pausedTapeCount = (await readWholeTape(tapePath, 5_000)).length;

        const screenPaused = await session.capturePane();
        expect(screenPaused).toContain(`${scenario.prefix}01`);
        expect(screenPaused).toContain(`${scenario.prefix}04`);
        expect(screenPaused).not.toContain(`${scenario.prefix}80`);

        // Phase 3: release closure and wait for turn settle.
        closeGate.release();
        await session.waitForPane(
          (text) => text.includes("HANDOFF_DONE") && turnSettled(text) && hasEmptyComposer(text),
          20_000,
        );

        const finalScreen = await session.capturePane();
        const fullScrollback = await session.captureFullScrollback();
        const settledTapeCount = (await readWholeTape(tapePath, 5_000)).length;
        const finalMarkers = extractMarkerNumbers(fullScrollback, scenario.prefix);
        const screenMarkers = extractMarkerNumbers(finalScreen, scenario.prefix);
        const historyOnlyCount = Math.max(0, finalMarkers.length - screenMarkers.length);
        const historyMarkers = finalMarkers.slice(0, historyOnlyCount);

        // End session cleanly so the recorded tape flushes completely, then replay every synchronized paint.
        await session.kill();
        session = null;

        execFxSync(["replay", tapePath, "--frames-dir", replayDir], {
          cwd: workspace,
          stdio: "pipe",
        });

        const tapeFrames = readTapeFrames(tapePath, { ignoreTruncatedTail: true });
        const joined = joinStdout(tapeFrames);
        const syncEndIndices = [
          ...new Set(
            sequenceOffsets(joined, FRAME_END).map((offset: number) => joined.frames[frameIndexAt(joined, offset)]!.index),
          ),
        ]
          .filter((tapeIndex) => tapeIndex <= settledTapeCount)
          .sort((a, b) => a - b);

        const traceEvents: TraceEvent[] = [];
        let sawFirstBlock = false;
        let sawHandoff = false;
        let handoffFrameCount = 0;

        for (const tapeIndex of syncEndIndices) {
          const gridPath = join(replayDir, "frames", `${String(tapeIndex).padStart(4, "0")}.grid.txt`);
          if (!existsSync(gridPath)) continue;
          const grid = readFileSync(gridPath, "utf8");
          const markers = extractMarkerNumbers(grid, scenario.prefix);
          if (!sawFirstBlock) {
            if (markers.length === 0) continue;
            sawFirstBlock = true;
          }
          if (!sawHandoff && (tapeIndex > pausedTapeCount || grid.includes("HANDOFF_DONE") || grid.includes(`${scenario.prefix}95`))) {
            sawHandoff = true;
          }
          if (!sawHandoff) {
            traceEvents.push({
              kind: "open",
              preview: markers.length,
              maxRows: parsedMax,
              paused: tapeIndex >= pausedTapeCount,
              hasPrior: grid.includes("Intro line."),
            });
          } else {
            handoffFrameCount += 1;
            traceEvents.push({
              kind: "handoff",
              committed: markers.length,
              hasBlock: markers.length > 0,
            });
          }
        }

        expect(sawFirstBlock).toBe(true);
        expect(handoffFrameCount).toBeGreaterThan(0);

        traceEvents.push({
          kind: "final",
          historyRows: historyMarkers,
          screenRows: screenMarkers,
          expectedRows: 95,
        });

        const tlc = await checkTraceWithTlc(scenario.name, traceEvents);
        expect(tlc.output).toContain("Invariant NotAllMatched is violated");
        expect(tlc.output).not.toContain("Invariant TracePreviewFitsArea is violated");
        expect(tlc.output).not.toContain("Invariant TracePausedStaysPaused is violated");
        expect(tlc.output).not.toContain("Invariant TraceAtomicHandoffNoBlank is violated");
        expect(tlc.output).not.toContain("Invariant TraceHistoryExactlyOnce is violated");
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        overflowGate.release();
        closeGate.release();
        if (session) await session.kill();
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    }, TIMEOUT_MS);
  }
});
