import { afterEach, expect, test } from 'bun:test';
import { createHash } from 'node:crypto';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { delimiter, join } from 'node:path';
import { FX_BIN, fxChildEnv, plainEnv } from '../evals/eval-helpers';
import { runUntilTerminalHangsUp } from './fixtures/pty-hangup';
import { bunSpawnFx } from "./fx-spawn";

const cleanup: (() => void)[] = [];
afterEach(() => { for (const close of cleanup.splice(0).reverse()) close(); });
const access = 'xoxb-test-private-access';
const refresh = 'xoxe-test-private-refresh';
function fixture() {
  const home = mkdtempSync(join(tmpdir(), 'fx-slack-'));
  cleanup.push(() => rmSync(home, { recursive: true, force: true }));
  let exchange: Record<string, any> = { ok: true, app_id: 'AFX', team: { id: 'TVERCEL' }, bot_user_id: 'WBOT', token_type: 'bot', scope: 'app_mentions:read', authed_user: { id: 'UINSTALLER', access_token: 'user-token-must-not-save' }, access_token: access, refresh_token: refresh, expires_in: 43200 };
  let identity: Record<string, any> = { ok: true, team_id: 'TVERCEL', user_id: 'WBOT', bot_id: 'BBOT' };
  let challenge = '';
  const calls: { path: string; body: URLSearchParams }[] = [];
  const server = Bun.serve({ hostname: '127.0.0.1', port: 0, async fetch(request) {
    const path = new URL(request.url).pathname;
    if (path === '/api/slack/install/config') return Response.json({ client_id: '123.456', app_id: 'AFX', team_id: 'TVERCEL', scope: 'app_mentions:read', redirect_uri: 'https://fx.sh/api/slack/oauth/callback' });
    if (path === '/api/slack/install/complete') {
      expect(request.method).toBe('GET');
      expect(await request.text()).toBe('');
      expect(new URL(request.url).search).toBe('?result=success');
      expect(JSON.parse(readFileSync(file, 'utf8')).access_token).toBe(access);
      return new Response('Slack installation complete');
    }
    const body = new URLSearchParams(await request.text());
    calls.push({ path, body });
    if (path === '/api/oauth.v2.access') {
      expect(body.get('client_secret')).toBeNull();
      if (body.get('grant_type') === 'refresh_token') {
        expect(body.get('code_verifier')).toBeNull();
      } else {
        expect(body.get('code')).toBe('test-authorization-code');
        expect(body.get('redirect_uri')).toBe('https://fx.sh/api/slack/oauth/callback');
        expect(createHash('sha256').update(body.get('code_verifier')!).digest('base64url')).toBe(challenge);
      }
      return Response.json(exchange);
    }
    if (path === '/api/auth.test') {
      expect(request.headers.get('authorization')).toBe(`Bearer ${exchange.access_token}`);
      return Response.json(identity);
    }
    return new Response('Not found', { status: 404 });
  } });
  cleanup.push(() => server.stop(true));
  const origin = `http://127.0.0.1:${server.port}`;
  const env = fxChildEnv({ HOME: home, FX_NO_OPEN_BROWSER: '1', FX_TEST_SLACK_ORIGIN: origin, FX_DISABLE_KEYCHAIN: '1', FX_AUTO_UPGRADE: '0', FX_TEST_SKIP_ONBOARDING: '1', FX_SOUND: '0' });
  const file = join(home, '.fx/slack/installation.json');
  function spawn(action: string) {
    const proc = bunSpawnFx(['slack', action, '--json'], { env, stdin: 'ignore', stdout: 'pipe', stderr: 'pipe' });
    cleanup.push(() => { try { proc.kill(); } catch {} });
    let stderr = '';
    const reading = (async () => { for await (const chunk of proc.stderr) stderr += new TextDecoder().decode(chunk); })();
    const stdout = new Response(proc.stdout).text();
    return { proc, get stderr() { return stderr; }, async result() { const code = await proc.exited; await reading; return { code, stdout: await stdout, stderr }; } };
  }
  async function start() {
    const run = spawn('install');
    let url: URL | undefined;
    const until = Date.now() + 10_000;
    while (Date.now() < until) {
      const match = run.stderr.match(/Open on this computer: (\S+)/);
      if (match) { url = new URL(match[1]); break; }
      if (run.proc.exitCode !== null) throw new Error(`fx exited: ${run.stderr}`);
      await Bun.sleep(10);
    }
    if (!url) throw new Error(`No authorization URL: ${run.stderr}`);
    challenge = url.searchParams.get('challenge')!;
    const target = `http://127.0.0.1:${url.searchParams.get('port')}/slack/oauth/callback`;
    const state = url.searchParams.get('state')!;
    const post = (body: string, requestOrigin = origin) => fetch(target, { method: 'POST', redirect: 'manual', headers: { origin: requestOrigin, 'content-type': 'application/x-www-form-urlencoded' }, body });
    return { run, state, post, target };
  }
  async function install() {
    const started = await start();
    const response = await started.post(new URLSearchParams({ state: started.state, code: 'test-authorization-code' }).toString());
    return { response, result: await started.run.result(), ...started };
  }
  return { origin, home, file, calls, spawn, start, install, get exchange() { return exchange; }, set exchange(value) { exchange = value; }, get identity() { return identity; }, set identity(value) { identity = value; } };
}

