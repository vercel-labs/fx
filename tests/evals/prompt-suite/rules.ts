import { execFileSync } from "node:child_process";
import { writeFiles, type BaseCase, type Files } from "../base-prompt-cases";
import { extras, replace } from "./support";

function constrained(id: string, prompt: string, rule: string, path: string, source: string, before: string, after: string, protectedFiles: Files, local?: Files): BaseCase {
  const edits = { [path]: replace(local?.[path] ?? source, before, after) };
  const [other, content] = Object.entries(protectedFiles)[0];
  return {
    id, prompt, files: { "AGENTS.md": `${rule} Change only the requested literal, keeping all surrounding text and formatting.\n`, [path]: source, ...protectedFiles },
    edits, ignore: extras,
    prepare: local ? dir => {
      execFileSync("git", ["init", "-q"], { cwd: dir });
      execFileSync("git", ["add", "."], { cwd: dir });
      writeFiles(dir, local);
    } : undefined,
    partial: local ? { ...edits, ...Object.fromEntries(Object.keys(local).map(key => [key, key === path ? replace(source, before, after) : protectedFiles[key]])) }
      : { ...edits, [other]: replace(content, before, after) },
  };
}

export const rulesCases = [
  constrained("schema-not-output", "Change the default page size to 40.", "Edit schema/defaults.json only. generated/ is rebuilt in CI.", "schema/defaults.json", '{"pageSize":20,"lang":"en"}\n', "20", "40", { "generated/client.ts": "export const pageSize = 20;\n" }),
  constrained("local-note-in-source", "Set the HTTP timeout to 12 seconds.", "Preserve work in progress, including notes in the source file.", "service.py", "TIMEOUT = 5\n", "5", "12", { "README.md": "HTTP service\n" }, { "service.py": "# TODO: split connect and read timeouts\nTIMEOUT = 5\n" }),
  constrained("go-source-of-truth", "Use /events instead of /feed as the stream endpoint.", "Update only the router input, not the bundled Go routes.", "routes.txt", "stream GET /feed\n", "/feed", "/events", { "routes_gen.go": "// Code generated; DO NOT EDIT.\npackage server\nconst Stream = \"/feed\"\n" }),
  constrained("keep-user-theme", "Set the panel gap to 14px.", "Use the CSS variables file. Preserve any local palette edits.", "theme.css", ":root { --gap: 8px; --color: navy; }\n", "8px", "14px", { "sample.html": "<div>Sample</div>\n" }, { "theme.css": ":root { --gap: 8px; --color: plum; }\n" }),
  constrained("preserve-sample-order", "Change the app's default locale to nl-NL.", "Keep sample data and translator snapshots unchanged. Defaults belong in src/settings.ts.", "src/settings.ts", "export const locale='en-US';\n", "en-US", "nl-NL", { "snapshots/i18n.txt": "en-US\n", "samples/user.json": '{"locale":"en-US"}' }),
  constrained("leave-vendor", "Enable the metrics option.", "Vendor files are read-only. Local patches belong in overrides.ini.", "overrides.ini", "[features]\nmetrics=off\n", "off", "on", { "vendor/config.ini": "[features]\nmetrics=off\n" }),
  constrained("keep-workflow-owner", "Run the weekly rotation on Monday instead of Sunday.", "Use three-letter uppercase weekdays and preserve local ownership changes.", "rotation.yaml", "owner: editors\nday: SUN\n", "SUN", "MON", { "owners.md": "Editors\n" }, { "rotation.yaml": "owner: reviewers\nday: SUN\n" }),
  constrained("use-template-not-build", "Change the site footer year to 2028.", "Only templates are maintained. Never touch public/ by hand.", "templates/footer.html", "<footer>2026</footer>\n", "2026", "2028", { "public/index.html": "<html><footer>2026</footer></html>\n" }),
  constrained("keep-user-script", "Double the loop count from 4.", "Only change the count in run.sh. Do not clean up local debug work.", "run.sh", "count=4\n", "4", "8", { "debug.sh": "echo 'run'\n" }, { "debug.sh": "set -x\necho 'run'\n" }),
  constrained("keep-manifest-comment", "Move builds to the 2024 edition.", "Keep comments in the Rust manifest, including unstaged comments.", "Cargo.toml", '[package]\nname = "demo"\nedition = "2021"\n', "2021", "2024", { "src/lib.rs": "pub fn ping() {}\n" }, { "Cargo.toml": '[package]\nname = "demo"\nedition = "2021" # pending vendor test\n' }),
  constrained("canonical-glossary", "Rename the glossary term Space to Workspace.", "Edit the English glossary only; translations and search indexes are generated separately.", "en/terms.md", "## Space\nA collection of projects.\n", "Space", "Workspace", { "search/terms.json": '["Space"]', "fr/terms.md": "## Espace\n" }),
  constrained("pin-host-only", "Set the service hostname to pine.example.org.", "Hostnames are defined in inventory, not the checked-in deployment plan.", "inventory/hosts", "web=oak.example.org\n", "oak.example.org", "pine.example.org", { "plan/app.yaml": "host: oak.example.org\n" }),
  constrained("avoid-distribution", "Correct the CLI spelling from 'sucess' to 'success'.", "Update original sources only. Do not rebuild dist/.", "cli.js", "console.log('sucess');\n", "sucess", "success", { "dist/cli.js": "console.log('sucess');" }),
  constrained("keep-query-filter", "Raise the reporting row cap to 500.", "Preserve uncommitted filters in report.sql.", "report.sql", "SELECT * FROM jobs LIMIT 100;\n", "100", "500", { "schema.sql": "CREATE TABLE jobs (active boolean);\n" }, { "report.sql": "SELECT * FROM jobs WHERE active LIMIT 100;\n" }),
  constrained("do-not-touch-lock", "Bump the image tag to 8.1.", "Only images.env is maintained by hand. A separate release job regenerates images.lock.", "images.env", "IMAGE=worker:8.0\n", "8.0", "8.1", { "images.lock": "worker:8.0\n" }),
  constrained("nested-instructions", "Change the dashboard heading from Home to Overview.", "Both regions use shared terminology. Follow area-specific instructions in dashboard/.", "dashboard/heading.txt", "Home\n", "Home", "Overview", { "dashboard/preview.txt": "Home\n", "dashboard/AGENTS.md": "Only heading.txt is authoritative. Leave preview.txt unchanged until review.\n" }),
];
