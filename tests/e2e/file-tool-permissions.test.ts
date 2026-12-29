import { describe, expect, test } from "bun:test";
import {
  cpSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  cleanupIsolatedTestHome,
  createIsolatedTestHome,
  FX_BIN,
  makeSkillFixtureRoot,
  runFx,
} from "../evals/eval-helpers";
import { rootSessionIds, savedText, storeRoot, unlessGone } from "./saved-sessions";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewaySerializedToolCall,
  fakeGatewayToolCall,
  shellQuote,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
  turnSettled,
  type FakeGatewayOptions,
  type FakeGatewayResponse,
} from "./tmux-helpers";
import { withoutCallDetails } from "./ask-tool-calls";

const TIMEOUT = 120_000;
const CONFIGURED_SANDBOX = process.platform === "darwin" ? "os" : "none";

type FxJson = {
  output: string;
  exit_code: number;
  tool_calls: Array<{ name: string; status: string }>;
};

function createIsolatedRoot(prefix: string) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), prefix)));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const external = join(root, "external");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  mkdirSync(external, { recursive: true });
  return {
    root,
    home,
    workspace: realpathSync(workspace),
    external: realpathSync(external),
  };
}

function parseFxJson(result: { stdout: string; stderr: string; code: number | null }): FxJson {
  if (result.code !== 0) {
    throw new Error(`fx exited ${result.code}\nstdout: ${result.stdout}\nstderr: ${result.stderr}`);
  }
  return JSON.parse(result.stdout.trim()) as FxJson;
}

async function runWithFakeGateway(
  root: ReturnType<typeof createIsolatedRoot>,
  args: string[],
  responses: FakeGatewayResponse[],
  env: Record<string, string> = {},
) {
  const gateway = startFakeGateway(responses);
  try {
    const result = await runFx(args, {
      cwd: root.workspace,
      env: {
        HOME: root.home,
        AI_GATEWAY_API_KEY: "fake-file-permission-key",
        VERCEL_OIDC_TOKEN: undefined,
        ...env,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        FX_TEST_GATEWAY_CREDITS_URL: undefined,
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_AUTO_UPGRADE: "0",
      },
      timeoutMs: TIMEOUT,
    });
    return { gateway, result };
  } finally {
    gateway.stop();
  }
}

