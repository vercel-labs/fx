// Held SSE stream builders for verifying early tool-request reporting parity
// across all five gateway adapters before the provider's terminal event.
//
// Provider differences:
// - AI Gateway (`src/gateway/client.zig`): accepts both `tool-input-start` ->
//   `tool-input-delta`* -> `tool-input-end` -> `tool-call` and standalone
//   `tool-call` with no prior `tool-input-start`. Both emit `tool_started`
//   once per identifiable call (`toolCallId` + non-empty `toolName`) before
//   `finish`. Duplicate `tool-input-start` or duplicate provider-executed
//   `toolCallId` emits no second start.
// - OpenAI Chat Completions (`src/gateway/chat_completions_protocol.zig`): has
//   no separate start event; deltas arrive in `choices[0].delta.tool_calls[]`
//   keyed by `index`, either complete in one chunk or split across `name` and
//   `arguments` deltas. Emits `tool_started` once when `function.name` is an
//   unambiguous advertised tool name (no other advertised tool shares it as a
//   strict prefix), on an arguments-only follow-up delta for an ambiguous
//   exact advertised name, or at `finish_reason`, emits `tool_input_progress`
//   on later argument deltas, and reconciles rewritten or repeated IDs via
//   `provisional_id` at finish without colliding with late wire IDs.
// - OpenAI Responses (`src/gateway/responses_protocol.zig`): requires
//   `response.output_item.added` (`item.type = "function_call"`) before
//   `response.function_call_arguments.delta`, `.done`, or
//   `response.output_item.done` (an unmatched final item fails with
//   `ResponsesToolCallConflict`). Emits `tool_started` once on
//   `output_item.added` (including complete `arguments` when already present)
//   and `tool_input_progress` on deltas and first finalization.
// - Anthropic Messages (`src/gateway/anthropic_messages_protocol.zig`): opens
//   each call with `content_block_start` (`content_block.type = "tool_use"`),
//   carrying either empty `input: {}` followed by `input_json_delta` chunks or
//   a complete `input` object directly on `content_block_start`, then
//   `content_block_stop`. Emits `tool_started` once on `content_block_start`
//   (with complete `input` when present) and `tool_input_progress` on deltas.
// - Google Gemini Interactions (`src/gateway/gemini_interactions_protocol.zig`):
//   opens each call with `step.start` (`step.type = "function_call"`), carrying
//   either a complete `arguments` object on `step.start` or omitted/empty
//   `arguments` followed by `step.delta` (`delta.type = "arguments_delta"`),
//   then `step.stop`, and ends with `interaction.completed` (`requires_action`).
//   Emits `tool_started` once on `step.start` (with complete `arguments` when
//   present) and `tool_input_progress` on deltas.

export type ToolSpec = {
  id: string;
  name: string;
  args: Record<string, unknown>;
};

export type HeldToolStream = {
  response: Response;
  sendRaw(chunk: string): void;
  close(): void;
};

const encoder = new TextEncoder();

