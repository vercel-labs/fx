# fx Network Chaos Sandbox

`net-sandbox` runs an unmodified `fx` binary as a black box behind a programmable,
byte-level TCP and HTTP `CONNECT` proxy. It lets you replay deterministic network
conditions in CI and run real live calls against `ai-gateway.vercel.sh` without
`sudo`, kernel modules, or TLS interception.

## Modes

| Mode | Transport | Network egress | Use case |
| --- | --- | --- | --- |
| `fake-tls` | `HTTPS_PROXY` (`CONNECT`) + `SSL_CERT_FILE` -> local TLS upstream | Blocked (`403` on unrouted hosts) | Offline CI exercising real `CONNECT`, TLS 1.3, `open_race`, and `HttpPool` |
| `fake-http` | Reverse TCP relay -> local HTTP upstream | Blocked (loopback only) | Fast deterministic CI for HTTP/SSE faults, backoff, and pool poisoning |
| `live` | `HTTPS_PROXY` (`CONNECT`) -> real remote host (end-to-end TLS) | Allowed (requires `--confirm-live`) | Manual live testing against `ai-gateway.vercel.sh` |

## Quick start

Build `fx` first:

```sh
zig build
```

List built-in link profiles and scenarios:

```sh
bun tests/e2e/net-sandbox/cli.ts --list
```

Run a deterministic offline scenario and save artifacts (`report.json`,
`events.jsonl`, `fx-trace.log`, and optional `trace-report.jsonl`):

```sh
bun tests/e2e/net-sandbox/cli.ts --scenario mobile-commute-handoff --out /tmp/fx-sb-out
bun tests/e2e/net-sandbox/cli.ts --scenario stalled-tls-open-race --verbose
bun tests/e2e/net-sandbox/cli.ts --scenario starlink-obstruction --seed 7 --json
```

Run a custom JSON scenario file:

```sh
bun tests/e2e/net-sandbox/cli.ts --scenario-file /tmp/my-scenario.json
```

Run a live call against `ai-gateway.vercel.sh` (billed; never runs in CI):

```sh
bun tests/e2e/net-sandbox/cli.ts --scenario live-smoke-handoff --mode live --confirm-live --verbose
```

Launch `fx` interactively behind the chaos proxy and switch links from a second
terminal while chatting:

```sh
# Terminal 1
bun tests/e2e/net-sandbox/cli.ts --interactive --mode live --confirm-live --profile wifi-good

# Terminal 2 (use the control URL printed by Terminal 1)
curl -sX POST http://127.0.0.1:<port>/switch -d '{"profile":"lte-poor","onExisting":"rst"}'
curl -sX POST http://127.0.0.1:<port>/switch -d '{"profile":"starlink-obstructed","onExisting":"blackhole"}'
curl -sX POST http://127.0.0.1:<port>/sleep-fx -d '{"durationMs":4000}'
curl -s http://127.0.0.1:<port>/status
```

Pass `--use-current-home` with `--interactive --mode live --confirm-live` if you
want `fx` to reuse your existing login in `~/.fx` instead of an isolated temp home.

## Built-in link profiles

- `wifi-good`, `wifi-weak`, `wifi-congested`
- `lte-good`, `lte-poor` (asymmetric uplink/downlink throttling + retransmit stalls)
- `starlink-clear` (periodic 15 s handover spike), `starlink-obstructed` (handover spikes + periodic blackhole obstructions)
- `offline-refused`, `offline-dns`, `offline-blackhole`, `captive-portal`, `proxy-auth-required`

## Custom JSON scenario format

```json
{
  "name": "custom-tunnel-drop",
  "description": "Drop mid-stream over LTE then recover on Starlink.",
  "tags": ["custom"],
  "defaultMode": "fake-http",
  "initialProfile": "lte-good",
  "seed": 42,
  "client": {
    "kind": "ask",
    "prompt": "Reply with CUSTOM_OK.",
    "timeoutMs": 20000
  },
  "upstream": {
    "replyText": "CUSTOM_OK"
  },
  "faults": [
    { "id": "drop-1", "match": { "connIndex": 1, "direction": "down", "afterBytes": 40 }, "action": "rst" }
  ],
  "timeline": [
    { "atMs": 500, "action": "switch", "profile": "starlink-clear", "onExisting": "keep" }
  ],
  "expect": {
    "exitCode": 0,
    "stdoutContains": ["CUSTOM_OK"],
    "minConnections": 2
  }
}
```

## CI suite

Run the deterministic suite locally:

```sh
cd tests/e2e && FX_SOUND=0 bun test ./network-chaos-sandbox.test.ts
```

## What this sandbox does and does not emulate

- **Emulated:** real TCP/TLS `CONNECT` handshakes, RTT, jitter, asymmetric
  bandwidth caps, micro-stall bursts, periodic handover spikes and obstructions,
  `RST`/`FIN`/half-close/blackhole handoffs on existing sockets, mid-upload and
  mid-stream cutoffs, idle keep-alive socket poisoning, proxy `407`/`502`/`503`/
  captive-portal responses, and process suspend/resume (`SIGSTOP`/`SIGCONT`).
- **Not emulated:** kernel routing-table notifications (`PF_ROUTE` /
  `NETLINK_ROUTE`), real `EADDRNOTAVAIL` local-IP removal, and real OS kernel
  sleep (which require host interface churn or Linux network namespaces). Those
  are covered separately by Zig unit tests and TLA+ models.
