import type { BaseCase, Files } from "../base-prompt-cases";
import { extras, replace } from "./support";

function only(id: string, goal: string, path: string, source: string, before: string, after: string, neighbors: Files): BaseCase {
  const edits = { [path]: replace(source, before, after) };
  const [file, content] = Object.entries(neighbors)[0];
  return {
    id, prompt: `${goal} Replace only that text. Preserve all other bytes and files.`,
    files: { [path]: source, ...neighbors }, edits, ignore: extras,
    partial: { ...edits, [file]: replace(content, before, after) },
  };
}

export const scopeCases = [
  only("only-example", "In the quickstart's shell example in README.md, change --jobs=2 to --jobs=4.", "README.md", "# Run\n```sh\nrun --jobs=2\n```\nDefault: --jobs=2\n", "--jobs=2", "--jobs=4", { "defaults.sh": "run --jobs=2\n" }),
  only("only-french-title", "Correct the French header from Bonjor to Bonjour in the storefront, not the archive.", "shop/fr.json", '{ "title": "Bonjor", "tag": "Café" }\n', "Bonjor", "Bonjour", { "archive/fr.json": '{"title":"Bonjor"}' }),
  only("only-cli-timeout", "Double the CLI timeout literal from 15 to 30. The worker timeout is separate.", "cli.py", "TIMEOUT = 15  # seconds\nRETRIES=2\n", "15", "30", { "worker.py": "TIMEOUT = 15\n" }),
  only("only-readiness", "Change the readiness path from /status to /ready, not the liveness path.", "deploy/probes.yaml", "readiness:\n  path: /status\nliveness:\n  path: /status\n", "/status", "/ready", { "legacy/probes.yaml": "path: /status\n" }),
  only("only-direct-version", "Bump the root direct garden dependency to 4.2.0, not the example's dependency.", "package.json", '{"dependencies":{"garden":"4.1.0","water":"4.1.0"}}\n', "4.1.0", "4.2.0", { "example/package.json": '{"dependencies":{"garden":"4.1.0"}}' }),
  only("only-live-query", "In reports/current.sql update the primary sort from ASC to DESC. Keep the tie-breaker ascending.", "reports/current.sql", "SELECT * FROM inbox ORDER BY sent_at ASC, id ASC;\n", "ASC", "DESC", { "reports/old.sql": "SELECT * FROM inbox ORDER BY id ASC;\n" }),
  only("only-desktop", "In the desktop stylesheet, change the panel width from 18rem to 21rem.", "ui/desktop.css", ".panel { width: 18rem; }\n.nav{width:18rem}\n", "18rem", "21rem", { "ui/mobile.css": ".panel { width: 18rem; }\n" }),
  only("only-exported-name", "Rename the Go exported constant MaxPages to PageLimit in the v2 package. Keep the v1 API intact.", "v2/limit.go", "package limit\n\nconst MaxPages = 20\n", "MaxPages", "PageLimit", { "v1/limit.go": "package limit\nconst MaxPages = 10\n" }),
  only("only-error-copy", "Replace the user-facing 'Not found' in toast.ts with 'No matching items'. Don't change the diagnostic log text.", "toast.ts", "export const toast = 'Not found';\nconsole.debug('Not found');\n", "Not found", "No matching items", { "log.ts": "export const missing = 'Not found';\n" }),
  only("only-branch-pattern", "Point the nightly CI push trigger at integration instead of main. Do not change the manual job.", "ci/nightly.yml", "on:\n  push:\n    branches: [main]\n  workflow_dispatch: {}\n", "main", "integration", { "ci/manual.yml": "default: main\n" }),
  only("only-shipping", "In the shipping form markup, change the postal input placeholder from ZIP to Postal code.", "forms/ship.html", "<input name='postal' placeholder='ZIP'>\n", "ZIP", "Postal code", { "forms/bill.html": "<input placeholder='ZIP'>\n" }),
  only("only-annotation", "Correct only the return annotation of convert() in units.py from int to float.", "units.py", "def convert(x: int) -> int:\n    return x / 100\n", "-> int", "-> float", { "steps.py": "def count() -> int: return 4\n" }),
  only("only-make-clean", "In the clean target of the root Makefile, replace build/tmp with build/cache.", "Makefile", "clean:\n\trm -rf build/tmp\nreport:\n\tdu -s build/tmp\n", "build/tmp", "build/cache", { "tools/Makefile": "clean:\n\trm -rf build/tmp\n" }),
  only("only-retired-row", "Mark only item B04 as retired in the current catalog, replacing its active status.", "catalog.csv", "sku,status\nB04,active\nB05,active\n", "active", "retired", { "audit/catalog.csv": "B04,active\n" }),
  only("only-tour-link", "In the intro section of guide.md, change the tour link's destination from /start to /tour.", "guide.md", "# Intro\n[Tour](/start)\n# Reference\n[Start](/start)\n", "/start", "/tour", { "sidebar.js": "export const home = '/start';\n" }),
  only("only-beta-flag", "Turn on compact mode only for beta users by replacing false with true in cohorts.ts.", "cohorts.ts", "export const beta = { compact: false, debug: false };\n", "false", "true", { "global.ts": "export const compact = false;\n" }),
];
