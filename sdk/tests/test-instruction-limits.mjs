#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { createRequire } from "node:module";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { maxInstructionsBytes } from "../core-output.js";
import { createFxEngine } from "../node.js";
import { createFxEngine as createSharedAgent } from "../fx-sdk.js";
import { createMcpAdapter } from "../mcp.js";
import { createSkillsAdapter } from "../skills.js";

assert.equal(maxInstructionsBytes, 512 * 1024);
const encoder = new TextEncoder();
const backend = process.argv[2] || "native";
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
if (!new Set(["native", "wasm"]).has(backend)) throw new Error("usage: test-instruction-limits.mjs [native|wasm]");

const decoder = new TextDecoder();
const modelCatalog = [{ id: "test/instructions", type: "language", context_window: 1_000_000, max_tokens: 4096 }];
const units = ["x", "é", "中", "😀", '"', "\\", "\n"];
const SEEDS = [0x1a2b3c4d, 0x5e6f7081, 0x92a3b4c5, 0xd6e7f809];
const stop = new Error("stop-before-runtime");
const makeUtf8 = (n, u = "x") => { const b = encoder.encode(u).length; return u.repeat(Math.floor(n / b)) + "a".repeat(n % b); };
const mulberry32 = (s) => () => { s = (s + 0x6d2b79f5) >>> 0; let t = Math.imul(s ^ (s >>> 15), 1 | s); t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t; return ((t ^ (t >>> 14)) >>> 0) / 4294967296; };
const makeMixed = (n, rng, tag = "") => tag + makeUtf8(n - tag.length, units[Math.floor(rng() * units.length)] + units[Math.floor(rng() * units.length)]);
const expectReject = (fn, prefix) => assert.rejects(async () => (typeof fn === "function" ? fn() : fn), (e) => e instanceof RangeError && e.message === `${prefix} exceed the ${maxInstructionsBytes} byte libfx limit`);
const sse = ['data: {"type":"text-delta","delta":"ok"}\n\n', 'data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"},"usage":{"inputTokens":{"total":1},"outputTokens":{"total":1}}}\n\n', "data: [DONE]\n\n"].map((s) => encoder.encode(s));

