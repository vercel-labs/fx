// A stdio MCP server whose tools are the entries in FX_MCP_TOOLS_FILE, a JSON
// array read at each tools/list, so a test can change the list, or its order,
// between runs. Each entry is a tool name string or a full tool definition object.
// Each tools/call goes to FX_MCP_CALL_LOG as one JSON line with the tool's name
// and arguments, and answers `RAN_<name>`. With FX_MCP_ANNOUNCE_ON_CHANGE set to
// 1, it says its list changed each time the file's bytes change, so fx reads the
// list again. With FX_MCP_LIST_RELEASE_PATH set, each tools/list waits until that
// file exists, so a test can hold the list. With FX_MCP_LIST_FAIL_FLAG_PATH set,
// tools/list returns JSON-RPC error -32000 (or a negative integer code written
// in that file, or an empty tool list when the file contains `empty`) while
// that file exists, unless a line
// in FX_MCP_LIST_RECOVER_TRACE_PATH contains every comma-separated token in
// FX_MCP_LIST_RECOVER_TRACE_TOKENS. With FX_MCP_LIST_LOG set, each tools/list
// response is logged as one JSON line with pid, ok, and optional error code.
import { appendFileSync, existsSync, readFileSync } from "node:fs";

const toolsFile = process.env.FX_MCP_TOOLS_FILE;
const callLog = process.env.FX_MCP_CALL_LOG;
const listLog = process.env.FX_MCP_LIST_LOG;
const listReleasePath = process.env.FX_MCP_LIST_RELEASE_PATH;
const listFailFlagPath = process.env.FX_MCP_LIST_FAIL_FLAG_PATH;
const listRecoverTracePath = process.env.FX_MCP_LIST_RECOVER_TRACE_PATH;
const listRecoverTokens = (process.env.FX_MCP_LIST_RECOVER_TRACE_TOKENS ?? "")
  .split(",")
  .filter(Boolean);
const pendingTimers = new Set();

function listRecovered() {
  if (!listRecoverTracePath || listRecoverTokens.length === 0 || !existsSync(listRecoverTracePath)) {
    return false;
  }
  return readFileSync(listRecoverTracePath, "utf8")
    .split("\n")
    .some((line) => listRecoverTokens.every((token) => line.includes(token)));
}

function logList(entry) {
  if (listLog) appendFileSync(listLog, `${JSON.stringify({ pid: process.pid, ...entry })}\n`);
}
if (process.env.FX_MCP_ANNOUNCE_ON_CHANGE === "1") {
  const read = () => {
    try {
      return readFileSync(toolsFile, "utf8");
    } catch {
      return "";
    }
  };
  let last = read();
  setInterval(() => {
    const now = read();
    if (now === last) return;
    last = now;
    send({ jsonrpc: "2.0", method: "notifications/tools/list_changed" });
  }, 50).unref();
}
let buffer = "";

function send(message) {
  process.stdout.write(`${JSON.stringify(message)}\n`);
}

process.stdin.on("end", () => {
  for (const timer of pendingTimers) clearTimeout(timer);
  pendingTimers.clear();
  process.stdin.pause();
});

process.stdin.on("data", (chunk) => {
  buffer += chunk.toString("utf8");
  let newline;
  while ((newline = buffer.indexOf("\n")) !== -1) {
    const line = buffer.slice(0, newline).trim();
    buffer = buffer.slice(newline + 1);
    if (line) handle(JSON.parse(line));
  }
});

function handle(message) {
  if (message.method === "server/discover") {
    send({ jsonrpc: "2.0", id: message.id, error: { code: -32601, message: "Method not found" } });
    return;
  }
  if (message.method === "initialize") {
    send({
      jsonrpc: "2.0",
      id: message.id,
      result: { protocolVersion: "2025-03-26", capabilities: { tools: {} }, serverInfo: { name: "listed-tools", version: "1.0.0" } },
    });
    return;
  }
  if (message.method === "tools/list") {
    if (listReleasePath && !existsSync(listReleasePath)) {
      const timer = setTimeout(() => {
        pendingTimers.delete(timer);
        handle(message);
      }, 25);
      pendingTimers.add(timer);
      return;
    }
    if (listFailFlagPath && existsSync(listFailFlagPath) && !listRecovered()) {
      const spec = readFileSync(listFailFlagPath, "utf8").trim();
      if (spec === "empty") {
        logList({ ok: true, empty: true });
        send({ jsonrpc: "2.0", id: message.id, result: { tools: [] } });
        return;
      }
      const parsedCode = /^-\d+$/.test(spec) ? Number(spec) : -32000;
      const code = Number.isSafeInteger(parsedCode) ? parsedCode : -32000;
      logList({ ok: false, code });
      send({ jsonrpc: "2.0", id: message.id, error: { code, message: "tool catalog unavailable" } });
      return;
    }
    const entries = JSON.parse(readFileSync(toolsFile, "utf8"));
    logList({ ok: true });
    send({
      jsonrpc: "2.0",
      id: message.id,
      result: {
        tools: entries.map((entry) =>
          typeof entry === "string"
            ? {
                name: entry,
                description: `The ${entry} tool of the listed-tools fixture`,
                inputSchema: { type: "object", properties: { text: { type: "string" } } },
              }
            : entry
        ),
      },
    });
    return;
  }
  if (message.method === "tools/call") {
    appendFileSync(callLog, `${JSON.stringify({ tool: message.params.name, arguments: message.params.arguments })}\n`);
    send({ jsonrpc: "2.0", id: message.id, result: { content: [{ type: "text", text: `RAN_${message.params.name}` }] } });
    return;
  }
  if (message.id !== undefined && message.method !== undefined) {
    send({ jsonrpc: "2.0", id: message.id, result: {} });
  }
}
