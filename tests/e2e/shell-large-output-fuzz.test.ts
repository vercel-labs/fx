// Random command output around the sizes where fx starts to cut it. For each
// case: what the model reads fits its limit, its numbers add up, the saved chat
// has the whole result, and the handle reads every byte back.
import { describe, expect, test } from "bun:test";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { FX_BIN, runFx } from "../evals/eval-helpers";
import { cleanupFixture, createFixture, fxEnv, gwToolResults, sseCalls, traceTail } from "./deferred-shell-helpers";
import { fakeGatewayFinalText, startDynamicFakeGateway } from "./tmux-helpers";
import { parseShellResult } from "./tool-result-json";

const BIN = process.env.FX_TEST_BIN ?? FX_BIN;
const LIMIT = 16 * 1024;
const SHOWN = 4 * 1024;

function envNumber(name: string, fallback: number): number {
  const raw = process.env[name]?.trim();
  if (!raw) return fallback;
  const value = Number(raw);
  if (!Number.isSafeInteger(value) || value < 0) throw new Error(`Invalid ${name}: ${JSON.stringify(raw)}`);
  return value;
}

const SEED = envNumber("FX_SHELL_LARGE_FUZZ_SEED", 0x1a26_0001);
const COUNT = envNumber("FX_SHELL_LARGE_FUZZ_COUNT", 28);

function mulberry32(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b_79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4_294_967_296;
  };
}

type Rng = () => number;
const between = (rng: Rng, low: number, high: number) => low + Math.floor(rng() * (high - low + 1));
const pick = <T,>(rng: Rng, items: readonly T[]): T => items[Math.floor(rng() * items.length)]!;

// What a case is made of. No piece holds a backslash, so an escape in what fx
// shows always stands for a byte of the output.
const PIECES: Record<string, (rng: Rng) => Buffer> = {
  line: (rng) => Buffer.from(`line ${between(rng, 0, 99_999)} ${"abcdefgh ".repeat(between(rng, 0, 9))}\n`),
  crlf: (rng) => Buffer.from(`row ${between(rng, 0, 99_999)}\r\n`),
  wide: (rng) => Buffer.from(pick(rng, ["\u00e9", "\u4e2d\u6587", "\u{1f600}", "\u00df\u20ac\n", "e\u0301", "\u{1f469}\u200d\u{1f4bb}"]).repeat(between(rng, 1, 40))),
  long: (rng) => Buffer.from(pick(rng, ["z", "0123456789", "\u20ac"]).repeat(between(rng, 200, 3_000))),
  color: (rng) => Buffer.from(`\x1b[${between(rng, 30, 37)}mcolor\x1b[0m\x1b]0;title\x07\n`),
  nul: () => Buffer.from([0x61, 0x00, 0x62, 0x0a]),
  broken: (rng) => Buffer.from(pick(rng, [[0xff, 0xfe], [0xc3], [0xe4, 0xb8], [0xf0, 0x9f, 0x98], [0x80, 0x80], [0xed, 0xa0, 0x80]])),
  marker: (rng) => Buffer.from(`\n... ${between(rng, 0, 20_000)} bytes omitted${pick(rng, ["", "; use read_tool_result with handle for exact output"])} ...\n`),
  notice: () => Buffer.from("\noutput:\nnotice: 7 bytes of output: only its beginning and its end are below, no\n"),
};
const MIXES: ReadonlyArray<readonly string[]> = [
  ["line"], ["line", "crlf"], ["wide"], ["wide", "line"], ["long"], ["long", "wide"], ["color", "line"],
  ["nul", "line", "line", "line"], ["broken", "line", "wide"], ["marker", "notice", "line"], Object.keys(PIECES),
];
// Sizes: around the limit, around the shown part, plainly large, around the
// old limit, and more than fx keeps in memory for one result.
const SIZES: ReadonlyArray<(rng: Rng) => number> = [
  (rng) => LIMIT - 52 + between(rng, -6, 6),
  (rng) => LIMIT + between(rng, -300, 300),
  (rng) => SHOWN + between(rng, -400, 400),
  (rng) => between(rng, LIMIT, 3 * LIMIT),
  (rng) => 64 * 1024 + between(rng, -200, 200),
  (rng) => between(rng, 70_000, 180_000),
];

