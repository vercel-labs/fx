# AGENTS.md

Instructions for work under `tests/`. They supplement the repository-level `AGENTS.md`, which still owns the readiness rules, CI gates, and Zig conventions.

`tests/` holds the checks that run against the built binary or against a model of its design. Unit tests do not live here: Zig tests stay inline in the `src/` file they cover.

## Where a test belongs

Pick the lowest layer that proves the behavior, and extend the closest existing file before creating a new one.

| What you are proving | Where it goes |
| --- | --- |
| A parser, policy, reducer, formatter, or state transition | An inline `test` block in the owning `src/` file |
| Terminal cells, wrapping, cursor, scroll, or resize | `src/ui/resize_tests.zig` or a VT test in the owning UI file |
| CLI, ACP, or TUI behavior of the built binary | A root `tests/e2e/*.test.ts` file; terminal flows use `tui-*.test.ts` |
| fx against the official MCP client conformance suite | `tests/e2e/conformance/`, an isolated npm project |
| Evidence tooling for terminal rendering bugs | `tests/e2e/render-lab/` |
| A rendering, terminal, ACP, or session bug that came back, replayed through the built fx across chunk boundaries | A case in `tests/e2e/real-path-corpus/`, which its README describes |
| Task quality or tool choice with real models | `tests/evals/` |
| Saved inputs for a fuzz test | `tests/fuzz/corpus/<target>/`, with the target listed in `tests/fuzz/targets.json` |
| A protocol or crash-safety design, checked with TLC | A folder under `tests/tla/` named after the module it models |
| libfx SDK behavior | `sdk/tests/`, which `sdk/AGENTS.md` owns |
| Startup latency or memory | `benchmarks/` |

## Layout

```text
tests/
├── e2e/                   deterministic runtime tests, run on every pull request
│   ├── *.test.ts          one file per feature area, all at this level
│   ├── *.ts               shared helpers, such as tmux-helpers.ts and tui-render-assertions.ts
│   ├── fixtures/          fake servers, MCP servers, and recorded captures
│   ├── conformance/       MCP conformance package, run with npm
│   ├── session-compat/    sessions written by this build and the last stable release open in both;
│   │                      run.sh downloads the release, and session-compat.yml runs it
│   ├── real-path-corpus/  fixed cases from past bugs, each asserting the screen and the saved session;
│   │                      real-path-corpus.yml runs the cases a change covers
│   └── render-lab/        rendering evidence tool
├── evals/                 model-backed evals, run only on request
├── fixtures/
│   ├── response-language/ requests.json: the English and other-language requests that the
│   │                      response language driver runs through fx ask
│   └── v1-sessions/       sessions the v0.0.14 release saved, which the converter's tests copy;
│                          generate.ts rebuilds them and manifest.json lists them
├── fuzz/
│   ├── targets.json       every fuzz test, for zig build fuzz and the nightly Fuzz workflow
│   └── corpus/<target>/   saved inputs that zig build test replays; CONTRIBUTING.md explains them
└── tla/                   TLA+ models, their checkers, and their Bun drivers
    ├── session_manager/   one folder per model area, named after the module it describes,
    ├── mcp/               each with a check.sh; tla/README.md lists them all
    ├── ...
    ├── lib/               tlc.sh, tlc.py, and run-tlc.sh: find TLC and run configs with their verdicts
    └── drivers/           Bun drivers that run real code and have TLC check each run
        ├── lib/           tlc.ts and context.ts, shared by every driver
        └── <area>/        one folder per model area
```

Only files that end in `.test.ts` at the root of `tests/e2e/` are E2E tests. CI discovers them there and nowhere else, so a test in a subfolder never runs in CI.

## Write an E2E test

