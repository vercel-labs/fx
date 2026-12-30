#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { spawnSync } from "node:child_process";
import { copyFileSync, mkdirSync, mkdtempSync, readdirSync, rmSync } from "node:fs";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const scriptPath = fileURLToPath(import.meta.url);
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addonPath = resolve(process.argv[2] || resolve(scriptDir, "../../zig-out/lib/libfx.node"));
const mode = process.env.LIBFX_HANDLE_TAG_MODE || "";

if (mode === "node-sdk-paths") {
  const { homedir } = await import("node:os");
  const { createFxEngine } = await import(pathToFileURL(resolve(scriptDir, "../node.js")).href);
  const options = JSON.parse(process.env.LIBFX_HANDLE_TAG_OPTIONS);
  const rawExpect = process.env.LIBFX_HANDLE_TAG_EXPECT_CODE || "";
  const expectCode = rawExpect === "EMPTY_HOMEDIR" ? (homedir() === "" ? "LIBFX_INVALID_ARGUMENT" : "") : rawExpect;
  if (expectCode) {
    await assert.rejects(
      () => createFxEngine({ backend: "native", nativeAddon: addonPath, apiKey: "test-key", ...options }),
      { code: expectCode },
    );
  } else {
    const engine = await createFxEngine({ backend: "native", nativeAddon: addonPath, apiKey: "test-key", ...options });
    await engine.close();
  }
  process.exit(0);
}

if (mode === "path-child") {
  const require = createRequire(import.meta.url);
  const addon = require(addonPath);
  const options = JSON.parse(process.env.LIBFX_HANDLE_TAG_OPTIONS);
  const field = process.env.LIBFX_HANDLE_TAG_FIELD;
  let core;
  try {
    core = addon.createCore(options);
  } catch (error) {
    assert.equal(error.code, "LIBFX_INVALID_ARGUMENT", `expected LIBFX_INVALID_ARGUMENT for ${field}, got ${error.code}: ${error.message}`);
    assert.match(error.message, new RegExp(field), `expected ${field} in error message: ${error.message}`);
    process.exit(0);
  }
  try {
    addon.closeCore(core);
  } finally {
    addon.destroyCore(core);
  }
  assert.fail(`expected createCore to reject invalid ${field}`);
}

if (mode === "engine-child") {
  const { createFxEngine } = await import(pathToFileURL(resolve(scriptDir, "../node.js")).href);
  const options = JSON.parse(process.env.LIBFX_HANDLE_TAG_OPTIONS);
  const field = process.env.LIBFX_HANDLE_TAG_FIELD;
  await assert.rejects(
    createFxEngine({ ...options, backend: "native", nativeAddon: addonPath }),
    (error) => error?.code === "LIBFX_INVALID_ARGUMENT" && new RegExp(field).test(error.message),
    `expected createFxEngine to reject invalid ${field}`,
  );
  process.exit(0);
}

if (mode === "fuzz-child") {
  const require = createRequire(import.meta.url);
  const addon = require(addonPath);
  const validDir = process.env.LIBFX_HANDLE_TAG_DIR;
  let state = 0x5eed1234;
  const next = () => {
    state ^= state << 13;
    state ^= state >>> 17;
    state ^= state << 5;
    return state >>> 0;
  };
  const alphabet = "abcdefghijklmnopqrstuvwxyz0123456789._-/";
  const leadAlphabet = "abcdefghijklmnopqrstuvwxyz0123456789._-";
  const randomString = (len, chars) => {
    let out = "";
    for (let i = 0; i < len; i += 1) out += chars[next() % chars.length];
    return out;
  };
  for (let i = 0; i < 200; i += 1) {
    const kind = i % 3;
    let bad;
    if (kind === 0) {
      const len = next() % 64;
      bad = len === 0 ? "" : leadAlphabet[next() % leadAlphabet.length] + randomString(len - 1, alphabet);
    } else if (kind === 1) {
      const prefix = "/" + randomString(next() % 24, alphabet);
      const suffix = randomString(next() % 24, alphabet);
      bad = `${prefix}\0${suffix}`;
    } else {
      const prefix = randomString(next() % 16, alphabet);
      bad = `${prefix}\0${randomString(next() % 16, alphabet)}`;
    }
    for (const [field, opts] of [
      ["home", { apiKey: "fuzz-key", home: bad, workspaceRoot: validDir }],
      ["workspaceRoot", { apiKey: "fuzz-key", home: validDir, workspaceRoot: bad }],
    ]) {
      let core;
      try {
        core = addon.createCore(opts);
      } catch (error) {
        assert.equal(error.code, "LIBFX_INVALID_ARGUMENT", `fuzz ${i} ${field}: ${error.code}: ${error.message}`);
        assert.match(error.message, new RegExp(field), `fuzz ${i} ${field}: ${error.message}`);
        continue;
      }
      try {
        addon.closeCore(core);
      } finally {
        addon.destroyCore(core);
      }
      assert.fail(`fuzz ${i} accepted invalid ${field}: ${JSON.stringify(bad)}`);
    }
  }
  process.exit(0);
}

