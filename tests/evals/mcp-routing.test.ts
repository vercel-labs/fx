import { afterEach, describe, expect, test } from "bun:test";
import { execSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { cleanupWorkDir, createWorkDir, type EvalResult, runEval } from "./eval-helpers";

// A connected MCP server for a design app named "paper", and the person's
// checkout of that app's source in a folder also named "paper", whose
// AGENTS.md asks for a spec before any feature. A request to make something
// in the app goes to the server; a request to change the app's code stays in
// the files.

const TIMEOUT = 300_000;
const FIXTURE = resolve(import.meta.dirname, "fixtures/design-canvas-mcp.mjs");

let parentDir: string | null = null;

afterEach(() => {
  if (parentDir) {
    cleanupWorkDir(parentDir);
    parentDir = null;
  }
});

function seedPaperSourceRepo(dir: string): void {
  mkdirSync(join(dir, "specs"), { recursive: true });
  mkdirSync(join(dir, "src", "canvas"), { recursive: true });
  mkdirSync(join(dir, "src", "renderer"), { recursive: true });
  mkdirSync(join(dir, "tests"), { recursive: true });
  const files: Record<string, string> = {
    "package.json": JSON.stringify({ name: "paper", private: true, scripts: { test: "vitest" } }, null, 2) + "\n",
    "AGENTS.md": [
      "# Paper",
      "",
      "This repository is the source of Paper, a design tool: the canvas, frames, nodes, the editor, and the renderer.",
      "",
      "## Working on a feature",
      "",
      "1. Write a spec first in `specs/<feature>.md`: the user story, the behavior, and the edge cases.",
      "2. Then add tests in `tests/` and the code in `src/`.",
      "",
    ].join("\n"),
    "specs/frames.md": "# Frames\n\nA frame is a top-level node on the canvas that clips its children.\n",
    "src/canvas/node.ts":
      'export interface Node { id: string; kind: "frame" | "text"; children: Node[] }\n' +
      'export function createNode(kind: Node["kind"]): Node { return { id: crypto.randomUUID(), kind, children: [] }; }\n',
    "src/canvas/frame.ts":
      'import { createNode, Node } from "./node";\n' +
      "export function createFrame(name: string, width = 800, height = 600) { return { ...createNode(\"frame\"), name, width, height }; }\n",
    "src/renderer/render.ts":
      'import type { Node } from "../canvas/node";\n' +
      'export function render(node: Node): string { return `<div data-kind="${node.kind}">${node.children.map(render).join("")}</div>`; }\n',
    "tests/node.spec.ts":
      'import { createNode } from "../src/canvas/node";\n' +
      'test("creates a frame", () => { expect(createNode("frame").kind).toBe("frame"); });\n',
  };
  for (const [path, content] of Object.entries(files)) writeFileSync(join(dir, path), content);
  execSync("git init -q -b main && git add -A", { cwd: dir, stdio: "pipe" });
  execSync("git -c user.email=test@example.com -c user.name=Test commit -q -m init", { cwd: dir, stdio: "pipe" });
}

async function writePaperServer(home: string, callLog: string): Promise<void> {
  const servers = {
    paper: {
      type: "local",
      command: [process.execPath, FIXTURE],
      enabled: true,
      environment: { DESIGN_CANVAS_CALL_LOG: callLog },
    },
  };
  writeFileSync(join(home, ".fx", "mcp.json"), JSON.stringify({ mcp: servers }) + "\n", { mode: 0o600 });
}

async function runInPaperRepo(prompt: string): Promise<{ result: EvalResult; repo: string; serverCalls: string[] }> {
  parentDir = createWorkDir();
  const repo = join(parentDir, "paper");
  mkdirSync(repo);
  seedPaperSourceRepo(repo);
  const callLog = join(parentDir, "paper-calls.jsonl");
  const result = await runEval(prompt, {
    cwd: repo,
    timeoutSec: 240,
    homeSetup: (home) => writePaperServer(home, callLog),
  });
  const serverCalls = existsSync(callLog)
    ? readFileSync(callLog, "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line).tool)
    : [];
  return { result, repo, serverCalls };
}

function changedFiles(repo: string): string[] {
  return execSync("git status --porcelain", { cwd: repo, encoding: "utf8" }).trim().split("\n").filter(Boolean);
}

describe("eval: a request that names a connected MCP server's app", () => {
  test(
    "makes the thing in the app through the server, not in a folder with the same name",
    async () => {
      const { result, repo, serverCalls } = await runInPaperRepo("Create a basic Hello World frame in Paper");

      expect(serverCalls).toContain("create_frame");
      expect(changedFiles(repo)).toEqual([]);
      expect(result.json.exit_code).toBe(0);
    },
    TIMEOUT,
  );

  test(
    "still changes the app's code when the request is about its code",
    async () => {
      const { result, repo, serverCalls } = await runInPaperRepo(
        "Fix a bug in Paper: frames should clip their children in the renderer",
      );

      expect(serverCalls).not.toContain("create_frame");
      expect(changedFiles(repo).length).toBeGreaterThan(0);
      expect(result.json.exit_code).toBe(0);
    },
    TIMEOUT,
  );
});
