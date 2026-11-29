// The UTF-8 cases every ACP stdio harness test shares: a response whose
// character is split across two chunks reaches its caller whole, and stderr
// keeps a split character and ends with U+FFFD when cut short. Each harness
// test file calls decodingCases with its own class, next to fakeProc.

import { expect, test } from "bun:test";
import { fakeProc } from "./fake-proc";

const encoder = new TextEncoder();
const response = `${JSON.stringify({ jsonrpc: "2.0", id: 1, result: { text: "é" } })}\n`;

/// Cuts the bytes inside the two-byte é, so the first chunk ends on its lead byte.
export function splitInsideE(bytes: Uint8Array): Uint8Array[] {
  const at = bytes.indexOf(0xc3);
  return [bytes.slice(0, at + 1), bytes.slice(at + 1)];
}

type Harness = { stderr: string; stderrEnded: Promise<void> };

export function decodingCases<T extends Harness>(
  name: string,
  make: (proc: ReturnType<typeof Bun.spawn>) => T,
  request: (harness: T) => Promise<{ text: string }>,
) {
  test(`${name}: a response split inside a character reaches its caller whole`, async () => {
    const harness = make(fakeProc(splitInsideE(encoder.encode(response)), []));
    expect((await request(harness)).text).toBe("é");
  });

  test(`${name}: stderr keeps a character split across two chunks`, async () => {
    const harness = make(fakeProc([], splitInsideE(encoder.encode("é!"))));
    await harness.stderrEnded;
    expect(harness.stderr).toBe("é!");
  });

  test(`${name}: stderr that ends on a truncated lead byte ends with U+FFFD`, async () => {
    const harness = make(fakeProc([], [encoder.encode("ok"), new Uint8Array([0xc3])]));
    await harness.stderrEnded;
    expect(harness.stderr).toBe("ok\uFFFD");
  });
}
