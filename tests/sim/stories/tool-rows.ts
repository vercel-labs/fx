// Mixed tool-call batch paused behind a gated shell command: pending long-body
// calls show "Writing ..." while pending short calls stay hidden until they run.
import type { Fx } from "../fx";
import type { Check, Story } from "../run";

const FORBIDDEN = [
  "preparing",
  "Preparing",
  "Queued",
  "queued",
  "Waiting to",
  "Next:",
  "tool call",
  "Tool call",
  "toolbox",
  "Toolbox",
  "Writing an edit",
] as const;

const GATE_SCRIPT = [
  "#!/bin/sh",
  "printf started > gate.started",
  "i=0",
  'while [ ! -f gate.release ] && [ "$i" -lt 600 ]; do',
  "  sleep 0.05",
  "  i=$((i + 1))",
  "done",
  "",
].join("\n");

const EXPECTED_TREE = `
  turn
    step 1
      chat saved
      request sent
      model answered: tool-calls
      tool read_file
        permission: once
        tool starts
        tool ends
      tool read_file
        permission: once
        tool starts
        tool ends
      tool shell
        permission: once
        tool starts
        tool ends
      tool write_file
        permission: once
        tool starts
        tool ends
      tool edit_file
        permission: once
        tool starts
        tool ends
      tool read_file
        permission: once
        tool starts
        tool ends
    step 2
      chat saved
      request sent
      model answered: stop
    turn ends
`;

async function runMixedBatch(fx: Fx, check: Check, collapsed: boolean) {
  await fx.box.write("/data/ws/a.zig", "x\n");
  await fx.box.write("/data/ws/b.zig", "b\n");
  await fx.box.write("/data/ws/d.zig", "d\n");
  await fx.box.write("/data/ws/gate.sh", GATE_SCRIPT);
  await fx.box.run("chmod 755 /data/ws/gate.sh");

  fx.model.callsBatch([
    { tool: "read_file", input: { path: "a.zig" } },
    { tool: "read_file", input: { path: "b.zig" } },
    {
      tool: "shell",
      input: {
        action: "run",
        command: "sh gate.sh",
        tty: true,
        shell: { kind: "executable", path: "/bin/bash", clean_start: true },
      },
    },
    { tool: "write_file", input: { path: "out.txt", content: "ok\n" } },
    { tool: "edit_file", input: { path: "a.zig", old_string: "x", new_string: "y" } },
    { tool: "read_file", input: { path: "d.zig" } },
  ]);
  fx.model.says("ROWS_DONE");

  await fx.open();
  await fx.type("Run the mixed batch.");

  const gateStarted = await fx.box.waitFor("test -f /data/ws/gate.started", 60);
  check.way("gated shell command started", gateStarted);
  // Wait for the UI thread to reduce the gated shell's authoritative_started
  // and progress events and commit the frame before releasing gate.sh.
  const uiPaused = await fx.box.waitFor(
    'l=$(grep -nF "event=lifecycle_reduced kind=authoritative_started " /box/run/trace 2>/dev/null | sed -n 3p | cut -d: -f1); [ -n "$l" ] && p=$(tail -n +"$l" /box/run/trace | grep -nF "event=lifecycle_reduced kind=progress " | head -n 1 | cut -d: -f1); [ -n "$p" ] && tail -n +"$((l + p))" /box/run/trace | grep -qF "[frame_commit]"',
    60,
    true,
  );
  check.way("UI committed paused frame for gated shell", uiPaused);
  await fx.box.write("/data/ws/gate.release", "go\n");

  const finished = await fx.until("trace.prompt_finish", 1, 60);
  check.way("turn finished after releasing gate", finished);
  await fx.shows("ROWS_DONE", 30);
  await fx.look();

  const drawn = await fx.screens();
  const forbiddenHits = FORBIDDEN.filter((word) => drawn.some((screen) => screen.includes(word)));
  check.way(
    `no drawn screen contains forbidden words (${FORBIDDEN.join(", ")})${forbiddenHits.length ? `; saw: ${forbiddenHits.join(", ")}` : ""}`,
    forbiddenHits.length === 0,
  );

  check.tree(EXPECTED_TREE);

  const runningScreens = drawn.filter((screen) => screen.includes("Running sh gate.sh"));
  check.way("recorded at least one paused screen with Running sh gate.sh", runningScreens.length > 0);
  const pausedScreen = runningScreens[runningScreens.length - 1] ?? "";

  if (collapsed) {
    check.screens(drawn, ["Running sh gate.sh · 3 of 6", "ROWS_DONE"]);
    check.way(
      "paused collapsed screen shows Running sh gate.sh · 3 of 6 without '· preparing' or extra suffix",
      pausedScreen.includes("Running sh gate.sh · 3 of 6") &&
        !pausedScreen.includes("· preparing") &&
        !/Running sh gate\.sh · 3 of 6 · (?!still running)/.test(pausedScreen),
    );
  } else {
    check.screens(drawn, ["Running sh gate.sh", "Writing out.txt", "Writing edit for a.zig", "ROWS_DONE"]);
    check.way("paused full screen omits step progress suffix", !pausedScreen.includes("· 3 of 6"));
    check.way(
      "paused full screen shows Writing out.txt and Writing edit for a.zig",
      pausedScreen.includes("Writing out.txt") && pausedScreen.includes("Writing edit for a.zig"),
    );
    check.way(
      "paused full screen hides pending read d.zig",
      !pausedScreen.includes("d.zig"),
    );
  }

  const outTxt = (await fx.box.run("cat /data/ws/out.txt")).out;
  const aZig = (await fx.box.run("cat /data/ws/a.zig")).out;
  check.result("out.txt contains ok", outTxt === "ok\n");
  check.result("a.zig was edited to y", aZig === "y\n");
  check.result("model received tool results and finished in 2 requests", fx.count("model.request") === 2);
}

