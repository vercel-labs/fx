#!/usr/bin/env bun
/**
 * Fake sandbox provider speaking the fx sandbox protocol (JSON-RPC 2.0 over stdio)
 * for deterministic E2E and TLA+ driver tests (no network, R7.3).
 *
 * Environment controls:
 * - FAKE_PROVIDER_STATE: directory storing boxes and snapshots
 * - FAKE_PROVIDER_LOG: JSONL path recording requests and received env keys
 * - FAKE_PROVIDER_FAULT_FILE: optional JSON file enabling fault modes
 * - FAKE_PROVIDER_NAME: provider name reported in initialize (default "fake")
 */
import { type ChildProcess, spawn } from "node:child_process";
import {
  appendFileSync,
  copyFileSync,
  cpSync,
  existsSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { dirname, join, resolve } from "node:path";

const stateRoot = process.env.FAKE_PROVIDER_STATE;
const logPath = process.env.FAKE_PROVIDER_LOG;
const faultFile = process.env.FAKE_PROVIDER_FAULT_FILE;
const providerName = process.env.FAKE_PROVIDER_NAME || "fake";

// Interactive connect subcommand mode: `fake-sandbox-provider.ts --connect <box> <workdir>`
if (process.argv[2] === "--connect") {
  const box = process.argv[3] ?? "";
  const workdir = process.argv[4] ?? "";
  if (!stateRoot || !box) {
    process.stderr.write("Error: missing connect args\n");
    process.exit(1);
  }
  const fsRoot = join(stateRoot, "boxes", box, "fs");
  const normalized = workdir.startsWith("/") ? workdir.slice(1) : workdir;
  const targetDir = workdir ? join(fsRoot, normalized) : fsRoot;
  mkdirSync(targetDir, { recursive: true });
  const sh = spawn("sh", [], {
    cwd: targetDir,
    stdio: "inherit",
    env: {
      PATH: process.env.PATH ?? "/usr/bin:/bin",
      HOME: process.env.HOME ?? "/tmp",
      FX_SANDBOX_FS_ROOT: fsRoot,
    },
  });
  sh.on("exit", (code, sig) => {
    process.exit(code ?? (sig ? 143 : 1));
  });
} else {
  runServer();
}

type Faults = {
  bad_json_init?: boolean;
  wrong_version?: boolean;
  oversized_init?: boolean;
  no_shell?: boolean;
  no_snapshot?: boolean;
  snapshot_create_fail?: boolean;
  snapshot_remove_fail?: boolean;
  no_extend?: boolean;
  no_setup?: boolean;
  not_signed_in?: boolean;
  not_ready?: boolean;
  destination?: string;
  create_fail?: boolean;
  snapshot_not_found?: boolean;
  crash_mid_exec?: boolean;
  bad_json_mid_exec?: boolean;
  oversized_mid_exec?: boolean;
  kill_fail?: boolean;
  kill_leaves_running?: boolean;
  leak_foreign_prefix?: boolean;
  connect_in_checkout?: string;
  list_page_size?: number;
};

type RunningExec = {
  child: ChildProcess;
  sandbox: string;
  killedByRpc: boolean;
};

function readFaults(): Faults {
  if (faultFile && existsSync(faultFile)) {
    try {
      return JSON.parse(readFileSync(faultFile, "utf8")) as Faults;
    } catch {
      return {};
    }
  }
  return {};
}

function logEvent(entry: Record<string, unknown>): void {
  if (!logPath) return;
  mkdirSync(dirname(logPath), { recursive: true });
  appendFileSync(logPath, `${JSON.stringify({ ts: Date.now(), ...entry })}\n`);
}

function writeFrame(obj: Record<string, unknown>): void {
  process.stdout.write(`${JSON.stringify(obj)}\n`);
}

function sendResult(id: number | string, result: unknown): void {
  writeFrame({ jsonrpc: "2.0", id, result });
}

function sendError(id: number | string, code: number, message: string): void {
  writeFrame({ jsonrpc: "2.0", id, error: { code, message } });
}

function boxDir(name: string): string {
  return join(stateRoot!, "boxes", name);
}

function snapDir(id: string): string {
  return join(stateRoot!, "snapshots", id);
}

function mapPath(box: string, remotePath: string): string {
  const fsRoot = join(boxDir(box), "fs");
  const norm = remotePath.startsWith("/") ? remotePath.slice(1) : remotePath;
  return join(fsRoot, norm);
}

function readBoxMeta(name: string): { name: string; status: string; created_ms: number; snapshot?: string } | null {
  const p = join(boxDir(name), "meta.json");
  if (!existsSync(p)) return null;
  try {
    return JSON.parse(readFileSync(p, "utf8"));
  } catch {
    return null;
  }
}

function writeBoxMeta(name: string, meta: Record<string, unknown>): void {
  mkdirSync(boxDir(name), { recursive: true });
  writeFileSync(join(boxDir(name), "meta.json"), JSON.stringify(meta));
}

function killGroup(pid: number): boolean {
  if (pid <= 1) return false;
  try {
    process.kill(-pid, "SIGTERM");
  } catch {
    try {
      process.kill(pid, "SIGTERM");
    } catch {
      return true;
    }
  }
  const deadline = Date.now() + 500;
  while (Date.now() < deadline) {
    try {
      process.kill(-pid, 0);
      Bun.sleepSync(20);
    } catch {
      return true;
    }
  }
  try {
    process.kill(-pid, "SIGKILL");
  } catch {
    // already exited
  }
  return true;
}

function runServer(): void {
  if (!stateRoot) {
    process.stderr.write("Error: FAKE_PROVIDER_STATE is not set\n");
    process.exit(1);
  }
  mkdirSync(join(stateRoot, "boxes"), { recursive: true });
  mkdirSync(join(stateRoot, "snapshots"), { recursive: true });

  // Log received environment variable names (never values) on startup so tests
  // can prove model keys never enter the provider process.
  logEvent({
    event: "startup",
    envKeys: Object.keys(process.env).sort(),
    cwd: process.cwd(),
  });

  const activeExecs = new Map<number | string, RunningExec>();
  let initialized = false;
  let buf = "";

  process.stdin.setEncoding("utf8");
  process.stdin.on("data", (chunk: string) => {
    buf += chunk;
    while (true) {
      const nl = buf.indexOf("\n");
      if (nl === -1) break;
      const line = buf.slice(0, nl).replace(/\r$/, "");
      buf = buf.slice(nl + 1);
      if (line.length === 0) continue;
      handleLine(line);
    }
  });

  process.stdin.on("end", () => {
    for (const running of activeExecs.values()) {
      if (running.child.pid) killGroup(running.child.pid);
    }
    process.exit(0);
  });

  function handleLine(line: string): void {
    let msg: { jsonrpc?: unknown; id?: number | string; method?: string; params?: Record<string, unknown> };
    try {
      msg = JSON.parse(line);
    } catch {
      sendError(0, -32700, "parse error");
      return;
    }
    const id = msg.id;
    const method = msg.method ?? "";
    const params = (msg.params ?? {}) as Record<string, unknown>;
    const faults = readFaults();

    logEvent({ method, id, params: sanitizeParamsForLog(method, params) });

    if (id === undefined) return;

    if (method === "initialize") {
      if (faults.bad_json_init) {
        process.stdout.write("{not valid json\n");
        return;
      }
      if (faults.oversized_init) {
        process.stdout.write(`{"jsonrpc":"2.0","id":${JSON.stringify(id)},"result":{"pad":"${"x".repeat(1_200_000)}"}}\n`);
        return;
      }
      if (faults.wrong_version) {
        sendResult(id, { protocolVersion: 99, name: providerName, version: "1.0.0", features: [] });
        return;
      }
      initialized = true;
      const features: string[] = [];
      if (!faults.no_setup) features.push("setup");
      if (!faults.no_snapshot) features.push("snapshot");
      if (!faults.no_shell) features.push("shell");
      if (!faults.no_extend) features.push("extend");
      sendResult(id, {
        protocolVersion: 1,
        name: providerName,
        version: "1.0.0-fake",
        features,
      });
      return;
    }

    if (!initialized) {
      sendError(id, -32600, "not initialized");
      return;
    }

    switch (method) {
      case "auth/status": {
        const signedIn = !faults.not_signed_in;
        const linkedPath = join(stateRoot!, "linked.json");
        let linked: { team?: string; project?: string; destination?: string } | null = null;
        if (existsSync(linkedPath)) {
          try {
            linked = JSON.parse(readFileSync(linkedPath, "utf8")) as {
              team?: string;
              project?: string;
              destination?: string;
            };
          } catch {}
        }
        const ready = signedIn && (!faults.not_ready || linked !== null);
        sendResult(id, {
          signedIn,
          ready,
          account: signedIn ? "example-user" : null,
          destination: ready ? (linked?.destination ?? faults.destination ?? "team_example_1/prj_example_1") : null,
          team: ready ? (linked?.team ?? "team_example_1") : null,
          project: ready ? (linked?.project ?? "fx-sandbox") : null,
          version: "1.0.0-fake",
          loginHint: signedIn ? null : `Sign in to ${providerName} first.`,
          setupHint: ready ? null : `Configure ${providerName} team and project first.`,
          notes: [],
        });
        return;
      }

      case "sandbox/create": {
        if (faults.create_fail) {
          sendError(id, -32603, "simulated create failure");
          return;
        }
        const name = String(params.name ?? "");
        if (!name) {
          sendError(id, -32602, "missing name");
          return;
        }
        const snapshot = typeof params.snapshot === "string" && params.snapshot.length > 0 ? params.snapshot : null;
        if (snapshot) {
          if (faults.snapshot_not_found || !existsSync(join(snapDir(snapshot), "fs"))) {
            sendError(id, -32011, `Snapshot ${snapshot} not found`);
            return;
          }
        }
        if (existsSync(boxDir(name))) {
          sendError(id, -32010, `Sandbox '${name}' already exists`);
          return;
        }
        const fsRoot = join(boxDir(name), "fs");
        mkdirSync(fsRoot, { recursive: true });
        if (snapshot) {
          cpSync(join(snapDir(snapshot), "fs"), fsRoot, { recursive: true });
        }
        writeBoxMeta(name, {
          name,
          status: "running",
          created_ms: Date.now(),
          snapshot,
          vcpus: params.vcpus ?? null,
          timeoutMinutes: params.timeoutMinutes ?? 30,
        });
        sendResult(id, { sandbox: name, workdir: "/work" });
        return;
      }

      case "sandbox/exec": {
        const sandbox = String(params.sandbox ?? "");
        const argv = Array.isArray(params.argv) ? params.argv.map(String) : [];
        const cwd = typeof params.cwd === "string" ? params.cwd : null;
        const extraEnv = (params.env && typeof params.env === "object" ? params.env : {}) as Record<string, string>;

        const meta = readBoxMeta(sandbox);
        if (!meta) {
          sendError(id, -32012, `Sandbox '${sandbox}' not found`);
          return;
        }
        if (meta.status !== "running") {
          sendError(id, -32013, `Sandbox '${sandbox}' is ${meta.status}`);
          return;
        }
        if (argv.length === 0) {
          sendError(id, -32602, "empty argv");
          return;
        }

        const fsRoot = join(boxDir(sandbox), "fs");
        let mappedArgv = [...argv];
        if (mappedArgv[0] === "setsid") {
          // On macOS there is no `setsid` binary; spawn with detached:true gives a new process group!
          mappedArgv = mappedArgv.slice(1);
        }
        if (mappedArgv.length >= 2 && mappedArgv[0] === "sh" && mappedArgv[1]!.startsWith("/tmp/fx-sandbox/")) {
          mappedArgv[1] = mapPath(sandbox, mappedArgv[1]!);
        }

        const workCwd = cwd ? mapPath(sandbox, cwd) : fsRoot;
        const effectiveCwd = existsSync(workCwd) ? workCwd : fsRoot;

        const childEnv: Record<string, string> = {
          PATH: process.env.PATH ?? "/usr/bin:/bin",
          HOME: process.env.HOME ?? "/tmp",
          FX_SANDBOX_FS_ROOT: fsRoot,
        };
        for (const [k, v] of Object.entries(extraEnv)) {
          childEnv[k] = String(v);
        }

        const child = spawn(mappedArgv[0]!, mappedArgv.slice(1), {
          cwd: effectiveCwd,
          env: childEnv,
          stdio: ["ignore", "pipe", "pipe"],
          detached: true,
        });

        const running: RunningExec = { child, sandbox, killedByRpc: false };
        activeExecs.set(id, running);

        let sentFault = false;
        child.stdout.on("data", (chunk: Buffer) => {
          if (faults.crash_mid_exec && !sentFault) {
            sentFault = true;
            process.exit(17);
          }
          if (faults.bad_json_mid_exec && !sentFault) {
            sentFault = true;
            process.stdout.write("not-json-frame\n");
            return;
          }
          if (faults.oversized_mid_exec && !sentFault) {
            sentFault = true;
            process.stdout.write(`{"jsonrpc":"2.0","method":"exec/output","params":{"id":${JSON.stringify(id)},"stream":"stdout","data":"${"A".repeat(1_200_000)}"}}\n`);
            return;
          }
          writeFrame({
            jsonrpc: "2.0",
            method: "exec/output",
            params: { id, stream: "stdout", data: chunk.toString("base64"), encoding: "base64" },
          });
        });

        child.stderr.on("data", (chunk: Buffer) => {
          writeFrame({
            jsonrpc: "2.0",
            method: "exec/output",
            params: { id, stream: "stderr", data: chunk.toString("base64"), encoding: "base64" },
          });
        });

        child.on("error", (err) => {
          activeExecs.delete(id);
          sendError(id, -32014, `spawn failed: ${err.message}`);
        });

        child.on("close", (code, sig) => {
          activeExecs.delete(id);
          const exitCode = code ?? (sig ? 143 : 1);
          sendResult(id, { exitCode });
        });
        return;
      }

      case "sandbox/kill": {
        const execId = params.execId as number | string;
        if (faults.kill_fail) {
          sendError(id, -32015, "simulated kill failure");
          return;
        }
        const running = activeExecs.get(execId);
        if (!running) {
          sendResult(id, { killed: true });
          return;
        }
        running.killedByRpc = true;
        if (faults.kill_leaves_running) {
          sendResult(id, { killed: false });
          return;
        }
        const ok = running.child.pid ? killGroup(running.child.pid) : true;
        sendResult(id, { killed: ok });
        return;
      }

      case "fs/upload": {
        const sandbox = String(params.sandbox ?? "");
        const localPath = String(params.localPath ?? "");
        const remotePath = String(params.remotePath ?? "");
        const meta = readBoxMeta(sandbox);
        if (!meta) {
          sendError(id, -32012, `Sandbox '${sandbox}' not found`);
          return;
        }
        if (meta.status !== "running") {
          sendError(id, -32013, `Sandbox '${sandbox}' is ${meta.status}`);
          return;
        }
        try {
          const dst = mapPath(sandbox, remotePath);
          mkdirSync(dirname(dst), { recursive: true });
          copyFileSync(localPath, dst);
          const sz = statSync(dst).size;
          sendResult(id, { bytes: sz });
        } catch (err) {
          sendError(id, -32016, `upload failed: ${(err as Error).message}`);
        }
        return;
      }

      case "fs/download": {
        const sandbox = String(params.sandbox ?? "");
        const remotePath = String(params.remotePath ?? "");
        const localPath = String(params.localPath ?? "");
        const meta = readBoxMeta(sandbox);
        if (!meta) {
          sendError(id, -32012, `Sandbox '${sandbox}' not found`);
          return;
        }
        try {
          const src = mapPath(sandbox, remotePath);
          mkdirSync(dirname(localPath), { recursive: true });
          copyFileSync(src, localPath);
          const sz = statSync(localPath).size;
          sendResult(id, { bytes: sz });
        } catch (err) {
          sendError(id, -32016, `download failed: ${(err as Error).message}`);
        }
        return;
      }

      case "sandbox/list": {
        const prefix = String(params.prefix ?? "");
        const includeStopped = params.includeStopped !== false;
        const limit = typeof params.limit === "number" && params.limit > 0
          ? params.limit
          : (faults.list_page_size ?? 50);
        const cursorNum = typeof params.cursor === "string" ? Number.parseInt(params.cursor, 10) || 0 : 0;

        const boxesRoot = join(stateRoot!, "boxes");
        const all: Array<{ name: string; status: string }> = [];
        for (const entry of readdirSync(boxesRoot).sort()) {
          const meta = readBoxMeta(entry);
          if (!meta) continue;
          if (!includeStopped && meta.status !== "running") continue;
          if (!faults.leak_foreign_prefix && prefix && !entry.startsWith(prefix)) continue;
          all.push({ name: meta.name, status: meta.status });
        }
        if (faults.leak_foreign_prefix && cursorNum === 0) {
          all.push({ name: "fxa-foreign000001", status: "stopped" });
          all.push({ name: "fxs-other000-111122223333", status: "stopped" });
        }
        const slice = all.slice(cursorNum, cursorNum + limit);
        const nextCursor = cursorNum + limit < all.length ? String(cursorNum + limit) : null;
        sendResult(id, { sandboxes: slice, nextCursor, truncated: false });
        return;
      }

      case "sandbox/remove": {
        const names = Array.isArray(params.names) ? params.names.map(String) : [];
        const deleteOrphanSnapshots = params.deleteOrphanSnapshots === true;
        const removed: string[] = [];
        const failed: Array<{ name: string; message: string }> = [];
        for (const name of names) {
          const dir = boxDir(name);
          if (deleteOrphanSnapshots) {
            const snapsRoot = join(stateRoot!, "snapshots");
            if (existsSync(snapsRoot)) {
              for (const sid of readdirSync(snapsRoot)) {
                const sMetaPath = join(snapsRoot, sid, "meta.json");
                if (!existsSync(sMetaPath)) continue;
                try {
                  const sm = JSON.parse(readFileSync(sMetaPath, "utf8")) as Record<string, unknown>;
                  if (sm.sourceBox === name) {
                    rmSync(join(snapsRoot, sid), { recursive: true, force: true });
                  }
                } catch {
                  // ignore
                }
              }
            }
          }
          if (existsSync(dir)) {
            rmSync(dir, { recursive: true, force: true });
          }
          // Already absent counts as removed.
          removed.push(name);
        }
        sendResult(id, { removed, failed });
        return;
      }

      case "sandbox/extend": {
        if (faults.no_extend) {
          sendError(id, -32003, "extend not supported");
          return;
        }
        const sandbox = String(params.sandbox ?? "");
        const meta = readBoxMeta(sandbox);
        if (!meta) {
          sendError(id, -32012, `Sandbox '${sandbox}' not found`);
          return;
        }
        if (meta.status !== "running") {
          sendError(id, -32013, `Sandbox '${sandbox}' is ${meta.status}`);
          return;
        }
        sendResult(id, { ok: true });
        return;
      }

      case "snapshot/create": {
        if (faults.no_snapshot) {
          sendError(id, -32003, "snapshot not supported");
          return;
        }
        if (faults.snapshot_create_fail) {
          sendError(id, -32014, "simulated snapshot create failure");
          return;
        }
        const sandbox = String(params.sandbox ?? "");
        const meta = readBoxMeta(sandbox);
        if (!meta) {
          sendError(id, -32012, `Sandbox '${sandbox}' not found`);
          return;
        }
        const snapId = `snap_${Date.now().toString(36)}${Math.random().toString(36).slice(2, 8)}`;
        const dst = join(snapDir(snapId), "fs");
        mkdirSync(dst, { recursive: true });
        cpSync(join(boxDir(sandbox), "fs"), dst, { recursive: true });
        writeFileSync(join(snapDir(snapId), "meta.json"), JSON.stringify({ id: snapId, sourceBox: sandbox }));
        if (params.stop) {
          meta.status = "stopped";
          writeBoxMeta(sandbox, meta);
        }
        sendResult(id, { snapshot: snapId, sizeBytes: 1610612736 });
        return;
      }

      case "snapshot/remove": {
        if (faults.no_snapshot) {
          sendError(id, -32003, "snapshot not supported");
          return;
        }
        if (faults.snapshot_remove_fail) {
          sendError(id, -32014, "simulated snapshot remove failure");
          return;
        }
        const snapId = String(params.snapshot ?? "");
        if (!/^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$/.test(snapId) || snapId.includes("..")) {
          sendError(id, -32602, "invalid snapshot id");
          return;
        }
        if (snapId && existsSync(snapDir(snapId))) {
          rmSync(snapDir(snapId), { recursive: true, force: true });
        }
        sendResult(id, { removed: true });
        return;
      }

      case "sandbox/connect": {
        if (faults.no_shell) {
          sendError(id, -32003, "shell not supported");
          return;
        }
        const sandbox = String(params.sandbox ?? "");
        const workdir = typeof params.workdir === "string" ? params.workdir : "";
        if (faults.connect_in_checkout) {
          sendResult(id, { argv: [faults.connect_in_checkout], cwd: null });
          return;
        }
        sendResult(id, {
          argv: [process.execPath, resolve(process.argv[1]!), "--connect", sandbox, workdir],
          cwd: null,
          env: { FAKE_PROVIDER_STATE: stateRoot! },
        });
        return;
      }

      case "setup/options": {
        if (faults.no_setup) {
          sendError(id, -32003, "setup not supported");
          return;
        }
        const selected =
          params.selected && typeof params.selected === "object"
            ? (params.selected as Record<string, string>)
            : {};
        const step = typeof params.step === "string" ? params.step : "";
        if (step === "team" || !selected.team) {
          sendResult(id, {
            done: false,
            step: "team",
            prompt: "Pick a team",
            options: [
              { id: "team_example_1", label: "Example Team", canCreate: false },
              { id: "team_example_2", label: "Second Team", canCreate: false },
            ],
          });
          return;
        }
        if (step === "project" || !selected.project) {
          sendResult(id, {
            done: false,
            step: "project",
            prompt: "Pick a project",
            options: [{ id: "fx-sandbox", label: "fx-sandbox", canCreate: true }],
          });
          return;
        }
        sendResult(id, {
          done: true,
          options: [],
        });
        return;
      }

      case "setup/apply": {
        if (faults.no_setup) {
          sendError(id, -32003, "setup not supported");
          return;
        }
        const selected =
          params.selected && typeof params.selected === "object"
            ? (params.selected as Record<string, string>)
            : {};
        const team = String(selected.team ?? "");
        const project = String(selected.project ?? "");
        if (!team || !project) {
          sendError(id, -32602, "missing team or project in selected");
          return;
        }
        const destination = `${team}/${project}`;
        writeFileSync(join(stateRoot!, "linked.json"), JSON.stringify({ team, project, destination }));
        sendResult(id, {
          ready: true,
          destination,
          summary: `Linked ${providerName} to ${destination}.`,
        });
        return;
      }

      default:
        sendError(id, -32601, `method not found: ${method}`);
    }
  }
}

function sanitizeParamsForLog(method: string, params: Record<string, unknown>): Record<string, unknown> {
  if (method !== "sandbox/exec" || !params.env || typeof params.env !== "object") return params;
  return { ...params, env: Object.keys(params.env as Record<string, unknown>).sort() };
}
