// Spec-to-code driver for tests/tla/cli_hangup/CliHangupEffects.tla
// (effects-design-a.cfg).
//
// Runs TLC to dump the state graph of effects-design-a.cfg, then runs real
// `fx mod` verbs that change mods, on a terminal that is gone before the
// command or open for it, with stdout and stderr each on that terminal, a
// file, or a closed descriptor. Each run's effects are the mods whose version
// or on/off state changed in `fx mod list --json`, and its exit code is the
// process's. The observed key is the graph key with startTerm = term, since
// the driver never hangs up during a run.
//
// A final state whose terminal starts open and hangs up during the run has
// no black-box trigger, so it is left out of the coverage check. Every other
// final state must be observed or listed in UNREACHED_STATES.
import { describe, expect, test } from "bun:test";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { parseValue } from "../graph.mjs";
import { binary, testEnvironment } from "../lib/context";
import { TLA_ROOT, outDir, runTlc } from "../lib/tlc";

type Start = "open" | "gone";
type Stream = "term" | "file" | "closed";
type Kind = "confirm" | "plain";
type Verb = "add" | "update" | "rm" | "off" | "on";
type Case = { start: Start; out: Stream; err: Stream; verb: Verb; kinds: Kind[] };
type Observation = { label: string; key: string };

const STARTS: Start[] = ["open", "gone"];
const STREAMS: Stream[] = ["term", "file", "closed"];
const KINDS: Kind[] = ["confirm", "plain"];
const CONCURRENCY = 8;
const MODEL_METADATA = { "glm-model": { context_window: 262144, max_output_tokens: 8192, supports_tool_use: true } };

// Final states that no black-box run reaches. Empty: every final state whose
// terminal starts open has a run that reaches it.
const UNREACHED_STATES: Record<string, string> = {};

// A run's terminal is `gone` before fx starts, or `open` and read by the
// driver. Stdin is /dev/null in both. stdout and stderr each get the terminal,
// a file, or a closed descriptor.
const PTY_RUN = [
  "import fcntl, json, os, pty, select, struct, subprocess, sys, termios, time",
  "start, out, err, out_path, err_path, cwd, fx_bin, *argv = sys.argv[1:]",
  "master, slave = pty.openpty()",
  "fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 24, 80, 0, 0))",
  "if start == 'gone':",
  "    os.close(master)",
  "    master = None",
  "def child():",
  "    os.setsid()",
  "    null = os.open('/dev/null', os.O_RDONLY)",
  "    os.dup2(null, 0)",
  "    if null != 0: os.close(null)",
  "    for fd, kind, path in ((1, out, out_path), (2, err, err_path)):",
  "        if kind == 'closed':",
  "            os.close(fd)",
  "        elif kind == 'term':",
  "            os.dup2(slave, fd)",
  "        else:",
  "            src = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)",
  "            os.dup2(src, fd)",
  "            os.close(src)",
  "proc = subprocess.Popen([fx_bin] + argv, cwd=cwd, preexec_fn=child, close_fds=True)",
  "os.close(slave)",
  "if master is not None:",
  "    deadline = time.monotonic() + 60",
  "    while proc.poll() is None and time.monotonic() < deadline:",
  "        ready, _, _ = select.select([master], [], [], 0.05)",
  "        if ready:",
  "            try:",
  "                if not os.read(master, 65536): break",
  "            except OSError:",
  "                break",
  "    os.close(master)",
  "try:",
  "    rc = proc.wait(timeout=60)",
  "except subprocess.TimeoutExpired:",
  "    proc.kill()",
  "    rc = proc.wait()",
  "print(json.dumps({'status': rc}))",
].join("\n");

const stateKey = (s: Record<string, any>): string =>
  `${s.startTerm}|${s.term}|${s.out}|${s.err}|${s.n}|${(s.kinds as string[]).slice(0, s.n).join(",")}|${s.effects}|${s.exitCode}`;

