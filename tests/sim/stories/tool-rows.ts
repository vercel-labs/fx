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
    check.screens(drawn, ["Running sh gate.sh", "ROWS_DONE"]);
    check.way(
      "paused collapsed screen shows Running sh gate.sh without '· preparing' or extra suffix",
      pausedScreen.includes("Running sh gate.sh") &&
        !pausedScreen.includes("· preparing") &&
        !/Running sh gate\.sh · (?!still running)/.test(pausedScreen),
    );
  } else {
    check.screens(drawn, ["Running sh gate.sh", "Writing out.txt", "Writing edit for a.zig", "ROWS_DONE"]);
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
    name: "ROWS-2: mixed batch behind gated shell shows clean Running row in collapsed view",
    setup: { mode: "full-access", settings: { collapse_tool_calls: true } },
    run: (fx, check) => runMixedBatch(fx, check, true),
  },
] satisfies Story[];
