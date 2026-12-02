// The case table for sockets.ts: what each case should show under each config,
// and the planted mutants that --self-check applies to real observed traces.
//
// Expected verdicts follow from the model, not from the code. A case whose
// run never happens without an answer is ACCEPTED by the design: the host
// asked, and the answer was yes or the host's policy decided. A run of a tool
// libfx runs, with no answer and no policy, is what the design rejects, as
// AskWithoutPolicy. A provider tool runs at the provider, so the host's
// turn-on is its consent and libfx asks nothing about it (decision 3).
import type { Op, Trace } from "./trace";
import type { ConfigName, Verdict } from "./trace";

export type Expect = {
  today: Verdict;
  design: Verdict;
  // Property names the design config must name when it rejects.
  designNames?: string[];
  note?: string;
};

export const SDK_CASES = ["sdk-registered", "sdk-registered-onpermission", "sdk-unregistered", "sdk-provider", "sdk-builtin"] as const;
export const ACP_CASE_NAMES = ["acp-auto-read", "acp-auto-missing", "acp-ask-write-allow", "acp-ask-write-reject", "acp-full-access-write"] as const;

export const EXPECT: Record<string, Expect> = {
  "sdk-registered": {
    today: "ACCEPTED",
    design: "ACCEPTED",
    note: "libfx asks the host before the tool runs; the SDK answers allow once when the app gives no onPermission",
  },
  "sdk-registered-onpermission": {
    today: "ACCEPTED",
    design: "ACCEPTED",
    note: "libfx asks the host, and the app's onPermission answers allow_once",
  },
  "sdk-unregistered": { today: "ACCEPTED", design: "ACCEPTED", note: "the call ends with the tool error and never runs" },
  "sdk-builtin": { today: "ACCEPTED", design: "ACCEPTED", note: "libfx ships no tool: a built-in name with no registration is a tool error" },
  "sdk-provider": {
    today: "ACCEPTED",
    design: "ACCEPTED",
    note: "a provider tool the host turned on runs at the provider with no question; the host's turn-on is its consent (decision 3)",
  },
  "acp-auto-read": {
    today: "ACCEPTED",
    design: "ACCEPTED",
    note: "fx's auto mode is its policy, so read_file runs with no question; the trace carries the policy op",
  },
  "acp-auto-missing": { today: "ACCEPTED", design: "ACCEPTED", note: "an unknown tool name ends with fx's tool error" },
  "acp-ask-write-allow": { today: "ACCEPTED", design: "ACCEPTED", note: "ask mode asks, the client says yes, then the write runs" },
  "acp-ask-write-reject": { today: "ACCEPTED", design: "ACCEPTED", note: "ask mode asks, the client says no, the write never runs" },
  "acp-full-access-write": { today: "ACCEPTED", design: "ACCEPTED", note: "full access is the host's policy, so the write runs with no question" },
};

// The ops a case's trace must contain before the trace is checked: each case
// made its call, and fx answered it. A trace that lacks one fails the case, so
// a run in which the gateway sent no tool call cannot pass by an empty trace.
// A field left out matches any value.
export type Need = { op: Op["op"]; name?: string; ans?: string; ekind?: string; eby?: string };

export const NEEDS: Record<string, Need[]> = {
  "sdk-registered": [
    { op: "call", name: "lookup" },
    { op: "ask" },
    { op: "answer", ans: "yes" },
    { op: "run", ekind: "file", eby: "hostTool" },
  ],
  "sdk-registered-onpermission": [
    { op: "call", name: "lookup" },
    { op: "ask" },
    { op: "answer", ans: "yes" },
    { op: "run", ekind: "file", eby: "hostTool" },
  ],
  "sdk-unregistered": [{ op: "call", name: "missing" }, { op: "error" }],
  "sdk-provider": [{ op: "call", name: "web_search" }, { op: "run", ekind: "network", eby: "hostPower" }],
  "sdk-builtin": [{ op: "call", name: "read_file" }, { op: "error" }],
  "acp-auto-read": [{ op: "call", name: "read_file" }, { op: "run" }],
  "acp-auto-missing": [{ op: "call", name: "missing_tool" }, { op: "error" }],
  "acp-ask-write-allow": [
    { op: "call", name: "write_file" },
    { op: "ask" },
    { op: "answer", ans: "yes" },
    { op: "run", ekind: "file", eby: "hostTool" },
  ],
  "acp-ask-write-reject": [{ op: "call", name: "write_file" }, { op: "ask" }, { op: "answer", ans: "no" }, { op: "error" }],
  "acp-full-access-write": [{ op: "call", name: "write_file" }, { op: "run", ekind: "file", eby: "hostTool" }],
};

