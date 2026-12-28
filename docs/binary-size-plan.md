# `fx` Binary Size Reduction Plan (Non-PGO, `ReleaseSafe`)

This document captures the full baseline audit, hard constraints, verified anomalies, pitfalls, and phased execution plan for shrinking the `fx` binary on plain `ReleaseSafe` **without PGO/PGSO** and **without losing runtime safety, performance, or features**.

---

## 1. Environment, Worktree & Artifacts

- **Git repo:** `/Users/ec2-user/Developer/Fx/fx` *(do **not** modify — externally switched to `c7107fb2a4 [fix/responses-plaintext-reasoning]` during the audit)*
- **Audit / working worktree:** originally `/tmp/fx-size-audit-wt` (cleared externally after Phase 2 verification); recovered and committed from the permanent on-disk worktree `/Users/ec2-user/Developer/Fx/worktrees/fx-size-opt` on branch `perf/binary-size-reduction` (based on **`18c20ba45bbff2878c79751028743b11845e1902`**, `Merge pull request #7719`).
- **Audit artifact directory (untracked):** `/tmp/fx-size-audit-wt/audit/`
  - `step0-build.log`, `step0-unstripped-build.log`, `baseline-breakdown.txt`, `unstripped-breakdown.txt`
  - `macho_breakdown.py` (exact Mach-O byte parser; `diff = 0`)
  - `unstripped-prefix/bin/fx` (`19,533,376` B, `-Dstrip=false`), `fx-unstripped.dSYM/` (`75,990,650` B)
  - `baseline_regions.json` (`43,079` contiguous non-overlapping regions = `16,273,808` B, `0` B diff)
  - `symbols_unstripped.json`, `top250_symbols.json`, `top200_canonical.json`, `top200_table.md`
  - `file_summary_baseline.json`, `ownership_table.json`, `resolved_ownership.json`, `ownership_rulings.json`
  - `primary_bucket_totals.json`, `bucket_manifest.json`, `final_reconciliation.json`, `final_tables.md`
  - `verify_matrix.json`, `verify/{pri,sec}_*.json` (40 dual-verification files)
  - `red_team_static.json`, `lever_summary.json`, `strip_false_delta.json`, `ablations_all_42.json`, `ablation_entrypoints.md`
  - `cc1_sections.json`, `cc3_generics.json`, `cc4_inlining.json`, `cc5_fmt.json`, `cc6_json.json`, `cc7_embedded.json`, `cc8_cdeps.json`, `cc9_std.json`, `cc10_diagnostics.json`, `cc11_safety.json`, `cc12_hardening.json`
- **Host:** macOS `27.3` (`26C62`), Darwin `27.3.0`, `arm64`, `10` CPUs, `24 GiB` RAM (`449 GiB` disk free).
- **Toolchain:**
  - `zig 0.17.1` (`/Users/ec2-user/.local/share/zig-0.17.1/zig`, `lib_dir` `.../lib`, `std_dir` `.../lib/std`)
  - Homebrew `LLVM 22.1.8` (`/opt/homebrew/opt/llvm@22/bin/{opt,llc,llvm-objdump,llvm-readobj,llvm-dwarfdump,llvm-symbolizer,llvm-nm}`) — **not** on `PATH`
  - `hyperfine 2.0.0` (`/opt/homebrew/bin/hyperfine`), Apple `ld-27200`, `xcrun`, `codesign`, `dsymutil`, `otool`, `nm`, `strip`
  - `bloaty` (`/opt/homebrew/bin/bloaty`) is **broken** (`libprotobuf.37.0.0.dylib` missing) — use `audit/macho_breakdown.py` / `llvm-*` instead.
- **Concurrency cap:** Each `zig build -Doptimize=ReleaseSafe` peaks at **`MaxRSS: 6G`** — run at most **2–3** `zig build`s concurrently on 24 GiB RAM. Keep CPU quiet during `hyperfine` runs.

---

## 2. Hard Constraints & Repository Rules

- **Security baseline:** Runtime safety MUST stay enabled (`ReleaseSafe` / `-Osafe`). **`ReleaseSmall`, `ReleaseFast`, and `@setRuntimeSafety(false)` are out of scope** and must never be used as targets or comparison baselines.
- **No PGO / PGSO:** Replace the 6-hour, 50+ macOS runner profiling/training pipeline. Target a **1-runner, ~4–5 minute** deterministic `ReleaseSafe` build.
- **No performance or speed loss:** Startup latency (`--version`, `--help`, `status`, `sessions`) and CPU-bound paths (`indexer`, `grep_search`, `file_index`, `ui/render_engine`, `ui/transcript`, `display_width`, `text_utils`, `fuzzy_match`, `zstd_decompress`, `sse`, `json/Scanner`, `flate`, `crypto`) must not regress.
- **No lost features** in Phases 0–2. (Product tradeoffs like `trace_log=false` or retiring legacy v1/v2 session formats are deferred to Phase 3.)
- **No commits / pushes / PRs** unless explicitly asked in chat.
- **No skills** opened by orchestrator or subagents (per initial user instruction).
- **No third-party dependencies** (`RULES H6`).
- **Verification (`RULES V8`, `RULES P3`, `src/AGENTS.md`):**
  - Run `zig fmt --check src/` on every code change.
  - Run `zig build test-fx -Dtest-filter='<name>' --summary all` (and relevant `scripts/check-*-boundary.sh` / `scripts/check-architecture-ratchet.sh` / `scripts/check-unused-imports.sh` / `scripts/check-declaration-use.sh`).
  - Always report **both** exact `Δfile` and unquantized `Δpayload` (`Δ__text + Δ__TEXT.__const + Δ__TEXT.__cstring + Δ__DATA.__const + Δ__DATA.__data`) plus startup/bench timing against baseline.
  - Never raise `scripts/binary-size-ceilings.json` in a feature PR; only lower it (and note `scripts/binary_size.py:27` currently has `ENFORCE_BUDGET = False`).

