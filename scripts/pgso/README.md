# macOS arm64 PGSO candidate pipeline

This directory owns the non-publishing Stage 1 build for a smaller macOS arm64 `fx` candidate. It preserves Zig ReleaseSafe semantics and the complete product feature set, then uses native LLVM profiles to keep measured hot code speed-oriented and compile profile-proven cold functions for size.

The candidate is accepted only when it is no larger than its platform's ceiling, **8.750 MiB** for macOS arm64, **9.000 MiB** for Linux arm64, and **11.500 MiB** for Linux x86_64, has the preferred **0.250 MiB** of size headroom under that ceiling, passes the deterministic product corpus, and stays within a **10%** p50 and p95 performance regression limit (15% for the `file-index-100k` heavy workload until the cause of its slowdown is fixed). The ordinary ReleaseSafe binary remains the control and recovery path.

## Toolchain and target

The driver requires:

- macOS on an arm64 host
- generic `aarch64-macos` output
- Zig `0.17.1`
- LLVM `22.1.8` tools, profile runtime, and C library (`lib/libLLVM.dylib`) from one configured LLVM root
- the selected Xcode macOS SDK and native Apple linker with arm64 support
- Bun `1.3.14`
- Hyperfine `1.20.0`
- the selected source commit, update channel, bitcode hash, corpus hash, and profile-generation flags

The pipeline does not use the host CPU as the release target. The final candidate must match the control's architecture, minimum macOS version, SDK compatibility stamp, main-stack request, and dynamic-library dependency versions. It must contain a valid code signature, contain no profile sections or profile-runtime dependency, and produce no profile output when executed.

The target-specific steps live in a platform module, which [`platforms.py`](platforms.py) selects for the requested target: the host check, native tools, the instrumented and candidate links, the control properties the candidate must match, and the candidate's layout checks. [`macos.py`](macos.py) builds `aarch64-macos`, and [`linux.py`](linux.py) builds `aarch64-linux` and `x86_64-linux`. The profile, outlining, corpus, and measurement stages are shared.

The Linux platforms, `aarch64-linux` and `x86_64-linux`, run on a Linux host of the same architecture and need `ld.lld`, `llvm-readelf`, the profile runtime for that architecture (`aarch64-unknown-linux-gnu` or `x86_64-unknown-linux-gnu`), and `lib/libLLVM.so` from the same LLVM root. Zig links the static musl control with its own `ld.lld`, so the control build records that exact link (`--verbose-link`), and the instrumented and candidate links rerun it with only the Zig object replaced. The candidate must match the control's ELF class, type, machine, OS ABI, segment types, first load address, stack segment, and whether it has interpreter, dynamic, TLS, and note segments. It must contain no profile sections.

Profile use compiles the functions it judges cold for size, which slows Linux's short commands such as `fx help`. So training keeps a profile for each of the startup scenarios `direct-help`, `direct-version`, `direct-status`, and `direct-sessions`. `direct-doctor` (`fx doctor --all --json`) still trains, but it is not a startup scenario: it waits on doctor's network checks. Before profile use, a first pass applies the production profile to find the startup functions marked `minsize`, and their records are removed from the production profile. Startup functions that stay hot, those the build inlines away, and those any heavy benchmark runs keep their records: the benchmarks build from the production profile, so removing a record they rely on would slow them. Every startup function is also marked `nooutline`, so neither outliner moves its code into shared helpers far from the rest of the startup code. The candidate link places the startup functions first, in the order they first run. lld orders by symbol, and Zig emits every function private, which leaves it no symbol in the object, so before code generation `ir_size.py name-functions` gives the fx candidate's private functions internal linkage: the same code, plus a local symbol that the final link strips. The link fails if any fx function section still has no symbol. In a distributed build, the training shard that runs a startup scenario keeps that scenario's profile and records its hash, and the candidate job collects every startup profile from the shards before it applies the exemption. The candidate job also replays the seed control's recorded link, which names the C runtime, libc, and compiler runtime in the seed's Zig cache by absolute path, so the seed artifact carries those files and the candidate job downloads it to the path the seed job built it in. The link checks each file's hash. `.github/workflows/pgso-linux-arm64.yml` runs the distributed DAG described below for `aarch64-linux` on GitHub-hosted arm64 runners, and runs the driver tests and the unit tests on transformed code in a separate job that the aggregate job waits for. The stable release calls it and ships the aggregate's candidate as the Linux arm64 binary once the binary's SHA-256 matches the qualified candidate in the manifest. `.github/workflows/pgso-linux-x86_64.yml` does the same for `x86_64-linux` on GitHub-hosted x86_64 runners, and differs from the arm64 workflow only in those architecture values. The stable release ships its candidate as the Linux x86_64 binary the same way. By default the release runs every PGSO workflow in one run. In both cases each Linux artifact name starts with `pgso-linux-arm64-` or `pgso-linux-x86_64-`.

Without another check, the behavior corpus is the only test of code after the IR passes and outliners, so a miscompile in code it doesn't reach goes unnoticed. On Linux, `python3 -m scripts.pgso unit-tests --llvm-bin <path> --output-dir <path> --target <target> [--shard <index>/<count>]` runs fx's Zig unit tests on code built through the candidate's transforms. The Linux PGSO workflows on GitHub use three transformed unit test shards. The first shard also runs the driver tests. The parallel runner on a dedicated Linux host runs the driver separately and uses five transformed unit test shards (`--shard 1/5` through `5/5`). `scripts/unit_test_shards.py` balances the assignments with `scripts/unit_test_weights.json`. The aggregate job requires the driver tests and every shard to pass. Before running `--shard` manually, regenerate the unit test import index with `python3 -m scripts.unit_test_shards imports > src/unit_test_files.zig`. It builds the unit test executable with `zig build install-test`, records that link, and emits the executable's bitcode with `outline-helpers` applied (serializing the `fx` binary build ahead of the unit test bitcode compile). It then marks every function `minsize` and `cold` and runs the candidate's profile-use passes without a profile, so the size-only paths, the AArch64 homogeneous prologue and epilogue, and both outliners reach as much code as they can. One outliner run over the whole module needs more memory than a Linux runner has, so it splits the module into four parts with `llvm-split` and applies the candidate's outlining chain to each part on its own, including the outliner guards and retry rounds described below. `llvm-link` then joins the parts, and the step applies the candidate's cleanup and size passes and compiles with the candidate's code generation flags. Finally it relinks the result with the recorded link and `--icf=safe` and runs it from the repository root with an open stdin, as `zig build test` does. When a test fails or the run aborts, the step runs the executable once more, as CI retries a failed E2E file once, and passes only if that run passes. The logs directory keeps both runs' complete output in `unit-tests.json` and `unit-tests-retry.json`. A pass on the retry prints a warning and keeps the first run's failed tests in the step's summary, so a test that passes only on retry stays visible. A failed build or link is never retried. The step also fails when `sparse-constants`, `overlay-constants`, `zero-fill-globals`, `compact-error-names`, `tail-merge-strings`, `cold-memops`, `merge-similar-cold`, `compress-cold-rodata`, `overlay-pointer-constants`, `cold-frame-pointer`, `sret-error-tag`, or `insert-lifetime` skips the module, so none of those passes drops out of the check unnoticed. On `aarch64-linux`, it also enforces `cold-arm64-scheduling` via `TARGET_REQUIRED_PASSES`. A test there defines the wasm host's `extern "fx"` functions itself, and Zig rejects such an extern in a static executable that is not position independent. So the test executable is a static PIE and its object adds `-relocation-model=pic`. Both Linux PGSO workflows run this step after the driver tests and upload its `logs` as their own artifact, so the evidence artifact keeps `candidate/fx` and `manifest.json` at its root, where the release reads them.

