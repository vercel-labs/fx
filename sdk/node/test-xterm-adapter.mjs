#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { encodeXtermKeyEvent, fxSdkApiVersion, xtermAdapter } from "../node.js";

const superBackspace = "\x1b[127;9u";

assert.equal(fxSdkApiVersion, 2);
assert.equal(encodeXtermKeyEvent({ type: "keydown", key: "Enter", shiftKey: true }), "\x1b[13;2u");
assert.equal(encodeXtermKeyEvent({ type: "keydown", key: "ArrowLeft", metaKey: true }), "\x1b[1;9D");
assert.equal(encodeXtermKeyEvent({ type: "keydown", key: "ArrowRight", metaKey: true }), "\x1b[1;9C");
assert.equal(encodeXtermKeyEvent({ type: "keydown", key: "ArrowUp", metaKey: true }), "\x1b[1;9A");
assert.equal(encodeXtermKeyEvent({ type: "keydown", key: "ArrowDown", metaKey: true }), "\x1b[1;9B");
assert.equal(encodeXtermKeyEvent({ type: "keydown", key: "a", metaKey: true }), "\x1b[97;9u");
assert.equal(encodeXtermKeyEvent({ type: "keydown", key: "c", metaKey: true }), "\x1b[99;9u");
assert.equal(encodeXtermKeyEvent({ type: "keydown", key: "x", metaKey: true }), "\x1b[120;9u");
assert.equal(encodeXtermKeyEvent({ type: "keydown", key: "z", metaKey: true }), "\x1b[122;9u");
assert.equal(
  encodeXtermKeyEvent({ type: "keydown", key: "Z", metaKey: true, shiftKey: true }),
  "\x1b[122;10u",
);

assert.equal(
  encodeXtermKeyEvent({ type: "keydown", key: "Backspace", metaKey: true }),
  superBackspace,
);
assert.equal(
  encodeXtermKeyEvent({ type: "keydown", key: "Backspace", metaKey: true, shiftKey: true }),
  "\x1b[127;10u",
);
for (const event of [
  { type: "keyup", key: "Backspace", metaKey: true },
  { type: "keydown", key: "Backspace", metaKey: false },
  { type: "keydown", key: "Backspace", altKey: true },
  { type: "keydown", key: "Enter", shiftKey: false },
  { type: "keydown", key: "ArrowLeft", metaKey: false },
]) {
  assert.equal(encodeXtermKeyEvent(event), null);
}

let handler;
let sent = "";
let selected = false;
const listeners = new Map();
const screen = {
  getBoundingClientRect() {
    return { left: 0, top: 0, right: 800, bottom: 240, width: 800, height: 240 };
  },
};
const element = {
  querySelector(selector) { return selector === ".xterm-screen" ? screen : null; },
  addEventListener(type, callback) { listeners.set(type, callback); },
  removeEventListener(type, callback) { if (listeners.get(type) === callback) listeners.delete(type); },
};
const term = {
  cols: 80,
  rows: 24,
  element,
  modes: { mouseTrackingMode: "none" },
  write() {},
  onData() { return { dispose() {} }; },
  onResize() { return { dispose() {} }; },
  hasSelection() { return selected; },
  attachCustomKeyEventHandler(callback) {
    handler = callback;
  },
};
const host = xtermAdapter(term);
const unsubscribe = host.onKeyData((data) => { sent += data; });

assert.equal(handler({ type: "keydown", key: "Backspace", metaKey: true }), false);
assert.equal(sent, superBackspace);
assert.equal(handler({ type: "keydown", key: "Enter", shiftKey: true }), false);
assert.equal(handler({ type: "keydown", key: "ArrowLeft", metaKey: true }), false);
assert.equal(handler({ type: "keydown", key: "a", metaKey: true }), false);
assert.equal(sent, `${superBackspace}\x1b[13;2u\x1b[1;9D\x1b[97;9u`);
assert.equal(handler({ type: "keydown", key: "Backspace", altKey: true }), true);

selected = true;
assert.equal(handler({ type: "keydown", key: "c", metaKey: true }), true);
assert.equal(sent, `${superBackspace}\x1b[13;2u\x1b[1;9D\x1b[97;9u`);
assert.equal(handler({ type: "keydown", key: "x", metaKey: true }), true);
assert.equal(sent, `${superBackspace}\x1b[13;2u\x1b[1;9D\x1b[97;9u`);
selected = false;
assert.equal(handler({ type: "keydown", key: "c", metaKey: true }), false);
assert.equal(sent, `${superBackspace}\x1b[13;2u\x1b[1;9D\x1b[97;9u\x1b[99;9u`);

let cutPrevented = false;
let cutStopped = false;
listeners.get("keydown")({
  type: "keydown", key: "x", metaKey: true,
  shiftKey: false, altKey: false, ctrlKey: false,
  preventDefault() { cutPrevented = true; },
  stopImmediatePropagation() { cutStopped = true; },
});
assert.equal(cutPrevented, true);
assert.equal(cutStopped, true);
assert.equal(sent, `${superBackspace}\x1b[13;2u\x1b[1;9D\x1b[97;9u\x1b[99;9u\x1b[120;9u`);

