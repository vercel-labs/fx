// Normal-screen TTY output stays intact instead of being truncated to a 24x80
// viewport or wiped by a single CSI 2J clear.
import { tryParseShellResult } from "../../e2e/tool-result-json";
import type { Story } from "../run";

type ShellJson = {
  state?: string;
  output_delta?: string;
  output_truncated?: boolean;
};

function buildClearBody(totalBytes: number): string {
  const head = "CLEAR_HEAD\n";
  const tail = "CLEAR_TAIL";
  const parts: string[] = [head];
  let len = head.length;
  let row = 1;
  while (len + tail.length < totalBytes) {
    const chunk = `row-${String(row).padStart(3, "0")}-abcdefghijklmnopqrstuvwxyz\n`;
    const rem = totalBytes - len - tail.length;
    parts.push(chunk.length <= rem ? chunk : "x".repeat(rem));
    len += Math.min(chunk.length, rem);
    row += 1;
  }
  parts.push(tail);
  return parts.join("");
}

function collectToolResults(node: unknown, out: Array<{ id: string; output: string }>): void {
  if (Array.isArray(node)) {
    for (const item of node) collectToolResults(item, out);
    return;
  }
  if (!node || typeof node !== "object") return;
  const obj = node as Record<string, unknown>;
  const id = typeof obj.tool_call_id === "string" ? obj.tool_call_id : typeof obj.toolCallId === "string" ? obj.toolCallId : null;
  if (id && "output" in obj) {
    const raw = obj.output;
    const text =
      typeof raw === "string"
        ? raw
        : raw && typeof raw === "object" && typeof (raw as Record<string, unknown>).value === "string"
          ? String((raw as Record<string, unknown>).value)
          : raw && typeof raw === "object" && typeof (raw as Record<string, unknown>).text === "string"
            ? String((raw as Record<string, unknown>).text)
            : JSON.stringify(raw);
    out.push({ id, output: text });
    return;
  }
  for (const val of Object.values(obj)) collectToolResults(val, out);
}

function parseShellJson(text: string): ShellJson {
  const plain = tryParseShellResult(text);
  if (plain) return plain;
  const start = text.indexOf("{");
  const end = text.lastIndexOf("}");
  if (start < 0 || end < start) return {};
  return JSON.parse(text.slice(start, end + 1)) as ShellJson;
}

export default [
  {
    name: "TTY-1: colored tty output and a single screen clear stay intact",
    setup: { mode: "full-access" },
    async run(fx, check) {
      const colored200 = Array.from(
        { length: 200 },
        (_, i) => `\x1b[32mline-${String(i + 1).padStart(3, "0")}\x1b[0m\n`,
      ).join("");
      const clearBody = buildClearBody(4_553);
      await fx.box.write("/data/ws/colored-200.txt", colored200);
      await fx.box.write("/data/ws/clear-4553.txt", `${clearBody}\x1b[2J\x1b[H`);

      fx.model.calls("shell", {
        request: { action: "run", tty: true, profile: "clean", command: "cat colored-200.txt", yield_time_ms: 5_000 },
      });
      fx.model.calls("shell", {
        request: { action: "run", tty: true, profile: "clean", command: "cat clear-4553.txt", yield_time_ms: 5_000 },
      });
      fx.model.says("ALL DONE");

      await fx.open();
      await fx.type("Run both tty checks.");
      await fx.until("trace.prompt_finish", 1, 60);
      await fx.shows("ALL DONE", 15);
      await fx.box.waitFor("grep -q action=EndTurn /box/run/trace", 30);
      await fx.look();

      const reqs = fx.all("model.request");
      const delta200 = reqs.length >= 2 ? Number(reqs[1]!.data.bytes) - Number(reqs[0]!.data.bytes) : 0;
      const deltaClear = reqs.length >= 3 ? Number(reqs[2]!.data.bytes) - Number(reqs[1]!.data.bytes) : 0;
      check.way(
        `the model got 3 requests with +${delta200} B (200 lines) and +${deltaClear} B (4,553 B + CSI 2J)`,
        reqs.length === 3 && delta200 >= 1_800 && deltaClear >= 4_553,
      );

      const lastRes = await fx.box.run(
        "cd /data/ws && HOME=/data/home FX_HOME=/data/fx FX_SOUND=0 FX_AUTO_UPGRADE=0 /fx/fx session last --json",
      );
      const sid = lastRes.code === 0 ? String((JSON.parse(lastRes.out) as { id?: string }).id ?? "") : "";
      const detailRes = sid
        ? await fx.box.run(
            `cd /data/ws && HOME=/data/home FX_HOME=/data/fx FX_SOUND=0 FX_AUTO_UPGRADE=0 /fx/fx session --id '${sid}' --json`,
          )
        : { out: "{}", code: 1 };
      const detail = detailRes.code === 0 ? JSON.parse(detailRes.out) : {};
      const results: Array<{ id: string; output: string }> = [];
      collectToolResults(detail, results);
      const first = parseShellJson(results[0]?.output ?? "");
      const second = parseShellJson(results[1]?.output ?? "");

      const out200 = first.output_delta ?? "";
      const all200 =
        !out200.includes("\x1b") &&
        Array.from({ length: 200 }, (_, i) => `line-${String(i + 1).padStart(3, "0")}`).every((l) => out200.includes(l));
      check.result(
        `200 colored lines kept (n=${results.length}, len=${out200.length}, trunc=${String(first.output_truncated)})`,
        all200 && !first.output_truncated,
      );

      const outClear = second.output_delta ?? "";
      const keptClear = !outClear.includes("\x1b") && outClear.replace(/\n+$/, "") === clearBody;
      check.result(
        `4,553 B before CSI 2J kept (len=${outClear.length}, trunc=${String(second.output_truncated)})`,
        keptClear && !second.output_truncated,
      );

      const trace = await fx.box.read("/box/run/trace");
      const cleanEvents = [...trace.matchAll(/\[shell\] event=tty_observe_project_v1 [^\n]*mode=clean[^\n]*trunc=false/g)];
      check.way(`trace logged ${cleanEvents.length} clean non-truncated tty projections (expected 2)`, cleanEvents.length === 2);

      check.tree(`
        turn
          step 1
            chat saved
            request sent
            model answered: tool-calls
            tool shell
              permission: once
              tool starts
              tool ends
          step 2
            chat saved
            request sent
            model answered: tool-calls
            tool shell
              permission: once
              tool starts
              tool ends
          step 3
            chat saved
            request sent
            model answered: stop
          turn ends
      `);
      check.screens(await fx.screens(), ["Working", "ALL DONE"]);
    },
  },
] satisfies Story[];