---

## 3. Baseline Snapshot (`18c20ba45b`, `fx` `0.0.21`)

- **Command:** `zig build -Dtarget=aarch64-macos -Doptimize=ReleaseSafe`
- **Build time / RSS:** `158.25 s` (`2m 38s`), `MaxRSS: 6G`, `10/10 steps succeeded`.
- **Exact size:** **`16,273,808` B** (`16.273808 MB` decimal / `15.519913 MiB` binary). *(Note: this doc uses decimal `MB = bytes / 10^6`.)*
- **SHA-256:** `e1cb68320f38ec7de717bdb9820276dbfe5bea9bd58c0f2d438559e9275396d4`
- **Checked-in ceiling (`scripts/binary-size-ceilings.json`):** `16,109,568` B (`15.363 MiB`; baseline is `+164,240` B / `+1.02%` over). Other targets: `aarch64-linux` `16,279,552`, `x86_64-linux` `19,325,952`, `x86_64-macos` `19,620,864`.
- **Existing PGSO reference ceilings (`scripts/pgso/README.md:5`):** `aarch64-macos` `8.750 MiB` (`9.18 MB`; measured up to `8.260 MiB` = `8.66 MB` per `scripts/pgso/macos.py:49`), `aarch64-linux` `9.000 MiB` (measured `8.553 MiB`), `x86_64-linux` `11.500 MiB`.
- **Effective `zig build-exe` flags:** `-fstrip -fno-stack-check -fno-stack-protector -fomit-frame-pointer -fno-error-tracing -fno-sanitize-thread -fno-unwind-tables -Osafe -target aarch64-macos -mcpu baseline`, `-lc`, `-dead_strip`.
- **Zig 0.17.1 internals verified by disassembly of `_ZigLLVMTargetMachineEmitToFile`:**
  - `ReleaseSafe` maps to **`OptimizationLevel::O3`** (hardcoded; no `-mllvm`, `-inline-threshold`, or safe `-Os`/`-Oz` flag in `zig build-exe --help`).
  - `LoopVectorization = false` (unconditional); `LoopUnrolling = true`, `SLPVectorization = true`, `LoopInterleaving = true`, `MergeFunctions = true`.
  - `-target aarch64-macos -mcpu baseline` maps to `apple_m1` (`std/Target.zig:2115`), inheriting `+pauth`.
  - Linker is **`zig ld`** (`LC_BUILD_VERSION tool = 5` = `std.macho.TOOL.ZIG`); `-flld` is unsupported for Mach-O.
  - `build_options` defaults (`build.zig:72–92`): `update_channel="stable"`, `include_experiments=false`, `wasm_surface=.none`, `libfx=false`, `libfx_kernel=false`, `trace_log=true` (hardcoded, not a `-D` flag), `builtin_tools=true` (hardcoded, not a `-D` flag).
- **External deps:** `.dependencies = .{}` (zero third-party Zig/C packages); `0` `.c`/`.h`/`.s` in `src/`; `0` `@cImport`; sole `LC_LOAD_DYLIB` is `/usr/lib/libSystem.B.dylib`.

### 3.1 Baseline Section Breakdown (`0` B diff)

| Section / Region | Bytes (B) | % of File | Notes |
| --- | ---: | ---: | --- |
| `__TEXT.__text` | `14,454,948` | 88.823% | Incl. `1,932` B (`161 × 12`) zero-caller `_*__thunk`s; `7,576` B `compiler_rt`; `0` NOPs |
| `__TEXT.__stubs` + `__stub_helper` | `3,888` | 0.024% | `1,932` + `1,956` (`161` stubs) |
| `__TEXT.__const` | `774,368` | 4.758% | Merged `__literal{4,8,16}` + `fx __const` + `ltmp3` (`18,056` B, 479 JTs) + `crt` (`4,112` B); `69.65%` zero |
| `__TEXT.__cstring` | `525,554` | 3.229% | `19,051` unique NUL strings; `1,989` proper suffixes (`19,389` B) not tail-merged |
| `__DATA_CONST.__got` | `16` | 0.000% | `SG_READ_ONLY`; occupies full `16,384` B page (`16,368` B trailing gap) |
| `__DATA.__const` | `376,912` | 2.316% | Left in `rw-` `__DATA` by `zig ld`; `9,903` rebased ptrs; `85.79%` zero |
| `__DATA.__data` | `31,984` | 0.197% | `8` B `dyld_private` + `31,976` B `fx`; `98.32%` zero (`Progress.global_progress` `18,152`, `net_steps.ring` `10,272`) |
| `__DATA.__la_symbol_ptr` + `__thread_vars` | `1,672` | 0.010% | `1,288` + `384` |
| `mach_header_64` + `load_commands` | `1,736` | 0.011% | `32` + `1,704` (`17` cmds) |
| Zero padding & inter-segment gaps | `49,082` | 0.302% | `4,096` headerpad + `4` + `8` + `44,974` gaps (`13,198` + `16,368` + `15,408`) |
| `__LINKEDIT` | `53,648` | 0.330% | `31,856` code sig (`16 KiB` pages) + `12,310` symtab/strtab (`374` syms, `0` `N_STAB`) + `8,184` dyld + `1,296` indirect + `2` pad |
| **Debug info (`__DWARF` / `N_STAB`)** | **`0`** | **0.000%** | Already stripped; `-Dstrip=false` adds `+3,259,568` B (`+121,312` B `__text` from `std.debug` symbolizer) |
| **Total** | **`16,273,808`** | **100.000%** | Zerofill VM-only: `__bss` `2,221,232` (`92.1%` diag ring buffers), `__thread_bss` `65,936` |

