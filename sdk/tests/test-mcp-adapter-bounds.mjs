#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { performance } from "node:perf_hooks";
import { createMcpAdapter } from "../mcp.js";

const maxPages = 64;
const maxTools = 1024;
const maxDescriptionBytes = 64 * 1024;
const maxSchemaBytes = 64 * 1024;
const maxCatalogBytes = 4 * 1024 * 1024;
const encoder = new TextEncoder();

const utf8Bytes = (text) => encoder.encode(text).length;

const isLimitRangeError = (limit) => (error) =>
  error instanceof RangeError &&
  error.message.includes(String(limit)) &&
  !/call stack/i.test(error.message);

function pagedClient(pages) {
  let calls = 0;
  return {
    get calls() { return calls; },
    async listTools(params) {
      const index = params?.cursor === undefined ? 0 : Number(params.cursor);
      calls += 1;
      return {
        tools: pages[index],
        ...(index + 1 < pages.length ? { nextCursor: String(index + 1) } : {}),
      };
    },
    async callTool() { throw new Error("unused"); },
  };
}

const makeTool = (name, extra = {}) => ({
  name,
  description: "tool",
  inputSchema: { type: "object", properties: {} },
  ...extra,
});

// Single page with 200,000 tools rejects with the tool limit, not stack overflow.
{
  const huge = Array.from({ length: 200_000 }, (_, i) => makeTool(`t_${i}`));
  const client = pagedClient([huge, [makeTool("after")]]);
  await assert.rejects(createMcpAdapter(client), isLimitRangeError(maxTools));
  assert.equal(client.calls, 1);
}

// Multiple pages summing past maxTools reject without fetching extra pages.
{
  const page0 = Array.from({ length: 600 }, (_, i) => makeTool(`a_${i}`));
  const page1 = Array.from({ length: 425 }, (_, i) => makeTool(`b_${i}`));
  const client = pagedClient([page0, page1, [makeTool("never")]]);
  await assert.rejects(createMcpAdapter(client), isLimitRangeError(maxTools));
  assert.equal(client.calls, 2);
}
{
  const page0 = Array.from({ length: maxTools }, (_, i) => makeTool(`c_${i}`));
  const client = pagedClient([page0, [makeTool("overflow")]]);
  await assert.rejects(createMcpAdapter(client), isLimitRangeError(maxTools));
  assert.equal(client.calls, 2);
}

// Mutating a page array during iteration past maxTools still rejects.
{
  const growing = [makeTool("g_0"), makeTool("g_1")];
  Object.defineProperty(growing, 1, {
    enumerable: true,
    get() {
      if (growing.length < maxTools + 5) {
        for (let i = 2; i < maxTools + 5; i += 1) growing.push(makeTool(`g_${i}`));
      }
      return makeTool("g_1");
    },
  });
  await assert.rejects(createMcpAdapter(pagedClient([growing])), isLimitRangeError(maxTools));
}

// Exact maxTools succeeds (single page, split pages with trailing empty page) and stays fast.
{
  const full = Array.from({ length: maxTools }, (_, i) => makeTool(`u_${i}`));
  const started = performance.now();
  const adapter = await createMcpAdapter(pagedClient([full]));
  const elapsedMs = performance.now() - started;
  assert.equal(adapter.tools.length, maxTools);
  assert.ok(elapsedMs < 5000, `expected linear duplicate check, took ${elapsedMs.toFixed(1)}ms`);

  const split = await createMcpAdapter(pagedClient([full.slice(0, 512), full.slice(512), []]));
  assert.equal(split.tools.length, maxTools);
}

// Empty pages past maxPages still hit the page limit.
{
  const emptyPages = Array.from({ length: maxPages + 1 }, () => []);
  await assert.rejects(
    createMcpAdapter(pagedClient(emptyPages)),
    (error) => error instanceof RangeError && /page limit/.test(error.message),
  );
}

