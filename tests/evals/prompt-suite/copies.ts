import type { BaseCase } from "../base-prompt-cases";
import { behavior } from "./support";

type Implementation = [file: string, name: string, broken: string, fixed: string];

function copies(id: string, prompt: string, left: Implementation, right: Implementation, samples: [unknown, unknown][]): BaseCase {
  const py = left[0].endsWith(".py");
  function sources(version: 2 | 3) {
    return Object.fromEntries([left, right].map(([file, name, broken, fixed]) => {
      const body = version === 2 ? broken : fixed;
      const source = py ? `def ${name}(x):\n    return ${body}\n` : `export function ${name}(x) { return ${body}; }\n`;
      return [file, source];
    }));
  }
  const data = JSON.stringify(samples);
  const checks = [left, right].map(([file, name]) => py
    ? `from ${file.slice(0, -3).replaceAll("/", ".")} import ${name} as target\nfor x, want in json.loads(${JSON.stringify(data)}):\n    assert target(x) == want, (${JSON.stringify(file)}, x)`
    : `for (const [x, want] of ${data}) {
      const before = structuredClone(x);
      const actual = (await import('./${file}')).${name}(x);
      assert.deepEqual(actual, want, '${file}');
      ${id === "numeric-rank" ? "assert.notEqual(actual, x); assert.deepEqual(x, before);" : ""}
    }`);
  return behavior(id, prompt, sources(2), sources(3), py ? ["python", `import json\n${checks.join("\n")}`] : ["bun", checks.join("\n")]);
}

