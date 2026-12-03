#!/usr/bin/env bash
# src/protocol/ holds the ACP v1 and sh.fx message types and the JSON-RPC
# codec. Clients in other repositories build it as the `protocol` module of
# build.zig without the rest of fx, so its files import only std, builtin, and
# each other, and never src/protocol/libfx/. That folder turns libfx's events
# into messages for the fx host and the bindings, so it imports only
# src/libfx/lib.zig, the rest of src/protocol/, std and builtin, and lib.zig
# never reaches it. scripts/check_protocol_boundary.py reads every import and
# names each one that breaks a rule.

set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
cd "$repo_root"

exec python3 -m scripts.check_protocol_boundary
