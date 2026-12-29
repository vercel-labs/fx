// fx as a harness of the durable core in durable.js: `createFxAgent` is that
// core running fx engines. Everything the core needs to know about fx is
// here; the core itself knows only the harness contract.
import { checkPromptInput, coreAnswered, engineInternals, hostToolFields, journalMarksWanted, normalizeInstructions, normalizeModelChoice, resumeAfterCutoff, resumeCancelled, resumeOutputShown } from "./engine.js";
import { createCredentialMemory, credentialMemory } from "./subscription.js";

const encoder = new TextEncoder();
// Every worker reads each record since the session's last checkpoint, so a
// durable session checkpoints far sooner than the engine's default.
const durableCheckpointAfterBytes = 64 * 1024;

/**
 * The fx harness for `createDurableAgentFactory`. `createEngine(options)`
 * returns a `createFxEngine` session, and `defaultApiKey(durability)` the
 * credential when the caller passes none.
 */
export function fxHarness({ createEngine, defaultApiKey = async () => undefined }) {
  return (options) => {
    const { checkpoint, ...engineOptions } = options;
    // `env` is refused here as well as by the engine, so the error names
    // createFxAgent() when the agent is created, not when a session opens.
    for (const name of ["env", "persistence", "checkpointAfterBytes", "sessionId", "inputsDurable", "toolContext"]) {
      if (Object.hasOwn(engineOptions, name)) throw new TypeError(`createFxAgent() does not accept ${name}`);
    }
    const { onPermission } = engineOptions;
    if (onPermission !== undefined && typeof onPermission !== "function") {
      throw new TypeError("onPermission must be a function");
    }
    // Read once: the engine of each session gets this copy, so it runs the
    // tools that were checked here, and reruns only those checked idempotent.
    const tools = toolSnapshot(engineOptions.tools);
    const idempotent = idempotentTools(tools);
    // One for all of this agent's sessions, so they refresh an account once.
    const credentials = createCredentialMemory();
    return {
      ...(checkpoint === undefined ? {} : { seed: snapshotOf(checkpointBytesOf(checkpoint)) }),
      settings: sessionSettings,
      // What a session's prompt() refuses before storing anything: whatever
      // this agent's engines would refuse.
      checkPrompt(input) {
        checkPromptInput(input, { resizeImage: engineOptions.resizeImage });
      },
      async open({ sessionId, store, context, settings, durability, ready }) {
        const apiKey = engineOptions.apiKey ?? await defaultApiKey(durability);
        const engine = await createEngine({
          ...withSettings(engineOptions, settings),
          ...(apiKey === undefined ? {} : { apiKey }),
          ...(tools === undefined ? {} : { tools: ready === undefined ? tools : claimedTools(tools, ready) }),
          ...(onPermission === undefined ? {} : { onPermission: ready === undefined ? onPermission : claimedPermission(onPermission, ready) }),
          sessionId,
          [credentialMemory]: credentials,
          // The core folds the session from the marks on each record.
          persistence: { ...store, [journalMarksWanted]: true },
          inputsDurable: true,
          // A turn's end saves a checkpoint once the records since the last
          // one reach this many bytes, so a short turn writes none and a
          // worker reads back little; where a turn yields, the core saves
          // one itself before it lets the session go.
          checkpointAfterBytes: durableCheckpointAfterBytes,
          ...(context === undefined || context === null ? {} : { toolContext: context }),
        });
        return fxSession(engine, idempotent);
      },
    };
  };
}

// What `agent.session(id, { model, instructions })` sets for the turns it
// starts, checked as the engine checks it, since the core stores it with each
// prompt; undefined when it sets neither. Each setting is read once, into a
// copy, and the copy is what is checked and stored: an accessor can return
// something else the next time it is read.
function sessionSettings({ model, instructions } = {}) {
  if (model === undefined && instructions === undefined) return undefined;
  const settings = {};
  if (model !== undefined) {
    if (typeof model !== "string" && (model === null || typeof model !== "object" || Array.isArray(model))) {
      throw new TypeError("session model must be a model id or a model object");
    }
    settings.model = typeof model === "string" ? model : { ...model };
    normalizeModelChoice({ model: settings.model });
  }
  if (instructions !== undefined) {
    // By index, as an Array subclass can make its own copy return anything.
    settings.instructions = Array.isArray(instructions) ? Array.from({ length: instructions.length }, (_, index) => instructions[index]) : instructions;
    normalizeInstructions(settings.instructions);
  }
  return JSON.parse(JSON.stringify(settings));
}

