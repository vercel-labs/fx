// Apply-phase file mutation failures: the model receives the exact error name
// and the terminal shows plain words without internal error names.
import type { Story } from "../run";

export default [
  {
    name: "FM-1: edit_file on a read-only file shows access was denied in TUI and AccessDenied to the model",
    setup: { mode: "full-access" },
    async run(fx, check) {
      await fx.box.run("printf 'hi' > /data/ws/note.txt && chmod 444 /data/ws/note.txt");
      fx.model.calls("edit_file", { path: "note.txt", old_string: "hi", new_string: "bye" });
      fx.model.says("DONE");
      await fx.open();
      await fx.type("Update note.txt.");
      await fx.until("trace.prompt_finish", 1, 30);
      await fx.shows("DONE", 10);
      await fx.look();

      const contents = await fx.box.read("/data/ws/note.txt");
      check.result("read-only file still contains hi", contents === "hi");

      const secondRequest = fx.all("model.request")[1];
      const toolResults = JSON.stringify(secondRequest?.data.toolResults ?? []);
      check.result(
        "second model request carries exact AccessDenied failure",
        toolResults.includes("file mutation failed before commit: AccessDenied"),
      );

      const drawn = await fx.screens();
      check.screens(drawn, ["access was denied", "DONE"]);
      check.result(
        "no screen shows raw AccessDenied",
        drawn.every((screen) => !screen.includes("AccessDenied")),
      );

      const trace = await fx.box.read("/box/run/trace");
      check.way(
        "trace records typed apply rejection with AccessDenied",
        trace.includes("reason=io_failure err=AccessDenied"),
      );
      check.tree(`
        turn
          step 1
            chat saved
            request sent
            model answered: tool-calls
            tool edit_file
              permission: once
              tool starts
              tool ends
          step 2
            chat saved
            request sent
            model answered: stop
          turn ends
      `);
    },
  },
  {
    name: "FM-2: write_file to a sibling relative path in full-access mode writes ../sibling.txt",
    setup: { mode: "full-access" },
    async run(fx, check) {
      fx.model.calls("write_file", { path: "../sibling.txt", content: "hello sibling\n" });
      fx.model.says("DONE");
      await fx.open();
      await fx.type("Write ../sibling.txt.");
      await fx.until("trace.prompt_finish", 1, 30);
      await fx.shows("DONE", 10);
      await fx.look();

      const exists = (await fx.box.run("test -f /data/sibling.txt")).code === 0;
      check.result("/data/sibling.txt exists", exists);
      const contents = exists ? await fx.box.read("/data/sibling.txt") : "";
      check.result("/data/sibling.txt contains hello sibling", contents === "hello sibling\n");

      const secondRequest = fx.all("model.request")[1];
      const toolResults = JSON.stringify(secondRequest?.data.toolResults ?? []);
      check.result(
        "tool result reports sibling.txt without target mismatch",
        toolResults.includes("sibling.txt") && !toolResults.includes("no longer matches"),
      );

      const drawn = await fx.screens();
      check.screens(drawn, ["DONE"]);
      check.result(
        "no screen shows target mismatch",
        drawn.every((screen) => !screen.includes("no longer matches")),
      );

      const trace = await fx.box.read("/box/run/trace");
      check.way(
        "trace records committed file result",
        trace.includes("result_kind=committed_file"),
      );
      check.tree(`
        turn
          step 1
            chat saved
            request sent
            model answered: tool-calls
            tool write_file
              permission: once
              tool starts
              tool ends
          step 2
            chat saved
            request sent
            model answered: stop
          turn ends
      `);
    },
  },
] satisfies Story[];