Training records execution counts and first-use function timestamps in the same
continuous profiles. Counter supplements preserve the temporal traces. The
main PGSO executable uses LLVM's temporal function order through the native
Apple linker; benchmark and other native release links keep their existing
paths. Identical-code folding is enabled on the candidate link (Apple `ld`
`-deduplicate` on macOS, falling back to `-no_deduplicate` if the link map
violates the temporal order, and `--icf=safe` on Linux). The function-starts table is
omitted, matching the existing stripped Zig link. The exact optimized Zig
runtime object and bundled system-library stub remain the link inputs; the
selected Xcode SDK supplies re-export stubs. Compatibility and sysroot SDK
versions are recorded separately. Build evidence retains input digests, every
mapped or unmapped profile name, the full linker map, and verified ordered code
counts. Empty or ambiguous mappings, an unapplied order, and truncated symbol
output fail closed.

## Commands

Every mutating command requires a fresh or empty output directory. State from separate runs is never merged implicitly.

```bash
brew install llvm@22

python3 -m scripts.pgso build \
  --llvm-bin "$(brew --prefix llvm@22)/bin" \
  --output-dir /tmp/fx-pgso-build

python3 -m scripts.pgso train \
  --llvm-bin "$(brew --prefix llvm@22)/bin" \
  --output-dir /tmp/fx-pgso-train

python3 -m scripts.pgso all \
  --llvm-bin "$(brew --prefix llvm@22)/bin" \
  --output-dir /tmp/fx-pgso-candidate \
  --target aarch64-macos \
  --update-channel stable \
  --samples 50
```

`build` verifies the control, bitcode, instrumented link, profile-section alignment, signature, and one profile-producing smoke. `train` additionally runs the versioned corpus and creates a checked candidate. Both are useful diagnostics but finish with `eligible: false` because they do not run the complete release-safety gate.

`all` runs the complete fresh-build path: training, profile use, candidate verification, the candidate behavior corpus, four startup comparisons, and six heavy-workload comparisons. It is the canonical CI entry point. `report --output-dir <path>` reads a complete eligible manifest without changing it.

The production workflow runs the same gate as a distributed DAG. One seed job
builds the control, bitcode, and instrumented binary. Training jobs execute
non-overlapping corpus assignments, one coordinator validates and
merges every shard profile, builds three dedicated heavy-workload benchmark
pairs, adds their hash-compatible speed evidence to the production profile,
and builds the candidate. Behavior jobs then verify non-overlapping candidate
assignments, and two measure jobs run the four startup and six heavy-workload
comparisons. A measure job runs its comparisons one after
another, each with its own fresh binary copies, runner probe, and evidence
document, as a job that measured only that one would, and it measures every
assigned comparison before it fails for any. Each comparison measures its
immutable control and candidate on the same machine.

`PGSO_BUILD_WORKERS` limits concurrent build commands. The default is 1.
With 2, the seed can build the control and bitcode together. The candidate
can prepare benchmark pairs together, but it still merges profile supplements
in plan order. This setting does not change the number of corpus shards.

### Qualify on a dedicated host

Use a clean, full-history checkout and the pinned toolchain on a native host.
For example, on Linux x86_64:

```sh
python3 -m scripts.pgso.parallel --target x86_64-linux \
  --llvm-bin /opt/llvm/bin --output-dir /tmp/pgso-run --workers 7
```

The other supported target is `aarch64-macos`. `--workers` accepts 1 to 32.
This limits simultaneous test processes, not the number of build commands.
The local driver tests start with the seed build in a separate checkout.
Both must pass before training. When `--native-tests-dir` supplies independent
native results, the runner validates them instead of starting another driver.
The runner uses two build workers unless `PGSO_BUILD_WORKERS` sets another limit.

On Linux, each transformed unit-test shard has 120 minutes to compile and
run, as in CI. Only that child process uses a file creation mask of 022 in
its private workspace. This preserves the file modes the tests request.
The driver and import generator keep the parent mask and their one-hour limit.

The runner splits long verification files that already use `e2e-part.ts`.
It takes the part counts from `tests/e2e/ci-shard-weights.json`. Each part
gets a separate checkout, home and temporary directory. A part cannot stand
in for a whole scenario. The runner requires every part exactly once for the
same commit and candidate before it writes a checkpoint. Training profiles
and the stable test filter do not change.

On one host, the runner times comparisons one at a time. Do not run other
workloads there during measurements. On GitHub each measurement group gets
its own runner. In a diagnostic run, use `--measurements-dir DIR` with
`--measurement-run-id ID` to import results from separate, quiet hosts.
Use the `measure` rows in `plans.json` and the same verified candidate on
each host. Run `scripts.pgso.distributed measure` once per row, with the
control and candidate together and `--samples 50`. Each `DIR/<row-id>/`
contains the original `startup` or `heavy` results and `host.json` with
`host_id`, `run_id`, `shard_id`, `source_sha`, `target`, `control_sha256`
and `candidate_sha256`. Each host ID must be distinct. The aggregate checks
all sample counts and profile hashes as in a local run. Host IDs are not
signatures. Imported results set `eligible: false` in `aggregate/manifest.json`,
so neither `scripts.pgso report` nor the release dry run accepts the binary.
Production builds reject the import before the build starts.

On a dedicated macOS test account, use Bash as the login shell. Setting
`SHELL` alone does not change the account shell. Set `PGSO_TEST_KEYCHAIN=1`
to create a disposable Keychain for each E2E worker after dependency setup.
The runner uses a private home, never links the account's login Keychain,
and removes the disposable home when the worker exits. Without this option,
the worker starts with an empty Keychains folder.

On macOS, set `PGSO_WORKER_TMP` to a short, private directory such as
`/opt/fxt`. Use an absolute path of at most eight bytes with no symlinks.
The account that runs the tests must own it and set its mode to 0700.
Each worker creates its own directory there. Longer paths can wrap the
text that terminal tests read. The E2E process uses a file creation mask
of 027 inside its private workspace. This lets it preserve group read
access on project files without changing the parent process's mask.

Read `parallel-summary.json` for the observed worker count. The candidate
binary and manifest are under `aggregate/`. Keep `native-tests/manifest.json`
with them. For a diagnostic build, repeat the command with `--retry` after
a failure. Use the same commit, options, inputs and output directory. The
runner checks the saved plan and locks the directory for one writer. It
reads each transformed test result from `unit-summary.json`, separately
from the progress log. Production builds require fresh inputs and cannot
resume from diagnostic checkpoints.

### GitHub shard counts

