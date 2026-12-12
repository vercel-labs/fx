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

function braceDelta(code: string): number {
  let delta = 0;
  for (let index = 0; index < code.length; index += 1) {
    const character = code.charCodeAt(index);
    if (character === openBrace) delta += 1;
    else if (character === closeBrace) delta -= 1;
  }
  return delta;
}

// Every function declaration on a line, with any of Zig's prefixes: `pub`,
// then `export`, `extern` and its library name, `inline` or `noinline`. A
// function type, such as `*const fn (u32) void`, has no name, so it is not one.
const functionStarts = /\b(?:pub\s+)?(?:(?:export|extern|inline|noinline)\s+)?fn\s+([A-Za-z_][A-Za-z0-9_]*)/g;

const typeKeywordAtEnd = /\b(?:error|struct|union|enum|opaque)$/;

/**
 * Whether `before`, the code before a brace, makes it a brace that opens a
 * type, such as `error{`, `struct {`, `union(enum) {` or
 * `packed struct(std.meta.Int(.unsigned, @bitSizeOf(u32))) {`: a type's
 * keyword, then its parentheses at any depth.
 */
function opensType(before: string): boolean {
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
  return typeKeywordAtEnd.test(before.slice(0, end));
}

/** The part of a function signature read so far, from its name on. */
type Signature = {
  /** How deep the parentheses are, of the parameters and of `callconv(...)`. */
  parens: number;
  paramsClosed: boolean;
  /** How deep the braces of a type in the return type are, such as `error{...}`. */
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
    if (signature.typeBraces === 0 && !opensType(signature.afterParams.slice(0, -1))) return "body";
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
 * signature, which reads on past the method as past any type's braces.
 */
type Frame = {
  name: string;
  /** The signature read so far, or null once the body is open. */
  signature: Signature | null;
  /** The column its signature reads from: after its name on its first line, 0 on the next ones. */
  readFrom: number;
  /** The brace depth just outside the body, once the body is open. */
  depth: number;
  provenance: StdioProvenance;
};

/** A stretch of a line, up to the next part, and the functions open over it, the innermost last. */
type Part = {
  from: number;
  stack: Frame[];
};

/** Whether the brace that brought the depth down to `depth` closes the body of a frame. */
function closesBody(frames: Frame[], depth: number): boolean {
  for (let at = 0; at < frames.length; at += 1) {
    const frame = frames[at]!;
    if (frame.signature === null && depth <= frame.depth) return true;
  }
  return false;
}

/**
 * Starts a part at `from` when the innermost function open there is not the
 * last part's. `parts` is null until the first change on a line, whose first
 * part has the stack the line started with, `atStart`. Returns the parts.
 */
function markPart(parts: Part[] | null, atStart: Frame[], from: number, frames: Frame[]): Part[] {
  const list = parts ?? [{ from: 0, stack: atStart }];
  const last = list.at(-1)!;
  if (last.stack.at(-1) === frames.at(-1)) return list;
  if (last.from === from) last.stack = frames;
  else list.push({ from, stack: frames });
  return list;
}

function assignment(line: string): { target: string; expression: string } | null {
  const match = /\b(?:const|var)\s+([A-Za-z_][A-Za-z0-9_]*)(?:\s*:[^=;]+)?\s*=\s*([^;]+);/.exec(line);
  return match ? { target: match[1]!, expression: match[2]!.trim() } : null;
}

/** The stdio names a line can see: its function's, every function's around it, and the top level's. */
type VisibleStdio = {
  isAcquirer: (name: string) => boolean;
  isHandle: (name: string) => boolean;
};

function visibleStdio(scopes: StdioProvenance[]): VisibleStdio {
  return {
    isAcquirer: (name) => scopes.some((scope) => scope.acquirers.has(name)),
    isHandle: (name) => scopes.some((scope) => scope.handles.has(name)),
  };
}

function callsVisibleName(
  line: string,
  isVisible: (name: string) => boolean,
): boolean {
  for (const match of line.matchAll(/\b([A-Za-z_][A-Za-z0-9_]*)\s*\(/g)) {
    if (isVisible(match[1]!)) return true;
  }
  return false;
}

/** Records a stdio name that `line` makes in `scope`, from the names in `visible`. */
function recordStdioProvenance(
  line: string,
  scope: StdioProvenance,
  visible: VisibleStdio,
): boolean {
  const value = assignment(line);
  if (!value) return false;

  if (/^std\.Io\.File\.(?:stdout|stderr)$/.test(value.expression)) {
    scope.acquirers.add(value.target);
    return true;
  }
  if (/^std\.Io\.File\.(?:stdout|stderr)\s*\(\s*\)$/.test(value.expression)) {
    scope.handles.add(value.target);
    return true;
  }

  const called = /^([A-Za-z_][A-Za-z0-9_]*)\s*\(\s*\)$/.exec(value.expression)?.[1];
  if (called && visible.isAcquirer(called)) {
    scope.handles.add(value.target);
    return true;
  }

  const source = /^([A-Za-z_][A-Za-z0-9_]*)$/.exec(value.expression)?.[1];
  if (!source) return false;
  if (visible.isAcquirer(source)) {
    scope.acquirers.add(value.target);
    return true;
  }
  if (visible.isHandle(source)) {
    scope.handles.add(value.target);
  }
  return false;
}

function detectPrimitive(
  path: string,
  line: string,
  functionName: string,
  isStdioAcquirer: (name: string) => boolean,
  isStdioHandle: (name: string) => boolean,
  aliasedAcquisition: boolean,
): string | null {
  const snippet = line.trim();

  const stdio = /std\.Io\.File\.(?:stdout|stderr)\b(?:\s*\(\s*\))?/.test(snippet);
  const acquirerCall = callsVisibleName(snippet, isStdioAcquirer);
  const streamingWrite = /\.writeStreaming(?:All)?\(/.test(snippet);
  if (stdio || aliasedAcquisition || acquirerCall) {
    return streamingWrite ? "stdio_acquisition_write" : "stdio_acquisition";
  }

  if (/std\.posix\.(?:STDOUT|STDERR)_FILENO/.test(snippet)) {
    return /std\.c\.write\(|\bwriteFdAll\(/.test(snippet)
      ? "fixed_fd_write"
      : "fixed_descriptor";
  }
  if (/std\.debug\.print\(/.test(snippet)) return "debug_print";
  if (/std\.c\.write\(/.test(snippet) && functionName === "writeFdAll") return "raw_fd_write";
  if (/\bwriteFdAll\(/.test(snippet)) return "delegated_fd_write";
  if (/\bflush_writer\(/.test(snippet)) return "buffered_stdio_write";

  if (/\.initStreaming\(/.test(snippet)) {
    const source = /\.initStreaming\(\s*([A-Za-z_][A-Za-z0-9_]*)/.exec(snippet)?.[1];
    if (source && isStdioHandle(source)) return "buffered_stdio_acquisition";
  }
  if (/\.(?:stdout|stderr)\s*=\s*&[A-Za-z_][A-Za-z0-9_.]*\.interface/.test(snippet)) {
    return "writer_delegation";
  }
  if (streamingWrite) {
    const receiver = /([A-Za-z_][A-Za-z0-9_.?]*)\.writeStreaming(?:All)?\(/.exec(snippet)?.[1];
    const name = receiver?.split(".").at(-1);
    if (name && (isStdioHandle(name) || /^(?:stdout|stderr|stdout_file|stderr_file)$/.test(name))) {
      return "stdio_write";
    }
  }
  return null;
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

function scanFile(root: string, path: string): Site[] {
  if (/(?:^|\/)[^/]*_tests\.zig$/.test(path)) return [];
  const lines = readFileSync(join(root, path), "utf8").split(/\r?\n/);
  const sites: Site[] = [];
  let depth = 0;
  let testDepth: number | null = null;
  const topLevel: StdioProvenance = { acquirers: new Set(), handles: new Set() };
  /** The functions being read, the innermost last. */
  let frames: Frame[] = [];
  /** Whether a frame's signature is still open. */
  let reading = false;

  /** Records the primitive in `text`, a part of the line at `index`, under the functions in `stack`. */
  const scanPart = (index: number, text: string, stack: Frame[]) => {
    // A part of a signature belongs to its function, never to the top level.
    const functionName = stack.at(-1)?.name ?? "<top-level>";
    const provenance = stack.at(-1)?.provenance ?? topLevel;
    // A local struct's method can use a comptime name of any function around it.
    const visible = visibleStdio([topLevel, ...stack.map((frame) => frame.provenance)]);
    const aliasedAcquisition = recordStdioProvenance(text, provenance, visible);

    const primitive = detectPrimitive(
      path,
      text,
      functionName,
      visible.isAcquirer,
      visible.isHandle,
      aliasedAcquisition,
    );
    if (primitive) {
      sites.push({
        path,
        line: index + 1,
        functionName,
        primitive,
        snippet: lines[index]!.trim(),
        ...classify(path, functionName, primitive),
      });
    }
  };

  for (let index = 0; index < lines.length; index += 1) {
    const line = lines[index]!;
    const code = codeText(line);
    if (testDepth === null && /^\s*test(?:\s+"(?:[^"\\]|\\.)*"|\s*)\s*\{/.test(line)) {
      testDepth = depth;
    }
    if (testDepth !== null) {
      depth += braceDelta(code);
      if (depth <= testDepth) testDepth = null;
      continue;
    }

    // The line is read column by column, and each part of it belongs to the
    // innermost function open over it. Every `fn` starts a frame at its
    // column, and every signature still open reads each character after it,
    // so an enclosing one counts the parentheses and braces of a method in its
    // types. A body ends at the brace that closes it, and a prototype at its `;`.
    // `frames` gets a new array at each change, so a part keeps its own stack.
    // A line with no `fn`, no brace, and no signature open changes no frame,
    // so it is scanned whole.
    const starts = code.includes("fn") ? [...code.matchAll(functionStarts)] : [];
    if (!reading && starts.length === 0 && !code.includes("{") && !code.includes("}")) {
      scanPart(index, line, frames);
      continue;
    }
    const atStart = frames;
    let parts: Part[] | null = null;
    let next = 0;
    let nextStart = starts.length > 0 ? starts[0]!.index : -1;
    for (let column = 0; column < code.length; column += 1) {
      if (column === nextStart) {
        const start = starts[next]!;
        next += 1;
        nextStart = next < starts.length ? starts[next]!.index : -1;
        // Only a type in a signature can hold a function, so a signature left
        // open outside one was misread, and the new function replaces it.
        const open = frames.at(-1)?.signature;
        if (open && open.parens === 0 && open.typeBraces === 0) frames = frames.slice(0, -1);
        frames = [...frames, {
          name: start[1]!,
          signature: { parens: 0, paramsClosed: false, typeBraces: 0, afterParams: "" },
          readFrom: column + start[0].length,
          depth: 0,
          provenance: { acquirers: new Set(), handles: new Set() },
        }];
        reading = true;
        parts = markPart(parts, atStart, column, frames);
      }
      const character = code.charCodeAt(column);
      if (reading) {
        const reader = frames;
        for (let at = 0; at < reader.length; at += 1) {
          const frame = reader[at]!;
          if (frame.signature === null || column < frame.readFrom) continue;
          const read = readSignatureCharacter(frame.signature, code[column]!);
          if (read === "body") {
            frame.signature = null;
            frame.depth = depth;
          } else if (read === "prototype") {
            frames = frames.filter((other) => other !== frame);
          }
        }
        reading = frames.some((frame) => frame.signature !== null);
        if (frames !== reader) parts = markPart(parts, atStart, column + 1, frames);
      }
      if (character === openBrace) {
        depth += 1;
      } else if (character === closeBrace) {
        depth -= 1;
        if (closesBody(frames, depth)) {
          frames = frames.filter((frame) => frame.signature !== null || depth > frame.depth);
          parts = markPart(parts, atStart, column + 1, frames);
        }
      }
    }
    if (reading || starts.length > 0) {
      for (let at = 0; at < frames.length; at += 1) {
        const frame = frames[at]!;
        // A line break parts two words as a space does, such as `packed` at
        // the end of a line and `struct` at the start of the next.
        if (frame.signature?.paramsClosed) frame.signature.afterParams += " ";
        frame.readFrom = 0;
      }
    }

    if (parts === null) {
      scanPart(index, line, atStart);
      continue;
    }
    for (let at = 0; at < parts.length; at += 1) {
      const part = parts[at]!;
      scanPart(index, line.slice(part.from, parts[at + 1]?.from ?? line.length), part.stack);
    }
  }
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
