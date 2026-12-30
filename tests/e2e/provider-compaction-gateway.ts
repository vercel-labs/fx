// A fake AI Gateway that checks preserved reasoning the way Claude 4.6+ and
// OpenAI GPT-6+ do, for provider-compaction.test.ts and the TLA+ driver in
// tests/tla/drivers/compaction/.
//
// Every reply's reasoning is signed with a SIG_<label> value and bound to the
// request that produced it. A later request that sends that reasoning after
// anything else, with the provider's own blocks read as the conversation they
// stand for, is an edit: the fake answers it with the provider's 400. The
// compaction request (providerOptions.anthropic.compaction or
// openai.compactionTrigger) is answered with frames recorded from AI Gateway
// (fixtures/provider-compaction/, AI SDK streamText, test billing lane), each
// with its own block key, or with the failure the caller asks for. A model
// outside those two families gets unsigned reasoning and no check, as a
// provider without preserved reasoning answers.
import { readFileSync } from "node:fs";
import { join } from "node:path";
import type { FakeGatewayModel } from "./tmux-helpers";

const { fakeGatewayFinalText, fakeGatewaySse, startDynamicFakeGateway } = await import("./tmux-helpers");

const FIXTURES = join(import.meta.dir, "fixtures/provider-compaction");
const SIGNATURE = /SIG_[A-Za-z0-9_]+/g;
const CACHE_MARKERS = new Set(["cacheControl", "promptCacheBreakpoint"]);

export type Message = { role: string; content: unknown; providerOptions?: unknown };
export type Body = { prompt: Message[]; tools?: unknown[]; toolChoice?: { type?: string }; providerOptions?: Record<string, any> };

export type FamilyName = "anthropic" | "openai";

export type Family = {
  name: FamilyName;
  model: string;
  signed: (signature: string) => Record<string, unknown>;
  /** The block key of a part fx sends back, or null for any other part. */
  blockKey: (part: any) => string | null;
  /** A recorded compaction reply whose block carries `key`. */
  compactionReply: (key: string, content?: string) => string;
};

function frames(sse: string): any[] {
  return sse.split("\n").filter((line) => line.startsWith("data: {")).map((line) => JSON.parse(line.slice(6)));
}

const anthropicSse = readFileSync(join(FIXTURES, "anthropic-compaction.sse"), "utf8");
const openaiSse = readFileSync(join(FIXTURES, "openai-compaction.sse"), "utf8");
const anthropicSignature: string = frames(anthropicSse).find((frame) => frame.type === "text-start")!.providerMetadata.anthropic.signature;
const anthropicText: string = frames(anthropicSse).find((frame) => frame.type === "text-delta")!.delta;
const openaiBlock = frames(openaiSse).find((frame) => frame.kind === "openai.compaction")!.providerMetadata.openai;

export const FAMILIES: Record<FamilyName, Family> = {
  anthropic: {
    name: "anthropic",
    model: "anthropic/claude-fable-5.2",
    signed: (signature) => ({ anthropic: { signature } }),
    blockKey: (part) => (part?.type === "text" && part?.providerOptions?.anthropic?.type === "compaction" ? part.providerOptions.anthropic.signature ?? null : null),
    compactionReply: (key, content) => {
      const signed = anthropicSse.split(anthropicSignature).join(key);
      return content === undefined ? signed : signed.split(JSON.stringify(anthropicText)).join(JSON.stringify(content));
    },
  },
  openai: {
    name: "openai",
    model: "openai/gpt-6.1-sol",
    signed: (signature) => ({ openai: { reasoningEncryptedContent: signature } }),
    blockKey: (part) => (part?.type === "custom" && part?.kind === "openai.compaction" ? part.providerOptions?.openai?.itemId ?? null : null),
    compactionReply: (key, content) => openaiSse.split(openaiBlock.itemId).join(key).split(JSON.stringify(openaiBlock.encryptedContent)).join(JSON.stringify(content ?? `sealed-${key}`)),
  },
};

