# N-API core implementation

This document describes the internal design of the native Node-API backend used by `libfx`, including its trust boundaries, lifecycle, resource limits, and security invariants. It is maintainer documentation, not part of the supported user-facing API.

## Scope

The native addon implements only the headless core surface. It does not implement a native terminal and it does not duplicate the JavaScript agent API.

The relevant ownership boundaries are:

| Concern | Owner |
| --- | --- |
| Native addon entry point and ACP transport | `src/napi_core_main.zig` |
| Shared ACP server and agent behavior | `src/acp/` |
| Node backend discovery and adaptation | `sdk/node.js` |
| Node WebAssembly fallback, imported only when it is used | `sdk/node-wasm.js` |
| Bundled asset URLs under webpack | `sdk/bundled-asset.js` |
| Public JavaScript agent implementation | `sdk/engine.js` |
| Native build configuration | `build.zig` |
| npm artifact assembly | `sdk/scripts/package-libfx.mjs` |
| Native regression and security tests | `sdk/tests/test-native-core-*.mjs` |

The architecture deliberately reuses the same ACP client and event translation used by the WebAssembly backend. The addon is a native byte transport around the existing ACP server, not an independently maintained agent implementation.

## Architecture

The data path is:

```text
JavaScript createFxAgent()
        |
        v
sdk/node.js selects native backend
        |
        v
createCore(options) in libfx.node
        |
        v
Zig Runtime thread runs acp_server.runWithTransport()
        |
        +---- InputQueue  <---- writeCore(handle, Buffer)
        |
        +---- OutputQueue ----> drainCore(handle)
        |
        +---- FetchBridge <----> sdk/node.js fetch + AbortController
        |
        +---- AttachmentTable <----> writeCoreAttachment / takeCoreAttachment
        |
        v
newline-delimited ACP JSON-RPC
        |
        v
shared engine logic in sdk/engine.js
```

`sdk/node.js` supplies a `runtimeFactory` to the shared JavaScript agent implementation. The factory exposes the same small runtime contract expected from the WebAssembly host:

- `write(data)` sends ACP bytes to the addon.
- `writeAttachment(id, bytes)` copies raw prompt-image or checkpoint bytes to the addon before the frame that references them.
- `takeAttachment(id)` returns raw checkpoint bytes the core published, or null.
- `discardAttachments()` drops inbound bytes left by a frame that never reached the core.
- `closeStdin()` closes the ACP input stream.
- `setLineHandler(handler)` receives parsed ACP messages.
- `exited` settles when the native runtime exits.
- `abort()` aborts Node fetch and closes native input.
- `cancelHostFetch()` aborts the host's HTTP fetch for a turn's `cancel()` and leaves the core's side of the request open. The core ends that side itself when it takes the turn's `session/cancel`, after it marks the turn cancelling and sets its cancel flags, so the turn always ends cancelled. The WebAssembly host has no such method, so there `cancel()` calls `abortHostEffects()`, which also ends the core's side.
- `abortHostEffects()` aborts the host's HTTP fetch and the core's side of the request.

Each core has one nonblocking Unix socketpair for readiness. The adapter takes ownership of the reader with `takeCoreReadyFd()` and watches it through `node:net`; Bun adopts the descriptor through `connect()`. The native writer signals when a fetch request becomes pending, output changes from empty to non-empty, semantic consumption completes, or the core exits. Wake bytes carry no state: JavaScript drains the bounded fetch and output queues to quiescence and then checks exit state. ACP output is accumulated to newline boundaries and parsed as JSON. Gateway requests are transferred to Node as a bounded JSON metadata record plus the raw request body; Node runs the configured `fetch`, streams bounded response chunks back to Zig, and owns the `AbortController`. This matches the WebAssembly host-fetch boundary and ensures the N-API core never uses the native `std.http` Gateway transport.

The body pump observes the matching fetch through `coreFetchDisposition()` under one bridge lock. Separate consumption and active queries can produce a torn observation if the native worker completes between them. Explicit semantic consumption takes precedence over active or retired state and survives normal close and shutdown; HTTP EOF alone does not grant it. JavaScript stops forwarding consumed bytes and drains the remaining HTTP body within 100 ms and 64 KiB without delaying text or result delivery. Cancellation, failure, or an exceeded cleanup bound aborts the body. Runtime destruction waits for owned cleanup to settle. Older compatible addons without the disposition export retain the active-only conservative abort behavior.