- Build first with `zig build`. Tests run `zig-out/bin/fx` through `FX_BIN` from `tests/evals/eval-helpers.ts`, never an installed `fx`.
- Give every test its own profile with `createIsolatedTestHome()` and remove it with `cleanupIsolatedTestHome()`. A test must never read or write the developer's `~/.fx`.
- Keep the network local. Point fx at a fake model server with `startFakeGateway()` or `startDynamicFakeGateway()` from `tmux-helpers.ts`, or the builders in `fixtures/chat-completions.ts`.
- Start fx through `runFx()`, `TmuxSession`, or the function of `tests/e2e/fx-spawn.ts` for the process API you use: `spawnFx`, `spawnFxSync`, `execFxSync`, `bunSpawnFx`, or `bunSpawnFxSync`. `ci-shards.test.ts` fails when a file in `tests/e2e/` starts `FX_BIN`, or a path to `zig-out/bin/fx`, another way. When a test gives fx an environment, never spread `process.env` into it. For `TmuxSession`, set only the names the test needs: `buildTmuxLaunchCommand` writes every name of that environment but the credentials into a launch script in the temp directory, which stays there if the test process dies before `kill()`, so `fxChildEnv(...)` there would put the whole shell environment in that file. Give `runFx()` only the names the test sets; it builds the rest. `runFx()` and `TmuxSession` refuse `fxChildEnv`'s output, and so do `fxChildEnv`, `fxEnvChanges`, and `fxPaneEnvArgs` as the names the test sets; that output carries a symbol mark that a spread such as `{ ...fxChildEnv(...), NAME: value }` keeps. For an `fx-spawn.ts` function, build the environment with `fxChildEnv({ ... })` from `tests/evals/eval-helpers.ts`, or set only the names the test needs. `fxChildEnv`, `runFx()`, and `TmuxSession` remove every name in `DEFAULT_UNSET_ENV_KEYS` from the inherited environment, which includes the environment of a long-lived tmux server: the credentials, the `FX_TEST_*` gateway, upgrade, and hold variables, `FX_PERMISSION_MODE`, `FX_HOME`, and a developer's terminal recording and MCP bridge variables (`FX_DEBUG_RECORD`, `FX_DEBUG_REVIEW_RECORD`, `FX_RECORD`, `FX_MCP_CALL_SOCKET`, and the rest of the list). A name the test sets itself still reaches fx. `runFx()`, `TmuxSession`, each `fx-spawn.ts` function, and `fxChildEnv`, `fxEnvChanges`, and `fxPaneEnvArgs` refuse a copy of `process.env`, such as `{ ...process.env }`: every test process sets `FX_TEST_RUNNER_CANARY`, a name on that list that fx never reads and no test sets, so an environment that carries it is a copy, on every machine. A test's own value of a listed name passes, even when the developer's shell holds the same value. `runFx()` keeps the credentials, because evals and live tests run on the developer's key; an `fx-spawn.ts` function keeps them with `keepCredentials: true`. An `fx-spawn.ts` function that gets no environment gives fx `fxChildEnv()`, so `fx replay` and `fx --version` need none.
- Wait for state the user can see: `TmuxSession.waitForText()`, `waitForStableGrid()`, `waitForComposer()`, or `waitForSessionEnd()`. Before you read saved state or send the next prompt after a reply, use `waitForReplyAndTurnEnd()`: a reply's text can show before its turn ends. A fixed sleep can pace input, but it does not prove the state you assert next.
- Skip, do not fail, a terminal test when tmux is missing: `test.skipIf(!tmuxAvailable())`.
- Run tmux only through `tmux-helpers.ts`: `TmuxSession` and its `run`, or `tmux`, `tmuxArgv`, `tmuxShellCommand`, and `tmuxStatus`. `tmuxShellCommand` takes the whole command as words and quotes each, and only a word after tmux's command may be shell text (`shellWord`). Each names a server of the test's own with `-L`, `TEST_TMUX_SERVER` unless the test names another, and refuses tmux's `default`, a name with a slash, and an `-L` or `-S` in the arguments before the command, so no test reaches the developer's tmux server, the default one or the one `TMUX` names. `tmux-helpers.test.ts` fails on a tmux command in `tests/` or `benchmarks/` that does not go through them. `ci-run-files.sh` runs each file with `TMUX` unset and a `TMUX_TMPDIR` of its own, so there even a bare `tmux` reaches only that file's servers. A test cannot set this for itself: Bun does not pass a change to `process.env` to a child that it starts without an `env`. `TMUX` and `TMUX_PANE` are on `DEFAULT_UNSET_ENV_KEYS`, so an fx that a test starts outside tmux cannot run tmux commands on the developer's server; a pane keeps the two that its own server sets.
- A new test must not play sound. `TmuxSession` and the fixtures set `FX_SOUND=0`, and `fxChildEnv` sets it for a process you spawn. A tmux pane starts from the tmux server's environment, not the client's, so a pane command you build yourself takes its `env` arguments from `fxPaneEnvArgs`, as render-lab's does. Sound playback is covered only by `notifications.test.ts` and the `/sound on` test in `tui-command-permissions.test.ts`, so keep sound coverage there. The repository `AGENTS.md` explains how to run them locally.
- Fixtures are public. Use `/Users/example/` for home paths and never commit credentials. `scripts/check-public-surface.sh` rejects personal paths, real team IDs, and internal or personal project slugs.

