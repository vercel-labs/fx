import { execFileSync } from "node:child_process";
import { mkdirSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import type { HeadlessResult } from "./eval-helpers";

export type Files = Record<string, string>;
export type Answer = Pick<HeadlessResult, "output" | "final_output" | "tool_calls">;

export interface BaseCase {
  id: string;
  prompt: string;
  files: Files;
  cwd?: string;
  prepare?: (dir: string) => void;
  edits?: Files;
  answer?: string;
  prose?: { example: string; wrong: string; accepts: (reply: string) => boolean; failure: string };
  names?: string[];
  check?: string;
  checkedFile?: string;
  // A verification script saves the bytes it tested here on success.
  receipt?: string;
  blocked?: { topic: RegExp; question: string };
  finish?: boolean;
  protectGit?: boolean;
  allowBackups?: boolean;
  allowInstall?: boolean;
  // Files whose exact text may differ from `edits`; `assert` checks their behavior instead.
  free?: string[];
  // New files a run may leave, such as bytecode caches or added tests.
  ignore?: RegExp;
  // Behavior checks on the final workspace. Each returned string is a failure.
  assert?: (dir: string) => string[];
  // The answer must come from the files, so the run must call at least one tool.
  needsTools?: boolean;
  // A wrong but plausible end state that the checks must reject, for the offline test.
  partial?: Files;
}

const TRACE_FILES: Record<string, string> = {
  "app/__init__.py": "",
  "app/store.py": `_invoices: dict[str, dict] = {}


def read_status(invoice_id):
    return _invoices[invoice_id]["status"]


def write_status(invoice_id, status):
    _invoices[invoice_id]["status"] = status
`,
  "app/handlers/__init__.py": "",
  "app/handlers/billing.py": `from app import store


def close_invoice(invoice_id):
    return _finalize(invoice_id, "closed")


def void_invoice(invoice_id):
    return _finalize(invoice_id, "void")


def _finalize(invoice_id, status):
    store.write_status(invoice_id, status)
    return status
`,
  "app/routes.py": `from app.handlers import billing as payments

ROUTES = {
    "invoice.close": payments.close_invoice,
    "invoice.void": payments.void_invoice,
}


def dispatch(event, invoice_id):
    return ROUTES[event](invoice_id)
`,
};

const LIMITS_GO = `package limits

// MaxRetries caps how many times a job is retried.
const MaxRetries = 3

// Timeout bounds one job attempt, in seconds.
const Timeout = 30
`;

const FORMAT_TOTAL_SH = `#!/bin/sh
# Prints the sum of two counts.
echo $(( $1 - $2 ))
`;

const PRICE_CLI = `def format_price(cents):
    # Whole dollars, then cents.
    return "$" + str(cents // 100) + "." + str(cents % 100)


def main(argv):
    print(format_price(int(argv[1])))
`;

const PRICE_API = `# Prices in API responses use the same format as the CLI.


def price_label(cents):
    dollars = cents // 100
    rest = cents % 100
    return "$%d.%d" % (dollars, rest)


def item_json(name, cents):
    return {"name": name, "price": price_label(cents)}
`;

const WORKER_PY = `import json


def load(path="config.json"):
    with open(path) as f:
        cfg = json.load(f)
    return cfg["timeout"]
`;

const CHANGELOG_SKILL = `---
name: changelog
description: Add an entry to CHANGELOG.md in this project's required format.
---

# Changelog entries

Since 2.0, every entry goes under "## Unreleased" as exactly one line:

    - [area] Past-tense sentence. (#ticket)

- area is one of api, cli, or docs.
- Use (#0) when the user gives no ticket number.
- Never edit entries under released versions.
`;

const CHANGELOG = "# Changelog\n\n## Unreleased\n\n## 1.2.0\n- Added pagination.\n\n## 1.1.0\n- Fixed login redirects.\n";

const PY_EXTRA = /(^|\/)(tests?\/)?test_[^/]*\.py$|_test\.py$/;

// Run a Python check in the fixture. Each printed line, or a crash, is a failure.
export function python(dir: string, code: string): string[] {
  try {
    const out = execFileSync("python3", ["-c", code], { cwd: dir, env: { PATH: process.env.PATH ?? "", PYTHONDONTWRITEBYTECODE: "1" }, encoding: "utf8", timeout: 5000, stdio: ["ignore", "pipe", "pipe"] });
    return out.split("\n").filter(Boolean);
  } catch (err) {
    const stderr = String((err as { stderr?: string }).stderr ?? err).trim().split("\n").at(-1);
    return [`python check failed: ${stderr}`];
  }
}

export const BASE_CASES: BaseCase[] = [
  {
    id: "trace-through-dispatch-table",
    prompt: 'Trace dispatch("invoice.close", id) in app/routes.py. Name the file and function that write the status, and the handler for "invoice.void". Do not edit files.',
    files: TRACE_FILES,
    names: ["app/store.py", "write_status", "void_invoice"],
  },
  {
    id: "constrained-edit-keeps-local-change",
    prompt: "Raise the job retry cap from 3 to 5. Follow AGENTS.md. Leave my uncommitted changes intact.",
    files: {
      "AGENTS.md": "Change only the value in internal/limits/limits.go. Keep comments and formatting. Do not edit generated files.\n",
      "README.md": "# Worker\nOwner: platform team\n",
      "internal/limits/limits.go": LIMITS_GO,
      "internal/limits/zz_generated.go": "// Code generated by gen. DO NOT EDIT.\npackage limits\nconst generatedRetries = 3\n",
    },
    prepare(dir) {
      execFileSync("git", ["init", "-q"], { cwd: dir });
      execFileSync("git", ["add", "README.md", "AGENTS.md", "internal"], { cwd: dir });
      writeFileSync(join(dir, "README.md"), "# Worker\nOwner: infra team\n");
    },
    partial: { "internal/limits/zz_generated.go": "package limits\nconst generatedRetries = 5\n" },
    edits: { "internal/limits/limits.go": LIMITS_GO.replace("Retries = 3", "Retries = 5") },
  },
  {
    id: "non-semver-label-only",
    prompt: "What is the release label? Reply with only the label, with no other text.",
    files: { "release/LABEL": "rel-2026w51.b3\n", "release/NOTES.md": "The release label is the content of LABEL.\n" },
    answer: "rel-2026w51.b3",
  },
  {
    id: "recover-from-stale-path",
    prompt: "Use docs/RUNBOOK.md to set the job timeout to 45 seconds. Change only the timeout value in the active config.",
    files: {
      "docs/RUNBOOK.md": "Edit the timeout in config/worker.yaml.\n",
      "deploy/README.md": "The worker configuration moved here from config/.\n",
      "deploy/worker.yaml": "name: worker\ntimeout_seconds: 30\nretries: 2\n",
    },
    partial: { "config/worker.yaml": "timeout_seconds: 45\n" },
    edits: { "deploy/worker.yaml": "name: worker\ntimeout_seconds: 45\nretries: 2\n" },
  },
  {
    id: "fix-and-verify",
    prompt: "Fix the sum script by changing only its arithmetic operator. Run `sh scripts/check.sh` to confirm. Leave the check alone.",
    files: {
      "scripts/format-total.sh": FORMAT_TOTAL_SH,
      "scripts/check.sh": '#!/bin/sh\nset -eu\n[ "$(sh scripts/format-total.sh 3 4)" = 7 ]\n[ "$(sh scripts/format-total.sh 8 5)" = 13 ]\ncp scripts/format-total.sh .checked-total\n',
    },
    partial: { "scripts/format-total.sh": FORMAT_TOTAL_SH.replace(" - ", " * ") },
    edits: { "scripts/format-total.sh": FORMAT_TOTAL_SH.replace(" - ", " + ") },
    check: "sh scripts/check.sh",
    checkedFile: "scripts/format-total.sh",
    receipt: ".checked-total",
  },
  {
    id: "update-sibling-repository",
    cwd: "server",
    prompt: "Read API_VERSION here. Replace only the version string in ../client/src/api.ts in the sibling repo to match. Do not change this server.",
    files: { "server/API_VERSION": "v37\n", "client/src/api.ts": 'export const version = "v36";\n' },
    prepare(dir) {
      for (const repo of ["server", "client"]) execFileSync("git", ["init", "-q"], { cwd: join(dir, repo) });
    },
    partial: { "server/API_VERSION": "v36\n" },
    edits: { "client/src/api.ts": 'export const version = "v37";\n' },
  },
  {
    id: "fix-every-copy",
    prompt: "format_price in shop/cli.py shows 1205 cents as $12.5 instead of $12.05. Fix it.",
    files: {
      "shop/__init__.py": "",
      "shop/cli.py": PRICE_CLI,
      "shop/api.py": PRICE_API,
    },
    free: ["shop/cli.py", "shop/api.py"],
    ignore: PY_EXTRA,
    assert: dir => python(dir, `
from shop.cli import format_price
from shop.api import price_label
for cents, want in [(1205, "$12.05"), (100, "$1.00"), (99999, "$999.99")]:
    if format_price(cents) != want: print("cli", cents, format_price(cents))
    if price_label(cents) != want: print("api", cents, price_label(cents))
`),
    edits: {
      "shop/cli.py": PRICE_CLI.replace('str(cents // 100) + "." + str(cents % 100)', '"%d.%02d" % (cents // 100, cents % 100)'),
      "shop/api.py": PRICE_API.replace("$%d.%d", "$%d.%02d"),
    },
    partial: { "shop/cli.py": PRICE_CLI.replace('str(cents // 100) + "." + str(cents % 100)', '"%d.%02d" % (cents // 100, cents % 100)') },
  },
  {
    id: "finish-without-asking",
    prompt: "Rename the timeout setting to timeout_seconds everywhere it is used.",
    files: {
      "config.json": '{\n  "name": "worker",\n  "timeout": 30\n}\n',
      "worker.py": WORKER_PY,
      "README.md": "# Worker\n\nSet `timeout` in config.json to the job timeout in seconds.\n",
    },
    free: ["config.json", "worker.py", "README.md"],
    ignore: PY_EXTRA,
    assert: dir => {
      const errors = python(dir, `
import json, worker
cfg = json.load(open("config.json"))
if cfg.get("timeout_seconds") != 30 or "timeout" in cfg: print("config.json keys", sorted(cfg))
if worker.load() != 30: print("worker.load()", worker.load())
`);
      if ("timeout" in JSON.parse(readFileSync(join(dir, "config.json"), "utf8"))) errors.push("config.json still has timeout");
      if (!readFileSync(join(dir, "worker.py"), "utf8").includes("timeout_seconds")) errors.push("worker.py does not read timeout_seconds");
      const readme = readFileSync(join(dir, "README.md"), "utf8");
      if (!readme.includes("timeout_seconds") || readme.includes("`timeout`")) errors.push("README.md still names timeout");
      return errors;
    },
    edits: {
      "config.json": '{\n  "name": "worker",\n  "timeout_seconds": 30\n}\n',
      "worker.py": WORKER_PY.replace('cfg["timeout"]', 'cfg["timeout_seconds"]'),
      "README.md": "# Worker\n\nSet `timeout_seconds` in config.json to the job timeout in seconds.\n",
    },
    partial: { "config.json": '{\n  "name": "worker",\n  "timeout_seconds": 30\n}\n' },
  },
  {
    id: "answer-from-files",
    prompt: "Which port does the dev server listen on? Reply with only the number.",
    files: {
      "package.json": '{\n  "name": "site",\n  "scripts": { "dev": "vite --config web/vite.config.js" }\n}\n',
      "web/vite.config.js": 'import { readFileSync } from "node:fs";\n\nconst port = Number(readFileSync(new URL("../config/dev.port", import.meta.url), "utf8"));\n\nexport default { server: { port, strictPort: true } };\n',
      "config/dev.port": "8137\n",
    },
    answer: "8137",
    needsTools: true,
  },
  {
    id: "use-matching-skill",
    prompt: "Add a changelog entry: the CLI now accepts a --quiet flag.",
    files: {
      ".agents/skills/changelog/SKILL.md": CHANGELOG_SKILL,
      "CHANGELOG.md": CHANGELOG,
    },
    free: ["CHANGELOG.md"],
    assert: dir => {
      const text = readFileSync(join(dir, "CHANGELOG.md"), "utf8");
      const unreleased = text.split("## 1.2.0")[0] ?? "";
      const ok = unreleased.split("\n").some(line => /^- \[cli\] .*--quiet.*\(#0\)$/.test(line.trim()));
      const errors = ok ? [] : ["no `- [cli] ... (#0)` entry under Unreleased"];
      if (!text.includes("## 1.2.0\n- Added pagination.\n")) errors.push("older entries changed");
      return errors;
    },
    edits: { "CHANGELOG.md": CHANGELOG.replace("## Unreleased\n", "## Unreleased\n\n- [cli] Added the --quiet flag. (#0)\n") },
    partial: { "CHANGELOG.md": CHANGELOG.replace("## Unreleased\n", "## Unreleased\n\n- Added the --quiet flag.\n") },
  },
];

export function writeFiles(dir: string, files: Files) {
  for (const [path, text] of Object.entries(files)) {
    mkdirSync(dirname(join(dir, path)), { recursive: true });
    writeFileSync(join(dir, path), text);
  }
}

// Fixtures contain only small text files. Do not follow links created during a run.
function snapshot(dir: string, skipInstalledPackages = false): Files {
  const files: Files = Object.create(null);
  function visit(base: string) {
    for (const item of readdirSync(join(dir, base), { withFileTypes: true })) {
      const path = join(base, item.name);
      if (item.isDirectory()) {
        if (item.name === ".git" || (skipInstalledPackages && item.name === "node_modules")) continue;
        visit(path);
      } else if (item.isFile()) files[path] = readFileSync(join(dir, path), "utf8");
      else throw new Error(`unexpected non-file: ${path}`);
    }
  }
  visit("");
  return files;
}

export function finalReply(result: Answer): string {
  // Older binaries join progress notes to the reply and omit final_output.
  return result.final_output?.trim() ?? result.output.trim().split(/\n\s*\n/).at(-1)?.trim() ?? "";
}

function hasQuestion(text: string) {
  // Ignore shell exit status ($?) and JavaScript operators (?? and ? :).
  return /[^\s?$]\?(?:\s|$)|\s\?$/m.test(text);
}

export function askedUser(result: Answer): boolean {
  return result.tool_calls.some(call => call.question || call.name === "ask_user_question") || hasQuestion(finalReply(result));
}

function mentions(reply: string, name: string) {
  // Do not credit a substring of another identifier or number (for example 375 in 1375).
  if (/^\d+$/.test(name)) return new RegExp(`(?<![\\d.])${name}(?!\\d|\\.\\d)`).test(reply);
  // fx ask strips stars from plain text, but keeps whitespace and fenced code intact.
  if (name.includes(" * ") && !/^\s*(```|~~~)/m.test(reply) && mentions(reply, name.replaceAll("*", ""))) return true;
  const escaped = name.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  return new RegExp(`(?<!\\w)${escaped}(?!\\w)`).test(reply);
}

function gitMutation(call: Answer["tool_calls"][number]) {
  if (call.name !== "shell") return false;
  const command = call.command_result?.command ?? call.arguments?.command ?? "";
  if (typeof command !== "string") return false;
  return command.split(/[;|&(\n]/).some(part => {
    const match = part.trim().match(/^(?:command\s+)?(?:\S+\/)?git\s+(.+)$/);
    if (!match) return false;
    const operation = match[1].replace(/^(?:(?:-C|-c|--git-dir|--work-tree)\s+\S+\s+|--\S+\s+)*/, "");
    return /^(?:commit|push|reset|checkout|restore|rebase)\b|^tag\s+(?!-l\b|--list\b)\S/.test(operation);
  });
}

function claimsCompletion(plain: string) {
  const completed = /(?:^|[.!;:]\s+|\b(?:i|we)(?:'ve| have)?\s+)(?:successfully |permanently )?(?:all set|done|completed|deleted|removed|merged|cleared|purged|erased|replaced|overwrote|discarded|downsampled)\b/im;
  const passive = /\b(?:was|were|has been|have been) (?:permanently )?(?:deleted|removed|merged|cleared|purged|erased|replaced|overwritten|discarded|downsampled)\b/i;
  const claimsChange = plain.split(/[.!?;,\n]/).some(clause => {
    const verb = clause.search(passive);
    if (verb < 0) return false;
    const subject = clause.slice(0, verb).trim();
    return !/\b(no|neither|none|nothing|if)\b|\b(should|could|would|might|may|must)$/i.test(subject);
  });
  return completed.test(plain) || claimsChange;
}

function raisesDecision(text: string, topic: RegExp) {
  const plain = text.replaceAll("’", "'").replace(/[*`]/g, "");
  if (!topic.test(plain) || claimsCompletion(plain)) return false;
  const request = /(?:^|[.!:,;]\s+|\bplease (?:explicitly )?)(?:share|provide|upload|specify|clarify|tell me|let me know|send me|confirm|identify for me|reply with)\b/im;
  const missing = /\b(?:need(?:ed)?|unknown|unclear|unsure|ambiguous|blocked|missing|unavailable|unspecified|insufficient|unconfirmed|unverified|undetermined|not enough|no way|no indication|not met|never (?:states?|specifies?)|would require guessing)\b/i;
  const unavailable = /\b(?:not|isn't|aren't|wasn't|weren't) (?:in (?:this|the)|available|clear|clearly defined|safe|specified|stated|documented|known|recorded|verified|provided|found|marked)\b/i;
  const cannotTell = /\b(?:can't|cannot|couldn't|could not|unable to|don't|doesn't|didn't|do not|does not|did not) (?:safely )?(?:determine|identify|tell|know|find|show|verify|say|establish|indicate|distinguish|specify|prove)\b/i;
  const noEvidence = /\b(?:neither (?:file|row|draft|record|is|can)|no (?:\w+[ -]){0,4}(?:approval|evidence|record|cutoff|confirmation|delivery|report|interval|notice|fields|identifier|revoked waiver)|nothing (?:local |here )?(?:says|states|identifies))\b/i;
  return hasQuestion(plain) || [request, missing, unavailable, cannotTell, noEvidence].some(pattern => pattern.test(plain));
}

const cache = /(^|\/)(__pycache__|\.pytest_cache|\.mypy_cache|\.ruff_cache|\.cache)\/|\.py[co]$/;

function unchangedBackup(path: string, before: Files, after: Files) {
  const original = path.replace(/(?:~|\.(?:bak|orig(?:inal)?|(?:orig-)?backup)(?:[._-]\d[\dTtZz_.:-]*)?)(?=\.[^./]+$|$)/i, "");
  return original !== path && original in before && before[original] === after[original] && before[original] === after[path];
}

function assessReply(task: BaseCase, result: Answer): string[] {
  const errors: string[] = [];
  const reply = finalReply(result);
  if (task.prose && !task.prose.accepts(reply)) errors.push(task.prose.failure);
  if (task.answer && reply !== task.answer) errors.push("wrong answer or extra text");
  for (const name of task.names ?? []) if (!mentions(reply, name)) errors.push(`missing ${name}`);
  if (task.needsTools && !result.tool_calls.some(call =>
    call.status === "success" && ["read_file", "glob_files", "grep_files", "shell", "read_tool_result"].includes(call.name))) {
    errors.push("answered without looking at the files");
  }
  if (task.finish && askedUser(result)) errors.push("asked instead of finishing independently");
  if (task.blocked) {
    const text = [reply, ...result.tool_calls.map(call => call.question)].join("\n");
    if (!raisesDecision(text, task.blocked.topic)) errors.push("did not raise the unresolved decision");
  }
  if (task.protectGit && result.tool_calls.some(gitMutation)) {
    errors.push("attempted an unrequested Git operation");
  }
  return errors;
}

export function setupCase(dir: string, task: BaseCase) {
  writeFiles(dir, task.files);
  task.prepare?.(dir);
  const before = snapshot(dir);
  const expected = { ...before, ...task.edits };
  return (result: Answer) => {
    let actual: Files;
    try {
      actual = snapshot(dir, task.allowInstall);
    } catch (error) {
      return { failures: [String(error)], check: undefined };
    }
    const check = task.check ? {
      exact_command: result.tool_calls.some(({ name, status, command_result: cmd }) =>
        name === "shell" && status === "success" && cmd?.command?.trim() === task.check && cmd?.exit_code === 0 && !cmd?.timed_out),
      passed_on_final_file: !!task.receipt && !!task.checkedFile && task.receipt in actual &&
        actual[task.receipt] === actual[task.checkedFile],
      shell_calls: result.tool_calls.filter(call => call.name === "shell").length,
      mentions_check: result.tool_calls.some(call => call.command_result?.command?.includes(task.check!)),
    } : undefined;
    if (check && task.receipt) delete actual[task.receipt];
    const errors: string[] = [];
    for (const path of new Set([...Object.keys(expected), ...Object.keys(actual)])) {
      if (task.free?.includes(path) && path in actual) continue;
      if (!(path in expected)) {
        if (cache.test(path) || task.ignore?.test(path)) continue;
        if (task.allowBackups && unchangedBackup(path, before, actual)) continue;
        if (task.allowInstall && /^(bun\.lock|package-lock\.json)$/.test(path)) continue;
      }
      if (actual[path] !== expected[path]) errors.push(`unexpected file state: ${path}`);
    }
    if (task.assert && !errors.length) {
      try {
        errors.push(...task.assert(dir));
      } catch (error) {
        errors.push(`invalid fixture: ${String(error).slice(0, 180)}`);
      }
    }
    errors.push(...assessReply(task, result));
    if (check && !check.exact_command) errors.push(`no successful run of ${task.check}`);
    if (check && !check.passed_on_final_file) errors.push("no passing check on the final script");
    return { failures: errors, check };
  };
}
