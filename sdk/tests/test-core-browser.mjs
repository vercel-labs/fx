#!/usr/bin/env node
import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { readFile, stat } from "node:fs/promises";
import { extname, resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const root = resolve(scriptDir, "../..");
const chromeCandidates = [
  process.env.CHROME_PATH,
  "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
  "/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary",
  "/Applications/Chromium.app/Contents/MacOS/Chromium",
  "google-chrome",
  "chromium",
].filter(Boolean);
const chromeStartTimeoutMs = 15_000;

async function stopChrome(process) {
  if (process.exitCode !== null || process.signalCode !== null) return;
  process.kill();
  await new Promise((resolveExit) => process.once("exit", resolveExit));
}

const contentTypes = {
  ".html": "text/html; charset=utf-8",
  ".js": "text/javascript; charset=utf-8",
  ".wasm": "application/wasm",
};
const server = createServer(async (request, response) => {
  try {
    const pathname = decodeURIComponent(new URL(request.url, "http://localhost").pathname);
    const path = resolve(root, `.${pathname}`);
    if (path !== root && !path.startsWith(`${root}${sep}`)) throw new Error("path escapes root");
    const info = await stat(path);
    if (!info.isFile()) throw new Error("not a file");
    response.writeHead(200, { "content-type": contentTypes[extname(path)] || "application/octet-stream" });
    response.end(await readFile(path));
  } catch {
    response.writeHead(404).end("not found");
  }
});
await new Promise((resolveListen) => server.listen(0, "127.0.0.1", resolveListen));
const { port } = server.address();

let chrome;
let chromeLaunchError;
for (const candidate of chromeCandidates) {
  try {
    const args = [
      "--headless=new",
      "--no-first-run",
      "--no-default-browser-check",
      "--disable-background-networking",
      "--disable-component-update",
      "--remote-debugging-port=0",
      "about:blank",
    ];
    if (process.platform === "linux") args.unshift("--no-sandbox", "--disable-dev-shm-usage");
    chrome = spawn(candidate, args, { stdio: ["ignore", "ignore", "pipe"] });
    await new Promise((resolveStart, reject) => {
      let stderr = "";
      const fail = (error) => {
        clearTimeout(timeout);
        reject(error);
      };
      const timeout = setTimeout(() => fail(new Error(
        `timed out starting ${candidate}${stderr.trim() ? `: ${stderr.trim()}` : ""}`,
      )), chromeStartTimeoutMs);
      chrome.once("error", fail);
      chrome.once("exit", (code, signal) => fail(new Error(
        `${candidate} exited before DevTools started (${signal || code})${stderr.trim() ? `: ${stderr.trim()}` : ""}`,
      )));
      chrome.stderr.on("data", (chunk) => {
        stderr += String(chunk);
        const match = stderr.match(/DevTools listening on (ws:\/\/[^\s]+)/);
        if (!match) return;
        clearTimeout(timeout);
        chrome.off("error", fail);
        chrome.debugUrl = match[1];
        resolveStart();
      });
    });
    break;
  } catch (error) {
    chromeLaunchError = error;
    if (chrome) await stopChrome(chrome);
    chrome = null;
  }
}
if (!chrome) {
  server.close();
  console.error(`Chrome could not be started: ${chromeLaunchError?.message || "no executable found"}`);
  process.exit(2);
}

let nextId = 1;
const pending = new Map();
const events = new Map();
const socket = new WebSocket(chrome.debugUrl);
await new Promise((resolveOpen, reject) => {
  socket.addEventListener("open", resolveOpen, { once: true });
  socket.addEventListener("error", reject, { once: true });
});
socket.addEventListener("message", ({ data }) => {
  const message = JSON.parse(data);
  if (message.id) {
    const waiter = pending.get(message.id);
    if (!waiter) return;
    pending.delete(message.id);
    if (message.error) waiter.reject(new Error(message.error.message));
    else waiter.resolve(message.result);
    return;
  }
  for (const listener of events.get(message.method) || []) listener(message.params);
});
function command(method, params = {}, sessionId) {
  const id = nextId++;
  socket.send(JSON.stringify({ id, method, params, ...(sessionId ? { sessionId } : {}) }));
  return new Promise((resolveCommand, reject) => pending.set(id, { resolve: resolveCommand, reject }));
}
async function waitFor(expression, sessionId, timeoutMs = 10000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const result = await command("Runtime.evaluate", { expression, returnByValue: true, awaitPromise: true }, sessionId);
    if (result.exceptionDetails) throw new Error(result.exceptionDetails.text);
    if (result.result.value) return result.result.value;
    await new Promise((resolveWait) => setTimeout(resolveWait, 25));
  }
  let diagnostic;
  try {
    diagnostic = await command("Runtime.evaluate", {
      expression: "window.__fxCoreTest || window.__fxBrowserTerminalTest || null",
      returnByValue: true,
    }, sessionId);
  } catch {}
  throw new Error(`timed out waiting for ${expression}; last value=${JSON.stringify(diagnostic?.result?.value)}`);
}
async function runCase(name, query, verify) {
  const { targetId } = await command("Target.createTarget", { url: "about:blank" });
  const { sessionId } = await command("Target.attachToTarget", { targetId, flatten: true });
  await command("Runtime.enable", {}, sessionId);
  await command("Page.enable", {}, sessionId);
  const exceptions = [];
  const listener = (params) => {
    if (params.targetId === targetId || !params.targetId) exceptions.push(params.exceptionDetails?.text || "browser exception");
  };
  const list = events.get("Runtime.exceptionThrown") || [];
  list.push(listener);
  events.set("Runtime.exceptionThrown", list);
  try {
    await command("Page.navigate", { url: `http://127.0.0.1:${port}/sdk/index.html?${query}` }, sessionId);
    const result = await waitFor("window.__fxCoreTest && ['completed', 'failed', 'unsupported'].includes(window.__fxCoreTest.state) && window.__fxCoreTest", sessionId);
    if (exceptions.length) throw new Error(exceptions.join("; "));
    verify(result);
    console.log(`browser core ${name} passed`);
  } finally {
    events.set("Runtime.exceptionThrown", list.filter((entry) => entry !== listener));
    await command("Target.closeTarget", { targetId });
  }
}
function expect(condition, message) {
  if (!condition) throw new Error(message);
}
function withTimeout(promise, message, timeoutMs) {
  let timer;
  return Promise.race([
    promise,
    new Promise((_, reject) => {
      timer = setTimeout(() => reject(new Error(message)), timeoutMs);
    }),
  ]).finally(() => clearTimeout(timer));
}

