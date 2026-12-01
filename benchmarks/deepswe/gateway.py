"""Run fx against a loopback fixture or the task's restricted Gateway route."""

import base64
import ctypes
import http.client
import http.server
import json
import os
from pathlib import Path
import signal
import ssl
import subprocess
import sys
import threading
from urllib.parse import unquote, urlsplit

GATEWAY_HOST = "ai-gateway.vercel.sh"
CHAT_PATH = "/v4/ai/language-model"
MODELS_PATH = "/coding-agent/v1/models"
CREDITS_PATH = "/coding-agent/v1/credits"
SMOKE_MODEL = "example/deepswe-smoke"
SMOKE_REPLY = "Offline DeepSWE smoke; no changes made."
SMOKE_TIMEOUT_SECONDS = 60
KEY_FD_ENV = "FX_DEEPSWE_KEY_FD"
PLACEHOLDER_KEY = "deepswe-loopback"
MAX_BODY_BYTES = 64 * 1024 * 1024
UPSTREAM_IDLE_TIMEOUT_SECONDS = 180


def gateway_connection(proxy_url, tls):
    proxy = urlsplit(proxy_url)
    if (
        proxy.scheme != "http"
        or proxy.hostname != "pier-egress-proxy"
        or proxy.port != 8080
        or proxy.username != "agent"
        or not proxy.password
        or proxy.path or proxy.query or proxy.fragment
    ):
        raise RuntimeError("Expected Pier's restricted Docker proxy")
    auth = base64.b64encode(f"agent:{unquote(proxy.password)}".encode()).decode()
    conn = http.client.HTTPSConnection(
        "pier-egress-proxy", 8080, timeout=UPSTREAM_IDLE_TIMEOUT_SECONDS, context=tls,
    )
    conn.set_tunnel(GATEWAY_HOST, 443, headers={"Proxy-Authorization": f"Basic {auth}"})
    return conn


def fixture_response(method, path, model):
    if method == "POST" and path == CHAT_PATH:
        events = [
            {"type": "text-delta", "id": "answer", "delta": SMOKE_REPLY},
            {"type": "finish", "finishReason": {"unified": "stop", "raw": "stop"}},
        ]
        return "text/event-stream", ("".join(f"data: {json.dumps(e)}\n\n" for e in events) + "data: [DONE]\n\n").encode()
    models = [{"id": model, "type": "language", "tags": ["tool-use"], "context_window": 128000}]
    return "application/json", json.dumps({"data": models} if path == MODELS_PATH else {}).encode()


def handler_for(model, scored, proxy_url, gateway_key, tls):
    class Handler(http.server.BaseHTTPRequestHandler):
        requests = 0

        def log_message(self, *_):
            pass  # Requests and responses can contain prompts or credentials.

        def handle_request(self):
            is_chat = self.command == "POST" and self.path == CHAT_PATH
            if not (is_chat or (self.command == "GET" and self.path in (MODELS_PATH, CREDITS_PATH))):
                self.send_error(404)
                return
            if self.headers.get("Authorization") != f"Bearer {PLACEHOLDER_KEY}":
                self.send_error(401)
                return
            length = int(self.headers.get("Content-Length", "0"))
            if (is_chat and not 0 < length <= MAX_BODY_BYTES) or (not is_chat and length != 0):
                self.send_error(413)
                return
            self.connection.settimeout(30)
            body = self.rfile.read(length)
            if len(body) != length:
                self.send_error(400)
                return
            if not scored:
                if is_chat:
                    type(self).requests += 1
                content_type, payload = fixture_response(self.command, self.path, model)
                self.send_response(200)
                self.send_header("Content-Type", content_type)
                # Use the same close-delimited streaming envelope as the relay.
                self.end_headers()
                self.wfile.write(payload)
                return

            headers = {"Authorization": f"Bearer {gateway_key}", "Accept-Encoding": "identity"}
            for name in (
                "User-Agent", "Content-Type", "Accept", "ai-gateway-protocol-version",
                "ai-language-model-specification-version", "ai-language-model-streaming",
                "x-vercel-gateway-extended-time",
            ):
                if name in self.headers:
                    headers[name] = self.headers[name]
            if is_chat:
                if self.headers.get("ai-language-model-id") != model:
                    self.send_error(403, "Only the selected model is enabled")
                    return
                headers["ai-language-model-id"] = model
            conn = gateway_connection(proxy_url, tls)
            try:
                conn.request(self.command, self.path, body if is_chat else None, headers)
                with conn.getresponse() as response:
                    # Do not follow redirects or forward upstream error bodies.
                    self.send_response(response.status)
                    for name in ("Content-Type", "Content-Encoding", "Retry-After", "x-vercel-ai-gateway-model", "x-vercel-ai-gateway-model-id"):
                        if name in response.headers:
                            self.send_header(name, response.headers[name])
                    self.end_headers()
                    if 200 <= response.status < 300:
                        while chunk := response.read1(65536):
                            self.wfile.write(chunk)
            finally:
                conn.close()

        def do_POST(self):
            try:
                self.handle_request()
            except (OSError, ValueError, http.client.HTTPException):
                self.close_connection = True

        do_GET = do_POST

    return Handler