`SHARD_COUNTS` in `distributed.py` sets the job count of each phase for each
build target, and `plan --target` reads it. macOS runners are few and each
job waits for one, so macOS uses 5 training and 7 behavior jobs. Linux
runners do not wait, so Linux uses 7 training and 9 behavior jobs, as many as
bring its longest job down to its longest single scenario.
[`shard-weights.json`](shard-weights.json) holds the measured run time in
seconds of each training and verification scenario, under `scenarios`, and of
each startup command and heavy workload, under `measurements`. The planner
puts the heaviest item first into the lightest job so far, so jobs finish
close together and the longest is near the longest single item:
`verify-tui-resume` alone takes about 34 minutes of behavior on macOS. A
scenario's weight is the longest `elapsed_seconds` it took in a training or
behavior shard manifest on any of the three platforms; a measurement's weight
is the longest its measure step took. The plan fails on a scenario or
measurement without a weight and on a weight for one that no longer exists,
and the PGSO driver tests that pull request CI runs check both, so a new
corpus entry needs its weight in the same change. Until a PGSO run measures a
new scenario, use its weight in `tests/e2e/ci-shard-weights.json`.

The same weights limit each scenario in a training or behavior job: one run
of a scenario fails as hung once it takes three times its weight
(`SCENARIO_TIME_LIMIT_FACTOR`), or 120 seconds for a shorter one
(`SCENARIO_TIME_LIMIT_FLOOR_SECONDS`), and never gets longer than its corpus
timeout. A job as a whole so gets about three times its normal time. A
scenario past its limit is stopped with its process group, and fails its job
like any other failure, never as a skip or a pass; the error names the job,
the scenario, the limit, and the weight it came from. A tmux E2E scenario
keeps its one retry, which has the same limit.

The fx candidate applies the accepted whole-program profile-use pipeline, then
runs LLVM's IR outliner once over the whole optimized program. Generated IR
helpers are kept in one dense linker cluster ordered by their hottest profiled
caller so outlining does not scatter startup code across cold pages.

Code generation for the fx candidate runs the machine outliner a second time,
which can fold sequences the first round exposed. The second round runs
wherever the outliner runs: on AArch64, and on Linux x86_64 for the cold code
described below. On AArch64, code generation also enables LLVM's homogeneous
prologue and epilogue. Each function that profile use compiled for size then
saves and restores its callee-saved registers by calling one of a few dozen
shared frame helpers instead of repeating those loads and stores inline.
Functions compiled for speed keep inline prologues. fx builds without unwind
tables, omitting frame pointers on hot functions while `cold-frame-pointer`
sets `"frame-pointer"="non-leaf"` on cold `minsize` functions, so the helpers
preserve the expected stack-walking contract. The measured
heavy benchmark candidates use the same profile-use flags and code generation
as the fx candidate, so the heavy gates measure the code fx ships. A benchmark
trained on its own workload keeps the default code generation and a higher cold
cutoff, because its profile-use IR only selects the functions to transfer into
the production profile.

LLVM runs the machine outliner by default only on AArch64, where it outlines
the functions profile use compiled for size. On Linux x86_64, production
candidate objects (`fx`, transformed unit tests, and measured benchmarks) use
`-enable-machine-outliner=always` (via `FX_X86_64_CODEGEN_FLAGS`, replacing the
platform default `-enable-machine-outliner=conservative-pgo` used by
non-production benchmark builds): hot and startup functions are marked
`nooutline` before code generation, so only cold functions and unprofiled
IR-outlined helpers move into shared helpers.

LLVM's IR outliner does not compare constants nested inside a constant
expression. Two regions that differ only in an instruction's constant can share
one parameter that also replaces a nested constant, so one of them reads the
wrong address. Before each outliner run, `ir_size.py expand-constant-exprs`
rebuilds the constant expressions that instructions use as instructions, so the
outliner compares every constant. Afterwards, `ir_size.py check-outlined` fails
the run if an outlined function still holds a constant expression the outliner
rebuilt from a parameter. Benchmark candidates take the same two steps.

The IR outliner also matches `a > b` with `b < a` by reversing the operands it
compares, but it passes the reversed region's operands to the outlined function
in their original order, so that region computes `a < b`. A PGSO build turned a
skill file read's bounds check around this way and panicked on the first chunk.
After `expand-constant-exprs` and before each outliner run, `ir_size.py
swap-compares` rewrites each greater-than comparison as the less-than
comparison with its operands swapped, so the outliner only matches comparisons
written the same way.