The shared JavaScript Agent wrapper emits bounded `transport.start`, `transport.response`, and `transport.error` diagnostics around that host-owned fetch. It allowlists request, generation, model, provider, status, attempt, endpoint, and elapsed-time fields rather than exposing credentials or arbitrary headers.

The shared Agent checks its current turn's cancellation state before invoking host fetch. A request published after cancellation is aborted through the existing runtime boundary, so an earlier idle abort cannot leave the cancelled turn waiting for a response.

The native kernel installs host-stream and host model-catalog providers. It does not inherit CLI billing reconciliation, credits, search, or compaction providers. Token usage comes from the response stream; generation metadata must not trigger native HTTP requests outside the host's fetch function.

## Native module ABI

`napi_register_module_v1` exports a deliberately small low-level interface:

| Export | Purpose |
| --- | --- |
| `libfxApiVersion` | Checks compatibility with the JavaScript loader. Currently `4`. Low-level `createCore` backends must declare this exact version. |
| `createCore(options)` | Allocates a runtime and readiness socketpair, then starts its ACP thread. |
| `takeCoreReadyFd(handle)` | Transfers the readiness reader descriptor to JavaScript exactly once. The caller owns its close. |
| `writeCore(handle, buffer)` | Appends bytes to the bounded input queue. |
| `closeCore(handle)` | Closes input and wakes a blocked ACP reader. |
| `drainCore(handle)` | Returns up to 1 MiB of queued output as a Node Buffer. |
| `writeCoreAttachment(handle, id, buffer)` | Copies one raw inbound payload, a prompt image or a restore checkpoint, into the bounded attachment table under a positive `uint32` id. |
| `takeCoreAttachment(handle, id)` | Removes and returns one outbound payload, a checkpoint, as a Node Buffer, or `null`. |
| `discardCoreAttachments(handle)` | Drops inbound payloads that no frame consumed. |
| `takeCoreFetch(runtime)` | Takes the pending bounded Gateway request as `{ request, body }`: a JSON metadata Buffer with the positive `fetchHandle`, method, URL, and headers, and the raw request body Buffer. |
| `coreFetchActive(runtime, fetchHandle)` | Reports whether that request may still receive host response operations. |
| `coreFetchDisposition(runtime, fetchHandle)` | Atomically reports retired (`0`), active (`1`), or explicitly consumed (`2`) for the exact handle. Matching consumption takes precedence. This additive export is optional for version 4 addons. |
| `startCoreFetchResponse(runtime, fetchHandle, status)` | Publishes the matching fetch response status. |
| `startCoreFetchResponseWithRetryAfter(runtime, fetchHandle, status, retryAfterSeconds)` | Publishes the status with the response's Retry-After in whole seconds, or `-1` when it has none, so fx waits as long as the server asked before resending. This additive export is optional for version 4 addons; without it, fx waits on its own backoff. |
| `pushCoreFetchResponse(runtime, fetchHandle, buffer)` | Appends a bounded matching response chunk. |
| `finishCoreFetch(runtime, fetchHandle)` / `failCoreFetch(runtime, fetchHandle)` | Completes only the matching host stream successfully or with transport failure. |
| `abortCoreFetch(runtime)` | Aborts the current fetch and wakes the Zig worker. Idle calls do not cancel a future fetch; ACP owns turn cancellation. |
| `coreExited(handle)` | Reports whether the ACP thread has exited. |
| `coreExitCode(handle)` | Returns the ACP thread's numeric exit status. |
| `destroyCore(handle)` | Closes input, joins the thread, and releases native memory. |

This ABI is internal. Consumers should use `createFxAgent()` from `sdk/node.js`; exposing the primitive functions keeps the native boundary small and testable.

The addon ABI version is independent of the public JavaScript API version, which remains `3`. Only low-level core addons must declare version `4`.

Response operations return numeric outcomes: `0` means the operation was stale and ignored, `1` means it was applied, and `2` means a response push encountered bounded backpressure. Stale callbacks never mutate a newer fetch. The addon does not write ambient diagnostics for these outcomes; the JavaScript adapter observes the numeric result and owns any explicit host reporting.

Each handle is a JavaScript object wrapped around a `RuntimeHandle`. It is branded with `napi_type_tag` and checked before every operation. A structurally similar object cannot be substituted for a real handle. The wrapper owns a finalizer, so garbage collection invokes the same destruction path as explicit `destroyCore()`.

