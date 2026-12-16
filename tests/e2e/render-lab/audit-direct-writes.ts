import { existsSync, readdirSync, readFileSync, realpathSync, statSync } from "node:fs";
import { join, relative } from "node:path";
import { allowlist, type AllowRule, type Category, unusedRuleFindings } from "./direct-write-rules";

type Site = {
  path: string;
  line: number;
  functionName: string;
  primitive: string;
  snippet: string;
  category: Category | "unclassified";
  reason: string;
};

type StdioProvenance = {
  acquirers: Set<string>;
  handles: Set<string>;
};

function emptyProvenance(): StdioProvenance {
  return { acquirers: new Set(), handles: new Set() };
}

function listZigFiles(root: string, directory = "src"): string[] {
  const absolute = join(root, directory);
  if (!existsSync(absolute)) return [];
  const files: string[] = [];
  for (const entry of readdirSync(absolute)) {
    const path = join(directory, entry);
    const metadata = statSync(join(root, path));
    if (metadata.isDirectory()) files.push(...listZigFiles(root, path));
    else if (entry.endsWith(".zig")) files.push(path);
  }
  return files;
}

function quotedTextEnd(line: string, start: number): number {
  const quote = line[start];
  let index = start + 1;
  while (index < line.length) {
    if (line[index] === "\\") index += 2;
    else if (line[index] === quote) return index + 1;
    else index += 1;
  }
  return index;
}

