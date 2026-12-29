---
name: fx-binary-size
description: Keep fx within its binary-size, stack-frame, and cold-path invariants. Use before editing src/**/*.zig (adding structs, formatting, cleanup, tracing, std imports, JSON parsing, crash or signal handlers, or split_opt_* rules), reviewing a PR that touches binary size, or fixing a CI failure from check_binary_size_hygiene, check_forbidden_symbols, check_split_opt_artifact, or binary_size.
---

# fx binary size

Read this skill before writing or reviewing Zig code that affects code size, data layout, stack frames, or `scripts/split_opt_*`, and before fixing a binary-size CI failure.

## Core invariant

- `fx` is **always** a single static `ReleaseSafe` binary. Never split modes into separate binaries, never drop features or runtime safety checks, and never use `ReleaseSmall`, `ReleaseFast`, or `@setRuntimeSafety(false)`.
- Production builds are zero-PGO and deterministic: `scripts/split_opt_build.py` applies profile-free `Hot -O3 / Cold -Oz` with `--cold-frame-guard`, `--cool-cold-std`, `--data-size-passes`, `--compress-cold-rodata`, and AArch64 `--cold-machine-outliner` plus `--outliner-suffix`.
- Report both exact `Δfile` and unquantized `Δpayload` (`__text` + `__TEXT.__const` + `__TEXT.__cstring` + `__DATA_CONST.__const` + `__DATA.__data` on macOS, or ELF equivalents). macOS 16 KiB page alignment can hide or amplify small file deltas (`RULES P3`).
- `RULES.md` priority wins when goals conflict: **security > durability > performance** (latency, memory, binary size) **> intelligence > everything else**. Never weaken a rule, baseline, or test (`RULES M2`).

## Wrong → Right