type Part = { stream: "stdout" | "stderr"; bytes: Buffer };

function makeCase(index: number) {
  const seed = (SEED + index * 7_919) >>> 0;
  const rng = mulberry32(seed);
  const mix = MIXES[index % MIXES.length]!;
  const size = SIZES[index % SIZES.length]!(rng);
  const mixed = index % 4 === 3;
  const count = mixed ? between(rng, 2, 4) : 1;
  const parts: Part[] = [];
  for (let n = 0, left = size; n < count; n += 1) {
    const want = n === count - 1 ? left : Math.floor(size / count);
    const pieces: Buffer[] = [];
    let have = 0;
    while (have < want) {
      const piece = PIECES[pick(rng, mix)]!(rng);
      // The last bytes are plain, so a case has exactly its size.
      const next = have + piece.length > want ? Buffer.alloc(want - have, "=") : piece;
      pieces.push(next);
      have += next.length;
    }
    parts.push({ stream: mixed && n % 2 === 1 ? "stderr" : "stdout", bytes: Buffer.concat(pieces) });
    left -= want;
  }
  return { index, seed, mix, size, parts, exit: pick(rng, [0, 0, 1, 3, 42, 255]) };
}

/// The bytes behind text in which fx wrote unsafe bytes as escapes.
function unescape(text: string): Buffer {
  const parts: Buffer[] = [];
  let from = 0;
  for (const m of text.matchAll(/\\x([0-9a-f]{2})|\\u\{([0-9a-f]+)\}/g)) {
    parts.push(Buffer.from(text.slice(from, m.index)));
    parts.push(m[1] ? Buffer.from([Number.parseInt(m[1], 16)]) : Buffer.from(String.fromCodePoint(Number.parseInt(m[2]!, 16))));
    from = m.index + m[0].length;
  }
  parts.push(Buffer.from(text.slice(from)));
  return Buffer.concat(parts);
}

/// Where the model's view of `output` cuts, for a header of `header` bytes: both
/// sides get the same room, and stop at a line break within 512 bytes of the cut.
function cutsOf(output: Buffer, header: number): { head: number; tail: number } {
  const room = Math.floor((SHOWN - header - "\n... 18446744073709551615 bytes omitted ...\n".length) / 2);
  const inside = (at: number) => (output[at]! & 0xc0) === 0x80;
  let head = room;
  let tail = output.length - room;
  while (inside(head)) head -= 1;
  while (inside(tail)) tail += 1;
  const lineEnd = output.subarray(head - 512, head).lastIndexOf("\n");
  const lineStart = output.subarray(tail, tail + 512).indexOf("\n");
  if (lineEnd >= 0) head += lineEnd - 512;
  if (lineStart >= 0) tail += lineStart + 1;
  return { head, tail: output.length - tail };
}

const sorted = (bytes: Buffer) => Buffer.from(bytes).sort();
const isText = (bytes: Buffer) => !bytes.includes(0) && Buffer.from(bytes.toString("utf8")).equals(bytes);