if (mode === "two-copy-child") {
  const { Worker } = await import("node:worker_threads");
  const require = createRequire(import.meta.url);
  const pathA = process.env.LIBFX_HANDLE_TAG_A;
  const pathB = process.env.LIBFX_HANDLE_TAG_B;
  const validDir = process.env.LIBFX_HANDLE_TAG_DIR;
  const addonA = require(pathA);
  const addonB = require(pathB);

  const handleA = addonA.createCore({ apiKey: "tag-a", home: validDir, workspaceRoot: validDir });
  try {
    assert.throws(() => addonB.coreExited(handleA), { name: "TypeError", code: "LIBFX_INVALID_ARGUMENT" });
    assert.throws(() => addonB.coreExitCode(handleA), { name: "TypeError", code: "LIBFX_INVALID_ARGUMENT" });
    assert.throws(() => addonB.destroyCore(handleA), { name: "TypeError", code: "LIBFX_INVALID_ARGUMENT" });

    const handleB = addonB.createCore({ apiKey: "tag-b", home: validDir, workspaceRoot: validDir });
    try {
      assert.throws(() => addonA.coreExited(handleB), { name: "TypeError", code: "LIBFX_INVALID_ARGUMENT" });
      assert.throws(() => addonA.destroyCore(handleB), { name: "TypeError", code: "LIBFX_INVALID_ARGUMENT" });
      assert.equal(typeof addonB.coreExited(handleB), "boolean");
    } finally {
      addonB.closeCore(handleB);
      addonB.destroyCore(handleB);
    }
    assert.equal(typeof addonA.coreExited(handleA), "boolean");
  } finally {
    addonA.closeCore(handleA);
    addonA.destroyCore(handleA);
  }

  await new Promise((resolveWorker, rejectWorker) => {
    const worker = new Worker(`
      const { strict: assert } = require("node:assert");
      const { parentPort, workerData } = require("node:worker_threads");
      const a = require(workerData.pathA);
      const b = require(workerData.pathB);
      const h = a.createCore({ apiKey: "worker-a", home: workerData.validDir, workspaceRoot: workerData.validDir });
      try {
        assert.throws(() => b.coreExited(h), { name: "TypeError", code: "LIBFX_INVALID_ARGUMENT" });
        assert.throws(() => b.destroyCore(h), { name: "TypeError", code: "LIBFX_INVALID_ARGUMENT" });
        const hb = b.createCore({ apiKey: "worker-b", home: workerData.validDir, workspaceRoot: workerData.validDir });
        b.closeCore(hb);
        b.destroyCore(hb);
      } finally {
        a.closeCore(h);
        a.destroyCore(h);
      }
      parentPort.postMessage("ok");
    `, { eval: true, workerData: { pathA, pathB, validDir } });
    let done = false;
    worker.once("message", (msg) => {
      if (msg === "ok") done = true;
    });
    worker.once("error", rejectWorker);
    worker.once("exit", (code) => {
      if (code !== 0) rejectWorker(new Error(`worker exited ${code}`));
      else if (!done) rejectWorker(new Error("worker exited without confirmation"));
      else resolveWorker();
    });
  });
  process.exit(0);
}

const workDir = mkdtempSync(join(tmpdir(), "libfx-handle-tag-"));
const validDir = mkdtempSync(join(workDir, "valid-"));
const scratchCwd = mkdtempSync(join(workDir, "cwd-"));

function runChild(childMode, extraEnv, label) {
  const result = spawnSync(process.execPath, [scriptPath, addonPath], {
    cwd: scratchCwd,
    encoding: "utf8",
    timeout: 15_000,
    env: { ...process.env, HOME: validDir, LIBFX_HANDLE_TAG_MODE: childMode, ...extraEnv },
  });
  if (result.error) throw result.error;
  assert.equal(result.signal, null, `${label} terminated by signal ${result.signal}: ${result.stderr || result.stdout}`);
  assert.equal(result.status, 0, `${label} failed (exit ${result.status}): ${result.stderr || result.stdout}`);
}