// The agent's engine options with a session's settings over them. A
// session's model replaces the agent's whole model choice, its effort and
// fast options included.
function withSettings(engineOptions, settings) {
  if (!settings) return engineOptions;
  const { model: _model, effort: _effort, fast: _fast, ultrafast: _ultrafast, ...rest } = engineOptions;
  return {
    ...(settings.model === undefined ? engineOptions : { ...rest, model: settings.model }),
    ...(settings.instructions === undefined ? {} : { instructions: settings.instructions }),
  };
}

// The engine reports a fenced write as the cause of the append that failed;
// the core knows a fence by its own `FX_FENCED` code.
const unwrapFence = (error) => (error?.cause?.code === "FX_FENCED" ? error.cause : error);

// How long a failed turn waits to learn whether its core exited.
const exitWaitMs = 1000;

// A failed turn's error as the core reads it: a fence; a turn the core
// ended with an error; or, when the core exited under it, a harness that
// stopped, which the next delivery replaces.
async function turnError(error, exited) {
  const unwrapped = unwrapFence(error);
  if (unwrapped?.code === "FX_FENCED" || unwrapped?.[coreAnswered]) return unwrapped;
  let timer;
  const gone = await Promise.race([
    exited.then(() => true, () => true),
    new Promise((resolve) => { timer = setTimeout(() => resolve(false), exitWaitMs); }),
  ]).finally(() => clearTimeout(timer));
  if (!gone) return unwrapped;
  return Object.assign(new Error(String(unwrapped?.message ?? unwrapped), { cause: unwrapped }), { code: "FX_HARNESS_STOPPED" });
}

function fxTurn(turn, exited) {
  const result = turn.result.catch(async (error) => { throw await turnError(error, exited); });
  void result.catch(() => {});
  return {
    result,
    steer: (text, id) => turn.steer(text, id),
    endForSteer: () => turn[engineInternals]?.endForSteer(),
    yield: () => turn.yield(),
    cancel: (options) => turn.cancel(options),
    async *[Symbol.asyncIterator]() {
      try {
        for await (const event of turn) yield event;
      } catch (error) {
        throw await turnError(error, exited);
      }
    },
  };
}

// A turn the engine would not start because of its input: it ends at once
// with an error and stores nothing.
function refusedTurn(error) {
  return {
    result: Promise.resolve({ stopReason: "error", usage: {}, error: { name: error?.name ?? "Error", message: String(error?.message ?? error) } }),
    steer: async () => {},
    endForSteer: async () => {},
    yield: async () => {},
    cancel() {},
    async *[Symbol.asyncIterator]() {},
  };
}

function fxSession(engine, idempotent) {
  const internals = engine[engineInternals];
  return {
    prompt: (input, options) => {
      try {
        return fxTurn(engine.prompt(input, options), internals.exited);
      } catch (error) {
        // The engine refuses an input it cannot take with a TypeError or a
        // RangeError. Any other throw means it cannot run a turn at all.
        if (error instanceof TypeError || error instanceof RangeError) return refusedTurn(error);
        throw error;
      }
    },
    // A call left running reruns only when running it twice is safe, and
    // with `rerun: false` not even then. Any other call is never run again:
    // the model is told it may have partly run, and the turn goes on.
    // The session's stream already holds what the turn sent before it
    // stopped, so the resume does not send it again. With `cancelled`, the
    // host holds a cancel of the turn: it ends cancelled and sends nothing.
    resume: ({ rerun = true, afterCutoff = false, cancelled = false, ...options } = {}) => fxTurn(engine.resume({ ...options, [resumeOutputShown]: true, [resumeAfterCutoff]: afterCutoff === true, [resumeCancelled]: cancelled === true, onAmbiguous: (call) => (rerun && idempotent.has(call.name) ? "rerun" : undefined) }), internals.exited),
    get openTurn() {
      return internals.openTurn;
    },
    settled: () => internals.settled().catch((error) => { throw unwrapFence(error); }),
    saveCheckpoint: () => internals.checkpoint(),
    exportCheckpoint: () => engine.checkpoint(),
    close: () => engine.close(),
  };
}

