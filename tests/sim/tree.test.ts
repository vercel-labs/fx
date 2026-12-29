// The tree check must fail for each way that a turn can go wrong.
import { expect, test } from "bun:test";
import type { Seen } from "./fx";
import { compare } from "./tree";

const log = (name: string, data: object): Seen => ({ at: 0, room: "trace", name, data, log: `1798425439951 [x] event=${name}` });
const at = { turn_id: "1", step_id: "1" }, call = { ...at, call_id: "call_1" };
const good = [
  log("prompt_start", { turn_id: "1" }),
  log("step_begin", { ...at, step_index: "1" }),
  log("synced_before_send", at),
  log("after_request_send", at),
  log("tool_call", { ...call, name: "shell" }),
  log("permission_decision", { ...call, decision: "once" }),
  log("execution_start", call),
  log("prompt_finish", { turn_id: "1" }),
];
const expected = `
  turn
    step 1
      chat saved
      request sent
      tool shell
        permission: once
        tool starts
    turn ends
`;
const without = (n: number) => good.filter((_, i) => i !== n);
const swapped = (a: number, b: number) => good.map((e, i) => (i === a ? good[b]! : i === b ? good[a]! : e));

test("the right turn passes, and an unknown log line changes nothing", () => {
  expect(compare(good, expected)).toBeUndefined();
  expect(compare([...good, log("something_new", at)], expected)).toBeUndefined();
});
test("a missing step fails", () => expect(compare(without(2), expected)).toContain("-     chat saved   <- fx did not do this"));
test("a step in the wrong order fails", () => expect(compare(swapped(5, 6), expected)).toContain("fx did this"));
test("one step too many fails, and shows its log line", () => {
  const twice = compare([...good.slice(0, 4), good[3]!, ...good.slice(4)], expected);
  expect(twice).toContain("+     request sent   <- fx did this");
  expect(twice).toContain("log: [x] event=after_request_send");
});
test("a step of a tool call that never began fails", () => expect(compare(without(4), expected)).toContain('"permission: once" has no call'));
test("a subagent's steps stay in its own turn, also when both run at once", () => {
  const child = good.map((e) => ({ ...e, data: { ...e.data, turn_id: "2", step_id: e.data.step_id && "2", subagent_id: "1" } }));
  const mixed = good.flatMap((e, i) => [e, child[i]!]);
  expect(compare(mixed, expected + expected.replace("turn", "subagent turn"))).toBeUndefined();
});