| Area | Wrong | Right |
| --- | --- | --- |
| Cold formatting | `std.fmt.allocPrint` / `bufPrint` / `writer.print` / `ArrayList(u8).print` on cold paths | `fmt_rt.allocPrint`, `bufPrint`, `print`, `appendPrint` (`src/core/shared/fmt_rt.zig`; `{s}`, `{d}`, `{x}`, `{X}`, `{c}`, width `<= 255`, ints `<= 64` bits, `<= 24` args). Keep hot/streaming loops and std-only `src/protocol/` (`RULES A5`) on `std`. |
| Trace errors | `debug_trace.logf` / `eventf` with `"{s}"` + `@errorName(e)` | `"{t}"` + `e` (`src/core/shared/debug_trace.zig`; packed templates encode error sets, enums, and tagged unions directly). |
| Cleanup | `arena.deinit()`, removed by-value `deinit_arena`, `parsed.deinit()`, `out.deinit()`, repeated cold `alloc.free` | `mem_utils.deinit_arena_ref(&arena)`, `mem_utils.deinitParsed(parsed)`, `mem_utils.deinit_writer_allocating(&out)`, `mem_utils.free(alloc, s)`, `mem_utils.deinitList(alloc, &list)` (`src/core/shared/mem_utils.zig`; preserves `RULES D7`). |
| Fixed buffers | `buf: [N]u8 = @splat(0)` or zero-filled struct defaults | `buf: [N]u8 = undefined` paired with an explicit length field so sparse blobs stay out of `__const` and `__data`. |
| Large struct init | Returning a large struct by value or copying `.{}` defaults | `initInto(self: *T, ...)` in-place init (see `src/core/input/picker_state.zig`, `App.initInto` in `src/main.zig`, `AskContext.initInto` in `src/core/cli/cli_ask.zig`). |
| Large struct args | Passing large structs (such as `QueuedPrompt`) by value | Pass `*const T` (or `*T` when mutating), matching `src/core/agent/runtime/{orchestrator,interruption,finalization}.zig`. |
| `!BigStruct` returns | Repeated `return error.X;` in functions returning tail-tagged `!BigStruct` | Pair `inline fn failX(err: anytype) @TypeOf(err)!BigStruct` with `noinline fn failXDynamic(err: anyerror) anyerror!BigStruct` (see `src/core/agent/runtime/tool_contracts.zig`). |
| Outer `defer` chains | Many stacked `defer`s duplicated across every exit edge of a huge function | Consolidate into one `*ExitScope` with a single `noinline` release call (see `OuterLoopScope.releaseOuter` in `src/core/agent/runtime/orchestrator.zig`, `AskExitScope.release` in `src/core/cli/cli_ask.zig`). |
| Big integers | `std.math.big` | Fixed-width or bounded arithmetic (see `src/core/mcp/json_number.zig`). |
| SMP allocator | `std.heap.SmpAllocator` / `std.heap.smp_allocator` | Passed allocator (`RULES A8`), or `std.heap.c_allocator` (non-WASM libc) / `std.heap.page_allocator` for process-wide caches (see `src/core/shared/tls_roots.zig`). |
| Base64 | `"{b64}"`, `"{b64e}"`, or `std.base64.standard` | `std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=')` (or `url_safe_alphabet_chars, null`, see `src/core/shared/net_proxy.zig`); decode with `src/core/shared/base64_decode.zig`. |
| JSON parsing | `std.json.innerParse`, `parseFromSlice`, `parseFromValue` | `json_decode.innerParse`, `parseFromSlice`, `parseFromValue` (`src/core/shared/json_decode.zig`; avoids `f128` software floats and per-type parsers). Use `json_decode.text_only` for untrusted text. |
| TLS / hashes | `SHA-1`, `SHA-224`, `AEGIS`, or `tls.Client.logSecrets` | Keep patched out in `build_std_tls.zig` (upstream Zig stdlib files are SHA-256 pinned); never re-enable outside tests. |
| Large enum names | `@tagName(e)` on `std.posix.E` or `std.Target.Os.Tag` | `std.enums.tagName(std.posix.E, e)` (`src/core/shared/os_errors.zig`) and `command_admission.osTagName(tag)` (`src/core/permissions/command_admission.zig`). |
| Feature & test gating | Unconditional `monitor_capture`, dev features, `libfx_journal`, or `fail_at` / `InjectedCrash` | Gate dev features on `comptime experiment_build.included` (plus `!host_target.is_wasm` if host-only; `RULES H4`), `libfx_journal` on `comptime builtin.is_test or build_options.libfx_kernel` (`src/core/session/session_sink.zig`), and test fault hooks (`fail_at`, `InjectedCrash`) on `comptime builtin.is_test` / `build_options`. Keep active stable contracts (`FX_TEST_*`, `libfx_hooks`, `libfx_steering`) intact. |
| Cold inlining | Letting large shared cold helpers inline; dropping pinned `noinline` | Mark cold shared helpers `noinline`; place `@branchHint(.cold);` first in giant cold entry functions; keep the 11 pinned `noinline` declarations below. |
| Cold containers | New cold `std.ArrayList(T)` or `std.StringHashMapUnmanaged(V)` | Prefer `collections.List(T)` (cold non-`u8` `T`) and `collections.StringArrayMap(V)` (`src/core/shared/collections.zig`). Keep `u8` builders and hot paths on `std.ArrayList`. |
| Crash & signal paths | Calling `io_mod`, `debug_trace`, or `futexWake` from crash/signal/fork paths | Use async-signal-safe `std.c.clock_gettime(.REALTIME, &ts)` (`src/core/app/crash_panic.zig`) and direct `std.os.linux.futex_3arg` / `std.c.__ulock_wake` (`src/core/session/cancel_marker.zig`) so `compress-cold-rodata` keeps `skipped_sink_auto_reachable == 0`. |
| Split-opt lists | Broadening `scripts/split_opt_hot_prefixes.txt` or `scripts/split_opt_rodata_exclude_prefixes.txt` with wide prefixes | Add narrow `exact:` or specific suffix-free prefixes (precedence: `!exact: > exact: > !<prefix> > <prefix>`). |
| macOS link order | Passing `libcompiler_rt.a` before `-lSystem` | Always pass `-lSystem` before `libcompiler_rt.a` (`scripts/split_opt_build.py`) so `_memcpy`/`_memmove`/`_memset` resolve to `libSystem` SIMD helpers. |

## Pinned `noinline` declarations (Phase 1C.1)

Keep `noinline` on all 11 of these declarations:

- `TerminalSafe.format` (`src/core/shared/text_utils.zig`)
- `OwnedBody.deinit` (`src/core/agent/runtime/cache_warmer.zig`)
- `SkillPromptEntry.deinit` (`src/core/skills/skill_runtime.zig`)
- `Credential.deinit` (`src/core/auth/credentials.zig`)
- `VerifiedDir.close` and `awakeMilliTimestamp` (`src/core/shared/io.zig`)
- `Registry.deinit` (`src/core/subagent/child_state.zig`)
- `Page.deinit` (`src/core/session_manager/session.zig`)
- `freeImageAttachmentSlice` (`src/core/shared/types.zig`)
- `freeModelCatalog` (`src/core/gateway/model_catalog.zig`)
- `fxHomeParent` (`src/core/shared/profile_paths.zig`)

## Compact error-return & layout idioms

When a function returns `!BigStruct` from many error sites, avoid duplicating tail-tagged error stores at every exit:

```zig
inline fn failOutcome(err: anytype) @TypeOf(err)!BigStruct {
    return @errorCast(failOutcomeDynamic(err));
}

noinline fn failOutcomeDynamic(err: anyerror) anyerror!BigStruct {
    return err;
}
```

For large structs, expose `initInto(self: *T, ...)` with a comptime field-count check (see `src/core/auth/auth_runtime.zig`, `src/core/session/session_persistence.zig`, `src/core/tooling/web_search_runtime.zig`) so newly added fields cannot stay uninitialized while scratch arrays stay `= undefined`.

## Symbol traps & exclusions to keep

- `api.*`, `catalog.*`, `log.*`, `session.*`, `schema.*`, `storage.*`, and `fold.*` come from `src/core/session_manager/` (`log.*` is not `std.log`). `jsonrpc_codec.*` comes from `src/protocol/`.
- Do **not** gate out `FX_TEST_*` holds, `libfx_hooks.zig`, `libfx_steering.zig`, `hooks_host/exit_signals.zig`, or `hooks_host/trust.zig` — they are active stable contracts.
- Never put brittle `__func_N` suffixes into `scripts/split_opt_hot_prefixes.txt` or `scripts/split_opt_rodata_exclude_prefixes.txt`. After adding a `!<prefix>` exclusion to `split_opt_hot_prefixes.txt`, verify both startup inflate and relevant benchmarks.

## CI gates at a glance

| Gate | Checks | Run when |
| --- | --- | --- |
| `scripts.check_binary_size_hygiene` | 6 zero-tolerance rules (`std_math_big`, `std_smp_allocator`, `fmt_b64_spec`, `mem_utils_deinit_arena_by_value`, `release_mode_unsafe`, `pinned_noinline`) and 7 shrinking-ratchet rules (`debug_trace_error_name`, `queued_prompt_by_value`, `raw_arena_parsed_deinit`, `raw_fmt_print`, `set_runtime_safety_false`, `std_json_inner_parse`, `tag_name_errno_or_os`) across production `src/` | Every `src/` edit |
| `scripts.check_forbidden_symbols` | Defined symbol bans, `f128` `compiler_rt`, raw binary markers, `empty_symtab` (`--require-symbols`, default on), `libcompiler_rt.a` (`--link-map`), `--min-simple-panic` | After building unstripped binary or `.o` |
| `scripts.check_split_opt_artifact` | Binary size cap, forbidden symbols, `SimplePanic` count, writable `.data`, zero blobs, `>64 KB` frames, `>32 KB` fns, 10 surviving pinned `noinline` syms, monomorphization ratchet (`array_list`, `hash_map`, `array_hash_map`, `json.Stringify.write`, `Thread.spawn`), `hot_pct` and zero-hit hot rules, `skipped_sink_auto_reachable`, `libcompiler_rt.a`, optional `--check-startup-inflate` | Auto-run by `scripts.split_opt_build` (`--enforce-artifact`, default auto for `fx` targets in baseline) |
| `scripts.binary_size` | `>= +16 KiB` warn, `>= +32 KiB` fail (`pull_request` / `merge_group`, `ENFORCE_BUDGET = True`, no `--growth-label` bypass), ceiling breaches, standalone ceiling PR rule | CI against base commit |

## Pre-PR and post-PR workflow

1. **Static hygiene (run on every `src/` change):**

   ```sh
   python3 -m scripts.check_binary_size_hygiene
   zig fmt --check src/
   sh scripts/check-unused-imports.sh
   sh scripts/check-declaration-use.sh
   zig build test-fx -Dtest-filter='<name>' --summary all
   ```

   Pass `--fix` to rewrite simple single-line `debug_trace`/`trace` `{logf,eventf}` `{s}` + `@errorName(expr)` calls to `{t}` + `expr`. Show that any new regression test fails before your fix (`RULES V4`). Keep third-party dependencies out (`RULES H6`).