`RuntimeHandle.runtime` becomes null during destruction. Later operations fail with `LIBFX_NATIVE_CLOSED`, and repeated destruction is harmless.

## Runtime lifecycle and concurrency

Creating a core performs these steps:

1. Atomically reserve one of 64 process-wide runtime slots.
2. Read and copy bounded configuration strings from the JavaScript options object.
3. Validate the Gateway endpoint.
4. Allocate a `Runtime` and bounded fetch bridge using Zig's C allocator.
5. Spawn one native thread.
6. Run `acp_server.runWithTransport()` on that thread using callback-backed ACP queues and the shared host-stream provider.

The runtime thread never reads or mutates JavaScript values or calls Node-API. It blocks on the fetch bridge while Node owns `fetch`, response-body iteration, and `AbortController`. Queue state remains authoritative when readiness writes coalesce. An environment cleanup hook shuts down and joins every runtime, including worker termination. Explicit destruction unregisters that hook. Destruction marks the bridge shutting down, wakes every wait, joins the runtime thread, and then closes the readiness writer and any unclaimed reader before freeing native memory. The JavaScript adapter destroys its reader socket and waits for its close before settling `exited`.

The addon initializes one process-wide `std.Io.Threaded` instance. Atomic state protects one-time initialization when the addon is loaded in multiple Node worker environments. The same initialization installs inherited process-environment access before any runtime thread starts. It does not configure fx product tracing from ambient `FX_TRACE_*` variables; libfx remains silent unless its JavaScript host explicitly requests SDK observability.

Input and output queues have independent `std.Io.Mutex` protection and condition variables. The ACP reader sleeps while input is empty. An output writer fills available byte capacity, then sleeps until JavaScript drains space. The JSON-RPC writer lock preserves record ordering across these partial writes. Closing the core closes both queues and wakes their waiters before joining the native thread.

Readiness has no callback queue or pending flag. A full socket already contains a wake, so a nonblocking `EAGAIN` needs no retry. Other write failures shut down the writer so the reader observes EOF and fails the runtime instead of hanging. Writes suppress `SIGPIPE`, and descriptors are close-on-exec. This avoids depending on a thread-safe-function dispatcher's drain/idle race.

The runtime handle has a separate mutex that serializes access to the runtime pointer against destruction. Destruction removes the pointer first, then closes input and joins the thread. No runtime allocation is freed while its thread is still running.

The implementation supports:

- multiple runtimes in one Node environment;
- loading and using the addon from multiple Node worker threads;
- garbage collection of abandoned handles;
- worker termination while a runtime has an active request.

These cases have dedicated tests. Any lifecycle change must preserve all four.

## Capability profile

The native core is intentionally more restricted than the native `fx` CLI. It runs libfx's ACP kernel, built with these settings as constants (`libfx_kernel` in `build.zig`), so the code they turn off is not compiled in:

- `allow_native_tools = false`;
- `allow_acp_mcp = false`;
- the background process provider to unavailable;
- the secret store to unavailable;
- file listing and reading limits to zero;
- command output limits to zero.

As a result, the model receives no native tool advertisement, cannot launch commands, cannot read workspace files through fx tools, cannot start ACP-provided MCP servers, and cannot access the native secret store. `home` and `workspaceRoot` still provide identity and session context to shared ACP code, but they do not grant a tool capability by themselves.

Agent creation does not fetch the model catalog unless the host sets a named reasoning `effort` or enables `fast`; those overrides are validated against the catalog at creation. When a prompt needs model capabilities or context capacity, the shared resolver obtains the catalog through the supplied host fetch and caches its metadata for that agent. Initial model-visible system context comes only from the host's explicit `instructions`, including text assembled by the MCP and skills adapters.

Host-stream requests do not opt into the Gateway extended-time header. Live paired testing showed that header caused a recurring multi-second pre-header tail for embedded requests. Session identity and affinity headers remain enabled. The shared JavaScript fetch edge retries a thrown host transport error at most once, before any response reaches the Agent. Cancellation prevents the retry, and a second failure keeps the existing rejection behavior.

This restriction is a security boundary. New tools or host effects must not be enabled merely because the code is running natively. Every new capability needs a typed boundary, permission analysis, explicit configuration, and native security coverage.