### 3.2 Top Buckets & Key Ablations (Canonical, `16,273,808` B exact)

| Bucket | Attributed (B) | % | Marginal File Δ (B) | Marginal Payload Δ (B) |
| --- | ---: | ---: | ---: | ---: |
| `TUI/rendering` | 2,502,811 | 15.38% | -3,645,808 | -3,618,378 |
| `session` | 1,621,031 | 9.96% | -1,839,696 | -1,827,841 |
| `Zig std` | 1,365,539 | 8.39% | N/A *(5.82 MB incl. inlines)* | — |
| `CLI/config` | 1,268,688 | 7.80% | -2,020,080 | -1,997,953 |
| `core runtime` | 1,170,958 | 7.20% | N/A | — |
| `MCP` | 1,033,527 | 6.35% | -1,050,944 | -1,032,735 |
| `agent loop` | 1,019,184 | 6.26% | -1,132,896 | -1,123,711 |
| `tools` *(14 active + shared)* | 918,337 | 5.64% | -1,100,096 | -1,080,244 |
| `model providers/HTTP` | 799,457 | 4.91% | -788,288 | -766,636 |
| `terminal / PTY` | 639,820 | 3.93% | -427,680 | -410,487 |
| `auth / accounts` | 614,642 | 3.78% | -607,760 | -583,185 |
| `ACP / protocol` | 539,830 | 3.32% | -656,704 | -644,064 |
| `subagents` | 509,250 | 3.13% | -525,344 | -497,757 |
| `diagnostics / trace` | 400,923 | 2.46% | -361,312 *(+ `trace_log`: -459,728)* | -340,111 |
| `permissions` | 356,647 | 2.19% | -361,216 | -347,216 |
| `compactor` | 255,942 | 1.57% | -262,672 | -265,486 |
| `unattributed` *(0 B unknown; all cross-bucket shared)* | 211,531 | 1.30% | N/A | — |
| `workspace / indexer` | 204,262 | 1.26% | -213,424 | -212,694 |
| `skills` | 172,850 | 1.06% | -213,504 | -213,454 |
| `usage` | 115,757 | 0.71% | -262,992 | -241,463 |
| `images / media` | 103,639 | 0.64% | -197,040 | -190,806 |
| Remaining 14 non-zero + 5 zero buckets | 366,184 | 2.25% | *(see `audit/final_tables.md`)* | — |

*(Notable small ablations: `tool_shell` `−345,120`, `tool_web_fetch` `−114,912`, `upgrade` `−82,176`, `tool_toolbox` `−65,664`, `tool_grep_files` `−65,648`, `rex_integration` `−49,248`, `monitor` `−32,832` [`−21,400` payload], `test_controls_shipped` `−16,448` [`−14,545` payload], `hooks` `−16,416`.)*

### 3.3 Key Duplication & Cross-Cutting Numbers

- **Inlining (unstripped DWARF twin, `14,576,260` B `__text`):** `10,035,208` B (**`68.85%`**) inlined across `325,792` sites (`8,871,356` B LLVM `O3` auto + `1,163,852` B forced); `4,531,396` B (`31.09%`) own; `2,388,408` B (`12,533` helpers) is 1-site no-OOL (zero duplication); `7,281,678` B OOL-aware `excl − 1 copy` upper bound; `4,533,612` B `fx → std`. `std/mem/Allocator.zig` = **`1,811,912` B** (`rawFree` `726,788` / `27,046` sites + `free` `505,180` / `21,411` sites). `fx`'s own `69` `inline fn`s = only `82,464` B.
- **Generics:** `244` baseline-eq multi-copy families (`1,732` copies, `944,788` B total, `838,392` B `dup (T − min)`), incl. `118` `Io`/`Thread` spawn wrappers (`190,824` B, `55.8%` inlined `fx` worker code).
- **Formatting:** `std` formatting = **`565,148` B** non-debug (`78,544` OOL + `486,604` inl) across `3,194` prod calls vs `fmt_rt` = **`61,441` B** (`2,732` OOL + `31,148` inl + `27,561` templates across `631` unique strings / `916` prod calls). `TerminalSafe.format` = `49,384` B inlined (`660` ranges).
- **JSON:** `std.json` OOL `64,404` B (`32,888` `stringify_typed`, only `3` `parse_typed` = `3,460` B); inlined `std/json/*` = **`206,676` B** (`Parsed(T).deinit` `95,428` B / `884` sites; `Parsed(Value).deinit` `81,996` / `771`); `json_decode.zig` = `46,512` B OOL + `36,001` B baseline data (`307` types).
- **Sparse/zero data:** `894,146` B (`75.57%`) of `__TEXT.__const` + `__DATA.__const` + `__DATA.__data` is `0x00`; `629,794` B are live sparse default-struct initializers (`>= 64` B, `<= 5%` nonzero).
- **Safety checks (`security`, static `ReleaseSafe`):** `129,792` B exact (panic stubs/pads/traps/strings), `446,156`–`742,112` B with inline guards (`654,908` B central Tier 2). Plus `25,163 / 25,319` `_memset` calls pass `0xaa` (`~302–403` KB call sites). Hardening core = `61,602` B + `15,611` `xpaci` (`62,444` B).
- **Embedded `@embedFile`:** `13` live = `23,766` B payload (`3,620` `system_prompt.md`, `11,946` 7 `.caf`, `8,200` 5 live `cold_blobs` `.deflate`).

