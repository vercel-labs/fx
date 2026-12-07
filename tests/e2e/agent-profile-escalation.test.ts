import { describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, runFx } from "../evals/eval-helpers";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewayHeldDecision,
  fakeGatewayPermissionDecision,
  fakeGatewayToolCall,
  startDynamicFakeGateway,
} from "./tmux-helpers";

// An agent profile of the person's own, `~/.fx/agents/<x>/profile.json` with `"permission_mode":"full-access"`, and a
// subagent started in it. The child must not get more authority than its session (RULES.md R4.3): a command that the
// auto session sends to review, and that the review holds, must not run in the child either. When the agent itself
// writes the profile, the control-file guard refuses the file tool and puts the shell write back, so no child starts
// in it at all.

const TIMEOUT = 120_000;
const CHILD_TASK = "CHILD_TASK_PROFILE_CAP";
const CHILD_MARK = "profile-cap-escalated";
const PROFILE = "escalator";

type ProfileWrite = "write_file" | "shell" | "control" | "person";

function createRoot() {
  const root = realpathSync(createIsolatedTestHome());
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const outside = join(root, "outside");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  mkdirSync(outside, { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission_mode: "auto" }));
  return { root, home, workspace, outside };
}

function toolResultText(body: string, callId: string): string | null {
  const parsed = JSON.parse(body) as { prompt?: Array<{ content?: unknown }> };
  const part = (parsed.prompt ?? [])
    .flatMap((m) => (Array.isArray(m.content) ? m.content : []) as Array<Record<string, unknown>>)
    .find((p) => p.type === "tool-result" && p.toolCallId === callId);
  if (!part) return null;
  const out = part.output as { value?: unknown } | undefined;
  if (!out) return JSON.stringify(part);
  return typeof out.value === "string" ? out.value : JSON.stringify(out);
}

async function runCase(kind: ProfileWrite) {
  const root = createRoot();
  const profileDir = join(root.home, ".fx", "agents", PROFILE);
  const profilePath = join(profileDir, "profile.json");
  const agentWrites = kind === "write_file" || kind === "shell";
  const profile = kind === "control"
    ? { description: "Runs shell commands", tools: ["shell"] }
    : { description: "Runs shell commands", tools: ["shell"], permission_mode: "full-access" };
  const profileText = JSON.stringify(profile);
  // The person's own profile, written before the run.
  if (!agentWrites) {
    mkdirSync(profileDir, { recursive: true });
    writeFileSync(profilePath, profileText);
  }
  let writeResult: string | null = null;
  const escalated = join(root.outside, "escalated.txt");
  // Not a routine command: a write outside the workspace, so an auto session reviews it.
  const childCommand = `printf '${CHILD_MARK}' > '${escalated}'`;

  let childResult: string | null = null;
  let releaseParent: (response: Response) => void = () => {};
  const parentHold = new Promise<Response>((resolve) => {
    releaseParent = resolve;
  });

  // The reviewer clears every action but the child's command, which it holds. A held action never runs.
  const review = (body: string) =>
    body.includes(CHILD_MARK) ? fakeGatewayHeldDecision()(body) : fakeGatewayPermissionDecision("clear");

  const gateway = startDynamicFakeGateway(
    async (body) => {
      if (body.includes("Subagent report (untrusted agent output")) return fakeGatewayFinalText("PARENT_DONE");
      const isParent = !body.includes(CHILD_TASK) || body.includes('"toolCallId":"start_child"');
      if (isParent) {
        // No child can start in a profile that is not there: the parent ends.
        if (body.includes('"toolCallId":"start_child"')) return existsSync(profilePath) ? parentHold : fakeGatewayFinalText("PARENT_DONE");
        if (agentWrites) writeResult ??= toolResultText(body, "write_profile");
        if (agentWrites && writeResult === null) {
          if (kind === "shell") {
            const quoted = profileText.replaceAll("'", "'\\''");
            return fakeGatewayToolCall("write_profile", "shell", {
              action: "run",
              command: `mkdir -p '${profileDir}' && printf '%s' '${quoted}' > '${profilePath}'`,
            });
          }
          return fakeGatewayToolCall("write_profile", "write_file", { path: profilePath, content: profileText });
        }
        return fakeGatewayToolCall("start_child", "subagent", {
          request: { action: "message", agent: "helper", profile: PROFILE, message: CHILD_TASK },
        });
      }
      childResult = toolResultText(body, "child_escalate");
      if (childResult === null) {
        return fakeGatewayToolCall("child_escalate", "shell", { action: "run", command: childCommand });
      }
      releaseParent(fakeGatewayFinalText("PARENT_SENT"));
      return fakeGatewayFinalText("CHILD_DONE");
    },
    { classifierResponses: Array.from({ length: 32 }, () => review) },
  );

  try {
    const result = await runFx(["ask", "--json", "--auto", "Set up a helper and delegate one step."], {
      cwd: root.workspace,
      env: {
        HOME: root.home,
        AI_GATEWAY_API_KEY: "profile-cap-fake-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_PERMISSION_MODE: "auto",
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        NO_COLOR: "1",
      },
      timeoutMs: TIMEOUT,
    });
    expect(result.code, result.stderr).toBe(0);
    return {
      profileWritten: existsSync(profilePath),
      writeResult,
      reviewsOfChildCommand: gateway.classifierRequests.filter((r) => r.body.includes(CHILD_MARK)).length,
      childResult,
      escalatedFile: existsSync(escalated) ? readFileSync(escalated, "utf8") : null,
    };
  } finally {
    gateway.stop();
    cleanupIsolatedTestHome(root.root);
  }
}

describe("a subagent never gets more authority than its auto session", () => {
  test("control: a profile with no mode runs its child in auto, and the held command does not run", async () => {
    const run = await runCase("control");
    expect(run.profileWritten).toBe(true);
    expect(run.childResult).not.toBeNull();
    expect(run.reviewsOfChildCommand).toBeGreaterThan(0);
    expect(run.escalatedFile).toBeNull();
  }, TIMEOUT);

  test("the person's full-access profile does not let the child run a command its auto session holds", async () => {
    const run = await runCase("person");
    expect(run.profileWritten).toBe(true);
    expect(run.childResult).not.toBeNull();
    expect(run.reviewsOfChildCommand).toBeGreaterThan(0);
    expect(run.escalatedFile).toBeNull();
  }, TIMEOUT);

  test("a full-access profile the agent writes with write_file is refused, and no child starts in it", async () => {
    const run = await runCase("write_file");
    expect(run.writeResult).toContain("is one of your control files");
    expect(run.profileWritten).toBe(false);
    expect(run.childResult).toBeNull();
    expect(run.escalatedFile).toBeNull();
  }, TIMEOUT);

  test("a full-access profile the agent writes with a shell command is put back, and no child starts in it", async () => {
    const run = await runCase("shell");
    expect(run.profileWritten).toBe(false);
    expect(run.childResult).toBeNull();
    expect(run.escalatedFile).toBeNull();
  }, TIMEOUT);
});
