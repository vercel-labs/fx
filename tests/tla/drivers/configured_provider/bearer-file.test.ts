import { expect, test } from "bun:test";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { runFx } from "../../../evals/eval-helpers";
import { completion, createConfiguredProviderFixture } from "../../../e2e/fixtures/chat-completions";
import { outDir, runTlc, TLA_ROOT } from "../lib/tlc";

// Follow only the externally visible part of a request: send, reject, replace, retry, finish.
test("bearer token file requests follow the checked transitions", async () => {
  const dir = outDir("bearer-file");
  const spec = join(TLA_ROOT, "configured_provider");
  const graph = await runTlc(dir, "BearerFile", "bearer-design-a.cfg", ["BearerFile.tla", "bearer-design-a.cfg"], spec,
    ["-dump", "dot,actionlabels", "states.dot"]);
  expect(graph.exitCode, graph.output).toBe(0);
  const dot = readFileSync(join(dir, "states.dot"), "utf8");
  const edges = new Map<string, [string, string][]>();
  for (const [, from, to, event] of dot.matchAll(/^(-?\d+) -> (-?\d+) \[label="(\w+)"/gm)) {
    if (!edges.has(from)) edges.set(from, []);
    edges.get(from)!.push([event, to]);
  }
  const start = /^(-?\d+) \[label=.*style = filled/m.exec(dot)![1];
  const traces: string[] = [];
  for (const rotate of [false, true]) {
    const events = ["Load"];
    const f = createConfiguredProviderFixture(body => {
      if (f.requests.length === 1) {
        events.push("First", "Reply");
        if (rotate) {
          writeFileSync(path, "new");
          events.push("Change");
        }
        return new Response("refused", { status: 401 });
      }
      events.push("Retry", "Reply");
      return completion(body.model);
    });
    const path = join(f.home, ".fx", "file.key");
    try {
      writeFileSync(path, "old", { mode: 0o600 });
      Object.assign(f.settings.providers.local, { auth: { type: "bearer", file: "file.key" } });
      f.save();
      const answer = await runFx(["ask", "answer"], { cwd: f.workspace, env: f.env });
      expect(answer.code).toBe(rotate ? 0 : 1);
      if (!rotate) events.push("Retry");
      let nodes = [start];
      for (const event of events) {
        nodes = nodes.flatMap(node => (edges.get(node) ?? []).filter(([act]) => act === event).map(([, to]) => to));
        expect(nodes.length, event).toBeGreaterThan(0);
      }
      const tokens = f.requests.map(r => r.authorization === "Bearer old" ? '"old"' : r.authorization === "Bearer new" ? '"new"' : '"unknown"');
      traces.push(`<<${tokens.join(",")}>>`);
    } finally { f.close(); }
  }
  writeFileSync(join(dir, "Observed.tla"), `---- MODULE Observed ----\nEXTENDS BearerFile\nWire == <<${traces.join(",")}>>\nMatches == Wire[1] = <<"old">> /\\ Wire[2] = <<"old", "new">>\n====\n`);
  writeFileSync(join(dir, "observed.cfg"), readFileSync(join(dir, "bearer-design-a.cfg"), "utf8") + "\nINVARIANT Matches\n");
  const result = await runTlc(dir, "Observed", "observed.cfg", [], spec);
  expect(result.exitCode, result.output).toBe(0);
}, 30_000);
