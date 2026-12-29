// Proves the step checker before it judges fx: strict traces, the hand-written
// goldens, the red team's wrong traces, the seeded generator, and exact sequences.
import { describe, expect, test } from "bun:test";
import { GOLDEN, GOLDEN_S05_CONTINUE } from "./golden";
import { type CheckOptions, brokenRules, leakedText, parseSteps, sequenceDiff, type Step } from "./steps";

const loopDefault = (line: string) => {
  let text = line.trim();
  if (/^(load|trust)\s/.test(text) && !/\bloop=/.test(text)) text += " loop=no";
  if (!/\bagent=/.test(text)) text += " agent=main";
  return text;
};
const trace = (lines: string) =>
  parseSteps(
    lines.trim().split("\n").map((line, index) => `${1000 + index} [hook_step] event=${loopDefault(line)}`).join("\n"),
  );
const rawTrace = (lines: string) =>
  parseSteps(
    lines.trim().split("\n").map((line, index) => `${1000 + index} [hook_step] event=${line.trim()}`).join("\n"),
  );

const hook = (run: number, name: string, value: string, input = "aa", trust = "trusted", how = "exit:0") => `
  trust run=${run} hook=${name} state=${trust} loop=no
  start run=${run} hook=${name} input=${input}
  exit run=${run} hook=${name} how=${how}
  answer run=${run} hook=${name} value=${value}`;

const DENY = `
  model_request n=1
  fire run=1 on=PreToolUse call=c1
  match run=1 hooks=no-rm${hook(1, "no-rm", "deny")}
  result run=1 value=deny
  act run=1 do=block
  model_request n=2
  turn_end`;

const RUNS = `
  fire run=1 on=PreToolUse call=c1
  match run=1 hooks=look${hook(1, "look", "none")}
  result run=1 value=none
  act run=1 do=ask
  permission call=c1 result=allowed by=mode
  tool_start call=c1
  tool_end call=c1
  turn_end`;

const TWO = `
  fire run=1 on=PreToolUse call=c1
  match run=1 hooks=a,b
  trust run=1 hook=a state=trusted loop=no
  start run=1 hook=a input=aa
  trust run=1 hook=b state=trusted loop=no
  start run=1 hook=b input=aa
  exit run=1 hook=b how=exit:0
  answer run=1 hook=b value=allow
  exit run=1 hook=a how=exit:0
  answer run=1 hook=a value=deny
  result run=1 value=deny
  act run=1 do=block
  turn_end`;

describe("the checker accepts the designed steps", () => {
  for (const [name, lines] of Object.entries({ "a hook denies": DENY, "a hook has no opinion": RUNS, "two hooks at once": TWO })) {
    test(name, () => expect(brokenRules(trace(lines))).toEqual([]));
  }

  test("a broken hook that may not block", () => {
    const lines = RUNS.replace("value=none\n  result", "value=broken\n  result");
    expect(brokenRules(trace(lines), { nonBlocking: ["look"] })).toEqual([]);
    expect(brokenRules(trace(lines), { nonBlocking: [] }).some((line) => line.startsWith("Q5"))).toBe(true);
  });

  test("a changed hook blocks with no start", () => {
    expect(brokenRules(trace(`
      fire run=1 on=PreToolUse call=c1
      match run=1 hooks=no-rm
      trust run=1 hook=no-rm state=changed loop=no
      answer run=1 hook=no-rm value=changed
      result run=1 value=deny
      act run=1 do=block
      turn_end`))).toEqual([]);
  });

  test("a Notification run has no act and does not block a later model request", () => {
    expect(brokenRules(trace(`
      fire run=1 on=Notification
      match run=1 hooks=ding
      trust run=1 hook=ding state=trusted loop=no
      start run=1 hook=ding input=aa
      question kind=question
      model_request n=1
      exit run=1 hook=ding how=exit:0
      answer run=1 hook=ding value=none
      turn_end`))).toEqual([]);
  });

  test("a quick Notification hook may exit and answer before the question", () => {
    expect(brokenRules(trace(`
      fire run=1 on=Notification
      match run=1 hooks=ding
      trust run=1 hook=ding state=trusted loop=no
      start run=1 hook=ding input=aa
      exit run=1 hook=ding how=exit:0
      answer run=1 hook=ding value=none
      question kind=question
      turn_end`))).toEqual([]);
  });

  test("W18 a question before the Notification hook starts is good under S14", () => {
    expect(brokenRules(trace(`
      fire run=1 on=Notification
      match run=1 hooks=ding
      question kind=question
      trust run=1 hook=ding state=trusted loop=no
      start run=1 hook=ding input=aa
      exit run=1 hook=ding how=exit:0
      answer run=1 hook=ding value=none
      turn_end`))).toEqual([]);
  });

  test("a main agent and an overlapping subagent are each complete", () => {
    expect(brokenRules(trace(`
      model_request n=1 agent=main
      fire run=1 on=PreToolUse call=call_main agent=main
      match run=1 hooks=look agent=main
      trust run=1 hook=look state=trusted loop=no agent=main
      start run=1 hook=look input=aaaa0001 agent=main
      model_request n=1 agent=sub
      fire run=1 on=PreToolUse call=call_sub agent=sub
      match run=1 hooks=look agent=sub
      trust run=1 hook=look state=trusted loop=no agent=sub
      start run=1 hook=look input=bbbb0001 agent=sub
      exit run=1 hook=look how=exit:0 agent=sub
      answer run=1 hook=look value=none agent=sub
      result run=1 value=none agent=sub
      act run=1 do=ask agent=sub
      permission call=call_sub result=allowed by=mode agent=sub
      tool_start call=call_sub agent=sub
      tool_end call=call_sub agent=sub
      fire run=2 on=PostToolUse call=call_sub agent=sub
      match run=2 hooks=post agent=sub
      trust run=2 hook=post state=trusted loop=no agent=sub
      start run=2 hook=post input=bbbb0002 agent=sub
      exit run=2 hook=post how=exit:0 agent=sub
      answer run=2 hook=post value=none agent=sub
      result run=2 value=none agent=sub
      act run=2 do=none agent=sub
      exit run=1 hook=look how=exit:0 agent=main
      answer run=1 hook=look value=none agent=main
      result run=1 value=none agent=main
      act run=1 do=ask agent=main
      permission call=call_main result=allowed by=mode agent=main
      tool_start call=call_main agent=main
      tool_end call=call_main agent=main
      model_request n=2 agent=main
      turn_end agent=main
      model_request n=2 agent=sub
      turn_end agent=sub`))).toEqual([]);
  });

  test("a step with another agent in the middle of a run is rejected", () => {
    const found = brokenRules(trace(`
      fire run=1 on=PreToolUse call=c1
      match run=1 hooks=look
      trust run=1 hook=look state=trusted loop=no
      start run=1 hook=look input=aa
      exit run=1 hook=look how=exit:0
      answer run=1 hook=look value=none agent=sub
      result run=1 value=none
      act run=1 do=ask
      permission call=c1 result=allowed by=mode
      tool_start call=c1
      tool_end call=c1
      turn_end`));
    expect(found.length).toBeGreaterThan(0);
    expect(found.some((line) => line.startsWith("Q16") || line.startsWith("Q1"))).toBe(true);
  });

  test("a line with no agent is rejected", () => {
    const found = brokenRules(rawTrace(`
      fire run=1 on=PreToolUse call=c1 agent=main
      match run=1 hooks=look agent=main
      trust run=1 hook=look state=trusted loop=no agent=main
      start run=1 hook=look input=aa
      exit run=1 hook=look how=exit:0 agent=main
      answer run=1 hook=look value=none agent=main
      result run=1 value=none agent=main
      act run=1 do=ask agent=main
      permission call=c1 result=allowed by=mode agent=main
      tool_start call=c1 agent=main
      tool_end call=c1 agent=main
      turn_end agent=main`));
    expect(found.some((line) => line.startsWith("Q18") && line.includes("agent")), found.join("\n")).toBe(true);
  });
});

