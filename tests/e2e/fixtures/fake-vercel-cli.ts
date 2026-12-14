#!/usr/bin/env bun
/**
 * Fake `vercel` CLI for deterministic E2E and TLA+ driver tests (no network, R7.3).
 *
 * Emulates the measured Vercel Sandbox CLI behaviors from provider/spike-log.md:
 * - Every CLI error exits 1 with an `Error:` line on stderr.
 * - `sandbox exec` echoes `$ <argv>` as the first stderr line and streams stdout/stderr live.
 * - Receiving SIGTERM exits the CLI immediately without stopping the remote child;
 *   only a second `exec` running the helper's `kill` stops the remote process group.
 * - `--env NAME` forwards `process.env[NAME]` without putting the value in argv.
 * - `link` writes `.vercel/project.json` and `.env.local` (which fx must delete).
 */
import { spawn } from "node:child_process";
import {
  appendFileSync,
  copyFileSync,
  cpSync,
  existsSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
  writeSync,
} from "node:fs";
import { dirname, join, resolve } from "node:path";

const stateRoot = process.env.FAKE_VERCEL_STATE;
const logPath = process.env.FAKE_VERCEL_LOG;
const faultFile = process.env.FAKE_VERCEL_FAULT_FILE;

if (!stateRoot) {
  process.stderr.write("Error: FAKE_VERCEL_STATE is not set\n");
  process.exit(1);
}

const rawArgs = process.argv.slice(2);

function readFaults(): Record<string, unknown> {
  if (faultFile && existsSync(faultFile)) {
    try {
      return JSON.parse(readFileSync(faultFile, "utf8")) as Record<string, unknown>;
    } catch {
      return {};
    }
  }
  const envFault = process.env.FAKE_VERCEL_FAULT;
  if (!envFault) return {};
  return { [envFault]: true };
}

function writeFaults(faults: Record<string, unknown>): void {
  if (!faultFile) return;
  writeFileSync(faultFile, JSON.stringify(faults));
}

function logCall(entry: Record<string, unknown>): void {
  if (!logPath) return;
  mkdirSync(dirname(logPath), { recursive: true });
  appendFileSync(logPath, `${JSON.stringify({ ts: Date.now(), ...entry })}\n`);
}

function fail(msg: string, code = 1): never {
  process.stderr.write(`${msg}\n`);
  process.exit(code);
}

// Parse top-level flags (e.g. `--cwd <dir>`, `--scope`, `--project`) before command.
let cwdFlag: string | null = null;
let sawScopeFlag = false;
let sawProjectFlag = false;
let idx = 0;
while (idx < rawArgs.length) {
  const arg = rawArgs[idx]!;
  if (arg === "--cwd") {
    cwdFlag = rawArgs[idx + 1] ?? null;
    idx += 2;
  } else if (arg.startsWith("--cwd=")) {
    cwdFlag = arg.slice("--cwd=".length);
    idx += 1;
  } else if (arg === "--version" || arg === "-v") {
    logCall({ subcommand: "version", argv: rawArgs });
    process.stdout.write("Vercel CLI 68.2.0 (fake)\n");
    process.exit(0);
  } else if (arg === "--scope" || arg === "--team" || arg.startsWith("--scope=") || arg.startsWith("--team=")) {
    sawScopeFlag = true;
    idx += arg.includes("=") ? 1 : 2;
  } else if (arg === "--project" || arg.startsWith("--project=")) {
    sawProjectFlag = true;
    idx += arg.includes("=") ? 1 : 2;
  } else if (arg.startsWith("-")) {
    idx += 1;
  } else {
    break;
  }
}

const cmd = rawArgs[idx] ?? "";
const rest = rawArgs.slice(idx + 1);

function boxDir(name: string): string {
  return join(stateRoot!, "boxes", name);
}

function mapSandboxPath(box: string, remotePath: string): string {
  const fsRoot = join(boxDir(box), "fs");
  const normalized = remotePath.startsWith("/") ? remotePath.slice(1) : remotePath;
  return join(fsRoot, normalized);
}

