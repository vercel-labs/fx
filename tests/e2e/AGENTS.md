# tests/e2e

E2E here means a behavior check: the user does X and sees Y.

Each check runs the release build of fx the way a user does: the TUI in tmux, `fx` and `fx ask` with arguments, or ACP from an editor. A fake model server gives scripted answers, so every run gives the same result. A real model is never used here; model quality is checked in `tests/evals/`.

A check observes only what comes out: the screen, the output, what fx sent to the model, the saved session, files, running processes, and the exit code. It never calls code inside fx to decide whether fx works.

Why fx is tested this way: `tests/AGENTS.md`, "How fx is tested".

## When to write one

- **A new feature:** one check for each scenario in the task, proving it exactly as written.
- **A bug fix where the user saw the wrong thing:** one check with the exact steps of the report. It must fail before the fix (RULES V2).
- **A change with no change in behavior,** such as moving or renaming code: no new check. Run the existing checks for the area you touched.
- **The check belongs in another folder** when the feature or bug is about:

| About | Folder |
|---|---|
| the exact cells on the screen, or a frame while drawing | `tests/screens/` |
| a crash, a kill, or a restart | `tests/durability/` |
| a slow, cut, or failing network | `tests/network/` |
| saved files from an older or newer fx | `tests/compat/` |
| an attack, a leaked secret, or a path out of the workspace | `tests/security/` |
| how well a real model works | `tests/evals/` |
| a pure function and its laws | next to the code, in `src/<module>/` |

If that folder does not exist yet, stop and ask (RULES W2).

## The workflow, in order

Never work blind: keep fx's trace for every run, from the first repro to the last check. Set `FX_TRACE_LOG` to a file, and `FX_TRACE_SCOPES` to the area you study.

For a bug:

1. Reproduce it from the outside first, with the trace on: run the release build through the exact steps of the report until you see the failure (RULES V7).
2. Read the trace, and find the step where fx went wrong, before you change any code.
3. Write the check with the report's steps. The check runs fx with the trace on, and shows the trace's path when it fails.
4. Run it on the code before your fix. It must fail, for the reason the report names, not another one (RULES V4). The trace shows that reason.
5. Fix the code.
6. Run the check again. It must pass.
7. Run the other checks your change can affect (RULES V8).

For a feature: the same order from step 3, with one check for each scenario in the task. Each check fails before the feature exists, and passes after.

## Run

```sh
zig build -Doptimize=ReleaseSafe                       # the release build; checks run ./zig-out/bin/fx
cd tests/e2e && bun install --frozen-lockfile
FX_SOUND=0 bun test <file>.test.ts                     # one file
FX_SOUND=0 bun test <file>.test.ts -t '<test name>'    # one test
bun test ci-shards.test.ts                             # the CI wiring check
```

CI runs every file on each PR, split into 12 parts, each file in its own process. A failed file runs once more; a file that passes only the second time is a race to fix, not a pass.

## Write one

1. Give the check its own profile with `createIsolatedTestHome()`, and remove it at the end with `cleanupIsolatedTestHome()`. A check never reads or writes your `~/.fx`.
2. Start a fake model: `startFakeGateway()` or `startDynamicFakeGateway()` from `tmux-helpers.ts`, or the builders in `fixtures/chat-completions.ts`. Nothing leaves the machine.
3. Start fx only through the helpers: `runFx()`, `TmuxSession`, or a function of `fx-spawn.ts`. Give fx only the environment names the check sets; the helpers add the rest.
4. Turn the trace on: set `FX_TRACE_LOG` to a file in the check's profile.
5. Wait for what the user sees: `waitForText()`, `waitForStableGrid()`, `waitForComposer()`, or `waitForSessionEnd()`. Before you read the saved session or send the next message after a reply, use `waitForReplyAndTurnEnd()`: a reply's text can show before its turn ends.
6. Check only what comes out (see the top of this file).
7. Add to the closest existing file first. A new file goes at the root of `tests/e2e/`, named `<area>.test.ts` (`tui-<area>.test.ts` for terminal flows), with its CI entries in the same change: a weight in `ci-shard-weights.json`, a weight in `macos-shard-weights.json`, and an entry in `macos-platform-tests.json` when it differs by platform. The wiring check names any missing entry.

## Never

- Never use a real model or a real network service.
- Never use a fixed wait as proof. A fixed wait may only pace input; wait for what the user sees (RULES V6).
- Never copy your shell's environment into fx, such as `{ ...process.env }`. The helpers refuse it.
- Never use your own tmux server. Run tmux only through `tmux-helpers.ts`. When tmux is missing, skip the terminal check with `test.skipIf(!tmuxAvailable())`; do not fail it.
- Never put a check in a subfolder. CI runs only the `*.test.ts` files at the root of `tests/e2e/`.
- Never play sound. Keep `FX_SOUND=0`. On macOS, run named files only: never run the full E2E suite, the TUI glob, `notifications.test.ts`, or `tui-command-permissions.test.ts` locally, because tests in those files can enable sound despite `FX_SOUND=0` and overload the machine. Leave them to Linux CI.
- Never put personal data in fixtures. Use `/Users/example/` for home paths, and no credentials; `scripts/check-public-surface.sh` rejects them.
- Never change, skip, or loosen a scenario or an existing check to make it pass (RULES M2). If one seems wrong, stop and ask.

## Before you finish

- Run your file, and every other file for the area you touched.
- After you add, remove, or rename a file, run the wiring check: `bun test ci-shards.test.ts`.
- In the PR, show: which checks ran; that each new check failed before the change and passes after, with its trace; and what the checks do not cover (RULES V8).