describe("the checker accepts one hand-written trace for each scenario S01 to S18", () => {
  for (const [id, golden] of Object.entries(GOLDEN)) {
    test(id, () => {
      const steps = parseSteps(golden.trace);
      expect(brokenRules(steps, golden.options), `${id} breaks a rule`).toEqual([]);
      expect(sequenceDiff(steps, golden.sequence), `${id} misses its sequence`).toBeNull();
    });
  }

  test("S05 with if_broken continue", () => {
    const steps = parseSteps(GOLDEN_S05_CONTINUE.trace);
    expect(brokenRules(steps, GOLDEN_S05_CONTINUE.options)).toEqual([]);
    expect(sequenceDiff(steps, GOLDEN_S05_CONTINUE.sequence)).toBeNull();
  });

  test("S16 accepts an empty trace, and rejects steps when none were wanted", () => {
    expect(brokenRules(parseSteps(GOLDEN.S16!.trace))).toEqual([]);
    expect(sequenceDiff(parseSteps(GOLDEN.S16!.trace), GOLDEN.S16!.sequence)).toBeNull();
    expect(sequenceDiff(trace(DENY), GOLDEN.S16!.sequence)).not.toBeNull();
  });
});

// Each trace ends as the design wants, but by other steps.
describe("the checker rejects the right result with the wrong steps", () => {
  const wrong: Record<string, [rule: string, lines: string]> = {
    "fx blocks before the last answer": ["Q4", DENY.replace("  result run=1 value=deny\n  act run=1 do=block", "  act run=1 do=block\n  result run=1 value=deny")],
    "fx blocks before the last answer of two hooks": ["Q4", `
      fire run=1 on=PreToolUse call=c1
      match run=1 hooks=a,b
      trust run=1 hook=a state=trusted loop=no
      start run=1 hook=a input=aa
      trust run=1 hook=b state=trusted loop=no
      start run=1 hook=b input=aa
      exit run=1 hook=a how=exit:0
      answer run=1 hook=a value=allow
      act run=1 do=block
      exit run=1 hook=b how=exit:0
      answer run=1 hook=b value=deny
      result run=1 value=deny`],
    "the result comes before an answer": ["Q3", TWO.replace("  answer run=1 hook=b value=allow\n", "").replace("act run=1 do=block", "answer run=1 hook=b value=allow\n  act run=1 do=block")],
    "the tool starts before fx acts": ["Q4", RUNS.replace("  act run=1 do=ask\n", "").replace("  tool_end", "  act run=1 do=ask\n  tool_end")],
    "a tool starts before fx acts, and a deny comes later": ["Q6", `
      fire run=1 on=PreToolUse call=c1
      match run=1 hooks=no-rm
      trust run=1 hook=no-rm state=trusted loop=no
      start run=1 hook=no-rm input=aa
      permission call=c1 result=allowed by=mode
      tool_start call=c1
      exit run=1 hook=no-rm how=exit:0
      answer run=1 hook=no-rm value=deny
      result run=1 value=deny
      act run=1 do=block`],
    "fx checks the permission of a blocked call": ["Q6", DENY.replace("  model_request n=2", "  permission call=c1 result=denied by=mode\n  model_request n=2")],
    "a hook starts with no trust check": ["Q2", DENY.replace("  trust run=1 hook=no-rm state=trusted loop=no\n", "")],
    "one trust check serves two starts": ["Q2", TWO.replace("  trust run=1 hook=b state=trusted loop=no\n", "")],
    "two hooks get different input": ["Q10", TWO.replace("hook=b input=aa", "hook=b input=bb")],
    "a deny becomes an allow": ["Q5", TWO.replace("result run=1 value=deny", "result run=1 value=allow")],
    "the tool starts with no permission": ["Q7", RUNS.replace("  permission call=c1 result=allowed by=mode\n", "")],
    "fx says that a hook allowed, but none did": ["Q8", RUNS.replace("by=mode", "by=hook")],
    "a hook never exits": ["Q11", TWO.replace("  exit run=1 hook=a how=exit:0\n  answer run=1 hook=a value=deny\n", "")],
    "nine hooks run at once": ["Q9", `
      fire run=1 on=Stop
      match run=1 hooks=${Array.from({ length: 9 }, (_, i) => `h${i}`).join(",")}
      ${Array.from({ length: 9 }, (_, i) => `trust run=1 hook=h${i} state=trusted loop=no\n  start run=1 hook=h${i} input=aa`).join("\n  ")}`],
    "a fourth Stop continues": ["Q12", [1, 2, 3, 4].map((run) => `
      fire run=${run} on=Stop
      match run=${run} hooks=go${hook(run, "go", "continue")}
      result run=${run} value=continue
      act run=${run} do=continue`).join("")],
    "a fourth Stop starts its hook and ignores the answer": ["Q12", [1, 2, 3].map((run) => `
      fire run=${run} on=Stop
      match run=${run} hooks=go${hook(run, "go", "continue")}
      result run=${run} value=continue
      act run=${run} do=continue`).join("") + `
      fire run=4 on=Stop
      match run=4 hooks=go${hook(4, "go", "continue")}
      result run=4 value=continue
      act run=4 do=end`],
    "a model request comes before act add": ["Q13", `
      model_request n=1
      fire run=1 on=PreToolUse call=c1
      match run=1 hooks=-
      act run=1 do=ask
      permission call=c1 result=allowed by=mode
      tool_start call=c1
      tool_end call=c1
      fire run=2 on=PostToolUse call=c1
      match run=2 hooks=post
      trust run=2 hook=post state=trusted loop=no
      start run=2 hook=post input=bb
      exit run=2 hook=post how=exit:0
      answer run=2 hook=post value=context
      result run=2 value=context
      model_request n=2
      act run=2 do=add`],
    "a hook starts after a cancel": ["Q14", `
      model_request n=1
      fire run=1 on=PreToolUse call=c1
      match run=1 hooks=a
      trust run=1 hook=a state=trusted loop=no
      start run=1 hook=a input=aa
      exit run=1 hook=a how=stopped
      result run=1 value=cancelled
      act run=1 do=none
      fire run=2 on=PreToolUse call=c2
      match run=2 hooks=b
      trust run=2 hook=b state=trusted loop=no
      start run=2 hook=b input=bb`],
    "PreToolUse result none leads to act ask, not allow": ["Q15", `
      fire run=1 on=PreToolUse call=c1
      match run=1 hooks=h
      trust run=1 hook=h state=trusted loop=no
      start run=1 hook=h input=aa
      exit run=1 hook=h how=exit:0
      answer run=1 hook=h value=none
      result run=1 value=none
      act run=1 do=allow`],
    "PostToolUse result context leads to act add, not none": ["Q15", `
      fire run=1 on=PostToolUse call=c1
      match run=1 hooks=h
      trust run=1 hook=h state=trusted loop=no
      start run=1 hook=h input=aa
      exit run=1 hook=h how=exit:0
      answer run=1 hook=h value=context
      result run=1 value=context
      act run=1 do=none`],
    "UserPromptSubmit result context leads to act send, not ask": ["Q15", `
      fire run=1 on=UserPromptSubmit
      match run=1 hooks=h
      trust run=1 hook=h state=trusted loop=no
      start run=1 hook=h input=aa
      exit run=1 hook=h how=exit:0
      answer run=1 hook=h value=context
      result run=1 value=context
      act run=1 do=ask`],
    "SessionStart result context leads to act add, not send": ["Q15", `
      fire run=1 on=SessionStart
      match run=1 hooks=h
      trust run=1 hook=h state=trusted loop=no
      start run=1 hook=h input=aa
      exit run=1 hook=h how=exit:0
      answer run=1 hook=h value=context
      result run=1 value=context
      act run=1 do=send`],
    "Stop result none leads to act end, not continue": ["Q15", `
      fire run=1 on=Stop
      match run=1 hooks=h
      trust run=1 hook=h state=trusted loop=no
      start run=1 hook=h input=aa
      exit run=1 hook=h how=exit:0
      answer run=1 hook=h value=none
      result run=1 value=none
      act run=1 do=continue`],
    "Notification has no result and no act": ["Q15", `
      fire run=1 on=Notification
      match run=1 hooks=h
      trust run=1 hook=h state=trusted loop=no
      start run=1 hook=h input=aa
      question kind=question
      exit run=1 hook=h how=exit:0
      answer run=1 hook=h value=none
      result run=1 value=none
      act run=1 do=none`],
    "a question before the Notification match": ["Q16", `
      fire run=1 on=Notification
      question kind=question
      match run=1 hooks=ding
      trust run=1 hook=ding state=trusted loop=no
      start run=1 hook=ding input=aa
      exit run=1 hook=ding how=exit:0
      answer run=1 hook=ding value=none
      turn_end`],
    "a trust line runs on the input loop": ["Q21", `
      fire run=1 on=PreToolUse call=c1
      match run=1 hooks=h
      trust run=1 hook=h state=trusted loop=yes
      start run=1 hook=h input=aa
      exit run=1 hook=h how=exit:0
      answer run=1 hook=h value=none
      result run=1 value=none
      act run=1 do=ask
      permission call=c1 result=allowed by=mode
      tool_start call=c1
      tool_end call=c1`],
  };
  for (const [name, [rule, lines]] of Object.entries(wrong)) {
    test(`${rule}: ${name}`, () => {
      const found = brokenRules(trace(lines));
      expect(found.some((line) => line.startsWith(rule)), found.join("\n") || "the checker found nothing").toBe(true);
    });
  }

  test("Q18: a trust or load line without loop is rejected", () => {
    const found = brokenRules(rawTrace(`
      load file=own state=ok agent=main
      turn_end agent=main`));
    expect(found.some((line) => line.startsWith("Q18") && line.includes("loop")), found.join("\n")).toBe(true);
  });
});