try {
  const invalidPaths = ["", "rel", ".", "..", "./sub", "rel/sub", "/tmp/a\0b", "\0", "/tmp\0"];
  for (const bad of invalidPaths) {
    runChild(
      "path-child",
      {
        LIBFX_HANDLE_TAG_FIELD: "home",
        LIBFX_HANDLE_TAG_OPTIONS: JSON.stringify({ apiKey: "k", home: bad, workspaceRoot: validDir }),
      },
      `createCore home=${JSON.stringify(bad)}`,
    );
    runChild(
      "path-child",
      {
        LIBFX_HANDLE_TAG_FIELD: "workspaceRoot",
        LIBFX_HANDLE_TAG_OPTIONS: JSON.stringify({ apiKey: "k", home: validDir, workspaceRoot: bad }),
      },
      `createCore workspaceRoot=${JSON.stringify(bad)}`,
    );
  }
  assert.deepEqual(readdirSync(scratchCwd), [], "rejected relative paths must not create entries in cwd");

  for (const [field, bad] of [
    ["home", ""],
    ["home", "/tmp/a\0b"],
    ["workspaceRoot", ""],
    ["workspaceRoot", "/tmp/a\0b"],
  ]) {
    runChild(
      "engine-child",
      {
        LIBFX_HANDLE_TAG_FIELD: field,
        LIBFX_HANDLE_TAG_OPTIONS: JSON.stringify({ apiKey: "k", [field]: bad }),
      },
      `createFxEngine ${field}=${JSON.stringify(bad)}`,
    );
  }

  runChild("fuzz-child", { LIBFX_HANDLE_TAG_DIR: validDir }, "fixed-seed invalid path fuzz");

  const copyA = join(workDir, "a.node");
  const copyB = join(workDir, "b.node");
  copyFileSync(addonPath, copyA);
  copyFileSync(addonPath, copyB);
  runChild(
    "two-copy-child",
    { LIBFX_HANDLE_TAG_A: copyA, LIBFX_HANDLE_TAG_B: copyB, LIBFX_HANDLE_TAG_DIR: validDir },
    "two-copy handle isolation",
  );

  const require = createRequire(import.meta.url);
  const addon = require(addonPath);
  for (let i = 0; i < 2000; i += 1) {
    assert.throws(
      () => addon.createCore({ apiKey: "", model: "", effort: "", home: validDir, workspaceRoot: validDir, gatewayChatUrl: "" }),
      { code: "LIBFX_INVALID_ARGUMENT" },
    );
    assert.throws(
      () => addon.createCore({ provider: "", apiKey: "", model: "", home: validDir, workspaceRoot: validDir }),
      { code: "LIBFX_INVALID_ARGUMENT" },
    );
    assert.throws(
      () => addon.createCore({ apiKey: "", model: "", home: "", workspaceRoot: validDir }),
      { code: "LIBFX_INVALID_ARGUMENT" },
    );
    assert.throws(
      () => addon.createCore({ apiKey: "", model: "", home: validDir, workspaceRoot: "" }),
      { code: "LIBFX_INVALID_ARGUMENT" },
    );
  }
  const emptyKeyCore = addon.createCore({ apiKey: "", model: "", home: validDir, workspaceRoot: validDir });
  addon.closeCore(emptyKeyCore);
  addon.destroyCore(emptyKeyCore);

  // Verify sdk/node.js resolves relative paths ('.', 'ws'), keeps missing defaults working,
  // and passes empty paths through without crashing.
  mkdirSync(join(workDir, "ws"), { recursive: true });
  for (const [label, opts, envOverride, expectCode] of [
    ["dot home and dot ws", { home: ".", workspaceRoot: "." }, { HOME: validDir }, ""],
    ["dot home and rel ws", { home: ".", workspaceRoot: "ws" }, { HOME: validDir }, ""],
    ["rel home and dot ws", { home: "ws", workspaceRoot: "." }, { HOME: validDir }, ""],
    ["missing home and ws", {}, { HOME: validDir }, ""],
    ["empty home", { home: "", workspaceRoot: "." }, { HOME: validDir }, "LIBFX_INVALID_ARGUMENT"],
    ["empty ws", { home: ".", workspaceRoot: "" }, { HOME: validDir }, "LIBFX_INVALID_ARGUMENT"],
    ["missing home with empty HOME", { workspaceRoot: "." }, { HOME: "" }, "EMPTY_HOMEDIR"],
  ]) {
    const res = spawnSync(process.execPath, [scriptPath, addonPath], {
      cwd: workDir,
      env: {
        ...process.env,
        ...envOverride,
        LIBFX_HANDLE_TAG_MODE: "node-sdk-paths",
        LIBFX_HANDLE_TAG_OPTIONS: JSON.stringify(opts),
        LIBFX_HANDLE_TAG_EXPECT_CODE: expectCode,
      },
      encoding: "utf8",
      timeout: 30_000,
    });
    assert.equal(res.status, 0, `${label}: status=${res.status} signal=${res.signal}\n${res.stderr}`);
  }

  console.log("native core path and handle tag checks passed");
} finally {
  rmSync(workDir, { recursive: true, force: true });
}