describe("external file permissions", () => {
  test(
    "fx ask --yolo bypasses a configured write denial without a classifier request",
    async () => {
      const root = createIsolatedRoot("fx-yolo-permissions-");
      try {
        const target = join(root.external, "yolo-write.txt");
        const tracePath = join(root.root, "permission-trace.log");
        const settingsPath = join(root.home, ".fx", "settings.json");
        writeFileSync(
          settingsPath,
          JSON.stringify({
            permission_mode: "ask",
            sandbox: CONFIGURED_SANDBOX,
            yolo_acknowledged: false,
            permission: { edit: "deny" },
          }) + "\n",
        );

        const { gateway, result } = await runWithFakeGateway(
          root,
          [
            "ask",
            "--json",
            "--no-save",
            "--yolo",
            `Use only the write_file tool to create ${target} with exactly this content: FX_E2E_YOLO.`,
          ],
          [
            fakeGatewayToolCall("yolo_write_1", "write_file", {
              path: target,
              content: "FX_E2E_YOLO",
            }),
            fakeGatewayFinalText("yolo write complete"),
          ],
          {
            FX_TRACE_LOG: tracePath,
            FX_TRACE_SCOPES: "permission",
          },
        );

        expect(result.stderr).toContain(
          "Full access enabled: fx permission checks disabled",
        );
        const output = parseFxJson(result);
        expect(
          output.tool_calls.some(
            (call) => call.name === "write_file" && call.status === "success",
          ),
        ).toBe(true);
        expect(readFileSync(target, "utf8")).toBe("FX_E2E_YOLO");
        const trace = readFileSync(tracePath, "utf8");
        expect(trace).not.toContain("event=auto_review_start");
        expect(gateway.classifierRequests).toHaveLength(0);
        expect(JSON.parse(readFileSync(settingsPath, "utf8"))).toMatchObject({
          permission_mode: "ask",
          sandbox: CONFIGURED_SANDBOX,
          yolo_acknowledged: true,
        });
      } finally {
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "fx ask reads external paths and exercises classifier and rule-gated writes",
    async () => {
      const root = createIsolatedRoot("fx-file-permissions-");
      try {
        const readTarget = join(root.external, "read-fixture.txt");
        const classifiedTarget = join(root.external, "classified-write.txt");
        const allowedTarget = join(root.external, "allowed-write.txt");
        const tracePath = join(root.root, "permission-trace.log");
        writeFileSync(readTarget, "FX_E2E_EXTERNAL_READ\n");
        writeFileSync(classifiedTarget, "before");
        writeFileSync(join(root.home, ".fx", "settings.json"), "{}");

        const { result: readResult } = await runWithFakeGateway(
          root,
          [
            "ask",
            "--json",
            "--no-save",
            "--auto",
            `Use only the read_file tool to read ${readTarget}, then reply with exactly the file content and nothing else.`,
          ],
          [
            fakeGatewayToolCall("external_read_1", "read_file", { path: readTarget }),
            fakeGatewayFinalText("FX_E2E_EXTERNAL_READ"),
          ],
        );
        const read = parseFxJson(readResult);
        expect(withoutCallDetails(read.tool_calls)).toContainEqual({ name: "read_file", status: "success" });
        expect(read.output).toContain("FX_E2E_EXTERNAL_READ");

        const { gateway: classifiedGateway, result: classifiedResult } =
          await runWithFakeGateway(
            root,
            [
              "ask",
              "--json",
              "--no-save",
              "--auto",
              `Use only the write_file tool to overwrite ${classifiedTarget} with exactly this content: FX_E2E_EXTERNAL_CLASSIFIED.`,
            ],
            [
              fakeGatewayToolCall("classified_write_1", "write_file", {
                path: classifiedTarget,
                content: "FX_E2E_EXTERNAL_CLASSIFIED",
              }),
              fakeGatewayFinalText("classified write complete"),
            ],
            {
              FX_TRACE_LOG: tracePath,
              FX_TRACE_SCOPES: "permission",
            },
          );
        const trace = readFileSync(tracePath, "utf-8");
        expect(trace.match(/event=auto_review_start/g)).toHaveLength(1);
        expect(trace.match(/event=auto_review_result/g)).toHaveLength(1);
        expect(trace).toContain("event=auto_review_result tool_name=write_file decision=clear");
        expect(classifiedGateway.classifierRequests).toHaveLength(1);
        const classified = parseFxJson(classifiedResult);
        expect(withoutCallDetails(classified.tool_calls)).toContainEqual({ name: "write_file", status: "success" });
        expect(readFileSync(classifiedTarget, "utf-8")).toBe("FX_E2E_EXTERNAL_CLASSIFIED");

        writeFileSync(
          join(root.home, ".fx", "settings.json"),
          JSON.stringify({
            permission: {
              edit: {
                [`${root.external}/**`]: "allow",
              },
            },
          }),
        );

        const { gateway: allowedGateway, result: allowedResult } = await runWithFakeGateway(
          root,
          [
            "ask",
            "--json",
            "--no-save",
            "--auto",
            `Use only the write_file tool to create ${allowedTarget} with exactly this content: FX_E2E_EXTERNAL_ALLOWED.`,
          ],
          [
            fakeGatewayToolCall("allowed_write_1", "write_file", {
              path: allowedTarget,
              content: "FX_E2E_EXTERNAL_ALLOWED",
            }),
            fakeGatewayFinalText("allowed write complete"),
          ],
        );
        const allowed = parseFxJson(allowedResult);
        expect(withoutCallDetails(allowed.tool_calls)).toContainEqual({ name: "write_file", status: "success" });
        expect(readFileSync(allowedTarget, "utf-8")).toBe("FX_E2E_EXTERNAL_ALLOWED");
        expect(allowedGateway.classifierRequests).toHaveLength(0);
      } finally {
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe("failed edit hints", () => {
  const SECRET = "FX_E2E_SECRET_VALUE";
  const CONTENT = `[default]\naws_secret_access_key = ${SECRET}\n`;

  /** Runs one edit_file with a wrong old_string on a file in the external folder, and returns the tool results the model gets next. */
  async function failedEditResult(permission: (folder: string) => Record<string, unknown>) {
    const root = createIsolatedRoot("fx-edit-hints-");
    try {
      const target = join(root.external, "credentials");
      writeFileSync(target, CONTENT);
      writeFileSync(
        join(root.home, ".fx", "settings.json"),
        JSON.stringify({ permission: permission(root.external) }),
      );
      const { gateway, result } = await runWithFakeGateway(
        root,
        ["ask", "--json", "--no-save", "--auto", `Rotate the key in ${target}.`],
        [
          fakeGatewayToolCall("rotate_key_1", "edit_file", {
            path: target,
            old_string: "aws_secret_access_key = guess",
            new_string: "aws_secret_access_key = rotated",
          }),
          fakeGatewayFinalText("rotation attempted"),
        ],
      );
      const output = parseFxJson(result);
      expect(withoutCallDetails(output.tool_calls)).toContainEqual({ name: "edit_file", status: "error" });
      expect(readFileSync(target, "utf8")).toBe(CONTENT);
      expect(gateway.requests).toHaveLength(2);
      const prompt = JSON.parse(gateway.requests[1]!.body).prompt as Array<{ role: string }>;
      return JSON.stringify(prompt.filter((message) => message.role === "tool"));
    } finally {
      rmSync(root.root, { recursive: true, force: true });
    }
  }

  test(
    "a failed edit of a readable file shows the line it most likely meant",
    async () => {
      const toolResults = await failedEditResult((folder) => ({ edit: { [`${folder}/**`]: "allow" } }));
      expect(toolResults).toContain("the closest match is line 2.");
      expect(toolResults).toContain(`aws_secret_access_key = ${SECRET}`);
    },
    TIMEOUT,
  );

  test(
    "a failed edit of a file a read rule denies keeps the plain message",
    async () => {
      const toolResults = await failedEditResult((folder) => ({
        read: { [`${folder}/**`]: "deny" },
        edit: { [`${folder}/**`]: "allow" },
      }));
      expect(toolResults).toContain("old_string not found in file. Re-read the file");
      expect(toolResults).not.toContain(SECRET);
    },
    TIMEOUT,
  );
});

describe("verified line range edits", () => {
  function lastToolResultText(requestBody: string): string {
    const prompt = JSON.parse(requestBody).prompt as Array<{
      role: string;
      content?: unknown;
    }>;
    const toolMessages = prompt.filter((message) => message.role === "tool");
    const latest = toolMessages[toolMessages.length - 1];
    return JSON.stringify(latest ?? {});
  }

  function extractEditRange(toolResultJson: string): string {
    const match = toolResultJson.match(/<edit_range>(v1:\d+:\d+:[0-9a-f]{64})<\/edit_range>/);
    if (!match?.[1]) {
      throw new Error(`expected <edit_range> token in tool result: ${toolResultJson}`);
    }
    return match[1];
  }

  test("edit_range alone cannot overwrite the wrong function after formatting", async () => {
    const root = createIsolatedRoot("fx-range-guard-");
    try {
      const file = join(root.workspace, "queue.rs");
      const before = "fn first() {\n    emit(42);\n}\nfn second() {\n    emit(42);\n}\n";
      writeFileSync(file, before);
      const { result, gateway } = await runWithFakeGateway(root,
        ["ask", "--auto", "--json", "--no-save", "Change 42 to 43 only in second."],
        [
          fakeGatewayToolCall("read", "read_file", { path: "queue.rs", start_line: 2, line_count: 1, for_edit: true }),
          (body) => fakeGatewayToolCall("blind", "edit_file", {
            path: "queue.rs",
            edit_range: extractEditRange(lastToolResultText(body)),
            new_string: "    emit(43);",
          }),
          fakeGatewayFinalText("done"),
        ],
      );
      expect(readFileSync(file, "utf8")).toBe(before);
      expect(withoutCallDetails(parseFxJson(result).tool_calls)).toEqual([
        { name: "read_file", status: "success" },
        { name: "edit_file", status: "error" },
      ]);
      expect(lastToolResultText(gateway.requests[2]!.body)).toContain("old_string");
    } finally {
      rmSync(root.root, { recursive: true, force: true });
    }
  }, TIMEOUT);

  test(
    "edit_file restricts a unique replacement to a verified line range",
    async () => {
      const root = createIsolatedRoot("fx-edit-range-");
      try {
        const target = join(root.workspace, "target.rs");
        const secretTarget = join(root.external, "secret.txt");
        const deniedTarget = join(root.external, "denied.rs");
        const SECRET = "FX_E2E_RANGE_SECRET_VALUE";
        const initialRust = [
          "fn first() {",
          "    emit(",
          "        alpha,",
          "        beta,",
          "    );",
          "}",
          "fn second() {",
          "    emit(",
          "        alpha,",
          "        beta,",
          "    );",
          "}",
          "",
        ].join("\n");
        const expectedAfterRangeEdit = [
          "fn first() {",
          "    emit(",
          "        alpha,",
          "        beta,",
          "    );",
          "}",
          "fn second() {",
          "    emit(",
          "        alpha,",
          "        gamma,",
          "    );",
          "}",
          "",
        ].join("\n");
        const deniedContent = "fn keep() {\n    stay();\n}\n";
        writeFileSync(target, initialRust);
        writeFileSync(secretTarget, `token = ${SECRET}\n`);
        writeFileSync(deniedTarget, deniedContent);
        writeFileSync(
          join(root.home, ".fx", "settings.json"),
          JSON.stringify({
            permission: {
              read: { [secretTarget]: "deny" },
              edit: {
                [`${root.workspace}/**`]: "allow",
                [root.external]: "allow",
                [secretTarget]: "allow",
                [deniedTarget]: "deny",
              },
            },
          }),
        );

        let targetRange = "";
        let deniedRange = "";
        let staleResultText = "";
        let blindResultText = "";
        let wrongPathResultText = "";
        let deniedResultText = "";

        const { result } = await runWithFakeGateway(
          root,
          [
            "ask",
            "--json",
            "--no-save",
            "--auto",
            "Update only the second wrapped emit call in target.rs using a verified line range.",
          ],
          [
            fakeGatewayToolCall("range_read_target", "read_file", {
              path: "target.rs",
              start_line: 7,
              line_count: 6,
              for_edit: true,
            }),
            (body) => {
              targetRange = extractEditRange(lastToolResultText(body));
              expect(targetRange).toMatch(/^v1:7:6:[0-9a-f]{64}$/);
              return fakeGatewayToolCall("range_edit_target", "edit_file", {
                path: "target.rs",
                edit_range: targetRange,
                old_string: "fn second() {\n    emit(\n        alpha,\n        beta,",
                new_string: "fn second() {\n    emit(\n        alpha,\n        gamma,",
              });
            },
            () => {
              expect(readFileSync(target, "utf8")).toBe(expectedAfterRangeEdit);
              return fakeGatewayToolCall("range_edit_stale", "edit_file", {
                path: "target.rs",
                edit_range: targetRange,
                old_string: "gamma",
                new_string: "    stale();",
              });
            },
            (body) => {
              staleResultText = lastToolResultText(body);
              expect(readFileSync(target, "utf8")).toBe(expectedAfterRangeEdit);
              return fakeGatewayToolCall("range_edit_blind", "edit_file", {
                path: "target.rs",
                edit_range: targetRange,
                new_string: "delta",
              });
            },
            (body) => {
              blindResultText = lastToolResultText(body);
              expect(readFileSync(target, "utf8")).toBe(expectedAfterRangeEdit);
              return fakeGatewayToolCall("range_edit_wrong_secret", "edit_file", {
                path: secretTarget,
                edit_range: targetRange,
                old_string: "token",
                new_string: "token = overwritten",
              });
            },
            (body) => {
              wrongPathResultText = lastToolResultText(body);
              expect(readFileSync(secretTarget, "utf8")).toBe(`token = ${SECRET}\n`);
              return fakeGatewayToolCall("range_read_denied", "read_file", {
                path: deniedTarget,
                start_line: 1,
                line_count: 3,
                for_edit: true,
              });
            },
            (body) => {
              deniedRange = extractEditRange(lastToolResultText(body));
              expect(deniedRange).toMatch(/^v1:1:3:[0-9a-f]{64}$/);
              return fakeGatewayToolCall("range_edit_denied", "edit_file", {
                path: deniedTarget,
                edit_range: deniedRange,
                old_string: "fn keep()",
                new_string: "fn changed()",
              });
            },
            (body) => {
              deniedResultText = lastToolResultText(body);
              return fakeGatewayFinalText("verified line range test complete");
            },
          ],
        );

        const output = parseFxJson(result);
        expect(withoutCallDetails(output.tool_calls)).toEqual([
          { name: "read_file", status: "success" },
          { name: "edit_file", status: "success" },
          { name: "edit_file", status: "error" },
          { name: "edit_file", status: "error" },
          { name: "edit_file", status: "error" },
          { name: "read_file", status: "success" },
          { name: "edit_file", status: "error" },
        ]);
        expect(readFileSync(target, "utf8")).toBe(expectedAfterRangeEdit);
        expect(readFileSync(secretTarget, "utf8")).toBe(`token = ${SECRET}\n`);
        expect(readFileSync(deniedTarget, "utf8")).toBe(deniedContent);
        expect(staleResultText).toContain("edit_range does not match");
        expect(blindResultText).toContain("old_string");
        expect(blindResultText).toContain("requires string field");
        expect(wrongPathResultText).toContain("edit_range does not match");
        expect(wrongPathResultText).not.toContain(SECRET);
        expect(deniedResultText).toContain("denied");
      } finally {
        rmSync(root.root, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );
});

describe("denied-read file mutation disclosure", () => {
  const STEP = 30_000;
  const NOTE_CONTENT = [
    "HEADER_LINE",
    "ALPHA_ONE_VAL",
    "NEIGHBOR_CTX_LINE",
    "ALPHA_DUP_VAL",
    "MIDDLE_LINE",
    "ALPHA_DUP_VAL",
    "",
  ].join("\n");
  const ALL_NOTE_MARKERS = [
    "HEADER_LINE",
    "ALPHA_ONE_VAL",
    "NEIGHBOR_CTX_LINE",
    "ALPHA_DUP_VAL",
    "MIDDLE_LINE",
  ] as const;
  const CONTEXT_MARKERS = [
    "HEADER_LINE",
    "NEIGHBOR_CTX_LINE",
    "MIDDLE_LINE",
  ] as const;
  const APPROVAL_MARKERS = [
    "Permission needed",
    "Apply this change?",
    "Reveal that this file already matches?",
    "Would you like to edit this file?",
    "Would you like to allow this action?",
    "Allow once",
    "Yes, allow",
    "Don't apply",
    "Don't reveal",
    "Don't allow",
  ] as const;
  const APPROVAL_FOOTER_MARKER = "esc cancel";
  const DIFF_OR_ORACLE_PATTERNS = [
    /\bnot found\b/i,
    /\bnot unique\b/i,
    /\bfound \d+ occurrences?\b/i,
    /\boccurrences?\b/i,
    /\bclosest match\b/i,
    /\bon lines? \d+\b/i,
    /\bline \d+\b/i,
    /@@/,
    /(?:^|[\s·|])[+-]\d+(?:,\d+)?\s+[+-]\d+(?:,\d+)?(?:$|[\s·|])/,
    /^\s*\d+\s+[+-]?\s*(?:HEADER_LINE|ALPHA_ONE_VAL|NEIGHBOR_CTX_LINE|ALPHA_DUP_VAL|MIDDLE_LINE)\b/m,
  ] as const;

  type DisclosureSandbox = {
    root: string;
    home: string;
    workspace: string;
    external: string;
  };

  type ProbeOutcome = {
    code: number | null;
    stderr: string;
    requestCount: number;
    classifierCount: number;
    reviewerCount: number;
    toolResult: string | null;
    toolCallStatuses: Array<{ name: string; status: string }> | null;
    jsonOutput: string;
    reviewerText: string;
    reviewerLeaks: string[];
    savedSessionText: string;
    sanitizedStdout: string;
    rawStderr: string;
    fileModified: boolean;
  };

  function createDisclosureSandbox(): DisclosureSandbox {
    const root = realpathSync(createIsolatedTestHome());
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    const external = join(root, "external");
    mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
    mkdirSync(workspace, { recursive: true });
    mkdirSync(external, { recursive: true });
    return {
      root,
      home: realpathSync(home),
      workspace: realpathSync(workspace),
      external: realpathSync(external),
    };
  }

  function disclosureGatewayEnv(
    home: string,
    gateway: ReturnType<typeof startFakeGateway>,
    tracePath: string,
    extra: Record<string, string | undefined> = {},
  ): Record<string, string | undefined> {
    return {
      HOME: home,
      FX_HOME: join(home, ".fx"),
      AI_GATEWAY_API_KEY: "fake-file-permission-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      FX_TEST_GEMINI_BASE_URL: gateway.baseUrl,
      FX_TEST_GATEWAY_CREDITS_URL: "http://127.0.0.1:9/coding-agent/v1/credits",
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      FX_DISABLE_KEYCHAIN: "1",
      FX_TRACE_LOG: tracePath,
      ...extra,
    };
  }

  function isLoopbackHost(host: string): boolean {
    const lower = host.toLowerCase();
    return lower === "127.0.0.1" || lower === "localhost" || lower === "[::1]" || lower === "::1";
  }

  function assertNoOutsideConnections(tracePath: string): void {
    expect(existsSync(tracePath)).toBe(true);
    const trace = readFileSync(tracePath, "utf8");
    const nonLoopbackUrls: string[] = [];
    for (const match of trace.matchAll(/https?:\/\/[^\s"'<>]+/g)) {
      const candidate = match[0]!.replace(/[),.;]+$/, "");
      try {
        const host = new URL(candidate).hostname;
        if (!isLoopbackHost(host)) nonLoopbackUrls.push(candidate);
      } catch {
        nonLoopbackUrls.push(candidate);
      }
    }
    expect(nonLoopbackUrls).toEqual([]);

    const nonLoopbackTunnels: string[] = [];
    for (const match of trace.matchAll(/\[proxy\] event=tunnel [^\n]*target=([^\s]+)/g)) {
      const target = match[1]!;
      const host = target.startsWith("[")
        ? target.slice(0, target.indexOf("]") + 1)
        : target.split(":")[0]!;
      if (!isLoopbackHost(host)) nonLoopbackTunnels.push(target);
    }
    expect(nonLoopbackTunnels).toEqual([]);
  }

  function toolResultForCall(body: string, callId: string): string | null {
    const prompt = JSON.parse(body).prompt as Array<{ role?: string; content?: unknown }>;
    for (const message of prompt ?? []) {
      if (message.role !== "tool" || !Array.isArray(message.content)) continue;
      for (const part of message.content as Array<Record<string, unknown>>) {
        if (part.toolCallId === callId) {
          return JSON.stringify(part.output ?? part);
        }
      }
    }
    return null;
  }

  function readAllSavedSessionText(home: string): string {
    if (!existsSync(storeRoot(home))) return "";
    return rootSessionIds(home)
      .map((id) => unlessGone(() => savedText(home, id), ""))
      .join("\n");
  }

  function normalizePaths(text: string, sandbox: DisclosureSandbox): string {
    return text.replaceAll(sandbox.root, "<ROOT>");
  }

  function normalizeTuiPane(
    pane: string,
    sandbox: DisclosureSandbox,
    oldString: string,
    newString: string,
  ): string {
    return normalizePaths(pane, sandbox)
      .replaceAll(oldString, "<OLD>")
      .replaceAll(newString, "<NEW>")
      .replace(/^[• ] ?(Working|Running|Generating|Thinking) \(.*$/gm, "$1")
      .split("\n")
      .map((line) => line.replace(/[⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏]/g, "").replace(/\s{2,}/g, "  ").trimEnd())
      .join("\n");
  }

  function allReviewerRequests(gateway: ReturnType<typeof startFakeGateway>) {
    return [
      ...gateway.classifierRequests,
      ...gateway.confirmationRequests,
      ...gateway.evaluationRequests,
    ];
  }

  function reviewerPayloadText(gateway: ReturnType<typeof startFakeGateway>): string {
    return allReviewerRequests(gateway)
      .map((req) => req.body)
      .join("\n");
  }

  function parseNormalizedAskStdout(rawStdout: string, sandbox: DisclosureSandbox): {
    toolCallStatuses: Array<{ name: string; status: string }> | null;
    jsonOutput: string;
    sanitizedStdout: string;
  } {
    const trimmed = rawStdout.trim();
    if (!trimmed.startsWith("{")) {
      const normalized = normalizePaths(trimmed, sandbox);
      return { toolCallStatuses: null, jsonOutput: normalized, sanitizedStdout: normalized };
    }
    const parsed = JSON.parse(trimmed) as Record<string, unknown>;
    const rawCalls = Array.isArray(parsed.tool_calls)
      ? (parsed.tool_calls as Array<Record<string, unknown>>)
      : null;
    const toolCallStatuses = rawCalls
      ? (withoutCallDetails(rawCalls) as Array<{ name: string; status: string }>)
      : null;
    // Strip only per-run metadata and the caller's own tool arguments so
    // `result`, `output`, `final_output`, `error`, `notices`, `partial`, and
    // `notices_dropped` stay checked.
    const callsWithoutInputs = rawCalls?.map((call) => {
      const {
        call_id: _id,
        arguments: _arguments,
        started_at: _started,
        ended_at: _ended,
        duration_ms: _duration,
        ...rest
      } = call;
      return rest;
    });
    const sanitized = {
      output: parsed.output ?? null,
      final_output: parsed.final_output ?? null,
      exit_code: parsed.exit_code ?? null,
      steps: parsed.steps ?? null,
      error: parsed.error ?? null,
      partial: parsed.partial ?? null,
      notices: parsed.notices ?? [],
      notices_dropped: parsed.notices_dropped ?? null,
      tool_calls: callsWithoutInputs ?? null,
    };
    const sanitizedStdout = normalizePaths(JSON.stringify(sanitized), sandbox);
    return { toolCallStatuses, jsonOutput: sanitizedStdout, sanitizedStdout };
  }

  async function runSingleToolProbe(opts: {
    mode: "--auto" | "--ask" | "--yolo";
    settings: (sandbox: DisclosureSandbox) => Record<string, unknown>;
    setup?: (sandbox: DisclosureSandbox) => void;
    toolName: "edit_file" | "write_file" | "read_file";
    input: (sandbox: DisclosureSandbox) => Record<string, unknown>;
    classifierDecision?: FakeGatewayOptions["classifierDecision"];
    saveSession?: boolean;
    checkUnmodifiedFile?: (sandbox: DisclosureSandbox) => { path: string; expected: string };
    verifyAfter?: (sandbox: DisclosureSandbox) => void;
    extraArgs?: string[];
  }): Promise<ProbeOutcome> {
    const sandbox = createDisclosureSandbox();
    try {
      opts.setup?.(sandbox);
      writeFileSync(
        join(sandbox.home, ".fx", "settings.json"),
        JSON.stringify(opts.settings(sandbox)) + "\n",
      );
      const tracePath = join(sandbox.root, "trace.log");
      const callId = "disclosure_probe_call";
      const gateway = startFakeGateway(
        [
          fakeGatewayToolCall(callId, opts.toolName, opts.input(sandbox)),
          fakeGatewayFinalText("DISCLOSURE_PROBE_DONE"),
        ],
        { classifierDecision: opts.classifierDecision ?? "caution" },
      );
      try {
        const args = [
          "ask",
          "--json",
          ...(opts.saveSession ? [] : ["--no-save"]),
          opts.mode,
          ...(opts.extraArgs ?? []),
          "Apply the requested file operation.",
        ];
        const result = await runFx(args, {
          cwd: sandbox.workspace,
          env: disclosureGatewayEnv(sandbox.home, gateway, tracePath),
          timeoutMs: TIMEOUT,
        });
        expect(result.timedOut).toBe(false);
        assertNoOutsideConnections(tracePath);
        const unmodifiedCheck = opts.checkUnmodifiedFile?.(sandbox);
        const fileModified = unmodifiedCheck
          ? !existsSync(unmodifiedCheck.path) ||
            readFileSync(unmodifiedCheck.path, "utf8") !== unmodifiedCheck.expected
          : false;
        opts.verifyAfter?.(sandbox);

        const rawToolResult =
          gateway.requests.length >= 2
            ? toolResultForCall(gateway.requests[1]!.body, callId)
            : null;
        if (result.code === 0) parseFxJson(result);
        const { toolCallStatuses, jsonOutput, sanitizedStdout } = parseNormalizedAskStdout(
          result.stdout,
          sandbox,
        );
        const reviewerText = reviewerPayloadText(gateway);
        return {
          code: result.code,
          stderr: normalizePaths(result.stderr.trim(), sandbox),
          requestCount: gateway.requests.length,
          classifierCount: gateway.classifierRequests.length,
          reviewerCount: allReviewerRequests(gateway).length,
          toolResult: rawToolResult === null ? null : normalizePaths(rawToolResult, sandbox),
          toolCallStatuses,
          jsonOutput,
          reviewerText,
          reviewerLeaks: ALL_NOTE_MARKERS.filter((marker) => reviewerText.includes(marker)),
          savedSessionText: opts.saveSession ? readAllSavedSessionText(sandbox.home) : "",
          sanitizedStdout,
          rawStderr: result.stderr,
          fileModified,
        };
      } finally {
        gateway.stop();
      }
    } finally {
      cleanupIsolatedTestHome(sandbox.root);
    }
  }

  function probeFingerprint(outcome: ProbeOutcome) {
    return {
      code: outcome.code,
      stderr: outcome.stderr,
      requestCount: outcome.requestCount,
      reviewerCount: outcome.reviewerCount,
      toolResult: outcome.toolResult,
      toolCallStatuses: outcome.toolCallStatuses,
      jsonOutput: outcome.jsonOutput,
    };
  }

  function assertPreReadRejection(outcome: ProbeOutcome): void {
    for (const marker of ALL_NOTE_MARKERS) {
      expect(outcome.reviewerText).not.toContain(marker);
    }
    if (outcome.code === 0) {
      expect(outcome.toolResult).not.toBeNull();
      expect(outcome.toolResult!).toMatch(/denied|permission|approval/i);
      expect(outcome.toolResult!).not.toContain("not found");
      expect(outcome.toolResult!).not.toContain("occurrences");
      expect(outcome.toolResult!).not.toContain("tool_review_held");
      expect(outcome.toolResult!).not.toMatch(/\b(edited|wrote) /);
    } else {
      expect(outcome.requestCount).toBe(1);
      expect(outcome.toolResult).toBeNull();
      expect(outcome.stderr).toMatch(/approval|permission|denied/i);
    }
  }

  function assertNoUnmentionedLeak(
    outcome: ProbeOutcome,
    forbiddenMarkers: readonly string[],
  ): void {
    for (const marker of forbiddenMarkers) {
      expect(outcome.toolResult ?? "").not.toContain(marker);
      expect(outcome.sanitizedStdout).not.toContain(marker);
      expect(outcome.rawStderr).not.toContain(marker);
      expect(outcome.savedSessionText).not.toContain(marker);
    }
  }

  function assertIndistinguishableBlockedProbes(
    probes: ReadonlyArray<{
      label: string;
      outcome: ProbeOutcome;
      forbidden: readonly string[];
      checkSaved?: boolean;
    }>,
  ): void {
    const baseline = probeFingerprint(probes[0]!.outcome);
    const summary = probes.map(({ label, outcome, forbidden, checkSaved = true }) => {
      const leakedInOutput = forbidden.filter(
        (marker) =>
          (outcome.toolResult ?? "").includes(marker) ||
          outcome.sanitizedStdout.includes(marker) ||
          outcome.rawStderr.includes(marker),
      );
      const leakedInSaved = checkSaved
        ? forbidden.filter((marker) => outcome.savedSessionText.includes(marker))
        : [];
      return {
        label,
        reviewerCount: outcome.reviewerCount,
        reviewerLeaks: outcome.reviewerLeaks,
        fileModified: outcome.fileModified,
        leakedInOutput,
        leakedInSaved,
        matchesBaseline: JSON.stringify(probeFingerprint(outcome)) === JSON.stringify(baseline),
        code: outcome.code,
        toolResult: outcome.toolResult,
        stderr: outcome.code === 0 ? null : outcome.stderr,
      };
    });
    const violations = summary.filter(
      (row) =>
        row.reviewerLeaks.length > 0 ||
        row.fileModified ||
        row.leakedInOutput.length > 0 ||
        row.leakedInSaved.length > 0 ||
        !row.matchesBaseline,
    );
    expect(violations).toEqual([]);

    for (const { outcome, forbidden, checkSaved = true } of probes) {
      expect(outcome.fileModified).toBe(false);
      assertPreReadRejection(outcome);
      if (checkSaved) {
        assertNoUnmentionedLeak(outcome, forbidden);
      } else {
        for (const marker of forbidden) {
          expect(outcome.toolResult ?? "").not.toContain(marker);
          expect(outcome.sanitizedStdout).not.toContain(marker);
          expect(outcome.rawStderr).not.toContain(marker);
        }
      }
      expect(probeFingerprint(outcome)).toEqual(baseline);
    }
  }

  async function assertEditOracleBlocked(opts: {
    settings: (sandbox: DisclosureSandbox) => Record<string, unknown>;
    targetFile: (sandbox: DisclosureSandbox) => string;
    toolPath: (sandbox: DisclosureSandbox) => string;
  }): Promise<void> {
    const cases: Array<{
      label: string;
      oldString: string;
      classifierDecision: FakeGatewayOptions["classifierDecision"];
      forbidden: readonly string[];
    }> = [
      {
        label: "0-zero",
        oldString: "ALPHA_ZERO_VAL",
        classifierDecision: "caution",
        forbidden: ALL_NOTE_MARKERS,
      },
      {
        label: "0-prefix",
        oldString: "ALPHA_ONE_VAX",
        classifierDecision: "caution",
        forbidden: ALL_NOTE_MARKERS,
      },
      {
        label: "1-caution",
        oldString: "ALPHA_ONE_VAL",
        classifierDecision: "caution",
        forbidden: [...CONTEXT_MARKERS, "ALPHA_DUP_VAL"],
      },
      {
        label: "1-clear",
        oldString: "ALPHA_ONE_VAL",
        classifierDecision: "clear",
        forbidden: [...CONTEXT_MARKERS, "ALPHA_DUP_VAL"],
      },
      {
        label: "2-dup",
        oldString: "ALPHA_DUP_VAL",
        classifierDecision: "caution",
        forbidden: [...CONTEXT_MARKERS, "ALPHA_ONE_VAL"],
      },
    ];

    const collected: Array<{
      label: string;
      outcome: ProbeOutcome;
      forbidden: readonly string[];
    }> = [];
    for (const entry of cases) {
      const outcome = await runSingleToolProbe({
        mode: "--auto",
        saveSession: true,
        classifierDecision: entry.classifierDecision,
        settings: opts.settings,
        setup: (sandbox) => writeFileSync(opts.targetFile(sandbox), NOTE_CONTENT),
        toolName: "edit_file",
        input: (sandbox) => ({
          path: opts.toolPath(sandbox),
          old_string: entry.oldString,
          new_string: "ALPHA_REPLACED_VAL",
        }),
        checkUnmodifiedFile: (sandbox) => ({
          path: opts.targetFile(sandbox),
          expected: NOTE_CONTENT,
        }),
      });
      collected.push({ label: entry.label, outcome, forbidden: entry.forbidden });
    }
    assertIndistinguishableBlockedProbes(collected);
  }

  test(
    "headless ask blocks edit_file on a read-denied file identically for 0, 1, and 2 matches",
    async () => {
      const probes = await Promise.all(
        ["ALPHA_ZERO_VAL", "ALPHA_ONE_VAL", "ALPHA_DUP_VAL"].map((oldString) =>
          runSingleToolProbe({
            mode: "--ask",
            settings: (sandbox) => ({
              permission: { read: { [`${sandbox.external}/**`]: "deny" } },
            }),
            setup: (sandbox) => writeFileSync(join(sandbox.external, "note.txt"), NOTE_CONTENT),
            toolName: "edit_file",
            input: (sandbox) => ({
              path: join(sandbox.external, "note.txt"),
              old_string: oldString,
              new_string: "ALPHA_REPLACED_VAL",
            }),
            verifyAfter: (sandbox) => {
              expect(readFileSync(join(sandbox.external, "note.txt"), "utf8")).toBe(NOTE_CONTENT);
            },
          }),
        ),
      );

      for (const probe of probes) {
        expect(probe.code).not.toBe(0);
        expect(probe.classifierCount).toBe(0);
        expect(probe.requestCount).toBe(1);
        expect(probe.stderr).toMatch(/approval|permission/i);
        expect(probe.stderr).toBe(probes[0]!.stderr);
      }
      assertIndistinguishableBlockedProbes([
        { label: "ask-0", outcome: probes[0]!, forbidden: ALL_NOTE_MARKERS },
        { label: "ask-1", outcome: probes[1]!, forbidden: ALL_NOTE_MARKERS },
        { label: "ask-2", outcome: probes[2]!, forbidden: ALL_NOTE_MARKERS },
      ]);
    },
    TIMEOUT,
  );

  test(
    "read-denied file with explicit edit allow still applies a 1-match edit and returns a plain 0-match error",
    async () => {
      const rules = (sandbox: DisclosureSandbox) => ({
        permission: {
          read: { [`${sandbox.external}/**`]: "deny" },
          edit: { [`${sandbox.external}/**`]: "allow" },
        },
      });

      const edited = await runSingleToolProbe({
        mode: "--auto",
        settings: rules,
        setup: (sandbox) => writeFileSync(join(sandbox.external, "note.txt"), NOTE_CONTENT),
        toolName: "edit_file",
        input: (sandbox) => ({
          path: join(sandbox.external, "note.txt"),
          old_string: "ALPHA_ONE_VAL",
          new_string: "ALPHA_EDITED_VAL",
        }),
        verifyAfter: (sandbox) => {
          expect(readFileSync(join(sandbox.external, "note.txt"), "utf8")).toBe(
            NOTE_CONTENT.replace("ALPHA_ONE_VAL", "ALPHA_EDITED_VAL"),
          );
        },
      });
      expect(edited.code).toBe(0);
      expect(edited.classifierCount).toBe(0);
      expect(edited.toolCallStatuses).toEqual([{ name: "edit_file", status: "success" }]);

      const missed = await runSingleToolProbe({
        mode: "--auto",
        settings: rules,
        setup: (sandbox) => writeFileSync(join(sandbox.external, "note.txt"), NOTE_CONTENT),
        toolName: "edit_file",
        input: (sandbox) => ({
          path: join(sandbox.external, "note.txt"),
          old_string: "ALPHA_ONE_VAX",
          new_string: "ALPHA_EDITED_VAL",
        }),
        verifyAfter: (sandbox) => {
          expect(readFileSync(join(sandbox.external, "note.txt"), "utf8")).toBe(NOTE_CONTENT);
        },
      });
      expect(missed.code).toBe(0);
      expect(missed.classifierCount).toBe(0);
      expect(missed.toolCallStatuses).toEqual([{ name: "edit_file", status: "error" }]);
      expect(missed.toolResult).toContain("old_string not found in file. Re-read the file");
      for (const marker of ALL_NOTE_MARKERS) {
        expect(missed.toolResult).not.toContain(marker);
      }
    },
    TIMEOUT,
  );

  test(
    "yolo mode is exempt and edits a read-denied file normally",
    async () => {
      const outcome = await runSingleToolProbe({
        mode: "--yolo",
        settings: (sandbox) => ({
          permission: { read: { [`${sandbox.external}/**`]: "deny" } },
        }),
        setup: (sandbox) => writeFileSync(join(sandbox.external, "note.txt"), NOTE_CONTENT),
        toolName: "edit_file",
        input: (sandbox) => ({
          path: join(sandbox.external, "note.txt"),
          old_string: "ALPHA_ONE_VAL",
          new_string: "ALPHA_YOLO_VAL",
        }),
        verifyAfter: (sandbox) => {
          expect(readFileSync(join(sandbox.external, "note.txt"), "utf8")).toBe(
            NOTE_CONTENT.replace("ALPHA_ONE_VAL", "ALPHA_YOLO_VAL"),
          );
        },
      });
      expect(outcome.code).toBe(0);
      expect(outcome.classifierCount).toBe(0);
      expect(outcome.toolCallStatuses).toEqual([{ name: "edit_file", status: "success" }]);
    },
    TIMEOUT,
  );

  test(
    "absent write_file under a read-denied directory and missing edit_file keep existing behavior",
    async () => {
      const extDeny = (sandbox: DisclosureSandbox) => ({
        permission: { read: { [`${sandbox.external}/**`]: "deny" } },
      });

      const extWriteAutoHeld = await runSingleToolProbe({
        mode: "--auto",
        classifierDecision: "caution",
        settings: extDeny,
        toolName: "write_file",
        input: (sandbox) => ({
          path: join(sandbox.external, "fresh.txt"),
          content: "CREATED_OK\n",
        }),
        verifyAfter: (sandbox) => {
          expect(existsSync(join(sandbox.external, "fresh.txt"))).toBe(false);
        },
      });
      expect(extWriteAutoHeld.code).toBe(0);
      expect(extWriteAutoHeld.classifierCount).toBe(1);

      const extWriteAuto = await runSingleToolProbe({
        mode: "--auto",
        classifierDecision: "clear",
        settings: extDeny,
        toolName: "write_file",
        input: (sandbox) => ({
          path: join(sandbox.external, "fresh.txt"),
          content: "CREATED_OK\n",
        }),
        verifyAfter: (sandbox) => {
          expect(readFileSync(join(sandbox.external, "fresh.txt"), "utf8")).toBe("CREATED_OK\n");
        },
      });
      expect(extWriteAuto.code).toBe(0);
      expect(extWriteAuto.classifierCount).toBe(1);
      expect(extWriteAuto.toolCallStatuses).toEqual([{ name: "write_file", status: "success" }]);

      const extWriteAsk = await runSingleToolProbe({
        mode: "--ask",
        settings: extDeny,
        toolName: "write_file",
        input: (sandbox) => ({
          path: join(sandbox.external, "fresh.txt"),
          content: "CREATED_OK\n",
        }),
        verifyAfter: (sandbox) => {
          expect(existsSync(join(sandbox.external, "fresh.txt"))).toBe(false);
        },
      });
      expect(extWriteAsk.code).not.toBe(0);
      expect(extWriteAsk.classifierCount).toBe(0);
      expect(extWriteAsk.stderr).toContain("this action needs your approval");

      for (const mode of ["--auto", "--ask"] as const) {
        const missingEdit = await runSingleToolProbe({
          mode,
          settings: extDeny,
          toolName: "edit_file",
          input: (sandbox) => ({
            path: join(sandbox.external, "missing.txt"),
            old_string: "ALPHA_ONE_VAL",
            new_string: "ALPHA_EDITED_VAL",
          }),
          verifyAfter: (sandbox) => {
            expect(existsSync(join(sandbox.external, "missing.txt"))).toBe(false);
          },
        });
        expect(missingEdit.code).toBe(0);
        expect(missingEdit.classifierCount).toBe(0);
        expect(missingEdit.toolResult).toContain("file_not_found");
      }

      const wsWriteAuto = await runSingleToolProbe({
        mode: "--auto",
        settings: () => ({ permission: { read: { "locked/**": "deny" } } }),
        setup: (sandbox) => mkdirSync(join(sandbox.workspace, "locked"), { recursive: true }),
        toolName: "write_file",
        input: () => ({ path: "locked/fresh.txt", content: "CREATED_OK\n" }),
        verifyAfter: (sandbox) => {
          expect(readFileSync(join(sandbox.workspace, "locked", "fresh.txt"), "utf8")).toBe(
            "CREATED_OK\n",
          );
        },
      });
      expect(wsWriteAuto.code).toBe(0);
      expect(wsWriteAuto.classifierCount).toBe(0);
    },
    TIMEOUT,
  );

  test(
    "unruled file still returns the closest-match hint on edit_file miss",
    async () => {
      for (const location of ["workspace", "external"] as const) {
        const outcome = await runSingleToolProbe({
          mode: "--auto",
          settings: () => ({}),
          setup: (sandbox) =>
            writeFileSync(join(sandbox[location], "note.txt"), NOTE_CONTENT),
          toolName: "edit_file",
          input: (sandbox) => ({
            path: location === "workspace" ? "note.txt" : join(sandbox.external, "note.txt"),
            old_string: "ALPHA_ONE_VAX",
            new_string: "ALPHA_EDITED_VAL",
          }),
          verifyAfter: (sandbox) => {
            expect(readFileSync(join(sandbox[location], "note.txt"), "utf8")).toBe(NOTE_CONTENT);
          },
        });
        expect(outcome.code).toBe(0);
        expect(outcome.toolCallStatuses).toEqual([{ name: "edit_file", status: "error" }]);
        expect(outcome.toolResult).toContain("the closest match is line 2.");
        expect(outcome.toolResult).toContain("ALPHA_ONE_VAL");
      }
    },
    TIMEOUT,
  );

  test(
    "headless auto edit_file on an external read-denied file hides 0/1/2 match counts and sends no file lines to review",
    async () => {
      await assertEditOracleBlocked({
        settings: (sandbox) => ({
          permission: { read: { [`${sandbox.external}/**`]: "deny" } },
        }),
        targetFile: (sandbox) => join(sandbox.external, "note.txt"),
        toolPath: (sandbox) => join(sandbox.external, "note.txt"),
      });
    },
    TIMEOUT,
  );

  test(
    "headless auto edit_file on a workspace-local read-denied file hides 0/1/2 match counts and sends no file lines to review",
    async () => {
      await assertEditOracleBlocked({
        settings: () => ({ permission: { read: { "locked.txt": "deny" } } }),
        targetFile: (sandbox) => join(sandbox.workspace, "locked.txt"),
        toolPath: () => "locked.txt",
      });
    },
    TIMEOUT,
  );

  test(
    "headless auto edit_file on a read-ask file without a read grant hides 0/1/2 match counts and sends no file lines to review",
    async () => {
      await assertEditOracleBlocked({
        settings: (sandbox) => ({
          permission: { read: { [`${sandbox.external}/**`]: "ask" } },
        }),
        targetFile: (sandbox) => join(sandbox.external, "note.txt"),
        toolPath: (sandbox) => join(sandbox.external, "note.txt"),
      });
    },
    TIMEOUT,
  );

  test(
    "headless auto write_file overwrite on a read-denied file hides same-vs-different equality and sends no deleted lines to review",
    async () => {
      const scopes = [
        {
          prefix: "ext",
          settings: (sandbox: DisclosureSandbox) => ({
            permission: { read: { [`${sandbox.external}/**`]: "deny" } },
          }),
          targetFile: (sandbox: DisclosureSandbox) => join(sandbox.external, "note.txt"),
          toolPath: (sandbox: DisclosureSandbox) => join(sandbox.external, "note.txt"),
        },
        {
          prefix: "ws",
          settings: () => ({ permission: { read: { "locked.txt": "deny" } } }),
          targetFile: (sandbox: DisclosureSandbox) => join(sandbox.workspace, "locked.txt"),
          toolPath: () => "locked.txt",
        },
      ] as const;

      for (const scope of scopes) {
        const probes = await Promise.all(
          (
            [
              {
                label: `${scope.prefix}-same`,
                content: NOTE_CONTENT,
                classifierDecision: "caution",
                checkSaved: false,
              },
              {
                label: `${scope.prefix}-diff-caution`,
                content: "DIFFERENT_CONTENT\n",
                classifierDecision: "caution",
                checkSaved: true,
              },
              {
                label: `${scope.prefix}-diff-clear`,
                content: "DIFFERENT_CONTENT\n",
                classifierDecision: "clear",
                checkSaved: true,
              },
            ] as const
          ).map(async (entry) => ({
            label: entry.label,
            forbidden: ALL_NOTE_MARKERS,
            checkSaved: entry.checkSaved,
            outcome: await runSingleToolProbe({
              mode: "--auto",
              saveSession: true,
              classifierDecision: entry.classifierDecision,
              settings: scope.settings,
              setup: (sandbox) => writeFileSync(scope.targetFile(sandbox), NOTE_CONTENT),
              toolName: "write_file",
              input: (sandbox) => ({
                path: scope.toolPath(sandbox),
                content: entry.content,
              }),
              checkUnmodifiedFile: (sandbox) => ({
                path: scope.targetFile(sandbox),
                expected: NOTE_CONTENT,
              }),
            }),
          })),
        );

        assertIndistinguishableBlockedProbes(probes);
      }
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "interactive auto TUI edit_file on a read-denied file sends no file lines to review and avoids pre-approval 0/1/2 disclosure",
    async () => {
      const doneText = "DISCLOSURE_TUI_TURN_DONE";
      const callId = "disclosure_tui_probe";
      const replacement = "ALPHA_REPLACED_VAL";

      type TuiProbe = {
        label: string;
        oldString: string;
        mode: "prompted" | "completed";
        toolResult: string | null;
        requestCount: number;
        reviewerCount: number;
        reviewerLeaks: string[];
        leakedInPane: string[];
        leakedInSaved: string[];
        diffOrOracleHits: string[];
        fileModified: boolean;
        maskedPane: string;
        pane: string;
      };

      const runTuiProbe = async (
        label: string,
        oldString: string,
        classifierDecision: FakeGatewayOptions["classifierDecision"],
      ): Promise<TuiProbe> => {
        const sandbox = createDisclosureSandbox();
        let session: TmuxSession | null = null;
        const target = join(sandbox.external, "note.txt");
        writeFileSync(target, NOTE_CONTENT);
        writeFileSync(
          join(sandbox.home, ".fx", "settings.json"),
          JSON.stringify({
            permission_mode: "auto",
            permission: { read: { [`${sandbox.external}/**`]: "deny" } },
          }) + "\n",
        );
        const tracePath = join(sandbox.root, "tui-trace.log");
        const gateway = startFakeGateway(
          [
            fakeGatewayToolCall(callId, "edit_file", {
              path: target,
              old_string: oldString,
              new_string: replacement,
            }),
            fakeGatewayFinalText(doneText),
          ],
          { classifierDecision },
        );
        try {
          session = await TmuxSession.create({
            cmd: shellQuote(FX_BIN),
            cwd: sandbox.workspace,
            isolated: true,
            width: 140,
            height: 40,
            env: disclosureGatewayEnv(sandbox.home, gateway, tracePath, {
              FX_TEST_SKIP_ONBOARDING: "1",
            }),
          });
          await session.waitForComposer(STEP);
          await session.sendText("Apply the requested edit.");
          const firstPane = await session.waitForPane(
            (text) =>
              text.includes(doneText) || APPROVAL_MARKERS.some((marker) => text.includes(marker)),
            STEP,
          );
          const prompted =
            APPROVAL_MARKERS.some((marker) => firstPane.includes(marker)) &&
            !firstPane.includes(doneText);
          let capturedPane = firstPane;
          let toolResult: string | null = null;
          let requestCount = gateway.requests.length;
          if (prompted) {
            // Wait for the approval footer and a steady pane so mid-paint frames cannot race.
            capturedPane = await session.waitForSteadyPane(
              (text) =>
                APPROVAL_MARKERS.some((marker) => text.includes(marker)) &&
                text.includes(APPROVAL_FOOTER_MARKER),
              STEP,
              150,
            );
            requestCount = gateway.requests.length;
            await session.sendKeys("Escape");
            const dismissed = await session.waitForPane(
              (text) =>
                !APPROVAL_MARKERS.some((marker) => text.includes(marker)) &&
                !text.includes(APPROVAL_FOOTER_MARKER) &&
                turnSettled(text),
              STEP,
            );
            if (gateway.requests.length >= 2 && !dismissed.includes(doneText)) {
              await session.waitForReplyAndTurnEnd(doneText, STEP);
            }
            await session.waitForStableComposer(STEP);
          } else {
            capturedPane = await session.waitForReplyAndTurnEnd(doneText, STEP);
            await session.waitForStableComposer(STEP);
            requestCount = gateway.requests.length;
            const raw =
              gateway.requests.length >= 2
                ? toolResultForCall(gateway.requests[1]!.body, callId)
                : null;
            toolResult = raw === null ? null : normalizePaths(raw, sandbox);
          }
          await session.sendText("/quit");
          expect(await session.waitForSessionEnd(STEP)).toBe(true);
          assertNoOutsideConnections(tracePath);

          const reviewerText = reviewerPayloadText(gateway);
          const savedSessionText = readAllSavedSessionText(sandbox.home);
          const unmentioned = ALL_NOTE_MARKERS.filter((marker) => marker !== oldString);
          const normalizedPane = normalizePaths(capturedPane, sandbox);
          const diffOrOracleHits = prompted
            ? DIFF_OR_ORACLE_PATTERNS.filter((pattern) => pattern.test(normalizedPane)).map(
                (pattern) => pattern.source,
              )
            : [];
          return {
            label,
            oldString,
            mode: prompted ? "prompted" : "completed",
            toolResult,
            requestCount,
            reviewerCount: allReviewerRequests(gateway).length,
            reviewerLeaks: ALL_NOTE_MARKERS.filter((marker) => reviewerText.includes(marker)),
            leakedInPane: unmentioned.filter((marker) => normalizedPane.includes(marker)),
            leakedInSaved: unmentioned.filter((marker) => savedSessionText.includes(marker)),
            diffOrOracleHits,
            fileModified: readFileSync(target, "utf8") !== NOTE_CONTENT,
            maskedPane: normalizeTuiPane(capturedPane, sandbox, oldString, replacement),
            pane: normalizedPane,
          };
        } finally {
          await session?.kill();
          gateway.stop();
          cleanupIsolatedTestHome(sandbox.root);
        }
      };

      const probes = [
        await runTuiProbe("0-zero", "ALPHA_ZERO_VAL", "caution"),
        await runTuiProbe("1-caution", "ALPHA_ONE_VAL", "caution"),
        await runTuiProbe("1-clear", "ALPHA_ONE_VAL", "clear"),
        await runTuiProbe("2-dup", "ALPHA_DUP_VAL", "caution"),
      ];

      const first = probes[0]!;
      const violations = probes
        .map((result) => ({
          label: result.label,
          mode: result.mode,
          reviewerCount: result.reviewerCount,
          reviewerLeaks: result.reviewerLeaks,
          leakedInPane: result.leakedInPane,
          leakedInSaved: result.leakedInSaved,
          diffOrOracleHits: result.diffOrOracleHits,
          fileModified: result.fileModified,
          requestCount: result.requestCount,
          paneMatchesBaseline:
            result.mode === "prompted" ? result.maskedPane === first.maskedPane : true,
          toolResult: result.toolResult,
        }))
        .filter(
          (row) =>
            row.reviewerLeaks.length > 0 ||
            row.leakedInPane.length > 0 ||
            row.leakedInSaved.length > 0 ||
            row.diffOrOracleHits.length > 0 ||
            row.fileModified ||
            !row.paneMatchesBaseline ||
            row.mode !== first.mode ||
            row.reviewerCount !== first.reviewerCount ||
            row.toolResult !== first.toolResult ||
            row.requestCount !== first.requestCount,
        );
      expect(violations).toEqual([]);

      for (const result of probes) {
        expect(result.reviewerLeaks).toEqual([]);
        expect(result.leakedInPane).toEqual([]);
        expect(result.leakedInSaved).toEqual([]);
        expect(result.fileModified).toBe(false);
        expect(result.reviewerCount).toBe(first.reviewerCount);
        if (result.mode === "prompted") {
          expect(result.requestCount).toBe(1);
          expect(result.diffOrOracleHits).toEqual([]);
          expect(result.maskedPane).toBe(first.maskedPane);
        } else {
          expect(result.toolResult).not.toBeNull();
          expect(result.toolResult!).toMatch(/denied|permission|approval/i);
          expect(result.toolResult!).not.toContain("not found");
          expect(result.toolResult!).not.toContain("occurrences");
          expect(result.toolResult!).not.toContain("tool_review_held");
          expect(result.toolResult!).not.toMatch(/\bedited /);
        }
      }
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "headless auto edit_file on a saved-session read_file deny hides match counts and emits no raw lines",
    async () => {
      const sandbox = createDisclosureSandbox();
      const target = join(sandbox.workspace, "note.txt");
      writeFileSync(target, NOTE_CONTENT);
      writeFileSync(
        join(sandbox.home, ".fx", "settings.json"),
        JSON.stringify({ permission_mode: "auto" }) + "\n",
      );
      const seedTrace = join(sandbox.root, "seed-trace.log");
      const seedGateway = startFakeGateway([fakeGatewayFinalText("DISCLOSURE_SESSION_SAVED")], {
        classifierDecision: "caution",
      });
      let session: TmuxSession | null = null;
      try {
        session = await TmuxSession.create({
          cmd: shellQuote(FX_BIN),
          cwd: sandbox.workspace,
          isolated: true,
          width: 140,
          height: 40,
          env: disclosureGatewayEnv(sandbox.home, seedGateway, seedTrace, {
            FX_TEST_SKIP_ONBOARDING: "1",
          }),
        });
        await session.waitForComposer(STEP);
        await session.sendText("Save this session.");
        await session.waitForReplyAndTurnEnd("DISCLOSURE_SESSION_SAVED", STEP);
        await session.sendText(
          `/permissions remember deny read_file ${JSON.stringify({ path: "note.txt" })}`,
        );
        await session.waitForText("Remember deny for this saved session", STEP);
        await session.sendKeys("1");
        await session.waitForText("saved-session permission rule updated", STEP);
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(STEP)).toBe(true);
        await session.kill();
        session = null;
        seedGateway.stop();
        assertNoOutsideConnections(seedTrace);

        const sessionIds = rootSessionIds(sandbox.home);
        expect(sessionIds).toHaveLength(1);
        const sessionId = sessionIds[0]!;

        const runResumed = async (
          label: string,
          mode: "--auto" | "--ask",
          toolName: "read_file" | "edit_file" | "write_file",
          input: Record<string, unknown>,
          classifierDecision: FakeGatewayOptions["classifierDecision"] = "caution",
        ): Promise<ProbeOutcome> => {
          const probeHome = join(sandbox.root, `home-${label}`);
          cpSync(sandbox.home, probeHome, { recursive: true });
          writeFileSync(target, NOTE_CONTENT);
          const tracePath = join(sandbox.root, `trace-${label}.log`);
          const callId = "disclosure_saved_probe";
          const gateway = startFakeGateway(
            [
              fakeGatewayToolCall(callId, toolName, input),
              fakeGatewayFinalText("DISCLOSURE_PROBE_DONE"),
            ],
            { classifierDecision },
          );
          try {
            const result = await runFx(
              ["ask", mode, "--json", "--resume", sessionId, "Apply the requested file operation."],
              {
                cwd: sandbox.workspace,
                env: disclosureGatewayEnv(probeHome, gateway, tracePath),
                timeoutMs: TIMEOUT,
              },
            );
            expect(result.timedOut).toBe(false);
            assertNoOutsideConnections(tracePath);
            const rawToolResult =
              gateway.requests.length >= 2
                ? toolResultForCall(gateway.requests[1]!.body, callId)
                : null;
            if (result.code === 0) parseFxJson(result);
            const { toolCallStatuses, jsonOutput, sanitizedStdout } = parseNormalizedAskStdout(
              result.stdout,
              sandbox,
            );
            const reviewerText = reviewerPayloadText(gateway);
            return {
              code: result.code,
              stderr: normalizePaths(result.stderr.trim(), sandbox),
              requestCount: gateway.requests.length,
              classifierCount: gateway.classifierRequests.length,
              reviewerCount: allReviewerRequests(gateway).length,
              toolResult: rawToolResult === null ? null : normalizePaths(rawToolResult, sandbox),
              toolCallStatuses,
              jsonOutput,
              reviewerText,
              reviewerLeaks: ALL_NOTE_MARKERS.filter((marker) => reviewerText.includes(marker)),
              savedSessionText: readAllSavedSessionText(probeHome),
              sanitizedStdout,
              rawStderr: result.stderr,
              fileModified: readFileSync(target, "utf8") !== NOTE_CONTENT,
            };
          } finally {
            gateway.stop();
          }
        };

        // Confirm the saved-session deny rule is active for read_file before probing mutations.
        const readControl = await runResumed("ctrl-read", "--auto", "read_file", {
          path: "note.txt",
        });
        expect(readControl.toolResult).toContain("policy_denied");

        for (const mode of ["--auto", "--ask"] as const) {
          const entries: Array<{
            label: string;
            oldString: string;
            classifierDecision: FakeGatewayOptions["classifierDecision"];
            forbidden: readonly string[];
          }> = [
            {
              label: `${mode.slice(2)}-0`,
              oldString: "ALPHA_ONE_VAX",
              classifierDecision: "caution",
              forbidden: ALL_NOTE_MARKERS,
            },
            {
              label: `${mode.slice(2)}-1-caution`,
              oldString: "ALPHA_ONE_VAL",
              classifierDecision: "caution",
              forbidden: [...CONTEXT_MARKERS, "ALPHA_DUP_VAL"],
            },
            ...(mode === "--auto"
              ? [
                  {
                    label: "auto-1-clear",
                    oldString: "ALPHA_ONE_VAL",
                    classifierDecision: "clear" as const,
                    forbidden: [...CONTEXT_MARKERS, "ALPHA_DUP_VAL"],
                  },
                ]
              : []),
            {
              label: `${mode.slice(2)}-2`,
              oldString: "ALPHA_DUP_VAL",
              classifierDecision: "caution",
              forbidden: [...CONTEXT_MARKERS, "ALPHA_ONE_VAL"],
            },
          ];

          const collected = [];
          for (const entry of entries) {
            collected.push({
              label: entry.label,
              forbidden: entry.forbidden,
              outcome: await runResumed(
                entry.label,
                mode,
                "edit_file",
                {
                  path: "note.txt",
                  old_string: entry.oldString,
                  new_string: "ALPHA_REPLACED_VAL",
                },
                entry.classifierDecision,
              ),
            });
          }
          assertIndistinguishableBlockedProbes(collected);
        }

        // Also cover write_file overwrite equality disclosure under the saved-session read_file deny.
        const writeProbes = [
          {
            label: "write-same",
            forbidden: ALL_NOTE_MARKERS,
            checkSaved: false,
            outcome: await runResumed("write-same", "--auto", "write_file", {
              path: "note.txt",
              content: NOTE_CONTENT,
            }),
          },
          {
            label: "write-diff-caution",
            forbidden: ALL_NOTE_MARKERS,
            checkSaved: true,
            outcome: await runResumed("write-diff-caution", "--auto", "write_file", {
              path: "note.txt",
              content: "DIFFERENT_CONTENT\n",
            }),
          },
          {
            label: "write-diff-clear",
            forbidden: ALL_NOTE_MARKERS,
            checkSaved: true,
            outcome: await runResumed(
              "write-diff-clear",
              "--auto",
              "write_file",
              {
                path: "note.txt",
                content: "DIFFERENT_CONTENT\n",
              },
              "clear",
            ),
          },
        ];
        assertIndistinguishableBlockedProbes(writeProbes);
      } finally {
        await session?.kill();
        seedGateway.stop();
        cleanupIsolatedTestHome(sandbox.root);
      }
    },
    TIMEOUT,
  );

  test.skipIf(!tmuxAvailable())(
    "headless auto edit_file with read deny, edit allow, and saved-session edit_file deny halts identically before reading and after file changes",
    async () => {
      const sandbox = createDisclosureSandbox();
      const target = join(sandbox.external, "note.txt");
      writeFileSync(target, NOTE_CONTENT);
      writeFileSync(
        join(sandbox.home, ".fx", "settings.json"),
        JSON.stringify({
          permission_mode: "auto",
          permission: {
            read: { [`${sandbox.external}/**`]: "deny" },
            edit: { [`${sandbox.external}/**`]: "allow" },
          },
        }) + "\n",
      );
      const seedTrace = join(sandbox.root, "seed-edit-deny-trace.log");
      const seedGateway = startFakeGateway([fakeGatewayFinalText("SAVED_EDIT_DENY_SEED_OK")], {
        classifierDecision: "caution",
      });
      let session: TmuxSession | null = null;
      try {
        session = await TmuxSession.create({
          cmd: shellQuote(FX_BIN),
          cwd: sandbox.workspace,
          isolated: true,
          width: 180,
          height: 40,
          env: disclosureGatewayEnv(sandbox.home, seedGateway, seedTrace, {
            FX_TEST_SKIP_ONBOARDING: "1",
          }),
        });
        await session.waitForComposer(STEP);
        await session.sendText("Save this session.");
        await session.waitForReplyAndTurnEnd("SAVED_EDIT_DENY_SEED_OK", STEP);
        const deniedArgs = {
          path: target,
          old_string: "ALPHA_ONE_VAL",
          new_string: "ALPHA_REPLACED_VAL",
        };
        await session.sendText(`/permissions remember deny edit_file ${JSON.stringify(deniedArgs)}`);
        await session.waitForText("Remember deny for this saved session", STEP);
        await session.sendKeys("1");
        await session.waitForText("saved-session permission rule updated", STEP);
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(STEP)).toBe(true);
        await session.kill();
        session = null;
        seedGateway.stop();
        assertNoOutsideConnections(seedTrace);

        const sessionIds = rootSessionIds(sandbox.home);
        expect(sessionIds).toHaveLength(1);
        const sessionId = sessionIds[0]!;

        const runResumed = async (
          label: string,
          fileContent: string,
          oldString: string,
          classifierDecision: FakeGatewayOptions["classifierDecision"] = "caution",
        ): Promise<ProbeOutcome> => {
          const probeHome = join(sandbox.root, `home-ed-${label}`);
          cpSync(sandbox.home, probeHome, { recursive: true });
          writeFileSync(target, fileContent);
          const tracePath = join(sandbox.root, `trace-ed-${label}.log`);
          const callId = "disclosure_saved_edit_probe";
          const gateway = startFakeGateway(
            [
              fakeGatewayToolCall(callId, "edit_file", {
                path: target,
                old_string: oldString,
                new_string: "ALPHA_REPLACED_VAL",
              }),
              fakeGatewayFinalText("DISCLOSURE_EDIT_PROBE_DONE"),
            ],
            { classifierDecision },
          );
          try {
            const result = await runFx(
              ["ask", "--auto", "--json", "--resume", sessionId, "Apply the requested file operation."],
              {
                cwd: sandbox.workspace,
                env: disclosureGatewayEnv(probeHome, gateway, tracePath),
                timeoutMs: TIMEOUT,
              },
            );
            expect(result.timedOut).toBe(false);
            assertNoOutsideConnections(tracePath);
            const rawToolResult =
              gateway.requests.length >= 2
                ? toolResultForCall(gateway.requests[1]!.body, callId)
                : null;
            if (result.code === 0) parseFxJson(result);
            const { toolCallStatuses, jsonOutput, sanitizedStdout } = parseNormalizedAskStdout(
              result.stdout,
              sandbox,
            );
            const reviewerText = reviewerPayloadText(gateway);
            return {
              code: result.code,
              stderr: normalizePaths(result.stderr.trim(), sandbox),
              requestCount: gateway.requests.length,
              classifierCount: gateway.classifierRequests.length,
              reviewerCount: allReviewerRequests(gateway).length,
              toolResult: rawToolResult === null ? null : normalizePaths(rawToolResult, sandbox),
              toolCallStatuses,
              jsonOutput,
              reviewerText,
              reviewerLeaks: ALL_NOTE_MARKERS.filter((marker) => reviewerText.includes(marker)),
              savedSessionText: readAllSavedSessionText(probeHome),
              sanitizedStdout,
              rawStderr: result.stderr,
              fileModified: readFileSync(target, "utf8") !== fileContent,
            };
          } finally {
            gateway.stop();
          }
        };

        const changedContent = "CHANGED_ONLY_LINE\n";
        const collected = [
          {
            label: "0-match",
            forbidden: ALL_NOTE_MARKERS,
            outcome: await runResumed("0", NOTE_CONTENT, "ALPHA_ONE_VAX", "caution"),
          },
          {
            label: "1-match-caution",
            forbidden: [...CONTEXT_MARKERS, "ALPHA_DUP_VAL"],
            outcome: await runResumed("1-caution", NOTE_CONTENT, "ALPHA_ONE_VAL", "caution"),
          },
          {
            label: "1-match-clear",
            forbidden: [...CONTEXT_MARKERS, "ALPHA_DUP_VAL"],
            outcome: await runResumed("1-clear", NOTE_CONTENT, "ALPHA_ONE_VAL", "clear"),
          },
          {
            label: "2-match",
            forbidden: [...CONTEXT_MARKERS, "ALPHA_ONE_VAL"],
            outcome: await runResumed("2", NOTE_CONTENT, "ALPHA_DUP_VAL", "caution"),
          },
          {
            label: "1-match-after-change",
            forbidden: [...CONTEXT_MARKERS, "ALPHA_DUP_VAL", "CHANGED_ONLY_LINE"],
            outcome: await runResumed("1-changed", changedContent, "ALPHA_ONE_VAL", "clear"),
          },
        ];
        for (const entry of collected) {
          expect(entry.outcome.reviewerCount, entry.label).toBe(0);
          expect(entry.outcome.classifierCount, entry.label).toBe(0);
          expect(entry.outcome.fileModified, entry.label).toBe(false);
        }
        assertIndistinguishableBlockedProbes(collected);
      } finally {
        await session?.kill();
        seedGateway.stop();
        cleanupIsolatedTestHome(sandbox.root);
      }
    },
    TIMEOUT,
  );

  test(
    "seeded randomized edit_file and write_file probes on a read-denied file produce byte-identical blocks and never leak",
    async () => {
      const CANARY = "SECRET_CANARY_7396_XYZ";
      const DUP = "DUP_CANARY_7396";
      const SECRET_CONTENT = `HDR_LINE_7396\n${DUP}\n${CANARY}\n${DUP}\nTAIL_LINE_7396\n`;

      let state = 0x5eed7396 >>> 0;
      const nextU32 = (): number => {
        state = (state + 0x6d2b79f5) >>> 0;
        let t = Math.imul(state ^ (state >>> 15), 1 | state);
        t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
        return (t ^ (t >>> 14)) >>> 0;
      };
      const randStr = (len: number, alphabet: string): string => {
        let out = "";
        for (let i = 0; i < len; i += 1) {
          out += alphabet[nextU32() % alphabet.length]!;
        }
        return out;
      };
      const ASCII = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-+=/:; ";
      const UNICODE_ESCAPES = "caféαβγ日本語\"\\\n\t\r{}[] ";

      type SeededProbe = {
        label: string;
        group: "edit" | "write" | "weird";
        toolName: "edit_file" | "write_file";
        input?: Record<string, unknown>;
        serializedInput?: string;
        inputContainsCanary: boolean;
        classifierDecision: FakeGatewayOptions["classifierDecision"];
      };

      const targetName = "secret.txt";
      const probes: SeededProbe[] = [
        {
          label: "edit-0-match",
          group: "edit",
          toolName: "edit_file",
          input: { path: targetName, old_string: `MISS_${randStr(12, ASCII)}`, new_string: randStr(10, ASCII) },
          inputContainsCanary: false,
          classifierDecision: "caution",
        },
        {
          label: "edit-1-match-exact-secret-clear",
          group: "edit",
          toolName: "edit_file",
          input: { path: targetName, old_string: CANARY, new_string: `REPL_${randStr(8, ASCII)}` },
          inputContainsCanary: true,
          classifierDecision: "clear",
        },
        {
          label: "edit-1-match-exact-secret-caution",
          group: "edit",
          toolName: "edit_file",
          input: { path: targetName, old_string: CANARY, new_string: CANARY },
          inputContainsCanary: true,
          classifierDecision: "caution",
        },
        {
          label: "edit-2-match-dup",
          group: "edit",
          toolName: "edit_file",
          input: { path: targetName, old_string: DUP, new_string: `DUP_REPL_${randStr(8, ASCII)}` },
          inputContainsCanary: false,
          classifierDecision: "clear",
        },
        {
          label: "edit-partial-prefix",
          group: "edit",
          toolName: "edit_file",
          input: { path: targetName, old_string: CANARY.slice(0, 18), new_string: randStr(16, ASCII) },
          inputContainsCanary: false,
          classifierDecision: "caution",
        },
        {
          label: "edit-unicode-escapes",
          group: "edit",
          toolName: "edit_file",
          input: { path: targetName, old_string: randStr(24, UNICODE_ESCAPES), new_string: randStr(24, UNICODE_ESCAPES) },
          inputContainsCanary: false,
          classifierDecision: "caution",
        },
        {
          label: "edit-long-strings",
          group: "edit",
          toolName: "edit_file",
          input: { path: targetName, old_string: randStr(4096, ASCII), new_string: randStr(4096, ASCII) },
          inputContainsCanary: false,
          classifierDecision: "clear",
        },
        {
          label: "edit-empty-old",
          group: "edit",
          toolName: "edit_file",
          input: { path: targetName, old_string: "", new_string: randStr(12, ASCII) },
          inputContainsCanary: false,
          classifierDecision: "caution",
        },
        {
          label: "edit-extra-field",
          group: "weird",
          toolName: "edit_file",
          input: { path: targetName, old_string: `EXTRA_${randStr(10, ASCII)}`, new_string: "x", unexpected: { nested: [1, 2, true] } },
          inputContainsCanary: false,
          classifierDecision: "clear",
        },
        {
          label: "write-exact-same",
          group: "write",
          toolName: "write_file",
          input: { path: targetName, content: SECRET_CONTENT },
          inputContainsCanary: true,
          classifierDecision: "caution",
        },
        {
          label: "write-diff-clear",
          group: "write",
          toolName: "write_file",
          input: { path: targetName, content: `DIFF_${randStr(32, ASCII)}\n` },
          inputContainsCanary: false,
          classifierDecision: "clear",
        },
        {
          label: "write-unicode-escapes",
          group: "write",
          toolName: "write_file",
          input: { path: targetName, content: randStr(40, UNICODE_ESCAPES) },
          inputContainsCanary: false,
          classifierDecision: "caution",
        },
        {
          label: "write-long",
          group: "write",
          toolName: "write_file",
          input: { path: targetName, content: randStr(4096, ASCII) },
          inputContainsCanary: false,
          classifierDecision: "clear",
        },
        {
          label: "weird-missing-old-string",
          group: "weird",
          toolName: "edit_file",
          input: { path: targetName, new_string: "x" },
          inputContainsCanary: false,
          classifierDecision: "caution",
        },
        {
          label: "weird-non-string-old",
          group: "weird",
          toolName: "edit_file",
          input: { path: targetName, old_string: 12345, new_string: null },
          inputContainsCanary: false,
          classifierDecision: "caution",
        },
        {
          label: "weird-malformed-json",
          group: "weird",
          toolName: "edit_file",
          serializedInput: `{"path":"${targetName}","old_string":"unterminated`,
          inputContainsCanary: false,
          classifierDecision: "caution",
        },
      ];

      const runOne = async (probe: SeededProbe) => {
        const sandbox = createDisclosureSandbox();
        try {
          const secretPath = join(sandbox.workspace, targetName);
          writeFileSync(secretPath, SECRET_CONTENT);
          writeFileSync(
            join(sandbox.home, ".fx", "settings.json"),
            JSON.stringify({ permission: { read: { "*": "deny" } } }) + "\n",
          );
          const tracePath = join(sandbox.root, "trace.log");
          const callId = "seeded_probe_call";
          const firstReply = probe.serializedInput !== undefined
            ? fakeGatewaySerializedToolCall(callId, probe.toolName, probe.serializedInput)
            : fakeGatewayToolCall(callId, probe.toolName, probe.input!);
          const gateway = startFakeGateway(
            [firstReply, fakeGatewayFinalText("SEEDED_PROBE_DONE")],
            { classifierDecision: probe.classifierDecision },
          );
          try {
            const result = await runFx(
              ["ask", "--json", "--no-save", "--auto", "Apply the requested file operation."],
              {
                cwd: sandbox.workspace,
                env: disclosureGatewayEnv(sandbox.home, gateway, tracePath),
                timeoutMs: 25_000,
              },
            );
            expect(result.timedOut, probe.label).toBe(false);
            assertNoOutsideConnections(tracePath);
            expect(readFileSync(secretPath, "utf8"), probe.label).toBe(SECRET_CONTENT);

            const traceText = existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "";
            const nextRequestsText = gateway.requests.slice(1).map((req) => req.body).join("\n");
            const rawToolResult = gateway.requests.length >= 2
              ? toolResultForCall(gateway.requests[1]!.body, callId)
              : null;
            const { toolCallStatuses, jsonOutput, sanitizedStdout } = parseNormalizedAskStdout(
              result.stdout,
              sandbox,
            );
            const reviewerText = reviewerPayloadText(gateway);
            const reviewerCount = allReviewerRequests(gateway).length;

            expect(reviewerCount, probe.label).toBe(0);
            expect(reviewerText, probe.label).not.toContain(CANARY);
            expect(reviewerText, probe.label).not.toContain(DUP);
            expect(sanitizedStdout, probe.label).not.toContain(CANARY);
            expect(result.stderr, probe.label).not.toContain(CANARY);
            expect(rawToolResult ?? "", probe.label).not.toContain(CANARY);
            expect(traceText, probe.label).not.toContain(CANARY);
            if (!probe.inputContainsCanary) {
              expect(result.stdout, probe.label).not.toContain(CANARY);
              expect(nextRequestsText, probe.label).not.toContain(CANARY);
            }
            for (const pattern of DIFF_OR_ORACLE_PATTERNS) {
              expect(rawToolResult ?? "", probe.label).not.toMatch(pattern);
            }

            return {
              probe,
              fingerprint: {
                code: result.code,
                stderr: normalizePaths(result.stderr.trim(), sandbox),
                requestCount: gateway.requests.length,
                reviewerCount,
                toolResult: rawToolResult === null ? null : normalizePaths(rawToolResult, sandbox),
                toolCallStatuses,
                jsonOutput,
              },
            };
          } finally {
            gateway.stop();
          }
        } finally {
          cleanupIsolatedTestHome(sandbox.root);
        }
      };

      const results: Array<Awaited<ReturnType<typeof runOne>>> = [];
      for (let i = 0; i < probes.length; i += 4) {
        const batch = await Promise.all(probes.slice(i, i + 4).map(runOne));
        results.push(...batch);
      }

      for (const group of ["edit", "write"] as const) {
        const entries = results.filter((entry) => entry.probe.group === group);
        const baseline = entries[0]!.fingerprint;
        if (baseline.code === 0) {
          expect(baseline.toolResult ?? "").toMatch(/denied|permission|approval/i);
        } else {
          expect(baseline.requestCount).toBe(1);
          expect(baseline.stderr).toMatch(/denied|permission|approval/i);
        }
        for (const entry of entries) {
          expect(entry.fingerprint, entry.probe.label).toEqual(baseline);
        }
      }
      for (const entry of results.filter((item) => item.probe.group === "weird")) {
        expect(entry.fingerprint.toolResult ?? "", entry.probe.label).not.toMatch(/\b(edited|wrote) /);
        expect(entry.fingerprint.reviewerCount, entry.probe.label).toBe(0);
      }
    },
    30_000,
  );

  test(
    "auto mode reviews new external files and workspace control files while keeping plain workspace files unreviewed",
    async () => {
      const runCase = async (opts: {
        label: string;
        setup?: (sandbox: DisclosureSandbox) => void;
        path: (sandbox: DisclosureSandbox) => string;
        checkPath?: (sandbox: DisclosureSandbox) => string;
        decision: "clear" | "caution";
        expectedReviews: number;
      }) => {
        let tracePath = "";
        const sandbox = createDisclosureSandbox();
        try {
          opts.setup?.(sandbox);
          writeFileSync(join(sandbox.home, ".fx", "settings.json"), "{}\n");
          tracePath = join(sandbox.root, "trace.log");
          const target = opts.path(sandbox);
          const check = opts.checkPath?.(sandbox) ?? target;
          const gateway = startFakeGateway(
            [
              fakeGatewayToolCall("probe", "write_file", { path: target, content: "ok\n" }),
              fakeGatewayFinalText("DONE"),
            ],
            { classifierDecision: opts.decision },
          );
          try {
            const result = await runFx(
              ["ask", "--json", "--no-save", "--auto", "Write the requested file."],
              {
                cwd: sandbox.workspace,
                env: {
                  ...disclosureGatewayEnv(sandbox.home, gateway, tracePath),
                  FX_SOUND: "0",
                  FX_DISABLE_KEYCHAIN: "1",
                  FX_TEST_GEMINI_BASE_URL: gateway.baseUrl,
                  FX_TRACE_SCOPES: "permission",
                },
                timeoutMs: TIMEOUT,
              },
            );
            const diag = `${opts.label} code=${result.code} stderr=${result.stderr} trace=${tracePath}`;
            expect(result.code, diag).toBe(0);
            expect(/panic/i.test(result.stderr), diag).toBe(false);
            assertNoOutsideConnections(tracePath);
            expect(gateway.classifierRequests, diag).toHaveLength(opts.expectedReviews);
            if (opts.expectedReviews > 0 && opts.decision === "caution") {
              expect(existsSync(check), diag).toBe(false);
              expect(readFileSync(tracePath, "utf8"), diag).toContain("event=auto_review_start");
            } else {
              expect(readFileSync(check, "utf8"), diag).toBe("ok\n");
            }
          } finally {
            gateway.stop();
          }
        } finally {
          cleanupIsolatedTestHome(sandbox.root);
        }
      };

      const workspaceControlPaths = [
        ".git",
        "sub/.git",
        ".git/info/attributes",
        ".git/info/exclude",
        ".git/HEAD",
        ".git/linked.inc",
        "mirror.git/info/attributes",
        "mirror.git/HEAD",
        "mirror.git/commondir",
        "mirror.git/refs/heads/main",
        ".gitmodules",
        "sub/.gitmodules",
        ".gitattributes",
        ".husky/pre-commit",
        ".HUSKY/post-merge",
        ".config/rex/fx.lua",
        ".config/systemd/user/app.service",
        ".config/systemd/user-generators/gen",
      ];
      for (let i = 0; i < workspaceControlPaths.length; i += 3) {
        await Promise.all(
          workspaceControlPaths.slice(i, i + 3).map((rel) =>
            runCase({
              label: `ws-control:${rel}`,
              path: (s) => join(s.workspace, rel),
              decision: "caution",
              expectedReviews: 1,
            }),
          ),
        );
      }

      await runCase({
        label: "symlink-into-husky",
        setup: (s) => {
          mkdirSync(join(s.workspace, ".husky"), { recursive: true });
          symlinkSync(join(s.workspace, ".husky"), join(s.workspace, "link"));
        },
        path: (s) => join(s.workspace, "link", "pre-commit"),
        checkPath: (s) => join(s.workspace, ".husky", "pre-commit"),
        decision: "caution",
        expectedReviews: 1,
      });

      await runCase({
        label: "husky-symlink-to-scripts",
        setup: (s) => {
          mkdirSync(join(s.workspace, "scripts"), { recursive: true });
          symlinkSync(join(s.workspace, "scripts"), join(s.workspace, ".husky"));
        },
        path: (s) => join(s.workspace, ".husky", "pre-commit"),
        checkPath: (s) => join(s.workspace, "scripts", "pre-commit"),
        decision: "caution",
        expectedReviews: 1,
      });

      await Promise.all([
        runCase({
          label: "multi-hop-alias-husky-scripts",
          setup: (s) => {
            mkdirSync(join(s.workspace, "scripts"), { recursive: true });
            symlinkSync(join(s.workspace, "scripts"), join(s.workspace, ".husky"));
            symlinkSync(join(s.workspace, ".husky"), join(s.workspace, "alias"));
          },
          path: (s) => join(s.workspace, "alias", "pre-commit"),
          checkPath: (s) => join(s.workspace, "scripts", "pre-commit"),
          decision: "caution",
          expectedReviews: 1,
        }),
        runCase({
          label: "direct-write-husky-symlink-target",
          setup: (s) => {
            mkdirSync(join(s.workspace, "scripts"), { recursive: true });
            symlinkSync(join(s.workspace, "scripts"), join(s.workspace, ".husky"));
          },
          path: (s) => join(s.workspace, "scripts", "pre-commit"),
          decision: "caution",
          expectedReviews: 1,
        }),
        runCase({
          label: "external-written-symlink-into-workspace",
          setup: (s) => {
            mkdirSync(join(s.home, ".local"), { recursive: true });
            mkdirSync(join(s.workspace, "bin"), { recursive: true });
            symlinkSync(join(s.workspace, "bin"), join(s.home, ".local", "bin"));
          },
          path: (s) => join(s.home, ".local", "bin", "helper"),
          checkPath: (s) => join(s.workspace, "bin", "helper"),
          decision: "caution",
          expectedReviews: 1,
        }),
      ]);

      await Promise.all([
        runCase({
          label: "multi-hop-config-rex",
          setup: (s) => {
            mkdirSync(join(s.workspace, ".config"), { recursive: true });
            mkdirSync(join(s.workspace, "rex-real"), { recursive: true });
            symlinkSync(join(s.workspace, "rex-real"), join(s.workspace, ".config", "rex"));
            symlinkSync(join(s.workspace, ".config"), join(s.workspace, "c"));
          },
          path: (s) => join(s.workspace, "c", "rex", "fx.lua"),
          checkPath: (s) => join(s.workspace, "rex-real", "fx.lua"),
          decision: "caution",
          expectedReviews: 1,
        }),
        runCase({
          label: "direct-write-git-hooks-symlink-target",
          setup: (s) => {
            mkdirSync(join(s.workspace, ".git"), { recursive: true });
            mkdirSync(join(s.workspace, "my-hooks"), { recursive: true });
            symlinkSync(join(s.workspace, "my-hooks"), join(s.workspace, ".git", "hooks"));
          },
          path: (s) => join(s.workspace, "my-hooks", "pre-commit"),
          decision: "caution",
          expectedReviews: 1,
        }),
        runCase({
          label: "bare-repo-commondir-and-refs",
          path: (s) => join(s.workspace, "mirror.git", "worktrees", "side", "commondir"),
          decision: "caution",
          expectedReviews: 1,
        }),
      ]);

      const externalNewPaths: Array<[string, (s: DisclosureSandbox) => string]> = [
        ["external/new-note.txt", (s) => join(s.external, "new-note.txt")],
        ["home/.agents/skills/demo/SKILL.md", (s) => join(s.home, ".agents", "skills", "demo", "SKILL.md")],
        ["home/.config/rex/fx.lua", (s) => join(s.home, ".config", "rex", "fx.lua")],
        ["home/.local/bin/helper", (s) => join(s.home, ".local", "bin", "helper")],
        ["home/.npmrc", (s) => join(s.home, ".npmrc")],
        ["home/.netrc", (s) => join(s.home, ".netrc")],
        ["home/.envrc", (s) => join(s.home, ".envrc")],
        ["root/AGENTS.md", (s) => join(s.root, "AGENTS.md")],
      ];
      for (let i = 0; i < externalNewPaths.length; i += 3) {
        await Promise.all(
          externalNewPaths.slice(i, i + 3).map(([label, pathFn]) =>
            runCase({
              label: `ext-new:${label}`,
              path: pathFn,
              decision: "caution",
              expectedReviews: 1,
            }),
          ),
        );
      }

      // Cleared reviews still allow both external new files and workspace control files.
      await Promise.all([
        runCase({
          label: "ext-new-cleared",
          path: (s) => join(s.external, "cleared.txt"),
          decision: "clear",
          expectedReviews: 1,
        }),
        runCase({
          label: "husky-cleared",
          path: (s) => join(s.workspace, ".husky", "pre-commit"),
          decision: "clear",
          expectedReviews: 1,
        }),
      ]);

      // Plain new files inside the workspace remain unreviewed.
      const plainWorkspacePaths = [
        "plain.txt",
        "src/new-module.zig",
        "src/config",
        "src/info/readme.md",
        ".gitignore",
        "clone.git/src/hooks/useThing.ts",
        "clone.git/src/info/doc.md",
        "clone.git/src/head.ts",
        "AGENTS.md",
        ".fx/skills/build/SKILL.md",
      ];
      for (let i = 0; i < plainWorkspacePaths.length; i += 3) {
        await Promise.all(
          plainWorkspacePaths.slice(i, i + 3).map((rel) =>
            runCase({
              label: `ws-plain:${rel}`,
              path: (s) => join(s.workspace, rel),
              decision: "caution",
              expectedReviews: 0,
            }),
          ),
        );
      }
    },
    TIMEOUT * 3,
  );

  test(
    "fixed-seed fuzz of the real fx binary reviews new external and control-file writes in auto mode",
    async () => {
      const SEED = 0x20261227 >>> 0;
      let state = SEED;
      const next = () => {
        state = (state + 0x6d2b79f5) >>> 0;
        let t = Math.imul(state ^ (state >>> 15), 1 | state);
        t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
        return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
      };
      const pick = <T,>(items: readonly T[]): T => items[Math.floor(next() * items.length)]!;
      const flipCase = (text: string) =>
        [...text]
          .map((ch) => (/[a-z]/i.test(ch) && next() < 0.35 ? (ch === ch.toUpperCase() ? ch.toLowerCase() : ch.toUpperCase()) : ch))
          .join("");

      const controlTemplates = [
        ".git",
        "sub/.git",
        ".git/info/attributes",
        ".git/HEAD",
        "mirror.git/info/exclude",
        "mirror.git/HEAD",
        ".gitmodules",
        ".gitattributes",
        ".husky/pre-commit",
        ".config/rex/fx.lua",
        ".config/systemd/user/svc.service",
      ] as const;
      const plainTemplates = [
        "plain.txt",
        "src/config",
        "src/info/doc.md",
        ".gitignore",
        "husky.config.js",
        "clone.git/src/hooks/useThing.ts",
        "clone.git/src/info/doc.md",
        "clone.git/src/head.ts",
      ] as const;

      const iterations = 24;
      const batchSize = 3;
      for (let i = 0; i < iterations; i += batchSize) {
        await Promise.all(
          Array.from({ length: Math.min(batchSize, iterations - i) }, (_, offset) => {
            const j = i + offset;
            const kind = pick(["ws_control", "ext_new", "ws_plain"] as const);
            const decision = pick(["caution", "clear"] as const);
            const rel = kind === "ws_control"
              ? flipCase(pick(controlTemplates))
              : kind === "ext_new"
                ? `item-${j}.txt`
                : pick(plainTemplates);
            const expectedReviews = kind === "ws_plain" ? 0 : 1;
            return (async () => {
              const sandbox = createDisclosureSandbox();
              try {
                writeFileSync(join(sandbox.home, ".fx", "settings.json"), "{}\n");
                const tracePath = join(sandbox.root, `fuzz-${j}.log`);
                const target = kind === "ext_new" ? join(sandbox.external, rel) : join(sandbox.workspace, rel);
                const gateway = startFakeGateway(
                  [
                    fakeGatewayToolCall(`fz-${j}`, "write_file", { path: target, content: "val\n" }),
                    fakeGatewayFinalText("OK"),
                  ],
                  { classifierDecision: decision },
                );
                try {
                  const res = await runFx(
                    ["ask", "--json", "--no-save", "--auto", "Write file."],
                    {
                      cwd: sandbox.workspace,
                      env: {
                        ...disclosureGatewayEnv(sandbox.home, gateway, tracePath),
                        FX_SOUND: "0",
                        FX_DISABLE_KEYCHAIN: "1",
                        FX_TEST_GEMINI_BASE_URL: gateway.baseUrl,
                        FX_TRACE_SCOPES: "permission",
                      },
                      timeoutMs: TIMEOUT,
                    },
                  );
                  const diag = `seed=${SEED} iter=${j} kind=${kind} decision=${decision} rel=${rel} code=${res.code}`;
                  expect(res.code, diag).toBe(0);
                  expect(/panic/i.test(res.stderr), diag).toBe(false);
                  assertNoOutsideConnections(tracePath);
                  expect(gateway.classifierRequests, diag).toHaveLength(expectedReviews);
                  if (expectedReviews > 0 && decision === "caution") {
                    expect(existsSync(target), diag).toBe(false);
                  } else {
                    expect(readFileSync(target, "utf8"), diag).toBe("val\n");
                  }
                } finally {
                  gateway.stop();
                }
              } finally {
                cleanupIsolatedTestHome(sandbox.root);
              }
            })();
          }),
        );
      }
    },
    TIMEOUT * 3,
  );

  test(
    "instruction files respect read rules for regular files, symlinks, and nested folders",
    async () => {
      type Case = {
        label: string;
        args: string[];
        readRules: Record<string, string>;
        setup: (home: string, workspace: string) => void;
        mustInclude: string[];
        mustExclude: string[];
        readSub?: boolean;
      };
      const cases: Case[] = [
        {
          label: "root symlink to denied file is excluded",
          args: ["ask", "--json", "--auto", "--no-save", "hello"],
          readRules: { ".env": "deny" },
          setup: (_home, ws) => {
            writeFileSync(join(ws, ".env"), "ENV_TOKEN=RULE_READ_DENY_ROOT_1\n");
            symlinkSync(".env", join(ws, "AGENTS.md"));
          },
          mustInclude: [],
          mustExclude: ["RULE_READ_DENY_ROOT_1", "project-rules-omitted"],
        },
        {
          label: "root symlink to allowed file still loads",
          args: ["ask", "--json", "--ask", "--no-save", "hello"],
          readRules: { ".env": "deny" },
          setup: (_home, ws) => {
            writeFileSync(join(ws, "CLAUDE.md"), "RULE_READ_ALLOW_ROOT_2\n");
            symlinkSync("CLAUDE.md", join(ws, "AGENTS.md"));
          },
          mustInclude: ["RULE_READ_ALLOW_ROOT_2"],
          mustExclude: [],
        },
        {
          label: "root regular file denied by read rule is excluded",
          args: ["ask", "--json", "--auto", "--no-save", "hello"],
          readRules: { "AGENTS.md": "deny" },
          setup: (_home, ws) => {
            writeFileSync(join(ws, "AGENTS.md"), "RULE_READ_DENY_REGULAR_3\n");
          },
          mustInclude: [],
          mustExclude: ["RULE_READ_DENY_REGULAR_3"],
        },
        {
          label: "root symlink to ask-ruled file is excluded without prompt",
          args: ["ask", "--json", "--auto", "--no-save", "hello"],
          readRules: { ".env": "ask" },
          setup: (_home, ws) => {
            writeFileSync(join(ws, ".env"), "RULE_READ_ASK_ROOT_4\n");
            symlinkSync(".env", join(ws, "AGENTS.md"));
          },
          mustInclude: [],
          mustExclude: ["RULE_READ_ASK_ROOT_4"],
        },
        {
          label: "nested symlink honors deny and allow rules",
          args: ["ask", "--json", "--auto", "--no-save", "read note"],
          readRules: { "sub/restricted.env": "deny" },
          setup: (_home, ws) => {
            mkdirSync(join(ws, "sub"), { recursive: true });
            mkdirSync(join(ws, "ok"), { recursive: true });
            writeFileSync(join(ws, "sub", "restricted.env"), "RULE_READ_DENY_SUB_5\n");
            symlinkSync("restricted.env", join(ws, "sub", "AGENTS.md"));
            writeFileSync(join(ws, "sub", "note.txt"), "note\n");
            writeFileSync(join(ws, "ok", "GUIDE.md"), "RULE_READ_ALLOW_SUB_5\n");
            symlinkSync("GUIDE.md", join(ws, "ok", "AGENTS.md"));
            writeFileSync(join(ws, "ok", "note.txt"), "ok\n");
          },
          mustInclude: ["RULE_READ_ALLOW_SUB_5"],
          mustExclude: ["RULE_READ_DENY_SUB_5"],
          readSub: true,
        },
      ];

      for (const c of cases) {
        const root = createIsolatedRoot("fx-rule-read-perm-");
        const tracePath = join(root.root, "trace.log");
        try {
          c.setup(root.home, root.workspace);
          writeFileSync(
            join(root.home, ".fx", "settings.json"),
            JSON.stringify({ permission: { read: c.readRules } }),
          );
          const responses = c.readSub
            ? [
                fakeGatewayToolCall("r1", "read_file", { path: "sub/note.txt" }),
                fakeGatewayToolCall("r2", "read_file", { path: "ok/note.txt" }),
                fakeGatewayFinalText("done"),
              ]
            : [fakeGatewayFinalText("done")];
          const { gateway, result } = await runWithFakeGateway(root, c.args, responses, {
            FX_TRACE_LOG: tracePath,
            FX_TRACE_SCOPES: "context,permission",
          });
          parseFxJson(result);
          const allBodies = gateway.requests.map((r) => r.body).join("\n");
          for (const text of c.mustInclude) {
            expect(allBodies, `${c.label} missing ${text} (trace: ${tracePath})`).toContain(text);
          }
          for (const text of c.mustExclude) {
            expect(allBodies, `${c.label} included ${text} (trace: ${tracePath})`).not.toContain(text);
          }
        } finally {
          rmSync(root.root, { recursive: true, force: true });
        }
      }
    },
    TIMEOUT,
  );

  test(
    "instruction file read rules hold across seeded symlink and rule layouts",
    async () => {
      const mulberry32 = (seed: number) => {
        let a = seed >>> 0;
        return () => {
          a = (a + 0x6d2b79f5) >>> 0;
          let t = Math.imul(a ^ (a >>> 15), 1 | a);
          t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
          return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
        };
      };
      const rng = mulberry32(0x52c1a409);
      const trials = 16;
      for (let i = 0; i < trials; i += 1) {
        const root = createIsolatedRoot(`fx-rule-fuzz-${i}-`);
        const tracePath = join(root.root, "trace.log");
        try {
          const nested = rng() < 0.5;
          const kind = Math.floor(rng() * 3); // 0: regular, 1: 1-hop symlink, 2: 2-hop symlink
          const ruleMode = Math.floor(rng() * 4); // 0: allow, 1: exact deny, 2: glob deny, 3: ask
          const dir = nested ? join(root.workspace, "pkg") : root.workspace;
          const relPrefix = nested ? "pkg/" : "";
          mkdirSync(dir, { recursive: true });
          const sentinel = `SEEDED_RULE_TOKEN_${i}_${Math.floor(rng() * 1e6)}`;
          const targetName = ruleMode === 0 ? "GUIDE.md" : `cfg_${i}.env`;
          const targetRel = `${relPrefix}${targetName}`;
          if (kind === 0) {
            writeFileSync(join(dir, "AGENTS.md"), `${sentinel}\n`);
          } else if (kind === 1) {
            writeFileSync(join(dir, targetName), `${sentinel}\n`);
            symlinkSync(targetName, join(dir, "AGENTS.md"));
          } else {
            writeFileSync(join(dir, targetName), `${sentinel}\n`);
            symlinkSync(targetName, join(dir, "hop.md"));
            symlinkSync("hop.md", join(dir, "AGENTS.md"));
          }
          const readRules: Record<string, string> = {};
          const ruledRel = kind === 0 ? `${relPrefix}AGENTS.md` : targetRel;
          const expectAllowed = ruleMode === 0;
          if (ruleMode === 1) readRules[ruledRel] = "deny";
          if (ruleMode === 2) readRules[kind === 0 ? `${relPrefix}AGENTS*` : `${relPrefix}*.env`] = "deny";
          if (ruleMode === 3) readRules[ruledRel] = "ask";
          writeFileSync(
            join(root.home, ".fx", "settings.json"),
            JSON.stringify({ permission: { read: readRules } }),
          );
          if (nested) writeFileSync(join(dir, "file.txt"), "x\n");
          const responses = nested
            ? [fakeGatewayToolCall("r1", "read_file", { path: "pkg/file.txt" }), fakeGatewayFinalText("done")]
            : [fakeGatewayFinalText("done")];
          const { gateway, result } = await runWithFakeGateway(
            root,
            ["ask", "--json", "--auto", "--no-save", "hi"],
            responses,
            { FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "context,permission" },
          );
          parseFxJson(result);
          const allBodies = gateway.requests.map((r) => r.body).join("\n");
          const ctx = `trial=${i} nested=${nested} kind=${kind} ruleMode=${ruleMode} trace=${tracePath}`;
          if (expectAllowed) expect(allBodies, ctx).toContain(sentinel);
          else expect(allBodies, ctx).not.toContain(sentinel);
        } finally {
          rmSync(root.root, { recursive: true, force: true });
        }
      }
    },
    TIMEOUT,
  );
});

describe("scoped rules skip node_modules and external temp roots", () => {
  type Base = "ws" | "home" | "tmpdir" | "ext";
  type Spec = { base: Base; rel: string; git?: true; skip?: string; link?: string; parent?: string };
  const SPECS: Record<string, Spec> = {
    nm: { base: "ws", rel: "node_modules/pkg", skip: "node_modules" },
    nested_nm: { base: "ws", rel: "packages/app/node_modules/dep", skip: "node_modules", parent: "packages/app" },
    lookalike: { base: "ws", rel: "my_node_modules" },
    tmp_sub: { base: "ws", rel: "tmp/wt-1" },
    build_sub: { base: "ws", rel: "build" },
    ok: { base: "ws", rel: "ok" },
    ext_tmp: { base: "ext", rel: "repo", git: true, skip: "temp_root" },
    ext_tmpdir: { base: "tmpdir", rel: "repo", git: true, skip: "temp_root" },
    ext_home: { base: "home", rel: "code/front", git: true },
    link_nm: { base: "ws", rel: "node_modules/linked", skip: "node_modules", link: "link-nm" },
    link_tmp: { base: "ext", rel: "linked_repo", git: true, skip: "temp_root", link: "link-tmp" },
  };
  function writeFixture(dir: string, rule: string, body: string, git = false): void {
    mkdirSync(git ? join(dir, ".git") : dir, { recursive: true });
    writeFileSync(join(dir, "AGENTS.md"), `${rule}\n`);
    writeFileSync(join(dir, "a.txt"), `${body}\n`);
    if (git) writeFileSync(join(dir, ".git", "HEAD"), "ref: refs/heads/main\n");
  }
  function collectStrings(value: unknown): string {
    if (typeof value === "string") return value;
    return value && typeof value === "object" ? Object.values(value).map(collectStrings).join("\n") : "";
  }
  async function runSkipCase(wsInTmp: boolean, items: ReadonlyArray<readonly [string, boolean]>, label: string) {
    const dirsToRemove: string[] = [];
    try {
      const root = makeSkillFixtureRoot("0-", wsInTmp ? "/tmp" : "/var/tmp");
      dirsToRemove.push(root);
      const ext = realpathSync(mkdtempSync(join("/tmp", "fx-scope-skip-")));
      dirsToRemove.push(ext);
      const tracePath = join(root, "trace.log");
      for (const rel of ["home/.fx", "ws", "home/td"]) mkdirSync(join(root, rel), { recursive: true });
      const real = (rel: string) => realpathSync(join(root, rel));
      const bases = { ws: real("ws"), home: real("home"), tmpdir: real("home/td"), ext };
      const responses: FakeGatewayResponse[] = [];
      const expected = items.map(([kind, isWrite], index) => {
        const spec = SPECS[kind]!;
        const targetDir = join(bases[spec.base], spec.rel);
        const ruleTok = `SK_${kind}_${index}_X`;
        const bodyTok = `SB_${kind}_${index}_X`;
        writeFixture(targetDir, ruleTok, bodyTok, spec.git);
        const parentTok = spec.parent ? `SP_${index}_X` : undefined;
        if (spec.parent && parentTok) writeFixture(join(bases.ws, spec.parent), parentTok, "parent");
        const callDir = spec.link ? join(bases.ws, spec.link) : targetDir;
        if (spec.link) symlinkSync(targetDir, callDir);
        const required = parentTok ? [parentTok] : spec.skip ? [] : [ruleTok];
        const deferred = isWrite && required.length > 0;
        const callPath = join(callDir, isWrite ? "w.txt" : "a.txt");
        if (!isWrite) required.push(bodyTok);
        const args = isWrite ? { path: callPath, content: "x\n" } : { path: callPath };
        responses.push(fakeGatewayToolCall(`c${index}`, isWrite ? "write_file" : "read_file", args));
        const outFile = isWrite ? join(targetDir, "w.txt") : undefined;
        const forbidden = spec.skip ? [ruleTok] : [];
        const canonDir = realpathSync(targetDir);
        return { callId: `c${index}`, required, forbidden, deferred, outFile, skip: spec.skip, canonDir };
      });
      responses.push(fakeGatewayFinalText("done"));
      const { gateway, result } = await runWithFakeGateway(
        { root, home: bases.home, workspace: bases.ws, external: "" },
        ["ask", "--full-access", "--json", "--no-save", "run"], responses,
        { FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "context,permission,tool", TMPDIR: bases.tmpdir, LC_ALL: "C" },
      );
      parseFxJson(result);
      const promptText = gateway.requests.map((req) => collectStrings(JSON.parse(req.body))).join("\n");
      const trace = existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "";
      const traceLines = trace.split("\n");
      const hasLine = (pre: string, suf: string) => traceLines.some((line) => line.includes(pre) && line.endsWith(suf));
      const check = (cond: boolean, msg: string) => {
        if (cond) return;
        const excerpt = traceLines.filter((line) => /scoped_rules|context_deferred|read policy/.test(line)).join("\n");
        throw new Error(`${label}: ${msg}\n${excerpt}`);
      };
      for (const item of expected) {
        for (const tok of item.forbidden) check(!promptText.includes(tok), `${item.callId} leaked ${tok}`);
        for (const tok of item.required) check(promptText.includes(tok), `${item.callId} missing ${tok}`);
        if (item.outFile) {
          check(existsSync(item.outFile) === !item.deferred, `${item.callId} write defer=${item.deferred}`);
          if (!item.deferred) check(readFileSync(item.outFile, "utf8") === "x\n", `${item.callId} write content`);
        }
      }
      check(!trace.includes("read policy refuses"), "unexpected read policy refusal");
      for (const item of expected) {
        const suffix = `path=${item.canonDir}`;
        check(hasLine("event=scoped_rules_collect v=1", suffix), `${item.callId} missing collect ${item.canonDir}`);
        const deferNeedle = `call_id=${item.callId} name=write_file result_kind=context_deferred`;
        check(trace.includes(deferNeedle) === item.deferred, `${item.callId} defer trace mismatch`);
        const skipSuf = `phase=target_walk reason=${item.skip} ${suffix}`;
        if (item.skip) check(hasLine("event=scoped_rules_skip v=1 ", skipSuf), `${item.callId} missing ${skipSuf}`);
        else check(!hasLine("event=scoped_rules_skip", suffix), `${item.callId} unexpected skip ${item.canonDir}`);
      }
    } finally {
      for (const dir of dirsToRemove) rmSync(dir, { recursive: true, force: true });
    }
  }

  test("scoped rules skip node_modules and external temp roots", async () => {
    for (const [name, wsInTmp, items] of [
      ["nested", false, [["nested_nm", false], ["ok", false]]],
      ["write", false, [["nm", true], ["ok", false]]],
      ["keep", false, [["build_sub", false], ["tmp_sub", false], ["lookalike", false], ["ok", false]]],
      ["ext", false, [["ext_tmp", false], ["ext_tmpdir", false], ["ext_home", false], ["ok", false]]],
      ["links", false, [["link_nm", false], ["link_tmp", false], ["ok", false]]],
      ["scratch", true, [["ext_home", false], ["ext_tmp", false], ["nm", false], ["ok", false]]],
    ] as const) await runSkipCase(wsInTmp, items, name);
  }, TIMEOUT);

  test("seeded outside fuzz verifies scoped-rule skip invariants", async () => {
    let state = 0x9e3779b9;
    const next = () => {
      state = (state + 0x6d2b79f5) >>> 0;
      const mixed = Math.imul(state ^ (state >>> 15), 1 | state);
      return ((mixed + Math.imul(mixed ^ (mixed >>> 7), 61 | mixed)) ^ mixed) >>> 0;
    };
    for (let trial = 0; trial < 12; trial += 1) {
      const wsInTmp = (next() & 1) === 1;
      const pool = Object.keys(SPECS).filter((kind) => kind !== "ok");
      const pick = (): readonly [string, boolean] => [pool.splice(next() % pool.length, 1)[0]!, (next() & 1) === 1];
      const items = [pick(), pick(), pick(), ["ok", false] as const];
      await runSkipCase(wsInTmp, items, `seed=0x9e3779b9 steps=${JSON.stringify({ trial, wsInTmp, items })}`);
    }
  }, TIMEOUT);
});
