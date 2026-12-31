// The fx engine: options, sessions, journals and checkpoints, prompts,
// tools, and errors. It runs on the runtime its caller supplies, the native
// addon or the WebAssembly host, and loads neither itself.
import { maxCoreMessageBytes } from "./core-output.js";
import { codexSubscription } from "./chatgpt.js";
import { customProviderDefinition, customProviderSpec } from "./custom-provider.js";
import { googleApiKeySpec, googlePlanSpec } from "./google.js";
import { grokSubscription } from "./grok.js";
import { hostFetch as credentialedFetch } from "./oauth.js";
import { createSubscriptionAuthorizer, credentialMemory } from "./subscription.js";
import { toolObservation } from "./tool-observation.js";

// Providers that run on a user's plan, authorized by the host's credentials.
const subscriptionProviders = new Set(["codex", "grok"]);
// Built-in providers authorized by a host-supplied API key.
const apiKeyProviders = new Set(["google"]);

const encoder = new TextEncoder();
const decoder = new TextDecoder();
const strictDecoder = new TextDecoder("utf-8", { fatal: true });
const maxInstructionsBytes = 64 * 1024;
const maxApiKeyBytes = 64 * 1024;
const maxModelBytes = 1024;
// Matches the kernel's ReasoningEffort.max_name_bytes.
const maxEffortBytes = 64;
const maxUrlBytes = 16 * 1024;
// The answer a resumed turn gives a call its crash left running; matches
// unfinished_tool_output in session_adapter.zig.
const unfinishedToolOutput = "fx stopped while this tool was running, so it may have partly run. Check its effects before running it again.";
const maxModelCatalogBytes = 4 * 1024 * 1024;
const maxModelCatalogEntries = 10_000;
const chatModelTypes = new Set(["language", "router", "virtual"]);
const transportActivityIntervalMs = 250;
const maxUnreadEventBytes = 1024 * 1024;
const maxUnreadEvents = 256;
// Prompt images travel as raw bytes beside the ACP frame and are base64
// encoded only in the model request. An image may use 5 MiB of encoded
// request data, and a prompt's images 8 MiB, so the raw limits are 3/4 of that.
// The kernel still validates content and media type, and holds a prompt to
// these limits too: `max_libfx_prompt_images` and
// `max_libfx_prompt_images_bytes` in src/core/images/image_attachments.zig
// must match them.
const maxPromptImages = 8;
const maxPromptImageDataBytes = 5 * 1024 * 1024;
const maxPromptImagesDataBytes = 8 * 1024 * 1024;
const maxPromptImageBytes = (maxPromptImageDataBytes / 4) * 3;
const maxPromptImagesBytes = (maxPromptImagesDataBytes / 4) * 3;
// Matches max_tool_images in src/core/images/image_data.zig.
const maxToolResultImages = 8;
const maxImageMimeTypeLength = 128;
// Matches the native attachment table: one prompt's images or one checkpoint.
const maxPendingAttachments = 8;
const maxPendingAttachmentBytes = 8 * 1024 * 1024;
// Matches the core's kernel checkpoint limit (max_checkpoint_bytes).
const maxCheckpointBytes = 4 * 1024 * 1024;
// Matches the core's journal load limit (journal.max_load_bytes).
const maxJournalBytes = 4 * 1024 * 1024;
// The core's ACP reader drops frames over 8 MiB without a request id to answer
// (jsonrpc frame_resource_byte_limit), so the SDK must never emit one. The
// envelope allowance covers the JSON-RPC wrapper, trailing newline, worst-case
// sessionId (255), turnId (128), yieldAt, inputId/inputAccepted, and per-image
// stored SHA-256 names (up to maxPromptImages).
const maxPromptFrameBytes = 8 * 1024 * 1024;
const promptFrameEnvelopeBytes = 2048;
const maxSteeringMessageBytes = 64 * 1024;
const maxSteeringMessages = 64;
const maxSteeringQueueBytes = 1024 * 1024;
// tool_start events carry a bounded preview of the tool input; larger inputs
// are marked truncated instead of dropped or sent whole.
const maxToolStartInputBytes = 64 * 1024;

// A model id as the core reads it, as the fx CLI reads FX_MODEL: the spaces
// around it cut, and an id of only spaces names no model.
function modelIdText(model) {
  if (typeof model !== "string") return undefined;
  const text = model.replace(/^[ \t\r\n]+|[ \t\r\n]+$/g, "");
  return text === "" ? undefined : text;
}

function boundedString(value, name, maxBytes, required) {
  if (value === undefined && !required) return undefined;
  if (typeof value !== "string" || value.length === 0) {
    throw new TypeError(`${name} ${required ? "is required and " : ""}must be a non-empty string`);
  }
  if (value.includes("\0")) {
    throw new TypeError(`${name} must not contain NUL bytes`);
  }
  if (encoder.encode(value).length > maxBytes) {
    throw new RangeError(`${name} exceeds the ${maxBytes} byte libfx limit`);
  }
  return value;
}

function validateGatewayChatUrl(value) {
  if (value === undefined) return undefined;
  boundedString(value, "gatewayChatUrl", maxUrlBytes, false);
  let url;
  try { url = new URL(value); } catch { throw new TypeError("gatewayChatUrl must be a valid URL"); }
  if (url.username || url.password || url.hash || url.href.includes("#")) {
    throw new TypeError("gatewayChatUrl must not contain credentials or a fragment");
  }
  if (url.href === "https://ai-gateway.vercel.sh/v4/ai/language-model") return url.href;
  const loopback = url.hostname === "127.0.0.1" || url.hostname === "[::1]" || url.hostname === "localhost";
  if (url.protocol !== "http:" || !loopback || !url.port) {
    throw new TypeError("gatewayChatUrl must use the canonical Gateway or explicit loopback HTTP");
  }
  return boundedString(url.href, "gatewayChatUrl", maxUrlBytes, true);
}

// Mirrors the kernel's ReasoningEffort.parse: "auto"/"adaptive"/"default" pick
// the model default; anything else must be a bounded effort name.
function normalizeEffort(value) {
  if (value === undefined) return undefined;
  boundedString(value, "effort", maxEffortBytes, false);
  if (!/^[A-Za-z0-9._-]+$/.test(value)) {
    throw new TypeError('effort must use only letters, digits, ".", "-", or "_"');
  }
  return value;
}

// Mirrors the CLI's --fast/--no-fast toggle: a strict boolean, with undefined
// leaving the model default in place.
function normalizeFast(value) {
  if (value === undefined) return undefined;
  if (typeof value !== "boolean") {
    throw new TypeError("fast must be a boolean");
  }
  return value;
}

function normalizeUltrafast(value) {
  if (value === undefined) return undefined;
  if (typeof value !== "boolean") {
    throw new TypeError("ultrafast must be a boolean");
  }
  return value;
}

// The model choice in `options`, a model object or a model ID with the
// deprecated top-level options, as `{ model, effort, fast, ultrafast }`.
export function normalizeModelChoice(options) {
  if (options.model !== null && typeof options.model === "object" && !Array.isArray(options.model)) {
    if (Object.hasOwn(options, "effort") || Object.hasOwn(options, "fast") || Object.hasOwn(options, "ultrafast")) {
      throw new TypeError("model options cannot be mixed with top-level effort, fast, or ultrafast");
    }
    const model = options.model;
    for (const name of Object.keys(model)) {
      if (name !== "id" && name !== "effort" && name !== "fast" && name !== "ultrafast") {
        throw new TypeError(`unsupported model option: ${name}`);
      }
    }
    return {
      model: boundedString(model.id, "model.id", maxModelBytes, true),
      effort: normalizeEffort(model.effort),
      fast: normalizeFast(model.fast),
      ultrafast: normalizeUltrafast(model.ultrafast),
    };
  }
  return {
    model: boundedString(options.model, "model", maxModelBytes, false),
    effort: normalizeEffort(options.effort),
    fast: normalizeFast(options.fast),
    ultrafast: normalizeUltrafast(options.ultrafast),
  };
}

// Checks the observer given as `observe`, or as `hooks` (its deprecated name), and returns it
// normalized, or undefined when neither is given. Error texts name the option the caller used.
// Each property is read once, so an accessor can't show the checks one value and fx another.
function normalizeObserve(options) {
  const { observe, hooks } = options;
  if (observe !== undefined && hooks !== undefined) {
    throw new TypeError("pass observe or hooks, not both; hooks is the old name of observe");
  }
  const name = observe === undefined ? "hooks" : "observe";
  const observer = observe === undefined ? hooks : observe;
  if (observer === undefined) return undefined;
  if (!observer || typeof observer !== "object" || Array.isArray(observer)) throw new TypeError(`${name} must be an object with onEvent()`);
  const { onEvent, onError, captureContent, parent } = observer;
  if (typeof onEvent !== "function") throw new TypeError(`${name} must be an object with onEvent()`);
  if (onError !== undefined && typeof onError !== "function") throw new TypeError(`${name}.onError must be a function`);
  if (captureContent !== undefined && typeof captureContent !== "boolean") throw new TypeError(`${name}.captureContent must be a boolean`);
  const normalized = {
    captureContent: captureContent === true,
    onEvent: onEvent.bind(observer),
    ...(onError === undefined ? {} : { onError: onError.bind(observer) }),
    ...(parent === undefined ? {} : { parent: { ...parent } }),
  };
  if (normalized.parent !== undefined) {
    for (const field of ["rootSessionId", "sessionId", "turnId", "callId"]) {
      const id = normalized.parent[field];
      if (typeof id !== "string" || id.length === 0 || id.length > 1024) throw new TypeError(`${name}.parent.${field} must be a bounded identity`);
    }
  }
  return normalized;
}

export function normalizeAgentOptions(value) {
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    throw new TypeError("createFxEngine() options must be an object");
  }
  const options = { ...value };
  // `observe` is the option's name. Both names normalize into the one `options.hooks` that the
  // wire code reads, so the protocol with the core keeps its existing names.
  const observer = normalizeObserve(options);
  delete options.observe;
  if (observer === undefined) delete options.hooks;
  else options.hooks = observer;
  if (Object.hasOwn(options, "env")) {
    throw new TypeError("createFxEngine() does not accept env; pass apiKey and model directly");
  }
  // The definition replaces the caller's provider, so normalizing again
  // (node.js does before the engine does) reads the provider once.
  const custom = options.provider !== null && typeof options.provider === "object"
    ? customProviderDefinition(options.provider)
    : undefined;
  if (custom) options.provider = custom;
  if (!custom && options.provider !== undefined && options.provider !== "gateway" && !subscriptionProviders.has(options.provider) && !apiKeyProviders.has(options.provider)) {
    throw new TypeError("provider must be \"gateway\", \"google\", \"codex\", \"grok\" or a custom provider { name, baseUrl }");
  }
  options.customProvider = custom;
  options.providerName = custom ? custom.name : options.provider;
  const subscription = subscriptionProviders.has(options.provider);
  const hostKeyProvider = apiKeyProviders.has(options.provider);
  if (options.googlePlan !== undefined) {
    if (typeof options.googlePlan !== "boolean") throw new TypeError("googlePlan must be a boolean");
    if (options.provider !== "google") throw new TypeError('googlePlan needs provider "google"');
  }
  // Gateway needs its key; every other provider runs on the host's credentials.
  options.apiKey = boundedString(options.apiKey, "apiKey", maxApiKeyBytes, !subscription && !hostKeyProvider && !custom);
  if ((subscription || hostKeyProvider) && typeof options.credentials !== "function") {
    throw new TypeError(`provider "${options.provider}" needs a credentials() function`);
  }
  if (!subscription && !hostKeyProvider && !custom && options.credentials !== undefined) {
    throw new TypeError("credentials needs provider \"google\", \"codex\", \"grok\" or a custom provider");
  }
  // An API key is never refreshed, so it has no onCredentials or refreshLock.
  for (const name of ["onCredentials", "refreshLock"]) {
    if (!subscription && options[name] !== undefined) throw new TypeError(`${name} needs provider "codex" or "grok"`);
  }
  for (const name of ["credentials", "onCredentials", "refreshLock"]) {
    if (options[name] !== undefined && typeof options[name] !== "function") throw new TypeError(`${name} must be a function`);
  }
  Object.assign(options, normalizeModelChoice(options));
  // fx's default model is a Gateway id. Google, Codex, Grok, and a custom provider
  // name their own models, so each needs one, as the fx CLI asks for.
  if (custom && modelIdText(options.model) === undefined) throw new TypeError("a custom provider needs a model");
  if ((subscription || hostKeyProvider) && modelIdText(options.model) === undefined) {
    throw new TypeError(`provider "${options.provider}" needs a model; fx's default model is an AI Gateway id`);
  }
  options.gatewayChatUrl = validateGatewayChatUrl(options.gatewayChatUrl);
  if (options.resizeImage !== undefined && typeof options.resizeImage !== "function") {
    throw new TypeError("resizeImage must be a function");
  }
  if (options.sessionId !== undefined && options.sessionId !== null && !validSessionId(options.sessionId)) {
    throw new TypeError(`sessionId must be ${sessionIdRule}`);
  }
  // The checked catalog replaces the caller's, so normalizing these options
  // again (node.js does before the engine does) reads no caller object.
  if (options.modelCatalog !== undefined) {
    options.modelCatalogBody = modelCatalogBody(options.modelCatalog);
    options.modelCatalog = JSON.parse(options.modelCatalogBody);
  }
  if (options.persistence !== undefined) {
    const persistence = options.persistence;
    if (!persistence || typeof persistence !== "object" ||
      typeof persistence.load !== "function" || typeof persistence.append !== "function" ||
      (persistence.saveCheckpoint !== undefined && typeof persistence.saveCheckpoint !== "function")) {
      throw new TypeError("persistence must be an object with load(), append() and, optionally, saveCheckpoint()");
    }
    if (options.checkpoint !== undefined) {
      throw new TypeError("persistence cannot be combined with checkpoint");
    }
  }
  if (options.checkpointAfterBytes !== undefined) {
    if (options.persistence === undefined) throw new TypeError("checkpointAfterBytes needs persistence");
    if (!Number.isSafeInteger(options.checkpointAfterBytes) || options.checkpointAfterBytes < 0) {
      throw new RangeError("checkpointAfterBytes must be a non-negative integer");
    }
  }
  return options;
}

// Keys for libfx's own session worker; symbols keep them off the engine's
// public surface.
export const engineInternals = Symbol.for("libfx.engineInternals");
export const journalMarksWanted = Symbol.for("libfx.journalMarks");
// A persistence's image store, `{ put(name, bytes), get(name) }`, which keeps
// each image once, named by the SHA-256 of its bytes, so records and
// checkpoints only name it. Durable sessions give one to the engines they
// run; without it, images stay inline.
export const persistenceImages = Symbol.for("libfx.persistenceImages");
// `{ images, bytes }`: a smaller image window than the core's, the newest
// images a session with an image store keeps, so tests can reach its edge.
const imageWindowLimits = Symbol.for("libfx.imageWindow");
// Marks an error the core answered a request with, as opposed to one from a
// core that stopped answering.
export const coreAnswered = Symbol.for("libfx.coreAnswered");

/**
 * Another writer took over the session after this agent loaded it. A
 * persistence store rejects an append whose `expected` cursor is not its head
 * with this error; the agent stops its turn at once and makes no further
 * effect or write. Check `code === "FX_FENCED"` when the error may come from
 * another copy of libfx.
 */
export class FxFencedError extends Error {
  constructor(message) {
    super(message);
    this.name = "FxFencedError";
    this.code = "FX_FENCED";
  }
}

/** The journal, or the `checkpoint` option, was written by a newer libfx. */
export class FxJournalVersionError extends Error {
  constructor(message) {
    super(message);
    this.name = "FxJournalVersionError";
    this.code = "FX_JOURNAL_VERSION";
  }
}

// A journal this libfx cannot open: more than one load holds
// (FX_JOURNAL_TOO_LARGE), or events that do not fold (FX_JOURNAL_INVALID).
function journalLoadError(message, code, cause) {
  const error = new Error(message, cause === undefined ? undefined : { cause });
  error.code = code;
  return error;
}