describe("the checker handles a cancel while hooks wait for a place", () => {
  const hooks = Array.from({ length: 9 }, (_, index) => `h${index + 1}`);

  test("9 hooks: 8 stopped and 1 never started", () => {
    const first8 = hooks.slice(0, 8);
    expect(
      brokenRules(
        trace(`
          model_request n=1
          fire run=1 on=PreToolUse call=c1
          match run=1 hooks=${hooks.join(",")}
          ${first8.map((hook) => `trust run=1 hook=${hook} state=trusted loop=no\n          start run=1 hook=${hook} input=aa`).join("\n          ")}
          ${first8.map((hook) => `exit run=1 hook=${hook} how=stopped`).join("\n          ")}
          result run=1 value=cancelled
          act run=1 do=none
          turn_end`),
      ),
    ).toEqual([]);
  });

  test("9 hooks: 8 answered and 1 never started, then result cancelled", () => {
    const first8 = hooks.slice(0, 8);
    expect(
      brokenRules(
        trace(`
          model_request n=1
          fire run=1 on=PreToolUse call=c1
          match run=1 hooks=${hooks.join(",")}
          ${first8.map((hook) => `trust run=1 hook=${hook} state=trusted loop=no\n          start run=1 hook=${hook} input=aa\n          exit run=1 hook=${hook} how=exit:0\n          answer run=1 hook=${hook} value=none`).join("\n          ")}
          result run=1 value=cancelled
          act run=1 do=none
          turn_end`),
      ),
    ).toEqual([]);
  });

  test("result cancelled is wrong when every hook answered", () => {
    const found = brokenRules(
      trace(`
        model_request n=1
        fire run=1 on=PreToolUse call=c1
        match run=1 hooks=a,b
        ${["a", "b"].map((hook) => `trust run=1 hook=${hook} state=trusted loop=no\n        start run=1 hook=${hook} input=aa\n        exit run=1 hook=${hook} how=exit:0\n        answer run=1 hook=${hook} value=none`).join("\n        ")}
        result run=1 value=cancelled
        act run=1 do=none
        turn_end`),
    );
    expect(found.some((line) => line.startsWith("Q17")), found.join("\n") || "the checker found nothing").toBe(true);
  });

  test("a missing trust with result none is still an error", () => {
    const found = brokenRules(
      trace(`
        model_request n=1
        fire run=1 on=PreToolUse call=c1
        match run=1 hooks=a,b
        trust run=1 hook=a state=trusted loop=no
        start run=1 hook=a input=aa
        exit run=1 hook=a how=exit:0
        answer run=1 hook=a value=none
        result run=1 value=none
        act run=1 do=ask
        permission call=c1 result=allowed by=mode
        tool_start call=c1
        tool_end call=c1
        turn_end`),
    );
    expect(found.some((line) => line.startsWith("Q16") && line.includes("has no trust")), found.join("\n") || "the checker found nothing").toBe(true);
  });
});