test('installs through a real loopback POST, validates PKCE, and saves only bot credentials privately', async () => {
  const f = fixture();
  const { result, response } = await f.install();
  expect(result.code).toBe(0);
  expect(response.status).toBe(303);
  expect(response.headers.get('location')).toBe(`${f.origin}/api/slack/install/complete?result=success`);
  expect(response.headers.get('cache-control')).toBe('no-store');
  expect(response.headers.get('referrer-policy')).toBe('no-referrer');
  for (let attempt = 0; attempt < 2; attempt++) {
    const page = await fetch(response.headers.get('location')!);
    expect(page.status).toBe(200);
    expect(await page.text()).toBe('Slack installation complete');
  }
  expect(result.stderr).not.toContain('error');
  expect(JSON.parse(result.stdout)).toMatchObject({ installed: true, team_id: 'TVERCEL', bot_user_id: 'WBOT' });
  expect(result.stdout + result.stderr + JSON.stringify([...response.headers]) + await response.text()).not.toMatch(/xoxb-test|xoxe-test|test-authorization-code/);
  expect(statSync(f.file).mode & 0o777).toBe(0o600);
  expect(statSync(join(f.home, '.fx/slack')).mode & 0o777).toBe(0o700);
  const stored = readFileSync(f.file, 'utf8');
  expect(stored).toContain(access);
  expect(stored).not.toMatch(/user-token-must-not-save|code_verifier|test-authorization-code/);
  const status = await f.spawn('status').result();
  expect(status.code).toBe(0);
  expect(status.stdout).not.toContain(access);
  expect(f.calls).toHaveLength(2);
  expect(existsSync(join(f.home, '.fx/mcp'))).toBe(false);
}, 20000);

test('wrong origin and mismatched state cannot consume the waiting CLI transaction', async () => {
  const f = fixture(), started = await f.start();
  const body = new URLSearchParams({ state: started.state, code: 'test-authorization-code' }).toString();
  expect((await started.post(body, 'https://evil.example')).status).toBe(404);
  expect((await started.post('state=wrong&code=test-authorization-code')).status).toBe(404);
  expect(f.calls).toHaveLength(0);
  expect((await started.post(body)).status).toBe(303);
  expect((await started.run.result()).code).toBe(0);
  await expect(started.post(body)).rejects.toThrow();
  expect(f.calls.filter((r) => r.path.endsWith('oauth.v2.access'))).toHaveLength(1);
}, 20000);

