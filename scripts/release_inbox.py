"""Stage one unsigned PGSO handoff in a temporary GitHub draft release.

A dry run uses the release-dry-run workflow. A release uses the release
workflow on a push to main. The draft's tag shows which one it is, and nothing
here publishes a draft.
"""

from __future__ import annotations

import argparse
import hashlib
import http.client
import json
import os
import re
import sys
import time
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import urlsplit

from scripts.pgso import platforms
from scripts.release_handoff import (
    EXTERNAL_TARGETS,
    MAX_HANDOFF_BYTES,
    MAX_MANIFEST_BYTES,
    MAX_NATIVE_TESTS_BYTES,
    MAX_SIG_BYTES,
)
from scripts.zig_imports import display

REPOSITORY = "vercel-labs/fx"
DRY_RUN_WORKFLOW = f"{REPOSITORY}/.github/workflows/release-dry-run.yml@refs/heads/main"
RELEASE_WORKFLOW = f"{REPOSITORY}/.github/workflows/release.yml@refs/heads/main"
WORKFLOW = DRY_RUN_WORKFLOW
WAIT_SECONDS = 3 * 60 * 60
RELEASE_WAIT_SECONDS = 5 * 60 * 60
RECHECK_SECONDS = 30
REQUEST_SECONDS = 30
ASSET_ATTEMPTS = 3
MAX_RESPONSE_BYTES = 1024 * 1024
ASSET_HOSTS = {"release-assets.githubusercontent.com", "objects.githubusercontent.com"}
FILES = ("handoff.json.sig", "handoff.json", "manifest.json", "native-tests.json", "candidate/fx")


def asset_name(target: str, name: str) -> str:
    return target + "-" + name.replace("/", "-")


ASSET_NAMES = {asset_name(target, name) for target in EXTERNAL_TARGETS for name in FILES}


def check_transient_read(status: int) -> None:
    if status in (408, 429) or 500 <= status < 600:
        raise ConnectionError(f"temporary GitHub read failure: HTTP {status}")


def content(response: http.client.HTTPResponse, limit: int) -> bytes:
    check_transient_read(response.status)
    if response.status != 200:
        raise ValueError(f"GitHub download returned HTTP {response.status}")
    length = response.getheader("Content-Length")
    if length is not None and not 0 < int(length) <= limit:
        raise ValueError("invalid release file size")
    data = response.read(limit + 1)
    if not data or len(data) > limit or (length is not None and len(data) != int(length)):
        raise ValueError("empty, incomplete or oversized release file")
    return data


def headers(accept: str) -> dict[str, str]:
    return {"Authorization": "Bearer " + os.environ["GH_TOKEN"], "User-Agent": "fx-release-inbox", "Accept": accept}


def api(method: str, endpoint: str, body: dict | None = None) -> dict | None:
    connection = http.client.HTTPSConnection("api.github.com", timeout=REQUEST_SECONDS)
    try:
        request_headers = headers("application/vnd.github+json")
        request_headers["Content-Type"] = "application/json"
        connection.request(method, f"/repos/{REPOSITORY}/{endpoint}", headers=request_headers,
                           body=json.dumps(body).encode() if body is not None else None)
        with connection.getresponse() as response:
            if method == "GET":
                check_transient_read(response.status)
            if response.status != {"GET": 200, "POST": 201, "DELETE": 204}[method]:
                raise ValueError(f"GitHub {method} returned HTTP {response.status}")
            if method == "DELETE":
                return None
            data = response.read(MAX_RESPONSE_BYTES + 1)
            if len(data) > MAX_RESPONSE_BYTES:
                raise ValueError("draft metadata too large")
            result = json.loads(data)
            if not isinstance(result, dict):
                raise ValueError("invalid draft response")
            return result
    finally:
        connection.close()


def download(asset_id: int, limit: int) -> bytes:
    connection = http.client.HTTPSConnection("api.github.com", timeout=REQUEST_SECONDS)
    try:
        connection.request("GET", f"/repos/{REPOSITORY}/releases/assets/{asset_id}",
                           headers=headers("application/octet-stream"))
        with connection.getresponse() as response:
            if response.status != 302:
                return content(response, limit)
            redirect = urlsplit(response.getheader("Location") or "")
    finally:
        connection.close()
    # Do not forward the workflow token or log the temporary download URL.
    if redirect.scheme != "https" or redirect.netloc not in ASSET_HOSTS or not redirect.path.startswith("/"):
        raise ValueError("unexpected release asset redirect")
    connection = http.client.HTTPSConnection(redirect.netloc, timeout=REQUEST_SECONDS)
    try:
        connection.request("GET", redirect.path + "?" + redirect.query)
        with connection.getresponse() as response:
            return content(response, limit)
    finally:
        connection.close()


def positive(value: object) -> bool:
    return type(value) is int and value > 0