// The caller's tools, read once, in their shape: a list by index, as an Array
// subclass can make its own methods return anything, and each tool's fields
// once. A tool's execute() still runs as a method of the caller's tool.
// Anything that is not a tool stays as it is, for the engine to refuse.
function toolSnapshot(tools) {
  const copy = (tool) => {
    if (!tool || typeof tool !== "object") return tool;
    const fields = hostToolFields(tool);
    const { execute } = fields;
    return typeof execute !== "function" ? fields : { ...fields, execute: (...args) => Reflect.apply(execute, tool, args) };
  };
  if (Array.isArray(tools)) return Array.from({ length: tools.length }, (_, index) => copy(tools[index]));
  if (tools && typeof tools === "object") return Object.fromEntries(Object.entries(tools).map(([key, tool]) => [key, copy(tool)]));
  return tools;
}

// A snapshot's tools as a list, a keyed tool named by its key when it has no
// name of its own.
function toolEntries(tools) {
  if (Array.isArray(tools)) return tools;
  if (tools && typeof tools === "object") return Object.entries(tools).map(([key, tool]) => (tool && typeof tool === "object" ? { ...tool, name: tool.name ?? key } : tool));
  return [];
}

// A snapshot's tools as a worker runs them: a turn can start before the
// worker's claim on the session lands, and no tool runs before it does.
function claimedTools(tools, ready) {
  const claimed = (tool) => {
    if (typeof tool?.execute !== "function") return tool;
    const { execute } = tool;
    return {
      ...tool,
      async execute(...args) {
        if (!(await ready)) throw new Error("this worker's claim on the session failed");
        return execute(...args);
      },
    };
  };
  if (Array.isArray(tools)) return tools.map(claimed);
  if (tools && typeof tools === "object") return Object.fromEntries(Object.entries(tools).map(([key, tool]) => [key, claimed(tool)]));
  return tools;
}

// Wait for the worker's claim before asking the host for permission; if the
// claim fails, stay silent until the speculative turn cancels on handoff.
function claimedPermission(onPermission, ready) {
  if (ready === undefined || typeof onPermission !== "function") return onPermission;
  return async (request, context) => {
    const signal = context?.signal;
    if (signal?.aborted) return "deny";
    let onAbort;
    const aborted = new Promise((resolve) => { onAbort = () => resolve(false); });
    signal?.addEventListener("abort", onAbort, { once: true });
    let claimed;
    try {
      claimed = await Promise.race([Promise.resolve(ready).then((value) => Boolean(value), () => false), aborted]);
    } finally {
      signal?.removeEventListener("abort", onAbort);
    }
    if (signal?.aborted) return "deny";
    if (!claimed) {
      if (signal) await new Promise((resolve) => signal.addEventListener("abort", resolve, { once: true }));
      return "deny";
    }
    return onPermission(request, context);
  };
}

// The tools whose cut-off calls run again. Every tool the host runs must say
// whether that is safe, so the choice is never a default: `idempotent: true`
// when running a call twice is harmless, `false` when it is not. A tool that
// is not an object is left for the engine to refuse. Each property is read
// once, so an accessor can't show the check one answer and the rerun another.
function idempotentTools(tools) {
  const names = new Set();
  for (const [index, tool] of toolEntries(tools).entries()) {
    if (!tool || typeof tool !== "object") continue;
    const { providerExecuted, idempotent, name } = tool;
    if (providerExecuted === true) continue;
    if (typeof idempotent !== "boolean") {
      throw new TypeError(`tool ${typeof name === "string" ? name : index} must set idempotent: true if running a call twice is safe, or idempotent: false if it is not`);
    }
    if (idempotent && typeof name === "string") names.add(name);
  }
  return names;
}

function checkpointBytesOf(value) {
  if (value instanceof Uint8Array) return value;
  if (value instanceof ArrayBuffer) return new Uint8Array(value);
  if (ArrayBuffer.isView(value)) return new Uint8Array(value.buffer, value.byteOffset, value.byteLength);
  throw new TypeError("checkpoint must be bytes");
}

// A kernel checkpoint as the snapshot a session's log starts from: `FXSN`,
// version 1, then the event it covers through, the turn after it, and no
// turn id. The seed counts as the session's first event, so the engine's
// own events start at seq 2.
function snapshotOf(checkpoint) {
  const bytes = new Uint8Array(4 + 1 + 8 + 8 + 1 + checkpoint.byteLength);
  bytes.set(encoder.encode("FXSN"), 0);
  bytes[4] = 1;
  const view = new DataView(bytes.buffer);
  view.setBigUint64(5, 1n, true);
  view.setBigUint64(13, 1n, true);
  bytes[21] = 0;
  bytes.set(checkpoint, 22);
  return bytes;
}