// Duplicate detection matches exact prior behavior across and within pages.
{
  await assert.rejects(
    createMcpAdapter(pagedClient([[makeTool("dup"), makeTool("dup")]])),
    (error) => error instanceof TypeError && error.message === "MCP tool dup is duplicated",
  );
  await assert.rejects(
    createMcpAdapter(pagedClient([[makeTool("cross")], [makeTool("other"), makeTool("cross")]])),
    (error) => error instanceof TypeError && error.message === "MCP tool cross is duplicated",
  );
  const protoOk = await createMcpAdapter(pagedClient([[makeTool("toString"), makeTool("constructor"), makeTool("__proto__")]]));
  assert.deepEqual(protoOk.tools.map((t) => t.name), ["toString", "constructor", "__proto__"]);
  await assert.rejects(
    createMcpAdapter(pagedClient([[makeTool("__proto__"), makeTool("__proto__")]])),
    (error) => error instanceof TypeError && error.message === "MCP tool __proto__ is duplicated",
  );
  const sanitized = await createMcpAdapter(pagedClient([[makeTool("a.b"), makeTool("a/b")]]));
  assert.deepEqual(sanitized.tools.map((t) => t.name), ["a_b", "a_b_2"]);
  await assert.rejects(
    createMcpAdapter(pagedClient([[null, makeTool("dup"), makeTool("dup")]])),
    (error) => error instanceof TypeError && error.message === "MCP tool 0 is invalid",
  );
}

// Per-tool description cap (64 KiB UTF-8) and default fallback.
{
  const defaults = await createMcpAdapter(pagedClient([[{ name: "d", description: "" }, { name: "e" }]]));
  assert.deepEqual(defaults.tools.map((t) => t.description), ["MCP tool", "MCP tool"]);
  assert.deepEqual(defaults.tools[0].inputSchema, { type: "object", properties: {} });

  const exactAscii = "x".repeat(maxDescriptionBytes);
  assert.equal((await createMcpAdapter(pagedClient([[makeTool("d1", { description: exactAscii })]]))).tools[0].description, exactAscii);
  await assert.rejects(
    createMcpAdapter(pagedClient([[makeTool("d2", { description: `${exactAscii}x` })]])),
    isLimitRangeError(maxDescriptionBytes),
  );

  const exactMulti = "\u00e9".repeat(maxDescriptionBytes / 2);
  assert.equal(utf8Bytes(exactMulti), maxDescriptionBytes);
  await createMcpAdapter(pagedClient([[makeTool("d3", { description: exactMulti })]]));
  await assert.rejects(
    createMcpAdapter(pagedClient([[makeTool("d4", { description: `${exactMulti}a` })]])),
    isLimitRangeError(maxDescriptionBytes),
  );
}