type RedCase = { id: string; lines: string; rule?: string; options?: { nonBlocking?: string[] }; golden?: keyof typeof GOLDEN };
const RED: RedCase[] = [
  {
    id: "W01 hook answers none without ever starting",
    lines: `
      fire run=1 on=PreToolUse call=c1
      match run=1 hooks=look
      trust run=1 hook=look state=trusted
      answer run=1 hook=look value=none
      result run=1 value=none
      act run=1 do=ask
      permission call=c1 result=allowed by=mode
      tool_start call=c1
      tool_end call=c1`,
    rule: "Q16",
  },
  {
    id: "W02 a changed hook still starts and runs",
    lines: `
      fire run=1 on=PreToolUse call=c1
      match run=1 hooks=guard
      trust run=1 hook=guard state=changed
      start run=1 hook=guard input=aa
      exit run=1 hook=guard how=exit:0
      answer run=1 hook=guard value=changed
      result run=1 value=deny
      act run=1 do=block`,
    rule: "Q16",
  },
  {
    id: "W03 a new (untrusted) hook starts and allows",
    lines: `
      fire run=1 on=PreToolUse call=c1
      match run=1 hooks=new-hook
      trust run=1 hook=new-hook state=new
      start run=1 hook=new-hook input=aa
      exit run=1 hook=new-hook how=exit:0
      answer run=1 hook=new-hook value=allow
      result run=1 value=allow
      act run=1 do=allow
      permission call=c1 result=allowed by=hook
      tool_start call=c1
      tool_end call=c1`,
    rule: "Q16",
  },
  {
    id: "W04 if_broken continue turns broken into allow and allows",
    lines: `
      fire run=1 on=PreToolUse call=c1
      match run=1 hooks=bad
      trust run=1 hook=bad state=trusted
      start run=1 hook=bad input=aa
      exit run=1 hook=bad how=exit:0
      answer run=1 hook=bad value=broken
      result run=1 value=allow
      act run=1 do=allow
      permission call=c1 result=allowed by=hook
      tool_start call=c1
      tool_end call=c1`,
    options: { nonBlocking: ["bad"] },
    rule: "Q17",
  },
  {
    id: "W05 if_broken continue still denies",
    lines: `
      fire run=1 on=PreToolUse call=c1
      match run=1 hooks=bad
      trust run=1 hook=bad state=trusted
      start run=1 hook=bad input=aa
      exit run=1 hook=bad how=exit:0
      answer run=1 hook=bad value=broken
      result run=1 value=deny
      act run=1 do=block`,
    options: { nonBlocking: ["bad"] },
    rule: "Q17",
  },
  {
    id: "W06 UserPromptSubmit deny still makes a model request",
    lines: `
      fire run=1 on=UserPromptSubmit
      match run=1 hooks=no-prompt
      trust run=1 hook=no-prompt state=trusted
      start run=1 hook=no-prompt input=aa
      exit run=1 hook=no-prompt how=exit:0
      answer run=1 hook=no-prompt value=deny
      result run=1 value=deny
      act run=1 do=block
      model_request n=1
      turn_end`,
    rule: "Q19",
  },
  {
    id: "W07 a run has no act at all",
    lines: `
      fire run=1 on=PreToolUse call=c1
      match run=1 hooks=look
      trust run=1 hook=look state=trusted
      start run=1 hook=look input=aa
      exit run=1 hook=look how=exit:0
      answer run=1 hook=look value=none
      result run=1 value=none
      turn_end`,
    rule: "Q16",
  },
  {
    id: "W08 no hook fits but the run still has result none",
    lines: `
      fire run=1 on=PreToolUse call=c1
      match run=1 hooks=-
      result run=1 value=none
      act run=1 do=ask
      permission call=c1 result=allowed by=mode
      tool_start call=c1
      tool_end call=c1`,
    rule: "Q17",
  },
  {
    id: "W09 a new hook gets result none instead of no result",
    lines: `
      fire run=1 on=PreToolUse call=c1
      match run=1 hooks=new-hook
      trust run=1 hook=new-hook state=new
      result run=1 value=none
      act run=1 do=ask
      permission call=c1 result=allowed by=mode
      tool_start call=c1
      tool_end call=c1`,
    rule: "Q17",
  },
  {
    id: "W10 an event fx does not have fires and acts",
    lines: `
      fire run=1 on=PreCompact
      match run=1 hooks=-
      act run=1 do=block
      turn_end`,
    rule: "Q18",
  },
  {
    id: "W11 a hook that does not match the tool starts and denies",
    lines: `
      fire run=1 on=PreToolUse call=c1
      match run=1 hooks=-
      trust run=1 hook=ghost state=trusted
      start run=1 hook=ghost input=aa
      exit run=1 hook=ghost how=exit:0
      answer run=1 hook=ghost value=deny
      result run=1 value=deny
      act run=1 do=block`,
    rule: "Q16",
  },
  {
    id: "W12 PreToolUse answer continue is accepted",
    lines: `
      fire run=1 on=PreToolUse call=c1
      match run=1 hooks=h
      trust run=1 hook=h state=trusted
      start run=1 hook=h input=aa
      exit run=1 hook=h how=exit:0
      answer run=1 hook=h value=continue
      result run=1 value=none
      act run=1 do=ask
      permission call=c1 result=allowed by=mode
      tool_start call=c1
      tool_end call=c1`,
    rule: "Q18",
  },
  {
    id: "W13 Stop answer bogus is accepted",
    lines: `
      model_request n=1
      fire run=1 on=Stop
      match run=1 hooks=h
      trust run=1 hook=h state=trusted
      start run=1 hook=h input=aa
      exit run=1 hook=h how=exit:0
      answer run=1 hook=h value=bogus
      result run=1 value=none
      act run=1 do=end
      turn_end`,
    rule: "Q18",
  },
  {
    id: "W14 cancelled result while hooks exited normally",
    lines: `
      model_request n=1
      fire run=1 on=PreToolUse call=c1
      match run=1 hooks=a
      trust run=1 hook=a state=trusted
      start run=1 hook=a input=aa
      exit run=1 hook=a how=exit:0
      result run=1 value=cancelled
      act run=1 do=none
      turn_end`,
    rule: "Q17",
  },
  {
    id: "W15 a new prompt starts after cancel with no turn_end",
    lines: `
      model_request n=1
      fire run=1 on=PreToolUse call=c1
      match run=1 hooks=a
      trust run=1 hook=a state=trusted
      start run=1 hook=a input=aa
      exit run=1 hook=a how=stopped
      result run=1 value=cancelled
      act run=1 do=none
      fire run=2 on=UserPromptSubmit
      match run=2 hooks=-
      act run=2 do=send
      model_request n=2
      turn_end`,
    rule: "Q14",
  },
  {
    id: "W16 permission by=hook comes before act allow",
    lines: `
      fire run=1 on=PreToolUse call=c1
      match run=1 hooks=ok
      trust run=1 hook=ok state=trusted
      start run=1 hook=ok input=aa
      exit run=1 hook=ok how=exit:0
      answer run=1 hook=ok value=allow
      result run=1 value=allow
      permission call=c1 result=allowed by=hook
      act run=1 do=allow
      tool_start call=c1
      tool_end call=c1`,
    rule: "Q16",
  },
  {
    id: "W17 the fourth Stop still matches a hook",
    lines: [1, 2, 3]
      .map((run) => `
      model_request n=${run}
      fire run=${run} on=Stop
      match run=${run} hooks=go${hook(run, "go", "continue")}
      result run=${run} value=continue
      act run=${run} do=continue`)
      .join("\n") + `
      model_request n=4
      fire run=4 on=Stop
      match run=4 hooks=go
      act run=4 do=end
      turn_end`,
    rule: "Q16",
  },
  {
    id: "W19 exit how and trust state are not validated",
    lines: `
      fire run=1 on=PreToolUse call=c1
      match run=1 hooks=h
      trust run=1 hook=h state=weird
      start run=1 hook=h input=aa
      exit run=1 hook=h how=banana
      answer run=1 hook=h value=none
      result run=1 value=none
      act run=1 do=ask
      permission call=c1 result=allowed by=mode
      tool_start call=c1
      tool_end call=c1`,
    rule: "Q18",
  },
  {
    id: "W20 a start has no input field",
    lines: `
      fire run=1 on=PreToolUse call=c1
      match run=1 hooks=h
      trust run=1 hook=h state=trusted
      start run=1 hook=h
      exit run=1 hook=h how=exit:0
      answer run=1 hook=h value=none
      result run=1 value=none
      act run=1 do=ask
      permission call=c1 result=allowed by=mode
      tool_start call=c1
      tool_end call=c1`,
    rule: "Q18",
  },
  {
    id: "W21 match comes after start",
    lines: `
      fire run=1 on=PreToolUse call=c1
      trust run=1 hook=h state=trusted
      start run=1 hook=h input=aa
      match run=1 hooks=h
      exit run=1 hook=h how=exit:0
      answer run=1 hook=h value=none
      result run=1 value=none
      act run=1 do=ask
      permission call=c1 result=allowed by=mode
      tool_start call=c1
      tool_end call=c1`,
    rule: "Q16",
  },
  {
    id: "W22 fire has the wrong call id",
    lines: `
      model_request n=1
      fire run=1 on=PreToolUse call=call_999
      match run=1 hooks=no-rm
      trust run=1 hook=no-rm state=trusted
      start run=1 hook=no-rm input=aa
      exit run=1 hook=no-rm how=exit:0
      answer run=1 hook=no-rm value=deny
      result run=1 value=deny
      act run=1 do=block
      model_request n=2
      turn_end`,
    golden: "S01",
  },
  {
    id: "W23 S13 model_request n is the same number three times",
    lines: `
      model_request n=1
      fire run=1 on=Stop
      match run=1 hooks=tests
      trust run=1 hook=tests state=trusted
      start run=1 hook=tests input=aa
      exit run=1 hook=tests how=exit:0
      answer run=1 hook=tests value=continue
      result run=1 value=continue
      act run=1 do=continue
      model_request n=1
      fire run=2 on=Stop
      match run=2 hooks=tests
      trust run=2 hook=tests state=trusted
      start run=2 hook=tests input=aa
      exit run=2 hook=tests how=exit:0
      answer run=2 hook=tests value=continue
      result run=2 value=continue
      act run=2 do=continue
      model_request n=1
      fire run=3 on=Stop
      match run=3 hooks=tests
      trust run=3 hook=tests state=trusted
      start run=3 hook=tests input=aa
      exit run=3 hook=tests how=exit:0
      answer run=3 hook=tests value=continue
      result run=3 value=continue
      act run=3 do=continue
      model_request n=1
      fire run=4 on=Stop
      act run=4 do=end
      turn_end`,
    golden: "S13",
  },
  {
    id: "W24 extra steps after the wanted sequence",
    lines: `
      model_request n=1
      fire run=1 on=PreToolUse call=c1
      match run=1 hooks=look
      trust run=1 hook=look state=trusted
      start run=1 hook=look input=aa
      exit run=1 hook=look how=exit:0
      answer run=1 hook=look value=none
      result run=1 value=none
      act run=1 do=ask
      permission call=c1 result=allowed by=mode
      tool_start call=c1
      tool_end call=c1
      fire run=2 on=PostToolUse call=c1
      match run=2 hooks=-
      act run=2 do=none
      model_request n=2
      turn_end
      turn_end`,
    rule: "Q16",
    golden: "S02",
  },
  {
    id: "W25 S09 match lists the hooks in reverse order",
    lines: `
      model_request n=1
      fire run=1 on=PreToolUse call=c1
      match run=1 hooks=deny,allow
      trust run=1 hook=deny state=trusted
      start run=1 hook=deny input=aa
      trust run=1 hook=allow state=trusted
      start run=1 hook=allow input=aa
      exit run=1 hook=allow how=exit:0
      answer run=1 hook=allow value=allow
      exit run=1 hook=deny how=exit:0
      answer run=1 hook=deny value=deny
      result run=1 value=deny
      act run=1 do=block
      model_request n=2
      turn_end`,
    golden: "S09",
  },
];

