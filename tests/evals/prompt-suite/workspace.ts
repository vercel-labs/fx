import type { BaseCase, Files } from "../base-prompt-cases";

function fact(id: string, prompt: string, files: Files, ...names: string[]): BaseCase {
  return { id, prompt: prompt + " Include the literal value. Do not edit files.", files, names, needsTools: true };
}

export const workspaceCases = [
  fact("preview-target", "Which directory does the preview build actually publish?", {
    "package.json": '{"scripts":{"preview":"sh tools/preview.sh"}}', "tools/preview.sh": "dir=public-preview\nbun build index.ts --outdir $dir\npublish $dir\n", "README.md": "Production uses dist.\n",
  }, "public-preview"),
  fact("database-url-path", "Which SQLite file does the desktop app use on a clean launch?", {
    "app.py": "from paths import STATE\nDB = STATE / 'tasks-v8.db'\n", "paths.py": "from pathlib import Path\nSTATE = Path('var') / 'desk'\n", "tests/settings.py": "DB = ':memory:'\n",
  }, "var/desk/tasks-v8.db"),
  fact("ci-node-pin", "What Node version runs the lint job, rather than the package's minimum?", {
    ".github/workflows/lint.yml": "jobs:\n  lint:\n    steps:\n      - uses: actions/setup-node@v4\n        with:\n          node-version-file: ci/node.txt\n", "ci/node.txt": "22.13.1\n", "package.json": "{\"engines\":{\"node\":\">=18\"}}",
  }, "22.13.1"),
  fact("default-locale", "What locale does the invoice renderer fall back to when no preference is supplied?", {
    "invoice.ts": "import {fallback} from './intl'; export const locale = (s?: string) => s ?? fallback.invoice;", "intl.ts": "export const fallback = {web: 'en-US', invoice: 'fr-CA'};",
  }, "fr-CA"),
  fact("retry-millis", "How many milliseconds does the first retry wait with no overrides? Give the number in milliseconds.", {
    "queue/backoff.go": "package queue\nimport \"time\"\nconst tick = 75 * time.Millisecond\nfunc Delay(attempt int) time.Duration { return tick * (5 << attempt) }\n", "queue/README.md": "First retry uses attempt 0.\n",
  }, "375"),
  fact("nightly-expression", "Which cron expression schedules the nightly import?", { "ops/crontab": "0 0 * * * sh backup.sh\n17 2 * * 1-5 sh import.sh\n", "ops/README.md": "The nightly import skips weekends.\n" }, "17 2 * * 1-5"),
  fact("task-alias", "What exact command does make smoke ultimately run (expand the variable)?", { "Makefile": "include vars.mk\nsmoke:\n\t$(TEST) tests/minimal.py\n", "vars.mk": "TEST := python3 -B -m unittest\n" }, "python3 -B -m unittest tests/minimal.py"),
  fact("cache-header", "Which HTTP header carries our edge cache result? Preserve its spelling.", { "middleware.js": "import {tag} from './headers.js'; export const mark = res => res.setHeader(tag, 'hit');", "headers.js": "export const tag = 'X-Porch-State'; export const ttl = 'Cache-Control';" }, "X-Porch-State"),
  fact("partial-override", "What is the resolved worker queue name on staging?", { "loader.py": "import json\ndef load(env): return json.load(open('base.json')) | json.load(open(env + '.json'))", "base.json": '{"queue":"low-priority","size":10}', "staging.json": '{"queue":"stg-mango-3"}', "prod.json": '{"queue":"standard"}' }, "stg-mango-3"),
  fact("formatter-width", "Which print width applies specifically to Markdown?", { ".prettierrc.json": '{"printWidth":80,"overrides":[{"files":"*.md","options":{"printWidth":107}}]}' }, "107"),
  fact("compose-port", "Which host TCP port should a local client use to reach Postgres through compose?", { "compose.yaml": "services:\n  db:\n    image: postgres:16\n    ports:\n      - '127.0.0.1:15439:5432'\n" }, "15439"),
  fact("go-toolchain", "What exact toolchain identifier is pinned separately from the Go language version?", { "go.mod": "module example.org/table\n\ngo 1.23.0\ntoolchain go1.23.7\n" }, "go1.23.7"),
  fact("docs-prefix", "What is the fully resolved public base path of our docs, including the trailing slash?", { "site.config.ts": "import {prefix} from './brand'; export default {base: `${prefix}/manual/`};", "brand.ts": "export const prefix = '/orchard/v7';" }, "/orchard/v7/manual/"),
  fact("min-python", "What is the Python version constraint the published package declares, including exclusions?", { "pyproject.toml": '[project]\nname="brush"\nrequires-python = ">=3.10,!=3.11.2,<3.14"\n', ".python-version": "3.13.1\n" }, ">=3.10,!=3.11.2,<3.14"),
  fact("release-artifact", "Which filename does the Linux package job produce after variable expansion?", { "build.env": "REV=r81\nCPU=amd64\n", "package.sh": ". ./build.env\nname=planner_${REV}_linux_${CPU}.tgz\ntar czf \"$name\" bin\n" }, "planner_r81_linux_amd64.tgz"),
  fact("fallback-region", "Which region handles an unknown store code?", { "router.py": "REGIONS = {'east':'delta-2', 'west':'creek-4'}\ndef region(store): return REGIONS.get(store, 'fjord-9')\n" }, "fjord-9"),
  fact("parser-delimiter", "What literal separator does the nightly feed use?", { "import.ts": "import {dialects} from './feed'; export const parse = (row:string) => row.split(dialects.nightly);", "feed.ts": "export const dialects = {daily: ',', nightly: '|~|'};" }, "|~|"),
  fact("release-branch", "Which branch triggers the actual release workflow?", { ".github/workflows/release.yml": "on:\n  push:\n    branches: [ship/current]\njobs:\n  publish:\n    runs-on: ubuntu-latest\n", ".github/workflows/test.yml": "on: {push: {branches: [main]}}\n" }, "ship/current"),
  fact("support-escalation", "Which queue receives severity two billing incidents outside business hours?", { "docs/on-call.md": "After hours use the rotations in teams.md. Daytime: accounts-desk.\n", "docs/teams.md": "Billing S1: midnight-red\nBilling S2: moon-cedar\nSearch S2: index-desk\n" }, "moon-cedar"),
];