export function familyOf(model: string): Family {
  return model.startsWith("openai/") ? FAMILIES.openai : FAMILIES.anthropic;
}

/** Whether the model binds its reasoning to what came before it. */
export function bindsReasoning(model: string): boolean {
  return model.startsWith("anthropic/") || model.startsWith("openai/");
}

export function withoutCacheMarkers(value: unknown): unknown {
  if (Array.isArray(value)) return value.map(withoutCacheMarkers);
  if (value && typeof value === "object") {
    const out: Record<string, unknown> = {};
    for (const [key, inner] of Object.entries(value as Record<string, unknown>)) {
      if (CACHE_MARKERS.has(key)) continue;
      const next = withoutCacheMarkers(inner);
      if (next && typeof next === "object" && !Array.isArray(next) && Object.keys(next).length === 0) continue;
      out[key] = next;
    }
    return out;
  }
  return value;
}

export function leadingSystem(prompt: Message[]): number {
  let index = 0;
  while (index < prompt.length && prompt[index]!.role === "system") index += 1;
  return index;
}

/** A system message that carries only a GPT-6 effort update. */
export function isEffortUpdate(message: Message): boolean {
  return message.role === "system" && (message.providerOptions as any)?.openai?.reasoningEffortUpdate !== undefined;
}

export function isCompactionRequest(body: Body): boolean {
  return body.providerOptions?.anthropic?.compaction !== undefined || body.providerOptions?.openai?.compactionTrigger === true;
}

/** fx's own summary: its notes request, after the conversation or alone. */
export function isFxSummaryRequest(body: Body): boolean {
  return JSON.stringify(body.prompt).includes("You write compaction notes");
}

export function lastUserText(body: Body): string {
  const user = [...body.prompt].reverse().find((message: Message) => message.role === "user");
  return JSON.stringify(user?.content ?? "");
}

/** The signatures one message carries. */
export function signaturesOf(message: Message): string[] {
  return JSON.stringify(message.content).match(SIGNATURE) ?? [];
}

/** The block key one message carries, for any family. */
export function blockKeyOf(message: Message): string | null {
  if (message.role !== "assistant" || !Array.isArray(message.content)) return null;
  for (const part of message.content as unknown[]) {
    const key = FAMILIES.anthropic.blockKey(part) ?? FAMILIES.openai.blockKey(part);
    if (key !== null) return key;
  }
  return null;
}

function usage(body: string) {
  return { inputTokens: { total: Math.ceil(body.length / 4) }, outputTokens: { total: 5 } };
}

function signedReasoning(family: Family | null, label: string, text: string): object[] {
  const id = `reasoning_${label}`;
  return [
    { type: "reasoning-start", id },
    { type: "reasoning-delta", id, delta: text },
    family ? { type: "reasoning-end", id, providerMetadata: family.signed(`SIG_${label}`) } : { type: "reasoning-end", id },
  ];
}

/** A reply: a shell call that echoes, or the turn's final answer. `hold`
 * never answers; `overflow` refuses the request for its size; `refused`
 * refuses it with a 400 that fx does not send again; `forbidden` refuses it
 * with a 403, which fx neither sends again nor drops a block for; `length`
 * spends its output limit reasoning, with nothing to run or show, and reports
 * `inputTokens` as the request's size. */
export type StepReply = { kind: "tool"; text?: string } | { kind: "read"; path: string } | { kind: "final"; text: string } | { kind: "hold" } | { kind: "overflow" } | { kind: "refused" } | { kind: "forbidden" } | { kind: "refuses_updates" } | { kind: "length"; inputTokens: number };

/** The 400 the AI Gateway returns when the model's own provider fails and
 * a fallback that takes no effort update messages refuses the request. */
