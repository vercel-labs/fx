# Durable libfx models

One model per safety boundary of durable libfx sessions (`sdk/engine.js`). Each
checks the protocol, not the code. `check.sh` runs every spec, and `mutants.py`
plants realistic bugs and requires TLC to catch each one.

| Spec | Boundary | What it proves |
|---|---|---|
| `Journal.tla` | Pipelined appends, barriers, rejected writes, crash, restore | Durable plus in-flight is exactly what the kernel sent, in order; the kernel only passes a durable barrier |
| `ToolReplay.tla` | Intent before effect, `replay: "safe" \| "never"`, crash anywhere | A never tool runs at most once and only after its durable intent |
| `ParallelBatch.tla` | Parallel by default, `writes: true` as a fence, results in model order | A writer never overlaps another call, and nothing passes a writer |
| `Fencing.tla` | Two processes on one World log with conditional appends | One intent, one outcome, one run across processes |
| `Inbox.tla` | Prompts, steers, and follow-ups through the journal; withdraw | A resolved promise means durable, and each input is placed once |
| `Resumption.tla` | Resuming a turn a crash cut off, including after its reply was saved | fx never asks, every crash of an open turn is resumed, the model is told, a saved reply is delivered without asking the model again, and `turn.result` waits for the turn's durable end |
| `SnapshotTail.tla` | `load()` returning a snapshot plus the events after it | Snapshots only cover durable events, and restore replays the tail exactly once |

Every spec also checks `TypeOK`.

```sh
./check.sh                   # all specs
./check.sh Journal Fencing   # some specs
./mutants.py                 # every planted bug caught, every witness reached
./mutants.py ParallelBatch   # checks for one spec
```

`Resumption.tla` also covers a turn that yielded: a turn carries one resume
notice however often it resumes, keeps it where the model first saw it, and
gets none for a yield. `Resumption-each.cfg` (a notice per resume) and
`Resumption-moved.cfg` (the notice moved to the end) must fail.

`Resumption.tla` also holds the crash-loop guard. A turn below three abrupt
deaths resumes and saves `turn_resumed` before any rerun or request; at three
abrupt deaths the turn ends with `crash_loop` and is never resumed, rerun, or
sent again; a yield does not count (`FirstCrashResumes`, `CrashLoopStops`).

`ResumptionTrace.tla` replays what real libfx did through `Resumption.tla`'s
actions. `tests/tla/drivers/durable/resume_notice.ts` generates its
`ResumptionObserved` module from libfx processes it runs, crashes, and fences.