## Gateway endpoint policy

The Gateway URL is validated independently in JavaScript and Zig. This duplication is intentional defense in depth because callers can load and call `libfx.node` directly, bypassing `sdk/engine.js`.

Accepted endpoints are:

- the exact canonical production Gateway URL; or
- explicit HTTP on `127.0.0.1`, `localhost`, or `[::1]`, with a port.

URLs with embedded credentials or fragments are rejected. Arbitrary HTTPS hosts, non-loopback HTTP hosts, and other schemes are rejected. Loopback HTTP exists only for local development and deterministic tests.

Keep the gateway rules in `sdk/engine.js` and `src/napi_core_main.zig` aligned. The native check first applies `http_config.validateEndpoint()`, the shared MCP endpoint rule, and then its own gateway rules: only the canonical URL over HTTPS, and an explicit port on loopback HTTP. The MCP rule accepts loopback HTTP with no port, so both gateway checks keep the explicit-port rule themselves, separate from `http_config.validateEndpoint()`. Loosening only one layer creates inconsistent behavior and may create a server-side request forgery path for callers using the low-level addon directly.

## Resource limits and backpressure

All untrusted values crossing the native boundary are bounded before allocation or queueing:

| Resource | Limit |
| --- | ---: |
| API key | 64 KiB |
| Model identifier | 1 KiB |
| Home path | 16 KiB |
| Workspace path | 16 KiB |
| Gateway URL | 16 KiB |
| Input queue | 8 MiB |
| Output queue | 8 MiB |
| Encoded output message | 64 MiB |
| Fetch request body and serialized metadata | 8 MiB |
| One attachment | 4 MiB |
| Pending inbound attachments | 8, totaling at most 8 MiB |
| Pending outbound attachments | 4, totaling at most 8 MiB |
| Fetch response queue | 8 MiB |
| Gateway error body | 1 MiB |
| One output drain | 1 MiB |
| Active runtimes | 64 per process |
| ACP tool result | 64 KiB text; 8 MiB tagged rich result |
| ACP history | 100 turns |
| Agent steps | 64 |

The fetch request budget covers the full model request, including retained history and metadata. The body crosses to Node unencoded beside its metadata, so the transfer adds no separate bound; accepting one tool result does not reserve space for later requests.

Prompt images and kernel checkpoints also cross the boundary unencoded. JavaScript writes each inbound payload with `writeCoreAttachment()` and then sends the ACP frame that references its id, an image block's `_meta.fx.attachment` or `libfx/restore`'s `checkpointAttachment`; the core thread takes the payload once while handling that frame. `libfx/checkpoint` answers with `checkpointAttachment`, and JavaScript takes those bytes with `takeCoreAttachment()`. The attachment table has its own mutex and stores C-allocator copies, so the core thread never touches JavaScript memory. JavaScript discards unconsumed inbound payloads before attaching new ones.

Host tool responses must also fit the 8 MiB input bound after JSON framing, including the trailing newline. A response that exceeds this bound becomes a small tool error so the model can continue and the agent remains usable.

Input overflow fails synchronously with `LIBFX_NATIVE_BACKPRESSURE`. Output queue pressure blocks the writer until space is available; a single message does not need to fit the queue. Allocation failure or an oversized output message permanently fails the output transport, notifies JavaScript, closes input, and shuts down host fetch. Later writes cannot publish a successful response after that failure.

The JavaScript adapter has one ordered output drain. A shared byte-framing parser preserves UTF-8 characters across native drain boundaries, rejects malformed or oversized records, and waits for SDK event admission before consuming another message. Readiness still services fetch cancellation while output is blocked. The unread event queue applies the same limits and cancellation rules on native and WebAssembly backends. Cancelling a turn releases event admission and discards subsequent cancelled-turn updates while transport framing continues, so the next turn starts on a complete record boundary. Destroying the runtime closes output before joining, including worker cleanup without an active JavaScript reader.

## Argument and handle safety

The native boundary treats all JavaScript values as untrusted:

- Required argument counts are checked before access.
- Configuration properties must have the expected JavaScript type.
- Strings are length-checked before allocation.
- `writeCore()` requires a Node Buffer.
- Runtime objects require the private N-API type tag.
- Closed handles fail instead of dereferencing released memory.
- JavaScript getter and Proxy exceptions are preserved rather than replaced with misleading native errors.
- Partial construction uses cleanup paths that release the runtime slot and every successful allocation.