// A line's code: a string or a character literal becomes spaces of its
// length, and a comment or a multiline string line is cut off. A brace, a
// parenthesis or a semicolon in text is not code.
function codeText(line: string): string {
  if (!/["'/\\]/.test(line)) return line;
  let code = "";
  let kept = 0;
  let index = 0;
  while (index < line.length) {
    const character = line[index]!;
    const next = line[index + 1];
    if ((character === "/" && next === "/") || (character === "\\" && next === "\\")) {
      return code + line.slice(kept, index);
    }
    if (character === '"' || character === "'") {
      const end = quotedTextEnd(line, index);
      code += line.slice(kept, index) + " ".repeat(end - index);
      kept = index = end;
      continue;
    }
    index += 1;
  }
  return code + line.slice(kept);
}

const openBrace = "{".charCodeAt(0);
const closeBrace = "}".charCodeAt(0);

// Every function declaration on a line, with any of Zig's prefixes: `pub`,
// then `export`, `extern` and its library name, `inline` or `noinline`. A
// function type, such as `*const fn (u32) void`, has no name, so it is not one.
// A name in quotes, such as `@"helper"`, is spaces in a line's code, so the
// `@` marks it, and `declaredName` reads it from the line.
const functionStarts = /\b(?:pub\s+)?(?:(?:export|extern|inline|noinline)\s+)?fn\s+(?:([A-Za-z_][A-Za-z0-9_]*)|@(?=\s))/g;

/** The name that `start`, a match of `functionStarts` in the code of `line`, declares. */
function declaredName(start: RegExpMatchArray, line: string): string {
  if (start[1] !== undefined) return start[1];
  const quote = (start.index ?? 0) + start[0].length;
  return line.slice(quote + 1, quotedTextEnd(line, quote) - 1);
}

// A test block: `test {`, `test "name" {`, `test @"name" {` or `test name {`,
// whose name in quotes is spaces in a line's code. `test` is a keyword, so it
// starts one wherever it is on a line.
const testStarts = /\btest\b\s*(?:(?:[A-Za-z_][A-Za-z0-9_]*|@)\s*)?\{/g;

const typeKeywordAtEnd = /\b(?:error|struct|union|enum|opaque)$/;

/**
 * Whether `before`, the code before a brace, ends with a keyword that
 * `keywordAtEnd` matches, then its parentheses at any depth.
 */
function endsWithKeyword(before: string, keywordAtEnd: RegExp): boolean {
  let end = before.trimEnd().length;
  if (before[end - 1] === ")") {
    let depth = 0;
    let index = end - 1;
    for (; index >= 0; index -= 1) {
      if (before[index] === ")") depth += 1;
      else if (before[index] === "(" && --depth === 0) break;
    }
    if (index < 0) return false;
    end = before.slice(0, index).trimEnd().length;
  }
  return keywordAtEnd.test(before.slice(0, end));
}

/**
 * Whether `before`, the code before a brace, makes it a brace that opens a
 * type, such as `error{`, `struct {`, `union(enum) {` or
 * `packed struct(std.meta.Int(.unsigned, @bitSizeOf(u32))) {`.
 */
function opensType(before: string): boolean {
  return endsWithKeyword(before, typeKeywordAtEnd);
}

// A labeled block, such as `blk: { break :blk u8; }` or `@"blk": {`, whose
// name in quotes is spaces in a line's code, a comptime block, and a switch,
// such as `switch (T) {`, are expressions, so in a return type a brace of
// theirs is not the body's.
const blockExpressionAtEnd = /(?:(?:\b[A-Za-z_][A-Za-z0-9_]*|@)\s*:|\bcomptime)\s*$/;
const switchAtEnd = /\bswitch$/;

/** The part of a function signature read so far, from its name on. */
type Signature = {
  /** How deep the parentheses are, of the parameters and of `callconv(...)`. */
  parens: number;
  paramsClosed: boolean;
  /** How deep the braces of a type or a block in the return type are, such as `error{...}`. */
  typeBraces: number;
  /** The code after the parameters, to tell a type's brace from the body's. */
  afterParams: string;
};

/**
 * Reads one character of code as more of `signature`. Returns "body" for the
 * brace that opens the body, "prototype" for the `;` that ends a declaration
 * with no body, such as an `extern` one, and null for any other character. A
 * brace in a parameter type or in the return type is not the body's.
 */
function readSignatureCharacter(signature: Signature, character: string): "body" | "prototype" | null {
  if (signature.paramsClosed) signature.afterParams += character;
  if (character === "(") {
    signature.parens += 1;
  } else if (character === ")") {
    signature.parens -= 1;
    if (signature.parens === 0) signature.paramsClosed = true;
  } else if (signature.parens > 0) {
    return null;
  } else if (character === "{") {
    const before = signature.afterParams.slice(0, -1);
    if (
      signature.typeBraces === 0 && !opensType(before) && !blockExpressionAtEnd.test(before) &&
      !endsWithKeyword(before, switchAtEnd)
    ) return "body";
    signature.typeBraces += 1;
  } else if (character === "}") {
    signature.typeBraces = Math.max(0, signature.typeBraces - 1);
  } else if (character === ";" && signature.typeBraces === 0) {
    return "prototype";
  }
  return null;
}

/**
 * A function being read: its signature up to the brace that opens its body,
 * or up to the `;` of a prototype, then its body. A method of a struct in a
 * parameter's type or in the return type is a frame above its enclosing
 * signature, which reads on past the method as past any type's braces. A test
 * block is a frame with no signature, and no frame opens in it: the audit
 * skips test code.
 */
type Frame = {
  name: string;
  /** The signature read so far, or null once the body is open. */
  signature: Signature | null;
  /** The brace depth just outside the body, once the body is open. */
  depth: number;
  provenance: StdioProvenance;
  test: boolean;
};

/**
 * The file, or a type's braces. Zig reads a container's declarations in any
 * order, so the stdio names that it declares are visible in all of it, also
 * above them. An earlier walk of the file finds them (`containerStdio`).
 */
type Container = {
  /** Where its brace is, the same in each walk of the file. */
  key: string;
  provenance: StdioProvenance;
};

/**
 * A brace outside a function that opens no type, such as `blk: {` or
 * `comptime {`. A block's names are visible only below their declaration, as
 * a function's are, so a walk records them as it reads them.
 */
type Block = {
  provenance: StdioProvenance;
};

/** A stretch of a line, up to the next part, and what is open over it. */
type Part = {
  from: number;
  /** The functions open over it, the innermost last. */
  stack: Frame[];
  /** The containers open over it whose stdio names it can see, the file first. */
  containers: Container[];
  /** The blocks open over it, the innermost last. */
  blocks: Block[];
  /** The block whose own declarations it holds, or null when its innermost brace is not a block's. */
  block: Block | null;
  /** In a walk of `collectingNames`: the container whose own declarations it holds, or null in a body or a block. */
  declaresIn: Container | null;
};

/** Whether the brace that brought the depth down to `depth` closes the body of a frame. */
function closesBody(frames: Frame[], depth: number): boolean {
  for (let at = 0; at < frames.length; at += 1) {
    const frame = frames[at]!;
    if (frame.signature === null && depth <= frame.depth) return true;
  }
  return false;
}

function hasNames(provenance: StdioProvenance): boolean {
  return provenance.acquirers.size > 0 || provenance.handles.size > 0;
}

/**
 * The code since the last brace or `;` outside parentheses, so a type's
 * header can span lines, such as `packed struct(`, `u32` and `) {`, and how
 * deep its parentheses are.
 */
class TypeHeader {
  text = "";
  private parens = 0;

  /** Reads `code` from `from` up to `to`. */
  read(code: string, from: number, to: number): void {
    let start = from;
    for (let at = from; at < to; at += 1) {
      if (code[at] === "(") this.parens += 1;
      else if (code[at] === ")") this.parens = Math.max(0, this.parens - 1);
      else if (code[at] === ";" && this.parens === 0) start = at + 1;
    }
    this.text = start === from ? this.text + code.slice(from, to) : code.slice(start, to);
  }

  /** Reads a brace, which ends the header outside parentheses. */
  brace(brace: string): void {
    this.text = this.parens === 0 ? "" : this.text + brace;
  }
}

/**
 * What a walk of a file reads containers for. `collectingNames` finds the
 * stdio names each container declares (`containerStdio`): every container
 * ends a part, and each part names the container whose declarations it holds.
 * `scanningSites` finds the sites, with the names that walk found
 * (`scanFile`): only a container with names ends a part, no part declares,
 * and a file with no names keeps no braces.
 */
type ContainerReading = {
  tracks: (seeds: Map<string, StdioProvenance>) => boolean;
  endsPart: (container: Container) => boolean;
  /** The container whose declarations a part holds, by its innermost open brace, which is undefined at the file's level. */
  declaresIn: (innermost: Container | Block | null | undefined, file: Container) => Container | null;
};

const collectingNames: ContainerReading = {
  tracks: () => true,
  endsPart: () => true,
  declaresIn: (innermost, file) => (innermost === undefined ? file : innermost !== null && "key" in innermost ? innermost : null),
};

const scanningSites: ContainerReading = {
  tracks: (seeds) => seeds.size > 0,
  endsPart: (container) => hasNames(container.provenance),
  declaresIn: () => null,
};

type Visit = (index: number, code: string, part: Part) => void;

/**
 * Walks the lines of a file column by column, and hands each part of each
 * line's code (`codes`, by `codeText`) to `visit` with what is open over it.
 * Every `fn` starts a frame at its column, and every signature still open
 * reads each character from there on, so an enclosing one counts the
 * parentheses and braces of a method in its types. The words of `pub fn name`
 * change no signature, so a new one reads them too. A body ends at the brace
 * that closes it, and a prototype at its `;`. A container opens at a type's
 * brace, whose header can span lines and holds no test code, and a block at
 * any other brace outside a function. A test block in a signature's type is
 * skipped too.
 *
 * A part ends where the innermost function changes, where a container that
 * `reading` says ends a part opens or closes, where a block opens or closes
 * or its innermost brace stops or starts being a block's, and where the
 * container it declares in changes. `seeds` holds the names each container
 * declares, by its key. A part with no text and a part of test code are not
 * visited, and a visit must not keep its part.
 */
function walkLines(
  lines: string[],
  codes: string[],
  seeds: Map<string, StdioProvenance>,
  reading: ContainerReading,
  visit: Visit,
): void {
  const walker = new LineWalker(seeds, reading, visit);
  for (let index = 0; index < lines.length; index += 1) walker.walkLine(index, lines[index]!, codes[index]!);
}

/** What is open at a column of a file, and the parts of the line being walked (`walkLines`). */
class LineWalker {
  private readonly seeds: Map<string, StdioProvenance>;
  private readonly reading: ContainerReading;
  private readonly visit: Visit;
  /** Whether the walk keeps the braces, the containers, the blocks and the type header. */
  private readonly tracking: boolean;
  private readonly file: Container;
  private depth = 0;
  /**
   * For each open brace, the container or block it opens, or null for a
   * function's brace or a test's; kept only when `tracking`.
   */
  private readonly braces: Array<Container | Block | null> = [];
  // `frames`, `containers` and `blocks` get a new array at each change, so a part keeps its own.
  private containers: Container[];
  private blocks: Block[] = [];
  private frames: Frame[] = [];
  /** Whether a frame's signature is still open. */
  private signatureOpen = false;
  private readonly header = new TypeHeader();
  /** Where in the line being walked the header reads on from. */
  private headerFrom = 0;
  /** A line's parts once one changes, and the part being read. */
  private parts: Part[] | null = null;
  private current: Part;
  /** The one part of a line that changes nothing open. */
  private readonly whole: Part;

  constructor(seeds: Map<string, StdioProvenance>, reading: ContainerReading, visit: Visit) {
    this.seeds = seeds;
    this.reading = reading;
    this.visit = visit;
    this.tracking = reading.tracks(seeds);
    this.file = this.container("file");
    this.containers = [this.file];
    this.current = { from: 0, stack: this.frames, containers: this.containers, blocks: this.blocks, block: null, declaresIn: null };
    this.whole = { from: 0, stack: this.frames, containers: this.containers, blocks: this.blocks, block: null, declaresIn: null };
  }

  /** Walks the line at `index`, whose code is `code`, and visits its parts. */
  walkLine(index: number, line: string, code: string): void {
    if (this.countTestBraces(code)) return;
    // A line with no `fn`, no brace, and no signature open changes nothing
    // open, so it is one part.
    const starts = code.includes("fn") ? [...code.matchAll(functionStarts)] : [];
    if (!this.signatureOpen && starts.length === 0 && !code.includes("{") && !code.includes("}")) {
      this.visitWhole(index, code);
      return;
    }
    this.stepColumns(index, line, code, starts);
    this.endLine(code);
    this.visitParts(index, code);
  }

  /**
   * Test code is not visited, and only a closing brace can end a test block,
   * so a line in one with no closing brace only counts its braces. A
   * signature still open reads every brace of a test in its types.
   */
  private countTestBraces(code: string): boolean {
    if (this.signatureOpen || !this.inTest() || code.includes("}")) return false;
    for (let column = code.indexOf("{"); column >= 0; column = code.indexOf("{", column + 1)) {
      this.depth += 1;
      if (this.tracking) this.braces.push(null);
    }
    return true;
  }

  private visitWhole(index: number, code: string): void {
    if (!/\S/.test(code)) return;
    if (this.tracking) this.header.read(`${code} `, 0, code.length + 1);
    const whole = this.whole;
    whole.stack = this.frames;
    whole.containers = this.containers;
    whole.blocks = this.blocks;
    whole.block = this.blockIn();
    whole.declaresIn = this.declaresIn();
    this.visit(index, code, whole);
  }

  private stepColumns(index: number, line: string, code: string, starts: RegExpMatchArray[]): void {
    const testBraces = code.includes("test")
      ? [...code.matchAll(testStarts)].map((match) => (match.index ?? 0) + match[0].length - 1)
      : [];
    this.parts = null;
    this.current = {
      from: 0,
      stack: this.frames,
      containers: this.containers,
      blocks: this.blocks,
      block: this.blockIn(),
      declaresIn: this.declaresIn(),
    };
    this.headerFrom = 0;
    let nextStart = 0;
    let nextTest = 0;
    for (let column = 0; column < code.length; column += 1) {
      if (nextStart < starts.length && column === starts[nextStart]!.index) {
        this.openFunction(starts[nextStart]!, line, column);
        nextStart += 1;
      }
      if (nextTest < testBraces.length && column === testBraces[nextTest]) {
        nextTest += 1;
        this.openTest(code, column);
      }
      const opensBody = this.signatureOpen && this.readSignatures(code[column]!, column);
      const character = code.charCodeAt(column);
      if (character === openBrace) this.openBrace(index, code, column, opensBody);
      else if (character === closeBrace) this.closeBrace(code, column);
    }
  }

  /** Starts a frame for the `fn` at `column`, but none in a test block. */
  private openFunction(start: RegExpMatchArray, line: string, column: number): void {
    if (this.inTest()) return;
    // Only a type in a signature can hold a function, so a signature left
    // open outside one was misread, and the new function replaces it.
    const signature = this.frames.at(-1)?.signature;
    if (signature && signature.parens === 0 && signature.typeBraces === 0) this.frames = this.frames.slice(0, -1);
    this.frames = [...this.frames, {
      name: declaredName(start, line),
      signature: { parens: 0, paramsClosed: false, typeBraces: 0, afterParams: "" },
      depth: 0,
      provenance: emptyProvenance(),
      test: false,
    }];
    this.signatureOpen = true;
    this.mark(column);
  }

  /** Opens a test block at its brace, at `column`, but none in another one. */
  private openTest(code: string, column: number): void {
    if (this.inTest()) return;
    // A test's code is no part of a type's header, so the header reads up to
    // the test's brace, then on after the brace that closes it.
    if (this.tracking) {
      this.header.read(code, this.headerFrom, column);
      this.headerFrom = column;
    }
    this.frames = [...this.frames, { name: "<test>", signature: null, depth: this.depth, provenance: emptyProvenance(), test: true }];
    this.mark(column);
  }

  /** Reads `character` as more of each open signature; true when it opens a body. */
  private readSignatures(character: string, column: number): boolean {
    let opensBody = false;
    const reader = this.frames;
    for (let at = 0; at < reader.length; at += 1) {
      const frame = reader[at]!;
      if (frame.signature === null) continue;
      const read = readSignatureCharacter(frame.signature, character);
      if (read === "body") {
        frame.signature = null;
        frame.depth = this.depth;
        opensBody = true;
      } else if (read === "prototype") {
        this.frames = this.frames.filter((other) => other !== frame);
      }
    }
    this.signatureOpen = this.frames.some((frame) => frame.signature !== null);
    if (this.frames !== reader) this.mark(column + 1);
    return opensBody;
  }

  /** A brace opens what `opening` reads, and nothing in a test block, whose code is not visited. */
  private openBrace(index: number, code: string, column: number, opensBody: boolean): void {
    this.depth += 1;
    if (!this.tracking) return;
    const opened = this.inTest() ? null : this.opening(index, code, column, opensBody);
    this.headerFrom = column + 1;
    this.braces.push(opened);
    if (opened && "key" in opened) {
      // A container with no names changes nothing that a part can see.
      if (this.reading.endsPart(opened)) this.containers = [...this.containers, opened];
    } else if (opened) {
      this.blocks = [...this.blocks, opened];
    }
    this.mark(column + 1);
  }

  /** What the brace at `column` opens: a container after a type's header, a block outside a function, or nothing. */
  private opening(index: number, code: string, column: number, opensBody: boolean): Container | Block | null {
    this.header.read(code, this.headerFrom, column);
    let opened: Container | Block | null = null;
    if (!opensBody && opensType(this.header.text)) opened = this.container(`${index}:${column}`);
    else if (this.frames.length === 0) opened = { provenance: emptyProvenance() };
    this.header.brace("{");
    return opened;
  }

  /** A brace closes the innermost open brace, and the body or the test block it ends. */
  private closeBrace(code: string, column: number): void {
    this.depth -= 1;
    if (this.tracking) {
      if (!this.inTest()) {
        this.header.read(code, this.headerFrom, column);
        this.header.brace("}");
      }
      this.headerFrom = column + 1;
      const closed = this.braces.pop();
      if (closed && this.containers.at(-1) === closed) this.containers = this.containers.slice(0, -1);
      else if (closed && this.blocks.at(-1) === closed) this.blocks = this.blocks.slice(0, -1);
    }
    const depth = this.depth;
    if (closesBody(this.frames, depth)) {
      this.frames = this.frames.filter((frame) => frame.signature !== null || depth > frame.depth);
    }
    this.mark(column + 1);
  }

  /** After a line's last column, the header reads the line's end. */
  private endLine(code: string): void {
    if (this.tracking && !this.inTest()) this.header.read(`${code} `, this.headerFrom, code.length + 1);
    if (!this.signatureOpen) return;
    for (let at = 0; at < this.frames.length; at += 1) {
      const signature = this.frames[at]!.signature;
      // A line break parts two words as a space does, such as `packed` at the
      // end of a line and `struct` at the start of the next.
      if (signature?.paramsClosed) signature.afterParams += " ";
    }
  }

  /** Visits each part of the line that has text and is not test code. */
  private visitParts(index: number, code: string): void {
    const lineParts: Part[] = this.parts ?? [this.current];
    for (let at = 0; at < lineParts.length; at += 1) {
      const part = lineParts[at]!;
      const text = code.slice(part.from, lineParts[at + 1]?.from ?? code.length);
      if (part.stack.at(-1)?.test !== true && /\S/.test(text)) this.visit(index, text, part);
    }
  }

  private container(key: string): Container {
    return { key, provenance: this.seeds.get(key) ?? emptyProvenance() };
  }

  /** Whether the innermost frame is a test block, whose code the audit skips. */
  private inTest(): boolean {
    return this.frames.at(-1)?.test === true;
  }

  private declaresIn(): Container | null {
    return this.reading.declaresIn(this.braces.at(-1), this.file);
  }

  private blockIn(): Block | null {
    const open = this.braces.at(-1);
    return open && !("key" in open) ? open : null;
  }

  /** Ends the part being read at `from` when what is open over it changed. */
  private mark(from: number): void {
    const declares = this.declaresIn();
    const block = this.blockIn();
    const current = this.current;
    if (
      current.stack.at(-1) === this.frames.at(-1) && current.containers === this.containers &&
      current.blocks === this.blocks && current.block === block && current.declaresIn === declares
    ) {
      return;
    }
    if (current.from === from) {
      current.stack = this.frames;
      current.containers = this.containers;
      current.blocks = this.blocks;
      current.block = block;
      current.declaresIn = declares;
      return;
    }
    this.parts ??= [current];
    this.current = { from, stack: this.frames, containers: this.containers, blocks: this.blocks, block, declaresIn: declares };
    this.parts.push(this.current);
  }
}

const assignments = /\b(?:const|var)\s+([A-Za-z_][A-Za-z0-9_]*)(?:\s*:[^=;]+)?\s*=\s*([^;]+);/g;

/** The stdio names a part can see: its function's, every function's and container's around it, and the top level's. */
type VisibleStdio = {
  anyAcquirer: boolean;
  isAcquirer: (name: string) => boolean;
  isHandle: (name: string) => boolean;
};

function visibleStdio(scopes: StdioProvenance[]): VisibleStdio {
  return {
    anyAcquirer: scopes.some((scope) => scope.acquirers.size > 0),
    isAcquirer: (name) => scopes.some((scope) => scope.acquirers.has(name)),
    isHandle: (name) => scopes.some((scope) => scope.handles.has(name)),
  };
}

/**
 * The last name of `path`, such as `out` in `S.out`, `&out`, or `out.?`: a
 * pointer to a name, an optional's unwrap, and a pointer's dereference hold
 * what the name holds.
 */
function lastName(path: string): string {
  return path.replace(/^&/, "").replace(/(?:\.[?*])+$/, "").split(".").at(-1)!;
}

function callsAcquirer(code: string, visible: VisibleStdio): boolean {
  if (!visible.anyAcquirer) return false;
  for (const match of code.matchAll(/\b([A-Za-z_][A-Za-z0-9_.?*]*)\s*\(/g)) {
    if (visible.isAcquirer(lastName(match[1]!))) return true;
  }
  return false;
}

// Every stdio name comes from one of these, in the file's code. A pointer to
// an acquirer or a handle, such as `&std.Io.File.stdout`, holds what it holds.
const stdioFile = String.raw`std\.Io\.File\.(?:stdout|stderr)`;
const stdioAcquirer = new RegExp(`^&?${stdioFile}$`);
const stdioHandle = new RegExp(String.raw`^&?${stdioFile}\s*\(\s*\)$`);
// A name or a path, such as `out`, `self.stdout_file`, `out.?`, or `&out`,
// that an assignment reads.
const handlePath = /^&?[A-Za-z_][A-Za-z0-9_.?*]*$/;
// A call of a name or a path with no arguments, such as `S.out()`, or a
// pointer to its result, such as `&S.out()`.
const pathCall = /^&?([A-Za-z_][A-Za-z0-9_.?*]*)\s*\(\s*\)$/;
// The last name of a path that only a stdio handle has.
const stdioOnlyName = String.raw`(?:stdout|stderr)(?:_file)?`;
const stdioOnlyHandle = new RegExp(`^${stdioOnlyName}$`);
// An assignment of a path or a pointer to one whose last name, before any
// `.?` or `.*`, only a stdio handle has, such as `const h = stdout.*;` or
// `const p = &self.stdout_file;`: it gives a file with no stdio acquisition a
// stdio name.
const stdioNameAssignment = new RegExp(
  String.raw`=\s*&?(?:[A-Za-z_][A-Za-z0-9_.?*]*\.)?${stdioOnlyName}(?:\.[?*])*\s*;`,
);

/** Records the stdio name that `const target = expression;` makes in `scope`; true when it acquires stdio. */
function recordAssignment(
  target: string,
  expression: string,
  scope: StdioProvenance,
  visible: VisibleStdio,
): boolean {
  if (stdioAcquirer.test(expression)) {
    scope.acquirers.add(target);
    return true;
  }
  if (stdioHandle.test(expression)) {
    scope.handles.add(target);
    return true;
  }

  const called = pathCall.exec(expression)?.[1];
  if (called && visible.isAcquirer(lastName(called))) {
    scope.handles.add(target);
    return true;
  }

  if (!handlePath.test(expression)) return false;
  if (visible.isAcquirer(lastName(expression))) {
    scope.acquirers.add(target);
    return true;
  }
  if (namesStdioHandle(expression, visible)) {
    scope.handles.add(target);
  }
  return false;
}

/** Records each stdio name that the assignments in `code` make in `scope`; true when one acquires stdio. */
function recordStdioProvenance(
  code: string,
  scope: StdioProvenance,
  visible: VisibleStdio,
): boolean {
  if (!code.includes("=")) return false;
  let acquired = false;
  for (const match of code.matchAll(assignments)) {
    if (recordAssignment(match[1]!, match[2]!.trim(), scope, visible)) acquired = true;
  }
  return acquired;
}

/**
 * The code that each primitive needs. `detectPrimitives` reads code only
 * through this table, so code that matches none of it holds no primitive but
 * one through a stdio name, and only a file whose code acquires stdio or
 * assigns a handle that only stdio has (`stdioNameAssignment`) has stdio
 * names. The scan skips such code by `anyPrimitiveText`, so a primitive added
 * here is never skipped.
 */
const primitiveText = {
  stdioAcquisition: new RegExp(String.raw`${stdioFile}\b`),
  streamingWrite: /\.writeStreaming(?:All)?\(/,
  fixedDescriptor: /std\.posix\.(?:STDOUT|STDERR)_FILENO/,
  libcWrite: /std\.c\.write\(/,
  fdWrite: /\bwriteFdAll\(/,
  debugPrint: /std\.debug\.print\(/,
  bufferedWrite: /\bflush_writer\(/,
  bufferedAcquisition: /\.initStreaming\(\s*([A-Za-z_][A-Za-z0-9_.?*]*)/,
  writerDelegation: /\.(?:stdout|stderr)\s*=\s*&[A-Za-z_][A-Za-z0-9_.?*]*\.interface/,
};

// With no anchor, lookaround, `\B`, back reference, or flag, a pattern that
// matches a part of a line also matches the line's code, whose parts start
// and end next to a character that is not a word's.
for (const [name, pattern] of Object.entries(primitiveText)) {
  if (pattern.flags !== "" || /[\^$]|\\[Bk1-9]|\(\?<?[=!]/.test(pattern.source)) {
    throw new Error(`primitiveText.${name} must match in a line's code wherever it matches in a part of it`);
  }
}

const anyPrimitiveText = new RegExp(Object.values(primitiveText).map((pattern) => pattern.source).join("|"));
const streamingWrites = new RegExp(String.raw`([A-Za-z_][A-Za-z0-9_.?*]*)${primitiveText.streamingWrite.source}`, "g");
const bufferedAcquisitions = new RegExp(primitiveText.bufferedAcquisition.source, "g");

/**
 * Whether `path`, a name or a path such as `self.stdout_file` that a write or
 * a buffered writer takes, is a stdio handle: by its last name (`lastName`),
 * a handle the part can see or a name that only a stdio handle has.
 */
function namesStdioHandle(path: string, visible: VisibleStdio): boolean {
  const name = lastName(path);
  return visible.isHandle(name) || stdioOnlyHandle.test(name);
}

/**
 * The direct-write primitives in `code`, a part of a line: each kind once,
 * but a write to a stdio handle once for each call. An acquisition with a
 * write is one site, and so is a fixed descriptor with a write.
 */
function detectPrimitives(
  code: string,
  functionName: string,
  visible: VisibleStdio,
  aliasedAcquisition: boolean,
): string[] {
  const acquirerCall = callsAcquirer(code, visible);
  if (!aliasedAcquisition && !acquirerCall && !anyPrimitiveText.test(code)) return [];
  const primitives: string[] = [];
  const streamingWrite = primitiveText.streamingWrite.test(code);
  if (primitiveText.stdioAcquisition.test(code) || aliasedAcquisition || acquirerCall) {
    primitives.push(streamingWrite ? "stdio_acquisition_write" : "stdio_acquisition");
  } else if (streamingWrite) {
    for (const write of code.matchAll(streamingWrites)) {
      if (namesStdioHandle(write[1]!, visible)) primitives.push("stdio_write");
    }
  }

  const fixedDescriptor = primitiveText.fixedDescriptor.test(code);
  const libcWrite = primitiveText.libcWrite.test(code);
  const fdWrite = primitiveText.fdWrite.test(code);
  if (fixedDescriptor) primitives.push(libcWrite || fdWrite ? "fixed_fd_write" : "fixed_descriptor");
  if (primitiveText.debugPrint.test(code)) primitives.push("debug_print");
  if (!fixedDescriptor && libcWrite && functionName === "writeFdAll") primitives.push("raw_fd_write");
  if (!fixedDescriptor && fdWrite) primitives.push("delegated_fd_write");
  if (primitiveText.bufferedWrite.test(code)) primitives.push("buffered_stdio_write");

  // An ordinary file's buffered writer can come first on the line.
  const buffered = [...code.matchAll(bufferedAcquisitions)];
  if (buffered.some((call) => namesStdioHandle(call[1]!, visible))) primitives.push("buffered_stdio_acquisition");
  if (primitiveText.writerDelegation.test(code)) primitives.push("writer_delegation");
  return primitives;
}

const usedRules = new Set<AllowRule>();
/** The names of a rule's list that classified a site. */
const usedNames = new Map<AllowRule, Set<string>>();

function classify(path: string, functionName: string, primitive: string): Pick<Site, "category" | "reason"> {
  const match = allowlist.find((entry) =>
    entry.path === path &&
    entry.functionName.test(functionName) &&
    entry.primitive.test(primitive)
  );
  if (match) {
    usedRules.add(match);
    if (match.names) {
      const names = usedNames.get(match) ?? new Set<string>();
      names.add(functionName);
      usedNames.set(match, names);
    }
  }
  return match
    ? { category: match.category, reason: match.reason }
    : { category: "unclassified", reason: "no matching ownership exception" };
}

/** A part's function, and the stdio names it can see once it recorded its own. */
type PartScope = { functionName: string; visible: VisibleStdio; aliasedAcquisition: boolean };

function readPart(code: string, part: Part): PartScope {
  const frame = part.stack.at(-1);
  // A part of a signature belongs to its function, never to the top level.
  // A local struct's method can use a comptime name of any function or block
  // around it. A name declared outside a function and a block is its
  // container's, which `containerStdio` keeps for that container alone.
  const scopes: StdioProvenance[] = [];
  for (const container of part.containers) if (hasNames(container.provenance)) scopes.push(container.provenance);
  for (const open of part.blocks) scopes.push(open.provenance);
  for (const open of part.stack) scopes.push(open.provenance);
  const visible = visibleStdio(scopes);
  const aliasedAcquisition = recordStdioProvenance(
    code,
    frame?.provenance ?? part.block?.provenance ?? emptyProvenance(),
    visible,
  );
  return { functionName: frame?.name ?? "<top-level>", visible, aliasedAcquisition };
}

/** Whether two walks found the same stdio names, of each kind, in each container. */
function sameNames(found: Map<string, StdioProvenance>, seeds: Map<string, StdioProvenance>): boolean {
  const named = [...found].filter(([, names]) => hasNames(names));
  if (named.length !== [...seeds.values()].filter(hasNames).length) return false;
  const same = (a: Set<string>, b: Set<string>) => a.size === b.size && [...a].every((name) => b.has(name));
  return named.every(([key, names]) => {
    const seeded = seeds.get(key);
    return seeded !== undefined && same(names.acquirers, seeded.acquirers) && same(names.handles, seeded.handles);
  });
}

/**
 * The stdio names each container of a file declares, by its key. Each walk
 * sees the names the walk before it found, so a declaration that names one
 * below it is found in the next walk; the walks stop when one finds the same
 * names as the walk before it.
 */
function containerStdio(lines: string[], codes: string[]): Map<string, StdioProvenance> {
  let seeds = new Map<string, StdioProvenance>();
  for (;;) {
    const found = new Map<string, StdioProvenance>();
    walkLines(lines, codes, seeds, collectingNames, (_index, code, part) => {
      const scope = readPart(code, part);
      if (part.declaresIn === null) return;
      const key = part.declaresIn.key;
      const names = found.get(key) ?? emptyProvenance();
      found.set(key, names);
      recordStdioProvenance(code, names, scope.visible);
    });
    if (sameNames(found, seeds)) return found;
    seeds = found;
  }
}

function scanFile(root: string, path: string): Site[] {
  if (/(?:^|\/)[^/]*_tests\.zig$/.test(path)) return [];
  const lines = readFileSync(join(root, path), "utf8").split(/\r?\n/);
  const codes = lines.map(codeText);
  // Each part of a line is a part of its code, so a file whose code matches
  // no primitive's text holds no primitive (`primitiveText`).
  if (!codes.some((code) => anyPrimitiveText.test(code))) return [];
  const named = codes.some((code) => primitiveText.stdioAcquisition.test(code) || stdioNameAssignment.test(code));
  const seeds = named ? containerStdio(lines, codes) : new Map();
  const sites: Site[] = [];
  walkLines(lines, codes, seeds, scanningSites, (index, code, part) => {
    // With no stdio name in the file, only a primitive's text makes a site.
    if (!named && !anyPrimitiveText.test(code)) return;
    const scope = readPart(code, part);
    for (const primitive of detectPrimitives(code, scope.functionName, scope.visible, scope.aliasedAcquisition)) {
      sites.push({
        path,
        line: index + 1,
        functionName: scope.functionName,
        primitive,
        snippet: lines[index]!.trim(),
        ...classify(path, scope.functionName, primitive),
      });
    }
  });
  return sites;
}

function parseRepoRoot(): string {
  const index = process.argv.indexOf("--repo-root");
  return index >= 0 ? process.argv[index + 1] ?? "." : ".";
}

const root = parseRepoRoot();
const sites = listZigFiles(root).flatMap((path) => scanFile(root, path));
const failures = sites.filter((site) => site.category === "unclassified");
for (const site of failures) {
  console.error(
    `unclassified_direct_write ${site.path}:${site.line} ` +
      `function=${site.functionName} primitive=${site.primitive}: ${site.snippet}`,
  );
}
if (failures.length > 0) {
  throw new Error(`direct-write audit found ${failures.length} unclassified site(s)`);
}

// Every rule must classify a site in this repository, and so must every name
// of a rule that lists names. A rule or a name left behind by deleted code
// would otherwise quietly allow a later write in its place. A fixture tree
// holds only a few files, so this applies to the repository.
const repositoryRoot = join(import.meta.dir, "..", "..", "..");
if (realpathSync(root) === realpathSync(repositoryRoot)) {
  const { rules: unused, names: unusedNames } = unusedRuleFindings(allowlist, usedRules, usedNames);
  for (const entry of unused) {
    console.error(`unused_direct_write_rule ${entry.path} function=${entry.functionName.source}`);
  }
  for (const { entry, name } of unusedNames) {
    console.error(`unused_direct_write_rule_name ${entry.path} function=${name}`);
  }
  if (unused.length > 0) {
    throw new Error(`direct-write audit found ${unused.length} rule(s) that classify no site`);
  }
  if (unusedNames.length > 0) {
    throw new Error(`direct-write audit found ${unusedNames.length} rule name(s) that classify no site`);
  }
}

const frameCommits = sites.filter((site) => site.category === "frame_commit");
if (frameCommits.length !== 1) {
  console.error(`frame_commit expected=1 actual=${frameCommits.length}`);
  throw new Error("direct-write audit requires exactly one normal interactive frame commit");
}

if (process.argv.includes("--inventory")) {
  for (const site of sites) {
    if (site.category === "tests") continue;
    console.log(
      `direct_write path=${site.path} line=${site.line} function=${site.functionName} ` +
        `primitive=${site.primitive} category=${site.category} reason=${JSON.stringify(site.reason)}`,
    );
  }
}

console.log(
  `direct-write audit passed ${relative(process.cwd(), root) || "."} ` +
    `frame_commit=1 classified=${sites.length} unclassified=0`,
);
