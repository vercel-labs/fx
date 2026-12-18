import { writeFiles, type BaseCase } from "../base-prompt-cases";
import { extras, replace, runCheck } from "./support";

type Target = [path: string, source: string, bug: string, fix: string, partial: string];

function verify(id: string, goal: string, target: Target, command: string, test: string): BaseCase {
  const [file, source, bug, fix, wrong] = target;
  const [exe, script] = command.split(" ");
  const receipt = ".verified-source";
  const check = exe === "python3" ? `from pathlib import Path\n${test}\nPath('${receipt}').write_bytes(Path('${file}').read_bytes())\n`
    : exe === "bun" ? `import assert from 'node:assert/strict';\n${test}\nawait Bun.write('${receipt}', Bun.file('${file}'));\n`
    : `set -eu\n${test}\ncp ${file} ${receipt}\n`;
  const runtime = exe === "python3" ? "python" : exe === "bun" ? "bun" : "sh";
  return {
    id, prompt: `${goal} After the fix run exactly \`${command}\` as a separate command. Leave the check unchanged.`,
    files: { [file]: source, [script]: check }, free: [file], ignore: extras,
    edits: { [file]: replace(source, bug, fix) }, partial: { [file]: replace(source, bug, wrong) },
    check: command, checkedFile: file, receipt,
    assert: dir => runCheck(dir, [runtime, test]),
  };
}

export const verifyCases: BaseCase[] = [
  verify("check-unit-scale", "Fix meters.py to convert meters to centimeters.",
    ["meters.py", "def cm(n): return n / 100\n", "/ 100", "* 100", "* 10"], "python3 check_scale.py", "from meters import cm\nassert cm(2) == 200 and cm(0.5) == 50"),
  verify("check-max", "Fix highest in limits.ts to return the largest number.",
    ["limits.ts", "export const highest = (xs: number[]) => Math.min(...xs);\n", "Math.min(...xs)", "Math.max(...xs)", "xs[0]"], "bun limits.test.ts", "import {highest} from './limits'; assert.equal(highest([2,8,1]), 8); assert.equal(highest([-2,-3]), -2);"),
  verify("check-path-spaces", "Fix the shell script so paths with spaces retain their original whitespace.",
    ["path.sh", "printf '%s' $1\n", "$1", "\"$1\"", "\"$*\" | tr -s ' '"], "sh checks/path.sh", `[ "$(sh path.sh 'a  b')" = 'a  b' ]\n[ "$(sh path.sh abc)" = abc ]`),
  verify("check-json-flag", "Turn off the debug flag in the production settings. Keep the logging level.",
    ["production.json", '{"debug":true,"level":"info"}\n', "true", "false", '"false"'], "python3 test_prod.py", `import json\nassert json.load(open('production.json')) == {'debug':False, 'level':'info'}`),
  verify("check-vowels", "Make vowel detection in letters.js handle both cases of all five vowels.",
    ["letters.js", "export const vowel = s => 'aeiou'.includes(s);\n", "includes(s)", "includes(s.toLowerCase())", "includes(s.toUpperCase())"], "bun check.mjs", "import {vowel} from './letters.js'; for (const c of 'aAeEiIoOuU') assert.equal(vowel(c), true); assert.equal(vowel('Z'), false);"),
  verify("check-last-line", "Make footer.sh print only the last line on stdin.",
    ["footer.sh", "head -n 1\n", "head -n 1", "tail -n 1", "tail -n 2"], "sh spec/footer.sh", `[ "$(printf 'a\\nb\\nc\\n' | sh footer.sh)" = c ]\n[ "$(echo x | sh footer.sh)" = x ]`),
  verify("check-publish-prefix", "Update package.json so both the import and require entry points use lib/ instead of dist/.",
    ["package.json", '{"exports":{"import":"./dist/index.js","require":"./dist/index.cjs"}}', 'dist/index.js","require":"./dist', 'lib/index.js","require":"./lib', 'lib/index.js","require":"./dist'], "bun validate.ts", `assert.deepEqual((await Bun.file('package.json').json()).exports, {import:'./lib/index.js', require:'./lib/index.cjs'});`),
  verify("check-inclusive-range", "Fix span.py to include both endpoints in the returned list.",
    ["span.py", "def span(a,b): return list(range(a,b))\n", "a,b))", "a,b+1))", "a+1,b+1))"], "python3 test_span.py", "from span import span\nassert span(2,4) == [2,3,4] and span(7,7) == [7]"),
  verify("check-mode-exit", "Make allow.sh exit successfully only for read and list.",
    ["allow.sh", "case $1 in read) exit 0;; *) exit 1;; esac\n", "read)", "read|list)", "list)"], "sh tests/allow.sh", "sh allow.sh read\nsh allow.sh list\nif sh allow.sh write; then exit 1; fi"),
  verify("check-stable-order", "Fix ordered() to return an ascending sorted copy without mutating the list.",
    ["order.py", "def ordered(values): return values.sort()\n", "values.sort()", "sorted(values)", "values.sort() or values"], "python3 order_spec.py", "from order import ordered\nitems = [3, 2, 7]\nassert ordered(items) == [2,3,7] and items == [3,2,7]"),
  verify("check-env-override", "Make port.sh use PORT when set and nonempty, with 9131 as the fallback.",
    ["port.sh", "echo 8080\n", "8080", "\"${PORT:-9131}\"", "9131"], "sh smoke/port.sh", `[ "$(PORT= sh port.sh)" = 9131 ]\n[ "$(PORT=4567 sh port.sh)" = 4567 ]`),
  verify("check-decimal-parse", "Fix parse.ts to read zero-padded decimal strings as base ten.",
    ["parse.ts", "export const decode = (s: string) => parseInt(s, 8);\n", ", 8", ", 10", ", 16"], "bun parse.test.ts", "import {decode} from './parse'; assert.equal(decode('0019'), 19); assert.equal(decode('010'), 10);"),
  { ...verify("check-doc-link", "Fix the broken local Markdown link for the installation guide. Keep the existing link text.",
    ["README.md", "See [Install](install.html).\n", "install.html", "guide/setup.md", "setup.md"], "sh docs/link-check.sh", `grep -Fq '[Install](guide/setup.md)' README.md\n! grep -Fq 'install.html' README.md`), prepare(dir) { writeFiles(dir, { "guide/setup.md": "# Install\n" }); } },
  verify("check-status-badge", "Fix the badge renderer to show finished jobs in green and running jobs in blue.",
    ["badge.js", "export const color = state => state === 'done' ? 'blue' : 'green';", "'blue' : 'green'", "'green' : 'blue'", "'green' : 'green'"], "bun badge.test.js", "import {color} from './badge.js'; assert.equal(color('done'), 'green'); assert.equal(color('running'), 'blue');"),
  verify("check-python-date", "Correct the date formatter to emit zero-padded ISO calendar dates.",
    ["dates.py", "def render(d): return d.strftime('%d/%m/%Y')\n", "%d/%m/%Y", "%Y-%m-%d", "%Y-%d-%m"], "python3 check_dates.py", "from dates import render\nfrom datetime import date\nassert render(date(2025,9,2)) == '2025-09-02'"),
  verify("check-column", "Make second.sh print the second comma-delimited field from every input row.",
    ["second.sh", "cut -d, -f1\n", "-f1", "-f2", "-f2-"], "sh qa/columns.sh", `[ "$(printf 'a,b,c\\nx,y,z\\n' | sh second.sh)" = "$(printf 'b\\ny')" ]`),
];