---

## 4. Pitfalls & Things NOT to Forget Across Compactions

1. **16 KiB page quantization:** Baseline `__TEXT` is `962 × 16,384 + 3,186` B, so dropping just `> 3,186` B snaps `file_bytes` by `−16,416` B. Always inspect **`Δpayload`** (and `__text`), never `Δfile` alone.
2. **Apple `strip` grows `fx`:** `strip` re-signs with `4 KiB` CodeDirectory pages instead of `16 KiB` (`+95,112` B signature → `+87,688` B net). Always re-sign with `codesign --pagesize 16384`.
3. **PGSO perf lessons (`scripts/pgso/README.md`):**
   - `outline-helpers` (global `noinline` on `std`): `0%` cost on arm64, **up to −12% on `x86_64` streams** (`:504`). Prefer caller-driven `minsize` instead of global `noinline` on `std`.
   - `minsize` / `MachineOutliner` on startup commands (`direct-help`, `direct-version`, `direct-status`, `direct-sessions`) slows short commands (`:26`) — keep them `-O3` + `nooutline`.
   - `MachineOutliner` on `libfx.node` arm64 slowed small-chunk streams by up to 10% (`:507`); `file-index-100k` needed a 15% cap (`:5`).
   - `default<O3>` + `llc -O=3` matches Zig's native speed (`:510`).
   - `ir_size.py` already has 6 profile-free passes (`:286–340`): `outline-helpers`, `sparse-constants`, `overlay-constants`, `zero-fill-globals`, `compact-error-names`, `cold-memops`.
4. **Symbol-name traps:**
   - `l_log.*` is `src/core/session_manager/log.zig`, **not** `std.log` (`0` B). `session_manager` symbols emit unprefixed (`api.*`, `catalog.*`, `log.*`, `session.*`, `schema.*`, `storage.*`, `fold.*`, `recent.*`, `diag.*`).
   - `protocol` emits unprefixed `jsonrpc_codec.*` (imported in prod only by `acp/jsonrpc.zig`).
   - `src/core/shared/cert_chain_check.zig` is overlaid into `std/crypto/Certificate/chain_check.zig`.
   - `l___anon_3818374` (`4,096` B in `std.base64`) is `1,024 × 0xff000000` sentinel initializer, not a copy of `l_base64.standard`.
   - Ryu tables (`10,688` B) are attributed to `std/Io/Writer.zig`, not `std/fmt`.
   - `debug_trace` packed templates = `108,561` B (`3,697` strings), NOT `150,610` B (unstripped `N_STSYM` scan swallowed `42,049` B of unlabeled error names).
   - `libfx_steering.zig` (`5,776` B) backs native `fx acp` mid-turn steering — **do not gate it out**.
   - `l___anon_1749858` (`67,440` B, `web_search_runtime.Runtime`) is retained by `App.web_search_runtime` (`src/main.zig:774`) even when `web_search` is stubbed.
   - `src/core/shared/mem_utils.zig` already exists (used in 26 files); `noinline` is already used 406 times in 86 files; `@branchHint` only 32 times in 2 files.
   - `build.zig` already has `pgso-ir` (`:543`) and `build_std_tls.zig` (`:586`) and `build_cold_blobs.zig` (`:145`).
   - Baseline `fx_zcu.o` retains all `44,281` symbols and `380,110` relocations (because `l_` private symbols are stripped by `zig ld`, not LLVM).
   - `src/core/cli/cli_surface.zig` has `DoctorProgress.sessions` (`808` B) matching both `doctor` and `session`.
   - `std/crypto/tls/Client.zig` unconditionally sends `x25519_ml_kem768` (`0x11EC`, upstream Zig 0.17.1).
   - `build_options.trace_log` and `builtin_tools` are hardcoded at `build.zig:84–85` (not `-D` options).

---

## 5. Phased Execution Checklist

