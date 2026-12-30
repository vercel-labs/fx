#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { closeSync, rmSync } from "node:fs";
import { cp, mkdir, mkdtemp, readdir, writeFile } from "node:fs/promises";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import {
  createFxEngine,
  createFxTerminal,
  fxSdkApiVersion,
  libfxApiVersion,
  listModels,
} from "../node.js";
import * as browser from "../browser.js";
import { localNativePackage } from "./native-package.mjs";

assert.equal(libfxApiVersion, 3);
assert.equal(fxSdkApiVersion, 2);
assert.equal(browser.libfxApiVersion, 3);
assert.equal(typeof browser.createFxEngine, "function");
assert.equal(typeof browser.createFxTerminal, "function");
assert.equal(typeof browser.listModels, "function");
assert.equal(typeof listModels, "function");

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const realNativeAddon = resolve(scriptDir, "../../zig-out/lib/libfx.node");
const realWasm = resolve(scriptDir, "../../zig-out/bin/fx-core.wasm");
const dir = await mkdtemp(resolve(tmpdir(), "libfx-loader-"));
process.once("exit", () => rmSync(dir, { recursive: true, force: true }));
const nativePath = resolve(dir, "native.mjs");
await writeFile(nativePath, `
  export const libfxApiVersion = 3;
  export async function createFxTerminal(options) { return { backend: "native-terminal", options }; }
`);
const nativeUrl = pathToFileURL(nativePath);

const highLevelAgentPath = resolve(dir, "high-level-agent.mjs");
await writeFile(highLevelAgentPath, `
  export const libfxApiVersion = 3;
  export function createFxEngine() { throw new Error("high-level createFxEngine invoked"); }
`);

// Complete the fixture directory before a runtime caches its module-resolution entries.
const coreOnlyPath = resolve(dir, "core-only.mjs");
await writeFile(coreOnlyPath, `
  export const libfxApiVersion = 4;
  export function createCore() { throw new Error("unused createCore"); }
`);
const incompatiblePath = resolve(dir, "incompatible.mjs");
await writeFile(incompatiblePath, `
  export const libfxApiVersion = 4;
  export async function createFxEngine() {}
`);
const versionFixtures = [
  ["missing-version", `
    export function createCore() { throw new Error("missing-version createCore invoked"); }
  `],
  ["unequal-version", `
    export const libfxApiVersion = 5;
    export function createCore() { throw new Error("unequal-version createCore invoked"); }
  `],
];
for (const [name, source] of versionFixtures) await writeFile(resolve(dir, `${name}.mjs`), source);
const matchingVersionPath = resolve(dir, "matching-version.mjs");
await writeFile(matchingVersionPath, `
  export const libfxApiVersion = 4;
  export function createCore() {
    const error = new Error("matching-version createCore invoked");
    error.code = "MATCHING_VERSION_INVOKED";
    throw error;
  }
`);
await assert.rejects(
  createFxEngine({
    backend: "native",
    nativeAddon: pathToFileURL(highLevelAgentPath),
    apiKey: "loader-key",
  }),
  (error) => error?.code === "LIBFX_NATIVE_UNAVAILABLE" &&
    error.message.includes("createCore") &&
    !String(error.cause).includes("high-level createFxEngine invoked"),
);

await assert.rejects(
  createFxEngine({
    backend: "native",
    nativeAddon: {
      libfxApiVersion: 4,
      createCore() { throw new Error("old addon must not receive ultrafast"); },
    },
    apiKey: "loader-key",
    ultrafast: true,
  }),
  (error) => error?.code === "LIBFX_NATIVE_CAPABILITY_UNAVAILABLE" &&
    !String(error.cause).includes("old addon must not receive ultrafast"),
);

await assert.rejects(
  createFxEngine({
    backend: "native",
    nativeAddon: {
      libfxApiVersion: 4,
      createCore() { throw new Error("old addon must not receive google"); },
    },
    provider: "google",
    model: "gemini-4-hydrogen",
    credentials: () => ({ apiKey: "gm-k" }),
  }),
  (error) => error?.code === "LIBFX_NATIVE_CAPABILITY_UNAVAILABLE" &&
    !String(error.cause).includes("old addon must not receive google"),
);

