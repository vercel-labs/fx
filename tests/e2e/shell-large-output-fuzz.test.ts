// Random command output around the sizes where fx starts to cut it. For each
// case: the result fits its limit, its numbers add up, and the handle reads
// every byte back.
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
// The beginning and the end stop at the end of a word: at one of these bytes.
const WORD_ENDS = Buffer.from(" \t\r\n\"',{}");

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
  marker: (rng) => Buffer.from(`\n... ${between(rng, 0, 20_000)} bytes omitted ...\n`),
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

/// How many bytes fx writes for the first `n` bytes of the output, for each `n`,
/// read from the saved text, in which every unsafe byte is an escape.
function writtenSizes(saved: string[], size: number): Uint32Array {
  const sizes = new Uint32Array(size + 1);
  let at = 0;
  let written = 0;
  const add = (raw: number, cost: number) => {
    for (let i = 0; i < raw; i += 1) sizes[++at] = i === raw - 1 ? (written += cost) : written;
  };
  for (const text of saved) {
    for (const m of text.matchAll(/\\x[0-9a-f]{2}|\\u\{[0-9a-f]+\}|[^\\]+/g)) {
      if (m[0].startsWith("\\")) add(unescape(m[0]).length, m[0].length);
      else for (let left = Buffer.byteLength(m[0]); left > 0; left -= 1) add(1, 1);
    }
  }
  expect(at, "bytes behind the saved text").toBe(size);
  return sizes;
}

/// The most bytes that fit at each side, before fx goes back to a word's end.
/// `rest` is the size of everything else in the result, without `escaped`.
function fittingSide(all: Buffer, sizes: Uint32Array, rest: number): number {
  const inside = (at: number) => at > 0 && at < all.length && (all[at]! & 0xc0) === 0x80;
  let low = 0;
  let high = SHOWN;
  while (low < high) {
    const side = (low + high + 1) >> 1;
    let head = side;
    let tail = all.length - side;
    while (inside(head)) head -= 1;
    while (inside(tail)) tail += 1;
    const plain = isText(all.subarray(0, head)) && isText(all.subarray(tail));
    const written = plain ? head + all.length - tail : sizes[head]! + sizes[all.length]! - sizes[tail]! + " escaped".length;
    if (rest + written <= SHOWN) low = side; else high = side - 1;
  }
  return low;
}