async function finalKeys(): Promise<Set<string>> {
  const dir = outDir("mod-effects-graph");
  const run = await runTlc(
    dir,
    "CliHangupEffects",
    "effects-design-a.cfg",
    ["CliHangupEffects.tla", "effects-design-a.cfg"],
    join(TLA_ROOT, "cli_hangup"),
    ["-dump", "dot,actionlabels", "graph"],
  );
  if (run.exitCode !== 0) throw new Error(`TLC failed on CliHangupEffects effects-design-a.cfg (exit ${run.exitCode}):\n${run.output}`);
  const dot = readFileSync(join(dir, "graph.dot"), "utf8");
  const unescape = (label: string) => label.replace(/\\(.)/g, (_, ch) => (ch === "n" ? "\n" : ch));
  const keys = new Set<string>();
  for (const line of dot.split("\n")) {
    const m = /^(-?\d+) \[label="((?:[^"\\]|\\.)*)"(.*)$/.exec(line);
    if (!m) continue;
    const state: Record<string, any> = {};
    for (const entry of unescape(m[2]!).split(/\n(?=\/\\ )/)) {
      const kv = /^\/\\ (\w+) = ([\s\S]*)$/.exec(entry.trim());
      if (kv) state[kv[1]!] = parseValue(kv[2]!.trim());
    }
    if (state.pc === "done") keys.add(stateKey(state));
  }
  expect(keys.size).toBeGreaterThan(0);
  return keys;
}

function cases(): Case[] {
  const list: Case[] = [];
  for (const start of STARTS)
    for (const out of STREAMS)
      for (const err of STREAMS) {
        const at = { start, out, err };
        list.push({ ...at, verb: "add", kinds: ["confirm"] });
        for (const verb of ["rm", "off", "on"] as const) list.push({ ...at, verb, kinds: ["plain"] });
        for (const kind of KINDS) list.push({ ...at, verb: "update", kinds: [kind] });
        for (const first of KINDS) for (const second of KINDS) list.push({ ...at, verb: "update", kinds: [first, second] });
      }
  return list;
}

const caseLabel = (c: Case) => `${c.verb} kinds=${c.kinds.join(",")} start=${c.start} out=${c.out} err=${c.err}`;

function writeManifest(folder: string, name: string, kind: Kind, version: string, signIn: "v1" | "v2") {
  const manifest =
    kind === "confirm"
      ? {
          name,
          version,
          description: name,
          providers: {
            [name]: {
              protocol: "openai-chat-completions",
              base_url: "http://127.0.0.1:1/v1",
              auth: { type: "command", command: [`bin/auth-${signIn}`] },
              model_metadata: MODEL_METADATA,
            },
          },
        }
      : { name, version, description: name };
  writeFileSync(join(folder, "mod.json"), JSON.stringify(manifest));
}

function makeFolder(root: string, name: string): string {
  const folder = join(root, "sources", name);
  mkdirSync(join(folder, "bin"), { recursive: true });
  for (const signIn of ["v1", "v2"]) {
    const path = join(folder, "bin", `auth-${signIn}`);
    writeFileSync(path, `#!/bin/sh\necho tok-${signIn}\n`);
    chmodSync(path, 0o755);
  }
  return realpathSync(folder);
}

async function fx(home: string, cwd: string, args: string[]) {
  const proc = Bun.spawn([binary, ...args], { cwd, env: testEnvironment({ HOME: home }), stdin: "ignore", stdout: "pipe", stderr: "pipe" });
  const [stdout, stderr, code] = await Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text(), proc.exited]);
  return { code, stdout, stderr };
}

type ModState = { version: string | null; on: boolean | null };

async function snapshot(home: string, cwd: string): Promise<Map<string, ModState>> {
  const result = await fx(home, cwd, ["mod", "list", "--json"]);
  if (result.code !== 0) throw new Error(`fx mod list --json exited ${result.code}: ${result.stderr}`);
  const state = new Map<string, ModState>();
  for (const mod of JSON.parse(result.stdout).mods as Array<{ name: string; version: string | null; on: boolean | null }>) {
    state.set(mod.name, { version: mod.version, on: mod.on });
  }
  return state;
}

function changedMods(before: Map<string, ModState>, after: Map<string, ModState>): number {
  const names = new Set([...before.keys(), ...after.keys()]);
  let changed = 0;
  for (const name of names) {
    if (JSON.stringify(before.get(name) ?? null) !== JSON.stringify(after.get(name) ?? null)) changed += 1;
  }
  return changed;
}

