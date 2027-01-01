// Deterministic CI end-to-end tests for the black-box network chaos sandbox
// (`tests/e2e/net-sandbox/`). Exercises both the sandbox engine (proxy, pipe,
// egress guard, control API, CLI, JSON loader) and the real `fx` binary across
// Wi-Fi, LTE, Starlink, proxy 407, open_race, mid-upload cutoffs, flapping,
// sleep/wake, idle pool poisoning, and a multi-link TLS commute scenario.
import { describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { connect as tcpConnect, createServer as createTcpServer, type Socket } from "node:net";
import { tmpdir } from "node:os";
import { basename, join } from "node:path";
import {
  ChaosProxy,
  ImpairedPipe,
  listProfiles,
  listScenarios,
  loadScenarioFile,
  makeSandboxCa,
  parseSandboxMode,
  resolveProfile,
  resolveScenario,
  runInteractive,
  runScenario,
  SeededRng,
  startControlServer,
  type SandboxMode,
  type Scenario,
} from "./net-sandbox";
import { tmuxAvailable } from "./tmux-helpers";

const CLI_PATH = join(import.meta.dir, "net-sandbox", "cli.ts");

function runCli(args: string[], timeoutMs = 20_000) {
  return Bun.spawnSync(["bun", CLI_PATH, ...args], {
    cwd: join(import.meta.dir, "..", ".."),
    stdout: "pipe",
    stderr: "pipe",
    timeout: timeoutMs,
  });
}

function formatFailures(checks: { name: string; pass: boolean; detail: string }[]): string {
  return checks
    .filter((c) => !c.pass)
    .map((c) => `${c.name}: ${c.detail}`)
    .join("; ");
}

describe("net-sandbox engine unit checks", () => {
  test("seeded PRNG is reproducible for the same seed and differs across seeds", () => {
    const a = new SeededRng(12345);
    const b = new SeededRng(12345);
    const c = new SeededRng(54321);
    const seqA = Array.from({ length: 8 }, () => a.next());
    const seqB = Array.from({ length: 8 }, () => b.next());
    const seqC = Array.from({ length: 8 }, () => c.next());
    expect(seqA).toEqual(seqB);
    expect(seqA).not.toEqual(seqC);
  });

  test("all built-in profiles and scenarios resolve cleanly", () => {
    const profiles = listProfiles();
    expect(profiles.length).toBeGreaterThanOrEqual(12);
    for (const p of profiles) {
      expect(resolveProfile(p.name).name).toBe(p.name);
    }
    expect(() => resolveProfile("does-not-exist")).toThrow();

    const scenarios = listScenarios();
    expect(scenarios.length).toBeGreaterThanOrEqual(10);
    for (const s of scenarios) {
      expect(resolveScenario(s.name).name).toBe(s.name);
      expect(resolveProfile(s.initialProfile)).toBeDefined();
    }
    expect(() => resolveScenario("does-not-exist")).toThrow();
  });

  test("makeSandboxCa emits SHA-256 named-curve CA and leaf certificates", () => {
    const dir = mkdtempSync(join(tmpdir(), "fx-sb-ca-"));
    try {
      const pki = makeSandboxCa(dir);
      expect(pki.caPath).toBe(join(dir, "ca.pem"));
      expect(pki.cert).toContain("BEGIN CERTIFICATE");
      expect(pki.key).toContain("BEGIN ");

      const inspect = (path: string) => {
        const res = Bun.spawnSync(["openssl", "x509", "-in", path, "-text", "-noout"], {
          stdout: "pipe",
          stderr: "pipe",
        });
        expect(res.exitCode, res.stderr.toString("utf8")).toBe(0);
        return res.stdout.toString("utf8");
      };

      const caText = inspect(pki.caPath);
      const leafPath = join(dir, "server.pem");
      const leafText = inspect(leafPath);

      for (const text of [caText, leafText]) {
        expect(text).toContain("Signature Algorithm: ecdsa-with-SHA256");
        expect(text).not.toContain("SHA1");
        expect(text).toContain("ASN1 OID: prime256v1");
        expect(text).not.toContain("Field Type: prime-field");
      }

      expect(caText.match(/X509v3 Basic Constraints:/g)?.length).toBe(1);
      expect(caText).toMatch(/X509v3 Basic Constraints:\s*critical\s+CA:TRUE/);
      expect(caText).toMatch(/X509v3 Key Usage:\s*critical\s+Certificate Sign, CRL Sign/);

      expect(leafText).toMatch(/X509v3 Basic Constraints:\s+CA:FALSE/);
      expect(leafText).toMatch(/X509v3 Key Usage:\s+Digital Signature/);
      expect(leafText).toMatch(/X509v3 Extended Key Usage:\s+TLS Web Server Authentication/);
      for (const san of ["DNS:ai-gateway.vercel.sh", "DNS:*.vercel.sh", "DNS:model.test", "IP Address:127.0.0.1"]) {
        expect(leafText).toContain(san);
      }

      const caCn = caText.match(/Subject:.*CN\s*=\s*([^\n,]+)/)?.[1]?.trim();
      const leafCn = leafText.match(/Subject:.*CN\s*=\s*([^\n,]+)/)?.[1]?.trim();
      expect(caCn).toBeTruthy();
      expect(leafCn).toBeTruthy();
      expect(leafCn).not.toBe(caCn);

      const verify = Bun.spawnSync(["openssl", "verify", "-CAfile", pki.caPath, leafPath], {
        stdout: "pipe",
        stderr: "pipe",
      });
      expect(verify.exitCode, verify.stderr.toString("utf8")).toBe(0);
      expect(verify.stdout.toString("utf8")).toContain("OK");
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("ImpairedPipe enforces one-way delay and blackhole forwarding stop", async () => {
    const received: Buffer[] = [];
    const server = createTcpServer((sock) => {
      sock.on("data", (d) => received.push(Buffer.from(d)));
    });
    await new Promise<void>((res) => server.listen(0, "127.0.0.1", () => res()));
    const addr = server.address();
    const port = typeof addr === "object" && addr ? addr.port : 0;
    const client = tcpConnect({ host: "127.0.0.1", port });
    await new Promise<void>((res) => client.once("connect", () => res()));

    try {
      const pipe = new ImpairedPipe(client, "down", {
        getProfile: () => ({ name: "t", rttMs: 120, jitterMs: 0, upKbps: 0, downKbps: 0 }),
        rng: new SeededRng(1),
        timeScale: 1,
      });
      const t0 = Date.now();
      pipe.push(Buffer.from("hello"));
      while (received.length === 0 && Date.now() - t0 < 1_000) await Bun.sleep(10);
      const elapsed = Date.now() - t0;
      expect(Buffer.concat(received).toString("utf8")).toBe("hello");
      expect(elapsed).toBeGreaterThanOrEqual(45);

      pipe.blackhole(0);
      pipe.push(Buffer.from("dropped"));
      await Bun.sleep(120);
      expect(Buffer.concat(received).toString("utf8")).toBe("hello");
      pipe.close();
    } finally {
      client.destroy();
      await new Promise<void>((res) => server.close(() => res()));
    }
  });

  test("ChaosProxy refuses unrouted CONNECT targets with 403 when allowLive is false", async () => {
    const proxy = new ChaosProxy({ initialProfile: "wifi-good", allowLive: false });
    await proxy.start();
    try {
      const sock = tcpConnect({ host: "127.0.0.1", port: proxy.port });
      const reply = await new Promise<string>((resolve) => {
        const chunks: Buffer[] = [];
        sock.once("connect", () => {
          sock.write("CONNECT example.invalid:443 HTTP/1.1\r\nHost: example.invalid:443\r\n\r\n");
        });
        sock.on("data", (c) => chunks.push(Buffer.from(c)));
        sock.once("close", () => resolve(Buffer.concat(chunks).toString("latin1")));
      });
      expect(reply).toContain("403 Forbidden");
      expect(proxy.snapshotStats().connectRejected).toBe(1);
    } finally {
      await proxy.stop();
    }
  });

  test("control server switches profiles, reports status/events, and drops active sockets", async () => {
    const echo = createTcpServer((sock) => sock.on("error", () => {}));
    await new Promise<void>((res) => echo.listen(0, "127.0.0.1", () => res()));
    const echoPort = (echo.address() as { port: number }).port;
    const proxy = new ChaosProxy({
      initialProfile: "wifi-good",
      reverseTarget: { host: "127.0.0.1", port: echoPort },
    });
    await proxy.start();
    const ctrl = startControlServer(proxy);
    let client: Socket | null = null;
    try {
      client = tcpConnect({ host: "127.0.0.1", port: proxy.port });
      client.on("error", () => {});
      await new Promise<void>((res) => client!.once("connect", () => res()));
      await Bun.sleep(40);

      const status1 = (await (await fetch(`${ctrl.url}/status`)).json()) as { profile: string; stats: { connectionsActive: number } };
      expect(status1.profile).toBe("wifi-good");
      expect(status1.stats.connectionsActive).toBe(1);

      const sw = (await (await fetch(`${ctrl.url}/switch`, {
        method: "POST",
        body: JSON.stringify({ profile: "starlink-obstructed", onExisting: "rst" }),
      })).json()) as { ok: boolean; profile: string };
      expect(sw).toEqual({ ok: true, profile: "starlink-obstructed", onExisting: "rst" } as unknown as { ok: boolean; profile: string });

      await Bun.sleep(40);
      const status2 = (await (await fetch(`${ctrl.url}/status`)).json()) as { profile: string; stats: { connectionsActive: number; rstSent: number } };
      expect(status2.profile).toBe("starlink-obstructed");
      expect(status2.stats.connectionsActive).toBe(0);
      expect(status2.stats.rstSent).toBe(1);

      const bad = await fetch(`${ctrl.url}/switch`, {
        method: "POST",
        body: JSON.stringify({ profile: "nope" }),
      });
      expect(bad.status).toBe(400);

      // Cross-origin, null-Origin, Fetch Metadata, and mismatched Host requests are rejected.
      const crossOrigin = await fetch(`${ctrl.url}/blackhole`, {
        method: "POST",
        headers: { Origin: "https://attacker.example" },
      });
      expect(crossOrigin.status).toBe(403);
      const nullOrigin = await fetch(`${ctrl.url}/blackhole`, {
        method: "POST",
        headers: { Origin: "null" },
      });
      expect(nullOrigin.status).toBe(403);
      const crossSite = await fetch(`${ctrl.url}/drop`, {
        method: "POST",
        headers: { "Sec-Fetch-Site": "cross-site" },
      });
      expect(crossSite.status).toBe(403);
      const noCors = await fetch(`${ctrl.url}/drop`, {
        method: "POST",
        headers: { "Sec-Fetch-Mode": "no-cors" },
      });
      expect(noCors.status).toBe(403);
      const badHost = await fetch(`${ctrl.url}/status`, {
        headers: { Host: "evil.example" },
      });
      expect(badHost.status).toBe(403);

      // Malformed non-empty POST bodies fail with 400 instead of triggering actions.
      const badJson = await fetch(`${ctrl.url}/blackhole`, {
        method: "POST",
        body: "not-json=1",
      });
      expect(badJson.status).toBe(400);
      expect(proxy.snapshotStats().blackholes).toBe(0);

      // Same-origin header and empty-body POST (curl-style) still succeed.
      const sameOrigin = await fetch(`${ctrl.url}/status`, {
        headers: { Origin: ctrl.url, "Sec-Fetch-Site": "same-origin" },
      });
      expect(sameOrigin.status).toBe(200);
      const emptyDrop = await fetch(`${ctrl.url}/drop`, { method: "POST" });
      expect(emptyDrop.status).toBe(200);

      const evs = (await (await fetch(`${ctrl.url}/events?since=0`)).json()) as { events: { type: string }[] };
      expect(evs.events.some((e) => e.type === "profile_switch")).toBe(true);
    } finally {
      client?.destroy();
      ctrl.stop();
      await proxy.stop();
      await new Promise<void>((res) => echo.close(() => res()));
    }
  });

  test("CLI --list succeeds and --mode live without --confirm-live refuses to run", async () => {
    const listed = runCli(["--list", "--json"]);
    expect(listed.exitCode).toBe(0);
    const parsed = JSON.parse(listed.stdout.toString("utf8")) as { profiles: unknown[]; scenarios: unknown[] };
    expect(parsed.profiles.length).toBeGreaterThanOrEqual(12);
    expect(parsed.scenarios.length).toBeGreaterThanOrEqual(10);

    const refused = runCli(["--scenario", "live-smoke-handoff", "--mode", "live"]);
    expect(refused.exitCode).toBe(2);
    expect(refused.stderr.toString("utf8")).toContain("--confirm-live");

    await expect(runScenario(resolveScenario("live-smoke-handoff"), { mode: "live" })).rejects.toThrow("confirmLive");
    await expect(runInteractive({ mode: "live" })).rejects.toThrow("--confirm-live");

    // Unknown modes are rejected everywhere instead of falling through to live credentials.
    expect(() => parseSandboxMode("LIVE")).toThrow("Invalid mode");
    expect(() => parseSandboxMode("prod")).toThrow("Invalid mode");
    expect(() => parseSandboxMode(null)).toThrow("Invalid mode");
    const bogusScenario = { ...resolveScenario("wifi-baseline"), defaultMode: "prod" as unknown as SandboxMode };
    await expect(runScenario(bogusScenario, {})).rejects.toThrow("Invalid mode");
    await expect(runScenario(resolveScenario("wifi-baseline"), { mode: "prod" as unknown as SandboxMode })).rejects.toThrow(
      "Invalid mode",
    );
    await expect(runInteractive({ mode: "prod" as unknown as SandboxMode })).rejects.toThrow("Invalid mode");

    const dir = mkdtempSync(join(tmpdir(), "fx-sb-badmode-"));
    try {
      const badPath = join(dir, "bad-mode.json");
      writeFileSync(badPath, JSON.stringify(bogusScenario));
      expect(() => loadScenarioFile(badPath)).toThrow("Invalid defaultMode");
      const badCli = runCli(["--scenario-file", badPath]);
      expect(badCli.exitCode).toBe(2);
      expect(badCli.stderr.toString("utf8")).toContain("Invalid defaultMode");
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("a scenario whose workspace file is outside the workspace is refused before anything is written", async () => {
    // The workspace is `<home>/_sb/ws`, and every test home is a folder in /tmp.
    const dir = mkdtempSync("/tmp/fx-sb-paths-");
    const outside = join(dir, "outside.txt");
    const climb = `../../../${basename(dir)}`;
    writeFileSync(outside, "original");
    try {
      for (const rel of [`${climb}/outside.txt`, `sub/../${climb}/outside.txt`, outside, "../ws-sibling.txt", "..", ".", ""]) {
        const scenario = resolveScenario("wifi-baseline");
        scenario.client.workspaceFiles = { "note.txt": "ok", [rel]: "overwritten" };
        await expect(runScenario(scenario), JSON.stringify(rel)).rejects.toThrow("outside the workspace");
        expect(readFileSync(outside, "utf8"), JSON.stringify(rel)).toBe("original");
      }

      const file = join(dir, "scenario.json");
      writeFileSync(
        file,
        JSON.stringify({ ...resolveScenario("wifi-baseline"), client: { kind: "ask", workspaceFiles: { [`${climb}/outside.txt`]: "overwritten" } } }),
      );
      const refused = runCli(["--scenario-file", file]);
      expect(refused.exitCode).toBe(2);
      expect(refused.stderr.toString("utf8")).toContain("outside the workspace");
      expect(readFileSync(outside, "utf8")).toBe("original");
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  }, 60_000);
});

describe("net-sandbox end-to-end scenarios against fx", () => {
  test("wifi-baseline over real TLS 1.3 + CONNECT succeeds on attempt 1", async () => {
    const r = await runScenario(resolveScenario("wifi-baseline"));
    expect(r.pass, formatFailures(r.checks)).toBe(true);
  }, 30_000);

  test("stalled-tls-open-race: stalled CONNECT #1 loses to attempt #2 over real TLS 1.3", async () => {
    const r = await runScenario(resolveScenario("stalled-tls-open-race"));
    expect(r.pass, formatFailures(r.checks)).toBe(true);
  }, 30_000);

  test("proxy-auth-407-fast-abort: 407 on attempt #2 stops open_race without launching attempt #3", async () => {
    const r = await runScenario(resolveScenario("proxy-auth-407-fast-abort"));
    expect(r.pass, formatFailures(r.checks)).toBe(true);
  }, 25_000);

  test("wifi-to-lte-handoff: RST mid-stream during handoff recovers on LTE", async () => {
    const r = await runScenario(resolveScenario("wifi-to-lte-handoff"));
    expect(r.pass, formatFailures(r.checks)).toBe(true);
  }, 30_000);

  test("starlink-obstruction: blackhole and mid-stream drop recover on clear link", async () => {
    const r = await runScenario(resolveScenario("starlink-obstruction"));
    expect(r.pass, formatFailures(r.checks)).toBe(true);
  }, 35_000);

  test("mid-upload-cutoff: 200 KB prompt survives two hard mid-upload RSTs on weak LTE", async () => {
    const r = await runScenario(resolveScenario("mid-upload-cutoff"));
    expect(r.pass, formatFailures(r.checks)).toBe(true);
  }, 45_000);

  test("extreme-flapping: offline -> 503 -> RST -> offline -> Wi-Fi storm recovers cleanly", async () => {
    const r = await runScenario(resolveScenario("extreme-flapping"));
    expect(r.pass, formatFailures(r.checks)).toBe(true);
  }, 45_000);

  test("sleep-wake-recovery: SIGSTOP during Retry-After counts against .boot clock", async () => {
    const r = await runScenario(resolveScenario("sleep-wake-recovery"));
    expect(r.pass, formatFailures(r.checks)).toBe(true);
  }, 30_000);

  test("mobile-commute-handoff: full TLS 1.3 Wi-Fi -> offline/sleep -> stalled open -> LTE -> Starlink -> tool call", async () => {
    const r = await runScenario(resolveScenario("mobile-commute-handoff"));
    expect(r.pass, formatFailures(r.checks)).toBe(true);
  }, 50_000);

  test.skipIf(!tmuxAvailable())(
    "drain-and-pool-poison: idle keep-alive garbage between TUI turns is evicted and Turn 2 passes",
    async () => {
      const r = await runScenario(resolveScenario("drain-and-pool-poison"));
      expect(r.pass, formatFailures(r.checks)).toBe(true);
    },
    40_000,
  );

  test("custom JSON --scenario-file runs via CLI and writes report.json + events.jsonl + fx-trace.log", () => {
    const dir = mkdtempSync(join(tmpdir(), "fx-sb-json-"));
    const outDir = join(dir, "out");
    mkdirSync(outDir, { recursive: true });
    try {
      const custom: Scenario = {
        name: "custom-json-smoke",
        description: "Verify custom JSON scenario file loading and artifact output.",
        tags: ["custom"],
        defaultMode: "fake-http",
        initialProfile: "lte-good",
        seed: 7,
        client: { kind: "ask", prompt: "say CUSTOM_JSON_OK", timeoutMs: 20_000 },
        upstream: { replyText: "CUSTOM_JSON_OK" },
        faults: [
          { id: "drop-first", match: { connIndex: 1, direction: "down", afterBytes: 24 }, action: "rst" },
        ],
        expect: { exitCode: 0, stdoutContains: ["CUSTOM_JSON_OK"], minConnections: 2, minRstSent: 1 },
      };
      const file = join(dir, "scenario.json");
      writeFileSync(file, JSON.stringify(custom, null, 2));
      expect(loadScenarioFile(file).name).toBe("custom-json-smoke");

      const res = runCli(["--scenario-file", file, "--out", outDir, "--json"], 25_000);
      expect(res.exitCode, res.stderr.toString("utf8")).toBe(0);
      const report = JSON.parse(res.stdout.toString("utf8")) as { pass: boolean; stats: { rstSent: number } };
      expect(report.pass).toBe(true);
      expect(report.stats.rstSent).toBeGreaterThanOrEqual(1);
      expect(existsSync(join(outDir, "report.json"))).toBe(true);
      expect(existsSync(join(outDir, "events.jsonl"))).toBe(true);
      expect(existsSync(join(outDir, "fx-trace.log"))).toBe(true);
      const lines = readFileSync(join(outDir, "events.jsonl"), "utf8").trim().split("\n");
      expect(lines.length).toBeGreaterThanOrEqual(4);
      for (const line of lines) expect(() => JSON.parse(line)).not.toThrow();
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  }, 35_000);
});
