// Checks that the permission-modes driver's ACP stdio harness decodes fx's
// output as UTF-8 across chunk boundaries: a multibyte character split between
// two chunks stays whole, and a stream that ends on a truncated lead byte ends
// with U+FFFD.
//
//   bun test ./tests/tla/drivers/acp/permission_modes/harness.test.ts

import { expect, test } from "bun:test";
import { fakeProc } from "../fake-proc";
import { waitFor } from "../prompt_delivery/harness";
import { Acp } from "./harness";

const encoder = new TextEncoder();
const notification = `${JSON.stringify({ jsonrpc: "2.0", method: "x", params: { text: "é" } })}\n`;

/// Cuts the bytes inside the two-byte é, so the first chunk ends on its lead byte.
function splitInsideE(bytes: Uint8Array): Uint8Array[] {
  const at = bytes.indexOf(0xc3);
  return [bytes.slice(0, at + 1), bytes.slice(at + 1)];
}

test("stdout keeps a multibyte character split across two chunks", async () => {
  const acp = new Acp(fakeProc(splitInsideE(encoder.encode(notification)), []), () => {});
  const message = await (acp as unknown as { readLine(): Promise<any> }).readLine();
  expect(message.params.text).toBe("é");
});

test("stderr keeps a multibyte character split across two chunks", async () => {
  const acp = new Acp(fakeProc([], splitInsideE(encoder.encode("é!"))), () => {});
  await waitFor("stderr", () => acp.stderr === "é!", 5_000);
  expect(acp.stderr).toBe("é!");
});

test("stderr that ends on a truncated lead byte ends with U+FFFD", async () => {
  const acp = new Acp(fakeProc([], [encoder.encode("ok"), new Uint8Array([0xc3])]), () => {});
  await waitFor("stderr", () => acp.stderr === "ok\uFFFD", 5_000);
  expect(acp.stderr).toBe("ok\uFFFD");
});
