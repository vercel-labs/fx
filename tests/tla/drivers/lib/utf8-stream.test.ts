// Checks the UTF-8 stream helper that the drivers and e2e tests share: a
// character split between two chunks comes out whole, and a stream that ends
// inside a character ends with U+FFFD. It also checks that no driver or e2e
// file decodes a read chunk with a decoder that is not streaming.
//
//   bun test ./tests/tla/drivers/lib/utf8-stream.test.ts

import { expect, test } from "bun:test";
import { readdirSync, readFileSync } from "node:fs";
import { join, relative } from "node:path";
import { Utf8Stream, readChildText } from "../../../e2e/utf8-stream";

const encoder = new TextEncoder();

function decodeChunks(chunks: Uint8Array[]): string {
  const utf8 = new Utf8Stream();
  let text = "";
  for (const chunk of chunks) text += utf8.push(chunk);
  return text + utf8.end();
}

function streamOf(chunks: Uint8Array[]): ReadableStream<Uint8Array> {
  return new ReadableStream({
    start(controller) {
      for (const chunk of chunks) controller.enqueue(chunk);
      controller.close();
    },
  });
}

test("a character split across two chunks comes out whole", () => {
  const bytes = encoder.encode("é!");
  expect(decodeChunks([bytes.slice(0, 1), bytes.slice(1)])).toBe("é!");
});

test("a character split across three chunks comes out whole", () => {
  const bytes = encoder.encode("€");
  expect(decodeChunks([bytes.slice(0, 1), bytes.slice(1, 2), bytes.slice(2)])).toBe("€");
});

test("a stream that ends inside a character ends with U+FFFD", () => {
  expect(decodeChunks([encoder.encode("ok"), new Uint8Array([0xc3])])).toBe("ok\uFFFD");
});

test("a child's stdout and stderr keep their characters when their chunks alternate", async () => {
  const eAcute = encoder.encode("é");
  const euro = encoder.encode("€");
  let stdout = "";
  let stderr = "";
  await readChildText(
    { stdout: streamOf([eAcute.slice(0, 1), eAcute.slice(1)]), stderr: streamOf([euro.slice(0, 1), euro.slice(1)]) },
    (text) => { stdout += text; },
    (text) => { stderr += text; },
  );
  expect(stdout).toBe("é");
  expect(stderr).toBe("€");
});

test("readChildText ends a stdout that stops inside a character with U+FFFD", async () => {
  let stdout = "";
  let stderr = "";
  await readChildText(
    { stdout: streamOf([encoder.encode("ok"), new Uint8Array([0xc3])]), stderr: streamOf([encoder.encode("err\n")]) },
    (text) => { stdout += text; },
    (text) => { stderr += text; },
  );
  expect(stdout).toBe("ok\uFFFD");
  expect(stderr).toBe("err\n");
});

test("readChildText ends a stderr that stops inside a character with U+FFFD", async () => {
  let stdout = "";
  let stderr = "";
  await readChildText(
    { stdout: streamOf([encoder.encode("ok\n")]), stderr: streamOf([encoder.encode("err"), new Uint8Array([0xc3])]) },
    (text) => { stdout += text; },
    (text) => { stderr += text; },
  );
  expect(stdout).toBe("ok\n");
  expect(stderr).toBe("err\uFFFD");
});

const REPO = join(import.meta.dir, "../../../..");
const SCANNED = ["tests/tla/drivers", "tests/e2e"];
/// The lines that split a character across chunks: a fresh decoder's output appended per chunk, or a reused decoder given a read chunk, named value or chunk, without { stream: true }. A decode of a whole buffer, such as a record's bytes, does not match.
const PER_CHUNK: readonly RegExp[] = [
  /\+= new TextDecoder\(\)\.decode\(/,
  /\bdecoder\.decode\((?:\w+\.)*(?:value|chunk)\)/,
];

/// The file:line of each line that decodes a chunk per chunk, the pattern that splits a character.
function perChunkDecodes(): string[] {
  const found: string[] = [];
  for (const dir of SCANNED) {
    for (const name of readdirSync(join(REPO, dir), { recursive: true }) as string[]) {
      if (!/\.(ts|mjs|js)$/.test(name) || name.includes("node_modules")) continue;
      const path = join(REPO, dir, name);
      if (path === import.meta.path) continue;
      readFileSync(path, "utf8").split("\n").forEach((line, index) => {
        if (PER_CHUNK.some((pattern) => pattern.test(line))) found.push(`${relative(REPO, path)}:${index + 1}`);
      });
    }
  }
  return found;
}

test("no driver or e2e file decodes a read chunk without { stream: true }", () => {
  expect(perChunkDecodes()).toEqual([]);
});

test("the guard matches a chunk decode without { stream: true } and no whole-buffer decode", () => {
  const matches = (line: string) => PER_CHUNK.some((pattern) => pattern.test(line));
  expect(matches("buffer += decoder.decode(next.value);")).toBe(true);
  expect(matches("stdout += decoder.decode(value);")).toBe(true);
  expect(matches("buf += decoder.decode(value, { stream: true });")).toBe(false);
  expect(matches("const entry = JSON.parse(decoder.decode(event.eventData.input));")).toBe(false);
});