// The core's libfx/journal_open errors, by their exact message. The journal
// tests open a journal for each, so rewording one fails them, except the size
// limit: libfx refuses a journal over it before the core sees one, so that
// entry is a backstop.
const journalOpenErrorCodes = new Map([
  ["Invalid libfx journal", "FX_JOURNAL_INVALID"],
  ["libfx journal events are out of order", "FX_JOURNAL_INVALID"],
  ["libfx journal is too large", "FX_JOURNAL_TOO_LARGE"],
  ["libfx journal holds more than 1024 turns", "FX_JOURNAL_TOO_LARGE"],
  ["libfx journal images are too large", "FX_JOURNAL_TOO_LARGE"],
  ["Invalid libfx journal images", "FX_JOURNAL_INVALID"],
  ["libfx image does not match its name", "FX_JOURNAL_IMAGE_MISSING"],
]);

// An image's name in a persistence's image store: the lowercase hex SHA-256
// of its bytes, as the core names it.
async function imageName(bytes) {
  const digest = new Uint8Array(await globalThis.crypto.subtle.digest("SHA-256", bytes));
  let name = "";
  for (const byte of digest) name += byte.toString(16).padStart(2, "0");
  return name;
}

function imageMissingError(name, cause) {
  const error = journalLoadError(`libfx journal names an image the store does not hold: ${name}`, "FX_JOURNAL_IMAGE_MISSING", cause);
  error.image = name;
  return error;
}

/**
 * A persistence store that keeps a session's records and its latest
 * checkpoint in memory, for tests and for hosts that copy them elsewhere.
 * `records` is the stored list, oldest first. An append whose `expected`
 * cursor is not the last record's is refused, so a second agent cannot write
 * the same session, and an append that repeats a stored write's
 * `idempotencyKey` returns that write's cursor.
 */
export function createMemoryPersistence() {
  const records = [];
  let checkpoint = null;
  const head = () => records.at(-1)?.cursor ?? null;
  return {
    records,
    get checkpoint() {
      return checkpoint;
    },
    async load() {
      const after = checkpoint ? records.findIndex((record) => record.cursor === checkpoint.through) + 1 : 0;
      return {
        ...(checkpoint ? { checkpoint: { data: checkpoint.data.slice(), through: checkpoint.through } } : {}),
        journal: records.slice(after).map(({ cursor, data }) => ({ cursor, data: data.slice() })),
      };
    },
    async append({ expected, idempotencyKey, data }) {
      const stored = records.find((record) => record.idempotencyKey === idempotencyKey);
      if (stored) return { cursor: stored.cursor };
      if (expected !== head()) {
        throw new FxFencedError(`another agent appended to this session: expected ${expected}, head ${head()}`);
      }
      const cursor = String(records.length + 1);
      records.push({ cursor, idempotencyKey, data: data.slice() });
      return { cursor };
    },
    async saveCheckpoint({ through, data }) {
      checkpoint = { through, data: data.slice() };
    },
  };
}

// Marks the turn `agent.resume()` starts; never a caller-visible option.
const resumeTurn = Symbol("libfx.resume");
// Carries the follow-up a turn runs: `{ id, accepted }`.
const followUpInput = Symbol("libfx.followUp");
// Carries the ids of the calls a resumed turn runs again.
const rerunCallIds = Symbol("libfx.rerun");
// Marks a resume whose host already holds what the turn sent before it
// stopped, as a durable session's stream does, so the turn does not send it
// again. Any other resume runs in a host that saw none of it. Never a
// caller-visible option; `fx-harness.js` sets it.
export const resumeOutputShown = Symbol.for("libfx.resumeOutputShown");
// A resume after the host cut the turn off at its own deadline: a close, not a crash.
export const resumeAfterCutoff = Symbol.for("libfx.resumeAfterCutoff");
// A resume of a turn its host cancelled, as a durable session whose stored
// cancel the last process never heard: the core ends the turn as cancelled
// and sends nothing. Never a caller-visible option; `fx-harness.js` sets it.
export const resumeCancelled = Symbol.for("libfx.resumeCancelled");

function journalAppendError(cause) {
  const error = new Error("libfx journal append failed", { cause });
  error.code = "FX_JOURNAL_APPEND_FAILED";
  return error;
}

// Restoring an open turn needs only its newest progress, and the ones it
// extends when it carries only what is new back to one that carries all of
// it, and the results of calls no progress has answered yet. So an older
// progress's state, and an answered call's result, are left out of a load
// (data: null). A load then grows with the session's committed turns, not
// with every step of every turn.
function withoutSupersededProgress(events) {
  const kept = new Array(events.length);
  let superseded = false;
  let answered = false;
  for (let index = events.length - 1; index >= 0; index -= 1) {
    const event = events[index];
    const type = event?.type;
    const dropped = event?.data != null && ((type === "turn_progress" && superseded) || (type === "tool_result" && answered));
    kept[index] = dropped ? { ...event, data: null } : event;
    if (type === "turn_committed" || type === "turn_progress_cleared") {
      superseded = true;
      answered = true;
    } else if (type === "turn_progress") {
      answered = true;
      if (event.base === undefined) superseded = true;
    }
  }
  return kept;
}

// A session id reaches gateway headers; the core applies the same rule.
function validSessionId(id) {
  return typeof id === "string" && /^[A-Za-z0-9._-]{1,255}$/.test(id) &&
    id !== "." && id !== ".." && id.toLowerCase() !== "v2";
}
const sessionIdRule = "1 to 255 letters, digits, '.', '_' or '-'";

// A record is one append's events as UTF-8 JSON. Its shape is libfx's; a
// store keeps the bytes as they are.
const journalRecordFormat = "libfx-journal-v1";
// Checkpoints after the journal since the last one reaches this many bytes.
const defaultCheckpointAfterBytes = 1024 * 1024;
// A turn id reaches the journal and tool calls; the core applies the same rule.
const turnIdRule = "1 to 128 letters, digits, '.', '_' or '-'";

function validTurnId(id) {
  return typeof id === "string" && /^[A-Za-z0-9._-]{1,128}$/.test(id);
}

function checkOnAmbiguous(onAmbiguous) {
  if (onAmbiguous !== undefined && typeof onAmbiguous !== "function") throw new TypeError("onAmbiguous must be a function");
}

// A call's input as the model wrote it: JSON when it parses, else the text.
function parsedToolInput(text) {
  try { return JSON.parse(text); } catch { return text; }
}

function validCursor(cursor) {
  return typeof cursor === "string" && cursor.length > 0 && cursor.length <= 1024;
}

function encodeJournalRecord(events) {
  return encoder.encode(JSON.stringify({ format: journalRecordFormat, events }));
}

function wellFormedJson(value) {
  const raw = JSON.stringify(value);
  if (raw === undefined) return undefined;
  const clean = raw.replace(/\\(?:\\|u[dD][89a-fA-F][0-9a-fA-F]{2})/g, (match) => (match === "\\\\" ? match : "\uFFFD"));
  return clean === raw ? raw : JSON.stringify(JSON.parse(clean));
}

function persistenceBytes(value, what) {
  if (value instanceof Uint8Array) return value;
  if (value instanceof ArrayBuffer) return new Uint8Array(value);
  if (ArrayBuffer.isView(value)) return new Uint8Array(value.buffer, value.byteOffset, value.byteLength);
  throw new TypeError(`${what} must be bytes`);
}

function decodeJournalRecord(data) {
  let value;
  try { value = JSON.parse(decoder.decode(persistenceBytes(data, "a journal record's data"))); } catch (error) {
    if (error instanceof TypeError && /must be bytes/.test(error.message)) throw error;
    throw journalLoadError("Invalid libfx journal", "FX_JOURNAL_INVALID", error);
  }
  if (value?.format !== journalRecordFormat || !Array.isArray(value.events)) {
    if (typeof value?.format === "string" && value.format.startsWith("libfx-journal-v")) {
      throw new FxJournalVersionError("libfx journal was written by a newer fx");
    }
    throw journalLoadError("Invalid libfx journal", "FX_JOURNAL_INVALID");
  }
  return value.events;
}

// The last `seq` a checkpoint covers, from its header: `FXSN`, a version
// byte, then the seq as a little-endian u64. The core checks the rest.
function checkpointSeq(bytes) {
  if (bytes.byteLength < 13 || decoder.decode(bytes.subarray(0, 4)) !== "FXSN") {
    throw journalLoadError("Invalid libfx journal", "FX_JOURNAL_INVALID");
  }
  return Number(new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength).getBigUint64(5, true));
}

// Reads what `persistence.load()` returns: the latest checkpoint, if any, and
// the records after it, as the events the core folds after that checkpoint.
// Modeled in `tests/tla/durable/SnapshotTail.tla`.
async function loadPersistence(persistence) {
  const loaded = await persistence.load();
  if (!loaded || typeof loaded !== "object") {
    throw new TypeError("persistence.load() must resolve to { checkpoint?, journal? }");
  }
  let checkpoint = null;
  let covered = 0;
  let head = null;
  if (loaded.checkpoint != null) {
    const { data, through } = loaded.checkpoint;
    if (!validCursor(through)) throw new TypeError("persistence.load() checkpoint.through must be a cursor string");
    checkpoint = persistenceBytes(data, "checkpoint.data").slice();
    if (checkpoint.byteLength > maxCheckpointBytes) throw journalLoadError("libfx journal is too large", "FX_JOURNAL_TOO_LARGE");
    covered = checkpointSeq(checkpoint);
    head = through;
  }
  const records = loaded.journal ?? [];
  if (typeof records[Symbol.iterator] !== "function" && typeof records[Symbol.asyncIterator] !== "function") {
    throw new TypeError("persistence.load() journal must be an iterable of { cursor, data }");
  }
  const events = [];
  let bytes = 0;
  for await (const record of records) {
    if (!record || !validCursor(record.cursor)) throw new TypeError("each journal record needs a cursor string");
    // The load limit applies once an open turn's older progress is dropped.
    const data = persistenceBytes(record.data, "a journal record's data");
    bytes += data.byteLength;
    // A store may return records the checkpoint already covers.
    for (const event of decodeJournalRecord(data)) if (!(Number.isSafeInteger(event?.seq) && event.seq <= covered)) events.push(event);
    head = record.cursor;
  }
  // A store whose log holds entries of its own between records names the
  // entry the next record follows.
  if (loaded.head !== undefined) {
    if (loaded.head !== null && !validCursor(loaded.head)) throw new TypeError("persistence.load() head must be a cursor string or null");
    head = loaded.head;
  }
  return { checkpoint, events, head, tailBytes: bytes, lastSeq: events.at(-1)?.seq ?? covered };
}

// Events someone waits on, so the record holding one is a barrier: a steer
// or withdrawal its caller awaits, and the end or yield a turn's result does.
const waitedForEvents = new Set(["input_accepted", "input_withdrawn", "turn_committed", "turn_progress_cleared", "turn_yielded"]);

// What a record's events say about turns, in order, for a store that tracks
// them without reading records: a turn started, ended, or yielded, an input
// was accepted or handed back unplaced, or the step the open turn is at, as
// its tool steps finished and the state of its calls.
function journalMarks(events) {
  const marks = [];
  for (const event of events) {
    if (event?.type === "turn_progress") {
      if (typeof event.turnId === "string") marks.push({ start: event.turnId });
      // The inputs its model request carries for the first time.
      for (const id of Array.isArray(event.inputs) ? event.inputs : []) if (typeof id === "string") marks.push({ placed: id });
      // A progress that carries only what is new counts all the turn's steps.
      const steps = Number.isSafeInteger(event.steps) ? event.steps : event.data?.execution?.tool_steps?.length;
      if (Number.isSafeInteger(steps)) marks.push({ step: `${steps}:${String(event.data?.tool_state ?? "none")}` });
    } else if (event?.type === "turn_committed" || event?.type === "turn_progress_cleared") marks.push({ end: true });
    else if (event?.type === "turn_yielded") marks.push({ yield: true });
    else if (event?.type === "input_accepted" && typeof event.data?.id === "string") marks.push({ accepted: event.data.id });
    else if (event?.type === "input_withdrawn" && typeof event.data?.id === "string") marks.push({ withdrawn: event.data.id });
  }
  return marks;
}

function agentEnvironment(options) {
  return {
    ...(options.apiKey === undefined ? {} : { AI_GATEWAY_API_KEY: options.apiKey }),
    ...(options.providerName === undefined ? {} : { FX_PROVIDER: options.providerName }),
    ...(options.googlePlan === undefined ? {} : { FX_GOOGLE_PLAN: options.googlePlan ? "true" : "false" }),
    ...(options.customProvider === undefined ? {} : { FX_CONFIGURED_PROVIDERS: options.customProvider.json }),
    ...(options.model === undefined ? {} : { FX_MODEL: options.model }),
    ...(options.effort === undefined ? {} : { FX_EFFORT: options.effort }),
    ...(options.fast === undefined ? {} : { FX_FAST: options.fast ? "true" : "false" }),
    ...(options.ultrafast === undefined ? {} : { FX_ULTRAFAST: options.ultrafast ? "true" : "false" }),
    ...(options.gatewayChatUrl === undefined ? {} : { FX_GATEWAY_CHAT_URL: options.gatewayChatUrl }),
  };
}

function agentRpcError(response) {
  const error = new Error(response.message);
  error[coreAnswered] = true;
  const data = response.data;
  if (data && ["LIBFX_MODEL_UNSUPPORTED_EFFORT", "LIBFX_MODEL_UNSUPPORTED_FAST", "LIBFX_MODEL_UNSUPPORTED_ULTRAFAST"].includes(data.code) &&
    typeof data.model === "string" &&
    data.capability === (data.code === "LIBFX_MODEL_UNSUPPORTED_FAST" ? "fast" : data.code === "LIBFX_MODEL_UNSUPPORTED_ULTRAFAST" ? "ultrafast" : "effort")) {
    error.code = data.code;
    error.model = data.model;
    error.capability = data.capability;
  } else if (data?.code === "crash_loop") {
    error.code = data.code;
  }
  return error;
}

async function cancelResponseBody(response) {
  try {
    await response.body?.cancel();
  } catch {}
}

async function readBoundedResponseText(response, limit) {
  const declared = Number(response.headers.get("content-length"));
  if (Number.isFinite(declared) && declared > limit) {
    await cancelResponseBody(response);
    throw new RangeError(`model catalog exceeds the ${limit} byte libfx limit`);
  }
  if (!response.body) {
    const bytes = new Uint8Array(await response.arrayBuffer());
    if (bytes.length > limit) throw new RangeError(`model catalog exceeds the ${limit} byte libfx limit`);
    return strictDecoder.decode(bytes);
  }

  const reader = response.body.getReader();
  const chunks = [];
  let total = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    if (!value?.length) continue;
    total += value.length;
    if (total > limit) {
      try {
        await reader.cancel();
      } catch {}
      throw new RangeError(`model catalog exceeds the ${limit} byte libfx limit`);
    }
    chunks.push(value);
  }
  const bytes = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.length;
  }
  return strictDecoder.decode(bytes);
}

export async function listModels(options = {}) {
  if (!options || typeof options !== "object" || Array.isArray(options)) {
    throw new TypeError("listModels() options must be an object");
  }
  const apiKey = boundedString(options.apiKey, "apiKey", maxApiKeyBytes, true);
  const fetchModels = options.fetch ?? globalThis.fetch?.bind(globalThis);
  if (typeof fetchModels !== "function") throw new TypeError("fetch is unavailable");
  const response = await credentialedFetch(fetchModels)("https://ai-gateway.vercel.sh/coding-agent/v1/models", {
    method: "GET",
    headers: { authorization: `Bearer ${apiKey}` },
  });
  if (!response.ok) {
    await cancelResponseBody(response);
    throw new Error(`model catalog request failed with HTTP ${response.status}`);
  }

  let catalog;
  try {
    catalog = JSON.parse(await readBoundedResponseText(response, maxModelCatalogBytes));
  } catch (error) {
    if (error instanceof RangeError) throw error;
    throw new TypeError("model catalog response is malformed");
  }
  if (!catalog || typeof catalog !== "object" || !Array.isArray(catalog.data)) {
    throw new TypeError("model catalog response is malformed");
  }
  if (catalog.data.length > maxModelCatalogEntries) {
    throw new RangeError(`model catalog exceeds the ${maxModelCatalogEntries} entry libfx limit`);
  }

  const ids = new Set();
  for (const entry of catalog.data) {
    if (!entry || typeof entry !== "object") continue;
    if (typeof entry.type === "string" && !chatModelTypes.has(entry.type.toLowerCase())) continue;
    if (typeof entry.id !== "string" || entry.id.length === 0) continue;
    if (encoder.encode(entry.id).length > maxModelBytes) continue;
    ids.add(entry.id);
  }
  return [...ids].sort();
}

