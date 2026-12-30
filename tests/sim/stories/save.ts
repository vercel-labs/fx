import type { Story } from "../run";

const story = (id: string, what: string, happens: (fx: Parameters<Story["run"]>[0]) => Promise<void>): Story => ({
  name: `${id}: ${what} loses no message`,
  async run(fx, check) {
    fx.model.says("FIRST ANSWER");
    fx.model.says("SECOND ANSWER");
    await fx.open();
    await fx.type("remember the blue door");
    await fx.shows("FIRST ANSWER");
    // fx can show the end of an answer a moment before it saves it.
    check.way("fx saved the turn", await fx.box.waitFor("grep -q action=EndTurn /box/run/trace", 30));
    await fx.look();
    check.way("the model got one request", fx.count("model.request") === 1);

    await happens(fx);
    await fx.cutPower();
    await fx.open("-c");
    const back = await fx.shows("remember the blue door", 30);
    check.result("after a restart, fx shows my message", back);
    check.result("after a restart, fx shows the answer", await fx.shows("FIRST ANSWER", 10));
  },
});

const rewriteCommittedToolRunning = [
  'const fs = require("node:fs"), root = "/data/fx/sessions/v2", t = new Uint32Array(256);',
  "for (let n = 0; n < 256; n++) { let c = n; for (let k = 0; k < 8; k++) c = c & 1 ? 0x82f63b78 ^ (c >>> 1) : c >>> 1; t[n] = c >>> 0; }",
  "const crc = (b) => { let c = 0xffffffff; for (const x of b) c = t[(c ^ x) & 0xff] ^ (c >>> 8); return (c ^ 0xffffffff) >>> 0; };",
  'const ids = fs.readdirSync(root).filter((d) => !d.startsWith(".") && !d.startsWith("index"));',
  'if (ids.length !== 1) throw new Error("expected 1 session, got " + ids.length);',
  'const p = root + "/" + ids[0] + "/log.jsonl";',
  'const rows = fs.readFileSync(p, "utf8").trimEnd().split("\\n").map((l) => JSON.parse(l)).filter((r) => r.kind !== "snapshot");',
  'const committed = new Set(rows.filter((r) => r.kind === "turn_committed").map((r) => r.turn));',
  "let hits = 0;",
  'const out = rows.map((r, i) => { delete r.crc; r.seq = i + 1; if (r.kind === "item" && r.type === "tool_running" && committed.has(r.turn)) { delete r.blobs; r.data = { bad: 1 }; hits++; } const h = JSON.stringify(r).slice(0, -1); return h + ",\\"crc\\":\\"" + crc(Buffer.from(h)).toString(16).padStart(8, "0") + "\\"}\\n"; }).join("");',
  'if (hits < 1) throw new Error("no committed tool_running row");',
  "fs.writeFileSync(p, out);",
  'console.log(ids[0] + " " + hits);',
].join(" ");

export default [
  story("SAVE-1", "a power cut right after the turn", async () => {}),
  story("SAVE-2", "a disk that is pulled out", async (fx) => {
    await fx.box.unplugDisk();
    await fx.type("are you still there");
    await fx.shows("SECOND ANSWER|rror|failed|could not", 60);
  }),
  {
    name: "SAVE-3: resuming a committed turn skips its tool_running row",
    async run(fx, check) {
      fx.model.runs("echo hi");
      fx.model.says("DONE");
      await fx.open();
      await fx.type("run echo hi");
      await fx.until("trace.prompt_finish", 1, 30);
      await fx.shows("DONE", 10);
      check.way("fx saved the committed turn", await fx.box.waitFor("grep -q action=EndTurn /box/run/trace", 30));

      await fx.type("/exit");
      check.way("fx exited cleanly before editing the log", await fx.box.waitFor('test "$(cat /box/run/code 2>/dev/null)" = 0', 30));
      await fx.box.run("tmux kill-session -t fx");

      const edited = await fx.box.run(`bun -e '${rewriteCommittedToolRunning}'`);
      if (edited.code !== 0) throw new Error(`could not rewrite tool_running: ${edited.out}`);
      const [id, hits] = edited.out.trim().split(/\s+/);
      check.way(`rewrote ${hits} committed tool_running row(s) in ${id}`, Number(hits) >= 1 && Boolean(id));

      fx.model.says("AFTER RESUME");
      let resumed = false;
      let why = "";
      try {
        await fx.open("-c");
        resumed = true;
      } catch (err) {
        if (!(err instanceof Error) || !err.message.startsWith("fx did not start:")) throw err;
        if ((await fx.box.run("test -f /box/run/code")).code !== 0) throw err;
        why = (await fx.screen()).trim().split("\n").join(" | ");
      }
      check.result(resumed ? "fx resumed cleanly" : `fx resumed cleanly (${why})`, resumed);
      if (!resumed) return;

      check.result("resumed chat shows the prior prompt", await fx.shows("run echo hi", 30));
      check.result("resumed chat shows the prior answer", await fx.shows("DONE", 10));
      await fx.type("keep going");
      check.way("follow-up turn finished", await fx.until("trace.prompt_finish", 1, 30));
      check.result("resumed chat shows the follow-up answer", await fx.shows("AFTER RESUME", 10));
      await fx.look();
      check.way("follow-up sent one model request", fx.count("model.request") === 1);
      const listed = await fx.box.run('bun -e \'console.log(require("node:fs").readdirSync("/data/fx/sessions/v2").filter((d) => !d.startsWith(".") && !d.startsWith("index")).join(" "))\'');
      check.way("resume kept the same session", listed.code === 0 && listed.out.trim() === id);
    },
  },
];
