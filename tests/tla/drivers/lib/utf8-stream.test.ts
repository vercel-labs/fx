// Checks the UTF-8 stream helper that the drivers and e2e tests share: a
// character split between two chunks comes out whole, and a stream that ends
// inside a character ends with U+FFFD. It also checks that no driver or e2e
// file appends the output of a fresh TextDecoder per chunk.
//
//   bun test ./tests/tla/drivers/lib/utf8-stream.test.ts

import { expect, test } from "bun:test";
import { readdirSync, readFileSync } from "node:fs";
import { join, relative } from "node:path";
import { Utf8Stream } from "../../../e2e/utf8-stream";

const encoder = new TextEncoder();

function decodeChunks(chunks: Uint8Array[]): string {
  const utf8 = new Utf8Stream();
  let text = "";
  for (const chunk of chunks) text += utf8.push(chunk);
  return text + utf8.end();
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

const REPO = join(import.meta.dir, "../../../..");
const SCANNED = ["tests/tla/drivers", "tests/e2e"];
const PER_CHUNK_APPEND = /\+= new TextDecoder\(\)\.decode\(/;

/// The file:line of each line that appends a fresh decoder's output per chunk, the pattern that splits a character.
function perChunkAppends(): string[] {
  const found: string[] = [];
  for (const dir of SCANNED) {
    for (const name of readdirSync(join(REPO, dir), { recursive: true }) as string[]) {
      if (!/\.(ts|mjs|js)$/.test(name) || name.includes("node_modules")) continue;
      const path = join(REPO, dir, name);
      if (path === import.meta.path) continue;
      readFileSync(path, "utf8").split("\n").forEach((line, index) => {
        if (PER_CHUNK_APPEND.test(line)) found.push(`${relative(REPO, path)}:${index + 1}`);
      });
    }
  }
  return found;
}

test("no driver or e2e file appends a fresh TextDecoder's output per chunk", () => {
  expect(perChunkAppends()).toEqual([]);
});
