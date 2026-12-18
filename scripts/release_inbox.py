"""Fetch a run's private build files without executing them or authorizing release."""

from __future__ import annotations

import argparse
import base64
import hmac
import http.client
import json
import os
import re
import sys
import time
from collections.abc import Callable
from pathlib import Path
from urllib.parse import urlencode

from scripts.pgso import platforms
from scripts.release_handoff import (
    ALLOWED_MODES,
    EXTERNAL_TARGETS,
    MAX_HANDOFF_BYTES,
    MAX_MANIFEST_BYTES,
    MAX_NATIVE_TESTS_BYTES,
    MAX_SIG_BYTES,
)
from scripts.zig_imports import display

WAIT_SECONDS = 3 * 60 * 60
RECHECK_SECONDS = 30
REQUEST_SECONDS = 30
MAX_READ_ACCESS_MS = 6 * 60 * 60 * 1000


def store_host(store: str) -> str:
    if not re.fullmatch(r"store_[a-zA-Z0-9]{1,63}", store):
        raise ValueError("expected a private Blob store ID")
    return store[6:].lower() + ".private.blob.vercel-storage.com"


def content(response: http.client.HTTPResponse, limit: int) -> bytes | None:
    if response.status == 404:
        return None
    if response.status != 200:
        raise ValueError(f"private inbox returned HTTP {response.status}")
    length = response.getheader("Content-Length")
    if length is not None and not 0 < int(length) <= limit:
        raise ValueError("invalid release file size")
    data = response.read(limit + 1)
    if not data or len(data) > limit or (length is not None and len(data) != int(length)):
        raise ValueError("empty, incomplete or oversized release file")
    return data


def signed_get(path: str, store: str, token: str) -> str:
    # Match @vercel/blob presignUrl for a GET at the delegation's own expiry.
    try:
        access = json.loads(token)
        delegation = access["delegationToken"]
        key = access["clientSigningToken"]
        if not re.fullmatch(r"[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+", delegation) or not key:
            raise ValueError
        scope = json.loads(base64.urlsafe_b64decode(delegation.split(".")[0] + "==="))
        if scope["storeId"] != store or scope["operations"] != ["get"]:
            raise ValueError
        if not 0 < scope["validUntil"] - time.time() * 1000 <= MAX_READ_ACCESS_MS:
            raise ValueError
        key_bytes = key.encode("ascii")
    except (AttributeError, KeyError, RecursionError, TypeError, ValueError, OverflowError):
        raise ValueError("invalid dry-run read access") from None
    canonical = f"operation=get\npathname={path.removeprefix('/')}".encode()
    signature = base64.urlsafe_b64encode(hmac.digest(key_bytes, canonical, "sha256")).rstrip(b"=")
    return path + "?" + urlencode({"cache": "0", "vercel-blob-delegation": delegation, "vercel-blob-signature": signature})


def download(host: str, path: str, limit: int) -> bytes | None:
    for attempt in range(3):
        connection = http.client.HTTPSConnection(host, timeout=REQUEST_SECONDS)
        try:
            connection.request("GET", path)
            with connection.getresponse() as response:
                if response.status not in (408, 429, 500, 502, 503, 504):
                    return content(response, limit)
        except (http.client.HTTPException, OSError):
            # A GET can restart at byte zero. Never combine partial bodies.
            pass
        finally:
            connection.close()
        if attempt < 2:
            time.sleep(2**attempt)
    raise ValueError("private inbox unavailable")


def receive(
    folder: Path,
    fetch: Callable[[str, int], bytes | None],
    *,
    timeout: int,
    target: str = "x86_64-linux",
) -> None:
    # The producer uploads the signature last. A missing file after that is a broken transfer.
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        signature = fetch("handoff.json.sig", MAX_SIG_BYTES)
        if signature is not None:
            break
        time.sleep(max(0, min(RECHECK_SECONDS, deadline - time.monotonic())))
    else:
        raise TimeoutError(f"timed out waiting for {target} handoff")

    folder.mkdir(mode=0o700)
    (folder / "candidate").mkdir(mode=0o700)
    for name, limit in (
        ("handoff.json", MAX_HANDOFF_BYTES),
        ("manifest.json", MAX_MANIFEST_BYTES),
        ("native-tests.json", MAX_NATIVE_TESTS_BYTES),
        ("candidate/fx", int(platforms.for_target(target).SIZE_CEILING_MIB * 1024 * 1024)),
    ):
        data = fetch(name, limit)
        if data is None:
            raise ValueError(f"missing {name} in {target} handoff")
        with (folder / name).open("xb") as stream:
            stream.write(data)
    (folder / "handoff.json.sig").write_bytes(signature)


def prefix(mode: str, target: str, run: str, attempt: str, commit: str) -> str:
    if mode not in ALLOWED_MODES or target not in EXTERNAL_TARGETS:
        raise ValueError("invalid handoff mode or target")
    if not re.fullmatch(r"[1-9][0-9]*", run) or attempt != "1":
        raise ValueError("invalid run ID or attempt")
    if not re.fullmatch(r"[a-f0-9]{40}", commit):
        raise ValueError("expected full commit SHA")
    return f"/fx-handoff/v1/{mode}/{run}/{attempt}/{commit}/{target}/"


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--target", choices=EXTERNAL_TARGETS, required=True)
    parser.add_argument("--mode", choices=ALLOWED_MODES, required=True)
    parser.add_argument("--input-dir", type=Path, required=True)
    args = parser.parse_args()
    store = os.environ.get("INBOX_STORE", "")
    host = store_host(store)
    token = os.environ.get("INBOX_TOKEN", "")
    path = prefix(
        args.mode,
        args.target,
        os.environ["GITHUB_RUN_ID"],
        os.environ["GITHUB_RUN_ATTEMPT"],
        os.environ["GITHUB_SHA"],
    )

    def fetch(name: str, limit: int) -> bytes | None:
        return download(host, signed_get(path + name, store, token), limit)

    print(f"Waiting for {args.target} in run {os.environ['GITHUB_RUN_ID']}", flush=True)
    receive(args.input_dir, fetch, timeout=WAIT_SECONDS, target=args.target)


if __name__ == "__main__":
    try:
        main()
    except (KeyError, OSError, ValueError) as error:
        sys.exit(f"release_inbox: {display(str(error))}")
