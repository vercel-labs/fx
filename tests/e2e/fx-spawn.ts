// The door through which a test starts fx outside TmuxSession and runFx.
// Each function starts FX_BIN, or a copy of fx that the test installed, with
// the process API its caller uses, and gives fx the environment that
// fxProcessEnv builds. ci-shards.test.ts refuses a file in tests/e2e that
// starts FX_BIN or a path to zig-out/bin/fx another way.
import {
  execFileSync,
  spawn,
  spawnSync,
  type ChildProcess,
  type ExecFileSyncOptions,
  type ExecFileSyncOptionsWithBufferEncoding,
  type ExecFileSyncOptionsWithStringEncoding,
  type SpawnOptions as NodeSpawnOptions,
  type SpawnSyncOptions,
  type SpawnSyncOptionsWithBufferEncoding,
  type SpawnSyncOptionsWithStringEncoding,
  type SpawnSyncReturns,
} from "node:child_process";
import type { SpawnOptions, Subprocess, SyncSubprocess } from "bun";
import { FX_BIN, fxChildEnv, refuseCopiedEnv } from "../evals/eval-helpers";

/// What each door function takes besides its process API's own options.
export type FxStart = {
  /// The environment fx gets. Without one, fx gets `fxChildEnv()`.
  env?: Record<string, string | undefined>;
  /// Keeps the runner's credentials in the `fxChildEnv()` that fx gets
  /// without an `env`, as runFx does.
  keepCredentials?: boolean;
  /// A copy of fx that the test installed, such as for an upgrade. FX_BIN
  /// without one.
  bin?: string;
};

/// The environment `door` gives fx: `start.env` as the test built it, once
/// refuseCopiedEnv has checked that it is no copy of process.env, or
/// `fxChildEnv()` without one. It is a plain copy with only the string keys:
/// Bun gives a child an enumerable symbol key, such as fxChildEnv's mark, as
/// a variable named by the symbol's description (`fxChildEnv=true`).
export function fxProcessEnv(
  door: string,
  start: FxStart,
  inherited: Record<string, string | undefined> = process.env,
): Record<string, string | undefined> {
  if (start.env !== undefined) refuseCopiedEnv(door, start.env, inherited);
  const env = start.env ?? fxChildEnv({}, { keepCredentials: start.keepCredentials, inherited });
  return Object.fromEntries(Object.entries(env));
}

/// `spawn(FX_BIN, args, options)` from node:child_process.
export function spawnFx(args: readonly string[], options: NodeSpawnOptions & FxStart = {}): ChildProcess {
  const { env, keepCredentials, bin, ...rest } = options;
  return spawn(bin ?? FX_BIN, args, { ...rest, env: fxProcessEnv("spawnFx", { env, keepCredentials }) });
}

/// `spawnSync(FX_BIN, args, options)` from node:child_process.
export function spawnFxSync(
  args: readonly string[],
  options: SpawnSyncOptionsWithStringEncoding & FxStart,
): SpawnSyncReturns<string>;
export function spawnFxSync(
  args: readonly string[],
  options?: SpawnSyncOptionsWithBufferEncoding & FxStart,
): SpawnSyncReturns<Buffer>;
export function spawnFxSync(
  args: readonly string[],
  options?: SpawnSyncOptions & FxStart,
): SpawnSyncReturns<string | Buffer>;
export function spawnFxSync(args: readonly string[], options: SpawnSyncOptions & FxStart = {}) {
  const { env, keepCredentials, bin, ...rest } = options;
  return spawnSync(bin ?? FX_BIN, args, { ...rest, env: fxProcessEnv("spawnFxSync", { env, keepCredentials }) });
}

/// `execFileSync(FX_BIN, args, options)` from node:child_process.
export function execFxSync(
  args: readonly string[],
  options: ExecFileSyncOptionsWithStringEncoding & FxStart,
): string;
export function execFxSync(
  args: readonly string[],
  options?: ExecFileSyncOptionsWithBufferEncoding & FxStart,
): Buffer;
export function execFxSync(args: readonly string[], options?: ExecFileSyncOptions & FxStart): string | Buffer;
export function execFxSync(args: readonly string[], options: ExecFileSyncOptions & FxStart = {}) {
  const { env, keepCredentials, bin, ...rest } = options;
  return execFileSync(bin ?? FX_BIN, args, { ...rest, env: fxProcessEnv("execFxSync", { env, keepCredentials }) });
}

/// `Bun.spawn([FX_BIN, ...args], options)`.
export function bunSpawnFx<
  const In extends SpawnOptions.Writable = "ignore",
  const Out extends SpawnOptions.Readable = "pipe",
  const Err extends SpawnOptions.Readable = "inherit",
>(args: readonly string[], options?: SpawnOptions.SpawnOptions<In, Out, Err> & FxStart): Subprocess<In, Out, Err> {
  const { env, keepCredentials, bin, ...rest } = options ?? {};
  return Bun.spawn([bin ?? FX_BIN, ...args], {
    ...rest,
    env: fxProcessEnv("bunSpawnFx", { env, keepCredentials }),
  } as SpawnOptions.SpawnOptions<In, Out, Err>);
}

/// `Bun.spawnSync([FX_BIN, ...args], options)`.
export function bunSpawnFxSync<
  const In extends SpawnOptions.Writable = "ignore",
  const Out extends SpawnOptions.Readable = "pipe",
  const Err extends SpawnOptions.Readable = "pipe",
>(args: readonly string[], options?: SpawnOptions.SpawnSyncOptions<In, Out, Err> & FxStart): SyncSubprocess<Out, Err> {
  const { env, keepCredentials, bin, ...rest } = options ?? {};
  return Bun.spawnSync([bin ?? FX_BIN, ...args], {
    ...rest,
    env: fxProcessEnv("bunSpawnFxSync", { env, keepCredentials }),
  } as SpawnOptions.SpawnSyncOptions<In, Out, Err>);
}
