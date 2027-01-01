// A chat keeps every tool result, and each request sends them all again. So
// large command output must stay small in the chat, not only in one request.
import { parseShellResult } from "../../e2e/tool-result-json";
import type { Story } from "../run";

const OUTPUTS = 6;
const LINES = 800; // of 50 bytes: 40,000 bytes for each output
// 4 KiB for each result, and 1 KiB for its call and for JSON.
const LIMIT = OUTPUTS * 5 * 1024;

type Request = { prompt?: Array<{ role?: string; content?: Array<Record<string, any>> | string }> };

export default [
  {
    name: "SHELLBIG-1: six large command outputs stay small in every request, and each is saved whole",
    setup: { saveRequests: true },
    async run(fx, check) {
      for (let n = 1; n <= OUTPUTS; n += 1) {
        await fx.box.run(`awk 'BEGIN { for (i = 1; i <= ${LINES}; i++) printf "log${n}-%05d %s\\n", i, "${"x".repeat(38)}" }' > /data/ws/log${n}.txt`);
        fx.model.runs(`cat log${n}.txt`);
      }
      fx.model.says("LOGS READ");
      fx.model.says("SECOND DONE");
      await fx.open();
      await fx.type("Read the logs.");
      await fx.until("trace.prompt_finish", 1, 60);
      await fx.shows("LOGS READ", 15);
      await fx.type("Anything else?");
      await fx.until("trace.prompt_finish", 2, 60);
      await fx.shows("SECOND DONE", 15);
      await fx.look();

      const bodies: string[] = [];
      for (let n = 1; n <= OUTPUTS + 2; n += 1) bodies.push(await fx.box.read(`/box/run/req-${n}.json`));
      const sizes = bodies.map((body) => Buffer.byteLength(body));
      const grew = sizes.at(-1)! - sizes[0]!;
      const total = sizes.reduce((a, b) => a + b, 0);
      check.result(`the chat grew by ${grew} bytes in ${bodies.length} requests, at most ${LIMIT}`, grew <= LIMIT);
      check.cost("bytes of all requests", total, 2);

      const results = ((JSON.parse(bodies.at(-1)!) as Request).prompt ?? [])
        .flatMap((m) => (Array.isArray(m.content) ? m.content : []))
        .filter((part) => part.type === "tool-result")
        .map((part) => parseShellResult(part.output));
      check.result(`the last request has all ${OUTPUTS} results, each with its first and last line`,
        results.length === OUTPUTS && results.every((r, i) => r.output_delta.startsWith(`log${i + 1}-00001 `) && r.output_delta.includes(`\nlog${i + 1}-00800 `)));
      check.way("each result says how many bytes there are, and names a handle",
        results.every((r) => r.notice?.startsWith(`${LINES * 50} bytes of output: `) && r.output_truncated === true && r.full_output_handle !== undefined));
      let saved = 0;
      for (const [i, r] of results.entries()) {
        const digits = /-([0-9a-f]{16})[0-9a-f]*(?:\.bin)?$/.exec(r.full_output_handle ?? "")?.[1] ?? "none";
        const lines = (await fx.box.run(`cat $(find /data/fx/sessions -path "*/blobs/${digits}*") < /dev/null | grep -a -c "log${i + 1}-"`)).out.trim();
        if (lines === String(LINES)) saved += 1;
      }
      check.result(`${saved} of ${OUTPUTS} outputs are saved whole behind their handle`, saved === OUTPUTS);

      const step = (n: number) => `
          step ${n}
            chat saved
            request sent
            model answered: tool-calls
            tool shell
              permission: once
              tool starts
              tool ends`;
      check.tree(`
        turn${Array.from({ length: OUTPUTS }, (_, i) => step(i + 1)).join("")}
          step ${OUTPUTS + 1}
            chat saved
            request sent
            model answered: stop
          turn ends
        turn
          step 1
            chat saved
            request sent
            model answered: stop
          turn ends
      `);
      const screens = await fx.screens();
      check.screens(screens, ["Working", "LOGS READ", "SECOND DONE"]);
      check.result("no screen shows the note for the model", !screens.some((s) => s.includes("bytes of output: only")));
    },
  },
] satisfies Story[];
