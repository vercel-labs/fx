// Normal-screen TTY output stays intact instead of being truncated to a 24x80
// viewport, wiped by a single CSI 2J clear, or dropped when a command exits
// mid-observe across a 5 s poll read.
import { tryParseShellResult } from "../../e2e/tool-result-json";
import type { Fx } from "../fx";
import type { Story } from "../run";

type ShellJson = {
  state?: string;
  exit_code?: number | null;
  error?: string | null;
  output_delta?: string;
  output_truncated?: boolean;
  full_output_handle?: string;
};

const DRAIN_DURATIONS_MS = [4_960, 5_020, 5_080, 5_140, 5_200, 5_260];
const FORBIDDEN_CTRL = /[\x00-\x08\x0b-\x1f\x7f]/;
const REPLAY_HANDLE_RE = /^fx-command-replay-[a-zA-Z0-9._-]+$/;
/// The first digits of the blob's name, in the short handle of large output and in a whole handle.
const BLOB_DIGITS_RE = /-([0-9a-f]{16})(?:[0-9a-f]{48}\.bin)?$/;

const DRAIN_EMITTER_JS = [
  'import { writeSync } from "node:fs";',
  "const durMs = Number(process.argv[2]);",
  "const chunkKb = Number(process.argv[3]);",
  "const sleepMs = Number(process.argv[4]);",
  "const tailKb = Number(process.argv[5]);",
  'const withSgr = process.argv[6] === "1";',
  "const head = process.argv[7];",
  "const tail = process.argv[8];",
  "function writeAll(buf) {",
  "  let off = 0;",
  "  while (off < buf.length) {",
  "    try {",
  "      off += writeSync(1, buf, off, buf.length - off);",
  "    } catch (err) {",
  '      if (err && (err.code === "EAGAIN" || err.code === "EINTR")) { Bun.sleepSync(1); continue; }',
  "      throw err;",
  "    }",
  "  }",
  "}",
  "const unit = Buffer.from(",
  "  withSgr",
  '    ? "\\x1b[32mL0123456789abcdef0123456789abcdef0123456789abcdef0123\\x1b[0m\\n"',
  '    : "L0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcd\\n",',
  ");",
  "const chunk = Buffer.concat(Array.from({ length: Math.max(1, Math.floor((chunkKb * 1024) / unit.length)) }, () => unit));",
  "const tailPad = Buffer.concat(Array.from({ length: Math.max(1, Math.floor((tailKb * 1024) / unit.length)) }, () => unit));",
  'const headBuf = Buffer.from(withSgr ? `\\x1b[32m${head}\\x1b[0m\\n` : `${head}\\n`);',
  'const tailBuf = Buffer.from(withSgr ? `\\x1b[36m${tail}\\x1b[0m\\n` : `${tail}\\n`);',
  "const end = performance.now() + durMs;",
  "writeAll(headBuf);",
  "while (performance.now() < end) {",
  "  writeAll(chunk);",
  "  const rem = end - performance.now();",
  "  if (rem > 0 && sleepMs > 0) Bun.sleepSync(Math.min(sleepMs, rem));",
  "}",
  "writeAll(Buffer.concat([tailPad, tailBuf]));",
  "process.exit(0);",
].join("\n") + "\n";

// Checks whether a framed FXRPLY01 replay blob contains `head` and `tail`
// across frame boundaries (each frame is 1-byte stream + u64le length + bytes).
const CHECK_REPLAY_JS = [
  'import { readFileSync } from "node:fs";',
  "const [path, head, tail] = process.argv.slice(2);",
  "const buf = readFileSync(path);",
  'if (buf.length < 8 || buf.subarray(0, 8).toString("ascii") !== "FXRPLY01") process.exit(2);',
  "const parts = [];",
  "let off = 8;",
  "while (off + 9 <= buf.length) {",
  "  const len = Number(buf.readBigUInt64LE(off + 1));",
  "  off += 9;",
  "  if (off + len > buf.length) break;",
  "  parts.push(buf.subarray(off, off + len));",
  "  off += len;",
  "}",
  "const text = Buffer.concat(parts).toString('utf8');",
  'console.log(JSON.stringify({ head: text.includes(head), tail: text.includes(tail), bytes: text.length }));',
].join("\n") + "\n";

