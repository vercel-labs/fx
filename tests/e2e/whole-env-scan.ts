// Finds TmuxSession.create calls whose env is the whole environment that
// fxChildEnv(...) builds, for the check in tests/e2e/ci-shards.test.ts. It
// reads the source as text: it follows the env through variables, spreads,
// Object.assign, loops that copy Object.entries(...) into a variable, and the
// values and objects that functions of the same file return. It knows
// fxChildEnv by each name a file imports, destructures, or assigns it as, and
// through a namespace import. It does not follow function parameters, or
// functions that another file defines.

const KEYWORDS = new Set([
  "as", "async", "await", "delete", "false", "function", "in", "instanceof", "new", "null",
  "return", "satisfies", "this", "true", "typeof", "undefined", "void", "yield",
]);
const NAME = /[A-Za-z_$][\w$]*/y;
const MAX_DEPTH = 12;
// After these words a `/` starts a regular expression, not a division.
const REGEX_AFTER = new Set([
  "case", "delete", "do", "else", "in", "instanceof", "new", "of", "return", "throw", "typeof", "void", "yield",
]);

// `text` as a pattern that matches only itself. Names can hold `$`.
function escapeRegex(text: string): string {
  return text.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

// The source with comments, strings, template literals, and regular
// expressions blanked to spaces, so that brackets and names inside them are
// not read as code. Every offset and line break stays where it was.
function codeOnly(source: string): string {
  const out = source.split("");
  const blank = (from: number, to: number) => {
    for (let k = from; k < to; k += 1) if (out[k] !== "\n") out[k] = " ";
  };
  const quoteEnd = (start: number): number => {
    let j = start + 1;
    while (j < source.length && source[j] !== source[start] && source[j] !== "\n") j += source[j] === "\\" ? 2 : 1;
    return Math.min(j + 1, source.length);
  };
  const templateEnd = (start: number): number => {
    let j = start + 1;
    while (j < source.length) {
      const c = source[j];
      if (c === "\\") j += 2;
      else if (c === "`") return j + 1;
      else if (c === "$" && source[j + 1] === "{") j = substitutionEnd(j + 2);
      else j += 1;
    }
    return source.length;
  };
  const substitutionEnd = (start: number): number => {
    let depth = 0;
    let j = start;
    while (j < source.length) {
      const c = source[j];
      if (c === "`") j = templateEnd(j);
      else if (c === '"' || c === "'") j = quoteEnd(j);
      else if (c === "}" && depth === 0) return j + 1;
      else {
        if (c === "{") depth += 1;
        if (c === "}") depth -= 1;
        j += 1;
      }
    }
    return source.length;
  };
  // A `/` that starts a regular expression ends on the same line; one that
  // does not is a division.
  const regexEnd = (start: number): number => {
    let inClass = false;
    let j = start + 1;
    while (j < source.length && source[j] !== "\n") {
      const c = source[j];
      if (c === "\\") j += 2;
      else if (c === "/" && !inClass) {
        j += 1;
        while (j < source.length && /[a-z]/.test(source[j]!)) j += 1;
        return j;
      } else {
        if (c === "[") inClass = true;
        if (c === "]") inClass = false;
        j += 1;
      }
    }
    return -1;
  };
  // The word that ends before `at`, past blanks, or "" when the code there
  // does not end with a word or ends with a property such as `x.return`.
  const wordBefore = (at: number): string => {
    let j = at - 1;
    while (j >= 0 && /\s/.test(out[j]!)) j -= 1;
    const end = j + 1;
    while (j >= 0 && /[\w$]/.test(out[j]!)) j -= 1;
    return out[j] === "." ? "" : out.slice(j + 1, end).join("");
  };
  let last = "";
  let i = 0;
  while (i < source.length) {
    const c = source[i]!;
    const next = source[i + 1];
    let end = -1;
    let literal = false;
    if (c === "/" && next === "/") {
      const lineEnd = source.indexOf("\n", i);
      end = lineEnd < 0 ? source.length : lineEnd;
    } else if (c === "/" && next === "*") {
      const commentEnd = source.indexOf("*/", i + 2);
      end = commentEnd < 0 ? source.length : commentEnd + 2;
    } else if (c === '"' || c === "'") {
      end = quoteEnd(i);
      literal = true;
    } else if (c === "`") {
      end = templateEnd(i);
      literal = true;
    } else if (c === "/" && (last === "" || "(,=:[!&|?{};".includes(last) || (/[\w$]/.test(last) && REGEX_AFTER.has(wordBefore(i))))) {
      end = regexEnd(i);
      literal = end >= 0;
    }
    if (end >= 0) {
      blank(i, end);
      if (literal) last = '"';
      i = end;
      continue;
    }
    if (!/\s/.test(c)) last = c;
    i += 1;
  }
  return out.join("");
}

// A pattern for a call of fxChildEnv in `code`: by its own name, also as a
// namespace member such as `helpers.fxChildEnv(`, or by a name the file
// imports (`fxChildEnv as name`), destructures (`{ fxChildEnv: name }`), or
// assigns (`const name = fxChildEnv;`, also with a type) it as.
function fxChildEnvCall(code: string): RegExp {
  const aliases = new Set<string>();
  const collect = (list: string, entry: RegExp) => {
    for (const item of list.split(",")) {
      const match = entry.exec(item.trim());
      if (match) aliases.add(match[1]!);
    }
  };
  for (const match of code.matchAll(/\bimport\s+(?:type\s+)?\{([^}]*)\}/g)) {
    collect(match[1]!, /^fxChildEnv\s+as\s+([A-Za-z_$][\w$]*)$/);
  }
  for (const match of code.matchAll(/\b(?:const|let|var)\s*\{([^}]*)\}\s*=/g)) {
    collect(match[1]!, /^fxChildEnv\s*:\s*([A-Za-z_$][\w$]*)$/);
  }
  const assigned = /\b(?:const|let|var)\s+([A-Za-z_$][\w$]*)\s*(?::[^=;\n]+)?=\s*(?:[A-Za-z_$][\w$]*\.)?fxChildEnv\s*(?:[;\n]|$)/g;
  for (const match of code.matchAll(assigned)) aliases.add(match[1]!);
  const byAlias = [...aliases].map((name) => `|(?<![\\w$.])${escapeRegex(name)}\\s*\\(`).join("");
  return new RegExp(`(?<![\\w$])fxChildEnv\\s*\\(${byAlias}`);
}

