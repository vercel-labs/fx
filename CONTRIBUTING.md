# Contributing to fx

fx is open source and developed in public at [vercel-labs/fx](https://github.com/vercel-labs/fx). The fx team at Vercel maintains it and makes most changes, and pull requests from outside contributors are welcome and go through the same CI checks. Only maintainers can push branches to the repository, add labels, or start optional CI runs. Outside contributors work from a fork, and a maintainer handles those steps for them.

Code conventions live in [AGENTS.md](AGENTS.md): which module owns which behavior, how fx uses Zig 0.17, how permissions and tests are structured, and the rules coding agents follow. Read it before you change code, whether you write the change yourself or with a coding agent.

## Report a problem

Run `/feedback` inside fx to open the feedback form, or [open an issue](https://github.com/vercel-labs/fx/issues/new/choose) with the bug report template. Describe what you did, what you expected, and what happened instead. If something looks wrong in your terminal, run `/trace` to create a private diagnostic trace. Share it as a link from [fx.sh/share](https://fx.sh/share), which hides private data before upload. Or zip the trace file and attach the `.zip`; GitHub does not accept `.jsonl` files. On macOS, `/trace` copies the file itself to the clipboard, so paste it on fx.sh/share rather than in the issue. Issues are public, so review the trace and remove secrets before you post it.

Report security vulnerabilities through the [contact page](https://fx.sh/contact), not in a public issue.

## Set up a checkout

You need:

- [Zig 0.17.1](https://ziglang.org/download/), the version CI builds with. Check `zig version` before you build. Zig 0.17.0 still builds fx without a warning, but CI tests only 0.17.1, and the PGSO pipeline stops on any other version. A Zig older than 0.17 fails inside `build.zig` with errors such as `no field or member function named 'poisonCache'` that don't mention the version.
- [Bun](https://bun.sh) and [tmux](https://github.com/tmux/tmux) for the end-to-end tests.
- [hyperfine](https://github.com/sharkdp/hyperfine), if you want to run the startup benchmark locally.

The unit tests and most end-to-end tests don't call a model. To try a change that does, sign in as the [README](README.md#quick-start) describes or set `AI_GATEWAY_API_KEY`.

Clone the repository, or your fork if you're an outside contributor, and build fx:

```bash
git clone https://github.com/vercel-labs/fx.git
cd fx
zig build
./zig-out/bin/fx
```

Test your changes with `./zig-out/bin/fx` from your checkout. A bare `fx` runs whichever copy comes first on your `PATH`, which is usually an installed release that doesn't include your change.

fx keeps its settings and sessions in `~/.fx`, and on macOS it stores API keys and OAuth credentials in your Keychain. To try a change against an empty profile without touching your own, give fx a temporary home directory and turn off Keychain storage:

```bash
HOME="$(mktemp -d)" FX_DISABLE_KEYCHAIN=1 ./zig-out/bin/fx
```

Google AI Ultra plan sign-in needs the secret of fx's Google OAuth client, which is not in the repository, so a build from a checkout can use Google only with a Gemini API key. Forks and redistributions of fx must not reuse fx's OAuth client. Register your own Desktop app client in your own Google Cloud project, put its client ID in `src/core/auth/google_oauth.zig`, and give its secret to the build with `-Dgoogle-oauth-client-secret=...`, the `FX_GOOGLE_OAUTH_CLIENT_SECRET` environment variable, or a `.google-oauth-client-secret` file in the checkout. Google gives a new client plan sign-in only after it approves that client.

## Make a change

Start each change from the latest `main`, and keep each pull request to one change. Put unrelated formatting, renames, and cleanup in their own pull requests, so each one can be reviewed and reverted on its own.

Before you build a feature, answer the questions in the [Adding a Feature](AGENTS.md#adding-a-feature) section of AGENTS.md. They ask which module owns the behavior, what its typed contract is, whether it needs persistence or JSON output, which docs and tests land with it, and how its end-to-end tests are classified for PGSO. If you can't answer them yet, settle the design before you write code. Outside contributors can propose a design in an issue first.

These rules apply to every change:

- `src/main.zig` only wires runtimes together. Feature logic and state belong to the module that owns them.
- Sensitive tool behavior goes through the permission system in `src/core/permissions/permissions.zig`. Don't add a path around it.
- fx has no dependencies outside the Zig standard library. Talk to the maintainers before you add one.
- Don't commit generated state from `.fx/`, `.zig-cache/`, or `zig-out/`.
- Don't commit home-directory paths, real team IDs, or personal project slugs. `scripts/check-public-surface.sh` rejects them in CI, so use `/Users/example/` in fixtures.
- Don't document behavior that doesn't exist yet.

If a coding agent helps with your change, point it at AGENTS.md. Any prose the agent writes for your contribution, including pull request titles and descriptions, commit messages, documentation, and issues, must follow the `technical-writer` skill in `.fx/skills/technical-writer/`.

### Add or change a command, flag, or setting

Commands, flags, settings, environment variables, slash commands, and `--json` output are what people and scripts rely on, so fx gives them all one shape. Someone who knows git and the Unix command line should be able to guess what a control is called, where it goes, and which source wins when two disagree:

- Each concept has one name, written in each surface's case: `permission_mode` in settings and JSON, `--permission-mode` as a flag, and `FX_PERMISSION_MODE` as an environment variable.
- A subcommand is an action, a flag changes one run and never saves, a setting persists, and an environment variable carries context from CI, a wrapper script, or a test.
- Results go to stdout and diagnostics to stderr, `--json` fields are only added, and a usage error exits with 2.
- A rename keeps the old spelling working with a warning that names its replacement and the release that drops it.

The `fx-cli-shape` skill in `.fx/skills/fx-cli-shape/` has the full rules, the names that are already decided, and a script that lists the controls a diff adds or removes. Read it before you add, rename, or remove a control, and point your coding agent at it too. CI's `python3 -m scripts.check_cli_shape` fails when code reads an `FX_*` variable, compares a flag by hand, or parses a setting that its registries don't list. A new top-level command, a new stable environment variable, or a new project-safe setting needs a maintainer's approval in the pull request.

## Test your change

Run the tests that cover your change, build fx, and then use `./zig-out/bin/fx` to exercise the change yourself. Tests don't always start the full runtime, attach a terminal, or spawn background threads, so a passing suite can still miss a startup crash or a rendering regression. Confirm that fx didn't abort, that stderr is clean, and that the behavior matches what you'll describe in the pull request.

```bash
zig fmt src/
zig build -Doptimize=ReleaseSafe
python3 -m scripts.check_stable --run zig-out/bin/fx
zig build test
zig build -Dupdate-channel=dev
cd tests/e2e
bun install
FX_E2E_BUILD_CHANNEL=dev bun test cli.test.ts
```

`zig build` builds stable fx by default. Use `zig build -Dupdate-channel=dev` to test `experimental.*` settings. The channel you select in your profile affects upgrades only. When you add an experiment, guard its implementation and registration with `src/core/config/experiment_build.zig`'s `included` constant and add a check to `scripts/check_stable.py`. PGSO trains and verifies the stable build. In a mixed test file, prefix a dev-only test name with `[dev-experiment:<name>]` so PGSO excludes that test. The dev CI jobs run the whole file.

Zig unit tests sit in `test` blocks inside the source file they cover, and `zig build test` runs all of them. CI checks formatting with `zig fmt --check src/`. The end-to-end tests run the binary at `zig-out/bin/fx`, so build before you run them. Run only the end-to-end files that cover your change, because CI runs the whole suite on every push. The `tui-*` files drive fx inside tmux.

To compare fx builds on a coding task, use the [DeepSWE benchmark runner](benchmarks/deepswe/README.md). Its default smoke test makes no live model requests.

### Add an end-to-end test file

Every root `tests/e2e/*.test.ts` file needs an entry in the first three files below, a PGSO weight when the corpus trains or verifies it, and an entry in the last two only when it branches on the platform. CI fails when a required entry is missing or stale:

| File | Entry |
| --- | --- |
| `scripts/pgso/corpus.json` | Exactly one classification: training, verification-only, or intentional exclusion |
| `scripts/pgso/tests/test_corpus.py` | The same file in the matching training, verification, or exclusion list, in `corpus.json` order |
| `tests/e2e/ci-shard-weights.json` | A weight that balances the eight CI shards: the file's run time on CI in seconds |
| `scripts/pgso/shard-weights.json` | Needed only for a training or verification scenario: its run time in a PGSO shard in seconds, under `scenarios`. Until a PGSO run measures it, use its weight in `ci-shard-weights.json` |
| `tests/e2e/macos-platform-tests.json` | Needed only when the file branches on `process.platform` or `platform()` being `darwin` or `linux` |
| `tests/e2e/macos-shard-weights.json` | Needed for every root file: the file's macOS run time on CI in seconds, which balances the three pull request macOS shards, for the files in `macos-platform-tests.json`, and the six shards of the scheduled full macOS run (`.github/workflows/macos-e2e.yml`), for every file; `tests/e2e/ci-shards.test.ts` checks that each shard fits its time limit with one retry of its biggest file. A file too long for that sets `"parts"` and imports `describe`, `expect`, and `test` from `./e2e-part` |

The corpus drives the macOS arm64 PGSO build, which profiles fx on the training files, optimizes the code they exercise for speed, and compiles the functions they show to be cold for size. Classify a file as training when it covers common or performance-sensitive behavior. Use verification-only for correctness, recovery, security, or rare behavior that the build must pass without treating it as hot. Use an intentional exclusion only for coverage that requires a dev build, is nondeterministic, needs the network or credentials, involves sound, or tests the harness itself, and record the reason. A test added to an existing file inherits that file's classification, and removing a file means removing its entries.

### Reproduce a rendering bug

fx prints into your terminal's scrollback instead of taking over the screen, so many rendering bugs appear only at certain sizes or after a resize. Reproduce a bug at the lowest layer that catches it:

1. A Zig unit test in `src/ui/resize_tests.zig` drives the transcript renderer against an in-process virtual terminal, with no TTY or signals. These tests are the fastest and run in `zig build test`.
2. A tmux test in `tests/e2e/tui-resize.test.ts` covers bugs that need a real terminal and a real `SIGWINCH`. `tests/e2e/tmux-helpers.ts` provides `resizeWindow`, `capturePaneGrid`, and `capturePaneEscapes`.
3. A recorded tape captures a session someone has already seen go wrong. Run fx with `FX_RECORD=/tmp/bug.fxtape`, or with `FX_DEBUG_RECORD=1` to write a private tape under `~/.fx/recordings/`, then replay it without a terminal:

   ```bash
   ./zig-out/bin/fx replay /tmp/bug.fxtape
   ./zig-out/bin/fx replay /tmp/bug.fxtape --golden /tmp/bug.txt
   ```

   `--golden` writes the final screen to a file that you can check in as the expected result. `--cells` prints the final screen as JSON, with each row's styled runs, the cursor, and the terminal modes.

When a tmux test or a tape exposes a bug, reproduce it as a Zig unit test before you fix it, so the fix lands with its regression test.

### Fuzz a parser

A fuzz test is a `test` block that calls `std.testing.fuzz`. `tests/fuzz/targets.json` lists each one as a target, with its exact test name and the module that holds it. `zig build test` runs every fuzz test once on its inline seeds and on each file in `tests/fuzz/corpus/<target>/`. `zig build fuzz` builds only the fuzz tests, and with `--fuzz` Zig searches for new inputs that fail:

```bash
zig build fuzz -Dfuzz-target=sse_framing               # replay the saved inputs
zig build fuzz -Dfuzz-target=sse_framing --fuzz=200K   # try 200,000 new inputs
zig build fuzz -Dfuzz-target=sse_framing -Dfuzz-extra-input=/tmp/input   # and one more input
```

`-Dfuzz-extra-input` replays one file from outside `tests/fuzz/corpus/` as one more saved input of the target, so you can try an input without saving it. The nightly run confirms each failing input this way.

When the search finds a failure, Zig 0.17 prints `error: test '...'` but still exits with status 0, so read the output. Without a limit, `--fuzz` runs until you stop it and opens Zig's web interface.

The Fuzz workflow fuzzes each target on `main` every night for about 20 minutes, and for two minutes on a pull request that changes the fuzzing setup. When the nightly run finds a failure, it uploads the failing input as an artifact and opens an issue titled `Nightly fuzz failure: <target>`, or comments on that issue if it is already open. To fix the failure, copy the input into `tests/fuzz/corpus/<target>/` and run `zig build fuzz -Dfuzz-target=<target>` to reproduce it. That build uses Debug by default, which adds allocation stack traces to leak reports. Keep the input file in the fix's pull request, so `zig build test` replays it on every pull request after that.

A saved input holds the values the test reads from its `std.testing.Smith`, in order. For example, a test that calls `smith.slice` reads a 4-byte little-endian length and then that many bytes. Inputs that the fuzzer saves are already in this form. Inline seeds go through `@import("fuzz_seed").slices`, which writes each one in this form for a test whose first read is `smith.slice`. A seed written as a plain string would lose its first four bytes to the length. A target whose first read is `smith.slice` names the size of the buffer that slice reads into once, as a constant, and checks its saved files in a test next to its fuzz test, with `try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").<target>, <buffer_bytes>);`. Smith reads a saved length past the buffer as an empty slice, so that check refuses it. A session manager target uses `testing_corpus.expectSavedSlicesWithin` in the same way.

To add a target, write the fuzz test in the file it covers and add an entry to `tests/fuzz/targets.json`. For a target outside the session manager, also import its file in `src/fuzz_targets.zig`. Pass the seeds and saved inputs to the test with `.corpus = &(@import("fuzz_seed").slices(.{ <seeds> }) ++ @import("fuzz_corpus").<target>.*)`. The session manager imports nothing from fx, so its targets keep their seeds as files in `tests/fuzz/corpus/<target>/` and pass `.corpus = &(.{""} ++ @import("build_options").fuzz_corpus_<target>.*)`. Set `iterations` so that one round of `--fuzz` takes about 30 seconds on a developer machine. `scripts/tests/test_fuzz_nightly.py` fails when an entry names a test that doesn't exist or that `zig build fuzz` can't reach. The MCP engine in `src/mcp/` imports only the standard library, so its targets live in `src/core/mcp_host/wire_tests.zig`. A file that holds only tests, like that one, is also imported from the test block in `src/main.zig`.

### Find data races

`-Dsanitize-thread=true` builds fx and its tests with ThreadSanitizer, which reports two threads touching the same memory without synchronization. The build is slow and large, so install it to its own prefix:

```bash
TSAN_OPTIONS=halt_on_error=0:abort_on_error=0 zig build test -Dsanitize-thread=true -p /tmp/fx-tsan
```

Without those options, the sanitizer aborts a test binary once it has reported a race, so that binary's later tests don't run. The Thread Sanitizer workflow runs the unit tests this way on `main` every night and lists each race in its job summary. It reports races without failing. A sanitized suite runs slower, so a few tests that depend on timing fail in it, such as the `command_runner` tests of output read after a command exits. Those failures aren't races.

### Check startup performance

The `Startup Latency` check fails a pull request when any benchmarked command takes longer than 2 ms on the Linux CI runner. To measure before you push, run:

```bash
./benchmarks/startup.sh --quick
```

The script builds a ReleaseSafe binary and needs hyperfine. On macOS, process and dynamic-loader overhead alone can exceed 2 ms, so compare local numbers between builds instead of against the budget. To measure an interactive launch up to its first frame, `benchmarks/first_frame.py` runs several binaries under the same machine load. In this example, `/tmp/fx-before` is a build of `main`:

```bash
python3 benchmarks/first_frame.py --binary /tmp/fx-before --binary ./zig-out/bin/fx
```

### Check a TLA+ model

`tests/tla/` holds TLA+ models of fx, such as the session manager, the MCP engine and host, ACP, `/usage`, the shell tool, the workspace indexer, and libfx. Most come with Bun drivers that run the real binary and have TLC check what it did. CI runs the libfx and MCP models on `main` and on pull requests that change the code they cover; run the matching checker yourself when you change behavior that one of the others describes. You need Java and `tla2tools.jar`, and `tests/tla/README.md` lists every model and covers setup.

```bash
tests/tla/session_manager/check.sh SessionLog
tests/tla/mcp/check.sh --model Engine
bun test ./tests/tla/drivers/shell_command/
```

### Run the model evals

The evals in `tests/evals/` drive the agent through `fx ask --json` against real models and need `AI_GATEWAY_API_KEY`. They make billed model calls and their results vary between runs, so they aren't part of the pull request checks.

```bash
cd tests/evals
bun install
bun test
```

`prompt-cache-ab.test.ts` compares how two fx builds keep the provider's prompt cache through mid-session changes: a branch switch, a permission change, folder rules, a restart, and a named skill. A recording proxy keeps every request, and for each run it reports the requests that break the cached prefix, the new and cached input tokens, and whether the answers are right. It runs only when the variables name two builds and the models to try:

```bash
cd tests/evals
FX_CACHE_AB_BASELINE_BIN=/abs/path/to/base/fx FX_CACHE_AB_CANDIDATE_BIN=/abs/path/to/zig-out/bin/fx \
  FX_CACHE_AB_MODELS=anthropic/claude-haiku-5.5,openai/gpt-6.1-sol bun test prompt-cache-ab.test.ts
```

`FX_CACHE_AB_SCENARIOS` picks scenarios by name, and `FX_CACHE_AB_OUTPUT_DIR` keeps each run's requests and summary. One run per scenario varies, so compare several.

### Compare two base prompts

From the repository root, build fx and save the old prompt from the revision you want to compare. These checks use no model. The benchmark captures the first request at a local gateway and reports bytes, not tokens or cost.

```bash
zig build
git show origin/main:src/builtins/system_prompt.md > .zig-cache/baseline.md
bun test benchmarks/system_prompt.test.ts tests/evals/base-prompt-cases.test.ts
FX_SOUND=0 bun benchmarks/system_prompt.ts --baseline .zig-cache/baseline.md
```

For a billed comparison, pass one or more model IDs. Each model runs six tasks twice in fresh folders, once with the built-in prompt and once with the baseline via `--system`. The order alternates. Both sides use the same binary, so changes to tool descriptions and runtime instructions are common to both.

```bash
FX_SOUND=0 bun tests/evals/base-prompt-ab.ts .zig-cache/baseline.md "$EVAL_MODEL"
```

Use `--task fix-and-verify` before the baseline path to run only that pair per model. The script saves a copy of the code after both assertions pass. `check.passed_on_final_file` compares that copy with the expected final code. `check.exact_command` tracks a separate successful run of the requested command, so a combined shell command can pass the first check and miss the second. The strict score requires both.

Each JSON line records a task, model, variant, result and elapsed time. Compare `pass` and `fail` only for pairs where both runs finished. Other statuses indicate incomplete runs and cause a nonzero exit. Repeat the comparison before drawing conclusions about a model.

## Open a pull request

1. Sign every commit before you push it. `main` accepts only commits with verified signatures, and squash merging is turned off, so a single unsigned commit blocks the merge. GitHub explains how to set up [commit signature verification](https://docs.github.com/en/authentication/managing-commit-signature-verification/about-commit-signature-verification) with an SSH or GPG key.
2. Push your branch. Maintainers push to `vercel-labs/fx`. Outside contributors push to their fork and open the pull request against `main`.
3. Open the pull request as a draft once your focused checks pass, so CI starts on it.
4. Write the title as a plain imperative sentence, such as `Restore feedback report file clipboard`. Leave out bracketed prefixes like `[bug]`, because the type goes in a label.
5. In the description, say what changes for users or callers, why it changes, and how you verified it, including what you ran with `./zig-out/bin/fx`.

### Choose a label

Every pull request needs exactly one `type:` label before it merges. Choose the label that matches the main reason the pull request exists:

| Label | Use it when the pull request |
| --- | --- |
| `type: bug` | Fixes incorrect behavior |
| `type: feature` | Adds a new user-facing capability |
| `type: improvement` | Improves existing user-facing behavior |
| `type: docs` | Changes documentation only |
| `type: maintenance` | Changes internal tooling, dependencies, CI, or code structure without changing user-facing behavior |
| `type: release` | Prepares or repairs a release |
| `type: security` | Fixes or hardens a security boundary |

Only maintainers can add labels. Maintainers add the label when they open the pull request and update it if the scope changes. When a pull request mixes kinds of change, the label follows its main purpose. Outside contributors leave the label off, and a maintainer adds it during review. A missing label never holds a pull request in draft.

## CI checks

CI runs on every push to a pull request, including drafts. Linux x86_64 gates every change, because most fx behavior is the same on every platform. A result counts only for the exact commit it ran on, so each new push needs a new passing run.

These five checks must pass before a pull request merges:

| Check | What it runs |
| --- | --- |
| `Build & Test` | Formatting, the PGSO corpus, the public-surface, compactor-boundary, and indexer-boundary checks, the ReleaseSafe unit tests, the TLA+ model checks and drivers that run on every pull request, and the SDK package jobs, including the libfx durable-session model check when the change needs it |
| `E2E (deterministic)` | Every end-to-end file, split across twelve weighted shards, plus the MCP conformance baseline |
| `Shellcheck` | `bash -n` and `shellcheck` on the scripts listed in the job, such as `benchmarks/startup.sh` and `scripts/detect-macos-need.sh` |
| `Startup Latency` | The benchmarked CLI commands on a ReleaseSafe build, each held to 2 ms, plus the interactive performance test in `tests/e2e/tui-performance.test.ts` |
| `macOS arm64` | The macOS checks when the change needs them, and otherwise a pass without starting a macOS runner |

CI retries a failed end-to-end file once. A file that passes only on the retry gets a warning annotation, and you should investigate it as a possible race.

`scripts/detect-macos-need.sh` decides whether a change needs macOS. It runs the macOS checks when the change touches:

- A Zig file's macOS, BSD, or Linux code: a changed line that picks a path by the build's OS (such as `builtin.os.tag == .macos`, `isDarwin()`, or `std.os.linux`) or imports a darwin file, or a changed line in or next to such code, in a function or struct it is or picks, or in a function that calls it. A file named for macOS, such as `darwin_pidinfo.zig`, counts whole, and so does a file that is not UTF-8 or whose brackets do not balance. A `.macos` passed as data, a comment, or a string does not count. `scripts/zig_platform_code.py` decides
- `build.zig` or `build.zig.zon`
- The macOS signing script
- The signing tests that the macOS unit job runs, `scripts/tests/test_macos_signing.py` and `scripts/tests/test_signed_macos.py`, and every file they load, such as `scripts/compare_signed_macos.py` and the `scripts/pgso/` modules it imports
- The native SDK addon
- An end-to-end file listed in `tests/e2e/macos-platform-tests.json`
- A shared end-to-end helper that reads the platform
- A TLA+ driver that only macOS runs, one that `.github/workflows/macos.yml` names, or a local file it imports or a model it checks
- The macOS checks themselves: `.github/workflows/macos.yml`, `scripts/detect-macos-need.sh`, and the scripts and E2E runner files they use, such as `scripts/ci-diff-base.sh`, `scripts/download-tla2tools.sh`, and `tests/e2e/ci-run-files.sh`

When the detector can't read the change, the `macOS arm64` check fails instead of passing.

`scripts/detect-ci-need.sh` decides whether a pull request runs CI's six model checks. The libfx durable-session model check takes about 45 minutes in all, split over four `SDK durable model check` parts that run side by side (`scripts/sdk-model-check.sh`), and runs when the change touches:

- `sdk/`
- The SDK models in `tests/tla/sdk/` or their drivers in `tests/tla/drivers/*.mjs` and `tests/tla/drivers/sdk/`
- `scripts/sdk-model-check.sh`, which lists the parts
- The shared driver code in `tests/tla/drivers/lib/`
- The shared TLC code in `tests/tla/lib/`
- The Node-API or WebAssembly core entry point
- `src/acp/`, `src/core/hosts/`, or `src/core/session_manager/`

The `TLA+ MCP engine models and driver`, `TLA+ MCP host SignIn model`, `TLA+ MCP host other models` and `TLA+ MCP host drivers` jobs run in parallel, take 7 to 28 minutes, and run their checks when the change touches:

- `src/mcp/`, `src/core/mcp_host/`, `src/core/mcp/`, or `src/core/tool_bridge/`
- The models in `tests/tla/mcp/` or `tests/tla/mcp_host/`, their drivers in `tests/tla/drivers/mcp/`, `tests/tla/drivers/mcp_host/`, or `tests/tla/drivers/lib/`, or the state graph reader `tests/tla/drivers/graph.mjs`
- The shared TLC code in `tests/tla/lib/`, which the MCP driver's bridge runs
- The `tests/e2e/fixtures/mcp-*` servers, or the helpers those drivers load: `tests/e2e/tmux-helpers.ts` and the `tests/e2e/fixtures/held-replies.ts` it imports, `tests/evals/eval-helpers.ts`, `tests/e2e/render-lab/tape.ts`, `tests/e2e/mcp-rules-paths.ts` and the `tests/e2e/fx-spawn.ts` it imports, and `tests/e2e/conditional-guidance-oracle.ts`
- `src/core/app/app_mcp_runtime.zig`, `src/builtins/mcp.zig`, `src/core/hosts/native_keychain.zig`, or `src/core/shared/net_connect.zig`, which the host models check

The `TLA+ transcript window model` job takes about 4 minutes and runs its checks when the change touches:

- `src/ui/transcript/transcript_window*`
- The model in `tests/tla/transcript_window/` or its drivers in `tests/tla/drivers/transcript_window/`
- The driver code those drivers share: `tests/tla/drivers/lib/` and `tests/tla/drivers/graph.mjs`
- The helpers those drivers load: `tests/e2e/tmux-helpers.ts` and the `tests/e2e/fixtures/held-replies.ts` it imports, `tests/e2e/saved-sessions.ts`, and `tests/evals/eval-helpers.ts`

The `TLA+ subagent deep models`, `TLA+ subagent, turn cancel, and session models`, and `TLA+ subagent and session-write drivers` jobs run in parallel, take 10 to 14 minutes, and run their checks when the change touches:

- `src/core/subagent/`, `src/core/session/`, `src/core/agent/worker_runtime.zig`, `src/core/agent/runtime/parallel_execution.zig`, `src/core/app/app_session_runtime.zig`, `src/core/app/input_submit_runtime.zig`, `src/core/app/app_agents_runtime.zig`, `src/core/session_manager/log.zig`, `src/core/session_manager/storage.zig`, or `src/core/session_manager/session.zig`
- The models in `tests/tla/subagent/`, `tests/tla/turn_cancel/`, and `tests/tla/submit_gate/`, the session-write, live sessions, and accepted-input models in `tests/tla/session/`, or their drivers in `tests/tla/drivers/subagent/`, `tests/tla/drivers/turn_cancel/`, `tests/tla/drivers/session/write.test.ts`, `tests/tla/drivers/session/live.test.ts`, and `tests/tla/drivers/session/accepted-input.test.ts`
- The shared code in `tests/tla/lib/` and `tests/tla/drivers/lib/`, or the helpers those drivers load: `tests/e2e/tmux-helpers.ts` and the `tests/e2e/fixtures/held-replies.ts` it imports, `tests/e2e/saved-sessions.ts`, `tests/evals/eval-helpers.ts`, `tests/e2e/fixtures/mcp-modern-http.ts`, and `tests/e2e/fixtures/shared-helpers.ts`

The `TLA+ shell quiet notice model` job takes about 2 minutes and runs its checks when the change touches:

- `src/core/execution/quiet_notice.zig`, `src/core/execution/managed_execution.zig`, or `src/tools/shell/`
- The model in `tests/tla/managed_execution/` or its drivers in `tests/tla/drivers/managed_execution/`
- The shared code in `tests/tla/lib/`, `tests/tla/drivers/lib/`, and `tests/tla/drivers/graph.mjs`, or the helpers those drivers load: `tests/e2e/tmux-helpers.ts` and the `tests/e2e/fixtures/held-replies.ts` it imports, and `tests/evals/eval-helpers.ts`

The `TLA+ ACP models and drivers` job takes about 5 minutes and runs its checks when the change touches:

- `src/acp/`
- The models in `tests/tla/acp/` or their drivers in `tests/tla/drivers/acp/`
- The code those drivers share: `tests/tla/drivers/lib/` and `tests/tla/lib/`, or the helpers they load: the fake Gateway in `tests/e2e/tmux-helpers.ts` and the `tests/e2e/fixtures/held-replies.ts` it imports, `tests/evals/eval-helpers.ts`, and the saved-session helpers in `tests/e2e/saved-sessions.ts`

All six run when the change touches `build.zig`, `build.zig.zon`, `.github/workflows/ci.yml`, `scripts/detect-ci-need.sh`, `scripts/ci-diff-base.sh`, `scripts/clean-git.sh`, `scripts/download-tla2tools.sh`, or `scripts/download-verified.sh`, and on every push to `main`. When the detector can't read the change, `Build & Test` fails instead of passing.

Other workflows and benchmark jobs also report on pull requests, such as the `Examples` workflow when `examples/` changes and the `Shell command overhead` benchmark when the shell tool or the command runner changes. Only the five checks above are required to merge, but look into any check that fails. Two of the others need more explanation:

- The binary size workflow builds the Linux release targets for the pull request and its base commit on native runners, reports the size change, and smoke-tests each binary. The macOS targets are measured after the merge, on each push to `main`. Growth of 52,429 bytes (0.05 MiB) or more on a platform adds a warning. Investigate growth you can't explain.
- The macOS arm64 PGSO workflow does not run on pull requests. The release dry run runs it every night on `main`, and stable releases always run it. A change to the PGSO pipeline runs it with the command in the table below. [scripts/pgso/README.md](scripts/pgso/README.md) explains the pipeline and its acceptance gates.
- The Linux arm64 PGSO workflow, `.github/workflows/pgso-linux-arm64.yml`, runs in the same nightly release dry run. It qualifies a Linux candidate with the same sharded jobs as the macOS workflow. The stable release always runs it and ships its candidate as the Linux arm64 binary. `.github/workflows/pgso-linux-x86_64.yml` qualifies a Linux x86_64 candidate the same way, and the stable release ships it as the Linux x86_64 binary.

Other runs start only on request:

| Run | Command |
| --- | --- |
| macOS checks (branches in `vercel-labs/fx`) | `gh workflow run macos.yml --ref your-branch`, or add the `ci:macos` label |
| libfx durable-session and MCP model checks | `gh workflow run ci.yml --ref your-branch` |
| PGSO qualification | `gh workflow run pgso-macos-arm64.yml --ref your-branch` |
| Linux PGSO qualification | `gh workflow run pgso-linux-arm64.yml --ref your-branch` or `pgso-linux-x86_64.yml` |
| Live ACP suite | `gh workflow run ci.yml --ref your-branch -f acp_live=true` |
| Long-turn memory benchmark | `gh workflow run bench.yml --ref your-branch -f long_turn_memory=true` |
| Agent capacity benchmark | `gh workflow run bench.yml --ref your-branch -f agent_capacity=true` |
| libfx runtime benchmark | `gh workflow run bench.yml --ref your-branch -f libfx_runtime=true` |
| Fuzzing of one target | `gh workflow run fuzz.yml --ref your-branch -f target=<target>` |
| Unit tests with ThreadSanitizer | `gh workflow run tsan.yml --ref your-branch` |

Only maintainers can start these runs or add the `ci:macos` label, and `gh workflow run --ref` takes only branches in `vercel-labs/fx`. For a fork pull request, ask a maintainer to add `ci:macos`, and then a push or a close and reopen starts the macOS run. If CI doesn't start at all on your first pull request, a maintainer may need to approve the workflow run.

## Mark it ready for review

Mark the pull request ready when all of these hold for its current commit:

1. All five required checks passed. A queued, cancelled, skipped, or failed run doesn't count, and neither does a run on an earlier commit.
2. You ran `./zig-out/bin/fx` through the changed behavior.
3. The diff against `main` contains only the files this change needs.
4. The documentation that describes the behavior is up to date.

If CI fails, push the smallest fix to the same pull request and wait for a passing run on the new commit.

## Update the docs

Update the documentation in the same pull request as the behavior it describes:

- The `--help` output comes from the command specs in `src/builtins/commands.zig`.
- `sdk/README.md` documents libfx. Update it when libfx's public behavior or setup changes, as [sdk/AGENTS.md](sdk/AGENTS.md) describes.
- Update this file when build steps, development setup, or collaboration rules change.

Change `README.md` only when one of its statements becomes false, or when a change adds a capability as broad as the ones in its feature list. A new option, command, or environment variable belongs in `--help` and the manual.

Don't edit `CHANGELOG.md` or the version in `src/version.zig`. Maintainers write the changelog when they prepare a release.

### Changes to the manual

The user manual at [fx.sh/docs](https://fx.sh/docs) is built from a private repository, so outside contributors can't edit it. When your change makes a manual page wrong or incomplete:

- Maintainers update the page in a companion pull request and link it from theirs.
- Outside contributors add a `## Docs` section to the pull request description with the exact change each affected page needs: the page URL, the section, and the text to add, replace, or remove. A maintainer makes the change in the manual.

For example:

```md
## Docs

- https://fx.sh/docs/configure-fx/permissions, "Change the mode": replace "<current text>" with "<new text>".
- https://fx.sh/docs/using-fx/sessions: add "<new paragraph>" after the first paragraph.
```

## Releases

Maintainers prepare each release in a pull request that bumps `pub const version` in `src/version.zig` and adds the new entry to `CHANGELOG.md`. When that pull request merges, the release workflow finds no tag for the new version, builds the binaries for every platform, creates the tag, and publishes the GitHub Release along with the binaries that the install script and `fx upgrade` download. Later pushes to `main` under the same version don't start a release. If a release fails and needs a fix, merge the fix, then run **Actions > Release** on `main` with `validate_only` off. Never create a version tag by hand. The [Releasing](AGENTS.md#releasing) section of AGENTS.md describes the changelog format and release markers.

By default GitHub builds all four release targets. To use dedicated builders for version pushes, first restrict the `release-inbox` environment to `main`. Set its `FX_RELEASE_INBOX_SIGNERS` variable to the production principals and Ed25519 public keys in OpenSSH allowed signers format. Use different keys and principals from the dry run. Each dedicated builder needs the approved release build inputs. Check both builders and the coordinator before setting the repository variable `FX_EXTERNAL_BUILDS` to `true`. Manual runs, including validation, still use GitHub builders.

For an external release, join the **Release** run that the version push started. Do not dispatch another run. GitHub builds Linux arm64 and macOS Intel. The coordinator uploads the qualified Linux x86_64 and macOS arm64 binaries and their evidence to the unpublished `fx-staging-release-<run-id>-1` draft. GitHub waits up to five hours for each signed receipt. The signature binds the release mode, run, attempt, commit, target, and file digests. Neither a rehearsal receipt nor an artifact from a previous attempt can replace it.

GitHub packages the verified Linux binary and checks the macOS binary again before signing. The Apple and publication approvals still apply. The publish job removes the complete staging draft before creating the version tag. If a transfer fails, inspect the original run and its draft. Never publish the staging draft. Reconnect to the original coordinator job if it is still active. Rerunning failed jobs cannot recover an external upload. A manual release rebuilds on GitHub.

For v0.0.21 only, use **Actions > Recover v0.0.21** on `main` after the original Release run ends without publishing. This workflow requires both Mac jobs to have succeeded. It checks the original binaries against pinned hashes and builds only Linux arm64 and x86_64 with `ReleaseSafe`. It runs no new PGSO builds. The Apple and release approvals still apply. It tags the original version commit, not the workflow commit. After publication, run **Publish libfx** with channel `stable` and tag `v0.0.21`.

To rehearse without signing or publishing, use **Actions > Release dry run**. Leave `external_builds` off to build all four targets on GitHub. The nightly run also uses GitHub runners.

For a coordinated rehearsal on `main`, the maintainer's coordinator dispatches **Release dry run** with `external_builds` enabled. The run uses its own commit, not the latest green commit. GitHub builds Linux arm64 and macOS Intel. The other two jobs wait up to three hours for the Linux x86_64 and macOS arm64 builds. Each must have a signed receipt for this run, attempt, commit, and target. GitHub verifies each external build before a separate read-only job runs that binary on its native platform. The Intel smoke test runs independently. Start a fresh run instead of rerunning jobs. An external rehearsal doesn't change the nightly issue or qualify a binary for signing.

The workflow creates a temporary, unpublished GitHub release named `fx-staging-dry-run-<run-id>-1`. The coordinator uploads each binary, manifest, and native test report, then the receipt and its signature. GitHub checks the draft ID, commit, run, attempt, and file digests. Only the verified candidate and PGSO manifest become Actions artifacts. Keep private information out of both. After all four targets pass, the workflow removes its staging draft. If a run fails, inspect its draft and remove it without publishing it.

Restrict the `dry-run-inbox` environment to `main`. Set `FX_INBOX_SIGNERS` to the allowed dry-run principals and Ed25519 public keys. The staging jobs need `Contents: write` to access the unpublished draft. They never run the uploaded binaries.

Run the coordinator on a trusted maintainer machine. It uses the local GitHub CLI account to dispatch the workflow and upload files. GitHub can't restrict `Contents: write` to a single draft. That permission also allows changes to other releases and tags. Keep the GitHub login and the private receipt key off both builders. For automation, use short-lived credentials scoped to this repository and the permissions needed for dispatch and uploads.

To check release artifacts without publishing anything, run **Actions > Release** on `main` with `validate_only` enabled. The run builds every target, runs the PGSO qualification, and notarizes the macOS binaries. It creates no tag or GitHub Release, uploads nothing to the CDN, and changes no update channel.

Before you open a release pull request, run that validate-only release on current `main`, the code the release pull request will build on:

```bash
gh workflow run release.yml --ref main -f validate_only=true
```

It takes about as long as a release build. A failure means a PGSO training, behavior, size, or performance gate failed on code that would ship. Fix what failed, run it again, and open the release pull request only after it passes.

Every 30 minutes, the dev release workflow takes the newest commit on `main`, runs the build, the unit tests, the deterministic E2E shards, the MCP conformance baseline, and the SDK WASM, N-API, Node, and Browser jobs on it, and publishes binaries for that commit when they pass. It does not wait for the rest of CI, such as the durable-session model check and the TLA+ models. When those jobs fail on the newest commit, it publishes the newest commit on `main` whose full CI run on push passed instead, if that commit is newer than the dev build already published, and the run still fails. Run `fx upgrade --channel dev` to follow those builds, and `fx upgrade --channel stable` to go back to tagged releases.

## License

fx is licensed under [Apache-2.0](LICENSE). Unless you state otherwise, a contribution you submit for inclusion in fx is licensed under the same terms, as section 5 of the license describes.