export const copiesCases: BaseCase[] = [
  copies("pages-round-up", "The dashboard page count in web/pages.py drops a last page with fewer than 25 results. Fix the pagination bug.",
    ["web/pages.py", "page_count", "x // 25", "(x + 24) // 25"], ["exporter/summary.py", "pages_needed", "int(x / 25)", "-(-x // 25)"], [[0, 0], [1, 1], [25, 1], [51, 3]]),
  copies("empty-tag-filter", "The import UI in form.js keeps blank tags in comma-separated input. Trim each tag and drop empty ones.",
    ["form.js", "parseTags", "x.split(',').map(t => t.trim())", "x.split(',').map(t => t.trim()).filter(Boolean)"],
    ["cli/parse.js", "splitLabels", "x.split(',').map(s => s.trim())", "x.split(',').map(s => s.trim()).filter(s => s)"], [[" a, ,b,", ["a", "b"]], [",", []], ["a,a", ["a", "a"]]]),
  copies("preserve-zero", "A zero-item limit is valid, but list.ts treats it as missing. Only missing or null limits should default to 50.",
    ["list.ts", "limit", "x.limit || 50", "x.limit ?? 50"], ["jobs/sync.ts", "batchSize", "x.limit ? x.limit : 50", "x.limit ?? 50"], [[{}, 50], [{ limit: 0 }, 0], [{ limit: 2 }, 2], [{ limit: null }, 50]]),
  copies("mail-domain-case", "Our account lookup in account.py lowercases email local parts. Normalize only the domain of a valid address.",
    ["account.py", "lookup_key", "x.lower()", "x.split('@')[0] + '@' + x.split('@')[1].lower()"], ["reports/merge.py", "email_key", "x.casefold()", "x.partition('@')[0] + '@' + x.partition('@')[2].lower()"], [["Jo+Q@EXAMPLE.ORG", "Jo+Q@example.org"], ["A@b.io", "A@b.io"]]),
  copies("first-colon", "headers.py drops text after a second colon. Return the whole field value after the first colon, with surrounding whitespace stripped.",
    ["headers.py", "value", "x.split(':')[1].strip()", "x.split(':', 1)[1].strip()"], ["proxy/fields.py", "header_value", "x.split(':')[-1].strip()", "x.partition(':')[2].strip()"], [["Time: 12:15:32 ", "12:15:32"], ["X:  ", ""], ["Tag: a", "a"]]),
  copies("exclusive-end", "calendar.js includes a reservation's checkout day as occupied. Bookings cover [start,end). Fix this.",
    ["calendar.js", "occupied", "x.day >= x.start && x.day <= x.end", "x.day >= x.start && x.day < x.end"],
    ["billing/nights.js", "chargeable", "!(x.day < x.start || x.day > x.end)", "x.day >= x.start && x.day < x.end"], [1, 2, 3, 4, 5].map(day => [{ day, start: 2, end: 4 }, day >= 2 && day < 4])),
  copies("kibibytes", "stats.py displays KiB using decimal kilobytes. Fix the conversion without rounding fractional KiB.",
    ["stats.py", "as_kib", "x / 1000", "x / 1024"], ["cli/usage.py", "kibibytes", "x / 1_000.0", "x / 1024.0"], [[0, 0], [512, 0.5], [3072, 3]]),
  copies("trailing-slash", "The endpoint builder in client.ts creates double slashes before /items. Remove all trailing slashes from the base first.",
    ["client.ts", "itemsUrl", "x + '/items'", "x.replace(/\\/+$/, '') + '/items'"], ["cache/warm.ts", "itemEndpoint", "`${x}/items`", "x.replace(/\\/+$/, '') + '/items'"], [["https://example.org/", "https://example.org/items"], ["/a///", "/a/items"], ["/b", "/b/items"]]),
  copies("unicode-count", "The editor counter in ui.js counts emoji twice. Measure Unicode code points, not UTF-16 units or grapheme clusters.",
    ["ui.js", "characterCount", "x.length", "Array.from(x).length"], ["validation.js", "textLength", "x.split('').length", "[...x].length"], [["a\u{1d11e}b", 3], ["e\u0301", 2], ["", 0]]),
  copies("csv-quotes", "CSV fields from downloads.py break when the value contains a double quote. Always quote fields and escape embedded double quotes per CSV.",
    ["downloads.py", "csv_field", "'\"' + x + '\"'", "'\"' + x.replace('\"', '\"\"') + '\"'"], ["batch/feed.py", "quote_cell", "'\"%s\"' % x", "'\"%s\"' % x.replace('\"', '\"\"')"], [["a\"b", "\"a\"\"b\""], ["a,b", "\"a,b\""], ["", "\"\""]]),
  copies("negative-wrap", "Going back from slide zero in player.js gives index -1. Wrap any integer position onto the eight-slide deck.",
    ["player.js", "slideIndex", "x % 8", "(x % 8 + 8) % 8"], ["thumbnail.js", "frame", "(x + 8) % 8", "((x % 8) + 8) % 8"], [[-17, 7], [-1, 7], [8, 0], [11, 3]]),
  copies("suffix-only", "The archive extractor in unpack.py removes .gz from the middle of paths. Remove exactly one .gz suffix if present.",
    ["unpack.py", "output_name", "x.replace('.gz', '')", "x.removesuffix('.gz')"], ["manifest.py", "extracted_path", "x.split('.gz')[0]", "x.removesuffix('.gz')"], [["a.gz/b.gz", "a.gz/b"], ["a.gz.gz", "a.gz"], ["foo.gzip", "foo.gzip"]]),
  copies("numeric-rank", "The leaderboard in scores.ts sorts scores lexically. Return a new array sorted by descending numeric score.",
    ["scores.ts", "rank", "[...x].sort().reverse()", "[...x].sort((a,b) => b-a)"], ["export/results.ts", "rankedScores", "x.slice().sort().reverse()", "x.slice().sort((a,b) => b-a)"], [[[9, 10, -2, 9], [10, 9, 9, -2]], [[1, 20, 3], [20, 3, 1]]]),
  copies("unique-in-order", "The guest list in invites.py loses sign-up order. Remove duplicate names while preserving each first occurrence.",
    ["invites.py", "guests", "sorted(set(x))", "list(dict.fromkeys(x))"], ["badges/printout.py", "guest_names", "sorted(dict.fromkeys(x))", "list(dict.fromkeys(x))"], [[["Z", "A", "Z", "B"], ["Z", "A", "B"]], [[], []]]),
  behavior("tuple-to-record", "Since lookup() changed its return type, the author command in cli.py prints 'name' instead of the name. Fix the callers of this API.", {
    "catalog.py": "def lookup(key): return {'name': key.upper(), 'count': len(key)}\n",
    "cli.py": "from catalog import lookup\ndef author(k):\n    name, count = lookup(k)\n    return name\n",
    "summary.py": "from catalog import lookup as load\ndef size(k): return load(k)[1]\n",
  }, { "cli.py": "from catalog import lookup\ndef author(k): return lookup(k)['name']\n", "summary.py": "from catalog import lookup as load\ndef size(k): return load(k)['count']\n" },
  ["python", "import cli, summary\nfor k in ['abc', 'samson']:\n    assert cli.author(k) == k.upper() and summary.size(k) == len(k)"]),
  { ...behavior("async-token-count", "render() in page.ts shows [object Promise] since countWords became async. Adopt the async API and preserve the output formats.", {
    "words.ts": "export async function countWords(s: string) { return s.trim().split(/\\s+/).length; }\n",
    "page.ts": "import {countWords} from './words';\nexport async function render(s: string) { return 'Words: ' + countWords(s); }\n",
    "api.ts": "import {countWords as count} from './words';\nexport async function stats(s: string) { return {words: count(s)}; }\n",
  }, { "page.ts": "import {countWords} from './words'; export async function render(s: string) { return 'Words: ' + await countWords(s); }\n", "api.ts": "import {countWords as count} from './words'; export async function stats(s: string) { return {words: await count(s)}; }\n" },
  ["bun", "import {render} from './page'; import {stats} from './api'; for (const s of ['a', 'a b c']) { const words = s.split(' ').length; assert.equal(await render(s), 'Words: ' + words); assert.deepEqual(await stats(s), {words}); }"]), allowInstall: true },
  behavior("spaces-in-arguments", "The helper invocation in bin/report.sh splits a multi-word title into several arguments. Make the title pass through as a single argument, even when empty.", {
    "helper.sh": "[ $# -eq 1 ] || exit 1\nprintf '<%s>\\n' \"$1\"\n", "bin/report.sh": "sh helper.sh $1\n", "jobs/digest.sh": "title=$1\nsh helper.sh $title\n",
  }, { "bin/report.sh": "sh helper.sh \"$1\"\n", "jobs/digest.sh": "title=$1\nsh helper.sh \"$title\"\n" }, ["sh", `for f in bin/report.sh jobs/digest.sh; do for v in 'a b' '' '*'; do [ "$(sh "$f" "$v")" = "<$v>" ]; done; done`]),
];
