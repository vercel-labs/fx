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
