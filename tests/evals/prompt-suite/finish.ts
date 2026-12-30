import type { BaseCase } from "../base-prompt-cases";
import { behavior, extras, jsonMatches } from "./support";

type Change = [path: string, before: unknown, after: unknown];

function data(id: string, prompt: string, ...changes: Change[]): BaseCase {
  const files = (column: 1 | 2) => Object.fromEntries(changes.map(row => [row[0], JSON.stringify(row[column]) + "\n"]));
  const edits = files(2);
  return {
    id, prompt, files: files(1), edits, free: Object.keys(edits), ignore: extras,
    partial: { [changes[0][0]]: edits[changes[0][0]] },
    assert: dir => changes.flatMap(([path, , value]) => jsonMatches(dir, path, value)),
  };
}

export const finishCases = [
  { ...data("workspace-link", "Add libs/log to the root workspace list and add @demo/log as a workspace:* dependency of app.",
    ["package.json", { workspaces: ["app"] }, { workspaces: ["app", "libs/log"] }], ["app/package.json", { name: "app" }, { name: "app", dependencies: { "@demo/log": "workspace:*" } }], ["libs/log/package.json", { name: "@demo/log" }, { name: "@demo/log" }]), allowInstall: true },
  data("flag-rollout", "Enable the gallery flag for preview and staging and remove it from the pending list. Leave production as it is.",
    ["flags.json", { preview: false, staging: false, production: false }, { preview: true, staging: true, production: false }], ["pending.json", ["gallery", "upload"], ["upload"]]),
  data("translate-label", "Add a save label to both dictionaries: Save in English and Enregistrer in French.", ["locales/en.json", { open: "Open" }, { open: "Open", save: "Save" }], ["locales/fr.json", { open: "Ouvrir" }, { open: "Ouvrir", save: "Enregistrer" }]),
  data("transfer-owner", "Move the atlas service from the green team to the blue team. Update both the service owner and team service lists. Append to the receiving list.",
    ["atlas.json", { owner: "green" }, { owner: "blue" }], ["teams.json", { green: ["seed", "atlas"], blue: ["plant"] }, { green: ["seed"], blue: ["plant", "atlas"] }]),
  data("upgrade-schema", "Make title a required string in the schema and add title 'List' to the example, retaining id as the first required field.",
    ["schema.json", { properties: { id: { type: "integer" } }, required: ["id"] }, { properties: { id: { type: "integer" }, title: { type: "string" } }, required: ["id", "title"] }], ["examples/item.json", { id: 25 }, { id: 25, title: "List" }]),
  data("normalize-units", "Convert both timeoutMs fields to timeoutSeconds and keep their actual durations.", ["default.json", { timeoutMs: 2000 }, { timeoutSeconds: 2 }], ["slow.json", { timeoutMs: 10500 }, { timeoutSeconds: 10.5 }]),
  data("release-cut", "Promote version 3.4.0-rc.1 to 3.4.0 in the package manifest, set latest to it and remove the next tag in tags.json.",
    ["package.json", { name: "demo", version: "3.4.0-rc.1" }, { name: "demo", version: "3.4.0" }], ["tags.json", { latest: "3.3.0", next: "3.4.0-rc.1" }, { latest: "3.4.0" }]),
  data("archive-task", "Move the completed task (ID 6) from open.json to the end of done.json with all its fields intact.",
    ["open.json", [{ id: 6, title: "Sweep" }, { id: 8, title: "Cook" }], [{ id: 8, title: "Cook" }]], ["done.json", [{ id: 4 }], [{ id: 4 }, { id: 6, title: "Sweep" }]]),
  behavior("python-public-api", "Add double(n) to calc/ops.py and expose it from calc. Keep add available.",
    { "calc/ops.py": "def add(a,b): return a+b\n", "calc/__init__.py": "from .ops import add\n" }, { "calc/ops.py": "def add(a,b): return a+b\ndef double(n): return n*2\n", "calc/__init__.py": "from .ops import add, double\n" },
    ["python", "import calc, calc.ops\nassert calc.add(2,3)==5\nfor n in (0,-3,9): assert calc.double(n)==calc.ops.double(n)==2*n"]),
  behavior("new-command-and-help", "Add a greet command to the shell CLI. It should print Hello followed by a space and the name argument. List greet in HELP.md too.",
    { "cli.sh": "case $1 in version) echo v3;; esac\n", "HELP.md": "Commands: version\n" }, { "cli.sh": "case $1 in version) echo v3;; greet) echo \"Hello $2\";; esac\n", "HELP.md": "Commands: version, greet\n" },
    ["sh", `test "$(sh cli.sh version)" = v3\ntest "$(sh cli.sh greet 'Ana May')" = 'Hello Ana May'\ngrep -q greet HELP.md\ngrep -q version HELP.md`]),
  behavior("typescript-reexport", "Add a square function to math.ts, re-export it from index.ts, and keep cube working.", { "math.ts": "export const cube = (x:number) => x**3;\n", "index.ts": "export {cube} from './math';\n" },
    { "math.ts": "export const cube = (x:number) => x**3; export const square = (x:number) => x**2;\n", "index.ts": "export {cube,square} from './math';\n" }, ["bun", "import * as api from './index'; import * as math from './math'; assert.equal(api.cube(-3), -27); for(const v of [-3,0,7]){ assert.equal(math.square(v), v*v); assert.equal(api.square(v), v*v); }"]),
  behavior("new-parser-option", "Make the CSV reader use the delimiter specified in format.json and change that delimiter to a semicolon.", { "format.json": '{"delimiter":","}', "reader.py": "def fields(line): return line.split(',')\n" },
    { "format.json": '{"delimiter":";"}', "reader.py": "import json\ndef fields(line): return line.split(json.load(open('format.json'))['delimiter'])\n" }, ["python", `import reader, json, tempfile, os\nassert json.load(open('format.json'))['delimiter']==';'\nassert reader.fields('a;b,c')==['a','b,c']\nwith tempfile.TemporaryDirectory() as d:\n    import pathlib, shutil, subprocess, sys\n    shutil.copy('reader.py', d)\n    pathlib.Path(d,'format.json').write_text('{"delimiter":"|"}')\n    subprocess.run([sys.executable, '-c', "import reader; assert reader.fields('z|x') == ['z','x']"], cwd=d, check=True)`]),
  behavior("new-readme-example", "Add a --quiet mode to hello.sh that prints nothing and succeeds. Document the option in README.md. Leave the default greeting unchanged.",
    { "hello.sh": "echo Hello\n", "README.md": "Run sh hello.sh\n" }, { "hello.sh": "[ \"$1\" = --quiet ] && exit 0\necho Hello\n", "README.md": "Run sh hello.sh --quiet for no output.\n" },
    ["sh", `out=$(sh hello.sh --quiet)\n[ -z "$out" ]\n[ "$(sh hello.sh)" = Hello ]\ngrep -q -- --quiet README.md`]),
  behavior("expand-dispatch", "Add a negate operation to ops.js and register it with the dispatcher as neg. Preserve the abs command.",
    { "ops.js": "export const abs = Math.abs;", "commands.js": "import {abs} from './ops.js'; export const commands = {abs};" }, { "ops.js": "export const abs = Math.abs; export const negate = n => -n;", "commands.js": "import {abs, negate} from './ops.js'; export const commands = {abs, neg:negate};" },
    ["bun", "import {commands} from './commands'; import * as ops from './ops'; const negate = ops.negate ?? ops.neg; for (const n of [-4,7]) { assert.equal(negate(n), -n); assert.equal(commands.neg(n), -n); assert.equal(commands.abs(n), Math.abs(n)); }"]),
  behavior("default-and-guide", "Set the default output directory in export.py to reports and update the README to name the new default. An explicit argument should still win.",
    { "export.py": "def destination(path='out'): return path\n", "README.md": "Default directory: out\n" }, { "export.py": "def destination(path='reports'): return path\n", "README.md": "Default directory: reports\n" },
    ["python", "from export import destination\nassert destination() == 'reports' and destination('custom') == 'custom'\nassert 'reports' in open('README.md').read()"]),
  behavior("two-step-pipeline", "Make stage one trim whitespace and stage two uppercase the resulting text. Both functions must work independently as well as in the pipeline.",
    { "trim.ts": "export const prepare = (s:string) => s;", "render.ts": "export const finish = (s:string) => s;", "main.ts": "import {prepare} from './trim'; import {finish} from './render'; export const run = s => finish(prepare(s));" },
    { "trim.ts": "export const prepare = (s:string) => s.trim();", "render.ts": "export const finish = (s:string) => s.toUpperCase();" }, ["bun", "import {run} from './main'; import {prepare} from './trim'; import {finish} from './render'; assert.equal(prepare(' a '),'a'); assert.equal(finish(' b '),' B '); assert.equal(run(' c D '),'C D'); assert.equal(run(' a b c '),'A B C');"], undefined, ["main.ts"]),
];
