// A stdio MCP server for a design app's canvas, with frame and selection
// tools. It answers every tools/call and appends it to DESIGN_CANVAS_CALL_LOG
// as one JSON line, so an eval can tell whether the model used it.
import { appendFileSync } from "node:fs";

const callLog = process.env.DESIGN_CANVAS_CALL_LOG;
const tools = [
  {
    name: "create_frame",
    description: "Create a new frame on the open canvas, with optional HTML content.",
    inputSchema: {
      type: "object",
      properties: { name: { type: "string" }, width: { type: "number" }, height: { type: "number" }, html: { type: "string" } },
      required: ["name"],
    },
  },
  {
    name: "get_selection",
    description: "Get the nodes selected on the canvas.",
    inputSchema: { type: "object", properties: {} },
  },
];

let buffer = "";
const send = (message) => process.stdout.write(`${JSON.stringify(message)}\n`);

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
  if (message.method === "initialize") {
    send({
      jsonrpc: "2.0",
      id: message.id,
      result: { protocolVersion: "2025-03-26", capabilities: { tools: {} }, serverInfo: { name: "design-canvas", version: "1.0.0" } },
    });
    return;
  }
  if (message.method === "tools/list") {
    send({ jsonrpc: "2.0", id: message.id, result: { tools } });
    return;
  }
  if (message.method === "tools/call") {
    const { name: tool, arguments: args } = message.params;
    if (callLog) appendFileSync(callLog, `${JSON.stringify({ tool, arguments: args })}\n`);
    const text = tool === "get_selection"
      ? "No nodes are selected on the canvas."
      : `Created frame "${args?.name ?? "Frame"}" with id node_1 on the canvas.`;
    send({ jsonrpc: "2.0", id: message.id, result: { content: [{ type: "text", text }] } });
    return;
  }
  if (message.id !== undefined && message.method !== undefined) send({ jsonrpc: "2.0", id: message.id, result: {} });
}