def run_fx(*, binary, cwd, home, instruction, model, scored, timeout_seconds, proxy_url=None, gateway_key=None):
    tls = None
    if scored:
        if not proxy_url or not gateway_key:
            raise RuntimeError("Scored fx requires the Pier proxy and an AI Gateway key")
        # Load the image's trust store before fx and its tools start. No
        # connection is opened until a request reaches the loopback server.
        tls = ssl.create_default_context()
        gateway_connection(proxy_url, tls).close()
    home.mkdir(mode=0o700)
    env = {
        "PATH": os.environ.get("PATH", os.defpath), "HOME": str(home), "NO_COLOR": "1",
        "FX_AUTO_UPGRADE": "0", "FX_DISABLE_KEYCHAIN": "1", "AI_GATEWAY_API_KEY": PLACEHOLDER_KEY,
        "FX_REVIEW_MODEL": model,
    }
    if scored:
        # Keep the official image's preloaded Go dependencies after changing HOME.
        env["GOMODCACHE"] = subprocess.check_output(
            ["go", "env", "GOMODCACHE"], cwd=cwd, timeout=10, text=True,
            env={**os.environ, "GOTOOLCHAIN": "local"},
        ).strip()
        env.update(GOTOOLCHAIN="local", GOPROXY="off")
        for kind in ("AUTHOR", "COMMITTER"):
            env[f"GIT_{kind}_NAME"] = "DeepSWE evaluation"
            env[f"GIT_{kind}_EMAIL"] = "deepswe@example.com"

    handler = handler_for(model, scored, proxy_url, gateway_key, tls)
    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler) as server:
        base_url = f"http://127.0.0.1:{server.server_port}"
        env.update(FX_GATEWAY_BASE_URL=base_url, FX_GATEWAY_CHAT_URL=base_url + CHAT_PATH)
        thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
        thread.start()
        try:
            output = subprocess.DEVNULL if scored else subprocess.PIPE
            with subprocess.Popen(
                [str(binary), "ask", "--provider", "gateway", "--model", model, "--auto", "--json", "--no-save"],
                cwd=cwd, env=env, stdin=subprocess.PIPE, stdout=output,
                stderr=output, start_new_session=True,
            ) as child:
                try:
                    out, err = child.communicate(instruction, timeout=timeout_seconds)
                finally:
                    if child.returncode is None:
                        try:
                            os.killpg(child.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
        finally:
            server.shutdown()
            thread.join()
    result = {"fx_exit": child.returncode}
    if not scored:
        result.update(
            stderr_bytes=len(err), fixture_requests=handler.requests,
            fixture_reply_ok=(child.returncode == 0 and json.loads(out).get("final_output") == SMOKE_REPLY),
        )
    return result


if __name__ == "__main__":
    binary, home, instruction_path, model, mode, seconds = sys.argv[1:]
    try:
        upstream = {}
        if mode == "scored":
            # Keep the key out of argv and files. Linux also denies access to
            # this process's memory to ordinary same-UID sandbox processes.
            pr_set_dumpable = 4
            if ctypes.CDLL(None).prctl(pr_set_dumpable, 0, 0, 0, 0) != 0:
                raise RuntimeError("Could not protect the Gateway bridge process")
            upstream = json.loads(sys.stdin.buffer.readline())
            sys.stdin.close()
        print(json.dumps(run_fx(
            binary=Path(binary), cwd=Path.cwd(), home=Path(home),
            instruction=Path(instruction_path).read_bytes(), model=model,
            scored=mode == "scored", timeout_seconds=int(seconds), **upstream,
        )))
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError):
        sys.exit("fx invocation or restricted Gateway setup failed")