@dataclass(frozen=True)
class Draft:
    name: str
    sha: str
    mode: str = "dry-run"

    @property
    def wait_seconds(self) -> int:
        return RELEASE_WAIT_SECONDS if self.mode == "release" else WAIT_SECONDS

    @classmethod
    def current(cls) -> Draft:
        env = os.environ
        workflow = env["GITHUB_WORKFLOW_REF"]
        run = env["GITHUB_RUN_ID"]
        sha = env["GITHUB_SHA"]
        if (env["GITHUB_REPOSITORY"] != REPOSITORY or env["GITHUB_REF"] != "refs/heads/main"
                or env["GITHUB_RUN_ATTEMPT"] != "1" or not re.fullmatch(r"[1-9][0-9]*", run)
                or not re.fullmatch(r"[0-9a-f]{40}", sha)):
            raise ValueError("expected a new release run on main")
        if workflow == RELEASE_WORKFLOW and env["GITHUB_EVENT_NAME"] == "push":
            return cls(f"fx-staging-release-{run}-1", sha, "release")
        if workflow == DRY_RUN_WORKFLOW and env["GITHUB_EVENT_NAME"] == "workflow_dispatch":
            return cls(f"fx-staging-dry-run-{run}-1", sha, "dry-run")
        raise ValueError("expected a new release dry run or a push of the release workflow on main")

    def validate(self, doc: dict | None, draft_id: int) -> dict[str, dict]:
        if (not doc or not positive(draft_id) or doc.get("id") != draft_id
                or doc.get("draft") is not True or doc.get("prerelease") is not False
                or doc.get("target_commitish") != self.sha or doc.get("tag_name") != self.name
                or doc.get("name") != self.name or doc.get("author", {}).get("login") != "github-actions[bot]"):
            raise ValueError("wrong staging draft, author or commit")
        if doc.get("published_at") is not None:
            raise ValueError("staging draft is already published")
        assets = {}
        for row in doc["assets"]:
            name = row["name"]
            if name not in ASSET_NAMES or name in assets or not positive(row["id"]):
                raise ValueError("unexpected or duplicate draft asset")
            assets[name] = row
        return assets

    def create(self) -> int:
        doc = api("POST", "releases", {"name": self.name, "tag_name": self.name, "target_commitish": self.sha,
                                       "draft": True, "prerelease": False})
        if not doc or self.validate(doc, doc["id"]):
            raise ValueError("expected a new empty staging draft")
        return doc["id"]

    def discard(self, draft_id: int) -> None:
        endpoint = f"releases/{draft_id}"
        assets = self.validate(api("GET", endpoint), draft_id)
        if assets.keys() != ASSET_NAMES or any(row["state"] != "uploaded" for row in assets.values()):
            raise ValueError("refusing to discard an incomplete draft")
        api("DELETE", endpoint)

    def receive(self, draft_id: int, target: str, folder: Path) -> None:
        assets: dict[str, dict] = {}

        def fetch(name: str, limit: int) -> bytes | None:
            key = asset_name(target, name)
            if name == "handoff.json.sig":
                try:
                    draft = api("GET", f"releases/{draft_id}")
                except (OSError, http.client.HTTPException):
                    return None
                assets.clear()
                assets.update(self.validate(draft, draft_id))
                if key not in assets or assets[key]["state"] == "starter":
                    return None
            row = assets.get(key)
            if not row or row["state"] != "uploaded" or not positive(row["size"]) or row["size"] > limit:
                raise ValueError(f"invalid draft asset: {key}")
            # The signature uses the outer deadline. Restart later downloads at
            # byte zero with the same asset ID, never by looking up a name again.
            for attempt in range(ASSET_ATTEMPTS):
                try:
                    data = download(row["id"], row["size"])
                    break
                except (OSError, http.client.HTTPException):
                    if name == "handoff.json.sig":
                        return None
                    if attempt + 1 == ASSET_ATTEMPTS:
                        raise
                    time.sleep(2**attempt)
            if len(data) != row["size"] or "sha256:" + hashlib.sha256(data).hexdigest() != row["digest"]:
                raise ValueError(f"draft asset digest mismatch: {key}")
            return data

        receive(folder, fetch, timeout=self.wait_seconds, target=target)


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


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    operations = parser.add_subparsers(dest="op", required=True)
    operations.add_parser("create")
    fetch = operations.add_parser("receive")
    fetch.add_argument("--target", choices=EXTERNAL_TARGETS, required=True)
    fetch.add_argument("--input-dir", type=Path, required=True)
    operations.add_parser("discard")
    args = parser.parse_args()
    draft = Draft.current()
    if args.op == "create":
        draft_id = draft.create()
        with Path(os.environ["GITHUB_OUTPUT"]).open("a", encoding="utf-8") as stream:
            print(f"draft-id={draft_id}", file=stream)
        print(f"Created {draft.mode} staging draft {draft_id} ({draft.name}) for {draft.sha}")
        return
    if not re.fullmatch(r"[1-9][0-9]*", os.environ["DRAFT_ID"]):
        raise ValueError("invalid draft ID")
    draft_id = int(os.environ["DRAFT_ID"])
    if args.op == "discard":
        draft.discard(draft_id)
    else:
        print(f"Waiting for {args.target} in staging draft {draft_id}", flush=True)
        draft.receive(draft_id, args.target, args.input_dir)


if __name__ == "__main__":
    try:
        main()
    except (KeyError, OSError, ValueError, http.client.HTTPException) as error:
        sys.exit(f"release_inbox: {display(str(error))}")