async function replayContains(
  fx: Fx,
  handle: string,
  head: string,
  tail: string,
): Promise<{ head: boolean; tail: boolean; found: boolean }> {
  if (!REPLAY_HANDLE_RE.test(handle)) return { head: false, tail: false, found: false };
  const digits = BLOB_DIGITS_RE.exec(handle)?.[1];
  const expr = digits ? `\\( -name '${handle}*' -o -name '${digits}*' \\)` : `-name '${handle}*'`;
  const loc = await fx.box.run(`find /data/fx -type f ${expr} | head -n 1`);
  const file = loc.out.trim();
  if (loc.code !== 0 || !file) return { head: false, tail: false, found: false };
  const res = await fx.box.run(`bun /data/ws/check-replay.js '${file}' '${head}' '${tail}'`);
  if (res.code !== 0) return { head: false, tail: false, found: true };
  try {
    const parsed = JSON.parse(res.out.trim()) as { head?: boolean; tail?: boolean };
    return { head: parsed.head === true, tail: parsed.tail === true, found: true };
  } catch {
    return { head: false, tail: false, found: true };
  }
}

function buildClearBody(totalBytes: number): string {
  const head = "CLEAR_HEAD\n";
  const tail = "CLEAR_TAIL";
  const parts: string[] = [head];
  let len = head.length;
  let row = 1;
  while (len + tail.length < totalBytes) {
    const chunk = `row-${String(row).padStart(3, "0")}-abcdefghijklmnopqrstuvwxyz\n`;
    const rem = totalBytes - len - tail.length;
    parts.push(chunk.length <= rem ? chunk : "x".repeat(rem));
    len += Math.min(chunk.length, rem);
    row += 1;
  }
  parts.push(tail);
  return parts.join("");
}

function collectToolResults(node: unknown, out: Array<{ id: string; output: string }>): void {
  if (Array.isArray(node)) {
    for (const item of node) collectToolResults(item, out);
    return;
  }
  if (!node || typeof node !== "object") return;
  const obj = node as Record<string, unknown>;
  const id = typeof obj.tool_call_id === "string" ? obj.tool_call_id : typeof obj.toolCallId === "string" ? obj.toolCallId : null;
  if (id && "output" in obj) {
    const raw = obj.output;
    const text =
      typeof raw === "string"
        ? raw
        : raw && typeof raw === "object" && typeof (raw as Record<string, unknown>).value === "string"
          ? String((raw as Record<string, unknown>).value)
          : raw && typeof raw === "object" && typeof (raw as Record<string, unknown>).text === "string"
            ? String((raw as Record<string, unknown>).text)
            : JSON.stringify(raw);
    out.push({ id, output: text });
    return;
  }
  for (const val of Object.values(obj)) collectToolResults(val, out);
}

function parseShellJson(text: string): ShellJson {
  const plain = tryParseShellResult(text);
  if (plain) return plain;
  const start = text.indexOf("{");
  const end = text.lastIndexOf("}");
  if (start < 0 || end < start) return {};
  return JSON.parse(text.slice(start, end + 1)) as ShellJson;
}

async function readLastSessionToolResults(fx: Fx): Promise<Array<{ id: string; output: string }>> {
  const lastRes = await fx.box.run(
    "cd /data/ws && HOME=/data/home FX_HOME=/data/fx FX_SOUND=0 FX_AUTO_UPGRADE=0 /fx/fx session last --json",
  );
  const sid = lastRes.code === 0 ? String((JSON.parse(lastRes.out) as { id?: string }).id ?? "") : "";
  const detailRes = sid
    ? await fx.box.run(
        `cd /data/ws && HOME=/data/home FX_HOME=/data/fx FX_SOUND=0 FX_AUTO_UPGRADE=0 /fx/fx session --id '${sid}' --json`,
      )
    : { out: "{}", code: 1 };
  const detail = detailRes.code === 0 ? JSON.parse(detailRes.out) : {};
  const results: Array<{ id: string; output: string }> = [];
  collectToolResults(detail, results);
  return results;
}