// The 1-based lines of the TmuxSession.create calls in `source` whose env
// holds the whole environment that fxChildEnv(...) builds.
export function wholeEnvTmuxLines(source: string): number[] {
  const code = codeOnly(source);
  const callsFxChildEnv = fxChildEnvCall(code);
  const closer = new Map<number, number>();
  const blocks: Array<[number, number]> = [];
  const open: number[] = [];
  for (let i = 0; i < code.length; i += 1) {
    const c = code[i]!;
    if (c === "(" || c === "[" || c === "{") open.push(i);
    if (c !== ")" && c !== "]" && c !== "}") continue;
    const start = open.at(-1);
    if (start === undefined || "([{".indexOf(code[start]!) !== ")]}".indexOf(c)) continue;
    open.pop();
    closer.set(start, i);
    if (c === "}") blocks.push([start, i]);
  }
  const skipSpace = (i: number) => {
    while (i < code.length && /\s/.test(code[i]!)) i += 1;
    return i;
  };
  const nameAt = (i: number): string | undefined => {
    NAME.lastIndex = i;
    return NAME.exec(code)?.[0];
  };
  // Where the expression that starts at `start` ends: at the first `,`, `;`,
  // or closing bracket outside brackets, or at a line break that does not
  // continue it.
  const expressionEnd = (start: number): number => {
    for (let i = start; i < code.length; i += 1) {
      const c = code[i]!;
      if (closer.has(i)) {
        i = closer.get(i)!;
        continue;
      }
      if (",;)]}".includes(c)) return i;
      if (c === "\n") {
        const before = code.slice(start, i).trimEnd().at(-1) ?? "";
        const after = code[skipSpace(i)] ?? "";
        if (!"=,(?:|&+-*/<>.".includes(before) && !".?:|&+-*/".includes(after)) return i;
      }
    }
    return code.length;
  };
  // The [start, end) ranges between the top-level commas inside the bracket
  // at `bracket`.
  const items = (bracket: number): Array<[number, number]> => {
    const close = closer.get(bracket)!;
    const out: Array<[number, number]> = [];
    let start = bracket + 1;
    for (let i = bracket + 1; i < close; i += 1) {
      if (closer.has(i)) {
        i = closer.get(i)!;
      } else if (code[i] === ",") {
        out.push([start, i]);
        start = i + 1;
      }
    }
    if (code.slice(start, close).trim() !== "") out.push([start, close]);
    return out;
  };
  const enclosingBlock = (at: number): [number, number] => {
    let best: [number, number] = [-1, code.length];
    for (const block of blocks) if (block[0] < at && at < block[1] && block[0] > best[0]) best = block;
    return best;
  };

  const visited = new Set<string>();
  let depth = 0;

  // Whether the value of the expression [start, end) holds the whole
  // environment, or, with `member`, whether its property `member` does.
  function whole(start: number, end: number, member: string | undefined): boolean {
    const key = `${start}:${end}:${member}`;
    if (visited.has(key) || depth >= MAX_DEPTH) return false;
    visited.add(key);
    depth += 1;
    try {
      const s = skipSpace(start);
      if (s >= end) return false;
      if (code[s] === "{" && (closer.get(s) ?? end) < end) return objectWhole(s, member);
      if (callsFxChildEnv.test(code.slice(s, end))) return true;
      for (let i = s; i < end; i += 1) {
        if (closer.has(i)) {
          const before = code.slice(s, i).trimEnd().at(-1) ?? "";
          const grouping = code[i] === "(" && !/[\w$)\]]/.test(before);
          if (grouping && whole(i + 1, closer.get(i)!, member)) return true;
          i = closer.get(i)!;
          continue;
        }
        const name = nameAt(i);
        const property = code[i - 1] === "." && !code.startsWith("...", i - 3);
        if (name === undefined || property || /[\w$]/.test(code[i - 1] ?? "")) continue;
        const at = i;
        const after = skipSpace(i + name.length);
        i += name.length - 1;
        if (KEYWORDS.has(name)) continue;
        // Object.assign(...) holds what any of its arguments holds.
        const assign = name === "Object" ? /^\.\s*assign\s*\(/.exec(code.slice(after, after + 32)) : null;
        const assignCall = assign ? after + assign[0].length - 1 : -1;
        if (assign && closer.has(assignCall)) {
          for (const [argStart, argEnd] of items(assignCall)) if (whole(argStart, argEnd, member)) return true;
          i = closer.get(assignCall)!;
          continue;
        }
        if (code[after] === "(") {
          if (callWhole(name, member)) return true;
          i = closer.get(after) ?? i;
        } else if (code[after] === "." || code.startsWith("?.", after)) {
          const prop = nameAt(skipSpace(after + (code[after] === "." ? 1 : 2)));
          if (prop !== undefined && nameWhole(name, at, prop)) return true;
        } else if (nameWhole(name, at, member)) {
          return true;
        }
      }
      return false;
    } finally {
      depth -= 1;
    }
  }

  function objectWhole(brace: number, member: string | undefined): boolean {
    for (const [start, end] of items(brace)) {
      const s = skipSpace(start);
      if (code.startsWith("...", s)) {
        if (whole(s + 3, end, member)) return true;
        continue;
      }
      if (member === undefined || nameAt(s) !== member) continue;
      const after = skipSpace(s + member.length);
      if (code[after] === ":") return whole(after + 1, end, undefined);
      if (after >= end) return nameWhole(member, s, undefined);
    }
    return false;
  }

  // Where the declaration whose name or pattern ends at `afterName` has the
  // `=` of its initializer, past any type annotation, or -1 when it has none:
  // the declaration ends first at `;`, at `,` or `)` outside brackets, or at
  // a line break that does not go on with its type.
  const initializerEquals = (afterName: number): number => {
    let angles = 0;
    for (let i = afterName; i < code.length; i += 1) {
      if (closer.has(i)) {
        i = closer.get(i)!;
        continue;
      }
      const c = code[i]!;
      if (c === ";" || c === ")" || (c === "," && angles === 0)) return -1;
      if (c === "<") angles += 1;
      if (c === ">" && code[i - 1] !== "=" && angles > 0) angles -= 1;
      if (c === "=" && !"=>".includes(code[i + 1]!) && !"=!<>".includes(code[i - 1]!)) return i;
      if (c === "\n" && angles === 0) {
        const before = code.slice(afterName, i).trimEnd().at(-1) ?? "";
        const next = skipSpace(i);
        const goesOn = (before !== "" && ":|&".includes(before)) ||
          (code[next] === "=" && code[next + 1] !== "=") || code[next] === "|" || code[next] === "&";
        if (!goesOn) return -1;
      }
    }
    return -1;
  };

  // Follows the declaration of `name` that `at` sees, and what the code after
  // it in its block puts into it before `at`.
  function nameWhole(name: string, at: number, member: string | undefined): boolean {
    const quoted = escapeRegex(name);
    // `init` is -1 for a declaration without an initializer, such as `let env;`.
    let found: { start: number; init: number; member: string | undefined } | undefined;
    for (const match of code.slice(0, at).matchAll(new RegExp(`\\b(?:const|let|var)\\s+(?:${quoted}(?![\\w$])|\\{)`, "g"))) {
      const index = match.index!;
      const [blockStart, blockEnd] = enclosingBlock(index);
      if (!(blockStart < at && at <= blockEnd)) continue;
      let afterName = index + match[0].length;
      let initMember = member;
      if (match[0].endsWith("{")) {
        const pattern = afterName - 1;
        const entry = items(pattern)
          .map(([a, b]) => code.slice(a, b).trim())
          .find((text) => text === name || new RegExp(`^[\\w$]+\\s*:\\s*${quoted}$`).test(text));
        if (entry === undefined) continue;
        initMember = entry.includes(":") ? entry.split(":")[0]!.trim() : name;
        afterName = (closer.get(pattern) ?? pattern) + 1;
      }
      const equals = initializerEquals(afterName);
      found = { start: index, init: equals < 0 ? -1 : equals + 1, member: initMember };
    }
    if (found === undefined) return false;
    if (found.init >= 0 && whole(found.init, expressionEnd(found.init), found.member)) return true;

    const base = found.start;
    const later = code.slice(base, Math.min(at, enclosingBlock(base)[1]));
    for (const match of later.matchAll(new RegExp(`Object\\.assign\\s*\\(\\s*${quoted}\\s*,`, "g"))) {
      const call = base + match.index! + match[0].indexOf("(");
      for (const [start, end] of items(call).slice(1)) if (whole(start, end, member)) return true;
    }
    for (const match of later.matchAll(new RegExp(`(?<![\\w$.])${quoted}\\s*=(?![=>])`, "g"))) {
      if (/\b(?:const|let|var)\s+$/.test(later.slice(0, match.index))) continue;
      const init = base + match.index! + match[0].length;
      if (whole(init, expressionEnd(init), member)) return true;
    }
    const copyLoop = /for\s*\(\s*(?:const|let)\s*\[\s*([A-Za-z_$][\w$]*)\s*,\s*[A-Za-z_$][\w$]*\s*\]\s*of\s*Object\.entries\s*\(/g;
    for (const match of later.matchAll(copyLoop)) {
      const header = base + match.index! + match[0].indexOf("(");
      const entriesCall = base + match.index! + match[0].length - 1;
      const headerEnd = closer.get(header);
      const entriesEnd = closer.get(entriesCall);
      if (headerEnd === undefined || entriesEnd === undefined) continue;
      const bodyStart = skipSpace(headerEnd + 1);
      const bodyEnd = code[bodyStart] === "{" ? closer.get(bodyStart) ?? code.length : expressionEnd(bodyStart);
      const copies = new RegExp(`(?<![\\w$.])${quoted}\\s*\\[\\s*${escapeRegex(match[1]!)}\\s*\\]\\s*=(?!=)`);
      if (copies.test(code.slice(bodyStart, bodyEnd + 1)) && whole(entriesCall + 1, entriesEnd, undefined)) return true;
    }
    return false;
  }

  // Whether a function of this file named `name` returns the whole
  // environment, or an object whose property `member` is one.
  function callWhole(name: string, member: string | undefined): boolean {
    const quoted = escapeRegex(name);
    const definition = new RegExp(
      `\\bfunction\\s*${quoted}(?![\\w$])\\s*(?:<[^>]*>)?\\s*\\(|\\b(?:const|let|var)\\s+${quoted}(?![\\w$])\\s*(?::[^=]+)?=\\s*(?:async\\s*)?(?:\\(|[A-Za-z_$][\\w$]*\\s*=>)`,
      "g",
    );
    for (const match of code.matchAll(definition)) {
      let i = match.index! + match[0].length - 1;
      if (code[i] === "(") i = closer.get(i) ?? i;
      // The body is the block after the parameters, or after `=>`, past a
      // return type that may itself be an object type.
      let body = skipSpace(i + 1);
      if (code[body] === ":") {
        body = skipSpace(body + 1);
        while (body < code.length && code[body] !== "{" && code[body] !== "=") {
          body = closer.has(body) ? closer.get(body)! + 1 : body + 1;
        }
        if (code[body] === "{" && code[skipSpace(closer.get(body)! + 1)] === "{") body = skipSpace(closer.get(body)! + 1);
      }
      if (code.startsWith("=>", body)) body = skipSpace(body + 2);
      if (code[body] !== "{") {
        if (whole(body, expressionEnd(body), member)) return true;
        continue;
      }
      const bodyEnd = closer.get(body) ?? code.length;
      for (const ret of code.slice(body, bodyEnd).matchAll(/\breturn\b/g)) {
        const start = body + ret.index! + "return".length;
        if (whole(start, expressionEnd(start), member)) return true;
      }
    }
    return false;
  }

  const lines: number[] = [];
  for (const call of code.matchAll(/TmuxSession\.create\s*\(/g)) {
    const args = call.index! + call[0].length - 1;
    const close = closer.get(args);
    if (close === undefined) continue;
    visited.clear();
    if (whole(args + 1, close, "env")) lines.push(source.slice(0, call.index!).split("\n").length);
  }
  return lines;
}
