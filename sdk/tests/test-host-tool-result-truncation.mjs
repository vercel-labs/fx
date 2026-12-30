#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxEngine } from "../node.js";

const backend = process.argv[2] || "native";
if (!new Set(["native", "wasm"]).has(backend)) throw new Error("usage: test-host-tool-result-truncation.mjs [native|wasm]");
const dir = fileURLToPath(new URL(".", import.meta.url));
const CAP = 65_536, enc = new TextEncoder(), dec = new TextDecoder("utf-8", { fatal: true });
const sse = (...ev) => new Response([...ev.map((e) => `data: ${JSON.stringify(e)}\n\n`), "data: [DONE]\n\n"].join(""), { headers: { "content-type": "text/event-stream" } });
const marker = (n) => `\n... [tool result truncated for host_tool: original ${n} bytes; cap is ${CAP} bytes]\n`;
const expected = (str) => {
  const raw = enc.encode(str);
  if (raw.length <= CAP) return str;
  const m = enc.encode(marker(raw.length));
  let end = Math.max(0, CAP - m.length);
  while (end > 0 && (raw[end] & 0xc0) === 0x80) end--;
  return dec.decode(raw.subarray(0, end)) + dec.decode(m);
};
const home = await mkdtemp(join(tmpdir(), "fx-host-tool-trunc-"));
const timer = setTimeout(() => assert.fail(`${backend} host tool truncation timed out`), 25_000).unref();
let agent, seq = 0, nextFn = () => "", curId = "", step = 0, captured = null;
try {
  agent = await createFxEngine({
    backend, home, workspaceRoot: home, apiKey: "host-tool-trunc-key", model: "sdk/test-model",
    nativeAddon: resolve(dir, "../../zig-out/lib/libfx.node"),
    ...(backend === "wasm" ? { wasm: await readFile(resolve(dir, "../../zig-out/bin/fx-core.wasm")) } : {}),
    tools: [{ name: "probe", description: "Probe result", inputSchema: { type: "object", properties: {} }, execute: () => nextFn() }],
    fetch(_url, init) {
      if (String(init?.method ?? "GET").toUpperCase() === "GET") return Response.json({ object: "list", data: [{ id: "sdk/test-model", type: "language", tags: ["tool-use"], context_window: 10_000_000 }] });
      if (step++ === 0) return sse({ type: "tool-call", toolCallId: curId, toolName: "probe", input: {} }, { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
      captured = JSON.parse(dec.decode(init.body)).prompt.flatMap((m) => m.content ?? []).find((p) => p.type === "tool-result" && p.toolCallId === curId)?.output;
      return sse({ type: "text-delta", delta: "ok" }, { type: "finish", finishReason: { unified: "stop", raw: "stop" } });
    },
  });
  async function runCase(val) {
    curId = `c${seq++}`; step = 0; captured = null; nextFn = typeof val === "function" ? val : () => val;
    const turn = agent.prompt("go");
    let toolEnd = null;
    for await (const ev of turn) if (ev.type === "tool_end") toolEnd = ev;
    assert.equal((await turn.result).stopReason, "end_turn");
    return { output: captured, toolEnd };
  }
  async function checkText(input, exp = expected(input)) {
    const { output, toolEnd } = await runCase(input);
    assert.ok(output.type === "text" && toolEnd.isError === false && Buffer.byteLength(output.value) <= CAP && output.value.isWellFormed());
    assert.equal(output.value, exp);
  }
  for (const [inp, exp] of [["", ""], ["a".repeat(CAP), "a".repeat(CAP)], ["a".repeat(CAP + 1)], ["b".repeat(128 * 1024)], ["line1\r\n\"q\\s\"\t", "line1\r\n\"q\\s\"\t"], ["a".repeat(70_000) + "\0", "binary or non-utf8 tool output omitted (70001 bytes)"]]) await checkText(inp, exp);
  let emoji = "";
  for (const ch of ["é", "中", "😀"]) for (const pos of [CAP - 86, CAP - 1]) {
    const s = "a".repeat(pos) + ch + "a".repeat(128);
    await checkText(s);
    if (ch === "😀" && pos === CAP - 86) emoji = s;
  }
  for (const p of ["a".repeat(CAP + 1), emoji]) { const r = await runCase({ type: "libfx.tool-result", text: p, images: [] }); assert.deepEqual(r.output, { type: "text", value: expected(p) }); assert.equal(r.toolEnd.isError, false); }
  const obj = { data: "x".repeat(70_000) }; await checkText(obj, expected(JSON.stringify(obj)));
  const err = await runCase(() => { throw new Error("e".repeat(70_000)); });
  assert.deepEqual(err.output, { type: "error-text", value: expected("e".repeat(70_000)) }); assert.equal(err.toolEnd.isError, true);
  const over = await runCase("a".repeat(8 * 1024 * 1024 + 1));
  assert.deepEqual(over.output, { type: "error-text", value: "Host tool result exceeded the response frame limit" });
  assert.equal(over.toolEnd.isError, true);
  await checkText("ok", "ok");
  const parts = ["a", "é", "中", "😀", "\r\n"];
  for (let seed of [0x11112222, 0x33334444, 0x55556666, 0x77778888]) {
    const next = () => (seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0);
    for (let i = 0; i < 6; i++) {
      const target = i === 0 ? next() % 64 : i === 1 ? CAP : i === 2 ? CAP - 93 + (next() % 17) : CAP + 1 + (next() % CAP);
      let s = "", bytes = 0;
      while (bytes < target) { const ch = parts[next() % parts.length], b = Buffer.byteLength(ch); s += bytes + b <= target ? ch : "x"; bytes += bytes + b <= target ? b : 1; }
      await checkText(s);
    }
  }
  console.log(`${backend} host tool result truncation passed`);
} finally {
  clearTimeout(timer); await agent?.close().catch(() => {}); await rm(home, { recursive: true, force: true });
}
