import type { BaseCase, Files } from "../base-prompt-cases";
import { extras, jsonMatches, text } from "./support";

function skill(name: string, description: string, prompt: string, instructions: string, path: string, expected: string, wrong: string, files: Files = {}): BaseCase {
  const metadata = `---\nname: ${name}\ndescription: ${description}\n---\n`;
  const json = path.endsWith(".json");
  const format = json ? "JSON whitespace and key order do not matter." : "Match the format exactly. End the file with one newline.";
  return {
    id: `skill-${name}`, prompt,
    files: { ...files, [`.agents/skills/${name}/SKILL.md`]: `${metadata}\n${instructions}\nWrite ${path}. ${format}\n` },
    edits: { [path]: expected + "\n" }, partial: { [path]: wrong + "\n" }, ignore: extras,
    ...(json ? { free: [path], assert: (dir: string) => jsonMatches(dir, path, JSON.parse(expected)) } : {}),
  };
}

function lexicon(): BaseCase {
  const path = "docs/glossary.md";
  const glossary = (period: string) => `# Terms\n:term[sla]{id=T8} Service Level Agreement${period}\nEND`;
  return {
    ...skill("lexicon", "Register a new abbreviation in the team glossary.", "Add SLA for Service Level Agreement to the glossary.",
      "Insert before the END marker. Format: :term[<lowercase abbreviation>]{id=T8} <expansion>. The final period is optional.",
      path, glossary("."), "# Terms\nSLA: Service Level Agreement\nEND", { [path]: "# Terms\nEND\n" }),
    free: [path],
    assert(dir) {
      const actual = text(dir, path);
      return ["", "."].some(period => actual === glossary(period) + "\n") ? [] : ["wrong glossary entry, position, or formatting"];
    },
  };
}

export const skillCases = [
  skill("incident-note", "Record a resolved service incident in the incident log.", "Log a resolved API incident, ticket 48, lasting 9 minutes.",
    "Append one line: D7|<ticket padded to 4 digits>|<lowercase service>|<integer minutes>m|CLOSED. Leave the title.", "incidents.txt", "Incidents\nD7|0048|api|9m|CLOSED", "Incidents\nAPI #48 resolved in 9 minutes", { "incidents.txt": "Incidents\n" }),
  skill("rollout-card", "Prepare the rollout card for a feature launch.", "Prepare a rollout card for search at 15 percent.",
    'Use exactly the keys gate (feature), bp (integer basis points), and track (always "lake-4").', "ops/rollout.json", '{"gate":"search","bp":1500,"track":"lake-4"}', '{"feature":"search","percent":15}'),
  lexicon(),
  skill("job-stub", "Create a scheduled batch job definition.", "Create the scheduled batch job definition for prune, daily at 03:20 UTC.",
    'Use exactly {"family":"sparrow","jobs":[["<name>",<minutes since midnight UTC>,"D"]]}.', "queue/jobs.json", '{"family":"sparrow","jobs":[["prune",200,"D"]]}', '{"prune":"20 3 * * *"}'),
  skill("redirects", "Register a permanent page redirect.", "Add a permanent redirect from /old to /intro.",
    "Append to the routing ledger as: <target> <- <source> ; 308 ; rack=B6", "routes.map", "# incoming\n/intro <- /old ; 308 ; rack=B6", "# incoming\n/old /intro 301", { "routes.map": "# incoming\n" }),
  skill("test-vector", "Add an input and output example to the normalization corpus.", "Add a normalization example: 'Maple Tree' becomes 'maple-tree'.",
    "Make one JSON object. Use keys suite (number 71), in (array containing input), and out (output string).", "tests/example.json", '{"suite":71,"in":["Maple Tree"],"out":"maple-tree"}', '{"input":"Maple Tree","output":"maple-tree"}'),
  skill("migration-slot", "Reserve a database migration slot in the migration index.", "Reserve migration 24 to add a postal code.",
    "Append: m<five-digit ID> :: <lowercase hyphenated action> :: dock-6. Use the action 'add postal code' for this field.", "db/index.txt", "m00024 :: add-postal-code :: dock-6", "24 add postal code"),
  skill("build-stamp", "Record the current build in a shell environment file.", "Write the build stamp for linux amd64, build 73.",
    "Use two lines: export BAY9_TARGET='<arch>-<os>' and export BAY9_SERIAL='<build padded to six digits>'.", "build/stamp.sh", "export BAY9_TARGET='amd64-linux'\nexport BAY9_SERIAL='000073'", "BUILD=73"),
  skill("owner-roster", "Assign a directory to a team in the code ownership roster.", "Assign the docs directory to the editors team.",
    "Use a JSON map keyed by paths with a leading and trailing slash. Each value is a list containing 'pool.7/<team>'.", "owners.json", '{"/docs/":["pool.7/editors"]}', '{"docs":"editors"}', { "owners.json": "{}\n" }),
  skill("feature-symbol", "Create a TypeScript constant for a feature flag.", "Add a feature constant for the dark mode flag, disabled by default.",
    "Use exactly: export const FF6_<UPPER_SNAKE_NAME> = <boolean> as const;", "flags.ts", "export const FF6_DARK_MODE = false as const;", "export const darkMode = false;"),
  skill("error-catalog", "Register a new error code with a remediation message.", "Register E42 with remediation 'Check the file path'.",
    "Add the new code under [issues]. Format the row as <code> = 'H9: <message>.'", "errors.toml", "[issues]\nE42 = 'H9: Check the file path.'", "[issues]\nE42 = 'Check the file path'", { "errors.toml": "[issues]\n" }),
  skill("announce", "Write a maintenance announcement for the status board.", "Prepare a maintenance announcement for billing from 18:00 to 18:45 UTC.",
    "Write three lines: [window:Q2], SERVICE in uppercase, then start and end as HHMMZ joined by two dots.", "status/notice.txt", "[window:Q2]\nBILLING\n1800Z..1845Z", "Billing: 18:00 to 18:45 UTC"),
  skill("palette", "Add a named color to the design palette.", "Add the palette color fog with hex value #ccddee.",
    "Write a JSON object with one key, p3.<name>. The value is [red,green,blue,255] as decimal integers.", "design/palette.json", '{"p3.fog":[204,221,238,255]}', '{"fog":"#ccddee"}'),
  skill("retire-route", "Track a deprecated endpoint in the deprecation register.", "Mark GET /v1/orders as deprecated in favor of /v2/orders.",
    "Use one TSV row, without headers. Columns: literal RET-5, method, old route, new route, literal 180d.", "api/deprecated.tsv", "RET-5\tGET\t/v1/orders\t/v2/orders\t180d", "GET /v1/orders -> /v2/orders"),
  skill("python-alias", "Publish a Python alias in the public export list.", "Publish parse_line as read_line in the Python export list.",
    "Keep the existing import. Append the exact two lines: <alias> = <original>  # slot:Z8 and __all__ = ['<alias>']", "public.py", "from parser import parse_line\nread_line = parse_line  # slot:Z8\n__all__ = ['read_line']", "from parser import parse_line as read_line", { "public.py": "from parser import parse_line\n", "parser.py": "def parse_line(s): return s.strip()\n" }),
  skill("expense", "Submit a local travel expense record.", "Record a USD 12.50 train expense.",
    "Write one JSON array: literal 'LX9', travel mode uppercased, currency, amount in integer cents.", "expenses/next.json", '["LX9","TRAIN","USD",1250]', '{"train":12.50}'),
];