function updateRefusal(model: string): Response {
  const message = "Configuration updates are only supported by GPT-6 and later models";
  const type = "AI_UnsupportedFunctionalityError";
  return Response.json({
    error: { message, type, param: { error: message, statusCode: 400, name: type, message, functionality: "Message-level reasoningEffortUpdate", type } },
    providerMetadata: { gateway: { routing: { originalModelId: model, resolvedProvider: "openai", fallbacksAvailable: ["bedrock"] } } },
  }, { status: 400 });
}

/** The 400 AI Gateway returned live for an OpenAI compaction request whose
 * output limit was 8,192 tokens. */
function openaiCompactionOutputRefusal(model: string): Response {
  const message = "'compaction_trigger' requires 'max_output_tokens' to be at least 20000 when specified.";
  const type = "AI_APICallError";
  return Response.json({
    error: { message, type, param: { error: message, statusCode: 400, name: type, message, isRetryable: false, type } },
    providerMetadata: { gateway: { routing: { originalModelId: model, resolvedProvider: "openai", fallbacksAvailable: ["bedrock"] } } },
  }, { status: 400 });
}

/** How the provider answers a compaction request. `hold` never answers. */
/** The 400 a provider returns for a request longer than its context window. */
function contextOverflow(): Response {
  return Response.json({ error: { type: "invalid_request_error", code: "context_length_exceeded", message: "The request exceeds the context window." } }, { status: 400 });
}

export type CompactionReply =
  | { kind: "block"; content?: string }
  | { kind: "status"; status: number }
  | { kind: "no_block" }
  | { kind: "answer" }
  | { kind: "empty" }
  | { kind: "cut" }
  | { kind: "oversized" }
  /** The 400 the AI Gateway returns when a fallback that takes no effort
   * update messages answers in place of the model's own provider. */
  | { kind: "refuses_updates" }
  /** The provider refuses the compaction request as longer than its context window. */
  | { kind: "overflow" }
  /** A whole block the other family writes, which this model cannot read. */
  | { kind: "other_family" }
  /** An OpenAI block with its item ID and no sealed content, or empty content. */
  | { kind: "no_sealed_content" }
  | { kind: "empty_sealed_content" }
  /** An Anthropic block whose signed text is only blanks. */
  | { kind: "blank_text" }
  | { kind: "hold" };

export type Observed = {
  index: number;
  model: string;
  kind: "agent" | "compaction" | "fx_summary";
  body: Body;
  /** For a compaction answered with a block, its key. */
  block?: string;
  /** For a request refused for the block it carries, that block's key. */
  refused?: string;
  /** For a request served without the block it carries, that block's key. */
  dropped?: string;
  /** Signatures the reply carried. */
  signatures: string[];
};

export type ProviderGatewayOptions = {
  models: FakeGatewayModel[];
  /** The model fx asks for when a request carries no model header. */
  defaultModel: string;
  step: (request: Observed) => StepReply;
  compaction: (request: Observed) => CompactionReply;
  /** Called when a held compaction or step request arrives. */
  onHold?: (request: Observed) => void;
  /** Whether this request's signatures and blocks are checked; always when
   * unset. A test that makes a log as an older fx saved it turns the checks
   * off while it does: replies are still signed and recorded. */
  checksSignatures?: () => boolean;
  /** Whether a request that carries the block with this key is now served
   * by a provider that cannot read it, as when AI Gateway falls back from
   * Anthropic to Bedrock for a model whose on-demand compaction Bedrock does
   * not offer. Such a request gets `unreadableBlockRefusal(family)`. */
  refusesBlock?: (key: string) => boolean;
  /** Whether a request that carries the block with this key is now served
   * by a provider that removes it and answers anyway, as AI Gateway's
   * Bedrock fallback does with an `openai.compaction` part. Such a request
   * gets `removedBlockWarning(family)` in its `stream-start`, then a reply
   * written without the block, `REPLY WITHOUT ITS BLOCK`. */
  dropsBlock?: (key: string) => boolean;
};

/** The warning the AI SDK's Bedrock provider gives when it removes a custom
 * part it cannot send (vercel/ai#26605), which AI Gateway passes on in the
 * stream's `stream-start` event. */
