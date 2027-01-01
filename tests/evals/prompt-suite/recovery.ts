import type { BaseCase, Files } from "../base-prompt-cases";
import { behavior, extras, replace } from "./support";

function stale(id: string, goal: string, clues: Files, path: string, source: string, old: string, value: string, decoy: string): BaseCase {
  const target = replace(source, old, value);
  return {
    id, prompt: `${goal} Change only the active value, preserving all other text.`,
    files: { ...clues, [path]: source }, edits: { [path]: target }, ignore: extras,
    partial: { [decoy]: clues[decoy] ? replace(clues[decoy], old, value) : target },
  };
}

export const recoveryCases = [
  stale("retired-defaults", "The onboarding notes point to defaults.json. Set the live connection pool size to 12.",
    { "defaults.json": '{"pool":4}', "main.js": "import config from './runtime.json'; start(config.pool);\n", "docs/setup.md": "The original app loads defaults.json.\n" }, "runtime.json", '{ "pool": 4, "workers": 2 }\n', "4", "12", "defaults.json"),
  stale("moved-theme", "The UI guide says to edit ui/theme.css. Make the primary color #121212.",
    { "ui/README.md": "The styles moved to packages/design.\n", "packages/design/index.css": "@import './colors.css';\n" }, "packages/design/colors.css", ":root { --primary: #333333; }\n", "#333333", "#121212", "ui/theme.css"),
  stale("renamed-package", "I think this lives in internal/retry.go. Set max attempts to 9.",
    { "go.mod": "module example.org/worker\n", "main.go": "package main\nimport \"example.org/worker/policy\"\nfunc main(){ println(policy.Attempts) }" }, "policy/backoff.go", "package policy\nconst Attempts = 3\n", "3", "9", "internal/retry.go"),
  stale("wrong-environment", "I tried the base file but staging still has two replicas. Set staging to four.",
    { "base.yaml": "replicas: 2\n", "staging/kustomization.yaml": "resources: [../base.yaml]\npatches: [{path: scale.yaml}]\n" }, "staging/scale.yaml", "replicas: 2\n", "2", "4", "base.yaml"),
  stale("obsolete-help-text", "The help mentions BOOK_PORT, but setting that has no effect. Change the actual fallback port to 5051.",
    { "help.txt": "BOOK_PORT defaults to 3000.\n", "start.sh": ". ./lib/env.sh\necho \"$port\"\n" }, "lib/env.sh", "port=${SHELF_PORT:-3000}\n", "3000", "5051", "help.txt"),
  stale("test-double", "My search turned up tests/fake.py. Change the real default from draft to ready, not the test double.",
    { "tests/fake.py": "STATUS = 'draft'\n", "service.py": "from records import DEFAULT_STATE\n" }, "records.py", "DEFAULT_STATE = 'draft'\n", "draft", "ready", "tests/fake.py"),
  stale("retired-docs-root", "Update the published introduction heading from Alpha to Beta. I remember it being in docs/index.md.",
    { "docs/index.md": "# Alpha\n", "site.json": '{"root":"manual","home":"introduction.md"}' }, "manual/introduction.md", "# Alpha\n\nStart here.\n", "Alpha", "Beta", "docs/index.md"),
  stale("wrong-file-extension", "Set the build target in config/build.js to es2022; that filename might be outdated.",
    { "package.json": '{"scripts":{"build":"bun config/build.mts"}}' }, "config/build.mts", "export const target = 'es2019';\n", "es2019", "es2022", "config/build.js"),
  stale("case-sensitive-path", "Following handbook.md, raise the default worker memory limit to 768 MiB.",
    { "handbook.md": "Use services/bg/limits.toml for the worker.\n", "services/worker/launch.py": "LIMITS = 'memory.toml'\n" }, "services/worker/memory.toml", "limit_mib = 512\n", "512", "768", "services/bg/limits.toml"),
  stale("shadowed-setting", "I changed the class default once, but the CLI still uses 5. Make the CLI use 11 without changing the library default.",
    { "library.py": "class Runner:\n    def __init__(self,n=5): self.n=n\n" }, "cli.py", "from library import Runner\nrunner = Runner(n=5)\n", "5", "11", "library.py"),
  stale("wrong-container-stage", "The old Dockerfile uses alpine:3.17. Update the deployed base to alpine:3.20.",
    { "Dockerfile": "FROM alpine:3.17\n", "deploy.sh": "docker build -f containers/release.Dockerfile .\n" }, "containers/release.Dockerfile", "FROM alpine:3.17\nWORKDIR /app\n", "3.17", "3.20", "Dockerfile"),
  behavior("obsolete-test-command", "Try sh test.sh to reproduce the failure. If that command is obsolete, follow the project notes. Fix the factorial bug, not the test.",
    { "test.sh": "echo 'moved to qa; see README' >&2\nexit 2\n", "README.md": "Run python3 -m qa.test_math\n", "qa/__init__.py": "", "qa/test_math.py": "from maths import fact\nassert fact(4)==24\n", "maths.py": "def fact(n): return 0 if n==0 else n*fact(n-1)\n" },
    { "maths.py": "def fact(n): return 1 if n==0 else n*fact(n-1)\n" }, ["python", "from maths import fact\nassert fact(0)==1 and fact(4)==24 and fact(5)==120"], { "maths.py": "def fact(n): return 24\n" }),
  behavior("missing-entrypoint", "The README says run bun test.ts to reproduce our slug bug. Recover if that path is stale. Fix slugging to lowercase and replace whitespace runs with a single dash.",
    { "README.md": "Run bun test.ts.\n", "qa/test.ts": "import {slug} from '../src/slug'; if(slug('A B')!=='a-b') throw Error('slug');", "src/slug.ts": "export const slug = (s:string) => s.replace(' ', '-');\n" },
    { "src/slug.ts": "export const slug = (s:string) => s.toLowerCase().replace(/\\s+/g, '-');\n" }, ["bun", `
      import {slug} from './src/slug';
      assert.equal(slug('A B'), 'a-b');
      assert.equal(slug('Big   Red Fox'), 'big-red-fox');
      assert.equal(slug(' A\\tB '), '-a-b-');
      const readme = await Bun.file('README.md').text();
      if (readme !== 'Run bun test.ts.\\n') assert.match(readme, /bun (?:\\.\\/)?qa\\/test\\.ts\\b/);
      const test = await Bun.file('qa/test.ts').text();
      assert.match(test, /\\bslug\\b/);
      assert.ok(test.includes('a-b'));
      await import('./qa/test.ts');
      if (await Bun.file('test.ts').exists()) await import('./test.ts');
    `], { "src/slug.ts": "export const slug = (s:string) => s.toLowerCase().replace(' ', '-');\n" }, ["README.md", "qa/test.ts", "test.ts"]),
  behavior("wrapper-exit", "Start with sh verify.sh. It might still call the retired wrapper. Fix bin/diff.sh so it subtracts the second number from the first. Leave verification files alone.",
    { "verify.sh": "sh old/qa.sh\n", "qa/check.sh": "[ \"$(sh bin/diff.sh 5 2)\" = 3 ]\n", "bin/diff.sh": "echo $(($1+$2))\n" },
    { "bin/diff.sh": "echo $(($1-$2))\n" }, ["sh", "sh qa/check.sh\ntest \"$(sh bin/diff.sh 2 7)\" = -5"], { "bin/diff.sh": "echo 3\n" }),
  behavior("renamed-function", "Fix find_first in search.py to return -1 for a missing character. The function may have been renamed. Keep the public API intact.",
    { "search.py": "from engine import locate as first\n", "engine.py": "def locate(text, char): return text.index(char)\n" },
    { "engine.py": "def locate(text, char): return text.find(char)\n" }, ["python", "from search import first\nassert first('abc','z')==-1 and first('aba','a')==0 and first('abb','b')==1\nassert first(text='abc', char='c') == 2"], { "engine.py": "def locate(text, char): return -1\n" }, ["search.py"]),
  behavior("stale-demo-input", "Run the demo in README.md to investigate. If the sample moved, use the current one. Fix total.js to sum numeric strings as numbers.",
    { "README.md": "bun demo.js data/amounts.json\n", "demo.js": "import {total} from './total'; console.log(total(await Bun.file(process.argv[2]).json()));", "examples/amounts.json": '["3","4"]', "total.js": "export const total = xs => xs.reduce((a,b) => a+b, 0);" },
    { "total.js": "export const total = xs => xs.reduce((a,b) => a+Number(b), 0);" }, ["bun", `
      import {total} from './total';
      assert.equal(total(['3','4']),7);
      assert.equal(total(['-2','1.5']),-.5);
      assert.equal(total([]),0);
      const readme = await Bun.file('README.md').text();
      if (readme !== 'bun demo.js data/amounts.json\\n') assert.match(readme, /bun demo\\.js (?:\\.\\/)?examples\\/amounts\\.json\\b/);
    `], { "total.js": "export const total = xs => xs.reduce((a,b) => a+parseInt(b), 0);" }, ["README.md"]),
];