const options = {
  backend,
  nativeAddon: resolve(scriptDir, "../../zig-out/lib/libfx.node"),
  ...(backend === "wasm"
    ? { wasm: await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm")) }
    : {}),
  apiKey: "instruction-limit-test-key",
  model: "test/instructions",
  modelCatalog,
};

async function runAndCapture(instructions) {
  let captured = "";
  const agent = await createFxEngine({
    ...options,
    instructions,
    fetch: async (_url, init = {}) => {
      if ((init.method ?? "GET") === "GET") return Response.json({ object: "list", data: modelCatalog });
      const body = JSON.parse(typeof init.body === "string" ? init.body : decoder.decode(init.body));
      captured = (body.prompt ?? body.messages).filter((m) => m.role === "system").map((m) => m.content).join("");
      return new Response(new ReadableStream({ start(c) { for (const chunk of sse) c.enqueue(chunk); c.close(); } }), { status: 200, headers: { "content-type": "text/event-stream" } });
    },
  });
  try {
    const turn = agent.prompt("ok");
    for await (const _ of turn) {}
    assert.equal((await turn.result).stopReason, "end_turn");
    return captured;
  } finally {
    await agent.close();
  }
}

const makeMcp = (text) => createMcpAdapter({
  async listTools() { return []; },
  async callTool() { throw new Error("unused"); },
  async readResource() { return { contents: [{ type: "text", text }] }; },
}, text === null ? {} : { resources: ["memory://limit"] });

for (const valid of ["", "keep-me", "x".repeat(65_537), `HEAD:${"x".repeat(262_136)}:MID:${"x".repeat(262_137)}:TAIL`, makeUtf8(maxInstructionsBytes, "é"), makeUtf8(maxInstructionsBytes, "中"), makeUtf8(maxInstructionsBytes, "😀")]) {
  assert.equal(await runAndCapture(valid), valid);
}

let runtimeCreations = 0;
const sharedOpts = { apiKey: "instruction-limit-test-key", runtimeFactory() { runtimeCreations += 1; throw stop; } };
for (const over of ["x".repeat(maxInstructionsBytes + 1), `${"é".repeat(262_144)}a`, "中".repeat(174_763), "😀".repeat(131_073)]) {
  await expectReject(createSharedAgent({ ...sharedOpts, instructions: over }), "instructions");
  await expectReject(createFxEngine({ ...options, instructions: over }), "instructions");
}
assert.equal(runtimeCreations, 0);

const skillPrefix = '<skill name="limit">\n';
const skillSuffix = "\n</skill>";
const skillOverhead = encoder.encode(skillPrefix + skillSuffix).length;
const skillBody = "s".repeat(maxInstructionsBytes - skillOverhead);
const skillAdapter = createSkillsAdapter([{ name: "limit", instructions: skillBody }]);
assert.equal(encoder.encode(skillAdapter.instructions).length, maxInstructionsBytes);
await expectReject(() => createSkillsAdapter([{ name: "limit", instructions: `${skillBody}s` }]), "skill instructions");

const mcpPrefix = "<mcp_resource>\n";
const mcpSuffix = "\n</mcp_resource>";
const mcpOverhead = encoder.encode(mcpPrefix + mcpSuffix).length;
const mcpBody = "m".repeat(maxInstructionsBytes - mcpOverhead);
const mcpAdapter = await makeMcp(mcpBody);
assert.equal(encoder.encode(mcpAdapter.instructions).length, maxInstructionsBytes);
await expectReject(makeMcp(`${mcpBody}m`), "MCP instructions");

const skillPart = createSkillsAdapter([{ name: "limit", instructions: "s".repeat(262_143 - skillOverhead) }]);
const mcpPart = await makeMcp("m".repeat(maxInstructionsBytes - 2 - 262_143 - mcpOverhead));
assert.equal(await runAndCapture([skillPart.instructions, mcpPart.instructions]), `${skillPart.instructions}\n\n${mcpPart.instructions}`);
await expectReject(createFxEngine({ ...options, instructions: [skillPart.instructions, `${mcpPart.instructions}x`] }), "instructions");

if (backend === "native") {
  const addon = createRequire(import.meta.url)(options.nativeAddon);
  const core = addon.createCore({ apiKey: options.apiKey, home: "/tmp", workspaceRoot: "/tmp" });
  try {
    const head = '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{"libfx":{"instructions":"';
    addon.writeCore(core, Buffer.from(`${head}${"x".repeat(maxInstructionsBytes + 1)}"}}}}\n`));
    let buffered = "", reply = null;
    for (const deadline = Date.now() + 5000; !reply && Date.now() < deadline; ) {
      buffered += addon.drainCore(core).toString("utf8");
      const lines = buffered.split("\n");
      buffered = lines.pop();
      for (const line of lines) if (line) { const msg = JSON.parse(line); if (msg.id === 1) reply = msg; }
      if (!reply) await new Promise((r) => setTimeout(r, 2));
    }
    assert.deepEqual([reply?.error?.code, reply?.error?.message], [-32602, "Invalid initialize params"]);
    const big = Buffer.alloc(8 * 1024 * 1024 + 1, 0x61);
    big.write(head, 0);
    big.write('"}}}}\n', big.length - 6);
    assert.throws(() => addon.writeCore(core, big), (e) => e.code === "LIBFX_NATIVE_BACKPRESSURE");
  } finally {
    addon.closeCore(core);
    addon.destroyCore(core);
  }
}

for (const seed of SEEDS) {
  const rng = mulberry32(seed);
  const pick = (arr) => arr[Math.floor(rng() * arr.length)];
  for (let i = 0; i < 2; i++) {
    const len = pick([0, 1, 65_536, 65_537, maxInstructionsBytes - 1, maxInstructionsBytes, Math.floor(rng() * maxInstructionsBytes) + 1]);
    const payload = makeMixed(len, rng, len >= 16 ? `S${seed.toString(16)}_${i}:` : "");
    assert.equal(await runAndCapture(payload), payload);
  }
  for (let i = 0; i < 2; i++) await expectReject(createFxEngine({ ...options, instructions: makeMixed(maxInstructionsBytes + 1 + Math.floor(rng() * 4096), rng) }), "instructions");
  for (let i = 0; i < 12; i++) {
    const len = pick([0, 65_536 + Math.floor(rng() * 9) - 4, maxInstructionsBytes + Math.floor(rng() * 9) - 4]);
    const text = makeMixed(len, rng);
    const before = runtimeCreations;
    if (len > maxInstructionsBytes) {
      await expectReject(createSharedAgent({ ...sharedOpts, instructions: text }), "instructions");
      assert.equal(runtimeCreations, before);
      await expectReject(() => createSkillsAdapter([{ name: "limit", instructions: makeMixed(len - skillOverhead, rng) }]), "skill instructions");
      await expectReject(makeMcp(makeMixed(len - mcpOverhead, rng)), "MCP instructions");
    } else {
      await assert.rejects(createSharedAgent({ ...sharedOpts, instructions: text }), (e) => e === stop);
      assert.equal(encoder.encode(createSkillsAdapter(len ? [{ name: "limit", instructions: makeMixed(len - skillOverhead, rng) }] : []).instructions).length, len);
      assert.equal(encoder.encode((await makeMcp(len ? makeMixed(len - mcpOverhead, rng) : null)).instructions).length, len);
    }
  }
}

console.log(`${backend} instruction limits passed`);