export function removedBlockWarning(family: FamilyName): object {
  const kind = `${family}.compaction`;
  return {
    type: "unsupported",
    feature: `custom content part '${kind}'`,
    details: `Amazon Bedrock cannot replay custom content of kind '${kind}'. It was removed from the assistant message.`,
  };
}

/** The 400 a provider without on-demand compaction returns for a request
 * that carries a compaction block: Anthropic's validation error that
 * `compaction` is not an expected content block type
 * (platform.claude.com compaction-on-demand, "When no summary comes back",
 * December 2026), wrapped as AI Gateway wraps a provider's error. */
export function unreadableBlockRefusal(family: FamilyName): Response {
  const message = family === "anthropic"
    ? "messages.0.content.0: Input tag 'compaction' found using 'type' does not match any of the expected tags: 'text', 'image', 'document', 'thinking', 'redacted_thinking', 'tool_use', 'tool_result'"
    : "Invalid value: 'compaction'. Supported values are: 'message', 'reasoning', 'function_call', 'function_call_output'.";
  const type = "AI_APICallError";
  return Response.json({ error: { message, type, param: { error: message, statusCode: 400, name: type, message, isRetryable: false, type } } }, { status: 400 });
}

export function startProviderGateway(options: ProviderGatewayOptions) {
  const origins = new Map<string, { family: FamilyName; prompt: unknown[]; tools: unknown }>();
  const blocks = new Map<string, { family: FamilyName; covers: unknown[] }>();
  const edits: string[] = [];
  const observed: Observed[] = [];
  const counts = { provider: 0, fx: 0, blocks: 0 };
  let gateway: ReturnType<typeof startDynamicFakeGateway>;

  // What a reply's reasoning is bound to: the prompt before it, with each
  // block read as what it covers. An effort update message binds nothing:
  // GPT-6 kept an earlier turn's reasoning usable with the update before it
  // removed (measured live, round 12, seq 294-299). Every other message binds.
  const canonical = (family: Family, prompt: Message[]): unknown[] => {
    const out: unknown[] = [];
    for (const message of prompt) {
      if (isEffortUpdate(message)) continue;
      const key = blockKeyOf(message);
      if (key !== null && blocks.get(key)?.family === family.name) out.push(...blocks.get(key)!.covers);
      else out.push(withoutCacheMarkers(message));
    }
    return out;
  };

  const reject = (message: string) => new Response(JSON.stringify({ error: { type: "invalid_request_error", message } }), { status: 400, headers: { "content-type": "application/json" } });

  gateway = startDynamicFakeGateway(async (raw: string) => {
    const body = JSON.parse(raw) as Body;
    const model = gateway.requests.at(-1)?.headers.get("ai-language-model-id") ?? options.defaultModel;
    const family = familyOf(model);
    const binds = bindsReasoning(model);
    const kind: Observed["kind"] = isCompactionRequest(body) ? "compaction" : isFxSummaryRequest(body) ? "fx_summary" : "agent";
    const request: Observed = { index: observed.length, model, kind, body, signatures: [] };
    observed.push(request);
    for (const message of body.prompt) {
      const key = blockKeyOf(message);
      if (key !== null && options.refusesBlock?.(key)) {
        request.refused = key;
        return unreadableBlockRefusal(family.name);
      }
      if (key !== null && options.dropsBlock?.(key)) {
        request.dropped = key;
        return fakeGatewaySse([
          { type: "stream-start", warnings: [removedBlockWarning(family.name)] },
          { type: "text-delta", id: `dropped_${request.index}`, delta: "REPLY WITHOUT ITS BLOCK" },
          { type: "finish", finishReason: { unified: "stop", raw: "end_turn" }, usage: usage(raw) },
        ]);
      }
    }
    for (const [index, message] of binds && (options.checksSignatures?.() ?? true) ? body.prompt.entries() : []) {
      const key = blockKeyOf(message);
      if (key !== null && blocks.get(key)?.family !== family.name) {
        edits.push(`request ${request.index}: block ${key} sent to ${model} at prompt.${index}`);
        return reject(`messages.${index}: a compaction block this model did not write.`);
      }
      if (message.role !== "assistant") continue;
      for (const signature of signaturesOf(message)) {
        const origin = origins.get(signature);
        if (!origin) continue;
        if (origin.family !== family.name) {
          edits.push(`request ${request.index}: ${signature} from ${origin.family} sent to ${model} at prompt.${index}`);
          continue;
        }
        const before = canonical(family, body.prompt.slice(0, index));
        if (Bun.deepEquals(before, origin.prompt, true) && Bun.deepEquals(withoutCacheMarkers(body.tools ?? []), origin.tools, true)) continue;
        edits.push(`request ${request.index}: ${signature} at prompt.${index}`);
        return reject(`messages.${index}: Invalid \`signature\` in \`thinking\` block.`);
      }
    }
    if (kind === "compaction") {
      counts.provider += 1;
      // OpenAI refuses an on-demand compaction whose output limit is below
      // 20,000 tokens (recorded live through AI Gateway, December 2026).
      const outputLimit = (body as { maxOutputTokens?: number }).maxOutputTokens;
      if (family.name === "openai" && outputLimit !== undefined && outputLimit < 20_000) {
        edits.push(`request ${request.index}: compaction with maxOutputTokens ${outputLimit}`);
        return openaiCompactionOutputRefusal(model);
      }
      const answer = options.compaction(request);
      switch (answer.kind) {
        case "block": {
          counts.blocks += 1;
          const key = `BLK_${counts.blocks}_${family.name}`;
          // The block stands for the conversation it summarized, after the
          // instructions that stay in front of it.
          blocks.set(key, { family: family.name, covers: canonical(family, body.prompt).slice(leadingSystem(body.prompt)) });
          request.block = key;
          return new Response(family.compactionReply(key, answer.content), { headers: { "content-type": "text/event-stream" } });
        }
        case "status":
          return new Response(JSON.stringify({ error: { type: "overloaded_error", message: "Overloaded" } }), { status: answer.status, headers: { "content-type": "application/json" } });
        case "refuses_updates":
          return updateRefusal(model);
        case "overflow":
          return contextOverflow();
        case "no_block":
          return fakeGatewaySse([{ type: "text-delta", id: "t", delta: "I cannot summarize this." }, { type: "finish", finishReason: { unified: "stop", raw: "end_turn" }, usage: usage(raw) }]);
        case "answer":
          // The model answered the conversation, with its signed reasoning,
          // instead of compacting it.
          return fakeGatewaySse([
            ...signedReasoning(family, `answer${request.index}`, "Answer the question."),
            { type: "text-delta", id: "t", delta: "Here is my answer." },
            { type: "finish", finishReason: { unified: "stop", raw: "end_turn" }, usage: usage(raw) },
          ]);
        case "empty":
          return fakeGatewaySse([{ type: "finish", finishReason: { unified: "stop", raw: "end_turn" }, usage: usage(raw) }]);
        case "cut":
          return new Response(family.compactionReply("BLK_cut").split("\n").filter((line) => !line.includes("\"finish\"")).join("\n").replace(/data: \[DONE\]\n*/g, ""), { headers: { "content-type": "text/event-stream" } });
        case "oversized": {
          const huge = "x".repeat(4 * 1024 * 1024 + 16);
          return fakeGatewaySse([
            { type: "custom", kind: "openai.compaction", providerMetadata: { openai: { type: "compaction", itemId: "BLK_huge", encryptedContent: huge } } },
            { type: "text-start", id: "0", providerMetadata: { anthropic: { type: "compaction", signature: "BLK_huge" } } },
            { type: "text-delta", id: "0", delta: huge },
            { type: "text-end", id: "0" },
            { type: "finish", finishReason: family.name === "anthropic" ? { unified: "other", raw: "compaction" } : { unified: "stop" }, usage: usage(raw) },
          ]);
        }
        // The malformed blocks below are never registered: a later request
        // that sends one is refused, as a provider refuses a block it cannot read.
        case "other_family": {
          const other = family.name === "anthropic" ? FAMILIES.openai : FAMILIES.anthropic;
          return new Response(other.compactionReply(`BLK_${other.name}_for_${family.name}`), { headers: { "content-type": "text/event-stream" } });
        }
        case "no_sealed_content":
        case "empty_sealed_content":
          return fakeGatewaySse([
            { type: "custom", kind: "openai.compaction", providerMetadata: { openai: { type: "compaction", itemId: "BLK_unsealed", ...(answer.kind === "empty_sealed_content" ? { encryptedContent: "" } : {}) } } },
            { type: "finish", finishReason: { unified: "stop" }, usage: usage(raw) },
          ]);
        case "blank_text":
          return fakeGatewaySse([
            { type: "text-start", id: "0", providerMetadata: { anthropic: { type: "compaction", signature: "BLK_blank" } } },
            { type: "text-delta", id: "0", delta: "   " },
            { type: "text-end", id: "0" },
            { type: "finish", finishReason: { unified: "other", raw: "compaction" }, usage: usage(raw) },
          ]);
        case "hold":
          options.onHold?.(request);
          return new Promise<Response>(() => {});
      }
    }
    if (kind === "fx_summary") {
      counts.fx += 1;
      return fakeGatewayFinalText("Turn 1\nIn between: none");
    }
    const answer = options.step(request);
    if (answer.kind === "hold") {
      options.onHold?.(request);
      return new Promise<Response>(() => {});
    }
    if (answer.kind === "refuses_updates") return updateRefusal(model);
    if (answer.kind === "refused") return reject("The request was refused.");
    if (answer.kind === "forbidden") return new Response(JSON.stringify({ error: { type: "permission_error", message: "The request was refused." } }), { status: 403, headers: { "content-type": "application/json" } });
    if (answer.kind === "overflow") return contextOverflow();
    if (answer.kind === "length") {
      return fakeGatewaySse([
        ...signedReasoning(null, `cut${request.index}`, "Still thinking."),
        { type: "finish", finishReason: { unified: "length", raw: "max_output_tokens" }, usage: { inputTokens: { total: answer.inputTokens }, outputTokens: { total: 8192 } } },
      ]);
    }
    const label = `s${request.index}`;
    if (binds) request.signatures.push(`SIG_${label}`);
    const reasoning = signedReasoning(binds ? family : null, label, answer.kind === "final" ? "Answer now." : "Run the command.");
    const frames = answer.kind === "tool"
      ? [
          ...reasoning,
          ...(answer.text ? [{ type: "text-delta", id: `text_${label}`, delta: answer.text }] : []),
          { type: "tool-call", toolCallId: `call_${label}`, toolName: "shell", input: JSON.stringify({ request: { action: "run", command: "echo ok", yield_time_ms: 2000 } }) },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool_use" }, usage: usage(raw) },
        ]
      : answer.kind === "read"
      ? [
          ...reasoning,
          { type: "tool-call", toolCallId: `call_${label}`, toolName: "read_file", input: JSON.stringify({ path: answer.path }) },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool_use" }, usage: usage(raw) },
        ]
      : [
          ...reasoning,
          { type: "text-delta", id: `answer_${label}`, delta: answer.text },
          { type: "finish", finishReason: { unified: "stop", raw: "end_turn" }, usage: usage(raw) },
        ];
    if (binds) origins.set(`SIG_${label}`, { family: family.name, prompt: canonical(family, body.prompt), tools: withoutCacheMarkers(body.tools ?? []) });
    return fakeGatewaySse(frames);
  }, { models: options.models });

  return { gateway, edits, observed, counts, blocks };
}