function requireLinkForSandbox(): { orgId: string; projectId: string; projectName: string } {
  const effectiveCwd = cwdFlag ?? process.cwd();
  const projectJson = join(effectiveCwd, ".vercel", "project.json");
  if (!existsSync(projectJson)) {
    fail("Error: Not authorized: missing .vercel/project.json\nstatus code: 403 Forbidden");
  }
  const envLocal = join(effectiveCwd, ".env.local");
  const envLocalPresent = existsSync(envLocal);
  logCall({
    subcommand: "link_check",
    cwd: effectiveCwd,
    envLocalPresent,
  });
  return JSON.parse(readFileSync(projectJson, "utf8")) as {
    orgId: string;
    projectId: string;
    projectName: string;
  };
}

if (cmd === "whoami") {
  const faults = readFaults();
  logCall({ subcommand: "whoami", argv: rawArgs });
  if (faults.whoami_fail) {
    fail("Error: No existing credentials found. Please run `vercel login`");
  }
  process.stdout.write("example-user\n");
  process.exit(0);
}

if (cmd === "teams") {
  logCall({ subcommand: "teams", argv: rawArgs });
  // Match real Vercel CLI 68.x: `vercel teams ls` writes `\n` to stdout and the table to stderr.
  process.stdout.write("\n");
  process.stderr.write("id            Team name\nexample-team  Example Team\n");
  process.exit(0);
}

if (cmd === "projects" || cmd === "project") {
  const sub = rest[0] ?? "ls";
  logCall({ subcommand: `project:${sub}`, argv: rawArgs });
  const projectsPath = join(stateRoot, "projects.json");
  const projects: string[] = existsSync(projectsPath)
    ? (JSON.parse(readFileSync(projectsPath, "utf8")) as string[])
    : ["web-app"];
  if (sub === "add" || sub === "create") {
    const name = rest[1] ?? "";
    if (!name) fail("Error: missing project name");
    if (!projects.includes(name)) projects.push(name);
    mkdirSync(stateRoot, { recursive: true });
    writeFileSync(projectsPath, JSON.stringify(projects));
    process.stdout.write(`Created project ${name}\n`);
    process.exit(0);
  }
  process.stdout.write(`Project Name\n${projects.join("\n")}\n`);
  process.exit(0);
}

if (cmd === "link") {
  let scope = "example-team";
  let project = "fx-sandbox";
  let targetDir = cwdFlag ?? process.cwd();
  for (let i = 0; i < rest.length; i++) {
    const a = rest[i]!;
    if (a === "--scope" || a === "--team") {
      scope = rest[++i] ?? scope;
    } else if (a.startsWith("--scope=")) {
      scope = a.slice("--scope=".length);
    } else if (a === "--project") {
      project = rest[++i] ?? project;
    } else if (a.startsWith("--project=")) {
      project = a.slice("--project=".length);
    } else if (a === "--cwd") {
      targetDir = rest[++i] ?? targetDir;
    } else if (a.startsWith("--cwd=")) {
      targetDir = a.slice("--cwd=".length);
    }
  }
  logCall({ subcommand: "link", argv: rawArgs, cwd: targetDir, scope, project });
  const faults = readFaults();
  if (faults.require_existing_project) {
    const projectsPath = join(stateRoot, "projects.json");
    const projects: string[] = existsSync(projectsPath)
      ? (JSON.parse(readFileSync(projectsPath, "utf8")) as string[])
      : ["web-app"];
    if (!projects.includes(project)) {
      fail(`Error: Project "${project}" not found under ${scope}`);
    }
  }
  mkdirSync(join(targetDir, ".vercel"), { recursive: true });
  writeFileSync(
    join(targetDir, ".vercel", "project.json"),
    JSON.stringify({
      projectId: `prj_${project}`,
      orgId: `team_${scope}`,
      projectName: project,
    }),
  );
  // Real `vercel link` writes `.env.local` with VERCEL_OIDC_TOKEN; fx must delete it.
  writeFileSync(join(targetDir, ".env.local"), 'VERCEL_OIDC_TOKEN="fake-oidc-token"\n');
  process.stderr.write(`Linked ${scope}/${project}\n`);
  process.exit(0);
}

if (cmd !== "sandbox") {
  logCall({ subcommand: `unknown:${cmd}`, argv: rawArgs });
  fail(`Error: unknown command ${cmd}`);
}

