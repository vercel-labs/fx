// A corpus case: one fixed scenario from a real past bug, run once per split
// through the production path, asserting the screen and the saved session.
import type { Run } from "./run";

export type Ctx = {
  /// The fx under test: this checkout's build, an older commit's, or a
  /// planted one. The screen and the saved session are always read with this
  /// checkout's fx.
  bin: string;
  run: Run;
  split: string;
  note(text: string): void;
};

/// What a run of a case saw, for the report and for the check across splits.
export type Evidence = {
  /// The rows a case compares across its splits, when it sets `sameAcrossSplits`.
  rows?: string[];
};

export type Case = {
  id: string;
  title: string;
  /// The bugs the case comes from: pull requests and tickets.
  bugs: string[];
  /// Globs of the files whose change selects the case in CI.
  covers: string[];
  splits: string[];
  /// A bug still open on main: the case is expected to fail until it lands.
  openBug?: string;
  /// Every split must show the same `rows`.
  sameAcrossSplits?: boolean;
  timeoutMs?: number;
  run(ctx: Ctx): Promise<Evidence>;
};

/// A case's verdict from whether every run passed: a case of an open bug
/// fails as expected until its fix lands, which is not a failure.
export function verdictOf(entry: Case, ok: boolean): string {
  if (entry.openBug) return ok ? `OPEN BUG ${entry.openBug} NOW PASSES` : `fails as expected (open ${entry.openBug})`;
  return ok ? "pass" : "FAIL";
}

/// Files whose change selects every case: the corpus, its helpers, and the
/// replay that reads every screen.
export const SHARED_FILES = [
  "tests/e2e/real-path-corpus/**",
  "tests/e2e/tmux-helpers.ts",
  "tests/e2e/fx-spawn.ts",
  "tests/e2e/saved-sessions.ts",
  "tests/e2e/render-lab/tape.ts",
  "tests/evals/eval-helpers.ts",
  "src/core/cli/cli_replay.zig",
  "src/core/terminal/engine.zig",
  "src/core/workspace/record_tape.zig",
  "build.zig",
  "build.zig.zon",
  ".github/workflows/real-path-corpus.yml",
];
