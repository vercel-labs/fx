// Reads hook_step lines of an fx trace and checks them as a strict state machine (sequences.md Q1-Q24).
import { existsSync, readFileSync } from "node:fs";
export type Step = { at: number; line: number; step: string } & { [field: string]: string | number };
/// `emptyTurns`: the test cancels turns before their first step, so two turn_end steps can follow each other. Such a
/// test counts its turn_end steps itself.
export type CheckOptions = { nonBlocking?: string[]; killed?: boolean; cutTrace?: boolean; emptyTurns?: boolean };
const LINE = /^(\d+) \[hook_step\] event=(\S+)(.*)$/;
export function parseSteps(trace: string): Step[] {
  const steps: Step[] = [];
  trace.split("\n").forEach((text, index) => {
    const found = LINE.exec(text);
    if (!found) return;
    const step: Step = { at: Number(found[1]), line: index + 1, step: found[2]! };
    for (const pair of found[3]!.trim().split(/\s+/)) {
      const cut = pair.indexOf("=");
      if (cut > 0) step[pair.slice(0, cut)] = pair.slice(cut + 1);
    }
    steps.push(step);
  });
  return steps;
}
// A missing or stepless trace fails here, so no check below passes on nothing.
export function readSteps(path: string): Step[] {
  if (!existsSync(path)) throw new Error(`fx wrote no trace at ${path}`);
  const steps = parseSteps(readFileSync(path, "utf8"));
  if (steps.length === 0) throw new Error(`fx wrote no hook_step line to ${path}: this fx does not have the designed hook steps`);
  return steps;
}
const MAX_AT_ONCE = 8, MAX_STOP_CONTINUES = 3;
const EVENTS = ["PreToolUse", "PostToolUse", "UserPromptSubmit", "Stop", "SessionStart", "Notification"];
const oneOf = (...values: string[]) => (value: string) => values.includes(value);
const token = /^[\w.-]+$/, positiveInt = /^[1-9]\d*$/, inputHash = /^[0-9a-f]{1,8}$/;
// A project hook whose id the own file has too is `project:<id>`.
const hookName = /^(project:)?[\w.-]+$/;
const exitHow = /^(exit:\d+|signal:\d+|timeout|not_started|stopped)$/;
const hooksList = (value: string) => value === "-" || (value.split(",").every((name) => hookName.test(name)) && new Set(value.split(",")).size === value.split(",").length);
const STEP_FIELDS: Record<string, { required: string[]; optional?: string[]; values?: Record<string, (value: string) => boolean> }> = {
  load: { required: ["file", "state", "loop"], values: { file: oneOf("own", "project"), state: oneOf("ok", "missing", "invalid", "untrusted"), loop: oneOf("yes", "no") } },
  fire: { required: ["run", "on"], optional: ["call"], values: { run: (v) => positiveInt.test(v), on: oneOf(...EVENTS), call: (v) => token.test(v) } },
  match: { required: ["run", "hooks"], values: { run: (v) => positiveInt.test(v), hooks: hooksList } },
  trust: { required: ["run", "hook", "state", "loop"], values: { run: (v) => positiveInt.test(v), hook: (v) => hookName.test(v), state: oneOf("trusted", "new", "changed"), loop: oneOf("yes", "no") } },
  start: { required: ["run", "hook", "input"], values: { run: (v) => positiveInt.test(v), hook: (v) => hookName.test(v), input: (v) => inputHash.test(v) } },
  exit: { required: ["run", "hook", "how"], values: { run: (v) => positiveInt.test(v), hook: (v) => hookName.test(v), how: (v) => exitHow.test(v) } },
  answer: { required: ["run", "hook", "value"], values: { run: (v) => positiveInt.test(v), hook: (v) => hookName.test(v), value: oneOf("none", "allow", "deny", "continue", "context", "broken", "changed") } },
  result: { required: ["run", "value"], values: { run: (v) => positiveInt.test(v), value: oneOf("none", "allow", "deny", "continue", "context", "cancelled") } },
  act: { required: ["run", "do"], values: { run: (v) => positiveInt.test(v), do: oneOf("block", "allow", "ask", "send", "add", "continue", "end", "none") } },
  permission: { required: ["call", "result", "by"], values: { call: (v) => token.test(v), result: oneOf("allowed", "denied"), by: oneOf("hook", "rule", "mode", "reviewer", "person") } },
  tool_start: { required: ["call"], values: { call: (v) => token.test(v) } }, tool_end: { required: ["call"], values: { call: (v) => token.test(v) } },
  model_request: { required: ["n"], values: { n: (v) => positiveInt.test(v) } }, question: { required: ["kind"], values: { kind: (v) => token.test(v) } },
  turn_end: { required: [] },
};
const ANSWERS: Record<string, string[]> = {
  PreToolUse: ["none", "allow", "deny", "broken", "changed"], PostToolUse: ["none", "context", "broken", "changed"], UserPromptSubmit: ["none", "deny", "context", "broken", "changed"],
  SessionStart: ["none", "context", "broken", "changed"], Stop: ["none", "continue", "broken", "changed"], Notification: ["none", "broken", "changed"],
};
const RESULTS: Record<string, string[]> = {
  PreToolUse: ["none", "allow", "deny", "cancelled"], PostToolUse: ["none", "context", "cancelled"], UserPromptSubmit: ["none", "deny", "context", "cancelled"],
  SessionStart: ["none", "context", "cancelled"], Stop: ["none", "continue", "cancelled"],
};
const NO_RESULT_ACT: Record<string, string> = { PreToolUse: "ask", PostToolUse: "none", UserPromptSubmit: "send", SessionStart: "none", Stop: "end" };
const RESULT_ACT: Record<string, Record<string, string>> = {
  PreToolUse: { none: "ask", deny: "block", allow: "allow", cancelled: "none" }, PostToolUse: { none: "none", context: "add", cancelled: "none" }, UserPromptSubmit: { none: "send", deny: "block", context: "send", cancelled: "none" },
  SessionStart: { none: "none", context: "add", cancelled: "none" }, Stop: { none: "end", continue: "continue", cancelled: "none" },
};
const describe = (step: Step) => `line ${step.line}: ${step.step} ${Object.entries(step).filter(([key]) => !["at", "line", "step"].includes(key)).map(([key, value]) => `${key}=${value}`).join(" ")}`;
function validateSteps(steps: Step[]): string[] {
  const bad: string[] = [];
  const q18 = (step: Step, why: string) => bad.push(`Q18: ${why} (${describe(step)})`);
  const eventOf = new Map<string, string>();
  for (const step of steps) {
    if (!("agent" in step)) q18(step, "missing field agent");
    else if (!token.test(String(step.agent))) q18(step, `agent=${step.agent} is not a table value`);
    const spec = STEP_FIELDS[step.step];
    if (!spec) { q18(step, `unknown step ${step.step}`); continue; }
    const fields = Object.keys(step).filter((key) => !["at", "line", "step", "agent"].includes(key));
    for (const field of spec.required) if (!(field in step)) q18(step, `missing field ${field}`);
    for (const field of fields) { if (!spec.required.includes(field) && !(spec.optional ?? []).includes(field)) q18(step, `unknown field ${field}`); if (spec.values?.[field] && !spec.values[field](String(step[field]))) q18(step, `${field}=${step[field]} is not a table value`); }
    if (step.step === "fire") {
      const tool = step.on === "PreToolUse" || step.on === "PostToolUse";
      if (tool !== ("call" in step)) q18(step, tool ? `${step.on} fire needs call` : `${step.on} fire has no call`);
      eventOf.set(String(step.run), String(step.on));
    }
  }
  for (const step of steps) {
    const on = eventOf.get(String(step.run));
    if (step.step === "answer" && on && !ANSWERS[on]!.includes(String(step.value))) q18(step, `answer ${step.value} is not a ${on} value`);
    if (step.step === "result" && on && RESULTS[on] && !RESULTS[on]!.includes(String(step.value))) q18(step, `result ${step.value} is not a ${on} value`);
  }
  return bad;
}
type Run = { id: string; on: string; call?: string; line: number; matched?: string[]; state: Map<string, string>; answers: Map<string, string>; how: Map<string, string>; inputs: Set<string>;
  result?: string; act?: string; stopped: number; cap: boolean; question: boolean; done: boolean; }; type Call = { stage: string; seen: Set<string>; allowAct?: boolean };