async function runCase(c: ReturnType<typeof makeCase>) {
  const f = createFixture(`slof-${c.index}`);
  writeFileSync(join(f.home, ".fx", "settings.json"), '{"session_titles":false}\n');
  const commands = c.parts.map((part, n) => {
    writeFileSync(join(f.workspace, `part_${n}`), part.bytes);
    return `cat part_${n}${part.stream === "stderr" ? " >&2" : ""}`;
  });
  const sent = Buffer.concat(c.parts.map((part) => part.bytes));
  let raw = "";
  let failed: unknown;
  let ended = false;
  const pages: string[] = [];

  const answer = (body: string): Response => {
    const results = gwToolResults(body);
    if (results.length === 0) {
      return sseCalls([{ id: "run", name: "shell", input: { action: "run", profile: "clean", command: `${commands.join("; ")}; exit ${c.exit}`, yield_time_ms: 30_000 } }]);
    }
    let start = 1;
    if (raw === "") raw = results[0]!.outputText;
    else {
      const page = /^<command_output handle="[^"]+" start_byte="(\d+)" end_byte="(\d+)" total_bytes="(\d+)">\n([\s\S]*)<\/command_output>$/.exec(results.at(-1)!.outputText);
      if (!page) throw new Error(`not a page: ${results.at(-1)!.outputText.slice(0, 200)}`);
      expect(Buffer.byteLength(results.at(-1)!.outputText), "size of a page").toBeLessThanOrEqual(64 * 1024);
      expect(Buffer.byteLength(page[4]!), "a page has the bytes it names").toBe(Number(page[2]) - Number(page[1]) + 1);
      pages.push(page[4]!);
      start = Number(page[2]) + 1;
      if (start > Number(page[3])) { ended = true; return fakeGatewayFinalText("ALL_DONE"); }
    }
    const handle = parseShellResult(raw).full_output_handle;
    if (!handle) return fakeGatewayFinalText("ALL_DONE");
    return sseCalls([{ id: `page_${start}`, name: "read_tool_result", input: { handle, start_byte: start, byte_count: 65_536 } }]);
  };
  const gateway = startDynamicFakeGateway((body) => {
    if (failed === undefined) try { return answer(body); } catch (error) { failed = error; }
    return fakeGatewayFinalText("STOPPED");
  });

  try {
    const res = await runFx(["ask", "--json", "--full-access", "Do it."], {
      bin: BIN, cwd: f.workspace, timeoutMs: 60_000, env: fxEnv(f, gateway, { FX_HOME: join(f.home, ".fx") }),
    });
    if (failed !== undefined) throw failed;
    expect(res.code, res.stderr.slice(-1_000)).toBe(0);

    const { session_id: session } = JSON.parse(res.stdout) as { session_id: string };
    const kept = await runFx(["session", "--id", session, "--json"], {
      bin: BIN, cwd: f.workspace, timeoutMs: 60_000, env: { HOME: f.home, FX_HOME: join(f.home, ".fx"), FX_SOUND: "0", FX_AUTO_UPGRADE: "0" },
    });
    expect(kept.code, kept.stderr.slice(-1_000)).toBe(0);
    const whole: string = JSON.parse(kept.stdout).history[0].execution.tool_steps[0].tool_results[0].output;

    const parsed = parseShellResult(raw);
    const bytes = Buffer.byteLength(raw);
    const handle = parsed.full_output_handle;
    expect(parsed.state).toBe("completed");
    expect(parsed.exit_code).toBe(c.exit);
    // fx writes a broken byte as an escape, so none is replaced on the way.
    expect(raw.includes("\ufffd"), "the result is valid UTF-8").toBe(false);
    expect(raw.includes("\0"), "the result has no NUL").toBe(false);

    // The two streams race, so what fx saved gives their order.
    const saved = pages.join("");
    const runs = [...saved.matchAll(/\[(stdout|stderr)\]\n([\s\S]*?)\n\[\/\1\]\n/g)];
    const all = handle ? Buffer.concat(runs.map((r) => unescape(r[2]!))) : sent;
    if (handle) {
      expect(ended, "the pages end").toBe(true);
      expect(runs.map((r) => r[0]).join("") === saved, "the pages hold nothing else").toBe(true);
      for (const stream of ["stdout", "stderr"]) {
        const got = Buffer.concat(runs.filter((r) => r[1] === stream).map((r) => unescape(r[2]!)));
        const wrote = Buffer.concat(c.parts.filter((part) => part.stream === stream).map((part) => part.bytes));
        expect(got.equals(wrote), `the handle reads all of ${stream}: ${got.length} of ${wrote.length} bytes`).toBe(true);
      }
    }

    // The saved chat has the whole result, or both ends of very large output.
    const full = parseShellResult(whole);
    const body = Buffer.from(full.output_delta);
    const read = (part: string) => (full.output_terminal_safe ? unescape(part) : Buffer.from(part));
    expect(full.notice, "the saved result has no notice").toBeUndefined();
    expect(full.output_terminal_safe === true || isText(all) || full.output_truncated === true, "unsafe bytes are written as escapes").toBe(true);
    let least = body.length;
    let most = body.length;
    if (!full.output_truncated) {
      const shown = read(full.output_delta);
      if (handle || c.parts.length === 1) expect(shown.equals(all), "the saved result has every byte").toBe(true);
      else expect(sorted(shown).equals(sorted(all)), "the saved result has every byte of both streams").toBe(true);
    } else {
      // The output can hold markers of its own: the real one fits.
      const real = [...full.output_delta.matchAll(/\n\.\.\. (\d+) bytes omitted; use read_tool_result with handle for exact output \.\.\.\n/g)].find((mark) => {
        const head = read(full.output_delta.slice(0, mark.index));
        const tail = read(full.output_delta.slice(mark.index + mark[0].length));
        return head.length + Number(mark[1]) + tail.length === c.size && all.subarray(0, head.length).equals(head) && all.subarray(all.length - tail.length).equals(tail);
      });
      expect(real, "the saved result says how much it left out").toBeDefined();
      // The model reads the size of the saved copy, which has a few bytes more for each write.
      least = Math.max(body.length, c.size);
      most = Math.ceil(least * 1.01) + 64 * (c.parts.length + 1);
    }

    if (Buffer.byteLength(whole) <= LIMIT && !full.output_truncated) {
      expect(raw === whole, "the model reads a small result as it is").toBe(true);
      return "whole";
    }
    expect(bytes, "a large result").toBeLessThanOrEqual(SHOWN);
    expect(bytes, "a large result uses its room").toBeGreaterThanOrEqual(SHOWN - 2 * 512 - 64);
    expect(handle).toMatch(/^fx-command-replay-[0-9a-f]{12}-[0-9a-f]{16}$/);
    expect(parsed.output_truncated).toBe(true);
    expect(parsed.output_terminal_safe).toBe(full.output_terminal_safe);
    const total = Number(/^(\d+) bytes of output: only its beginning and its end are below, /.exec(parsed.notice ?? "")?.[1]);
    expect(total >= least && total <= most, `the notice names ${total} bytes, not ${least} to ${most}`).toBe(true);
    const cuts = cutsOf(body, raw.indexOf("\noutput:\n") + "\noutput:\n".length);
    // Again, one of the markers must fit exactly.
    const fits = [...parsed.output_delta.matchAll(/\n\.\.\. (\d+) bytes omitted \.\.\.(?=\n)/g)].some((mark) => {
      const head = Buffer.from(parsed.output_delta.slice(0, mark.index));
      const tail = Buffer.from(parsed.output_delta.slice(mark.index + mark[0].length + 1));
      return head.length === cuts.head && tail.length === cuts.tail && head.length + Number(mark[1]) + tail.length === total &&
        body.subarray(0, head.length).equals(head) && body.subarray(body.length - tail.length).equals(tail);
    });
    expect(fits, `beginning ${cuts.head} + omitted + end ${cuts.tail} = ${total}:\n${parsed.output_delta.slice(0, 300)}`).toBe(true);
    return "cut";
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    throw new Error(`case ${c.index} seed=0x${c.seed.toString(16)} size=${c.size} mix=${c.mix} parts=${c.parts.length} exit=${c.exit}: ${message}\n${traceTail(f.tracePath, 5)}`);
  } finally {
    gateway.stop();
    cleanupFixture(f);
  }
}

describe(`large shell output fuzz (seed=0x${SEED.toString(16)}, count=${COUNT})`, () => {
  test(`${COUNT} random outputs keep their limits, their numbers and every byte`, async () => {
    const seen = { whole: 0, cut: 0 };
    const failures: string[] = [];
    for (let i = 0; i < COUNT; i += 4) {
      const batch = Array.from({ length: Math.min(4, COUNT - i) }, (_, n) => runCase(makeCase(i + n)));
      for (const one of await Promise.allSettled(batch)) {
        if (one.status === "fulfilled") seen[one.value as keyof typeof seen] += 1;
        else failures.push(String(one.reason?.message ?? one.reason));
      }
    }
    expect(failures.length, `${failures.length} of ${COUNT} cases failed:\n${failures.join("\n\n")}`).toBe(0);
    // Both sides of the limit were tried.
    if (COUNT >= 20) {
      expect(seen.whole).toBeGreaterThan(3);
      expect(seen.cut).toBeGreaterThan(8);
    }
  }, 180_000);
});
