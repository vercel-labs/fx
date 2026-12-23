import { describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  binary,
  contentText,
  parseToolResultJson,
  stripCarriedContextNotes,
  targetHelpers,
  testEnvironment,
} from "./context";

describe("parseToolResultJson", () => {
  test("strips carried context updates and rule blocks while preserving escaped tool data", () => {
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
    // Genuine non-JSON (such as an HTML error page) still fails JSON.parse.
    expect(() => parseToolResultJson({ type: "text", value: "<html>500 Internal Server Error</html>" })).toThrow();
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
            parsed = parseToolResultJson(part.output);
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
      expect(() => JSON.parse(rawOutput)).toThrow("Unrecognized token '<'");
      expect(parsed).not.toBeNull();
      expect(parsed!.state).toBe("completed");
      expect(parsed!.exit_code).toBe(0);
    } finally {
      gw.stop();
      rmSync(root, { recursive: true, force: true });
    }
  }, 30_000);
});
