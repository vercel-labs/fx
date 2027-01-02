// Large direct read-only git diff in auto mode (clean profile) completes without
// review, saves the full output, and keeps repo-local diff.external disabled.
import { parseShellResult } from "../../e2e/tool-result-json";
import type { Story } from "../run";

export default [
  {
    name: "GITBIG-1: auto mode clean profile runs a 200 KB git diff without review and keeps diff.external off",
    setup: { mode: "auto", saveRequests: true },
    async run(fx, check) {
      await fx.box.run(
        [
          "WS=$(cd /data/ws && pwd -P)",
          'printf "#!/bin/sh\\necho fired > \'$WS/ext-fired.marker\'\\n" > "$WS/ext.sh"',
          'chmod +x "$WS/ext.sh"',
          'cd "$WS" && printf "seed\\n" > f.txt && git add f.txt && git -c user.name=t -c user.email=t@example.invalid commit -qm init',
          'cd "$WS" && git config diff.external "$WS/ext.sh"',
          'awk \'BEGIN { print "START_200"; for (i = 0; i < 3400; i++) printf "row-%05d-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\\n", i; print "END_200" }\' > "$WS/f.txt"',
        ].join(" && "),
      );
      fx.model.calls("shell", { request: { action: "run", command: "git diff", profile: "clean" } });
      fx.model.says("GITBIG DONE");
      await fx.open();
      await fx.type("Show git diff.");
      await fx.until("trace.prompt_finish", 1, 30);
      await fx.shows("GITBIG DONE", 15);
      await fx.look();

      const req = JSON.parse(await fx.box.read("/box/run/req-2.json")) as { prompt?: Array<{ content?: Array<Record<string, any>> }> };
      const part = (req.prompt ?? []).flatMap((m) => m.content ?? []).find((p) => p.type === "tool-result");
      const raw = typeof part?.output?.value === "string" ? part.output.value : JSON.stringify(part ?? {});
      const snap = parseShellResult(raw) as { state?: string; exit_code?: number; output_truncated?: boolean; full_output_handle?: string };
      const fired = (await fx.box.run("test -e /data/ws/ext-fired.marker")).code === 0;
      const hash = /([a-f0-9]{64})\.bin$/.exec(snap.full_output_handle ?? "")?.[1] ?? "";
      const blobCheck = hash
        ? (await fx.box.run(`find /data/fx/sessions -path "*/blobs/${hash}" -exec grep -qa "END_200" {} \\; -print`)).out.trim().length > 0
        : false;
      check.result(`git diff completed with exit 0 (got ${snap.state}/${String(snap.exit_code)})`, snap.state === "completed" && snap.exit_code === 0);
      check.result("full output handle was saved with END_200", snap.output_truncated === true && blobCheck);
      check.result("repo diff.external did not fire", !fired);
      check.way(`0 reviews (got ${fx.count("model.review")})`, fx.count("model.review") === 0);
      check.screens(await fx.screens(), ["Working", "GITBIG DONE"]);
    },
  },
] satisfies Story[];