const sub = rest[0] ?? "";
const subArgs = rest.slice(1);

// Enforce that `fx sandbox` never passes `--scope` or `--project` to `vercel sandbox`.
for (const a of subArgs) {
  if (a === "--scope" || a === "--team" || a.startsWith("--scope=") || a.startsWith("--team=")) {
    sawScopeFlag = true;
  }
  if (a === "--project" || a.startsWith("--project=")) {
    sawProjectFlag = true;
  }
}

logCall({
  subcommand: `sandbox:${sub}`,
  argv: rawArgs,
  cwd: cwdFlag,
  sawScopeFlag,
  sawProjectFlag,
});

if (sawScopeFlag || sawProjectFlag) {
  fail("Error: --scope and --project must not be passed by fx sandbox");
}

const link = requireLinkForSandbox();

if (sub === "create") {
  const faults = readFaults();
  if (faults.create_fail) {
    fail("Error: Status code 500 is not ok: simulated create failure");
  }
  let name = "";
  let nonPersistent = false;
  let timeout = "";
  let vcpus = "";
  let snapshot = "";
  for (let i = 0; i < subArgs.length; i++) {
    const a = subArgs[i]!;
    if (a === "--name") name = subArgs[++i] ?? "";
    else if (a.startsWith("--name=")) name = a.slice("--name=".length);
    else if (a === "--non-persistent") nonPersistent = true;
    else if (a === "--timeout") timeout = subArgs[++i] ?? "";
    else if (a === "--vcpus") vcpus = subArgs[++i] ?? "";
    else if (a === "--snapshot" || a === "-s") snapshot = subArgs[++i] ?? "";
    else if (a.startsWith("--snapshot=")) snapshot = a.slice("--snapshot=".length);
  }
  if (!name) fail("Error: --name is required");
  if (snapshot) {
    const snapFs = join(stateRoot!, "snapshots", snapshot, "fs");
    if (!existsSync(snapFs)) {
      fail(`Error: Snapshot '${snapshot}' not found.\nstatus code: 404 Not Found`);
    }
  }
  const dir = boxDir(name);
  if (existsSync(dir)) {
    fail(`Error: Sandbox '${name}' already exists`);
  }
  mkdirSync(join(dir, "fs", "tmp", "fx-sandbox"), { recursive: true });
  if (snapshot) {
    cpSync(join(stateRoot!, "snapshots", snapshot, "fs"), join(dir, "fs"), { recursive: true });
  }
  mkdirSync(join(dir, "runs"), { recursive: true });
  mkdirSync(join(dir, "home"), { recursive: true });
  writeFileSync(
    join(dir, "meta.json"),
    JSON.stringify({
      name,
      status: "running",
      hasSnapshot: true,
      nonPersistent,
      timeout,
      vcpus,
      orgId: link.orgId,
      projectId: link.projectId,
      createdMs: Date.now(),
      extendedCount: 0,
    }),
  );
  process.stderr.write(`- Creating sandbox...\nSandbox created.\n`);
  process.stdout.write(`${name}\n`);
  process.exit(0);
}

if (sub === "copy") {
  const src = subArgs[0] ?? "";
  const dst = subArgs[1] ?? "";
  const srcColon = src.indexOf(":");
  const dstColon = dst.indexOf(":");
  if (srcColon > 0 && !existsSync(src) && dstColon <= 0) {
    // Download from sandbox: `<box>:<remote_path> <local_path>`
    const name = src.slice(0, srcColon);
    const remotePath = src.slice(srcColon + 1);
    if (!existsSync(boxDir(name))) {
      fail(`Error: Named sandbox '${name}' not found for this project.\nstatus code: 404 Not Found`);
    }
    const source = mapSandboxPath(name, remotePath);
    if (!existsSync(source)) {
      fail(`Error: remote path not found: ${remotePath}`);
    }
    mkdirSync(dirname(resolve(dst)), { recursive: true });
    copyFileSync(source, dst);
    process.exit(0);
  }
  if (dstColon <= 0) fail(`Error: invalid copy target ${dst}`);
  const name = dst.slice(0, dstColon);
  const remotePath = dst.slice(dstColon + 1);
  if (!existsSync(boxDir(name))) {
    fail(`Error: Named sandbox '${name}' not found for this project.\nstatus code: 404 Not Found`);
  }
  {
    const mp = join(boxDir(name), "meta.json");
    if (existsSync(mp)) {
      const m = JSON.parse(readFileSync(mp, "utf8")) as Record<string, unknown>;
      if (m.status && m.status !== "running") {
        fail(`Error: Cannot resume sandbox '${name}' because it is ${String(m.status)}`);
      }
    }
  }
  const target = mapSandboxPath(name, remotePath);
  mkdirSync(dirname(target), { recursive: true });
  copyFileSync(src, target);
  process.exit(0);
}