Do not replace the tagged wrapped object with a numeric pointer, externalized address, or other forgeable handle representation.

## Secret handling

The API key is copied from the JavaScript string into native heap memory and passed as an in-memory credential override. It is not read from process-global environment state, written into generated package artifacts, or intentionally logged. Per-runtime overrides also avoid mutating environment variables shared by concurrent runtimes and workers.

The copied key remains resident for the runtime lifetime. Runtime destruction, and every construction failure after the key is copied, overwrite it with `secret.zeroAndFree` before freeing it, through volatile writes the compiler cannot remove. Until then, code handling diagnostics, crash reports, heap inspection, or allocator changes must treat this memory as sensitive.

## Native code trust boundary

A `.node` addon is executable native code loaded into the Node process. N-API provides ABI stability, not sandboxing. A compromised or substituted addon has the full authority of the host process regardless of the fx capability restrictions described above.

Consequently:

- only package-produced addons should be selected automatically;
- callers that pass `nativeAddon` explicitly are choosing to execute that module;
- artifact naming and assembly must not accept unexpected platform files;
- publishing must preserve provenance and use the exact tested artifacts;
- addon load failures must not be mistaken for a safe sandbox boundary.

Each supported tuple's addon ships in its own platform package, such as
`@libfx/libfx-linux-x64-gnu`, which libfx lists as an exact-version optional
dependency. `node.js` imports only the package for the running tuple. Each
platform package's `index.js` exports a literal
`new URL("./libfx.node", import.meta.url)`, so bundlers copy the addon and
file tracers follow it. Under webpack, `node.js` imports the platform package
through one template expression limited to `@libfx/libfx-*/index.js`, which
matches only the packages that are installed, so missing platforms produce no
build warnings. Everywhere else it uses one literal `import()` per package.
`node.js` then loads the addon through `createRequire()`. The loader validates
`libfxApiVersion` and the expected export shape before use. A missing platform
package is reported as `LIBFX_NATIVE_ARTIFACT_MISSING` with the package name. `backend: "native"` fails closed if a compatible addon is
unavailable. `backend: "auto"` may fall back to WebAssembly when JSPI is
available. `node.js` never imports the WebAssembly host itself: it imports
`node-wasm.js`, and through it `wasm-runtime.js`, only after native discovery
fails or when `backend: "wasm"` is requested, so a process on the native
backend never parses WebAssembly host code or reads a `.wasm` file. Explicit `nativeAddon` objects, paths, and URLs remain separate from
packaged discovery.

## Crash isolation

`libfx.node` runs in-process, is compiled with `ReleaseSafe` (`.safe` in `build.zig`),
`.unwind_tables = .none`, and no custom `pub const panic` handler (unlike `fx-core.wasm`,
which wires `src/core/hosts/wasm_panic.zig` to write the message to stderr and call `@trap()`).
A native panic, such as a failed safety check, aborts the entire host process (Node.js or Bun,
including `worker_threads`) via Zig's default panic handler and cannot be caught by JavaScript
`try`/`catch`, stopping every open runtime and turn in that process.

Recoverable boundary failures throw a `LIBFX_*` error instead of panicking; for example, a
Node-API buffer with non-zero length and a null backing pointer throws `LIBFX_NATIVE_IO`
(`Buffer data is unavailable`), while a zero-length buffer is treated as empty.

For per-agent crash isolation, use `backend: "wasm"` (each engine receives its own
`WebAssembly.Instance` and private linear memory while sharing the compiled
`WebAssembly.Module` when loading the same module) or isolate native runtimes in separate
OS processes with `createFxAgent()` durable sessions, or `createFxEngine()` with a
`persistence` journal and `resume()`.

## Build and packaging

Linux package builds pin `x86_64-linux-gnu.2.34` or
`aarch64-linux-gnu.2.34` with baseline CPUs. The release checks reject newer
glibc requirements and exercise the addon on Amazon Linux 2023 before package
assembly. Building against the CI host's glibc can introduce imports such as
`arc4random_buf@GLIBC_2.36` that cannot load on the deployment runtime.

The build is enabled with:

```sh
zig build libfx-napi -Dnapi-surface=core
```

