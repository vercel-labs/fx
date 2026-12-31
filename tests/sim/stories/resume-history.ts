// Resuming an older chat recalls that chat's own prompts before newer prompts
// from other chats in the same folder, without rewriting saved history on disk.
import type { Fx } from "../fx";
import type { Story } from "../run";

const composer = (pane: string) =>
  pane.split("\n").map((line) => line.trimEnd()).filter((line) => line.startsWith("┃")).at(-1) ?? "";

const composerText = (line: string) => line.replace(/^┃\s?/, "");

const waitComposer = async (fx: Fx, match: (line: string) => boolean, ms = 30_000): Promise<string> => {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    const line = composer(await fx.screen());
    if (match(line)) return line;
    await Bun.sleep(50);
  }
  return composer(await fx.screen());
};

const sendAndWait = async (fx: Fx, prompt: string, reply: string, turn: number): Promise<boolean> => {
  await fx.type(prompt);
  const finished = await fx.until("trace.prompt_finish", turn, 30);
  const shown = await fx.shows(reply, 30);
  return finished && shown;
};

const exitSession = async (fx: Fx): Promise<boolean> => {
  await fx.type("/exit");
  if (!(await fx.shows("FX ENDED 0", 30))) return false;
  // End the wrapper's trailing sleep so the next fx.open() starts a fresh session.
  const end = Date.now() + 30_000;
  while (Date.now() < end) {
    await fx.press("C-c");
    const out = await fx.screen();
    if (/no server running|can't find session|error connecting/i.test(out)) return true;
    await Bun.sleep(100);
  }
  return false;
};

export default [{
  name: "HIST-1: resuming an older chat recalls its own prompts first on Up arrow",
  async run(fx, check) {
    fx.model.says("REPLY_A_1");
    fx.model.says("REPLY_A_2");
    await fx.open();
    check.way("Chat A finished first turn", await sendAndWait(fx, "CHAT_A_1", "REPLY_A_1", 1));
    check.way("Chat A finished second turn", await sendAndWait(fx, "CHAT_A_2", "REPLY_A_2", 2));
    await fx.look();
    check.way("Chat A sent two requests", fx.count("model.request") === 2);
    check.way("Chat A exited cleanly", await exitSession(fx));

    const found = await fx.box.run(
      `bun -e 'const fs=require("node:fs"),d="/data/fx/sessions/v2";console.log(fs.readdirSync(d).filter((n)=>!n.startsWith(".")&&!n.startsWith("index")&&fs.statSync(d+"/"+n).isDirectory()&&fs.existsSync(d+"/"+n+"/log.jsonl")).join(","));'`,
    );
    const ids = found.out.trim().split(",").filter(Boolean);
    const chatAId = ids[0] ?? "";
    check.way(`recorded Chat A session id (${ids.length} saved)`, found.code === 0 && ids.length === 1 && chatAId.length > 0);
    if (!chatAId) return;

    fx.model.says("REPLY_B_1");
    fx.model.says("REPLY_B_2");
    await fx.open();
    check.way("Chat B finished first turn", await sendAndWait(fx, "CHAT_B_1", "REPLY_B_1", 1));
    check.way("Chat B finished second turn", await sendAndWait(fx, "CHAT_B_2", "REPLY_B_2", 2));
    await fx.look();
    check.way("Chat B sent two requests", fx.count("model.request") === 2);
    check.way("Chat B exited cleanly", await exitSession(fx));

    const historyBefore = await fx.box.read("/data/fx/history.jsonl");
    check.way(
      "folder history recorded both chats before resume",
      ["CHAT_A_1", "CHAT_A_2", "CHAT_B_1", "CHAT_B_2"].every((text) => historyBefore.includes(text)),
    );

    await fx.open(`--resume ${chatAId}`);
    const resumed = (await fx.shows("session resumed: CHAT_A_1", 30)) && (await fx.shows("REPLY_A_2", 30));
    const empty = await waitComposer(fx, (line) => line === "┃");
    check.way("resumed Chat A rendered with an empty composer", resumed && empty === "┃");

    await fx.press("Up");
    const first = composerText(await waitComposer(fx, (line) => composerText(line).length > 0));
    check.result(`first Up recalls CHAT_A_2 (got "${first}")`, first.includes("CHAT_A_2"));

    await fx.press("Up");
    await fx.press("Up");
    const second = composerText(await waitComposer(fx, (line) => {
      const text = composerText(line);
      return text.length > 0 && text !== first;
    }));
    check.result(`second recall shows CHAT_A_1 (got "${second}")`, second.includes("CHAT_A_1"));

    await fx.press("Up");
    await fx.press("Up");
    const third = composerText(await waitComposer(fx, (line) => {
      const text = composerText(line);
      return text.length > 0 && text !== second;
    }));
    check.result(
      `third recall shows /exit or CHAT_B_2 (got "${third}")`,
      third.includes("/exit") || third.includes("CHAT_B_2"),
    );

    await fx.look();
    check.way("resuming Chat A sent no model request", fx.count("model.request") === 0);
    check.result("resuming Chat A left history.jsonl unchanged", (await fx.box.read("/data/fx/history.jsonl")) === historyBefore);
    check.screens(await fx.screens(), ["session resumed: CHAT_A_1", "REPLY_A_2"]);
  },
}] satisfies Story[];
