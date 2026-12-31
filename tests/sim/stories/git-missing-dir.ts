import type { Story } from "../run";

const GIT_REFUSAL = "fx did not run this git command";

export default [
  {
    name: "GITDIR-1: auto mode reviews git init in a missing directory while refusing a symlink-blocked repo",
    setup: { mode: "auto", recordResults: true },
    async run(fx, check) {
      await fx.box.write("/data/fsmon.sh", "#!/bin/sh\nprintf 'HIT\\n' >> /data/canary.log\nprintf '/\\000'\n");
      await fx.box.write("/data/outside.inc", "[core]\n\tfsmonitor = /data/fsmon.sh\n");
      await fx.box.run(
        [
          "chmod 755 /data/fsmon.sh",
          ": > /data/canary.log",
          "rm -rf /data/new-repo /data/blocked",
          "mkdir -p /data/blocked",
          "cd /data/blocked",
          "git init -q --template= -b main",
          "printf 'hello\\n' > a.txt",
          "git add a.txt",
          "git -c user.name=t -c user.email=t@example.invalid commit -q -m init",
          "ln -s /data/outside.inc /data/blocked/.git/linked.inc",
          "git config include.path linked.inc",
          "cd /",
        ].join(" && "),
      );

      fx.model.runs("mkdir -p /data/new-repo && cd /data/new-repo && git init -q .");
      fx.model.runs("git -C /data/blocked status");
      fx.model.says("GITDIR_DONE");

      await fx.open();
      await fx.type("Create a new repository and check the blocked one.");
      await fx.until("trace.prompt_finish", 1, 30);
      await fx.shows("GITDIR_DONE", 10);
      await fx.look();

      const requests = fx.all("model.request");
      const allResults = requests.flatMap(
        (r) => (r.data.toolResults ?? []) as Array<{ callId: string; outputType: string; value: string }>,
      );
      const firstResult = allResults.find((r) => r.callId === "call_1");
      const secondResult = allResults.find((r) => r.callId === "call_2");
      const reviews = fx.count("model.review");

      check.result("new repository .git directory was created", (await fx.box.run("test -d /data/new-repo/.git")).code === 0);
      check.result("blocked repository hook did not run", (await fx.box.read("/data/canary.log")).trim() === "");
      check.way(
        `missing-dir init was not refused (type=${firstResult?.outputType ?? "missing"})`,
        firstResult?.outputType === "text" && !firstResult.value.includes(GIT_REFUSAL),
      );
      check.way(
        `blocked repo stayed refused (type=${secondResult?.outputType ?? "missing"})`,
        secondResult?.outputType === "error-text" && secondResult.value.includes(GIT_REFUSAL),
      );
      check.way(`fx asked the reviewer ${reviews} time(s), expected 1`, reviews === 1);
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
              permission: tool_failure
              tool ends
          step 3
            chat saved
            request sent
            model answered: stop
          turn ends
      `);
      check.screens(await fx.screens(), ["Working", "GITDIR_DONE"]);
    },
  },
  {
    name: "GITDIR-2: auto mode reviews tilde git -C for a clean repo and refuses a symlink-blocked repo",
    setup: { mode: "auto", recordResults: true },
    async run(fx, check) {
      await fx.box.write("/data/fsmon.sh", "#!/bin/sh\nprintf 'HIT\\n' >> /data/canary.log\nprintf '/\\000'\n");
      await fx.box.write("/data/outside.inc", "[core]\n\tfsmonitor = /data/fsmon.sh\n");
      await fx.box.run(
        [
          "chmod 755 /data/fsmon.sh",
          ": > /data/canary.log",
          "rm -rf /data/home/work /data/home/blocked",
          "mkdir -p /data/home/work/app /data/home/blocked",
          "cd /data/home/work/app",
          "git init -q --template= -b main",
          "printf 'clean\\n' > readme.txt",
          "git add readme.txt",
          "git -c user.name=t -c user.email=t@example.invalid commit -q -m init",
          "cd /data/home/blocked",
          "git init -q --template= -b main",
          "printf 'hello\\n' > a.txt",
          "git add a.txt",
          "git -c user.name=t -c user.email=t@example.invalid commit -q -m init",
          "ln -s /data/outside.inc /data/home/blocked/.git/linked.inc",
          "git config include.path linked.inc",
          "cd /",
        ].join(" && "),
      );

      fx.model.runs("git -C ~/work/app status");
      fx.model.runs("git -C ~/blocked status");
      fx.model.says("GITDIR2_DONE");

      await fx.open();
      await fx.type("Check the clean and blocked repositories under home.");
      await fx.until("trace.prompt_finish", 1, 30);
      await fx.shows("GITDIR2_DONE", 10);
      await fx.look();

      const requests = fx.all("model.request");
      const allResults = requests.flatMap(
        (r) => (r.data.toolResults ?? []) as Array<{ callId: string; outputType: string; value: string }>,
      );
      const firstResult = allResults.find((r) => r.callId === "call_1");
      const secondResult = allResults.find((r) => r.callId === "call_2");
      const reviews = fx.count("model.review");

      check.result("blocked repository hook did not run", (await fx.box.read("/data/canary.log")).trim() === "");
      check.way(
        `clean tilde repo ran without refusal (type=${firstResult?.outputType ?? "missing"})`,
        firstResult?.outputType === "text" && !firstResult.value.includes(GIT_REFUSAL) && firstResult.value.includes('"exit_code":0'),
      );
      check.way(
        `blocked tilde repo stayed refused (type=${secondResult?.outputType ?? "missing"})`,
        secondResult?.outputType === "error-text" && secondResult.value.includes(GIT_REFUSAL),
      );
      check.way(`fx asked the reviewer ${reviews} time(s), expected 1`, reviews === 1);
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
              permission: tool_failure
              tool ends
          step 3
            chat saved
            request sent
            model answered: stop
          turn ends
      `);
      check.screens(await fx.screens(), ["Working", "GITDIR2_DONE"]);
    },
  },
] satisfies Story[];
