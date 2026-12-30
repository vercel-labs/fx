// What fx did in a turn, as a tree: the turn, its steps, and their tool calls.
// fx puts the turn and the step on every line of its log, so a chat and its
// subagent can run at the same time.
import type { Seen } from "./fx";

/// The steps that a story can check. fx may log more: those are ignored. Add a
/// line here when a story needs another step. A text that is null leaves the
/// node out, so a step can appear only when it did something.
const known: Record<string, [under: "turn" | "step" | "call", text: (d: Record<string, any>) => string | null]> = {
  synced_before_send: ["step", () => "chat saved"],
  after_request_send: ["step", () => "request sent"],
  sse_termination: ["step", (d) => `model answered: ${d.finish_reason}`],
  content_filter_resend: ["step", () => "content filter blocked, sends again"],
  permission_decision: ["call", (d) => `permission: ${d.decision}`],
  execution_start: ["call", () => "tool starts"],
  execution_result: ["call", () => "tool ends"],
  // The recovery module's own steps: the wait a request opens, the person's
  // answers, fx's own resend when a sign-in wait polls, and a cancel. Its
  // other steps (a start, a success, and the countdown's ticks) are common or
  // frequent, and stay out of the tree.
  step: [
    "step",
    (d) =>
      d.event === "failed" && d.status === "need_user"
        ? "needs the user"
        : d.event === "user_cancel"
          ? "cancelled"
          : d.event === "user_continue" && d.send === "true"
            ? "user sends again"
            : d.event === "model_picked" && d.send === "true"
              ? "model picked, sends again"
              : d.event === "tick" && d.send === "true"
                ? "fx sends again on its own"
                : null,
  ],
  prompt_finish: ["turn", () => "turn ends"],
};

type Node = { text: string; children: Node[]; log: string };

/// The turns, one tree each. `lost` names each step without its parent.
export function trees(timeline: Seen[]): { turns: Node[]; lost: string[] } {
  const turns: Node[] = [], lost: string[] = [], nodes = new Map<string, Node>();
  const add = (key: string | undefined, parent: string | undefined, text: string, log: string) => {
    const node: Node = { text, children: [], log };
    if (key) nodes.set(key, node);
    const over = parent === undefined ? { children: turns } : nodes.get(parent);
    if (over) over.children.push(node); else lost.push(`"${text}" has no ${parent!.split(" ")[0]}`);
  };
  for (const { room, name, data: d, log = "" } of timeline) {
    if (room !== "trace" || !d.turn_id) continue;
    const turn = `turn ${d.turn_id}`, step = `step ${d.step_id} of ${turn}`, call = `call ${d.call_id} of ${step}`;
    if (name === "prompt_start") add(turn, undefined, d.subagent_id ? "subagent turn" : "turn", log);
    else if (name === "step_begin") add(step, turn, `step ${d.step_index}`, log);
    else if (name === "tool_call") add(call, step, `tool ${d.name}`, log);
    else if (known[name]) {
      const text = known[name][1](d);
      if (text !== null) add(undefined, { turn, step, call }[known[name][0]], text, log);
    }
  }
  return { turns, lost };
}

const flat = (node: Node, level = 0): { text: string; log: string }[] => [{ text: "  ".repeat(level) + node.text, log: node.log }, ...node.children.flatMap((c) => flat(c, level + 1))];
export const draw = (timeline: Seen[]) => trees(timeline).turns.flatMap((t) => flat(t)).map((l) => l.text).join("\n");

/// Compares every turn with `expected`, a tree with two spaces for each level.
/// Returns the tree with a mark at each difference, or nothing.
export function compare(timeline: Seen[], expected: string): string | undefined {
  const { turns, lost } = trees(timeline), got = turns.flatMap((t) => flat(t));
  const rows = expected.split("\n").filter((l) => l.trim()), indent = Math.min(...rows.map((l) => l.search(/\S/)));
  const want = rows.map((l) => l.slice(indent).trimEnd());
  // How many lines two rests have in common, in order.
  const common = Array.from({ length: got.length + 1 }, () => new Array<number>(want.length + 1).fill(0));
  for (let i = got.length - 1; i >= 0; i--) for (let j = want.length - 1; j >= 0; j--) common[i]![j] = got[i]!.text === want[j] ? common[i + 1]![j + 1]! + 1 : Math.max(common[i + 1]![j]!, common[i]![j + 1]!);
  const out: string[] = [];
  let i = 0, j = 0, wrong = lost.length > 0;
  while (i < got.length || j < want.length) {
    if (i < got.length && j < want.length && got[i]!.text === want[j]) { out.push(`  ${got[i]!.text}`); i++; j++; continue; }
    wrong = true;
    if (j < want.length && (i >= got.length || common[i]![j + 1]! >= common[i + 1]![j]!)) out.push(`- ${want[j++]}   <- fx did not do this`);
    else { out.push(`+ ${got[i]!.text}   <- fx did this`, `      log: ${got[i++]!.log.slice(14, 190)}`); }
  }
  return wrong ? [...out, ...lost].join("\n") : undefined;
}
