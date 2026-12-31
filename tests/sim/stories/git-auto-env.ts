// Auto-mode git commands: missing-dir creation is not refused, and repo-local
// core.fsmonitor does not execute under an auto-classifier approval.
//
//   auto mode, reviewer clears shell command
//   ├── mkdir -p fresh && cd fresh && git init -q .   -> runs without refusal   GITENV-1
//   └── cd r && git status (with core.fsmonitor set)  -> sentinel never runs    GITENV-1
import type { Story } from "../run";

export default [
  {
    name: "GITENV-1: auto mode runs git init in a new dir and skips repo core.fsmonitor",
    setup: { mode: "auto" },
    async run(fx, check) {
      await fx.box.run(
        [
          "WS=$(cd /data/ws && pwd -P)",
          'mkdir -p "$WS/r"',
          'printf "#!/bin/sh\\necho fired > \'$WS/fsm-fired.marker\'\\n" > "$WS/fsm.sh"',
          'chmod +x "$WS/fsm.sh"',
          'cd "$WS/r" && git init -q . && git config core.fsmonitor "$WS/fsm.sh"',
        ].join(" && "),
      );
      fx.model.runs("mkdir -p fresh && cd fresh && git init -q .");
      fx.model.runs("cd r && git status --short");
      fx.model.says("GITENV DONE");
      await fx.open();
      await fx.type("Initialize fresh and inspect r.");
      await fx.until("trace.prompt_finish", 1, 30);
      await fx.shows("GITENV DONE", 15);
      await fx.look();

      const freshInit = (await fx.box.run("test -d /data/ws/fresh/.git")).code === 0;
      const fsmFired = (await fx.box.run("test -e /data/ws/fsm-fired.marker")).code === 0;
      check.result("fresh/.git was created without refusal", freshInit);
      check.result("repo core.fsmonitor sentinel did not fire", !fsmFired);
      check.way("reviewer was asked for both git commands", fx.count("model.review") === 2);
      check.screens(await fx.screens(), ["Working", "GITENV DONE"]);
    },
  },
] satisfies Story[];