test('denied consent and duplicate callback fields never exchange or save tokens', async () => {
  for (const duplicate of [false, true]) {
    const f = fixture(), started = await f.start();
    const body = duplicate ? `state=${started.state}&state=${started.state}&code=test-authorization-code` : `state=${started.state}&error=access_denied`;
    const response = await started.post(body);
    expect(response.status).toBe(duplicate ? 400 : 303);
    expect(response.headers.get('location')).toBe(duplicate ? null : `${f.origin}/api/slack/install/complete?result=failed`);
    expect((await started.run.result()).code).not.toBe(0);
    expect(f.calls).toHaveLength(0);
    expect(existsSync(f.file)).toBe(false);
  }
}, 20000);

test('wrong app workspace scope identity and failed exchange never save an installation', async () => {
  for (const override of [{ app_id: 'AWRONG' }, { team: { id: 'TWRONG' } }, { scope: '' }, { scope: 'app_mentions:read,chat:write' }, { bot_user_id: '' }, { token_type: 'user' }, { refresh_token: undefined }, { expires_in: -1 }, { ok: false }]) {
    const f = fixture(); f.exchange = { ...f.exchange, ...override };
    const { result, response } = await f.install();
    expect(response.status).toBe(303);
    expect(response.headers.get('location')).toBe(`${f.origin}/api/slack/install/complete?result=failed`);
    expect(result.code).not.toBe(0);
    expect(existsSync(f.file)).toBe(false);
    expect(result.stderr + result.stdout).not.toMatch(/xoxb-test|xoxe-test/);
  }
  for (const override of [{ bot_id: '' }, { team_id: 'TWRONG' }, { user_id: 'WOTHER' }]) {
    const f = fixture(); f.identity = { ...f.identity, ...override };
    expect((await f.install()).result.code).not.toBe(0);
    expect(existsSync(f.file)).toBe(false);
  }
}, 30000);

test('refresh uses local credentials and accepts omitted metadata only with matching auth.test', async () => {
  const f = fixture(); expect((await f.install()).result.code).toBe(0);
  f.exchange = { ok: true, access_token: 'rotated-access', refresh_token: 'rotated-refresh', expires_in: 43200 };
  const refreshed = await f.spawn('refresh').result();
  expect(refreshed.code).toBe(0);
  expect(f.calls[2].body.get('refresh_token')).toBe(refresh);
  expect(JSON.parse(readFileSync(f.file, 'utf8'))).toMatchObject({ access_token: 'rotated-access', refresh_token: 'rotated-refresh', installed_by: 'UINSTALLER' });
  const before = readFileSync(f.file, 'utf8');
  f.exchange.token_type = 'user';
  expect((await f.spawn('refresh').result()).code).not.toBe(0);
  expect(readFileSync(f.file, 'utf8')).toBe(before);
  delete f.exchange.token_type; f.identity.bot_id = 'BOTHER';
  expect((await f.spawn('refresh').result()).code).not.toBe(0);
  expect(readFileSync(f.file, 'utf8')).toBe(before);
}, 20000);

test('expired refresh credentials and unsafe credential files fail without token exchange', async () => {
  const f = fixture(); await f.install();
  const record = JSON.parse(readFileSync(f.file, 'utf8')); record.refresh_expires_at_ms = 1;
  writeFileSync(f.file, JSON.stringify(record));
  expect((await f.spawn('refresh').result()).code).not.toBe(0);
  expect(f.calls).toHaveLength(2);
  chmodSync(f.file, 0o644);
  expect((await f.spawn('status').result()).code).not.toBe(0);
  rmSync(f.file); symlinkSync('/dev/null', f.file);
  expect((await f.spawn('status').result()).code).not.toBe(0);
}, 20000);

test('concurrent installation cannot acquire the credential lock', async () => {
  const f = fixture(), started = await f.start();
  const other = await f.spawn('install').result();
  expect(other.code).not.toBe(0);
  expect(f.calls).toHaveLength(0);
  await started.post(`state=${started.state}&error=access_denied`);
  await started.run.result();
}, 20000);

