# Binary-size CI fix recipes

Step-by-step remedies for every binary-size CI gate. Never disable runtime safety (`ReleaseSmall`, `ReleaseFast`, `@setRuntimeSafety(false)`), drop features, or raise a baseline/ceiling inside a code PR (`RULES M2`, `RULES P3`).

---

## 1. `check_binary_size_hygiene` failure

**Trigger:** Source linter flags one of the 6 zero-tolerance rules (`std_math_big`, `std_smp_allocator`, `fmt_b64_spec`, `mem_utils_deinit_arena_by_value`, `release_mode_unsafe`, `pinned_noinline`) or an increase over `scripts/binary_size_hygiene_baseline.json` in one of the 7 shrinking-ratchet rules (`debug_trace_error_name`, `queued_prompt_by_value`, `raw_arena_parsed_deinit`, `raw_fmt_print`, `set_runtime_safety_false`, `std_json_inner_parse`, `tag_name_errno_or_os`) in production `src/`. *(Note: `std.base64.standard`, un-gated dev features, `libfx_journal`, and fault hooks are caught by `check_forbidden_symbols`; `split_opt_*` hot-prefix hits and caps are caught by `check_split_opt_artifact`.)*

1. Read the reported file, line, and rule name.
2. Replace with the approved idiom from `SKILL.md`:
   - `std_math_big` → fixed-width or bounded arithmetic (see `src/core/mcp/json_number.zig`).
   - `std_smp_allocator` → passed allocator (`RULES A8`), or `std.heap.c_allocator` (non-WASM libc) / `std.heap.page_allocator`.
   - `fmt_b64_spec` (`"{b64}"` / `"{b64e}"`) → `std.base64.Base64Encoder.init(...)`.
   - `mem_utils_deinit_arena_by_value` (`deinit_arena(`) → `mem_utils.deinit_arena_ref(&arena)`.
   - `release_mode_unsafe` / `set_runtime_safety_false` → keep `ReleaseSafe` and runtime safety enabled.
   - `pinned_noinline` → restore `noinline` on the flagged Phase 1C.1 declaration.
   - `debug_trace_error_name` → replace `{s}` + `@errorName(e)` with `{t}` + `e` (or run `python3 -m scripts.check_binary_size_hygiene --fix` for simple single-line calls).
   - `raw_fmt_print` → `fmt_rt.{allocPrint,bufPrint,print,appendPrint}` (`src/core/shared/fmt_rt.zig`).
   - `raw_arena_parsed_deinit` → `mem_utils.deinit_arena_ref(&arena)` / `mem_utils.deinitParsed(parsed)` / `mem_utils.deinit_writer_allocating(&out)`.
   - `std_json_inner_parse` → `json_decode.innerParse` (`src/core/shared/json_decode.zig`).
   - `tag_name_errno_or_os` → `std.enums.tagName` / `command_admission.osTagName` (or comptime `builtin.target.os.tag`).
   - `queued_prompt_by_value` → pass `*const QueuedPrompt` (or `*QueuedPrompt`).
3. Do not bump the hygiene ratchet baseline or suppress the rule (`RULES M2`). `--write` only allows tightening (pass `--init --write` only when creating a new baseline), and CI verifies PRs with `--check-baseline-against OLD.json`.
4. **Verify:** `python3 -m scripts.check_binary_size_hygiene` and relevant `zig build test-fx -Dtest-filter='<name>' --summary all`.

---

## 2. `check_forbidden_symbols` failure

