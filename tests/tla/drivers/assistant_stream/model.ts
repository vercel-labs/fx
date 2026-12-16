// The model's rules for the two variants the driver checks, ported from
// tests/tla/assistant_stream/StreamTail.tla. The model is the reference: when a
// rule here disagrees with it, change this file to match the model.
//
// Blank rows are not compared. The model's empty lines add no cells, and fx
// draws paragraph breaks that the model does not have.
//
// A held line whose newline has come shows its final cells. The open line (no
// newline yet) shows only its decided prefix, in its final cells: its last word
// waits, and so does everything from an "o" that has no "c" yet. The wrap then
// holds each of the last two words that another word comes before on its row.
// Rule A: a decided prefix whose tokens are only "o" and "c" shows nothing.

export const TOKENS = ["w", "o", "c", "nl", "u"] as const;
export type Tok = (typeof TOKENS)[number];
export type Sequence = readonly Tok[];
export type Variant = "design_a" | "current";
export type CellKind = "plain" | "bold" | "heading" | "mark";
export type Cell = { k: CellKind; n: number };
export type Row = Cell[];
export type Predicted = { committed: Row[]; tail: Row[] };

type Token = { tok: Tok; n: number };

const MARKS: ReadonlySet<string> = new Set(["o", "c"]);

// The input domain of WellFormed in StreamTail.tla.
export function isWellFormed(seq: Sequence): boolean {
  for (let i = 0; i < seq.length; i++) {
    if (seq[i] === "u") {
      if (!(i > 0 && seq[i - 1] === "nl" && i < seq.length - 1 && seq[i + 1] === "nl")) return false;
      if (!wordEndingAt(seq, i - 2)) return false;
    }
    if (seq[i] === "o" && seq[i + 1] === "c") return false;
    if (isMarkOnlyLineAt(seq, i)) return false;
  }
  return true;
}

// Whether the line that ends at `end` has a word: scans back to the line start.
function wordEndingAt(seq: Sequence, end: number): boolean {
  for (let k = end; k >= 0 && seq[k] !== "nl"; k--) {
    if (seq[k] === "w") return true;
  }
  return false;
}

// Whether a line starts at `start` and holds only "o" and "c" tokens.
function isMarkOnlyLineAt(seq: Sequence, start: number): boolean {
  if (!MARKS.has(seq[start]!) || (start > 0 && seq[start - 1] !== "nl")) return false;
  for (let j = start; j < seq.length && seq[j] !== "nl"; j++) {
    if (!MARKS.has(seq[j]!)) return false;
  }
  return true;
}

/** Every well-formed sequence of 1 to maxLen tokens, in lexicographic order of token index. */
export function sourcesUpTo(maxLen: number): Sequence[] {
  const out: Sequence[] = [];
  for (let len = 1; len <= maxLen; len++) {
    for (let code = 0; code < TOKENS.length ** len; code++) {
      const seq = new Array<Tok>(len);
      let rest = code;
      for (let i = len - 1; i >= 0; i--) {
        seq[i] = TOKENS[rest % TOKENS.length]!;
        rest = Math.floor(rest / TOKENS.length);
      }
      if (isWellFormed(seq)) out.push(seq);
    }
  }
  return out;
}

/** The adjacent pairs and triples of a sequence, each as its tokens joined by spaces. */
export function windowsOf(seq: Sequence): string[] {
  const out: string[] = [];
  for (let len = 2; len <= 3; len++) {
    for (let i = 0; i + len <= seq.length; i++) out.push(seq.slice(i, i + len).join(" "));
  }
  return out;
}

/** Greedy cover: sequences that together contain every pair and triple of the sources up to maxLen. */
export function coverSequences(maxLen: number): Sequence[] {
  const all = sourcesUpTo(maxLen);
  const uncovered = new Set(all.flatMap(windowsOf));
  const chosen: Sequence[] = [];
  while (uncovered.size > 0) {
    let best: Sequence | undefined;
    let bestGain = 0;
    for (const seq of all) {
      const gain = new Set(windowsOf(seq).filter((window) => uncovered.has(window))).size;
      if (gain > bestGain) {
        best = seq;
        bestGain = gain;
      }
    }
    if (best === undefined) break;
    chosen.push(best);
    for (const window of windowsOf(best)) uncovered.delete(window);
  }
  return chosen;
}

function linesOf(seq: Sequence): Token[][] {
  const lines: Token[][] = [[]];
  seq.forEach((tok, i) => {
    if (tok === "nl") lines.push([]);
    else lines[lines.length - 1]!.push({ tok, n: i + 1 });
  });
  return lines;
}

const isUnderline = (line: readonly Token[]) => line.length === 1 && line[0]!.tok === "u";

// Rule A: a line that holds tokens, all of them "o" or "c".
const marksOnly = (line: readonly Token[]) => line.length > 0 && line.every((t) => MARKS.has(t.tok));

