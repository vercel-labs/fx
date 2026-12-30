// bun /box/images.ts COUNT SIDE   writes /data/ws/p0.png and more. They are
// noise, so nothing can make them smaller.
import { randomFillSync } from "node:crypto";
import { crc32, deflateSync } from "node:zlib";
const [count, side] = process.argv.slice(2).map(Number) as [number, number];
const u32 = (n: number) => { const b = Buffer.alloc(4); b.writeUInt32BE(n); return b; };
const part = (type: string, data: Buffer) => { const all = Buffer.concat([Buffer.from(type), data]); return Buffer.concat([u32(data.length), all, u32(crc32(all))]); };
const row = side * 3 + 1;
for (let i = 0; i < count; i++) {
  const pixels = randomFillSync(Buffer.alloc(side * row));
  for (let y = 0; y < side; y++) pixels[y * row] = 0;
  await Bun.write(`/data/ws/p${i}.png`, Buffer.concat([Buffer.from("89504e470d0a1a0a", "hex"), part("IHDR", Buffer.concat([u32(side), u32(side), Buffer.from([8, 2, 0, 0, 0])])), part("IDAT", deflateSync(pixels, { level: 0 })), part("IEND", Buffer.alloc(0))]));
}
