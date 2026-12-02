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
  // X87 (a real SDK run that fails SdkAnswersYes) is not reached on this tree.
  // The SDK cannot reach ask mode: it has no permission-mode option and never
  // sends session/set_mode, and sdk-registered-onpermission shows zero calls to
  // onPermission. X87 is reached only after F12 gives the SDK a mode. This
  // mutant checks the rule itself, from the driver's view; it is not the SDK.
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