**Trigger:** `defined_symbol`, `any_symbol` (`f128` helpers such as `__addtf3`, `__divtf3`, `roundf128`, `logl`), `binary_marker` (`InjectedCrash`, `InjectedFailure`, `InjectedCancellationPersistenceFailure`, `CLIENT_HANDSHAKE_TRAFFIC_SECRET`, `SERVER_HANDSHAKE_TRAFFIC_SECRET`), `safety_panic` (`--min-simple-panic`), `empty_symtab` (see #3 below), or `link_map` (see #10 below).

1. Inspect the `PATTERN`, `TYPE`, and `MATCH` columns (use `--json` if needed).
2. Find the new reference in `src/` (or check unstripped link map / `llvm-objdump` / LLVM bitcode from `zig build pgso-ir`):
   - `Sha1.`, `Sha224`, `crypto.aegis.`, `tls.Client.logSecrets`, `*_TRAFFIC_SECRET` → stop calling the weak suite or TLS secret logger; verify `build_std_tls.zig` overlay is still applied.
   - `math.big.` → replace with fixed-width/bounded arithmetic (see `src/core/mcp/json_number.zig`).
   - `heap.SmpAllocator.` → use an explicit passed allocator (`RULES A8`), or `std.heap.c_allocator` (non-WASM libc) / `std.heap.page_allocator`. On static musl Linux targets (`x86_64-linux`, `aarch64-linux`, `*-linux-musl`), Zig 0.17.1 `lib/c/malloc.zig` backs `malloc` with `std.heap.SmpAllocator.vtable` when `!builtin.single_threaded`; `check_split_opt_artifact` passes `--allow-musl-malloc-smp` automatically for those targets while keeping `src/` zero-tolerance and macOS/glibc strictly forbidden.
   - `base64.standard` → replace `"{b64}"`/`"{b64e}"` or `std.base64.standard` with `std.base64.Base64Encoder.init(...)`.
   - `parse_float.decimal.Decimal(f128)` or `__*tf*` / `roundf128` / `logl` → switch `std.json.innerParse` / `parseFromValue` onto `json_decode.*` (`src/core/shared/json_decode.zig`) and avoid `f128` / `c_longdouble` arithmetic.
   - `__zig_tag_name_Target.Os.Tag`, `__zig_tag_name_c.darwin.E`, `__zig_is_named_enum_value_c.darwin.E`, `__zig_tag_name_os.linux.E`, or `__zig_is_named_enum_value_os.linux.E` → use `command_admission.osTagName` or `std.enums.tagName`.
   - `core.monitor.capture.`, `core.monitor.menu.Row.deinit`, `core.regex.regex.` → gate behind `comptime experiment_build.included` (and `!host_target.is_wasm` / `monitor.supported`).
   - `core.session.libfx_journal.`, `runtime.journal.` → gate behind `comptime builtin.is_test or build_options.libfx_kernel` (keep `libfx_hooks` and `libfx_steering` intact).
   - `InjectedCrash` / `InjectedFailure` / `InjectedCancellationPersistenceFailure` → gate `fail_at` and injected error checks behind `comptime builtin.is_test` (keep `FX_TEST_*` E2E holds intact).
   - `safety_panic` (`--min-simple-panic`) → confirm the build is `ReleaseSafe` with no `@setRuntimeSafety(false)` or `ReleaseSmall`/`ReleaseFast` override, and that safety panic paths were not stripped or corrupted.
3. Never pass `--allow` in CI to hide a regression (`RULES M2`).
4. **Verify:** `python3 -m scripts.check_forbidden_symbols --binary <unstripped-or-fx> --check-binary-symbols --require-symbols` (or `--object <obj> --binary <stripped-fx>`).

---

## 3. Stripped binary (or missing symbol table / bloated code signature)

**Trigger:** `check_forbidden_symbols --require-symbols` (enabled by default) emits `empty_symtab` (`0 defined symbols` or `0 local defined symbols`), `binary_size_attribution.py` reports a missing `.symtab`, a final release binary is unexpectedly unstripped, or manual `strip` grew a macOS binary by ~88 KiB.

1. For symbol inspection, pass the unstripped artifact (`zig build -Doptimize=ReleaseSafe -Dstrip=false`; on Linux `stable`, run `strip --strip-debug` before `check_stable` so DWARF does not trip raw-byte scans while `.symtab`/`.strtab` stay intact), the pre-strip linked binary saved with `scripts/split_opt_build.py --keep-pre-strip`, or the compiled object saved with `--keep-obj <dir>/fx.o`. If an ELF `.o` shows only synthetic local symbols (`OUTLINED_FUNCTION_*`, `_pgso.*`, `.LCPI*`), run `scripts.split_opt.ir_size name-functions` before `llc` (done automatically by `split_opt_build.py` on Linux).
2. For a final release binary reported as *unstripped*, build through `scripts/split_opt_build.py` (which runs `strip -S -x` on macOS) or plain `zig build -Doptimize=ReleaseSafe` (default `-Dstrip=true`).
3. If you ran `strip` manually on macOS, re-sign with 16 KiB pages so `CodeDirectory` does not revert to 4 KiB pages:
   ```sh
   codesign --force --sign - --options linker-signed --pagesize 16384 <path-to-fx>
   ```
4. **Verify:** Re-run `check_forbidden_symbols` (with `--require-symbols` on the unstripped binary/object) and `codesign --verify --strict <path-to-fx>` on macOS.

---

## 4. Zero-filled blob

**Trigger:** `check_split_opt_artifact` reports a large zero-dominated constant or initialized global in `__TEXT.__const`, `__DATA_CONST.__const`, `__DATA.__const`, `__DATA.__data` (or `.rodata`/`.data`).

1. Locate the reported symbol in the unstripped binary or link map (or inspect the struct whose default initializer it is).
2. Change fixed-size zero-initialized buffers inside structs/globals from `= @splat(0)` (or zero defaults) to `= undefined` plus an explicit length/count field.
3. Replace by-value default-struct constructors that copy giant `.{}` templates with `initInto(self: *T, ...)` that initializes only active fields and leaves scratch buffers untouched (see `src/core/input/picker_state.zig`, `src/core/tooling/web_search_runtime.zig`).
4. For module-level ring buffers, ensure the initial state is all-zero/undefined so it lands in `.bss` rather than `.data` (see `src/core/net_steps/net_steps.zig`).
5. **Verify:** Re-run `scripts/split_opt_build.py` and confirm `check_split_opt_artifact` passes.

---

## 5. `>64 KB` stack frame

**Trigger:** `check_split_opt_artifact` flags a function whose prologue allocates more than 64 KiB of stack space.

1. Inspect the flagged function for:
   - By-value large structs created on the stack (`var app = App.init(...)` instead of `App.initInto(app, ...)`).
   - Large structs passed by value (e.g., `QueuedPrompt` instead of `*const QueuedPrompt`).
   - Cold helpers getting inlined and merging their locals into the caller's frame.
   - Repeated by-value `ArenaAllocator` / `HistoryTurn` copies inside `defer` blocks.
2. Switch large constructors to `initInto(self: *T, ...)` (heap-allocate the outer owner when appropriate, as in `App.initInto` and `AskContext.initInto`), pass large structs by `*const T`, and mark cold helpers `noinline` (note `--cold-frame-guard` defaults to `max_alloca=2048, max_insns=400`).
3. Replace `arena.deinit()` with `mem_utils.deinit_arena_ref(&arena)` and hoist repeated cleanup into `noinline` `*ExitScope` helpers.
4. **Verify:** Re-run `scripts/split_opt_build.py` and relevant unit tests.

---

## 6. `>32 KB` single function

**Trigger:** `check_split_opt_artifact` flags a single compiled function exceeding 32 KiB (or a function regressed past its existing allowance).

1. Check whether the function is accidentally matching `scripts/split_opt_hot_prefixes.txt` (getting `-O3` aggressive inlining). If it is cold, add a narrow `!<exact-or-prefix>` exclusion and verify benchmarks do not regress.
2. Extract cohesive cold sub-branches into `noinline` helpers and add `@branchHint(.cold);` as the first statement of giant cold entry functions.
3. Consolidate repeated `return error.X;` exits on `!BigStruct` using the `inline fn failX` / `noinline fn failXDynamic` pair.
4. Consolidate multiple outer `defer` statements into one `*ExitScope` (`OuterLoopScope.releaseOuter`, `AskExitScope.release`) and migrate cold formatting/cleanup onto `fmt_rt.*` and `mem_utils.*`.
5. **Verify:** Re-run `scripts/split_opt_build.py` and relevant unit tests.

---

## 7. Monomorphization ratchet

**Trigger:** `check_split_opt_artifact` reports more instantiations of a tracked generic family (`array_list`, `hash_map`, `array_hash_map`, `json.Stringify.write`, `Thread.spawn`) than allowed in `scripts/split_opt_artifact_baseline.json`.

1. Identify the new generic family and the concrete type `T` added by your diff.
2. Replace with a type-erased or runtime-dispatched helper:
   - Cold `std.ArrayList(T)` (non-`u8`) → `collections.List(T)`.
   - Cold `std.StringHashMapUnmanaged(V)` / `std.array_hash_map.String(V)` → `collections.StringArrayMap(V)`.
   - Cold `std.fmt.*` → `fmt_rt.*`.
   - `std.json.*` → `json_decode.*`.
   - Repeated `anytype` callbacks or adapters → erase behind a thin non-generic struct or `*const fn` vtable (see `CatalogSource` in `src/core/mcp_host/model.zig`).
3. Do not raise the monomorphization ratchet in a code PR (`RULES M2`). `check_split_opt_artifact --write` only tightens existing caps (pass `--init --write` only to add a new target entry), and CI checks PRs with `--check-baseline-against OLD.json`.
4. **Verify:** Re-run `scripts/split_opt_build.py` and unit tests covering the replaced container or decoder.

---

## 8. `skipped_sink_auto_reachable > 0`

**Trigger:** `check_split_opt_artifact` reports `compress-cold-rodata` skipped `debug_trace` templates because a caller or trace sink became reachable from a crash, signal, fork, or inflate root.

1. Check recent changes to crash handlers (`src/core/app/crash_panic.zig`), signal handlers, `fork` child paths, or `cancel_marker.zig` (`src/core/session/cancel_marker.zig`).
2. Sever any call from those paths into `io_mod.getIo()`, `fallbackIo()`, `debug_trace.*`, or `futexWake`:
   - Use `std.c.clock_gettime(.REALTIME, &ts)` instead of `io_mod` clocks.
   - Use direct `std.os.linux.futex_3arg` (Linux) and `std.c.__ulock_wake` (Darwin) instead of `io_mod.getIo().futexWake`.
   - Avoid logging via `debug_trace` inside panic/signal/post-fork code.
3. Also check whether a newly named function ended up matching `scripts/split_opt/ir_size.py` `_is_fork_callee` (only OS/std prefixes like `c.`, `posix.`, `os.`, `Io.Threaded.`, `process.Child.` should match).
4. **Verify:** Re-run `scripts/split_opt_build.py` and confirm `skipped_sink_auto_reachable == 0` in the `compress-cold-rodata` summary and `check_split_opt_artifact`.

---

## 9. Startup inflate hit

**Trigger:** `python3 -m scripts.check_split_opt_artifact --check-startup-inflate` reports a hit on `__pgso_inflate_once*` or `pgso.ensure_cold_rodata.*` during startup (`FX_BENCH=1`, `--version`, `--help`, `sessions --json`, or `status`).

1. Read the backtrace/caller name printed for the hit.
2. First check whether the startup command really needs to call that cold function on startup. If it is accidental work, move it behind a lazy/on-demand branch (`RULES P1`).
3. If the call is genuinely required on startup (for example after cooling a startup-adjacent function in `scripts/split_opt_hot_prefixes.txt`), add a narrow `exact:` or suffix-free prefix rule (no `__func_N` suffix) for that caller to `scripts/split_opt_rodata_exclude_prefixes.txt`.
4. **Verify:** Re-run `python3 -m scripts.check_split_opt_artifact --target aarch64-macos --summary <dir>/summary.json --binary <dir>/fx --object <dir>/fx.o --unstripped-binary <dir>/fx.pre-strip --link-map <dir>/fx.link.map --check-startup-inflate --work-dir <scratch-dir>` and confirm `0` hits across all 5 startup commands.

---

## 10. `libcompiler_rt.a` pulled on macOS

**Trigger:** `check_forbidden_symbols --link-map` (`link_map` category) or `check_split_opt_artifact` detects `libcompiler_rt.a` in Apple `ld -map`'s `# Object files:` section (wrong link order or a fallback helper pull; SDK `libcompiler_rt.tbd` is allowed).

1. Check `scripts/split_opt_build.py` link arguments: `-lSystem` must appear **before** `libcompiler_rt.a` so `_memcpy`, `_memmove`, `_memset`, and `_memset_pattern16` resolve to `libSystem`'s `_platform_*` SIMD routines.
2. If link order is already correct, inspect the macOS `-map` file or `llvm-nm` to see which `compiler_rt` symbol was pulled (commonly `f128` helpers like `__addtf3` / `__divtf3` / `roundf128` or `__*ti*` wide-int helpers from `std.json.innerParse` / `parseFromValue` or `i128`/`u128` division).
3. Replace the caller with `json_decode.*` or bounded 64-bit arithmetic so no `compiler_rt` fallback is needed.
4. **Verify:** Re-run `scripts/split_opt_build.py` and `python3 -m scripts.check_forbidden_symbols --link-map <path-to-map> --binary <path-to-fx>`.

---

## 11. `binary_size` ceiling or delta failure

**Trigger:** `scripts/binary_size.py` (`ENFORCE_BUDGET = True`) warns at `>= +16 KiB`, fails at `>= +32 KiB` on a `pull_request` or `merge_group`, breaches `scripts/binary-size-ceilings.json`, or reports `scripts/binary-size-ceilings.json changed together with other files`.

1. Inspect the CI step summary from `scripts/binary_size_attribution.py` (top 10 growing namespaces and top 15 growing functions), or run it locally:
   ```sh
   python3 -m scripts.binary_size_attribution \
     --base-nm base.nm --head-nm head.nm \
     --target <target> --total-delta-bytes <delta> \
     --output-json attr.json --output-markdown attr.md
   ```
   (On macOS, collect unstripped symbol sizes via `llvm-nm -S --defined-only` or inspect `size -m <fx>` / link map.)
2. Distinguish real `Δpayload` growth from 16 KiB page quantization (`size -m` on macOS, `size -A` on Linux).
3. Apply the targeted fixes above (`fmt_rt`, `mem_utils`, `debug_trace` `{t}`, `initInto`, `*const T`, `failX`/`failXDynamic`, `*ExitScope`, `collections.List`, `noinline`, `@branchHint(.cold)`, `comptime` gating, dead-code removal via `sh scripts/check-unused-imports.sh` and `sh scripts/check-declaration-use.sh`).
4. If the error says `scripts/binary-size-ceilings.json changed together with other files`, revert the ceiling edit from the code PR. Raise a ceiling only in a separate, standalone PR with maintainer approval (`RULES P3`, `RULES M2`, `.github/CODEOWNERS`).
5. **Verify:** Re-run `scripts/split_opt_build.py` (and `scripts/binary_size.py` against the base commit) and report exact `Δfile` and `Δpayload` in the PR description (`RULES P3`, `RULES V8`).