await assert.rejects(
  createFxEngine({
    backend: "native",
    nativeAddon: {
      libfxApiVersion: 4,
      supportsGoogle: true,
      createCore() { throw new Error("old addon must not receive googlePlan"); },
    },
    provider: "google",
    googlePlan: true,
    model: "gemini-4-hydrogen",
    credentials: () => ({ accessToken: "ya29.plan" }),
  }),
  (error) => error?.code === "LIBFX_NATIVE_CAPABILITY_UNAVAILABLE" &&
    !String(error.cause).includes("old addon must not receive googlePlan"),
);

for (const gatewayChatUrl of [
  "http://attacker.example/chat",
  "https://[redacted]@example.com/chat",
  "https://example.com/chat",
  "file:///tmp/socket",
  "http://localhost/chat",
  "http://127.0.0.1/chat",
  "http://[::1]/chat",
  "http://127.0.0.1:9999/chat#",
  "http://127.0.0.1:9999/chat?#",
  "https://ai-gateway.vercel.sh/v3/ai/language-model",
]) {
  for (const backend of ["native", "wasm"]) {
    await assert.rejects(
      createFxEngine({ backend, nativeAddon: realNativeAddon, wasm: realWasm, apiKey: "loader-key", gatewayChatUrl }),
      TypeError,
    );
  }
}

await assert.rejects(
  createFxEngine({
    nativeAddon: nativeUrl,
    apiKey: "loader-key",
    env: { FX_MODEL: "legacy/model" },
  }),
  (error) => error instanceof TypeError && error.message.includes("apiKey") && error.message.includes("model"),
);
await assert.rejects(
  browser.createFxEngine({ apiKey: "loader-key", env: { FX_MODEL: "legacy/model" } }),
  (error) => error instanceof TypeError && error.message.includes("apiKey") && error.message.includes("model"),
);
await assert.rejects(
  createFxEngine({ nativeAddon: nativeUrl, apiKey: "loader-key", env: undefined }),
  (error) => error instanceof TypeError && error.message.includes("apiKey") && error.message.includes("model"),
);

for (const [options, errorType, message] of [
  [{}, TypeError, "apiKey"],
  [{ apiKey: "" }, TypeError, "apiKey"],
  [{ apiKey: 1 }, TypeError, "apiKey"],
  [{ apiKey: "loader-key", model: "" }, TypeError, "model"],
  [{ apiKey: "loader-key", model: 1 }, TypeError, "model"],
  [{ apiKey: "x".repeat(65_537) }, RangeError, "65536"],
  [{ apiKey: "loader-key", model: "x".repeat(1_025) }, RangeError, "1024"],
]) {
  await assert.rejects(
    createFxEngine({ backend: "native", nativeAddon: realNativeAddon, ...options }),
    (error) => error instanceof errorType && error.message.includes(message),
  );
}

const terminal = await createFxTerminal({ nativeAddon: nativeUrl, env: { FX_THEME: "dark" }, marker: 2 });
assert.equal(terminal.backend, "native-terminal");
assert.equal(terminal.options.marker, 2);
assert.deepEqual(terminal.options.env, { FX_THEME: "dark" });

const savedSuspending = WebAssembly.Suspending;
const savedPromising = WebAssembly.promising;
try {
  Object.defineProperty(WebAssembly, "Suspending", { configurable: true, value: undefined });
  Object.defineProperty(WebAssembly, "promising", { configurable: true, value: undefined });
  await assert.rejects(
    createFxEngine({ nativeAddon: nativeUrl, backend: "wasm", apiKey: "loader-key" }),
    (error) => error?.code === "LIBFX_JSPI_REQUIRED" &&
      error.message.includes("--experimental-wasm-jspi"),
  );
  await assert.rejects(
    createFxEngine({ nativeAddon: realNativeAddon, apiKey: "loader-key", instructions: "x".repeat(65_537) }),
    (error) => error instanceof RangeError && error.message.includes("65536"),
  );
  await assert.rejects(
    createFxEngine({
      nativeAddon: realNativeAddon,
      checkpoint: new Uint8Array([1, 2, 3]),
      apiKey: "loader-checkpoint-key",
    }),
    (error) => error.message.includes("Invalid or non-fresh libfx checkpoint"),
  );
} finally {
  Object.defineProperty(WebAssembly, "Suspending", { configurable: true, value: savedSuspending });
  Object.defineProperty(WebAssembly, "promising", { configurable: true, value: savedPromising });
}

