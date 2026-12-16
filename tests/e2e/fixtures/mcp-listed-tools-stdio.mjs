// A stdio MCP server whose tools are the names in FX_MCP_TOOLS_FILE, a JSON
// array read at each tools/list, so a test can change the list, or its order,
// between runs. Each tools/call goes to FX_MCP_CALL_LOG as one JSON line with
// the tool's name and arguments, and answers `RAN_<name>`. With
// FX_MCP_ANNOUNCE_ON_CHANGE set to 1, it says its list changed each time the
// file's bytes change, so fx reads the list again. With FX_MCP_LIST_RELEASE_PATH
// set, each tools/list waits until that file exists, so a test can hold the list.
import { appendFileSync, existsSync, readFileSync } from "node:fs";

const toolsFile = process.env.FX_MCP_TOOLS_FILE;
const callLog = process.env.FX_MCP_CALL_LOG;
const listReleasePath = process.env.FX_MCP_LIST_RELEASE_PATH;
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
      setTimeout(() => handle(message), 25);
      return;
    }
    const names = JSON.parse(readFileSync(toolsFile, "utf8"));
    send({
      jsonrpc: "2.0",
      id: message.id,
      result: {
        tools: names.map((name) => ({
          name,
          description: `The ${name} tool of the listed-tools fixture`,
          inputSchema: { type: "object", properties: { text: { type: "string" } } },
        })),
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
