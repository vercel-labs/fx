import { spawn, type ChildProcess } from "node:child_process";

export type PeerResetServerAction =
  | { kind: "reset" }
  | { kind: "reset_on_data" }
  | { kind: "response"; raw: string };

export type PeerResetServer = {
  port: number;
  connections: () => number;
  requests: () => number;
  failure: () => Error | undefined;
  stop: () => Promise<void>;
};

// Bun's node:net Socket.prototype.resetAndDestroy() closes without SO_LINGER,
// sending a clean TCP FIN when the receive buffer is empty instead of an RST.
// This helper opens a loopback TCP listener in python3 so reset actions set
// SO_LINGER { l_onoff = 1, l_linger = 0 } before close() and emit a real RST
// on both Linux and macOS. `reset_on_data` waits for the client's first byte
// before resetting so connect() and pool_warm always finish first.
const PYTHON_SERVER = `
import base64, json, select, socket, struct, sys

actions = json.loads(sys.stdin.readline())
srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 0))
srv.listen(16)
srv.setblocking(False)
port = srv.getsockname()[1]

def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\\n")
    sys.stdout.flush()

def rst_close(conn):
    try:
        conn.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
    finally:
        conn.close()

emit({"event": "ready", "port": port})

stdin_fd = sys.stdin.fileno()
pending_reset = set()
index = 0
try:
    while True:
        watch = [srv, stdin_fd, *pending_reset]
        readable, _, _ = select.select(watch, [], [], 0.5)
        if stdin_fd in readable:
            if not sys.stdin.read(1):
                break
        for conn in list(pending_reset):
            if conn in readable:
                pending_reset.discard(conn)
                try:
                    conn.recv(4096)
                except OSError:
                    pass
                try:
                    rst_close(conn)
                except Exception as exc:
                    emit({"event": "error", "message": f"{type(exc).__name__}: {exc}"})
        if srv not in readable:
            continue
        conn, _ = srv.accept()
        emit({"event": "connection"})
        action = actions[index] if index < len(actions) else {"kind": "reset"}
        index += 1
        try:
            if action["kind"] == "reset":
                rst_close(conn)
                continue
            if action["kind"] == "reset_on_data":
                conn.setblocking(False)
                pending_reset.add(conn)
                continue
            max_request_bytes = 1024 * 1024
            conn.settimeout(10.0)
            buf = b""
            while b"\\r\\n\\r\\n" not in buf:
                chunk = conn.recv(65536)
                if not chunk:
                    break
                buf += chunk
                if len(buf) > max_request_bytes:
                    emit({"event": "error", "message": "peer reset fixture request exceeded 1 MiB"})
                    break
            if len(buf) > max_request_bytes or b"\\r\\n\\r\\n" not in buf:
                conn.close()
                continue
            header_end = buf.index(b"\\r\\n\\r\\n")
            headers = buf[:header_end].decode("utf-8", "replace")
            content_length = 0
            for line in headers.split("\\r\\n"):
                if line.lower().startswith("content-length:"):
                    content_length = int(line.split(":", 1)[1].strip())
                    if content_length < 0:
                        raise ValueError(f"negative content-length: {content_length}")
                    break
            needed = header_end + 4 + content_length
            if needed > max_request_bytes:
                emit({"event": "error", "message": "peer reset fixture request exceeded 1 MiB"})
                conn.close()
                continue
            while len(buf) < needed:
                chunk = conn.recv(65536)
                if not chunk:
                    break
                buf += chunk
                if len(buf) > max_request_bytes:
                    emit({"event": "error", "message": "peer reset fixture request exceeded 1 MiB"})
                    break
            if len(buf) > max_request_bytes or len(buf) < needed:
                conn.close()
                continue
            emit({"event": "request"})
            conn.sendall(base64.b64decode(action["raw_b64"]))
            conn.close()
        except Exception as exc:
            emit({"event": "error", "message": f"{type(exc).__name__}: {exc}"})
            try:
                conn.close()
            except Exception:
                pass
finally:
    for conn in list(pending_reset):
        try:
            conn.close()
        except Exception:
            pass
    try:
        srv.close()
    except Exception:
        pass
`;

export async function startPeerResetServer(
  actions: readonly PeerResetServerAction[],
): Promise<PeerResetServer> {
  const payload = actions.map((action) =>
    action.kind === "response"
      ? { kind: "response", raw_b64: Buffer.from(action.raw, "utf8").toString("base64") }
      : { kind: action.kind }
  );
  const child: ChildProcess = spawn("python3", ["-u", "-c", PYTHON_SERVER], {
    stdio: ["pipe", "pipe", "pipe"],
  });

  let connections = 0;
  let requests = 0;
  let failure: Error | undefined;
  let stderr = "";
  let stdoutBuf = "";
  let exited = false;
  const stdoutEndPromise = new Promise<void>((resolve) => {
    if (!child.stdout) {
      resolve();
      return;
    }
    child.stdout.once("end", () => resolve());
  });
  const exitPromise = new Promise<void>((resolve) => {
    child.once("exit", () => {
      exited = true;
      resolve();
    });
  });

  const readyPromise = new Promise<number>((resolve, reject) => {
    let settled = false;
    const finish = (err?: Error, port?: number) => {
      if (settled) return;
      settled = true;
      if (err) reject(err);
      else resolve(port!);
    };
    child.once("error", (err) => {
      failure ??= err;
      finish(err);
    });
    child.once("exit", (code, signal) => {
      if (!settled) {
        const err = new Error(
          `peer reset fixture exited before ready (code=${code}, signal=${signal}): ${stderr.trim()}`,
        );
        failure ??= err;
        finish(err);
      }
    });
    child.stderr?.on("data", (chunk: Buffer) => {
      stderr += chunk.toString("utf8");
    });
    child.stdout?.on("data", (chunk: Buffer) => {
      stdoutBuf += chunk.toString("utf8");
      for (;;) {
        const nl = stdoutBuf.indexOf("\n");
        if (nl < 0) break;
        const line = stdoutBuf.slice(0, nl).trim();
        stdoutBuf = stdoutBuf.slice(nl + 1);
        if (!line) continue;
        try {
          const msg = JSON.parse(line) as { event: string; port?: number; message?: string };
          if (msg.event === "ready" && typeof msg.port === "number") {
            finish(undefined, msg.port);
          } else if (msg.event === "connection") {
            connections += 1;
          } else if (msg.event === "request") {
            requests += 1;
          } else if (msg.event === "error") {
            failure ??= new Error(msg.message ?? "peer reset fixture error");
          }
        } catch (err) {
          failure ??= err instanceof Error ? err : new Error(String(err));
        }
      }
    });
  });

  child.stdin?.write(`${JSON.stringify(payload)}\n`);
  const port = await readyPromise;

  return {
    port,
    connections: () => connections,
    requests: () => requests,
    failure: () => failure,
    stop: async () => {
      if (!exited) {
        try {
          child.stdin?.end();
        } catch {
          // Ignore broken pipe if child is already exiting.
        }
        const timer = setTimeout(() => {
          if (!exited) child.kill("SIGTERM");
        }, 1_000);
        try {
          await exitPromise;
        } finally {
          clearTimeout(timer);
        }
      }
      await stdoutEndPromise;
    },
  };
}
