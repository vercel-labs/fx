export const maxCoreMessageBytes = 64 * 1024 * 1024;

// One ordered writer per core; a pending handler holds admission of the next message.
export class CoreOutput {
  constructor(handler) {
    this.handler = handler;
    this.decoder = new TextDecoder("utf-8", { fatal: true });
    this.buffer = new Uint8Array(0);
    this.bytes = 0;
    this.closed = false;
  }

  write(chunk) {
    let offset = 0;
    const consume = () => {
      while (offset < chunk.length) {
        if (this.closed) throw new Error("core output is closed");
        const newline = chunk.indexOf(10, offset);
        const end = newline < 0 ? chunk.length : newline;
        const fragment = chunk.subarray(offset, end);
        const length = this.bytes + fragment.length;
        if (length + (newline < 0 ? 0 : 1) > maxCoreMessageBytes) throw new RangeError("core output message exceeds 64 MiB");
        let data = fragment;
        if (this.bytes || newline < 0) {
          if (length > this.buffer.length) {
            const next = new Uint8Array(Math.min(maxCoreMessageBytes, Math.max(length, this.buffer.length * 2, 4096)));
            next.set(this.buffer.subarray(0, this.bytes));
            this.buffer = next;
          }
          this.buffer.set(fragment, this.bytes);
          data = this.buffer.subarray(0, length);
        }
        this.bytes = length;
        offset = newline < 0 ? end : end + 1;
        if (newline < 0) return;
        const line = this.decoder.decode(data);
        const size = length + 1;
        this.bytes = 0;
        if (this.buffer.length > 1024 * 1024) this.buffer = new Uint8Array(0);
        if (line) {
          const pending = this.handler(JSON.parse(line), size);
          if (pending) return Promise.resolve(pending).then(consume);
        }
      }
    };
    return consume();
  }

  finish() {
    if (this.bytes) throw new Error("core output ended within a message");
  }

  close() {
    this.closed = true;
    this.buffer = new Uint8Array(0);
    this.bytes = 0;
  }
}

// Checks the observer given as `observe`, or as `hooks` (its deprecated name), and returns it
// normalized, or undefined when neither is given. Error texts name the option the caller used.
// Each property is read once, so an accessor can't show the checks one value and fx another.
export function normalizeObserve(options) {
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

export async function answerPermission(params, sessionId, turn, isCurrent, onPermission, emit, sendResult) {
  if (!isCurrent(turn) || typeof sessionId !== "string" || params?.sessionId !== sessionId) return;
  let snapshot = null;
  if (typeof onPermission === "function") {
    const toolCall = params?.toolCall;
    try {
      snapshot = {
        toolName: typeof toolCall?.name === "string" ? toolCall.name : "",
        input: toolCall?.rawInput === undefined ? undefined : structuredClone(toolCall.rawInput),
        sessionId,
        toolCallId: typeof toolCall?.toolCallId === "string" ? toolCall.toolCallId : "",
        options: ["allow_once", "deny"],
      };
    } catch {}
  }
  emit("permission.request", { request: params });
  if (!isCurrent(turn)) return;
  if (typeof onPermission !== "function") {
    emit("permission.resolve", { optionId: null });
    if (!isCurrent(turn)) return;
    sendResult?.({ outcome: { outcome: "cancelled" } });
    return "deny";
  }
  let decision = "deny";
  if (snapshot !== null) {
    const controller = new AbortController();
    turn.toolControllers.add(controller);
    let onAbort;
    const aborted = new Promise((resolve) => { onAbort = resolve; });
    controller.signal.addEventListener("abort", onAbort, { once: true });
    try {
      const pending = Promise.resolve().then(() =>
        controller.signal.aborted || !isCurrent(turn) ? undefined : onPermission(snapshot, { signal: controller.signal }));
      pending.catch(() => {});
      const raw = await Promise.race([pending, aborted]);
      if (!controller.signal.aborted && raw === "allow_once") decision = "allow_once";
    } catch {} finally {
      controller.signal.removeEventListener("abort", onAbort);
      turn.toolControllers.delete(controller);
    }
    if (controller.signal.aborted || !isCurrent(turn)) return;
  }
  emit("permission.resolve", { optionId: decision });
  if (!isCurrent(turn)) return;
  sendResult?.({ outcome: { outcome: "selected", optionId: decision === "allow_once" ? "allow_once" : "reject_once" } });
  return decision;
}

export function askPermission(answerer, isAborted, readText, pendingSet) {
  if (isAborted()) return -1;
  if (typeof answerer !== "function") return 0;
  let params;
  try { params = JSON.parse(readText()); } catch { return 0; }
  return new Promise((resolve) => {
    let done = false;
    const finish = (code) => {
      if (done) return;
      done = true;
      pendingSet.delete(entry);
      resolve(code);
    };
    const entry = { abort() { finish(-1); } };
    pendingSet.add(entry);
    Promise.resolve().then(() => (done || isAborted() ? undefined : answerer(params))).then(
      (decision) => finish(isAborted() || decision === undefined ? -1 : decision === "allow_once" ? 1 : 0),
      () => finish(0),
    );
  });
}