function utf8Prefix(value, limit) {
  if (value.length <= limit) return value;
  let end = limit;
  while (end > 0 && (value[end] & 0xc0) === 0x80) end -= 1;
  return value.subarray(0, end);
}

export const fxSdkApiVersion = 2;

export function supportsJspi() {
  return typeof WebAssembly.Suspending === "function" &&
    typeof WebAssembly.promising === "function";
}

function blobByteLength(value) {
  if (typeof Blob === "undefined" || value == null) return null;
  try {
    return Object.getOwnPropertyDescriptor(Blob.prototype, "size").get.call(value);
  } catch {
    return null;
  }
}

function normalizeImageSourceRef(value, name) {
  boundedString(value, `${name} sourceRef`, 512, false);
  if (value !== undefined && /[\x00-\x1f\x7f\uD800-\uDFFF]/u.test(value)) {
    throw new TypeError(`${name} sourceRef must be valid UTF-8 without ASCII controls`);
  }
  return value;
}

function omitReferencedImageData(blocks) {
  return blocks.map((block) => block.type !== "image" || block.sourceRef === undefined ? block : {
    type: "image",
    mimeType: block.mimeType,
    sourceRef: block.sourceRef,
  });
}

function promptImageDataBytes(prompt) {
  return prompt.reduce((total, block) => {
    if (block.type !== "image") return total;
    if (typeof block.data === "string") return total + block.data.length;
    const byteLength = block.bytes?.byteLength ?? block.byteLength ?? blobByteLength(block.data) ?? 0;
    return total + Math.ceil(byteLength / 3) * 4;
  }, 0);
}

// Returns a Uint8Array view of an ArrayBuffer or typed array, or null.
function byteView(value) {
  if (value instanceof ArrayBuffer) return new Uint8Array(value);
  if (ArrayBuffer.isView(value)) return new Uint8Array(value.buffer, value.byteOffset, value.byteLength);
  return null;
}

const base64Alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

// Returns the decoded length of canonical, unwrapped base64, or -1.
function canonicalBase64ByteLength(value) {
  if (value.length === 0 || value.length % 4 !== 0 || !/^[A-Za-z0-9+/]*={0,2}$/.test(value)) return -1;
  const groups = value.length / 4;
  if (value.endsWith("==")) {
    return (base64Alphabet.indexOf(value[value.length - 3]) & 0x0f) === 0 ? groups * 3 - 2 : -1;
  }
  if (value.endsWith("=")) {
    return (base64Alphabet.indexOf(value[value.length - 2]) & 0x03) === 0 ? groups * 3 - 1 : -1;
  }
  return groups * 3;
}

function validImageMimeType(mimeType) {
  return typeof mimeType === "string" && mimeType.length > 0 && mimeType.length <= maxImageMimeTypeLength;
}

function requireImageMimeType(mimeType, index) {
  if (!validImageMimeType(mimeType)) {
    throw new TypeError(`image prompt block ${index} requires a mimeType`);
  }
}

function checkImageByteLength(byteLength, index) {
  if (byteLength > maxPromptImageBytes) {
    throw new RangeError(`image prompt block ${index} exceeds the ${maxPromptImageBytes} byte per-image libfx limit`);
  }
}

function checkPromptImagesByteLength(byteLength) {
  if (byteLength > maxPromptImagesBytes) {
    throw new RangeError(`prompt images exceed the ${maxPromptImagesBytes} byte libfx limit`);
  }
}

// Pixel inputs carry a private source and byteLength until preparation;
// reference-only inputs remain public image descriptors without pixel data.
// Each property of the block is read once, so an accessor can't show the
// checks one value and the prompt another.
function normalizePromptImage(block, index) {
  const { sourceRef: givenSourceRef, data, mimeType } = block;
  const sourceRef = normalizeImageSourceRef(givenSourceRef, `image prompt block ${index}`);
  const reference = sourceRef === undefined ? {} : { sourceRef };
  if (data === undefined && sourceRef !== undefined) {
    requireImageMimeType(mimeType, index);
    return { type: "image", mimeType, ...reference };
  }
  const size = blobByteLength(data);
  if (size !== null) {
    const blobType = data.type;
    if (mimeType !== undefined && mimeType !== blobType) {
      throw new TypeError(`image prompt block ${index} mimeType disagrees with Blob.type`);
    }
    requireImageMimeType(blobType, index);
    if (!Number.isSafeInteger(size) || size <= 0) {
      throw new TypeError(`image prompt block ${index} requires a non-empty Blob with a valid size`);
    }
    return { type: "image", source: "blob", data, mimeType: blobType, byteLength: size, ...reference };
  }
  if (typeof data === "string" && data.length > 0) {
    requireImageMimeType(mimeType, index);
    const byteLength = canonicalBase64ByteLength(data);
    if (byteLength <= 0) throw new TypeError(`image prompt block ${index} requires canonical base64 data`);
    return { type: "image", source: "base64", data, mimeType, byteLength, ...reference };
  }
  const bytes = typeof data === "string" ? null : byteView(data);
  if (!bytes || bytes.byteLength === 0) {
    throw new TypeError(`image prompt block ${index} requires base64 data, bytes, or a Blob`);
  }
  requireImageMimeType(mimeType, index);
  return { type: "image", source: "bytes", data: bytes, mimeType, byteLength: bytes.byteLength, ...reference };
}

// With deferImageLimits, byte limits apply after resizeImage instead.
function normalizePromptInput(input, { deferImageLimits = false } = {}) {
  if (typeof input === "string") return [{ type: "text", text: input }];
  if (!Array.isArray(input)) throw new TypeError("prompt input must be a string or an array of prompt blocks");
  let imageCount = 0;
  let imageBytes = 0;
  const normalizeBlock = (block, index) => {
    if (!block || typeof block !== "object") throw new TypeError(`prompt block ${index} must be an object`);
    // Each property is read once, as in normalizePromptImage.
    const type = block.type;
    if (type === "image") {
      const image = normalizePromptImage(block, index);
      imageCount += 1;
      if (imageCount > maxPromptImages) {
        throw new RangeError(`prompt cannot contain more than ${maxPromptImages} images`);
      }
      if (!deferImageLimits) {
        if (image.byteLength > maxPromptImageBytes && image.sourceRef !== undefined) {
          return omitReferencedImageData([image])[0];
        }
        checkImageByteLength(image.byteLength ?? 0, index);
        imageBytes += image.byteLength ?? 0;
      }
      return image;
    }
    if (type === "text") {
      const text = block.text;
      if (typeof text !== "string") throw new TypeError(`text prompt block ${index} requires text`);
      return { type: "text", text };
    }
    if (type === "resource") {
      const { uri, text } = block.resource || block;
      if (typeof uri !== "string") throw new TypeError(`resource prompt block ${index} requires uri`);
      if (text !== undefined && typeof text !== "string") throw new TypeError(`resource prompt block ${index} text must be a string`);
      return { type: "resource", resource: { uri, ...(text === undefined ? {} : { text }) } };
    }
    throw new TypeError(`unsupported prompt block type: ${String(type)}`);
  };
  // By index, as an Array subclass can make its own map() return anything,
  // and a hole is read as the undefined it holds.
  let prompt = [];
  const length = input.length;
  for (let index = 0; index < length; index += 1) prompt.push(normalizeBlock(input[index], index));
  if (!deferImageLimits) {
    if (imageBytes > maxPromptImagesBytes) {
      prompt = omitReferencedImageData(prompt);
      imageBytes = prompt.reduce((total, block) => total + (block.type === "image" ? block.byteLength ?? 0 : 0), 0);
    }
    checkPromptImagesByteLength(imageBytes);
    if (promptFrameSize(prompt) > maxPromptFrameBytes) prompt = omitReferencedImageData(prompt);
  }
  return prompt;
}

// The image types libfx's core takes, each known by how its bytes start.
const imageSignatures = [
  ["image/png", 0, [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]],
  ["image/jpeg", 0, [0xff, 0xd8, 0xff]],
  ["image/gif", 0, [0x47, 0x49, 0x46, 0x38, 0x37, 0x61]],
  ["image/gif", 0, [0x47, 0x49, 0x46, 0x38, 0x39, 0x61]],
  ["image/webp", 0, [0x52, 0x49, 0x46, 0x46]],
];
const imageTypes = new Set(imageSignatures.map(([type]) => type));
const webpMarker = [0x57, 0x45, 0x42, 0x50];

// The image type `bytes` start as, or null.
function imageTypeOf(bytes) {
  const startsWith = (offset, signature) => bytes.length >= offset + signature.length && signature.every((byte, index) => bytes[offset + index] === byte);
  for (const [type, offset, signature] of imageSignatures) {
    if (!startsWith(offset, signature)) continue;
    if (type === "image/webp" && !startsWith(8, webpMarker)) continue;
    return type;
  }
  return null;
}

// Refuses image bytes that are not the type they declare, as libfx's core does.
function checkImageBytesType(bytes, mimeType, index) {
  const type = imageTypeOf(bytes);
  if (type === null) throw new TypeError(`image prompt block ${index} is not a PNG, JPEG, GIF or WebP image`);
  if (type !== mimeType) throw new TypeError(`image prompt block ${index} holds ${type} data, not ${mimeType}`);
}

/**
 * Checks a prompt's input as libfx takes it and returns it normalized:
 * every check `prompt()` makes, and the ones libfx's core makes on images,
 * which would otherwise refuse the prompt only once it reached the core: a
 * supported image type, and bytes or base64 that are that type. A Blob is not
 * read, so its bytes are checked once read (`checkImageBytesType`). With
 * `resizeImage`, image bytes are checked after it runs instead. Throws a
 * TypeError or RangeError.
 */
export function checkPromptInput(input, { resizeImage } = {}) {
  const resized = resizeImage !== undefined;
  const normalized = normalizePromptInput(input, { deferImageLimits: resized });
  // The core takes no prompt without text or an image; a resource adds neither.
  if (!normalized.some((block) => block.type === "image" || (block.type === "text" && block.text.length > 0))) {
    throw new TypeError("prompt is empty");
  }
  // resizeImage decides the final image sizes, so they are counted after it runs.
  checkPromptFrameSize(normalized, !resized);
  normalized.forEach((block, index) => {
    if (block.type !== "image" || (resized && block.data !== undefined)) return;
    if (!imageTypes.has(block.mimeType)) throw new TypeError(`image prompt block ${index} mimeType must be image/png, image/jpeg, image/gif or image/webp`);
    if (block.source === "bytes") checkImageBytesType(block.data, block.mimeType, index);
    else if (block.source === "base64") checkImageBytesType(base64ToBytes(block.data.slice(0, 16)), block.mimeType, index);
  });
  return normalized;
}

// Image bytes travel beside the frame as attachment references, but the model
// request carries them base64 encoded and the native host caps that request at
// 8 MiB. Images therefore count at their encoded size, the same budget they
// had inside the frame. With countImages false, only the frame counts.
function promptFrameSize(prompt, countImages = true) {
  const encodedImageBytes = countImages ? promptImageDataBytes(prompt) : 0;
  const projected = prompt.map((block) => block.type !== "image" ? block : {
    type: "image",
    mimeType: block.mimeType,
    ...(block.sourceRef === undefined ? {} : { sourceRef: block.sourceRef }),
    ...(block.data === undefined && block.bytes === undefined ? {} : { _meta: { fx: { attachment: 0xffffffff } } }),
  });
  return encoder.encode(JSON.stringify({ sessionId: "", prompt: projected })).length +
    encodedImageBytes + promptFrameEnvelopeBytes;
}

function checkPromptFrameSize(prompt, countImages) {
  if (promptFrameSize(prompt, countImages) > maxPromptFrameBytes) {
    throw new RangeError(`prompt exceeds the ${maxPromptFrameBytes} byte libfx frame limit`);
  }
}

// Returns prompt blocks whose images carry { mimeType, bytes }. Synchronous
// sources only: base64 is decoded and caller bytes are used in place.
function preparePromptImages(blocks) {
  return blocks.map((block) => block.type !== "image" || block.data === undefined ? block : {
    type: "image",
    mimeType: block.mimeType,
    bytes: block.source === "base64" ? base64ToBytes(block.data) : block.data,
    ...(block.sourceRef === undefined ? {} : { sourceRef: block.sourceRef }),
  });
}

// Each property is read once, so an accessor can't show the checks one value
// and the prompt another.
function resizedPromptImage(value, index) {
  const bytes = byteView(value?.bytes);
  const mimeType = value?.mimeType;
  if (!bytes || bytes.byteLength === 0 || !validImageMimeType(mimeType)) {
    throw new TypeError(`resizeImage must return non-empty bytes and a mimeType for image prompt block ${index}`);
  }
  // Copied because a hook may reuse its output buffer for the next image.
  return { bytes: bytes.slice(), mimeType };
}

// Reads Blob images and applies resizeImage, then checks the final byte and
// frame limits. Returns null when the turn is cancelled first.
async function materializePromptImages(blocks, isCancelled, resizeImage) {
  let prepared = [];
  let imageBytes = 0;
  for (let index = 0; index < blocks.length; index++) {
    if (isCancelled()) return null;
    const block = blocks[index];
    if (block.type !== "image" || block.data === undefined) {
      prepared.push(block);
      continue;
    }
    let image = block.source === "blob"
      ? { mimeType: block.mimeType, bytes: new Uint8Array(await block.data.arrayBuffer()) }
      : preparePromptImages([block])[0];
    if (isCancelled()) return null;
    if (resizeImage) {
      image = resizedPromptImage(await resizeImage({ bytes: image.bytes, mimeType: image.mimeType }), index);
      if (isCancelled()) return null;
    }
    image = {
      type: "image",
      mimeType: image.mimeType,
      bytes: image.bytes,
      ...(block.sourceRef === undefined ? {} : { sourceRef: block.sourceRef }),
    };
    if (image.bytes.byteLength > maxPromptImageBytes && image.sourceRef !== undefined) {
      image = omitReferencedImageData([image])[0];
    }
    checkImageByteLength(image.bytes?.byteLength ?? 0, index);
    imageBytes += image.bytes?.byteLength ?? 0;
    prepared.push(image);
    if (imageBytes > maxPromptImagesBytes) {
      prepared = omitReferencedImageData(prepared);
      // Do not read more referenced Blobs after the actual aggregate overflows.
      blocks = omitReferencedImageData(blocks);
      imageBytes = prepared.reduce((total, entry) => total + (entry.bytes?.byteLength ?? 0), 0);
    }
    checkPromptImagesByteLength(imageBytes);
  }
  if (promptFrameSize(prepared) > maxPromptFrameBytes) prepared = omitReferencedImageData(prepared);
  checkPromptFrameSize(prepared, true);
  // A file's bytes, or what resizeImage made, are checked once there are
  // some, after the size limits.
  prepared.forEach((image, index) => {
    if (image.type === "image" && image.bytes !== undefined) checkImageBytesType(image.bytes, image.mimeType, index);
  });
  return prepared;
}

function normalizeSteeringInput(input) {
  const blocks = normalizePromptInput(input);
  if (blocks.some((block) => block.type !== "text")) {
    throw new TypeError("steering accepts only text blocks");
  }
  const text = blocks.map((block) => block.text).join("\n");
  if (text.length === 0) throw new TypeError("steering text cannot be empty");
  if (encoder.encode(text).length > maxSteeringMessageBytes) {
    throw new RangeError(`steering text exceeds the ${maxSteeringMessageBytes} byte libfx limit`);
  }
  return text;
}

// A tool set's shape, so a checkpoint can tell when the tools it continues
// with changed since it was saved.
function toolSchemaHash(descriptors) {
  const shape = JSON.stringify([...descriptors].sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0)));
  let hash = 0x811c9dc5;
  for (const byte of new TextEncoder().encode(shape)) hash = Math.imul(hash ^ byte, 0x01000193) >>> 0;
  return hash.toString(16).padStart(8, "0");
}