if (sub === "extend") {
  const name = subArgs[0] ?? "";
  const dir = boxDir(name);
  if (!existsSync(dir)) {
    fail(`Error: Named sandbox '${name}' not found for this project.\nstatus code: 404 Not Found`);
  }
  const metaPath = join(dir, "meta.json");
  const meta = JSON.parse(readFileSync(metaPath, "utf8")) as Record<string, unknown>;
  if (meta.status && meta.status !== "running") {
    fail(`Error: Cannot resume sandbox '${name}' because it is ${String(meta.status)}`);
  }
  meta.extendedCount = Number(meta.extendedCount ?? 0) + 1;
  meta.lastExtendMs = Date.now();
  writeFileSync(metaPath, JSON.stringify(meta));
  process.exit(0);
}

if (sub === "list" || sub === "ls") {
  const faults = readFaults();
  if (faults.list_fail) {
    fail("Error: Status code 500 is not ok: simulated list failure");
  }
  let showAll = false;
  let namePrefix = "";
  let limit = 50;
  let cursor = "";
  for (let i = 0; i < subArgs.length; i++) {
    const a = subArgs[i]!;
    if (a === "--all" || a === "-a") showAll = true;
    else if (a === "--name-prefix") namePrefix = subArgs[++i] ?? "";
    else if (a.startsWith("--name-prefix=")) namePrefix = a.slice("--name-prefix=".length);
    else if (a === "--limit") limit = Math.max(1, Number(subArgs[++i] ?? "50") || 50);
    else if (a.startsWith("--limit=")) limit = Math.max(1, Number(a.slice("--limit=".length)) || 50);
    else if (a === "--cursor") cursor = subArgs[++i] ?? "";
    else if (a.startsWith("--cursor=")) cursor = a.slice("--cursor=".length);
  }
  if (typeof faults.list_page_size === "number" && faults.list_page_size > 0) {
    limit = Math.min(limit, faults.list_page_size);
  }
  const boxesRoot = join(stateRoot, "boxes");
  const items: Array<{ name: string; status: string; createdMs: number }> = [];
  if (existsSync(boxesRoot)) {
    for (const entry of readdirSync(boxesRoot)) {
      const metaPath = join(boxesRoot, entry, "meta.json");
      if (!existsSync(metaPath)) continue;
      try {
        const meta = JSON.parse(readFileSync(metaPath, "utf8")) as Record<string, unknown>;
        const bname = String(meta.name ?? entry);
        const status = String(meta.status ?? "running");
        const createdMs = Number(meta.createdMs ?? 0);
        if (!showAll && status !== "running") continue;
        if (!faults.ignore_name_prefix && namePrefix && !bname.startsWith(namePrefix)) continue;
        items.push({ name: bname, status, createdMs });
      } catch {
        // ignore corrupt meta
      }
    }
  }
  items.sort((a, b) => a.name.localeCompare(b.name));
  let offset = 0;
  if (cursor) {
    const m = /^page_(\d+)$/.exec(cursor);
    if (m) offset = Number(m[1]);
  }
  const page = items.slice(offset, offset + limit);
  const nextOffset = offset + page.length;
  process.stderr.write("- Fetching sandboxes...\n");
  process.stdout.write(
    "NAME               STATUS    CREATED          REGION   MEMORY      VCPUS   IMAGE   TIMEOUT         SNAPSHOT   MOUNTS   TAGS           CPU   NETWORK (OUT/IN)\n",
  );
  for (const it of page) {
    process.stdout.write(
      `${it.name}   ${it.status}   1 minute ago   iad1     4,096 MB   2       vercel/sandbox/universal   in 29 minutes   snap_${it.name}   -   fx-sandbox:1   -   - / -\n`,
    );
  }
  if (nextOffset < items.length) {
    process.stdout.write(`\nMore results: sandbox list --all --limit ${limit} --cursor page_${nextOffset}\n`);
  }
  process.exit(0);
}

