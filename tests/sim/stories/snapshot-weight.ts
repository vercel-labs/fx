// Per-item snapshot weighting: one large inline reply does not trigger a
// snapshot on its own, while four do once their capped weights reach 64 KiB.
import type { Fx } from "../fx";
import type { Story } from "../run";

const replyBytes = 80 * 1024;
const alphabet = "abcdefghijklmnopqrstuvwxyz0123456789 ";

const incompressible = (bytes: number, seed: number) => {
  let s = seed >>> 0 || 1;
  const out = new Array<string>(bytes);
  for (let i = 0; i < bytes; i++) {
    s ^= s << 13;
    s ^= s >>> 17;
    s ^= s << 5;
    out[i] = alphabet[(s >>> 0) % alphabet.length]!;
  }
  return out.join("");
};

const count = async (fx: Fx, command: string) => Number((await fx.box.run(command)).out.trim());
const logs = (fx: Fx) => count(fx, "find /data/fx/sessions/v2 -name log.jsonl -type f 2>/dev/null | wc -l");
const snapshots = (fx: Fx) => count(fx, `cut -b1-120 /data/fx/sessions/v2/*/log.jsonl 2>/dev/null | grep -cF '"kind":"snapshot"' || true`);
const blobs = (fx: Fx) => count(fx, "find /data/fx/sessions/v2 -path '*/blobs/*' -type f 2>/dev/null | wc -l");
const waitSaved = (fx: Fx, turns: number) =>
  fx.box.waitFor(`[ "$(grep -cF action=EndTurn /box/run/trace 2>/dev/null)" -ge ${turns} ] 2>/dev/null`, 60);

const turnTree = `
  turn
    step 1
      chat saved
      request sent
      model answered: stop
    turn ends
`;

export default [{
  name: "SAVE-4: one 80 KiB reply writes no snapshot, four write at least one",
  async run(fx, check) {
    for (let i = 1; i <= 4; i++) fx.model.says(incompressible(replyBytes, 1000 * i + 7));
    await fx.open();

    await fx.type("turn 1");
    const saved1 = await waitSaved(fx, 1);
    const done1 = await fx.until("trace.prompt_finish", 1, 60);
    const logs1 = await logs(fx);
    const snaps1 = await snapshots(fx);
    const blobs1 = await blobs(fx);
    check.way(`turn 1 saved (${logs1} log) and finished`, saved1 && done1 && logs1 === 1);
    check.result(`after 1 reply: ${snaps1} snapshots`, snaps1 === 0);
    check.result(`after 1 reply: ${blobs1} blobs`, blobs1 === 0);

    let allSaved = true;
    for (let i = 2; i <= 4; i++) {
      await fx.type(`turn ${i}`);
      allSaved &&= await waitSaved(fx, i);
      allSaved &&= await fx.until("trace.prompt_finish", i, 60);
    }
    const logs4 = await logs(fx);
    const snaps4 = await snapshots(fx);
    const blobs4 = await blobs(fx);
    await fx.look();

    check.way(`turns 2-4 saved (${logs4} log) and finished`, allSaved && logs4 === 1);
    check.way(`the model got ${fx.count("model.request")} requests`, fx.count("model.request") === 4);
    check.tree(turnTree.repeat(4));
    check.result(`after 4 replies: ${snaps4} snapshots`, snaps4 >= 1);
    check.result(`after 4 replies: ${blobs4} blobs`, blobs4 === 0);
  },
}] satisfies Story[];