await assert.rejects(
  createFxTerminal({ nativeAddon: pathToFileURL(coreOnlyPath), backend: "native" }),
  (error) => error?.code === "LIBFX_NATIVE_UNAVAILABLE" &&
    error.message.includes("createFxTerminal"),
);

await assert.rejects(
  createFxEngine({ nativeAddon: pathToFileURL(incompatiblePath), backend: "native", apiKey: "loader-key" }),
  (error) => error?.code === "LIBFX_NATIVE_UNAVAILABLE" &&
    error.message.includes("incompatible"),
);

for (const [name] of versionFixtures) {
  const modulePath = resolve(dir, `${name}.mjs`);
  await assert.rejects(
    createFxEngine({ nativeAddon: pathToFileURL(modulePath), backend: "native", apiKey: "loader-key" }),
    (error) => error?.code === "LIBFX_NATIVE_UNAVAILABLE" &&
      error.message.includes("incompatible") &&
      !String(error.cause).includes("createCore invoked"),
    `${name} low-level addon must fail before createCore invocation`,
  );
}

await assert.rejects(
  createFxEngine({ nativeAddon: pathToFileURL(matchingVersionPath), backend: "native", apiKey: "loader-key" }),
  (error) => error?.code === "MATCHING_VERSION_INVOKED",
  "matching v4 low-level addon must reach createCore",
);

const addon = createRequire(import.meta.url)(realNativeAddon);
let failedCore;
let failedCoreDestroyed = false;
const brokenReaderAddon = {
  ...addon,
  createCore(options) { return failedCore = addon.createCore(options); },
  takeCoreReadyFd(core) {
    const fd = addon.takeCoreReadyFd(core);
    closeSync(fd);
    return fd;
  },
  destroyCore(core) {
    failedCoreDestroyed = true;
    return addon.destroyCore(core);
  },
};
try {
  await assert.rejects(createFxEngine({ backend: "native", nativeAddon: brokenReaderAddon, apiKey: "loader-key" }));
  assert.ok(failedCoreDestroyed, "failed readiness adoption must still destroy the native runtime");
} finally {
  if (failedCore) addon.destroyCore(failedCore);
}

const loaderHome = resolve(dir, "home");
await mkdir(loaderHome, { recursive: true });
const testModel = "openai/loader-test-model";
const testCatalog = {
  object: "list",
  data: [{ id: testModel, type: "language", owned_by: "openai" }],
};
const ssePayload = new TextEncoder().encode(
  'data: {"type":"text-delta","delta":"ok"}\n\n' +
  'data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"},"usage":{"inputTokens":{"total":1},"outputTokens":{"total":1}}}\n\n' +
  "data: [DONE]\n\n",
);