// Matches max_tools, max_description_bytes, and max_schema_bytes in host_tool_runtime.zig.
const maxHostTools = 1024;
const maxHostToolDescriptionBytes = 64 * 1024;
const maxHostToolSchemaBytes = 64 * 1024;
const boundedUtf8Length = (text, max) => (text.length > max ? max + 1 : encoder.encode(text).length);

// `tools` is an array of descriptors, or an object of descriptors keyed by
// name. What `idempotent` and `writes` mean after a crash and for calls that
// run together is modeled in `tests/tla/durable/ToolReplay.tla`, whose
// `replay: "safe"` is an idempotent tool that does not write, and in
// `tests/tla/durable/ParallelBatch.tla`.
function normalizeHostTools(value) {
  if (value === undefined) return { descriptors: [], executors: new Map() };
  // A list is read by index, as an Array subclass can make its own methods
  // return anything, and a keyed tool's fields once.
  let entries;
  if (Array.isArray(value)) {
    const length = Number(value.length);
    if (length > maxHostTools) throw new RangeError(`tools exceed the ${maxHostTools} tool libfx limit`);
    entries = Array.from({ length }, (_, index) => value[index]);
  } else if (value && typeof value === "object") {
    const keys = Object.keys(value);
    if (keys.length > maxHostTools) throw new RangeError(`tools exceed the ${maxHostTools} tool libfx limit`);
    entries = keys.map((key) => {
      const tool = value[key];
      if (!tool || typeof tool !== "object") throw new TypeError(`tool ${key} must be an object`);
      const fields = hostToolFields(tool);
      if (fields.name !== undefined && fields.name !== key) throw new TypeError(`tool ${key} has a different name: ${fields.name}`);
      return { ...fields, name: key };
    });
  } else {
    throw new TypeError("tools must be an array or an object");
  }
  const descriptors = [];
  const executors = new Map();
  const names = new Set();
  let totalBytes = 0;
  for (const [index, tool] of entries.entries()) {
    if (!tool || typeof tool !== "object") throw new TypeError(`tool ${index} must be an object`);
    const { name, description, inputSchema, execute, providerExecuted, writes, idempotent } = tool;
    if (typeof name !== "string" || !/^[A-Za-z0-9_-]{1,64}$/.test(name)) {
      throw new TypeError(`tool ${index} has an invalid name`);
    }
    if (names.has(name)) throw new TypeError(`duplicate tool name: ${name}`);
    names.add(name);
    if (providerExecuted !== undefined && typeof providerExecuted !== "boolean") {
      throw new TypeError(`tool ${name} providerExecuted must be a boolean`);
    }
    if (providerExecuted === true) {
      if (execute !== undefined) throw new TypeError(`provider-executed tool ${name} must not define execute()`);
      descriptors.push({ name, providerExecuted: true });
      continue;
    }
    if (typeof description !== "string") throw new TypeError(`tool ${name} requires a description`);
    const descriptionBytes = boundedUtf8Length(description, maxHostToolDescriptionBytes);
    if (descriptionBytes > maxHostToolDescriptionBytes) throw new RangeError(`tool ${name} description exceeds the ${maxHostToolDescriptionBytes} byte libfx limit`);
    if (typeof execute !== "function") throw new TypeError(`tool ${name} requires execute()`);
    if (writes !== undefined && typeof writes !== "boolean") throw new TypeError(`tool ${name} writes must be a boolean`);
    if (idempotent !== undefined && typeof idempotent !== "boolean") throw new TypeError(`tool ${name} idempotent must be a boolean`);
    if (!inputSchema || typeof inputSchema !== "object" || Array.isArray(inputSchema)) {
      throw new TypeError(`tool ${name} requires an object inputSchema`);
    }
    let schemaJson;
    try { schemaJson = JSON.stringify(inputSchema); if (typeof schemaJson !== "string") throw new TypeError(); } catch {
      throw new TypeError(`tool ${name} inputSchema must be JSON-serializable`);
    }
    const schemaBytes = boundedUtf8Length(schemaJson, maxHostToolSchemaBytes);
    if (schemaBytes > maxHostToolSchemaBytes) throw new RangeError(`tool ${name} inputSchema exceeds the ${maxHostToolSchemaBytes} byte libfx limit`);
    totalBytes += descriptionBytes + schemaBytes;
    if (totalBytes > maxPromptFrameBytes) throw new RangeError(`initialize frame exceeds the ${maxPromptFrameBytes} byte libfx frame limit`);
    const schema = JSON.parse(schemaJson);
    descriptors.push({
      name,
      description,
      inputSchema: schema,
      ...(writes === undefined ? {} : { writes }),
      // The engine reads `idempotent`: such a tool runs beside others unless
      // it `writes`, and one that does not write starts before its intent is
      // stored. It is also in the shape a checkpoint records, so a change to
      // it counts as a changed tool set.
      ...(idempotent === true ? { idempotent: true } : {}),
    });
    executors.set(name, execute);
  }
  return { descriptors, executors };
}

// What libfx reads of a host tool, each field read once.
export function hostToolFields(tool) {
  const { name, description, inputSchema, execute, providerExecuted, writes, idempotent } = tool;
  return { name, description, inputSchema, execute, providerExecuted, writes, idempotent };
}

// The model catalog a host supplies, as the response body the core would
// otherwise fetch: `{ data }` as AI Gateway returns it, or the entries alone.
// The entries are read once, by JSON.stringify, and checked on what it wrote,
// so an accessor can't show the checks one id and the core another.
function modelCatalogBody(value) {
  const entries = Array.isArray(value) ? value : value?.data;
  if (!Array.isArray(entries)) throw new TypeError("modelCatalog must be an array of catalog entries or { data: [...] }");
  let body;
  try { body = JSON.stringify({ object: "list", data: entries }); } catch {
    throw new TypeError("modelCatalog must be JSON-serializable");
  }
  if (encoder.encode(body).length > maxModelCatalogBytes) {
    throw new RangeError(`modelCatalog exceeds the ${maxModelCatalogBytes} byte libfx limit`);
  }
  const written = JSON.parse(body).data;
  if (!Array.isArray(written)) throw new TypeError("modelCatalog must be an array of catalog entries or { data: [...] }");
  if (written.length > maxModelCatalogEntries) {
    throw new RangeError(`modelCatalog exceeds the ${maxModelCatalogEntries} entry libfx limit`);
  }
  for (const entry of written) {
    if (!entry || typeof entry !== "object" || typeof entry.id !== "string" || entry.id === "") {
      throw new TypeError("each modelCatalog entry needs a string id");
    }
  }
  return body;
}

export function normalizeInstructions(value) {
  let instructions;
  if (value === undefined) instructions = "";
  else if (typeof value === "string") instructions = value;
  else if (Array.isArray(value)) {
    // Read once, by index, as an Array subclass can make its own every() or
    // filter() answer anything.
    const entries = Array.from({ length: value.length }, (_, index) => value[index]);
    if (entries.every((entry) => typeof entry === "string")) instructions = entries.filter(Boolean).join("\n\n");
  }
  if (instructions === undefined) {
    throw new TypeError("instructions must be a string or an array of strings");
  }
  if (encoder.encode(instructions).length > maxInstructionsBytes) {
    throw new RangeError(`instructions exceed the ${maxInstructionsBytes} byte libfx limit`);
  }
  return instructions;
}

// A typed result is read once, each image by index, so an accessor can't show
// the checks one value and the core another, and an Array subclass can't make
// its own map() return anything. `typed` is what was read.
function hostToolContent(value) {
  if (value?.type === "libfx.tool-result") {
    const { text, images: givenImages, isError } = value;
    if (typeof text !== "string" || !Array.isArray(givenImages)) throw new TypeError("invalid typed tool result");
    const imageCount = givenImages.length;
    if (imageCount > maxToolResultImages) throw new TypeError("invalid typed tool result");
    const images = [];
    for (let index = 0; index < imageCount; index += 1) images.push(hostToolImage(givenImages[index]));
    const typed = { text, images, isError: isError === true };
    return { ...typedToolContent(typed), typed };
  }
  if (typeof value === "string") return { content: value, rich: false };
  if (value === undefined) return { content: "null", rich: false };
  const encoded = JSON.stringify(value);
  return { content: encoded === undefined ? "null" : encoded, rich: false };
}

function typedToolContent({ text, images: given, isError }) {
  let images = given;
  if (promptImageDataBytes(images) > maxPromptImagesDataBytes) images = omitReferencedImageData(images);
  if (promptImageDataBytes(images) > maxPromptImagesDataBytes) throw new RangeError("tool images exceed the result limit");
  let content = wellFormedJson({ text, images });
  if (encoder.encode(content).length > maxPromptImagesDataBytes) {
    images = omitReferencedImageData(images);
    content = wellFormedJson({ text, images });
  }
  if (encoder.encode(content).length > maxPromptImagesDataBytes) throw new RangeError("typed tool result exceeds the result limit");
  return { content, rich: true, isError, images };
}

// One image of a typed tool result, each property read once.
function hostToolImage(image) {
  const { type, sourceRef: givenSourceRef, data: givenData, mimeType } = image ?? {};
  if (type !== "image") throw new TypeError("invalid tool image");
  const sourceRef = normalizeImageSourceRef(givenSourceRef, "tool image");
  const referenceOnly = givenData === undefined && sourceRef !== undefined;
  if ((!referenceOnly && typeof givenData !== "string") || !validImageMimeType(mimeType) || (givenData?.length > maxPromptImageDataBytes && sourceRef === undefined)) {
    throw new TypeError("invalid tool image");
  }
  const data = !referenceOnly && givenData.length <= maxPromptImageDataBytes ? givenData : undefined;
  return {
    type: "image",
    ...(data === undefined ? {} : { data }),
    mimeType,
    ...(sourceRef === undefined ? {} : { sourceRef }),
  };
}

function checkpointBytes(value) {
  if (value === undefined) return null;
  if (value instanceof Uint8Array) return value.slice();
  if (value instanceof ArrayBuffer) return new Uint8Array(value.slice(0));
  if (ArrayBuffer.isView(value)) {
    return new Uint8Array(value.buffer.slice(value.byteOffset, value.byteOffset + value.byteLength));
  }
  throw new TypeError("checkpoint must be an ArrayBuffer or typed array");
}

function base64ToBytes(value) {
  const binary = atob(value);
  const bytes = new Uint8Array(binary.length);
  for (let index = 0; index < binary.length; index++) bytes[index] = binary.charCodeAt(index);
  return bytes;
}

/**
 * One session on one fx core, with no durability of its own: `createFxAgent`
 * runs each durable session's turns on one of these, and a host with its own
 * storage may pass `persistence`. The core runs on `options.runtimeFactory`
 * or else `defaultRuntimeFactory`, the native addon or the WebAssembly host,
 * which the caller supplies so that this module loads neither.
 */
