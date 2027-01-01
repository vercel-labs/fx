// How fx drops oversized images in one prefix block when crossing the dimension cliff.
import type { Story } from "../run";

const makePngs = [
  'import { crc32, deflateSync } from "node:zlib";',
  "const u32 = (n: number) => { const b = Buffer.alloc(4); b.writeUInt32BE(n); return b; };",
  'const chunk = (t: string, d: Buffer) => { const a = Buffer.concat([Buffer.from(t), d]); return Buffer.concat([u32(d.length), a, u32(crc32(a))]); };',
  "const png = (w: number, h: number) => {",
  "  const row = w * 3 + 1, px = Buffer.alloc(h * row, 0x80);",
  "  for (let y = 0; y < h; y++) px[y * row] = 0;",
  '  const idat = deflateSync(px);',
  '  return (tag: string) => Buffer.concat([Buffer.from("89504e470d0a1a0a", "hex"), chunk("IHDR", Buffer.concat([u32(w), u32(h), Buffer.from([8, 2, 0, 0, 0])])), chunk("tEXt", Buffer.from(`id\\0${tag}`)), chunk("IDAT", idat), chunk("IEND", Buffer.alloc(0))]);',
  "};",
  "const wide = png(3420, 2224), small = png(64, 64);",
  'for (let i = 0; i < 5; i++) await Bun.write(`/data/ws/w${i}.png`, wide(`w${i}`));',
  'for (let i = 0; i < 20; i++) await Bun.write(`/data/ws/s${i}.png`, small(`s${i}`));',
].join("\n");

export default [{
  name: "IMG-1: oversized old images drop in one block when crossing the cliff",
  async run(fx, check) {
    await fx.box.run("mkdir -p /box/run");
    await fx.box.write("/box/run/mkpng.ts", makePngs);
    const gen = await fx.box.run("bun /box/run/mkpng.ts && rm -f /box/run/mkpng.ts");
    if (gen.code !== 0) throw new Error(`failed to write PNGs: ${gen.out}`);
    for (let i = 0; i < 5; i++) fx.model.calls("read_file", { path: `w${i}.png` });
    for (let i = 0; i < 20; i++) fx.model.calls("read_file", { path: `s${i}.png` });
    fx.model.says("DONE");
    await fx.open();
    await fx.type("read the images");
    await fx.until("trace.prompt_finish", 1, 120);
    const done = await fx.shows("DONE", 30);
    await fx.look();
    const events = fx.all("trace.images_withheld", { reason: "dimension_cliff" });
    const counts = events.map((e) => Number(e.data.count));
    const reqs = fx.count("model.request");
    check.result(
      `DONE shown and dimension_cliff trace counts are [${counts.join(", ")}]`,
      done && reqs === 26 && counts.join(",") === "5,5,5,5,5",
    );
    check.way(
      `images_withheld reason=dimension_cliff jumped directly to 5 on the 21st image and stayed 5 (got [${counts.join(", ")}])`,
      counts.length === 5 && counts[0] === 5 && counts.every((c) => c === 5),
    );
  },
}] satisfies Story[];
