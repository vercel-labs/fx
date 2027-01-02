#!/usr/bin/env node
// Checks the durable World bundles produced by sdk/scripts/bundle-durable.mjs:
// all three bundles and their relative sourcemaps load cleanly, bundled
// vercel.mjs omits authorization and x-vercel-trusted-oidc-idp-token from
// DEBUG curl lines across both request paths and varied header casings, and
// bundle-durable.mjs fails when the upstream filter marker changes.
//
//   node sdk/tests/test-durable-bundle.mjs [bundled-dir]
//
// Without an argument, runs `bun sdk/scripts/bundle-durable.mjs <tmp>`.
// With an argument, inspects `<bundled-dir>/durable/*.mjs` produced by
// package-libfx.mjs while still running the bundler guard checks directly.
import { strict as assert } from "node:assert";
import { spawn, spawnSync } from "node:child_process";
import { copyFile, mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const repoRoot = fileURLToPath(new URL("../..", import.meta.url));
const bundlerScript = resolve(repoRoot, "sdk/scripts/bundle-durable.mjs");
const realHttpCore = resolve(repoRoot, "sdk/durable/node_modules/@workflow/world-vercel/dist/http-core.js");
const bunBin = process.env.BUN_BIN || "bun";
const providedDir = process.argv[2] ? resolve(process.argv[2]) : null;
const cleanEnv = { ...process.env };
for (const key of Object.keys(cleanEnv)) {
  if (key.startsWith("VERCEL_") || key.startsWith("WORKFLOW_") || key.startsWith("FX_") || key === "DEBUG") {
    delete cleanEnv[key];
  }
}

const OIDC_HEADER = "x-vercel-trusted-oidc-idp-token";
const AUTH_HEADER = "authorization";
const CURL_MARKER = ".filter(([key]) => key.toLowerCase() !== 'authorization')";

function makeRng(seed) {
  let state = seed >>> 0;
  return () => {
    state = (Math.imul(state, 1664525) + 1013904223) >>> 0;
    return state;
  };
}

function makeFakeJwt(tag) {
  const encode = (value) => Buffer.from(JSON.stringify(value)).toString("base64url");
  const header = encode({ alg: "RS256", typ: "JWT" });
  const payload = encode({ sub: `oidc-test-${tag}`, exp: Math.floor(Date.now() / 1000) + 3600 });
  const signature = Buffer.from(`fake-signature-${tag}`).toString("base64url");
  return { token: `${header}.${payload}.${signature}`, payload, signature };
}

function randomizeCase(text, next) {
  let out = "";
  for (const ch of text) {
    out += (next() & 1) === 0 ? ch.toLowerCase() : ch.toUpperCase();
  }
  return out;
}

function runBun(script, outDir, env = {}) {
  const result = spawnSync(bunBin, [script, outDir], {
    cwd: repoRoot,
    env: { ...cleanEnv, ...env },
    encoding: "utf8",
    timeout: 60_000,
  });
  assert.equal(result.error, undefined, result.error?.message);
  assert.equal(result.signal, null, `bun killed by signal ${result.signal}`);
  return result;
}

function runNodeAsync(args, env) {
  return new Promise((resolveRun, rejectRun) => {
    const child = spawn(process.execPath, args, {
      cwd: repoRoot,
      env: { ...cleanEnv, ...env },
      stdio: ["ignore", "pipe", "pipe"],
      timeout: 15_000,
    });
    let stdout = "";
    let stderr = "";
    child.stdout.setEncoding("utf8");
    child.stderr.setEncoding("utf8");
    child.stdout.on("data", (chunk) => { stdout += chunk; });
    child.stderr.on("data", (chunk) => { stderr += chunk; });
    child.on("error", rejectRun);
    child.on("close", (status, signal) => resolveRun({ status, signal, stdout, stderr }));
  });
}

function assertOutputOmitsCredentials(combined, jwt, label) {
  const lower = combined.toLowerCase();
  assert.ok(!combined.includes(jwt.token), `${label}: output included the OIDC token`);
  assert.ok(!combined.includes(jwt.payload), `${label}: output included the OIDC token payload`);
  assert.ok(!combined.includes(jwt.signature), `${label}: output included the OIDC token signature`);
  assert.ok(!lower.includes(OIDC_HEADER), `${label}: output included ${OIDC_HEADER}`);
  assert.ok(!lower.includes(AUTH_HEADER), `${label}: output included ${AUTH_HEADER}`);
  assert.ok(!lower.includes("bearer "), `${label}: output included bearer value`);
}

async function createIsolatedBundlerFixture(root, httpCoreSource) {
  const scriptsDir = join(root, "scripts");
  const durableDir = join(root, "durable");
  const worldLocalDir = join(durableDir, "node_modules", "@workflow", "world-local");
  const worldVercelDist = join(durableDir, "node_modules", "@workflow", "world-vercel", "dist");
  await mkdir(scriptsDir, { recursive: true });
  await mkdir(worldLocalDir, { recursive: true });
  await mkdir(worldVercelDist, { recursive: true });
  const scriptCopy = join(scriptsDir, "bundle-durable.mjs");
  await copyFile(bundlerScript, scriptCopy);
  await writeFile(join(worldLocalDir, "package.json"), JSON.stringify({ name: "@workflow/world-local", version: "0.0.0-test" }));
  await writeFile(join(durableDir, "local.mjs"), "export {};\n");
  await writeFile(join(durableDir, "world.mjs"), "export {};\n");
  await writeFile(join(durableDir, "vercel.mjs"), 'export { logCurlRepro } from "./node_modules/@workflow/world-vercel/dist/http-core.js";\n');
  await writeFile(join(worldVercelDist, "http-core.js"), httpCoreSource);
  return scriptCopy;
}

const temp = await mkdtemp(join(tmpdir(), "libfx-durable-bundle-"));
const homeDir = join(temp, "home");
await mkdir(homeDir, { recursive: true });
const bundleDir = providedDir ?? join(temp, "bundled");
let received = [];
let nextResponseStatus = 500;
let queuedStatuses = null;
const server = createServer((req, res) => {
  req.resume();
  req.on("end", () => {
    received.push({ method: req.method, url: req.url, headers: req.headers });
    const status = queuedStatuses && queuedStatuses.length > 0 ? queuedStatuses.shift() : nextResponseStatus;
    res.writeHead(status, { "content-type": "application/json", connection: "close" });
    res.end(JSON.stringify({ error: "test_failure", message: `status ${status}` }));
  });
});

const cases = [];
function test(name, body) {
  cases.push({ name, body });
}

try {
  await new Promise((resolveListen) => server.listen(0, "127.0.0.1", resolveListen));
  const serverUrl = `http://127.0.0.1:${server.address().port}`;
  const vercelModuleUrl = pathToFileURL(join(bundleDir, "durable", "vercel.mjs")).href;
  const localModuleUrl = pathToFileURL(join(bundleDir, "durable", "local.mjs")).href;
  const worldModuleUrl = pathToFileURL(join(bundleDir, "durable", "world.mjs")).href;

  if (!providedDir) {
    const build = runBun(bundlerScript, bundleDir, { HOME: homeDir });
    assert.equal(build.status, 0, `bundle-durable.mjs failed:\n${build.stdout}\n${build.stderr}`);
  }

  const probeScript = join(temp, "probe-vercel.mjs");
  await writeFile(probeScript, `
    const origFetch = globalThis.fetch;
    globalThis.fetch = (input, init) => {
      const target = new URL(typeof input === "string" || input instanceof URL ? input : input.url);
      if (target.hostname !== "127.0.0.1") throw new Error("unexpected host: " + target.hostname);
      return origFetch(input, init);
    };
    const [moduleUrl, mode, payloadJson] = process.argv.slice(2);
    const { vercel } = await import(moduleUrl);
    const instance = vercel().world();
    async function invoke(call) {
      let failed = false;
      try {
        if (call === "get") await instance.runs.get("wrun_test");
        else if (call === "cancelMany") await instance.runs.cancelMany({ runIds: ["wrun_test"] });
        else if (call === "upload") await instance.uploadDynamicWorkflowCode("wrun_test", { workflowName: "test", code: new Uint8Array([1, 2, 3]) });
        else if (call === "streamWrite") await instance.streams.write("wrun_test", "s1", new Uint8Array([1]));
        else if (call === "streamList") await instance.streams.list("wrun_test");
        else throw new Error("unknown call: " + call);
      } catch {
        failed = true;
      }
      if (!failed) throw new Error("expected " + call + " to reject");
    }
    if (mode === "single") {
      await invoke(payloadJson);
      process.stdout.write("REJECTED\\n");
      process.exit(0);
    }
    if (mode === "batch") {
      const items = JSON.parse(payloadJson);
      const origError = console.error;
      const origDebug = console.debug;
      const results = [];
      for (const item of items) {
        const lines = [];
        console.error = (...args) => lines.push(args.map(String).join(" "));
        console.debug = (...args) => lines.push(args.map(String).join(" "));
        if (item.debug === null) delete process.env.DEBUG;
        else process.env.DEBUG = item.debug;
        process.env.VERCEL_OIDC_TOKEN = item.token;
        try {
          await invoke(item.call);
        } finally {
          console.error = origError;
          console.debug = origDebug;
        }
        results.push({ output: lines.join("\\n") });
      }
      process.stdout.write(JSON.stringify(results));
      process.exit(0);
    }
    throw new Error("unknown mode: " + mode);
  `);

  test("all three durable bundles link relative sourcemaps without sourcesContent and import cleanly", async () => {
    for (const name of ["local", "vercel", "world"]) {
      const bundle = await readFile(join(bundleDir, "durable", `${name}.mjs`), "utf8");
      assert.ok(bundle.trimEnd().endsWith(`//# sourceMappingURL=${name}.mjs.map`), `durable/${name}.mjs must link its sourcemap`);
      const map = JSON.parse(await readFile(join(bundleDir, "durable", `${name}.mjs.map`), "utf8"));
      assert.equal(map.sourcesContent, undefined, `durable/${name}.mjs.map must omit sourcesContent`);
      assert.ok(map.sources.includes(`${name}.mjs`), `durable/${name}.mjs.map must name ${name}.mjs`);
      for (const source of map.sources) {
        assert.ok(!source.startsWith("..") && !source.startsWith("/") && !source.includes("\\"), `durable/${name}.mjs.map names ${source}`);
      }
    }
    const { local } = await import(localModuleUrl);
    const { world } = await import(worldModuleUrl);
    const { vercel } = await import(vercelModuleUrl);
    const localDir = join(temp, "local-world-data");
    const localDurability = local({ dir: localDir });
    assert.equal(localDurability.name, "local");
    const localWorld = localDurability.world();
    assert.equal(typeof localWorld.runs.get, "function");
    assert.equal(world({}).name, "world");
    assert.equal(vercel().name, "vercel");
  });

  const matrix = [
    { debug: "1", status: 500, call: "streamWrite", expectCurl: true },
    { debug: "workflow:*", status: 500, call: "streamWrite", expectCurl: true },
    { debug: "*", status: 500, call: "streamList", expectCurl: true },
    { debug: "1", status: 500, call: "get", nodeHttp: true, expectCurl: true },
    { debug: "1", status: 500, call: "cancelMany", nodeHttp: true, expectCurl: true },
    { debug: "workflow:*", status: 401, call: "get", expectCurl: true },
    { debug: "*", status: 403, call: "get", expectCurl: true },
    { debug: "1", status: 401, call: "upload", expectCurl: true },
    { debug: "1", status: 501, call: "cancelMany", expectCurl: true },
    { debug: "0", status: 401, call: "get", expectCurl: true },
    { debug: "", status: 500, call: "streamWrite", expectCurl: false },
    { debug: undefined, status: 500, call: "streamWrite", expectCurl: false },
  ];

  for (const entry of matrix) {
    const label = `${entry.call} HTTP ${entry.status} DEBUG=${entry.debug === undefined ? "<unset>" : JSON.stringify(entry.debug)}${entry.nodeHttp ? " node-http" : ""}`;
    test(`bundled vercel.mjs omits auth and OIDC headers on ${label}`, async () => {
      received = [];
      queuedStatuses = null;
      nextResponseStatus = entry.status;
      const jwt = makeFakeJwt(label.replace(/[^a-z0-9]+/gi, "-"));
      const env = {
        HOME: homeDir,
        VERCEL_OIDC_TOKEN: jwt.token,
        VERCEL_WORKFLOW_SERVER_URL: serverUrl,
        ...(entry.debug === undefined ? {} : { DEBUG: entry.debug }),
        ...(entry.nodeHttp ? { WORKFLOW_NODE_HTTP: "1" } : {}),
      };
      const result = await runNodeAsync([probeScript, vercelModuleUrl, "single", entry.call], env);
      assert.equal(result.signal, null, `${label}: killed by signal ${result.signal}`);
      assert.equal(result.status, 0, `${label}: child exited ${result.status}\nstdout: ${result.stdout}\nstderr: ${result.stderr}`);
      assert.ok(result.stdout.includes("REJECTED"), `${label}: child did not confirm rejection`);
      assert.ok(received.length >= 1, `${label}: server received no request`);
      for (const req of received) {
        assert.equal(req.headers[OIDC_HEADER], jwt.token, `${label}: request did not send ${OIDC_HEADER}`);
        assert.equal(req.headers[AUTH_HEADER], `Bearer ${jwt.token}`, `${label}: request did not send ${AUTH_HEADER}`);
      }
      const combined = `${result.stdout}\n${result.stderr}`;
      assertOutputOmitsCredentials(combined, jwt, label);
      if (entry.expectCurl) {
        assert.ok(result.stderr.includes("curl -X "), `${label}: stderr missing curl repro line`);
        assert.ok(result.stderr.toLowerCase().includes("user-agent:"), `${label}: stderr missing non-sensitive user-agent header`);
      } else {
        assert.ok(!result.stderr.includes("curl -X "), `${label}: unexpected curl repro line when DEBUG is off`);
      }
    });
  }

  test("seeded fuzz (20 cases) over DEBUG values, statuses, and request paths on bundled vercel.mjs", async () => {
    const next = makeRng(0x5eede401);
    const debugPool = ["1", "0", "*", "workflow:*", "app:http", "workflow:world-vercel", "true", "a,b", "", null];
    const streamStatuses = [400, 401, 403, 404, 422, 500, 502, 503];
    const nonRetryStatuses = [400, 401, 403, 404, 422, 501];
    const calls = ["streamWrite", "streamList", "cancelMany", "upload", "get"];
    const items = [];
    const tokens = [];
    const statuses = [];
    for (let i = 0; i < 20; i++) {
      const call = calls[next() % calls.length];
      const statusPool = call === "streamWrite" || call === "streamList" ? streamStatuses : nonRetryStatuses;
      const status = statusPool[next() % statusPool.length];
      const debug = debugPool[next() % debugPool.length];
      const jwt = makeFakeJwt(`fuzz-${i}-${next().toString(16)}`);
      items.push({ call, debug, token: jwt.token });
      tokens.push({ call, debug, status, jwt });
      statuses.push(status);
    }
    received = [];
    queuedStatuses = [...statuses];
    const result = await runNodeAsync(
      [probeScript, vercelModuleUrl, "batch", JSON.stringify(items)],
      { HOME: homeDir, VERCEL_WORKFLOW_SERVER_URL: serverUrl },
    );
    assert.equal(result.signal, null);
    assert.equal(result.status, 0, `batch failed:\nstdout: ${result.stdout}\nstderr: ${result.stderr}`);
    assert.equal(received.length, 20, `expected 20 requests, saw ${received.length}`);
    const parsed = JSON.parse(result.stdout);
    assert.equal(parsed.length, 20);
    for (let i = 0; i < 20; i++) {
      const { call, debug, status, jwt } = tokens[i];
      const label = `fuzz[${i}] ${call} ${status} DEBUG=${JSON.stringify(debug)}`;
      assert.equal(received[i].headers[OIDC_HEADER], jwt.token, `${label}: missing OIDC header on wire`);
      assertOutputOmitsCredentials(parsed[i].output, jwt, label);
      if (debug) {
        assert.ok(parsed[i].output.includes("curl -X "), `${label}: missing curl repro line`);
        assert.ok(parsed[i].output.toLowerCase().includes("user-agent:"), `${label}: missing user-agent header`);
      } else {
        assert.ok(!parsed[i].output.includes("curl -X "), `${label}: unexpected curl line`);
      }
    }
    assert.equal(result.stderr, "", `unexpected uncaptured stderr: ${result.stderr}`);
  });

  test("seeded fuzz (20 cases) over header names, casings, and DEBUG values on bundled logCurlRepro", async () => {
    const httpCore = await readFile(realHttpCore, "utf8");
    const start = httpCore.indexOf("export function logCurlRepro(");
    const end = httpCore.indexOf("\n}", start);
    assert.ok(start >= 0 && end > start, "could not locate logCurlRepro in installed http-core.js");
    const logCurlSource = `${httpCore.slice(start, end + 2)}\n`;
    const fixtureRoot = join(temp, "fixture-fuzz");
    const fixtureOut = join(temp, "fixture-fuzz-out");
    const scriptCopy = await createIsolatedBundlerFixture(fixtureRoot, logCurlSource);
    const build = runBun(scriptCopy, fixtureOut, { HOME: homeDir });
    assert.equal(build.status, 0, `fixture bundle failed:\n${build.stdout}\n${build.stderr}`);
    const { logCurlRepro } = await import(pathToFileURL(join(fixtureOut, "durable", "vercel.mjs")).href);

    const next = makeRng(0xc0de1234);
    const methods = ["GET", "POST", "PUT", "DELETE"];
    const debugValues = ["1", "0", "*", "workflow:*", "http", "debug", "", undefined];
    const savedDebug = process.env.DEBUG;
    const savedError = console.error;
    try {
      for (let i = 0; i < 20; i++) {
        const debug = debugValues[next() % debugValues.length];
        if (debug === undefined) delete process.env.DEBUG;
        else process.env.DEBUG = debug;
        const authValue = `Bearer auth-token-${i}-${next().toString(16)}`;
        const oidcValue = `oidc-token-${i}-${next().toString(16)}`;
        const keepCount = 1 + (next() % 3);
        const keep = [];
        for (let j = 0; j < keepCount; j++) {
          keep.push([randomizeCase(`x-trace-note-${j}`, next), `val-${i}-${j}-${next().toString(16)}`]);
        }
        const pairs = [
          [randomizeCase(AUTH_HEADER, next), authValue],
          [randomizeCase(OIDC_HEADER, next), oidcValue],
          ...keep,
        ];
        // Fisher-Yates shuffle with the fixed seed.
        for (let k = pairs.length - 1; k > 0; k--) {
          const swap = next() % (k + 1);
          [pairs[k], pairs[swap]] = [pairs[swap], pairs[k]];
        }
        const lines = [];
        console.error = (...args) => lines.push(args.map(String).join(" "));
        const method = methods[next() % methods.length];
        logCurlRepro(method, `http://127.0.0.1/api/item/${i}`, { entries: () => pairs.values() });
        const output = lines.join("\n");
        const label = `casing-fuzz[${i}] DEBUG=${JSON.stringify(debug)}`;
        assert.ok(!output.includes(authValue), `${label}: output included authorization value`);
        assert.ok(!output.includes(oidcValue), `${label}: output included OIDC header value`);
        assert.ok(!output.toLowerCase().includes(AUTH_HEADER), `${label}: output included authorization header`);
        assert.ok(!output.toLowerCase().includes(OIDC_HEADER), `${label}: output included OIDC header`);
        if (debug) {
          assert.ok(output.includes(`curl -X ${method} `), `${label}: missing curl line`);
          for (const [k, v] of keep) {
            assert.ok(output.includes(`-H "${k}: ${v}"`), `${label}: missing kept header ${k}`);
          }
        } else {
          assert.equal(output, "", `${label}: expected no output when DEBUG is empty`);
        }
      }
    } finally {
      console.error = savedError;
      if (savedDebug === undefined) delete process.env.DEBUG;
      else process.env.DEBUG = savedDebug;
    }
  });

  test("bundle-durable.mjs fails when the logCurlRepro filter marker is missing or duplicated", async () => {
    const missingRoot = join(temp, "fixture-missing");
    const missingScript = await createIsolatedBundlerFixture(missingRoot, "export function logCurlRepro() {}\n");
    const missing = runBun(missingScript, join(temp, "fixture-missing-out"), { HOME: homeDir });
    assert.notEqual(missing.status, 0, "bundler must fail when the marker is missing");
    assert.match(`${missing.stdout}\n${missing.stderr}`, /logCurlRepro/, "missing-marker failure must name logCurlRepro");

    const dupRoot = join(temp, "fixture-dup");
    const dupSource = `export function logCurlRepro(h) { return [Array.from(h)${CURL_MARKER}, Array.from(h)${CURL_MARKER}]; }\n`;
    const dupScript = await createIsolatedBundlerFixture(dupRoot, dupSource);
    const dup = runBun(dupScript, join(temp, "fixture-dup-out"), { HOME: homeDir });
    assert.notEqual(dup.status, 0, "bundler must fail when the marker appears twice");
    assert.match(`${dup.stdout}\n${dup.stderr}`, /logCurlRepro/, "duplicate-marker failure must name logCurlRepro");
  });

  test("bundled vercel.mjs skips eager zod z.compile() Function() calls on import", async () => {
    const out = join(temp, "no-z-compile-out");
    const built = runBun(join(repoRoot, "sdk/scripts/bundle-durable.mjs"), out, { HOME: homeDir });
    assert.equal(built.status, 0, built.stderr);
    const probe = spawnSync(process.execPath, ["-e", `
      let calls = 0;
      const Orig = globalThis.Function;
      const count = (args) => { if (args.some((a) => String(a).length > 0)) calls += 1; };
      globalThis.Function = new Proxy(Orig, {
        construct(t, args, nt) { count(args); return Reflect.construct(t, args, nt); },
        apply(t, thisArg, args) { count(args); return Reflect.apply(t, thisArg, args); },
      });
      await import(${JSON.stringify(join(out, "durable/vercel.mjs"))});
      console.log(calls);
    `], { encoding: "utf8" });
    assert.equal(probe.status, 0, probe.stderr);
    assert.equal(probe.stdout.trim(), "0", `expected 0 eager Function() calls on import, got ${probe.stdout.trim()}`);
  });

  let passed = 0;
  let failed = 0;
  for (const { name, body } of cases) {
    try {
      await body();
      passed += 1;
    } catch (error) {
      failed += 1;
      console.error(`FAIL ${name}: ${error?.message ?? error}`);
    }
  }
  if (failed > 0) {
    console.error(`durable bundle test failed: ${passed} passed, ${failed} failed`);
    process.exitCode = 1;
  } else {
    console.log(`durable bundle passed: ${passed} checks`);
  }
} finally {
  server.closeAllConnections();
  await new Promise((resolveClose) => server.close(resolveClose));
  await rm(temp, { recursive: true, force: true });
}
