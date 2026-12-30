# tests/tla

A TLA+ model is the design of a state machine, written before the code: its states, the actions that move between them, and the rules (invariants) that must always hold.

TLC, the TLA+ checker, tries every order of events the model allows, and proves that no order breaks a rule. Each model also has planted defects: small wrong versions of the design that TLC must reject. They prove that the rules catch real mistakes.

A driver then runs the release build of fx along the model, and fails on any step the model does not allow.

The model is the contract. When the code and the model disagree, the code is wrong; or the model is wrong, and then a maintainer changes it, never you.

Why fx is tested this way: `tests/AGENTS.md`, "State: TLA+ model".

## When one is needed

A new or changed state machine needs a model when any of these is true:

- more than one actor touches it: two processes, a host and a follower, a parent and a subagent, the user and the agent;
- the order of events matters: a cancel during a write, a steer during a tool call;
- it must survive a crash, restart, or upgrade;
- it retries, times out, or waits.

Not for a local variable, a pure function, or a setting read once.

Before you change code, look for a model of that area in `tests/tla/README.md`. If your change alters what a model describes, stop and ask: the model changes first, by a maintainer. If a new state machine has no model yet, stop and ask: the model comes before the code.

For a bug in an area that has a model, find which case it is:

- **The code left the model:** the model forbids what happened. Add the bug's steps to the driver, see the driver fail, then fix the code.
- **The model allowed the bug:** the model is wrong. Stop and ask (RULES W2); a maintainer fixes the model first.

## The workflow, in order

Never work blind: keep every trace. TLC's counterexample, the driver's record of each fx run, and fx's own trace (`FX_TRACE_LOG`) all go to `FX_TLA_OUT`.

1. The model comes with the approved spec, written by maintainers in `tests/tla/<area>/`: its states, actions, invariants, and planted defects.
2. Run its `check.sh`. TLC must pass on the design and fail on every planted defect. If it does not, stop and ask.
3. Write the code.
4. Write the driver. It runs the release build along the model in both directions:
   - every step fx takes is a step the model allows;
   - every action in the model is reached by at least one run.
5. Give the driver planted bugs in the code, kept as its self-check (`--self-check`), such as a skipped save or a lost cancel. The driver must fail on each one.
6. Run the driver on the real code. It must pass.
7. Run the other checks your change can affect (RULES V8).

For a bug where the code left the model: start at step 4. Add the bug's steps to the driver, see it fail on the old code (RULES V4), then fix the code.

## Run

You need Java 11 or later and `tla2tools.jar` (set `TLA2TOOLS_JAR` if it is not in `~/.local/share/tla/`), Bun for the drivers, and tmux for the terminal drivers.

```sh
zig build -Doptimize=ReleaseSafe                     # the release build the drivers run
sh tests/tla/<area>/check.sh                         # every config of the area, with its expected result
bun test ./tests/tla/drivers/<area>/                 # the area's driver
bun tests/tla/drivers/<area>/driver.ts --self-check  # the driver must catch its planted bugs
```

| Setting | Default | What it does |
|---|---|---|
| `FX_TLA_BIN` | `zig-out/bin/fx` | the fx the driver runs |
| `FX_TLA_OUT` | a folder in the system temp folder | where traces, TLC logs, and reports go |
| `FX_SOUND` | `0` | keep it at `0` |

`tests/tla/README.md` lists every area, its commands, and which ones CI runs.

## Where files go

```text
tests/tla/
├── <area>/            one folder per area, named after the module it models
│   ├── *.tla, *.cfg   the model and its configs, with planted defects (maintainers)
│   └── check.sh       runs every config; fails when one misses its expected result
├── lib/               tlc.sh and tlc.py: find Java and TLC, run configs with their expected results
└── drivers/
    ├── lib/           tlc.ts runs TLC; context.ts gives the binary, the output folder, and the tests/e2e helpers
    └── <area>/        the area's driver
```

Name the folder after the module: `session_manager/` for `src/core/session_manager/`.

## Write a driver

- Put it in `tests/tla/drivers/<area>/`. Use `drivers/lib/tlc.ts` to have TLC check each run, and `drivers/lib/context.ts` for the binary, `FX_TLA_OUT`, and the `tests/e2e/` helpers.
- Start fx the same way as a behavior check: its own profile, a fake model, and only through the helpers (`tests/e2e/AGENTS.md`, "Write one").
- Record each run as a list of model actions, and have TLC check that list against the model.
- While the code is not landed yet, the model says so at its top, and the driver runs only behind a flag such as `--next`. Remove the flag in the change that lands the code.

## Never

- Never change a model, a config, an expected result, or a planted defect (RULES M2). If one seems wrong, stop and ask.
- Never remove a planted bug from a driver's self-check, or weaken a driver's check to make it pass (RULES M2).
- Never use a real model or a real network service in a driver.
- Never use a fixed wait as proof in a driver. Wait for what the model's next action needs (RULES V6).
- Never commit generated output. TLC's state folders, traces, and reports go to `FX_TLA_OUT`, or are ignored by git.
- Never play sound. Every fx a driver starts has `FX_SOUND=0`.

## Before you finish

- Run the area's `check.sh`, its driver, and the driver's `--self-check`.
- A new driver gets its row in `tests/tla/README.md`, with its commands.
- In the PR, show: which models and drivers ran; that the driver failed on each planted bug and on the old code for a bug fix, with the traces; which model actions the runs reached; and what they do not cover (RULES V8).