// Per-tool inputSchema cap (64 KiB serialized UTF-8 JSON) and non-serializable inputs.
{
  const wrapperBytes = utf8Bytes('{"a":""}');
  const exactAscii = { a: "x".repeat(maxSchemaBytes - wrapperBytes) };
  assert.equal(utf8Bytes(JSON.stringify(exactAscii)), maxSchemaBytes);
  await createMcpAdapter(pagedClient([[makeTool("s1", { inputSchema: exactAscii })]]));
  await assert.rejects(
    createMcpAdapter(pagedClient([[makeTool("s2", { inputSchema: { a: "x".repeat(maxSchemaBytes - wrapperBytes + 1) } })]])),
    isLimitRangeError(maxSchemaBytes),
  );

  const exactMulti = { a: "\u00e9".repeat((maxSchemaBytes - wrapperBytes) / 2) };
  assert.equal(utf8Bytes(JSON.stringify(exactMulti)), maxSchemaBytes);
  await createMcpAdapter(pagedClient([[makeTool("s3", { inputSchema: exactMulti })]]));
  await assert.rejects(
    createMcpAdapter(pagedClient([[makeTool("s4", { inputSchema: { a: `${exactMulti.a}a` } })]])),
    isLimitRangeError(maxSchemaBytes),
  );

  const circular = {};
  circular.self = circular;
  for (const bad of [circular, { n: 1n }, () => {}]) {
    await assert.rejects(
      createMcpAdapter(pagedClient([[makeTool("bad", { inputSchema: bad })]])),
      (error) => error instanceof TypeError && /JSON-serializable/.test(error.message),
    );
  }

  // Stateful toJSON() and getters on inputSchema are read once and cannot expand after bounds checks.
  const expanded = { type: "object", pad: "x".repeat(maxSchemaBytes) };
  let toJsonCalls = 0;
  const statefulToJson = {
    toJSON() {
      toJsonCalls += 1;
      return toJsonCalls === 1 ? { type: "object" } : expanded;
    },
  };
  const fromToJson = await createMcpAdapter(pagedClient([[makeTool("s5", { inputSchema: statefulToJson })]]));
  assert.equal(JSON.stringify(fromToJson.tools[0].inputSchema), '{"type":"object"}');
  assert.equal(toJsonCalls, 1);
  assert.deepEqual(fromToJson.tools[0].inputSchema, { type: "object" });

  let getterCalls = 0;
  const statefulGetter = {
    type: "object",
    get pad() {
      getterCalls += 1;
      return getterCalls === 1 ? undefined : expanded.pad;
    },
  };
  const fromGetter = await createMcpAdapter(pagedClient([[makeTool("s6", { inputSchema: statefulGetter })]]));
  assert.equal(JSON.stringify(fromGetter.tools[0].inputSchema), '{"type":"object"}');
  assert.equal(getterCalls, 1);
  assert.deepEqual(fromGetter.tools[0].inputSchema, { type: "object" });
}

// Total serialized catalog byte cap (4 MiB), including JSON-escaped expansion.
{
  const maxDesc = "x".repeat(maxDescriptionBytes);
  const okTools = Array.from({ length: 63 }, (_, i) => makeTool(`k_${i}`, { description: maxDesc, inputSchema: {} }));
  assert.equal((await createMcpAdapter(pagedClient([okTools]))).tools.length, 63);

  const overTools = Array.from({ length: 65 }, (_, i) => makeTool(`k_${i}`, { description: maxDesc, inputSchema: {} }));
  await assert.rejects(createMcpAdapter(pagedClient([overTools])), isLimitRangeError(maxCatalogBytes));

  const escapedDesc = "\u0000".repeat(30_000);
  const escapedTools = Array.from({ length: 25 }, (_, i) => makeTool(`e_${i}`, { description: escapedDesc, inputSchema: {} }));
  await assert.rejects(createMcpAdapter(pagedClient([escapedTools])), isLimitRangeError(maxCatalogBytes));
}

