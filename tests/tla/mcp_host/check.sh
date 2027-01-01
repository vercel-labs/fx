#!/bin/sh
# Model-check the fx MCP host models (src/core/mcp_host/,
# src/core/app/app_mcp_runtime.zig, src/builtins/mcp.zig,
# src/core/hosts/native_keychain.zig, and src/core/shared/net_connect.zig, the TCP
# connect of the MCP host's HTTP servers) with TLC. Connect.tla sits here, and not
# in a folder named after the module, because only the MCP CI jobs run this folder's
# models, and the driver that runs fx's MCP HTTP connects (../drivers/mcp_host/connect.test.ts)
# is here.
#
# catalog.json lists each model's smoke and stress configs, its planted bugs
# (<Module>.mutants.json), and its findings configs: properties stated for
# users that the model of the code is known to break. ../drivers/mcp_host/model.ts
# runs them all and requires each verdict. Pass --model <Module> to run one.
#
# The tests that drive the real fx binary and have TLC check each trace:
#   bun test ../drivers/mcp_host/
#
# Needs Java 11+, Bun, and tla2tools.jar, as ../README.md describes.
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# A new private folder per run, so nothing planted in the temp folder can
# redirect the gate's output.
out="$(mktemp -d "${TMPDIR:-/tmp}/fx-tla-mcp_host.XXXXXX")"
exec bun ../drivers/mcp_host/model.ts "$out" "$@"
