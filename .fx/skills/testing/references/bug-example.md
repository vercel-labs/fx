# Worked example: a bug fix

**Report:** "I switched from Opus to Sonnet with `/model`. fx still sends Opus requests every few minutes."

This is the bug that #7456 fixed. The simulator is newer than that fix, so the story ran later: on v0.0.21 (RED), and on a build with the fix (GREEN). The output is real.

## 1. Reproduce

The report is about the TUI and about idle minutes, so it is a simulator story, not an E2E test. The story does what the user did, and nothing more:

```ts
{
  name: "WARM-3: a model change stops the ping",
  async run(fx, check) {
    fx.model.says("FIRST ANSWER");
    fx.model.says("SECOND ANSWER");
    await fx.open();
    await fx.type("one");
    await fx.shows("FIRST ANSWER");
    await fx.type("/model anthropic/claude-sonnet-5.5");
    await fx.shows("medium");
    await fx.press("Enter");
    await fx.wait(600); // ten idle minutes in the box
    await fx.look();
    check.result(`${fx.count("model.ping")} pings after the change`, fx.count("model.ping") === 0);
    await fx.type("two");
    await fx.shows("SECOND ANSWER");
    await fx.look();
    check.way("the second request went to the new model", fx.all("model.request")[1]!.data.model.includes("sonnet"));
  },
}
```

```
release  WARM-3: a model change stops the ping  BROKEN  (33 s)
  result  BROKEN  2 pings after the change
  way     ok      the second request went to anthropic/claude-sonnet-5.5
  kept    out/release-WARM-3-0: tree.txt, screens.txt, log.txt, model.txt
```

**Gate: RED for the reported reason.** Two requests to a model that the user left. The switch itself works, so the fault is not in model selection.

## 2. Root-cause

The execution tree is correct: both turns are fine. The fault is between them, so read `log.txt`, scope `cache_warming`:

```
event=armed    model=anthropic/claude-opus-5.5   generation=2
                                                 <- /model ran here, and nothing is logged
event=ping     model=anthropic/claude-opus-5.5   generation=2 ping=1
event=ping     model=anthropic/claude-opus-5.5   generation=2 ping=2
event=disarmed why=request pings=2
event=armed    model=anthropic/claude-sonnet-5.5 generation=4
```

The first divergence is a missing event: no `disarmed` when the model changes. The warmer disarms only at the next request.

**Gate: cause named.** `src/core/session/session_commands.zig:1969`, before the fix: `applyResolvedModel` replaces the model and never tells the cache warmer.

A model comparison inside the ping would hide this symptom, and leave the same fault in every other setting that changes the request.

## 3. Pin the fault

| Fault | Layer | Test |
|---|---|---|
| The planner has no "settings changed" transition | Unit, pure state machine | `cache warming stop: invalidated advances epoch, disarmed preserves epoch, and stale arm is ignored` |
| A setter does not invalidate, or invalidates without a change | Unit, per caller | `cache warming stop: session commands invalidate warming only on actual change` |
| A turn that began before the change re-arms the old request when it ends | Race, so TLA+ | `tests/tla/cache_warming/`, planted defect `cache-warming-mutation-rearm-after-reset.cfg` |

The report does not name the third fault. It comes from the question "what else can arm the warmer after the change?" A model answers that for every order of events. A story shows one order.

**Gate: RED** for each, on the old code or with the planted defect.

## 4. Fix

`SessionRuntime.invalidateCacheWarming` is the one owner. It advances an epoch and disarms. An arm that carries an old epoch is ignored, which closes the race.

Then audit the callers. Everything that changes the next request had the same omission:

- `/model` and the model picker
- `/effort`, Ctrl+T, `/fast`, `/ultrafast`
- `/provider`, `/logout`, and a team change in `/login`, where pings also kept the old credential
- ACP `session/set_config_option`

A fix in `/model` alone would close the report and leave the credential fault open.

```
fixed  WARM-3: a model change stops the ping  holds  (31 s)
  result  ok      0 pings after the change
  way     ok      the second request went to anthropic/claude-sonnet-5.5
```

**Gate: GREEN,** with no edit to a test.

## 5. Regression pass

```
$ bun run.ts --fx main,mine --against main
No new problem, compared with main.
```

The simulator cannot drive ACP, and ACP is an affected caller, so it gets an E2E test: `ACP session/set_config_option stops stale Claude cache warming on model, effort, fast, and provider changes`.

## The PR

Say what was wrong, what proves the fix, and what nobody tested. As this one would read today:

```
Root cause: applyResolvedModel (session_commands.zig) replaced the model without
disarming the cache warmer. Effort, speed, provider, logout, team, and ACP
config changes had the same omission.

RED → GREEN: WARM-3 counts 2 pings after /model on v0.0.21, and 0 with the fix.
Unit: one test per transition and per caller.
Model: rearm-after-reset fails in TLC, the design passes.
Regression: every story against main on Linux and macOS, no new problem.
Not covered: <the branches and platforms that no test reaches>
```