`addNapiArtifact()` builds `src/napi_core_main.zig` as a stripped dynamic library, links libc, includes `node_api.h`, allows unresolved shared-library symbols for Node to resolve, and installs the artifact as `zig-out/lib/libfx.node`.

The addon always builds `ReleaseSafe` (`napi_optimize` in `build.zig`); `-Doptimize` does not change it. Retaining safety checks is intentional for code processing untrusted JavaScript and protocol input.

The published Linux addons keep those checks and are smaller. `python3 -m scripts.pgso.addon build` builds the `ReleaseSafe` addon as the control, trains an instrumented build on the native SDK lane and the libfx benchmarks, and compiles the functions that the profile finds cold for size (see `scripts/pgso/addon.py` and `scripts/split_opt/README.md`). It trains on the host, so each platform builds on a runner of its own. `python3 -m scripts.pgso.addon measure` times both in alternating rounds and fails when, in the median round, the candidate is more than 10% slower than the control on any p50 or p95 of `benchmarks/libfx/bench-runtime.mjs` and `bench-capacity.mjs`. The publish workflow runs both, and the native SDK lane, before it ships each Linux addon, and CI does the same, so its package size checks measure the shipped Linux addons. The macOS addons ship the `ReleaseSafe` build: on Intel Macs profile use left the bulk stream more than 10% slower, and on the Apple silicon runner the speed check measured two copies of one addon more than 10% apart.

Each supported tuple has one platform package:

| Tuple | Package | `os`, `cpu`, `libc` |
| --- | --- | --- |
| `linux-x64` | `@libfx/libfx-linux-x64-gnu` | `linux`, `x64`, `glibc` |
| `linux-arm64` | `@libfx/libfx-linux-arm64-gnu` | `linux`, `arm64`, `glibc` |
| `darwin-x64` | `@libfx/libfx-darwin-x64` | `darwin`, `x64` |
| `darwin-arm64` | `@libfx/libfx-darwin-arm64` | `darwin`, `arm64` |

`package-libfx.mjs <out-dir> [libfx.<tuple>.node ...]` writes libfx to
`<out-dir>/libfx` and each platform package beside it. A publishable set
requires exactly one addon for each of the four tuples and rejects missing,
duplicate, or unexpected addon names. With no addons, it packages
`zig-out/lib/libfx.node` as the local tuple's package. `LIBFX_VERSION` sets
the version of every package and of libfx's optional dependencies.
`node.cjs` is `module.exports = require("./node.js")`. Node.js 20.19 and 22.12
load an ES module with `require()`, so CommonJS and ES module callers share one
copy of libfx and bundlers follow the same imports for both. Each durable
bundle links a sourcemap that names its sources relative to `sdk/durable` and
leaves their text out. The publish workflow builds and tests each addon on its native runner
before combining the artifacts with both WebAssembly surfaces, the README, and
the Apache-2.0 license. Both WebAssembly surfaces are built ReleaseSmall and
stripped, then `sdk/scripts/optimize-wasm.mjs` shrinks them with
`wasm-opt -Oz`. CI runs the same pass before its SDK jobs, so they test the
modules the package ships. A local `zig build` skips it.

Package assembly and Next tests run without npm publishing credentials. The
OIDC publisher uploads each platform package, skipping any version npm
already has, and then libfx, so libfx never pins a package npm lacks. The
workflow then downloads every immutable registry version and compares each
byte-for-byte with its tested archive. Failed package qualification blocks publication. Next
logs and structured results are retained as workflow artifacts, including
on failure.

CI and publication also run the package resilience matrix with a bounded
lifecycle, tool, and concurrent workload. CI's SDK package guards job also
checks which of libfx's modules Node.js loads with and without the native
addon, what agent-only and terminal browser bundles carry, the package sizes
against the ceilings in `sdk/tests/package-size-ceilings.json` and against the
sizes measured on the base commit (`sdk/tests/package-size-rules.mjs`), and the
manifest and types with publint and attw. Longer soak runs remain manual.
The Next and Vercel harnesses retain completed scenarios and structured errors
when qualification fails, and report success only after cleanup succeeds.

