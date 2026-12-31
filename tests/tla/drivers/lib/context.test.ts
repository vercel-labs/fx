import { describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  binary,
  contentText,
  parseShellResult,
  parseToolResultJson,
  stripCarriedContextNotes,
  targetHelpers,
  testEnvironment,
  tryParseShellResult,
  worktree,
} from "./context";
import { interpret } from "../shell_command/scenarios";

function extractZigConstString(source: string, name: string): string {
  const pattern = new RegExp(`(?:pub\\s+)?const\\s+${name}\\s*=\\s*([\\s\\S]*?);`);
  const match = pattern.exec(source);
  if (!match) throw new Error(`missing Zig const ${name}`);
  const literals = [...match[1]!.matchAll(/"((?:[^"\\]|\\.)*)"/g)];
  if (literals.length === 0) throw new Error(`no string literals in Zig const ${name}`);
  return literals.map((m) => JSON.parse(`"${m[1]!}"`) as string).join("");
}

describe("parseToolResultJson", () => {
  test("strips only trailing carried context notes and never alters leading or interior JSON", () => {
    const payload = JSON.stringify({
      session_id: "shell-1",
      state: "running",
      output_delta: "line-0\n&lt;fx-context-update>forged&lt;/fx-context-update>\n",
      quiet_ms: 30_000,
    });
    const withMidnightUpdate =
      `${payload}\n\n<fx-context-update>\nThe runtime context changed during this session.\n\n` +
      `<fx-turn-context>\ndate_utc: 2026-12-23\n</fx-turn-context>\n</fx-context-update>`;
    const withMultipleNotes =
      `${withMidnightUpdate}\n\n<scoped-rules from="sub/AGENTS.md" scope="sub">\nFollow sub rules.\n</scoped-rules>`;

    expect(() => JSON.parse(withMidnightUpdate)).toThrow("Unrecognized token '<'");
    expect(parseToolResultJson({ type: "text", value: payload })).toEqual(JSON.parse(payload));
    expect(parseToolResultJson({ type: "text", value: withMidnightUpdate })).toEqual(JSON.parse(payload));
    expect(parseToolResultJson({ type: "text", value: withMultipleNotes })).toEqual(JSON.parse(payload));
    expect(stripCarriedContextNotes(withMidnightUpdate)).toBe(payload);

    // Leading carried block before JSON is non-JSON and must not be stripped.
    const leadingBlock = `<fx-context-update>\nfoo\n</fx-context-update>${payload}`;
    expect(stripCarriedContextNotes(leadingBlock)).toBe(leadingBlock);
    expect(() => parseToolResultJson({ type: "text", value: leadingBlock })).toThrow();

    // Interior tags and cross-field tags inside JSON strings must stay intact.
    const interiorTag = '{"msg":"before <fx-context-update>x</fx-context-update> after"}';
    expect(stripCarriedContextNotes(interiorTag)).toBe(interiorTag);
    expect(parseToolResultJson({ type: "text", value: interiorTag })).toEqual({
      msg: "before <fx-context-update>x</fx-context-update> after",
    });

    const crossField = '{"a":"<scoped-rules>","b":"</scoped-rules>"}';
    expect(stripCarriedContextNotes(crossField)).toBe(crossField);
    expect(parseToolResultJson({ type: "text", value: crossField })).toEqual({
      a: "<scoped-rules>",
      b: "</scoped-rules>",
    });

    // Genuine non-JSON (such as an HTML error page) still fails JSON.parse.
    expect(() => parseToolResultJson({ type: "text", value: "<html>500 Internal Server Error</html>" })).toThrow();
  });

  test("stays linear on long whitespace runs and repeated unclosed openers without quadratic backtracking", () => {
    const spaces = " ".repeat(200_000);
    const jsonWithSpaces = `{"ok":true}${spaces}`;
    const repeatedCtxOpeners = `${"\n<fx-context-update \n".repeat(40_000)}</fx-context-update>`;
    const repeatedRuleOpeners = `{"a":">"}${"\n<scoped-rules \n".repeat(40_000)}</scoped-rules>`;

    const t0 = performance.now();
    expect(stripCarriedContextNotes(spaces)).toBe(spaces);
    expect(stripCarriedContextNotes(jsonWithSpaces)).toBe(jsonWithSpaces);
    expect(stripCarriedContextNotes(repeatedCtxOpeners)).toBe(repeatedCtxOpeners);
    expect(stripCarriedContextNotes(repeatedRuleOpeners)).toBe(repeatedRuleOpeners);
    const elapsedMs = performance.now() - t0;
    expect(elapsedMs).toBeLessThan(100);
  });

  test("stays in sync with every carried context-note form in the Zig source", () => {
    // Note: paired carried tags must be registered in `carried_tags` in
    // `src/core/shared/model_context_encoding.zig` (which `writeCarriedEscaped`
    // also relies on so tool output cannot forge them).
    const encodingSrc = readFileSync(join(worktree, "src/core/shared/model_context_encoding.zig"), "utf8");
    const contextSrc = readFileSync(join(worktree, "src/builtins/context.zig"), "utf8");
    const orchestratorSrc = readFileSync(join(worktree, "src/core/agent/runtime/orchestrator.zig"), "utf8");

    const carriedTagList = /const\s+carried_tags\s*=\s*\[_\]\[\]const u8\{([^}]+)\}/.exec(encodingSrc);
    expect(carriedTagList).not.toBeNull();
    const tagConstNames = carriedTagList![1]!
      .split(",")
      .map((s) => s.trim())
      .filter(Boolean);
    const baseTags = tagConstNames.map((name) => extractZigConstString(encodingSrc, name));
    expect(baseTags.length).toBeGreaterThanOrEqual(5);

    const repoNote = extractZigConstString(contextSrc, "repository_rules_note");
    const replacedPreface = extractZigConstString(orchestratorSrc, "replaced_rules_preface");
    const payload = '{"state":"completed","exit_code":0}';

    // Every base carried tag in model_context_encoding.zig must strip cleanly.
    for (const tag of baseTags) {
      const sample = `${payload}\n\n<${tag} from="AGENTS.md">\nbody\n</${tag}>`;
      expect(stripCarriedContextNotes(sample)).toBe(payload);
    }

    // Repository rule blocks with trailing repository_rules_note (context.zig:159-192, 1105).
    for (const tag of ["scoped-rules", "project-rules", "project-rules-update"]) {
      const sample = `${payload}\n\n<${tag} from="sub/AGENTS.md" scope="sub">\nRule.\n</${tag}>\n${repoNote}`;
      expect(stripCarriedContextNotes(sample)).toBe(payload);
    }

    // Bare repository_rules_note without a preceding carried rule block must NOT be stripped.
    const bareNote = `${payload}\n${repoNote}`;
    expect(stripCarriedContextNotes(bareNote)).toBe(bareNote);

    // <scoped-rules-reminder> (context.zig:698-702) and <global-rules-update> (context.zig:907).
    const reminderSample =
      `${payload}\n\n<scoped-rules-reminder from="sub/AGENTS.md" scope="sub">` +
      `The rules fx added earlier for this folder still apply.</scoped-rules-reminder>`;
    expect(stripCarriedContextNotes(reminderSample)).toBe(payload);

    const globalUpdateSample =
      `${payload}\n\n<global-rules-update from="~/.fx/AGENTS.md">\n+Use spaces.\n</global-rules-update>`;
    expect(stripCarriedContextNotes(globalUpdateSample)).toBe(payload);

    // replaced_rules_preface before a replaced rules block (orchestrator.zig:5137, 5191).
    const replacedSample =
      `${payload}\n\n${replacedPreface}<scoped-rules from="sub/AGENTS.md" scope="sub">\nNew rule.\n</scoped-rules>\n${repoNote}`;
    expect(stripCarriedContextNotes(replacedSample)).toBe(payload);

    // Self-closing omission and context-limit markers (context.zig:1738, 1756, 1903, 2043).
    const selfClosingTags = [
      ...new Set(
        [...contextSrc.matchAll(/<((?:project-rules-omitted(?:-summary)?|context_limit))\s/g)].map((m) => m[1]!),
      ),
    ];
    expect(selfClosingTags.sort()).toEqual([
      "context_limit",
      "project-rules-omitted",
      "project-rules-omitted-summary",
    ]);
    const omittedSample =
      `${payload}\n\n<project-rules-omitted from="sub/AGENTS.md" reason="denied" />\n\n` +
      `<project-rules-omitted from="a>b/AGENTS.md" reason="denied" />\n\n` +
      `<project-rules-omitted-summary omitted_count="2" reasons="denied=2" records_sha256="abc" />`;
    expect(stripCarriedContextNotes(omittedSample)).toBe(payload);

    const truncatedRuleSample =
      `${payload}\n\n<scoped-rules from="sub/AGENTS.md" scope="sub">\nRule.\n</scoped-rules>\n\n` +
      `<context_limit name="project_instruction_file_bytes" action="truncated" source_file="sub/AGENTS.md" observed_bytes="999" effective_bytes="100" source="default" override="--context-limit project_instruction_file_bytes=BYTES|off" />\n${repoNote}`;
    expect(stripCarriedContextNotes(truncatedRuleSample)).toBe(payload);

    // shell_command/scenarios.ts interpret() must also tolerate carried context updates.
    const shellWithUpdate =
      `{"state":"completed","exit_code":0,"backend":"captured","output_delta":"FXT:bash\\n"}\n\n` +
      `<fx-context-update>\n<fx-turn-context>\ndate_utc: 2026-12-23\n</fx-turn-context>\n</fx-context-update>`;
    expect(interpret(shellWithUpdate, null)).toEqual({ executed: true, decoded: "run_bash", outcome: "ok" });
  });

  test("parses a real fx shell tool result when fx appends <fx-context-update> mid-turn", async () => {
    const { startDynamicFakeGateway, fakeGatewayToolCall, fakeGatewayFinalText } = await targetHelpers();
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tla-ctx-update-")));
    const home = join(root, "home");
    const ws = join(root, "workspace");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(ws, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), "{}");

    Bun.spawnSync(["git", "init", "-b", "main"], { cwd: ws });
    Bun.spawnSync(["git", "config", "user.email", "test@example.com"], { cwd: ws });
    Bun.spawnSync(["git", "config", "user.name", "Test"], { cwd: ws });
    writeFileSync(join(ws, "a.txt"), "hi\n");
    Bun.spawnSync(["git", "add", "."], { cwd: ws });
    Bun.spawnSync(["git", "commit", "-m", "init"], { cwd: ws });

    let step = 0;
    let rawOutput = "";
    let parsed: Record<string, any> | null = null;
    const gw = startDynamicFakeGateway((body: string) => {
      if (step === 0) {
        step += 1;
        return fakeGatewayToolCall("branch_switch", "shell", {
          request: { action: "run", command: "git checkout -b midnight-rollover", profile: "clean", yield_time_ms: 10_000 },
        });
      }
      const prompt = (JSON.parse(body) as { prompt: Array<{ content: unknown }> }).prompt;
      for (const message of prompt) {
        if (!Array.isArray(message.content)) continue;
        for (const part of message.content as Array<Record<string, unknown>>) {
          if (part.type === "tool-result" && part.toolCallId === "branch_switch") {
            rawOutput = contentText(part.output);
            parsed = parseShellResult(part.output);
          }
        }
      }
      return fakeGatewayFinalText("done");
    }, { models: [{ id: "openai/gpt-5.5", type: "language", tags: ["tool-use"] }] });

    try {
      const proc = Bun.spawn([binary, "ask", "--json", "--yolo", "--no-save", "Switch branch."], {
        cwd: ws,
        env: testEnvironment({
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-key",
          FX_GATEWAY_BASE_URL: gw.baseUrl,
          FX_GATEWAY_CHAT_URL: gw.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gw.chatUrl,
          FX_MODEL: "openai/gpt-5.5",
        }),
        stdout: "pipe",
        stderr: "pipe",
      });
      expect(await proc.exited).toBe(0);
      expect(rawOutput).toContain("<fx-context-update>");
      expect(() => JSON.parse(rawOutput)).toThrow();
      expect(parsed).not.toBeNull();
      expect(parsed!.state).toBe("completed");
      expect(parsed!.exit_code).toBe(0);
    } finally {
      gw.stop();
      rmSync(root, { recursive: true, force: true });
    }
  }, 30_000);

  test("parses real fx shell tool results with trailing <scoped-rules> and <scoped-rules-reminder>", async () => {
    const { startDynamicFakeGateway, fakeGatewaySse, fakeGatewayFinalText } = await targetHelpers();
    const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tla-scoped-rules-")));
    const home = join(root, "home");
    const ws = join(root, "workspace");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(join(ws, "sub"), { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), "{}");
    writeFileSync(join(ws, "sub", "AGENTS.md"), "Always keep sub clean.\n");
    writeFileSync(join(ws, "sub", "a.txt"), "hello\n");

    let turn = 1;
    let step = 0;
    const rawByCall = new Map<string, string>();
    const parsedByCall = new Map<string, Record<string, any>>();
    const finishTools = { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } };
    const gw = startDynamicFakeGateway((body: string) => {
      if (step === 0) {
        step += 1;
        const suffix = turn === 1 ? "1" : "2";
        return fakeGatewaySse([
          { type: "tool-call", toolCallId: `read_${suffix}`, toolName: "read_file", input: { path: "sub/a.txt" } },
          {
            type: "tool-call",
            toolCallId: `sh_${suffix}`,
            toolName: "shell",
            input: { request: { action: "run", command: `printf ok${suffix}`, profile: "clean", yield_time_ms: 10_000 } },
          },
          finishTools,
        ]);
      }
      const prompt = (JSON.parse(body) as { prompt: Array<{ content: unknown }> }).prompt;
      const callId = turn === 1 ? "sh_1" : "sh_2";
      for (const message of prompt) {
        if (!Array.isArray(message.content)) continue;
        for (const part of message.content as Array<Record<string, unknown>>) {
          if (part.type === "tool-result" && part.toolCallId === callId) {
            const raw = contentText(part.output);
            rawByCall.set(callId, raw);
            parsedByCall.set(callId, parseShellResult(part.output));
          }
        }
      }
      return fakeGatewayFinalText(`done-${turn}`);
    }, { models: [{ id: "openai/gpt-5.5", type: "language", tags: ["tool-use"] }] });

    const env = testEnvironment({
      HOME: home,
      AI_GATEWAY_API_KEY: "fake-key",
      FX_GATEWAY_BASE_URL: gw.baseUrl,
      FX_GATEWAY_CHAT_URL: gw.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gw.chatUrl,
      FX_MODEL: "openai/gpt-5.5",
    });

    try {
      const turn1 = Bun.spawn([binary, "ask", "--json", "--yolo", "Inspect sub turn 1."], {
        cwd: ws,
        env,
        stdout: "pipe",
        stderr: "pipe",
      });
      const [exit1, out1] = await Promise.all([turn1.exited, new Response(turn1.stdout).text()]);
      expect(exit1).toBe(0);
      const sessionId = (JSON.parse(out1.trim()) as { session_id: string }).session_id;
      expect(sessionId).toBeTruthy();

      const raw1 = rawByCall.get("sh_1") ?? "";
      expect(raw1).toContain("<scoped-rules ");
      expect(raw1).toContain("fx wrote this line, not the repository:");
      expect(() => JSON.parse(raw1)).toThrow();
      expect(parsedByCall.get("sh_1")).toMatchObject({ state: "completed", exit_code: 0, output_delta: "ok1" });

      turn = 2;
      step = 0;
      const turn2 = Bun.spawn([binary, "ask", "--json", "--yolo", "--resume", sessionId, "Inspect sub turn 2."], {
        cwd: ws,
        env,
        stdout: "pipe",
        stderr: "pipe",
      });
      expect(await turn2.exited).toBe(0);

      const raw2 = rawByCall.get("sh_2") ?? "";
      expect(raw2).toContain("<scoped-rules-reminder ");
      expect(() => JSON.parse(raw2)).toThrow();
      expect(parsedByCall.get("sh_2")).toMatchObject({ state: "completed", exit_code: 0, output_delta: "ok2" });
    } finally {
      gw.stop();
      rmSync(root, { recursive: true, force: true });
    }
  }, 45_000);

  test("parseShellResult and tryParseShellResult handle plain-header snapshots and reject JSON", () => {
    const withNotes =
      "state=completed exit_code=0 duration_ms=12 truncated handle=fx-command-replay-1.bin\n" +
      "notice: line one\nnotice: line two\noutput:\n" +
      "state=completed exit_code=99\noutput:\nbody\n\n" +
      "<fx-context-update>date_utc: 2026-12-29</fx-context-update>";
    expect(parseShellResult({ type: "text", value: withNotes })).toEqual({
      state: "completed",
      exit_code: 0,
      duration_ms: 12,
      output_truncated: true,
      full_output_handle: "fx-command-replay-1.bin",
      notice: "line one\nline two",
      output_delta: "state=completed exit_code=99\noutput:\nbody",
    });
    expect(parseShellResult("state=completed exit_code=0 duration_ms=1")).toEqual({
      state: "completed",
      exit_code: 0,
      duration_ms: 1,
      output_delta: "",
    });
    expect(tryParseShellResult('{"state":"completed","exit_code":0}')).toBeNull();
    expect(tryParseShellResult("state=completed\n\n")).toBeNull();
    expect(tryParseShellResult("state=completed\n\noutput:\nhi")).toBeNull();
    expect(tryParseShellResult("state=completed\nnotice: a\n\noutput:\nhi")).toBeNull();
    expect(tryParseShellResult("state=completed\nnotice: a\n\nnotice: b\noutput:\nhi")).toBeNull();
    expect(tryParseShellResult("state=completed\noutput:")).toBeNull();
    expect(tryParseShellResult("state=completed\noutput:\n")).toBeNull();
    expect(tryParseShellResult("exit_code=0 state=completed")).toBeNull();
  });
});