2. **Forbidden symbols and raw markers (run against an unstripped binary or object):**

   ```sh
   python3 -m scripts.check_forbidden_symbols --binary <path-to-fx> --check-binary-symbols --require-symbols --min-simple-panic 20
   ```

   When inspecting a stripped final binary, also pass `--object <path-to-obj>` (saved via `split_opt_build.py --keep-obj`) or `--unstripped-binary <dir>/fx.pre-strip` (saved via `--keep-pre-strip`). On Linux ELF, run `strip --strip-debug` before `check_stable` on `-Dstrip=false` binaries (drops DWARF `.debug_*` while keeping `.symtab`/`.strtab`), and pass `--allow-musl-malloc-smp` only for static musl Linux targets (`x86_64-linux`, `aarch64-linux`, `*-linux-musl`, where Zig 0.17.1 `lib/c/malloc.zig` backs `malloc` with `SmpAllocator.vtable`; `src/` stays zero-tolerance and macOS/glibc keep it forbidden).

3. **Full split-opt build and artifact check:**

   ```sh
   python3 -m scripts.split_opt_build --target aarch64-macos --work-dir <dir> --output <dir>/fx
   ```

   `split_opt_build.py` automatically runs `ir_size.py name-functions` on Linux ELF before `llc` (so `private` Zig functions appear as `STT_FUNC` in `.symtab`), keeps a temporary pre-strip binary when enforcing (pass `--keep-pre-strip` to retain `<work-dir>/<artifact>.pre-strip` for `--check-startup-inflate`, `gdb`, or `check_split_opt_artifact --init --write`), and runs `check_split_opt_artifact` via `--enforce-artifact` (default on for `--artifact=fx` without `--skip-link` when `--target` is in `scripts/split_opt_artifact_baseline.json`; disable locally with `--no-enforce-artifact`).

   Whenever you touch startup code, `scripts/split_opt_hot_prefixes.txt`, or `scripts/split_opt_rodata_exclude_prefixes.txt`, run `check_split_opt_artifact` directly with `--check-startup-inflate` (requires `--unstripped-binary` or `<work-dir>/fx.pre-strip`, plus a non-system-temp `--work-dir`):

   ```sh
   python3 -m scripts.check_split_opt_artifact \
     --target aarch64-macos \
     --summary <dir>/summary.json \
     --binary <dir>/fx \
     --object <dir>/fx.o \
     --unstripped-binary <dir>/fx.pre-strip \
     --link-map <dir>/fx.link.map \
     --check-startup-inflate \
     --work-dir <scratch-dir>
   ```

   On macOS, if you ever invoke `strip` manually, re-sign with `codesign --force --sign - --options linker-signed --pagesize 16384`; bare `strip` re-signs with 4 KiB pages and inflates `__LINKEDIT`.

4. **Baselines, ceilings, and PR report:**

   - **Never raise baselines or `scripts/binary-size-ceilings.json` in a code PR** (`RULES M2`, `RULES P3`, `.github/CODEOWNERS`). Both `scripts.check_binary_size_hygiene` and `scripts.check_split_opt_artifact` refuse to inflate baselines on `--write` (use `--init --write` only when creating a brand-new baseline or target entry) and support `--check-baseline-against OLD.json` to verify no cap or allowlist loosened. `scripts/binary_size.py` rejects editing `scripts/binary-size-ceilings.json` alongside other files. Lower ceilings when size drops; raise them only in a dedicated, approved PR.
   - Report exact `Δfile` and `Δpayload` (and startup timing when relevant) against the same base build, plus which checks ran and what they do not cover (`RULES P3`, `RULES V8`).
   - If a CI check fails on a PR, apply the matching recipe in [references/fix-recipes.md](references/fix-recipes.md) instead of weakening the check.

## References

- [references/fix-recipes.md](references/fix-recipes.md): step-by-step fixes for every binary-size CI failure.
- `docs/binary-size-plan.md`: measured baseline, section breakdown, and Phase 1–5 rationale.
- `scripts/binary_size.py` and `scripts/binary_size_attribution.py`: budget thresholds and symbol growth attribution.