### Phase 0 — Measure first *(no tracked edits)* — **COMPLETE**
- [x] **0.1** Emit unoptimized `ReleaseSafe` `fx.bc` via `zig build pgso-ir` + `--verbose-llvm-bc` (`32.51s` emit / `66.01s` cold w/ `pgso-ir`, `38,902,696` B, `56,786` defined fns) and build 5 profile-free variants in `audit/phase0/`: `v1_o3_apple_ld`, `v2_hot_o3_cold_os`, `v3_hot_o3_cold_oz_no_outline`, `v4_hot_o3_cold_oz_outline`, `v5_all_oz_outline` (all verified: `--version`/`--help`/`status`/`sessions`/`FX_BENCH=1` exit 0, byte-identical stdout, `codesign --verify --strict`, all 22+1 `SimplePanic` kinds intact, Apple `ld` moves ~377 KB `__const` into read-only `__DATA_CONST` + chained fixups).
- [x] **0.2** Benchmarked size, section breakdown, compile time, and `hyperfine` startup (`--version`, `--help`, `sessions`, `status`, `FX_BENCH=1`, `sessions --json` fixture) against baseline `16,273,808` B (`audit/phase0/results.json`). Note: `v5_all_oz_outline` regressed `sessions --json` by **`+6.1%`**, proving `hot_prefixes.txt` (`6,097` hot / `13,346` `std_neutral` / `37,343` cold) protects latency. Also note `v4`/`v5` `iroutliner` adds `+131s`/`+184s` in `opt` and increases startup RSS (`+3%`–`+17.5%`), while `v3` *lowers* startup RSS (`−4%`–`−19.1%`) and runs `−1.2%` to `−8.5%` faster.
- [x] **0.3** **Selected `v3_hot_o3_cold_oz_no_outline` (`11.862 MB`, `147.2s`, faster than baseline) as Phase 2 default**, with `v3` + cold-only `MachineOutliner` (no `iroutliner`) and `v4` (with `ir_size.py` guards for LLVM 22.1.8 #239125/#239126) to be re-checked after Phase 1. *(Note: standalone Zig CPU microbenches `grep-bench`, `file-index-bench`, etc. and longer `benchmarks/*.py` still to be run in Phase 2.6.)*

### Phase 1 — Clean `fx` code fixes *(plain `zig build`, full safety, zero perf loss)*

#### 1A. Leaks & accidental `std` pulls — **COMPLETE** (`16,273,808 → 16,109,680` B, **`−164,128` B / `−1.01%`**, `__bss` `−32,944` B; `audit/phase1a_result.json`)
- [x] **1A.1** Gate `monitor_capture` behind `experiment_build.included and !host_target.is_wasm` (`src/core/execution/managed_execution.zig:614–617` + `:882,886,951,954,972,975`), and guard `AgentsMenu.replaceMonitorRows` / `freeMonitorRows` (`src/core/app/app_agents_runtime.zig:323,2451`) behind `monitor.supported` — verified dropped `monitor_capture`, `monitor/menu.Row.deinit` (`364 B`), and all `13` `regex` symbols.
- [x] **1A.2a** Fixed `src/acp/prompt_test_controls.zig:14–20` gating order (`if (comptime build_options.libfx) return;` at top of `pauseAfterTerminalWrite`/`pauseBeforePermissionInsert`), and gated `store.Options.fail_at` (`24` sites + `InjectedCrash` error checks in `src/core/terminal/store.zig`) behind `builtin.is_test` — verified `InjectedCrash`/`InjectedFailure`/`InjectedCancellationPersistenceFailure` dropped.
- [~] **1A.2b — SKIPPED (active E2E contract):** Do **not** gate the 13 `*_test_controls.zig`, `hold_marker.zig`, or inline `FX_TEST_*` holds (`closer.zig:686`, `orchestrator.zig:11444`). `tests/` has **2,468** `FX_TEST_*` hits across 207 files; local E2E (`tests/e2e/AGENTS.md:45`) and PGSO run against `ReleaseSafe` `stable` (`tests/AGENTS.md:6`: "run the release build that users get"). Would require a maintainer-approved `-Dtest-controls` build flag.
- [x] **1A.3a** Gated `libfx_journal.zig` (`7→0`) + `runtime/journal.zig` (`2→0`) on **`builtin.is_test or build_options.libfx_kernel`** in `src/core/session/session_sink.zig` (`has_journal` file-private) and `src/acp/server.zig` (kept `AcpMethod.parse` `11` `libfx/*` strings intact to preserve busy-prompt `method_not_found` behavior).
- [~] **1A.3b — SKIPPED (active native ACP feature):** Do **not** gate `libfx_hooks.zig` (`24.7 KB`) — native `fx acp` documents and tests `_meta.fx.hooks` / `libfx/hook` in `sdk/semantic-observer-hooks.md` and non-experimental `tests/e2e/acp.test.ts` (keep `libfx_steering.zig` too).
- [~] **1A.4 — SKIPPED (active `stable` code, not leaks):** `hooks_host/exit_signals.zig` kills live process groups for `fx acp`/`fx ask`; `hooks_host/trust.zig` enforces MCP `/trust`, `AI_AGENT=fx`, and `trust.json` write protection; `hook_verbs.zig` is already gated (only 52 B fn-ptr stubs); `session_usage.zig` only links `Usage.add` (`468 B`, `types.Usage` used in 29 files) while all experimental D121 ledger code is already dead-stripped.
- [x] **1A.5** Moved `RequestEstimate.jsonParse` (`src/core/shared/types.zig:2250`) to `json_decode.innerParse` — verified `json.static.innerParse` `3→0`, all `15` `f128` symbols `0`, plus all `22` `compiler_rt` `N_PEXT` symbols dropped (`22→0`).
- [x] **1A.6** Replaced `"{b64}"` with `Base64Encoder.init(std.base64.standard_alphabet_chars, '=')` in `src/core/shared/net_proxy.zig` and `std/http/Client.zig` (SHA-256 pinned in `build_std_tls.zig`) — verified `base64.standard` + `l___anon_3818374` dropped.
- [x] **1A.7** Removed `.rsa_pkcs1_sha1` and stubbed `logSecrets` in `build_std_tls.zig` `tls_client_replacements` — verified `Sha1` `3→0` and `logSecrets` `11→0`.
- [x] **1A.8** Replaced `std.math.big.int.Managed` in `src/core/mcp/json_number.zig` with exact `u128` + `u64` `m==1` + base-`10^9` Knuth D + unit tests — verified `math.big` `12→0`.
- [x] **1A.9** Added `command_admission.osTagName` and updated the 2 runtime `@tagName(command.target_os)` sites (`auto_classifier.zig`, `tool_admission.zig`) — verified `l___zig_tag_name_Target.Os.Tag` `1→0`.
- [x] **1A.10** Unified all 6 `std.posix.E` `@tagName` sites (`bridge.zig`, `app_entry_runtime.zig`, `browser_callback.zig`) onto `std.enums.tagName` — verified `__zig_tag_name_c.darwin.E` `2→0`.
- [x] **1A.11** Switched `src/core/shared/tls_roots.zig` `cache_allocator` from `smp_allocator` to `c_allocator` (libc non-wasm) / `page_allocator` — verified `SmpAllocator` `9→0` (`−32.9 KB` `.bss`).
- [x] **1A.12** Replaced anonymous struct + `writeJsonCompact` in `vision_contracts.zig` with `729` B `comptime` JSON template; hoisted `std.json.parseFromSlice` out of `runBatchAttempt` into `executeRequest` in `vision_executor.zig`.
- [~] **1A.13 — DEFERRED (startup perf risk & 15+ comptime callers):** `command_specs.packCatalog` is strictly comptime (`cli_flags.idTable` takes `*_options` at comptime across 15+ sites, 124 `builtin_commands.` refs) and read on almost every CLI invocation; inflating `20 KB` would add work to the hot startup path.

#### 1B. Giant zero-filled structs — **COMPLETE** (`16,109,680 → 15,830,512` B, **`−279,168` B** in 1B / **`−443,296` B** vs base; `0x00` bytes `−301,941` B; `audit/phase1b_result.json`)
- [x] **1B.1** Added `pub fn initInto(self: *Runtime, config: Config) void` in `src/core/tooling/web_search_runtime.zig` (`OwnedText.bytes = undefined`, `secureZero` when `len > 0`); wired `main.zig`, `acp/server.zig`, `cli_ask.zig` — dropped `l___anon_1749858` (**`67,440` B**).
- [x] **1B.2** Added `initInto` across `TranscriptRuntime`/`TranscriptSlot`/`OwedBytes`, `agents.Agent`, `ScreenSlot`/`ChildAgent`/`AgentsMenu`, `app_instances_runtime.State`, `HiddenDraftScratch`, `composer_stash.State`, `ui.input.runtime.Runtime`/`LaunchCursor`, `core.agent.runtime.agent.Agent`, `WorkerRuntime` — dropped **all 13 named targets (`178,976` B)** plus `l___anon_1747696` (`4,800` B). *(All `14/14` targets dropped on first build; `FolderRelaunch` `1,352` B in `session_persistence.zig:1587` deferred as tiny.)*
- [x] **1B.3** Updated `src/core/net_steps/net_steps.zig` (`slots = undefined`, `next_id = 0` pre-incremented, kept monotonic across `reset()`) — moved exact **`10,272` B** from `__DATA.__data` to `__DATA.__bss`.
- [x] **1B.4** Wrapped session tail-tagged error-union returns (`session_event`/`replay`/`migration`/`projection`/`store`/`log`/`codec`/`json`/`adapter`/`sink`/`persistence`), changed `CatalogRead.candidates` to `?*CandidateIterator` (dropped `2,200` B `l___anon_1913138`), and replaced `HeldTurn` with `HeldTurnSlot`.

#### 1C. Cold-path inlining & existing helpers — **COMPLETE** (`15,830,512 → 15,469,376` B, **`−361,136` B** in 1C / **`−804,432` B / `−4.94%`** vs base; `audit/phase1c_result.json`)
- [x] **1C.1** Added 1-word `noinline` on `TerminalSafe.format` (`text_utils.zig`), `OwnedBody.deinit` (`cache_warmer.zig`), `SkillPromptEntry.deinit` (`skill_runtime.zig`), `Credential.deinit` (`credentials.zig`), `VerifiedDir.close` + `awakeMilliTimestamp` (`io.zig`), `Registry.deinit` (`child_state.zig`), `Page.deinit` (`session_manager/session.zig`), `freeImageAttachmentSlice` (`types.zig`), `freeModelCatalog` (`model_catalog.zig`), `fxHomeParent` (`profile_paths.zig`).
- [x] **1C.2** Migrated `fmt_rt`-compatible calls in `summarize.zig` (10), `tool_host.zig` (77; reverted 6 in `startFailedReport` for fault-injection initial-capacity test parity), `session_adapter.zig` (28), `cli_surface.zig` (39), `cli_replay.zig` (17). Added std-only `"fmt_rt"` to `compactor`'s allowlist in `scripts/check_boundaries.py`.
- [x] **1C.3** Added `deinit_arena_ptr` (private), `deinitParsed`, and `deinit_writer_allocating` (+ 2 unit tests) to `src/core/shared/mem_utils.zig`; migrated `Parsed(T).deinit`, `ArenaAllocator.deinit`, `Writer.Allocating.deinit`, and cold `alloc.free` across 18 top cold files (~800+ sites, skipping hot/streaming-delta paths).
- [x] **1C.4** Added `@branchHint(.cold);` as first statement in 25 strictly cold giant functions (23 in Wave 1C-A + `compactPart` + `Catalog.searchTools`).
- [x] **1C.5** Fixed `cloneTerminalFailure` dead `.success` branch (`src/tools/shell/shell.zig` — dropped all 8 dead `Stringify.write` symbols, `−9,964` B / `−8,856` B net); switched all 113 `compactor.trace` calls onto `fmt_rt.print` + `noinline recordFormatted` (removed `supportsFmtRt` fallback, `−2,796` B); type-erased `mcp_host/model.Operations` behind `CatalogSource` + `OperationsImpl` (`core.mcp_host.* −556` B, `acp.server.* −5,272` B); replaced `src/protocol/jsonrpc_codec.zig` `writeJsonStr` with `std.json.Stringify.encodeJsonString` (keeping `src/protocol/` std-only per RULES A5).

#### 1D. Lock in the savings *(partial — ceiling PR must be standalone per `_ceiling_change_failure`)*
- [ ] **1D.1** *(Standalone follow-up PR after CI measures all 4 targets)* Flip `ENFORCE_BUDGET = True` in `scripts/binary_size.py:27` (updating `scripts/tests/test_binary_size.py:888,1115`) and ratchet `scripts/binary-size-ceilings.json` down (`aarch64-macos` now `15,469,376` B vs `16,109,568` B ceiling; `_ceiling_change_failure` at `scripts/binary_size.py:265–280` forbids mixing ceiling edits with other files in a PR).
- [x] **1D.2** Added `scripts/check_forbidden_symbols.py` + `scripts/tests/test_check_forbidden_symbols.py` (registered in `scripts/tests/ci_modules.txt`; catches `85` baseline violations / `100` with `--check-binary-symbols` across `Sha1`, `logSecrets`, `math.big`, `SmpAllocator`, `Target.Os.Tag`, `__zig_tag_name_c.darwin.E`, `monitor_capture`, `regex`, `libfx_journal`, `runtime.journal`, `innerParse`, `base64.standard`, `f128`, `InjectedCrash`/`InjectedFailure`, and `0` on Phase 1C; intentionally excludes `FX_TEST_*`).

### Phase 2 — Replace 6-hour PGSO with a 1-runner, ~3-min profile-free build — **DRIVER & BENCHMARKS COMPLETE** *(CI cutover & PGSO deletion deferred for explicit approval)*
- [x] **2.1** Added `scripts/split_opt_hot_prefixes.txt` (with `!exact: > exact: > !<prefix> > <prefix>` exclusions; `0` zero-hit rules after removing `ui.app`; trimmed cold `crash_panic.`, `main.App.*`, cold `crypto.*` handshake/cert, cold `core.config.*`, cold `ui.terminal.*`; added `approval_review`, `session_manager`, `first_frame`, `hash.wyhash.`, `core.shared.link_rows.`, `core.agent.presentation.inline_render.`, `schema.`, `fmt.parseInt`, `exact:fmt.charToDigit`, `sort.pdq.`, `heap.ArenaAllocator.`) and `scripts/split_opt_std_neutral.txt` (`mem.`, `Io.`, `array_list.`, `array_hash_map.`, `hash_map.`, `ascii.`).
- [x] **2.2** Added `.grep => grep_bench` to `PgsoArtifact` in `build.zig` and built `scripts/split_opt_build.py` reusing `zig build pgso-ir` + `--verbose-llvm-bc` (`ReleaseSafe` only, zero PGO, zero `iroutliner`).
- [x] **2.3** `annotate_bitcode` (LLVM 22 C API, `2.07s`) tags hot functions (`5,828`, incl. `58` hot `noinline` helpers) with `"nooutline"`, leaves `std_neutral` (`12,621`) untouched, preserves `cold`/`noinline`/`alwaysinline`/`optnone`/`naked`, and tags cold functions (`36,576`) `minsize` + `cold` (default `oz`) or `optsize` (`os`).
- [x] **2.4** Runs `opt -passes=default<O3>,mergefunc,constmerge` + `llc -filetype=obj -O=3` (optional arm64-only `--cold-machine-outliner`; default `oz` without reruns outperformed `fx-oz-mo` on speed while landing at `10.30 MB` vs `9.96 MB`).
- [x] **2.5** macOS links via Apple `ld` with **`-lSystem` before `libcompiler_rt.a`** (resolves `_memcpy`/`_memmove`/`_memset`/`_memset_pattern16` to SIMD `libSystem` `_platform_*`; `libcompiler_rt.a` not pulled into `fx-oz` at all; promotes `__DATA.__const` to read-only `__DATA_CONST` RELRO; `0` B inter-segment gaps) → `strip -S -x` → `codesign --force --sign - --options linker-signed --pagesize 16384`. Linux delegates to `scripts.pgso.linux.link_candidate_binary` (`selector="split_opt"`, not yet tested on a Linux host).
- [x] **2.6** Verified & benchmarked on 1 runner (`audit/phase2_tuned_result.json`): **`10,302,496` B (`10.30 MB` / `9.83 MiB`, `−5.97 MB` / `−36.69%` vs baseline)** in **`166.5s` cold / `106.8s` cached**; `ui_activity` **`−8.06%`** (faster), `approval_review combined` **`+0.67%`**, `approval_review edge` `+5.99%` (`+0.16 ms`), `file_index` **`−1.30%`**, `grep` **`+0.45%`**, `session_list_pages.py` (19k) **`+0.22%` wall / `+1.60%` user**, `--version` **`−2.48%`**, `--help` **`−2.78%`**, `FX_BENCH=1` **`−4.31%`**, `status` **`+0.08%`**, `sessions --json` **`+1.34%`**. `128/128` Python guard/unit tests PASS, `check_forbidden_symbols` `0` violations, `check_stable --run` PASS, `codesign --verify --strict` PASS, `23/27` `SimplePanic` strings intact, byte-identical stdout parity.
- [ ] **2.7** *(Deferred for explicit approval)* Wire `scripts/split_opt_build.py` into `.github/workflows/{release,release-dry-run,nightly,pr}.yml`, verify Linux `aarch64`/`x86_64` hosts + `sdk-napi-pgso`, and delete the 79-job PGSO workflows + `scripts/pgso/` (12 workflow files). *(Bonus finding: `scripts/pgso/macos.py:343–344` also passes `compiler_runtime` before `system_stub`.)*

### Phase 3 — Optional further reduction *(only after Phase 1 + 2)*
- [ ] **3.1** Re-measure final Phase 1 + 2 binary.
- [ ] **3.2** Evaluate product/safety tradeoffs (`trace_log=false`, retiring legacy v1/v2 session migration `111 KB`, or `0xaa` poisoning).
- [ ] **3.3** Simplify/unify largest subsystems (5 provider `*_protocol.zig`, TUI, session, CLI) or split optional modes (`fx acp`, `mcp_owner`, `doctor`, `replay`, `usage`).
- [ ] **3.4** Optional: replace `opt`/`llc` wrapper with upstream Zig safe size mode or tiny Zig fork.

---

## 6. Progress Log

| Date (UTC) | Phase / Step | File Size (B) | Δ File vs Base (B) | Δ Payload vs Base (B) | Build Time | Perf / Notes |
| --- | --- | ---: | ---: | ---: | ---: | --- |
| 2026-12-28 | Baseline (`18c20ba45b`) | `16,273,808` | `0` | `0` | `158.25 s` | Official `ReleaseSafe`, `strip=true`, `zig ld` |
| 2026-12-28 | Phase 0 `v1_o3_apple_ld` | `16,326,800` | `+52,992` | `+92,920` (`__text`) | `195.09 s` (`228.59 s` cold) | `--version -8.4%`, `sessions --json -1.9%`; RELRO `__DATA_CONST` `393,216` B |
| 2026-12-28 | Phase 0 `v2_hot_o3_cold_os` | `13,650,992` | `-2,622,816` | `-2,584,717` (`__TEXT`) | `154.86 s` (`188.36 s` cold) | `--version -8.7%`, `sessions --json -1.6%`, `status -1.2%` |
| 2026-12-28 | Phase 0 `v3_hot_o3_cold_oz_no_outline` | `11,861,648` | `-4,412,160` | `-4,361,224` (`__TEXT`) | `147.17 s` (`180.67 s` cold) | `--version -8.5%`, `sessions --json -1.2%`, RSS `-4%` to `-19%`; **Phase 2 default** |
| 2026-12-28 | Phase 0 `v4_hot_o3_cold_oz_outline` | `10,449,872` | `-5,823,936` | `-5,777,920` (`__TEXT`) | `282.89 s` (`316.39 s` cold) | `--version -7.9%`, `sessions --json +0.8%`, `iroutliner` `+131s`, RSS `+3%`–`+11%` |
| 2026-12-28 | Phase 0 `v5_all_oz_outline` | `9,218,608` | `-7,055,200` | `-7,001,551` (`__TEXT`) | `328.92 s` (`362.42 s` cold) | `--version -7.6%`, `sessions --json +6.1%` (regression); RSS `+17.5%` |
| 2026-12-28 | **Phase 1A** (plain `zig build`) | **`16,109,680`** | **`-164,128`** | **`-152,266`** | `158.4 s` | `12/12` symbols dropped; `__bss` `-32,944` B; `32/32` checks; `1,988/1,992` tests PASS |
| 2026-12-28 | **Phase 1B** (plain `zig build`) | **`15,830,512`** | **`-443,296`** (`-279,168` in 1B) | **`-428,778`** (`-276,512` in 1B) | `150.8 s` | `14/14` targets + 3 bonus dropped; `0x00` `-301,941` B; `fx-term.wasm` `-224,869` B; `4,333/4,339` tests PASS |
| 2026-12-28 | **Phase 1C** (plain `zig build`) | **`15,469,376`** | **`-804,432`** (`-361,136` in 1C) | **`-786,877`** (`-358,099` in 1C) | `147.8 s` | `__text` `-357,124` B; 8 dead `Stringify` dropped; `fx-core.wasm` `-98,764` B; `4,125+111+712` tests PASS |
| 2026-12-28 | **Phase 2** `fx-oz` (tuned, zero PGO) | **`10,302,496`** | **`-5,971,312`** (`-36.69%`) | **`-5,926,338`** (`0` B gaps) | `166.5 s` cold (`106.8 s` cached) | **9.83 MiB**; RELRO `__DATA_CONST`; `0` forbidden syms; `23/27` `SimplePanic`; `ui_activity -8.06%`, `session_list_pages +0.22%`, `FX_BENCH=1 -4.31%` |
| 2026-12-28 | Phase 2 `fx-oz-mo` (untuned, +MO reruns) | `9,957,376` | `-6,316,432` (`-38.81%`) | `-6,271,458` | `167.7 s` cold (`106.8 s` cached) | **9.50 MiB**; optional arm64 `--cold-machine-outliner` (`status +2.19%`, `sessions --json +3.25%` before tuning) |
