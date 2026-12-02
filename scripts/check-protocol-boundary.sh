#!/usr/bin/env bash
# src/protocol/ holds the ACP v1 and sh.fx message types and the JSON-RPC
# codec. Clients in other repositories build it as the `protocol` module of
# build.zig without the rest of fx, so its files import only std, builtin, and
# each other. scripts/check_protocol_boundary.py reads every import under
# src/protocol/ and names each one that reaches out.

set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
cd "$repo_root"

exec python3 -m scripts.check_protocol_boundary