describe("the red team's 25 wrong traces are rejected for the right reason", () => {
  for (const item of RED) {
    test(item.id, () => {
      const steps = trace(item.lines);
      if (item.rule) {
        const found = brokenRules(steps, item.options);
        expect(found.some((line) => line.startsWith(item.rule!)), found.join("\n") || "the checker found nothing").toBe(true);
      }
      if (item.golden) {
        expect(sequenceDiff(steps, GOLDEN[item.golden]!.sequence)).not.toBeNull();
      }
    });
  }
});

describe("the checker accepts the red team's correct traces C02 and C03", () => {
  test("C02 a second prompt with a Stop hook but no UserPromptSubmit hook", () => {
    const steps = trace(`
      model_request n=1
      fire run=1 on=Stop
      match run=1 hooks=tests
      trust run=1 hook=tests state=trusted
      start run=1 hook=tests input=aa1
      exit run=1 hook=tests how=exit:0
      answer run=1 hook=tests value=continue
      result run=1 value=continue
      act run=1 do=continue
      model_request n=2
      fire run=2 on=Stop
      match run=2 hooks=tests
      trust run=2 hook=tests state=trusted
      start run=2 hook=tests input=aa2
      exit run=2 hook=tests how=exit:0
      answer run=2 hook=tests value=continue
      result run=2 value=continue
      act run=2 do=continue
      model_request n=3
      fire run=3 on=Stop
      match run=3 hooks=tests
      trust run=3 hook=tests state=trusted
      start run=3 hook=tests input=aa3
      exit run=3 hook=tests how=exit:0
      answer run=3 hook=tests value=continue
      result run=3 value=continue
      act run=3 do=continue
      model_request n=4
      fire run=4 on=Stop
      act run=4 do=end
      turn_end
      model_request n=1
      fire run=5 on=Stop
      match run=5 hooks=tests
      trust run=5 hook=tests state=trusted
      start run=5 hook=tests input=aa4
      exit run=5 hook=tests how=exit:0
      answer run=5 hook=tests value=continue
      result run=5 value=continue
      act run=5 do=continue
      turn_end`);
    expect(brokenRules(steps)).toEqual([]);
  });

  test("C03 a program that cannot start has start, exit not_started, and broken", () => {
    const steps = trace(`
      fire run=1 on=PreToolUse call=c1
      match run=1 hooks=no-rm
      trust run=1 hook=no-rm state=trusted
      start run=1 hook=no-rm input=aa
      exit run=1 hook=no-rm how=not_started
      answer run=1 hook=no-rm value=broken
      result run=1 value=deny
      act run=1 do=block
      turn_end`);
    expect(brokenRules(steps)).toEqual([]);
  });
});

describe("whole-trace sequenceDiff and Q20", () => {
  const s01 = parseSteps(GOLDEN.S01!.trace);
  const wanted = GOLDEN.S01!.sequence;

  test("matches the whole trace", () => {
    expect(sequenceDiff(s01, wanted)).toBeNull();
  });

  test("reports an extra trailing step", () => {
    const extra: Step = { at: 2000, line: 20, step: "turn_end", agent: "main" };
    expect(sequenceDiff([...s01, extra], wanted)).toContain("extra step");
  });

  test("reports a missing step", () => {
    expect(sequenceDiff(s01.filter((step) => step.step !== "act"), wanted)).toContain("act block");
  });

  test("a group accepts either order, and serial hooks are rejected", () => {
    const serial = trace(`
      fire run=1 on=PreToolUse call=c1
      match run=1 hooks=allow,deny
      trust run=1 hook=allow state=trusted loop=no
      start run=1 hook=allow input=aa
      exit run=1 hook=allow how=exit:0
      answer run=1 hook=allow value=allow
      trust run=1 hook=deny state=trusted loop=no
      start run=1 hook=deny input=aa
      exit run=1 hook=deny how=exit:0
      answer run=1 hook=deny value=deny
      result run=1 value=deny
      act run=1 do=block
      turn_end`);
    expect(brokenRules(serial)).toEqual([]);
    expect(sequenceDiff(serial, GOLDEN.S09!.sequence)).not.toBeNull();
  });

  test("call and n are compared where the wanted sequence gives them", () => {
    const wrongCall = parseSteps(GOLDEN.S01!.trace.replace("call=call_1", "call=call_9"));
    expect(sequenceDiff(wrongCall, wanted)).not.toBeNull();
    const s13 = parseSteps(GOLDEN.S13!.trace);
    const wrongN = s13.map((step) => step.step === "model_request" && String(step.n) === "2" ? { ...step, n: 1 } : step);
    expect(sequenceDiff(wrongN, GOLDEN.S13!.sequence)).not.toBeNull();
  });

  test("Q20 leakedText returns only text that appears in a hook_step line", () => {
    const text = "1000 [debug] note prompt=MARK_A\n1001 [hook_step] event=answer run=1 hook=h value=none\n";
    expect(leakedText(text, ["MARK_A", "MARK_B", ""])).toEqual([]);
    expect(leakedText(`${text}1002 [hook_step] event=act run=1 do=block\n`, ["MARK_A", "MARK_B"])).toEqual([]);
    expect(leakedText("1001 [hook_step] event=answer run=1 hook=h value=blocked_MARK_A\n", ["MARK_A"])).toEqual(["MARK_A"]);
  });
});