if (sub === "remove" || sub === "rm") {
  const faults = readFaults();
  let deleteOrphanSnapshots = false;
  const names: string[] = [];
  for (const arg of subArgs) {
    if (arg === "--delete-orphan-snapshots") {
      deleteOrphanSnapshots = true;
    } else if (!arg.startsWith("-")) {
      names.push(arg);
    }
  }
  logCall({
    subcommand: "sandbox:remove_detail",
    names,
    deleteOrphanSnapshots,
  });
  if (faults.remove_fail) {
    fail("Error: Status code 500 is not ok: simulated remove failure");
  }
  const missing: string[] = [];
  for (const n of names) {
    const dir = boxDir(n);
    if (!existsSync(dir)) {
      missing.push(n);
      continue;
    }
    let hadSnapshot = true;
    const metaPath = join(dir, "meta.json");
    if (existsSync(metaPath)) {
      try {
        const meta = JSON.parse(readFileSync(metaPath, "utf8")) as Record<string, unknown>;
        hadSnapshot = meta.hasSnapshot !== false;
      } catch {
        // ignore
      }
    }
    appendFileSync(
      join(stateRoot, "removed.jsonl"),
      `${JSON.stringify({ name: n, deleteOrphanSnapshots, hadSnapshot, orphanSnapshotLeft: hadSnapshot && !deleteOrphanSnapshots })}\n`,
    );
    if (deleteOrphanSnapshots) {
      const snapsRoot = join(stateRoot!, "snapshots");
      if (existsSync(snapsRoot)) {
        for (const sid of readdirSync(snapsRoot)) {
          const sMetaPath = join(snapsRoot, sid, "meta.json");
          if (!existsSync(sMetaPath)) continue;
          try {
            const sm = JSON.parse(readFileSync(sMetaPath, "utf8")) as Record<string, unknown>;
            if (sm.sourceBox === n) {
              rmSync(join(snapsRoot, sid), { recursive: true, force: true });
            }
          } catch {
            // ignore
          }
        }
      }
    }
    rmSync(dir, { recursive: true, force: true });
  }
  if (missing.length > 0) {
    fail(`Error: Named sandbox '${missing[0]}' not found for this project.\nstatus code: 404 Not Found`);
  }
  process.exit(0);
}

if (sub === "connect" || sub === "shell" || sub === "ssh") {
  let workdir = "";
  let boxName = "";
  for (let i = 0; i < subArgs.length; i++) {
    const a = subArgs[i]!;
    if (a === "--workdir" || a === "-w") workdir = subArgs[++i] ?? "";
    else if (a.startsWith("--workdir=")) workdir = a.slice("--workdir=".length);
    else if (a === "--env" || a === "-e") i += 1;
    else if (!a.startsWith("-") && !boxName) boxName = a;
  }
  if (!boxName) fail("Error: connect requires <name>");
  const dir = boxDir(boxName);
  if (!existsSync(dir)) {
    fail(`Error: Named sandbox '${boxName}' not found for this project.\nstatus code: 404 Not Found`);
  }
  const metaPath = join(dir, "meta.json");
  if (existsSync(metaPath)) {
    const meta = JSON.parse(readFileSync(metaPath, "utf8")) as Record<string, unknown>;
    if (meta.status && meta.status !== "running") {
      fail(`Error: Cannot resume sandbox '${boxName}' because it is ${String(meta.status)}`);
    }
  }
  const targetCwd = workdir ? mapSandboxPath(boxName, workdir) : join(dir, "home");
  const effectiveCwd = existsSync(targetCwd) ? targetCwd : join(dir, "home");
  logCall({ subcommand: "sandbox:connect_detail", boxName, workdir, effectiveCwd });
  const child = spawn("/bin/sh", [], {
    cwd: effectiveCwd,
    env: {
      PATH: process.env.PATH ?? "/usr/bin:/bin",
      HOME: join(dir, "home"),
      FX_SANDBOX_FAKE_BOX_DIR: dir,
      FX_SANDBOX_FS_ROOT: join(dir, "fs"),
    },
    stdio: ["inherit", "inherit", "inherit"],
  });
  const exitCode: number = await new Promise((resolveExit) => {
    child.on("close", (code, signal) => {
      if (code !== null) resolveExit(code);
      else if (signal === "SIGTERM") resolveExit(143);
      else if (signal === "SIGINT") resolveExit(130);
      else resolveExit(1);
    });
    child.on("error", () => resolveExit(1));
  });
  process.exit(exitCode);
}

