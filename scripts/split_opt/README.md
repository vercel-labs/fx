# `scripts/split_opt`

Shared LLVM IR and AArch64 assembly size-optimization passes used by `scripts/split_opt_build.py` and the PGSO pipeline (`scripts/pgso/`). This package does not import the PGSO package.

## Modules

- **`ir_helpers.py`** — Shared error/cancellation types (`PgsoError`, `PipelineCancelled`), LLVM IR identifier parsing, sanitized one-line logging (`display_line`), path formatting (`path_error`, `resolved`), `libLLVM` C-API loading helpers, Zig command parsing (`unoptimized_bitcode_argv`, `parse_compiler_runtime`), and `ZIG_CC_LINK_FLAGS`.
- **`ir_size.py`** — Standalone CLI and library of whole-module LLVM bitcode size and attribute passes executed through the pinned `libLLVM` C library.
- **`ir_merge_similar.py`** — Merges structurally identical cold (`minsize`), local functions into parameterized shared helpers via thunks while preserving pointer identity for address-taken functions and auto-excluding crash, signal, `atexit`, `atfork`, fork, and inflate-helper roots and their reachable callees.
- **`outliner_suffix.py`** — AArch64 assembly-level rewrites run between `llc -filetype=asm` and `llvm-mc -filetype=obj` (no-op on non-AArch64):
  1. Redirects direct `b`/`bl` calls to small `OUTLINED_FUNCTION_*` helpers whose body matches the tail of a longer helper to `<big>+<offset>`.
  2. Outlines repeated cold 3-instruction jump-table dispatch sequences (`ldrb`/`ldrh`; `add ..., lsl #2`; `br`, count >= 2) into shared helpers.
  3. Fuses repeated cold homogeneous prologue pairs (`bl OUTLINED_FUNCTION_PROLOG_*`; `sub sp, sp, #imm`, count >= 5) into `x16`-based trampolines when `x30` is unused after entry and no CFI directives are present.

## `ir_size.py` Passes

Run `python3 scripts/split_opt/ir_size.py --help` for full CLI flags. Every command emits a single JSON summary line on stdout and exits nonzero on error.

- **Function/attribute helpers:** `outline-helpers` (marks small shared Zig `std` helpers `noinline` before optimization/instrumentation), `minsize-functions`, `no-outline`, `opt-size`, `name-functions` (promotes private functions to internal linkage so linkers see symbols for ordering), `cold-arm64-scheduling`, `cold-frame-pointer` (`--mode non-leaf` or `all`), and `zeroext-i16`.
- **Constant and rodata compaction:** `sparse-constants`, `overlay-constants`, `overlay-pointer-constants`, `zero-fill-globals`, `compact-error-names`, `tail-merge-strings`, and `compress-cold-rodata`. Run `opt -passes=globaldce,verify` after constant-rewriting passes to drop dead globals.
- **IR outliner guards:** `expand-constant-exprs` (materializes instruction constant expressions before `iroutliner`), `swap-compares` (normalizes greater-than `icmp`s to less-than), `widen-constants` (widens `i1`/`i16` operand constants so the outliner does not alias exit return constants), `dropped-outputs` (lists outlined functions with unreachable blocks and their callers), and `check-outlined`. `check-outlined` fails closed when an outlined function contains a constant expression rebuilt from a parameter, returns a non-constant exit selector, stores outputs in blocks with no predecessors, or has inconsistent output-block switch cases; callers of affected outlined functions can be excluded with `no-outline`.

For the `fx` candidate and transformed `unit_tests`, `cold-memops` rewrites non-volatile, constant-length (`> 16` bytes by default, configurable via `--min-bytes`) `llvm.memcpy`, `llvm.memmove`, and `llvm.memset` intrinsics inside `minsize` functions into `nobuiltin` libc calls, leaving hot functions inline. On `x86_64-linux` and `x86_64-macos`, `split_opt_build.py` runs it with `--fixed-helpers` for `fx` (PGSO enables it on `x86_64-linux` for `fx` and transformed `unit_tests`): a `memcpy` of one length, or a `memset` of one length and constant byte, of at most 128 bytes (`--max-helper-bytes`) that appears at least 24 times (`--min-helper-uses`) instead calls one internal `preserve_allcc` helper made of fixed moves, so the caller passes no length and keeps its registers live across the call.

## Tests

```sh
FX_PGSO_LLVM_BIN=/opt/homebrew/opt/llvm@22/bin python3 -B -m unittest \
  scripts.split_opt.tests.test_ir_size \
  scripts.split_opt.tests.test_ir_merge_similar \
  scripts.split_opt.tests.test_outliner_suffix
```