async function runPty(c: Case, root: string, home: string, cwd: string, argv: string[]): Promise<number> {
  const proc = Bun.spawn(
    ["python3", "-c", PTY_RUN, c.start, c.out, c.err, join(root, "stdout.txt"), join(root, "stderr.txt"), cwd, binary, ...argv],
    { cwd, env: testEnvironment({ HOME: home }), stdin: "ignore", stdout: "pipe", stderr: "pipe" },
  );
  const [stdout, stderr, code] = await Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text(), proc.exited]);
  if (code !== 0) throw new Error(`pty driver exited ${code}: ${stderr}`);
  return JSON.parse(stdout.trim().split("\n").pop()!).status;
}

async function runCase(c: Case): Promise<Observation> {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tla-mod-effects-")));
  try {
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
    mkdirSync(workspace);
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ experimental: { mods: true } }), { mode: 0o600 });

    const names = c.kinds.map((_, i) => (i === 0 ? "alpha" : "beta"));
    const folders = names.map((name) => makeFolder(root, name));
    names.forEach((name, i) => writeManifest(folders[i]!, name, c.kinds[i]!, "1.0.0", "v1"));

    if (c.verb !== "add") {
      for (const folder of folders) {
        const added = await fx(home, workspace, ["mod", "add", "--yes", folder]);
        expect(added.code, added.stderr).toBe(0);
      }
    }
    if (c.verb === "update") {
      names.forEach((name, i) => {
        if (c.kinds[i] === "confirm") writeManifest(folders[i]!, name, "confirm", "2.0.0", "v2");
        else writeManifest(folders[i]!, name, "plain", "1.1.0", "v1");
      });
    }
    if (c.verb === "on") {
      const off = await fx(home, workspace, ["mod", "off", "alpha"]);
      expect(off.code, off.stderr).toBe(0);
    }

    const argv = {
      add: ["mod", "add", "--yes", folders[0]!],
      update: names.length === 1 ? ["mod", "update", "alpha", "--yes"] : ["mod", "update", "--yes"],
      rm: ["mod", "rm", "alpha"],
      off: ["mod", "off", "alpha"],
      on: ["mod", "on", "alpha"],
    }[c.verb];
    const before = await snapshot(home, workspace);
    const status = await runPty(c, root, home, workspace, argv);
    const after = await snapshot(home, workspace);
    const effects = changedMods(before, after);
    const key = `${c.start}|${c.start}|${c.out}|${c.err}|${c.kinds.length}|${c.kinds.join(",")}|${effects}|${status}`;
    return { label: caseLabel(c), key };
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
}

async function mapPool<T, R>(items: T[], limit: number, fn: (item: T) => Promise<R>): Promise<R[]> {
  const results: R[] = new Array(items.length);
  let next = 0;
  await Promise.all(
    Array.from({ length: Math.min(limit, items.length) }, async () => {
      while (next < items.length) {
        const index = next++;
        results[index] = await fn(items[index]!);
      }
    }),
  );
  return results;
}

describe("CliHangupEffects spec-to-code driver", () => {
  test("mod verbs change mods only while the terminal they write to is up, along effects-design-a.cfg", async () => {
    const started = performance.now();
    const graph = await finalKeys();
    const runs = cases();
    const observations = await mapPool(runs, CONCURRENCY, runCase);
    const observed = new Set(observations.map((o) => o.key));

    const unexpected = observations.filter((o) => !graph.has(o.key)).map((o) => `${o.key}  (${o.label})`);

    const sameStart = [...graph].filter((key) => {
      const [start, term] = key.split("|");
      return start === term;
    });
    const unobserved = sameStart.filter((key) => !observed.has(key) && !(key in UNREACHED_STATES));
    const stale = Object.keys(UNREACHED_STATES).filter((key) => !sameStart.includes(key) || observed.has(key));

    expect({ unexpected, unobserved, stale }).toEqual({ unexpected: [], unobserved: [], stale: [] });

    console.log(
      `mod_effects: ${runs.length} runs, ${observed.size} observed keys, ${sameStart.length} same-start final states, ${Math.round(performance.now() - started)} ms`,
    );
  }, 600_000);
});