try {
  await runCase("incremental stream", "transport=mock&autorun=say%20hello&chunk-delay=75&model=sdk%2Fchrome-model&mode=code", (result) => {
    const modelChunks = result.chunks;
    expect(!modelChunks.some((chunk) => chunk.includes("[context]")), `a context notice reached the stream ${JSON.stringify(modelChunks)}`);
    expect(result.stopReason === "end_turn", `unexpected stop reason ${result.stopReason}`);
    expect(modelChunks.join("").trimEnd() === "hello world", `unexpected chunks ${JSON.stringify(result.chunks)}`);
    expect(modelChunks.filter((chunk) => chunk.trim()).length >= 2, "browser stream was buffered");
    expect(result.fetchCalls === 1, `expected one prompt fetch, got ${result.fetchCalls}`);
    expect(result.model === "sdk/chrome-model", `unexpected model ${result.model}`);
    expect(JSON.stringify(result.api) === JSON.stringify(["checkpoint", "close", "followUp", "prompt", "resume", "sessionId"]), `unexpected public API ${JSON.stringify(result.api)}`);
  });
  await runCase("Blob prompt", "transport=mock&autorun=describe&model=sdk%2Fchrome-model&blob-prompt=1", (result) => {
    expect(result.stopReason === "end_turn", `unexpected stop reason ${result.stopReason}`);
    expect(result.blobSent === true, "browser Blob image was not sent as a validated file part");
    expect(result.fetchCalls === 1, `expected one prompt fetch, got ${result.fetchCalls}`);
  });
  await runCase("iframe File prompt", "transport=mock&autorun=describe&model=sdk%2Fchrome-model&blob-prompt=1&blob-iframe=1", (result) => {
    expect(result.crossRealm === true, "test File was not created in another realm");
    expect(result.stopReason === "end_turn", `unexpected stop reason ${result.stopReason}`);
    expect(result.blobSent === true, "iframe File was not sent as a validated file part");
  });
  await runCase("stalled cancellation", "transport=stall&autorun=wait&cancel-after=50", (result) => {
    expect(result.stopReason === "cancelled", `unexpected stop reason ${result.stopReason}`);
    expect(result.fetchAborted, "browser fetch did not receive abort");
    expect(JSON.stringify(result.api) === JSON.stringify(["checkpoint", "close", "followUp", "prompt", "resume", "sessionId"]), `unexpected public API ${JSON.stringify(result.api)}`);
  });
  await runCase("host tool and skill", "transport=mock&autorun=use%20the%20tool&host-tool=1&host-skill=1&model=sdk%2Fchrome-model", (result) => {
    expect(result.stopReason === "end_turn", `unexpected stop reason ${result.stopReason}`);
    expect(result.chunks.join("").trimEnd() === "tool done", `unexpected chunks ${JSON.stringify(result.chunks)}`);
    expect(result.fetchCalls === 2, `expected two prompt fetches, got ${result.fetchCalls}`);
    expect(result.toolAdvertised, "browser host tool was not advertised");
    expect(result.toolCalls === 1, `browser host tool ran ${result.toolCalls} times`);
    expect(result.toolResultSent, "browser host tool result did not reach the next model step");
    expect(result.skillSent, "browser host-provided skill instructions were omitted");
  });
  await runCase("unsupported UI", "force-unsupported=1", (result) => {
    expect(result.state === "unsupported", `unexpected state ${result.state}`);
  });

  // Exercise the public browser SDK without starting the demo's live transport.
  {
    const { targetId } = await command("Target.createTarget", { url: "about:blank" });
    try {
      const { sessionId } = await command("Target.attachToTarget", { targetId, flatten: true });
      await command("Runtime.enable", {}, sessionId);
      await command("Page.enable", {}, sessionId);
      await command("Page.navigate", { url: `http://127.0.0.1:${port}/sdk/index.html?force-unsupported=1` }, sessionId);
      await waitFor("window.__fxCoreTest?.state === 'unsupported'", sessionId);
      const evaluated = await withTimeout(command("Runtime.evaluate", {
        awaitPromise: true,
        returnByValue: true,
        expression: `(async () => {
          const expect = ${expect.toString()};
          const { createFxEngine } = await import('/sdk/browser.js');
          const response = await fetch('/zig-out/bin/fx-core.wasm', { cache: 'no-store' });
          expect(response.ok, 'local core WASM fetch failed: ' + response.status);
          const wasm = await response.arrayBuffer();
          const astra = 'openai/gpt-6-astra';
          const sol = 'openai/gpt-5.6-sol';
          const pricing = { input_cache_read: '0.000001', service_tiers: {
            ultrafast: { input: '0.00006', output: '0.0003', input_cache_read: '0.000006' },
          } };
          const cases = [
            { name: 'priced Sol true', model: sol, ultrafast: true },
            { name: 'Astra false', model: astra, ultrafast: false },
            { name: 'unpriced Sol rejection', model: sol, ultrafast: true, reject: true },
          ];
          const passed = [];
          for (const scenario of cases) {
            let agent;
            let catalogFetches = 0;
            const requests = [];
            const fakeFetch = async (_url, init = {}) => {
              const method = String(init.method ?? 'GET').toUpperCase();
              if (method === 'GET') {
                catalogFetches++;
                return Response.json({ object: 'list', data: [
                  { id: astra, type: 'language', owned_by: 'openai', pricing },
                  { id: sol, type: 'language', owned_by: 'openai', ...(scenario.reject ? {} : { pricing }) },
                ] });
              }
              expect(method === 'POST', scenario.name + ': unexpected method ' + method);
              requests.push({ body: JSON.parse(new TextDecoder().decode(init.body)),
                model: new Headers(init.headers).get('ai-language-model-id') });
              const frames = [
                { type: 'text-delta', delta: 'ok' },
                { type: 'finish', finishReason: { unified: 'stop', raw: 'stop' },
                  usage: { inputTokens: { total: 3 }, outputTokens: { total: 2 } },
                  providerMetadata: { gateway: { serviceTier: 'ultrafast', cost: '0.00036' } } },
              ];
              return new Response(frames.map(frame => 'data: ' + JSON.stringify(frame) + '\\n\\n').join('') + 'data: [DONE]\\n\\n',
                { headers: { 'content-type': 'text/event-stream' } });
            };
            try {
              try {
                agent = await createFxEngine({ wasm, apiKey: 'browser-ultrafast-test-key',
                  model: { id: scenario.model, ultrafast: scenario.ultrafast }, fetch: fakeFetch });
              } catch (error) {
                if (!scenario.reject) throw error;
                expect(error.code === 'LIBFX_MODEL_UNSUPPORTED_ULTRAFAST', 'unexpected rejection code: ' + error.code);
                expect(error.model === sol && error.capability === 'ultrafast', 'rejection omitted Sol capability');
                expect(/Ultrafast mode is not available/.test(error.message), 'unexpected rejection: ' + error.message);
                expect(catalogFetches === 1 && requests.length === 0, 'unpriced Sol sent a completion POST');
                passed.push(scenario.name);
                continue;
              }
              expect(!scenario.reject, 'unpriced Sol creation unexpectedly succeeded');
              expect(catalogFetches === (scenario.ultrafast ? 1 : 0), scenario.name + ': wrong creation fetch count');
              const turn = agent.prompt('say ok');
              let text = '';
              for await (const event of turn) if (event.type === 'text_delta') text += event.delta;
              expect((await turn.result).stopReason === 'end_turn' && text === 'ok', scenario.name + ': unexpected reply ' + text);
              expect(requests.length === 1 && requests[0].model === scenario.model, scenario.name + ': wrong completion model/count');
              const options = requests[0].body.providerOptions;
              expect(options?.openai?.serviceTier === (scenario.ultrafast ? 'ultrafast' : undefined), scenario.name + ': wrong service tier');
              expect(JSON.stringify(options?.gateway?.only) === (scenario.ultrafast ? '["openai"]' : undefined), scenario.name + ': wrong provider route');
              expect(options?.gateway?.speed === undefined && options?.gateway?.fast === undefined, scenario.name + ': Fast leaked');
              passed.push(scenario.name);
            } finally {
              await agent?.close();
            }
          }
          return passed;
        })()`,
      }, sessionId), "browser Ultrafast case timed out", 15000);
      expect(!evaluated.exceptionDetails, evaluated.result?.description || evaluated.exceptionDetails?.text || "browser Ultrafast exception");
      expect(JSON.stringify(evaluated.result.value) === JSON.stringify([
        "priced Sol true", "Astra false", "unpriced Sol rejection",
      ]), `unexpected browser Ultrafast cases ${JSON.stringify(evaluated.result.value)}`);
      console.log("browser core ultrafast routing and eligibility passed");
    } finally {
      await command("Target.closeTarget", { targetId });
    }
  }

  // Image sessions in a real browser: a durable session holds more images than
  // a 4 MiB checkpoint, an engine's store reopens with its images, and a
  // request the provider refuses as too large goes again with fewer images.
  {
    const { targetId } = await command("Target.createTarget", { url: "about:blank" });
    try {
      const { sessionId } = await command("Target.attachToTarget", { targetId, flatten: true });
      await command("Runtime.enable", {}, sessionId);
      await command("Page.enable", {}, sessionId);
      await command("Page.navigate", { url: `http://127.0.0.1:${port}/sdk/index.html?force-unsupported=1` }, sessionId);
      await waitFor("window.__fxCoreTest?.state === 'unsupported'", sessionId);
      const evaluated = await withTimeout(command("Runtime.evaluate", {
        awaitPromise: true,
        returnByValue: true,
        expression: `(async () => {
          const expect = ${expect.toString()};
          const { createFxAgent, createFxEngine, createMemoryPersistence, memory } = await import('/sdk/browser.js');
          const response = await fetch('/zig-out/bin/fx-core.wasm', { cache: 'no-store' });
          expect(response.ok, 'local core WASM fetch failed: ' + response.status);
          const wasm = await response.arrayBuffer();
          const apiKey = 'browser-image-test-key';
          const model = 'sdk/chrome-vision';
          const newline = String.fromCharCode(10);
          // A 1x1 PNG, followed by bytes the salt makes unique, size bytes in all.
          const head = Uint8Array.from(atob('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP0cAAAAASUVORK5CYII='), (c) => c.charCodeAt(0));
          const png = (size, salt) => {
            const bytes = new Uint8Array(size);
            bytes.set(head);
            let x = (salt * 2654435761) >>> 0 || 1;
            for (let i = head.length; i < size; i += 1) {
              x ^= x << 13; x >>>= 0; x ^= x >>> 17; x ^= x << 5; x >>>= 0;
              bytes[i] = x & 255;
            }
            return bytes;
          };
          const base64 = (bytes) => {
            let text = '';
            for (let i = 0; i < bytes.length; i += 32768) text += String.fromCharCode(...bytes.subarray(i, i + 32768));
            return btoa(text);
          };
          const requests = [];
          let refuseOver = Infinity;
          const fakeFetch = async (_url, init = {}) => {
            const method = String(init.method ?? 'GET').toUpperCase();
            if (method === 'GET') {
              return Response.json({ object: 'list', data: [{ id: model, type: 'language', owned_by: 'sdk', tags: ['vision', 'file-input'] }] });
            }
            const body = new TextDecoder().decode(init.body);
            requests.push(body);
            if (body.length > refuseOver) {
              return Response.json({ error: { message: 'request entity too large', type: 'invalid_request_error' } }, { status: 413 });
            }
            const frames = [
              { type: 'text-delta', delta: 'seen' },
              { type: 'finish', finishReason: { unified: 'stop', raw: 'stop' }, usage: { inputTokens: { total: 3 }, outputTokens: { total: 1 } } },
            ];
            return new Response(frames.map((frame) => 'data: ' + JSON.stringify(frame) + newline + newline).join('') + 'data: [DONE]' + newline + newline,
              { headers: { 'content-type': 'text/event-stream' } });
          };
          const fileParts = (body) => body.split('"type":"file"').length - 1;
          const finish = async (turn) => {
            for await (const _ of turn) {}
            return turn.result;
          };
          const passed = [];

          // Three turns with two 2 MiB images each: 12 MiB, three times a checkpoint's 4 MiB.
          const agent = createFxAgent({ wasm, apiKey, model, fetch: fakeFetch, durability: memory() });
          try {
            const session = agent.session();
            for (let turn = 0; turn < 3; turn += 1) {
              const { stopReason, error } = await finish(session.prompt([
                { type: 'text', text: 'look ' + turn },
                { type: 'image', mimeType: 'image/png', data: base64(png(2 * 1024 * 1024, 2 * turn + 1)) },
                { type: 'image', mimeType: 'image/png', data: base64(png(2 * 1024 * 1024, 2 * turn + 2)) },
              ]));
              expect(stopReason === 'end_turn', 'durable image turn ' + turn + ' ended ' + stopReason + ': ' + (error?.message ?? ''));
            }
            expect(fileParts(requests.at(-1)) === 6, 'the last durable request carried ' + fileParts(requests.at(-1)) + ' images, not 6');
            passed.push('durable session past 4 MiB of images');
          } finally {
            await agent.close();
          }

          // An engine that records to a store, then a new engine on that store.
          const persistence = createMemoryPersistence();
          const first = await createFxEngine({ wasm, apiKey, model, fetch: fakeFetch, persistence });
          try {
            const { stopReason } = await finish(first.prompt([
              { type: 'text', text: 'remember this' },
              { type: 'image', data: new Blob([png(64 * 1024, 7)], { type: 'image/png' }) },
            ]));
            expect(stopReason === 'end_turn', 'engine image turn ended ' + stopReason);
          } finally {
            await first.close();
          }
          const reopened = await createFxEngine({ wasm, apiKey, model, fetch: fakeFetch, persistence });
          try {
            const before = requests.length;
            const { stopReason } = await finish(reopened.prompt('what did I send?'));
            expect(stopReason === 'end_turn', 'reopened engine turn ended ' + stopReason);
            expect(requests.length === before + 1 && fileParts(requests.at(-1)) === 1, 'the reopened engine did not send the earlier image');
            passed.push('engine store reopens with its image');
          } finally {
            await reopened.close();
          }

          // A second image turn whose request the provider refuses until it
          // leaves the first turn's image out.
          const engine = await createFxEngine({ wasm, apiKey, model, fetch: fakeFetch });
          try {
            const look = (text, salt) => finish(engine.prompt([
              { type: 'text', text },
              { type: 'image', data: new Blob([png(512 * 1024, salt)], { type: 'image/png' }) },
            ]));
            expect((await look('first', 11)).stopReason === 'end_turn', 'first image turn did not end');
            refuseOver = requests.at(-1).length * 1.5;
            const before = requests.length;
            const { stopReason } = await look('second', 12);
            refuseOver = Infinity;
            const sent = requests.slice(before).map(fileParts);
            expect(stopReason === 'end_turn', 'the refused turn ended ' + stopReason);
            expect(JSON.stringify(sent) === '[2,1]', 'expected a refused request with 2 images, then one with 1; got ' + JSON.stringify(sent));
            passed.push('a refused request goes again with fewer images');
          } finally {
            await engine.close();
          }
          return passed;
        })()`,
      }, sessionId), "browser image session case timed out", 90000);
      expect(!evaluated.exceptionDetails, evaluated.result?.description || evaluated.exceptionDetails?.text || "browser image session exception");
      expect(JSON.stringify(evaluated.result.value) === JSON.stringify([
        "durable session past 4 MiB of images", "engine store reopens with its image", "a refused request goes again with fewer images",
      ]), `unexpected browser image cases ${JSON.stringify(evaluated.result.value)}`);
      console.log("browser core image sessions passed");
    } finally {
      await command("Target.closeTarget", { targetId });
    }
  }

  const { targetId } = await command("Target.createTarget", { url: "about:blank" });
  const { sessionId } = await command("Target.attachToTarget", { targetId, flatten: true });
  try {
    await command("Runtime.enable", {}, sessionId);
    await command("Page.enable", {}, sessionId);
    await command("Page.navigate", { url: `http://127.0.0.1:${port}/sdk/browser-test-terminal.html` }, sessionId);
    const result = await withTimeout(
      waitFor("window.__fxBrowserTerminalTest && ['completed', 'failed'].includes(window.__fxBrowserTerminalTest.state) && window.__fxBrowserTerminalTest", sessionId),
      "browser terminal case timed out",
      15000,
    );
    expect(result.state === "completed", result.error || `unexpected terminal state ${result.state}`);
    expect(result.code === 0, `unexpected terminal exit code ${result.code}`);
    expect(result.output.includes("Run /help for commands"), "browser terminal startup output missing");
    expect(result.inputTaskRanDuringStream, "browser terminal input task was blocked until the buffered stream finished");
    expect(result.draftRenderedDuringStream, "browser terminal input rendered only after the stream source closed");
    expect(result.activeClearFetchAborted, "active /clear did not abort the browser fetch");
    expect(result.activeClearSessionRendered, "active /clear did not render a fresh browser session");
    expect(result.activeClearFollowupFresh, "browser follow-up retained cancelled session history");
    expect(result.dataListeners === 0, `browser terminal leaked ${result.dataListeners} data listener(s)`);
    expect(result.resizeListeners === 0, `browser terminal leaked ${result.resizeListeners} resize listener(s)`);
    console.log("browser terminal startup and shutdown passed");
  } finally {
    await command("Target.closeTarget", { targetId });
  }
} finally {
  socket.close();
  await stopChrome(chrome);
  server.close();
}
