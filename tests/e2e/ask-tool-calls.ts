import { expect } from "bun:test";

// `fx ask --json` gives each tool call its `call_id`, `arguments`, times, and,
// when the call returned text, a `result`. Tests that pin the rest of a call
// compare it without these, after checking that each is there and well formed.

export const ISO_UTC_MS = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$/;

type ToolCall = Record<string, unknown>;

export function expectCallDetails(call: ToolCall): void {
  expect(typeof call.call_id).toBe("string");
  expect(call).toHaveProperty("arguments");
  expect(call.started_at).toMatch(ISO_UTC_MS);
  expect(call.ended_at).toMatch(ISO_UTC_MS);
  const startedMs = Date.parse(call.started_at as string);
  const endedMs = Date.parse(call.ended_at as string);
  expect(endedMs).toBeGreaterThanOrEqual(startedMs);
  expect(call.duration_ms).toBe(endedMs - startedMs);
  if (call.result !== undefined) {
    const result = call.result as ToolCall;
    expect(Object.keys(result)).toEqual(["text", "bytes", "truncated"]);
    expect(typeof result.text).toBe("string");
    expect(typeof result.bytes).toBe("number");
    expect(typeof result.truncated).toBe("boolean");
  }
}

/** Each call in `toolCalls`, checked with `expectCallDetails`, without those fields. */
export function withoutCallDetails(toolCalls: unknown): ToolCall[] {
  expect(Array.isArray(toolCalls)).toBe(true);
  return (toolCalls as ToolCall[]).map((call) => {
    expectCallDetails(call);
    const { call_id: _id, arguments: _arguments, started_at: _started, ended_at: _ended, duration_ms: _duration, result: _result, ...rest } = call;
    return rest;
  });
}

// fx's key rule (`text_utils.hasSecretKeyPart`): a word that holds one of
// these, with `_`, `-`, or no separator, names a secret.
const SECRET_WORD = /passwd|database[_-]?url|password|api[_-]?key|apikey|secret|token|private[_-]?key|access[_-]?key/i;

export const SECRET_CUT_MARKER = "…[cut before a secret-named field";

/** Whether `text` holds a word that fx's key rule names, so fx cuts it as free text. */
export function namesSecret(text: string): boolean {
  return SECRET_WORD.test(text);
}

/**
 * Checks free text as `fx ask --json` shows it: the lines of `expected`
 * before its first line with a secret-named word, then the cut marker with a
 * count of the bytes it hid. fx counts after its display mask, so the count
 * is not compared. Lines end at `\n`, `\r`, or their escapes.
 */
export function expectShownFreeText(actual: unknown, expected: string, label?: string): void {
  let kept = "";
  for (const line of expected.split(/(?<=\n|\r|\\n|\\r)/)) {
    if (SECRET_WORD.test(line)) {
      expect(typeof actual, label).toBe("string");
      expect((actual as string).startsWith(`${kept}${SECRET_CUT_MARKER}; `), label).toBe(true);
      expect(actual as string, label).toMatch(/; \d+ more bytes\]$/);
      return;
    }
    kept += line;
  }
  expect(actual, label).toBe(expected);
}