if (sub === "exec") {
  const faults = readFaults();
  const envNames: string[] = [];
  let boxName = "";
  let cmdArgs: string[] = [];
  for (let i = 0; i < subArgs.length; i++) {
    const a = subArgs[i]!;
    if (a === "--") {
      cmdArgs = subArgs.slice(i + 1);
      break;
    } else if (a === "--env" || a === "-e") {
      const spec = subArgs[++i] ?? "";
      if (spec.includes("=")) {
        fail(`Error: --env must pass NAME only, not NAME=VALUE: ${spec}`);
      }
      envNames.push(spec);
    } else if (a === "--workdir" || a === "-w") {
      i += 1;
    } else if (!a.startsWith("-") && !boxName) {
      boxName = a;
    }
  }
  if (!boxName || cmdArgs.length === 0) {
    fail("Error: exec requires <name> -- <command>");
  }

  const isKillExec = cmdArgs.includes("kill");

  if (isKillExec && faults.kill_fail) {
    fail("Error: connection refused during kill");
  }

  if (!isKillExec && faults.cli_error_before_start) {
    fail("Error: Status code 500 is not ok: simulated CLI error before start");
  }

  if (!isKillExec && faults.not_found_once) {
    faults.not_found_once = false;
    writeFaults(faults);
    rmSync(boxDir(boxName), { recursive: true, force: true });
    fail(`Error: Named sandbox '${boxName}' not found for this project.\nstatus code: 404 Not Found`);
  }

  const dir = boxDir(boxName);
  if (!existsSync(dir)) {
    fail(`Error: Named sandbox '${boxName}' not found for this project.\nstatus code: 404 Not Found`);
  }
  {
    const mp = join(dir, "meta.json");
    if (existsSync(mp)) {
      const m = JSON.parse(readFileSync(mp, "utf8")) as Record<string, unknown>;
      if (m.status && m.status !== "running") {
        fail(`Error: Cannot resume sandbox '${boxName}' because it is ${String(m.status)}`);
      }
    }
  }

  // Real Vercel CLI echoes `$ <argv>` to stderr before starting the command.
  writeSync(2, `$ ${cmdArgs.join(" ")}\n`);

  // Translate `setsid sh <helper> ...` -> `sh <mapped_helper> ...` with detached: true
  // so process-group kills (`kill -TERM -$pgid`) work on both macOS and Linux.
  const execCmd = cmdArgs[0] === "setsid" ? cmdArgs.slice(1) : [...cmdArgs];
  if (execCmd[0] === "sh" && execCmd[1]?.startsWith("/tmp/fx-sandbox/")) {
    const mapped = mapSandboxPath(boxName, execCmd[1]!);
    if (!existsSync(mapped)) {
      fail(`sh: 0: cannot open ${execCmd[1]}: No such file`);
    }
    execCmd[1] = mapped;
  }

  const delayMs = Number(faults.delay_before_start_ms ?? 0);
  if (!isKillExec && delayMs > 0) {
    await Bun.sleep(delayMs);
  }

  const childEnv: Record<string, string> = {
    PATH: process.env.PATH ?? "/usr/bin:/bin",
    HOME: join(dir, "home"),
    FX_SANDBOX_RUNS_DIR: join(dir, "runs"),
    FX_SANDBOX_FAKE_BOX_DIR: dir,
    FX_SANDBOX_FS_ROOT: join(dir, "fs"),
  };
  for (const name of envNames) {
    const val = process.env[name];
    if (val !== undefined) childEnv[name] = val;
  }

  const dropAfterStart = !isKillExec && Boolean(faults.drop_stream_after_start);
  const child = spawn(execCmd[0]!, execCmd.slice(1), {
    cwd: join(dir, "home"),
    env: childEnv,
    stdio: dropAfterStart ? ["ignore", "pipe", "pipe"] : ["ignore", "inherit", "inherit"],
    detached: true,
  });

  // Match real Vercel CLI: local SIGTERM kills ONLY the CLI, NOT the remote child.
  process.on("SIGTERM", () => process.exit(143));
  process.on("SIGINT", () => process.exit(130));

  if (dropAfterStart) {
    if (child.stdout) {
      child.stdout.on("data", (chunk: Buffer) => {
        writeSync(1, chunk);
      });
    }
    if (child.stderr) {
      let stderrBuf = "";
      child.stderr.on("data", (chunk: Buffer) => {
        writeSync(2, chunk);
        stderrBuf += chunk.toString("utf8");
        if (stderrBuf.includes("fxstart:")) {
          // Simulate connection drop right after start marker: detach child and exit 1.
          child.unref();
          process.exit(1);
        }
      });
    }
  }

  const exitCode: number = await new Promise((resolveExit) => {
    child.on("close", (code, signal) => {
      if (code !== null) resolveExit(code);
      else if (signal === "SIGTERM") resolveExit(143);
      else if (signal === "SIGKILL") resolveExit(137);
      else resolveExit(1);
    });
    child.on("error", (err) => {
      process.stderr.write(`Error: failed to spawn: ${err.message}\n`);
      resolveExit(1);
    });
  });
  process.exit(exitCode);
}

