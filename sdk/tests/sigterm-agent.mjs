#!/usr/bin/env node
// A child process for test-durable-sigterm.mjs: it runs one durable turn
// whose host tool waits, so the test can send SIGTERM while the turn runs.
// Usage: node sdk/tests/sigterm-agent.mjs <mode> <dir> <port> <addon>
import { createInterface } from "node:readline";
import { createFxAgent } from "../node.js";
import { local } from "../durable/local.mjs";

if (process.argv[2] === "app-listener") {
  process.on("SIGTERM", () => { setTimeout(() => process.exit(7), 2000); });
}
const [mode, dir, port, addon, seedArg] = process.argv.slice(2);

if (mode === "fuzz") {
  let state = Number(seedArg) >>> 0;
  const next = (n) => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) % n;
  };
  const deferred = () => {
    let resolve;
    const promise = new Promise((r) => { resolve = r; });
    return { promise, resolve };
  };
  const live = [];
  const gates = [];
  const mustHandOff = new Set();
  const handedOff = new Set();
  const beforeListeners = process.listenerCount("SIGTERM");
  const addedListeners = () => process.listenerCount("SIGTERM") - beforeListeners;
  const checkListeners = (max = 1) => {
    const count = addedListeners();
    if (count > max) {
      console.error(`seed ${seedArg}: expected <= ${max} SIGTERM listener, got ${count}`);
      process.exit(2);
    }
  };
  const durability = local({ dir });
  let nextId = 0;
  const createOne = (watch) => {
    const id = nextId++;
    const agent = createFxAgent({
      durability,
      handOffOnSigterm: watch ? { within: 5_000 } : false,
    });
    if (watch) {
      const gate = deferred();
      const orig = agent.handOff.bind(agent);
      agent.handOff = async (opts) => {
        handedOff.add(id);
        await gate.promise;
        return orig(opts);
      };
      gates.push({ id, gate });
      live.push({ id, agent });
    }
    return id;
  };
  // Keep the event loop alive so a swallowed SIGTERM hangs instead of exiting 0.
  setInterval(() => {}, 60_000);
  createOne(true);
  checkListeners();
  for (let i = 0, pre = next(4); i < pre; i++) {
    const op = next(3);
    if (op === 0) createOne(true);
    else if (op === 1) createOne(false);
    else if (live.length > 1) void live.splice(next(live.length), 1)[0].agent.close();
    checkListeners();
  }
  for (const entry of live) mustHandOff.add(entry.id);
  await new Promise((resolveSig) => {
    process.once("SIGTERM", resolveSig);
    process.kill(process.pid, "SIGTERM");
  });
  checkListeners();
  for (let i = 0, post = 4 + next(8); i < post; i++) {
    const op = next(5);
    const inFlight = gates.some(({ id }) => handedOff.has(id));
    if (op === 0) {
      const id = createOne(true);
      if (inFlight) mustHandOff.add(id);
    } else if (op === 1) {
      createOne(false);
    } else if (op === 2 && live.length > 0) {
      const removed = live.splice(next(live.length), 1)[0];
      void removed.agent.close();
      if (!handedOff.has(removed.id)) mustHandOff.delete(removed.id);
    } else if (op === 3 && live.length > 0) {
      for (const removed of live.splice(0)) {
        void removed.agent.close();
        if (!handedOff.has(removed.id)) mustHandOff.delete(removed.id);
      }
    } else if (op === 4 && gates.length > 0) {
      gates.splice(next(gates.length), 1)[0].gate.resolve();
    }
    checkListeners();
    await Promise.resolve();
    checkListeners();
  }
  for (const { gate } of gates.splice(0)) gate.resolve();
  while (addedListeners() > 0) {
    await new Promise((resolveTick) => setImmediate(resolveTick));
  }
  // Creating an agent while the re-raised SIGTERM is in flight must not
  // re-attach a listener.
  createFxAgent({ durability, handOffOnSigterm: { within: 5_000 } });
  checkListeners(0);
  for (const id of mustHandOff) {
    if (!handedOff.has(id)) {
      console.error(`seed ${seedArg}: agent ${id} was not handed off`);
      process.exit(4);
    }
  }
  await new Promise(() => {});
}

const loopbackFetch = (input, init) => {
  const url = new URL(String(input?.url ?? input));
  const method = String(init?.method ?? input?.method ?? "GET").toUpperCase();
  if (url.hostname === "ai-gateway.vercel.sh" && method === "GET") {
    return fetch(`http://127.0.0.1:${port}${url.pathname}${url.search}`, init);
  }
  return fetch(input, init);
};

const wait = {
  name: "wait",
  description: "Waits for the test",
  idempotent: false,
  inputSchema: { type: "object", properties: {} },
  execute: (_input, { signal }) => new Promise((resolveWait, rejectWait) => {
    process.stdout.write("tool-started\n");
    signal.addEventListener("abort", () => rejectWait(new Error("aborted")), { once: true });
    if (mode !== "short" && mode !== "replace-mid-handoff") return;
    const lines = createInterface({ input: process.stdin });
    lines.on("line", (line) => {
      if (line !== "go") return;
      lines.close();
      resolveWait("waited");
    });
  }),
};

const agentOptions = {
  durability: local({ dir }),
  backend: "native",
  nativeAddon: addon,
  fetch: loopbackFetch,
  apiKey: "sigterm-key",
  gatewayChatUrl: `http://127.0.0.1:${port}/chat`,
  model: "journal/model",
  tools: [wait],
};
const beforeListeners = process.listenerCount("SIGTERM");
const agent = createFxAgent({
  ...agentOptions,
  ...(mode === "off"
    ? { handOffOnSigterm: false }
    : mode === "short" || mode === "replace-mid-handoff"
      ? { handOffOnSigterm: { within: 5_000 } }
      : {}),
});
if (mode === "short") {
  // Registered after libfx's listener, so it prints once libfx has asked the
  // turn to yield.
  process.once("SIGTERM", () => console.log("sigterm-seen"));
}
if (mode === "replace-mid-handoff") {
  // Registered after libfx's listener: close the last agent and create a new
  // one while handOffAll() is still awaiting the first agent's hand-off.
  process.once("SIGTERM", () => {
    void agent.close();
    const second = createFxAgent({
      ...agentOptions,
      handOffOnSigterm: { within: 5_000 },
    });
    console.log(`listeners-after-replace ${process.listenerCount("SIGTERM") - beforeListeners}`);
    const origHandOff = second.handOff.bind(second);
    second.handOff = async (opts) => {
      console.log("second-handoff-started");
      await origHandOff(opts);
      console.log("second-handoff-finished");
    };
    const secondTurn = second.session().prompt("after sigterm");
    void secondTurn.result.catch(() => {});
    console.log("sigterm-seen");
  });
}
const turn = agent.session().prompt("use the tool");
const { sessionId } = await turn.accepted;
console.log(`session ${sessionId}`);
try {
  for await (const _ of turn) {}
} catch {
  // The parent stops this process mid-turn, so the turn may end in an error.
}
