# Hooks v2: the exact steps

This file is the oracle for the inside tests. The outside tests check the result, "4". These tests check that fx got there by the designed steps, "2 + 2". A run with the right result and other steps fails.

The tests run the real release build and read its trace. They never call a function inside fx, so the code can move freely, but the steps cannot change (RULES V6).

## The trace

With `FX_TRACE_LOG` set and hooks on, fx writes one line for each step, in the scope `hook_step`:

```
1798368948106 [hook_step] event=start agent=01JH2Q run=3 hook=no-rm input=5f2c9a10
```

`event` is the step. `run` is one firing of one hook event, and counts from 1 in each process. The lines are in the order in which the steps happen. No line has a prompt, a command, or a hook's text.

| Step | Fields | Meaning |
|---|---|---|
| `load` | `file` (`own`, `project`), `state` (`ok`, `missing`, `invalid`, `untrusted`), `loop` (`yes` if this is the thread that reads keys and draws, from `input_loop_guard.zig`; else `no`) | fx read a hook file |
| `fire` | `run`, `on`, `call` | The event happened |
| `match` | `run`, `hooks` (names with commas, or `-`) | The hooks that fit this event, in file order: the user's own file first, then the project file |
| `trust` | `run`, `hook`, `state` (`trusted`, `new`, `changed`), `loop` (as in `load`) | The check directly before a start |
| `start` | `run`, `hook`, `input` (first 8 hex digits of the SHA-256 of stdin) | fx starts the process. If that fails, `exit not_started` follows |
| `exit` | `run`, `hook`, `how` (`exit:0`, `signal:9`, `timeout`, `not_started`, `stopped`) | The process ended |
| `answer` | `run`, `hook`, `value` (`none`, `allow`, `deny`, `continue`, `context`, `broken`, `changed`) | What this hook said |
| `result` | `run`, `value` (`none`, `allow`, `deny`, `continue`, `context`, `cancelled`) | What all hooks said together |
| `act` | `run`, `do` (`block`, `allow`, `ask`, `send`, `add`, `continue`, `end`, `none`) | What fx does now |
| `permission` | `call`, `result` (`allowed`, `denied`), `by` (`hook`, `rule`, `mode`, `reviewer`, `person`) | The permission check |
| `tool_start`, `tool_end` | `call` | The tool |
| `model_request` | `n` | A request to the model |
| `question` | `kind` | fx shows a question to the person |
| `turn_end` | none | The turn is over |

Every line also has `agent`: the session ID of the agent that does the step. A subagent has its own ID, and it can work at the same time as the main agent. The checker reads the lines of each agent alone, as its own trace. Only Q9 and Q20 look at all lines together. A `Notification` for a subagent runs in the main agent.

## What each result leads to

fx writes no line for an event when no hook file has a hook for that event. When it has one, the run follows this table:

| Event | `result none`, or no hook fits | Other results |
|---|---|---|
| `PreToolUse` | `act ask` | `deny` > `act block`, `allow` > `act allow` |
| `PostToolUse` | `act none` | `context` > `act add` |
| `UserPromptSubmit` | `act send` | `deny` > `act block`, `context` > `act send` |
| `SessionStart` | `act none` | `context` > `act add` |
| `Stop` | `act end` | `continue` > `act continue` |
| `Notification` | no `result` and no `act` | the same |

- A run has a `result` only when at least one hook gave an `answer`. If no hook fits, or each hook that fits is new, `act` comes directly.
- A hook that fx stopped has `exit stopped` and no `answer`. The run then ends with `result cancelled`, also when no hook gave an answer, and also when another hook gave `deny` before the cancel.
- fx starts exactly the version of the hook that `trust` checked. If the file changes after `trust`, the change counts from the next run.
- In full access, the permission check is `permission allowed by=mode`.

## The exact sequences

Lines of different hooks in one run can mix, because hooks run at the same time. The order for each hook, and the order of all other steps, is exact.

**S01. A hook denies a tool**

```
model_request 1
fire PreToolUse > match no-rm > trust trusted > start > exit exit:0 > answer deny > result deny > act block
model_request 2
turn_end
```

There is no `permission`, `tool_start`, or `tool_end` for this call.

**S02. A hook has no opinion**

```
fire PreToolUse > match > trust > start > exit > answer none > result none > act ask
permission > tool_start > tool_end > fire PostToolUse ...
```

**S03. A hook allows:** as S02, with `answer allow > result allow > act allow > permission allowed by=hook`.

**S04. A hook allows, and a deny rule matches:** `act allow > permission denied by=rule`, and no `tool_start`.

**S05. A hook breaks:** `exit > answer broken > result deny > act block`. With `if_broken: "continue"`: `answer broken > result none > act ask`.

**S06. A changed hook:** `trust changed > answer changed > result deny > act block`, with no `start`.

**S07. A new hook:** `fire > match > trust new > act ask`, with no `start`, `answer`, or `result`.

**S08. No hook fits:** `fire > match - > act ask`, with no `result`.

**S09. Two hooks, one denies:** both `start` steps come before the first `result`. `result` comes after both `answer` steps.

**S10. After a tool:** `tool_end > fire PostToolUse > ... > result context > act add > model_request`. The next `model_request` waits for `act`.

**S11. A new session with a prompt**

```
load own ok > load project missing
fire SessionStart > ... > act add
fire UserPromptSubmit > ... > act send
model_request 1
```