/// Whether both parts stop at the last word's end that fits. The fitting size
/// is right to a few bytes: fx also counts digits and whole characters.
function wordEndProblem(all: Buffer, head: number, tail: number, side: number): string | undefined {
  const isEnd = (byte: number) => WORD_ENDS.includes(byte);
  const near = Array.from({ length: 33 }, (_, i) => side - 16 + i);
  const heads = near.map((fits) => {
    let at = fits - 1;
    while (at > 0 && !isEnd(all[at]!)) at -= 1;
    return Math.max(0, at);
  });
  const tails = near.map((fits) => {
    const at = all.subarray(all.length - fits).findIndex(isEnd);
    return at < 0 ? 0 : fits - at;
  });
  if (!heads.includes(head)) return `the beginning has ${head} bytes, and must have ${[...new Set(heads)].join(" or ")}`;
  if (!tails.includes(tail)) return `the end has ${tail} bytes, and must have ${[...new Set(tails)].join(" or ")}`;
  return undefined;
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

    const parsed = parseShellResult(raw);
    const bytes = Buffer.byteLength(raw);
    const handle = parsed.full_output_handle;
    expect(parsed.state).toBe("completed");
    expect(parsed.exit_code).toBe(c.exit);
    // fx writes a broken byte as an escape, so none is replaced on the way.
    expect(raw.includes("\ufffd"), "the result is valid UTF-8").toBe(false);
    expect(raw.includes("\0"), "the result has no NUL").toBe(false);
    if (handle) expect(handle).toMatch(/^fx-command-replay-[0-9a-f]{12}-[0-9a-f]{16}$/);

    // The two streams race, so what fx saved gives their order.
    const saved = pages.join("");
    const runs = [...saved.matchAll(/\[(stdout|stderr)\]\n([\s\S]*?)\n\[\/\1\]\n/g)];
    const all = handle ? Buffer.concat(runs.map((r) => unescape(r[2]!))) : sent;
    if (handle) {
      expect(ended, "the pages end").toBe(true);
      expect(runs.map((r) => r[0]).join("") === saved, "the pages hold nothing else").toBe(true);
      for (const stream of ["stdout", "stderr"]) {
        const read = Buffer.concat(runs.filter((r) => r[1] === stream).map((r) => unescape(r[2]!)));
        const wrote = Buffer.concat(c.parts.filter((part) => part.stream === stream).map((part) => part.bytes));
        expect(read.equals(wrote), `the handle reads all of ${stream}: ${read.length} of ${wrote.length} bytes`).toBe(true);
      }
    }

    // How long the whole result is, if fx does not cut it.
    const text = isText(all);
    const shownWhole = text ? all.length : runs.reduce((sum, r) => sum + Buffer.byteLength(r[2]!), 0);
    const header = `state=completed exit_code=${c.exit} duration_ms=${parsed.duration_ms}${text ? "" : ` escaped handle=${handle}`}\noutput:\n`;
    if (!parsed.output_truncated) {
      expect(bytes, "a whole result").toBeLessThanOrEqual(LIMIT);
      expect(raw.slice(0, header.length)).toBe(header);
      expect(parsed.notice).toBeUndefined();
      const shown = text ? Buffer.from(parsed.output_delta) : unescape(parsed.output_delta);
      if (handle || c.parts.length === 1) expect(shown.equals(all), "a whole result has every byte").toBe(true);
      else expect(sorted(shown).equals(sorted(all)), "a whole result has every byte of both streams").toBe(true);
      return "whole";
    }
    expect(header.length + shownWhole, "only a result over the limit is cut").toBeGreaterThan(LIMIT);
    expect(bytes, "a cut result").toBeLessThanOrEqual(SHOWN);
    expect(Number(/^(\d+) bytes of output: only its beginning and its end are below, /.exec(parsed.notice ?? "")?.[1]), "bytes in the notice").toBe(c.size);
    const read = (part: string) => (parsed.output_terminal_safe ? unescape(part) : Buffer.from(part));
    const sizes = writtenSizes(runs.map((r) => r[2]!), all.length);
    // The output can hold its own markers: one of them must fit exactly.
    const problems = [...parsed.output_delta.matchAll(/\n\.\.\. (\d+) bytes omitted \.\.\.(?=\n)/g)].map((mark) => {
      const head = read(parsed.output_delta.slice(0, mark.index));
      const tail = read(parsed.output_delta.slice(mark.index + mark[0].length + 1));
      if (head.length + Number(mark[1]) + tail.length !== c.size) return `${head.length} + ${mark[1]} + ${tail.length} is not ${c.size}`;
      if (!all.subarray(0, head.length).equals(head)) return "not the real beginning";
      if (!all.subarray(all.length - tail.length).equals(tail)) return "not the real end";
      const rest = bytes - Buffer.byteLength(parsed.output_delta) - (parsed.output_terminal_safe ? " escaped".length : 0) + mark[0].length + 1;
      const side = fittingSide(all, sizes, rest);
      const hasEnds = [all.subarray(side - 200, side - 16), all.subarray(all.length - side + 16, all.length - side + 200)].every((part) => part.some((byte) => WORD_ENDS.includes(byte)));
      if (hasEnds && !parsed.output_terminal_safe && isText(all) && bytes <= 3.6 * 1024) return `only ${bytes} bytes, with word ends near both cuts`;
      return wordEndProblem(all, head.length, tail.length, side);
    });
    expect(problems.includes(undefined), `${problems.join("; ")}:\n${parsed.output_delta.slice(0, 300)}`).toBe(true);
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