const savedGlobalFetch = globalThis.fetch;
globalThis.fetch = async (input) => {
  throw new Error(`unexpected global fetch: ${String(input)}`);
};
try {
  // Reject embedded NUL bytes across backends so env strings cannot truncate.
  for (const backend of ["native", "wasm"]) {
    for (const [options, field] of [
      [{ apiKey: "loader\0key" }, "apiKey"],
      [{ apiKey: "loader-key", model: "openai/\0model" }, "model"],
      [{ apiKey: "loader-key", model: { id: "openai/\0model" } }, "model.id"],
      [{ apiKey: "loader-key", gatewayChatUrl: "http://127.0.0.1:9999/chat\0x" }, "gatewayChatUrl"],
    ]) {
      await assert.rejects(
        createFxEngine({ backend, nativeAddon: realNativeAddon, wasm: realWasm, home: loaderHome, ...options }),
        (error) => error instanceof TypeError && error.message.includes(field) && error.message.includes("NUL"),
        `expected NUL rejection for ${field} on ${backend}`,
      );
    }
    await assert.rejects(
      createFxEngine({
        backend,
        nativeAddon: realNativeAddon,
        wasm: realWasm,
        home: loaderHome,
        apiKey: "loader-key",
        gatewayChatUrl: `http://127.0.0.1:9999/${" ".repeat(6000)}x`,
      }),
      RangeError,
      `expected RangeError for expanded gatewayChatUrl on ${backend}`,
    );
  }

  // Normalize gatewayChatUrl once across native, auto, and wasm backends.
  const urlCases = [
    ["http://127.1:9999/chat", "http://127.0.0.1:9999/chat", true],
    [" http://127.0.0.1:9999/chat ", "http://127.0.0.1:9999/chat", true],
    ["http://[0:0:0:0:0:0:0:1]:9999/chat", "http://[::1]:9999/chat", true],
    ["http://LOCALHOST:9999/chat", "http://localhost:9999/chat", true],
    ["http://127.0.0.1:09999/chat", "http://127.0.0.1:9999/chat", true],
    ["https://AI-GATEWAY.VERCEL.SH/v4/ai/language-model", "https://ai-gateway.vercel.sh/v4/ai/language-model", false],
    ["https://ai-gateway.vercel.sh:443/v4/ai/language-model", "https://ai-gateway.vercel.sh/v4/ai/language-model", false],
  ];
  async function assertNormalizedUrl(backend, inputUrl, expectedUrl, isLoopback) {
    const seenUrls = [];
    let nativeCalls = 0;
    const spyAddon = {
      ...addon,
      createCore(options) {
        nativeCalls += 1;
        assert.equal(options.gatewayChatUrl, expectedUrl, `native createCore must receive normalized URL for ${JSON.stringify(inputUrl)}`);
        return addon.createCore(options);
      },
    };
    const fetch = async (input, init = {}) => {
      const url = String(input);
      seenUrls.push(url);
      if (isLoopback) {
        assert.ok(!url.startsWith("https://ai-gateway.vercel.sh"), `loopback URL ${JSON.stringify(inputUrl)} routed to ${url}`);
      }
      if (String(init.method ?? "GET").toUpperCase() === "GET") return Response.json(testCatalog);
      return new Response(ssePayload.slice(), { status: 200, headers: { "content-type": "text/event-stream" } });
    };
    const agent = await createFxEngine({
      backend,
      nativeAddon: spyAddon,
      wasm: realWasm,
      home: loaderHome,
      workspaceRoot: dir,
      apiKey: "loader-key",
      model: testModel,
      modelCatalog: testCatalog,
      gatewayChatUrl: inputUrl,
      fetch,
    });
    try {
      const turn = agent.prompt("hi");
      for await (const _event of turn) {}
    } finally {
      await agent.close();
    }
    if (backend === "auto" || backend === "native") {
      assert.equal(nativeCalls, 1, `${backend} must stay on native for ${JSON.stringify(inputUrl)}`);
    } else {
      assert.equal(nativeCalls, 0);
    }
    assert.ok(seenUrls.includes(expectedUrl), `${backend} expected ${expectedUrl}, got ${JSON.stringify(seenUrls)}`);
  }
  for (const [inputUrl, expectedUrl, isLoopback] of urlCases) {
    for (const backend of ["native", "auto", "wasm"]) {
      await assertNormalizedUrl(backend, inputUrl, expectedUrl, isLoopback);
    }
  }

  // Deterministic 20-seed check of whitespace/case/loopback variants.
  const loopbackHosts = [
    ["127.1", "127.0.0.1"],
    ["127.0.1", "127.0.0.1"],
    ["127.0.0.1", "127.0.0.1"],
    ["LOCALHOST", "localhost"],
    ["LocalHost", "localhost"],
    ["[0:0:0:0:0:0:0:1]", "[::1]"],
    ["[0::1]", "[::1]"],
    ["[::1]", "[::1]"],
  ];
  const pads = ["", " ", "  ", "\t", " \t"];
  const schemes = ["http", "HTTP", "Http"];
  for (let seed = 1; seed <= 20; seed += 1) {
    let state = seed >>> 0;
    const next = (n) => {
      state = (Math.imul(state, 1664525) + 1013904223) >>> 0;
      return state % n;
    };
    const [rawHost, normHost] = loopbackHosts[next(loopbackHosts.length)];
    const port = 10000 + next(50000);
    const rawPort = `${"0".repeat(next(3))}${port}`;
    const scheme = schemes[next(schemes.length)];
    const lead = pads[next(pads.length)];
    const trail = pads[next(pads.length)];
    const inputUrl = `${lead}${scheme}://${rawHost}:${rawPort}/chat/${seed}${trail}`;
    const expectedUrl = `http://${normHost}:${port}/chat/${seed}`;
    await assertNormalizedUrl(seed % 2 === 0 ? "auto" : "wasm", inputUrl, expectedUrl, true);
  }

  // Semantic native startup errors must not silently fall back to Wasm.
  for (const code of ["LIBFX_MODEL_UNSUPPORTED_ULTRAFAST", "LIBFX_INVALID_ARGUMENT"]) {
    const thrown = Object.assign(new Error(`rejected: ${code}`), { code });
    const rejectingAddon = {
      libfxApiVersion: 4,
      createCore() { throw thrown; },
    };
    let wasmTouched = false;
    const failingWasm = new Proxy(new URL(pathToFileURL(realWasm).href), {
      get(target, prop) {
        wasmTouched = true;
        return Reflect.get(target, prop);
      },
    });
    await assert.rejects(
      createFxEngine({
        backend: "auto",
        nativeAddon: rejectingAddon,
        wasm: failingWasm,
        home: loaderHome,
        apiKey: "loader-key",
      }),
      (error) => error === thrown && error.code === code,
      `backend: "auto" must rethrow ${code} without falling back to Wasm`,
    );
    assert.equal(wasmTouched, false, `backend: "auto" must not touch Wasm on ${code}`);
  }

  // A transient native candidate resolution error must not poison later lookups.
  if (localNativePackage) {
    const sdkDir = resolve(scriptDir, "..");
    const pkgDir = resolve(dir, "pkg");
    const mediaDir = resolve(pkgDir, "static", "media");
    const nativePkgDir = resolve(pkgDir, "node_modules", ...localNativePackage.split("/"));
    await mkdir(mediaDir, { recursive: true });
    await mkdir(nativePkgDir, { recursive: true });
    for (const entry of await readdir(sdkDir)) {
      if (entry.endsWith(".js")) await cp(resolve(sdkDir, entry), resolve(pkgDir, entry));
    }
    await writeFile(resolve(pkgDir, "package.json"), JSON.stringify({ type: "module" }));
    await cp(realNativeAddon, resolve(mediaDir, "libfx.node"));
    await writeFile(resolve(nativePkgDir, "package.json"), JSON.stringify({ name: localNativePackage, type: "module", main: "index.js" }));
    await writeFile(resolve(nativePkgDir, "index.js"), `
      export default Object.create(URL.prototype, {
        href: { value: "/_next/static/media/libfx.node" },
        pathname: { value: "/_next/static/media/libfx.node" },
        protocol: { value: "" },
        origin: { value: "" },
      });
    `);
    const origBase = Object.getOwnPropertyDescriptor(globalThis, "__webpack_base_uri__");
    const origPublic = Object.getOwnPropertyDescriptor(globalThis, "__webpack_public_path__");
    try {
      const isolated = await import(pathToFileURL(resolve(pkgDir, "node.js")).href);
      globalThis.__webpack_public_path__ = "/_next/";
      globalThis.__webpack_base_uri__ = "https://cdn.example.test/";
      await assert.rejects(isolated.getBackendInfo({ backend: "native" }));
      globalThis.__webpack_base_uri__ = pathToFileURL(`${pkgDir}/`).href;
      const recovered = await isolated.getBackendInfo({ backend: "native" });
      assert.equal(recovered.backend, "native", `expected recovery after transient failure, got ${JSON.stringify(recovered)}`);
    } finally {
      for (const [name, desc] of [["__webpack_base_uri__", origBase], ["__webpack_public_path__", origPublic]]) {
        if (desc) Object.defineProperty(globalThis, name, desc);
        else delete globalThis[name];
      }
    }
  }
} finally {
  globalThis.fetch = savedGlobalFetch;
}

console.log("libfx loader passed: browser exports, native preference, fallback diagnostics, semantic errors, strict low-level API validation, and failed-start cleanup");
