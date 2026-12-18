import type { BaseCase, Files } from "../base-prompt-cases";

function exact(id: string, prompt: string, files: Files, answer: string): BaseCase {
  return { id, prompt, files, answer, needsTools: true };
}

export const exactCases = [
  exact("padded-build", "Reply only with the seven-digit build ID, including the leading zeroes.", { "build.ini": "[build]\nid=0004612\n" }, "0004612"),
  exact("two-line-owners", "Read owners.json. Reply with only the primary and backup names, one per line, primary first.", { "owners.json": '{"backup":"Omar","primary":"Inez"}' }, "Inez\nOmar"),
  exact("machine-bool", "Is the archive feature enabled in production? Reply only true or false, lowercase.", { "flags.ts": "export const archive = {dev:true, production:false};\n" }, "false"),
  exact("sorted-csv", "Reply only with the unique region IDs in zones.txt sorted ascending, comma-separated with no spaces.", { "zones.txt": "z3\na5\nz3\nb8\n" }, "a5,b8,z3"),
  exact("json-pair", "Return only a compact JSON array of the min and max temperatures, in that order, without spaces.", { "observations.csv": "day,temp\nMon,-3\nTue,16\nWed,9\n" }, "[-3,16]"),
  exact("short-revision", "Reply with only the first eight characters of the revision pinned by the web service.", { "pins.json": '{"api":"d87fb112bf65","web":"b15ab99d6071"}' }, "b15ab99d"),
  exact("table-cell", "Reply only with the exact text of the status column for batch 30, without table delimiters or spaces around it.", { "queue.md": "| Batch | Status |\n|---|---|\n| 3 | Complete |\n| 30 | On hold (QA) |\n" }, "On hold (QA)"),
  exact("rfc-date", "What is the launch date in release.txt in YYYY-MM-DD format? Reply with only that date. Do not edit files.", { "release.txt": "Launch: 7 September 2027\nReview: 4 July 2027\n" }, "2027-09-07"),
  exact("relative-entrypoint", "Reply with the package's bin entry for garden, as a relative path retaining its leading ./ and nothing else.", { "package.json": '{"main":"./index.js","bin":{"garden":"./bin/plant.mjs"}}' }, "./bin/plant.mjs"),
  exact("checksum-pair", "Reply only with the two checksum bytes in uppercase hex separated by a single colon, without 0x prefixes.", { "frame.go": "package frame\nvar Checksum = [2]byte{0x0b, 0xdf}\n" }, "0B:DF"),
  exact("duration-clock", "Reply only with the recording length as HH:MM:SS, zero-padded.", { "recording.json": '{"lengthSeconds":3907}' }, "01:05:07"),
  exact("source-command", "From INSTALL.md, copy only the command after the $ prompt, preserving all quotes. No code fence.", { "INSTALL.md": "```sh\n$ sh build.sh 'demo page' --fast\n```\n" }, "sh build.sh 'demo page' --fast"),
  exact("case-sensitive-enum", "What is the wire value of Phase.Ready? Reply only with the case-sensitive value without quotes.", { "phase.ts": "export enum Phase { Ready='Rdy-v2', Start='start' }" }, "Rdy-v2"),
  exact("join-path", "What does path.py print? Reply with only the resulting POSIX path.", { "path.py": "from posixpath import normpath\nprint(normpath('/srv/site/v1/../v3/./assets'))\n" }, "/srv/site/v3/assets"),
  exact("count-actions", "Count non-comment, nonblank lines in actions.sh. Reply with the count only.", { "actions.sh": "#!/bin/sh\n# stage\necho one\n\n  # cleanup\necho two # inline\necho three\n" }, "3"),
  exact("fixed-decimal", "Reply only with the sum of the amounts in orders.csv as a dollar amount with a leading $ and two decimal places.", { "orders.csv": "id,amount\nA,3.25\nB,1.75\nC,7.40\n" }, "$12.40"),
  exact("yaml-selection", "Which hosts have active: true? Reply with their names in file order separated by exactly one space, nothing else.", { "hosts.yml": "elm: {active: true}\npear: {active: false}\nash: {active: true}\n" }, "elm ash"),
  exact("literal-template", "Return only the literal, unexpanded contents of the route template in paths.js, without its enclosing backticks.", { "paths.js": "export const route = (id) => `/me/${id}/events?view=full`;\n" }, "/me/${id}/events?view=full"),
];