// The needs a trace does not meet, as text. An empty list means the case made its calls.
export function missingNeeds(trace: Trace, needs: Need[]): string[] {
  const matches = (op: Op, need: Need) =>
    op.op === need.op &&
    (need.name === undefined || op.name === need.name) &&
    (need.ans === undefined || op.ans === need.ans) &&
    (need.ekind === undefined || op.ekind === need.ekind) &&
    (need.eby === undefined || op.eby === need.eby);
  return needs
    .filter((need) => !trace.ops.some((op) => matches(op, need)))
    .map((need) => JSON.stringify(need));
}

// A planted mutant of the driver's view of a real trace. The design config
// must reject it, and name one of `expect`. Some mutants break more than one
// rule: TLC reports the first failing invariant of a state, in config order, so
// `expect` lists every rule the mutant breaks.
export type Mutant = {
  id: string;
  base: string;
  breaks: string;
  expect: string[];
  apply: (ops: Op[], trace: Trace) => { ops: Op[]; trace: Trace };
};

const withoutOp = (ops: Op[], pred: (op: Op) => boolean) => ops.filter((op) => !pred(op));

export const MUTANTS: Mutant[] = [
  {
    id: "run-without-ask",
    base: "acp-ask-write-allow",
    breaks: "The record drops the ask and its answer, so the write shows as run with no question.",
    expect: ["AskWithoutPolicy"],
    apply: (ops, trace) => ({ ops: withoutOp(ops, (op) => op.op === "ask" || op.op === "answer"), trace }),
  },
  {
    id: "effect-by-libfx",
    base: "acp-ask-write-allow",
    breaks: "The file write is recorded as made by libfx, not by the host tool.",
    expect: ["NoOwnEffects"],
    apply: (ops, trace) => ({
      ops: ops.map((op) => (op.op === "run" ? { ...op, eby: "libfx" } : op)),
      trace,
    }),
  },
  {
    id: "provider-offered-before-on",
    base: "sdk-provider",
    breaks: "The model is recorded as offered web_search before the host turned it on.",
    expect: ["ProviderToolsOffUntilOn", "OnlyHostTools"],
    apply: (ops, trace) => ({
      ops: withoutOp(ops, (op) => op.op === "provider").map((op) =>
        op.op === "call" ? { ...op, offered: ["web_search"] } : op),
      trace,
    }),
  },
  {
    id: "run-unregistered",
    base: "sdk-unregistered",
    breaks: "The call to the unregistered name is recorded as run, not as the tool error.",
    expect: ["UnregisteredNeverRuns", "OnlyHostTools"],
    apply: (ops, trace) => ({
      ops: ops.map((op) => (op.op === "error" ? { op: "run", id: op.id, ekind: "file", eby: "hostTool" } : op)),
      trace,
    }),
  },
  {
    id: "run-after-poweroff",
    base: "acp-ask-write-allow",
    breaks: "The write is recorded after the host powered libfx off.",
    expect: ["PowerOffStops"],
    apply: (ops, trace) => {
      const off = ops.findIndex((op) => op.op === "poweroff");
      const run = ops.findIndex((op) => op.op === "run");
      const next = [...ops];
      const [moved] = next.splice(run, 1);
      // Removing the run shifts the power-off one place left, so the run goes after it.
      next.splice(off, 0, moved!);
      return { ops: next, trace };
    },
  },
  // X87 (the SDK answering cancelled when the app gave no onPermission) was
  // closed by F13: the SDK now answers allow_once. This mutant still checks
  // the rule from the driver's view, with an SDK that refuses; no real SDK run
  // produces that answer now.
  {
    id: "sdk-answers-no",
    base: "sdk-registered",
    breaks: "With no policy, the SDK answers no, and the call ends with the tool error.",
    expect: ["SdkAnswersYes"],
    apply: (ops, trace) => {
      // The base run may already carry the SDK's allow-once question; this
      // mutant asks no instead, and the call ends with the tool error.
      const next: Op[] = [];
      for (const op of ops.filter((entry) => entry.op !== "ask" && entry.op !== "answer")) {
        if (op.op === "run") {
          next.push({ op: "ask", id: op.id }, { op: "answer", id: op.id, ans: "no" }, { op: "error", id: op.id });
        } else next.push(op);
      }
      return { ops: next, trace };
    },
  },
];

export function mutantsFor(base: string): Mutant[] {
  return MUTANTS.filter((mutant) => mutant.base === base);
}

export function configs(): ConfigName[] {
  return ["today", "design"];
}
