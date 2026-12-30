---
name: testing
description: Test-first workflow for changing fx, from reproduction or spec to regression pass. Use it whenever you fix a bug, build a feature, reproduce a report, or decide between a unit test, a simulator story, an E2E test, and a TLA+ model, even when the task never says "test".
---

# Testing a change to fx

Two flows: a bug fix and a new feature. Each step ends in a gate. Do not start the next step while the gate is open: a skipped RED is how a test that can never fail gets merged.

- **RED:** the test fails, for the reason you expect. A build error, a timeout, or `ERROR` is not RED.
- **GREEN:** the same test, unchanged, passes.

`RULES.md` wins over this skill.

## Pick the layer

Use the lowest layer that can show the fault. Behavior that a user sees always gets a black-box test as well.

| The change is | Test | Home |
|---|---|---|
| A pure function: parsing, matching, formatting, a state transition | Unit test. Property test when it has an invariant | next to the code in `src/` |
| Behavior in the TUI. Also timers, restart, power loss, a lost disk, memory, CPU | Simulator story | `tests/sim/` |
| Behavior in `fx ask`, ACP, MCP, a terminal resize, or on a bad network | E2E test | `tests/e2e/` |
| A state machine with concurrent actors, retries, cancellation, or crash recovery | TLA+ model, then a driver | `tests/tla/` |

One black-box test per behavior and surface. Do not write the same scenario as a story and as an E2E test: the second one finds nothing new, and it costs CI time and can flake.

Read the `AGENTS.md` in that folder before you write the test. Maintainers own the TLA+ models: when a model is missing or wrong, stop and ask (RULES W2).

## Bug fix

Read `references/bug-example.md` first: a stale cache-warming ping, from report to PR.

```
bug report
   │
   ▼
1. REPRODUCE   black-box, on the release binary
   TUI                    → simulator story
   fx ask · ACP · MCP     → E2E test
   Gate: RED, for the reported reason
   │
   ▼
2. ROOT-CAUSE
   diff the expected against the actual execution tree
   read the trace at the first divergence
   Gate: cause named as file:line
   │
   ▼
3. PIN THE FAULT   lowest layer that shows it
   pure function          → regression unit test
   race or ordering       → TLA+ model and driver
   memory or CPU          → story with check.cost
   integration only       → the test from step 1 is enough
   Gate: RED
   │
   ▼
4. FIX
   minimal change at the root cause, not a guard at the symptom
   audit every caller of the changed code, and every sibling with the same fault
   Gate: tests from 1 and 3 GREEN, unchanged
   │
   ▼
5. REGRESSION PASS
   every story --against main, on Linux and macOS
   unit and E2E tests of each affected caller
   Gate: no new failure, no cost regression
   │
   ▼
PR: root cause, RED → GREEN output, coverage gaps
```

The test in step 1 is the reproduction. A manual session in a terminal can guide you to it, but it is not evidence that anyone can run again.

## New feature

Read `references/feature-example.md` first: who decides whether a shell command runs, one story per branch.

```
feature request
   │
   ▼
1. SPECIFY
   public surface, acceptance criteria, error behavior
   Gate: product surface approved (RULES W1)
   │
   ▼
2. MAP THE DECISION TREE
   every branch, with error, cancel, and restart paths
   Gate: each branch has an expected result, execution tree, and screen
   │
   ▼
3. MODEL   only for concurrency, retries, or crash recovery
   TLA+ model before code
   Gate: TLC passes, and every planted defect fails
   │
   ▼
4. WRITE ACCEPTANCE TESTS
   one simulator story per branch
   E2E for fx ask, ACP, MCP
   Gate: RED
   │
   ▼
5. IMPLEMENT   bottom-up
   unit tests for functions, property tests for invariants
   Gate: unit tests and acceptance tests GREEN
   │
   ▼
6. MUTATION CHECK   in a scratch worktree, never committed
   plant one defect per branch
   Gate: every defect is caught by the story of its branch
   │
   ▼
7. REGRESSION PASS
   as step 5 of a bug fix, and each new story --times 10
   Gate: no new failure, no cost regression, no flake
   │
   ▼
PR: spec, branch coverage, defects caught, coverage gaps
```

A defect that no story catches means a weak story or a missing branch. Fix the stories, not the defect.

## Commands

```sh
# Unit tests
zig build test-fx -Dtest-filter='<name>' --summary all

# The simulator: your build and main's newest dev build, side by side
zig build -Doptimize=ReleaseSafe -Dcpu=baseline
cd tests/sim && mkdir -p builds/mac
to=builds target=linux-x86_64            # on a Mac: to=builds/mac target=macos-aarch64
gzip -c ../../zig-out/bin/fx > $to/mine.gz
sha=$(curl -s https://releases.fx.sh/dev.json | jq -r .commit)
curl -sf "https://releases.fx.sh/dev/$sha/fx-$target.tar.gz" | tar xzO fx | gzip > $to/main.gz
bash image/build.sh                      # Linux only
bun run.ts <STORY-ID> --fx mine          # one story
bun run.ts --fx main,mine --against main # regression pass

# One E2E test
cd tests/e2e && FX_SOUND=0 bun test <file>.test.ts -t '<name>'
```

A story that breaks prints its execution tree with a mark at each divergence, and keeps the trace, every screen, and the model traffic in `tests/sim/out/`.

## Never

- Never fix before RED, and never edit a test to get GREEN (RULES M2, V2, V7).
- Never assert only the output when the path matters: a correct result can come from a wrong path.
- Never assert on a transient state while it happens. Record the run, wait for its terminal event, then assert on the recording.
- Never sleep to wait for work (RULES V6).
- Never delete an E2E test because a story looks equal. `tests/sim/AGENTS.md`, "Replace an E2E test", has the proof that it needs.