test('status reports missing installation without contacting Slack', async () => {
  const f = fixture(); const result = await f.spawn('status').result();
  expect(result.code).toBe(0);
  expect(JSON.parse(result.stdout).installed).toBe(false);
  expect(f.calls).toHaveLength(0);
});

test('a saved installation whose text is a list of bytes is refused, and Slack is not contacted', async () => {
  const f = fixture(); await f.install();
  const saved = JSON.parse(readFileSync(f.file, 'utf8'));
  // Each as an array of its bytes, which fx never writes.
  for (const key of ['team_id', 'bot_user_id', 'access_token', 'refresh_token']) {
    writeFileSync(f.file, JSON.stringify({ ...saved, [key]: [...Buffer.from(saved[key])] }));
    const status = await f.spawn('status').result();
    expect(status.code).not.toBe(0);
    expect(status.stdout + status.stderr).not.toContain(access);
    expect((await f.spawn('refresh').result()).code).not.toBe(0);
  }
  expect(f.calls).toHaveLength(2);
  // The file as fx wrote it still reads.
  writeFileSync(f.file, JSON.stringify(saved));
  const status = await f.spawn('status').result();
  expect(status.code).toBe(0);
  expect(JSON.parse(status.stdout)).toMatchObject({ installed: true, team_id: 'TVERCEL', bot_user_id: 'WBOT' });
}, 20000);

// Only the config endpoint answers: install reads it before it waits for the browser.
function slackConfigOrigin(): string {
  const server = Bun.serve({ hostname: '127.0.0.1', port: 0, fetch(request) {
    if (new URL(request.url).pathname === '/api/slack/install/config') return Response.json({ client_id: '123.456', app_id: 'AFX', team_id: 'TVERCEL', scope: 'app_mentions:read', redirect_uri: 'https://fx.sh/api/slack/oauth/callback' });
    return new Response('Not found', { status: 404 });
  } });
  cleanup.push(() => server.stop(true));
  return `http://127.0.0.1:${server.port}`;
}

// The two progress lines are written before the wait, so a quiet exit leaves only them on stderr.
const progressLines = /^Authorize the workspace installation in your browser\. Keep fx running\.\nOpen on this computer: \S+\n$/;

function slackHangupEnv(home: string, origin: string) {
  return fxChildEnv({ HOME: home, FX_NO_OPEN_BROWSER: '1', FX_TEST_SLACK_ORIGIN: origin, FX_DISABLE_KEYCHAIN: '1', FX_AUTO_UPGRADE: '0', FX_TEST_SKIP_ONBOARDING: '1', FX_SOUND: '0' });
}

test('a Slack config whose fields are lists of bytes is refused before fx waits for the browser', async () => {
  const config: Record<string, string> = { client_id: '123.456', app_id: 'AFX', team_id: 'TVERCEL', scope: 'app_mentions:read', redirect_uri: 'https://fx.sh/api/slack/oauth/callback' };
  // The config as fx.sh sends it, then a field as an array of its bytes.
  for (const key of [null, 'client_id', 'team_id']) {
    const home = mkdtempSync(join(tmpdir(), 'fx-slack-config-'));
    cleanup.push(() => rmSync(home, { recursive: true, force: true }));
    const served = key === null ? config : { ...config, [key]: [...Buffer.from(config[key]!)] };
    const server = Bun.serve({ hostname: '127.0.0.1', port: 0, fetch(request) {
      if (new URL(request.url).pathname === '/api/slack/install/config') return Response.json(served);
      return new Response('Not found', { status: 404 });
    } });
    cleanup.push(() => server.stop(true));
    const proc = bunSpawnFx(['slack', 'install', '--json'], { env: slackHangupEnv(home, `http://127.0.0.1:${server.port}`), stdin: 'ignore', stdout: 'pipe', stderr: 'pipe' });
    cleanup.push(() => { try { proc.kill(); } catch {} });
    let stderr = '';
    const reading = (async () => { for await (const chunk of proc.stderr) stderr += new TextDecoder().decode(chunk); })();
    const until = Date.now() + 10_000;
    while (Date.now() < until && proc.exitCode === null && !stderr.includes('Open on this computer')) await Bun.sleep(10);
    if (key === null) {
      // A config fx can read: fx waits for the browser.
      expect(stderr).toContain('Open on this computer');
      expect(proc.exitCode).toBeNull();
      proc.kill();
    } else {
      // fx refuses the config and never starts to wait.
      expect(stderr).not.toContain('Open on this computer');
      expect(await proc.exited).not.toBe(0);
      await reading;
      expect(stderr).not.toContain('Open on this computer');
    }
    expect(existsSync(join(home, '.fx/slack/installation.json'))).toBe(false);
  }
}, 40_000);

