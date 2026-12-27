import { strict as assert } from "node:assert";
import { deflateSync, inflateSync } from "node:zlib";

// Equivalent pixels with different transport sizes, both below image admission limits.
export function equivalentPngEncodings(): Buffer[] {
  const width = 1024, height = 800, stride = width * 4 + 1;
  const pixels = Buffer.alloc(stride * height);
  for (let y = 0; y < height; y++) for (let x = 0; x < width; x++) {
    pixels.set([0, 128, 128, 255], y * stride + 1 + x * 4);
  }
  const header = Buffer.alloc(13);
  header.writeUInt32BE(width, 0); header.writeUInt32BE(height, 4);
  header[8] = 8; header[9] = 6;
  return [9, 0].map(level => {
    const compressed = deflateSync(pixels, { level });
    assert.deepEqual(inflateSync(compressed), pixels);
    const png = Buffer.concat([
      Buffer.from("89504e470d0a1a0a", "hex"),
      pngChunk("IHDR", header), pngChunk("IDAT", compressed), pngChunk("IEND", Buffer.alloc(0)),
    ]);
    assert.ok(Math.ceil(png.length / 3) * 4 < 5 * 1024 * 1024);
    return png;
  });
}

// A decodable solid gray RGB PNG with a small byte size at any pixel size.
export function solidPng(width: number, height: number): Buffer {
  const stride = width * 3 + 1;
  const pixels = Buffer.alloc(stride * height, 0x80);
  for (let y = 0; y < height; y++) pixels[y * stride] = 0;
  const header = Buffer.alloc(13);
  header.writeUInt32BE(width, 0); header.writeUInt32BE(height, 4);
  header[8] = 8; header[9] = 2;
  return Buffer.concat([
    Buffer.from("89504e470d0a1a0a", "hex"),
    pngChunk("IHDR", header), pngChunk("IDAT", deflateSync(pixels)), pngChunk("IEND", Buffer.alloc(0)),
  ]);
}

// A Retina-size RGBA screenshot stored without compression, as some
// clipboard exports are: a window of text-like rows on a gradient. At
// 3024x1964 it is over 20 MiB.
export function storedScreenshotPng(width: number, height: number): Buffer {
  const stride = width * 4 + 1;
  const pixels = Buffer.alloc(stride * height);
  for (let y = 0; y < height; y++) {
    const row = y * stride;
    pixels[row] = 0;
    for (let x = 0; x < width; x++) {
      const text = y % 24 < 14 && x % 9 < 6 && (x * 7 + y * 3) % 13 < 9;
      const value = text ? 30 : 200 + Math.floor((x / width) * 40);
      pixels.set([value, value, text ? 40 : 230, 255], row + 1 + x * 4);
    }
  }
  const header = Buffer.alloc(13);
  header.writeUInt32BE(width, 0); header.writeUInt32BE(height, 4);
  header[8] = 8; header[9] = 6;
  return Buffer.concat([
    Buffer.from("89504e470d0a1a0a", "hex"),
    pngChunk("IHDR", header), pngChunk("IDAT", deflateSync(pixels, { level: 0 })), pngChunk("IEND", Buffer.alloc(0)),
  ]);
}

// Pixel size of a baseline JPEG, read from its SOF0 frame header.
export function jpegPixelSize(jpeg: Buffer): { width: number; height: number } {
  assert.ok(jpeg[0] === 0xff && jpeg[1] === 0xd8, "expected a JPEG");
  let offset = 2;
  while (offset + 4 <= jpeg.length) {
    assert.equal(jpeg[offset], 0xff, "expected a JPEG marker");
    const marker = jpeg[offset + 1]!;
    const length = jpeg.readUInt16BE(offset + 2);
    if (marker === 0xc0) return { width: jpeg.readUInt16BE(offset + 7), height: jpeg.readUInt16BE(offset + 5) };
    offset += 2 + length;
  }
  throw new Error("no JPEG frame header");
}

// A JPEG signature and frame header: enough for type and pixel-size checks.
export function jpegHeader(width: number, height: number): Buffer {
  const header = Buffer.from("ffd8ffc0001108000000000301220002110103110100", "hex");
  header.writeUInt16BE(height, 7);
  header.writeUInt16BE(width, 9);
  return header;
}