When regions differ in a constant, the IR outliner passes it as a parameter
and replaces every use of the first region's constant in the outlined
function. That includes the constant each exit returns to tell the caller
where to continue, an `i1` for two exits and an `i16` for more, so a region
that passes `true` where the first passed `false` can return from the wrong
exit. A transformed unit test build took a slash menu test's `orelse` panic
this way on a non-null result. After `swap-compares` and before each outliner
run, `ir_size.py widen-constants` rebuilds each `i1` and `i16` constant that
an instruction uses as an operand as a `trunc` of an `i8` or `i32` constant,
so the outliner never passes a constant of an exit's type. PHI incoming
constants stay as they are, because rebuilding them in the incoming block can
make the outliner drop a store the region owes its caller. `check-outlined`
fails the run if an outlined function returns anything but a constant, which
also catches a PHI constant that the outliner turns into an exit's value.
This is [llvm/llvm-project#239125](https://github.com/llvm/llvm-project/issues/239125).

The IR outliner can also lose an outlined function's outputs. When two regions
store the same outputs in two different ways, it needs a switch to pick the
stores, but it builds the switch only when the stored outputs differ, and the
release build skips the assertion that catches the case. The stores are left
in blocks nothing branches to, so each caller reads its output uninitialized.
A transformed unit test read a garbage error code this way, and an fx
candidate had one such function on the out-of-memory path of its footer rows.
After each outliner run, `ir_size.py dropped-outputs` lists the outlined
functions with a block nothing branches to and the functions that call them.
Those callers are marked `nooutline`, as startup functions are, which also
keeps the machine outliner out of them, and the outliner runs again on the
same input. After eight rounds, `check-outlined` fails the run on any that
remain. `outline-rounds-*.json` in the logs directory records each round's
outlined functions, the functions it found, and the callers it excluded.
This is [llvm/llvm-project#239126](https://github.com/llvm/llvm-project/issues/239126).

The pipeline starts from the module Zig generates, before any LLVM pass. Zig
0.17.1's `-femit-llvm-bc`, which `zig build pgso-ir` installs, is written after
LLVM's passes, and only `--verbose-llvm-bc=PATH` still writes the module before
them. `zig build` can't pass that flag to one step, so `emit_bitcode` runs
`pgso-ir` with `--verbose` and then runs the compile it printed again, with the
flag and `-fno-emit-bin`, which stops before LLVM's passes. The step fails
unless Zig's own writer wrote the file: LLVM's writer wraps Darwin bitcode, and
Zig's never does. Two fresh compiles of one commit are not guaranteed to be byte-identical (for
example, Zig 0.17 can number anonymous symbols differently across compiles;
`fx` builds with `-fstrip` and emits no DWARF debug info in `fx.bc`). A later
emit in the same run must match the first, so `emit_bitcode` keeps the module
under the hash of the optimized one `pgso-ir` installed, and reuses it when a
`zig build` cache hit installs that same file again.

The IR size passes in [`ir_size.py`](ir_size.py) and
[`ir_merge_similar.py`](ir_merge_similar.py) run through the pinned LLVM C
library. Right after Zig emits bitcode, `outline-helpers` marks small shared
std helpers `noinline`: the allocator's slice `free`, `remap`, and aligned
allocation, the writer's `write`, `writeAll`, `writeByte`, and
allocating-writer setup and teardown, the byte list's `appendSlice`, every
list's `deinit`, `mem.eql`, `mem.startsWith`, `ascii.eqlIgnoreCase`, and the
`Io.Mutex` lock and unlock. Zig otherwise copies
them into thousands of call sites (`free` alone into about 11,000). The pass
runs before instrumentation, so training, profile use, and the recorded
bitcode identity all include it. It reports matches per pattern and fails if
the allocator `free` helper does not match. After profile use and outlining,
`sparse-constants` rewrites copies from mostly undefined internal constants
into stores of their defined bytes. Zig emits such a constant for each
`return error.X` from a function returning a large error union. Undefined
bytes become "destination unchanged", a refinement of copying undefined
bytes; explicit values, including zeros, are still stored. A constant with too
many defined bytes for that, such as the default value of a large struct
whose fields are almost all zero, is copied instead as a zero fill of the
copied bytes followed by stores of its nonzero leaves, up to 128 of them
(and 512 nonzero bytes). Contiguous nonzero runs inside `[N x i8]` byte
arrays are coalesced into unaligned 8-, 4-, 2-, and 1-byte integer stores
in the module's byte order so embedded default strings stay within the leaf
limit.
Most of them hold a few pointers, which would otherwise keep their mostly
zero bytes in relocated data. The constants it cannot rewrite, because a load, a PHI, or a call still
reads them, go to
`overlay-constants`, along with `return null` results of large optionals. It
packs them into one constant where they overlap: they are `unnamed_addr`, so
only their defined bytes matter, and two may share bytes wherever neither
defines a byte the other defines differently. Each becomes an alias of its
offset. Members that hot code reads, or that are under 64 bytes, never
receive another member's nonzero byte in their undefined bytes, so their
copies still compile as before. `zero-fill-globals` then moves internal
writable globals of at least 4 KB whose nonzero bytes fit in 64 bytes to
zero-fill, which takes no space in the file, and stores those bytes at the
start of `main`, or of the function Zig's `main` alias names. Even one nonzero
byte otherwise writes the whole global out; std's `Progress` state is 18 KB for
a single 255. Nothing reads these globals before `main`, and no later stage
folds the stores back into an initializer. `compact-error-names` then reads
every error name through one function: Zig's `__zig_error_name_table` holds a
16-byte pointer and length per error, about 26 KB of relocated data, and each
`@errorName` reads it in place. The function returns the same pointer and
length from 16-bit offsets into one blob of the same NUL-terminated names (when
`__pgso_index_cstrings` is present, rebuilding the offset table once at runtime
by scanning the NUL-terminated blob instead of storing it in read-only data).
Where a scalar `select`, a non-clobbering PHI, or a read-only call carries an
entry or its `+8` length field, the pair goes to a stack slot laid out and
aligned like the entry, and valid instruction-only constant GEPs into the table
are lowered to entry reads first. Any entry or use the pass does not recognize
leaves the table unchanged and records the skip reason, function, and user
kind; unexpected skips in `zero-fill-globals` or `compact-error-names` fail the
shipped `fx` build and log a warning while continuing on non-`fx` artifacts. For the `fx` candidate and transformed `unit_tests`, `cold-memops` then rewrites
non-volatile, constant-length (`> 16` bytes) `llvm.memcpy`, `llvm.memmove`, and
`llvm.memset` intrinsics inside `minsize` functions into `nobuiltin` libc calls,
leaving hot functions inline. On `x86_64-linux`, both run it with
`--fixed-helpers`: a `memcpy` of one length, or a `memset` of one length and
constant byte, of at most 128 bytes that appears at least 24 times instead
calls one internal `preserve_allcc` helper made of fixed moves, so the caller
passes no length and keeps its registers live across the call.
`merge-similar-cold` ([`ir_merge_similar.py`](ir_merge_similar.py)) then merges
structurally identical local (`internal` or `private`, non-comdat) `minsize`
functions that differ in up to `max_k` (default 32) scalar integer constants,
global pointers, or direct callees into a parameterized `_pgso.merged.<id>`
helper called through thin thunks (replacing non-address-taken zero-difference
duplicates directly), preserving distinct symbols for address-taken members and
skipping functions in `logs/no-merge-functions.txt` (executed by benchmark and
startup profiles). `compress-cold-rodata` then packs cold-only strings,
non-relocated constants, and (when `__pgso_patch_ptrs` is defined) data-pointer
tables into compressed chunks inflated lazily once into page-aligned zero-fill
`.bss` pages that are patched and `mprotect`ed read-only before publishing
ready state: with `--codec auto`, it selects a single-chunk `zstd -22` payload
via `__pgso_zstd_once_ro` when available and smaller, falling back to
raw-deflate chunks via `__pgso_inflate_once_ro` (on `x86_64-linux`, passing
`--guard-cc preserve_allcc`). It excludes non-`minsize` functions,
`naked` functions, functions with `catchswitch`, `logs/cold-rodata-exclude.txt`
(`no-merge-functions.txt` plus functions run by the same-build CLI and TUI
exclusion probes), and the transitive call graph of crash/panic handlers,
signal/`atexit` handlers, post-fork pre-exec paths, and the inflater/patcher
itself; unexpected skips fail the shipped `fx` build and warn on non-`fx`
artifacts. `tail-merge-strings` then runs after `compress-cold-rodata` (so
cold-only strings compress before suffix sharing merges them with hot strings),
folding internal or private `unnamed_addr`, `align 1` byte-string constants that
are exact suffixes of longer constants into constant GEPs into the superstring
(NUL-terminated C-strings into longer C-strings; non-NUL byte arrays into longer
byte arrays or the non-NUL body of surviving C-strings), skipping globals with
address comparisons, `ptrtoint`, aliases, explicit sections, or `llvm.used`
entries. `overlay-pointer-constants` then packs remaining cold
(`minsize`-only) read-only `unnamed_addr` constants holding relocated pointers
into one shared constant struct by overlaying `undef` holes and filling leftover
holes with small dense pointer constants without growing the blob. On
`aarch64-linux` only, `cold-arm64-scheduling` then sets `-use-postra-scheduler`
and `+disable-latency-sched-heuristic` in `target-features` on `minsize`
functions so instruction sequences stay canonical for the machine outliner,
leaving hot `-O2`, `optsize`, and `logs/startup-order.txt` functions unchanged.
`sret-error-tag` ([`ir_sret_error.py`](ir_sret_error.py)) then rewrites eligible
local `fastcc` `void` functions with a Zig-style `sret` error-union struct
parameter (and all direct call sites, defaulting to non-speed-optimized
functions) to return the `i16` tag as `zeroext i16` in the return register and
replace matching same-block caller tag loads while leaving the `sret` slot
writes intact. `insert-lifetime` ([`ir_lifetime.py`](ir_lifetime.py)) then runs
with `--min-bytes 32` (CLI default 64 bytes) to insert
`@llvm.lifetime.start.p0` and `@llvm.lifetime.end.p0` intrinsics around static
`addrspace(0)` entry-block allocas whose uses are proven non-escaping and
confined to a single reachable basic block, enabling `StackSlotColoring` to
reuse stack slots across disjoint scopes. `cold-frame-pointer` then runs with
`--mode non-leaf` after all helper-emitting passes so cold `minsize` functions
and helpers get `"frame-pointer"="non-leaf"` while hot functions stay `"none"`.
`globaldce` then drops the dead constants (`opt` verifies input and output by
default without a trailing `verify` pass). Benchmark artifacts receive
`sparse-constants`, `overlay-constants`, `zero-fill-globals`,
`compact-error-names`, and `globaldce` (skipping the `fx` and `unit_tests`
passes from `cold-memops` through `cold-frame-pointer`). The macOS candidate link passes
`-deduplicate` for Apple `ld` identical-code folding and `-no_compact_unwind`:
fx builds without unwind tables, and newer Apple linkers otherwise emit about
160 KB of compact unwind data. If the link map accounts for all ordered symbols
but their addresses violate the profile order, fx links the same object once
more with `-no_deduplicate` and checks the new map against the same order.
`logs/candidate-layout.json` records the choice and the reason for a retry.
The Linux candidate and transformed unit-test links emit `-data-sections`
and `--addrsig` on objects and link with `--icf=safe`.

Before arm64 code generation, `zeroext-i16` lets callers test a 16-bit return
value without masking off the upper bits. It changes a private or internal
`fastcc` definition and all its calls together. Production arm64 builds pass
`--allow-hot` so hot functions and their direct callees (such as
`Io.Writer.writeAll`, which already zero-extends `w0`) participate too; it skips
a function if its address escapes, a
call has a different signature, or a return attribute or `musttail` call
prevents the change. This runs on fx, measured benchmarks, and transformed
unit tests. If the pass, verification, or link fails, the build retries with
the original bitcode. `logs/zeroext-i16.json` and the candidate manifest's
`zeroext_i16` entry record the reason. If the summary file isn't writable,
`logs/zeroext-i16-fallback.json` takes precedence until the next successful
summary write.

During AArch64 code generation, when the target linker accepts direct branches
to `symbol+offset` (`fx`, transformed `unit_tests`, and measured benchmarks on
`aarch64-linux`; `fx` and transformed `unit_tests` on `aarch64-macos`, where
`zig cc` rejects branch addends on benchmarks), `emit_candidate_object` runs
`llc -filetype=asm`, passes the assembly through
[`outliner_suffix.py`](outliner_suffix.py), and assembles the result with
`llvm-mc`. That pass redirects direct `b` and `bl` calls from small
`OUTLINED_FUNCTION_*` helpers whose entire body matches the tail of a longer
helper to `<big>+<offset>` so the linker dead-strips the smaller helper (and
verifies Mach-O `N_COLD_FUNC` metadata on macOS). On any error, when no helper
is eligible, or when a downstream link or verification fails after it applies,
the pipeline falls back to unmodified `llc -filetype=obj` and records the
outcome in `logs/outliner-suffix.json`.

`python3 -m scripts.pgso.distributed plan` emits deterministic, non-empty
GitHub Actions matrices. The remaining distributed subcommands are workflow
phase interfaces: `train-shard`, `candidate`, `behavior-shard`, `measure`, and
`aggregate`. They reject a source, corpus, toolchain, bitcode, instrumented
binary, candidate, assignment, or shard identity mismatch. The aggregate
command requires every training and behavior scenario in the corpus and all
four startup and six heavy-workload comparisons exactly once before it emits `eligible: true`.

Workflow artifact names include the producing run attempt, so earlier attempts
remain available. Seed and candidate consumers use the artifact IDs returned
by their producer jobs. Shard collection selects the newest attempt for each
shard; a failed or invalid newest result cannot fall back to an earlier pass.
Source and artifact hashes must still match before aggregation can qualify a
release. Overwrite applies only to an identical attempt-qualified name.

## Corpus

[`corpus.json`](corpus.json) defines three scenario kinds: direct CLI commands, repeatable training workloads under [`workloads/`](workloads/), and deterministic E2E suites under `tests/e2e/`. Training runs five direct CLI commands (`direct-help`, `direct-version`, `direct-status`, `direct-doctor`, `direct-sessions`) plus 13 repeatable workloads (12 named `workload-*` plus `direct-tui-first-frame`) covering streaming and tool turns, file search and edits, markdown and long transcripts, session save/resume and compaction, stdio and HTTP MCP dispatch, ACP sessions, TUI rendering and resize, permission prompts, CLI config errors, auth providers, gateway errors and vision, session recovery and fork, and TUI first-frame bootstrap. Each workload runs the real instrumented `fx` binary against local scripted fixtures with isolated homes, isolated tmux sockets where needed, no live credentials, no network, no sound, and no Keychain access, and verifies its own completion before profile merge. A bounded `profile_runs` count (1 to 100, default 1) can weight a direct training command or a training workload without duplicating manifest entries or final behavior checks; repeated workload runs each receive a fresh scenario home. The remaining deterministic E2E files verify the final candidate without influencing LLVM's hot and cold classification.

Every root `tests/e2e/*.test.ts` file must be classified as training, verification-only, or intentionally excluded, and every root `scripts/pgso/workloads/*.ts` file must be registered as a training workload. The corpus loader fails on missing, duplicate, stale, or unclassified files, so a new E2E owner or workload cannot silently bypass release qualification. New tests added to an already classified E2E file inherit that file's classification.

Sound-bearing `notifications.test.ts` and `tui-command-permissions.test.ts` are explicitly excluded. The credential-dependent `tui-agent.test.ts` suite is replaced by deterministic fake-Gateway permission-error coverage. Live-model and live-network files are forbidden. Corpus processes receive per-scenario homes and isolated tmux sockets and cannot inherit model credentials, the caller's tmux session, an external LLVM profile destination, or caller-selected fx tracing. The CLI, MCP authentication, and OAuth Keychain migration verification suites explicitly link the host Keychains directory into only their scenario homes so their uniquely named fake macOS Keychain assertions can run; no other scenario (and no training workload) receives that access.

Each training scenario must create a new nonempty raw profile. The driver merges that batch into the accumulator atomically, deletes only the successfully merged raw files, and stops before profile use on any missing scenario, timeout, warning, merge failure, or cleanup failure.

Tmux-backed E2E scenarios receive one bounded file-level retry, matching Full
CI. Before that retry, the driver removes the failed scenario HOME, isolated
tmux directory, debug trace, and every raw profile created by the failed
attempt. A second failure remains terminal. Direct commands, training
workloads, and non-tmux E2E scenarios are never retried.

Candidate behavior qualification records each scenario's debug trace under `candidate-behavior/traces/` without restricting its trace scopes. A failed tmux case therefore preserves its internal startup subtype and cleanup evidence instead of retaining only the public protocol error, while tests that select their own trace path or scopes keep their intended behavior.

When a scenario fails in a behavior job, after its retry, the job runs that
scenario once more on the seed's ReleaseSafe control binary, with the same
time limit and no retry, to tell whether PGSO caused the failure. The job
records the run's result as `control_check` in its manifest, puts the run's
logs and trace under `behavior/control-check/`, and writes one line in the
job summary: "fails on control too: not a PGSO fault" or "passes on control:
possible PGSO fault". Only a run in which the scenario's own command ran
and failed, by its exit code, a timeout, or stderr where none may be, counts
as a failure on the control. A control that cannot start, or any other error
in the control run, is recorded as `not_run`, a cancel during it as
`cancelled`, and a cancelled job starts no control run. The scenario has
failed either way: its shard and the
aggregate fail as they would without the control run. A training job never
runs the control.

## Qualification policy

Startup compares `help`, `--version`, `status --json`, and `sessions --json`. `doctor --all --json` is not timed, because it waits on network checks and exits 1 when a check fails. It first copies each verified immutable artifact into the measurement directory and checks that the copy's SHA-256 matches, so both binaries start from the same page-cache state: on Linux a binary whose pages were read back from disk can start 10 to 15 percent slower than one written moments ago. It then executes each copy once to require successful output and empty stderr. Timing then uses pinned Hyperfine with no intermediate shell, ten warmups per artifact in each of at least 100 alternating rounds, and at least 1,000 measured samples per artifact. No contiguous block exceeds ten measured runs, so short machine-noise bursts are distributed between control and candidate while p95 retains 50 tail observations. Startup measurement sets `FX_DISABLE_KEYCHAIN=1` so the compiler comparison cannot be dominated by host-global macOS Keychain subprocess latency; the deterministic behavior corpus remains responsible for exercising Keychain integration. No per-sample Python process management or evidence-file write is included in the timed boundary, and measurement never replaces `zig-out/bin/fx`. Heavy qualification compares file indexing at 100,000 paths, UI activity, and approval transcript, diff, combined, and large-payload workloads.

Heavy comparisons use at least 50 measured samples for each artifact and alternate pair order AB then BA. Command failures and timeouts fail qualification and are never replaced. A candidate fails when either p50 or p95 is more than 10% slower than its matching control. The one exception is `file-index-100k`, which may be 15% slower: the v0.0.19 release measured it 11% slower on Linux x86_64 while other builds passed 10%, and the cause is not yet known. Each plan in `BENCHMARK_PLANS` sets its own `maximum_regression`. UI activity, whose run takes about 50 milliseconds, measures at least 1,000 samples for each artifact in the balanced rounds that startup uses, so its p95 rests on 50 tail observations. With 50 single-run rounds, three slow moments of a macOS runner set its p95, and about one first measurement in five failed while the median stayed within a few percent. When only that speed comparison fails, the startup command or heavy workload is measured once more, into a `retry` subdirectory of its logs, and the second measurement decides. Shared CI runners have brief slow periods that can push one measurement's p95 over the limit while its median is faster; a real regression fails both measurements. The first measurement's failed comparison stays in the evidence as `first_attempt`. A command failure or timeout is never measured again. The existing Linux startup workflow remains the authority for the repository's absolute 2 ms command budget.

The heavy benchmarks are trained once by the candidate coordinator, not rebuilt
by measurement jobs. For each benchmark, the coordinator selects only functions
inside the workload's owned source families that remain speed-shaped in the
benchmark's profile-use IR, or that were hot above the benchmark's cold cutoff
and inlined away by `-O2`. Counts enter the production profile only when the
production and benchmark records have the same LLVM function hash and counter
layout. Counts are normalized against the production profile's cold cutoff so a
synthetic benchmark cannot dominate ordinary product behavior. The final
production IR must prove that every transferred function is speed-shaped or was
optimized away. The coordinator then maps the complete final production profile
into each benchmark module. Exact function-hash and counter-layout matches keep
their real benchmark names; every unmatched record receives an inert name so
LLVM sees the same global count distribution without applying unrelated counts.
Each measured benchmark candidate is rebuilt from that mapped production
profile with the production profile-use flags and code generation, and the
transferred functions must again be speed-shaped or optimized away. Heavy
measurement manifests retain the production, training, mapped, supplement, and
binary hashes, and aggregation rejects any mismatch.

## Output and failure behavior

The output root contains:

```text
control/bin/fx
instrumented/fx
candidate/fx
profiles/merged.profdata
profiles/supplements/
heavy/
candidate-behavior/traces/
logs/
measurements/
manifest.json
```

Training and behavior jobs also upload the crash reports macOS wrote for fx, in `crash-reports/`. These builds print no stack trace when fx panics, but the report lists each thread's frames as offsets into the binary. A function's address in `logs/instrumented-link.map` (training) or `logs/candidate-link.map` (behavior) is 0x100000000 plus that offset.

Generated binaries, bitcode, objects, profiles, caches, measurements, and logs are evidence artifacts and must not be committed. `manifest.json` is rewritten atomically after every stage. A failed manifest retains completed evidence, names the failing stage, records `eligible: false`, and never falls back to an unprofiled candidate.

The driver also streams operational progress to the invoking terminal or GitHub Actions log. Every stage announces its start and terminal status with elapsed time, every child command announces its start and terminal status, and child stdout and stderr remain visible while the process runs. A silent child emits a heartbeat every 30 seconds. JSON evidence normally retains at most the last 1,048,576 characters from each output stream per command. The candidate symbol census permits 8,388,608 characters and rejects truncated output. Records include total character counts and truncation status; no environment variables are printed.

To compare a qualified branch head with its exact main ancestor, dispatch the
**Benchmarks** workflow on the comparison branch with `pgso_control_artifact`
and `pgso_candidate_artifact` set to the two qualified aggregate artifact IDs.
The main control may come from the dedicated PGSO workflow or from the Release
or nightly release dry run workflow that invokes it on main. Release runs keep their aggregate evidence for 90
days, so the last release can serve as the control. Both artifacts must have completed qualification.
The candidate must come from the dedicated PGSO workflow, which pull requests
do not run: dispatch it on the branch. Its manifest source must match the
run head, and GitHub's immutable SHA comparison must prove that exact control
is both the base and merge base, with no behind commits and a complete nonempty
ahead commit list ending at the candidate. Missing or truncated ancestry is
rejected. The manual candidate branch cannot be `main`.
Leave `signed_run` empty. The native macOS arm64 job downloads those immutable
artifacts without rebuilding them, checks their run/source relationships and
binary hashes, then measures normal and recovered no-history requests. It runs
identical-control calibration before paired memory and latency comparisons,
rejects uncalibrated or resolved-regression results, and retains raw evidence.
These checks supplement the production PGSO gate; they do not replace it or
prove performance for every workload. Legacy aggregate names are accepted only
from a first-attempt run; attempt-qualified names must match the run attempt.

Corpus scenarios inherit only a small operating-system environment allowlist. Credentials, live-test flags, tracing settings, and repository dotenv files are excluded unless a value is explicitly declared in the versioned corpus. The runner temporarily installs the assigned artifact at `zig-out/bin/fx` for E2E compatibility, then restores the prior file (or prior absence) after success, failure, timeout, or cancellation.

The native workflow uploads bounded phase evidence rather than caches or
intermediate compiler objects. Nightly and manual runs have read-only
repository permissions and do not change release, dev-channel, CDN, tag, or
GitHub Release state. The stable release workflow may call the same gate with
release packaging enabled; only the candidate copied by the successful final
aggregate is packaged as `fx-macos-aarch64.tar.gz`.

## The libfx Node addon

[`addon.py`](addon.py) builds the libfx Node addon, `libfx.node`, the same way: it keeps Zig ReleaseSafe, applies the fx candidate's profile-use flags to the module Zig generates before LLVM's passes, and stays within 10% of the ReleaseSafe addon's speed. `python3 -m scripts.pgso.addon build --llvm-bin <path> --output-dir <path> [--target-flags <flags>] [--update-channel <channel>]` builds the control and the candidate, and `python3 -m scripts.pgso.addon measure --control <addon> --candidate <addon> --output-dir <path>` is the speed gate. CI and Publish libfx build the Linux addons with it, on runners of their architecture. The macOS addons ship the ReleaseSafe build, as the last two items below say.

Where a library differs from an executable, the addon build differs from the fx candidate:

- `zig build libfx-napi --verbose`, with a fresh cache directory so the compile always runs, prints the addon's compile. The build runs it again with `--verbose-llvm-bc` and `-fno-emit-bin` for the bitcode, and again with an object in place of its modules for each link, so Zig links the instrumented addon and the candidate with the control's linker, options, libc, and compiler runtime. The build fails unless that compile is ReleaseSafe.
- `outline-helpers` runs as for fx on arm64, and not on x86-64. There the calls to the helpers made the 1000 x 1 B stream up to 12% slower than the ReleaseSafe addon, so the gate failed on some runners. Without them, that stream was 20% faster on Linux x86_64, and the addon was 6 points of the file larger. On arm64 the helpers cost no speed. The native SDK lane, the native integrations CI runs after it, and `benchmarks/libfx/bench-runtime.mjs` and `bench-capacity.mjs` load the addon from `zig-out/lib/libfx.node`, a path relative to their own files. Training and the speed gate run them, each with a hermetic environment, from a snapshot of the commit HEAD names, made by `git archive` in a temporary folder outside the repository and every output folder, that holds the addon under test at that path (`repository_copy.py`), one snapshot for each addon. A run refuses a repository whose tracked files have changes that are not committed, and names them, since it would measure HEAD and not those files. Each run prints where its snapshot is. They never place an addon in the repository itself, so its `zig-out/lib/libfx.node` stays as it was whatever ends the run, SIGKILL included. `addon.py` ends a run on SIGINT or SIGTERM as on any other error, so the copies and child processes are cleaned up. Each training run must write a profile, and the merged profile must hold counts.
- On Linux, Zig links the instrumented addon too, with the profile runtime. On Darwin, Zig's Mach-O linker drops the profile records under dead stripping and resolves their relative references to the counters wrongly, so `clang` links it with Apple's linker and profile sections aligned to the host's page, as for the fx candidate, taking the minimum macOS version and Zig's compiler runtime from Zig's own link of the object. On both, each process keeps its counts in its file as it runs (`%c`): a process that writes them at exit while an addon thread still runs crashes.
- After profile use come `sparse-constants`, `overlay-constants`, `compact-error-names`, and `cold-memops`. `zero-fill-globals` needs a `main` and does not run.
- The candidate has no IR outliner and no machine outliner. On the addon, `check-outlined` rejected an outlined function whose constant expression the outliner had rebuilt from a parameter. On AArch64, where LLVM runs the machine outliner on size-compiled code by default, it made the small-chunk stream up to 10% slower and took about 40% of the frame-record setups out of their functions, which crash reports and profilers walk; the candidate's code generation passes `-enable-machine-outliner=never` on every target. The ReleaseSafe control, which Publish libfx ships for Intel macOS, keeps Zig's own code generation.
- The candidate must export what the control exports, hold no profile or unwind sections, set up at least `MIN_FRAME_RECORDS` (1000) frame records (matching `sdk/tests/test-package-size.mjs`), and show ReleaseSafe's checks in its IR.
- The speed gate times both addons once a round, in alternating order, over 40 rounds: the warm prompt's first text and completion and each stream case of `bench-runtime.mjs`, and the run time of `bench-capacity.mjs`. It fails when, in the median round, the candidate's p50 or p95 is more than 10% above the control's in that round. Each p50 and p95 is the nearest-rank percentile that the fx candidate's gate reads (`qualify.py` `percentile`), so it is the time of one sample. Each round has 100 warm prompts and 100 samples of each stream, so five samples lie above each p95 and one slow sample does not set it. A slow moment of a shared runner lands in a few rounds: in one CI run it made the control's warm p95 over all samples 11% slower than the candidate's, while the median round was 1% slower. One measurement decides, and a failure is not measured again, though the fx candidate's gate measures a speed failure once more. The median of paired rounds already leaves out a runner's slow moments: in four runs on Linux x86_64 and Intel macOS, a second ReleaseSafe addon measured against the control stayed within 3.6% of it in every metric. A second measurement that could overrule the first would pass a candidate that either of two measurements passes, which makes the limit looser than 10%. A failed gate stops the job before the addon ships, and a person can run the job again.
- Publish libfx builds the Intel macOS addon without a profile. There the 16 x 64 KiB stream came out 14% to 19% slower in every variant measured: the shipped settings, code generation at `-O=3`, without the size passes, without `outline-helpers`, and with the cold cutoff at 990000. A `default<O3>` build through the same `opt` and `llc`, with no profile, matched Zig's own build when `llc` ran at `-O=3`, so the slowdown comes with profile use.
- Publish libfx builds the Apple silicon addon without a profile too, because the speed gate cannot hold the limit on its `macos-15` runner. There the gate measured the ReleaseSafe addon against a copy of itself more than 10% apart in every A/A run: 18% and 19% on the warm prompt's first text and completion p95 with 100 warm prompts a round, and 13% on the 1000 x 1 B stream's p95 and 19% on the 1 x 1 B stream's p95 with 1000 warm prompts and 100 stream samples a round. Each other way of combining the rounds that was tried on those samples, the p95 over every sample, over pairs of rounds, and a trimmed mean of the rounds, also moved by more than 10% in one of the runs. On Linux x86_64 an A/A run stayed within 2%. `addon.py` still builds and measures the addon on Apple silicon.
- Each platform trains on its own runner. A Linux x86_64 profile matches another target's code only in part: on Linux arm64 its candidate was 11% larger than one trained there, and 18% slower than the ReleaseSafe addon on the small-chunk stream where that one was 10% slower.

## The stale-profile check

The nightly qualification builds every candidate from fresh profiles and checks every identity strictly, so a change that breaks the pipeline shows up only the next night. The `pgso-stale-linux-arm64` job in `.github/workflows/nightly.yml` and `.github/workflows/pr.yml` finds such a break within hours. Every two hours `nightly.yml` checks main's newest commit, unless an earlier scheduled check built and reported that commit, and `pr.yml` runs the `pgso-stale` group (`scripts/ci_checks/platform.json`) on pull requests that change `scripts/pgso/`, a script it imports (`scripts/child_process.py`, `scripts/clean_git.py`, `scripts/release_dry_run.py`, `scripts/zig_imports.py`, or `scripts/zig_verbose.py`) or the package file `scripts/__init__.py`, the smoke test it runs on the candidate (`scripts/smoke-binary.sh`), or `build.zig`. The `pgso-stale-macos-arm64` job in `.github/workflows/nightly.yml` runs the same check for macOS arm64 every six hours on main's newest commit, with the same skip rule, in one macos-15 job; macOS runners are scarce, so pull requests do not run it. Neither qualifies a release, and the nightly and release qualifications never call them.

`python3 -m scripts.pgso.stale find-profile` picks the newer of the last qualified `release-dry-run.yml` candidate artifact on main and the last `nightly.yml` stale-only refreshed artifact (`pgso-stale-profile-linux-arm64` or `pgso-stale-profile-macos-arm64`, listed directly by exact artifact name so refreshes stay visible across their 7-day retention window without fanning out across `nightly.yml` runs); `TARGETS` in `stale.py` names each target's jobs, artifacts, workflow, and issues. When a newer nightly qualification passes, `find-profile` switches back to it automatically. That artifact is the one source of the profile: `profiles/merged.profdata`, the production profile after the benchmark supplements and the startup exemption (or the workloads-only refreshed profile), and the no-merge and cold-rodata lists in its `logs/`, with the startup exemption and startup order lists on both Linux and macOS (both train startup scenarios, and the macOS stale refresh uploads `startup-exempt.txt` and `startup-order.txt` alongside them). `python3 -m scripts.pgso.stale candidate` rebuilds the control and the bitcode from the checkout, applies that profile with those lists, outlines, runs the `ir_size.py` passes, links, and runs the candidate gates: the binary layout against the control, the release-safe IR evidence, the target's size ceiling and preferred headroom, and the candidate's `help` and `--version`. The workflow then smoke-tests the candidate.

When no profile exists or the checkout has drifted past `MAX_STALE_MISMATCH_SHARE` (10%), `find-profile` and `candidate` exit with code `75` (`EXIT_PROFILE_STALE`, distinct from `1` for real PGSO failures and `2` for CLI usage errors) and emit `status: "profile_stale"` in their JSON output or `manifest.json`. Both `pr.yml` and `nightly.yml` treat exit `75` as a profile freshness notice only when `status == "profile_stale"` is present, so a stale profile does not fail pull requests or blame main while real PGSO failures still fail.

On `nightly.yml` (`main` only), when the newest profile is older than `MAX_STALE_PROFILE_AGE_HOURS` (36 hours), missing, or past the 10% drift cap, `pgso-stale-<target>-refresh` runs `python3 -m scripts.pgso.stale refresh` to build a workloads-only refreshed profile (skipping verification E2E files and benchmark measurements) with `eligible: false` and `stage: "stale-profile-refresh"`, strictly for stale checks and never for releases. Each target's refresh job uses a per-target concurrency group (`cancel-in-progress: false`), checks `refresh-in-progress` from `decide`, and re-checks `find-profile` before building so overlapping ticks do not run duplicate refreshes. A run where `refresh` ran (whether it passed or failed) is never counted by `already-checked`, so main is checked again after a refresh or retried after a failed refresh, and a failed or cancelled refresh reports `failure`.

Scheduled runs report a stale profile separately from a real PGSO failure on the target's profile-too-old issue (`Stale-profile PGSO profile too old` or `Stale-profile PGSO profile too old on macOS arm64`), pointing to the failing nightly dry run without blaming main. `stale.py report` deduplicates notes per night SHA using `<!-- pgso-stale-night:<sha> -->` (best-effort at the CLI level because GitHub Issues lacks compare-and-swap; `nightly.yml` serializes `report` jobs per target with a concurrency group), and the next passing check closes both any failure issue and the profile-too-old issue.

A function whose code changed since the night no longer matches its profile record, and a new function, or a Zig generic whose `__func_N` number moved, has no record at all. LLVM compiles both as unprofiled, at -O2, while the nightly, whose profile has a record for every function, compiles a function that never ran as `cold` and `minsize` (`-pgo-cold-func-opt=minsize`). Left alone, that made the stale candidate about 0.8 MiB larger than the nightly's. So a probe run of the same profile use, with `-pgo-warn-missing-function`, first names every function without a usable record, and each gets a record of zero counts, with its control-flow hash and counter count from an instrumentation of this commit's bitcode, merged into the night's profile; profile use then gives it the nightly's own cold treatment. Marking those functions `cold` and `minsize` in the IR instead changed the inliner's choices for their callers before profile use, and so the callers' hashes: on a night's own commit it turned 34 functions without records into 622 mismatches. On a target that trains startup scenarios, the night's startup-exempt functions get no record, since the nightly removes theirs on purpose. The check refuses a profile when the drifted functions, every mismatched record and every function with no record that is not a renumbered Zig generic, pass `MAX_STALE_MISMATCH_SHARE` of its functions. A generic named `<name>__func_<N>` with no record is counted apart and reported, since Zig numbers generics anew as other code changes. The nightly profiled most of them under another number, so such a generic takes its counts from the night's records with the same name but for the number, the same control-flow hash, and the same counter count: the one record's counts when exactly one matches, the element-wise maximum when several do, which errs hotter and so larger, and zero counts when none does. The manifest reports how many were unique, ambiguous, and unmatched, and how many had no instrumentation data and so no record (`renumbered_generic_records`); the four add up to `renumbered_generics`. Every other line profile use writes to stderr is judged by the nightly's rule, `check_profile_use_stderr`. `python3 -m scripts.pgso.stale fidelity` compares a stale candidate built on a night's own source commit, with that night's profile, with the candidate that night built; they must be within `MAX_FIDELITY_SIZE_GAP_MIB`. It compares no sizes when the commit or the profile is not the night's. It does not train, merge shard profiles, build the benchmark pairs, or shape their supplements, since the night's profile already holds the supplements, and it measures no speed. A failure of a scheduled check opens or updates the target's issue, "Stale-profile PGSO check failed" for Linux arm64 or "Stale-profile PGSO check failed on macOS arm64", which names the commit, and the next passing check of that target closes it.

## Bisect a nightly failure

When a nightly PGSO qualification fails, `.github/workflows/pgso-bisect.yml` finds the main commit that broke it. Run it with the last commit that passed and a commit that fails:

```sh
gh workflow run pgso-bisect.yml -f good_sha=<passing commit> -f bad_sha=<failing commit>
gh workflow run pgso-bisect.yml -f good_sha=<passing commit> -f bad_sha=<failing commit> -f mode=single-scenario -f scenario=<name>
```

It probes the first-parent commits from `good_sha` to `bad_sha` in rounds of `width` jobs (4 by default, at most 16). `python3 -m scripts.pgso.nightly_bisect plan` picks each round's commits from the verdicts so far: the first round also probes both ends, so a mode that does not see the failure says so, and each later round cuts the commits still open into `width + 1` parts. A probe checks out its commit, installs that commit's pinned tools, and builds its candidate with that commit's `scripts/pgso/stale.py` and the newest qualified night's profile, then runs the candidate gates and the smoke test. In the `single-scenario` mode it also runs one behavior scenario of that commit's corpus against the candidate, with the runner the nightly behavior shards use.

A probe is good when everything passes and bad when the build, a gate, the smoke test, or the scenario fails. It is skip when it cannot say: the commit predates the stale-profile path, a tool or the night's profile did not install, the code drifted past `MAX_STALE_MISMATCH_SHARE`, the corpus has no such scenario, or the job ended without a verdict. The search never probes a skipped commit again. The report names the first bad commit and the pull request that merged it, or the suspects that skipped commits leave, and fails unless it found the commit. `target` is `aarch64-linux` by default; `aarch64-macos` runs every probe on a macos-15 runner, which is scarce, so use it only for a failure that Linux does not show. The bisect runs only on request and never qualifies a release.