// Fixed-seed fuzz comparing createMcpAdapter against an independent oracle.
function mulberry32(seed) {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function expectedOutcome(pages, prefix) {
  if (pages.length > maxPages) return { kind: "page" };
  const flat = [];
  for (const page of pages) {
    if (flat.length + page.length > maxTools) return { kind: "count" };
    for (const tool of page) flat.push(tool);
  }
  const seen = new Set();
  const names = new Set();
  let totalBytes = 0;
  const outNames = [];
  for (const tool of flat) {
    if (seen.has(tool.name)) return { kind: "dup", name: tool.name };
    seen.add(tool.name);
    const base = `${prefix}${tool.name}`.replace(/[^A-Za-z0-9_-]/g, "_");
    let name = base.slice(0, 64);
    for (let suffix = 2; names.has(name); suffix += 1) {
      const tail = `_${suffix}`;
      name = `${base.slice(0, 64 - tail.length)}${tail}`;
    }
    names.add(name);
    const description = tool.description || "MCP tool";
    if (utf8Bytes(description) > maxDescriptionBytes) return { kind: "desc" };
    const schemaBytes = utf8Bytes(JSON.stringify(tool.inputSchema ?? { type: "object", properties: {} }));
    if (schemaBytes > maxSchemaBytes) return { kind: "schema" };
    totalBytes += utf8Bytes(JSON.stringify({ name, description })) + schemaBytes;
    if (totalBytes > maxCatalogBytes) return { kind: "catalog" };
    outNames.push(name);
  }
  return { kind: "ok", outNames };
}

const seed = 0x5f3759df;
const rand = mulberry32(seed);
const int = (max) => Math.floor(rand() * max);
const counts = { ok: 0, count: 0, dup: 0, desc: 0, schema: 0, catalog: 0 };

for (let trial = 0; trial < 150; trial += 1) {
  const prefix = rand() < 0.5 ? "" : "mcp_";
  const pageCount = 1 + int(8);
  const pages = [];
  const bigCatalog = trial % 15 === 0;
  const bigCount = trial % 10 === 0;
  const usedRaw = [];
  for (let p = 0; p < pageCount; p += 1) {
    const count = bigCount ? 100 + int(300) : bigCatalog ? 15 + int(15) : int(25);
    const page = [];
    for (let i = 0; i < count; i += 1) {
      let name;
      const roll = rand();
      if (!bigCatalog && roll < 0.01 && usedRaw.length > 0) {
        name = usedRaw[int(usedRaw.length)];
      } else if (!bigCatalog && roll < 0.05) {
        name = `grp${roll < 0.03 ? "." : "/"}item_${int(12)}`;
      } else {
        name = `t_${trial}_${p}_${i}`;
      }
      usedRaw.push(name);

      let description = "ok";
      const dRoll = rand();
      if (bigCatalog) {
        description = "d".repeat(50_000 + int(15_537));
      } else if (dRoll < 0.005) {
        description = "\u00e9".repeat(32_768) + (rand() < 0.5 ? "" : "z");
      } else if (dRoll < 0.01) {
        description = "d".repeat(maxDescriptionBytes + (rand() < 0.5 ? 0 : 1));
      } else if (dRoll < 0.05) {
        description = "";
      }

      let inputSchema = { type: "object" };
      const sRoll = rand();
      if (sRoll < 0.005) {
        const pad = maxSchemaBytes - utf8Bytes('{"k":""}') + (rand() < 0.5 ? 0 : 1);
        inputSchema = { k: "s".repeat(pad) };
      } else if (sRoll < 0.01) {
        inputSchema = undefined;
      }
      page.push({ name, description, inputSchema });
    }
    pages.push(page);
  }

  const expected = expectedOutcome(pages, prefix);
  counts[expected.kind] += 1;
  let actual;
  try {
    const adapter = await createMcpAdapter(pagedClient(pages), { prefix });
    actual = { ok: true, adapter };
  } catch (error) {
    actual = { ok: false, error };
  }

  const label = `seed=${seed} trial=${trial} expected=${expected.kind}`;
  if (expected.kind === "ok") {
    assert.equal(actual.ok, true, `${label} threw ${actual.error}`);
    assert.deepEqual(actual.adapter.tools.map((t) => t.name), expected.outNames, label);
  } else {
    assert.equal(actual.ok, false, `${label} unexpectedly succeeded`);
    if (expected.kind === "count") assert.ok(isLimitRangeError(maxTools)(actual.error), `${label} got ${actual.error}`);
    else if (expected.kind === "desc") assert.ok(isLimitRangeError(maxDescriptionBytes)(actual.error), `${label} got ${actual.error}`);
    else if (expected.kind === "schema") assert.ok(isLimitRangeError(maxSchemaBytes)(actual.error), `${label} got ${actual.error}`);
    else if (expected.kind === "catalog") assert.ok(isLimitRangeError(maxCatalogBytes)(actual.error), `${label} got ${actual.error}`);
    else if (expected.kind === "dup") {
      assert.ok(actual.error instanceof TypeError && actual.error.message === `MCP tool ${expected.name} is duplicated`, `${label} got ${actual.error}`);
    }
  }
}

for (const [kind, n] of Object.entries(counts)) {
  assert.ok(n > 0, `fuzz seed=${seed} never hit outcome ${kind}: ${JSON.stringify(counts)}`);
}

console.log(`MCP adapter catalog bounds tests passed ${JSON.stringify(counts)}`);