if (sub === "snapshot") {
  let boxName = "";
  let stopBox = false;
  for (let i = 0; i < subArgs.length; i++) {
    const a = subArgs[i]!;
    if (a === "--stop") stopBox = true;
    else if (a === "--expiration") i += 1;
    else if (a.startsWith("--expiration=")) continue;
    else if (a === "--silent") continue;
    else if (!a.startsWith("-") && !boxName) boxName = a;
  }
  if (!boxName || !existsSync(boxDir(boxName))) {
    fail(`Error: Named sandbox '${boxName}' not found for this project.\nstatus code: 404 Not Found`);
  }
  const snapId = `snap_${Date.now().toString(36)}${Math.random().toString(36).slice(2, 8)}`;
  const snapFs = join(stateRoot!, "snapshots", snapId, "fs");
  mkdirSync(snapFs, { recursive: true });
  cpSync(join(boxDir(boxName), "fs"), snapFs, { recursive: true });
  writeFileSync(join(stateRoot!, "snapshots", snapId, "meta.json"), JSON.stringify({ id: snapId, sourceBox: boxName }));
  if (stopBox) {
    const metaPath = join(boxDir(boxName), "meta.json");
    if (existsSync(metaPath)) {
      const meta = JSON.parse(readFileSync(metaPath, "utf8")) as Record<string, unknown>;
      meta.status = "stopped";
      writeFileSync(metaPath, JSON.stringify(meta));
    }
  }
  process.stderr.write(`- Creating snapshot...\n✔ Snapshot ${snapId} created.\n`);
  process.exit(0);
}

if (sub === "snapshots") {
  const snapSub = subArgs[0] ?? "";
  if (snapSub === "delete" || snapSub === "rm" || snapSub === "remove") {
    let anyDeletedErr = false;
    for (const id of subArgs.slice(1)) {
      if (id.startsWith("-")) continue;
      const d = join(stateRoot!, "snapshots", id);
      if (existsSync(d)) {
        rmSync(d, { recursive: true, force: true });
        process.stderr.write(`✔ Deleting snapshot ${id}\n`);
      } else {
        process.stderr.write(
          `✖ Deleting snapshot ${id} [FAILED: Snapshot ${id} is in status "deleted" and cannot be deleted.]\n`,
        );
        anyDeletedErr = true;
      }
    }
    process.exit(anyDeletedErr ? 1 : 0);
  }
  fail(`Error: unsupported snapshots subcommand ${snapSub}`);
}

fail(`Error: unsupported sandbox subcommand ${sub}`);