// A PNG with a zero-filled ancillary chunk after IHDR, which adds bytes
// without changing its pixels.
export function paddedPng(png: Buffer, paddingBytes: number): Buffer {
  const ihdrEnd = 8 + 25;
  return Buffer.concat([png.subarray(0, ihdrEnd), pngChunk("zzPd", Buffer.alloc(paddingBytes)), png.subarray(ihdrEnd)]);
}

// Pixel size of a PNG, read from its header.
export function pngPixelSize(png: Buffer): { width: number; height: number } {
  assert.ok(png.subarray(0, 8).equals(Buffer.from("89504e470d0a1a0a", "hex")), "expected a PNG");
  return { width: png.readUInt32BE(16), height: png.readUInt32BE(20) };
}

export function pngChunk(type: string, data: Buffer): Buffer {
  const tag = Buffer.from(type), length = Buffer.alloc(4), checksum = Buffer.alloc(4);
  length.writeUInt32BE(data.length);
  let crc = 0xffffffff;
  for (const bytes of [tag, data]) for (const byte of bytes) {
    crc ^= byte;
    for (let bit = 0; bit < 8; bit++) crc = (crc >>> 1) ^ ((crc & 1) ? 0xedb88320 : 0);
  }
  checksum.writeUInt32BE((crc ^ 0xffffffff) >>> 0);
  return Buffer.concat([length, tag, data, checksum]);
}

// A decodable GIF of `colors.length` solid frames, each an index into a
// four-color table. More than one frame adds a loop block, as an animation
// has. A clear code after every two pixels keeps each LZW code 3 bits wide.
export function solidGif(width: number, height: number, colors: number[]): Buffer {
  const parts: Buffer[] = [Buffer.from("GIF89a")];
  const screen = Buffer.alloc(7);
  screen.writeUInt16LE(width, 0); screen.writeUInt16LE(height, 2);
  screen[4] = 0xf1;
  parts.push(screen, Buffer.from("ff000000ff0000ff00ffffff", "hex"));
  if (colors.length > 1) parts.push(Buffer.from("21ff0b4e45545343415045322e300301000000", "hex"));
  for (const color of colors) {
    const descriptor = Buffer.alloc(10);
    descriptor[0] = 0x2c;
    descriptor.writeUInt16LE(width, 5); descriptor.writeUInt16LE(height, 7);
    parts.push(Buffer.from("21f9040432000000", "hex"), descriptor, gifImageData(color, width * height));
  }
  parts.push(Buffer.from([0x3b]));
  return Buffer.concat(parts);
}

function gifImageData(color: number, pixels: number): Buffer {
  const codes = [4];
  for (let index = 0; index < pixels; index++) {
    codes.push(color);
    if (index % 2 === 1) codes.push(4);
  }
  codes.push(5);
  const packed: number[] = [];
  let bits = 0, count = 0;
  for (const code of codes) {
    bits |= code << count;
    count += 3;
    while (count >= 8) { packed.push(bits & 0xff); bits >>= 8; count -= 8; }
  }
  if (count > 0) packed.push(bits & 0xff);
  const blocks: number[] = [2];
  for (let start = 0; start < packed.length; start += 255) {
    const chunk = packed.slice(start, start + 255);
    blocks.push(chunk.length, ...chunk);
  }
  blocks.push(0);
  return Buffer.from(blocks);
}

// The number of images in a GIF, read by walking its blocks, as a provider
// that refuses animated images counts them. Null for bytes that are not a
// whole GIF.
export function gifFrameCount(gif: Buffer): number | null {
  if (gif.length < 13 || !["GIF87a", "GIF89a"].includes(gif.subarray(0, 6).toString("latin1"))) return null;
  const table = (flags: number) => (flags & 0x80 ? 3 * (1 << ((flags & 7) + 1)) : 0);
  const skipBlocks = (at: number) => {
    while (at < gif.length && gif[at] !== 0) at += gif[at]! + 1;
    return at < gif.length ? at + 1 : null;
  };
  let at: number | null = 13 + table(gif[10]!);
  let frames = 0;
  while (at !== null && at < gif.length) {
    const kind = gif[at];
    if (kind === 0x3b) return frames;
    if (kind === 0x21) at = skipBlocks(at + 2);
    else if (kind === 0x2c && at + 10 <= gif.length) {
      frames += 1;
      at = skipBlocks(at + 10 + table(gif[at + 9]!) + 1);
    } else return null;
  }
  return null;
}