## Wire an E2E file into CI

Every root `tests/e2e/*.test.ts` file needs these entries in the same change, and removing a file means removing them:

1. A positive integer weight in `tests/e2e/ci-shard-weights.json`: the file's run time on CI in seconds, rounded. CI splits the files into twelve shards by weight. `python3 -m scripts.e2e_shard_weights fetch <dir>` saves the shard logs of recent green runs on `main`, and `python3 -m scripts.e2e_shard_weights update <dir>` sets each weight to the file's median time in them. A file that runs longer than about 10 minutes also sets `"parts"`, as item 4 describes.
2. Exactly one classification in `scripts/pgso/corpus.json`: a training scenario, a verification scenario, or an intentional exclusion with its reason. The repository `AGENTS.md` explains how to choose. A training or verification scenario also needs a positive integer weight under `scenarios` in `scripts/pgso/shard-weights.json`: its run time in a PGSO shard in seconds. Until a PGSO run measures it, use its weight in `tests/e2e/ci-shard-weights.json`.
3. An entry in `tests/e2e/macos-platform-tests.json` when the file branches on `process.platform` or `platform()` being `darwin` or `linux`.
4. A positive integer weight in `tests/e2e/macos-shard-weights.json`, in measured macOS seconds. The pull request macOS run plans the files in `tests/e2e/macos-platform-tests.json` from it, and the scheduled full macOS run, `.github/workflows/macos-e2e.yml`, plans every file. A file too long to run twice inside one macOS shard's time limit also sets `"parts"`, such as `"parts": 2`: CI then runs its tests in that many parts, split by a hash of each test's name, and the file imports `afterEach`, `describe`, `expect`, and `test` from `./e2e-part` instead of `bun:test`.

CI runs each file in its own Bun process and tmux server through `tests/e2e/ci-run-files.sh` and retries a failure once after resetting tmux: it reruns only the failed tests by exact name (up to 20), and falls back to a whole-file retry on crashes, hook failures, unhandled errors, or unparseable output. A file that passes only on retry is reported as a warning: treat it as a race to fix, not a pass.

Check the wiring locally:

```sh
cd tests/e2e && bun test ci-shards.test.ts
python3 -m scripts.pgso.corpus --manifest scripts/pgso/corpus.json --list   # from the repository root
```

## Evals

`tests/evals/` drives the agent through `fx ask --json` against real models. It needs `AI_GATEWAY_API_KEY` or `VERCEL_OIDC_TOKEN`, makes billed calls, and varies between runs, so it is not a pull request check. Do not move a deterministic check here; put it in `tests/e2e/` with a fake gateway.

## TLA+ models

Every TLA+ spec, its TLC checker, the Bun drivers that walk code along a spec, and the design record a spec checks live in `tests/tla/`, and nowhere else. `tests/tla/README.md` lists the requirements and commands.

