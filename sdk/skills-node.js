import { readFile } from "node:fs/promises";
import { basename } from "node:path";

function parseFrontmatter(source) {
  const opening = /^---(?:\r?\n|$)/.exec(source);
  if (!opening) return { metadata: {}, body: source };
  const closing = /\n---(?:\r?\n|$)/.exec(source);
  if (!closing) throw new Error("SKILL.md has unterminated frontmatter");
  const metadata = {};
  for (const line of source.slice(opening[0].length, closing.index).split("\n")) {
    const separator = line.indexOf(":");
    if (separator < 0) continue;
    metadata[line.slice(0, separator).trim()] = line.slice(separator + 1).trim();
  }
  return { metadata, body: source.slice(closing.index + closing[0].length).trim() };
}

export async function loadSkillFile(path, options = {}) {
  const source = await (options.readFile ?? readFile)(path, "utf8");
  const { metadata, body } = parseFrontmatter(source);
  return {
    name: metadata.name || basename(path).replace(/\.md$/i, ""),
    description: metadata.description || "",
    instructions: body,
    resources: options.resources ?? [],
    tools: options.tools ?? [],
  };
}

export { createSkillsAdapter } from "./skills.js";
