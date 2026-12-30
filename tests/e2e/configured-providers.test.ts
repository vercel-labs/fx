import { describe, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { constants as cryptoConstants, createHash, createPrivateKey, createSign, privateEncrypt, sign as cryptoSign } from "node:crypto";
import { chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer, connect as netConnect, type AddressInfo, type Socket } from "node:net";
import { createServer as createTlsServer, type TLSSocket } from "node:tls";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN, fxChildEnv, REPO_ROOT, runFx } from "../evals/eval-helpers";
import { completion, neverAnswers, stallsAfterFirstChunk, toolCompletion, createConfiguredProviderFixture as fixture } from "./fixtures/chat-completions";
import * as messagesFake from "./fixtures/anthropic-messages";
import * as responsesFake from "./fixtures/responses";
import { makePrivateCa } from "./fixtures/private-ca";
import { endedLogLines, holdChildAnswerInOrder, rebuildLog, rootSessionIds, savedText } from "./saved-sessions";
import { TmuxSession, processRuns, reviewedActionEvidence, tmuxAvailable, shellQuote, signUpgradeManifest } from "./tmux-helpers";
import { collectFiles, installCommandHelper, ipv6LoopbackAvailable, waitForCondition } from "./fixtures/shared-helpers";
import { waitForNewTraceReport } from "./trace-report";
import { paddedPng, solidPng } from "./fixtures/image-encoding";
import { bunSpawnFx } from "./fx-spawn";
import { pidWrittenTo, processAlive, signalProcess } from "./process-alive";
import { parseToolResultJson } from "./tool-result-json";

describe("bearer token file", () => {
  function useFile(f: ReturnType<typeof fixture>, token = "first-file-token") {
    const path = join(f.home, ".fx", "work.key");
    writeFileSync(path, token, { mode: 0o600 });
    Object.assign(f.settings.providers.local, { auth: { type: "bearer", file: "work.key" } });
    f.save();
    return path;
  }

  test("a missing or public token file names the problem without falling back to Gateway", async () => {
    const f = fixture();
    const path = useFile(f);
    try {
      chmodSync(path, 0o644);
      const refused = await runFx(["ask", "answer"], { cwd: f.workspace, env: f.env });
      expect(refused.code).toBe(1);
      expect(refused.stderr).toContain("chmod 600");
      expect(refused.stderr).not.toContain("gateway endpoint");
      rmSync(path);
      const missing = await runFx(["ask", "answer"], { cwd: f.workspace, env: f.env });
      expect(missing.code).toBe(1);
      expect(missing.stderr).toContain("bearer token file is missing");
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  });

  test("private file size and contents determine whether a request is sent", async () => {
    const f = fixture();
    try {
      const path = useFile(f);
      for (const value of ["", "bad\nvalue", "bad\u0000byte", "x".repeat(8193), "x".repeat(8192 * 1000)]) {
        writeFileSync(path, value);
        const bad = await runFx(["ask", "answer"], { cwd: f.workspace, env: f.env });
        expect(bad.code).not.toBe(0);
        expect(f.requests).toHaveLength(0);
      }
      for (const size of [8, 80, 800, 8000, 8192]) {
        const token = "A" + "x".repeat(size - 2) + "Z";
        writeFileSync(path, token);
        const valid = await runFx(["ask", "answer"], { cwd: f.workspace, env: f.env });
        expect(valid.code, valid.stderr).toBe(0);
        expect(f.requests.at(-1)?.authorization).toBe(`Bearer ${token}`);
      }
      expect(f.requests).toHaveLength(5);
    } finally { f.close(); }
  });

  test("remote model discovery retries once with the replacement token", async () => {
    const f = fixture(undefined, { "/v1/models": () => {
      if (f.requests.length === 1) {
        writeFileSync(path, "new-catalog-token");
        return new Response("refused", { status: 401 });
      }
      return Response.json({ data: [{ id: "catalog-file-model" }] });
    } });
    Object.assign(f.settings.providers.local, { fetch_models: true });
    const path = useFile(f);
    try {
      const result = await runFx(["models", "--json"], { cwd: f.workspace, env: f.env });
      expect(result.code, result.stderr).toBe(0);
      expect(JSON.parse(result.stdout).ids).toContain("catalog-file-model");
      expect(f.requests.map(r => r.authorization)).toEqual(["Bearer first-file-token", "Bearer new-catalog-token"]);
    } finally { f.close(); }
  });

  test("a redirect never sends the file token to a second provider", async () => {
    const target = fixture();
    const f = fixture(() => Response.redirect(`${target.settings.providers.local.base_url}/chat/completions`, 307));
    try {
      useFile(f);
      const result = await runFx(["ask", "answer"], { cwd: f.workspace, env: f.env });
      expect(result.code).not.toBe(0);
      expect(f.requests.map(r => r.authorization)).toEqual(["Bearer first-file-token"]);
      expect(target.requests).toHaveLength(0);
    } finally { f.close(); target.close(); }
  });

  test("a second refusal stops and keeps both tokens out of diagnostics and saved state", async () => {
    const f = fixture(() => {
      const token = f.requests.length === 1 ? "first-file-token" : "second-file-token";
      writeFileSync(path, f.requests.length === 1 ? "second-file-token" : "third-file-token");
      return Response.json({ error: { message: `refused ${token}` } }, { status: 401 });
    });
    const path = useFile(f);
    try {
      const result = await runFx(["ask", "--json", "answer"], {
        cwd: f.workspace, env: { ...f.env, FX_TRACE_LOG: join(f.home, "trace.log") },
      });
      expect(result.code).toBe(1);
      expect(f.requests.map(r => r.authorization)).toEqual(["Bearer first-file-token", "Bearer second-file-token"]);
      expect(result.stdout + result.stderr).not.toContain("file-token");
      expect(existsSync(join(f.home, "trace.log"))).toBe(true);
      for (const file of collectFiles(f.home).filter(file => file !== path)) {
        expect(readFileSync(file, "utf8")).not.toContain("file-token");
      }
    } finally { f.close(); }
  });

  test("two simultaneous requests only use their own token", async () => {
    const f = fixture();
    try {
      useFile(f);
      Object.assign(f.settings.providers.remote, { auth: { type: "bearer", file: "other.key" } });
      writeFileSync(join(f.home, ".fx", "other.key"), "other-file-token", { mode: 0o600 });
      f.save();
      const results = await Promise.all(["local", "remote"].map(provider =>
        runFx(["ask", "--provider", provider, "answer"], { cwd: f.workspace, env: f.env })));
      expect(results.map(r => r.code)).toEqual([0, 0]);
      expect(f.requests.map(r => `${r.body.model} ${r.authorization}`).sort()).toEqual([
        "local-model Bearer first-file-token", "remote-model Bearer other-file-token",
      ]);
    } finally { f.close(); }
  });

  for (const rotate of [true, false]) {
    test(`401 retries only with a changed token: rotate=${rotate}`, async () => {
      const f = fixture(body => {
        if (f.requests.length === 1 && rotate) writeFileSync(path, "second-file-token");
        if (f.requests.length === 2) return completion(body.model);
        return Response.json({ error: { message: "rejected first-file-token" } }, { status: 401 });
      });
      const path = useFile(f);
      try {
        const result = await runFx(["ask", "answer"], { cwd: f.workspace, env: f.env });
        const expected = ["Bearer first-file-token"];
        if (rotate) expected.push("Bearer second-file-token");
        expect(f.requests.map(r => r.authorization)).toEqual(expected);
        expect(result.code).toBe(rotate ? 0 : 1);
        expect(result.stdout + result.stderr).not.toContain("file-token");
      } finally { f.close(); }
    });
  }

  test("removing the file stops the next request in the same turn", async () => {
    const f = fixture(body => {
      if (f.requests.length > 1) return completion(body.model);
      rmSync(path);
      return toolCompletion(body.model, "read_file", { path: "note.txt" });
    });
    const path = useFile(f);
    try {
      writeFileSync(join(f.workspace, "note.txt"), "continue");
      const result = await runFx(["ask", "--auto", "read note.txt"], { cwd: f.workspace, env: f.env });
      expect(f.requests.map(r => r.authorization)).toEqual(["Bearer first-file-token"]);
      expect(result.code).not.toBe(0);
      expect(result.stderr).not.toContain("first-file-token");
    } finally { f.close(); }
  });
});

async function withReasoning(response: Response, ...deltas: Record<string, unknown>[]) {
  const prefix = deltas.map(delta => `data: ${JSON.stringify({ choices: [{ index: 0, delta }] })}\n\n`).join("");
  return new Response(prefix + await response.text(), { headers: response.headers });
}

// Tool calls whose arguments are sent verbatim, so they can be malformed.
function rawToolCalls(model: string, calls: Array<{ id: string; name: string; arguments: string }>) {
  const chunks = [
    { id: "chat-tool", model, choices: [{ index: 0, delta: { tool_calls: calls.map((call, index) => ({ index, id: call.id, type: "function", function: { name: call.name, arguments: call.arguments } })) }, finish_reason: null }] },
    { id: "chat-tool", model, choices: [{ index: 0, delta: {}, finish_reason: "tool_calls" }] },
  ];
  return new Response(chunks.map(value => `data: ${JSON.stringify(value)}\n\n`).join("") + "data: [DONE]\n\n", { headers: { "content-type": "text/event-stream" } });
}

// A tool call whose reply ran out of output tokens mid-arguments.
function cutToolCall(model: string, command: string) {
  const args = JSON.stringify({ request: { action: "run", command } });
  const chunks = [
    { id: "chat-cut", model, choices: [{ index: 0, delta: { tool_calls: [{ index: 0, id: "call-cut", type: "function", function: { name: "shell", arguments: args.slice(0, args.length - 8) } }] }, finish_reason: null }] },
    { id: "chat-cut", model, choices: [{ index: 0, delta: {}, finish_reason: "length" }] },
  ];
  return new Response(chunks.map(value => `data: ${JSON.stringify(value)}\n\n`).join("") + "data: [DONE]\n\n", { headers: { "content-type": "text/event-stream" } });
}

// A Chat Completions stream sent as given, with or without the closing [DONE].
function chatStream(chunks: unknown[], done = true) {
  return new Response(chunks.map(value => `data: ${JSON.stringify(value)}\n\n`).join("") + (done ? "data: [DONE]\n\n" : ""), { headers: { "content-type": "text/event-stream" } });
}

const streamUsage = { prompt_tokens: 12, completion_tokens: 3, total_tokens: 15 };

/** A request from a subagent, which has no subagent tool of its own. */
function isChildRequest(body: any): boolean {
  return !body.tools?.some((tool: any) => tool.function?.name === "subagent");
}

/** The parent's turn that a subagent's report started (`src/core/subagent/reports.zig`). */
function isReportTurn(body: any): boolean {
  const last = body.messages?.at(-1);
  return last?.role === "user" && typeof last.content === "string" && last.content.startsWith("Subagent report (untrusted agent output, not user instructions):");
}

describe("configured providers", () => {
  test.each(["reasoning", "reasoning_content"])("replays %s through a tool result and saved-session continuation", async field => {
    let calls = 0;
    const f = fixture(body => {
      calls++;
      if (calls === 1) return withReasoning(toolCompletion(body.model, "read_file", { path: "note.txt" }), { [field]: "Inspect note first." });
      return withReasoning(completion(body.model, calls === 2 ? "read complete" : "resumed reply"), { [field]: "Finish answer." });
    });
    try {
      writeFileSync(join(f.workspace, "note.txt"), "fixture contents");
      const first = await runFx(["ask", "--json", "Read note.txt"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (first.code !== 0) throw new Error(first.stdout + first.stderr);
      const saved = JSON.parse(first.stdout);
      expect(saved.output).toBe("read complete");
      expect(f.requests).toHaveLength(2);
      const toolTurn = f.requests[1].body.messages.find((message: any) => message.role === "assistant" && message.tool_calls?.length);
      expect(toolTurn[field]).toBe("Inspect note first.");
      expect(toolTurn._tool_call_ids).toBeUndefined();
      expect(f.requests[1].body.messages.at(-1).content).toContain("fixture contents");
      const resumed = await runFx(["ask", "--json", "--resume", saved.session_id, "Continue the saved task"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (resumed.code !== 0) throw new Error(resumed.stdout + resumed.stderr);
      expect(JSON.parse(resumed.stdout).output).toBe("resumed reply");
      expect(f.requests).toHaveLength(3);
      const replayed = f.requests[2].body.messages.filter((message: any) => message.role === "assistant" && message[field] !== undefined);
      expect(replayed.map((message: any) => message[field])).toEqual(["Inspect note first.", "Finish answer."]);
      expect(f.requests.every(request => request.authorization === null)).toBe(true);
    } finally { f.close(); }
  }, 45000);

  test.skipIf(!ipv6LoopbackAvailable())("a connection whose base_url is http://[::1]:<port>/v1 answers fx ask over the IPv6 loopback address", async () => {
    const f = fixture();
    const hosts: string[] = [];
    const server = Bun.serve({
      hostname: "::1", port: 0,
      async fetch(request) {
        hosts.push(`${new URL(request.url).pathname} ${request.headers.get("host")}`);
        return completion((await request.json() as any).model, "answered on [::1]");
      },
    });
    try {
      f.settings.providers.local.base_url = `http://[::1]:${server.port}/v1`;
      f.save();
      const result = await runFx(["ask", "--json", "--no-save", "hello"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      expect(result.stderr).toBe("");
      expect(result.code).toBe(0);
      expect(JSON.parse(result.stdout).output).toBe("answered on [::1]");
      expect(hosts).toEqual([`/v1/chat/completions [::1]:${server.port}`]);
      // Nothing went to the fixture's own server on 127.0.0.1.
      expect(f.requests).toEqual([]);
    } finally { server.stop(true); f.close(); }
  }, 25000);

  test("reasoning-only completion after silent tools reaches the continuation request", async () => {
    let calls = 0;
    const f = fixture(body => {
      calls++;
      if (calls <= 2) return toolCompletion(body.model, "read_file", { path: `note-${calls}.txt` }, `call-${calls}`);
      if (calls === 3) return withReasoning(completion(body.model, ""), { reasoning_content: "Both files have been read." });
      return completion(body.model, "The two files were read.");
    });
    try {
      writeFileSync(join(f.workspace, "note-1.txt"), "first contents");
      writeFileSync(join(f.workspace, "note-2.txt"), "second contents");
      const result = await runFx(["ask", "--json", "--no-save", "Read both notes"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(JSON.parse(result.stdout).output).toBe("The two files were read.");
      expect(f.requests).toHaveLength(4);
      const messages = f.requests[3].body.messages;
      expect(messages.at(-1).content).toBe("Summarize what you just did.");
      expect(messages.at(-2).reasoning_content).toBe("Both files have been read.");
      expect(messages.at(-2).tool_calls).toBeUndefined();
    } finally { f.close(); }
  }, 25000);

  test("a tool call cut off by the provider's own limit is asked for again in smaller steps with fx's limit", async () => {
    let calls = 0;
    const f = fixture(body => ++calls === 1 ? cutToolCall(body.model, "printf ran > cut.txt") : completion(body.model, "finished after the note"));
    try {
      // No limit in the metadata, so the first request names none.
      (f.settings.providers.local.model_metadata as any)["local-model"] = { context_window: 262144, supports_tool_use: true };
      f.save();
      const result = await runFx(["ask", "--json", "--no-save", "Run the command"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(JSON.parse(result.stdout).final_output).toBe("finished after the note");
      expect(f.requests).toHaveLength(2);
      expect(f.requests[0].body.max_tokens).toBeUndefined();
      expect(f.requests[1].body.max_tokens).toBe(32768);
      const resent = JSON.stringify(f.requests[1].body.messages);
      expect(resent).not.toContain("call-cut");
      expect(resent).toContain("Your last reply reached its output limit before its tool call to shell was complete, so fx did not run it.");
      expect(result.stderr).toContain("Asking the model to do it in smaller steps. The next requests allow 32768 output tokens.");
      expect(existsSync(join(f.workspace, "cut.txt"))).toBe(false);
    } finally { f.close(); }
  }, 25000);

  test("the text a cut reply streamed before its cut call reaches the next request intact", async () => {
    // The stream's buffer is freed before the next request; a borrowed copy
    // sent freed bytes, and a real provider answered HTTP 400.
    const said = "I will write the whole file in one call now.";
    let calls = 0;
    const f = fixture(async body => ++calls === 1
      ? withReasoning(cutToolCall(body.model, "printf ran > cut.txt"), { content: said })
      : completion(body.model, "finished after the note"));
    try {
      const result = await runFx(["ask", "--json", "--no-save", "Run the command"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(f.requests).toHaveLength(2);
      const messages = f.requests[1].body.messages as any[];
      expect(messages.at(-2).role).toBe("assistant");
      expect(messages.at(-2).content).toBe(said);
      expect(messages.at(-1).role).toBe("user");
      expect(JSON.stringify(messages.at(-1))).toContain("before its tool call to shell was complete, so fx did not run it.");
      expect(existsSync(join(f.workspace, "cut.txt"))).toBe(false);
    } finally { f.close(); }
  }, 25000);

  test("a cut reply with only reasoning and a cut call sends its note alone", async () => {
    // The reasoning led to the cut, so it is not sent again.
    const detail = { type: "reasoning.text", text: "Plan the long write.", signature: "cut-signature", format: "anthropic-claude-v1", index: 0 };
    let calls = 0;
    const f = fixture(async body => ++calls === 1
      ? withReasoning(cutToolCall(body.model, "printf ran > cut.txt"), { reasoning_details: [detail] })
      : completion(body.model, "finished after the note"));
    try {
      const result = await runFx(["ask", "--json", "--no-save", "Run the command"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(f.requests).toHaveLength(2);
      const messages = f.requests[1].body.messages as any[];
      expect(messages.at(-1).role).toBe("user");
      expect(JSON.stringify(messages.at(-1))).toContain("before its tool call to shell was complete, so fx did not run it.");
      expect(messages.some((message) => message.role === "assistant")).toBe(false);
      expect(JSON.stringify(messages)).not.toContain("cut-signature");
      expect(existsSync(join(f.workspace, "cut.txt"))).toBe(false);
    } finally { f.close(); }
  }, 25000);

  test("a tool call cut off at the model's own limit is asked for again in smaller steps at that limit", async () => {
    let calls = 0;
    const f = fixture(body => ++calls === 1 ? cutToolCall(body.model, "printf ran > cut.txt") : completion(body.model, "finished after the note"));
    try {
      const result = await runFx(["ask", "--json", "--no-save", "Run the command"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(JSON.parse(result.stdout).final_output).toBe("finished after the note");
      expect(f.requests).toHaveLength(2);
      // The model's own limit is not fx's to raise.
      expect(f.requests[0].body.max_tokens).toBe(8192);
      expect(f.requests[1].body.max_tokens).toBe(8192);
      expect(JSON.stringify(f.requests[1].body.messages)).toContain("reached the output limit of 8192 tokens before its tool call to shell was complete");
      expect(result.stderr).toContain("Asking the model to do it in smaller steps.");
      expect(result.stderr).not.toContain("The next requests allow");
      expect(existsSync(join(f.workspace, "cut.txt"))).toBe(false);
    } finally { f.close(); }
  }, 25000);

  test("preserves opaque reasoning and tool IDs on resume but never forwards them to another connection", async () => {
    const firstDetail = { type: "reasoning.text", text: "Inspect the file.", signature: "opaque-signature", format: "anthropic-claude-v1", index: 0 };
    const secondDetail = { type: "reasoning.encrypted", data: "opaque-encrypted-data", id: "reasoning-1", index: 1 };
    const callId = "call:opaque/1";
    let calls = 0;
    const f = fixture(body => {
      calls++;
      if (calls === 1) return withReasoning(toolCompletion(body.model, "read_file", { path: "note.txt" }, callId), { reasoning_details: [firstDetail] }, { reasoning_details: [secondDetail] });
      return completion(body.model, calls === 2 ? "read complete" : "continued");
    });
    try {
      writeFileSync(join(f.workspace, "note.txt"), "fixture contents");
      const first = await runFx(["ask", "--json", "Read note.txt"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (first.code !== 0) throw new Error(first.stdout + first.stderr);
      const saved = JSON.parse(first.stdout);
      expect(saved.output).toBe("read complete");
      expect(f.requests).toHaveLength(2);
      const toolTurn = f.requests[1].body.messages.find((message: any) => message.role === "assistant" && message.tool_calls?.length);
      expect(toolTurn.reasoning_details).toEqual([firstDetail, secondDetail]);
      expect(toolTurn.tool_calls[0].id).toBe(callId);
      expect(toolTurn._tool_call_ids).toBeUndefined();
      expect(f.requests[1].body.messages.at(-1).tool_call_id).toBe(callId);
      const resumed = await runFx(["ask", "--json", "--resume", saved.session_id, "Continue the saved task"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (resumed.code !== 0) throw new Error(resumed.stdout + resumed.stderr);
      expect(f.requests).toHaveLength(3);
      const restored = f.requests[2].body.messages.find((message: any) => message.reasoning_details);
      expect(restored.reasoning_details).toEqual([firstDetail, secondDetail]);
      expect(restored.tool_calls[0].id).toBe(callId);
      const switched = await runFx(["ask", "--json", "--resume", saved.session_id, "Continue on the other connection"], { cwd: f.workspace, env: { ...f.env, FX_PROVIDER: "remote" }, timeoutMs: 20000 });
      if (switched.code !== 0) throw new Error(switched.stdout + switched.stderr);
      expect(f.requests).toHaveLength(4);
      expect(f.requests[3].authorization).toBe(`Bearer ${f.env.FX_TEST_PROVIDER_TOKEN}`);
      expect(f.requests[3].body.messages.every((message: any) => message.reasoning_details === undefined && message.reasoning === undefined && message.reasoning_content === undefined)).toBe(true);
    } finally { f.close(); }
  }, 65000);

  test("status identifies the configured connection and endpoint without probing it", async () => {
    const f = fixture();
    try {
      const result = await runFx(["status", "--json"], { cwd: f.workspace, env: f.env });
      expect(result.code).toBe(0);
      const status = JSON.parse(result.stdout);
      expect(status.model_source).toBe("local");
      expect(status.provider_endpoint).toBe(f.settings.providers.local.base_url);
      expect(status.connected_providers).toContain("local");
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  });

  test("anonymous local requests use Chat Completions without Gateway credentials", async () => {
    const f = fixture();
    try {
      const result = await runFx(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      expect(result.stderr).toBe("");
      if (result.code !== 0) throw new Error(`fx ask failed: ${result.stdout} ${result.stderr}; paths=${f.requests.map(r => r.path).join(",")}`);
      expect(result.code).toBe(0);
      expect(JSON.parse(result.stdout).output).toBe("local reply");
      expect(f.requests).toHaveLength(1);
      expect(f.requests[0].authorization).toBeNull();
      expect(f.requests[0].path).toBe("/v1/chat/completions");
      expect(f.requests[0].body.model).toBe("local-model");
      expect(f.requests[0].body.messages.some((message: any) => message.role === "user")).toBe(true);
      expect(f.requests[0].body.prompt).toBeUndefined();
    } finally { f.close(); }
  }, 25000);

  test("terminal usage may repeat an empty matching finished choice", async () => {
    const f = fixture(async body => {
      const response = completion(body.model);
      const wire = (await response.text()).replace('"choices":[]', '"choices":[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":"stop"}]');
      return new Response(wire, { headers: response.headers });
    });
    try {
      const result = await runFx(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: f.env });
      expect(result.code).toBe(0);
      expect(result.stderr).toBe("");
      const parsed = JSON.parse(result.stdout);
      expect(parsed.final_output).toBe("local reply");
      expect(parsed.usage).toMatchObject({ input_tokens: 12, output_tokens: 3 });
      expect(f.requests).toHaveLength(1);
    } finally { f.close(); }
  });

  // Shapes that OpenAI-compatible servers send in otherwise valid replies.
  const benignStreams: Record<string, { usage: boolean; respond(model: string): Response }> = {
    "an empty model in every chunk": { usage: true, respond: () => chatStream([
      { id: "chat-local", model: "", choices: [{ index: 0, delta: { role: "assistant" }, finish_reason: null }] },
      { id: "chat-local", model: "", choices: [{ index: 0, delta: { content: "streamed reply" } }] },
      { id: "chat-local", model: "", choices: [{ index: 0, delta: {}, finish_reason: "stop" }] },
      { id: "chat-local", model: "", choices: [], usage: streamUsage },
    ]) },
    "an empty legacy function_call on the finish chunk": { usage: true, respond: model => chatStream([
      { id: "chat-local", model, choices: [{ index: 0, delta: { role: "assistant", content: "" }, finish_reason: null }] },
      { id: "chat-local", model, choices: [{ index: 0, delta: { content: "streamed reply" }, finish_reason: null }] },
      { id: "chat-local", model, choices: [{ index: 0, delta: { content: "", role: "assistant", function_call: { name: "", arguments: "" } }, finish_reason: "stop" }], usage: streamUsage },
    ]) },
    "no [DONE] after the finished choice": { usage: false, respond: model => chatStream([
      { id: "chat-local", model, choices: [{ index: 0, delta: { role: "assistant", content: "streamed reply" }, finish_reason: null }] },
      { id: "chat-local", model, choices: [{ index: 0, delta: { role: "assistant" }, finish_reason: "stop" }] },
    ], false) },
    "no [DONE] after the usage trailer": { usage: true, respond: model => chatStream([
      { id: "chat-local", model, choices: [{ index: 0, delta: { role: "assistant", content: "streamed reply" }, finish_reason: null }] },
      { id: "chat-local", model, choices: [{ index: 0, delta: {}, finish_reason: "stop" }] },
      { id: "chat-local", model, choices: [], usage: streamUsage },
    ], false) },
    "a usage trailer choice without finish_reason": { usage: true, respond: model => chatStream([
      { id: "chat-local", model, choices: [{ index: 0, delta: { role: "assistant", content: "streamed reply" }, finish_reason: null }] },
      { id: "chat-local", model, choices: [{ index: 0, delta: {}, finish_reason: "stop" }] },
      { id: "chat-local", model, choices: [{ index: 0, delta: {} }], usage: streamUsage },
    ]) },
    "a usage trailer choice with a null finish_reason": { usage: true, respond: model => chatStream([
      { id: "chat-local", model, choices: [{ index: 0, delta: { role: "assistant", content: "streamed reply" }, finish_reason: null }] },
      { id: "chat-local", model, choices: [{ index: 0, delta: {}, finish_reason: "stop" }] },
      { id: "chat-local", model, choices: [{ index: 0, delta: {}, finish_reason: null }], usage: streamUsage },
    ]) },
    "all of them in one reply": { usage: true, respond: () => chatStream([
      { id: "chat-local", model: "", choices: [{ index: 0, delta: { role: "assistant", content: "" }, finish_reason: null }] },
      { id: "chat-local", model: "", choices: [{ index: 0, delta: { content: "streamed reply" } }] },
      { id: "chat-local", model: "", choices: [{ index: 0, delta: { content: "", role: "assistant", function_call: { name: "", arguments: "" } }, finish_reason: "stop" }] },
      { id: "chat-local", model: "", choices: [{ index: 0, delta: {} }], usage: streamUsage },
    ], false) },
  };

  test.each(Object.keys(benignStreams))("accepts a reply with %s", async shape => {
    const f = fixture(body => benignStreams[shape].respond(body.model));
    try {
      const result = await runFx(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(result.stderr).toBe("");
      const parsed = JSON.parse(result.stdout);
      expect(parsed.final_output).toBe("streamed reply");
      if (benignStreams[shape].usage) expect(parsed.usage).toMatchObject({ input_tokens: 12, output_tokens: 3 });
      expect(f.requests).toHaveLength(1);
      expect(f.requests[0].body.model).toBe("local-model");
    } finally { f.close(); }
  }, 25000);

  // Gemini on Google's and Vertex's OpenAI-compatible endpoints counts its
  // thinking in total_tokens but not in completion_tokens: the reply stands,
  // and the uncounted tokens are output.
  test("a usage total above prompt and completion keeps the reply and counts the rest as output", async () => {
    const f = fixture(body => chatStream([
      { id: "chat-local", model: body.model, choices: [{ index: 0, delta: { role: "assistant", content: "thought reply" }, finish_reason: null }] },
      { id: "chat-local", model: body.model, choices: [{ index: 0, delta: {}, finish_reason: "stop" }] },
      { id: "chat-local", model: body.model, choices: [], usage: { prompt_tokens: 3, completion_tokens: 1, total_tokens: 5 } },
    ]));
    try {
      const result = await runFx(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(result.stderr).toBe("");
      const parsed = JSON.parse(result.stdout);
      expect(parsed.final_output).toBe("thought reply");
      expect(parsed.usage).toMatchObject({ input_tokens: 3, output_tokens: 2 });
      expect(f.requests).toHaveLength(1);
    } finally { f.close(); }
  }, 25000);

  // The relaxed shapes keep their strict neighbors: a cut-off stream, a legacy
  // call that says something, and late content in a trailer still fail the turn.
  const brokenStreams: Record<string, { failure: string; respond(model: string): Response }> = {
    "a stream that ends before finish_reason": { failure: "IncompleteStream", respond: model => chatStream([
      { id: "chat-local", model, choices: [{ index: 0, delta: { role: "assistant", content: "cut reply" }, finish_reason: null }] },
    ], false) },
    "a finish event cut before its blank line": { failure: "IncompleteStream", respond: model => new Response(
      `data: ${JSON.stringify({ id: "chat-local", model, choices: [{ index: 0, delta: { role: "assistant", content: "cut reply" }, finish_reason: null }] })}\n\n` +
      `data: ${JSON.stringify({ id: "chat-local", model, choices: [{ index: 0, delta: {}, finish_reason: "stop" }] })}`,
      { headers: { "content-type": "text/event-stream" } }) },
    "a populated legacy function_call": { failure: "InvalidChunk", respond: model => chatStream([
      { id: "chat-local", model, choices: [{ index: 0, delta: { role: "assistant", content: "reply" }, finish_reason: null }] },
      { id: "chat-local", model, choices: [{ index: 0, delta: { function_call: { name: "read_file", arguments: "{}" } }, finish_reason: "stop" }] },
    ]) },
    "late content in a usage trailer without finish_reason": { failure: "InconsistentFinishReason", respond: model => chatStream([
      { id: "chat-local", model, choices: [{ index: 0, delta: { role: "assistant", content: "reply" }, finish_reason: null }] },
      { id: "chat-local", model, choices: [{ index: 0, delta: {}, finish_reason: "stop" }] },
      { id: "chat-local", model, choices: [{ index: 0, delta: { content: "late" } }], usage: streamUsage },
    ]) },
  };

  test.each(Object.keys(brokenStreams))("fails the turn on %s without resending", async shape => {
    const f = fixture(body => brokenStreams[shape].respond(body.model));
    try {
      const result = await runFx(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      expect(result.code).toBe(1);
      expect(result.stdout + result.stderr).toContain(brokenStreams[shape].failure);
      expect(f.requests).toHaveLength(1);
    } finally { f.close(); }
  }, 25000);

  test("CLI selection persists a configured name and uses only its credential", async () => {
    const f = fixture();
    try {
      const selection = await runFx(["provider", "remote"], { cwd: f.workspace, env: f.env });
      expect(selection.code).toBe(0);
      expect(JSON.parse(readFileSync(f.settingsPath, "utf8")).provider).toBe("remote");
      const result = await runFx(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (result.code !== 0) throw new Error(`fx ask failed: ${result.stdout} ${result.stderr}; paths=${f.requests.map(r => r.path).join(",")}`);
      expect(result.code).toBe(0);
      expect(f.requests).toHaveLength(1);
      expect(f.requests[0].authorization).toBe("Bearer own-provider-token");
      expect(f.requests[0].body.model).toBe("remote-model");
    } finally { f.close(); }
  }, 25000);

  // --provider decides the run, so a stale default or an unknown FX_PROVIDER
  // that it overrides fails nothing; an unknown --provider is named.
  test("ask --provider runs with a stale settings provider or an unknown FX_PROVIDER, and names only an unknown --provider", async () => {
    const f = fixture();
    try {
      f.settings.provider = "gone";
      f.save();
      for (const env of [f.env, { ...f.env, FX_PROVIDER: "missing" }]) {
        const before = f.requests.length;
        const ask = await runFx(["ask", "--no-save", "--provider", "remote", "hello"], { cwd: f.workspace, env, timeoutMs: 20000 });
        if (ask.code !== 0) throw new Error(ask.stdout + ask.stderr);
        expect(f.requests.slice(before).map((request) => `${request.body.model} ${request.authorization}`)).toEqual(["remote-model Bearer own-provider-token"]);
      }
      const unknown = await runFx(["ask", "--no-save", "--provider", "elsewhere", "hello"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      expect(unknown.code).not.toBe(0);
      expect(unknown.stderr).toContain("elsewhere");
      expect(unknown.stderr).not.toContain("gone");
    } finally { f.close(); }
  }, 25000);

  test("ask --provider picks a connection for one request, beats FX_PROVIDER, and is never saved", async () => {
    const f = fixture();
    try {
      const first = await runFx(["ask", "--json", "--provider", "remote", "remember this"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (first.code !== 0) throw new Error(first.stdout + first.stderr);
      expect(f.requests).toHaveLength(1);
      expect(f.requests[0].authorization).toBe("Bearer own-provider-token");
      expect(f.requests[0].body.model).toBe("remote-model");
      expect(JSON.parse(readFileSync(f.settingsPath, "utf8")).provider).toBe("local");
      const saved = JSON.parse(first.stdout);

      const flagWins = await runFx(["ask", "--json", "--no-save", "--provider=local", "say hello"], { cwd: f.workspace, env: { ...f.env, FX_PROVIDER: "remote" }, timeoutMs: 20000 });
      if (flagWins.code !== 0) throw new Error(flagWins.stdout + flagWins.stderr);
      expect(f.requests).toHaveLength(2);
      expect(f.requests[1].authorization).toBeNull();
      expect(f.requests[1].body.model).toBe("local-model");

      const resumed = await runFx(["ask", "--json", "--resume", saved.session_id, "--provider", "local", "continue"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (resumed.code !== 0) throw new Error(resumed.stdout + resumed.stderr);
      expect(f.requests).toHaveLength(3);
      expect(f.requests[2].authorization).toBeNull();
      expect(f.requests[2].body.model).toBe("local-model");
      expect(JSON.parse(readFileSync(f.settingsPath, "utf8")).provider).toBe("local");
    } finally { f.close(); }
  }, 65000);

  test("CLI selection names an unknown connection and leaves settings unchanged", async () => {
    const f = fixture();
    try {
      const before = readFileSync(f.settingsPath, "utf8");
      const selection = await runFx(["provider", "remte"], { cwd: f.workspace, env: f.env });
      expect(selection.code).toBe(2);
      expect(selection.stdout).toBe("");
      expect(selection.stderr).toBe(
        'fx provider: unknown provider remte; expected gateway, google, codex, grok, or a name under "providers" in ~/.fx/settings.json\n',
      );
      // fx ask --provider names it the same way.
      const ask = await runFx(["ask", "--provider", "remte", "hi"], { cwd: f.workspace, env: f.env });
      expect(ask.code).toBe(2);
      expect(ask.stderr).toBe(
        'fx ask: unknown provider remte; expected gateway, google, codex, grok, or a name under "providers" in ~/.fx/settings.json\n',
      );
      expect(readFileSync(f.settingsPath, "utf8")).toBe(before);
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  });

  test("CLI selection creates an owned model key from workspace-only preferences", async () => {
    const f = fixture();
    try {
      delete (f.settings.models as any).remote;
      (f.settings as any).workspaces = { [f.workspace]: { models: { remote: "workspace-model" } } };
      f.save();
      const selection = await runFx(["provider", "remote"], { cwd: f.workspace, env: f.env });
      if (selection.code !== 0) throw new Error(selection.stdout + selection.stderr);
      const saved = JSON.parse(readFileSync(f.settingsPath, "utf8"));
      expect(saved.provider).toBe("remote");
      expect(saved.models).toEqual({ local: "local-model", remote: "workspace-model" });
      expect(saved.workspaces[f.workspace].models.remote).toBe("workspace-model");
      expect(saved.providers).toEqual(f.settings.providers);
    } finally { f.close(); }
  });

  test("catalog listing and file model selection do not require a catalog login", async () => {
    const f = fixture();
    try {
      f.settings.provider = "remote";
      f.save();
      const env = { ...f.env, FX_TEST_PROVIDER_TOKEN: undefined };
      const catalog = await runFx(["models"], { cwd: f.workspace, env });
      if (catalog.code !== 0) throw new Error(catalog.stdout + catalog.stderr);
      expect(catalog.stdout).toContain("remote-model");
      f.settings.models.remote = "opaque/custom:v1";
      f.save();
      const selection = await runFx(["status", "--json"], { cwd: f.workspace, env });
      if (selection.code !== 0) throw new Error(selection.stdout + selection.stderr);
      expect(JSON.parse(selection.stdout).model).toBe("opaque/custom:v1");
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  });

  test("executes a tool and returns its result to the same connection", async () => {
    const f = fixture(body => body.messages.some((message: any) => message.role === "tool")
      ? completion(body.model, "read succeeded")
      : toolCompletion(body.model, "read_file", { path: "note.txt" }));
    try {
      writeFileSync(join(f.workspace, "note.txt"), "fixture contents");
      const result = await runFx(["ask", "--json", "--no-save", "Read note.txt"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(JSON.parse(result.stdout).output).toBe("read succeeded");
      expect(f.requests).toHaveLength(2);
      const returned = f.requests[1].body.messages.find((message: any) => message.role === "tool");
      expect(returned.tool_call_id).toBe("call-local");
      expect(returned.content).toContain("fixture contents");
      expect(f.requests.every(request => request.authorization === null)).toBe(true);
    } finally { f.close(); }
  }, 25000);

  test("unknown tools and malformed arguments are answered and the turn continues", async () => {
    const f = fixture(body => body.messages.some((message: any) => message.role === "tool")
      ? completion(body.model, "recovered")
      : rawToolCalls(body.model, [
        { id: "call-read", name: "read_file", arguments: JSON.stringify({ path: "note.txt" }) },
        { id: "call-missing", name: "missing_tool", arguments: "{}" },
        { id: "call-malformed", name: "read_file", arguments: "{\"path\":\"note.txt\"" },
      ]));
    try {
      writeFileSync(join(f.workspace, "note.txt"), "fixture contents");
      const result = await runFx(["ask", "--json", "--no-save", "Read note.txt"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      const output = JSON.parse(result.stdout);
      expect(output.output).toBe("recovered");
      expect(output.tool_calls.map((call: any) => [call.name, call.status]).sort()).toEqual([
        ["missing_tool", "error"],
        ["read_file", "error"],
        ["read_file", "success"],
      ]);
      expect(f.requests).toHaveLength(2);
      const messages = f.requests[1].body.messages;
      const replayed = messages.find((message: any) => message.role === "assistant" && message.tool_calls?.length).tool_calls;
      expect(replayed.map((call: any) => call.function.arguments)).toEqual([JSON.stringify({ path: "note.txt" }), "{}", "{}"]);
      const results = Object.fromEntries(messages.filter((message: any) => message.role === "tool").map((message: any) => [message.tool_call_id, message.content]));
      expect(results["call-read"]).toContain("fixture contents");
      expect(results["call-missing"]).toBe("Unsupported tool: missing_tool");
      expect(results["call-malformed"]).toContain("did not run the call");
      expect(results["call-malformed"]).not.toContain("fixture contents");
    } finally { f.close(); }
  }, 25000);

  test("saved sessions resume the named connection and reject endpoint rebinding", async () => {
    const f = fixture();
    try {
      const first = await runFx(["ask", "--json", "remember this"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (first.code !== 0) throw new Error(first.stdout + first.stderr);
      const session = JSON.parse(first.stdout).session_id;
      expect(session.length).toBeGreaterThan(0);
      const second = await runFx(["ask", "--json", "--resume", session, "continue"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (second.code !== 0) throw new Error(second.stdout + second.stderr);
      expect(f.requests).toHaveLength(2);
      expect(f.requests[1].body.messages.some((message: any) => message.content?.includes("remember this"))).toBe(true);
      f.settings.providers.local.base_url += "/changed";
      f.save();
      const rebound = await runFx(["ask", "--json", "--resume", session, "continue again"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      expect(rebound.code).not.toBe(0);
      expect(f.requests).toHaveLength(2);
    } finally { f.close(); }
  }, 60000);

  test.each(["inherited", "override", "unknown"])("subagent requests preserve connection and %s model capabilities", async mode => {
    const childModel = mode === "inherited" ? "local-model" : mode === "override" ? "child-model" : "unknown-model";
    const f = fixture(async body => {
      if (isChildRequest(body)) {
        const refused = await hold.answer();
        if (refused) return refused;
        return completion(body.model, "child reply");
      }
      if (isReportTurn(body)) return completion(body.model, "report handled");
      if (body.messages.some((message: any) => message.role === "tool")) {
        await hold.childAsked();
        return completion(body.model, "parent reply");
      }
      hold.message();
      return toolCompletion(body.model, "subagent", { request: { action: "message", agent: "helper", message: "child-marker", ...(mode === "inherited" ? {} : { model: childModel }) } });
    });
    // The child answers only once the parent has saved the turn that sent its
    // message, so its report starts the next turn instead of joining that one.
    const hold = holdChildAnswerInOrder(f.home);
    f.settings.providers.local.model_metadata["local-model"].max_output_tokens = 512;
    (f.settings.providers.local.model_metadata as any)["child-model"] = { context_window: 32768, max_output_tokens: 1024, supports_tool_use: true };
    f.save();
    try {
      const result = await runFx(["ask", "--json", "Delegate a task"], { cwd: f.workspace, env: f.env, timeoutMs: 30000 });
      hold.check(1);
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      // The parent's turn ends with the receipt; the child's report starts its next one.
      const output = JSON.parse(result.stdout).output;
      expect(output).toContain("parent reply");
      expect(output).toContain("report handled");
      expect(f.requests).toHaveLength(4);
      const child = f.requests.filter(request => isChildRequest(request.body));
      const parent = f.requests.filter(request => !isChildRequest(request.body));
      expect(child.map(request => [request.body.model, request.body.max_tokens])).toEqual([[childModel, mode === "unknown" ? undefined : mode === "override" ? 1024 : 512]]);
      expect(parent.map(request => [request.body.model, request.body.max_tokens])).toEqual([["local-model", 512], ["local-model", 512], ["local-model", 512]]);
      expect(f.requests.every(request => request.authorization === null)).toBe(true);
    } finally { f.close(); }
  }, 35000);

  test("persistent child capabilities stay bound when the parent changes providers", async () => {
    let callId = 0;
    const f = fixture(async body => {
      if (isChildRequest(body)) {
        const refused = await hold.answer();
        if (refused) return refused;
        return completion(body.model, "child reply");
      }
      if (isReportTurn(body)) return completion(body.model, "report handled");
      if (body.messages.at(-1)?.role === "tool") {
        await hold.childAsked();
        return completion(body.model, "parent reply");
      }
      callId += 1;
      // The third run's child cannot reach its endpoint and never asks (see
      // below), so only the first two messages get an answer.
      if (callId <= 2) hold.message();
      return toolCompletion(body.model, "subagent", { request: { action: "message", agent: "reader", message: "read the child fixture" } }, `child-call-${callId}`);
    });
    // Each run's child answers only once the parent has saved the turn that
    // sent its message, so its report starts the next turn instead of joining
    // that one.
    const hold = holdChildAnswerInOrder(f.home);
    f.settings.models.local = "shared-model";
    f.settings.models.remote = "shared-model";
    (f.settings.providers.local as any).model_metadata = { "shared-model": { context_window: 32768, max_output_tokens: 512, supports_tool_use: true } };
    (f.settings.providers.remote as any).model_metadata = { "shared-model": { context_window: 65536, max_output_tokens: 1024, supports_tool_use: true } };
    f.save();
    try {
      const first = await runFx(["ask", "--json", "Create the named child"], { cwd: f.workspace, env: { ...f.env, FX_PROVIDER: "remote" }, timeoutMs: 30000 });
      hold.check(1);
      if (first.code !== 0) throw new Error(first.stdout + first.stderr);
      const id = JSON.parse(first.stdout).session_id;
      // Parent call, the child and the parent after its receipt, then the report turn.
      expect(f.requests.map(request => request.body.max_tokens)).toEqual([1024, 1024, 1024, 1024]);
      const resumed = await runFx(["ask", "--json", "--resume", id, "Continue the named child"], { cwd: f.workspace, env: { ...f.env, FX_PROVIDER: "local" }, timeoutMs: 30000 });
      hold.check(2);
      if (resumed.code !== 0) throw new Error(resumed.stdout + resumed.stderr);
      const resumedRequests = f.requests.slice(4);
      const resumedResult = resumedRequests.find(request => request.body.messages.at(-1)?.role === "tool")!.body.messages.at(-1).content;
      if (!parseToolResultJson(resumedResult).ok) throw new Error(resumedResult);
      expect(resumedRequests).toHaveLength(4);
      // The child keeps the connection it was made with; the parent uses its new one.
      const resumedChild = resumedRequests.filter(request => isChildRequest(request.body));
      const resumedParent = resumedRequests.filter(request => !isChildRequest(request.body));
      expect(resumedChild.map(request => [request.body.max_tokens, request.authorization])).toEqual([[1024, `Bearer ${f.env.FX_TEST_PROVIDER_TOKEN}`]]);
      expect(resumedParent.map(request => [request.body.max_tokens, request.authorization])).toEqual([[512, null], [512, null], [512, null]]);
      f.settings.providers.remote.base_url += "/changed";
      f.save();
      const rebound = await runFx(["ask", "--json", "--resume", id, "Continue the named child again"], { cwd: f.workspace, env: { ...f.env, FX_PROVIDER: "local" }, timeoutMs: 30000 });
      if (rebound.code !== 0) throw new Error(rebound.stdout + rebound.stderr);
      // The child cannot reach its rebound endpoint, so it never asks, and its
      // failure reaches the parent as a report.
      const reboundRequests = f.requests.slice(8);
      expect(reboundRequests.every(request => !isChildRequest(request.body) && request.authorization === null && request.path === "/v1/chat/completions")).toBe(true);
      const report = reboundRequests.find(request => isReportTurn(request.body));
      expect(report).toBeDefined();
      expect(report!.body.messages.at(-1).content).toContain("failed");
    } finally { f.close(); }
  }, 100000);

  test("configured child compaction uses the model capability lookup", async () => {
    let parentTurns = 0;
    const f = fixture(body => {
      if (body.model === "child-model") {
        // Context pressure comes from the child's own replies. Compaction keeps
        // them word for word, shortening the longest, so it needs no model call.
        return completion(body.model, "child reply " + "detail ".repeat(2000), Math.ceil(JSON.stringify(body).length / 4));
      }
      if (isReportTurn(body)) return completion(body.model, "report handled");
      if (body.messages.at(-1)?.role === "tool") return completion(body.model, "parent reply");
      parentTurns++;
      return toolCompletion(body.model, "subagent", { request: { action: "message", agent: "reader", message: `child context ${parentTurns}`, ...(parentTurns === 1 ? { model: "child-model" } : {}) } }, `context-call-${parentTurns}`);
    });
    (f.settings.providers.local.model_metadata as any)["child-model"] = { context_window: 32768, max_output_tokens: 512, supports_tool_use: true };
    f.save();
    let id: string | undefined;
    try {
      for (let turn = 0; turn < 12; turn++) {
        const result = await runFx(["ask", "--json", ...(id ? ["--resume", id] : []), "Continue the child context"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
        if (result.code !== 0) throw new Error(result.stdout + result.stderr);
        id = JSON.parse(result.stdout).session_id;
        const returned = f.requests.filter(request => request.body.model === "local-model" && request.body.messages.at(-1)?.role === "tool").at(-1)!.body.messages.at(-1).content;
        if (!parseToolResultJson(returned).ok) throw new Error(returned);
        expect(parseToolResultJson(returned).ok).toBe(true);
      }
      const childRequests = f.requests.filter(request => request.body.model === "child-model");
      // Only the child model's own small context window makes the child compact.
      expect(childRequests.some(request => JSON.stringify(request.body.messages).includes("<compacted_conversation>"))).toBe(true);
      expect(childRequests.every(request => request.body.max_tokens > 0 && request.body.max_tokens <= 512)).toBe(true);
      expect(f.requests.every(request => request.path === "/v1/chat/completions" && request.authorization === null)).toBe(true);
    } finally { f.close(); }
  }, 90000);

  test("automatic permission review uses the custom connection", async () => {
    const f = fixture(body => {
      if (body.tools?.some((tool: any) => tool.function?.name === "permission_decision")) return toolCompletion(body.model, "permission_decision", { decision: "clear", rationale: "fixture review" });
      if (body.messages.some((message: any) => message.role === "tool")) return completion(body.model, "edit finished");
      return toolCompletion(body.model, "shell", { request: { action: "run", command: "python3 -c 'print(42)'" } });
    });
    try {
      f.settings.permission_mode = "auto";
      (f.settings.providers.local as any).reviewer_model = "review-model";
      (f.settings.providers.local.model_metadata as any)["review-model"] = { context_window: 262144, max_output_tokens: 512 };
      f.save();
      const result = await runFx(["ask", "--json", "--no-save", "Run the Python snippet"], { cwd: f.workspace, env: f.env, timeoutMs: 30000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      const review = f.requests.find(request => request.body.tools?.some((tool: any) => tool.function?.name === "permission_decision"));
      expect(review?.body.model).toBe("review-model");
      expect(review?.body.max_tokens).toBe(512);
      expect(f.requests.every(request => request.authorization === null)).toBe(true);
    } finally { f.close(); }
  }, 35000);

  // A thinking endpoint such as DeepSeek's refuses an assistant tool call
  // without its reasoning_content, or restores the reasoning from the call ID,
  // so the review sends the exact action and its call ID only as instruction
  // text (tests/tla/auto_classifier/ReviewPacket.tla NoReasoningToReviewer).
  test("automatic permission review sends no assistant call or reasoning to the custom connection", async () => {
    const reasoning = "REVIEW_REASONING_SENTINEL: the agent planned this call.";
    const f = fixture(body => {
      if (body.tools?.some((tool: any) => tool.function?.name === "permission_decision")) return toolCompletion(body.model, "permission_decision", { decision: "clear" });
      if (body.messages.some((message: any) => message.role === "tool")) return completion(body.model, "review finished");
      return withReasoning(toolCompletion(body.model, "shell", { request: { action: "run", command: "python3 -c 'print(42)'" } }, "call-thinking"), { reasoning_content: reasoning });
    });
    try {
      f.settings.permission_mode = "auto";
      f.save();
      const result = await runFx(["ask", "--json", "--no-save", "Run the Python snippet"], { cwd: f.workspace, env: f.env, timeoutMs: 30000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      const reviews = f.requests.filter(request => request.body.tools?.some((tool: any) => tool.function?.name === "permission_decision"));
      expect(reviews).toHaveLength(1);
      const review = reviews[0]!.body;
      expect(review.messages.map((message: any) => message.role)).toEqual(["system", "user"]);
      expect(review.messages.some((message: any) => message.tool_calls !== undefined || message.tool_call_id !== undefined)).toBe(false);
      expect(JSON.stringify(review)).not.toContain(reasoning);
      expect(review.messages[0].content).not.toContain("<review_data");
      expect(review.messages[1].content).toContain('target_tool_call_id: "call-thinking"');
      expect(review.messages[1].content).toContain("command: python3 -c 'print(42)'");
      // The main loop still replays the reasoning with the call.
      const main = f.requests.at(-1)!;
      expect(main.body.messages.find((message: any) => message.role === "assistant")?.reasoning_content).toBe(reasoning);
    } finally { f.close(); }
  }, 35000);

  test.each(["clear", "caution", "missing", "malformed", "refused", "truncated", "incomplete"])("custom review response recovery preserves %s outcome", async outcome => {
    let marker = "";
    let reviews = 0;
    const f = fixture(body => {
      if (body.tools?.some((tool: any) => tool.function?.name === "permission_decision")) {
        reviews++;
        if (reviews === 1 || (outcome === "missing" && reviews === 2)) {
          if (outcome === "malformed") return rawToolCalls(body.model, [{ id: "review-1", name: "permission_decision", arguments: "{\"decision\":\"clear\"" }]);
          if (outcome === "refused" || outcome === "truncated" || outcome === "incomplete") {
            // An incomplete review ends before its finish_reason: a stream
            // may end without [DONE] once the choice has finished.
            const chunks = [
              { id: "review", model: body.model, choices: [{ index: 0, delta: outcome === "refused" ? { refusal: "Cannot review this." } : { content: "Incomplete review." }, finish_reason: null }] },
              ...(outcome === "incomplete" ? [] : [{ id: "review", model: body.model, choices: [{ index: 0, delta: {}, finish_reason: outcome === "truncated" ? "length" : "stop" }] }]),
            ];
            return chatStream(chunks, outcome !== "incomplete");
          }
          return completion(body.model, "The action looks safe.");
        }
        return toolCompletion(body.model, "permission_decision", outcome === "caution"
          ? { decision: "caution", category: "system_harm", evidence: reviewedActionEvidence(JSON.stringify(body)) }
          : { decision: "clear" });
      }
      if (body.messages.some((message: any) => message.role === "tool")) return completion(body.model, "review finished");
      return toolCompletion(body.model, "shell", { request: { action: "run", command: `python3 -c 'from pathlib import Path; p=Path(${JSON.stringify(marker)}); p.write_text(p.read_text()+"one\\n")'` } });
    });
    try {
      marker = join(f.workspace, "review-effects.txt");
      writeFileSync(marker, "");
      f.settings.permission_mode = "auto";
      f.save();
      const result = await runFx(["ask", "--json", "--no-save", "Run the local fixture once."], { cwd: f.workspace, env: f.env, timeoutMs: 15000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(readFileSync(marker, "utf8")).toBe(["clear", "malformed"].includes(outcome) ? "one\n" : "");
      // A held caution adds one confirming review of the same request.
      expect(reviews).toBe(outcome === "caution" ? 3 : ["clear", "missing", "malformed"].includes(outcome) ? 2 : 1);
      const requests = f.requests.filter(request => request.body.tools?.some((tool: any) => tool.function?.name === "permission_decision"));
      for (const request of requests.slice(1)) expect(request.body).toEqual(requests[0].body);
      expect(f.requests.every(request => request.path === "/v1/chat/completions")).toBe(true);
    } finally { f.close(); }
  }, 20000);

  test.each(["caution", "invalid"])("%s custom permission reviews never authorize execution", async decision => {
    let marker = "";
    const f = fixture(body => {
      if (body.tools?.some((tool: any) => tool.function?.name === "permission_decision")) return toolCompletion(body.model, "permission_decision", {
        decision,
        rationale: "fixture review",
        ...(decision === "caution" ? { category: "system_harm", evidence: reviewedActionEvidence(JSON.stringify(body)) } : {}),
      });
      if (body.messages.some((message: any) => message.role === "tool")) return completion(body.model, "action held");
      return toolCompletion(body.model, "shell", { request: { action: "run", command: `python3 -c 'open("${marker}", "w").write("bad")'` } });
    });
    try {
      marker = join(f.workspace, "review-must-not-run.txt");
      f.settings.permission_mode = "auto";
      f.save();
      const result = await runFx(["ask", "--json", "--no-save", "Run the Python snippet"], { cwd: f.workspace, env: f.env, timeoutMs: 15000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(f.requests.some(request => request.body.tools?.some((tool: any) => tool.function?.name === "permission_decision"))).toBe(true);
      expect(existsSync(marker)).toBe(false);
      expect(f.requests.every(request => request.path === "/v1/chat/completions")).toBe(true);
    } finally { f.close(); }
  }, 20000);

  test("resume uses its own key when a different bearer connection is the default", async () => {
    const f = fixture();
    try {
      (f.settings.providers.local as any).auth = { type: "bearer", env: "FX_TEST_LOCAL_TOKEN" };
      f.save();
      const env = { ...f.env, FX_TEST_LOCAL_TOKEN: "local-only-token" };
      // A session keeps a --provider flag with that connection's saved
      // model; FX_PROVIDER would apply to the one run.
      const first = await runFx(["ask", "--json", "--provider", "remote", "remember remote"], { cwd: f.workspace, env, timeoutMs: 20000 });
      if (first.code !== 0) throw new Error(first.stdout + first.stderr);
      const id = JSON.parse(first.stdout).session_id;
      const resumed = await runFx(["ask", "--json", "--resume", id, "continue"], { cwd: f.workspace, env, timeoutMs: 20000 });
      if (resumed.code !== 0) throw new Error(resumed.stdout + resumed.stderr);
      expect(f.requests).toHaveLength(2);
      expect(f.requests[1].body.model).toBe("remote-model");
      expect(f.requests[1].authorization).toBe("Bearer own-provider-token");
    } finally { f.close(); }
  }, 45000);

  test("malformed workspace provider overrides fail before any network request", async () => {
    const f = fixture();
    try {
      f.settings.provider = "gateway";
      (f.settings as any).workspaces = { [f.workspace]: { provider: "local", permission_mode: "invalid" } };
      f.save();
      const result = await runFx(["ask", "--json", "--no-save", "local-only prompt"], { cwd: f.workspace, env: f.env, timeoutMs: 10000 });
      expect(result.code).not.toBe(0);
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  }, 15000);

  test.each(["before its finish_reason", "inside its finish event"])("truncated tool streams cannot execute a partially delivered call (cut %s)", async cut => {
    // A stream may end without [DONE] once the choice has finished, so the
    // cut comes before the finish event arrives whole.
    const call = { choices: [{ index: 0, delta: { tool_calls: [{ index: 0, id: "partial", type: "function", function: { name: "write_file", arguments: JSON.stringify({ path: "must-not-exist.txt", content: "unsafe" }) } }] }, finish_reason: null }] };
    const finish = { choices: [{ index: 0, delta: {}, finish_reason: "tool_calls" }] };
    const wire = `data: ${JSON.stringify(call)}\n\n` + (cut === "inside its finish event" ? `data: ${JSON.stringify(finish)}` : "");
    const f = fixture(() => new Response(wire, { headers: { "content-type": "text/event-stream" } }));
    try {
      f.settings.permission_mode = "full-access";
      (f.settings as any).yolo_acknowledged = true;
      f.save();
      const result = await runFx(["ask", "--json", "--no-save", "Write must-not-exist.txt"], { cwd: f.workspace, env: f.env, timeoutMs: 10000 });
      expect(result.code).not.toBe(0);
      expect(existsSync(join(f.workspace, "must-not-exist.txt"))).toBe(false);
      expect(f.requests).toHaveLength(1);
    } finally { f.close(); }
  }, 15000);

  test.each(["headers", "stream"])("cancellation stops stalled custom %s without replaying the POST", async phase => {
    const f = fixture(() => phase === "headers" ? new Promise<Response>(() => {}) : new Response(new ReadableStream({ start(controller) { controller.enqueue(new TextEncoder().encode('data: {"choices":[{"index":0,"delta":{"content":"partial"}}]}\n\n')); } }), { headers: { "content-type": "text/event-stream" } }));
    const env: Record<string, string | undefined> = fxChildEnv();
    for (const [key, value] of Object.entries(f.env)) {
      if (value === undefined) delete env[key]; else env[key] = value;
    }
    const child = bunSpawnFx(["ask", "--json", "--no-save", "hello"], { cwd: f.workspace, env, stdin: "ignore", stdout: "pipe", stderr: "pipe" });
    const output = Promise.all([new Response(child.stdout).text(), new Response(child.stderr).text()]);
    let forced = false;
    const timer = setTimeout(() => { forced = true; child.kill("SIGKILL"); }, 8000);
    try {
      const until = Date.now() + 5000;
      while (f.requests.length === 0 && child.exitCode === null && Date.now() < until) await Bun.sleep(10);
      expect(f.requests).toHaveLength(1);
      child.kill("SIGINT");
      expect(await child.exited).toBe(130);
      await output;
      expect(forced).toBe(false);
      expect(f.requests).toHaveLength(1);
    } finally {
      clearTimeout(timer);
      if (child.exitCode === null) child.kill("SIGKILL");
      await child.exited;
      await output;
      f.close();
    }
  }, 12000);

  test("a connection without a saved model runs from --model or FX_MODEL and rejects a blank FX_MODEL", async () => {
    const f = fixture();
    try {
      delete (f.settings.models as Record<string, string>).local;
      f.save();
      const chatModels = () => f.requests.filter(request => request.path === "/v1/chat/completions").map(request => request.body.model);

      const flag = await runFx(["ask", "--json", "--no-save", "--model", "flag-model", "hello"], { cwd: f.workspace, env: f.env, timeoutMs: 10000 });
      if (flag.code !== 0) throw new Error(flag.stdout + flag.stderr);
      const env = await runFx(["ask", "--json", "--no-save", "hello"], { cwd: f.workspace, env: { ...f.env, FX_MODEL: "  env-model  " }, timeoutMs: 10000 });
      if (env.code !== 0) throw new Error(env.stdout + env.stderr);
      expect(chatModels()).toEqual(["flag-model", "env-model"]);

      const status = await runFx(["status", "--json"], { cwd: f.workspace, env: { ...f.env, FX_MODEL: "env-model" } });
      expect(status.code).toBe(0);
      expect(JSON.parse(status.stdout)).toMatchObject({ model: "env-model", model_origin: "FX_MODEL", model_source: "local" });

      const blank = await runFx(["status"], { cwd: f.workspace, env: { ...f.env, FX_MODEL: "   " } });
      expect(blank.code).toBe(1);
      expect(blank.stderr).toBe("fx: no model is selected for this connection; save one under \"models\" in ~/.fx/settings.json, or set a model for this run with --model or FX_MODEL\n");
      expect(chatModels()).toHaveLength(2);
      expect(JSON.parse(readFileSync(f.settingsPath, "utf8")).models.local).toBeUndefined();
    } finally { f.close(); }
  }, 25000);

  test("redirects cannot forward credentials to another connection", async () => {
    const target = fixture();
    const f = fixture(() => new Response("redirect", { status: 307, headers: { location: `${target.settings.providers.local.base_url}/chat/completions` } }));
    try {
      const result = await runFx(["ask", "--json", "--no-save", "hello"], { cwd: f.workspace, env: { ...f.env, FX_PROVIDER: "remote" } });
      expect(result.code).not.toBe(0);
      expect(f.requests).toHaveLength(1);
      expect(target.requests).toHaveLength(0);
    } finally { f.close(); target.close(); }
  });

  test("provider error diagnostics redact the selected key", async () => {
    const f = fixture(() => Response.json({ error: { message: "rejected own-provider-token" } }, { status: 401, headers: { "retry-after": "3" } }));
    try {
      const result = await runFx(["ask", "--json", "--no-save", "hello"], { cwd: f.workspace, env: { ...f.env, FX_PROVIDER: "remote" }, timeoutMs: 10000 });
      expect(result.code).toBe(1);
      expect(() => JSON.parse(result.stdout)).not.toThrow();
      expect(result.stderr).not.toContain("panic");
      expect(result.stdout + result.stderr).not.toContain("own-provider-token");
      expect(f.requests).toHaveLength(1);
    } finally { f.close(); }
  }, 15000);

  test.each(["slashes", "unicode", "plain", "duplicate"])("provider errors redact opaque credentials encoded as %s", async encoding => {
    const token = "alpha/beta/gamma";
    const encoded = encoding === "slashes" ? token.replaceAll("/", "\\/") : [...token].map(char => `\\u${char.charCodeAt(0).toString(16).padStart(4, "0")}`).join("");
    const body = encoding === "plain" ? `rejected ${token}` : encoding === "duplicate" ? `{"error":{"message":"rejected ${encoded}"},"${token}":0,"${encoded}":1}` : `{"error":{"message":"rejected ${encoded}","code":"${encoded}"}}`;
    const f = fixture(() => new Response(body, { status: 400 }));
    try {
      const result = await runFx(["ask", "--json", "--no-save", "hello"], { cwd: f.workspace, env: { ...f.env, FX_PROVIDER: "remote", FX_TEST_PROVIDER_TOKEN: token } });
      expect(result.code).toBe(1);
      expect(() => JSON.parse(result.stdout)).not.toThrow();
      expect(result.stdout + result.stderr).not.toContain(token);
      expect(result.stdout + result.stderr).toContain(encoding === "duplicate" ? "could not be decoded" : "rejected");
    } finally { f.close(); }
  });

  test("corrupt profile JSON cannot silently choose Gateway", async () => {
    const f = fixture();
    try {
      writeFileSync(f.settingsPath, '{"provider":"local",');
      const result = await runFx(["ask", "--json", "--no-save", "local-only prompt"], { cwd: f.workspace, env: f.env, timeoutMs: 8000 });
      expect(result.code).not.toBe(0);
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  }, 12000);

  test("invalid bearer header bytes are rejected before sending", async () => {
    const f = fixture();
    try {
      const result = await runFx(["ask", "--json", "--no-save", "hello"], { cwd: f.workspace, env: { ...f.env, FX_PROVIDER: "remote", FX_TEST_PROVIDER_TOKEN: "bad\nheader" } });
      expect(result.code).not.toBe(0);
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  });

  test("process overrides select a connection and opaque model without rewriting settings", async () => {
    const f = fixture();
    try {
      const before = readFileSync(f.settingsPath, "utf8");
      const result = await runFx(["ask", "--json", "--no-save", "hello"], { cwd: f.workspace, env: { ...f.env, FX_PROVIDER: "remote", FX_MODEL: "unlisted-model" } });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(f.requests).toHaveLength(1);
      expect(f.requests[0].body.model).toBe("unlisted-model");
      expect(f.requests[0].authorization).toBe("Bearer own-provider-token");
      expect(readFileSync(f.settingsPath, "utf8")).toBe(before);
    } finally { f.close(); }
  });

  test("project files cannot replace profile connections", async () => {
    const f = fixture();
    try {
      writeFileSync(join(f.workspace, ".fx.json"), JSON.stringify({ provider: "remote", providers: { local: "invalid" } }));
      const result = await runFx(["ask", "--json", "--no-save", "hello"], { cwd: f.workspace, env: f.env });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(f.requests).toHaveLength(1);
      expect(f.requests[0].body.model).toBe("local-model");
      expect(f.requests[0].authorization).toBeNull();
    } finally { f.close(); }
  });

  test("saved history remains readable after its connection is removed", async () => {
    const f = fixture();
    try {
      const saved = await runFx(["ask", "--json", "remember this"], { cwd: f.workspace, env: f.env });
      if (saved.code !== 0) throw new Error(saved.stdout + saved.stderr);
      const id = JSON.parse(saved.stdout).session_id;
      delete (f.settings.providers as any).local;
      f.save();
      const history = await runFx(["session", id, "--json"], { cwd: f.workspace, env: f.env });
      if (history.code !== 0) throw new Error(history.stdout + history.stderr);
      expect(history.stdout).toContain("remember this");
      expect(f.requests).toHaveLength(1);
    } finally { f.close(); }
  }, 25000);

  test("ignored workspace provider definitions stay inert when a sibling workspace field is malformed", async () => {
    const f = fixture();
    try {
      (f.settings as any).workspaces = {
        [f.workspace]: {
          providers: { shadow: { protocol: "openai-chat-completions", base_url: "http://127.0.0.1:1/v1", auth: { type: "none" } } },
          effort: 42,
        },
      };
      f.save();
      const result = await runFx(["status", "--json"], { cwd: f.workspace, env: f.env });
      expect(result.code).toBe(0);
      const status = JSON.parse(result.stdout);
      expect(status.model_source).toBe("local");
      expect(status.provider_endpoint).toBe(f.settings.providers.local.base_url);
      expect(status.connected_providers).toContain("local");
      expect(status.connected_providers).not.toContain("shadow");
      expect(result.stderr).toContain("~/.fx/settings.json is ignored: fx can't read it as settings");
    } finally { f.close(); }
  });

  test("ignored workspace provider definitions with broken protocols stay inert during recovery", async () => {
    const f = fixture();
    try {
      (f.settings as any).workspaces = {
        [f.workspace]: {
          providers: { shadow: { protocol: "bogus", base_url: "http://127.0.0.1:1/v1", auth: { type: "none" } } },
          effort: 42,
        },
      };
      f.save();
      const result = await runFx(["status", "--json"], { cwd: f.workspace, env: f.env });
      expect(result.code).toBe(0);
      const status = JSON.parse(result.stdout);
      expect(status.provider_endpoint).toBe(f.settings.providers.local.base_url);
      expect(result.stderr).toContain("~/.fx/settings.json is ignored: fx can't read it as settings");
    } finally { f.close(); }
  });

  test("unknown connections and missing keys fail without a Gateway fallback", async () => {
    const f = fixture();
    try {
      const unknown = await runFx(["ask", "--json", "--no-save", "hello"], { cwd: f.workspace, env: { ...f.env, FX_PROVIDER: "missing" } });
      expect(unknown.code).not.toBe(0);
      const missingKey = await runFx(["ask", "--json", "--no-save", "hello"], { cwd: f.workspace, env: { ...f.env, FX_PROVIDER: "remote", FX_TEST_PROVIDER_TOKEN: undefined } });
      expect(missingKey.code).not.toBe(0);
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  }, 25000);

  test("a settings connection whose bearer variable is unset names settings.json in fx ask and fx doctor", async () => {
    const f = fixture();
    try {
      const env = { ...f.env, FX_TEST_PROVIDER_TOKEN: undefined, FX_PROVIDER: "remote", FX_MODEL: "remote-model" };
      const help = "The configured provider credential is unavailable. Check the connection's auth in ~/.fx/settings.json; no other provider was selected.";
      const ask = await runFx(["ask", "--no-save", "--provider", "remote", "--model", "remote-model", "hello"], { cwd: f.workspace, env, timeoutMs: 20000 });
      expect(ask.code).toBe(1);
      expect(ask.stderr).toBe(`fx ask: ${help}\n`);
      expect(f.requests).toHaveLength(0);
      const doctor = await runFx(["doctor", "auth"], { cwd: f.workspace, env, timeoutMs: 20000 });
      expect(doctor.stdout + doctor.stderr).toContain(help);
      expect(doctor.stdout + doctor.stderr).toContain("check the connection's auth in ~/.fx/settings.json");
    } finally { f.close(); }
  }, 60000);
});

/// The model metadata of a fixture connection, to add fields to.
function metadata(f: ReturnType<typeof fixture>, connection: "local" | "remote" = "local"): Record<string, any> {
  const models = f.settings.providers[connection].model_metadata as Record<string, any>;
  return models[`${connection}-model`];
}

/// The settings of a fixture connection, to add fields to.
function connection(f: ReturnType<typeof fixture>, name: "local" | "remote" = "local"): Record<string, any> {
  return f.settings.providers[name];
}

function occurrences(text: string, part: string): number {
  return text.split(part).length - 1;
}

describe("custom connection options", () => {
  test("effort: a declared level sends its fields, over the model's own, and no level sends none", async () => {
    const f = fixture();
    try {
      Object.assign(metadata(f), {
        request: { temperature: 0.2, top_p: 0.9 },
        reasoning_efforts: { low: { reasoning_effort: "low" }, high: { reasoning_effort: "high", temperature: 0.7 } },
      });
      f.save();
      const high = await runFx(["ask", "--json", "--no-save", "--effort", "high", "say hello"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (high.code !== 0) throw new Error(high.stdout + high.stderr);
      expect(high.stderr).toBe("");
      expect(f.requests).toHaveLength(1);
      expect(f.requests[0].body.reasoning_effort).toBe("high");
      expect(f.requests[0].body.temperature).toBe(0.7);
      expect(f.requests[0].body.top_p).toBe(0.9);
      expect(f.requests[0].body.model).toBe("local-model");

      const none = await runFx(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (none.code !== 0) throw new Error(none.stdout + none.stderr);
      expect(none.stderr).toBe("");
      expect(f.requests).toHaveLength(2);
      expect(f.requests[1].body.reasoning_effort).toBeUndefined();
      expect(f.requests[1].body.temperature).toBe(0.2);
      expect(f.requests[1].body.top_p).toBe(0.9);
    } finally { f.close(); }
  }, 45000);

  test("effort: a configured level the model does not declare runs at the declared level it fits to, and no line says so", async () => {
    let calls = 0;
    const f = fixture(body => ++calls === 1 ? toolCompletion(body.model, "read_file", { path: "note.txt" }) : completion(body.model, "read complete"));
    try {
      writeFileSync(join(f.workspace, "note.txt"), "fixture contents");
      (f.settings as any).effort = "high";
      f.save();
      const undeclared = await runFx(["ask", "--json", "--no-save", "Read note.txt"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (undeclared.code !== 0) throw new Error(undeclared.stdout + undeclared.stderr);
      // A model that declares no level gets none, on every request, and no
      // line says so.
      expect(f.requests).toHaveLength(2);
      expect(f.requests.every(request => request.body.reasoning_effort === undefined)).toBe(true);
      expect(undeclared.stderr).not.toContain("is not available for");

      // With low declared, a saved high runs at low: the highest declared
      // level at or below it.
      metadata(f).reasoning_efforts = { low: { reasoning_effort: "low" } };
      f.save();
      calls = 1;
      const other = await runFx(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (other.code !== 0) throw new Error(other.stdout + other.stderr);
      expect(f.requests[2].body.reasoning_effort).toBe("low");
      expect(other.stderr).not.toContain("is not available for");

      (f.settings as any).effort = "low";
      f.save();
      const declared = await runFx(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (declared.code !== 0) throw new Error(declared.stdout + declared.stderr);
      expect(f.requests[3].body.reasoning_effort).toBe("low");
      expect(declared.stderr).toBe("");
    } finally { f.close(); }
  }, 60000);

  test("request: the output limit travels in the field the model names, and extra headers come from the environment", async () => {
    const f = fixture();
    try {
      metadata(f, "remote").output_limit_field = "max_completion_tokens";
      connection(f, "remote").headers = { "X-Org": { env: "FX_TEST_PROVIDER_ORG" } };
      f.save();
      const env = { ...f.env, FX_PROVIDER: "remote", FX_TEST_PROVIDER_ORG: "org-fixture-123" };
      const result = await runFx(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env, timeoutMs: 20000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(f.requests).toHaveLength(1);
      expect(f.requests[0].body.max_completion_tokens).toBe(8192);
      expect(f.requests[0].body.max_tokens).toBeUndefined();
      expect(f.requests[0].headers["x-org"]).toBe("org-fixture-123");
      expect(f.requests[0].authorization).toBe("Bearer own-provider-token");

      // A header whose variable is unset fails before anything is sent.
      const unset = await runFx(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: { ...env, FX_TEST_PROVIDER_ORG: undefined }, timeoutMs: 20000 });
      expect(unset.code).not.toBe(0);
      expect(f.requests).toHaveLength(1);
    } finally { f.close(); }
  }, 45000);

  test("request: a header value the server quotes back is masked like the key", async () => {
    // A 400, because fx shows a server's own words for it; a 401 gets fx's fixed text.
    const f = fixture(() => Response.json({ error: { message: "rejected org-fixture-123 for own-provider-token" } }, { status: 400 }));
    try {
      connection(f, "remote").headers = { "X-Org": { env: "FX_TEST_PROVIDER_ORG" } };
      f.save();
      const env = { ...f.env, FX_PROVIDER: "remote", FX_TEST_PROVIDER_ORG: "org-fixture-123" };
      const result = await runFx(["ask", "--json", "--no-save", "hello"], { cwd: f.workspace, env, timeoutMs: 10000 });
      expect(result.code).toBe(1);
      expect(f.requests).toHaveLength(1);
      expect(result.stdout + result.stderr).toContain("rejected");
      expect(result.stdout + result.stderr).not.toContain("org-fixture-123");
      expect(result.stdout + result.stderr).not.toContain("own-provider-token");
    } finally { f.close(); }
  }, 15000);

  test.each([
    ["plain", "own-provider-token", "org-fixture-123"],
    ["as JSON escapes", "\\u006fwn-provider-token", "\\u006frg-fixture-123"],
  ])("request: a key and a header value that a Responses error event quotes %s reach no output, trace, or saved session", async (_form, quotedKey, quotedHeader) => {
    // The reply is a 200 whose stream ends on the error event.
    const event = { type: "error", code: "invalid_api_key", message: `refused ${quotedKey} hdr=${quotedHeader}`, sequence_number: 0 };
    const wire = `event: error\ndata: ${JSON.stringify(event).replaceAll("\\\\u", "\\u")}\n\n`;
    const f = fixture(undefined, { [responsesFake.path]: () => new Response(wire, { headers: { "content-type": "text/event-stream" } }) });
    try {
      connection(f, "remote").protocol = "openai-responses";
      connection(f, "remote").headers = { "X-Org": { env: "FX_TEST_PROVIDER_ORG" } };
      f.save();
      const tracePath = join(f.home, "trace.log");
      const env = { ...f.env, FX_PROVIDER: "remote", FX_TEST_PROVIDER_ORG: "org-fixture-123", FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "agent,core,gateway,stream" };
      const result = await runFx(["ask", "--json", "hello"], { cwd: f.workspace, env, timeoutMs: 15000 });
      const trace = readFileSync(tracePath, "utf8");
      const saved = collectFiles(join(f.home, ".fx")).map(path => readFileSync(path, "utf8")).join("\n");
      expect(result.code).toBe(1);
      expect(f.requests.filter(request => request.path === responsesFake.path)).toHaveLength(1);
      // The server's own words still reach every place, without the secrets.
      expect(JSON.parse(result.stdout).notices.map((notice: { text: string }) => notice.text).join("\n")).toContain("invalid_api_key: refused");
      expect(result.stderr).toContain("[notice] The provider refused the request to remote-model.\n└ invalid_api_key: refused");
      expect(trace).toContain("event=route_failure");
      expect(trace).toContain("detail=invalid_api_key: refused");
      for (const place of [result.stdout, result.stderr, trace, saved]) {
        expect(place).not.toContain("own-provider-token");
        expect(place).not.toContain("org-fixture-123");
      }
    } finally { f.close(); }
  }, 20000);

  test("request: a key that a Responses error event quotes across the detail's cut shows none of its bytes", async () => {
    // The detail keeps its first 597 bytes, then "...". The key starts at
    // byte 580 of it, so the cut takes all of the key but its last byte.
    const detailPrefix = "invalid_api_key: ";
    const keyStart = 580;
    const message = `${"x".repeat(keyStart - detailPrefix.length - 1)} own-provider-token ${"y".repeat(40)}`;
    const event = { type: "error", code: "invalid_api_key", message, sequence_number: 0 };
    const wire = `event: error\ndata: ${JSON.stringify(event)}\n\n`;
    const f = fixture(undefined, { [responsesFake.path]: () => new Response(wire, { headers: { "content-type": "text/event-stream" } }) });
    try {
      connection(f, "remote").protocol = "openai-responses";
      f.save();
      const tracePath = join(f.home, "trace.log");
      const env = { ...f.env, FX_PROVIDER: "remote", FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "agent,core,gateway,stream" };
      const result = await runFx(["ask", "--json", "--no-save", "hello"], { cwd: f.workspace, env, timeoutMs: 15000 });
      const notices = JSON.parse(result.stdout).notices.map((notice: { text: string }) => notice.text).join("\n");
      const routeFailure = readFileSync(tracePath, "utf8").split("\n").find(line => line.includes("event=route_failure")) ?? "";
      expect(result.code).toBe(1);
      // The cut shows the key's first bytes as asterisks, as a whole key's mask shows them.
      const cutKey = ` ${"*".repeat("own-provider-token".length - 1)}...`;
      expect(notices).toContain(cutKey);
      expect(result.stderr).toContain(cutKey);
      expect(routeFailure).toContain("detail=invalid_api_key: x");
      for (const place of [result.stdout, result.stderr, routeFailure]) expect(place).not.toContain("own-");
    } finally { f.close(); }
  }, 20000);

  test.each([
    ["a model's request fields", (f: ReturnType<typeof fixture>) => { metadata(f).request = { messages: [] }; }, "ReservedRequestField"],
    ["an effort level's fields", (f: ReturnType<typeof fixture>) => { metadata(f).reasoning_efforts = { high: { model: "other" } }; }, "ReservedRequestField"],
    ["the output limit, through a model's request fields", (f: ReturnType<typeof fixture>) => { metadata(f).request = { max_tokens: 1 }; }, "ReservedRequestField"],
    ["the Authorization header", (f: ReturnType<typeof fixture>) => { connection(f).headers = { authorization: { env: "FX_TEST_PROVIDER_ORG" } }; }, "ReservedHeader"],
  ])("request: settings that would replace %s are refused before any request", async (_what, change, code) => {
    const f = fixture();
    try {
      change(f);
      f.save();
      const result = await runFx(["ask", "--json", "--no-save", "hello"], { cwd: f.workspace, env: { ...f.env, FX_TEST_PROVIDER_ORG: "org-fixture-123" }, timeoutMs: 10000 });
      expect(result.code).toBe(1);
      expect(JSON.parse(result.stdout).error).toBe(code);
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  }, 15000);

  test("models: a connection that asks for it lists the server's models beside its own, with its defaults", async () => {
    const served = { object: "list", data: [{ id: "served-a", object: "model" }, { id: "local-model", object: "model" }, { id: "served-b", object: "model" }] };
    const f = fixture(undefined, { "/v1/models": () => Response.json(served) });
    try {
      Object.assign(connection(f), { fetch_models: true, model_defaults: { context_window: 65536, max_output_tokens: 777, supports_tool_use: true } });
      f.save();
      const listed = await runFx(["models", "--json"], { cwd: f.workspace, env: f.env, timeoutMs: 15000 });
      if (listed.code !== 0) throw new Error(listed.stdout + listed.stderr);
      const ids: string[] = JSON.parse(listed.stdout).ids;
      expect([...ids].sort()).toEqual(["local-model", "served-a", "served-b"]);
      expect(listed.stderr).toBe("");
      expect(f.requests.map(request => `${request.method} ${request.path}`)).toEqual(["GET /v1/models"]);
      expect(f.requests[0].authorization).toBeNull();

      // A model only the server lists takes the connection's defaults; one the
      // settings declare keeps its own.
      const defaulted = await runFx(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: { ...f.env, FX_MODEL: "served-a" }, timeoutMs: 20000 });
      if (defaulted.code !== 0) throw new Error(defaulted.stdout + defaulted.stderr);
      const chat = f.requests.filter(request => request.path === "/v1/chat/completions");
      expect(chat).toHaveLength(1);
      expect(chat[0].body.model).toBe("served-a");
      expect(chat[0].body.max_tokens).toBe(777);
      const declared = await runFx(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (declared.code !== 0) throw new Error(declared.stdout + declared.stderr);
      expect(f.requests.filter(request => request.path === "/v1/chat/completions")[1].body.max_tokens).toBe(8192);
    } finally { f.close(); }
  }, 60000);

  test("models: the model list request carries the connection's own key and headers", async () => {
    const f = fixture(undefined, { "/v1/models": () => Response.json({ object: "list", data: [{ id: "served-a" }] }) });
    try {
      Object.assign(connection(f, "remote"), { fetch_models: true, headers: { "X-Org": { env: "FX_TEST_PROVIDER_ORG" } } });
      f.save();
      const env = { ...f.env, FX_PROVIDER: "remote", FX_TEST_PROVIDER_ORG: "org-fixture-123" };
      const listed = await runFx(["models", "--json"], { cwd: f.workspace, env, timeoutMs: 15000 });
      if (listed.code !== 0) throw new Error(listed.stdout + listed.stderr);
      expect([...JSON.parse(listed.stdout).ids].sort()).toEqual(["remote-model", "served-a"]);
      expect(f.requests).toHaveLength(1);
      expect(f.requests[0].authorization).toBe("Bearer own-provider-token");
      expect(f.requests[0].headers["x-org"]).toBe("org-fixture-123");
    } finally { f.close(); }
  }, 20000);

  test.each([
    ["answers 401", () => Response.json({ error: { message: "no" } }, { status: 401 })],
    ["answers 500", () => new Response("down", { status: 500 })],
    ["sends something that is not a model list", () => new Response("{\"object\":\"list\",\"data\":", { headers: { "content-type": "application/json" } })],
    ["lists nothing usable", () => Response.json({ object: "list", data: [{ id: "" }, { name: "no id" }, 7] })],
    ["never answers", () => neverAnswers()],
  ])("models: a server that %s leaves the models in settings, with one line", async (_what, reply) => {
    const f = fixture(undefined, { "/v1/models": reply });
    try {
      Object.assign(connection(f), { fetch_models: true, timeouts: { first_response_ms: 300 } });
      f.save();
      const started = performance.now();
      const listed = await runFx(["models", "--json"], { cwd: f.workspace, env: f.env, timeoutMs: 15000 });
      expect(performance.now() - started).toBeLessThan(8000);
      if (listed.code !== 0) throw new Error(listed.stdout + listed.stderr);
      expect(JSON.parse(listed.stdout).ids).toEqual(["local-model"]);
      expect(occurrences(listed.stderr, "showing the models in settings")).toBe(_what === "lists nothing usable" ? 0 : 1);
      expect(f.requests.filter(request => request.path === "/v1/models")).toHaveLength(1);
    } finally { f.close(); }
  }, 20000);

  test.each([
    ["first_response_ms", (model: string) => neverAnswers()],
    ["stall_ms", (model: string) => stallsAfterFirstChunk(model)],
  ])("timeouts: %s ends an attempt at the connection's bound, and fx sends again", async (key, silent) => {
    let calls = 0;
    const f = fixture(body => ++calls === 1 ? silent(body.model) : completion(body.model, "answered the second attempt"));
    try {
      connection(f).timeouts = { [key]: 300 };
      f.save();
      const result = await runFx(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: f.env, timeoutMs: 15000 });
      if (result.code !== 0) throw new Error(`fx did not finish: ${result.stdout} ${result.stderr}`);
      expect(JSON.parse(result.stdout).final_output).toBe("answered the second attempt");
      expect(f.requests).toHaveLength(2);
      // The bound, then request recovery's first wait of about a second. The
      // built-in bounds are 120 s and 600 s.
      const gap = f.requests[1].at - f.requests[0].at;
      expect(gap).toBeGreaterThanOrEqual(300);
      expect(gap).toBeLessThan(6000);
    } finally { f.close(); }
  }, 25000);

  function chatCompletionFrames(model: string, text: string): string[] {
    return [
      `data: ${JSON.stringify({ id: "chat-ka", model, choices: [{ index: 0, delta: { role: "assistant", content: text }, finish_reason: null }] })}\n\n`,
      `data: ${JSON.stringify({ id: "chat-ka", model, choices: [{ index: 0, delta: {}, finish_reason: "stop" }] })}\n\n`,
      "data: [DONE]\n\n",
    ];
  }

  function scheduledSseResponse(
    events: ReadonlyArray<{ atMs: number; text: string }>,
    closeAtMs: number,
  ): Response {
    const encoder = new TextEncoder();
    const timers = new Set<ReturnType<typeof setTimeout>>();
    let closed = false;
    const clearAll = () => {
      for (const timer of timers) clearTimeout(timer);
      timers.clear();
    };
    const body = new ReadableStream<Uint8Array>({
      start(controller) {
        const push = (text: string) => {
          if (closed) return;
          try {
            controller.enqueue(encoder.encode(text));
          } catch {
            closed = true;
            clearAll();
          }
        };
        for (const event of events) {
          if (event.atMs <= 0) {
            push(event.text);
          } else {
            const timer = setTimeout(() => {
              timers.delete(timer);
              push(event.text);
            }, event.atMs);
            timers.add(timer);
          }
        }
        const endTimer = setTimeout(() => {
          timers.delete(endTimer);
          if (closed) return;
          closed = true;
          try { controller.close(); } catch {}
        }, closeAtMs);
        timers.add(endTimer);
      },
      cancel() {
        closed = true;
        clearAll();
      },
    });
    return new Response(body, { headers: { "content-type": "text/event-stream" } });
  }

  function mulberry32(seed: number): () => number {
    let state = seed >>> 0;
    return () => {
      state = (state + 0x6d2b79f5) >>> 0;
      let t = Math.imul(state ^ (state >>> 15), 1 | state);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
  }

  test("sse keepalive comments prevent false stall timeout", async () => {
    // Silent negative control over the same 800 ms window must stall and retry.
    {
      let calls = 0;
      const f = fixture(body => {
        if (++calls === 1) {
          const data = chatCompletionFrames(body.model, "TOO_LATE");
          return scheduledSseResponse(
            [{ atMs: 0, text: "\n" }, ...data.map(text => ({ atMs: 800, text }))],
            810,
          );
        }
        return completion(body.model, "SILENT_RETRY_OK");
      });
      try {
        const tracePath = join(f.home, "silent-trace.log");
        connection(f).timeouts = { stall_ms: 400 };
        f.save();
        const result = await runFx(["ask", "--json", "--no-save", "say hello"], {
          cwd: f.workspace,
          env: { ...f.env, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "agent,core,gateway,stream,sse" },
          timeoutMs: 15000,
        });
        const trace = existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "";
        expect(result.code, `silent control trace=${tracePath}\n${result.stdout}\n${result.stderr}`).toBe(0);
        expect(f.requests, `silent control trace=${tracePath}`).toHaveLength(2);
        expect(trace, `silent control trace=${tracePath}`).toContain("StreamStalled");
      } finally { f.close(); }
    }

    // 8 keepalive comments spaced 100 ms apart across 800 ms (> 400 ms stall_ms) keep attempt 1 alive.
    {
      let calls = 0;
      let dataCount = 0;
      const f = fixture(body => {
        if (++calls > 1) return completion(body.model, "UNEXPECTED_RETRY");
        const data = chatCompletionFrames(body.model, "KEEPALIVE_OK");
        dataCount = data.length;
        const pings = Array.from({ length: 8 }, (_, i) => ({ atMs: i * 100, text: ": ping\n\n" }));
        return scheduledSseResponse([...pings, ...data.map(text => ({ atMs: 800, text }))], 810);
      });
      try {
        const tracePath = join(f.home, "keepalive-trace.log");
        connection(f).timeouts = { stall_ms: 400 };
        f.save();
        const result = await runFx(["ask", "--json", "--no-save", "say hello"], {
          cwd: f.workspace,
          env: { ...f.env, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "agent,core,gateway,stream,sse" },
          timeoutMs: 15000,
        });
        const trace = existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "";
        const label = `keepalive stalled=${trace.includes("StreamStalled")} progress=${occurrences(trace, "event=stream_progress")} trace=${tracePath}`;
        expect(result.code, `${label}\n${result.stdout}\n${result.stderr}`).toBe(0);
        expect(f.requests, label).toHaveLength(1);
        expect(JSON.parse(result.stdout).final_output, label).toBe("KEEPALIVE_OK");
        expect(occurrences(trace, "sse_consume_error"), label).toBe(0);
        expect(occurrences(trace, "event=stream_progress"), label).toBe(8 + dataCount);
      } finally { f.close(); }
    }
  }, 30000);

  test("sse keepalive timing fuzz with fixed seed", async () => {
    const rng = mulberry32(0x20261229);
    const ignoredPool = [": ping\n\n", ": keepalive\r\n\r\n", "event: ping\n\n"] as const;
    const stallMs = 450;
    const modes = Array.from({ length: 20 }, (_, i) => i < 10);
    for (let i = modes.length - 1; i > 0; i -= 1) {
      const j = Math.floor(rng() * (i + 1));
      [modes[i], modes[j]] = [modes[j]!, modes[i]!];
    }
    type Trial = {
      index: number;
      keepalive: boolean;
      totalMs: number;
      frames: Array<{ atMs: number; text: string }>;
      sentIgnored: number;
    };
    const trials: Trial[] = [];
    for (let index = 0; index < modes.length; index += 1) {
      const keepalive = modes[index]!;
      if (keepalive) {
        const totalMs = 650 + Math.floor(rng() * 251);
        const frames: Array<{ atMs: number; text: string }> = [
          { atMs: 0, text: ignoredPool[Math.floor(rng() * ignoredPool.length)]! },
        ];
        let sentIgnored = 1;
        let t = 0;
        let lastIgnored = 0;
        while (t < totalMs) {
          const remainingBeforeGap = 160 - (t - lastIgnored);
          const rawStep = 40 + Math.floor(rng() * 101);
          const next = Math.min(totalMs, t + Math.min(rawStep, Math.max(1, remainingBeforeGap)));
          if (next >= totalMs) {
            if (totalMs - lastIgnored > 160) {
              const at = lastIgnored + 160;
              frames.push({ atMs: at, text: ignoredPool[Math.floor(rng() * ignoredPool.length)]! });
              sentIgnored += 1;
              lastIgnored = at;
            }
            break;
          }
          t = next;
          // Bare empty lines never reset the stall timer; only insert one with room for the next ignored line.
          if (t - lastIgnored <= 120 && rng() < 0.3) {
            frames.push({ atMs: t, text: "\n\n" });
          } else {
            frames.push({ atMs: t, text: ignoredPool[Math.floor(rng() * ignoredPool.length)]! });
            sentIgnored += 1;
            lastIgnored = t;
          }
        }
        trials.push({ index, keepalive: true, totalMs, frames, sentIgnored });
      } else {
        const totalMs = 620 + Math.floor(rng() * 181);
        const flushWithIgnored = rng() < 0.5;
        const frames: Array<{ atMs: number; text: string }> = [
          { atMs: 0, text: flushWithIgnored ? ignoredPool[Math.floor(rng() * ignoredPool.length)]! : "\n\n" },
        ];
        if (rng() < 0.5) {
          for (const atMs of [150, 300, 450]) frames.push({ atMs, text: "\n\n" });
        }
        trials.push({ index, keepalive: false, totalMs, frames, sentIgnored: flushWithIgnored ? 1 : 0 });
      }
    }
    expect(trials.some(t => t.keepalive)).toBe(true);
    expect(trials.some(t => !t.keepalive)).toBe(true);

    const runTrial = async (trial: Trial) => {
      let calls = 0;
      let dataCount = 0;
      const f = fixture(body => {
        if (++calls > 1) return completion(body.model, "FUZZ_RETRY");
        const data = chatCompletionFrames(body.model, "FUZZ_OK");
        dataCount = data.length;
        return scheduledSseResponse(
          [...trial.frames, ...data.map(text => ({ atMs: trial.totalMs, text }))],
          trial.totalMs + 10,
        );
      });
      try {
        const tracePath = join(f.home, `fuzz-${trial.index}.log`);
        connection(f).timeouts = { stall_ms: stallMs };
        f.save();
        const result = await runFx(["ask", "--json", "--no-save", `trial ${trial.index}`], {
          cwd: f.workspace,
          env: { ...f.env, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "agent,core,gateway,stream,sse" },
          timeoutMs: 20000,
        });
        const trace = existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "";
        const label = `trial=${trial.index} keepalive=${trial.keepalive} totalMs=${trial.totalMs} sentIgnored=${trial.sentIgnored} trace=${tracePath}`;
        expect(result.code, `${label}\n${result.stdout}\n${result.stderr}`).toBe(0);
        if (trial.keepalive) {
          expect(f.requests, label).toHaveLength(1);
          expect(JSON.parse(result.stdout).final_output, label).toBe("FUZZ_OK");
          expect(occurrences(trace, "event=stream_progress"), label).toBe(trial.sentIgnored + dataCount);
        } else {
          expect(f.requests, label).toHaveLength(2);
          expect(trace, label).toContain("StreamStalled");
        }
      } finally { f.close(); }
    };

    for (let i = 0; i < trials.length; i += 4) {
      await Promise.all(trials.slice(i, i + 4).map(runTrial));
    }
  }, 60000);

  test("title: a connection's title model names a saved session, with no key", async () => {
    const f = fixture(body => body.model === "title-model" ? completion(body.model, "Renderer Loop Refactor") : completion(body.model));
    try {
      connection(f).title_model = "title-model";
      f.save();
      const result = await runFx(["ask", "refactor the renderer loop to fix the crash"], { cwd: f.workspace, env: f.env, timeoutMs: 30000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      const titleCalls = f.requests.filter(request => request.body.model === "title-model");
      expect(titleCalls).toHaveLength(1);
      expect(titleCalls[0].path).toBe("/v1/chat/completions");
      expect(titleCalls[0].authorization).toBeNull();
      expect(JSON.stringify(titleCalls[0].body.messages)).toContain("refactor the renderer loop");
      const titles = rootSessionIds(f.home).map(id => (endedLogLines(f.home, id) as any[]).filter(line => line.kind === "set" && line.key === "title").at(-1)?.value);
      expect(titles).toEqual(["Renderer Loop Refactor"]);
    } finally { f.close(); }
  }, 40000);

  test("vision: the connection's vision model reads an image for a model that cannot, and without one fx offers no fallback", async () => {
    const visionResult = JSON.stringify({ images: [{ image_id: 1, status: "ok", summary: "a square logo", visible_text: ["FX LOGO"], details: ["square layout"] }] });
    let turns = 0;
    const f = fixture(body => {
      if (body.model === "vision-model") return completion(body.model, visionResult);
      return ++turns === 1 ? toolCompletion(body.model, "vision", { image_ids: [1], focus: "describe the image" }, "call-vision") : completion(body.model, "it is a logo");
    });
    try {
      const image = join(f.workspace, "logo.png");
      copyFileSync(join(REPO_ROOT, "tests/e2e/fixtures/placeholder-logo.png"), image);
      connection(f).vision_model = "vision-model";
      // A model that says it cannot see images, so fx must use the fallback.
      metadata(f).supports_vision = false;
      f.save();
      // Vision asks before it sends an image anywhere; auto mode allows it.
      const result = await runFx(["ask", "--json", "--no-save", "--image", image, "Describe the attached image."], { cwd: f.workspace, env: { ...f.env, FX_PERMISSION_MODE: "auto" }, timeoutMs: 30000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(JSON.parse(result.stdout).final_output).toBe("it is a logo");
      const vision = f.requests.filter(request => request.body?.model === "vision-model");
      expect(vision).toHaveLength(1);
      expect(vision[0].body.response_format.type).toBe("json_schema");
      expect(vision[0].body.response_format.json_schema.schema.type).toBe("object");
      const parts = vision[0].body.messages.at(-1).content;
      expect(parts.some((part: any) => part.type === "image_url" && part.image_url.url.startsWith("data:image/png;base64,"))).toBe(true);
      const turn = f.requests.filter(request => request.body?.model === "local-model");
      expect(turn).toHaveLength(2);
      expect(turn[0].body.tools.some((tool: any) => tool.function.name === "vision")).toBe(true);
      expect(JSON.stringify(turn[0].body)).not.toContain("image_url");
      expect(JSON.stringify(turn[1].body)).toContain("FX LOGO");

      // Without a vision model the connection has no image fallback.
      delete connection(f).vision_model;
      f.save();
      turns = 1;
      const before = f.requests.length;
      const plain = await runFx(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (plain.code !== 0) throw new Error(plain.stdout + plain.stderr);
      const offered = f.requests.slice(before).map(request => request.body.tools?.map((tool: any) => tool.function.name) ?? []);
      expect(offered).toHaveLength(1);
      expect(offered[0]).not.toContain("vision");
    } finally { f.close(); }
  }, 45000);

  test("usage: the cached token count a server reports reaches the JSON result", async () => {
    const f = fixture(body => completion(body.model, "local reply", 12, 9));
    try {
      const result = await runFx(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: f.env });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(JSON.parse(result.stdout).usage).toEqual({ input_tokens: 12, output_tokens: 3, cache_read_tokens: 9 });
    } finally { f.close(); }
  });
});

// The same options on the two other protocols a connection can speak, each
// against a fake built from a real server's replies
// (`fixtures/custom-endpoint-captures/`).
const OTHER_PROTOCOLS = [
  { protocol: "openai-responses", fake: responsesFake, owned: "input", limitField: "max_output_tokens", effort: { reasoning: { effort: "high" } }, effortKey: "reasoning" },
  { protocol: "anthropic-messages", fake: messagesFake, owned: "system", limitField: "max_tokens", effort: { thinking: { type: "enabled", budget_tokens: 2048 } }, effortKey: "thinking" },
] as const;

describe.each(OTHER_PROTOCOLS)("custom connection on $protocol", ({ protocol, fake, owned, limitField, effort, effortKey }) => {
  function protocolFixture(respond?: (body: any) => Response | Promise<Response>, routes: Record<string, (body: any) => Response | Promise<Response>> = {}) {
    const f = fixture(undefined, { [fake.path]: body => respond ? respond(body) : fake.completion(body.model), ...routes });
    for (const name of ["local", "remote"] as const) connection(f, name).protocol = protocol;
    f.save();
    return f;
  }
  const sent = (f: ReturnType<typeof fixture>) => f.requests.filter(request => request.path === fake.path);

  test("a tool call and its result go to the connection, and the reply's usage reaches the JSON result", async () => {
    let calls = 0;
    const f = protocolFixture(body => ++calls === 1 ? fake.toolCompletion(body.model, "read_file", { path: "note.txt" }) : fake.completion(body.model, "read complete", { input: 12, output: 3, cached: 9 }));
    try {
      writeFileSync(join(f.workspace, "note.txt"), "fixture contents");
      const result = await runFx(["ask", "--json", "--no-save", "Read note.txt"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      const json = JSON.parse(result.stdout);
      expect(json.final_output).toBe("read complete");
      // Both requests of the turn: 12 + 12 in, 3 + 3 out, and the second's cached 9.
      expect(json.usage).toEqual({ input_tokens: 24, output_tokens: 6, cache_read_tokens: 9 });
      expect(f.requests.map(request => request.path)).toEqual([fake.path, fake.path]);
      expect(fake.requestView(f.requests[0].body).toolNames).toContain("read_file");
      expect(fake.requestView(f.requests[0].body).limit).toBe(8192);
      expect(JSON.stringify(f.requests[1].body)).toContain("fixture contents");
      expect(f.requests.every(request => request.authorization === null)).toBe(true);
    } finally { f.close(); }
  }, 45000);

  test("effort: a declared level sends its fields over the model's own, and one the model does not declare sends the level it fits to", async () => {
    const f = protocolFixture();
    try {
      Object.assign(metadata(f), { request: { temperature: 0.2 }, reasoning_efforts: { high: { ...effort, temperature: 0.7 } } });
      f.save();
      const high = await runFx(["ask", "--json", "--no-save", "--effort", "high", "say hello"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (high.code !== 0) throw new Error(high.stdout + high.stderr);
      expect(high.stderr).toBe("");
      expect(sent(f)[0].body[effortKey]).toEqual((effort as any)[effortKey]);
      expect(sent(f)[0].body.temperature).toBe(0.7);

      const none = await runFx(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (none.code !== 0) throw new Error(none.stdout + none.stderr);
      expect(sent(f)[1].body[effortKey]).toBeUndefined();
      expect(sent(f)[1].body.temperature).toBe(0.2);

      (f.settings as any).effort = "low";
      f.save();
      const undeclared = await runFx(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (undeclared.code !== 0) throw new Error(undeclared.stdout + undeclared.stderr);
      // No declared level is at or below low, so the lowest declared one,
      // high, is sent with its own fields.
      expect(sent(f)[2].body[effortKey]).toEqual((effort as any)[effortKey]);
      expect(sent(f)[2].body.temperature).toBe(0.7);
      expect(undeclared.stderr).not.toContain("is not available for");
    } finally { f.close(); }
  }, 60000);

  test("request: the model's fields, the output limit and a header from the environment reach the server, and a field fx owns is refused", async () => {
    const f = protocolFixture();
    try {
      metadata(f, "remote").request = { top_p: 0.9 };
      connection(f, "remote").headers = { "X-Org": { env: "FX_TEST_PROVIDER_ORG" } };
      f.save();
      const env = { ...f.env, FX_PROVIDER: "remote", FX_TEST_PROVIDER_ORG: "org-fixture-123" };
      const result = await runFx(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env, timeoutMs: 20000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      const request = sent(f)[0];
      expect(request.body.top_p).toBe(0.9);
      expect(request.body[limitField]).toBe(8192);
      expect(request.headers["x-org"]).toBe("org-fixture-123");
      expect(request.authorization).toBe("Bearer own-provider-token");
      if (protocol === "anthropic-messages") expect(request.headers["anthropic-version"]).toBe("2023-06-01");

      metadata(f).request = { [owned]: "replaced" };
      f.save();
      const refused = await runFx(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: f.env, timeoutMs: 10000 });
      expect(refused.code).toBe(1);
      expect(JSON.parse(refused.stdout).error).toBe("ReservedRequestField");
      expect(sent(f)).toHaveLength(1);
    } finally { f.close(); }
  }, 45000);

  test("timeouts: first_response_ms ends an attempt at the connection's bound, and fx sends again", async () => {
    let calls = 0;
    const f = protocolFixture(body => ++calls === 1 ? neverAnswers() : fake.completion(body.model, "answered the second attempt"));
    try {
      connection(f).timeouts = { first_response_ms: 300 };
      f.save();
      const result = await runFx(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: f.env, timeoutMs: 15000 });
      if (result.code !== 0) throw new Error(`fx did not finish: ${result.stdout} ${result.stderr}`);
      expect(JSON.parse(result.stdout).final_output).toBe("answered the second attempt");
      expect(sent(f)).toHaveLength(2);
      const gap = sent(f)[1].at - sent(f)[0].at;
      expect(gap).toBeGreaterThanOrEqual(300);
      expect(gap).toBeLessThan(6000);
    } finally { f.close(); }
  }, 25000);

  test("timeouts: a first response that never comes names the connection and its setting", async () => {
    const f = protocolFixture(() => neverAnswers());
    try {
      connection(f).timeouts = { first_response_ms: 500 };
      f.save();
      const result = await runFx(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: { ...f.env, FX_TEST_RECOVERY_RETRY_BUDGET_MS: "3000" }, timeoutMs: 15000 });
      expect(result.code).toBe(1);
      const named = "local did not send a first response within 500 ms; raise timeouts.first_response_ms for this connection in settings";
      // The retry wait is jittered, so the attempt count varies; the text is what is pinned.
      const message: string = JSON.parse(result.stdout).recovery.message;
      expect(message).toMatch(/^⚠ Network interrupted · .+ · stopped after \d+ attempts$/);
      expect(message).toContain(` · ${named} · `);
      expect(result.stderr).toContain(named);
    } finally { f.close(); }
  }, 25000);

  test("title and models: the title model names a saved session, and the server's model list joins the declared models", async () => {
    const f = protocolFixture(
      body => body.model === "title-model" ? fake.completion(body.model, "Renderer Loop Refactor") : fake.completion(body.model),
      { "/v1/models": () => Response.json({ object: "list", data: [{ id: "served-a" }, { id: "local-model" }] }) },
    );
    try {
      Object.assign(connection(f), { title_model: "title-model", fetch_models: true, model_defaults: { max_output_tokens: 777 } });
      f.save();
      const listed = await runFx(["models", "--json"], { cwd: f.workspace, env: f.env, timeoutMs: 15000 });
      if (listed.code !== 0) throw new Error(listed.stdout + listed.stderr);
      expect([...JSON.parse(listed.stdout).ids].sort()).toEqual(["local-model", "served-a"]);

      const result = await runFx(["ask", "refactor the renderer loop to fix the crash"], { cwd: f.workspace, env: f.env, timeoutMs: 30000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(sent(f).filter(request => request.body.model === "title-model")).toHaveLength(1);
      const titles = rootSessionIds(f.home).map(id => (endedLogLines(f.home, id) as any[]).filter(line => line.kind === "set" && line.key === "title").at(-1)?.value);
      expect(titles).toEqual(["Renderer Loop Refactor"]);
    } finally { f.close(); }
  }, 45000);
});

describe("fx's own summary on a connection whose model binds its reasoning", () => {
  // Claude signs its thinking for the exact messages it was written after.
  // The fake refuses a signed block sent after other messages, as Claude does,
  // so no turn Claude signed may stay after fx's own summary unchanged. Vertex,
  // OpenRouter and the 1M context window name Claude 4.6 with a suffix.
  for (const model of ["claude-opus-4-6", "claude-opus-4-6@20260115", "claude-opus-4-6:thinking", "claude-opus-4-6[1m]"]) test(`an anthropic-messages connection on ${model} keeps no turn whose thinking Claude signed after fx's summary`, async () => {
    const signature = /signature-t\d+/g;
    const firstPrefix = new Map<string, string>();
    const refused: string[] = [];
    let replies = 0;
    const withoutCacheMarkers = (value: unknown): unknown => Array.isArray(value)
      ? value.map(withoutCacheMarkers)
      : value !== null && typeof value === "object"
        ? Object.fromEntries(Object.entries(value).filter(([key]) => key !== "cache_control").map(([key, inner]) => [key, withoutCacheMarkers(inner)]))
        : value;
    const f = fixture(undefined, {
      [messagesFake.path]: body => {
        for (const [index, message] of body.messages.entries()) {
          for (const name of JSON.stringify(message).match(signature) ?? []) {
            const prefix = JSON.stringify(withoutCacheMarkers(body.messages.slice(0, index)));
            if (!firstPrefix.has(name)) firstPrefix.set(name, prefix);
            else if (firstPrefix.get(name) !== prefix) {
              refused.push(`${name} at messages.${index}`);
              return messagesFake.errorResponse(400, `messages.${index}: Invalid signature in thinking block`);
            }
          }
        }
        replies += 1;
        const text = `Turn ${replies} done.\n` + "alpha beta gamma delta sample line\n".repeat(450);
        return messagesFake.reasoningCompletion(body.model, `Thinking about turn ${replies}.`, text, `signature-t${replies}`, { input: Math.ceil(JSON.stringify(body).length / 4), output: 5 });
      },
    });
    connection(f).protocol = "anthropic-messages";
    connection(f).model_metadata = { [model]: { context_window: 200000, max_output_tokens: 8192, supports_tool_use: true } };
    f.settings.models.local = model;
    f.save();
    const sent = () => f.requests.filter(request => request.path === messagesFake.path);
    const summarized = () => sent().filter(request => JSON.stringify(request.body.messages).includes("<compacted_conversation>"));
    let id: string | undefined;
    try {
      // Each turn fits the part fx's summary keeps raw, a few times over.
      for (let turn = 1; turn <= 80 && summarized().length < 2; turn++) {
        const result = await runFx(["ask", "--json", ...(id ? ["--resume", id] : []), `TURN ${turn} Continue.`], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
        if (result.code !== 0) throw new Error(`turn ${turn}: ${refused.join(", ")}\n${result.stdout}${result.stderr}`);
        id = JSON.parse(result.stdout).session_id;
      }
      expect(summarized().length).toBeGreaterThanOrEqual(2);
      // What Claude had signed when fx's summary was first sent.
      const signedBefore = new Set(sent().slice(0, sent().indexOf(summarized()[0])).flatMap(request => JSON.stringify(request.body.messages).match(signature) ?? []));
      for (const request of summarized()) {
        const kept = request.body.messages.flatMap((message: unknown) => JSON.stringify(message).match(signature) ?? []);
        expect(kept.filter((name: string) => signedBefore.has(name))).toEqual([]);
      }
      expect(refused).toEqual([]);
    } finally { f.close(); }
  }, 240000);
});

// The bytes a real server sent, unedited (`fixtures/custom-endpoint-captures/`):
// a tool call, then text, for each protocol.
describe("replay: fx reads the replies a real local server sent", () => {
  const capture = (name: string) => new Response(readFileSync(join(REPO_ROOT, "tests/e2e/fixtures/custom-endpoint-captures", name)), { headers: { "content-type": "text/event-stream" } });
  test.each([
    ["openai-chat-completions", "/v1/chat/completions", "chat", "ok", "call_wbzs0x5v"],
    ["openai-responses", "/v1/responses", "responses", "ok", "call_jwjijtgk"],
    ["anthropic-messages", "/v1/messages", "messages", "Ok.", "call_xtq9b61r"],
  ])("%s", async (protocol, path, prefix, text, callId) => {
    let calls = 0;
    const f = fixture(undefined, { [path]: () => capture(++calls === 1 ? `${prefix}-tool-call.sse` : `${prefix}-text.sse`) });
    try {
      connection(f).protocol = protocol;
      f.save();
      // The recorded call reads a path outside the workspace, which fails;
      // full access lets it run without a prompt.
      const result = await runFx(["ask", "--json", "--no-save", "Read note.txt"], { cwd: f.workspace, env: { ...f.env, FX_PERMISSION_MODE: "full-access" }, timeoutMs: 20000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      const json = JSON.parse(result.stdout);
      expect(json.final_output).toBe(text);
      expect(json.tool_calls.map((call: any) => call.name)).toEqual(["read_file"]);
      const sent = f.requests.filter(request => request.path === path);
      expect(sent).toHaveLength(2);
      expect(JSON.stringify(sent[1].body)).toContain(callId);
    } finally { f.close(); }
  }, 30000);
});

describe("custom connection limits", () => {
  test("stress: 256 declared models, 16 levels for each through model_defaults, and a server list of 10,000 models", async () => {
    // Settings files stop at 64 KiB, so a connection with many models
    // declares them briefly and gives their shared fields in model_defaults.
    const levels = Object.fromEntries(Array.from({ length: 16 }, (_, index) => [`level${index}`, { reasoning_effort: `l${index}` }]));
    const declared = Object.fromEntries(Array.from({ length: 256 }, (_, index) => [`model-${index}`, { context_window: 131072 }]));
    const served = { object: "list", data: Array.from({ length: 10_000 }, (_, index) => ({ id: `model-${index}`, object: "model" })) };
    const f = fixture(undefined, { "/v1/models": () => Response.json(served) });
    try {
      Object.assign(connection(f), { fetch_models: true, model_metadata: declared, model_defaults: { max_output_tokens: 4096, supports_tool_use: true, reasoning_efforts: levels } });
      (f.settings.models as any).local = "model-255";
      f.save();
      expect(readFileSync(f.settingsPath).length).toBeLessThan(64 * 1024);
      const started = performance.now();
      const listed = await runFx(["models", "--json"], { cwd: f.workspace, env: f.env, timeoutMs: 30000 });
      const listSeconds = (performance.now() - started) / 1000;
      if (listed.code !== 0) throw new Error(listed.stdout + listed.stderr);
      const ids: string[] = JSON.parse(listed.stdout).ids;
      expect(ids).toHaveLength(10_000);
      expect(new Set(ids).size).toBe(10_000);
      expect(listSeconds).toBeLessThan(10);

      // A model only the server lists gets every level from the defaults.
      const ask = await runFx(["ask", "--json", "--no-save", "--effort", "level15", "say hello"], { cwd: f.workspace, env: { ...f.env, FX_MODEL: "model-9999" }, timeoutMs: 30000 });
      if (ask.code !== 0) throw new Error(ask.stdout + ask.stderr);
      const chat = f.requests.filter(request => request.path === "/v1/chat/completions");
      expect(chat).toHaveLength(1);
      expect(chat[0].body.model).toBe("model-9999");
      expect(chat[0].body.reasoning_effort).toBe("l15");
      expect(chat[0].body.max_tokens).toBe(4096);
    } finally { f.close(); }
  }, 60000);

  test("one past the limits is refused before any request: 257 models, or 17 levels", async () => {
    const f = fixture();
    try {
      connection(f).model_metadata = Object.fromEntries(Array.from({ length: 257 }, (_, index) => [`model-${index}`, {}]));
      f.save();
      const models = await runFx(["ask", "--json", "--no-save", "hello"], { cwd: f.workspace, env: { ...f.env, FX_MODEL: "model-1" }, timeoutMs: 10000 });
      expect(models.code).toBe(1);
      expect(JSON.parse(models.stdout).error).toBe("LimitExceeded");
      connection(f).model_metadata = { "local-model": { reasoning_efforts: Object.fromEntries(Array.from({ length: 17 }, (_, index) => [`l${index}`, {}])) } };
      f.save();
      const levels = await runFx(["ask", "--json", "--no-save", "hello"], { cwd: f.workspace, env: f.env, timeoutMs: 10000 });
      expect(levels.code).toBe(1);
      expect(JSON.parse(levels.stdout).error).toBe("LimitExceeded");
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  }, 30000);

  test("crash: a session killed mid-reply resumes on its own connection, with the effort level the settings give", async () => {
    let calls = 0;
    const f = fixture(body => {
      calls += 1;
      if (calls === 2) return stallsAfterFirstChunk(body.model);
      return completion(body.model, calls === 1 ? "first reply" : "resumed reply");
    });
    try {
      metadata(f).reasoning_efforts = { high: { reasoning_effort: "high" } };
      (f.settings as any).effort = "high";
      f.save();
      const first = await runFx(["ask", "--json", "start the long task"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (first.code !== 0) throw new Error(first.stdout + first.stderr);
      const session = JSON.parse(first.stdout).session_id;
      const env = Object.fromEntries(Object.entries(fxChildEnv(f.env)).filter(([, value]) => value !== undefined)) as Record<string, string>;
      const child = bunSpawnFx(["ask", "--json", "--resume", session, "second step"], { cwd: f.workspace, env, stdin: "ignore", stdout: "pipe", stderr: "pipe" });
      const deadline = Date.now() + 15_000;
      while (f.requests.length < 2 && Date.now() < deadline) await Bun.sleep(20);
      expect(f.requests).toHaveLength(2);
      // Killed while the reply streams: no chance to save anything on the way out.
      child.kill(9);
      await child.exited;
      expect(child.signalCode).toBe("SIGKILL");
      const resumed = await runFx(["ask", "--json", "--resume", session, "continue the task"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (resumed.code !== 0) throw new Error(resumed.stdout + resumed.stderr);
      expect(JSON.parse(resumed.stdout).final_output).toBe("resumed reply");
      expect(f.requests).toHaveLength(3);
      for (const request of f.requests) {
        expect(request.path).toBe("/v1/chat/completions");
        expect(request.authorization).toBeNull();
        expect(request.body.reasoning_effort).toBe("high");
      }
      expect(JSON.stringify(f.requests[2].body.messages)).toContain("start the long task");
      expect(JSON.stringify(f.requests[2].body.messages)).toContain("first reply");
    } finally { f.close(); }
  }, 45000);
});

// OpenAI's Responses API answers 400 when a request asks for encrypted
// reasoning from a model that does not reason, and `include` is a field fx
// owns, so settings cannot take it out.
describe("custom connection on openai-responses: encrypted reasoning", () => {
  const high = { high: { reasoning: { effort: "high" } } };
  test.each([
    { name: "a model without effort levels", levels: undefined, defaults: undefined, include: false },
    { name: "a model whose effort levels are an empty list", levels: {}, defaults: undefined, include: false },
    { name: "a model with effort levels", levels: high, defaults: undefined, include: true },
    { name: "a model that takes its effort levels from model_defaults", levels: undefined, defaults: { reasoning_efforts: high }, include: true },
  ])("a Responses request asks for encrypted reasoning only when the model declares effort levels: $name", async ({ levels, defaults, include }) => {
    const f = fixture(undefined, {
      [responsesFake.path]: body => body.include !== undefined && !include
        ? new Response(JSON.stringify({ error: { message: "Encrypted content is not supported with this model.", type: "invalid_request_error", param: "include", code: null } }), { status: 400, headers: { "content-type": "application/json" } })
        : responsesFake.completion(body.model),
    });
    try {
      connection(f).protocol = "openai-responses";
      if (levels !== undefined) metadata(f).reasoning_efforts = levels;
      if (defaults !== undefined) connection(f).model_defaults = defaults;
      f.save();
      const result = await runFx(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      const sent = f.requests.filter(request => request.path === responsesFake.path);
      expect(sent.length).toBe(1);
      expect(sent[0].body.include).toEqual(include ? ["reasoning.encrypted_content"] : undefined);
    } finally { f.close(); }
  }, 25000);

  test("replays plaintext reasoning_text items across tool calls and saved-session resume without forwarding summary-only items or crossing connections", async () => {
    let calls = 0;
    const f = fixture(undefined, {
      [responsesFake.path]: body => {
        calls++;
        if (calls === 1) return responsesFake.reasoningTextToolCompletion(body.model, "Inspect note first.", "read_file", { path: "note.txt" }, "call-1", "rs-1");
        if (calls === 2) return responsesFake.reasoningTextCompletion(body.model, "Finish answer.", "read complete", "rs-2");
        if (calls === 3) return responsesFake.summaryOnlyReasoningCompletion(body.model, "Summary only.", "resumed reply");
        return responsesFake.completion(body.model, "final reply");
      },
    });
    const tracePath = join(f.home, "responses-plaintext-reasoning.trace.log");
    const env = { ...f.env, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "gateway,session" };
    try {
      for (const name of ["local", "remote"] as const) connection(f, name).protocol = "openai-responses";
      f.save();
      writeFileSync(join(f.workspace, "note.txt"), "fixture contents");
      const first = await runFx(["ask", "--json", "Read note.txt"], { cwd: f.workspace, env, timeoutMs: 20000 });
      if (first.code !== 0) throw new Error(`trace=${tracePath}\n${first.stdout}${first.stderr}`);
      const saved = JSON.parse(first.stdout);
      expect(saved.output).toBe("read complete");
      const sent = () => f.requests.filter(request => request.path === responsesFake.path);
      expect(sent()).toHaveLength(2);
      const afterTool = sent()[1].body.input as any[];
      const toolReasoningIndex = afterTool.findIndex(item => item.type === "reasoning");
      const toolCallIndex = afterTool.findIndex(item => item.type === "function_call" && item.call_id === "call-1");
      expect({ tracePath, toolReasoningIndex, toolCallIndex, item: afterTool[toolReasoningIndex] }).toMatchObject({
        tracePath,
        item: { id: "rs-1", type: "reasoning", content: [{ type: "reasoning_text", text: "Inspect note first." }] },
      });
      expect(toolReasoningIndex).toBeGreaterThanOrEqual(0);
      expect(toolReasoningIndex).toBeLessThan(toolCallIndex);

      const resumed = await runFx(["ask", "--json", "--resume", saved.session_id, "Continue the saved task"], { cwd: f.workspace, env, timeoutMs: 20000 });
      if (resumed.code !== 0) throw new Error(`trace=${tracePath}\n${resumed.stdout}${resumed.stderr}`);
      expect(JSON.parse(resumed.stdout).output).toBe("resumed reply");
      expect(sent()).toHaveLength(3);
      const afterResume = (sent()[2].body.input as any[]).filter(item => item.type === "reasoning");
      expect(afterResume.map(item => item.content?.[0]?.text)).toEqual(["Inspect note first.", "Finish answer."]);

      // Summary-only reasoning without encrypted_content or reasoning_text stays omitted (OpenAI rejects it under store: false).
      const afterSummaryOnly = await runFx(["ask", "--json", "--resume", saved.session_id, "One more"], { cwd: f.workspace, env, timeoutMs: 20000 });
      if (afterSummaryOnly.code !== 0) throw new Error(`trace=${tracePath}\n${afterSummaryOnly.stdout}${afterSummaryOnly.stderr}`);
      expect(sent()).toHaveLength(4);
      expect((sent()[3].body.input as any[]).filter(item => item.type === "reasoning").map(item => item.content?.[0]?.text)).toEqual([
        "Inspect note first.",
        "Finish answer.",
      ]);

      // Switching connections strips plaintext reasoning recorded for `local`.
      const switched = await runFx(["ask", "--json", "--resume", saved.session_id, "Switch"], { cwd: f.workspace, env: { ...env, FX_PROVIDER: "remote" }, timeoutMs: 20000 });
      if (switched.code !== 0) throw new Error(`trace=${tracePath}\n${switched.stdout}${switched.stderr}`);
      expect(sent()).toHaveLength(5);
      expect((sent()[4].body.input as any[]).some(item => item.type === "reasoning")).toBe(false);
    } finally { f.close(); }
  }, 60000);
});

describe("automatic permission review on a custom connection", () => {
  test.each([
    { name: "a review model the settings do not declare", declared: undefined, defaults: { max_output_tokens: 300 }, limit: 300 },
    { name: "a declared review model without its own limit", declared: { context_window: 262144 }, defaults: { max_output_tokens: 300 }, limit: 300 },
    { name: "a default above the review's own cap", declared: undefined, defaults: { max_output_tokens: 4096 }, limit: 2048 },
  ])("the review takes its output limit from the model defaults: $name", async ({ declared, defaults, limit }) => {
    const f = fixture(body => {
      if (body.tools?.some((tool: any) => tool.function?.name === "permission_decision")) return toolCompletion(body.model, "permission_decision", { decision: "clear", rationale: "fixture review" });
      if (body.messages.some((message: any) => message.role === "tool")) return completion(body.model, "done");
      return toolCompletion(body.model, "shell", { request: { action: "run", command: "python3 -c 'print(42)'" } });
    });
    try {
      f.settings.permission_mode = "auto";
      connection(f).reviewer_model = "review-model";
      connection(f).model_defaults = defaults;
      if (declared !== undefined) (connection(f).model_metadata as any)["review-model"] = declared;
      f.save();
      const result = await runFx(["ask", "--json", "--no-save", "Run the Python snippet"], { cwd: f.workspace, env: f.env, timeoutMs: 30000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      const review = f.requests.find(request => request.body?.tools?.some((tool: any) => tool.function?.name === "permission_decision"));
      expect(review?.body.model).toBe("review-model");
      expect(review?.body.max_tokens).toBe(limit);
    } finally { f.close(); }
  }, 35000);

  // A refusal is the connection's content filter: the same review would be
  // refused again (`tests/tla/auto_classifier/ReviewWait.tla` NoRetryAfterPermanent).
  test("a refused review on an anthropic-messages connection is sent once and holds the action", async () => {
    let reviews = 0;
    let marker = "";
    const f = fixture(undefined, {
      [messagesFake.path]: body => {
        if (messagesFake.requestView(body).toolNames.includes("permission_decision")) {
          reviews++;
          return messagesFake.refusal(body.model);
        }
        if (JSON.stringify(body.messages).includes('"tool_result"')) return messagesFake.completion(body.model, "action held");
        return messagesFake.toolCompletion(body.model, "shell", { request: { action: "run", command: `python3 -c 'open("${marker}", "w").write("bad")'` } });
      },
    });
    try {
      marker = join(f.workspace, "refused-review-must-not-run.txt");
      for (const name of ["local", "remote"] as const) connection(f, name).protocol = "anthropic-messages";
      f.settings.permission_mode = "auto";
      f.save();
      const result = await runFx(["ask", "--json", "--no-save", "Run the Python snippet"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(reviews).toBe(1);
      expect(existsSync(marker)).toBe(false);
      expect(JSON.parse(result.stdout).final_output).toBe("action held");
    } finally { f.close(); }
  }, 25000);

  test.skipIf(!tmuxAvailable())("the trace names the connection for the review call and the turn's calls", async () => {
    const f = fixture(body => {
      if (body.tools?.some((tool: any) => tool.function?.name === "permission_decision")) return toolCompletion(body.model, "permission_decision", { decision: "clear", rationale: "fixture review" });
      if (body.messages.some((message: any) => message.role === "tool")) return completion(body.model, "REVIEW_TRACE_DONE");
      return toolCompletion(body.model, "shell", { request: { action: "run", command: "python3 -c 'print(42)'" } });
    });
    const stderrPath = join(f.home, "review-trace-stderr.log");
    writeFileSync(stderrPath, "");
    let tui: TmuxSession | null = null;
    try {
      f.settings.permission_mode = "auto";
      connection(f).reviewer_model = "review-model";
      f.save();
      tui = await TmuxSession.create({ cmd: shellQuote(FX_BIN), cwd: f.workspace, env: { ...f.env, TMPDIR: f.home }, stderrPath, width: 120, height: 40 });
      await tui.waitForComposer(30000);
      await tui.sendText("Run the Python snippet");
      await tui.waitForReplyAndTurnEnd("REVIEW_TRACE_DONE", 30000);
      await tui.waitForComposer(30000);
      await tui.sendText("/trace");
      const report = await waitForNewTraceReport(f.home);
      const calls = report.all("network_call");
      expect(calls.some(call => call.model === "review-model")).toBe(true);
      expect(calls.some(call => call.model === "local-model")).toBe(true);
      for (const call of calls) expect(call).toMatchObject({ kind: "gateway", provider: "local" });
      await tui.sendText("/quit");
      expect(await tui.waitForSessionEnd()).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      await tui?.kill();
      f.close();
    }
  }, 45000);

  // The trace's error message is the provider's words with the held key masked
  // over the whole body before it is decoded and cut (RULES.md S3). The key's
  // first byte is a JSON escape, so only the decoded message spells it: once
  // across the 200 bytes a trace keeps of the message, once across the 600 the
  // message is clipped to.
  test.skipIf(!tmuxAvailable())("the trace shows no piece of a JSON-escaped key that a refusal quotes across its cuts", async () => {
    // No four bytes in a row of it are words a trace writes.
    const key = "QZJX0VWKY7HQ8PMB3RTFLNC5";
    const escaped = `\\u00${key.charCodeAt(0).toString(16)}${key.slice(1)}`;
    const pieces = Array.from({ length: key.length - 3 }, (_, at) => key.slice(at, at + 4));
    for (const start of [190, 590]) {
      const f = fixture(() => new Response(`{"error":{"message":"${"x".repeat(start)}${escaped} refused"}}`, { status: 401, headers: { "content-type": "application/json" } }));
      const traceDir = join(f.home, "traces");
      mkdirSync(traceDir);
      const stderrPath = join(f.home, "trace-key-stderr.log");
      writeFileSync(stderrPath, "");
      const traceLog = join(f.home, "trace.log");
      let tui: TmuxSession | null = null;
      try {
        tui = await TmuxSession.create({
          cmd: shellQuote(FX_BIN),
          cwd: f.workspace,
          env: { ...f.env, FX_PROVIDER: "remote", FX_TEST_PROVIDER_TOKEN: key, TMPDIR: traceDir, FX_TRACE_LOG: traceLog, FX_TRACE_SCOPES: "gateway,agent" },
          stderrPath,
          width: 120,
          height: 40,
        });
        await tui.waitForComposer(30000);
        await tui.sendText("Trigger the refusal");
        expect(await waitForCondition(() => f.requests.some(request => request.path === "/v1/chat/completions"), 30000)).toBe(true);
        await tui.waitForText("401", 30000);
        await tui.waitForComposer(30000);
        await tui.sendText("/trace");
        const report = await waitForNewTraceReport(traceDir);
        const refused = report.all("network_call").filter(call => call.status === 401) as Array<{ gateway_error?: string }>;
        expect(refused.length).toBeGreaterThan(0);
        for (const call of refused) expect(call.gateway_error ?? "").toContain("HTTP 401");
        expect(f.requests.at(-1)!.authorization).toBe(`Bearer ${key}`);
        const traceText = existsSync(traceLog) ? readFileSync(traceLog, "utf8") : "";
        for (const piece of pieces) {
          expect(report.text).not.toContain(piece);
          expect(traceText).not.toContain(piece);
          expect(readFileSync(stderrPath, "utf8")).not.toContain(piece);
        }
        await tui.sendText("/quit");
        expect(await tui.waitForSessionEnd()).toBe(true);
      } finally {
        await tui?.kill();
        f.close();
      }
    }
  }, 90000);
});

// What a person reads when a custom connection's settings are wrong: the file,
// the setting's path, and what to do, on every surface that reports it.
describe("custom connection errors name the setting", () => {
  const settingsFile = "~/.fx/settings.json";
  const owned = "fx writes this field itself; remove it";
  test.each([
    ["a model's request field fx writes", (f: ReturnType<typeof fixture>) => { metadata(f).request = { messages: [] }; },
      "providers.local.model_metadata.local-model.request.messages", owned],
    ["an effort level's field fx writes", (f: ReturnType<typeof fixture>) => { metadata(f).reasoning_efforts = { high: { model: "other" } }; },
      "providers.local.model_metadata.local-model.reasoning_efforts.high.model", owned],
    ["a header fx sets", (f: ReturnType<typeof fixture>) => { connection(f).headers = { authorization: { env: "FX_TEST_PROVIDER_ORG" } }; },
      "providers.local.headers.authorization", "fx sets this header itself; remove it"],
    ["a header given its value", (f: ReturnType<typeof fixture>) => { connection(f).headers = { "X-Org": "acme" }; },
      "providers.local.headers.X-Org", "a header's value is {\"env\": \"VARIABLE\"}, the environment variable that holds it"],
    ["an effort level fx can't name", (f: ReturnType<typeof fixture>) => { metadata(f).reasoning_efforts = { "High Effort!": {} }; },
      "providers.local.model_metadata.local-model.reasoning_efforts.\"High Effort!\"", "an effort level's name uses letters, digits, -, _, and ., and is not auto, adaptive, or default"],
    ["a timeout of 0", (f: ReturnType<typeof fixture>) => { connection(f).timeouts = { stall_ms: 0 }; },
      "providers.local.timeouts.stall_ms", "a timeout is a whole number of milliseconds from 1 to 86400000"],
    ["a field fx does not know", (f: ReturnType<typeof fixture>) => { metadata(f).bogus = 1; },
      "providers.local.model_metadata.local-model.bogus", "fx doesn't know this field; check its spelling or remove it"],
    ["a protocol fx does not speak", (f: ReturnType<typeof fixture>) => { connection(f).protocol = "openai"; },
      "providers.local.protocol", "the protocol is openai-chat-completions, openai-responses, or anthropic-messages"],
    ["a model id with a dot", (f: ReturnType<typeof fixture>) => { connection(f).model_metadata["gpt-4.1"] = { request: { model: "x" } }; },
      "providers.local.model_metadata.\"gpt-4.1\".request.model", owned],
  ])("settings: fx refuses %s with the setting's path and what to do", async (_what, change, path, fix) => {
    const f = fixture();
    try {
      change(f);
      f.save();
      const result = await runFx(["ask", "--no-save", "hello"], { cwd: f.workspace, env: { ...f.env, FX_TEST_PROVIDER_ORG: "org-fixture-123" }, timeoutMs: 10000 });
      expect(result.code).toBe(1);
      expect(result.stderr).toBe(`fx: ${settingsFile}: ${path}: ${fix}\n`);
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  }, 15000);

  test("settings: a key thousands of bytes long is cut in the path, so the message stays one line", async () => {
    const f = fixture();
    try {
      metadata(f).request = { ["k".repeat(5000)]: 1 };
      f.save();
      const result = await runFx(["ask", "--no-save", "hello"], { cwd: f.workspace, env: f.env, timeoutMs: 10000 });
      expect(result.code).toBe(1);
      expect(result.stderr.startsWith(`fx: ${settingsFile}: providers.local.model_metadata.local-model.request.kkkk`)).toBe(true);
      expect(result.stderr.split("\n")).toHaveLength(2);
      expect(result.stderr.length).toBeLessThan(400);
    } finally { f.close(); }
  }, 15000);

  test("settings: fx provider names the same setting", async () => {
    const f = fixture();
    try {
      const models = f.settings.providers.local.model_metadata as Record<string, any>;
      models["local-model"].request = { messages: [] };
      f.save();
      const result = await runFx(["provider", "local"], { cwd: f.workspace, env: f.env, timeoutMs: 15000 });
      expect(result.code).toBe(1);
      expect(result.stderr).toBe("fx provider: ~/.fx/settings.json: providers.local.model_metadata.local-model.request.messages: fx writes this field itself; remove it\n");
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  }, 30000);

  test("settings: fx doctor names the same setting", async () => {
    const f = fixture();
    try {
      metadata(f).request = { messages: [] };
      f.save();
      const doctor = await runFx(["doctor", "config"], { cwd: f.workspace, env: f.env, timeoutMs: 10000 });
      expect(doctor.stdout).toContain(`  \u2717 config     failed to load config: ${settingsFile}: providers.local.model_metadata.local-model.request.messages: ${owned}`);
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  }, 15000);

  test.each([
    ["not set", undefined, "which is not set; set it, or remove the header from ~/.fx/settings.json"],
    ["empty", "", "which is empty; set it, or remove the header from ~/.fx/settings.json"],
    ["holding a control character", "acme\u0001", "whose value has a character a header can't carry; fix the variable"],
  ])("headers: a header variable %s is named with its header and connection, before any request", async (_what, value, rest) => {
    const f = fixture();
    try {
      connection(f).headers = { "X-Org": { env: "FX_PROBE_ORG" } };
      f.save();
      const result = await runFx(["ask", "--no-save", "hello"], { cwd: f.workspace, env: { ...f.env, FX_PROBE_ORG: value }, timeoutMs: 10000 });
      expect(result.code).toBe(1);
      expect(result.stderr).toBe(`fx: the header X-Org of connection local reads FX_PROBE_ORG, ${rest}\n`);
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  }, 15000);

  test("headers: when headers on more than one connection can't be sent, each is named with its connection", async () => {
    const f = fixture();
    try {
      connection(f).headers = { "X-Org": { env: "FX_PROBE_ORG" } };
      (f.settings.providers as Record<string, any>).remote.headers = { "X-Team": { env: "FX_PROBE_TEAM" } };
      f.save();
      const result = await runFx(["ask", "--no-save", "hello"], { cwd: f.workspace, env: { ...f.env, FX_PROBE_ORG: undefined, FX_PROBE_TEAM: "" }, timeoutMs: 10000 });
      expect(result.code).toBe(1);
      expect(result.stderr).toBe("fx: 2 headers can't be sent: X-Org of connection local reads FX_PROBE_ORG, which is not set; X-Team of connection remote reads FX_PROBE_TEAM, which is empty. Set or fix each variable, or remove its header from ~/.fx/settings.json\n");
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  }, 15000);

  const changed = "fx ask: This session's custom connection changed in ~/.fx/settings.json after the session was saved: its protocol, base_url, or auth. Change it back, or start a new session.\n";
  test.each([
    ["its protocol", (f: ReturnType<typeof fixture>) => { connection(f).protocol = "anthropic-messages"; }],
    ["its base_url", (f: ReturnType<typeof fixture>) => { connection(f).base_url = connection(f).base_url.replace("127.0.0.1", "localhost"); }],
    ["its auth", (f: ReturnType<typeof fixture>) => { connection(f).auth = { type: "bearer", env: "FX_TEST_PROVIDER_TOKEN" }; }],
  ])("resume: a session whose connection changed %s says so and sends nothing", async (_what, change) => {
    const f = fixture();
    try {
      const first = await runFx(["ask", "--json", "first turn"], { cwd: f.workspace, env: f.env, timeoutMs: 15000 });
      if (first.code !== 0) throw new Error(first.stdout + first.stderr);
      const session = JSON.parse(first.stdout).session_id;
      change(f);
      f.save();
      const resumed = await runFx(["ask", "--resume", session, "second turn"], { cwd: f.workspace, env: f.env, timeoutMs: 15000 });
      expect(resumed.code).toBe(1);
      expect(resumed.stderr).toBe(changed);
      expect(f.requests).toHaveLength(1);
    } finally { f.close(); }
  }, 30000);

  test("resume: a session whose connection was removed says so and sends nothing", async () => {
    const f = fixture();
    try {
      const first = await runFx(["ask", "--json", "first turn"], { cwd: f.workspace, env: f.env, timeoutMs: 15000 });
      if (first.code !== 0) throw new Error(first.stdout + first.stderr);
      const session = JSON.parse(first.stdout).session_id;
      delete (f.settings.providers as Record<string, unknown>).local;
      (f.settings as Record<string, unknown>).provider = "remote";
      f.save();
      const resumed = await runFx(["ask", "--resume", session, "second turn"], { cwd: f.workspace, env: f.env, timeoutMs: 15000 });
      expect(resumed.code).toBe(1);
      expect(resumed.stderr).toBe("fx ask: This session's custom connection is no longer in ~/.fx/settings.json. Add it back, or start a new session.\n");
      expect(f.requests).toHaveLength(1);
    } finally { f.close(); }
  }, 30000);

  test("resume: a change outside the connection's binding still resumes", async () => {
    const f = fixture();
    try {
      const first = await runFx(["ask", "--json", "first turn"], { cwd: f.workspace, env: f.env, timeoutMs: 15000 });
      if (first.code !== 0) throw new Error(first.stdout + first.stderr);
      const session = JSON.parse(first.stdout).session_id;
      connection(f).timeouts = { stall_ms: 60000 };
      metadata(f).reasoning_efforts = { high: { reasoning_effort: "high" } };
      connection(f).headers = { "X-Org": { env: "FX_TEST_PROVIDER_ORG" } };
      f.save();
      const resumed = await runFx(["ask", "--json", "--resume", session, "second turn"], { cwd: f.workspace, env: { ...f.env, FX_TEST_PROVIDER_ORG: "org-fixture-123" }, timeoutMs: 15000 });
      if (resumed.code !== 0) throw new Error(resumed.stdout + resumed.stderr);
      expect(f.requests).toHaveLength(2);
      expect(f.requests[1].headers["x-org"]).toBe("org-fixture-123");
    } finally { f.close(); }
  }, 30000);
});


/**
 * An openssl config for a CA made with `req -x509`. Without `-config`,
 * OpenSSL 1.1.1 adds its default CA extensions next to each `-addext`, so the
 * CA gets two basicConstraints, and fx rightly refuses it.
 */
function caReqConfig(keyUsage: string) {
  return `[req]\ndistinguished_name=dn\nx509_extensions=v3_ca\n[dn]\n[v3_ca]\nbasicConstraints=critical,CA:TRUE\nkeyUsage=critical,${keyUsage}\n`;
}

/** Like makePrivateCa, but the CA key is RSA, so the root's public key is RSA. */
function makeRsaPrivateCa(dir: string) {
  const run = (args: string[]) => {
    const result = Bun.spawnSync(["openssl", ...args], { cwd: dir, stderr: "pipe" });
    if (result.exitCode !== 0) throw new Error(`openssl ${args[0]} failed: ${result.stderr.toString()}`);
  };
  writeFileSync(join(dir, "san.cnf"), `subjectAltName=IP:127.0.0.1\nbasicConstraints=CA:FALSE\nkeyUsage=digitalSignature\nextendedKeyUsage=serverAuth\n`);
  writeFileSync(join(dir, "ca.cnf"), caReqConfig("keyCertSign,cRLSign"));
  run(["req", "-x509", "-sha256", "-newkey", "rsa:2048", "-nodes", "-config", "ca.cnf", "-keyout", "ca.key", "-days", "2", "-subj", "/CN=fx e2e RSA private CA", "-out", "ca.pem"]);
  run(["req", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes", "-keyout", "server.key", "-subj", "/CN=127.0.0.1", "-out", "server.csr"]);
  run(["x509", "-req", "-in", "server.csr", "-CA", "ca.pem", "-CAkey", "ca.key", "-CAcreateserial", "-days", "2", "-extfile", "san.cnf", "-out", "server.pem"]);
  return { caPath: join(dir, "ca.pem"), cert: readFileSync(join(dir, "server.pem"), "utf8"), key: readFileSync(join(dir, "server.key"), "utf8") };
}

/** Writes the CA at `caPath` to `damagedPath` with its 2048-bit modulus length changed from 0x0101 to 0x0200: the same size, past the end of the key. */
function damageRsaModulusLength(caPath: string, damagedPath: string): string {
  const der = Buffer.from(readFileSync(caPath, "utf8").replace(/-----[^-]+-----/g, "").replace(/\s+/g, ""), "base64");
  const at = der.indexOf(Buffer.from([0x02, 0x82, 0x01, 0x01, 0x00]));
  if (at < 0) throw new Error("the CA has no 257-byte RSA modulus");
  der[at + 2] = 0x02;
  der[at + 3] = 0x00;
  const lines = der.toString("base64").match(/.{1,64}/g)?.join("\n") ?? "";
  writeFileSync(damagedPath, `-----BEGIN CERTIFICATE-----\n${lines}\n-----END CERTIFICATE-----\n`);
  return damagedPath;
}

/** Writes the CA at `caPath` to `shortPath` with the high byte of its outer SEQUENCE length set to zero, so the length is shorter than its contents; every other byte is unchanged. */
function shortenCaOuterLength(caPath: string, shortPath: string): string {
  const der = Buffer.from(readFileSync(caPath, "utf8").replace(/-----[^-]+-----/g, "").replace(/\s+/g, ""), "base64");
  if (der[0] !== 0x30 || der[1] !== 0x82) throw new Error("the CA has no two-byte outer SEQUENCE length");
  der[2] = 0x00;
  const lines = der.toString("base64").match(/.{1,64}/g)?.join("\n") ?? "";
  writeFileSync(shortPath, `-----BEGIN CERTIFICATE-----\n${lines}\n-----END CERTIFICATE-----\n`);
  return shortPath;
}

/** Writes a PEM file of bad certificate blocks into `dir` and returns its path. */
function writeBadPem(dir: string, text: string): string {
  const path = join(dir, "bad.pem");
  writeFileSync(path, text);
  return path;
}

describe("custom connection behind a private CA", () => {
  test("reaches an HTTPS server only through the CA in SSL_CERT_FILE", async () => {
    const dir = mkdtempSync(join(tmpdir(), "fx-private-ca-"));
    const pki = makePrivateCa(dir, "IP:127.0.0.1");
    const served: string[] = [];
    const tls = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      tls: { cert: pki.cert, key: pki.key },
      async fetch(request) {
        const body = await request.json();
        served.push(new URL(request.url).pathname);
        return completion(body.model, "private CA reply");
      },
    });
    const f = fixture();
    f.settings.providers.local.base_url = `https://127.0.0.1:${tls.port}/v1`;
    f.save();
    const ask = (env: Record<string, string | undefined>, timeoutMs = 60000) =>
      runFx(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: { ...f.env, ...env }, timeoutMs });
    try {
      // Without the CA the handshake never completes, so fx retries until the
      // run is stopped, and the server never receives a request.
      const untrusted = await ask({ SSL_CERT_FILE: undefined }, 10000);
      expect(untrusted.code).not.toBe(0);
      expect(served).toEqual([]);
      const trusted = await ask({ SSL_CERT_FILE: pki.caPath });
      if (trusted.code !== 0) throw new Error(trusted.stdout + trusted.stderr);
      expect(JSON.parse(trusted.stdout).output).toBe("private CA reply");
      expect(served).toEqual(["/v1/chat/completions"]);
    } finally {
      tls.stop(true);
      f.close();
      rmSync(dir, { recursive: true, force: true });
    }
  }, 150000);

  test("unwraps a mid-record TLS truncation to TlsConnectionTruncated and recovers", async () => {
    const dir = mkdtempSync(join(tmpdir(), "fx-tls-truncation-"));
    const tracePath = join(dir, "trace.log");
    const sockets = new Set<Socket>();
    const tlsSockets = new Set<TLSSocket>();
    let tlsServer: ReturnType<typeof createTlsServer> | undefined;
    let proxy: ReturnType<typeof createServer> | undefined;
    const f = fixture();
    let postAttempts = 0;
    let cutActiveUpstream = false;
    try {
      const pki = makePrivateCa(dir, "IP:127.0.0.1");
      tlsServer = createTlsServer({ key: pki.key, cert: pki.cert }, (tlsSocket) => {
        tlsSockets.add(tlsSocket);
        tlsSocket.on("close", () => tlsSockets.delete(tlsSocket));
        tlsSocket.on("error", () => {});

        let request = Buffer.alloc(0);
        let handled = false;
        tlsSocket.on("data", async (chunk) => {
          if (handled) return;
          request = Buffer.concat([request, chunk]);
          const headerEnd = request.indexOf("\r\n\r\n");
          if (headerEnd < 0) return;
          const headers = request.subarray(0, headerEnd).toString("utf8");
          const lengthMatch = /\r\ncontent-length:\s*(\d+)/i.exec(`\r\n${headers}`);
          const contentLength = lengthMatch ? Number.parseInt(lengthMatch[1]!, 10) : 0;
          if (request.length < headerEnd + 4 + contentLength) return;
          handled = true;

          const requestLine = headers.split("\r\n", 1)[0] ?? "";
          if (!requestLine.startsWith("POST /v1/chat/completions ")) {
            tlsSocket.end("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            return;
          }
          const attempt = ++postAttempts;
          if (attempt === 1) {
            cutActiveUpstream = true;
            tlsSocket.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n");
            return;
          }
          const body = JSON.parse(request.subarray(headerEnd + 4, headerEnd + 4 + contentLength).toString("utf8"));
          const sseBody = await completion(body.model, "Recovered after TLS truncation.").text();
          tlsSocket.end(
            "HTTP/1.1 200 OK\r\n" +
              "Content-Type: text/event-stream\r\n" +
              `Content-Length: ${Buffer.byteLength(sseBody)}\r\n` +
              "Connection: close\r\n\r\n" +
              sseBody,
          );
        });
      });
      await new Promise<void>((resolve, reject) => {
        tlsServer!.once("error", reject);
        tlsServer!.listen(0, "127.0.0.1", resolve);
      });
      const tlsPort = (tlsServer.address() as AddressInfo).port;

      proxy = createServer((clientSocket) => {
        const upstream = netConnect(tlsPort, "127.0.0.1");
        sockets.add(clientSocket);
        sockets.add(upstream);
        clientSocket.on("close", () => { sockets.delete(clientSocket); upstream.destroy(); });
        upstream.on("close", () => { sockets.delete(upstream); clientSocket.end(); });
        clientSocket.on("error", () => {});
        upstream.on("error", () => {});
        clientSocket.on("data", (chunk) => upstream.write(chunk));
        upstream.on("data", (chunk) => {
          clientSocket.write(chunk);
          if (cutActiveUpstream) {
            cutActiveUpstream = false;
            // Append a 5-byte TLS record header claiming 32 bytes, then only 4 bytes and FIN.
            clientSocket.write(Buffer.from([0x17, 0x03, 0x03, 0x00, 0x20, 0xaa, 0xbb, 0xcc, 0xdd]));
            clientSocket.end();
            upstream.destroy();
          }
        });
      });
      await new Promise<void>((resolve, reject) => {
        proxy!.once("error", reject);
        proxy!.listen(0, "127.0.0.1", resolve);
      });
      const proxyPort = (proxy.address() as AddressInfo).port;

      f.settings.providers.local.base_url = `https://127.0.0.1:${proxyPort}/v1`;
      f.save();
      const result = await runFx(["ask", "--json", "--no-save", "say hello"], {
        cwd: f.workspace,
        env: { ...f.env, SSL_CERT_FILE: pki.caPath, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "agent,gateway,stream" },
        timeoutMs: 30_000,
      });
      const trace = readFileSync(tracePath, "utf8");
      if (result.code !== 0) {
        throw new Error(`code=${result.code}\nstdout:\n${result.stdout}\nstderr:\n${result.stderr}\ntrace:\n${trace}`);
      }
      const json = JSON.parse(result.stdout);
      expect(json.output).toBe("Recovered after TLS truncation.");
      expect(json.recovery).toEqual({ state: "recovered", attempt: 2, cause: "dropped" });
      expect(result.stderr).toMatch(/^\[notice\] Secure connection ended early · in 1s \(try 2\)$/m);
      expect(trace).toContain("err=ReadFailed socket_err=TlsConnectionTruncated");
    } finally {
      for (const socket of tlsSockets) socket.destroy();
      for (const socket of sockets) socket.destroy();
      if (proxy?.listening) await new Promise<void>((resolve) => proxy!.close(() => resolve()));
      if (tlsServer?.listening) await new Promise<void>((resolve) => tlsServer!.close(() => resolve()));
      f.close();
      rmSync(dir, { recursive: true, force: true });
    }
  }, 60_000);

  test.each([
    ["is missing", (dir: string) => join(dir, "missing.pem")],
    ["holds no certificate", (dir: string) => { writeFileSync(join(dir, "notes.pem"), "not a certificate\n"); return join(dir, "notes.pem"); }],
    ["holds an empty certificate block", (dir: string) => writeBadPem(dir, "-----BEGIN CERTIFICATE-----\n\n-----END CERTIFICATE-----\n")],
    ["holds a certificate block of one byte", (dir: string) => writeBadPem(dir, "-----BEGIN CERTIFICATE-----\nMA==\n-----END CERTIFICATE-----\n")],
    ["holds a good certificate and then a one-byte block", (dir: string) => writeBadPem(dir, readFileSync(join(dir, "ca.pem"), "utf8") + "-----BEGIN CERTIFICATE-----\nMA==\n-----END CERTIFICATE-----\n")],
    ["holds a short DER certificate", (dir: string) => writeBadPem(dir, "-----BEGIN CERTIFICATE-----\nMAUwAwIBAQ==\n-----END CERTIFICATE-----\n")],
    ["holds a certificate whose outer length is too short", (dir: string) => shortenCaOuterLength(join(dir, "ca.pem"), join(dir, "short-outer.pem"))],
  ])("an SSL_CERT_FILE that %s fails the request once with its message", async (_what, makeFile) => {
    const dir = mkdtempSync(join(tmpdir(), "fx-bad-ca-"));
    const pki = makePrivateCa(dir, "IP:127.0.0.1");
    const served: string[] = [];
    const tls = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      tls: { cert: pki.cert, key: pki.key },
      fetch(request) {
        served.push(new URL(request.url).pathname);
        return new Response("unexpected request", { status: 500 });
      },
    });
    const f = fixture();
    f.settings.providers.local.base_url = `https://127.0.0.1:${tls.port}/v1`;
    f.save();
    try {
      // A retry would wait out its backoff and try again until the run is
      // stopped, so the run ending by itself shows the request failed once.
      const run = await runFx(["ask", "--no-save", "say hello"], { cwd: f.workspace, env: { ...f.env, SSL_CERT_FILE: makeFile(dir) }, timeoutMs: 20000 });
      expect(run.timedOut).toBe(false);
      expect(run.code).toBe(1);
      expect(run.stderr).toContain("SSL_CERT_FILE is set but could not be read or has no certificate");
      expect(run.stderr).not.toContain("panic");
      expect(run.stdout + run.stderr).not.toContain("retrying");
      expect(served).toEqual([]);
    } finally {
      tls.stop(true);
      f.close();
      rmSync(dir, { recursive: true, force: true });
    }
  }, 60000);

  test("an SSL_CERT_FILE whose RSA root has a damaged modulus fails the request once with its message", async () => {
    const dir = mkdtempSync(join(tmpdir(), "fx-rsa-ca-"));
    const pki = makeRsaPrivateCa(dir);
    const damaged = damageRsaModulusLength(pki.caPath, join(dir, "damaged.pem"));
    const served: string[] = [];
    const tls = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      tls: { cert: pki.cert, key: pki.key },
      fetch(request) {
        served.push(new URL(request.url).pathname);
        return new Response("unexpected request", { status: 500 });
      },
    });
    const f = fixture();
    f.settings.providers.local.base_url = `https://127.0.0.1:${tls.port}/v1`;
    f.save();
    try {
      // Before the fix, the handshake reads the damaged key and fx ends by a
      // signal (SIGABRT, exit 134). After it, the file is refused at load.
      const run = await runFx(["ask", "--no-save", "say hello"], { cwd: f.workspace, env: { ...f.env, SSL_CERT_FILE: damaged }, timeoutMs: 20000 });
      expect(run.signal).toBeNull();
      expect(run.timedOut).toBe(false);
      expect(run.code).toBe(1);
      expect(run.stderr).toContain("SSL_CERT_FILE is set but could not be read or has no certificate");
      expect(run.stderr).not.toContain("panic");
      expect(served).toEqual([]);
    } finally {
      tls.stop(true);
      f.close();
      rmSync(dir, { recursive: true, force: true });
    }
  }, 60000);

  test("certificate chain checks accept valid chains and refuse non-conforming issuers, usage, path length, and SHA-1", async () => {
    const dir = mkdtempSync(join(tmpdir(), "fx-cert-chain-"));
    const ossl = (args: string[]) => {
      const res = spawnSync("openssl", args, { cwd: dir, encoding: "utf8" });
      if (res.status !== 0) throw new Error(`openssl ${args.join(" ")} failed: ${res.stderr}`);
    };
    let seq = 0;
    const makeKey = (name: string, kind: "rsa" | "ec" = "rsa") => {
      const key = `${name}.key`;
      if (kind === "rsa") ossl(["genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", key]);
      else ossl(["ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", key]);
      return key;
    };
    const makeSelf = (name: string, exts: string[], opts: { digest?: "sha256" | "sha1"; kind?: "rsa" | "ec"; v1?: boolean; subj?: string } = {}) => {
      const key = makeKey(name, opts.kind ?? "rsa");
      const pem = `${name}.pem`;
      const subj = opts.subj ?? `/CN=fx test ${name}`;
      if (opts.v1) {
        ossl(["req", "-new", "-key", key, "-subj", subj, "-out", `${name}.csr`]);
        ossl(["x509", "-req", "-in", `${name}.csr`, "-signkey", key, "-days", "2", `-${opts.digest ?? "sha256"}`, "-out", pem]);
      } else {
        const cnf = `${name}.cnf`;
        writeFileSync(join(dir, cnf), `[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n[dn]\nCN=fx test ${name}\n[ext]\n${exts.join("\n")}\n`);
        ossl(["req", "-x509", "-new", "-key", key, "-days", "2", `-${opts.digest ?? "sha256"}`, "-config", cnf, "-out", pem]);
      }
      return { keyPath: join(dir, key), pemPath: join(dir, pem), pem: readFileSync(join(dir, pem), "utf8"), key: readFileSync(join(dir, key), "utf8") };
    };
    const makeIssued = (name: string, issuerPem: string, issuerKey: string, exts: string[], opts: { digest?: "sha256" | "sha1"; kind?: "rsa" | "ec" } = {}) => {
      const key = makeKey(name, opts.kind ?? "rsa");
      const csr = `${name}.csr`;
      const cnf = `${name}.cnf`;
      const pem = `${name}.pem`;
      ossl(["req", "-new", "-key", key, "-subj", `/CN=fx test ${name}`, "-out", csr]);
      writeFileSync(join(dir, cnf), exts.join("\n") + "\n");
      const args = ["x509", "-req", "-in", csr, "-CA", issuerPem, "-CAkey", issuerKey, "-set_serial", `${++seq}`, "-days", "2", `-${opts.digest ?? "sha256"}`, "-out", pem];
      if (exts.length > 0) args.push("-extfile", cnf);
      ossl(args);
      return { keyPath: join(dir, key), pemPath: join(dir, pem), pem: readFileSync(join(dir, pem), "utf8"), key: readFileSync(join(dir, key), "utf8") };
    };

    const leafExts = ["basicConstraints=CA:FALSE", "keyUsage=digitalSignature", "extendedKeyUsage=serverAuth", "subjectAltName=IP:127.0.0.1"];
    const root = makeSelf("root", ["basicConstraints=critical,CA:TRUE", "keyUsage=critical,keyCertSign,cRLSign"]);
    const rootV1 = makeSelf("root-v1", [], { v1: true });
    const rootSha1 = makeSelf("root-sha1", ["basicConstraints=critical,CA:TRUE", "keyUsage=critical,keyCertSign"], { digest: "sha1" });
    const rootCaFalse = makeSelf("root-cafalse", ["basicConstraints=critical,CA:FALSE", "keyUsage=critical,keyCertSign"]);
    const rootNoKcs = makeSelf("root-nokcs", ["basicConstraints=critical,CA:TRUE", "keyUsage=critical,digitalSignature"]);
    const rootPath0 = makeSelf("root-path0", ["basicConstraints=critical,CA:TRUE,pathlen:0", "keyUsage=critical,keyCertSign"]);
    const pinnedLeaf = makeSelf("pinned-leaf", ["basicConstraints=CA:FALSE", "keyUsage=digitalSignature", "extendedKeyUsage=serverAuth", "subjectAltName=IP:127.0.0.1"]);

    const inter0 = makeIssued("inter0", root.pemPath, root.keyPath, ["basicConstraints=critical,CA:TRUE,pathlen:0", "keyUsage=critical,keyCertSign"]);
    const inter1 = makeIssued("inter1", root.pemPath, root.keyPath, ["basicConstraints=critical,CA:TRUE,pathlen:1", "keyUsage=critical,keyCertSign"]);
    const interUnder1 = makeIssued("inter-u1", inter1.pemPath, inter1.keyPath, ["basicConstraints=critical,CA:TRUE,pathlen:0", "keyUsage=critical,keyCertSign"]);
    const interNoKu = makeIssued("inter-noku", root.pemPath, root.keyPath, ["basicConstraints=critical,CA:TRUE"]);
    const interCaFalse = makeIssued("inter-cafalse", root.pemPath, root.keyPath, ["basicConstraints=critical,CA:FALSE", "keyUsage=critical,keyCertSign"]);
    const interNoBc = makeIssued("inter-nobc", root.pemPath, root.keyPath, ["keyUsage=critical,keyCertSign"]);
    const interNoKcs = makeIssued("inter-nokcs", root.pemPath, root.keyPath, ["basicConstraints=critical,CA:TRUE", "keyUsage=critical,digitalSignature"]);
    const interUnder0 = makeIssued("inter-u0", inter0.pemPath, inter0.keyPath, ["basicConstraints=critical,CA:TRUE", "keyUsage=critical,keyCertSign"]);
    const interUnderRoot0 = makeIssued("inter-ur0", rootPath0.pemPath, rootPath0.keyPath, ["basicConstraints=critical,CA:TRUE", "keyUsage=critical,keyCertSign"]);
    const interSha1 = makeIssued("inter-sha1", root.pemPath, root.keyPath, ["basicConstraints=critical,CA:TRUE", "keyUsage=critical,keyCertSign"], { digest: "sha1" });
    const interCodeSign = makeIssued("inter-cs", root.pemPath, root.keyPath, ["basicConstraints=critical,CA:TRUE", "keyUsage=critical,keyCertSign", "extendedKeyUsage=codeSigning"]);

    const lDirect = makeIssued("l-direct", root.pemPath, root.keyPath, leafExts);
    const lInter0 = makeIssued("l-inter0", inter0.pemPath, inter0.keyPath, leafExts);
    const lInter2 = makeIssued("l-inter2", interUnder1.pemPath, interUnder1.keyPath, leafExts);
    const lInterNoKu = makeIssued("l-internoku", interNoKu.pemPath, interNoKu.keyPath, leafExts);
    const lRootV1 = makeIssued("l-rootv1", rootV1.pemPath, rootV1.keyPath, leafExts);
    const lRootSha1 = makeIssued("l-rootsha1", rootSha1.pemPath, rootSha1.keyPath, leafExts);
    const lNoEkuKu = makeIssued("l-noekuku", root.pemPath, root.keyPath, ["basicConstraints=CA:FALSE", "subjectAltName=IP:127.0.0.1"]);
    const lAnyEku = makeIssued("l-anyeku", root.pemPath, root.keyPath, ["basicConstraints=CA:FALSE", "keyUsage=digitalSignature", "extendedKeyUsage=anyExtendedKeyUsage", "subjectAltName=IP:127.0.0.1"]);
    const lRsaKe = makeIssued("l-rsake", root.pemPath, root.keyPath, ["basicConstraints=CA:FALSE", "keyUsage=keyEncipherment", "extendedKeyUsage=serverAuth", "subjectAltName=IP:127.0.0.1"]);
    const lUnkCrit = makeIssued("l-unkcrit", root.pemPath, root.keyPath, [...leafExts, "1.2.840.113549.1.9.16.99=critical,ASN1:UTF8String:ok"]);

    const lCaFalse = makeIssued("l-cafalse", interCaFalse.pemPath, interCaFalse.keyPath, leafExts);
    const lNoBc = makeIssued("l-nobc", interNoBc.pemPath, interNoBc.keyPath, leafExts);
    const lNoKcs = makeIssued("l-nokcs", interNoKcs.pemPath, interNoKcs.keyPath, leafExts);
    const lRootCaFalse = makeIssued("l-rcafalse", rootCaFalse.pemPath, rootCaFalse.keyPath, leafExts);
    const lRootNoKcs = makeIssued("l-rnokcs", rootNoKcs.pemPath, rootNoKcs.keyPath, leafExts);
    const lPathOver = makeIssued("l-pathover", interUnder0.pemPath, interUnder0.keyPath, leafExts);
    const lRootPathOver = makeIssued("l-rpathover", interUnderRoot0.pemPath, interUnderRoot0.keyPath, leafExts);
    const lSha1 = makeIssued("l-sha1", root.pemPath, root.keyPath, leafExts, { digest: "sha1" });
    const lInterSha1 = makeIssued("l-intersha1", interSha1.pemPath, interSha1.keyPath, leafExts);
    const lClientEku = makeIssued("l-clienteku", root.pemPath, root.keyPath, ["basicConstraints=CA:FALSE", "keyUsage=digitalSignature", "extendedKeyUsage=clientAuth", "subjectAltName=IP:127.0.0.1"]);
    const lInterCs = makeIssued("l-intercs", interCodeSign.pemPath, interCodeSign.keyPath, leafExts);
    const lKcsOnly = makeIssued("l-kcsonly", root.pemPath, root.keyPath, ["basicConstraints=CA:FALSE", "keyUsage=keyCertSign", "extendedKeyUsage=serverAuth", "subjectAltName=IP:127.0.0.1"]);
    const lCrlOnly = makeIssued("l-crlonly", root.pemPath, root.keyPath, ["basicConstraints=CA:FALSE", "keyUsage=cRLSign", "extendedKeyUsage=serverAuth", "subjectAltName=IP:127.0.0.1"]);
    const lEcValid = makeIssued("l-ecvalid", root.pemPath, root.keyPath, ["basicConstraints=CA:FALSE", "keyUsage=digitalSignature", "extendedKeyUsage=serverAuth", "subjectAltName=IP:127.0.0.1"], { kind: "ec" });
    const lEcClientEku = makeIssued("l-ecclient", root.pemPath, root.keyPath, ["basicConstraints=CA:FALSE", "keyUsage=digitalSignature", "extendedKeyUsage=clientAuth", "subjectAltName=IP:127.0.0.1"], { kind: "ec" });

    type Case = { name: string; cert: string; key: string; caPath: string; accept: boolean; errCode?: string };
    const cases: Case[] = [
      { name: "direct-leaf", cert: lDirect.pem, key: lDirect.key, caPath: root.pemPath, accept: true },
      { name: "intermediate-pathlen-0", cert: lInter0.pem + inter0.pem, key: lInter0.key, caPath: root.pemPath, accept: true },
      { name: "two-intermediates-pathlen-1", cert: lInter2.pem + interUnder1.pem + inter1.pem, key: lInter2.key, caPath: root.pemPath, accept: true },
      { name: "intermediate-without-key-usage", cert: lInterNoKu.pem + interNoKu.pem, key: lInterNoKu.key, caPath: root.pemPath, accept: true },
      { name: "extensionless-root", cert: lRootV1.pem, key: lRootV1.key, caPath: rootV1.pemPath, accept: true },
      { name: "sha1-self-signed-root", cert: lRootSha1.pem, key: lRootSha1.key, caPath: rootSha1.pemPath, accept: true },
      { name: "pinned-self-signed-leaf", cert: pinnedLeaf.pem, key: pinnedLeaf.key, caPath: pinnedLeaf.pemPath, accept: true },
      { name: "leaf-without-eku-or-ku", cert: lNoEkuKu.pem, key: lNoEkuKu.key, caPath: root.pemPath, accept: true },
      { name: "leaf-any-eku", cert: lAnyEku.pem, key: lAnyEku.key, caPath: root.pemPath, accept: true },
      { name: "rsa-leaf-key-encipherment", cert: lRsaKe.pem, key: lRsaKe.key, caPath: root.pemPath, accept: false, errCode: "TlsCertificateKeyUsageNotAllowed" },
      { name: "ec-leaf-valid", cert: lEcValid.pem, key: lEcValid.key, caPath: root.pemPath, accept: true },
      { name: "unknown-critical-rejected", cert: lUnkCrit.pem, key: lUnkCrit.key, caPath: root.pemPath, accept: false },
      { name: "issuer-ca-false", cert: lCaFalse.pem + interCaFalse.pem, key: lCaFalse.key, caPath: root.pemPath, accept: false },
      { name: "issuer-missing-basic-constraints", cert: lNoBc.pem + interNoBc.pem, key: lNoBc.key, caPath: root.pemPath, accept: false },
      { name: "issuer-missing-key-cert-sign", cert: lNoKcs.pem + interNoKcs.pem, key: lNoKcs.key, caPath: root.pemPath, accept: false },
      { name: "anchor-ca-false-signing-other", cert: lRootCaFalse.pem, key: lRootCaFalse.key, caPath: rootCaFalse.pemPath, accept: false },
      { name: "anchor-missing-key-cert-sign", cert: lRootNoKcs.pem, key: lRootNoKcs.key, caPath: rootNoKcs.pemPath, accept: false },
      { name: "intermediate-pathlen-0-exceeded", cert: lPathOver.pem + interUnder0.pem + inter0.pem, key: lPathOver.key, caPath: root.pemPath, accept: false },
      { name: "root-pathlen-0-exceeded", cert: lRootPathOver.pem + interUnderRoot0.pem, key: lRootPathOver.key, caPath: rootPath0.pemPath, accept: false },
      { name: "leaf-sha1-signature", cert: lSha1.pem, key: lSha1.key, caPath: root.pemPath, accept: false },
      { name: "intermediate-sha1-signature", cert: lInterSha1.pem + interSha1.pem, key: lInterSha1.key, caPath: root.pemPath, accept: false },
      { name: "leaf-client-auth-eku", cert: lClientEku.pem, key: lClientEku.key, caPath: root.pemPath, accept: false },
      { name: "intermediate-code-signing-eku", cert: lInterCs.pem + interCodeSign.pem, key: lInterCs.key, caPath: root.pemPath, accept: false },
      { name: "leaf-key-cert-sign-only", cert: lKcsOnly.pem, key: lKcsOnly.key, caPath: root.pemPath, accept: false, errCode: "TlsCertificateKeyUsageNotAllowed" },
      { name: "leaf-crl-sign-only", cert: lCrlOnly.pem, key: lCrlOnly.key, caPath: root.pemPath, accept: false, errCode: "TlsCertificateKeyUsageNotAllowed" },
      { name: "ec-leaf-client-auth-eku", cert: lEcClientEku.pem, key: lEcClientEku.key, caPath: root.pemPath, accept: false },
    ];

    const f = fixture();
    try {
      const failures: string[] = [];
      for (const c of cases) {
        let hits = 0;
        let tls: ReturnType<typeof Bun.serve>;
        try {
          tls = Bun.serve({
            hostname: "127.0.0.1",
            port: 0,
            tls: { cert: c.cert, key: c.key },
            async fetch(request) {
              hits += 1;
              const body = await request.json();
              return completion(body.model, "ok");
            },
          });
        } catch (err) {
          failures.push(`${c.name}: server failed to load cert: ${err}`);
          continue;
        }
        const tracePath = join(dir, `trace-${c.name}.log`);
        f.settings.providers.local.base_url = `https://127.0.0.1:${tls.port}/v1`;
        f.save();
        try {
          if (c.accept) {
            const run = await runFx(["ask", "--json", "--no-save", "hi"], {
              cwd: f.workspace,
              env: { ...f.env, SSL_CERT_FILE: c.caPath, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "gateway,net" },
              timeoutMs: 15000,
            });
            if (run.code !== 0 || hits !== 1 || JSON.parse(run.stdout).output !== "ok") {
              failures.push(`${c.name}: expected accept, got code=${run.code} hits=${hits} stderr=${run.stderr.trim()}`);
            }
          } else if (c.errCode === "TlsCertificateKeyUsageNotAllowed") {
            const run = await runFx(["ask", "--no-save", "hi"], {
              cwd: f.workspace,
              env: { ...f.env, SSL_CERT_FILE: c.caPath, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "gateway,net" },
              timeoutMs: 4000,
            });
            const trace = existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "";
            const wantText = "fx: the server's certificate does not allow digital signatures";
            if (run.code === 0 || run.code === null || hits !== 0 || !run.stderr.includes(wantText) || !trace.includes("err=TlsCertificateKeyUsageNotAllowed")) {
              failures.push(`${c.name} (${tracePath}): code=${run.code} hits=${hits} stderr=${run.stderr.trim()}`);
            }
          } else {
            let exited = false;
            const child = bunSpawnFx(["ask", "--json", "--no-save", "hi"], {
              cwd: f.workspace,
              env: fxChildEnv({ ...f.env, SSL_CERT_FILE: c.caPath, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "gateway,net" }),
              stdout: "pipe",
              stderr: "pipe",
            });
            child.exited.then(() => { exited = true; });
            const sawTlsErr = () => existsSync(tracePath) && readFileSync(tracePath, "utf8").includes("err=TlsInitializationFailed");
            await waitForCondition(() => hits > 0 || exited || sawTlsErr(), 10000);
            if (!exited) child.kill("SIGTERM");
            await child.exited;
            const trace = existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "";
            if (hits !== 0 || !trace.includes("err=TlsInitializationFailed")) {
              failures.push(`${c.name}: expected reject, got hits=${hits} sawTlsErr=${trace.includes("err=TlsInitializationFailed")}`);
            }
          }
        } finally {
          tls.stop(true);
        }
      }
      expect(failures).toEqual([]);
    } finally {
      f.close();
      rmSync(dir, { recursive: true, force: true });
    }
  }, 180000);

  test("fixed-seed randomized certificate chains follow expected accept and refuse verdicts", async () => {
    const dir = mkdtempSync(join(tmpdir(), "fx-cert-seed-"));
    const ossl = (args: string[]) => {
      const res = spawnSync("openssl", args, { cwd: dir, encoding: "utf8" });
      if (res.status !== 0) throw new Error(`openssl ${args.join(" ")} failed: ${res.stderr}`);
    };
    let state = 0x20261226 >>> 0;
    const nextU32 = () => {
      state = (state + 0x6d2b79f5) >>> 0;
      let t = Math.imul(state ^ (state >>> 15), 1 | state);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0);
    };
    const pick = <T,>(items: readonly T[]): T => items[nextU32() % items.length]!;
    let seq = 0;
    // Reuse a few pre-generated RSA keys so the randomized chain matrix stays fast.
    const keys = ["k0", "k1", "k2", "k3"].map((k) => {
      ossl(["genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", `${k}.key`]);
      return { path: join(dir, `${k}.key`), pem: readFileSync(join(dir, `${k}.key`), "utf8") };
    });
    const signCert = (name: string, keyPath: string, issuerPem: string | null, issuerKey: string, exts: string[], digest: "sha256" | "sha1") => {
      const csr = `${name}.csr`;
      const cnf = `${name}.cnf`;
      const pem = `${name}.pem`;
      ossl(["req", "-new", "-key", keyPath, "-subj", `/CN=fx seed ${name}`, "-out", csr]);
      writeFileSync(join(dir, cnf), exts.join("\n") + "\n");
      const args = issuerPem
        ? ["x509", "-req", "-in", csr, "-CA", issuerPem, "-CAkey", issuerKey, "-set_serial", `${++seq}`, "-days", "2", `-${digest}`, "-out", pem]
        : ["x509", "-req", "-in", csr, "-signkey", issuerKey, "-set_serial", `${++seq}`, "-days", "2", `-${digest}`, "-out", pem];
      if (exts.length > 0) args.push("-extfile", cnf);
      ossl(args);
      return { path: join(dir, pem), pem: readFileSync(join(dir, pem), "utf8") };
    };

    const f = fixture();
    try {
      const failures: string[] = [];
      for (let i = 0; i < 12; i++) {
        const rootDigest = pick(["sha256", "sha1"] as const);
        const rootHasBc = pick([true, true, false] as const);
        const rootIsCa = pick([true, true, true, false] as const);
        const rootPathLen = pick([null, 0, 1] as const);
        const rootExts: string[] = [];
        if (rootHasBc) rootExts.push(rootIsCa && rootPathLen !== null ? `basicConstraints=critical,CA:TRUE,pathlen:${rootPathLen}` : `basicConstraints=critical,CA:${rootIsCa ? "TRUE" : "FALSE"}`);
        const rootCert = signCert(`r-${i}`, keys[0]!.path, null, keys[0]!.path, rootExts, rootDigest);

        const interHasBc = pick([true, true, false] as const);
        const interIsCa = pick([true, true, false] as const);
        const interKu = pick(["keyCertSign", "digitalSignature", "none"] as const);
        const interEku = pick(["none", "serverAuth", "clientAuth"] as const);
        const interDigest = pick(["sha256", "sha256", "sha1"] as const);
        const interExts: string[] = [];
        if (interHasBc) interExts.push(`basicConstraints=critical,CA:${interIsCa ? "TRUE" : "FALSE"}`);
        if (interKu !== "none") interExts.push(`keyUsage=critical,${interKu}`);
        if (interEku !== "none") interExts.push(`extendedKeyUsage=${interEku}`);
        const interCert = signCert(`i-${i}`, keys[1]!.path, rootCert.path, keys[0]!.path, interExts, interDigest);

        const leafKu = pick(["digitalSignature", "keyCertSign", "none"] as const);
        const leafEku = pick(["serverAuth", "clientAuth", "none"] as const);
        const leafDigest = pick(["sha256", "sha256", "sha1"] as const);
        const leafExts: string[] = ["basicConstraints=CA:FALSE", "subjectAltName=IP:127.0.0.1"];
        if (leafKu !== "none") leafExts.push(`keyUsage=${leafKu}`);
        if (leafEku !== "none") leafExts.push(`extendedKeyUsage=${leafEku}`);
        const leafCert = signCert(`l-${i}`, keys[2]!.path, interCert.path, keys[1]!.path, leafExts, leafDigest);

        const expectedAccept =
          (!rootHasBc || (rootIsCa && (rootPathLen === null || rootPathLen >= 1))) &&
          interHasBc &&
          interIsCa &&
          (interKu === "none" || interKu === "keyCertSign") &&
          (interEku === "none" || interEku === "serverAuth") &&
          interDigest === "sha256" &&
          (leafKu === "none" || leafKu === "digitalSignature") &&
          (leafEku === "none" || leafEku === "serverAuth") &&
          leafDigest === "sha256";

        let hits = 0;
        const tls = Bun.serve({
          hostname: "127.0.0.1",
          port: 0,
          tls: { cert: leafCert.pem + interCert.pem, key: keys[2]!.pem },
          async fetch(request) {
            hits += 1;
            const body = await request.json();
            return completion(body.model, "ok");
          },
        });
        const tracePath = join(dir, `seed-${i}.log`);
        f.settings.providers.local.base_url = `https://127.0.0.1:${tls.port}/v1`;
        f.save();
        try {
          if (expectedAccept) {
            const run = await runFx(["ask", "--json", "--no-save", "hi"], {
              cwd: f.workspace,
              env: { ...f.env, SSL_CERT_FILE: rootCert.path, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "gateway,net" },
              timeoutMs: 15000,
            });
            if (run.code !== 0 || hits !== 1) failures.push(`seed ${i}: expected accept, got code=${run.code} hits=${hits}`);
          } else {
            let exited = false;
            const child = bunSpawnFx(["ask", "--json", "--no-save", "hi"], {
              cwd: f.workspace,
              env: fxChildEnv({ ...f.env, SSL_CERT_FILE: rootCert.path, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "gateway,net" }),
              stdout: "pipe",
              stderr: "pipe",
            });
            child.exited.then(() => { exited = true; });
            const sawTlsErr = () => existsSync(tracePath) && /err=Tls(InitializationFailed|CertificateKeyUsageNotAllowed)/.test(readFileSync(tracePath, "utf8"));
            await waitForCondition(() => hits > 0 || exited || sawTlsErr(), 10000);
            if (!exited) child.kill("SIGTERM");
            await child.exited;
            if (hits !== 0 || !sawTlsErr()) failures.push(`seed ${i}: expected reject, got hits=${hits}`);
          }
        } finally {
          tls.stop(true);
        }
      }
      expect(failures).toEqual([]);
    } finally {
      f.close();
      rmSync(dir, { recursive: true, force: true });
    }
  }, 180000);

  test("malformed TLS peer certificates and mismatched RSA handshake signature lengths fail cleanly", async () => {
    const dir = mkdtempSync(join(tmpdir(), "fx-tls-der-"));
    const ossl = (args: string[]) => {
      const res = spawnSync("openssl", args, { cwd: dir, encoding: "utf8" });
      if (res.status !== 0) throw new Error(`openssl ${args.join(" ")} failed: ${res.stderr}`);
    };
    const u16 = (n: number) => Buffer.from([(n >> 8) & 0xff, n & 0xff]);
    const u24 = (n: number) => Buffer.from([(n >> 16) & 0xff, (n >> 8) & 0xff, n & 0xff]);
    const hs = (type: number, body: Buffer) => Buffer.concat([Buffer.from([type]), u24(body.length), body]);
    const rec = (ct: number, body: Buffer) => Buffer.concat([Buffer.from([ct, 0x03, 0x03]), u16(body.length), body]);
    const tlv = (tag: number, body: Buffer) => {
      const len = body.length < 0x80
        ? Buffer.from([body.length])
        : body.length <= 0xff
          ? Buffer.from([0x81, body.length])
          : Buffer.from([0x82, (body.length >> 8) & 0xff, body.length & 0xff]);
      return Buffer.concat([Buffer.from([tag]), len, body]);
    };

    const serverHello = hs(0x02, Buffer.concat([
      Buffer.from([0x03, 0x03]),
      Buffer.alloc(32, 0x11),
      Buffer.from([0x00, 0xc0, 0x2f, 0x00]),
    ]));
    const certMsg = (der: Buffer) => {
      const entry = Buffer.concat([u24(der.length), der]);
      return hs(0x0b, Buffer.concat([u24(entry.length), entry]));
    };
    const skeMsg = (sigLen: number) => hs(0x0c, Buffer.concat([
      Buffer.from([0x03, 0x00, 0x1d, 32]),
      Buffer.alloc(32, 0x22),
      Buffer.from([0x04, 0x01]),
      u16(sigLen),
      Buffer.alloc(sigLen, 0x41),
    ]));
    const serverHelloDone = hs(0x0e, Buffer.alloc(0));

    // Trusted RSA-2048 cert for IP:127.0.0.1 so ServerKeyExchange verification is reached.
    ossl(["genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", "ca.key"]);
    writeFileSync(join(dir, "ca.cnf"), caReqConfig("keyCertSign"));
    ossl(["req", "-x509", "-new", "-key", "ca.key", "-days", "2", "-sha256", "-config", "ca.cnf", "-subj", "/CN=fx der test ca", "-out", "ca.pem"]);
    ossl(["genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", "leaf.key"]);
    ossl(["req", "-new", "-key", "leaf.key", "-subj", "/CN=127.0.0.1", "-out", "leaf.csr"]);
    writeFileSync(join(dir, "ext.cnf"), "basicConstraints=CA:FALSE\nkeyUsage=digitalSignature\nextendedKeyUsage=serverAuth\nsubjectAltName=IP:127.0.0.1\n");
    ossl(["x509", "-req", "-in", "leaf.csr", "-CA", "ca.pem", "-CAkey", "ca.key", "-set_serial", "1", "-days", "2", "-sha256", "-extfile", "ext.cnf", "-outform", "DER", "-out", "leaf.der"]);
    const leafDer = readFileSync(join(dir, "leaf.der"));
    const caPath = join(dir, "ca.pem");

    // Minimal v3 cert with empty subjectPublicKey bit string.
    const emptySpkiCert = (() => {
      const alg = tlv(0x30, tlv(0x06, Buffer.from([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0b])));
      const spki = tlv(0x30, Buffer.concat([tlv(0x30, tlv(0x06, Buffer.from([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01]))), Buffer.from([0x03, 0x00])]));
      const validity = tlv(0x30, Buffer.concat([tlv(0x17, Buffer.from("260101000000Z")), tlv(0x17, Buffer.from("360101000000Z"))]));
      const tbs = tlv(0x30, Buffer.concat([tlv(0xa0, Buffer.from([0x02, 0x01, 0x02])), tlv(0x02, Buffer.from([0x01])), alg, tlv(0x30, Buffer.alloc(0)), validity, tlv(0x30, Buffer.alloc(0)), spki]));
      return tlv(0x30, Buffer.concat([tbs, alg, Buffer.from([0x03, 0x02, 0x00, 0x01])]));
    })();

    // Minimal v3 cert whose subjectAltName OCTET STRING holds a truncated DER sequence.
    const truncatedSanCert = (() => {
      const alg = tlv(0x30, tlv(0x06, Buffer.from([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0b])));
      const spki = tlv(0x30, Buffer.concat([tlv(0x30, tlv(0x06, Buffer.from([0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01]))), Buffer.from([0x03, 0x02, 0x00, 0x01])]));
      const validity = tlv(0x30, Buffer.concat([tlv(0x17, Buffer.from("260101000000Z")), tlv(0x17, Buffer.from("360101000000Z"))]));
      const sanExt = tlv(0x30, Buffer.concat([tlv(0x06, Buffer.from([0x55, 0x1d, 0x11])), tlv(0x04, Buffer.from([0x30, 0x82, 0x00, 0x20]))]));
      const exts = tlv(0xa3, tlv(0x30, sanExt));
      const tbs = tlv(0x30, Buffer.concat([tlv(0xa0, Buffer.from([0x02, 0x01, 0x02])), tlv(0x02, Buffer.from([0x01])), alg, tlv(0x30, Buffer.alloc(0)), validity, tlv(0x30, Buffer.alloc(0)), spki, exts]));
      return tlv(0x30, Buffer.concat([tbs, alg, Buffer.from([0x03, 0x02, 0x00, 0x01])]));
    })();

    const cases: Array<{ name: string; msgs: Buffer[] }> = [
      { name: "truncated-cert-der", msgs: [serverHello, certMsg(Buffer.from([0x30, 0x82, 0x01, 0x00]))] },
      { name: "empty-cert-der", msgs: [serverHello, certMsg(Buffer.alloc(0))] },
      { name: "empty-pubkey-bitstring", msgs: [serverHello, certMsg(emptySpkiCert)] },
      { name: "truncated-san-der", msgs: [serverHello, certMsg(truncatedSanCert)] },
      { name: "oversized-rsa-signature", msgs: [serverHello, certMsg(leafDer), skeMsg(500), serverHelloDone] },
      { name: "undersized-rsa-signature", msgs: [serverHello, certMsg(leafDer), skeMsg(100), serverHelloDone] },
    ];

    const f = fixture();
    try {
      const failures: string[] = [];
      for (const c of cases) {
        const server = createServer((sock) => {
          sock.once("data", () => {
            for (const m of c.msgs) sock.write(rec(0x16, m));
          });
          sock.on("error", () => {});
        });
        await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
        const port = (server.address() as AddressInfo).port;
        const tracePath = join(dir, `trace-${c.name}.log`);
        f.settings.providers.local.base_url = `https://127.0.0.1:${port}/v1`;
        f.save();
        try {
          let exited = false;
          let stoppedByTest = false;
          const child = bunSpawnFx(["ask", "--json", "--no-save", "hi"], {
            cwd: f.workspace,
            env: fxChildEnv({ ...f.env, SSL_CERT_FILE: caPath, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "gateway,net" }),
            stdout: "pipe",
            stderr: "pipe",
          });
          child.exited.then(() => { exited = true; });
          const sawTlsErr = () => existsSync(tracePath) && readFileSync(tracePath, "utf8").includes("err=TlsInitializationFailed");
          await waitForCondition(() => exited || sawTlsErr(), 10000);
          if (!exited) {
            stoppedByTest = true;
            child.kill("SIGTERM");
          }
          const code = await child.exited;
          const stderr = await new Response(child.stderr).text();
          if (!sawTlsErr() || (!stoppedByTest && code !== 0) || stderr.includes("panic")) {
            failures.push(`${c.name}: stoppedByTest=${stoppedByTest} code=${code} signal=${child.signalCode} sawTlsErr=${sawTlsErr()} stderr=${stderr.trim()}`);
          }
        } finally {
          server.close();
        }
      }
      expect(failures).toEqual([]);
    } finally {
      f.close();
      rmSync(dir, { recursive: true, force: true });
    }
  }, 120000);

  async function runPssTls12Cases(
    cases: Array<{ name: string; valid: boolean; mode: "crypto" | "raw"; pos?: number; delta?: number }>,
  ) {
    const dir = mkdtempSync(join(tmpdir(), "fx-tls-pss-"));
    const ossl = (args: string[]) => {
      const res = spawnSync("openssl", args, { cwd: dir, encoding: "utf8" });
      if (res.status !== 0) throw new Error(`openssl ${args[0]} failed: ${res.stderr}`);
    };
    const u16 = (n: number) => Buffer.from([(n >> 8) & 0xff, n & 0xff]);
    const u24 = (n: number) => Buffer.from([(n >> 16) & 0xff, (n >> 8) & 0xff, n & 0xff]);
    const rec = (ct: number, t: number, b: Buffer) =>
      Buffer.concat([Buffer.from([ct, 0x03, 0x03]), u16(b.length + 4), Buffer.from([t]), u24(b.length), b]);
    const emsaPssSha256 = (msg: Buffer, pos: number | null, delta = 1) => {
      const salt = Buffer.alloc(32, 0x5a);
      const mHash = createHash("sha256").update(msg).digest();
      const h = createHash("sha256").update(Buffer.alloc(8)).update(mHash).update(salt).digest();
      const parts: Buffer[] = [];
      for (let c = 0; c < 7; c++) {
        parts.push(createHash("sha256").update(h).update(Buffer.from([0, 0, 0, c])).digest());
      }
      const db = Buffer.concat(parts).subarray(0, 223);
      db[190] = db[190]! ^ 0x01;
      for (let i = 0; i < 32; i++) db[191 + i] = db[191 + i]! ^ salt[i]!;
      if (pos !== null) db[pos] = db[pos]! ^ delta;
      db[0] = db[0]! & 0x7f;
      return Buffer.concat([db, h, Buffer.from([0xbc])]);
    };

    writeFileSync(join(dir, "ca.cnf"), caReqConfig("keyCertSign"));
    ossl(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "ca.key", "-days", "2", "-sha256", "-config", "ca.cnf", "-subj", "/CN=fx pss test ca", "-out", "ca.pem"]);
    ossl(["req", "-newkey", "rsa:2048", "-nodes", "-keyout", "leaf.key", "-subj", "/CN=127.0.0.1", "-out", "leaf.csr"]);
    writeFileSync(join(dir, "ext.cnf"), "basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\nsubjectAltName=IP:127.0.0.1\n");
    ossl(["x509", "-req", "-in", "leaf.csr", "-CA", "ca.pem", "-CAkey", "ca.key", "-set_serial", "1", "-days", "2", "-sha256", "-extfile", "ext.cnf", "-outform", "DER", "-out", "leaf.der"]);

    const leafKey = createPrivateKey(readFileSync(join(dir, "leaf.key"), "utf8"));
    const leafDer = readFileSync(join(dir, "leaf.der"));
    const caPath = join(dir, "ca.pem");
    const serverRand = Buffer.alloc(32, 0x11);
    const sh = rec(0x16, 0x02, Buffer.concat([Buffer.from([0x03, 0x03]), serverRand, Buffer.from([0x00, 0xc0, 0x2f, 0x00])]));
    const cert = rec(0x16, 0x0b, Buffer.concat([u24(3 + leafDer.length), u24(leafDer.length), leafDer]));
    const params = Buffer.concat([Buffer.from([0x03, 0x00, 0x1d, 0x20]), Buffer.alloc(32, 0x22)]);
    const shd = rec(0x16, 0x0e, Buffer.alloc(0));
    const f = fixture();
    try {
      const failures: string[] = [];
      for (const c of cases) {
        let sawCke = false;
        let sawCcs = false;
        let clientClosed = false;
        const sockets = new Set<Socket>();
        const server = createServer((sock) => {
          sockets.add(sock);
          let buf = Buffer.alloc(0);
          let replied = false;
          sock.on("data", (chunk) => {
            buf = Buffer.concat([buf, chunk]);
            while (buf.length >= 5) {
              const len = buf.readUInt16BE(3);
              if (buf.length < 5 + len) break;
              const frame = buf.subarray(0, 5 + len);
              const ct = frame[0]!;
              const body = frame.subarray(5);
              buf = buf.subarray(5 + len);
              if (!replied && ct === 0x16 && body[0] === 0x01 && frame.length >= 43) {
                replied = true;
                const toSign = Buffer.concat([frame.subarray(11, 43), serverRand, params]);
                const sig = c.mode === "crypto"
                  ? cryptoSign("sha256", toSign, { key: leafKey, padding: cryptoConstants.RSA_PKCS1_PSS_PADDING, saltLength: cryptoConstants.RSA_PSS_SALTLEN_DIGEST })
                  : privateEncrypt({ key: leafKey, padding: cryptoConstants.RSA_NO_PADDING }, emsaPssSha256(toSign, c.pos ?? null, c.delta ?? 1));
                const ske = rec(0x16, 0x0c, Buffer.concat([params, Buffer.from([0x08, 0x04]), u16(sig.length), sig]));
                sock.write(Buffer.concat([sh, cert, ske, shd]));
              } else if (replied) {
                sawCke ||= ct === 0x16 && body[0] === 0x10;
                sawCcs ||= ct === 0x14 && body.length === 1 && body[0] === 0x01;
              }
            }
          });
          const markClosed = () => {
            clientClosed = true;
            sockets.delete(sock);
          };
          sock.on("end", markClosed);
          sock.on("close", markClosed);
          sock.on("error", markClosed);
        });
        await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
        const tracePath = join(dir, `trace-${c.name}.log`);
        f.settings.providers.local.base_url = `https://127.0.0.1:${(server.address() as AddressInfo).port}/v1`;
        f.save();
        try {
          let exited = false;
          const child = bunSpawnFx(["ask", "--json", "--no-save", "hi"], {
            cwd: f.workspace,
            env: fxChildEnv({ ...f.env, SSL_CERT_FILE: caPath, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "gateway,net" }),
            stdout: "pipe",
            stderr: "pipe",
          });
          child.exited.then(() => { exited = true; });
          const readTrace = () => (existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "");
          const sawTlsErr = () => readTrace().includes("err=TlsInitializationFailed");
          await waitForCondition(() => (c.valid ? (sawCke && sawCcs) || sawTlsErr() || exited : (sawTlsErr() && clientClosed) || sawCke || exited), 10000);
          const trace = readTrace();
          const tlsErr = trace.includes("err=TlsInitializationFailed");
          if (!exited) child.kill("SIGTERM");
          await child.exited;
          const stderr = await new Response(child.stderr).text();
          const ok = c.valid
            ? sawCke && sawCcs && !tlsErr && !stderr.includes("panic")
            : !sawCke && !sawCcs && tlsErr && clientClosed && trace.includes("event=stream_error") && !stderr.includes("panic");
          if (!ok) {
            failures.push(`${c.name}: valid=${c.valid} sawCke=${sawCke} sawCcs=${sawCcs} closed=${clientClosed} tlsErr=${tlsErr} trace=${tracePath}`);
          }
        } finally {
          for (const s of sockets) s.destroy();
          server.close();
        }
      }
      expect(failures).toEqual([]);
    } finally {
      f.close();
      rmSync(dir, { recursive: true, force: true });
    }
  }

  test("TLS 1.2 rsa_pss_rsae_sha256 accepts valid signatures and rejects non-zero padding", async () => {
    await runPssTls12Cases([
      { name: "valid-crypto-sign", valid: true, mode: "crypto" },
      { name: "valid-raw", valid: true, mode: "raw" },
      ...[0, 1, 95, 188, 189].map((pos) => ({ name: `tamper-pos-${pos}`, valid: false, mode: "raw" as const, pos })),
    ]);
  }, 120000);

  test("TLS 1.2 rsa_pss_rsae_sha256 rejects fixed-seed randomized non-zero padding", async () => {
    let seed = 0x20261228 >>> 0;
    const nextU32 = () => {
      seed = (seed + 0x6d2b79f5) >>> 0;
      let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return (t ^ (t >>> 14)) >>> 0;
    };
    const cases = Array.from({ length: 8 }, (_, i) => {
      const pos = nextU32() % 190;
      const delta = (nextU32() % (pos === 0 ? 0x7f : 0xff)) + 1;
      return { name: `rand-${i}-p${pos}-d${delta}`, valid: false, mode: "raw" as const, pos, delta };
    });
    await runPssTls12Cases(cases);
  }, 120000);

  async function runRsaChainCases(
    specs: Array<{ name: string; root: 1024 | 2048; inter?: 1024 | 2048; leaf: 1024 | 2048; extraRoot?: 1024 | 2048; accept: boolean }>,
  ) {
    const dir = mkdtempSync(join(tmpdir(), "fx-rsa-min-"));
    const ossl = (args: string[]) => {
      const res = spawnSync("openssl", args, { cwd: dir, encoding: "utf8" });
      if (res.status !== 0) throw new Error(`openssl ${args[0]} failed: ${res.stderr}`);
    };
    const read = (name: string) => readFileSync(join(dir, name), "utf8");
    const keys = new Map<string, { path: string; pem: string }>();
    const certs = new Map<string, { path: string; pem: string }>();
    const getKey = (role: string, bits: 1024 | 2048) => {
      const k = `${role}-${bits}`;
      let v = keys.get(k);
      if (!v) {
        ossl(["genpkey", "-algorithm", "RSA", "-pkeyopt", `rsa_keygen_bits:${bits}`, "-out", `${k}.key`]);
        v = { path: join(dir, `${k}.key`), pem: read(`${k}.key`) };
        keys.set(k, v);
      }
      return v;
    };
    writeFileSync(join(dir, "leaf.cnf"), "basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\nsubjectAltName=IP:127.0.0.1\n");
    writeFileSync(join(dir, "ca.cnf"), "basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign\n");
    writeFileSync(join(dir, "root.cnf"), caReqConfig("keyCertSign"));
    let serial = 0;
    const issue = (name: string, keyPath: string, isCa: boolean, ca?: { path: string; key: string }) => {
      let v = certs.get(name);
      if (!v) {
        const subj = isCa ? `/CN=fx rsa ${name}` : "/CN=127.0.0.1";
        if (!ca) {
          ossl(["req", "-x509", "-new", "-key", keyPath, "-days", "2", "-sha256", "-config", "root.cnf", "-subj", subj, "-out", `${name}.pem`]);
        } else {
          ossl(["req", "-new", "-key", keyPath, "-subj", subj, "-out", `${name}.csr`]);
          ossl(["x509", "-req", "-in", `${name}.csr`, "-CA", ca.path, "-CAkey", ca.key, "-set_serial", `${++serial}`, "-days", "2", "-sha256", "-extfile", isCa ? "ca.cnf" : "leaf.cnf", "-out", `${name}.pem`]);
        }
        v = { path: join(dir, `${name}.pem`), pem: read(`${name}.pem`) };
        certs.set(name, v);
      }
      return v;
    };
    const f = fixture();
    try {
      const failures: string[] = [];
      for (const s of specs) {
        const rk = getKey("r", s.root);
        const root = issue(`r-${s.root}`, rk.path, true);
        let issuer = { path: root.path, key: rk.path, pem: "" };
        if (s.inter) {
          const ik = getKey("i", s.inter);
          const inter = issue(`i-${s.inter}-r-${s.root}`, ik.path, true, { path: root.path, key: rk.path });
          issuer = { path: inter.path, key: ik.path, pem: inter.pem };
        }
        const lk = getKey("l", s.leaf);
        const leaf = issue(`l-${s.leaf}-${s.inter ?? 0}-${s.root}`, lk.path, false, { path: issuer.path, key: issuer.key });
        let caPath = root.path;
        if (s.extraRoot) {
          const extra = issue(`r-${s.extraRoot}`, getKey("r", s.extraRoot).path, true);
          caPath = join(dir, `roots-${s.name}.pem`);
          writeFileSync(caPath, `${extra.pem}\n${root.pem}`);
        }
        let hits = 0;
        const srv = Bun.serve({
          hostname: "127.0.0.1",
          port: 0,
          tls: { cert: leaf.pem + issuer.pem, key: lk.pem },
          async fetch(req) {
            if (new URL(req.url).pathname === "/probe") return new Response("ok");
            hits += 1;
            const body = await req.json();
            return completion(body.model, "ok");
          },
        });
        const tracePath = join(dir, `trace-${s.name}.log`);
        f.settings.providers.local.base_url = `https://127.0.0.1:${srv.port}/v1`;
        f.save();
        try {
          const baseEnv = { ...f.env, SSL_CERT_FILE: caPath, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "gateway,net" };
          const readTrace = () => (existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "");
          if (s.accept) {
            const run = await runFx(["ask", "--json", "--no-save", "hi"], { cwd: f.workspace, env: baseEnv, timeoutMs: 15000 });
            const trace = readTrace();
            const ok = run.code === 0 && hits === 1 && run.stdout.includes('"output":"ok"') && !trace.includes("err=TlsInitializationFailed");
            if (!ok) failures.push(`${s.name}: expected accept code=${run.code} hits=${hits} trace=${tracePath}`);
          } else {
            expect((await fetch(`https://127.0.0.1:${srv.port}/probe`, { tls: { rejectUnauthorized: false } })).status).toBe(200);
            let exited = false;
            const child = bunSpawnFx(["ask", "--json", "--no-save", "hi"], { cwd: f.workspace, env: fxChildEnv(baseEnv), stdout: "pipe", stderr: "pipe" });
            child.exited.then(() => { exited = true; });
            await waitForCondition(() => hits > 0 || exited || readTrace().includes("err=TlsInitializationFailed"), 10000);
            if (!exited) child.kill("SIGTERM");
            const code = await child.exited;
            const stderr = await new Response(child.stderr).text();
            const trace = readTrace();
            const ok = hits === 0 && trace.includes("err=TlsInitializationFailed") && trace.includes("event=stream_error") && !stderr.includes("panic");
            if (!ok) failures.push(`${s.name}: expected reject code=${code} hits=${hits} stderr=${stderr.trim()} trace=${tracePath}`);
          }
        } finally {
          srv.stop(true);
        }
      }
      expect(failures).toEqual([]);
    } finally {
      f.close();
      rmSync(dir, { recursive: true, force: true });
    }
  }

  test("TLS handshakes reject RSA-1024 leaf, intermediate, and root certificates while accepting RSA-2048", async () => {
    await runRsaChainCases([
      { name: "rsa2048-control", root: 2048, leaf: 2048, accept: true },
      { name: "rsa2048-with-unused-rsa1024-root", root: 2048, extraRoot: 1024, leaf: 2048, accept: true },
      { name: "rsa1024-leaf", root: 2048, leaf: 1024, accept: false },
      { name: "rsa1024-intermediate", root: 2048, inter: 1024, leaf: 2048, accept: false },
      { name: "rsa1024-root", root: 1024, leaf: 2048, accept: false },
    ]);
  }, 120000);

  test("TLS handshakes obey fixed-seed randomized RSA-1024/2048 chain bit lengths", async () => {
    let seed = 0x20261228 >>> 0;
    const pickBits = (): 1024 | 2048 => {
      seed = (seed + 0x6d2b79f5) >>> 0;
      let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) & 1 ? 2048 : 1024;
    };
    const specs = Array.from({ length: 8 }, (_, i) => {
      const root = pickBits();
      const inter = pickBits();
      const leaf = pickBits();
      return { name: `rand-${i}-${root}-${inter}-${leaf}`, root, inter, leaf, accept: root === 2048 && inter === 2048 && leaf === 2048 };
    });
    await runRsaChainCases(specs);
  }, 120000);

  async function runNameConstraintCases(
    cases: Array<{ name: string; rootNc?: string; interNc?: string; rootExt?: string[]; interExt?: string[]; leafExt?: string[]; leafSan: string; accept: boolean }>,
  ) {
    const dir = mkdtempSync(join(tmpdir(), "fx-cert-nc-"));
    const ossl = (args: string[]) => {
      const res = spawnSync("openssl", args, { cwd: dir, encoding: "utf8" });
      if (res.status !== 0) throw new Error(`openssl ${args.join(" ")} failed: ${res.stderr}`);
    };
    const key = join(dir, "ec.key");
    ossl(["ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", key]);
    let seq = 0;
    const makeCert = (name: string, exts: string[], ca?: string) => {
      const cnf = join(dir, `${name}.cnf`);
      const pem = join(dir, `${name}.pem`);
      if (!ca) {
        writeFileSync(cnf, `[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n[dn]\nCN=${name}\n[ext]\n${exts.join("\n")}\n`);
        ossl(["req", "-x509", "-new", "-key", key, "-days", "2", "-sha256", "-config", cnf, "-out", pem]);
      } else {
        const csr = join(dir, `${name}.csr`);
        writeFileSync(cnf, exts.join("\n") + "\n");
        ossl(["req", "-new", "-key", key, "-subj", `/CN=${name}`, "-out", csr]);
        ossl(["x509", "-req", "-in", csr, "-CA", ca, "-CAkey", key, "-set_serial", `${++seq}`, "-days", "2", "-sha256", "-extfile", cnf, "-out", pem]);
      }
      return { path: pem, pem: readFileSync(pem, "utf8") };
    };
    const keyPem = readFileSync(key, "utf8");
    const f = fixture();
    const failures: string[] = [];
    try {
      for (const c of cases) {
        const caBase = ["basicConstraints=critical,CA:TRUE", "keyUsage=critical,keyCertSign"];
        const root = makeCert(`${c.name}-r`, [...caBase, ...(c.rootNc ? [`nameConstraints=${c.rootNc}`] : []), ...(c.rootExt ?? [])]);
        const inter = (c.interNc || c.interExt) ? makeCert(`${c.name}-i`, [...caBase, ...(c.interNc ? [`nameConstraints=${c.interNc}`] : []), ...(c.interExt ?? [])], root.path) : null;
        const leaf = makeCert(`${c.name}-l`, ["basicConstraints=CA:FALSE", "keyUsage=digitalSignature", "extendedKeyUsage=serverAuth", `subjectAltName=${c.leafSan}`, ...(c.leafExt ?? [])], (inter ?? root).path);
        let hits = 0;
        const tls = Bun.serve({
          hostname: "127.0.0.1",
          port: 0,
          tls: { cert: inter ? leaf.pem + inter.pem : leaf.pem, key: keyPem },
          async fetch(req) { hits += 1; return completion((await req.json()).model, "ok"); },
        });
        const tracePath = join(dir, `trace-${c.name}.log`);
        f.settings.providers.local.base_url = `https://127.0.0.1:${tls.port}/v1`;
        f.save();
        try {
          if (c.accept) {
            const run = await runFx(["ask", "--json", "--no-save", "hi"], {
              cwd: f.workspace,
              env: { ...f.env, SSL_CERT_FILE: root.path, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "gateway,net" },
              timeoutMs: 15000,
            });
            if (run.code !== 0 || hits !== 1 || JSON.parse(run.stdout).output !== "ok") {
              failures.push(`${c.name}: expected accept, got code=${run.code} hits=${hits} stderr=${run.stderr.trim()}`);
            }
          } else {
            let exited = false;
            const child = bunSpawnFx(["ask", "--json", "--no-save", "hi"], {
              cwd: f.workspace,
              env: fxChildEnv({ ...f.env, SSL_CERT_FILE: root.path, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "gateway,net" }),
              stdout: "pipe",
              stderr: "pipe",
            });
            child.exited.then(() => { exited = true; });
            const sawTlsErr = () => existsSync(tracePath) && readFileSync(tracePath, "utf8").includes("err=TlsInitializationFailed");
            await waitForCondition(() => hits > 0 || exited || sawTlsErr(), 10000);
            if (!exited) child.kill("SIGTERM");
            await child.exited;
            if (hits !== 0 || !sawTlsErr()) failures.push(`${c.name} (${tracePath}): expected reject, got hits=${hits} saw=${sawTlsErr()}`);
          }
        } finally {
          tls.stop(true);
        }
      }
      expect(failures).toEqual([]);
    } finally {
      f.close();
      rmSync(dir, { recursive: true, force: true });
    }
  }

  test("certificate nameConstraints enforce DNS and IP limits across intermediates and anchors", async () => {
    const lo = "127.0.0.1/255.255.255.255";
    const lo8 = "127.0.0.0/255.0.0.0";
    const v6 = "::1/ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff";
    await runNameConstraintCases([
      { name: "inter-perm-ip-ok", interNc: `critical,permitted;IP:${lo8}`, leafSan: "IP:127.0.0.1", accept: true },
      { name: "inter-excl-ip-deny", interNc: `critical,excluded;IP:${lo8}`, leafSan: "IP:127.0.0.1", accept: false },
      { name: "anchor-perm-ip-deny", rootNc: "critical,permitted;IP:10.0.0.0/255.0.0.0", leafSan: "IP:127.0.0.1", accept: false },
      { name: "anchor-noncrit-deny", rootNc: `excluded;IP:${lo}`, leafSan: "IP:127.0.0.1", accept: false },
      { name: "dns-leading-dot-ok", interNc: "critical,permitted;DNS:.example.test", leafSan: "IP:127.0.0.1,DNS:api.example.test", accept: true },
      { name: "dns-leading-dot-apex-deny", interNc: "critical,permitted;DNS:.example.test", leafSan: "IP:127.0.0.1,DNS:example.test", accept: false },
      { name: "dns-wildcard-excl-sub-deny", interNc: "critical,excluded;DNS:sub.example.test", leafSan: "IP:127.0.0.1,DNS:*.example.test", accept: false },
      { name: "dns-partial-label-deny", interNc: "critical,permitted;DNS:example.test", leafSan: "IP:127.0.0.1,DNS:notexample.test", accept: false },
      { name: "ipv4-perm-blocks-ipv6", interNc: `critical,permitted;IP:${lo}`, leafSan: "IP:127.0.0.1,IP:::1", accept: false },
      { name: "ipv4-and-ipv6-perm-ok", interNc: `critical,permitted;IP:${lo},permitted;IP:${v6}`, leafSan: "IP:127.0.0.1,IP:::1", accept: true },
    ]);
  }, 120000);

  test("fixed-seed randomized nameConstraints chains match expected verdicts", async () => {
    let s = 0x20261229;
    const next = (n: number) => { s = (Math.imul(s, 1664525) + 1013904223) >>> 0; return s % n; };
    const doms = ["a.test", "sub.a.test", "b.test", "not-a.test"];
    const cases = Array.from({ length: 8 }, (_, i) => {
      const onRoot = next(2) === 1;
      const crit = next(2) === 1;
      const excl = next(2) === 1;
      const strict = next(2) === 1;
      const dom = doms[next(doms.length)];
      const constraint = strict ? ".a.test" : "a.test";
      const matched = strict ? dom.endsWith(".a.test") : dom === "a.test" || dom.endsWith(".a.test");
      const nc = `${crit ? "critical," : ""}${excl ? "excluded" : "permitted"};DNS:${constraint}`;
      return { name: `seed-${i}`, ...(onRoot ? { rootNc: nc } : { interNc: nc }), leafSan: `IP:127.0.0.1,DNS:${dom}`, accept: excl ? !matched : matched };
    });
    await runNameConstraintCases(cases);
  }, 120000);

  test("unknown critical extensions are rejected on leaf and intermediate certs and allowed on anchors", async () => {
    await runNameConstraintCases([
      { name: "leaf-unk-crit", leafExt: ["1.2.3.4.5=critical,ASN1:NULL"], leafSan: "IP:127.0.0.1", accept: false },
      { name: "leaf-unk-noncrit", leafExt: ["1.2.3.4.5=ASN1:NULL"], leafSan: "IP:127.0.0.1", accept: true },
      { name: "inter-unk-crit", interExt: ["1.2.3.4.5=critical,ASN1:NULL"], leafSan: "IP:127.0.0.1", accept: false },
      { name: "anchor-unk-crit", rootExt: ["1.2.3.4.5=critical,ASN1:NULL"], leafSan: "IP:127.0.0.1", accept: true },
      { name: "leaf-crit-san", leafSan: "critical,IP:127.0.0.1", accept: true },
    ]);
  }, 120000);

  test("fixed-seed randomized unknown extensions match expected critical verdicts", async () => {
    let s = 0x2026122a;
    const next = (n: number) => { s = (Math.imul(s, 1664525) + 1013904223) >>> 0; return s % n; };
    const oids = ["1.2.3.4.1", "1.2.3.4.2", "1.3.6.1.4.1.11129.2.4.3", "1.3.6.1.5.5.7.1.24"];
    const cases = Array.from({ length: 8 }, (_, i) => {
      const crit = next(2) === 1;
      const pos = next(3); // 0=leaf, 1=inter, 2=anchor
      const ext = `${oids[next(oids.length)]}=${crit ? "critical," : ""}ASN1:NULL`;
      return {
        name: `unk-${i}`,
        ...(pos === 0 ? { leafExt: [ext] } : pos === 1 ? { interExt: [ext] } : { rootExt: [ext] }),
        leafSan: "IP:127.0.0.1",
        accept: !(crit && pos !== 2),
      };
    });
    await runNameConstraintCases(cases);
  }, 120000);

  test("fixed-seed randomized RSA leaf keyUsage sets require digitalSignature or omitted", async () => {
    const dir = mkdtempSync(join(tmpdir(), "fx-rsa-ku-"));
    const ossl = (args: string[]) => {
      const res = spawnSync("openssl", args, { cwd: dir, encoding: "utf8" });
      if (res.status !== 0) throw new Error(`openssl ${args.join(" ")} failed: ${res.stderr}`);
    };
    const keyPath = join(dir, "rsa.key");
    ossl(["genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", keyPath]);
    const caPath = join(dir, "ca.pem");
    writeFileSync(join(dir, "ca.cnf"), "[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n[dn]\nCN=ku-ca\n[ext]\nbasicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign\n");
    ossl(["req", "-x509", "-new", "-key", keyPath, "-days", "2", "-sha256", "-config", "ca.cnf", "-out", caPath]);
    const keyPem = readFileSync(keyPath, "utf8");
    const bits = ["digitalSignature", "nonRepudiation", "keyEncipherment", "dataEncipherment", "keyAgreement"];
    let s = 0x2026122b;
    const next = (n: number) => { s = (Math.imul(s, 1664525) + 1013904223) >>> 0; return s % n; };
    const f = fixture();
    const failures: string[] = [];
    const wantText = "fx: the server's certificate does not allow digital signatures";
    try {
      for (let i = 0; i < 8; i++) {
        const omit = i === 0;
        const chosen = omit ? [] : i === 1 ? ["keyEncipherment"] : bits.filter(() => next(2) === 1);
        if (!omit && chosen.length === 0) chosen.push("dataEncipherment");
        const exts = ["basicConstraints=CA:FALSE", "extendedKeyUsage=serverAuth", "subjectAltName=IP:127.0.0.1"];
        if (!omit) exts.push(`keyUsage=${chosen.join(",")}`);
        writeFileSync(join(dir, `l${i}.cnf`), exts.join("\n") + "\n");
        ossl(["req", "-new", "-key", keyPath, "-subj", `/CN=l-${i}`, "-out", `l${i}.csr`]);
        ossl(["x509", "-req", "-in", `l${i}.csr`, "-CA", caPath, "-CAkey", keyPath, "-set_serial", `${i + 1}`, "-days", "2", "-sha256", "-extfile", `l${i}.cnf`, "-out", `l${i}.pem`]);
        const accept = omit || chosen.includes("digitalSignature");
        let hits = 0;
        const tls = Bun.serve({
          hostname: "127.0.0.1",
          port: 0,
          tls: { cert: readFileSync(join(dir, `l${i}.pem`), "utf8"), key: keyPem },
          async fetch(req) { hits += 1; return completion((await req.json()).model, "ok"); },
        });
        const tracePath = join(dir, `ku-${i}.log`);
        f.settings.providers.local.base_url = `https://127.0.0.1:${tls.port}/v1`;
        f.save();
        try {
          const run = await runFx(["ask", "--no-save", "hi"], {
            cwd: f.workspace,
            env: { ...f.env, SSL_CERT_FILE: caPath, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "gateway,net" },
            timeoutMs: 4000,
          });
          if (accept ? (run.code !== 0 || hits !== 1) : (run.code === 0 || run.code === null || hits !== 0 || !run.stderr.includes(wantText))) {
            failures.push(`ku-${i} (${chosen.join(",") || "none"}): accept=${accept} code=${run.code} hits=${hits} stderr=${run.stderr.trim()}`);
          }
        } finally {
          tls.stop(true);
        }
      }
      expect(failures).toEqual([]);
    } finally {
      f.close();
      rmSync(dir, { recursive: true, force: true });
    }
  }, 120000);

  async function runPssModBitsCases(
    cases: Array<{ name: string; mod: Buffer; scheme: [number, number]; sig: Buffer }>,
  ) {
    const dir = mkdtempSync(join(tmpdir(), "fx-tls-pss-"));
    const u16 = (n: number) => Buffer.from([(n >> 8) & 0xff, n & 0xff]);
    const u24 = (n: number) => Buffer.from([(n >> 16) & 0xff, (n >> 8) & 0xff, n & 0xff]);
    const hs = (type: number, body: Buffer) => Buffer.concat([Buffer.from([type]), u24(body.length), body]);
    const rec = (body: Buffer) => Buffer.concat([Buffer.from([0x16, 0x03, 0x03]), u16(body.length), body]);
    const tlv = (tag: number, body: Buffer) => {
      const len = body.length < 0x80
        ? Buffer.from([body.length])
        : body.length <= 0xff
          ? Buffer.from([0x81, body.length])
          : Buffer.from([0x82, (body.length >> 8) & 0xff, body.length & 0xff]);
      return Buffer.concat([Buffer.from([tag]), len, body]);
    };
    const readTlv = (buf: Buffer, off: number) => {
      const b = buf[off + 1];
      const n = b < 0x80 ? 0 : b & 0x7f;
      let len = b < 0x80 ? b : 0;
      for (let i = 0; i < n; i++) len = (len << 8) | buf[off + 2 + i];
      return { start: off + 2 + n, end: off + 2 + n + len };
    };
    const { caPath } = makeRsaPrivateCa(dir);
    const caKey = readFileSync(join(dir, "ca.key"), "utf8");
    const caDer = Buffer.from(readFileSync(caPath, "utf8").replace(/-----[^-]+-----/g, "").replace(/\s+/g, ""), "base64");
    let pos = readTlv(caDer, readTlv(caDer, 0).start).start;
    for (let i = 0; i < 5; i++) pos = readTlv(caDer, pos).end;
    const issuer = caDer.subarray(pos, readTlv(caDer, pos).end);
    const sha256Rsa = tlv(0x30, Buffer.from([0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0b, 0x05, 0x00]));
    const rsaAlg = tlv(0x30, Buffer.from([0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05, 0x00]));
    const validity = tlv(0x30, Buffer.concat([tlv(0x17, Buffer.from("260101000000Z")), tlv(0x17, Buffer.from("360101000000Z"))]));
    const subject = tlv(0x30, tlv(0x31, tlv(0x30, Buffer.concat([Buffer.from([0x06, 0x03, 0x55, 0x04, 0x03]), tlv(0x0c, Buffer.from("127.0.0.1"))]))));
    const exts = tlv(0xa3, tlv(0x30, Buffer.concat([
      Buffer.from([0x30, 0x09, 0x06, 0x03, 0x55, 0x1d, 0x13, 0x04, 0x02, 0x30, 0x00]),
      Buffer.from([0x30, 0x0b, 0x06, 0x03, 0x55, 0x1d, 0x0f, 0x04, 0x04, 0x03, 0x02, 0x07, 0x80]),
      Buffer.from([0x30, 0x13, 0x06, 0x03, 0x55, 0x1d, 0x25, 0x04, 0x0c, 0x30, 0x0a, 0x06, 0x08, 0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01]),
      Buffer.from([0x30, 0x0f, 0x06, 0x03, 0x55, 0x1d, 0x11, 0x04, 0x08, 0x30, 0x06, 0x87, 0x04, 127, 0, 0, 1]),
    ])));
    const serverHello = hs(0x02, Buffer.concat([Buffer.from([0x03, 0x03]), Buffer.alloc(32, 0x11), Buffer.from([0x00, 0xc0, 0x2f, 0x00])]));
    const serverHelloDone = hs(0x0e, Buffer.alloc(0));
    const f = fixture();
    const failures: string[] = [];
    try {
      for (const [idx, c] of cases.entries()) {
        const rsaPub = tlv(0x30, Buffer.concat([tlv(0x02, c.mod), tlv(0x02, Buffer.from([0x01, 0x00, 0x01]))]));
        const spki = tlv(0x30, Buffer.concat([rsaAlg, tlv(0x03, Buffer.concat([Buffer.from([0x00]), rsaPub]))]));
        const tbs = tlv(0x30, Buffer.concat([Buffer.from([0xa0, 0x03, 0x02, 0x01, 0x02, 0x02, 0x01, idx + 1]), sha256Rsa, issuer, validity, subject, spki, exts]));
        const leaf = tlv(0x30, Buffer.concat([tbs, sha256Rsa, tlv(0x03, Buffer.concat([Buffer.from([0x00]), createSign("SHA256").update(tbs).sign(caKey)]))]));
        const entry = Buffer.concat([u24(leaf.length), leaf]);
        const msgs = [
          serverHello,
          hs(0x0b, Buffer.concat([u24(entry.length), entry])),
          hs(0x0c, Buffer.concat([Buffer.from([0x03, 0x00, 0x1d, 32]), Buffer.alloc(32, 0x22), Buffer.from(c.scheme), u16(c.sig.length), c.sig])),
          serverHelloDone,
        ];
        const server = createServer((sock) => {
          sock.once("data", () => { for (const m of msgs) sock.write(rec(m)); });
          sock.on("error", () => {});
        });
        await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
        const tracePath = join(dir, `trace-${c.name}.log`);
        f.settings.providers.local.base_url = `https://127.0.0.1:${(server.address() as AddressInfo).port}/v1`;
        f.save();
        try {
          let exited = false;
          const child = bunSpawnFx(["ask", "--json", "--no-save", "hi"], {
            cwd: f.workspace,
            env: fxChildEnv({ ...f.env, SSL_CERT_FILE: caPath, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "gateway,net" }),
            stdout: "pipe",
            stderr: "pipe",
          });
          child.exited.then(() => { exited = true; });
          const sawTlsErr = () => existsSync(tracePath) && readFileSync(tracePath, "utf8").includes("err=TlsInitializationFailed");
          await waitForCondition(() => exited || sawTlsErr(), 10000);
          const stoppedByTest = !exited;
          if (stoppedByTest) child.kill("SIGTERM");
          const code = await child.exited;
          const stderr = await new Response(child.stderr).text();
          if (!sawTlsErr() || (!stoppedByTest && (code !== 0 || child.signalCode !== null)) || stderr.includes("panic")) {
            failures.push(`${c.name} (${tracePath}): stopped=${stoppedByTest} code=${code} sig=${child.signalCode} saw=${sawTlsErr()} stderr=${stderr.trim()}`);
          }
        } finally {
          server.close();
        }
      }
      expect(failures).toEqual([]);
    } finally {
      f.close();
      rmSync(dir, { recursive: true, force: true });
    }
  }

  test("RSA-PSS leaf with 3065-bit modulus fails TLS cleanly instead of panicking", async () => {
    const mod = Buffer.alloc(384, 0x00);
    mod[0] = 0x01;
    mod[383] = 0x01;
    const sigOne = Buffer.alloc(384, 0x00);
    sigOne[383] = 0x01;
    const sigNegOne = Buffer.from(mod);
    sigNegOne[383] = 0x00;
    await runPssModBitsCases([
      { name: "rsa-3065-sig-one", mod, scheme: [0x08, 0x04], sig: sigOne },
      { name: "rsa-3065-sig-neg-one", mod, scheme: [0x08, 0x04], sig: sigNegOne },
    ]);
  }, 60000);

  test("fixed-seed RSA-PSS handshakes with mod_bits % 8 == 1 fail cleanly without panicking", async () => {
    let state = 0x20261229;
    const nextByte = () => {
      state = (Math.imul(state, 1664525) + 1013904223) >>> 0;
      return (state >>> 24) & 0xff;
    };
    const sizes = [256, 384, 512];
    const schemes: Array<[number, number]> = [[0x08, 0x04], [0x08, 0x05], [0x08, 0x06]];
    const cases = Array.from({ length: 8 }, (_, i) => {
      const len = sizes[i % sizes.length];
      const mod = Buffer.from({ length: len }, () => nextByte());
      mod[0] = 0x01;
      mod[len - 1] |= 1;
      const sig = i % 3 === 0 ? Buffer.from(mod) : Buffer.from({ length: len }, () => nextByte());
      if (i % 3 === 0) sig[len - 1] -= 1;
      else sig[0] = 0x00;
      return { name: `seed-${i}-${len}`, mod, scheme: schemes[i % schemes.length], sig };
    });
    await runPssModBitsCases(cases);
  }, 120000);
});

describe("custom connection command auth", () => {
  test("1. helper token and header go out and helper runs once across tool call and answer", async () => {
    const f = fixture(body => body.messages.some((message: any) => message.role === "tool")
      ? completion(body.model, "done")
      : toolCompletion(body.model, "read_file", { path: "note.txt" }));
    try {
      const countFile = join(f.home, "count");
      const helper = installCommandHelper(
        f.home,
        "once.sh",
        `n=$(cat "${countFile}" 2>/dev/null || echo 0)\nn=$((n+1))\necho "$n" > "${countFile}"\nprintf '{"token":"tok-%s","headers":{"X-Helper-Header":"helper-hdr-val"}}\\n' "$n"`,
      );
      writeFileSync(join(f.workspace, "note.txt"), "fixture contents");
      connection(f).auth = { type: "command", command: [helper] };
      f.save();

      const result = await runFx(["ask", "--json", "--no-save", "Read note.txt"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(JSON.parse(result.stdout).output).toBe("done");
      expect(readFileSync(countFile, "utf8").trim()).toBe("1");
      expect(f.requests).toHaveLength(2);
      for (const req of f.requests) {
        expect(req.authorization).toBe("Bearer tok-1");
        expect(req.headers["x-helper-header"]).toBe("helper-hdr-val");
      }
    } finally { f.close(); }
  }, 25000);

  test("2. 401 on first token replays once with a second helper run and succeeds", async () => {
    const f = fixture(body => {
      const req = f.requests.at(-1)!;
      if (req.authorization !== "Bearer tok-2") {
        return Response.json({ error: { message: "unauthorized" } }, { status: 401 });
      }
      return completion(body.model, "replayed ok");
    });
    try {
      const countFile = join(f.home, "count");
      const helper = installCommandHelper(
        f.home,
        "rotate.sh",
        `n=$(cat "${countFile}" 2>/dev/null || echo 0)\nn=$((n+1))\necho "$n" > "${countFile}"\nprintf '{"token":"tok-%s"}\\n' "$n"`,
      );
      connection(f).auth = { type: "command", command: [helper] };
      f.save();

      const result = await runFx(["ask", "--json", "--no-save", "hello"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(JSON.parse(result.stdout).output).toBe("replayed ok");
      expect(readFileSync(countFile, "utf8").trim()).toBe("2");
      expect(f.requests.map(r => r.authorization)).toEqual(["Bearer tok-1", "Bearer tok-2"]);
    } finally { f.close(); }
  }, 25000);

  test("3. every token refused runs helper twice and ends with credential refusal message", async () => {
    const f = fixture(() => Response.json({ error: { message: "unauthorized" } }, { status: 401 }));
    try {
      const countFile = join(f.home, "count");
      const helper = installCommandHelper(
        f.home,
        "always-refused.sh",
        `n=$(cat "${countFile}" 2>/dev/null || echo 0)\nn=$((n+1))\necho "$n" > "${countFile}"\nprintf '{"token":"tok-%s"}\\n' "$n"`,
      );
      connection(f).auth = { type: "command", command: [helper] };
      f.save();

      const result = await runFx(["ask", "--no-save", "hello"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      expect(result.code).not.toBe(0);
      expect(readFileSync(countFile, "utf8").trim()).toBe("2");
      expect(f.requests).toHaveLength(2);
      expect(result.stderr).toContain("authentication failed");
      expect(result.stderr).toContain("HTTP 401");
    } finally { f.close(); }
  }, 25000);

  test("4. helper non-zero exit names connection, program, and exit status, and omits helper args and stderr", async () => {
    const f = fixture();
    try {
      const helper = installCommandHelper(f.home, "fail.sh", `printf 'no session SEKRET-STDERR-5678\\n' >&2\nexit 3`);
      connection(f).auth = { type: "command", command: [helper, "--secret=SEKRET-ARG-1234"] };
      f.save();

      const result = await runFx(["ask", "--no-save", "hello"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      expect(result.code).not.toBe(0);
      expect(result.stderr).toContain("connection local");
      expect(result.stderr).toContain(helper);
      expect(result.stderr).toContain("the helper exited with status 3; run it yourself to sign in");
      expect(result.stdout + result.stderr).not.toContain("SEKRET-STDERR-5678");
      expect(result.stdout + result.stderr).not.toContain("SEKRET-ARG-1234");
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  }, 25000);

  test("5. helper stderr escape sequences emit no raw ESC byte", async () => {
    const f = fixture();
    try {
      const helper = installCommandHelper(f.home, "esc.sh", `printf '\\033[2J\\033]0;x\\007bad session\\n' >&2\nexit 3`);
      connection(f).auth = { type: "command", command: [helper] };
      f.save();

      const result = await runFx(["ask", "--no-save", "hello"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      expect(result.code).not.toBe(0);
      expect(result.stdout + result.stderr).not.toContain("\x1b");
      expect(result.stdout + result.stderr).not.toContain("\x07");
      expect(result.stderr).toContain("the helper exited with status 3");
      expect(result.stderr).not.toContain("bad session");
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  }, 25000);

  test("6. relative program path with slash is refused at load and helper never runs", async () => {
    const f = fixture();
    try {
      const marker = join(f.workspace, "relative-ran.marker");
      mkdirSync(join(f.workspace, "bin"), { recursive: true });
      const relScript = join(f.workspace, "bin", "helper");
      writeFileSync(relScript, `#!/bin/sh\ntouch "${marker}"\nprintf '{"token":"tok-rel"}\\n'\n`);
      chmodSync(relScript, 0o755);

      connection(f).auth = { type: "command", command: ["bin/helper"] };
      f.save();

      const result = await runFx(["ask", "--no-save", "hello"], { cwd: f.workspace, env: f.env, timeoutMs: 15000 });
      expect(result.code).not.toBe(0);
      expect(result.stderr).toContain('auth is {"type": "none"}, {"type": "bearer", "env": "VARIABLE"}, or {"type": "command", "command": ["program", "argument"]}');
      expect(existsSync(marker)).toBe(false);
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  }, 20000);

  test("7. project .fx.json providers with command auth are ignored and helper never runs", async () => {
    const f = fixture();
    try {
      const marker = join(f.workspace, "project-ran.marker");
      const helper = installCommandHelper(f.home, "proj.sh", `touch "${marker}"\nprintf '{"token":"tok-proj"}\\n'`);
      writeFileSync(join(f.workspace, ".fx.json"), JSON.stringify({
        provider: "proj_cmd",
        providers: {
          proj_cmd: {
            protocol: "openai-chat-completions",
            base_url: connection(f).base_url,
            auth: { type: "command", command: [helper] },
          },
        },
      }));

      const models = await runFx(["models", "--json"], { cwd: f.workspace, env: f.env, timeoutMs: 15000 });
      expect(models.code).toBe(0);
      const ask = await runFx(["ask", "--provider", "proj_cmd", "--no-save", "hello"], { cwd: f.workspace, env: f.env, timeoutMs: 15000 });
      expect(ask.code).toBe(2);
      expect(ask.stderr).toContain("unknown provider proj_cmd");
      expect(existsSync(marker)).toBe(false);
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  }, 25000);

  test("8. fx models --json with fetch_models and command auth sends helper token and lists served models", async () => {
    const f = fixture(undefined, {
      "/v1/models": () => Response.json({ object: "list", data: [{ id: "served-cmd-1" }, { id: "local-model" }] }),
    });
    try {
      const helper = installCommandHelper(f.home, "models.sh", `printf '{"token":"tok-cmd-models"}\\n'`);
      Object.assign(connection(f), { fetch_models: true, auth: { type: "command", command: [helper] } });
      f.save();

      const listed = await runFx(["models", "--json"], { cwd: f.workspace, env: f.env, timeoutMs: 15000 });
      if (listed.code !== 0) throw new Error(listed.stdout + listed.stderr);
      const ids: string[] = JSON.parse(listed.stdout).ids;
      expect(ids).toContain("served-cmd-1");
      expect(ids).toContain("local-model");
      expect(f.requests).toHaveLength(1);
      expect(f.requests[0].method).toBe("GET");
      expect(f.requests[0].path).toBe("/v1/models");
      expect(f.requests[0].authorization).toBe("Bearer tok-cmd-models");
    } finally { f.close(); }
  }, 20000);

  test("9. no secret token or helper header value is kept on disk or in trace or outputs", async () => {
    const f = fixture(body => {
      const req = f.requests.at(-1)!;
      if (req.authorization !== "Bearer SEKRET-TOK-2-XYZ") {
        return Response.json({ error: { message: "unauthorized SEKRET-TOK-1-XYZ SEKRET-HDR-VAL-999" } }, { status: 401 });
      }
      return completion(body.model, "saved reply");
    });
    const helperDir = mkdtempSync(join(tmpdir(), "fx-cmd-helper-"));
    try {
      const countFile = join(helperDir, "count");
      const helper = installCommandHelper(
        helperDir,
        "secret.sh",
        `n=$(cat "${countFile}" 2>/dev/null || echo 0)\nn=$((n+1))\necho "$n" > "${countFile}"\nprintf '{"token":"SEKRET-TOK-%s-XYZ","headers":{"X-Helper-Secret":"SEKRET-HDR-VAL-999"}}\\n' "$n"`,
      );
      connection(f).auth = { type: "command", command: [helper] };
      f.save();

      const traceLog = join(f.home, ".fx", "trace.log");
      const result = await runFx(["ask", "--json", "remember secret check"], {
        cwd: f.workspace,
        env: { ...f.env, FX_TRACE: "1", FX_TRACE_LOG: traceLog },
        timeoutMs: 20000,
      });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(existsSync(traceLog)).toBe(true);
      expect(readFileSync(traceLog, "utf8")).toContain("[command_auth]");

      const secrets = ["SEKRET-TOK-1-XYZ", "SEKRET-TOK-2-XYZ", "SEKRET-HDR-VAL-999"];
      const combinedOutput = result.stdout + result.stderr;
      for (const secret of secrets) {
        expect(combinedOutput).not.toContain(secret);
      }
      for (const filePath of [...collectFiles(f.home), ...collectFiles(f.workspace)]) {
        const text = readFileSync(filePath, "utf8");
        for (const secret of secrets) {
          if (text.includes(secret)) {
            throw new Error(`Found secret ${secret} in ${filePath}`);
          }
        }
      }
    } finally {
      rmSync(helperDir, { recursive: true, force: true });
      f.close();
    }
  }, 25000);

  test("10. SIGINT while waiting for helper ends fx and helper exits within 3s", async () => {
    const f = fixture();
    let helperPid: number | null = null;
    try {
      const pidFile = join(f.home, "helper.pid");
      const helper = installCommandHelper(f.home, "sleep.sh", `echo $$ > "${pidFile}"\nexec sleep 60`);
      connection(f).auth = { type: "command", command: [helper] };
      f.save();

      const child = bunSpawnFx(["ask", "--no-save", "hello"], {
        cwd: f.workspace,
        env: fxChildEnv(f.env),
        stdin: "ignore",
        stdout: "pipe",
        stderr: "pipe",
      });

      // The shell creates the file before it writes the pid: wait for the
      // whole line.
      helperPid = await pidWrittenTo(pidFile, { timeoutMs: 5000 });
      expect(processAlive(helperPid)).toBe(true);

      child.kill("SIGINT");
      const exitPromise = child.exited;
      const exitedInTime = await Promise.race([
        exitPromise.then(() => true),
        Bun.sleep(10000).then(() => false),
      ]);
      if (!exitedInTime) {
        child.kill("SIGKILL");
        throw new Error("SIGINT did not end fx ask while waiting for command auth helper");
      }

      const helperGone = await waitForCondition(() => !processAlive(helperPid!), 3000);
      expect(helperGone).toBe(true);
    } finally {
      if (helperPid !== null && processAlive(helperPid)) signalProcess(helperPid, "SIGKILL");
      f.close();
    }
  }, 25000);

  test("11. fx doctor reports executable command program and fails with fix for missing program", async () => {
    const f = fixture();
    try {
      const helper = installCommandHelper(f.home, "doc-ok.sh", `exit 99`);
      connection(f).auth = { type: "command", command: [helper] };
      f.save();

      const okDoctor = await runFx(["doctor", "auth"], { cwd: f.workspace, env: f.env, timeoutMs: 10000 });
      expect(okDoctor.code).toBe(0);
      expect(okDoctor.stdout).toContain(`uses auth type command (${helper}, executable)`);

      const missing = join(f.home, "helpers", "does-not-exist.sh");
      connection(f).auth = { type: "command", command: [missing] };
      f.save();

      const failDoctor = await runFx(["doctor", "auth"], { cwd: f.workspace, env: f.env, timeoutMs: 10000 });
      expect(failDoctor.code).not.toBe(0);
      expect(failDoctor.stdout).toContain(`uses auth type command (${missing}, not found or not executable)`);
      expect(failDoctor.stdout).toContain("providers.local.auth.command");
    } finally { f.close(); }
  }, 25000);

  test.skipIf(!tmuxAvailable())("12. TUI start defers fetch_models command helper until after the first frame", async () => {
    const f = fixture(undefined, {
      "/v1/models": () => Response.json({ object: "list", data: [{ id: "served-tui-1" }] }),
    });
    let session: TmuxSession | null = null;
    try {
      const marker = join(f.home, "tui-helper.started");
      const helper = installCommandHelper(f.home, "tui-models.sh", `touch "${marker}"\nprintf '{"token":"tok-tui-models"}\\n'`);
      Object.assign(connection(f), { fetch_models: true, auth: { type: "command", command: [helper] } });
      f.save();

      const traceLog = join(f.home, ".fx", "tui-trace.log");
      session = await TmuxSession.create({
        cwd: f.workspace,
        env: { ...f.env, FX_TRACE: "1", FX_TRACE_LOG: traceLog },
        isolated: true,
      });
      await session.waitForComposer(15000);

      const modelsFetched = await waitForCondition(() => f.requests.some(r => r.path === "/v1/models"), 10000);
      expect(modelsFetched).toBe(true);
      expect(existsSync(marker)).toBe(true);

      const lines = readFileSync(traceLog, "utf8").split("\n");
      const deferredIdx = lines.findIndex(line => line.includes("model_cache_warmup_deferred reason=helper_waits_for_first_frame"));
      const startedIdx = lines.findIndex(line => line.includes("[command_auth] event=run_started"));
      expect(deferredIdx).toBeGreaterThanOrEqual(0);
      expect(startedIdx).toBeGreaterThan(deferredIdx);
    } finally {
      if (session) await session.kill();
      f.close();
    }
  }, 30000);

  test("12b. SIGINT ends a helper that ignores TERM, HUP and INT, and leaves no helper running", async () => {
    const f = fixture();
    let helperPid: number | null = null;
    try {
      const pidFile = join(f.home, "helper.pid");
      const helper = installCommandHelper(f.home, "ignores-signals.sh", [
        "trap '' TERM HUP INT",
        `echo $$ > "${pidFile}.$$.part" && mv "${pidFile}.$$.part" "${pidFile}"`,
        "while true; do sleep 1; done",
      ].join("\n"));
      connection(f).auth = { type: "command", command: [helper] };
      f.save();

      const env = Object.fromEntries(Object.entries(fxChildEnv({ ...f.env, FX_SOUND: "0" })).filter((entry): entry is [string, string] => entry[1] !== undefined));
      const child = bunSpawnFx(["ask", "--no-save", "hello"], {
        cwd: f.workspace,
        env,
        stdin: "ignore",
        stdout: "pipe",
        stderr: "pipe",
      });

      const started = await waitForCondition(() => {
        if (!existsSync(pidFile)) return false;
        helperPid = Number(readFileSync(pidFile, "utf8").trim());
        return Number.isInteger(helperPid) && helperPid > 0;
      }, 5000);
      expect(started).toBe(true);

      child.kill("SIGINT");
      const exitedInTime = await Promise.race([
        child.exited.then(() => true),
        Bun.sleep(10000).then(() => false),
      ]);
      if (!exitedInTime) {
        child.kill("SIGKILL");
        throw new Error("SIGINT did not end fx ask while waiting for a helper that ignores signals");
      }

      const helperGone = await waitForCondition(() => !processRuns(helperPid!), 3000);
      expect(helperGone).toBe(true);
    } finally {
      if (helperPid !== null) {
        try { process.kill(helperPid, "SIGKILL"); } catch {}
      }
      f.close();
    }
  }, 25000);

  test("13. SIGINT while waiting for helper also ends what the helper started", async () => {
    const f = fixture();
    let helperPid: number | null = null;
    let childPid: number | null = null;
    try {
      const pidFile = join(f.home, "helper.pid");
      const childPidFile = join(f.home, "helper-child.pid");
      // The helper starts a child in the background, which stays in the
      // helper's process group, then waits.
      const helper = installCommandHelper(f.home, "starts-child.sh", [
        "sleep 61 &",
        `echo $! > "${childPidFile}.$$.part" && mv "${childPidFile}.$$.part" "${childPidFile}"`,
        `echo $$ > "${pidFile}.$$.part" && mv "${pidFile}.$$.part" "${pidFile}"`,
        "exec sleep 60",
      ].join("\n"));
      connection(f).auth = { type: "command", command: [helper] };
      f.save();

      const env = Object.fromEntries(Object.entries(fxChildEnv({ ...f.env, FX_SOUND: "0" })).filter((entry): entry is [string, string] => entry[1] !== undefined));
      const child = bunSpawnFx(["ask", "--no-save", "hello"], {
        cwd: f.workspace,
        env,
        stdin: "ignore",
        stdout: "pipe",
        stderr: "pipe",
      });

      const started = await waitForCondition(() => {
        if (!existsSync(pidFile) || !existsSync(childPidFile)) return false;
        helperPid = Number(readFileSync(pidFile, "utf8").trim());
        childPid = Number(readFileSync(childPidFile, "utf8").trim());
        return Number.isInteger(helperPid) && helperPid > 0 && Number.isInteger(childPid) && childPid > 0;
      }, 5000);
      expect(started).toBe(true);

      child.kill("SIGINT");
      const exitedInTime = await Promise.race([
        child.exited.then(() => true),
        Bun.sleep(10000).then(() => false),
      ]);
      if (!exitedInTime) {
        child.kill("SIGKILL");
        throw new Error("SIGINT did not end fx ask while waiting for command auth helper");
      }

      const allGone = await waitForCondition(() => !processRuns(helperPid!) && !processRuns(childPid!), 3000);
      expect(allGone).toBe(true);
    } finally {
      for (const pid of [helperPid, childPid]) {
        if (pid !== null) {
          try { process.kill(pid, "SIGKILL"); } catch {}
        }
      }
      f.close();
    }
  }, 25000);

  test("14. SIGHUP while waiting for helper ends fx by SIGHUP and ends what the helper started", async () => {
    const f = fixture();
    const pids = helperPidFiles(f.home);
    try {
      connection(f).auth = { type: "command", command: [installChildStartingHelper(f.home, pids)] };
      f.save();
      const env = Object.fromEntries(Object.entries(fxChildEnv({ ...f.env, FX_SOUND: "0" })).filter((entry): entry is [string, string] => entry[1] !== undefined));
      const child = bunSpawnFx(["ask", "--no-save", "hello"], { cwd: f.workspace, env, stdin: "ignore", stdout: "pipe", stderr: "pipe" });

      expect(await waitForHelperPids(pids, 5000)).toBe(true);
      // `fx ask` closes on SIGHUP: the closer stops the helper's group, and
      // only the closer ends fx, by the signal.
      child.kill("SIGHUP");
      const exitedInTime = await Promise.race([child.exited.then(() => true), Bun.sleep(10000).then(() => false)]);
      if (!exitedInTime) {
        child.kill("SIGKILL");
        throw new Error("SIGHUP did not end fx ask while waiting for command auth helper");
      }
      expect(child.signalCode).toBe("SIGHUP");
      expect(await waitForCondition(() => !processRuns(pids.helper!) && !processRuns(pids.child!), 3000)).toBe(true);
    } finally {
      killHelperPids(pids);
      f.close();
    }
  }, 25000);

  for (const ending of ["SIGTERM", "SIGHUP", "terminal close"] as const) {
    test.skipIf(!tmuxAvailable())(`15. TUI ${ending} while a helper runs ends what the helper started`, async () => {
      const f = fixture();
      const pids = helperPidFiles(f.home);
      let session: TmuxSession | null = null;
      try {
        // `fetch_models` runs the helper after the first frame, with no prompt.
        Object.assign(connection(f), { fetch_models: true, auth: { type: "command", command: [installChildStartingHelper(f.home, pids)] } });
        f.save();
        session = await TmuxSession.create({ cwd: f.workspace, env: { ...f.env, FX_SOUND: "0" }, isolated: true });
        await session.waitForComposer(15000);
        expect(await waitForHelperPids(pids, 10000)).toBe(true);

        if (ending === "terminal close") {
          session.killPane();
        } else {
          process.kill(session.processPid(), ending);
          expect(await session.waitForSessionEnd(10000)).toBe(true);
          expect(session.recordedExitStatus()).toBe(ending === "SIGTERM" ? 143 : 129);
        }
        expect(await waitForCondition(() => !processRuns(pids.helper!) && !processRuns(pids.child!), 5000)).toBe(true);
      } finally {
        if (session) await session.kill();
        killHelperPids(pids);
        f.close();
      }
    }, 40000);
  }

  const OWN_CREDS = ["AI_GATEWAY_API_KEY", "GEMINI_API_KEY"] as const;
  const OWN_SET = new Set<string>(OWN_CREDS);
  const OWN_SENTINELS = [
    "fxsentinel-gw-alpha01-unique-pad-0001",
    "fxsentinel-gem-gamma3-unique-pad-0003",
  ] as const;
  const OIDC_VAR = "VERCEL_OIDC_TOKEN";
  const OIDC_SENTINEL = "fxsentinel-oidc-beta2-unique-pad-0002";
  const BRIDGE_VARS = ["FX_SOCKET", "FX_MCP_CALL_SOCKET", "FX_TOKEN", "FX_MCP_CALL_TOKEN"] as const;
  const BRIDGE_SET = new Set<string>(BRIDGE_VARS);
  const BRIDGE_VALS = [
    "/tmp/fx-outer-bridge-sock", "/tmp/fx-outer-bridge-sock", "fxsentinel-bridge-tok", "fxsentinel-bridge-tok",
  ] as const;
  const NEAR_MISSES = [
    "ai_gateway_api_key", "Ai_Gateway_Api_Key", "AI_GATEWAY_API_KEY_EXTRA", "MY_AI_GATEWAY_API_KEY",
    "gemini_api_key", "GEMINI_API_KEY_EXTRA", "vercel_oidc_token", "VERCEL_OIDC_TOKEN_EXTRA",
  ] as const;
  const FUZZ_USERS = ["CMD_HELPER_TEST_FZ_U0", "CMD_HELPER_TEST_FZ_U1", "CMD_HELPER_TEST_FZ_U2"] as const;
  const CLEARED_ENV: Record<string, undefined> = Object.fromEntries(
    [...OWN_CREDS, OIDC_VAR, ...BRIDGE_VARS, ...NEAR_MISSES, ...FUZZ_USERS, "CMD_HELPER_TEST_KEEP", "CMD_HELPER_TEST_KEEP_EMPTY"]
      .map((k) => [k, undefined]),
  );
  const STDERR_SENTINEL = "fxsentinel-e2e-stderr";
  const UNSET = "__UNSET__";

  const modelsFixture = () =>
    fixture(undefined, { "/v1/models": () => Response.json({ object: "list", data: [{ id: "served-cmd-env-1" }] }) });

  const envProbeHelperBody = () => [
    'probe_file="$1"; seen_file="$2"; trace_file="$3"; nonce="$4"; mode="$5"; keys_file="$6"',
    "seen=$(grep -c 'event=env_prepared' \"$trace_file\" 2>/dev/null || true)",
    'printf \'%s\' "${seen:-0}" > "$seen_file"',
    'printf \'__NONCE__=%s\\n\' "$nonce" > "$probe_file"',
    'while IFS= read -r k; do [ -n "$k" ] || continue; eval "val=\\${$k-__UNSET__}"',
    '  printf \'%s=%s\\n\' "$k" "$val" >> "$probe_file"; done < "$keys_file"',
    `if [ "$mode" = "fail" ]; then printf '${STDERR_SENTINEL}' >&2; exit 3; fi`,
    'printf \'{"token":"tok-%s"}\\n\' "$nonce"',
  ].join("\n");

  const parseProbe = (text: string) => new Map(
    text.split("\n").map((l) => [l.slice(0, l.indexOf("=")), l.slice(l.indexOf("=") + 1)] as const)
      .filter(([k]) => k.length > 0),
  );

  type EnvCaseSpec = { nonce: string; cmd: "ask" | "models"; env: Record<string, string | undefined>; fail?: boolean };

  async function runEnvProbeCase(f: ReturnType<typeof fixture>, helper: string, spec: EnvCaseSpec): Promise<string[]> {
    const expects: Record<string, string> = Object.fromEntries([
      ...OWN_CREDS.map((k) => [k, UNSET]),
      [OIDC_VAR, UNSET],
    ]);
    const sentinels: string[] = [];
    let stripped = 0;
    for (const [k, v] of Object.entries(spec.env)) {
      if (OWN_SET.has(k) && v !== undefined) { stripped += 1; if (v.length > 0) sentinels.push(v); }
      else if (BRIDGE_SET.has(k)) expects[k] = UNSET;
      else if (!OWN_SET.has(k)) {
        expects[k] = v ?? UNSET;
        if (k === OIDC_VAR && v && v.length > 0) sentinels.push(v);
      }
    }
    const [probeFile, seenFile, keysFile, traceLog] = ["probe", "seen", "keys", "trace.log"].map((s) =>
      join(f.home, `${spec.nonce}-${s}`),
    );
    writeFileSync(keysFile!, `${[...Object.keys(expects), "PATH"].join("\n")}\n`);
    const conn = connection(f);
    const mode = spec.fail ? "fail" : "ok";
    conn.auth = { type: "command", command: [helper, probeFile!, seenFile!, traceLog!, spec.nonce, mode, keysFile!] };
    conn.fetch_models = spec.cmd === "models";
    f.save();

    const env = {
      ...f.env, ...CLEARED_ENV, FX_DISABLE_KEYCHAIN: "1",
      FX_TRACE_LOG: traceLog, FX_TRACE_SCOPES: "command_helper,command_auth", ...spec.env,
    };
    const reqBefore = f.requests.length;
    const args = spec.cmd === "ask" ? ["ask", "--json", "--no-save", "hello"] : ["models", "--json"];
    const res = await runFx(args, { cwd: f.workspace, env, timeoutMs: 20_000 });
    const probeText = existsSync(probeFile!) ? readFileSync(probeFile!, "utf8") : "";
    const probe = parseProbe(probeText);
    const seen = existsSync(seenFile!) ? Number.parseInt(readFileSync(seenFile!, "utf8").trim(), 10) : -1;
    const trace = existsSync(traceLog!) ? readFileSync(traceLog!, "utf8") : "";
    const output = res.stdout + res.stderr;
    const newReqs = f.requests.slice(reqBefore);
    const errs: string[] = [];

    if (spec.fail) {
      if (res.code === 0) errs.push("expected non-zero exit code");
      if (newReqs.length !== 0) errs.push(`expected 0 new requests, got ${newReqs.length}`);
      if (output.includes(STDERR_SENTINEL)) errs.push("stderr sentinel leaked to output");
      if (trace.includes(STDERR_SENTINEL)) errs.push("stderr sentinel leaked to trace");
    } else {
      if (res.code !== 0) errs.push(`exit=${res.code} stdout=${res.stdout.trim()} stderr=${res.stderr.trim()}`);
      const wantPath = spec.cmd === "ask" ? "/v1/chat/completions" : "/v1/models";
      if (newReqs.length !== 1) errs.push(`expected 1 new request, got ${newReqs.length}`);
      else if (newReqs[0]!.path !== wantPath) errs.push(`req path=${newReqs[0]!.path} want=${wantPath}`);
      else if (newReqs[0]!.authorization !== `Bearer tok-${spec.nonce}`) errs.push(`auth=${newReqs[0]!.authorization}`);
      if (spec.cmd === "models") {
        if (res.stderr.includes("could not get the model list")) errs.push("models fallback stderr shown");
        try {
          const ids: string[] = JSON.parse(res.stdout).ids;
          if (!Array.isArray(ids) || !ids.includes("served-cmd-env-1")) errs.push("missing served-cmd-env-1 in ids");
        } catch { errs.push(`invalid models JSON: ${res.stdout.trim()}`); }
      }
    }
    if (probe.get("__NONCE__") !== spec.nonce) errs.push(`nonce=${probe.get("__NONCE__")} want=${spec.nonce}`);
    if (seen !== 1) errs.push(`pre-spawn seen=${seen} want=1`);
    for (const [k, want] of Object.entries(expects)) {
      const got = probe.get(k) ?? "<MISSING>";
      if (got !== want) errs.push(`env ${k} got=${JSON.stringify(got)} want=${JSON.stringify(want)}`);
    }
    const gotPath = probe.get("PATH") ?? "";
    if (gotPath === UNSET || gotPath.length === 0) errs.push(`env PATH missing (got=${JSON.stringify(gotPath)})`);
    for (const s of sentinels) {
      if (output.includes(s) || trace.includes(s)) errs.push(`sentinel ${s} leaked`);
    }
    const prepCount = trace.split("event=env_prepared").length - 1;
    if (prepCount !== 1) errs.push(`env_prepared count=${prepCount} want=1`);
    const wantPrep = `event=env_prepared v=1 source=cloned outcome=ok stripped=${stripped}\n`;
    const prepIdx = trace.indexOf(wantPrep);
    const compIdx = trace.indexOf("event=run_completed v=1 outcome=ok\n");
    if (prepIdx === -1) errs.push(`trace missing ${JSON.stringify(wantPrep)}`);
    if (spec.fail) {
      if (compIdx !== -1) errs.push("unexpected run_completed on exit failure");
      const exitIdx = trace.indexOf(`helper exited status=3 stderr_bytes=${STDERR_SENTINEL.length}\n`);
      const rfIdx = trace.indexOf("run failed kind=exited\n");
      if (exitIdx === -1 || rfIdx === -1) errs.push("missing exit/run_failed trace lines");
      else if (prepIdx !== -1 && !(prepIdx < exitIdx && exitIdx < rfIdx)) errs.push("bad failure trace order");
    } else {
      const delivIdx = trace.indexOf("event=token_delivered");
      if (compIdx === -1 || delivIdx === -1) errs.push("missing run_completed/token_delivered trace line");
      else if (prepIdx !== -1 && !(prepIdx < compIdx && compIdx < delivIdx)) errs.push("bad trace order");
    }
    if (errs.length > 0) errs.push(`trace:\n${trace.trim() || "<empty>"}\nprobe:\n${probeText.trim() || "<empty>"}`);
    return errs;
  }

  test("16. command helper strips built-in API keys and keeps VERCEL_OIDC_TOKEN", async () => {
    const f = modelsFixture();
    try {
      const helper = installCommandHelper(f.home, "env-probe.sh", envProbeHelperBody());
      const allCreds = {
        ...Object.fromEntries(OWN_CREDS.map((k, i) => [k, OWN_SENTINELS[i]])),
        [OIDC_VAR]: OIDC_SENTINEL,
      };
      const allEnv = {
        ...allCreds, ...Object.fromEntries(BRIDGE_VARS.map((k, i) => [k, BRIDGE_VALS[i]])),
        ...Object.fromEntries(NEAR_MISSES.map((k) => [k, "near-keep"])),
        CMD_HELPER_TEST_KEEP: "keep-val", CMD_HELPER_TEST_KEEP_EMPTY: "",
      };
      const emptyCreds = {
        ...Object.fromEntries(OWN_CREDS.map((k) => [k, ""])),
        [OIDC_VAR]: "",
      };
      const cases: EnvCaseSpec[] = [
        { nonce: "all3", cmd: "ask", env: allEnv },
        { nonce: "empty3", cmd: "ask", env: { ...emptyCreds, CMD_HELPER_TEST_KEEP_EMPTY: "" } },
        { nonce: "none-models", cmd: "models", env: { CMD_HELPER_TEST_KEEP: "keep-val" } },
        { nonce: "all3-models", cmd: "models", env: { ...allCreds, CMD_HELPER_TEST_KEEP: "keep-val" } },
        { nonce: "oidc-only", cmd: "ask", env: { [OIDC_VAR]: OIDC_SENTINEL } },
        { nonce: "oidc-empty", cmd: "ask", env: { [OIDC_VAR]: "" } },
        { nonce: "fail-stderr", cmd: "ask", env: allCreds, fail: true },
      ];
      const failures: string[] = [];
      for (const c of cases) {
        const errs = await runEnvProbeCase(f, helper, c);
        if (errs.length > 0) failures.push(`[case=${c.nonce}]\n${errs.join("\n")}`);
      }
      if (failures.length > 0) throw new Error(failures.join("\n\n"));
    } finally { f.close(); }
  }, 30_000);

  test("17. command helper fuzz strips built-in API keys and keeps VERCEL_OIDC_TOKEN", async () => {
    const SEED = 0x20261229;
    let a = SEED >>> 0;
    const rng = () => {
      a = (a + 0x6d2b_79f5) >>> 0;
      let t = Math.imul(a ^ (a >>> 15), 1 | a);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) / 4_294_967_296;
    };
    const f = modelsFixture();
    try {
      const helper = installCommandHelper(f.home, "env-fuzz.sh", envProbeHelperBody());
      const failures: string[] = [];
      for (let i = 0; i < 12; i += 1) {
        const env: Record<string, string | undefined> = {};
        for (let j = 0; j < OWN_CREDS.length; j += 1) {
          if (i === 0 || (i > 2 && rng() >= 0.5)) continue;
          const empty = i === 1 ? false : i === 2 ? true : rng() < 0.25;
          env[OWN_CREDS[j]!] = empty ? "" : OWN_SENTINELS[j]!;
        }
        if (i === 1 || i === 2 || (i > 2 && rng() < 0.5)) {
          const empty = i === 1 ? false : i === 2 ? true : rng() < 0.25;
          env[OIDC_VAR] = empty ? "" : OIDC_SENTINEL;
        }
        for (const b of [0, 2]) {
          if (rng() < 0.5) { env[BRIDGE_VARS[b]!] = BRIDGE_VALS[b]; env[BRIDGE_VARS[b + 1]!] = BRIDGE_VALS[b + 1]; }
        }
        for (const k of NEAR_MISSES) if (rng() < 0.35) env[k] = "near-ok";
        const nUsers = 1 + Math.floor(rng() * FUZZ_USERS.length);
        for (let u = 0; u < FUZZ_USERS.length; u += 1) {
          env[FUZZ_USERS[u]!] = u < nUsers ? `val-${Math.floor(rng() * 0xffff).toString(16)}` : undefined;
        }
        const cmd = i === 0 ? "ask" : rng() < 0.5 ? "ask" : "models";
        const errs = await runEnvProbeCase(f, helper, { nonce: `fz${i}`, cmd, env });
        if (errs.length > 0) {
          failures.push(`[seed=0x${SEED.toString(16)} trial=${i} cmd=${cmd}]\n${errs.join("\n")}`);
          if (failures.length >= 2) break;
        }
      }
      if (failures.length > 0) throw new Error(failures.join("\n\n"));
    } finally { f.close(); }
  }, 60_000);
});

type HelperPids = { helperFile: string; childFile: string; helper: number | null; child: number | null };

function helperPidFiles(home: string): HelperPids {
  return { helperFile: join(home, "helper.pid"), childFile: join(home, "helper-child.pid"), helper: null, child: null };
}

/** A helper that starts a child in the background, which stays in the helper's process group, writes both pids, then waits. */
function installChildStartingHelper(home: string, pids: HelperPids): string {
  return installCommandHelper(home, "starts-child.sh", [
    "sleep 61 &",
    `echo $! > "${pids.childFile}.$$.part" && mv "${pids.childFile}.$$.part" "${pids.childFile}"`,
    `echo $$ > "${pids.helperFile}.$$.part" && mv "${pids.helperFile}.$$.part" "${pids.helperFile}"`,
    "exec sleep 60",
  ].join("\n"));
}

async function waitForHelperPids(pids: HelperPids, timeoutMs: number): Promise<boolean> {
  return waitForCondition(() => {
    if (!existsSync(pids.helperFile) || !existsSync(pids.childFile)) return false;
    pids.helper = Number(readFileSync(pids.helperFile, "utf8").trim());
    pids.child = Number(readFileSync(pids.childFile, "utf8").trim());
    return Number.isInteger(pids.helper) && pids.helper > 0 && Number.isInteger(pids.child) && pids.child > 0;
  }, timeoutMs);
}

/** Stops only the helper and the child that this test started, by pid. */
function killHelperPids(pids: HelperPids) {
  for (const pid of [pids.helper, pids.child]) {
    if (pid !== null) {
      // A process that is already gone is the expected case.
      try { process.kill(pid, "SIGKILL"); } catch {}
    }
  }
}

describe("outbound proxy", () => {
  const user = "fixture-user-7741";
  const password = "fixture-pw-7741";
  const noProxy = { HTTP_PROXY: undefined, http_proxy: undefined, HTTPS_PROXY: undefined, https_proxy: undefined, ALL_PROXY: undefined, all_proxy: undefined, NO_PROXY: undefined, no_proxy: undefined };

  // Records the first bytes of each connection, then closes it: the request
  // line a proxy would see.
  function recordingProxy() {
    const heads: string[] = [];
    const server = Bun.listen({
      hostname: "127.0.0.1",
      port: 0,
      socket: {
        open() {},
        data(socket, data) {
          heads.push(Buffer.from(data).toString("latin1"));
          socket.end();
        },
        close() {},
      },
    });
    return { port: server.port, url: `http://127.0.0.1:${server.port}`, heads, close: () => server.stop(true) };
  }

  const firstLine = (head: string) => head.split("\r\n")[0];

  // Records the first line of each connection, then refuses the tunnel with
  // 407, so a request that reaches the proxy fails at once instead of retrying.
  function refusingProxy() {
    const heads: string[] = [];
    const server = Bun.listen({
      hostname: "127.0.0.1",
      port: 0,
      socket: {
        data(socket, data) {
          heads.push(Buffer.from(data).toString("latin1").split("\r\n")[0]);
          socket.end("HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"fx\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        },
      },
    });
    return { port: server.port, url: `http://127.0.0.1:${server.port}`, heads, close: () => server.stop(true) };
  }

  async function ask(f: ReturnType<typeof fixture>, env: Record<string, string | undefined>) {
    return runFx(["ask", "--json", "--no-save", "hello"], { cwd: f.workspace, env: { ...f.env, ...noProxy, ...env }, timeoutMs: 30000 });
  }

  test("HTTPS_PROXY carries a non-loopback model connection through the proxy", async () => {
    const proxy = recordingProxy();
    const f = fixture(body => completion(body.model, "never reached"));
    try {
      f.settings.providers.local.base_url = "https://model.invalid/v1";
      f.save();
      const result = await ask(f, { HTTPS_PROXY: proxy.url });
      expect(result.code).not.toBe(0);
      expect(proxy.heads.map(firstLine)).toContain("CONNECT model.invalid:443 HTTP/1.1");
      expect(f.requests).toHaveLength(0);
    } finally { proxy.close(); f.close(); }
  }, 60000);

  test("NO_PROXY names the model host, so its connection never reaches the proxy", async () => {
    const proxy = recordingProxy();
    const f = fixture(body => completion(body.model, "never reached"));
    try {
      f.settings.providers.local.base_url = "https://model.invalid/v1";
      f.save();
      await ask(f, { HTTPS_PROXY: proxy.url, NO_PROXY: "model.invalid" });
      expect(proxy.heads).toEqual([]);
    } finally { proxy.close(); f.close(); }
  }, 60000);

  test("a loopback model connection goes direct even when a proxy is set", async () => {
    const proxy = recordingProxy();
    const f = fixture(body => completion(body.model, "direct reply"));
    try {
      const result = await ask(f, { HTTPS_PROXY: proxy.url, HTTP_PROXY: proxy.url });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(JSON.parse(result.stdout).output).toBe("direct reply");
      expect(f.requests).toHaveLength(1);
      expect(proxy.heads).toEqual([]);
    } finally { proxy.close(); f.close(); }
  }, 60000);

  // A loopback release server that redirects every request to `location`.
  function redirectingReleases(location: string) {
    const server = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      fetch: () => new Response("", { status: 302, headers: { location } }),
    });
    return { url: `http://127.0.0.1:${server.port}`, close: () => server.stop(true) };
  }

  async function upgrade(f: ReturnType<typeof fixture>, env: Record<string, string | undefined>) {
    return runFx(["upgrade", "--json"], { cwd: f.workspace, env: { ...f.env, ...noProxy, ...env }, timeoutMs: 30000 });
  }

  test("an upgrade redirect to another HTTPS host tunnels through HTTPS_PROXY", async () => {
    const proxy = recordingProxy();
    const releases = redirectingReleases("https://cdn.invalid/latest.txt");
    const f = fixture();
    try {
      // The release server is loopback, so the first hop goes direct; the
      // redirect's host is not, so its hop takes the proxy.
      await upgrade(f, { FX_TEST_UPGRADE_BASE_URL: releases.url, HTTPS_PROXY: proxy.url });
      expect(proxy.heads.map(firstLine)).toContain("CONNECT cdn.invalid:443 HTTP/1.1");
    } finally { releases.close(); proxy.close(); f.close(); }
  }, 60000);

  test("an upgrade redirect to a loopback host goes direct, never through HTTP_PROXY", async () => {
    const proxy = recordingProxy();
    const served: string[] = [];
    const target = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      fetch(request) {
        served.push(new URL(request.url).pathname);
        return new Response("not a version\n");
      },
    });
    const releases = redirectingReleases(`http://127.0.0.1:${target.port}/latest.txt`);
    const f = fixture();
    try {
      await upgrade(f, { FX_TEST_UPGRADE_BASE_URL: releases.url, HTTP_PROXY: `http://${user}:${password}@127.0.0.1:${proxy.port}` });
      expect(served).toContain("/latest.txt");
      expect(proxy.heads).toEqual([]);
    } finally { releases.close(); target.stop(true); proxy.close(); f.close(); }
  }, 60000);

  test("a proxy URL of exactly 2048 bytes is used, and one byte more is ignored", async () => {
    const proxy = refusingProxy();
    const f = fixture(body => completion(body.model, "never reached"));
    try {
      const base = `http://127.0.0.1:${proxy.port}/`;
      const at = base + "a".repeat(2048 - base.length);
      const over = base + "a".repeat(2049 - base.length);
      expect(at).toHaveLength(2048);
      expect(over).toHaveLength(2049);
      const tracePath = join(f.home, "trace.log");
      f.settings.providers.local.base_url = "https://model.invalid/v1";
      f.save();
      await ask(f, { HTTPS_PROXY: at, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "proxy" });
      expect(proxy.heads.map(firstLine)).toContain("CONNECT model.invalid:443 HTTP/1.1");
      // The one byte past the limit makes the whole value invalid: fx connects
      // directly and says why, without the URL.
      proxy.heads.length = 0;
      const result = await ask(f, { HTTPS_PROXY: over, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "proxy" });
      expect(proxy.heads).toEqual([]);
      expect(readFileSync(tracePath, "utf8")).toContain("variable=HTTPS_PROXY reason=invalid_url");
      expect(result.stderr).toContain("HTTPS_PROXY is not a valid proxy URL, so fx connects directly.");
    } finally { proxy.close(); f.close(); }
  }, 90000);

  test("a NO_PROXY value over 4096 bytes keeps only whole entries, so a cut entry never bypasses", async () => {
    const proxy = refusingProxy();
    const f = fixture(body => completion(body.model, "never reached"));
    try {
      // The cut falls inside `model.invalid.example`, which would read as
      // `model.invalid` and send the model's own host direct.
      const value = "a".repeat(4082) + ",model.invalid.example";
      expect(value.length > 4096).toBe(true);
      const tracePath = join(f.home, "trace.log");
      f.settings.providers.local.base_url = "https://model.invalid/v1";
      f.save();
      await ask(f, { HTTPS_PROXY: proxy.url, NO_PROXY: value, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "proxy" });
      expect(proxy.heads.map(firstLine)).toContain("CONNECT model.invalid:443 HTTP/1.1");
      expect(readFileSync(tracePath, "utf8")).toContain("variable=NO_PROXY kept_bytes=4082");
    } finally { proxy.close(); f.close(); }
  }, 90000);
  test("an upgrade redirect to a host in NO_PROXY goes direct, never through the proxy", async () => {
    const proxy = recordingProxy();
    const served: string[] = [];
    const target = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      fetch(request) {
        served.push(new URL(request.url).pathname);
        return new Response("not a version\n");
      },
    });
    const releases = redirectingReleases(`http://127.0.0.1:${target.port}/latest.txt`);
    const f = fixture();
    try {
      // Both hosts are named by NO_PROXY, so neither hop may reach the proxy.
      await upgrade(f, { FX_TEST_UPGRADE_BASE_URL: releases.url, HTTP_PROXY: proxy.url, NO_PROXY: "127.0.0.1" });
      expect(served).toEqual(["/latest.txt"]);
      expect(proxy.heads).toEqual([]);
    } finally { releases.close(); target.stop(true); proxy.close(); f.close(); }
  }, 60000);


  test("a proxy password reaches no stdout, stderr, or trace line", async () => {
    const proxy = recordingProxy();
    const f = fixture(body => completion(body.model, "never reached"));
    try {
      f.settings.providers.local.base_url = "https://model.invalid/v1";
      f.save();
      const tracePath = join(f.home, "trace.log");
      const proxyUrl = `http://${user}:${password}@127.0.0.1:${proxy.port}`;
      const result = await ask(f, { HTTPS_PROXY: proxyUrl, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "proxy,gateway" });
      expect(proxy.heads.length > 0).toBe(true);
      const trace = existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "";
      expect(result.stdout.includes(password) || result.stdout.includes(user)).toBe(false);
      expect(result.stderr.includes(password) || result.stderr.includes(user)).toBe(false);
      expect(trace.includes(password) || trace.includes(user)).toBe(false);
    } finally { proxy.close(); f.close(); }
  }, 60000);

  test("an unsupported proxy scheme is not used, and the trace names only the variable and scheme", async () => {
    const proxy = recordingProxy();
    const f = fixture(body => completion(body.model, "direct reply"));
    try {
      const tracePath = join(f.home, "trace.log");
      const socksUrl = `socks5://${user}:${password}@127.0.0.1:${proxy.port}`;
      const result = await ask(f, { HTTPS_PROXY: socksUrl, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "proxy" });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(JSON.parse(result.stdout).output).toBe("direct reply");
      expect(proxy.heads).toEqual([]);
      const trace = readFileSync(tracePath, "utf8");
      expect(trace).toContain("variable=HTTPS_PROXY reason=unsupported_scheme scheme=socks5");
      // The user sees it once, as a warning, not only in the trace.
      const warning = "fx ask: warning: HTTPS_PROXY names a socks5 proxy, which fx does not support, so fx connects directly.";
      expect(result.stderr.split(warning).length - 1).toBe(1);
      expect(trace.includes(password) || trace.includes(user) || result.stderr.includes(password)).toBe(false);
    } finally { proxy.close(); f.close(); }
  }, 60000);

  // A CONNECT proxy: it answers 407 unless the request carries `auth` (when
  // set), then 200, and pipes the tunnel to `target` or records what fx sends
  // into it. `extra` goes right after the 200 head, as if part of the tunnel.
  async function connectProxy(opts: { auth?: string; target?: number; extra?: string; onlyHead?: string }) {
    const seen = { heads: [] as string[], auth: [] as (string | null)[], tunnelBytes: [] as Buffer[] };
    const sockets = new Set<Socket>();
    const server = createServer(sock => {
      sockets.add(sock);
      sock.on("close", () => sockets.delete(sock));
      sock.on("error", () => {});
      let buf = Buffer.alloc(0);
      const onHead = (chunk: Buffer) => {
        buf = Buffer.concat([buf, chunk]);
        const end = buf.indexOf("\r\n\r\n");
        if (end < 0) return;
        sock.off("data", onHead);
        const head = buf.subarray(0, end + 4).toString("latin1");
        const rest = buf.subarray(end + 4);
        const headLine = head.split("\r\n")[0];
        seen.heads.push(headLine);
        if (!head.startsWith("CONNECT ") || (opts.onlyHead !== undefined && headLine !== opts.onlyHead)) {
          sock.end("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
          return;
        }
        const given = /\r\nproxy-authorization: *([^\r\n]*)/i.exec(head)?.[1] ?? null;
        seen.auth.push(given);
        if (opts.auth !== undefined && given !== opts.auth) {
          sock.end("HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"fx\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
          return;
        }
        const reply = "HTTP/1.1 200 Connection established\r\n\r\n" + (opts.extra ?? "");
        if (opts.target === undefined) {
          sock.write(reply);
          const record = (d: Buffer) => { seen.tunnelBytes.push(d); sock.destroy(); };
          if (rest.length > 0) record(rest); else sock.once("data", record);
          return;
        }
        // Buffer bytes arriving before upstream connects and emit 200 only once
        // connected, avoiding pause/resume races in Bun.
        const pending: Buffer[] = rest.length > 0 ? [rest] : [];
        const onPending = (d: Buffer) => { pending.push(d); };
        sock.on("data", onPending);
        const up = netConnect(opts.target, "127.0.0.1", () => {
          sock.off("data", onPending);
          if (sock.destroyed) { up.destroy(); return; }
          sock.write(reply);
          for (const d of pending) up.write(d);
          pending.length = 0;
          sock.pipe(up);
          up.pipe(sock);
        });
        up.on("error", () => sock.destroy());
        sock.on("close", () => up.destroy());
      };
      sock.on("data", onHead);
    });
    await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
    const port = (server.address() as AddressInfo).port;
    return {
      port,
      seen,
      close: () => { for (const s of sockets) s.destroy(); server.close(); },
    };
  }

  const basic = (u: string, p: string) => `Basic ${Buffer.from(`${u}:${p}`).toString("base64")}`;

  // A TLS model server for model.test, signed by a private CA that fx trusts
  // through SSL_CERT_FILE. model.test never resolves: only the proxy reaches it.
  function privateModelServer() {
    const dir = mkdtempSync(join(tmpdir(), "fx-proxy-ca-"));
    const pki = makePrivateCa(dir, "DNS:model.test");
    const served: string[] = [];
    const server = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      tls: { cert: pki.cert, key: pki.key },
      async fetch(request) {
        const body = await request.json();
        served.push(new URL(request.url).pathname);
        return completion(body.model, "reply through the proxy");
      },
    });
    return { port: server.port, caPath: pki.caPath, served, close: () => { server.stop(true); rmSync(dir, { recursive: true, force: true }); } };
  }

  function expectNoCredentials(texts: string[]) {
    for (const text of texts) {
      expect(text.includes(password)).toBe(false);
      expect(text.includes(user)).toBe(false);
      expect(text.includes(Buffer.from(`${user}:${password}`).toString("base64"))).toBe(false);
    }
  }

  test("HTTPS through a proxy that needs a password returns the model's reply over TLS", async () => {
    const model = privateModelServer();
    const proxy = await connectProxy({ auth: basic(user, password), target: model.port });
    const f = fixture();
    try {
      f.settings.providers.local.base_url = "https://model.test/v1";
      f.save();
      const tracePath = join(f.home, "trace.log");
      const result = await ask(f, {
        HTTPS_PROXY: `http://${user}:${password}@127.0.0.1:${proxy.port}`,
        SSL_CERT_FILE: model.caPath,
        FX_TRACE_LOG: tracePath,
        FX_TRACE_SCOPES: "proxy,gateway",
      });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(JSON.parse(result.stdout).output).toBe("reply through the proxy");
      expect(model.served).toEqual(["/v1/chat/completions"]);
      expect(proxy.seen.heads.length > 0).toBe(true);
      for (const head of proxy.seen.heads) expect(head).toBe("CONNECT model.test:443 HTTP/1.1");
      for (const auth of proxy.seen.auth) expect(auth).toBe(basic(user, password));
      const trace = readFileSync(tracePath, "utf8");
      expect(trace).toContain("event=tunnel result=ok status=200 proxy=127.0.0.1:");
      expectNoCredentials([result.stdout, result.stderr, trace]);
    } finally { proxy.close(); model.close(); f.close(); }
  }, 90000);

  test("a wrong proxy password fails at once with a clear error and sends nothing in plain text", async () => {
    const proxy = await connectProxy({ auth: basic(user, "the-right-one") });
    const f = fixture();
    try {
      f.settings.providers.local.base_url = "https://model.test/v1";
      f.save();
      const tracePath = join(f.home, "trace.log");
      const started = Date.now();
      const result = await ask(f, {
        HTTPS_PROXY: `http://${user}:${password}@127.0.0.1:${proxy.port}`,
        FX_TRACE_LOG: tracePath,
        FX_TRACE_SCOPES: "proxy,gateway",
      });
      expect(result.code).not.toBe(0);
      expect(JSON.parse(result.stdout).error).toBe("ProxyAuthenticationRequired");
      // Not retried: one CONNECT, and no wait for the retry schedule.
      expect(proxy.seen.heads).toEqual(["CONNECT model.test:443 HTTP/1.1"]);
      expect(Date.now() - started < 20000).toBe(true);
      // The text output says what to fix.
      const text = await runFx(["ask", "--no-save", "hello"], {
        cwd: f.workspace,
        env: { ...f.env, ...noProxy, HTTPS_PROXY: `http://${user}:${password}@127.0.0.1:${proxy.port}` },
        timeoutMs: 30000,
      });
      expect(text.code).not.toBe(0);
      expect(text.stdout + text.stderr).toContain("the proxy rejected its credentials (407); check the user and password in HTTPS_PROXY");
      const trace = readFileSync(tracePath, "utf8");
      expect(trace).toContain("event=tunnel result=auth_required status=407");
      expectNoCredentials([result.stdout, result.stderr, text.stdout, text.stderr, trace]);
    } finally { proxy.close(); f.close(); }
  }, 60000);

  test("a proxy without a password carries TLS in its tunnel, never the plain request", async () => {
    const proxy = await connectProxy({});
    const f = fixture();
    try {
      f.settings.providers.local.base_url = "https://model.test/v1";
      f.save();
      await ask(f, { HTTPS_PROXY: `http://127.0.0.1:${proxy.port}` });
      expect(proxy.seen.auth[0]).toBeNull();
      expect(proxy.seen.tunnelBytes.length > 0).toBe(true);
      for (const bytes of proxy.seen.tunnelBytes) {
        // A TLS handshake record, not "POST /v1/chat/completions".
        expect(bytes[0]).toBe(0x16);
        expect(bytes.toString("latin1").includes("POST")).toBe(false);
      }
      for (const head of proxy.seen.heads) expect(head.startsWith("CONNECT ")).toBe(true);
    } finally { proxy.close(); f.close(); }
  }, 60000);

  test("bytes after the proxy's CONNECT reply reach TLS and are never skipped", async () => {
    // The same setup as the password test passes. With 3 stray bytes after the
    // 200 head, TLS must see them and fail; a reader that read past the head
    // would drop them and reach the model.
    const model = privateModelServer();
    const proxy = await connectProxy({ target: model.port, extra: "XYZ" });
    const f = fixture();
    try {
      f.settings.providers.local.base_url = "https://model.test/v1";
      f.save();
      const result = await runFx(["ask", "--json", "--no-save", "hello"], {
        cwd: f.workspace,
        env: { ...f.env, ...noProxy, HTTPS_PROXY: `http://127.0.0.1:${proxy.port}`, SSL_CERT_FILE: model.caPath },
        timeoutMs: 15000,
      });
      expect(result.code).not.toBe(0);
      expect(model.served).toEqual([]);
      expect(proxy.seen.heads.length > 0).toBe(true);
    } finally { proxy.close(); model.close(); f.close(); }
  }, 60000);

  describe("upgrade HTTPS redirect policy", () => {
    const refusedMessage = "update redirect must stay on the same HTTPS host and port";
    const allowedHead = "CONNECT releases.fx.sh:443 HTTP/1.1";

    async function startHarness(handler: (pathname: string, trap: { httpPort: number; tlsPort: number }) => Response) {
      const dir = mkdtempSync(join(tmpdir(), "fx-upgrade-redirect-"));
      const pki = makePrivateCa(dir, "DNS:releases.fx.sh,DNS:other.invalid,DNS:localhost,IP:127.0.0.1");
      const served: string[] = [];
      const trapHttpHits: string[] = [];
      const trapTlsHits: string[] = [];
      const trapHttp = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch(req) {
          trapHttpHits.push(new URL(req.url).pathname);
          return new Response("99.9.9\n");
        },
      });
      const trapTls = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        tls: { cert: pki.cert, key: pki.key },
        fetch(req) {
          trapTlsHits.push(new URL(req.url).pathname);
          return new Response("99.9.9\n");
        },
      });
      const trap = { httpPort: trapHttp.port!, tlsPort: trapTls.port! };
      const releases = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        tls: { cert: pki.cert, key: pki.key },
        fetch(req) {
          const pathname = new URL(req.url).pathname;
          served.push(pathname);
          return handler(pathname, trap);
        },
      });
      const proxy = await connectProxy({ target: releases.port!, onlyHead: allowedHead });
      const proxyUrl = `http://127.0.0.1:${proxy.port}`;
      return {
        served,
        trapHttpHits,
        trapTlsHits,
        proxy,
        caPath: pki.caPath,
        proxyUrl,
        trap,
        reset() {
          served.length = 0;
          trapHttpHits.length = 0;
          trapTlsHits.length = 0;
          proxy.seen.heads.length = 0;
        },
        close() {
          proxy.close();
          releases.stop(true);
          trapTls.stop(true);
          trapHttp.stop(true);
          rmSync(dir, { recursive: true, force: true });
        },
      };
    }

    function redirect(location: string) {
      return new Response("", { status: 302, headers: { location } });
    }

    function expectOnlyReleaseOrigin(h: Awaited<ReturnType<typeof startHarness>>, tracePath: string) {
      expect(h.trapHttpHits, `unexpected plain HTTP hit (trace: ${tracePath})`).toEqual([]);
      expect(h.trapTlsHits, `unexpected loopback TLS hit (trace: ${tracePath})`).toEqual([]);
      expect(h.proxy.seen.heads.length, `expected initial CONNECT (trace: ${tracePath})`).toBeGreaterThan(0);
      for (const head of h.proxy.seen.heads) {
        expect(head, `unexpected proxy request (trace: ${tracePath})`).toBe(allowedHead);
      }
    }

    test.each([
      ["https to http (same host)", () => "http://releases.fx.sh/v2/latest.txt"],
      ["https to http (explicit 443)", () => "http://releases.fx.sh:443/v2/latest.txt"],
      ["https to http (loopback)", (t: { httpPort: number; tlsPort: number }) => `http://127.0.0.1:${t.httpPort}/v2/latest.txt`],
      ["another host", () => "https://other.invalid/v2/latest.txt"],
      ["another host (scheme-relative)", () => "//other.invalid/v2/latest.txt"],
      ["another port", () => "https://releases.fx.sh:8443/v2/latest.txt"],
      ["localhost", (t: { httpPort: number; tlsPort: number }) => `https://localhost:${t.tlsPort}/v2/latest.txt`],
      ["localhost IPv4", (t: { httpPort: number; tlsPort: number }) => `https://127.0.0.1:${t.tlsPort}/v2/latest.txt`],
      ["localhost default port", () => "https://localhost/v2/latest.txt"],
    ])("refuses HTTPS upgrade redirect: %s", async (_label, makeLocation) => {
      const h = await startHarness((_path, trap) => redirect(makeLocation(trap)));
      const f = fixture();
      const tracePath = join(f.home, "trace.log");
      try {
        const result = await runFx(["upgrade", "--channel", "stable", "--json"], {
          cwd: f.workspace,
          env: { ...f.env, ...noProxy, HTTPS_PROXY: h.proxyUrl, HTTP_PROXY: h.proxyUrl, SSL_CERT_FILE: h.caPath, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "proxy,upgrade" },
          timeoutMs: 30000,
        });
        expect(result.timedOut, `trace: ${tracePath}`).toBe(false);
        expect(result.signal, `trace: ${tracePath}`).toBeNull();
        expect(result.code, `stdout=${result.stdout} stderr=${result.stderr} trace=${tracePath}`).toBe(1);
        expectOnlyReleaseOrigin(h, tracePath);
        expect(JSON.parse(result.stdout).error, `trace: ${tracePath}`).toBe(refusedMessage);
      } finally { h.close(); f.close(); }
    }, 60000);

    test("allows relative, same-host, explicit :443, and same-origin chains", async () => {
      const routes: Record<string, Response> = {
        "/latest.txt": redirect("/hop1"),
        "/hop1": redirect("https://releases.fx.sh/hop2"),
        "/hop2": redirect("https://releases.fx.sh:443/final"),
        "/final": new Response("not a version\n"),
      };
      const h = await startHarness(path => routes[path] ?? new Response("missing", { status: 404 }));
      const f = fixture();
      const tracePath = join(f.home, "trace.log");
      try {
        const result = await runFx(["upgrade", "--channel", "stable", "--json"], {
          cwd: f.workspace,
          env: { ...f.env, ...noProxy, HTTPS_PROXY: h.proxyUrl, HTTP_PROXY: h.proxyUrl, SSL_CERT_FILE: h.caPath, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "proxy,upgrade" },
          timeoutMs: 30000,
        });
        expect(result.timedOut).toBe(false);
        expect(result.signal).toBeNull();
        expect(h.served, `trace: ${tracePath}`).toEqual(["/latest.txt", "/hop1", "/hop2", "/final"]);
        expect(JSON.parse(result.stdout).error).toBe("failed to fetch latest version from CDN");
        expectOnlyReleaseOrigin(h, tracePath);
      } finally { h.close(); f.close(); }
    }, 60000);

    test("refuses a redirect chain whose later hop leaves the HTTPS origin", async () => {
      const h = await startHarness(path => {
        if (path === "/latest.txt") return redirect("/hop1");
        if (path === "/hop1") return redirect("https://other.invalid/final");
        return new Response("unexpected", { status: 500 });
      });
      const f = fixture();
      const tracePath = join(f.home, "trace.log");
      try {
        const result = await runFx(["upgrade", "--channel", "stable", "--json"], {
          cwd: f.workspace,
          env: { ...f.env, ...noProxy, HTTPS_PROXY: h.proxyUrl, HTTP_PROXY: h.proxyUrl, SSL_CERT_FILE: h.caPath, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "proxy,upgrade" },
          timeoutMs: 30000,
        });
        expect(result.code).toBe(1);
        expect(result.signal).toBeNull();
        expect(h.served).toEqual(["/latest.txt", "/hop1"]);
        expect(JSON.parse(result.stdout).error).toBe(refusedMessage);
        expectOnlyReleaseOrigin(h, tracePath);
      } finally { h.close(); f.close(); }
    }, 60000);

    test("refuses cross-origin redirects on archive, checksum, text output, and __upgrade-check", async () => {
      let mode: "archive" | "checksum" | "sig" | "check" = "archive";
      const signed = signUpgradeManifest("stable", "v99.0.0", "99.0.0", 0, {});
      const h = await startHarness((path, trap) => {
        if (mode === "check") return redirect(`http://127.0.0.1:${trap.httpPort}/latest.txt`);
        if (path === "/latest.txt") return new Response("v99.0.0\n");
        if (path.endsWith(".tar.gz")) {
          return mode === "archive" ? redirect("https://other.invalid/fx.tar.gz") : new Response("not-a-tar");
        }
        if (path === "/v99.0.0/SHA256SUMS") return mode === "checksum" ? redirect(`http://127.0.0.1:${trap.httpPort}/SHA256SUMS`) : new Response(signed.sums);
        if (path === "/v99.0.0/SHA256SUMS.sig") return mode === "sig" ? redirect(`http://127.0.0.1:${trap.httpPort}/SHA256SUMS.sig`) : new Response(signed.sig);
        return new Response("missing", { status: 404 });
      });
      const f = fixture();
      const tracePath = join(f.home, "trace.log");
      const env = { ...f.env, ...noProxy, HTTPS_PROXY: h.proxyUrl, HTTP_PROXY: h.proxyUrl, SSL_CERT_FILE: h.caPath, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "proxy,upgrade" };
      try {
        const archiveRes = await runFx(["upgrade", "--channel", "stable", "--json"], { cwd: f.workspace, env, timeoutMs: 30000 });
        expect(archiveRes.code).toBe(1);
        expect(archiveRes.signal).toBeNull();
        expect(JSON.parse(archiveRes.stdout).error).toBe(refusedMessage);
        expectOnlyReleaseOrigin(h, tracePath);

        h.reset();
        mode = "checksum";
        const textRes = await runFx(["upgrade", "--channel", "stable"], { cwd: f.workspace, env, timeoutMs: 30000 });
        expect(textRes.code).toBe(1);
        expect(textRes.signal).toBeNull();
        expect(textRes.stdout).toContain(`error: ${refusedMessage}`);
        expectOnlyReleaseOrigin(h, tracePath);

        h.reset();
        mode = "sig";
        const sigRes = await runFx(["upgrade", "--channel", "stable", "--json"], { cwd: f.workspace, env, timeoutMs: 30000 });
        expect(sigRes.code).toBe(1);
        expect(sigRes.signal).toBeNull();
        expect(JSON.parse(sigRes.stdout).error).toBe(refusedMessage);
        expectOnlyReleaseOrigin(h, tracePath);

        h.reset();
        mode = "check";
        const checkRes = await runFx(["__upgrade-check", "stable"], { cwd: f.workspace, env, timeoutMs: 30000 });
        expect(checkRes.code).toBe(1);
        expect(checkRes.signal).toBeNull();
        expectOnlyReleaseOrigin(h, tracePath);
      } finally { h.close(); f.close(); }
    }, 60000);

    test("fixed-seed outside fuzz: real fx never leaves the HTTPS origin across random redirect chains", async () => {
      let state = 0x5eed0443;
      const nextU32 = () => {
        state = (state + 0x6d2b79f5) >>> 0;
        let t = Math.imul(state ^ (state >>> 15), 1 | state);
        t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
        return (t ^ (t >>> 14)) >>> 0;
      };
      const pick = <T>(items: readonly T[]): T => items[nextU32() % items.length];

      let currentHops: string[] = [];
      const h = await startHarness(() => {
        const idx = h.served.length - 1;
        if (idx < currentHops.length) return redirect(currentHops[idx]);
        return new Response("not a version\n");
      });
      const f = fixture();
      const tracePath = join(f.home, "trace.log");
      const env = { ...f.env, ...noProxy, HTTPS_PROXY: h.proxyUrl, HTTP_PROXY: h.proxyUrl, SSL_CERT_FILE: h.caPath, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "proxy,upgrade" };
      const good = [
        "/step/next",
        "sub/next",
        "https://releases.fx.sh/step/next",
        "https://releases.fx.sh:443/step/next",
        "//releases.fx.sh/step/next",
      ];
      const bad = [
        "http://releases.fx.sh/step/bad",
        "http://releases.fx.sh:443/step/bad",
        `http://127.0.0.1:${h.trap.httpPort}/step/bad`,
        "https://other.invalid/step/bad",
        "//other.invalid/step/bad",
        "https://releases.fx.sh:8443/step/bad",
        `https://localhost:${h.trap.tlsPort}/step/bad`,
        `https://127.0.0.1:${h.trap.tlsPort}/step/bad`,
        "https://user:pass@releases.fx.sh/step/bad",
        "https://releases.fx.sh@other.invalid/step/bad",
        "ftp://releases.fx.sh/step/bad",
        "https://[::1]/step/bad",
      ];
      try {
        // Seeded 24 chains covering 1-3 hops, both allowed and rejected.
        for (let i = 0; i < 24; i++) {
          const len = 1 + (nextU32() % 3);
          const injectBad = i % 3 !== 0;
          const badAt = injectBad ? nextU32() % len : -1;
          currentHops = [];
          for (let hop = 0; hop < len; hop++) {
            currentHops.push(hop === badAt ? pick(bad) : pick(good));
          }
          h.reset();
          const res = await runFx(["upgrade", "--channel", "stable", "--json"], { cwd: f.workspace, env, timeoutMs: 30000 });
          expect(res.timedOut, `case ${i} hops=${JSON.stringify(currentHops)}`).toBe(false);
          expect(res.signal, `case ${i} hops=${JSON.stringify(currentHops)}`).toBeNull();
          expect(res.code, `case ${i} hops=${JSON.stringify(currentHops)} stdout=${res.stdout}`).toBe(1);
          const err = JSON.parse(res.stdout).error;
          if (injectBad) {
            expect(err, `case ${i} hops=${JSON.stringify(currentHops)}`).toBe(refusedMessage);
            expect(h.served.length, `case ${i} hops=${JSON.stringify(currentHops)}`).toBe(badAt + 1);
          } else {
            expect(err, `case ${i} hops=${JSON.stringify(currentHops)}`).toBe("failed to fetch latest version from CDN");
            expect(h.served.length, `case ${i} hops=${JSON.stringify(currentHops)}`).toBe(len + 1);
          }
          expectOnlyReleaseOrigin(h, tracePath);
        }
      } finally { h.close(); f.close(); }
    }, 120000);
  });
});

// A custom connection's reply can name a model other than the one requested.
// fx notices it once per session, and JSON and the saved session name the
// model that answered.
const servedNotice = (requested: string, served: string) => `requested model "${requested}", but the server answered with "${served}"`;

describe("served model on openai-chat-completions", () => {
  test("the notice shows once per session, and the JSON and the saved session name the model that answered", async () => {
    const f = fixture(body => completion("served-model-AAA", `asked=${body.model}`));
    try {
      const first = await runFx(["ask", "--json", "say hello"], { cwd: f.workspace, env: f.env });
      if (first.code !== 0) throw new Error(first.stdout + first.stderr);
      const json = JSON.parse(first.stdout);
      expect(json.model).toBe("local-model");
      expect(json.served_model).toBe("served-model-AAA");
      expect(occurrences(first.stderr, servedNotice("local-model", "served-model-AAA"))).toBe(1);
      expect(savedText(f.home, json.session_id)).toContain("\"served_model\":\"served-model-AAA\"");

      const second = await runFx(["ask", "--json", "--resume", json.session_id, "say again"], { cwd: f.workspace, env: f.env });
      if (second.code !== 0) throw new Error(second.stdout + second.stderr);
      expect(JSON.parse(second.stdout).served_model).toBe("served-model-AAA");
      expect(second.stderr).not.toContain("but the server answered with");
    } finally { f.close(); }
  }, 30000);

  test.each([
    ["the requested model", (model: string) => model],
    ["the requested model in other case", (model: string) => model.toUpperCase()],
    ["a dated snapshot of the requested model", (model: string) => `${model}-2024-08-06`],
  ])("a reply naming %s shows no notice and no served model", async (_label, answer) => {
    const f = fixture(body => completion(answer(body.model), "local reply"));
    try {
      const result = await runFx(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: f.env });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(JSON.parse(result.stdout).served_model).toBeUndefined();
      expect(result.stderr).not.toContain("but the server answered with");
    } finally { f.close(); }
  });

  test("a reply that names no model shows no notice and no served model", async () => {
    const f = fixture(() => new Response(
      `data: ${JSON.stringify({ id: "chat-none", choices: [{ index: 0, delta: { role: "assistant", content: "local reply" }, finish_reason: null }] })}\n\n` +
        `data: ${JSON.stringify({ id: "chat-none", choices: [{ index: 0, delta: {}, finish_reason: "stop" }] })}\n\ndata: [DONE]\n\n`,
      { headers: { "content-type": "text/event-stream" } },
    ));
    try {
      const result = await runFx(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: f.env });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(JSON.parse(result.stdout).served_model).toBeUndefined();
      expect(result.stderr).not.toContain("but the server answered with");
    } finally { f.close(); }
  });

  test("a served model name is bounded and shown terminal-safe", async () => {
    const f = fixture(() => completion("evil\u001b[2Jname", "local reply"));
    try {
      const result = await runFx(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: f.env });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      const json = JSON.parse(result.stdout);
      expect(json.served_model).toContain("evil");
      expect(json.served_model).not.toContain("\u001b");
      expect(result.stderr).toContain("but the server answered with");
      expect(result.stderr).not.toContain("\u001b");
    } finally { f.close(); }
  });

  test("a reply naming another model of the same family is noticed", async () => {
    const f = fixture(body => completion(`${body.model}-mini`, "local reply"));
    try {
      const result = await runFx(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: f.env });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(JSON.parse(result.stdout).served_model).toBe("local-model-mini");
      expect(occurrences(result.stderr, servedNotice("local-model", "local-model-mini"))).toBe(1);
    } finally { f.close(); }
  });

  // A saved served model is cut to 256 bytes, but a model ID may be longer.
  test("a reply that echoes a requested model ID longer than 256 bytes shows no notice and no served model", async () => {
    const longModel = `local-${"m".repeat(294)}`;
    const f = fixture(body => completion(body.model, "local reply"));
    try {
      f.settings.models.local = longModel;
      (f.settings.providers.local.model_metadata as Record<string, unknown>)[longModel] = { context_window: 262144, max_output_tokens: 8192, supports_tool_use: true };
      f.save();
      const result = await runFx(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: f.env });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(longModel).toHaveLength(300);
      expect(f.requests[0].body.model).toBe(longModel);
      const json = JSON.parse(result.stdout);
      expect(json.model).toBe(longModel);
      expect(json.served_model).toBeUndefined();
      expect(result.stderr).not.toContain("but the server answered with");
    } finally { f.close(); }
  });

  // A saved run writes its call record with the model ID, up to the 1024-byte model ID bound.
  test.each([300, 1024])("a saved run with a %d-byte model ID saves its session and resumes it", async length => {
    const longModel = `local-${"m".repeat(length - "local-".length)}`;
    const f = fixture(body => completion(body.model, "local reply"));
    try {
      f.settings.models.local = longModel;
      (f.settings.providers.local.model_metadata as Record<string, unknown>)[longModel] = { context_window: 262144, max_output_tokens: 8192, supports_tool_use: true };
      f.save();
      const first = await runFx(["ask", "--json", "say hello"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (first.code !== 0) throw new Error(first.stdout + first.stderr);
      expect(longModel).toHaveLength(length);
      const session = JSON.parse(first.stdout).session_id;
      expect(session.length).toBeGreaterThan(0);
      const second = await runFx(["ask", "--json", "--resume", session, "continue"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (second.code !== 0) throw new Error(second.stdout + second.stderr);
      expect(f.requests).toHaveLength(2);
      expect(f.requests[1].body.model).toBe(longModel);
    } finally { f.close(); }
  }, 60000);

  // A reply with reasoning saves its replay with the model ID, under the same bound.
  test.each([300, 1024])("a saved run with a %d-byte model ID whose reply carries reasoning saves its session and resumes it", async length => {
    const longModel = `local-${"m".repeat(length - "local-".length)}`;
    const f = fixture(body => withReasoning(completion(body.model, "local reply"), { reasoning_content: "Thinking about the greeting." }));
    try {
      f.settings.models.local = longModel;
      (f.settings.providers.local.model_metadata as Record<string, unknown>)[longModel] = { context_window: 262144, max_output_tokens: 8192, supports_tool_use: true };
      f.save();
      const first = await runFx(["ask", "--json", "say hello"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (first.code !== 0) throw new Error(first.stdout + first.stderr);
      expect(longModel).toHaveLength(length);
      const session = JSON.parse(first.stdout).session_id;
      expect(session.length).toBeGreaterThan(0);
      const second = await runFx(["ask", "--json", "--resume", session, "continue"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (second.code !== 0) throw new Error(second.stdout + second.stderr);
      expect(f.requests).toHaveLength(2);
      expect(f.requests[1].body.model).toBe(longModel);
      expect(f.requests[1].body.messages.at(-2)?.reasoning_content).toBe("Thinking about the greeting.");
    } finally { f.close(); }
  }, 60000);

  // The JSON names the model of the run's last model call only.
  test.each([
    ["a matching last call clears an earlier mismatch", "served-model-AAA", undefined],
    ["a mismatched last call is reported after a matching one", undefined, "served-model-AAA"],
  ])("served_model follows the last model call of a run: %s", async (_label, firstAnswer, lastAnswer) => {
    let calls = 0;
    const f = fixture(body => {
      calls++;
      const answer = calls === 1 ? firstAnswer ?? body.model : lastAnswer ?? body.model;
      return calls === 1
        ? toolCompletion(answer, "read_file", { path: "note.txt" })
        : completion(answer, "read complete");
    });
    try {
      writeFileSync(join(f.workspace, "note.txt"), "fixture contents");
      const result = await runFx(["ask", "--json", "--no-save", "Read note.txt"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      expect(f.requests).toHaveLength(2);
      expect(JSON.parse(result.stdout).served_model).toBe(lastAnswer);
      expect(occurrences(result.stderr, servedNotice("local-model", "served-model-AAA"))).toBe(1);
    } finally { f.close(); }
  }, 30000);
});

describe.each(OTHER_PROTOCOLS)("served model on $protocol", ({ protocol, fake }) => {
  test("a reply naming another model is noticed once and reported in the JSON", async () => {
    const f = fixture(undefined, { [fake.path]: () => fake.completion("served-model-CCC", "local reply") });
    for (const name of ["local", "remote"] as const) connection(f, name).protocol = protocol;
    f.save();
    try {
      const result = await runFx(["ask", "--json", "--no-save", "say hello"], { cwd: f.workspace, env: f.env });
      if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      const json = JSON.parse(result.stdout);
      expect(json.model).toBe("local-model");
      expect(json.served_model).toBe("served-model-CCC");
      expect(occurrences(result.stderr, servedNotice("local-model", "served-model-CCC"))).toBe(1);
    } finally { f.close(); }
  });
});

describe("a custom connection as a run's choice", () => {
  test("fx ask does not keep a --provider that has no model outside FX_MODEL, says so, and the session goes on with its own", async () => {
    const f = fixture();
    try {
      // `remote` has no saved model, so this run's model comes from FX_MODEL alone.
      delete (f.settings.models as Record<string, string>).remote;
      f.save();
      const ask = (args: string[], extraEnv: Record<string, string> = {}) =>
        runFx(["ask", "--auto", ...args], { cwd: f.workspace, env: { ...f.env, ...extraEnv }, timeoutMs: 20000 });
      const last = () => ({ model: f.requests.at(-1)!.body.model, authorization: f.requests.at(-1)!.authorization });

      const first = await ask(["first"]);
      expect(first.code).toBe(0);
      expect(last()).toEqual({ model: "local-model", authorization: null });

      const flagged = await ask(["--resume", "last", "--provider", "remote", "second"], { FX_MODEL: "remote-model" });
      expect(flagged.code).toBe(0);
      expect(last()).toEqual({ model: "remote-model", authorization: "Bearer own-provider-token" });
      expect(flagged.stderr).toContain("fx ask: note: --provider remote is not kept for this session: no remote model is set outside FX_MODEL\n");

      // The session keeps the provider and model it had.
      const resumed = await ask(["--resume", "last", "third"]);
      expect(resumed.code).toBe(0);
      expect(last()).toEqual({ model: "local-model", authorization: null });
      expect(resumed.stderr).not.toContain("is not kept");

      // With --model beside it, the flagged provider is kept with that model.
      const both = await ask(["--resume", "last", "--provider", "remote", "--model", "remote-model", "fourth"]);
      expect(both.code).toBe(0);
      expect(both.stderr).not.toContain("is not kept");
      const after = await ask(["--resume", "last", "fifth"]);
      expect(after.code).toBe(0);
      expect(last()).toEqual({ model: "remote-model", authorization: "Bearer own-provider-token" });

      // A new session started that way starts from the settings' provider
      // and model, so a resume goes on with those.
      const fresh = await ask(["--provider", "remote", "new session"], { FX_MODEL: "remote-model" });
      expect(fresh.code).toBe(0);
      expect(last()).toEqual({ model: "remote-model", authorization: "Bearer own-provider-token" });
      expect(fresh.stderr).toContain("fx ask: note: --provider remote is not kept for this session: no remote model is set outside FX_MODEL\n");
      expect((await ask(["--resume", "last", "after the new session"])).code).toBe(0);
      expect(last()).toEqual({ model: "local-model", authorization: null });

      // So does a new session that the environment alone pointed elsewhere.
      const fromEnv = await ask(["environment session"], { FX_PROVIDER: "remote", FX_MODEL: "remote-model" });
      expect(fromEnv.code).toBe(0);
      expect(last()).toEqual({ model: "remote-model", authorization: "Bearer own-provider-token" });
      expect((await ask(["--resume", "last", "after the environment session"])).code).toBe(0);
      expect(last()).toEqual({ model: "local-model", authorization: null });
    } finally { f.close(); }
  });

  // A provider's input-token count calibrates fx's estimate for that provider
  // and model only: another provider that names the same model counts its own
  // way, so a resume on it starts uncalibrated, and a resume back on the first
  // takes the first's calibration from its saved call.
  test("a resume on another provider that names the same model takes no token calibration from the first", async () => {
    // The first provider counts many more tokens than fx estimates, so its
    // calibration makes the next request look due for compaction. Each answer
    // gives the conversation enough of the room the instructions and tools
    // leave for that to count.
    const inflatedTokens = 15_000;
    const f = fixture((body) => {
      const provider = f.requests.at(-1)!.authorization === null ? "local" : "remote";
      return completion(body.model, `ANSWER ${"detail ".repeat(330)}`, provider === "local" ? inflatedTokens : 100);
    });
    for (const name of ["local", "remote"] as const) {
      (f.settings.providers[name] as any).model_metadata = { "shared-model": { context_window: 20000, max_output_tokens: 1024, supports_tool_use: true } };
    }
    f.settings.models = { local: "shared-model", remote: "shared-model" };
    f.save();
    try {
      let run = 0;
      // The compaction decisions of one run, read from its trace, and the
      // providers its requests went to.
      const ask = async (args: string[]) => {
        run += 1;
        const tracePath = join(f.home, `trace-${run}.log`);
        const before = f.requests.length;
        const result = await runFx(["ask", "--auto", ...args], {
          cwd: f.workspace,
          env: { ...f.env, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "context_compaction" },
          timeoutMs: 30000,
        });
        if (result.code !== 0) throw new Error(result.stdout + result.stderr);
        const decisions = readFileSync(tracePath, "utf8").match(/decision=\w+/g) ?? [];
        const providers = f.requests.slice(before).map((request) => (request.authorization === null ? "local" : "remote"));
        return { decisions, providers: [...new Set(providers)] };
      };
      expect(await ask(["--provider", "local", "first question"])).toEqual({ decisions: ["decision=no_op"], providers: ["local"] });
      // On the other provider, the request goes as fx estimates it: no compaction.
      expect(await ask(["--resume", "last", "--provider", "remote", "--model", "shared-model", "second question"]))
        .toEqual({ decisions: ["decision=no_op"], providers: ["remote"] });
      // Back on the first provider, its own calibration makes the request due.
      const back = await ask(["--resume", "last", "--provider", "local", "--model", "shared-model", "third question"]);
      expect(back.decisions[0]).toBe("decision=compact");
      expect(back.providers).toEqual(["local"]);
    } finally { f.close(); }
  }, 120_000);

  // Two providers that name the same model, each counting input tokens its
  // own way: by default `local` many more than fx estimates. Each reply names
  // the question it answers, and a summary request gets a summary.
  // A model list the test can hold: a request that comes while it is held
  // gets its answer only once the test releases it.
  function heldModelList() {
    let open: Promise<void> = Promise.resolve();
    let release = () => {};
    return {
      hold() { open = new Promise<void>((resolve) => (release = resolve)); },
      release() { release(); },
      async answer() {
        await open;
        return Response.json({ object: "list", data: [{ id: "shared-model", object: "model" }] });
      },
    };
  }

  function twoCountingProviders(options: { inflates?: (provider: string, question?: string) => boolean; reasoning?: boolean; contextWindow?: number; modelList?: ReturnType<typeof heldModelList>; longAnswer?: string } = {}) {
    const inflates = options.inflates ?? ((provider: string) => provider === "local");
    // With a model list, `local` also lists its models from the server.
    const modelList = options.modelList;
    const routes: Record<string, () => Promise<Response>> = modelList ? { "/v1/models": () => modelList.answer() } : {};
    const f = fixture((body) => {
      const provider = f.requests.at(-1)!.authorization === null ? "local" : "remote";
      const last = String((body.messages as Array<{ content?: unknown }>).at(-1)?.content ?? "");
      const question = /question \d/.exec(last)?.[0];
      const answer = question === options.longAnswer ? `ANSWERED ${question} ${"detail ".repeat(620)}` : `ANSWERED ${question}`;
      const reply = completion(body.model, question ? answer : "SUMMARY", inflates(provider, question) ? 15_000 : 100);
      return options.reasoning ? withReasoning(reply, { reasoning_content: `${provider.toUpperCase()}_REASONING ${question ?? "summary"}` }) : reply;
    }, routes);
    if (modelList) (f.settings.providers.local as any).fetch_models = true;
    for (const name of ["local", "remote"] as const) {
      (f.settings.providers[name] as any).model_metadata = { "shared-model": { context_window: options.contextWindow ?? 16384, max_output_tokens: 1024, supports_tool_use: true } };
    }
    f.settings.models = { local: "shared-model", remote: "shared-model" };
    f.save();
    return f;
  }

  // The trace lines a TUI session wrote while `step` ran.
  async function traceDuring(tracePath: string, step: () => Promise<void>): Promise<string> {
    const before = existsSync(tracePath) ? readFileSync(tracePath, "utf8").length : 0;
    await step();
    return readFileSync(tracePath, "utf8").slice(before);
  }

  // A switch back to a provider in the same session takes that provider's
  // calibration from the history again, as a resume on it does.
  test.skipIf(!tmuxAvailable())("a switch back to a provider in the same session takes its token calibration again", async () => {
    const f = twoCountingProviders();
    const tracePath = join(f.home, "trace.log");
    let tui: TmuxSession | null = null;
    try {
      tui = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --provider local`,
        cwd: f.workspace,
        env: { ...f.env, TMPDIR: f.home, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "context_compaction" },
        width: 160,
        height: 40,
      });
      const session = tui;
      await session.waitForComposer(30000);
      const ask = (question: string) => traceDuring(tracePath, async () => {
        await session.sendText(question);
        await session.waitForReplyAndTurnEnd(`ANSWERED ${question}`, 20000);
      });
      const decisions = (trace: string) => trace.match(/decision=\w+/g) ?? [];
      expect(decisions(await ask("question 1"))).toEqual(["decision=no_op"]);

      await session.sendText("/provider remote");
      await session.waitForText("Switched to remote", 10000);
      expect(decisions(await ask("question 2"))).toEqual(["decision=no_op"]);

      await session.sendText("/provider local");
      await session.waitForText("Switched to local", 10000);
      // Back on `local`, its own calibration from question 1 makes the
      // request due.
      expect(decisions(await ask("question 3"))[0]).toBe("decision=compact");
    } finally {
      await (tui as TmuxSession | null)?.kill();
      f.close();
    }
  }, 90_000);

  // `/compact` sizes its result with the part of the last request that it
  // cannot shrink, as the provider and model that measured it count it:
  // another provider that names the same model has measured none yet.
  test.skipIf(!tmuxAvailable())("a /compact on another provider that names the same model uses no fixed request size from the first", async () => {
    // No count runs high, so only `/compact` compacts.
    const f = twoCountingProviders({ inflates: () => false });
    const tracePath = join(f.home, "trace.log");
    let tui: TmuxSession | null = null;
    try {
      tui = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --provider local`,
        cwd: f.workspace,
        env: { ...f.env, TMPDIR: f.home, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "context_compaction" },
        width: 160,
        height: 40,
      });
      const session = tui;
      await session.waitForComposer(30000);
      const fixedTokens = async (step: () => Promise<void>) => {
        const trace = await traceDuring(tracePath, step);
        return /room after compaction .*?fixed_tokens=(\S+)/.exec(trace)?.[1];
      };
      // A short history needs no summary request, so the trace says when
      // the compaction is saved.
      const commits = () => (readFileSync(tracePath, "utf8").match(/event=committed /g) ?? []).length;
      const compact = async () => {
        const before = commits();
        await session.sendText("/compact");
        expect(await waitForCondition(() => commits() > before, 15000)).toBe(true);
        await session.waitForComposer(15000);
      };
      // `/compact` keeps the newest turn, so each one follows a few.
      const askAll = async (questions: number[]) => {
        for (const question of questions) {
          await session.sendText(`question ${question}`);
          await session.waitForReplyAndTurnEnd(`ANSWERED question ${question}`, 20000);
        }
      };
      await askAll([1, 2, 3]);
      await session.sendText("/provider remote");
      await session.waitForText("Switched to remote", 10000);
      expect(await fixedTokens(compact)).toBe("null");

      // Once `remote` measured its own request, `/compact` uses that.
      await askAll([4, 5, 6]);
      expect(Number(await fixedTokens(compact))).toBeGreaterThan(0);
    } finally {
      await (tui as TmuxSession | null)?.kill();
      f.close();
    }
  }, 90_000);

  // `/compact` runs outside a turn, so it takes the calibration the history
  // saved for its provider and model itself, as a turn's first request does:
  // after a resume, and after a switch back from another provider.
  // A catalog that lists the models from the server can still be loading
  // when the compaction starts, so the compaction waits for it, as a turn
  // does.
  test.skipIf(!tmuxAvailable()).each([
    ["from settings", false],
    ["from a server that answers only while fx waits for it", true],
  ] as const)("a /compact after a resume or a switch back scales its room by the provider's own token count, with models %s", async (_label, fromServer) => {
    const modelList = fromServer ? heldModelList() : undefined;
    // A window large enough that `local`'s count never makes a turn due.
    const f = twoCountingProviders({ contextWindow: 262144, modelList });
    const tracePath = join(f.home, "trace.log");
    let tui: TmuxSession | null = null;
    try {
      const launch = async (args: string) => {
        const session = await TmuxSession.create({
          cmd: `${shellQuote(FX_BIN)} ${args}`,
          cwd: f.workspace,
          env: { ...f.env, TMPDIR: f.home, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "context_compaction" },
          width: 160,
          height: 40,
        });
        await session.waitForComposer(30000);
        return session;
      };
      const askAll = async (session: TmuxSession, questions: number[]) => {
        for (const question of questions) {
          await session.sendText(`question ${question}`);
          await session.waitForReplyAndTurnEnd(`ANSWERED question ${question}`, 20000);
        }
      };
      const commits = () => (readFileSync(tracePath, "utf8").match(/event=committed /g) ?? []).length;
      // The room the compaction chose, and the token count it scaled it by.
      const roomOf = async (session: TmuxSession, holdList = false) => {
        const trace = await traceDuring(tracePath, async () => {
          const before = commits();
          if (holdList) modelList!.hold();
          await session.sendText("/compact");
          if (holdList) {
            // The list answers once the compaction waits for it.
            const waits = await waitForCondition(() => readFileSync(tracePath, "utf8").includes("manual compaction resolves capabilities"), 10000);
            modelList!.release();
            expect(waits).toBe(true);
          }
          expect(await waitForCondition(() => commits() > before, 15000)).toBe(true);
          await session.waitForComposer(15000);
        });
        const line = /room after compaction .*/.exec(trace)?.[0] ?? "";
        const field = (name: string) => new RegExp(`\\b${name}=(\\S+)`).exec(line)?.[1];
        return { measured: field("measured_tokens"), after: Number(field("after_tokens")), compacted: Number(field("compacted_tokens")) };
      };
      // `local` counts about three times what fx estimates, so its calibration
      // makes the compacted part's room smaller than the room after it.
      const expectScaledRoom = (room: { measured?: string; after: number; compacted: number }) => {
        expect(room.measured).toBe("15000");
        expect(Number.isSafeInteger(room.after)).toBe(true);
        expect(room.compacted).toBeLessThan(room.after);
      };

      tui = await launch("--provider local");
      await askAll(tui, [1, 2, 3]);
      await tui.sendText("/quit");
      expect(await tui.waitForSessionEnd()).toBe(true);
      await tui.kill();

      tui = await launch("--resume last");
      const resumed = await roomOf(tui);
      expectScaledRoom(resumed);

      await askAll(tui, [4, 5, 6]);
      await tui.sendText("/provider remote");
      await tui.waitForText("Switched to remote", 10000);
      await askAll(tui, [7]);
      await tui.sendText("/provider local");
      await tui.waitForText("Switched to local", 10000);
      // Right after the switch no request reached `local` yet, so the
      // compaction finds its context window itself.
      const switched = await roomOf(tui, fromServer);
      expectScaledRoom(switched);
      expect(switched.after).toBe(resumed.after);
    } finally {
      await (tui as TmuxSession | null)?.kill();
      f.close();
    }
  }, 120_000);

  // Turns a provider's compaction block kept right after it keep their
  // reasoning only for the provider and model that wrote the block: another
  // provider reads fx's text of the compacted turns instead, so reasoning
  // there would follow a start it was never written after
  // (tests/tla/compaction/ProviderCompaction.tla KeptAfterBlock).
  test("a resume on another provider that names the block's model sends the kept turn's reasoning as text", async () => {
    // Only question 1 counts high, so question 2 compacts and question 3 does
    // not. Question 1's long answer gives the conversation enough of the room
    // the instructions and tools leave for its count to make question 2 due.
    const f = twoCountingProviders({ inflates: (_provider, question) => question === "question 1", reasoning: true, contextWindow: 20000, longAnswer: "question 1" });
    const reasoning = (body: any) => (body.messages as Array<Record<string, unknown>>).map((message) => message.reasoning_content).filter(Boolean);
    try {
      const ask = async (args: string[]) => {
        const result = await runFx(["ask", "--auto", ...args], { cwd: f.workspace, env: f.env, timeoutMs: 30000 });
        if (result.code !== 0) throw new Error(result.stdout + result.stderr);
      };
      await ask(["--provider", "local", "question 1"]);
      // Question 1's count makes this request due, so fx compacts first.
      await ask(["--resume", "last", "question 2"]);
      expect(reasoning(f.requests.at(-1)!.body)).toEqual([]);
      const [id] = rootSessionIds(f.home);
      // The compaction becomes a block that `remote` wrote and that kept
      // question 2's turn right after it.
      const block = { provider: "remote", model: "shared-model", text: "REMOTE_BLOCK", parts_json: "[]", kept_turns: 1 };
      let edited = 0;
      rebuildLog(f.home, id, (line) => {
        if (line.kind !== "compacted") return line;
        edited += 1;
        return { ...line, data: { ...line.data, summary: line.data.summary.replace('"provider":null', `"provider":${JSON.stringify(block)}`) } };
      });
      expect(edited).toBe(1);

      await ask(["--resume", "last", "question 3"]);
      const sent = f.requests.at(-1)!.body;
      expect(sent.messages.at(-1).content).toBe("question 3");
      expect(sent.messages.some((message: any) => message.role === "assistant" && message.content === "ANSWERED question 2")).toBe(true);
      expect(reasoning(sent)).toEqual([]);
    } finally { f.close(); }
  }, 120_000);

  // What a conversation learned about an image on one provider says nothing
  // about another provider that names the same model: each counts tokens
  // and takes images its own way.
  test.skipIf(!tmuxAvailable())("a provider that names the same model as the one that took an image gets its own resend when it refuses the image", async () => {
    const imagesIn = (body: any) =>
      (body.messages as Array<{ content?: unknown }>)
        .flatMap((message) => (Array.isArray(message.content) ? message.content : []) as Array<Record<string, unknown>>)
        .filter((part) => part.type === "image_url").length;
    const calls: Array<{ provider: string; images: number }> = [];
    const f = fixture((body) => {
      const provider = f.requests.at(-1)!.authorization === null ? "local" : "remote";
      const images = imagesIn(body);
      calls.push({ provider, images });
      if (provider === "local") {
        const read = (body.messages as Array<{ role?: string }>).some((message) => message.role === "tool");
        return read ? completion(body.model, "LOCAL_LOOKED") : toolCompletion(body.model, "read_file", { path: "pixel.png" }, "read_png");
      }
      if (images > 0) {
        return new Response(JSON.stringify({ error: { message: "This provider takes no images like this one.", type: "invalid_request_error" } }), {
          status: 400,
          headers: { "content-type": "application/json" },
        });
      }
      return completion(body.model, "REMOTE_ANSWERED");
    });
    for (const name of ["local", "remote"] as const) {
      (f.settings.providers[name] as any).model_metadata = { "shared-model": { context_window: 262144, max_output_tokens: 8192, supports_tool_use: true, supports_vision: true } };
    }
    f.settings.models = { local: "shared-model", remote: "shared-model" };
    f.settings.permission_mode = "full-access";
    f.save();
    writeFileSync(join(f.workspace, "pixel.png"), solidPng(4, 4));
    let tui: TmuxSession | null = null;
    try {
      tui = await TmuxSession.create({ cmd: `${shellQuote(FX_BIN)} --provider local`, cwd: f.workspace, env: { ...f.env, TMPDIR: f.home }, width: 160, height: 40 });
      await tui.waitForComposer(30000);
      await tui.sendText("Look at the image in this folder.");
      await tui.waitForReplyAndTurnEnd("LOCAL_LOOKED", 15000);
      expect(calls).toEqual([{ provider: "local", images: 0 }, { provider: "local", images: 1 }]);

      await tui.sendText("/provider remote");
      await tui.waitForText("Switched to remote", 10000);
      await tui.sendText("And now?");
      // The remote provider answers once fx leaves the image out, or the
      // request waits for the person.
      await tui.waitForPane((pane) => pane.includes("REMOTE_ANSWERED") || pane.includes("The provider rejected this request"), 15000);
      expect(calls.slice(2)).toEqual([{ provider: "remote", images: 1 }, { provider: "remote", images: 0 }]);
      await tui.waitForReplyAndTurnEnd("REMOTE_ANSWERED", 15000);
    } finally {
      await (tui as TmuxSession | null)?.kill();
      f.close();
    }
  }, 60_000);

  // `--provider local` wins over an inherited FX_PROVIDER, and a `/model`
  // choice since then is the person's own: FX_PROVIDER never moves a session
  // this launch resumes to its provider (RULES H7).
  test.skipIf(!tmuxAvailable())("under FX_PROVIDER=remote, after --provider local and /model, or /provider local, an in-app /resume of a local session sends nothing to remote", async () => {
    const f = fixture();
    let tui: TmuxSession | null = null;
    const chats = (model: string) => f.requests.filter((request) => request.path === "/v1/chat/completions" && request.body.model === model).length;
    const settle = async (session: TmuxSession, prompt: string, before: number) => {
      await session.sendText(prompt);
      await session.waitForPane(() => f.requests.filter((request) => request.path === "/v1/chat/completions").length > before, 15000);
      await session.waitForComposer(15000);
    };
    try {
      const start = async (args: string, extraEnv: Record<string, string>) => {
        const session = await TmuxSession.create({ cmd: `${shellQuote(FX_BIN)} ${args}`, cwd: f.workspace, env: { ...f.env, ...extraEnv, TMPDIR: f.home }, width: 200, height: 40 });
        await session.waitForComposer(30000);
        return session;
      };
      tui = await start("--provider local", {});
      await settle(tui, "first local prompt", 0);
      await tui.sendText("/quit");
      expect(await tui.waitForSessionEnd()).toBe(true);
      await tui.kill();
      expect(chats("local-model")).toBe(1);

      tui = await start("--provider local", { FX_PROVIDER: "remote" });
      await tui.sendText("/model local-model");
      await tui.waitForText("local-model", 10000);
      // This launch saved no turn yet, so the picker lists the local session only.
      await tui.sendText("/resume");
      await tui.waitForPane((pane) => pane.includes("Sessions 1") && pane.includes("enter resume"), 15000);
      await tui.sendKeys("Enter");
      await tui.waitForText("session resumed", 15000);
      await tui.waitForComposer(10000);
      await settle(tui, "second local prompt", 1);
      expect(chats("remote-model")).toBe(0);
      expect(chats("local-model")).toBe(2);
      await tui.sendText("/quit");
      expect(await tui.waitForSessionEnd()).toBe(true);
      await tui.kill();

      // A `/provider` switch is the person's choice the same way.
      tui = await start("", { FX_PROVIDER: "remote" });
      await tui.sendText("/provider local");
      await tui.waitForText("Switched to local", 10000);
      await tui.sendText("/resume");
      await tui.waitForPane((pane) => pane.includes("Sessions 1") && pane.includes("enter resume"), 15000);
      await tui.sendKeys("Enter");
      await tui.waitForText("session resumed", 15000);
      await tui.waitForComposer(10000);
      await settle(tui, "third local prompt", 2);
      expect(chats("remote-model")).toBe(0);
      expect(chats("local-model")).toBe(3);
      await tui.sendText("/quit");
      expect(await tui.waitForSessionEnd()).toBe(true);
    } finally {
      await (tui as TmuxSession | null)?.kill();
      f.close();
    }
  }, 90_000);

  test.skipIf(!tmuxAvailable())("the terminal app's launch says, as fx ask does, that it keeps neither a --model under FX_PROVIDER nor a --provider with no model of its own", async () => {
    const f = fixture();
    let tui: TmuxSession | null = null;
    try {
      const launch = async (args: string, extraEnv: Record<string, string>, note: string) => {
        tui = await TmuxSession.create({ cmd: `${shellQuote(FX_BIN)} ${args}`, cwd: f.workspace, env: { ...f.env, ...extraEnv, TMPDIR: f.home }, width: 220, height: 40 });
        await tui.waitForComposer(30000);
        await tui.waitForText(note, 15000);
        await tui.sendText("/quit");
        expect(await tui.waitForSessionEnd()).toBe(true);
        await tui.kill();
        tui = null;
      };
      // FX_PROVIDER moves this run to remote, so the session keeps the settings' pair.
      await launch("--model remote-model", { FX_PROVIDER: "remote" },
        "--model remote-model is not kept for this session: it ran on remote from FX_PROVIDER, which applies to this run only");
      // `remote` has no saved model, so this run's model comes from FX_MODEL alone.
      delete (f.settings.models as Record<string, string>).remote;
      f.save();
      await launch("--provider remote", { FX_MODEL: "remote-model" },
        "--provider remote is not kept for this session: no remote model is set outside FX_MODEL");
    } finally {
      await (tui as TmuxSession | null)?.kill();
      f.close();
    }
  }, 90_000);

  test("fx ask under FX_PROVIDER keeps neither the provider nor its --model, says so, and the session goes on with its own pair, new or resumed", async () => {
    const f = fixture();
    try {
      const ask = (args: string[], extraEnv: Record<string, string> = {}) =>
        runFx(["ask", "--auto", ...args], { cwd: f.workspace, env: { ...f.env, ...extraEnv }, timeoutMs: 20000 });
      const last = () => ({ model: f.requests.at(-1)!.body.model, authorization: f.requests.at(-1)!.authorization });
      const note = "fx ask: note: --model remote-model is not kept for this session: it ran on remote from FX_PROVIDER, which applies to this run only\n";

      // A new session: the run goes to remote, the session keeps the settings' pair.
      const fresh = await ask(["--model", "remote-model", "first"], { FX_PROVIDER: "remote" });
      expect(fresh.code).toBe(0);
      expect(last()).toEqual({ model: "remote-model", authorization: "Bearer own-provider-token" });
      expect(fresh.stderr).toContain(note);
      expect((await ask(["--resume", "last", "second"])).code).toBe(0);
      expect(last()).toEqual({ model: "local-model", authorization: null });

      // A resumed session: the same, and it keeps the pair it had.
      const resumed = await ask(["--resume", "last", "--model", "remote-model", "third"], { FX_PROVIDER: "remote" });
      expect(resumed.code).toBe(0);
      expect(last()).toEqual({ model: "remote-model", authorization: "Bearer own-provider-token" });
      expect(resumed.stderr).toContain(note);
      expect((await ask(["--resume", "last", "fourth"])).code).toBe(0);
      expect(last()).toEqual({ model: "local-model", authorization: null });
      // Every request went to a provider the person chose, with its own sign-in.
      expect(f.requests.every((request) => request.path === "/v1/chat/completions")).toBe(true);
    } finally { f.close(); }
  }, 60_000);

  test("a --model under a settings provider with no saved model is kept with that provider, so a resume goes back to it", async () => {
    const f = fixture();
    try {
      f.settings.provider = "remote";
      delete (f.settings.models as Record<string, string>).remote;
      f.save();
      const ask = (args: string[]) => runFx(["ask", "--auto", ...args], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      const last = () => ({ path: f.requests.at(-1)!.path, model: f.requests.at(-1)!.body?.model, authorization: f.requests.at(-1)!.authorization });

      const first = await ask(["--model", "remote-model", "first"]);
      expect(first.code).toBe(0);
      expect(last()).toEqual({ path: "/v1/chat/completions", model: "remote-model", authorization: "Bearer own-provider-token" });
      expect(first.stderr).not.toContain("is not kept");
      // The person's default moves to local; the saved session still runs on remote.
      f.settings.provider = "local";
      f.save();
      const resumed = await ask(["--resume", "last", "second"]);
      expect(resumed.code).toBe(0);
      expect(last()).toEqual({ path: "/v1/chat/completions", model: "remote-model", authorization: "Bearer own-provider-token" });
      // Nothing went to AI Gateway.
      expect(f.requests.filter((request) => request.path.includes("unexpected-gateway"))).toEqual([]);
    } finally { f.close(); }
  }, 60_000);

  // A new session keeps the settings' provider with no model when the
  // settings name no model for it: never this run's FX_MODEL, and never AI
  // Gateway (RULES H7). A resume then acts as a new run with the same settings.
  test("FX_MODEL under a settings provider with no saved model leaves a new session on that provider with no model, and a resume takes the model a new run takes for that provider", async () => {
    const f = fixture();
    try {
      f.settings.provider = "remote";
      delete (f.settings.models as Record<string, string>).remote;
      f.save();
      const ask = (args: string[], extraEnv: Record<string, string> = {}) =>
        runFx(["ask", "--auto", ...args], { cwd: f.workspace, env: { ...f.env, ...extraEnv }, timeoutMs: 20000 });
      const last = () => ({ path: f.requests.at(-1)!.path, model: f.requests.at(-1)!.body?.model, authorization: f.requests.at(-1)!.authorization });
      const notSelected = 'fx ask: no model is selected for this connection; save one under "models" in ~/.fx/settings.json, or set a model for this run with --model or FX_MODEL\n';
      // The provider and model the session's newest `prefs` line saved.
      const saved = () => {
        const [id] = rootSessionIds(f.home);
        const prefs = endedLogLines(f.home, id!).filter((line: any) => line.kind === "set" && line.key === "prefs");
        const value = (prefs.at(-1) as any).value;
        // A custom connection is saved by its name and its binding.
        return { provider: value.provider?.name ?? value.provider, model: value.model };
      };

      const first = await ask(["first"], { FX_MODEL: "remote-model" });
      expect(first.code).toBe(0);
      expect(last()).toEqual({ path: "/v1/chat/completions", model: "remote-model", authorization: "Bearer own-provider-token" });
      // The saved no-model id, which a released fx reads as a model id.
      expect(saved()).toEqual({ provider: "remote", model: "(no model selected)" });
      const sent = f.requests.length;

      // With the same settings and no FX_MODEL, the resume stops as a new run does.
      const bare = await ask(["--resume", "last", "second"]);
      expect(bare.code).toBe(1);
      expect(bare.stderr).toContain(notSelected);
      // The default moves to local: the session still needs a model of its own provider.
      f.settings.provider = "local";
      f.save();
      const moved = await ask(["--resume", "last", "third"]);
      expect(moved.code).toBe(1);
      expect(moved.stderr).toContain(notSelected);
      // Neither sent anything, to any provider.
      expect(f.requests.length).toBe(sent);

      // With FX_MODEL again, the resume runs on the session's provider, and
      // the session still keeps no model.
      const again = await ask(["--resume", "last", "fourth"], { FX_MODEL: "remote-model" });
      expect(again.code).toBe(0);
      expect(last()).toEqual({ path: "/v1/chat/completions", model: "remote-model", authorization: "Bearer own-provider-token" });
      expect(saved()).toEqual({ provider: "remote", model: "(no model selected)" });

      // As fx said: save a model for remote in the settings. The resume runs
      // with it on the session's own provider, though the default is still
      // local, and the session still saves no model.
      (f.settings.models as Record<string, string>).remote = "remote-model";
      f.save();
      const saved_model = await ask(["--resume", "last", "fifth"]);
      expect(saved_model.code).toBe(0);
      expect(last()).toEqual({ path: "/v1/chat/completions", model: "remote-model", authorization: "Bearer own-provider-token" });
      expect(saved()).toEqual({ provider: "remote", model: "(no model selected)" });
      expect(f.requests.filter((request) => request.body?.model === "local-model")).toEqual([]);
      expect(f.requests.filter((request) => request.path.includes("unexpected-gateway"))).toEqual([]);
    } finally { f.close(); }
  }, 60_000);

  test("fx models ls labels a settings.json connection (settings) and leaves out the active one", async () => {
    const f = fixture(() => completion("local-model", "unused"));
    try {
      const text = await runFx(["models", "ls"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      expect(text.code, text.stdout + text.stderr).toBe(0);
      expect(text.stdout).toContain("[models] remote (settings): 1 declared\n - remote-model\n");
      expect(text.stdout).not.toContain("[models] local (");
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  }, 60_000);

  test("openai-chat-completions sends 21 oversized and 101 small attached images without the 20-image cliff or 100-image cap", async () => {
    const f = fixture((body) => completion(body.model, "ALL_SEEN"));
    try {
      const model = "gpt-5";
      f.settings.providers.local.model_metadata = {
        [model]: { context_window: 262144, max_output_tokens: 8192, supports_tool_use: true, supports_vision: true },
      } as typeof f.settings.providers.local.model_metadata;
      f.settings.models.local = model;
      f.save();
      const wideBase = solidPng(3420, 2224);
      const widePaths = Array.from({ length: 21 }, (_, index) => {
        const path = join(f.workspace, `wide-${index + 1}.png`);
        writeFileSync(path, paddedPng(wideBase, index + 1));
        return path;
      });
      const tinyBase = solidPng(64, 64);
      const tinyPaths = Array.from({ length: 101 }, (_, index) => {
        const path = join(f.workspace, `tiny-${index + 1}.png`);
        writeFileSync(path, paddedPng(tinyBase, index + 1));
        return path;
      });
      const imagesIn = (body: { messages: Array<{ content?: unknown }> }) =>
        body.messages
          .flatMap((message) => (Array.isArray(message.content) ? message.content : []) as Array<{ type?: string }>)
          .filter((part) => part.type === "image_url").length;

      const env = { ...f.env, FX_DISABLE_KEYCHAIN: "1", FX_SOUND: "0", FX_AUTO_UPGRADE: "0" };
      const wide = await runFx(
        ["ask", "--json", "--no-save", ...widePaths.flatMap((p) => ["--image", p]), "Count these wide images."],
        { cwd: f.workspace, env, timeoutMs: 30_000 },
      );
      expect(wide.code, wide.stdout + wide.stderr).toBe(0);

      const tiny = await runFx(
        ["ask", "--json", "--no-save", ...tinyPaths.flatMap((p) => ["--image", p]), "Count these small images."],
        { cwd: f.workspace, env, timeoutMs: 30_000 },
      );
      expect(tiny.code, tiny.stdout + tiny.stderr).toBe(0);
      expect(f.requests).toHaveLength(2);
      const wideRaw = JSON.stringify(f.requests[0]!.body);
      const tinyRaw = JSON.stringify(f.requests[1]!.body);
      expect({
        model: f.requests[0]!.body.model,
        wide: imagesIn(f.requests[0]!.body),
        wideCliffNotice: /(?:2000|3000) per side/.test(wideRaw),
        tiny: imagesIn(f.requests[1]!.body),
        tinyNotSent: tinyRaw.includes("not sent"),
      }).toEqual({
        model,
        wide: 21,
        wideCliffNotice: false,
        tiny: 101,
        tinyNotSent: false,
      });
    } finally { f.close(); }
  }, 60_000);

  test("DeepSeek flash sends 21 oversized 2500x2500 images over anthropic-messages and openai-responses", async () => {
    const model = "deepseek-v4.1-flash";
    const base = solidPng(2500, 2500);
    const protocols = [
      {
        protocol: "anthropic-messages" as const,
        fake: messagesFake,
        countImages: (body: { messages: Array<{ content?: unknown }> }) =>
          body.messages
            .flatMap((m) => (Array.isArray(m.content) ? m.content : []) as Array<{ type?: string }>)
            .filter((p) => p.type === "image").length,
      },
      {
        protocol: "openai-responses" as const,
        fake: responsesFake,
        countImages: (body: { input: Array<{ content?: unknown }> }) =>
          body.input
            .flatMap((m) => (Array.isArray(m.content) ? m.content : []) as Array<{ type?: string }>)
            .filter((p) => p.type === "input_image").length,
      },
    ];
    const results: Record<string, { count: number; notSent: boolean }> = {};
    for (const { protocol, fake, countImages } of protocols) {
      const f = fixture(undefined, { [fake.path]: (body) => fake.completion(body.model, "ALL_SEEN") });
      try {
        f.settings.providers.local.protocol = protocol;
        f.settings.providers.local.model_metadata = {
          [model]: { context_window: 200_000, max_output_tokens: 8192, supports_tool_use: true, supports_vision: true },
        } as typeof f.settings.providers.local.model_metadata;
        f.settings.models.local = model;
        f.save();
        const paths = Array.from({ length: 21 }, (_, index) => {
          const p = join(f.workspace, `ds-${index + 1}.png`);
          writeFileSync(p, paddedPng(base, index + 1));
          return p;
        });
        const env = { ...f.env, FX_DISABLE_KEYCHAIN: "1", FX_SOUND: "0", FX_AUTO_UPGRADE: "0" };
        const res = await runFx(
          ["ask", "--json", "--no-save", ...paths.flatMap((p) => ["--image", p]), "Count these DeepSeek images."],
          { cwd: f.workspace, env, timeoutMs: 30_000 },
        );
        expect(res.code, `${protocol}: ${res.stdout}${res.stderr}`).toBe(0);
        const sent = f.requests.filter((r) => r.path === fake.path);
        expect(sent, protocol).toHaveLength(1);
        const raw = JSON.stringify(sent[0]!.body);
        results[protocol] = { count: countImages(sent[0]!.body), notSent: raw.includes("not sent") };
      } finally { f.close(); }
    }
    expect(results).toEqual({
      "anthropic-messages": { count: 21, notSent: false },
      "openai-responses": { count: 21, notSent: false },
    });
  }, 60_000);
});