- Name a model's folder after the module it describes: `session_manager/` for `src/core/session_manager/`, `mcp_host/` for `src/core/mcp_host/`, and `sdk/` for libfx.
- Give each folder a `check.sh` that runs every config and exits non-zero when one misses its expected verdict. Configs that must fail, such as witnesses and planted mutations, are part of that contract, so encode their verdicts in `check.sh`. Source `../lib/tlc.sh` and list each config with its verdict for `tlc_verdicts`, rather than finding TLC yourself. A Python checker gets Java and the jar from `toolchain()` in `lib/tlc.py`.
- Put Bun drivers in `tests/tla/drivers/<area>/`. They run the code under test, from `zig-out/bin/fx` or by relative import, and have TLC check each run. Use `drivers/lib/tlc.ts` to run TLC and `drivers/lib/context.ts` for the binary, the output folder, and the `tests/e2e/` helpers. Every fx process a driver starts sets `FX_SOUND=0`. Generated output, such as `tests/tla/sdk/graphs/`, goes to the temp folder or is ignored by git.
- A model of code that has not landed says so at the top, and the drivers that need that code run only behind an explicit flag, such as `--next` or `FX_TLA_NEXT_MCP=1`. `tests/tla/README.md` lists them. Remove the flag in the change that lands the code.
- When a change alters behavior that a spec models, update the spec in the same change and run its checker. CI runs the `sdk/`, `mcp/`, `mcp_host/`, `managed_execution/`, `transcript_window/`, `subagent/`, `turn_cancel/`, `submit_gate/`, and `acp/` models, the session-write, live sessions, and accepted-input models in `session/`, and their drivers on `main` and on pull requests that change the code they cover (`scripts/detect-ci-need.sh`), the `mcp_call/` model on `main` and on pull requests labeled `ci:tla-mcp-call`, the `recovery/`, `agent_runtime/`, `agents/`, `compaction_progress/`, `live_steering/`, `talker/`, `session_usage/`, `gateway_charge/`, `gemini_usage/`, `task_snapshot/`, `acp_eof/`, `web_fetch_dns/`, `terminal_hangup/`, `cli_hangup/`, and `tui_close/` models and their drivers on every pull request (`tui_close/` runs its `design-a`, `design-b`, `mutant-a-early-uninstall`, and `mutant-a-minimal-handler` configs, and its driver drives fx in tmux), the TUI pacer's trace driver of `assistant_stream/`, `paced-trace.test.ts`, without the model's own `check.sh` or `driver.test.ts`, on every pull request, the `TerminalLifecycle` design config of `terminal/` on every pull request (it has one terminal; `TerminalLifecycle-full` with two, the `ShellSnapshot` config and the planted mutants stay local), the `session_title/` model, without its driver, and the `hooks/` model, which has no driver, on every pull request; run the others yourself.
- A new model, checker, or driver gets a row in `tests/tla/README.md`.
- CI runs the `configured_provider/` model and its drivers only on pull requests labeled `ci:tla-configured-provider` and on a dispatch of `tla-configured-provider.yml`.
- CI runs the `mods/` models (`ModStore.tla`, `ModUse.tla`, and `ModServe.tla`) and all three driver walks (`mods-walk`, `use-walk`, and `serve-walk`) on `main`, on pull requests labeled `ci:tla-mods`, and on a dispatch of `tla-mods.yml`.

## Cite tests and specs from `src/`

Code comments point readers at the test or model that pins a behavior. Keep those references stable and public.

- Cite by repository-relative path, plus the property, action, or test name, so a reader can open it without searching: ``(`tests/tla/session_manager/Wiring.tla` ParentOutlivesChildren)``.
- Cite session-manager design decisions by number, such as `(D44)`. They are defined in `tests/tla/session_manager/system-design.md`.
- Name a test by its file and test name, not by line number. Line numbers move with every edit.
- Cite only files in this repository. A reference to a local note, private harness, or file outside the tree is a dead end for every other contributor; describe the behavior instead.
- When you move or rename a test or spec, update every citation in the same change. A `git grep` for the old path should return nothing.

## Before you finish

- Run the check for what you changed: the E2E file, such as `FX_SOUND=0 bun test cli.test.ts` from `tests/e2e/`; the folder's `check.sh` under `tests/tla/`; or `zig build test` for inline Zig tests.
- After adding, removing, or renaming an E2E file, run the wiring checks above.
- Do not run the full E2E suite locally as your development loop. CI runs it on the pull request, and a passing focused run does not replace that result.
