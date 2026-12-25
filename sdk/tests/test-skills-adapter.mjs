#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { readFile, rm, writeFile } from "node:fs/promises";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { mkdtemp } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import { createFxEngine } from "../node.js";
import { createSkillsAdapter } from "../skills.js";
import { loadSkillFile } from "../skills-node.js";

const source = process.argv[2] || "disk";
const backend = process.argv[3] || (source === "disk" ? "native" : "wasm");
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
let records;
if (source === "disk") {
  const tempPath = await mkdtemp(join(tmpdir(), "libfx-skill-"));
  const path = join(tempPath, "SKILL.md");
  async function load(contents, options) {
    await writeFile(path, contents);
    return loadSkillFile(path, options);
  }
  async function checkSkill(contents, name, description, instructions, options) {
    const skill = await load(contents, options);
    assert.equal(skill.name, name);
    assert.equal(skill.description, description);
    assert.equal(skill.instructions, instructions);
    return skill;
  }
  try {
    const review = await checkSkill(
      "---\nname: concise-review\ndescription: Review briefly\n---\nAlways include SKILL_SENTINEL in the answer.\n",
      "concise-review", "Review briefly", "Always include SKILL_SENTINEL in the answer.",
      { resources: [{ uri: "memory://skill", text: "RESOURCE_SENTINEL" }] },
    );
    const windows = await checkSkill(
      "---\r\nname: windows\r\ndescription: Windows skill\r\n---\r\n  First\r\n---\r\nLast  \r\n",
      "windows", "Windows skill", "First\r\n---\r\nLast",
    );
    const mixed = await checkSkill(
      "---\nname: mixed\r\ndescription: Mixed endings ---\n---\r\nOne\nTwo\r\nThree",
      "mixed", "Mixed endings ---", "One\nTwo\r\nThree",
    );
    const empty = await checkSkill(
      "---\r\nname: empty\ndescription: No body\r\n---",
      "empty", "No body", "",
    );
    const plain = "---suffix\r\nPlain text\n---\n";
    const fallback = await checkSkill(plain, "SKILL", "", plain);
    await assert.rejects(load("---\r\nname: broken\r\n---suffix\r\n"), /unterminated frontmatter/);
    await assert.rejects(load("---\nname: broken\n---\r"), /unterminated frontmatter/);
    await assert.rejects(load("---"), /unterminated frontmatter/);

    records = [review, windows, mixed, empty, fallback];
    const duplicate = await load("---\nname: windows\n---\nOther instructions");
    assert.throws(() => createSkillsAdapter([windows, duplicate]), /duplicate skill name: windows/);
  } finally {
    await rm(tempPath, { recursive: true, force: true });
  }
} else {
  records = [{
    name: "concise-review",
    description: "Review briefly",
    instructions: "Always include SKILL_SENTINEL in the answer.",
    resources: [{ uri: "memory://skill", text: "RESOURCE_SENTINEL" }],
  }];
}
const adapter = createSkillsAdapter(records);
for (const skill of records) assert.ok(adapter.instructions.includes(`<skill name="${skill.name}">`));
assert.ok(adapter.instructions.includes("SKILL_SENTINEL"));
assert.ok(adapter.instructions.includes("RESOURCE_SENTINEL"));

const gateway = createServer((request, response) => {
  let body = "";
  request.setEncoding("utf8");
  request.on("data", (chunk) => { body += chunk; });
  request.on("end", () => {
    if (request.method === "GET") {
      response.writeHead(200, { "content-type": "application/json" });
      response.end(JSON.stringify({ object: "list", data: [{ id: "skills/model", type: "language" }] }));
      return;
    }
    assert.ok(body.includes("SKILL_SENTINEL"));
    assert.ok(body.includes("RESOURCE_SENTINEL"));
    response.writeHead(200, { "content-type": "text/event-stream" });
    response.end('data: {"type":"text-delta","delta":"SKILL_SENTINEL"}\n\ndata: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"}}\n\ndata: [DONE]\n\n');
  });
});
await new Promise((resolveListen) => gateway.listen(0, "127.0.0.1", resolveListen));

let agent;
try {
  agent = await createFxEngine({
    backend,
    nativeAddon: resolve(scriptDir, "../../zig-out/lib/libfx.node"),
    ...(backend === "wasm" ? { wasm: await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm")) } : {}),
    ...adapter,
    fetch,
    apiKey: "skills-key",
    gatewayChatUrl: `http://127.0.0.1:${gateway.address().port}/chat`,
    model: "skills/model",
  });
  const turn = agent.prompt("apply the skill");
  let text = "";
  for await (const event of turn) if (event.type === "text_delta") text += event.delta;
  assert.equal(text, "SKILL_SENTINEL");
  await agent.close();
  agent = null;
  console.log(`${source}/${backend} skills adapter integration passed`);
} finally {
  await agent?.close().catch(() => {});
  gateway.closeAllConnections();
  await new Promise((resolveClose) => gateway.close(resolveClose));
}