// A line is a setext heading when the line after it is an underline that has ended
// (its newline came). Until then the line is shown as text.
const headingAt = (i: number, lines: Token[][]) => i + 1 < lines.length - 1 && isUnderline(lines[i + 1]!);

// A line is final when the stream has ended, or the line after it has ended (its
// newline came). The open line is the last one, so it has not ended.
function isFinal(i: number, lines: Token[][], end: boolean): boolean {
  return end || i + 1 < lines.length - 1;
}

// The model's Cells rule in "final" mode: a paired mark is hidden, and an
// unpaired "o" or a lone "c" is a mark cell.
function cellsOf(line: readonly Token[], heading: boolean): Row {
  const out: Row = [];
  let bold = false;
  for (let j = 0; j < line.length; j++) {
    const { tok, n } = line[j]!;
    const hasClose = line.slice(j + 1).some((t) => t.tok === "c");
    if (tok === "w") {
      out.push({ k: heading ? "heading" : bold ? "bold" : "plain", n });
    } else if (tok === "o" && (bold || !hasClose)) {
      out.push({ k: "mark", n });
    } else if (tok === "o") {
      bold = true;
    } else if (tok === "c" && bold) {
      bold = false;
    } else if (tok === "c") {
      out.push({ k: "mark", n });
    }
  }
  return out;
}

// A blank comes before token j unless it is a "c" or the token before it is an
// "o" (pieceOf in encode.ts), so a word starts there. The model's WordStart.
const wordStart = (line: readonly Token[], j: number) =>
  j === 0 || (line[j - 1]!.tok !== "o" && line[j]!.tok !== "c");

function wordOf(line: readonly Token[], k: number): number {
  let g = k;
  while (!wordStart(line, g)) g--;
  return g;
}

// The model's Settle: drops everything from the word of the first unpaired "o".
function settle(line: readonly Token[]): readonly Token[] {
  for (;;) {
    const marks = new Set(cellsOf(line, false).filter((cell) => cell.k === "mark").map((cell) => cell.n));
    const first = line.findIndex((t) => t.tok === "o" && marks.has(t.n));
    if (first < 0) return line;
    line = line.slice(0, wordOf(line, first));
  }
}

// The model's Decided: the last word waits, then every unpaired "o" does.
function decided(line: readonly Token[]): readonly Token[] {
  if (line.length === 0) return line;
  return settle(line.slice(0, wordOf(line, line.length - 1)));
}

// The model's WrapShown: each of the open line's last two words waits when another
// word comes before it on its row (src/ui/render_engine/assistant_wrap.zig
// OpenLineWords). A word is a group of tokens between blanks that shows a cell; the
// driver's rows are wide, so the open line is one row.
function wrapShown(line: readonly Token[], cells: Row): Row {
  const posOf = (n: number) => line.findIndex((t) => t.n === n);
  const starts = [...new Set(cells.map((cell) => wordOf(line, posOf(cell.n))))].sort((a, b) => a - b);
  const k = starts.length;
  const cut = k >= 3 ? starts[k - 2]! : k === 2 ? starts[1]! : line.length;
  return cells.filter((cell) => posOf(cell.n) < cut);
}

// The model's OpenCells: the decided prefix in final cells, less what the wrap holds.
function openCells(line: readonly Token[], heading: boolean): Row {
  const kept = decided(line);
  return marksOnly(kept) ? [] : wrapShown(kept, cellsOf(kept, heading));
}

type LineState = { final: boolean; ended: boolean; skip: boolean; shown: Row; pending: Row };

function linesState(seq: Sequence, end: boolean): LineState[] {
  const lines = linesOf(seq);
  const last = lines.length - 1;
  return lines.map((line, i) => ({
    final: isFinal(i, lines, end),
    ended: i < last,
    skip: isUnderline(line) || (i === last && line.length === 0),
    shown: cellsOf(line, headingAt(i, lines)),
    pending: openCells(line, headingAt(i, lines)),
  }));
}

const nonEmpty = (rows: Row[]) => rows.filter((row) => row.length > 0);

export function committedRows(seq: Sequence, end: boolean): Row[] {
  return nonEmpty(linesState(seq, end).filter((line) => line.final && !line.skip).map((line) => line.shown));
}

export function heldRows(seq: Sequence, end: boolean, variant: Variant): Row[] {
  if (variant === "current") return [];
  return nonEmpty(
    linesState(seq, end)
      .filter((line) => !line.final && !line.skip)
      .map((line) => (line.ended ? line.shown : line.pending)),
  );
}

export function finalRows(seq: Sequence): Row[] {
  return committedRows(seq, true);
}

export function predictAfter(seq: Sequence, variant: Variant, end: boolean): Predicted {
  return { committed: committedRows(seq, end), tail: heldRows(seq, end, variant) };
}