test('FXC-2568: fx slack install exits 129 quietly when its terminal hangs up while it waits for the browser', async () => {
  const home = mkdtempSync(join(tmpdir(), 'fx-slack-hangup-'));
  cleanup.push(() => rmSync(home, { recursive: true, force: true }));
  const run = await runUntilTerminalHangsUp({ fxBin: FX_BIN, argv: ['slack', 'install'], cwd: home, env: slackHangupEnv(home, slackConfigOrigin()), needle: 'Open on this computer', stdin: 'pty', holdMs: 1_500 });
  expect(run).toMatchObject({ needleSeen: true, exitedWhileLive: false, killed: false, status: 129 });
  expect(run.stderr).toMatch(progressLines);
  expect(existsSync(join(home, '.fx/slack/installation.json'))).toBe(false);
}, 30_000);

for (const stdin of ['devnull', 'pipe'] as const) {
  test(`FXC-2568: fx slack install keeps waiting on a live terminal with ${stdin} on stdin, then exits 129 when it hangs up`, async () => {
    const home = mkdtempSync(join(tmpdir(), 'fx-slack-live-'));
    cleanup.push(() => rmSync(home, { recursive: true, force: true }));
    const run = await runUntilTerminalHangsUp({ fxBin: FX_BIN, argv: ['slack', 'install'], cwd: home, env: slackHangupEnv(home, slackConfigOrigin()), needle: 'Open on this computer', stdin, holdMs: 1_500 });
    expect(run).toMatchObject({ needleSeen: true, exitedWhileLive: false, killed: false, status: 129 });
    expect(run.stderr).toMatch(progressLines);
  }, 30_000);
}

// A stderr terminal that hung up before fx started leaves no terminal to write
// its prompt to. stdout is a file, as a script that redirects --json runs it.
for (const [label, argv] of [['text', ['slack', 'install']], ['--json', ['slack', 'install', '--json']]] as const) {
  test(`FXC-2595: fx slack install exits 129 when its stderr terminal hung up before it started, in ${label} mode`, async () => {
    const home = mkdtempSync(join(tmpdir(), 'fx-slack-closed-'));
    cleanup.push(() => rmSync(home, { recursive: true, force: true }));
    const run = await runUntilTerminalHangsUp({ fxBin: FX_BIN, argv: [...argv], cwd: home, env: slackHangupEnv(home, slackConfigOrigin()), needle: 'Authorize the workspace', stdin: 'devnull', stdout: 'file', stderr: 'closed' });
    expect(run).toMatchObject({ needleSeen: false, killed: false, status: 129, stdout: '', terminalOutput: '' });
    expect(existsSync(join(home, '.fx/slack/installation.json'))).toBe(false);
  }, 30_000);
}