export function createHeldSseStream(): HeldToolStream {
  let controller: ReadableStreamDefaultController<Uint8Array> | null = null;
  let closed = false;
  const queued: string[] = [];

  const response = new Response(
    new ReadableStream<Uint8Array>({
      start(ctrl) {
        controller = ctrl;
        for (const chunk of queued) {
          ctrl.enqueue(encoder.encode(chunk));
        }
        queued.length = 0;
        if (closed) {
          ctrl.close();
        }
      },
      cancel() {
        closed = true;
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );

  return {
    response,
    sendRaw(chunk: string) {
      if (closed) return;
      if (controller) {
        controller.enqueue(encoder.encode(chunk));
      } else {
        queued.push(chunk);
      }
    },
    close() {
      if (closed) return;
      closed = true;
      try {
        controller?.close();
      } catch {
        // Stream already cancelled or closed by the client.
      }
    },
  };
}

export function sseData(payload: unknown): string {
  return `data: ${typeof payload === "string" ? payload : JSON.stringify(payload)}\n\n`;
}

export function sseEvent(event: string, payload: unknown): string {
  return `event: ${event}\ndata: ${JSON.stringify(payload)}\n\n`;
}

/** AI Gateway: standalone `tool-call` without `tool-input-start`. */
export function gatewayStandaloneCall(call: ToolSpec): string {
  return sseData({
    type: "tool-call",
    toolCallId: call.id,
    toolName: call.name,
    input: call.args,
  });
}

/** AI Gateway: `tool-input-start` -> split `tool-input-delta` -> `tool-input-end` -> `tool-call`. */
export function gatewayStreamedCall(call: ToolSpec, duplicateStart = false): string {
  const json = JSON.stringify(call.args);
  const mid = Math.max(1, Math.floor(json.length / 2));
  const events: unknown[] = [
    { type: "tool-input-start", id: call.id, toolName: call.name },
  ];
  if (duplicateStart) {
    events.push({ type: "tool-input-start", id: call.id, toolName: call.name });
  }
  events.push(
    { type: "tool-input-delta", id: call.id, delta: json.slice(0, mid) },
    { type: "tool-input-delta", id: call.id, delta: json.slice(mid) },
    { type: "tool-input-end", id: call.id },
    { type: "tool-call", toolCallId: call.id, toolName: call.name, input: call.args },
  );
  return events.map(sseData).join("");
}

export function gatewayFinishToolCalls(): string {
  return sseData({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
}

/** Chat Completions: one complete call delta, or split start + argument deltas. */
export function chatCompletionsCall(model: string, index: number, call: ToolSpec, split: boolean): string {
  const json = JSON.stringify(call.args);
  if (!split) {
    return sseData({
      id: "chat-held",
      model,
      choices: [{
        index: 0,
        delta: {
          tool_calls: [{ index, id: call.id, type: "function", function: { name: call.name, arguments: json } }],
        },
        finish_reason: null,
      }],
    });
  }
  const mid = Math.max(1, Math.floor(json.length / 2));
  return [
    {
      id: "chat-held",
      model,
      choices: [{
        index: 0,
        delta: {
          tool_calls: [{ index, id: call.id, type: "function", function: { name: call.name, arguments: "" } }],
        },
        finish_reason: null,
      }],
    },
    {
      id: "chat-held",
      model,
      choices: [{
        index: 0,
        delta: { tool_calls: [{ index, function: { arguments: json.slice(0, mid) } }] },
        finish_reason: null,
      }],
    },
    {
      id: "chat-held",
      model,
      choices: [{
        index: 0,
        delta: { tool_calls: [{ index, function: { arguments: json.slice(mid) } }] },
        finish_reason: null,
      }],
    },
  ].map(sseData).join("");
}

export function chatCompletionsFinishToolCalls(model: string): string {
  return sseData({
    id: "chat-held",
    model,
    choices: [{ index: 0, delta: {}, finish_reason: "tool_calls" }],
  }) + sseData("[DONE]");
}

/** Chat Completions: splits both `function.name` and `function.arguments` across two deltas. */
export function chatCompletionsSplitNameCallParts(
  model: string,
  index: number,
  call: ToolSpec,
  namePrefixLen: number,
): [string, string] {
  const json = JSON.stringify(call.args);
  const mid = Math.max(1, Math.floor(json.length / 2));
  const first = sseData({
    id: "chat-held",
    model,
    choices: [{
      index: 0,
      delta: {
        tool_calls: [{
          index,
          id: call.id,
          type: "function",
          function: { name: call.name.slice(0, namePrefixLen), arguments: json.slice(0, mid) },
        }],
      },
      finish_reason: null,
    }],
  });
  const second = sseData({
    id: "chat-held",
    model,
    choices: [{
      index: 0,
      delta: {
        tool_calls: [{
          index,
          function: { name: call.name.slice(namePrefixLen), arguments: json.slice(mid) },
        }],
      },
      finish_reason: null,
    }],
  });
  return [first, second];
}

/** Responses API: opening events, then per-item function_call (complete-on-add or streamed), then response.completed. */
export function responsesOpening(model: string): string {
  const resp = {
    id: "resp-held",
    object: "response",
    created_at: 1794248476,
    completed_at: null,
    status: "in_progress",
    error: null,
    incomplete_details: null,
    model,
    output: [],
    usage: null,
  };
  return sseEvent("response.created", { type: "response.created", response: resp }) +
    sseEvent("response.in_progress", { type: "response.in_progress", response: resp });
}

export function responsesCall(outputIndex: number, call: ToolSpec, split: boolean): string {
  const itemId = `fc-${outputIndex}`;
  const json = JSON.stringify(call.args);
  const doneItem = {
    id: itemId,
    type: "function_call",
    status: "completed",
    call_id: call.id,
    name: call.name,
    arguments: json,
  };
  if (!split) {
    return sseEvent("response.output_item.added", {
      type: "response.output_item.added",
      output_index: outputIndex,
      item: { ...doneItem, status: "in_progress" },
    }) +
      // Duplicate output_item.added for the same output_index must not add a second call.
      sseEvent("response.output_item.added", {
        type: "response.output_item.added",
        output_index: outputIndex,
        item: { ...doneItem, status: "in_progress" },
      }) +
      sseEvent("response.output_item.done", {
        type: "response.output_item.done",
        output_index: outputIndex,
        item: doneItem,
      });
  }
  const mid = Math.max(1, Math.floor(json.length / 2));
  return sseEvent("response.output_item.added", {
    type: "response.output_item.added",
    output_index: outputIndex,
    item: { ...doneItem, status: "in_progress", arguments: "" },
  }) +
    sseEvent("response.function_call_arguments.delta", {
      type: "response.function_call_arguments.delta",
      item_id: itemId,
      output_index: outputIndex,
      delta: json.slice(0, mid),
    }) +
    sseEvent("response.function_call_arguments.delta", {
      type: "response.function_call_arguments.delta",
      item_id: itemId,
      output_index: outputIndex,
      delta: json.slice(mid),
    }) +
    sseEvent("response.function_call_arguments.done", {
      type: "response.function_call_arguments.done",
      item_id: itemId,
      output_index: outputIndex,
      arguments: json,
    }) +
    sseEvent("response.output_item.done", {
      type: "response.output_item.done",
      output_index: outputIndex,
      item: doneItem,
    });
}

export function responsesFinishToolCalls(model: string, calls: ToolSpec[]): string {
  const output = calls.map((call, index) => ({
    id: `fc-${index}`,
    type: "function_call",
    status: "completed",
    call_id: call.id,
    name: call.name,
    arguments: JSON.stringify(call.args),
  }));
  return sseEvent("response.completed", {
    type: "response.completed",
    response: {
      id: "resp-held",
      object: "response",
      created_at: 1794248476,
      completed_at: 1794248476,
      status: "completed",
      error: null,
      incomplete_details: null,
      model,
      output,
      usage: { input_tokens: 12, output_tokens: 6, total_tokens: 18 },
    },
  });
}

/** Anthropic Messages: message_start, then per-block tool_use (complete-on-start or streamed), then message_delta + message_stop. */
export function anthropicOpening(model: string): string {
  return sseEvent("message_start", {
    type: "message_start",
    message: {
      id: "msg-held",
      type: "message",
      role: "assistant",
      model,
      content: [],
      usage: { input_tokens: 12, output_tokens: 0 },
    },
  });
}

export function anthropicCall(index: number, call: ToolSpec, split: boolean): string {
  if (!split) {
    return sseEvent("content_block_start", {
      type: "content_block_start",
      index,
      content_block: { type: "tool_use", id: call.id, name: call.name, input: call.args },
    }) + sseEvent("content_block_stop", { type: "content_block_stop", index });
  }
  const json = JSON.stringify(call.args);
  const mid = Math.max(1, Math.floor(json.length / 2));
  return sseEvent("content_block_start", {
    type: "content_block_start",
    index,
    content_block: { type: "tool_use", id: call.id, name: call.name, input: {} },
  }) +
    sseEvent("content_block_delta", {
      type: "content_block_delta",
      index,
      delta: { type: "input_json_delta", partial_json: json.slice(0, mid) },
    }) +
    sseEvent("content_block_delta", {
      type: "content_block_delta",
      index,
      delta: { type: "input_json_delta", partial_json: json.slice(mid) },
    }) +
    sseEvent("content_block_stop", { type: "content_block_stop", index });
}

export function anthropicFinishToolCalls(): string {
  return sseEvent("message_delta", {
    type: "message_delta",
    delta: { stop_reason: "tool_use" },
    usage: { input_tokens: 12, output_tokens: 6 },
  }) + sseEvent("message_stop", { type: "message_stop" });
}

/** Gemini Interactions: interaction.created, then per-step function_call (complete-on-start or streamed), then interaction.completed. */
export function geminiOpening(model: string): string {
  return sseData({
    event_type: "interaction.created",
    interaction: { id: "int-held", status: "in_progress", object: "interaction", model },
  });
}

export function geminiCall(index: number, call: ToolSpec, split: boolean): string {
  if (!split) {
    return sseData({
      event_type: "step.start",
      index,
      step: { type: "function_call", id: call.id, name: call.name, arguments: call.args },
    }) + sseData({ event_type: "step.stop", index });
  }
  const json = JSON.stringify(call.args);
  const mid = Math.max(1, Math.floor(json.length / 2));
  return sseData({
    event_type: "step.start",
    index,
    step: { type: "function_call", id: call.id, name: call.name },
  }) +
    sseData({
      event_type: "step.delta",
      index,
      delta: { type: "arguments_delta", arguments: json.slice(0, mid) },
    }) +
    sseData({
      event_type: "step.delta",
      index,
      delta: { type: "arguments_delta", arguments: json.slice(mid) },
    }) +
    sseData({ event_type: "step.stop", index });
}

export function geminiFinishToolCalls(): string {
  return sseData({
    event_type: "interaction.completed",
    interaction: {
      id: "int-held",
      status: "requires_action",
      usage: { total_input_tokens: 12, total_output_tokens: 6, total_tokens: 18 },
    },
  }) + sseData("[DONE]");
}

export function geminiFinalText(model: string, text: string): Response {
  const wire = [
    { event_type: "interaction.created", interaction: { id: "int-done", status: "in_progress", object: "interaction", model } },
    { event_type: "step.start", index: 0, step: { type: "model_output" } },
    { event_type: "step.delta", index: 0, delta: { type: "text", text } },
    { event_type: "step.stop", index: 0 },
    {
      event_type: "interaction.completed",
      interaction: {
        id: "int-done",
        status: "completed",
        usage: { total_input_tokens: 12, total_output_tokens: 4, total_tokens: 16 },
      },
    },
    "[DONE]",
  ].map(sseData).join("");
  return new Response(wire, { headers: { "content-type": "text/event-stream" } });
}