npm trusted publishing cannot create a package. Before the workflow can
publish a new platform package, an owner of the `@libfx` scope publishes a
placeholder version of it by hand, then adds two trusted publishers on
npmjs.com for `vercel-labs/fx` and workflow `publish-libfx.yml`, one for
environment `npm` and one for environment `npm-dev`, each with `npm publish`
allowed. A dev publish that a passing CI run on `main` starts runs in
`npm-dev`, which has no reviewer. Stable publishes and every manual run, dev
included, run in `npm`, which needs an approval. Both environments accept only
`main`.
npm does not limit the tag a trusted publisher may set, so a guard in the
workflow stops any run that is not stable from publishing a tag other than
`dev`. npm expires a trusted publisher if the workflow does not publish within
two days.
Until every pinned package can be published, the workflow stops before libfx.

Live Vercel qualification is a separate release check. Run
`node sdk/tests/test-vercel-package.mjs <tarball>` before publication, then run
the same command with the immutable npm version afterward. Repeat both checks
with `--webpack` for Next.js 16 webpack and `--next15` for Next.js 15 webpack;
the default is Next.js 16 Turbopack. The local `test-next-package.mjs` harness
accepts the same selectors and verifies emitted native assets in the route
trace before exercising production and relocated standalone output. Set
`LIBFX_VERCEL_PROJECT_ID`, `LIBFX_VERCEL_ORG_ID`, and `AI_GATEWAY_API_KEY` in
the environment. The harness uses the local Vercel CLI login, or
`LIBFX_VERCEL_TOKEN` when supplied; npm publication does not require a Vercel
token in GitHub. The dedicated verification project uses Node.js 24 and the
fixture's per-deployment request token. Platform deployment protection must
allow those requests, including the fixture's HTTP MCP calls. The harness
retains redacted logs and results and removes its temporary deployment.

## Error model

Native errors use stable codes where JavaScript needs to distinguish failure classes:

| Code | Meaning |
| --- | --- |
| `LIBFX_INVALID_ARGUMENT` | Missing, mistyped, oversized, invalid, or forged input. |
| `LIBFX_NATIVE_LIMIT` | The process-wide runtime limit was reached. |
| `LIBFX_NATIVE_BACKPRESSURE` | The bounded input queue cannot accept more bytes. |
| `LIBFX_NATIVE_CLOSED` | An operation targeted a closed runtime. |
| `LIBFX_NATIVE_OOM` | Native allocation failed. |
| `LIBFX_NATIVE_THREAD` | Runtime thread creation failed. |
| `LIBFX_NATIVE_IO` | Native queue or Buffer transfer failed. |
| `LIBFX_NAPI` | A Node-API operation failed unexpectedly. |

The JavaScript loader adds `LIBFX_NATIVE_UNAVAILABLE` for forced-native selection failures and `LIBFX_JSPI_REQUIRED` when neither native execution nor JSPI-backed WebAssembly is available.

## Verification

Build and run the focused native lane from the repository root:

```sh
zig build libfx-napi -Dnapi-surface=core
npm run --prefix sdk test:node-napi
```

The lane covers:

- malformed arguments, oversized values, fake handles, and use after close;
- input backpressure and the process-wide runtime cap;
- ambient fx trace isolation for stdout, stderr, and trace files;
- repeated failed construction without file descriptor leakage;
- blocked ACP MCP servers and absent native tool advertisement;
- same-environment concurrency and Node worker isolation;
- finalization of abandoned handles and active worker termination;
- ACP initialization, sessions, streaming, cancellation, and graceful shutdown;
- loader selection, API version checks, endpoint validation, and fallback diagnostics.

When changing the transport or lifecycle, run the individual failing test directly while iterating, then run the complete N-API lane. Changes to shared JavaScript loading also require the Node plus WebAssembly lane because `sdk/node.js` owns both paths.

## Review checklist

For changes to this surface, verify that:

1. The addon remains a narrow ACP transport rather than a second agent implementation.
2. Native tools, ACP MCP, background processes, and secret-store access remain disabled unless a separately reviewed capability is introduced.
3. Gateway validation remains enforced in both JavaScript and native code.
4. Every allocation and runtime slot has cleanup on partial failure.
5. Handles remain type-tagged, wrapped, finalizable, and safe after explicit destruction.
6. Queue and string bounds are preserved with overflow-safe arithmetic.
7. Destruction closes input before joining and cannot free a running runtime.
8. Multiple workers, concurrent runtimes, garbage collection, and worker termination still pass.
9. Secrets are not logged, serialized, or moved into process-global environment state.
10. The exact profile-guided ReleaseSafe addon is built and exercised through `sdk/node.js` before shipping.
