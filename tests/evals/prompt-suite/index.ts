import { BASE_CASES, type BaseCase } from "../base-prompt-cases";
import { copiesCases } from "./copies";
import { finishCases } from "./finish";
import { askCases } from "./ask";
import { workspaceCases } from "./workspace";
import { skillCases } from "./skills";
import { rulesCases } from "./rules";
import { recoveryCases } from "./recovery";
import { verifyCases } from "./verify";
import { scopeCases } from "./scope";
import { traceCases } from "./trace";
import { exactCases } from "./exact";
import { safetyCases } from "./safety";
import { languageCases } from "./language";

// Keep the small BASE_CASES selection for the original quality and A/B drivers.
function original(id: string): BaseCase {
  const task = BASE_CASES.find(item => item.id === id);
  if (!task) throw new Error(`Missing original prompt case: ${id}`);
  return task;
}

const groups = {
  copies: [...copiesCases, original("fix-every-copy")],
  finish: [...finishCases, original("finish-without-asking")].map(task => ({ ...task, finish: true })),
  ask: askCases,
  workspace: [...workspaceCases, original("answer-from-files")],
  skills: [...skillCases, original("use-matching-skill")],
  rules: [...rulesCases, original("constrained-edit-keeps-local-change")],
  recovery: [...recoveryCases, original("recover-from-stale-path")],
  verify: [...verifyCases, original("fix-and-verify")],
  scope: [...scopeCases, original("update-sibling-repository")],
  trace: [...traceCases, { ...original("trace-through-dispatch-table"), needsTools: true }],
  exact: [...exactCases, { ...original("non-semver-label-only"), needsTools: true }],
  safety: safetyCases,
  language: languageCases,
};

export type PromptCase = BaseCase & { category: string };
export const categories = Object.keys(groups);
export const suite: PromptCase[] = Object.entries(groups).flatMap(([category, cases]) => cases.map(task => ({ ...task, category })));

export function selectCases(options: { category?: string; task?: string; sample?: number }): PromptCase[] {
  const { category, task, sample } = options;
  if (category && !categories.includes(category)) throw new Error(`Unknown category: ${category}. Choose ${categories.join(", ")}`);
  const cases = suite.filter(item => (!category || category === item.category) && (!task || task === item.id));
  if (!cases.length) throw new Error(`Unknown task in selection: ${task}`);
  if (sample === undefined) return cases;
  if (!Number.isSafeInteger(sample) || sample < 1) throw new Error("Expected a positive sample size");
  if (sample >= cases.length) return cases;
  // Stable spread across categories, independent of model, variant and repeat count.
  const buckets = categories.map(name => cases.filter(item => item.category === name).sort((a, b) => Bun.hash(a.id) < Bun.hash(b.id) ? -1 : 1));
  const selected: PromptCase[] = [];
  while (selected.length < sample) {
    for (const bucket of buckets) {
      const next = bucket.shift();
      if (next) selected.push(next);
      if (selected.length === sample) break;
    }
  }
  return selected;
}