test('FXC-2595: fx slack install --json with stdout in a file keeps waiting on a live stderr terminal, then exits 129 when it hangs up', async () => {
  const home = mkdtempSync(join(tmpdir(), 'fx-slack-json-stderr-'));
  cleanup.push(() => rmSync(home, { recursive: true, force: true }));
  const run = await runUntilTerminalHangsUp({ fxBin: FX_BIN, argv: ['slack', 'install', '--json'], cwd: home, env: slackHangupEnv(home, slackConfigOrigin()), needle: 'Open on this computer', stdin: 'devnull', stdout: 'file', stderr: 'pty', holdMs: 1_500 });
  expect(run).toMatchObject({ needleSeen: true, exitedWhileLive: false, killed: false, status: 129, stdout: '' });
  expect(run.terminalOutput).toContain('Open on this computer');
  expect(existsSync(join(home, '.fx/slack/installation.json'))).toBe(false);
}, 30_000);

// A fake `open` and `xdg-open` on PATH, which log the URL they are given.
function fakeOpener() {
  const root = mkdtempSync(join(tmpdir(), 'fx-slack-opener-'));
  cleanup.push(() => rmSync(root, { recursive: true, force: true }));
  const bin = join(root, 'bin');
  mkdirSync(bin);
  const log = join(root, 'opened.log');
  for (const name of ['open', 'xdg-open']) {
    writeFileSync(join(bin, name), `#!/bin/sh\nprintf '%s\\n' "$1" >> '${log}'\nexit 0\n`);
    chmodSync(join(bin, name), 0o700);
  }
  return { bin, log };
}

test('FXC-2615: fx slack install exits 129 before it prompts or opens a browser when its stdin terminal hung up before it started', async () => {
  const home = mkdtempSync(join(tmpdir(), 'fx-slack-preopen-'));
  cleanup.push(() => rmSync(home, { recursive: true, force: true }));
  const opener = fakeOpener();
  const env = { ...slackHangupEnv(home, slackConfigOrigin()), FX_NO_OPEN_BROWSER: undefined, PATH: `${opener.bin}${delimiter}${process.env.PATH ?? ''}` };
  const run = await runUntilTerminalHangsUp({ fxBin: FX_BIN, argv: ['slack', 'install'], cwd: home, env, needle: 'Authorize the workspace', stdin: 'closed', stdout: 'file', stderr: 'file' });
  expect(existsSync(opener.log)).toBe(false);
  expect(run).toMatchObject({ needleSeen: false, killed: false, status: 129, stdout: '', stderr: '' });
  expect(existsSync(join(home, '.fx/slack/installation.json'))).toBe(false);
}, 30_000);

test('FXC-2615: fx slack install exits 141 with empty stdout when its stderr is a closed pipe', async () => {
  const home = mkdtempSync(join(tmpdir(), 'fx-slack-reader-gone-'));
  cleanup.push(() => rmSync(home, { recursive: true, force: true }));
  const stdoutPath = join(home, 'stdout.log');
  // stderr is a pipe whose read end is closed before fx starts, so its first write fails with a broken pipe. stdout is a file.
  // The runner prints fx's exit status as a shell does: 128 plus the signal when a signal ended it.
  const runner = [
    'import os, subprocess, sys',
    'r, w = os.pipe()',
    'os.close(r)',
    'with open(sys.argv[1], "w") as out:',
    '    p = subprocess.run(sys.argv[2:], stdin=subprocess.DEVNULL, stdout=out, stderr=w)',
    'print(128 - p.returncode if p.returncode < 0 else p.returncode)',
  ].join('\n');
  const env = slackHangupEnv(home, slackConfigOrigin());
  const proc = Bun.spawn(['python3', '-c', runner, stdoutPath, FX_BIN, 'slack', 'install'], { cwd: home, env: plainEnv(env), stdin: 'ignore', stdout: 'pipe', stderr: 'inherit' });
  const status = (await new Response(proc.stdout).text()).trim();
  expect(await proc.exited).toBe(0);
  expect(Number(status)).toBe(141);
  expect(readFileSync(stdoutPath, 'utf8')).toBe('');
  expect(existsSync(join(home, '.fx/slack/installation.json'))).toBe(false);
}, 30_000);