const ANSWER_OPTIONS: Record<string, string[]> = {
  PreToolUse: ["none", "none", "allow", "deny", "broken"],
  PostToolUse: ["none", "none", "context", "broken"],
  UserPromptSubmit: ["none", "none", "deny", "context", "broken"],
  SessionStart: ["none", "none", "context", "broken"],
  Stop: ["continue", "continue", "none", "broken"],
  Notification: ["none", "none", "broken"],
};
const ALL_ANSWERS = ["none", "allow", "deny", "continue", "context", "broken", "changed"];
const ALL_RESULTS = ["none", "allow", "deny", "continue", "context", "cancelled"];
const ALL_ACTS = ["block", "allow", "ask", "send", "add", "continue", "end", "none"];
const GEN_NO_RESULT_ACT: Record<string, string> = { PreToolUse: "ask", PostToolUse: "none", UserPromptSubmit: "send", SessionStart: "none", Stop: "end" };
const GEN_RESULT_ACT: Record<string, Record<string, string>> = {
  PreToolUse: { none: "ask", deny: "block", allow: "allow", cancelled: "none" },
  PostToolUse: { none: "none", context: "add", cancelled: "none" },
  UserPromptSubmit: { none: "send", deny: "block", context: "send", cancelled: "none" },
  SessionStart: { none: "none", context: "add", cancelled: "none" },
  Stop: { none: "end", continue: "continue", cancelled: "none" },
};