**S12. A prompt is denied:** `fire UserPromptSubmit > ... > result deny > act block`, and no `model_request`.

**S13. Stop continues:** `fire Stop > ... > result continue > act continue > model_request`. The fourth time: `fire Stop > act end > turn_end`, with no `match` and no `start`, because fx checks the limit first.

**S14. A question to the person:** `fire Notification > match` come before `question`. `question` may come before, between, or after the `trust`, `start`, `exit`, and `answer` of the Notification hooks. The order for each hook stays exact, and there is exactly one `question` for each Notification run that has a matched hook. When a hook ends, `exit > answer none` follows, or `answer broken` with a message. There is no `result` and no `act`.

**S15. A cancel while two hooks run:** each started hook gets `exit stopped`. A matched hook that never got a place has no `trust` and no other step. Then `result cancelled > act none > turn_end`. After the cancel there is no `start`, `permission`, `tool_start`, or `model_request`.

**S16. Hooks are off:** no `hook_step` line at all.

**S17. An invalid own file:** `load own invalid > turn_end`, and no `fire` or `model_request`.

**S18. Three tool calls in one reply:** each call has its own run. The three `fire PreToolUse` steps are in the order of the calls. No `tool_start` of a call comes before the `act` of the same call. The shell commands of one reply run at the same time, so all three `tool_start` steps come before the first `tool_end`. fx takes the results in the order of the calls, and `PostToolUse` runs for each one after its own `tool_end`.

## Rules for every trace

A checker applies these to every trace of every test, also in the outside tests:

- **Q1** For one hook in one run: `trust`, `start`, `exit`, `answer`, in this order, each at most once.
- **Q2** `trust` of a hook is directly before its `start`: no other step of the same hook is between them.
- **Q3** `result` comes after the `answer` of every hook that started, and at most once in a run.
- **Q4** If a hook started, `act` comes after `result`. A run has at most one `act`.
- **Q5** On `PreToolUse` and `UserPromptSubmit`: if any `answer` is `deny`, `changed`, or a blocking `broken`, `result` is `deny`.
- **Q6** `result deny` leads to `act block`, and then the call has no `permission` and no `tool_start`.
- **Q7** Every `tool_start` has an earlier `permission allowed` for the same call.
- **Q8** `permission allowed by=hook` needs `result allow` in the run of the same call. After `act allow`, `permission` is never `by=person` or `by=reviewer`.
- **Q9** At most 8 hooks of one fx process are between `start` and `exit` at any moment.
- **Q10** All `start` steps of one run have the same `input`.
- **Q11** Every `start` has an `exit` before the trace ends, unless fx was killed with `kill -9`.
- **Q12** `Stop` has at most 3 `act continue` in one turn, from its first step to `turn_end`, and no `Stop` hook starts after the third.
- **Q13** No `model_request` comes while a run has a `fire` but no `act`, except for `Notification`.
- **Q14** After `result cancelled`, the turn has no `start`, `permission`, `tool_start`, or `model_request`.
- **Q15** `act` fits its event and `result` in the table "What each result leads to". `Notification` has no `result` and no `act`.
- **Q16** Each run is complete: `match`, then exactly one `trust` for each matched hook and for no other, then `start`, `exit`, and `answer` for each trusted hook, `answer changed` for each changed one, and nothing for a new one. Only the fourth `Stop` has no `match`. A matched hook that never got a place has no `trust` and no other step, and is allowed only when `result` is `cancelled`.
- **Q17** `result` is exactly what the answers give: on `PreToolUse`, `deny` if one blocks, else `allow` if one allows, else `none`. A broken hook with `if_broken: "continue"` counts as `none`. `result cancelled` needs at least one `exit stopped` or at least one matched hook with no `trust`.
- **Q18** Every field has a value from the table in "The trace". An unknown step, event, or value is an error.
- **Q19** After `act block` of `UserPromptSubmit`, the turn has no `model_request`.
- **Q20** The trace has no text of a prompt, a command, a tool input, or a hook's answer.
- **Q21** No `load` or `trust` line has `loop=yes`.
- **Q22** After a `load` with `state=invalid`, the turn has no `fire` and no `model_request`. Only `turn_end` follows. A bad file that is not trusted has `state=untrusted`.
- **Q23** `n` of `model_request` starts at 1 in each turn and grows by 1.
- **Q24** After the last step of a turn comes `turn_end`, unless fx was killed. Only a `Notification` hook may end later.

## The trace must not lie

A trace is only a claim. Each sequence test also checks the steps from the outside:

- the test's hook script writes the time when it starts and ends, and its stdin;
- the fake model writes the time of each request;
- the tool writes a file when it runs.

If these times do not agree with the trace, the test fails.

## The tests of the tests

The checker reads each run as a small state machine: a step that the design does not allow at that point is an error, also when no rule names it. Before any product code exists, the checker must prove that it works:

- it accepts one hand-written correct trace for each of S01 to S18;
- it rejects planted wrong traces. Each of these has the right result with the wrong steps, "1 + 3 = 4":
  - `act block` before the last `answer`
  - a tool that starts before `act`, and a deny that comes later
  - `permission` asked for a call that a hook denied
  - a `start` with no `trust`
  - `trust` once for two starts
  - hooks that run one after the other
  - different input for two hooks
  - a `model_request` before `act add`
  - a `start` after a cancel
  - a fourth `Stop` that starts its hook and ignores the answer