export default [
  {
    name: "ROWS-1: mixed batch behind gated shell hides pending short read and shows Writing rows in full view",
    setup: { mode: "full-access", settings: { collapse_tool_calls: false } },
    run: (fx, check) => runMixedBatch(fx, check, false),
  },
  {
    name: "ROWS-2: mixed batch behind gated shell shows step progress in collapsed view",
    setup: { mode: "full-access", settings: { collapse_tool_calls: true } },
    run: (fx, check) => runMixedBatch(fx, check, true),
  },
  {
    name: "ROWS-3: four pending subagents show count suffix in collapsed view",
    setup: { mode: "full-access", settings: { collapse_tool_calls: true } },
    async run(fx, check) {
      const agents = ["scout", "audit", "trace", "security"] as const;
      fx.model.callsBatch(
        agents.map((agent) => ({
          tool: "subagent",
          input: { action: "message", agent, message: `Check ${agent}`, report: "never" },
        })),
        { hold: true },
      );
      for (const _ of agents) fx.model.subagentSays("CHILD_OK");
      fx.model.says("ROWS3_DONE");

      await fx.open();
      await fx.type("Fan out to four.");

      const uiPending = await fx.box.waitFor(
        'l=$(grep -nF "event=lifecycle_reduced kind=provisional " /box/run/trace 2>/dev/null | sed -n 4p | cut -d: -f1); [ -n "$l" ] && tail -n +"$l" /box/run/trace | grep -qF "[frame_commit]"',
        30,
      );
      check.way("UI committed pending frame for all four subagents", uiPending);
      check.way("collapsed pending screen shows Writing task for security", await fx.shows("Writing task for security", 15));
      await fx.model.releaseStream();

      check.way("main and all four subagents finished", await fx.until("trace.prompt_finish", 5, 60));
      await fx.shows("ROWS3_DONE", 30);
      await fx.look();

      const drawn = await fx.screens();
      const forbiddenHits = FORBIDDEN.filter((word) => drawn.some((screen) => screen.includes(word)));
      check.way(
        `no drawn screen contains forbidden words${forbiddenHits.length ? `; saw: ${forbiddenHits.join(", ")}` : ""}`,
        forbiddenHits.length === 0,
      );
      const pendingScreens = drawn.filter((screen) => screen.includes("Writing task for security"));
      check.way("recorded at least one pending screen for security", pendingScreens.length > 0);
      check.way(
        "pending collapsed screen shows Writing task for security · 4 subagents",
        pendingScreens.some((screen) => screen.includes("Writing task for security · 4 subagents")),
      );
      check.result("main finished in 2 requests", fx.count("model.request", { chat: "main" }) === 2);
      check.result("all 4 subagents sent 1 request", fx.count("model.request", { chat: "subagent" }) === 4);
    },
  },
] satisfies Story[];
