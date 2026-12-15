// Model replies a case scripts part by part, so each part reaches fx as its
// own delta: text cut at chosen points, tool calls, and holds that wait for
// the case.

export type Part =
  | { text: string }
  | { tool: { id: string; name: string; input: object } }
  | { hold: Promise<void> };

const encoder = new TextEncoder();

function event(value: object): Uint8Array {
  return encoder.encode(`data: ${JSON.stringify(value)}\n\n`);
}

/// One streamed reply. Text parts go out `paceMs` apart, so the pacer draws
/// each one in its own tick; a hold waits for its promise. The stream ends
/// with a finish: `tool-calls` when the reply holds a tool call.
export class Reply {
  started = false;
  cancelled = false;
  finished = false;
  private resolveStarted!: () => void;
  readonly whenStarted = new Promise<void>((resolve) => (this.resolveStarted = resolve));

  constructor(private readonly parts: Part[], private readonly paceMs = 80) {}

  response(): Response {
    const parts = this.parts;
    const paceMs = this.paceMs;
    const reply = this;
    const toolCalls = parts.some((part) => "tool" in part);
    let textIndex = 0;
    return new Response(
      new ReadableStream<Uint8Array>({
        async start(controller) {
          reply.started = true;
          reply.resolveStarted();
          try {
            for (const part of parts) {
              if (reply.cancelled) return;
              if ("hold" in part) {
                // A comment keeps the connection alive while the case holds it.
                controller.enqueue(encoder.encode(": held\n\n"));
                await part.hold;
              } else if ("text" in part) {
                if (textIndex++ > 0) await Bun.sleep(paceMs);
                controller.enqueue(event({ type: "text-delta", id: "answer_1", delta: part.text }));
              } else {
                controller.enqueue(event({ type: "tool-call", toolCallId: part.tool.id, toolName: part.tool.name, input: part.tool.input }));
              }
            }
            if (reply.cancelled) return;
            controller.enqueue(event({
              type: "finish",
              finishReason: toolCalls ? { unified: "tool-calls", raw: "tool-calls" } : { unified: "stop", raw: "stop" },
              usage: { inputTokens: { total: 3 }, outputTokens: { total: 5 } },
            }));
            controller.enqueue(encoder.encode("data: [DONE]\n\n"));
            reply.finished = true;
            controller.close();
          } catch {
            // fx closed the stream: the case reads `cancelled`.
            reply.cancelled = true;
          }
        },
        cancel() {
          reply.cancelled = true;
        },
      }),
      { headers: { "content-type": "text/event-stream" } },
    );
  }
}

/// A promise and the function that settles it.
export function gate(): { promise: Promise<void>; open: () => void } {
  let open!: () => void;
  const promise = new Promise<void>((resolve) => (open = resolve));
  return { promise, open };
}

/// `text` as text parts, cut before each index in `cuts`.
export function cutText(text: string, cuts: readonly number[]): Part[] {
  const points = [...new Set(cuts)].filter((cut) => cut > 0 && cut < text.length).sort((a, b) => a - b);
  const parts: Part[] = [];
  let from = 0;
  for (const cut of [...points, text.length]) {
    parts.push({ text: text.slice(from, cut) });
    from = cut;
  }
  return parts;
}

/// `text` as one text part per code point.
export function perCodePoint(text: string): Part[] {
  return [...text].map((char) => ({ text: char }));
}