export async function createFxEngine(options = {}, defaultRuntimeFactory = undefined) {
  options = normalizeAgentOptions(options);
  const runtimeFactory = options.runtimeFactory || defaultRuntimeFactory;
  if (typeof runtimeFactory !== "function") throw new TypeError("createFxEngine() needs a runtimeFactory");
  const hostTools = normalizeHostTools(options.tools);
  const instructions = normalizeInstructions(options.instructions);
  const initializeParams = {
    protocolVersion: 1,
    clientCapabilities: hostTools.descriptors.length || instructions ? { libfx: { tools: hostTools.descriptors, instructions } } : {},
  };
  const initializeFrame = JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: initializeParams });
  if (boundedUtf8Length(initializeFrame, maxPromptFrameBytes - 1) + 1 > maxPromptFrameBytes) {
    throw new RangeError(`initialize frame exceeds the ${maxPromptFrameBytes} byte libfx frame limit`);
  }
  // Recorded in every checkpoint this agent saves, so a later one can tell
  // it continues with another libfx, other tools, or another model.
  const checkpointMeta = {
    libfxVersion: String(fxSdkApiVersion),
    toolSchemaHash: toolSchemaHash(hostTools.descriptors),
    model: modelIdText(options.model) ?? "",
  };
  const initialCheckpoint = checkpointBytes(options.checkpoint);
  // Checked before the core starts, and with the core's message, so both
  // backends report it the same way.
  if (initialCheckpoint && initialCheckpoint.byteLength > maxCheckpointBytes) {
    throw new Error("libfx checkpoint is too large");
  }
  const pending = new Map();
  let nextId = 1;
  let sessionId = null;
  const hookScopes = new Map();
  // Observation never participates in effects, journal barriers, or retries.
  // Contain both throws and rejected promises, including an error handler's.
  const hookError = (error) => {
    try { Promise.resolve(options.hooks?.onError?.(error)).catch(() => {}); } catch {}
  };
  const hook = (event) => {
    if (!options.hooks) return;
    if (options.hooks.parent) event = {
      ...event, rootSessionId: options.hooks.parent.rootSessionId,
      ...(event.sessionId === sessionId && event.parentSessionId == null ? {
        parentSessionId: options.hooks.parent.sessionId, parentTurnId: options.hooks.parent.turnId, parentCallId: options.hooks.parent.callId,
      } : {}),
    };
    if (event.type === "tool.start") {
      const { data, type, ...scope } = event;
      hookScopes.set(`${event.sessionId}:${data.call.callId}`, scope);
    } else if (event.type === "tool.end") hookScopes.delete(`${event.sessionId}:${event.data.call.callId}`);
    else if (event.type === "turn.end") {
      for (const [key, scope] of hookScopes) if (scope.executionId === event.executionId) hookScopes.delete(key);
    } else if (event.type === "journal.error" && event.data.fenced) hookScopes.clear();
    try { Promise.resolve(options.hooks.onEvent(event)).catch(hookError); } catch (error) { hookError(error); }
  };
  const journalHook = (type, data) => hook({
    version: 1, type, sessionId, rootSessionId: sessionId, parentSessionId: null, sourceSessionId: null, workId: null, turnId: null, executionId: null, stepIndex: 0,
    timestamp: Date.now(), contentCaptured: false, contentTruncated: false, data,
  });
  let activeTurn = null;
  let activeTurnJournalEnded = false;
  let closing = false;
  let coreExitError = null;
  const isCurrentTurn = (turn) => turn && activeTurn === turn && !turn.cancelled && !closing;
  // Events go to the store in the order the core sends them, one append at
  // a time: events that arrive together become one record, and so do all
  // the events that arrive while an append is in flight. Each record's append
  // names the cursor of the one before it, so a store refuses a write that
  // does not continue what it holds, and says with `barrier` whether anyone
  // waits for it: the core before an action others can see, such as a tool
  // call with effects, or a caller for its input.
  const persistence = options.persistence ?? null;
  // A persistence with an image store keeps each prompt image once, by
  // name, and the core names it in records and checkpoints instead of
  // holding its bytes.
  const imageStorage = persistence?.[persistenceImages] ?? null;
  const imageStore = imageStorage !== null;
  const wantsMarks = persistence?.marks === true || persistence?.[journalMarksWanted] === true;
  const checkpointAfterBytes = options.checkpointAfterBytes ?? defaultCheckpointAfterBytes;
  // The store's last cursor, and the last seq its records hold.
  let journalHead = null;
  let appendedSeq = 0;
  // Record bytes stored since the last checkpoint.
  let bytesSinceCheckpoint = 0;
  let appendTail = Promise.resolve();
  // One per agent, so a store can tell a repeated write from another writer's.
  const writerId = crypto.randomUUID();
  // Pipelined appends and barriers are modeled in `tests/tla/durable/Journal.tla`,
  // and two processes appending to one log in `tests/tla/durable/Fencing.tla`.
  const journal = persistence && {
    append(events, barrier) {
      const data = encodeJournalRecord(events);
      const lastSeq = events.at(-1)?.seq;
      // A store that tracks turns without reading records asks for marks.
      const marks = wantsMarks ? { marks: journalMarks(events) } : {};
      const appended = appendTail.then(async () => {
        const result = await persistence.append({ expected: journalHead, idempotencyKey: `${writerId}:${events[0]?.seq}`, data, barrier, ...marks });
        if (!validCursor(result?.cursor)) throw new TypeError("persistence.append() must resolve to { cursor }");
        journalHead = result.cursor;
        if (Number.isSafeInteger(lastSeq)) appendedSeq = lastSeq;
        bytesSinceCheckpoint += data.byteLength;
        journalHook("journal.commit", { cursor: result.cursor, firstSeq: Number.isSafeInteger(events[0]?.seq) ? events[0].seq : null, lastSeq: Number.isSafeInteger(lastSeq) ? lastSeq : null, eventCount: events.length });
      });
      // A failed append fails every later one: they would not continue it.
      appendTail = appended;
      return appended;
    },
  };
  let resumable = false;
  // The host's ids for the turn a crash left open and the last turn that
  // ended, so a retried prompt continues or skips its turn.
  let openTurnId = null;
  let lastTurnId = null;
  // The calls the open turn left running: `{ id, name, arguments }`, and
  // what the resume tells the model about each one it does not run again.
  let ambiguousCalls = [];
  // Asks `onAmbiguous` about each of them, once. Returns the ids of the
  // calls to run again, and the rest, which the resume answers as possibly
  // run.
  const settleAmbiguous = (onAmbiguous) => {
    const calls = ambiguousCalls;
    ambiguousCalls = [];
    const rerun = onAmbiguous === undefined
      ? []
      : calls.filter((call) => onAmbiguous({ executionId: call.id, name: call.name, input: parsedToolInput(call.arguments) }) === "rerun").map((call) => call.id);
    return { rerun, answered: calls.filter((call) => !rerun.includes(call.id)) };
  };
  const withResumable = (fn) => {
    const prev = [resumable, ambiguousCalls];
    resumable = false;
    try { return fn(); } catch (error) { if (!activeTurn) [resumable, ambiguousCalls] = prev; throw error; }
  };
  // Continues the open turn: the calls it left running run again or are
  // answered as possibly run, and each answered one ends for the turn's
  // viewers as it does for the model. Modeled in
  // `tests/tla/durable/Resumption.tla`. A turn its host cancelled runs no
  // call again, so it asks about none and shows none ended, as when the
  // journal holds the cancel and the core reports no running calls.
  const resumeOpenTurn = (promptOptions) => {
    if (promptOptions[resumeCancelled] === true) {
      ambiguousCalls = [];
      return normalizeTurn(startTurn(null, { ...promptOptions, [resumeTurn]: true, [rerunCallIds]: [] }));
    }
    const { rerun, answered } = settleAmbiguous(promptOptions.onAmbiguous);
    return normalizeTurn(startTurn(null, { ...promptOptions, [resumeTurn]: true, [rerunCallIds]: rerun }), answered);
  };
  // Follow-ups waiting for the turn ahead of them, oldest first. Once
  // `close()` begins, none is queued or starts, and no prompt or resume
  // either: the turn it cancels still ends before `closing` is set.
  const followUps = [];
  let closeBegun = false;
  let closePromise = null;
  // A follow-up this agent queued starts when the turn ahead of it ends, ahead
  // of any the journal held: those have no caller, so each waits for
  // `resume()` to start it, oldest first.
  const runNextFollowUp = (resuming = false) => {
    if (activeTurn || closing || closeBegun || journalFailure) return;
    const index = followUps.findIndex((entry) => (entry.held === true) === resuming);
    if (index < 0) return;
    const [next] = followUps.splice(index, 1);
    let turn;
    try {
      turn = normalizeTurn(startTurn(next.text, { turnId: next.id, [followUpInput]: { id: next.id, accepted: next.accepted } }));
    } catch (error) {
      next.rejectTurn?.(error);
      return;
    }
    next.resolveTurn?.(turn);
  };
  let journalQueue = [];
  let journalFlushScheduled = false;
  const journalPending = new Set();
  // The append in flight, and whether anyone waits for the events queued
  // behind it.
  let journalInFlight = null;
  let journalBarrier = false;
  let journalFailure = null;
  // Set by `turn.cancel({ reason: "handoff" })`: the journal keeps the open
  // turn for another agent, so this one stores nothing more.
  let handedOff = false;
  const handedOffError = () => new Error("this agent handed its session off; open it again to continue");
  // Stored input events and taken steers, scoped by turn sequence (0 for
  // follow-ups), plus waiters (`tests/tla/durable/Inbox.tla`).
  let turnSeq = 0;
  const durableInputs = new Map([[0, new Map()]]);
  const inputWaiters = new Map();
  const waitForInput = (key, seq = 0) => {
    key = `${seq}:${key}`;
    const error = durableInputs.get(seq)?.get(key);
    if (durableInputs.get(seq)?.delete(key)) return error ? Promise.reject(error) : Promise.resolve();
    if (journalFailure) return Promise.reject(journalFailure);
    return new Promise((resolve, reject) => {
      const waiters = inputWaiters.get(key) ?? [];
      waiters.push({ resolve, reject });
      inputWaiters.set(key, waiters);
    });
  };
  const settleInput = (key, error = null, seq) => {
    key = `${seq}:${key}`;
    const waiters = inputWaiters.get(key);
    if (!waiters) return durableInputs.get(seq)?.set(key, error);
    for (const waiter of waiters) error ? waiter.reject(error) : waiter.resolve();
    inputWaiters.delete(key);
  };
  const settleInputs = (batch, error, seq = activeTurn?.seq) => {
    for (const event of batch) {
      if (event?.type !== "input_accepted" && event?.type !== "input_withdrawn") continue;
      settleInput(`${event.type === "input_accepted" ? "accepted" : "withdrawn"}:${event.data?.id}`, error, event.type === "input_accepted" && event.data?.kind === "follow_up" ? 0 : seq);
    }
  };
  const rejectInputWaiters = (keys, error) => {
    for (const key of keys) {
      for (const waiter of inputWaiters.get(key) ?? []) waiter.reject(error);
      inputWaiters.delete(key);
    }
  };
  // close() reports a failure no turn or prompt call has reported yet.
  let journalFailureReported = false;
  const reportJournalFailure = () => {
    journalFailureReported = true;
    return journalFailure;
  };
  // `barrier`: the core waits for these events before it goes on.
  const queueJournalEvents = (events, barrier = false) => {
    if (journalFailure || !Array.isArray(events) || events.length === 0) return;
    if (handedOff) {
      // The agent that opens the session next decides about these inputs; a
      // call waiting for one fails, now or once it starts to wait.
      settleInputs(events, handedOffError());
      return;
    }
    if (activeTurn && events.some((event) => event?.type === "turn_committed" || event?.type === "turn_progress_cleared")) {
      activeTurnJournalEnded = true;
    }
    journalQueue.push({ events, seq: activeTurn?.seq });
    // A caller waits for its steer or withdrawal to be stored, and a turn's
    // result for the turn's end or yield.
    if (barrier || events.some((event) => waitedForEvents.has(event?.type))) journalBarrier = true;
    // A turn notes a new config right before its first progress, a barrier:
    // the two go out in one write instead of two in a row.
    if (events.every((event) => event?.type === "session_config")) return;
    if (journalFlushScheduled) return;
    journalFlushScheduled = true;
    queueMicrotask(flushJournal);
  };
  // Sends the queued events as one record, unless an append is in flight:
  // then they wait for it, with any that arrive meanwhile, and go out
  // together once it lands.
  function flushJournal() {
    journalFlushScheduled = false;
    if (journalFailure || journalInFlight || journalQueue.length === 0) return;
    const batch = journalQueue;
    journalQueue = [];
    const barrier = journalBarrier;
    journalBarrier = false;
    const events = batch.flatMap((entry) => entry.events);
    emit("journal.append", { events: events.length, barrier });
    let appended;
    try {
      appended = Promise.resolve(journal.append(events, barrier));
    } catch (error) {
      appended = Promise.reject(error);
    }
    const settled = appended.then(() => {
      for (const entry of batch) settleInputs(entry.events, null, entry.seq);
    }, (error) => {
      // Later events would leave a gap after the failed batch.
      journalQueue = [];
      if (journalFailure) return;
      journalFailure = journalAppendError(error);
      emit("journal.error", { error: error instanceof Error ? error.name : "Error" });
      journalHook("journal.error", { error: error instanceof Error ? error.name : "Error", fenced: error?.code === "FX_FENCED" || error?.cause?.code === "FX_FENCED" });
      rejectInputWaiters([...inputWaiters.keys()], journalFailure);
      // No turn starts after a failed append, so a queued follow-up fails now.
      for (const entry of followUps.splice(0)) entry.rejectTurn?.(reportJournalFailure());
      // Nothing the turn does from here can be saved, and after a fence the
      // session has another owner: stop the turn and its effects now.
      activeTurn?.cancel();
    }).finally(() => {
      journalPending.delete(settled);
      journalInFlight = null;
      flushJournal();
    });
    journalInFlight = settled;
    journalPending.add(settled);
  }
  // The journal's own work, such as a heartbeat, ends with the agent: once,
  // after the last append settles.
  let journalClosed = null;
  function closeJournal() {
    journalClosed ??= journalSettled().catch(() => {}).then(() => checkpointing);
    return journalClosed;
  }
  async function journalSettled() {
    for (;;) {
      // This caller waits for every event queued so far.
      if (journalQueue.length > 0) journalBarrier = true;
      if (journalFlushScheduled || journalQueue.length > 0) flushJournal();
      if (journalPending.size === 0) break;
      await Promise.all([...journalPending]);
    }
    if (journalFailure) throw journalFailure;
  }
  const emit = (type, detail = {}) => {
    try { options.onEvent?.({ type, timestamp: performance.now(), ...detail }); } catch {}
  };
  // A checkpoint saved by another libfx, with other tools, or for another
  // model still restores; the host hears what changed.
  const compareCheckpointMeta = (saved) => {
    if (!saved || typeof saved !== "object") return;
    const changed = Object.keys(checkpointMeta).filter((key) => typeof saved[key] === "string" && saved[key] !== "" && saved[key] !== checkpointMeta[key]);
    if (changed.length) emit("checkpoint.mismatch", { sessionId, changed, saved, current: checkpointMeta });
  };
  // Saves a checkpoint once the records since the last one reach
  // `checkpointAfterBytes`, or with `force` whatever their size, at a point
  // no turn is running: a turn's end, or where it yielded. A failed save
  // leaves the journal as it was; the next turn's end tries again. Returns
  // the save in flight, which never rejects.
  let checkpointing = null;
  const maybeCheckpoint = (force = false) => {
    if (checkpointing) return checkpointing;
    if (!persistence?.saveCheckpoint || closing || handedOff || journalFailure) return Promise.resolve();
    checkpointing = (async () => {
      // The turn's last records may still be in flight; count them first.
      await journalSettled();
      // A save begun before close() finishes; close() waits for it.
      if (activeTurn || closing || handedOff || journalFailure) return;
      if (bytesSinceCheckpoint === 0 || (!force && bytesSinceCheckpoint < checkpointAfterBytes)) return;
      const response = await request("libfx/snapshot", { sessionId, checkpointMeta });
      const id = response?.snapshotAttachment;
      if (!Number.isSafeInteger(id) || id <= 0) return;
      const bytes = runtime.takeAttachment?.(id);
      // The core took it after every event this agent stored, and no later.
      if (!(bytes instanceof Uint8Array) || response.atSeq !== appendedSeq || activeTurn || closing || handedOff || journalFailure) return;
      const through = journalHead;
      const covered = bytesSinceCheckpoint;
      await persistence.saveCheckpoint({ through, data: new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.byteLength) });
      bytesSinceCheckpoint -= covered;
      emit("checkpoint.save", { through, bytes: bytes.byteLength });
    })().catch((error) => {
      emit("checkpoint.error", { error: error instanceof Error ? error.name : "Error", message: error?.message ?? "" });
    }).finally(() => { checkpointing = null; });
    return checkpointing;
  };
  const hostFetch = options.fetch ?? globalThis.fetch?.bind(globalThis);
  // Adds the host's credentials to the provider's own requests.
  const providerAuth = subscriptionProviders.has(options.provider)
    ? createSubscriptionAuthorizer([codexSubscription, grokSubscription], { credentials: options.credentials, onCredentials: options.onCredentials, refreshLock: options.refreshLock, fetch: hostFetch, memory: options[credentialMemory] })
    : options.provider === "google"
      ? createSubscriptionAuthorizer(
        [options.googlePlan === true ? googlePlanSpec(() => sessionId) : googleApiKeySpec(() => sessionId)],
        { credentials: options.credentials, fetch: hostFetch },
      )
      : options.customProvider && options.credentials
        ? createSubscriptionAuthorizer([customProviderSpec(options.customProvider, () => sessionId)], { credentials: options.credentials, fetch: hostFetch })
        : null;
  // The engine's requests carry its credential, such as AI Gateway's key in
  // Authorization, and a 307 or 308 would send their body on. None follows a
  // redirect: the core takes the 3xx as a refused request, and a browser's
  // opaque redirect, status 0, as a failed one.
  const transportFetch = async (input, sent = {}) => {
    const init = { ...sent, redirect: "manual" };
    const method = String(init.method ?? input?.method ?? "GET").toUpperCase();
    let endpoint = String(input?.url ?? input);
    let path = null;
    try {
      const url = new URL(endpoint);
      endpoint = `${url.origin}${url.pathname}`;
      path = url.pathname;
    } catch {}
    // A supplied catalog answers the core's catalog request without the network.
    if (options.modelCatalogBody && method === "GET" && path === "/coding-agent/v1/models") {
      return new Response(options.modelCatalogBody, { status: 200, headers: { "content-type": "application/json" } });
    }
    for (let attemptIndex = 0; attemptIndex < 2; attemptIndex++) {
      const startedAt = performance.now();
      const attempt = activeTurn ? ++activeTurn.transportAttempts : attemptIndex + 1;
      if (activeTurn) {
        activeTurn.transportBytes = 0;
        activeTurn.lastTransportActivityAt = null;
      }
      emit("transport.start", { attempt, method, endpoint, model: options.model });
      try {
        if (activeTurn?.cancelled) {
          if (!closing && runtime.cancelHostFetch) runtime.cancelHostFetch();
          else runtime.abortHostEffects();
          throw new DOMException("Aborted", "AbortError");
        }
        if (!hostFetch) throw new TypeError("fetch is unavailable");
        const spec = providerAuth?.specFor(endpoint);
        const response = spec
          ? await providerAuth.fetch(spec, endpoint, hostFetch, input, init)
          : await hostFetch(input, init);
        const headers = response.headers;
        emit("transport.response", {
          attempt,
          status: response.status,
          elapsedMs: performance.now() - startedAt,
          requestId: headers.get("x-vercel-id"),
          generationId: headers.get("x-generation-id"),
          model: headers.get("x-model-id") ?? options.model,
          provider: headers.get("x-vercel-ai-gateway-provider") ?? headers.get("x-ai-gateway-provider"),
        });
        return response;
      } catch (error) {
        const errorName = error instanceof Error ? error.name : "Error";
        const elapsedMs = performance.now() - startedAt;
        emit("transport.error", { attempt, elapsedMs, error: errorName });
        if (init.signal?.aborted) throw new DOMException("Aborted", "AbortError");
        if (attemptIndex === 1) throw error;
        // A redirect refused a request that carries a credential, such as a
        // token refresh. A retry would send that credential again.
        if (error?.code === "LIBFX_REDIRECT_REFUSED") throw error;
        emit("transport.retry", {
          attempt,
          nextAttempt: attempt + 1,
          elapsedMs,
          error: errorName,
        });
        if (init.signal?.aborted) throw new DOMException("Aborted", "AbortError");
      }
    }
    throw new Error("transport retry exhausted");
  };
  // A typed tool result's images go in the image store by name before the
  // result reaches the core, as a prompt's do, so the session's records name
  // them. The tool has already run, so an image the store refuses is not
  // lost: it stays in the result, and the records hold it inline.
  const storedToolContent = async (value, stopped) => {
    if (stopped()) return null;
    const normalized = hostToolContent(value);
    if (!imageStore || !normalized.images?.some((image) => image.data !== undefined)) return normalized;
    const uniqueData = [];
    const seenData = new Set();
    for (const image of normalized.images) {
      if (image.data !== undefined && !seenData.has(image.data)) {
        seenData.add(image.data);
        uniqueData.push(image.data);
      }
    }
    const stored = new Map();
    const inFlight = new Map();
    await Promise.allSettled(uniqueData.map(async (data) => {
      if (stopped()) return;
      let bytes;
      // Data that is not base64 is the core's to refuse.
      try { bytes = base64ToBytes(data); } catch { return; }
      const name = await imageName(bytes);
      if (stopped()) return;
      try {
        let pending = inFlight.get(name);
        if (!pending) {
          pending = Promise.resolve().then(() => imageStorage.put(name, bytes));
          inFlight.set(name, pending);
        }
        await pending;
        stored.set(data, name);
      } catch {
        // Not stored: the result keeps the image, and the records hold it
        // inline.
      }
    }));
    if (stopped()) return null;
    if (!stored.size) return normalized;
    // Stored images carry their names, so the core names them too.
    const { typed } = normalized;
    const images = typed.images.map((image) => (image.data !== undefined && stored.has(image.data) ? { ...image, stored: stored.get(image.data) } : image));
    return typedToolContent({ ...typed, images });
  };
  const executeHostTool = async (name, input, requestedSessionId, toolCallId) => {
    const execute = hostTools.executors.get(name);
    const issuerSessionId = requestedSessionId ?? sessionId;
    const scope = hookScopes.get(`${issuerSessionId}:${toolCallId}`);
    // Hook metadata is not authority to execute a foreign session's tool.
    const turn = issuerSessionId === sessionId
      ? activeTurn
      : null;
    if (!isCurrentTurn(turn)) return { content: "", isError: true, cancelled: true };
    const controller = new AbortController();
    turn.toolControllers.add(controller);
    let onAbort;
    const aborted = new Promise((resolve) => { onAbort = () => resolve(); });
    controller.signal.addEventListener("abort", onAbort, { once: true });
    const stopped = () => controller.signal.aborted || !isCurrentTurn(turn);
    const storeResult = (result) => {
      const storing = storedToolContent(result, stopped);
      storing.catch(() => {});
      return Promise.race([storing, aborted]);
    };
    let content = "";
    let rich = false;
    let isError = false;
    try {
      if (!execute) throw new Error(`unknown host tool: ${String(name)}`);
      const execution = Promise.resolve().then(() => {
        if (controller.signal.aborted || !isCurrentTurn(turn)) return;
        // The model's call id is stable across restores of a persisted
        // session, so a tool can key its own retries on it.
        return execute(input, {
          signal: controller.signal,
          executionId: String(toolCallId ?? ""),
          sessionId: issuerSessionId,
          ...(options.hooks && scope ? { observation: toolObservation(scope, String(toolCallId), options.hooks, hook, controller.signal) } : {}),
          ...(options.toolContext === undefined ? {} : { context: options.toolContext }),
        });
      });
      const value = await Promise.race([execution, aborted]);
      if (!stopped()) {
        const normalized = await storeResult(value);
        if (!normalized || stopped()) return { content: "", isError: false, rich: false, cancelled: true };
        content = normalized.content;
        rich = normalized.rich;
        isError = normalized.isError === true;
      }
    } catch (error) {
      isError = true;
      if (!stopped() && error?.toolResult?.type === "libfx.tool-result") {
        try {
          const normalized = await storeResult(error.toolResult);
          if (!normalized || stopped()) return { content: "", isError: true, rich: false, cancelled: true };
          content = normalized.content;
          rich = normalized.rich;
        } catch {
          content = error instanceof Error ? error.message : String(error);
        }
      } else {
        content = error instanceof Error ? error.message : String(error);
      }
    } finally {
      controller.signal.removeEventListener("abort", onAbort);
      turn.toolControllers.delete(controller);
    }
    // Providers reject an empty error result, which would end the session.
    if (isError && content === "") content = `Tool ${String(name)} failed without a message`;
    return { content, isError, rich, cancelled: controller.signal.aborted || !isCurrentTurn(turn) };
  };
  emit("runtime.start");
  const runtimeOptions = {
    ...options,
    fetch: transportFetch,
    args: ["acp"],
    env: agentEnvironment(options),
    hostToolExecutor: executeHostTool,
    journalFlush: () => journalSettled(),
    onTransportChunk(byteLength) {
      const turn = activeTurn;
      if (!isCurrentTurn(turn) || !Number.isSafeInteger(byteLength) || byteLength <= 0) return;
      turn.transportBytes += byteLength;
      const now = performance.now();
      if (turn.lastTransportActivityAt !== null && now - turn.lastTransportActivityAt < transportActivityIntervalMs) return;
      turn.lastTransportActivityAt = now;
      emit("transport.activity", {
        attempt: turn.transportAttempts,
        chunkBytes: byteLength,
        totalBytes: turn.transportBytes,
      });
    },
  };
  const runtime = await runtimeFactory(runtimeOptions);
  emit("runtime.ready");
  const send = (message) => {
    if (closing) throw new Error("fx agent is closing");
    emit("acp.send", { message });
    // A cancelled turn sends no prompt, except the resume that ends it as
    // cancelled, which asks the model nothing.
    if (message.method === "session/prompt" && activeTurn?.cancelled && message.params?._meta?.fx?.cancelled !== true) throw new Error("Cancelled");
    const frame = `${wellFormedJson(message)}\n`;
    if (message.method === "session/prompt" && encoder.encode(frame).length > maxPromptFrameBytes) {
      runtime.discardAttachments?.();
      throw new RangeError(`prompt exceeds the ${maxPromptFrameBytes} byte libfx frame limit`);
    }
    runtime.write(frame);
    if (message.method === "session/prompt") activeTurn?.promptWritten();
  };
  const request = (method, params = {}) => new Promise((resolve, reject) => {
    const id = nextId++;
    pending.set(id, { resolve, reject });
    try { send({ jsonrpc: "2.0", id, method, params }); } catch (error) { pending.delete(id); reject(error); }
  });
  // Raw payloads ride beside the next frame instead of inside it. Payloads
  // left by an earlier frame that never reached the core are dropped first.
  let nextAttachmentId = 1;
  const attachBytes = (payloads) => {
    if (typeof runtime.writeAttachment !== "function") throw new Error("fx runtime does not accept binary attachments");
    runtime.discardAttachments?.();
    return payloads.map((bytes) => {
      const id = nextAttachmentId;
      nextAttachmentId = id === 0x7fffffff ? 1 : id + 1;
      runtime.writeAttachment(id, bytes);
      return id;
    });
  };
  let checkpointTail = null;
  let pendingCheckpoints = 0;
  async function takeCheckpoint() {
    if (closing) throw new Error("fx agent is closed");
    if (activeTurn) throw new Error("cannot checkpoint while a prompt is active");
    const response = await request("libfx/checkpoint", { sessionId, checkpointMeta });
    const id = response?.checkpointAttachment;
    const bytes = Number.isSafeInteger(id) && id > 0 ? runtime.takeAttachment?.(id) : null;
    if (!(bytes instanceof Uint8Array) || bytes.byteLength === 0) throw new Error("fx returned an invalid checkpoint");
    return new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  }
  // Stores each prompt image in the persistence's image store, by name,
  // before the prompt that carries it is sent: nothing the core writes may
  // name an image the store does not hold. Returns the blocks with their
  // names, or null when the prompt stopped meanwhile.
  async function storePromptImages(blocks, stopped) {
    const inFlight = new Map();
    const named = await Promise.all(blocks.map(async (block) => {
      if (block.type !== "image" || block.bytes === undefined) return block;
      const name = await imageName(block.bytes);
      if (stopped()) return null;
      let pending = inFlight.get(name);
      if (!pending) {
        pending = Promise.resolve().then(() => imageStorage.put(name, block.bytes));
        inFlight.set(name, pending);
      }
      await pending;
      if (stopped()) return null;
      return { ...block, stored: name };
    }));
    return stopped() || named.some((block) => block === null) ? null : named;
  }
  const sendPrompt = (blocks, resuming = false, followUp = null, turnId = null, rerun = [], yieldAt = undefined, outputShown = false, hostStopped = false, cancelledResume = false) => {
    // A journaled turn given a time to stop at yields before its first model
    // request after it, keeping the turn open.
    const stopAt = journal && yieldAt !== undefined ? { yieldAt } : {};
    if (resuming) {
      return request("session/prompt", { sessionId, prompt: [], _meta: { fx: { continueRecovery: true, ...(outputShown ? {} : { freshOutput: true }), ...(rerun.length ? { rerun } : {}), ...(hostStopped ? { hostStopped: true } : {}), ...(cancelledResume ? { cancelled: true } : {}), ...stopAt } } });
    }
    const images = blocks.filter((block) => block.type === "image" && block.bytes !== undefined);
    const ids = images.length ? attachBytes(images.map((block) => block.bytes)) : [];
    let next = 0;
    const prompt = blocks.map((block) => block.type !== "image" ? block : {
      type: "image",
      mimeType: block.mimeType,
      ...(block.sourceRef === undefined ? {} : { sourceRef: block.sourceRef }),
      // An image the store holds carries its name, so the core names it too.
      ...(block.bytes === undefined ? {} : { _meta: { fx: { attachment: ids[next++], ...(block.stored === undefined ? {} : { stored: block.stored }) } } }),
    });
    // A follow-up's turn places it; the core records it as accepted first
    // when the host could not. A journaled turn's first progress records its id.
    const fx = {
      ...(followUp ? { inputId: followUp.id, inputAccepted: followUp.accepted } : {}),
      ...((journal || options.hooks) && turnId ? { turnId } : {}),
      ...stopAt,
    };
    return request("session/prompt", { sessionId, prompt, ...(Object.keys(fx).length ? { _meta: { fx } } : {}) });
  };
  runtime.exited.then((code) => {
    hookScopes.clear();
    closing = true;
    const error = runtime.error ?? new Error(`fx-core exited with code ${code} before completing the ACP request`);
    coreExitError = error;
    // No turn starts after an exit, so a queued follow-up never runs.
    for (const entry of followUps.splice(0)) entry.rejectTurn?.(error);
    const turn = activeTurn;
    turn?.failImagePrep(error);
    for (const waiter of pending.values()) waiter.reject(error);
    pending.clear();
    emit("runtime.exit", { code });
    // An agent whose core exited writes nothing more. Once its turn and
    // journal end, no input event can come.
    void Promise.all([
      turn?.result?.catch(() => {}),
      journal ? closeJournal().catch(() => {}) : null,
    ]).then(() => rejectInputWaiters([...inputWaiters.keys()], error));
  });
  runtime.setLineHandler((message, size) => {
    if (message.method === "libfx/hook") {
      if (message.params?.rootSessionId === sessionId && message.params?.version === 1) {
        if (message.params.type === "turn.end" && handedOff && !activeTurnJournalEnded) message.params.data.handoff = true;
        hook(message.params);
      }
      return;
    }
    emit("acp.receive", { message });
    if (message.method === "libfx/journal_append") {
      if (journal && message.params?.sessionId === sessionId) {
        queueJournalEvents(message.params.events, message.params.barrier === true);
      }
      return;
    }
    if (message.method === "session/update") {
      if (message.params.sessionId === sessionId) return activeTurn?.push(message.params.update, size);
      return;
    }
    void handleControlMessage(message).catch((error) => runtime.abort(error));
  });
  async function handleControlMessage(message) {
    if (message.method === "session/request_permission") {
      const turn = activeTurn;
      if (!isCurrentTurn(turn)) return;
      emit("permission.request", { request: message.params });
      if (!isCurrentTurn(turn)) return;
      let optionId = null;
      try { optionId = await options.onPermission?.(message.params); } catch {}
      if (!isCurrentTurn(turn)) return;
      emit("permission.resolve", { optionId });
      if (!isCurrentTurn(turn)) return;
      send({ jsonrpc: "2.0", id: message.id, result: optionId ? { outcome: { outcome: "selected", optionId } } : { outcome: { outcome: "cancelled" } } });
      return;
    }
    if (message.method === "libfx/journal_flush") {
      // Every append the core sent before this request is already queued.
      let failure = null;
      try { await journalSettled(); } catch (error) { failure = error; }
      if (closing) return;
      send(failure
        ? { jsonrpc: "2.0", id: message.id, error: { code: -32000, message: failure.message } }
        : { jsonrpc: "2.0", id: message.id, result: {} });
      return;
    }
    if (message.method === "libfx/tool_call") {
      const { content, isError, rich, cancelled } = await executeHostTool(
        message.params?.name,
        message.params?.input,
        message.params?.sessionId,
        message.params?.toolCallId,
      );
      if (cancelled || closing) return;
      const response = { jsonrpc: "2.0", id: message.id, result: { content, isError, ...(rich ? { contentType: "rich" } : {}) } };
      if (rich && encoder.encode(JSON.stringify(response)).length + 1 > maxPromptFrameBytes) {
        const result = JSON.parse(content);
        response.result.content = JSON.stringify({ ...result, images: omitReferencedImageData(result.images) });
      }
      if (encoder.encode(JSON.stringify(response)).length + 1 > 8 * 1024 * 1024) {
        response.result = { content: "Host tool result exceeded the response frame limit", isError: true };
      }
      send(response);
      return;
    }
    const waiter = pending.get(message.id); if (!waiter) return; pending.delete(message.id);
    if (message.error) waiter.reject(agentRpcError(message.error)); else waiter.resolve(message.result);
  }
  try {
    await request("initialize", initializeParams);

    const loaded = persistence ? await loadPersistence(persistence) : null;
    const requestedSessionId = options.sessionId ?? null;
    const sessionResult = await request("libfx/new", {
      ...(requestedSessionId === null ? {} : { sessionId: requestedSessionId }),
      ...(options.hooks ? { hooks: { captureContent: options.hooks.captureContent === true } } : {}),
    });
    sessionId = sessionResult.sessionId;
    if (options.hooks && sessionResult?._meta?.fx?.hooksVersion !== 1) throw new Error("Semantic hooks require a matching libfx core with hooks version 1");
    if (initialCheckpoint) {
      const [checkpointAttachment] = attachBytes([initialCheckpoint]);
      const restored = await request("libfx/restore", { sessionId, checkpointAttachment }).catch((error) => {
        if (/newer fx/.test(error?.message ?? "")) throw new FxJournalVersionError(error.message);
        throw error;
      });
      compareCheckpointMeta(restored?.checkpointMeta);
    }
    if (journal) {
      const { events, checkpoint } = loaded;
      const journalBytes = events.length > 0 ? encoder.encode(JSON.stringify(withoutSupersededProgress(events))) : null;
      if (journalBytes && journalBytes.byteLength > maxJournalBytes) throw journalLoadError("libfx journal is too large", "FX_JOURNAL_TOO_LARGE");
      const openFailed = (error) => {
        const message = error?.message ?? "";
        if (/newer fx/.test(message)) throw new FxJournalVersionError(message);
        const code = journalOpenErrorCodes.get(message);
        if (code) throw journalLoadError(message, code, error);
        throw error;
      };
      const openOnce = () => {
        const params = {
          sessionId,
          ...(options.inputsDurable === true ? { inputsDurable: true } : {}),
          ...(imageStore ? { imageStore: true } : {}),
          ...(imageStore && options[imageWindowLimits] ? { imageWindow: options[imageWindowLimits] } : {}),
        };
        // One call: attaching again would drop the first attachment.
        const attachments = [];
        if (journalBytes) attachments.push(["journalAttachment", journalBytes]);
        if (checkpoint) attachments.push(["snapshotAttachment", checkpoint]);
        const ids = attachments.length ? attachBytes(attachments.map(([, bytes]) => bytes)) : [];
        attachments.forEach(([name], index) => { params[name] = ids[index]; });
        return request("libfx/journal_open", params).catch(openFailed);
      };
      // Stages the images a history names, read from the store, in batches
      // the attachment table holds. A store that lacks one fails the open:
      // the history without it is not the one saved.
      const stageImages = async (names) => {
        const unique = [...new Set(names.map(String))];
        let batch = [];
        let batchBytes = 0;
        const flush = async () => {
          if (batch.length === 0) return;
          const ids = attachBytes(batch.map(({ bytes }) => bytes));
          const images = batch.map(({ name }, index) => ({ name, attachment: ids[index] }));
          batch = [];
          batchBytes = 0;
          await request("libfx/journal_images", { sessionId, images }).catch(openFailed);
        };
        // Fetch unique images concurrently in bounded waves of
        // maxPendingAttachments, then attach and flush in deterministic order.
        for (let offset = 0; offset < unique.length; offset += maxPendingAttachments) {
          const wave = unique.slice(offset, offset + maxPendingAttachments);
          const loaded = await Promise.all(wave.map(async (name) => {
            const stored = imageStore ? await imageStorage.get(name) : undefined;
            if (stored === undefined || stored === null) throw imageMissingError(name);
            return { name, bytes: persistenceBytes(stored, "an image the image store returns") };
          }));
          for (const item of loaded) {
            if (batch.length === maxPendingAttachments || batchBytes + item.bytes.byteLength > maxPendingAttachmentBytes) await flush();
            batch.push(item);
            batchBytes += item.bytes.byteLength;
          }
        }
        await flush();
      };
      // A history that names images opens once they are staged from the
      // store: the core answers with the names it needs, all at once.
      let opened = await openOnce();
      if (Array.isArray(opened?.imagesNeeded)) {
        await stageImages(opened.imagesNeeded);
        opened = await openOnce();
        if (Array.isArray(opened?.imagesNeeded)) throw imageMissingError(String(opened.imagesNeeded[0]));
      }
      compareCheckpointMeta(opened?.checkpointMeta);
      resumable = opened?.resumable === true;
      openTurnId = resumable && validTurnId(opened?.openTurnId) ? opened.openTurnId : null;
      lastTurnId = validTurnId(opened?.lastTurnId) ? opened.lastTurnId : null;
      ambiguousCalls = resumable && Array.isArray(opened?.runningCalls)
        ? opened.runningCalls.filter((call) => typeof call?.id === "string" && typeof call.name === "string")
        : [];
      journalHead = loaded.head;
      appendedSeq = loaded.lastSeq;
      bytesSinceCheckpoint = loaded.tailBytes;
      // Follow-ups the journal holds, as accepted; each waits for `resume()`.
      for (const held of Array.isArray(opened?.followUps) ? opened.followUps : []) {
        followUps.push({ id: held.id, text: held.text, accepted: true, held: true });
      }
      emit("journal.open", { events: events.length, checkpoint: checkpoint !== null, turns: opened?.turns, resumable });
      journalHook("journal.restore", { cursor: loaded.head, lastSeq: loaded.lastSeq, resumable, openTurnId, lastTurnId });
    }
  } catch (error) {
    closing = true;
    try { runtime.abortHostEffects(); } catch {}
    try { runtime.closeStdin(); } catch {}
    try { await runtime.exited; } catch {}
    throw error;
  }

  const agent = {
    get sessionId() {
      return sessionId;
    },
    // What libfx's session worker needs beyond the public surface.
    [engineInternals]: {
      // Resolves once every record the session started has landed: a
      // turn's result does not wait for its last ones.
      settled() {
        return journal ? journalSettled().then(() => checkpointing) : Promise.resolve();
      },
      // Saves a checkpoint now, at a turn's end or where it yielded, whatever
      // has accumulated since the last; resolves once it is stored or skipped.
      checkpoint() {
        return maybeCheckpoint(true);
      },
      // Resolves when the core this agent runs on exits.
      exited: runtime.exited,
      // The turn the journal left open, if any, and the calls it left
      // running, as `{ executionId, name, input }`.
      get openTurn() {
        if (!resumable) return null;
        return {
          id: openTurnId,
          calls: ambiguousCalls.map((call) => ({ executionId: call.id, name: call.name, input: parsedToolInput(call.arguments) })),
        };
      },
    },
    /**
     * Starts a turn. With `turnId`, a retried call is the same turn: when the
     * journal left that turn open, this continues it as `resume()` does, and
     * when that turn already ended, this returns a turn that has ended too,
     * without running it again.
     */
    prompt(input, promptOptions = {}) {
      if (closing || closeBegun) throw new Error("fx agent is closed");
      if (journalFailure) throw reportJournalFailure();
      if (handedOff) throw handedOffError();
      if (activeTurn) throw new Error("a prompt is already in progress for this session");
      const turnId = promptOptions.turnId;
      if (turnId !== undefined && !validTurnId(turnId)) throw new TypeError(`turnId must be ${turnIdRule}`);
      checkOnAmbiguous(promptOptions.onAmbiguous);
      if (turnId !== undefined && journal) {
        if (resumable && turnId === openTurnId) return withResumable(() => resumeOpenTurn(promptOptions));
        if (turnId === lastTurnId) return endedTurn(turnId);
      }
      // A new prompt ends a turn the last process left open as interrupted.
      return withResumable(() => {
        ambiguousCalls = [];
        return normalizeTurn(startTurn(input, { ...promptOptions, turnId: turnId ?? `turn_${crypto.randomUUID()}` }));
      });
    },
    /**
     * Continues the turn the last process left open, with no new input, and
     * returns it; returns null when the journal holds no open turn. The
     * model is told the session was interrupted; calls that were running
     * come back answered as possibly run, for the model to decide about,
     * unless `onAmbiguous(call)` returns "rerun" for them.
     */
    resume(promptOptions = {}) {
      if (closing || closeBegun) throw new Error("fx agent is closed");
      if (journalFailure) throw reportJournalFailure();
      if (handedOff) throw handedOffError();
      if (activeTurn) throw new Error("a prompt is already in progress for this session");
      checkOnAmbiguous(promptOptions.onAmbiguous);
      if (resumable) return withResumable(() => resumeOpenTurn(promptOptions));
      // With no open turn, the follow-ups the journal held are the work left.
      const next = followUps.find((entry) => entry.held);
      if (!next) return null;
      let started = null;
      const resolveTurn = next.resolveTurn;
      next.resolveTurn = (turn) => {
        started = turn;
        resolveTurn?.(turn);
      };
      runNextFollowUp(true);
      return started;
    },
    /**
     * Queues `input` to run as its own turn after the current one, or at once
     * when no turn is running. Returns a promise for that turn, carrying the
     * follow-up's `id` and `accepted`, which resolves `{ id }` once a
     * journal holds it.
     */
    followUp(input) {
      if (closing || closeBegun) return Promise.reject(new Error("fx agent is closed"));
      if (journalFailure) return Promise.reject(reportJournalFailure());
      if (handedOff) return Promise.reject(handedOffError());
      let text;
      try { text = normalizeSteeringInput(input); } catch (error) { return Promise.reject(error); }
      const id = `in_${crypto.randomUUID()}`;
      const entry = { id, text, accepted: false };
      const started = new Promise((resolve, reject) => { entry.resolveTurn = resolve; entry.rejectTurn = reject; });
      let accepted;
      if (journal && activeTurn && typeof runtime.steer !== "function") {
        // The native core records it now, ahead of the turn that will run it.
        entry.accepted = true;
        accepted = request("libfx/follow_up", { sessionId, id, text })
          .then(() => waitForInput(`accepted:${id}`))
          .then(() => ({ id }), (error) => {
            const index = followUps.indexOf(entry);
            if (index >= 0) followUps.splice(index, 1);
            entry.rejectTurn(error);
            throw error;
          });
      } else {
        // Its own turn records it with the first progress, a barrier; it is
        // accepted once that is stored.
        accepted = started.then(() => (journal ? waitForInput(`accepted:${id}`) : undefined)).then(() => ({ id }));
      }
      followUps.push(entry);
      void accepted.catch(() => {});
      queueMicrotask(runNextFollowUp);
      started.id = id;
      started.accepted = accepted;
      return started;
    },
    /**
     * The session's state as opaque bytes, when no prompt is running; pass
     * them as `checkpoint` to restore it in a new agent.
     */
    checkpoint() {
      // One checkpoint runs at a time: each holds an outbound attachment until
      // it is taken, and the native table holds only a few. An idle call still
      // sends its request before returning, ahead of a later prompt(). The slot
      // is claimed before that send, so a call from an event handler during it
      // still waits. The count drops before the caller's own reaction to `run`,
      // so a call made right after awaiting the previous one is idle.
      const previous = pendingCheckpoints > 0 ? checkpointTail : null;
      pendingCheckpoints++;
      let release;
      checkpointTail = new Promise((resolve) => { release = resolve; });
      const run = previous ? previous.then(takeCheckpoint) : takeCheckpoint();
      const settle = () => { pendingCheckpoints--; release(); };
      run.then(settle, settle);
      return run;
    },
    close() { return (closePromise ??= (async () => {
      hookScopes.clear();
      if (closing) {
        await runtime.exited;
        if (journal) await closeJournal();
        return;
      }
      // No follow-up starts once close begins, not even when the turn it
      // waits for ends below. A journal keeps an accepted one; the next
      // `resume()` runs it.
      closeBegun = true;
      for (const entry of followUps.splice(0)) entry.rejectTurn?.(new Error("fx agent closed before the follow-up ran"));
      const turn = activeTurn;
      // cancel() already aborted tools and host effects; finish shutting down.
      try { turn?.cancel(); } catch {}
      if (turn?.cancelFailed && !closing) { closing = true; runtime.closeStdin(); }
      if (turn) await turn.result.catch(() => {});
      // A checkpoint being taken needs the core; it finishes first.
      await checkpointing;
      if (!closing) { closing = true; runtime.closeStdin(); }
      await runtime.exited;
      // Every append the session started has landed, or close reports why.
      if (journal) {
        let failure = null;
        try {
          await journalSettled();
        } catch {
          if (!journalFailureReported) failure = reportJournalFailure();
        }
        await closeJournal();
        if (failure) throw failure;
      }
    })()); },
  };
  return agent;

  // `answered`: calls a resumed turn answers as possibly run before it goes
  // on, whose `tool_end` comes first.
  function normalizeTurn(rawTurn, answered = []) {
    const toolNames = new Map();
    const started = new Set();
    const eventFor = (update) => {
      if (update.sessionUpdate === "agent_message_chunk") {
        // The core sends libfx no context notice, so every chunk is text to
        // show (src/acp/prompt.zig pushContextNotice).
        const delta = update.content?.text;
        if (!delta) return null;
        return { type: "text_delta", delta };
      }
      if (update.sessionUpdate === "agent_thought_chunk") {
        const delta = update.content?.text;
        return delta ? { type: "reasoning_delta", delta } : null;
      }
      if (update.sessionUpdate === "user_message_chunk" && update.content?.type === "text") {
        // A steer shows where it joined the turn, with the id it was sent with.
        const id = update._meta?.fx?.steering?.inputId;
        return { type: "user_message", text: update.content.text, ...(typeof id === "string" ? { id } : {}) };
      }
      if (update.sessionUpdate === "tool_call") {
        toolNames.set(update.toolCallId, update.name || update.toolName || update.title || "tool");
        if (started.has(update.toolCallId)) return null;
        started.add(update.toolCallId);
        return {
          type: "tool_start",
          id: update.toolCallId,
          name: toolNames.get(update.toolCallId),
          ...toolStartInput(update.rawInput),
        };
      }
      if (update.sessionUpdate === "tool_call_update" &&
        (update.status === "completed" || update.status === "failed")) {
        const content = update.content?.find((entry) => entry.content?.type === "text")?.content?.text;
        return {
          type: "tool_end",
          id: update.toolCallId,
          name: toolNames.get(update.toolCallId) || "tool",
          ...(content === undefined ? {} : { content }),
          isError: update.status === "failed",
        };
      }
      return null;
    };
    const result = rawTurn.result.then((value) => ({
      stopReason: value.stopReason,
      usage: normalizeTurnUsage(value.usage),
    }));
    void result.catch(() => {});
    return {
      id: rawTurn.id ?? null,
      cancel(cancelOptions) { rawTurn.cancel(cancelOptions); },
      steer(input, id) {
        try {
          if (id !== undefined && !validTurnId(id)) throw new TypeError(`steer id must be ${turnIdRule}`);
          return rawTurn.steer(normalizeSteeringInput(input), id);
        } catch (error) {
          return Promise.reject(error);
        }
      },
      withdraw(id) { return rawTurn.withdraw(id); },
      yield() { return rawTurn.yield(); },
      [engineInternals]: rawTurn[engineInternals],
      [Symbol.asyncIterator]() {
        const iterator = (async function* () {
          for (const call of answered) {
            yield { type: "tool_end", id: call.id, name: call.name, content: unfinishedToolOutput, isError: true };
          }
          for await (const update of rawTurn) {
            const event = eventFor(update);
            if (event) yield event;
          }
        })();
        return {
          next(value) { return iterator.next(value); },
          return(value) { rawTurn.cancel(); return iterator.return(value); },
          throw(error) { rawTurn.cancel(); return iterator.throw(error); },
          [Symbol.asyncIterator]() { return this; },
        };
      },
      result,
    };
  }

  // A turn the journal shows already ended, returned for a retried prompt.
  function endedTurn(id) {
    return {
      id,
      result: Promise.resolve({ stopReason: "end_turn", usage: {} }),
      cancel() {},
      steer() { return Promise.reject(new Error("no prompt is running")); },
      withdraw() { return Promise.resolve("already_placed"); },
      async *[Symbol.asyncIterator]() {},
    };
  }

  function normalizeTurnUsage(usage) {
    const result = {};
    if (Number.isSafeInteger(usage?.inputTokens)) result.inputTokens = usage.inputTokens;
    if (Number.isSafeInteger(usage?.outputTokens)) result.outputTokens = usage.outputTokens;
    if (Number.isSafeInteger(usage?.cacheReadTokens)) result.cacheReadTokens = usage.cacheReadTokens;
    if (Number.isSafeInteger(usage?.cacheWriteTokens)) result.cacheWriteTokens = usage.cacheWriteTokens;
    if (Number.isSafeInteger(usage?.reasoningTokens)) result.reasoningTokens = usage.reasoningTokens;
    return result;
  }

  // The input object rides the event when it fits the preview budget; larger
  // inputs become a bounded JSON prefix plus an explicit marker.
  function toolStartInput(rawInput) {
    if (rawInput === undefined || rawInput === null) return {};
    const serialized = JSON.stringify(rawInput);
    if (serialized === undefined) return {};
    const bytes = encoder.encode(serialized);
    if (bytes.length <= maxToolStartInputBytes) return { input: rawInput };
    return { inputTruncated: true, inputPreview: decoder.decode(utf8Prefix(bytes, maxToolStartInputBytes)) };
  }

  function startTurn(input, promptOptions) {
    const resizeImage = options.resizeImage;
    const resuming = promptOptions[resumeTurn] === true;
    const followUp = promptOptions[followUpInput] ?? null;
    const normalized = resuming ? [] : checkPromptInput(input, { resizeImage });
    const hasPixels = normalized.some((block) => block.type === "image" && block.data !== undefined);
    // Blob reads, resizeImage and storing images run before the prompt
    // frame is sent.
    const asyncImages = hasPixels && (resizeImage !== undefined || imageStore ||
      normalized.some((block) => block.type === "image" && block.source === "blob"));
    // Snapshot caller-owned bytes, which could change before an async send.
    const prompt = asyncImages
      ? normalized.map((block) => block.type === "image" && block.source === "bytes" ? { ...block, data: block.data.slice() } : block)
      : preparePromptImages(normalized);
    const signal = promptOptions.signal;
    if (signal !== undefined && (typeof signal?.addEventListener !== "function" || typeof signal?.removeEventListener !== "function")) throw new TypeError("prompt signal must be an AbortSignal");
    const yieldAt = promptOptions.yieldAt;
    if (yieldAt !== undefined && !(Number.isSafeInteger(yieldAt) && yieldAt > 0)) throw new TypeError("yieldAt must be a time in milliseconds since the epoch");
    const queue = [];
    const waiters = [];
    let queuedBytes = 0;
    let resumeOutput;
    let iteratorTaken = false;
    let terminalError;
    let reportedPressure = false;
    let discardedBytes = 0;
    let cancelImagePrep = null;
    let rejectImagePrep = null;
    let resolvePromptStart = null;
    const promptStarted = asyncImages ? new Promise((resolve) => { resolvePromptStart = resolve; }) : null;
    let pendingSteeringCount = 0;
    let pendingSteeringBytes = 0;
    // This turn's steers: whether each reached the core, or was withdrawn first.
    const seq = ++turnSeq;
    let calls = 0;
    const steers = new Map();
    const withdrawnSteer = (id) => Object.assign(new Error("steer was withdrawn"), { code: "FX_STEER_WITHDRAWN", id });
    // A steer settles once the core takes it, and with a journal once that is
    // stored; the turn's end hands back one it never took
    // (`tests/tla/sdk/DurableSteer.tla` HandBack).
    const handedBackSteer = () => new Error("the turn ended before it took the steer");
    const takenSteer = (id, local) => (
      local.withdrawn ? Promise.reject(withdrawnSteer(id))
        : local.taken ? Promise.resolve()
          : finished ? Promise.reject(handedBackSteer())
            : waitForInput(`taken:${id}`, seq)
    ).then(() => journal && waitForInput(`accepted:${id}`, seq));
    const forgetSteer = () => {
      if (finished && calls === 0) durableInputs.delete(seq);
    };
    // Keep this turn's stored inputs until the turn and its steer/withdraw
    // calls finish.
    const readsInputs = (call) => {
      calls++;
      return call.finally(() => {
        if (--calls === 0) forgetSteer();
      });
    };
    const startSteer = (id, text) => {
      if (finished || cancelled || activeTurn !== turn) {
        return Promise.reject(new Error("no prompt is running"));
      }
      if (closing) return Promise.reject(coreExitError ?? new Error("fx agent is closing"));
      // A steer id names one input of the turn, as the journal folds a turn's
      // inputs (`src/core/agent/runtime/journal.zig` input_accepted): open,
      // taken, or withdrawn, it is free again only in the next turn.
      if (steers.has(id)) return Promise.reject(new Error("Invalid or repeated input id"));
      const bytes = resolvePromptStart ? encoder.encode(text).length : 0;
      if (resolvePromptStart && (pendingSteeringCount >= maxSteeringMessages || bytes > maxSteeringQueueBytes - pendingSteeringBytes)) {
        return Promise.reject(new Error("steering queue is full"));
      }
      const local = { sent: false, withdrawn: false, taken: false };
      steers.set(id, local);
      // A steer refused before the core accepted it holds no id in the turn.
      const refused = (error) => {
        if (steers.get(id) === local) steers.delete(id);
        throw error;
      };
      const apply = () => {
        if (finished || cancelled || activeTurn !== turn) {
          return Promise.reject(new Error("no prompt is running"));
        }
        if (closing) return Promise.reject(coreExitError ?? new Error("fx agent is closing"));
        local.sent = true;
        let sent;
        try {
          sent = typeof runtime.steer === "function"
            ? Promise.resolve(runtime.steer(text, id))
            : request("libfx/steer", { sessionId, text, id });
        } catch (error) {
          sent = Promise.reject(error);
        }
        return readsInputs(sent.then(() => takenSteer(id, local), refused).then(
          () => ({ id }),
          (error) => (error?.code === "FX_STEER_WITHDRAWN" ? { id, withdrawn: true } : Promise.reject(error)),
        ));
      };
      if (!resolvePromptStart) return apply();
      pendingSteeringCount++;
      pendingSteeringBytes += bytes;
      return promptStarted.then((started) => {
        // Withdrawn during image preparation: it never reached the core.
        if (local.withdrawn) return { id, withdrawn: true };
        if (coreExitError && !cancelled) throw coreExitError;
        return started === true ? apply() : Promise.reject(started instanceof Error ? started : new Error("no prompt is running"));
      }).catch((error) => (local.sent ? Promise.reject(error) : refused(error)))
        .finally(() => { pendingSteeringCount--; pendingSteeringBytes -= bytes; });
    };
    const toolControllers = new Set();
    let finished = false;
    let cancelled = false;
    let yieldSent = null;
    // Asks the core about this turn's running prompt: with the runtime's own
    // `direct` call when it has one (WebAssembly), or else with `method`. It
    // asks once the prompt starts, and not at all when the prompt never starts
    // or the turn has ended.
    const askCore = (direct, method) => {
      const send = () => {
        if (finished || cancelled || activeTurn !== turn || closing) return undefined;
        if (typeof runtime[direct] === "function") {
          runtime[direct]();
          return undefined;
        }
        return request(method, { sessionId }).then(() => undefined);
      };
      return promptStarted && resolvePromptStart
        ? promptStarted.then((started) => (started === true ? send() : undefined))
        : Promise.resolve().then(send);
    };
    const turn = {
      seq,
      // The host's id: the one it gave, or for a resumed turn, the one the
      // turn started with.
      id: resuming ? openTurnId : promptOptions.turnId ?? null,
      push(update, size = encoder.encode(JSON.stringify(update)).length) {
        // The core names each steer it takes, also in a cancelled turn.
        const takenId = update?.sessionUpdate === "user_message_chunk" && update._meta?.fx?.steering?.inputId;
        const taken = steers.get(takenId);
        if (taken) {
          taken.taken = true;
          settleInput(`taken:${takenId}`, null, seq);
        }
        if (cancelled || finished) { discardedBytes += size; return; }
        if (size > maxCoreMessageBytes) throw new RangeError("core output message exceeds 64 MiB");
        if (queue.length && (queue.length >= maxUnreadEvents || size > maxUnreadEventBytes - queuedBytes)) {
          const capacity = new Promise((resolveCapacity) => { resumeOutput = resolveCapacity; });
          if (!reportedPressure) {
            reportedPressure = true;
            emit("output.backpressure", { bufferedBytes: queuedBytes, bufferedEvents: queue.length });
          }
          return capacity.then(() => turn.push(update, size));
        }
        const waiter = waiters.shift();
        if (waiter) waiter.resolve({ value: update, done: false });
        else { queue.push({ update, size }); queuedBytes += size; }
      },
      toolControllers,
      transportAttempts: 0,
      transportBytes: 0,
      lastTransportActivityAt: null,
      get cancelled() { return cancelled; },
      failImagePrep(error) {
        rejectImagePrep?.(error);
        rejectImagePrep = null;
        cancelImagePrep = null;
      },
      promptWritten() {
        resolvePromptStart?.(true);
        resolvePromptStart = null;
      },
      // Resolves `{ id }` once the turn takes the steer, `{ id, withdrawn:
      // true }` after `withdraw()`, and rejects when the turn ends first. The
      // promise carries `id` at once.
      steer(text, id = `in_${crypto.randomUUID()}`) {
        const steered = startSteer(id, text).then((value) => value ?? { id });
        steered.id = id;
        return steered;
      },
      // 'withdrawn' when the model never saw the steer, else 'already_placed'.
      withdraw(id) {
        const local = steers.get(id);
        if (!local || finished) return Promise.resolve("already_placed");
        if (!local.sent) {
          local.withdrawn = true;
          return Promise.resolve("withdrawn");
        }
        const withdrawn = () => {
          local.withdrawn = true;
          rejectInputWaiters([`${seq}:taken:${id}`], withdrawnSteer(id));
          return "withdrawn";
        };
        if (typeof runtime.withdrawSteering === "function") {
          return Promise.resolve(runtime.withdrawSteering(id) ? withdrawn() : "already_placed");
        }
        return readsInputs(request("libfx/withdraw", { sessionId, id }).then(async (response) => {
          if (response?.result !== "withdrawn") return "already_placed";
          if (journal) await waitForInput(`withdrawn:${id}`, seq);
          return withdrawn();
        }));
      },
      // Stops the turn at its next safe point: it ends "yielded", and resume()
      // or the next agent continues it. Resolves once the core has the request.
      yield() {
        if (!journal) throw new TypeError("a yield needs persistence to keep the turn in");
        yieldSent ??= askCore("requestYield", "libfx/yield");
        return yieldSent;
      },
      // For libfx's session worker: a steer that cannot join the turn, such
      // as one with images, ends the turn at its next safe point, at once
      // while the model streams a reply, so that steer can run next.
      [engineInternals]: {
        endForSteer() {
          return askCore("handOffSteering", "libfx/handoff").catch(() => {});
        },
      },
      cancel(cancelOptions = {}) {
        const reason = cancelOptions?.reason;
        if (reason !== undefined && reason !== "handoff") throw new TypeError('cancel() reason must be "handoff" when given');
        if (reason === "handoff" && !journal) throw new TypeError("a handoff needs persistence to keep the turn in");
        if (finished || cancelled) return;
        if (reason === "handoff") {
          handedOff = true;
          // The journal keeps queued follow-ups for the next agent.
          for (const entry of followUps.splice(0)) entry.rejectTurn?.(handedOffError());
        }
        cancelled = true;
        cancelImagePrep?.();
        cancelImagePrep = null;
        rejectImagePrep = null;
        resolvePromptStart?.(false);
        resolvePromptStart = null;
        runtime.closeSteering?.();
        resumeOutput?.();
        resumeOutput = null;
        let sent = false;
        try {
          if (!closing) { send({ jsonrpc: "2.0", method: "session/cancel", params: { sessionId } }); sent = true; }
        } finally {
          if (!sent) turn.cancelFailed = true;
          for (const controller of toolControllers) controller.abort();
          // The native core ends its side of the turn's open model request
          // itself, once it takes the cancel and marks the turn cancelling, so
          // the request's end ends the turn cancelled
          // (`tests/tla/sdk/CancelMark.tla` `CancelEnd`, planted bug
          // AbortFirst): the host aborts only its own fetch. The web core reads
          // no message while its request is open, so the host ends the request.
          if (sent && runtime.cancelHostFetch) runtime.cancelHostFetch();
          else runtime.abortHostEffects();
        }
      },
      [Symbol.asyncIterator]() {
        if (iteratorTaken) throw new Error("a turn has only one event consumer");
        iteratorTaken = true;
        return {
          next() {
            if (queue.length) {
              const { update, size } = queue.shift();
              queuedBytes -= size;
              resumeOutput?.();
              resumeOutput = null;
              return Promise.resolve({ value: update, done: false });
            }
            if (terminalError) return Promise.reject(terminalError);
            if (finished) return Promise.resolve({ done: true });
            return new Promise((resolve, reject) => waiters.push({ resolve, reject }));
          },
          return() { turn.cancel(); return Promise.resolve({ done: true }); },
        };
      },
    };
    if (signal?.aborted) {
      resolvePromptStart?.(false);
      resolvePromptStart = null;
      finished = true;
      turn.result = Promise.resolve({ stopReason: "cancelled" });
      return turn;
    }
    durableInputs.set(seq, new Map());
    activeTurn = turn;
    activeTurnJournalEnded = false;
    runtime.openSteering?.(resuming);
    const abort = () => turn.cancel();
    signal?.addEventListener("abort", abort, { once: true });
    const imagePrepCancelled = asyncImages ? new Promise((resolve, reject) => {
      cancelImagePrep = () => resolve(null);
      rejectImagePrep = reject;
    }) : null;
    let response;
    if (asyncImages) {
      const stopped = () => cancelled || closing;
      response = Promise.race([
        Promise.resolve()
          .then(() => materializePromptImages(prompt, stopped, resizeImage))
          .then((prepared) => prepared && imageStore ? storePromptImages(prepared, stopped) : prepared),
        imagePrepCancelled,
      ]).then((prepared) => {
        cancelImagePrep = null;
        rejectImagePrep = null;
        if (coreExitError && !cancelled) throw coreExitError;
        if (prepared === null || cancelled || closing) {
          resolvePromptStart?.(false);
          resolvePromptStart = null;
          return { stopReason: "cancelled" };
        }
        return sendPrompt(prepared, false, followUp, turn.id, [], yieldAt);
      });
    } else {
      try { response = sendPrompt(prompt, resuming, followUp, turn.id, promptOptions[rerunCallIds] ?? [], yieldAt, promptOptions[resumeOutputShown] === true, promptOptions[resumeAfterCutoff] === true, promptOptions[resumeCancelled] === true); } catch (error) { response = Promise.reject(error); }
    }
    // A turn that ended is skipped when a retried prompt names it; a
    // handed-off turn stays open for the next agent unless its end already
    // reached the journal before the handoff arrived.
    const noteTurnEnded = () => {
      if (handedOff && !activeTurnJournalEnded) return;
      if (turn.id) lastTurnId = turn.id;
      openTurnId = null;
    };
    // Appends after a turn's first progress are lazy, so the turn runs ahead
    // of them, but its result waits until every record it wrote is stored:
    // a turn counts as done only once its end is durable, and a failure
    // among those records fails the turn.
    turn.result = response
      .then(async (value) => {
        if (journal) await journalSettled().catch(() => {});
        if (journalFailure) throw reportJournalFailure();
        let saysCancelled = cancelled && !(handedOff && activeTurnJournalEnded);
        if (value.stopReason === "yielded" && cancelled && journal && !handedOff) {
          // The turn stopped at its yield before the core took the person's
          // cancel, so the journal keeps it open. End it as a cancelled resume
          // does, so its end is stored before the result says cancelled and
          // no later start continues it (`tests/tla/sdk/CancelMark.tla`
          // `SaidAfterMark`). A turn fx cannot end here, because the core
          // stopped or the resume failed, stays open, and the result says it
          // yielded, as for any yielded turn. The end asks the model nothing,
          // so the turn's usage stays that of its steps before the yield.
          let ended = false;
          if (!closing) {
            try {
              const end = await sendPrompt([], true, null, turn.id, [], undefined, true, false, true);
              ended = end.stopReason === "cancelled";
            } catch {}
            await journalSettled().catch(() => {});
            if (journalFailure) throw reportJournalFailure();
          }
          if (!ended) saysCancelled = false;
        }
        if (value.stopReason === "yielded" && !saysCancelled) {
          // The core keeps the turn open: `resume()` continues it here, or
          // a later agent continues it from the journal.
          resumable = true;
          openTurnId = turn.id;
          ambiguousCalls = [];
        } else {
          noteTurnEnded();
        }
        return { stopReason: saysCancelled ? "cancelled" : value.stopReason, usage: value.usage };
      })
      .catch(async (error) => {
        cancelImagePrep = null;
        rejectImagePrep = null;
        resolvePromptStart?.(error);
        resolvePromptStart = null;
        // A failed append is why the core stopped, including when the turn
        // was cancelled because of it; report the host's error.
        if (journalFailure) {
          terminalError = reportJournalFailure();
          throw terminalError;
        }
        const isCancelled = cancelled && error?.message === "Cancelled";
        if (isCancelled || error?.[coreAnswered] || error?.code === "crash_loop") {
          // A cancel or error the core answered says so only once the turn's
          // records are stored too, as an answered turn does
          // (`tests/tla/sdk/CancelMark.tla` `SaidAfterMark`).
          if (journal) await journalSettled().catch(() => {});
          if (journalFailure) {
            terminalError = reportJournalFailure();
            throw terminalError;
          }
          if (isCancelled || activeTurnJournalEnded) noteTurnEnded();
          if (isCancelled) return { stopReason: "cancelled" };
        }
        terminalError = error;
        throw terminalError;
      })
      .finally(() => {
        finished = true;
        resumeOutput?.();
        resumeOutput = null;
        try {
          signal?.removeEventListener("abort", abort);
        } catch {
          // The caller's signal keeps `abort`, which then cancels a finished
          // turn and so does nothing.
        }
        if (activeTurn === turn) activeTurn = null;
        // A steer the turn never took never reached the model: it goes back.
        for (const [id] of steers) {
          runtime.withdrawSteering?.(id);
          rejectInputWaiters([`${seq}:taken:${id}`], handedBackSteer());
        }
        forgetSteer();
        queueMicrotask(runNextFollowUp);
        queueMicrotask(() => { void maybeCheckpoint(); });
        runtime.closeSteering?.();
        toolControllers.clear();
        if (discardedBytes) emit("output.discarded", { reason: "cancelled", bytes: discardedBytes });
        for (const waiter of waiters.splice(0)) {
          if (terminalError) waiter.reject(terminalError);
          else waiter.resolve({ done: true });
        }
      });
    if (signal?.aborted) turn.cancel();
    void turn.result.catch(() => {});
    return turn;
  }
}

// The WebAssembly host shares these with the engine.
export {
  cancelResponseBody,
  decoder,
  encoder,
  maxPendingAttachments,
  maxSteeringMessageBytes,
  maxSteeringMessages,
  maxSteeringQueueBytes,
  strictDecoder,
  utf8Prefix,
};
