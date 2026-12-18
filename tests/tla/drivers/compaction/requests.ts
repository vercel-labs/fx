// What the compaction drivers compare: the model's items for a saved session
// (ProviderCompaction Wire) and the model's view of a request fx sent.
// provider.test.ts and refused.test.ts share it.
import { targetModule } from "../lib/context";
import type { Value } from "./behavior";

const provider = await targetModule("provider-compaction-gateway.ts");

export const MODELS: Record<string, string> = { m1: "anthropic/claude-fable-5.2", m2: "openai/gpt-6.1-sol" };
export const OWNER: Record<string, string> = { anthropic: "m1", openai: "m2" };
export const BIG = "Detail that the next compaction folds away. ".repeat(4_000);

export type Rec = { k: string; n: number; m: string; covers: Value[] };
export type Item = { k: string; n: number; m: string; b: number };

export const item = (k: string, n = 0, m = "none", b = 0): Item => ({ k, n, m, b });

/** What fx sends for the model's saved items to `model` (ProviderCompaction Wire). */
export function wire(ctx: Value[], model: string): Item[] {
  return (ctx as Rec[]).map((saved) => {
    if (saved.k === "block") return saved.m === model ? item("block", 0, saved.m) : item("fx");
    if (saved.k === "step") return saved.m === model ? item("step", saved.n, saved.m) : item("text", saved.n, saved.m);
    if (saved.k === "text") return item("text", saved.n, saved.m);
    if (saved.k === "fx") return item("fx");
    if (saved.k === "note") return item("note");
    return item("user", saved.n);
  });
}

/** The fields two items must share to count as the same. */
export function shape(items: Item[]): string[] {
  return items.map((one) => {
    if (one.k === "user") return `user ${one.n}`;
    if (one.k === "step") return `step ${one.n} ${one.m}`;
    if (one.k === "text") return `text ${one.n}`;
    if (one.k === "block") return `block ${one.m}`;
    return one.k;
  });
}

/** The model's view of one request fx sent: its items after the instructions. */
export function abstract(request: any, stepOf: Map<number, number>, ownerOf: Map<number, string>, blockAt: Map<string, number>): Item[] {
  const prompt = request.body.prompt as Array<{ role: string; content: unknown }>;
  const items: Item[] = [];
  for (let i = provider.leadingSystem(prompt); i < prompt.length; i += 1) {
    const message = prompt[i]!;
    if (message.role === "tool") continue;
    const text = JSON.stringify(message.content);
    if (message.role === "system") {
      items.push(item("system"));
      continue;
    }
    if (message.role === "user") {
      const turn = text.match(/TURN (\d+)/);
      items.push(text.includes("compacted_conversation") ? item("fx") : turn ? item("user", Number(turn[1])) : item("note"));
      continue;
    }
    const key = provider.blockKeyOf(message);
    if (key !== null) {
      items.push(item("block", 0, OWNER[key.endsWith("_openai") ? "openai" : "anthropic"]!, blockAt.get(key) ?? 0));
      continue;
    }
    const label = text.match(/SIG_s(\d+)|call_s(\d+)|done s(\d+)/);
    const step = label ? stepOf.get(Number(label[1] ?? label[2] ?? label[3])) : undefined;
    if (step === undefined) {
      items.push(item("note"));
      continue;
    }
    const sent = item(provider.signaturesOf(message).length > 0 ? "step" : "text", step, ownerOf.get(step)!);
    // One reply can reach the request as more than one message.
    const previous = items.at(-1);
    if (previous && previous.n === step && (previous.k === "step" || previous.k === "text")) {
      if (sent.k === "step") previous.k = "step";
      continue;
    }
    items.push(sent);
  }
  return items;
}

export function tlaItem(one: Item): string {
  return `[k |-> "${one.k}", n |-> ${one.n}, m |-> "${one.m}", b |-> ${one.b}]`;
}