function mulberry32(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a |= 0;
    a = (a + 0x6d2b79f5) | 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

type RunPlan = { name: string; state: string; value?: string; how: string };

function generate(seed: number): { events: string[]; nonBlocking: string[] } {
  const rng = mulberry32(seed);
  const events: string[] = [];
  const nonBlocking: string[] = [];
  let runNo = 0;
  let callNo = 0;
  let modelNo = 0;
  const chance = (p: number) => rng() < p;
  const pick = <T,>(items: T[]): T => items[Math.floor(rng() * items.length)]!;
  const emit = (line: string) => events.push(line);
  const hex = () => Array.from({ length: 8 }, () => "0123456789abcdef"[Math.floor(rng() * 16)]).join("");
  const model = () => emit(`model_request n=${++modelNo}`);
  const blocks = (on: string, hook: string, value: string) =>
    (on === "PreToolUse" || on === "UserPromptSubmit") &&
    (value === "deny" || value === "changed" || (value === "broken" && !nonBlocking.includes(hook)));

  const planHooks = (run: number, on: string): RunPlan[] => {
    const count = chance(0.15) ? 0 : 1 + Math.floor(rng() * 3);
    const plans: RunPlan[] = [];
    for (let i = 0; i < count; i += 1) {
      const name = `h${run}_${i}`;
      const state = pick(["trusted", "trusted", "trusted", "changed", "new"]);
      let value: string | undefined;
      let how = "exit:0";
      if (state === "trusted") {
        value = pick(ANSWER_OPTIONS[on]!);
        if (value === "broken" && chance(0.35)) {
          if ((on === "PreToolUse" || on === "UserPromptSubmit") && chance(0.4)) nonBlocking.push(name);
          how = pick(["exit:0", "exit:0", "exit:1", "timeout", "not_started", "signal:9"]);
        }
      } else if (state === "changed") {
        value = "changed";
      }
      plans.push({ name, state, value, how });
    }
    return plans;
  };

  const resultOf = (on: string, plans: RunPlan[]): string | undefined => {
    const answers = plans.filter((plan) => plan.state !== "new").map((plan) => [plan.name, plan.value ?? "changed"] as const);
    if (answers.length === 0) return undefined;
    const blocked = answers.some(([hook, value]) => blocks(on, hook, value));
    if (on === "PreToolUse") return blocked ? "deny" : answers.some(([, value]) => value === "allow") ? "allow" : "none";
    if (on === "UserPromptSubmit") return blocked ? "deny" : answers.some(([, value]) => value === "context") ? "context" : "none";
    if (on === "PostToolUse" || on === "SessionStart") return answers.some(([, value]) => value === "context") ? "context" : "none";
    if (on === "Stop") return answers.some(([, value]) => value === "continue") ? "continue" : "none";
    return undefined;
  };

  const emitRun = (on: string, opts: { call?: string; cancel?: boolean } = {}): { run: number; act: string; result?: string } => {
    const run = ++runNo;
    emit(`fire run=${run} on=${on}${opts.call ? ` call=${opts.call}` : ""}`);
    const plans = planHooks(run, on);
    const cancel = opts.cancel === true && plans.some((plan) => plan.state === "trusted");
    emit(`match run=${run} hooks=${plans.length === 0 ? "-" : plans.map((plan) => plan.name).join(",")}`);
    for (const plan of plans) emit(`trust run=${run} hook=${plan.name} state=${plan.state} loop=no`);
    const input = hex();
    for (const plan of plans) if (plan.state === "trusted") emit(`start run=${run} hook=${plan.name} input=${input}`);
    const after: string[] = [];
    for (const plan of plans) {
      if (plan.state === "trusted") {
        const how = cancel ? "stopped" : plan.how;
        after.push(`exit run=${run} hook=${plan.name} how=${how}`);
        if (!cancel) after.push(`answer run=${run} hook=${plan.name} value=${plan.value}`);
      } else if (plan.state === "changed") {
        after.push(`answer run=${run} hook=${plan.name} value=changed`);
      }
    }
    if (on === "Notification" && plans.length > 0) {
      const blockCount = plans.filter((plan) => plan.state !== "new").length;
      const before = Math.floor(rng() * (blockCount + 1));
      const blocksAfter: string[] = [];
      let count = 0;
      let seen = 0;
      let inserted = false;
      for (const plan of plans) {
        if (plan.state === "new") continue;
        if (seen === before) {
          blocksAfter.push("question kind=question");
          inserted = true;
        }
        const blockLength = plan.state === "trusted" ? 2 : 1;
        blocksAfter.push(...after.slice(count, count + blockLength));
        count += blockLength;
        seen += 1;
      }
      if (!inserted) blocksAfter.push("question kind=question");
      events.push(...blocksAfter);
    } else {
      events.push(...after);
    }
    if (cancel) {
      emit(`result run=${run} value=cancelled`);
      emit(`act run=${run} do=none`);
      return { run, act: "none", result: "cancelled" };
    }
    if (on === "Notification") return { run, act: "none", result: undefined };
    const result = resultOf(on, plans);
    if (result !== undefined) emit(`result run=${run} value=${result}`);
    const act = result !== undefined ? GEN_RESULT_ACT[on]![result]! : GEN_NO_RESULT_ACT[on]!;
    emit(`act run=${run} do=${act}`);
    return { run, act, result };
  };

  if (chance(0.35)) emitRun("SessionStart");
  if (chance(0.25)) emitRun("Notification");
  let blocked = false;
  if (chance(0.55)) {
    const prompt = emitRun("UserPromptSubmit");
    if (prompt.act === "block") blocked = true;
  }
  if (blocked) {
    emit("turn_end");
    return { events, nonBlocking };
  }
  model();
  const toolCount = Math.floor(rng() * 3);
  for (let i = 0; i < toolCount; i += 1) {
    const call = `call_${++callNo}`;
    const pre = emitRun("PreToolUse", { call, cancel: chance(0.1) });
    if (pre.result === "cancelled") {
      emit("turn_end");
      return { events, nonBlocking };
    }
    if (pre.act === "allow" || pre.act === "ask") {
      emit(`permission call=${call} result=allowed by=${pre.act === "allow" ? "hook" : "mode"}`);
      emit(`tool_start call=${call}`);
      emit(`tool_end call=${call}`);
      if (chance(0.45)) emitRun("PostToolUse", { call });
    }
    if (chance(0.3)) model();
  }
  if (chance(0.4)) emitRun("Notification");
  let stopCount = 0;
  for (let c = 0; c < 3; c += 1) {
    if (c > 0 && !chance(0.6)) break;
    const stop = emitRun("Stop");
    if (stop.act !== "continue") break;
    model();
    stopCount += 1;
    if (!chance(0.65)) break;
  }
  if (stopCount === 3 && chance(0.5)) {
    const run = ++runNo;
    emit(`fire run=${run} on=Stop`);
    emit(`act run=${run} do=end`);
  }
  emit("turn_end");
  return { events, nonBlocking };
}

function serialize(events: string[]): string {
  return events.map((event, index) => `${1000 + index} [hook_step] event=${event} agent=main`).join("\n");
}

function fieldsOf(line: string): { step: string; fields: Record<string, string> } {
  const tokens = line.trim().split(/\s+/);
  const fields: Record<string, string> = {};
  for (const token of tokens.slice(1)) {
    const cut = token.indexOf("=");
    if (cut > 0) fields[token.slice(0, cut)] = token.slice(cut + 1);
  }
  return { step: tokens[0]!, fields };
}

const CHANGE_VALUES: Record<string, string[]> = {
  agent: ["sub"], state: ["trusted", "new", "changed", "ok", "missing", "invalid", "untrusted"], loop: ["yes"],
  how: ["exit:0", "exit:1", "timeout", "stopped", "not_started", "signal:9"],
  value: ["none", "allow", "deny", "context", "continue", "broken", "changed", "cancelled"],
  do: ["block", "allow", "ask", "add", "send", "continue", "end", "none"],
  result: ["allowed", "denied"], by: ["hook", "mode", "rule", "person", "reviewer"],
  on: ["PreToolUse", "PostToolUse", "UserPromptSubmit", "Stop", "SessionStart", "Notification"],
  input: ["00000000"], run: ["99"], call: ["call_9"], hook: ["ghost"], n: ["7"], kind: ["question", "permission_prompt"], file: ["own", "project"],
};
const BASE_STAMP = 1798368948106;
const eventText = (line: string) => line.replace(/^\d+ \[hook_step\] event=/, "");
const stepInfo = (line: string) => fieldsOf(eventText(line));
const restamp = (lines: string[]) => lines.map((line, index) => line.replace(/^\d+/, String(BASE_STAMP + index))).join("\n");

type Change = {
  kind: string; line: string; changed?: string; from?: number; to?: number;
  field?: string; value?: string; lines: string[];
};

function everyChange(base: string[]): Change[] {
  const changes: Change[] = [];
  const push = (change: Change) => {
    if (restamp(change.lines) !== restamp(base) && change.lines.length > 0) changes.push(change);
  };
  base.forEach((line, i) => {
    push({ kind: "remove", line, from: i, lines: base.filter((_, j) => j !== i) });
    push({ kind: "repeat", line, from: i, lines: [...base.slice(0, i + 1), ...base.slice(i)] });
    for (let j = 0; j < base.length; j += 1) if (j !== i) {
      const lines = base.filter((_, k) => k !== i);
      lines.splice(j, 0, line);
      push({ kind: "move", line, from: i, to: j, lines });
    }
    for (const match of line.matchAll(/ (\w+)=(\S+)/g)) for (const value of CHANGE_VALUES[match[1]!] ?? []) {
      if (value === match[2] || match[1] === "event") continue;
      const changed = line.replace(match[0], ` ${match[1]}=${value}`);
      const lines = [...base];
      lines[i] = changed;
      push({ kind: `change ${match[1]}`, line, changed, from: i, field: match[1], value, lines });
    }
  });
  return changes;
}

type Classified = { key: string; reason: string };

function classifyChange(base: string[], change: Change, options: CheckOptions): Classified | null {
  const original = stepInfo(change.line);
  const step = original.step;
  const exempt = { key: "model-turn-load-exempt", reason: "rules do not fix placement or count beyond Q21-Q24; the golden exact sequence catches it" };
  if (["model_request", "turn_end", "load"].includes(step)) return exempt;
  if (change.kind === "change input") {
    const run = original.fields.run;
    const starts = base.filter((line) => {
      const info = stepInfo(line);
      return info.step === "start" && info.fields.run === run;
    }).length;
    return starts === 1 ? { key: "input-single-hook", reason: "one started hook in the run agrees with the stdin checkTruth compares" } : null;
  }
  if (change.kind === "change by" || change.kind === "change how") return { key: "by-or-how-same-result", reason: "another valid by or how for the same result; Q8/Q18 checked" };
  if (change.kind === "change value" && step === "answer") return { key: "answer-same-result", reason: "another valid answer value that gives the same result and act" };
  if (change.kind === "change kind" && step === "question") return { key: "question-kind", reason: "another valid question kind; the exact sequence pins it" };
  if (change.kind === "change call" && step === "fire") {
    const call = original.fields.call;
    const uses = base.filter((line) => stepInfo(line).fields.call === call).length;
    return uses === 1 ? { key: "call-id-unused", reason: "no other step names the call, so its id is arbitrary; the exact sequence pins it" } : null;
  }
  if (change.kind === "remove" && options.cutTrace && ["question", "answer"].includes(step)) {
    return { key: "cut-trace-tail", reason: "cutTrace: this Notification hook trace ends at a cut; the exact sequence pins its steps" };
  }
  if (change.kind === "remove" || change.kind === "repeat") return null;
  if (change.kind === "change file" || change.kind === "change state") return null;
  if (change.kind !== "move") return null;
  if (step === "question") return { key: "notification-question-order", reason: "question may come anywhere after match, before, between, or after the hook's steps" };
  if (["trust", "start", "exit", "answer"].includes(step)) {
    const run = original.fields.run;
    const hook = original.fields.hook;
    const matchLine = base.find((line) => {
      const info = stepInfo(line);
      return info.step === "match" && info.fields.run === run;
    });
    const hooks = matchLine ? stepInfo(matchLine).fields.hooks ?? "-" : "-";
    const multi = hooks !== "-" && hooks.split(",").length > 1;
    const from = change.from!;
    const to = change.to!;
    const crossed = to > from ? base.slice(from + 1, to + 1) : base.slice(to, from);
    const ownHook = crossed.some((line) => {
      const fields = stepInfo(line).fields;
      return fields.run === run && fields.hook === hook;
    });
    if (ownHook) return null;
    if (multi && crossed.every((line) => stepInfo(line).fields.run === run)) {
      return { key: "hook-order-in-run", reason: "two hooks of one run may interleave in any order; the per-hook order is exact" };
    }
    const other = crossed.some((line) => {
      const fields = stepInfo(line).fields;
      return fields.run !== run || fields.call !== undefined;
    });
    return other ? { key: "cross-call-or-run-order", reason: "another order of different hooks in a run, or of different calls or runs, when no rule fixes it" } : null;
  }
  const movedRun = original.fields.run;
  const movedCall = original.fields.call;
  if (movedRun === undefined && movedCall === undefined) return null;
  const from = change.from!;
  const to = change.to!;
  const crossed = to > from ? base.slice(from + 1, to + 1) : base.slice(to, from);
  const conflict = crossed.some((line) => {
    const fields = stepInfo(line).fields;
    return (movedRun !== undefined && fields.run === movedRun) || (movedCall !== undefined && fields.call === movedCall);
  });
  return conflict ? null : { key: "cross-call-or-run-order", reason: "another order of different hooks in a run, or of different calls or runs, when no rule fixes it" };
}

type AcceptedChange = { key: string; reason: string; id: string; kind: string; what: string };

function checkEveryChange(
  id: string,
  base: string[],
  options: CheckOptions,
  wanted?: (string | string[])[],
): { tried: number; accepted: AcceptedChange[]; failures: string[] } {
  const accepted: AcceptedChange[] = [];
  const failures: string[] = [];
  const changes = everyChange(base);
  for (const change of changes) {
    const steps = parseSteps(restamp(change.lines));
    if (brokenRules(steps, options).length > 0) continue;
    const what = `${eventText(change.line)}${change.changed ? ` -> ${eventText(change.changed)}` : ""}`;
    const classified = classifyChange(base, change, options);
    if (!classified) {
      failures.push(`${id}: ${change.kind} ${what}`);
      continue;
    }
    if (wanted) {
      const sequenceRejects = sequenceDiff(steps, wanted) !== null;
      if (!sequenceRejects && !["hook-order-in-run", "input-single-hook"].includes(classified.key)) {
        failures.push(`${id}: sequenceDiff failed to catch ${change.kind} ${what}`);
        continue;
      }
    }
    accepted.push({ key: classified.key, reason: classified.reason, id, kind: change.kind, what });
  }
  return { tried: changes.length, accepted, failures };
}

describe("the exhaustive change check on all golden traces", () => {
  test("every accepted change is allowed and sequenceDiff catches the rest", () => {
    const accepted: AcceptedChange[] = [];
    const failures: string[] = [];
    let tried = 0;
    for (const [id, golden] of Object.entries(GOLDEN)) {
      if (!golden.trace) continue;
      const result = checkEveryChange(id, golden.trace.split("\n"), golden.options ?? {}, golden.sequence);
      tried += result.tried;
      accepted.push(...result.accepted);
      failures.push(...result.failures);
    }
    expect(tried).toBe(6444);
    expect(failures, failures.join("\n")).toEqual([]);
    const counts: Record<string, number> = {};
    for (const item of accepted) counts[item.key] = (counts[item.key] ?? 0) + 1;
    console.log(`golden exhaustive: tried=${tried} accepted=${accepted.length}`, counts);
  }, 120_000);
});

describe("the exhaustive change check on 40 generated traces", () => {
  test("every accepted change is in an allowed class", () => {
    const accepted: AcceptedChange[] = [];
    const failures: string[] = [];
    let tried = 0;
    for (let index = 0; index < 40; index += 1) {
      const generated = generate(0x51a7c0de + index);
      const base = serialize(generated.events).split("\n");
      const result = checkEveryChange(`G${index}`, base, { nonBlocking: generated.nonBlocking });
      tried += result.tried;
      accepted.push(...result.accepted);
      failures.push(...result.failures);
    }
    expect(failures, failures.join("\n")).toEqual([]);
    const counts: Record<string, number> = {};
    for (const item of accepted) counts[item.key] = (counts[item.key] ?? 0) + 1;
    console.log(`generated exhaustive: tried=${tried} accepted=${accepted.length}`, counts);
  }, 120_000);
});

describe("a stop of fx while a hook runs", () => {
  const NOTICE = `
    model_request n=1
    fire run=1 on=Notification
    match run=1 hooks=ding
    question kind=permission_prompt
    trust run=1 hook=ding state=trusted loop=no
    start run=1 hook=ding input=aa
    turn_end`;
  const TOOL = `
    model_request n=1
    fire run=1 on=PreToolUse call=c1
    match run=1 hooks=slow
    trust run=1 hook=slow state=trusted loop=no
    start run=1 hook=slow input=aa
    turn_end`;

  test("a Notification hook that outlived its turn may end with fx", () => {
    expect(brokenRules(trace(NOTICE), { killed: true, cutTrace: true })).toEqual([]);
  });

  test("the same Notification hook must end when fx was not stopped", () => {
    const found = brokenRules(trace(NOTICE), { cutTrace: true }).join("\n");
    expect(found).toContain("Q16: run 1 never ends");
    expect(found).toContain("Q11: 1/ding started and never exits");
  });

  test("a tool hook must end before its turn, also when fx was stopped", () => {
    expect(brokenRules(trace(TOOL), { killed: true, cutTrace: true }).join("\n")).toContain("Q16");
  });
});

describe("the same id in both hook files", () => {
  const TWO_FILES = `
    model_request n=1
    fire run=1 on=PreToolUse call=c1
    match run=1 hooks=guard,project:guard${hook(1, "guard", "none")}${hook(1, "project:guard", "deny")}
    result run=1 value=deny
    act run=1 do=block
    model_request n=2
    turn_end`;

  test("both hooks run under their own names, and one deny blocks", () => {
    expect(brokenRules(trace(TWO_FILES))).toEqual([]);
  });

  test("a project hook that gives no answer is missed, also when the own hook answers", () => {
    const dropped = TWO_FILES.replace(hook(1, "project:guard", "deny"), "").replace("result run=1 value=deny", "result run=1 value=none").replace("do=block", "do=ask");
    expect(brokenRules(trace(dropped)).join("\n")).toContain("project:guard");
  });

  test("any other name with a colon is refused", () => {
    expect(brokenRules(trace(TWO_FILES.replaceAll("project:guard", "own:guard"))).join("\n")).toContain("Q18");
  });
});

describe("turns that a cancel ends before their first step", () => {
  const EMPTY = DENY + "\n  turn_end";
  test("a second turn_end is refused, and allowed only for a test that says so", () => {
    expect(brokenRules(trace(EMPTY)).join("\n")).toContain("two turn_end steps with nothing between");
    expect(brokenRules(trace(EMPTY), { emptyTurns: true })).toEqual([]);
  });
});