export default [
  {
    name: "TTY-1: colored tty output and a single screen clear stay intact",
    setup: { mode: "full-access" },
    async run(fx, check) {
      const colored200 = Array.from(
        { length: 200 },
        (_, i) => `\x1b[32mline-${String(i + 1).padStart(3, "0")}\x1b[0m\n`,
      ).join("");
      const clearBody = buildClearBody(4_553);
      await fx.box.write("/data/ws/colored-200.txt", colored200);
      await fx.box.write("/data/ws/clear-4553.txt", `${clearBody}\x1b[2J\x1b[H`);

      fx.model.calls("shell", {
        request: { action: "run", tty: true, profile: "clean", command: "cat colored-200.txt", yield_time_ms: 5_000 },
      });
      fx.model.calls("shell", {
        request: { action: "run", tty: true, profile: "clean", command: "cat clear-4553.txt", yield_time_ms: 5_000 },
      });
      fx.model.says("ALL DONE");

      await fx.open();
      await fx.type("Run both tty checks.");
      await fx.until("trace.prompt_finish", 1, 60);
      await fx.shows("ALL DONE", 15);
      await fx.box.waitFor("grep -q action=EndTurn /box/run/trace", 30);
      await fx.look();

      const reqs = fx.all("model.request");
      const delta200 = reqs.length >= 2 ? Number(reqs[1]!.data.bytes) - Number(reqs[0]!.data.bytes) : 0;
      const deltaClear = reqs.length >= 3 ? Number(reqs[2]!.data.bytes) - Number(reqs[1]!.data.bytes) : 0;
      check.way(
        `the model got 3 requests with +${delta200} B (200 lines) and +${deltaClear} B (4,553 B + CSI 2J)`,
        reqs.length === 3 && delta200 >= 1_800 && deltaClear >= 4_553,
      );

      const results = await readLastSessionToolResults(fx);
      const first = parseShellJson(results[0]?.output ?? "");
      const second = parseShellJson(results[1]?.output ?? "");

      const out200 = first.output_delta ?? "";
      const all200 =
        !out200.includes("\x1b") &&
        Array.from({ length: 200 }, (_, i) => `line-${String(i + 1).padStart(3, "0")}`).every((l) => out200.includes(l));
      check.result(
        `200 colored lines kept (n=${results.length}, len=${out200.length}, trunc=${String(first.output_truncated)})`,
        all200 && !first.output_truncated,
      );

      const outClear = second.output_delta ?? "";
      const keptClear = !outClear.includes("\x1b") && outClear.replace(/\n+$/, "") === clearBody;
      check.result(
        `4,553 B before CSI 2J kept (len=${outClear.length}, trunc=${String(second.output_truncated)})`,
        keptClear && !second.output_truncated,
      );

      const trace = await fx.box.read("/box/run/trace");
      const cleanEvents = [...trace.matchAll(/\[shell\] event=tty_observe_project_v1 [^\n]*mode=clean[^\n]*trunc=false/g)];
      check.way(`trace logged ${cleanEvents.length} clean non-truncated tty projections (expected 2)`, cleanEvents.length === 2);

      check.tree(`
        turn
          step 1
            chat saved
            request sent
            model answered: tool-calls
            tool shell
              permission: once
              tool starts
              tool ends
          step 2
            chat saved
            request sent
            model answered: tool-calls
            tool shell
              permission: once
              tool starts
              tool ends
          step 3
            chat saved
            request sent
            model answered: stop
          turn ends
      `);
      check.screens(await fx.screens(), ["Working", "ALL DONE"]);
    },
  },
  {
    name: "TTY-2: exiting a streaming tty command mid-observe keeps its tail line",
    setup: { mode: "full-access", settings: { session_titles: false } },
    async run(fx, check) {
      await fx.box.write("/data/ws/emit-drain.js", DRAIN_EMITTER_JS);
      await fx.box.write("/data/ws/check-replay.js", CHECK_REPLAY_JS);
      const bunBin = (await fx.box.run("command -v bun")).out.trim() || "/usr/bin/bun";

      for (const [i, durMs] of DRAIN_DURATIONS_MS.entries()) {
        fx.model.calls("shell", {
          request: {
            action: "run",
            tty: true,
            profile: "clean",
            command: `${bunBin} emit-drain.js ${durMs} 8 5 192 ${i % 2} DRAIN_HEAD_${i} DRAIN_TAIL_${i}`,
            yield_time_ms: 5_000,
          },
        });
      }
      fx.model.says("DRAIN DONE");

      await fx.open();
      await fx.type("Run the 5s tty drain sweep.");
      // Poll with later=false (default) so the Mac virtual clock does not leap
      // past the 5 s yield_time_ms while the child emitter writes in real time.
      for (let step = 1; step <= DRAIN_DURATIONS_MS.length; step += 1) {
        const ok = await fx.box.waitFor(
          `[ "$(grep -cF '"name":"request"' /box/run/seen 2>/dev/null || echo 0)" -ge ${step + 1} ]`,
          30,
        );
        if (!ok) break;
      }
      await fx.box.waitFor("grep -q 'event=prompt_finish ' /box/run/trace", 30);
      await fx.shows("DRAIN DONE", 15);
      await fx.box.waitFor("grep -q action=EndTurn /box/run/trace", 30);
      await fx.look();

      const reqs = fx.all("model.request");
      const expectedReqs = DRAIN_DURATIONS_MS.length + 1;
      check.way(`the model got ${reqs.length} requests (expected ${expectedReqs})`, reqs.length === expectedReqs);

      const results = await readLastSessionToolResults(fx);
      let completed = 0;
      const missingHead: string[] = [];
      const missingTail: string[] = [];
      const missingHandle: string[] = [];
      const badExit: string[] = [];
      const leakedCtrl: string[] = [];

      for (const [i, durMs] of DRAIN_DURATIONS_MS.entries()) {
        const parsed = parseShellJson(results[i]?.output ?? "");
        const delta = parsed.output_delta ?? "";
        if (FORBIDDEN_CTRL.test(delta)) leakedCtrl.push(`${i}`);
        if (parsed.state !== "completed") continue;
        completed += 1;
        if (parsed.error != null || parsed.exit_code !== 0) {
          badExit.push(`${i}(code=${String(parsed.exit_code)},err=${String(parsed.error)})`);
        }
        const head = `DRAIN_HEAD_${i}`;
        const tail = `DRAIN_TAIL_${i}`;
        let hasHead = delta.includes(head);
        let hasTail = delta.includes(tail);
        if (parsed.output_truncated === true) {
          const handle = parsed.full_output_handle ?? "";
          if (!handle) {
            missingHandle.push(`${i}`);
          } else {
            const replay = await replayContains(fx, handle, head, tail);
            if (!replay.found) missingHandle.push(`${i}(missing-file)`);
            hasHead ||= replay.head;
            hasTail ||= replay.tail;
          }
        }
        if (!hasHead) missingHead.push(`${head}@${durMs}ms`);
        if (!hasTail) missingTail.push(`${tail}@${durMs}ms`);
      }

      check.result(
        `all completed drain cases kept HEAD and TAIL (completed=${completed}/${DRAIN_DURATIONS_MS.length}, missingTail=[${missingTail.join(", ")}], missingHead=[${missingHead.join(", ")}], badExit=[${badExit.join(", ")}], missingHandle=[${missingHandle.join(", ")}], leakedCtrl=[${leakedCtrl.join(", ")}])`,
        results.length === DRAIN_DURATIONS_MS.length &&
          completed >= 2 &&
          missingHead.length === 0 &&
          missingTail.length === 0 &&
          missingHandle.length === 0 &&
          badExit.length === 0 &&
          leakedCtrl.length === 0,
      );

      const trace = await fx.box.read("/box/run/trace");
      const cleanEvents = [...trace.matchAll(/\[shell\] event=tty_observe_project_v1 [^\n]*mode=clean[^\n]*trunc=false/g)];
      check.way(
        `trace logged ${cleanEvents.length} clean non-truncated tty projections (expected >= ${DRAIN_DURATIONS_MS.length})`,
        cleanEvents.length >= DRAIN_DURATIONS_MS.length,
      );

      const steps = DRAIN_DURATIONS_MS.map(
        (_, i) => `
          step ${i + 1}
            chat saved
            request sent
            model answered: tool-calls
            tool shell
              permission: once
              tool starts
              tool ends`,
      ).join("");
      check.tree(`
        turn${steps}
          step ${DRAIN_DURATIONS_MS.length + 1}
            chat saved
            request sent
            model answered: stop
          turn ends
      `);
      check.screens(await fx.screens(), ["Working", "DRAIN DONE"]);
    },
  },
] satisfies Story[];
