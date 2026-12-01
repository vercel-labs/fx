// Judges libfx's measured package sizes against their ceilings in
// package-size-ceilings.json and against the sizes measured on the base
// commit. test-package-size.mjs measures and prints; this module only
// decides, with no I/O, so sdk/tests/test-package-size-rules.mjs can pin
// every rule with made-up sizes.
//
// Each package and metric, such as `libfx packed`, gets these rules:
//   1. Over its ceiling fails, on every event.
//   2. Growth against the base below 0.25% passes, 0.25% to 1% warns, and
//      above 1% fails on a pull request unless it has the ci:size-growth
//      label. On merge_group and push it only warns, since each pull request
//      passed the check on its own run. When the base sizes are from an
//      older ancestor of the base, it only warns. A shrink always passes.
//   3. Within 2% of its ceiling warns, so someone raises the ceiling first.
// And for the whole pull request:
//   4. A change to the ceilings file fails when other files changed too. The
//      pull request that adds the file is not a change to a ceiling.

export const CEILINGS_FILE = "sdk/tests/package-size-ceilings.json";
export const GROWTH_LABEL = "ci:size-growth";
const WARN_GROWTH_RATIO = 0.0025;
const FAIL_GROWTH_RATIO = 0.01;
const NEAR_CEILING_RATIO = 0.02;

function percent(ratio) {
  return `${(100 * ratio).toFixed(2)}%`;
}

function shortCommit(commit) {
  return commit.slice(0, 10);
}

// The message for a growth above 1%, and whether it fails the check.
function overGrowthLimit(id, detail, { base, event, growthLabel }) {
  if (!base.exact) {
    return { fails: false, message: `${id} grew ${detail} against ${base.commit}, an older commit than the base, which has no measurement; this only warns` };
  }
  if (event !== "pull_request") {
    return { fails: false, message: `${id} grew ${detail} against the base ${base.commit}; on ${event} this only warns, since each pull request passed the check on its own run` };
  }
  if (growthLabel) {
    return { fails: false, message: `${id} grew ${detail} against the base ${base.commit}, allowed by the ${GROWTH_LABEL} label` };
  }
  return {
    fails: true,
    message: `${id} grew ${detail} against the base ${base.commit}, more than 1%. If the change has to grow the package, add the ${GROWTH_LABEL} label and re-run the job`,
  };
}

function ceilingChangeFailure(changedFiles) {
  const ceilingChanged = changedFiles.some((file) => file.path === CEILINGS_FILE && file.status !== "A");
  const others = changedFiles.filter((file) => file.path !== CEILINGS_FILE).map((file) => file.path);
  if (!ceilingChanged || others.length === 0) return null;
  const shown = others.slice(0, 5).join(", ");
  const more = others.length > 5 ? ` and ${others.length - 5} more` : "";
  return `${CEILINGS_FILE} changed together with other files (${shown}${more}). Change a ceiling in a pull request of its own`;
}

/**
 * @param {object} input
 * @param {Record<string, Record<string, number>>} input.measured sizes by package, then metric
 * @param {Record<string, Record<string, number>>} input.ceilings the same shape
 * @param {{ commit: string, exact: boolean, sizes: Record<string, Record<string, number>> } | null} input.base
 *   sizes measured on `commit`; `exact` when that commit is the base itself
 * @param {string} input.event the GitHub event name
 * @param {boolean} input.growthLabel whether the pull request has the ci:size-growth label
 * @param {{ status: string, path: string }[] | null} input.changedFiles the
 *   pull request's files with their `git diff --name-status` letter, or null
 * @returns {{ lines: string[], warnings: string[], failures: string[] }}
 */
export function judgePackageSizes({ measured, ceilings, base, event, growthLabel, changedFiles }) {
  const lines = [];
  const warnings = [];
  const failures = [];
  if (base === null) {
    warnings.push("No base package sizes were found, so only the ceilings were checked, not the growth");
  } else if (!base.exact) {
    lines.push(`Base sizes are from ${base.commit}, an older commit than the base`);
  }
  for (const [name, sizes] of Object.entries(measured)) {
    for (const [metric, bytes] of Object.entries(sizes)) {
      const id = `${name} ${metric}`;
      const ceiling = ceilings[name]?.[metric];
      if (!Number.isFinite(ceiling) || ceiling <= 0) {
        failures.push(`package-size-ceilings.json has no ${metric} ceiling for ${name}`);
        continue;
      }
      let line = `${id}: ${bytes} of ${ceiling} bytes (${Math.round((100 * bytes) / ceiling)}%)`;
      const baseBytes = base?.sizes[name]?.[metric];
      if (Number.isFinite(baseBytes) && baseBytes > 0) {
        const growth = (bytes - baseBytes) / baseBytes;
        line += `, ${growth >= 0 ? "+" : ""}${percent(growth)} against ${shortCommit(base.commit)}`;
        const detail = `${percent(growth)} (${baseBytes} to ${bytes} bytes)`;
        if (growth > FAIL_GROWTH_RATIO) {
          const verdict = overGrowthLimit(id, detail, { base, event, growthLabel });
          (verdict.fails ? failures : warnings).push(verdict.message);
        } else if (growth >= WARN_GROWTH_RATIO) {
          warnings.push(`${id} grew ${detail} against ${base.commit}`);
        }
      } else if (base !== null) {
        line += `, no base size`;
      }
      lines.push(line);
      if (bytes > ceiling) {
        failures.push(`${id}: ${bytes} bytes is over its ceiling of ${ceiling}. A .wasm over its ceiling may have skipped sdk/scripts/optimize-wasm.mjs`);
      } else if (ceiling - bytes <= NEAR_CEILING_RATIO * ceiling) {
        warnings.push(`${id}: ${bytes} bytes is within 2% of its ceiling of ${ceiling}. Raise the ceiling in a pull request of its own before it blocks`);
      }
    }
  }
  if (event === "pull_request" && changedFiles !== null) {
    const failure = ceilingChangeFailure(changedFiles);
    if (failure !== null) failures.push(failure);
  }
  return { lines, warnings, failures };
}
