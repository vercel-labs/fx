#!/usr/bin/env node
// Every JSON-RPC error code the SDK sends comes from one table,
// `rpcErrorCodes` in `sdk/engine.js`, and a code that ACP's schema defines
// keeps ACP's meaning there: its name is ACP's title, in camel case, such as
// `internalError` for "Internal error". No two names share a code. This is
// the rule `src/acp/jsonrpc.zig`'s test "an error code that ACP defines means
// in fx what ACP names it, and no two fx names share a code" checks for fx's
// own codes. An SDK module that writes a code of its own, as `code: -32000`,
// fails here too, since a bare number has no name to check.
//
//   node sdk/tests/test-rpc-error-codes.mjs
import { strict as assert } from "node:assert";
import { readdirSync, readFileSync } from "node:fs";
import { join, relative } from "node:path";
import { fileURLToPath } from "node:url";
import { rpcErrorCodes } from "../engine.js";

const sdkDir = fileURLToPath(new URL("..", import.meta.url));
const schemaPath = fileURLToPath(new URL("../../src/protocol/spec/acp/v1/schema.json", import.meta.url));

function camelCase(title) {
  return title
    .split(" ")
    .map((word, index) => (index === 0 ? word.toLowerCase() : word[0].toUpperCase() + word.slice(1).toLowerCase()))
    .join("");
}

const schema = JSON.parse(readFileSync(schemaPath, "utf8"));
const defined = new Map();
for (const entry of schema.$defs.ErrorCode.anyOf) {
  if (typeof entry.const === "number") defined.set(entry.const, entry.title);
}
assert.ok(defined.size > 0, "ACP's schema defines no error codes");

const seen = new Map();
for (const [name, code] of Object.entries(rpcErrorCodes)) {
  assert.ok(Number.isInteger(code), `${name} is not an integer code`);
  assert.equal(seen.get(code), undefined, `${name} and ${seen.get(code)} share the code ${code}`);
  seen.set(code, name);
  const title = defined.get(code);
  if (title !== undefined) assert.equal(name, camelCase(title), `${name} uses ${code}, which ACP defines as "${title}"`);
}

// Every module the SDK ships or runs, outside its tests, its terminal test
// folder, and installed or built packages.
const skipped = new Set(["tests", "node_modules", "dist", "node"]);
function sources(dir) {
  const found = [];
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const path = join(dir, entry.name);
    if (entry.isDirectory()) {
      if (!skipped.has(entry.name)) found.push(...sources(path));
    } else if (/\.(?:js|mjs|cjs)$/.test(entry.name)) {
      found.push(path);
    }
  }
  return found;
}
const literal = /\bcode\s*:\s*-3\d{4}\b/;
const written = [];
for (const path of sources(sdkDir)) {
  readFileSync(path, "utf8")
    .split("\n")
    .forEach((line, index) => {
      if (literal.test(line)) written.push(`${relative(sdkDir, path)}:${index + 1}: ${line.trim()}`);
    });
}
assert.deepEqual(written, [], "an SDK module writes a JSON-RPC error code of its own instead of taking it from rpcErrorCodes");

console.log(`rpc error codes passed: ${seen.size} SDK code(s), ${defined.size} ACP codes`);