/// Every broken rule Q1 to Q24 for one agent, read as a run machine and a tool-call machine.
function checkAgent(steps: Step[], options: CheckOptions): string[] {
  const bad: string[] = [], fail = (rule: string, step: Step, why: string) => bad.push(`${rule}: ${why} (${describe(step)})`), nonBlocking = new Set(options.nonBlocking ?? []);
  const runs = new Map<string, Run>(), calls = new Map<string, Call>(), running = new Set<string>(), allowed = new Set<string>();
  let stopContinues = 0, cancelled = false, promptBlocked = false, sinceEnd = 0, ends = 0, lastTurnEnd = 0, invalidLoad = false, expectedModel = 1, modelSeen = false;
  const blocks = (run: Run, hook: string, value: string, brokenBlocks = true) => (run.on === "PreToolUse" || run.on === "UserPromptSubmit") && (value === "deny" || value === "changed" || (value === "broken" && brokenBlocks && !nonBlocking.has(hook)));
  const missingWhy: Record<string, string> = { "": "has no trust", trusted: "never started", started: "never exited", exited: "never answered", changed: "never answered changed" };
  const missingHooks = (run: Run) => (run.matched ?? []).flatMap((hook) => missingWhy[run.state.get(hook) ?? ""] ? [`${hook} ${missingWhy[run.state.get(hook) ?? ""]}`] : []);
  const notificationDone = (run: Run) => run.matched !== undefined && (run.matched.length === 0 || missingHooks(run).length === 0);
  const done = (run: Run) => run.on === "Notification" ? notificationDone(run) : run.done;
  const answersResult = (run: Run, brokenBlocks = true) => {
    const values = [...run.answers.entries()], blocked = values.some(([hook, value]) => blocks(run, hook, value, brokenBlocks));
    if (run.on === "PreToolUse") return blocked ? "deny" : values.some(([, value]) => value === "allow") ? "allow" : "none";
    if (run.on === "UserPromptSubmit") return blocked ? "deny" : values.some(([, value]) => value === "context") ? "context" : "none";
    if (run.on === "PostToolUse" || run.on === "SessionStart") return values.some(([, value]) => value === "context") ? "context" : "none";
    if (run.on === "Stop") return values.some(([, value]) => value === "continue") ? "continue" : "none";
    return "none";
  };
  const turnEndAfter = (line: number) => steps.some((step) => step.step === "turn_end" && step.line > line);
  for (const step of steps) {
    const id = String(step.run ?? "");
    const run = runs.get(id);
    if (step.step !== "turn_end") sinceEnd += 1;
    if ((step.step === "load" || step.step === "trust") && String(step.loop) === "yes") fail("Q21", step, "runs on the input loop");
    if (invalidLoad && step.step !== "turn_end") fail("Q22", step, "only turn_end follows an invalid load");
    if (cancelled && ["start", "permission", "tool_start", "model_request"].includes(step.step)) fail("Q14", step, `fx does ${step.step} after the cancel`);
    if (promptBlocked && step.step === "model_request") fail("Q19", step, "the prompt was blocked, but fx requests the model");
    switch (step.step) {
      case "load":
        if ([...runs.values()].some((item) => !done(item))) fail("Q16", step, "load while a run is open");
        if (String(step.state) === "invalid") invalidLoad = true;
        break;
      case "fire": {
        if (run) { fail("Q1", step, `run ${id} fires twice`); break; }
        const on = String(step.on), tool = on === "PreToolUse" || on === "PostToolUse";
        if (on !== "Notification" && [...runs.values()].some((item) => item.on !== "Notification" && !done(item))) fail("Q16", step, "a new run fires before the open run finishes");
        const callId = tool ? String(step.call) : undefined, cap = on === "Stop" && stopContinues >= MAX_STOP_CONTINUES;
        runs.set(id, { id, on, call: callId, line: step.line, state: new Map(), answers: new Map(), how: new Map(), inputs: new Set(), stopped: 0, cap, question: false, done: false });
        if (!callId) break;
        const existing = calls.get(callId);
        if (on === "PreToolUse") {
          if (existing) fail("Q16", step, `PreToolUse for ${callId} after the call already started`);
          else calls.set(callId, { stage: "pre", seen: new Set() });
        } else {
          if (!existing || existing.stage !== "post" || existing.seen.has("post")) fail("Q16", step, `PostToolUse for ${callId} does not follow tool_end`);
          if (existing) existing.seen.add("post");
        }
        break;
      }
      case "match": {
        if (!run) { fail("Q1", step, `run ${id} has no fire step`); break; }
        if (run.matched !== undefined) { fail("Q16", step, "match twice in one run"); break; }
        if (run.cap) { fail("Q16", step, "the fourth Stop has no match"); run.matched = []; break; }
        run.matched = String(step.hooks) === "-" ? [] : String(step.hooks).split(",");
        break;
      }
      case "trust":
      case "start":
      case "exit":
      case "answer": {
        if (!run) { fail("Q1", step, `run ${id} has no fire step`); break; }
        const hook = String(step.hook);
        const phase = run.state.get(hook) ?? "";
        if (run.result !== undefined && step.step === "answer") fail("Q3", step, `${hook} answers after the result`);
        if (run.result !== undefined && step.step !== "answer") fail("Q16", step, `${step.step} after the result`);
        if (step.step === "trust") {
          if (run.matched === undefined) fail("Q16", step, "trust before match");
          else if (!run.matched.includes(hook)) fail("Q16", step, `trust for unmatched hook ${hook}`);
          else if (phase !== "") fail("Q16", step, `hook ${hook} has two trust steps`);
          else run.state.set(hook, String(step.state));
          break;
        }
        if (step.step === "start") {
          if (run.on === "Stop" && stopContinues >= MAX_STOP_CONTINUES) fail("Q12", step, `Stop starts a hook after ${MAX_STOP_CONTINUES} continuations`);
          if (run.matched === undefined) fail("Q16", step, "start before match");
          else if (!run.matched.includes(hook)) fail("Q16", step, `start for unmatched hook ${hook}`);
          else if (phase === "") fail("Q2", step, `${hook} starts without trust`);
          else if (phase !== "trusted") fail("Q16", step, `hook ${hook} in state ${phase} cannot start`);
          else {
            run.state.set(hook, "started"); running.add(`${id}/${hook}`);
            run.inputs.add(String(step.input));
            if (run.inputs.size > 1) fail("Q10", step, "the hooks of one run get different input");
          }
          break;
        }
        if (step.step === "exit") {
          const how = String(step.how);
          if (phase === "") fail("Q16", step, `${hook} exits without trust`);
          else if (phase === "trusted") fail("Q16", step, `${hook} exits before it starts`);
          else if (phase !== "started") fail("Q16", step, `${hook} exits in state ${phase}`);
          else {
            run.state.set(hook, how === "stopped" ? "stopped" : "exited"); run.how.set(hook, how); running.delete(`${id}/${hook}`);
            if (how === "stopped") run.stopped += 1;
          }
          break;
        }
        const value = String(step.value);
        if (phase === "answered") fail("Q1", step, `${hook} answers twice`);
        else if (phase === "") fail("Q16", step, `${hook} answers without trust`);
        else if (phase === "trusted") fail("Q16", step, `${hook} answers before it starts`);
        else if (phase === "started") fail("Q16", step, `${hook} answers before it exits`);
        else if (phase === "stopped") fail("Q16", step, `${hook} answers after exit stopped`);
        else if (phase === "exited") {
          const how = run.how.get(hook)!;
          if (value === "changed") fail("Q16", step, `${hook} answered changed but trust was trusted`);
          if (how !== "exit:0" && value !== "broken") fail("Q16", step, `exit ${how} must answer broken`);
          run.state.set(hook, "answered"); run.answers.set(hook, value);
        } else if (phase === "changed") {
          if (value !== "changed") fail("Q16", step, `changed hook ${hook} must answer changed`);
          run.state.set(hook, "answered"); run.answers.set(hook, "changed");
        } else if (phase === "new") fail("Q16", step, `new hook ${hook} answers`);
        else fail("Q16", step, `${hook} answers after it finished`);
        break;
      }
      case "result": {
        if (!run) { fail("Q1", step, `run ${id} has no fire step`); break; }
        if (run.result !== undefined) { fail("Q3", step, "a run has two results"); break; }
        if (run.on === "Notification") { fail("Q15", step, "Notification has no result"); run.result = String(step.value); break; }
        if (run.matched === undefined) { fail("Q16", step, "result before match"); break; }
        if (run.matched.length === 0) { fail("Q17", step, "result with no matching hook"); run.result = String(step.value); break; }
        const value = String(step.value);
        const noTrust = run.matched.some((hook) => (run.state.get(hook) ?? "") === "");
        for (const missing of missingHooks(run)) if (!(value === "cancelled" && missing.endsWith("has no trust"))) fail("Q16", step, missing);
        for (const hook of run.matched) {
          const phase = run.state.get(hook);
          if ((phase === "started" || phase === "exited") && !run.answers.has(hook)) fail("Q3", step, `the result comes before the answer of ${hook}`);
        }
        if (run.stopped > 0) {
          if (value !== "cancelled") fail("Q17", step, `a stopped hook makes the result cancelled, not ${value}`);
        } else if (value === "cancelled") {
          if (!noTrust) fail("Q17", step, "result cancelled needs an exit stopped or a matched hook with no trust");
        } else if (run.answers.size === 0) fail("Q17", step, "result needs at least one answer");
        else {
          const want = answersResult(run);
          const flexible = options.nonBlocking === undefined && [...run.answers.values()].includes("broken");
          if (value !== want && !(flexible && value === answersResult(run, false))) {
            fail("Q17", step, `answers give result ${want}, not ${value}`);
            if ((run.on === "PreToolUse" || run.on === "UserPromptSubmit") && [...run.answers.entries()].some(([hook, answer]) => blocks(run, hook, answer)) && value !== "deny") fail("Q5", step, `one answer blocks, but the result is ${value}`);
          }
        }
        if (value === "cancelled") cancelled = true;
        run.result = value;
        break;
      }
      case "act": {
        if (!run) { fail("Q1", step, `run ${id} has no fire step`); break; }
        if (run.act !== undefined) { fail("Q4", step, "a run acts twice"); break; }
        const action = String(step.do);
        if (run.on === "Notification") { fail("Q15", step, "Notification has no act"); run.act = action; run.done = true; break; }
        if (run.cap) {
          if (action !== "end") fail("Q12", step, `the fourth Stop must act end, not ${action}`);
          if (action !== NO_RESULT_ACT.Stop) fail("Q15", step, `Stop with no result leads to act end, not ${action}`);
          run.act = action; run.done = true;
          break;
        }
        if (run.matched === undefined) fail("Q16", step, "act before match");
        if (run.result === undefined) {
          if ([...run.state.values()].some((phase) => ["started", "exited", "answered"].includes(phase)) || run.answers.size > 0) fail("Q4", step, "fx acts before the result");
          if (run.matched && run.matched.length > 0 && !run.matched.every((hook) => run.state.get(hook) === "new") && ![...run.state.values()].some((phase) => phase === "started" || phase === "exited" || phase === "answered")) fail("Q16", step, "act before the run has a result");
          const want = NO_RESULT_ACT[run.on];
          if (want !== undefined && action !== want) fail("Q15", step, `${run.on} with no result leads to act ${want}, not ${action}`);
        } else {
          const want = RESULT_ACT[run.on]?.[run.result];
          if (want === undefined || action !== want) fail("Q15", step, `${run.on} with result ${run.result} leads to act ${want ?? "(none)"}, not ${action}`);
          if (run.result === "deny" && action !== "block") fail("Q6", step, `the result is deny, but fx does ${action}`);
        }
        run.act = action; run.done = true;
        if (run.on === "PreToolUse" && run.call) {
          const call = calls.get(run.call);
          if (call && action === "block") {
            if (call.seen.has("permission") || call.seen.has("tool_start")) fail("Q6", step, `${run.call} had a permission check or tool start before the block`);
            call.stage = "denied";
          } else if (call && (action === "allow" || action === "ask") && call.stage === "pre") {
            call.stage = "permission";
            if (action === "allow") call.allowAct = true;
          } else if (call && action === "none" && call.stage === "pre") call.stage = "done";
        }
        if (run.on === "Stop" && action === "continue") {
          stopContinues += 1;
          if (stopContinues > MAX_STOP_CONTINUES) fail("Q12", step, `Stop continues ${stopContinues} times`);
        }
        if (run.on === "UserPromptSubmit" && action === "block") promptBlocked = true;
        break;
      }
      case "permission": {
        const callId = String(step.call);
        let call = calls.get(callId);
        if (!call) { call = { stage: "permission", seen: new Set() }; calls.set(callId, call); }
        if (call.seen.has("permission")) fail("Q16", step, `two permission checks for ${callId}`);
        if (call.stage === "denied") fail("Q6", step, `a hook blocked or denied ${callId}, but fx checks its permission`);
        else if (call.stage !== "permission") fail("Q16", step, `permission for ${callId} before its PreToolUse act`);
        call.seen.add("permission");
        if (call.allowAct && ["person", "reviewer"].includes(String(step.by))) fail("Q8", step, `permission after act allow is never by=${step.by}`);
        if (String(step.result) !== "allowed") call.stage = "denied";
        else {
          allowed.add(callId);
          if (String(step.by) === "hook" && ![...runs.values()].some((item) => item.call === callId && item.on === "PreToolUse" && item.result === "allow")) fail("Q8", step, `no hook allowed ${callId}`);
          if (call.stage === "permission") call.stage = "toolStart";
        }
        break;
      }
      case "tool_start": {
        const callId = String(step.call), call = calls.get(callId);
        if (!allowed.has(callId)) fail("Q7", step, `${callId} starts with no permission allowed`);
        if (call?.stage === "denied") fail("Q6", step, `blocked call ${callId} starts`);
        if (!call || call.stage !== "toolStart") fail("Q16", step, `${callId} starts out of order`);
        if ([...runs.values()].some((item) => item.call === callId && item.on === "PreToolUse" && item.act === undefined)) fail("Q4", step, `${callId} starts before fx acts on its hooks`);
        if (call) { call.seen.add("tool_start"); if (call.stage === "toolStart") call.stage = "toolEnd"; }
        break;
      }
      case "tool_end": {
        const callId = String(step.call), call = calls.get(callId);
        if (!call || call.stage !== "toolEnd" || call.seen.has("tool_end")) fail("Q16", step, `${callId} tool_end before tool_start`);
        else { call.seen.add("tool_end"); call.stage = "post"; }
        break;
      }
      case "model_request": {
        const n = Number(step.n);
        if (n !== expectedModel && !(options.cutTrace && !modelSeen)) fail("Q23", step, `model_request n=${n}, expected ${expectedModel}`);
        expectedModel = n + 1; modelSeen = true;
        for (const item of runs.values()) if (item.on !== "Notification" && !item.done) fail("Q13", step, `a model request before fx acted on run ${item.id}`);
        for (const [callId, call] of calls) if (!["denied", "post", "done"].includes(call.stage)) fail("Q16", step, `a model request before call ${callId} finished (${call.stage})`);
        break;
      }
      case "question": {
        const target = [...runs.values()].reverse().find((item) => item.on === "Notification" && item.line > lastTurnEnd);
        if (!target || target.matched === undefined) { fail("Q16", step, "question before match or without a Notification run"); break; }
        if (target.question) { fail("Q16", step, "two questions for one Notification run"); break; }
        target.question = true;
        break;
      }
      case "turn_end": {
        if (ends > 0 && sinceEnd === 0 && !options.emptyTurns) fail("Q16", step, "two turn_end steps with nothing between");
        for (const item of runs.values()) {
          if (item.on !== "Notification" && !done(item)) fail("Q16", step, `run ${item.id} has no act before turn_end`);
          if (item.on === "Notification" && item.matched?.length && !item.question) fail("Q16", step, `Notification run ${item.id} has no question before turn_end`);
        }
        for (const [callId, call] of calls) if (!["denied", "post", "done"].includes(call.stage)) fail("Q16", step, `call ${callId} is unfinished (${call.stage})`);
        stopContinues = 0; promptBlocked = false; cancelled = false; sinceEnd = 0; ends += 1; lastTurnEnd = step.line; invalidLoad = false; expectedModel = 1; modelSeen = false;
        break;
      }
    }
  }
  // A Notification hook can outlive its turn, so a stop of fx can end it with no last step. Every other run ends before its turn does.
  for (const item of runs.values()) if (!done(item) && turnEndAfter(item.line) && !(options.killed && item.on === "Notification")) fail("Q16", steps.find((step) => step.line === item.line)!, `run ${item.id} never ends`);
  if (!options.killed) for (const left of running) bad.push(`Q11: ${left} started and never exits`);
  if (!options.killed && !options.cutTrace && steps.length > 0) {
    const lastEnd = steps.map((step, index) => step.step === "turn_end" ? index : -1).filter((index) => index >= 0).pop();
    if (lastEnd === undefined) fail("Q24", steps.at(-1)!, "the trace has no turn_end");
    else for (const step of steps.slice(lastEnd + 1)) { const run = runs.get(String(step.run ?? "")); if (!run || run.on !== "Notification" || run.line >= steps[lastEnd]!.line || !["exit", "answer"].includes(step.step)) fail("Q24", step, "a step after turn_end is not a Notification hook ending later"); }
  }
  return bad;
}
function checkQ9(steps: Step[]): string[] {
  const bad: string[] = [], running = new Set<string>();
  for (const step of steps) {
    const key = `${step.agent}/${step.run ?? ""}/${step.hook ?? ""}`;
    if (step.step === "start") running.add(key); else if (step.step === "exit") running.delete(key);
    if (running.size > MAX_AT_ONCE) bad.push(`Q9: ${running.size} hooks run at once (${describe(step)})`);
  }
  return bad;
}
/// Runs every rule; each agent is checked alone, while Q9 and Q20 look at all lines together.
export function brokenRules(steps: Step[], options: CheckOptions = {}): string[] {
  const invalid = validateSteps(steps); if (invalid.length > 0) return invalid;
  const byAgent = new Map<string, Step[]>();
  for (const step of steps) byAgent.set(String(step.agent), [...(byAgent.get(String(step.agent)) ?? []), step]);
  const bad: string[] = [];
  for (const own of byAgent.values()) bad.push(...checkAgent(own, options));
  bad.push(...checkQ9(steps)); return bad;
}
/// One step in short form, with `call`, `n`, and every field the wanted text gives.
export function short(step: Step): string {
  const fields: Record<string, string[]> = { load: ["file", "state"], fire: ["on"], match: ["hooks"], trust: ["hook", "state"], start: ["hook"], exit: ["hook", "how"], answer: ["hook", "value"], result: ["value"], act: ["do"], permission: ["result", "by"], question: ["kind"] };
  const parts = [step.step, ...(fields[step.step] ?? []).map((field) => String(step[field]))];
  if (step.call !== undefined) parts.push(`call=${step.call}`);
  if (step.step === "model_request") parts.push(`n=${step.n}`);
  return parts.join(" ");
}
function matches(want: string, step: Step): boolean { return short(step) === want.trim().split(/\s+/).join(" "); }
export function agentLines(steps: Step[], agent: string): Step[] { const own = steps.filter((step) => step.agent === agent); if (own.length === 0) throw new Error(`no hook_step lines for agent ${agent}`); return own; }
/// Compares one agent's whole trace with `wanted` by position; reports each missing, extra, or changed step.
export function sequenceDiff(steps: Step[], wanted: (string | string[])[], agent?: string): string | null {
  const own = agent === undefined ? steps : agentLines(steps, agent);
  const agents = [...new Set(own.map((step) => String(step.agent)))];
  if (agents.length > 1) return `the trace has ${agents.length} agents (${agents.join(", ")}); choose one with agentLines or the agent argument`;
  const problems: string[] = [];
  let at = 0;
  for (const unit of wanted) {
    if (!Array.isArray(unit)) {
      if (at >= own.length) problems.push(`missing step ${at + 1}: ${unit}`);
      else if (!matches(unit, own[at]!)) problems.push(`step ${at + 1}: wanted "${unit}", got "${short(own[at]!)}"`);
      at += 1;
    } else {
      const remaining = own.slice(at, at + unit.length);
      for (const want of unit) {
        const index = remaining.findIndex((step) => matches(want, step));
        if (index < 0) problems.push(`missing step ${at + 1}: ${want}`); else remaining.splice(index, 1);
      }
      for (const step of remaining) problems.push(`extra step ${at + 1}: ${short(step)}`);
      at += unit.length;
    }
  }
  while (at < own.length) problems.push(`extra step ${at + 1}: ${short(own[at]!)}`), at += 1;
  return problems.length === 0 ? null : problems.join("\n");
}
/// Q20: each given text that appears in a `hook_step` trace line.
export function leakedText(traceText: string, secrets: string[]): string[] {
  const lines = traceText.split("\n").filter((line) => line.includes("[hook_step]"));
  return secrets.filter((secret) => secret.length > 0 && lines.some((line) => line.includes(secret)));
}