let newlinePrevented = false;
let newlineStopped = false;
listeners.get("keydown")({
  type: "keydown", key: "Enter", metaKey: false,
  shiftKey: true, altKey: false, ctrlKey: false,
  preventDefault() { newlinePrevented = true; },
  stopImmediatePropagation() { newlineStopped = true; },
});
assert.equal(newlinePrevented, true);
assert.equal(newlineStopped, true);
assert.equal(
  sent,
  `${superBackspace}\x1b[13;2u\x1b[1;9D\x1b[97;9u\x1b[99;9u\x1b[120;9u\x1b[13;2u`,
);

listeners.get("pointerdown")({ button: 0, pointerId: 1, clientX: 50, clientY: 20 });
listeners.get("pointerup")({
  button: 0, pointerId: 1, clientX: 52, clientY: 22,
  shiftKey: false, altKey: false, ctrlKey: false, metaKey: false,
});
assert.equal(sent.endsWith("\x1b[<0;6;3M\x1b[<0;6;3m"), true);
const afterClick = sent;
listeners.get("pointerdown")({ button: 0, pointerId: 2, clientX: 10, clientY: 10 });
listeners.get("pointerup")({
  button: 0, pointerId: 2, clientX: 50, clientY: 50,
  shiftKey: false, altKey: false, ctrlKey: false, metaKey: false,
});
assert.equal(sent, afterClick);

unsubscribe();
assert.equal(listeners.size, 0);

function recordingTerminal() {
  const written = [];
  return { written, term: { cols: 80, rows: 24, write(text) { written.push(text); } } };
}

const splitTerm = recordingTerminal();
const splitAdapter = xtermAdapter(splitTerm.term);
splitAdapter.write(new Uint8Array([0xc3]));
splitAdapter.write(new Uint8Array([0xa9]));
assert.equal(splitTerm.written.join(""), "\u00e9", "a character cut between two writes arrives whole");

const firstTerm = recordingTerminal();
const secondTerm = recordingTerminal();
const firstAdapter = xtermAdapter(firstTerm.term);
const secondAdapter = xtermAdapter(secondTerm.term);
firstAdapter.write(new Uint8Array([0xe2, 0x82]));
secondAdapter.write(new Uint8Array([0xac]));
assert.equal(secondTerm.written.join(""), "\ufffd", "a cut from one terminal never completes a character in another");
firstAdapter.write(new Uint8Array([0xac]));
assert.equal(firstTerm.written.join(""), "\u20ac", "the first terminal keeps its own cut bytes");

const threeWayTerm = recordingTerminal();
const threeWayAdapter = xtermAdapter(threeWayTerm.term);
for (const part of [[0xe2], [0x82], [0xac]]) threeWayAdapter.write(new Uint8Array(part));
assert.equal(threeWayTerm.written.join(""), "\u20ac", "a three-byte character cut into three writes arrives whole");

const grinning = new TextEncoder().encode("\u{1F600}");
for (let cut = 1; cut < grinning.length; cut += 1) {
  const pieces = recordingTerminal();
  const adapter = xtermAdapter(pieces.term);
  adapter.write(grinning.slice(0, cut));
  adapter.write(grinning.slice(cut));
  assert.equal(pieces.written.join(""), "\u{1F600}", `a four-byte character cut after byte ${cut} arrives whole`);
}

const bytewiseTerm = recordingTerminal();
const bytewiseAdapter = xtermAdapter(bytewiseTerm.term);
for (const byte of grinning) bytewiseAdapter.write(new Uint8Array([byte]));
assert.equal(bytewiseTerm.written.join(""), "\u{1F600}", "a four-byte character written one byte at a time arrives whole");

const emptyMiddleTerm = recordingTerminal();
const emptyMiddleAdapter = xtermAdapter(emptyMiddleTerm.term);
emptyMiddleAdapter.write(new Uint8Array([0xe2]));
emptyMiddleAdapter.write(new Uint8Array(0));
emptyMiddleAdapter.write(new Uint8Array([0x82, 0xac]));
assert.equal(emptyMiddleTerm.written.join(""), "\u20ac", "an empty write in the middle of a character keeps the cut bytes");

const invalidTerm = recordingTerminal();
const invalidAdapter = xtermAdapter(invalidTerm.term);
invalidAdapter.write(new Uint8Array([0xff, ...new TextEncoder().encode("h\u00e9llo")]));
assert.equal(invalidTerm.written.join(""), "\ufffdh\u00e9llo", "invalid UTF-8 shows one replacement and the valid text after it is right");

const cutInvalidTerm = recordingTerminal();
const cutInvalidAdapter = xtermAdapter(cutInvalidTerm.term);
cutInvalidAdapter.write(new Uint8Array([0xe2, 0x28]));
cutInvalidAdapter.write(new TextEncoder().encode("ok"));
assert.equal(cutInvalidTerm.written.join(""), "\ufffd(ok", "a cut character broken by a valid byte shows a replacement, and the valid text after it is right");

const bomTerm = recordingTerminal();
const bomAdapter = xtermAdapter(bomTerm.term);
bomAdapter.write(new TextEncoder().encode("a"));
bomAdapter.write(new Uint8Array([0xef, 0xbb, 0xbf]));
bomAdapter.write(new TextEncoder().encode("b"));
assert.equal(bomTerm.written.join(""), "a\ufeffb", "a byte order mark in the middle of the stream reaches the terminal as U+FEFF");

console.log("xterm adapter passed: browser shortcuts, captured cut and newline, terminal selection priority, click forwarding, multi-byte and empty writes, invalid UTF-8 recovery, and a mid-stream BOM");
