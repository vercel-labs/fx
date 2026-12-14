#!/bin/sh
# fx sandbox provider for "__PROVIDER_NAME__"
# Speaks the fx sandbox protocol (newline-delimited JSON-RPC 2.0 over stdin/stdout).
#
# ==============================================================================
# AGENT & DEVELOPER GUIDE — HOW TO WIRE UP THIS PROVIDER
# ==============================================================================
#
# Follow these steps in order:
#
# 1. Read the company's CLI documentation (for example `<cli> --help`,
#    subcommand help, auth/login docs, flags, and exit codes), or plan the
#    local folder layout if building a local provider.
#
# 2. Fill in the 8 required handler functions marked TODO below:
#      - provider_auth_status  (auth/status: signed in & ready check)
#      - provider_create       (sandbox/create: create a sandbox; return 17 if duplicate)
#      - provider_exec         (sandbox/exec: run command argv with env & cwd, stream live)
#      - provider_kill         (sandbox/kill: stop running exec & its process group)
#      - provider_upload       (fs/upload: copy local file -> remote path, byte-for-byte)
#      - provider_download     (fs/download: copy remote path -> local file, byte-for-byte)
#      - provider_list         (sandbox/list: print "name<TAB>status" lines for prefix)
#      - provider_remove       (sandbox/remove: remove sandbox; succeed if already gone)
#    Only add optional features ("extend", "shell", "snapshot", "setup") to
#    PROVIDER_FEATURES if you also implement their optional handler functions.
#    Leave the JSON-RPC 2.0 protocol engine at the bottom untouched.
#
# 3. API KEYS & SECRETS RULE (MANDATORY):
#    - NEVER put API keys, tokens, or credentials into this script or into
#      ~/.fx/sandbox/config.json.
#    - Keys stay in the company's own CLI login (e.g. `<cli> login`) or in the
#      person's own environment. fx strips model API keys before starting this
#      program, while keeping the provider's own environment variables intact.
#
# 4. Run the conformance suite until every required check passes:
#      fx sandbox provider test __PROVIDER_NAME__
#    Wait for "11 of 11 required checks pass" (exit 0). Fix any failing check
#    and re-run until all 11 required checks pass.
#
# 5. Ask the person BEFORE changing ~/.fx/sandbox/config.json.
#    Only after the person says yes, set:
#      "provider": "__PROVIDER_NAME__"
#    in ~/.fx/sandbox/config.json.
#
# Protocol notes (POSIX sh + POSIX awk, zero extra installs):
# - Incoming JSON-RPC requests are parsed by an embedded strict POSIX awk
#   parser (no jq or python3 required). Frames must be compact single-line
#   JSON <= 1 MiB, and \u0000 inside JSON strings is rejected (-32602).
# - exec/output streams UTF-8 lines live; binary file transfers use raw
#   fs/upload and fs/download so arbitrary bytes round-trip intact.
# ==============================================================================

set -u

PROVIDER_NAME="__PROVIDER_NAME__"
PROVIDER_VERSION="0.1.0"
# TODO: Set the company's CLI executable name (or leave overridable via env).
PROVIDER_CLI="${FX_SANDBOX_PROVIDER_CLI:-__PROVIDER_NAME__}"
# Space-separated optional features you implement: extend shell snapshot setup
PROVIDER_FEATURES=""

# Request variables populated per JSON-RPC frame by parse_request_to_file.
REQ_ID=""
REQ_METHOD=""
PARSE_CODE=""
PARSE_ERR=""
P_SANDBOX=""
P_NAME=""
P_CWD=""
P_SNAPSHOT=""
P_TIMEOUT_MINUTES=""
P_VCPUS=""
P_EXEC_ID=""
P_GRACE_MS=""
P_LOCAL_PATH=""
P_REMOTE_PATH=""
P_PREFIX=""
P_INCLUDE_STOPPED=""
P_DELETE_ORPHAN=""
FX_EXEC_ENV_COUNT=0
P_NAMES_COUNT=0

# ------------------------------------------------------------------------------
# Required provider handlers (TODO: adapt these 8 functions to your CLI)
# ------------------------------------------------------------------------------

# 1. auth/status
# Set AUTH_SIGNED_IN ("true"|"false"), AUTH_READY ("true"|"false"),
# AUTH_ACCOUNT, AUTH_LOGIN_HINT, and AUTH_SETUP_HINT.
# Never embed API keys here; rely on the CLI's own login or user env.
provider_auth_status() {
  AUTH_SIGNED_IN="false"
  AUTH_READY="false"
  AUTH_ACCOUNT=""
  AUTH_LOGIN_HINT="Run: $PROVIDER_CLI login"
  AUTH_SETUP_HINT=""

  # TODO: Replace with your CLI's sign-in / whoami check.
  if acct=$("$PROVIDER_CLI" auth status 2>/dev/null); then
    AUTH_SIGNED_IN="true"
    AUTH_READY="true"
    AUTH_ACCOUNT=$(printf '%s' "$acct" | head -n 1)
    AUTH_LOGIN_HINT=""
  fi
}

# 2. sandbox/create
# Args: $1=box_name $2=timeout_minutes $3=snapshot_id(optional) $4=vcpus(optional)
# Return codes:
#   0  = created (set CREATE_WORKDIR if known, default "/work")
#   17 = sandbox already exists (maps to JSON-RPC -32010 ALREADY_EXISTS)
#   18 = base snapshot not found (maps to JSON-RPC -32011 SNAPSHOT_NOT_FOUND)
#   other non-zero = error (write message to stderr)
provider_create() {
  box_name="$1"
  timeout_min="$2"
  snapshot_id="$3"
  vcpus="$4"
  CREATE_WORKDIR="/work"

  # TODO: Replace with your CLI's sandbox creation command.
  set -- sandbox create "$box_name"
  if [ -n "$timeout_min" ]; then
    set -- "$@" --timeout "$timeout_min"
  fi
  if [ -n "$snapshot_id" ]; then
    set -- "$@" --snapshot "$snapshot_id"
  fi
  if [ -n "$vcpus" ]; then
    set -- "$@" --vcpus "$vcpus"
  fi
  err_out=$("$PROVIDER_CLI" "$@" 2>&1)
  rc=$?
  if [ "$rc" -eq 0 ]; then
    return 0
  fi
  if [ "$rc" -eq 17 ]; then
    printf '%s\n' "$err_out" >&2
    return 17
  fi
  case "$err_out" in
    *"already exists"*|*"Already exists"*|*"ALREADY_EXISTS"*)
      printf '%s\n' "$err_out" >&2
      return 17
      ;;
    *"snapshot"*"not found"*|*"Snapshot"*"not found"*|*"SNAPSHOT_NOT_FOUND"*)
      printf '%s\n' "$err_out" >&2
      return 18
      ;;
  esac
  printf '%s\n' "$err_out" >&2
  return 1
}

# 3. sandbox/exec
# Args: $1=box_name $2=workdir(optional) $3..=command argv
# Forwarded env vars are in FX_EXEC_ENV_COUNT and FX_EXEC_ENV_KEY_<i> / FX_EXEC_ENV_VAL_<i>.
# Write command stdout to fd 1 and stderr to fd 2; exit/return the command's exit code.
# Use `exec` for the final command so provider_kill can terminate its process group.
provider_exec() {
  box_name="$1"
  workdir="$2"
  shift 2

  # TODO: Replace with your CLI's exec command.
  set -- -- "$@"
  i="${FX_EXEC_ENV_COUNT:-0}"
  k=""
  v=""
  while [ "$i" -gt 0 ]; do
    i=$((i - 1))
    eval "k=\$FX_EXEC_ENV_KEY_$i"
    eval "v=\$FX_EXEC_ENV_VAL_$i"
    set -- --env "$k=$v" "$@"
  done
  if [ -n "$workdir" ]; then
    set -- --cwd "$workdir" "$@"
  fi
  exec "$PROVIDER_CLI" sandbox exec "$box_name" "$@"
}

# 4. sandbox/kill
# Args: $1=box_name $2=exec_id $3=target_spec ("pgrp:<id>" or "pid:<id>") $4=grace_ms
# Terminate the running command and every process it spawned.
# Return 0 only when termination is confirmed.
provider_kill() {
  box_name="$1"
  exec_id="$2"
  target_spec="$3"
  grace_ms="$4"
  : "$box_name" "$exec_id"

  # TODO: If your remote CLI does not stop the remote process when the local
  # CLI process receives SIGTERM, also invoke your CLI's remote kill command here.
  if [ -z "$target_spec" ]; then
    return 0
  fi
  case "$target_spec" in
    pgrp:*)
      kind="pgrp"
      tid="${target_spec#pgrp:}"
      ;;
    pid:*)
      kind="pid"
      tid="${target_spec#pid:}"
      ;;
    *)
      kind="pgrp"
      tid="$target_spec"
      ;;
  esac
  if [ -z "$tid" ] || [ "$tid" -le 1 ] 2>/dev/null; then
    return 0
  fi
  if [ "$kind" = "pgrp" ]; then
    kill_target="-$tid"
  else
    kill_target="$tid"
  fi
  kill -TERM "$kill_target" 2>/dev/null || true

  waited=0
  limit="${grace_ms:-3000}"
  if [ "$limit" -gt 3000 ] 2>/dev/null; then
    limit=3000
  fi
  while kill -0 "$kill_target" 2>/dev/null; do
    if [ "$waited" -ge "$limit" ]; then
      break
    fi
    sleep 0.05 2>/dev/null || sleep 1
    waited=$((waited + 50))
  done
  if kill -0 "$kill_target" 2>/dev/null; then
    kill -KILL "$kill_target" 2>/dev/null || true
    sleep 0.05 2>/dev/null || sleep 1
  fi
  if kill -0 "$kill_target" 2>/dev/null; then
    return 1
  fi
  # Without setsid/perl, only the direct child was signaled; cannot confirm grandchildren died.
  if [ "$kind" = "pid" ]; then
    return 1
  fi
  return 0
}

# 5. fs/upload
# Args: $1=box_name $2=local_path $3=remote_path
# Copy raw bytes from local_path into remote_path inside box_name.
provider_upload() {
  box_name="$1"
  local_path="$2"
  remote_path="$3"

  # TODO: Replace with your CLI's file upload command.
  "$PROVIDER_CLI" sandbox upload "$box_name" "$local_path" "$remote_path" >/dev/null
}

# 6. fs/download
# Args: $1=box_name $2=remote_path $3=local_path
# Copy raw bytes from remote_path inside box_name to local_path.
provider_download() {
  box_name="$1"
  remote_path="$2"
  local_path="$3"

  # TODO: Replace with your CLI's file download command.
  "$PROVIDER_CLI" sandbox download "$box_name" "$remote_path" "$local_path" >/dev/null
}

# 7. sandbox/list
# Args: $1=prefix $2=include_stopped("true"|"false")
# Print one line per sandbox to stdout: "<name><TAB><status>"
# where <status> is "running", "stopped", or "unknown".
provider_list() {
  prefix="$1"
  include_stopped="$2"
  : "$include_stopped"

  # TODO: Replace with your CLI's list command and format as "<name>\t<status>".
  "$PROVIDER_CLI" sandbox list --prefix "$prefix"
}

# 8. sandbox/remove
# Args: $1=box_name $2=delete_orphan_snapshots("true"|"false")
# Must be idempotent: return 0 if the sandbox is already gone.
provider_remove() {
  box_name="$1"
  delete_orphan="$2"
  : "$delete_orphan"

  # TODO: Replace with your CLI's remove command.
  "$PROVIDER_CLI" sandbox remove "$box_name" >/dev/null
}

# ------------------------------------------------------------------------------
# Internal child entrypoint (runs provider_exec in its own process group)
# ------------------------------------------------------------------------------

if [ "${1:-}" = "--fx-exec-child" ]; then
  run_dir="${2:-}"
  if [ -z "$run_dir" ] || [ ! -f "$run_dir/req.sh" ]; then
    exit 125
  fi
  # shellcheck disable=SC1091
  . "$run_dir/req.sh"
  provider_exec "$P_SANDBOX" "$P_CWD" "$@"
  exit $?
fi

# ------------------------------------------------------------------------------
# JSON-RPC 2.0 protocol engine (do not edit unless changing protocol behavior)
# ------------------------------------------------------------------------------

TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/fx-provider-${PROVIDER_NAME}.XXXXXX") || exit 1
chmod 700 "$TMP_ROOT"
LOCK_DIR="$TMP_ROOT/stdout.lock"
RUNS_DIR="$TMP_ROOT/runs"
mkdir -p "$RUNS_DIR"

CR=$(printf '\r')
CTRL_BYTES=$(printf '\001\002\003\004\005\006\007\010\011\012\013\014\015\016\017\020\021\022\023\024\025\026\027\030\031\032\033\034\035\036\037')
CLEANED_UP=0

cleanup_all() {
  [ "$CLEANED_UP" -eq 1 ] && return 0
  CLEANED_UP=1
  for pf in "$RUNS_DIR"/*.pgid; do
    [ -f "$pf" ] || continue
    spec=$(cat "$pf" 2>/dev/null)
    case "$spec" in
      pgrp:*)
        p="${spec#pgrp:}"
        if [ -n "$p" ] && [ "$p" -gt 1 ] 2>/dev/null; then
          kill -TERM -"$p" 2>/dev/null || true
          kill -KILL -"$p" 2>/dev/null || true
        fi
        ;;
      pid:*)
        p="${spec#pid:}"
        if [ -n "$p" ] && [ "$p" -gt 1 ] 2>/dev/null; then
          kill -TERM "$p" 2>/dev/null || true
          kill -KILL "$p" 2>/dev/null || true
        fi
        ;;
    esac
  done
  for wf in "$RUNS_DIR"/*.wpid; do
    [ -f "$wf" ] || continue
    w=$(cat "$wf" 2>/dev/null)
    if [ -n "$w" ] && [ "$w" -gt 1 ] 2>/dev/null; then
      kill -TERM "$w" 2>/dev/null || true
      kill -KILL "$w" 2>/dev/null || true
    fi
  done
  rm -rf -- "$TMP_ROOT"
}

trap cleanup_all EXIT
trap 'cleanup_all; exit 143' HUP INT TERM

write_frame() {
  frame="$1"
  # POSIX guarantees pipe writes <= PIPE_BUF (4096 B) are atomic without external lock forks.
  if [ "${#frame}" -le 3800 ]; then
    printf '%s\n' "$frame"
    return
  fi
  tries=0
  while ! mkdir "$LOCK_DIR" 2>/dev/null; do
    tries=$((tries + 1))
    if [ "$tries" -gt 200 ]; then
      break
    fi
    sleep 0.01 2>/dev/null || true
  done
  printf '%s\n' "$frame"
  rmdir "$LOCK_DIR" 2>/dev/null || true
}

# JSON-escapes a short string via fast ASCII path or stdin-fed POSIX awk (no ARGV E2BIG).
json_quote() {
  s="$1"
  case "$s" in
    ""|*[!A-Za-z0-9_./:@+=,\ -]*)
      printf '%s' "$s" | LC_ALL=C awk '
      function escape_str(str,    out, n, i, start, c, code) {
        out = ""
        n = length(str)
        start = 1
        for (i = 1; i <= n; i++) {
          c = substr(str, i, 1)
          if (c == "\"" || c == "\\" || index(ctrl, c) > 0) {
            if (i > start) out = out substr(str, start, i - start)
            if (c == "\"") out = out "\\\""
            else if (c == "\\") out = out "\\\\"
            else if (c == "\n") out = out "\\n"
            else if (c == "\r") out = out "\\r"
            else if (c == "\t") out = out "\\t"
            else if (c == "\b") out = out "\\b"
            else if (c == "\f") out = out "\\f"
            else {
              code = index(ctrl, c)
              out = out sprintf("\\u%04x", code)
            }
            start = i + 1
          }
        }
        if (start <= n) out = out substr(str, start)
        return out
      }
      BEGIN {
        ctrl = ARGV[1]
        ARGV[1] = ""
        ARGC = 1
        buf = ""
        first = 1
      }
      {
        if (!first) buf = buf "\n"
        buf = buf $0
        first = 0
      }
      END {
        printf "\"%s\"", escape_str(buf)
      }' "$CTRL_BYTES"
      ;;
    *)
      printf '"%s"' "$s"
      ;;
  esac
}

send_result() {
  id="$1"
  result_json="$2"
  write_frame "{\"jsonrpc\":\"2.0\",\"id\":${id},\"result\":${result_json}}"
}

send_error() {
  id="$1"
  code="$2"
  msg="$3"
  qmsg=$(json_quote "$msg")
  write_frame "{\"jsonrpc\":\"2.0\",\"id\":${id},\"error\":{\"code\":${code},\"message\":${qmsg}}}"
}

emit_output_line() {
  id="$1"
  stream="$2"
  chunk="$3"
  nl_esc="$4"
  # Fast path: short safe ASCII line emits with zero forks and atomic PIPE_BUF write.
  if [ "${#chunk}" -le 1500 ]; then
    case "$chunk" in
      "")
        if [ -n "$nl_esc" ]; then
          printf '{"jsonrpc":"2.0","method":"exec/output","params":{"id":%s,"stream":"%s","data":"%s"}}\n' "$id" "$stream" "$nl_esc"
        fi
        return
        ;;
      *[!A-Za-z0-9_./:@+=,\ -]*)
        ;;
      *)
        printf '{"jsonrpc":"2.0","method":"exec/output","params":{"id":%s,"stream":"%s","data":"%s%s"}}\n' "$id" "$stream" "$chunk" "$nl_esc"
        return
        ;;
    esac
  fi
  # Slow / large-line path: read chunk from stdin in awk (avoids Linux 128 KiB MAX_ARG_STRLEN)
  # and emit <= 3500-byte JSON frames (< 4096 B PIPE_BUF so each frame is atomic on POSIX pipes).
  printf '%s' "$chunk" | LC_ALL=C awk '
  function escape_chunk(str,    out, n, i, start, c, code) {
    out = ""
    n = length(str)
    start = 1
    for (i = 1; i <= n; i++) {
      c = substr(str, i, 1)
      if (c == "\"" || c == "\\" || index(ctrl, c) > 0) {
        if (i > start) out = out substr(str, start, i - start)
        if (c == "\"") out = out "\\\""
        else if (c == "\\") out = out "\\\\"
        else if (c == "\n") out = out "\\n"
        else if (c == "\r") out = out "\\r"
        else if (c == "\t") out = out "\\t"
        else if (c == "\b") out = out "\\b"
        else if (c == "\f") out = out "\\f"
        else {
          code = index(ctrl, c)
          out = out sprintf("\\u%04x", code)
        }
        start = i + 1
      }
    }
    if (start <= n) out = out substr(str, start)
    return out
  }
  BEGIN {
    id = ARGV[1]
    stream = ARGV[2]
    nl_esc = ARGV[3]
    ctrl = ARGV[4]
    ARGV[1] = ""; ARGV[2] = ""; ARGV[3] = ""; ARGV[4] = ""
    ARGC = 1
    buf = ""
    first = 1
  }
  {
    if (!first) buf = buf "\n"
    buf = buf $0
    first = 0
  }
  END {
    # 512 raw bytes * 6 worst-case (\u00XX) = 3072 B + ~100 B envelope < 4096 B PIPE_BUF.
    step = 512
    n = length(buf)
    if (n == 0) {
      if (nl_esc != "") {
        printf "{\"jsonrpc\":\"2.0\",\"method\":\"exec/output\",\"params\":{\"id\":%s,\"stream\":\"%s\",\"data\":\"%s\"}}\n", id, stream, nl_esc
      }
      exit 0
    }
    for (p = 1; p <= n; p += step) {
      part = substr(buf, p, step)
      tail = (p + step > n) ? nl_esc : ""
      printf "{\"jsonrpc\":\"2.0\",\"method\":\"exec/output\",\"params\":{\"id\":%s,\"stream\":\"%s\",\"data\":\"%s%s\"}}\n", id, stream, escape_chunk(part), tail
    }
  }' "$id" "$stream" "$nl_esc" "$CTRL_BYTES"
}

stream_pipe() {
  id="$1"
  stream="$2"
  while IFS= read -r chunk; do
    emit_output_line "$id" "$stream" "$chunk" '\n'
  done
  if [ -n "$chunk" ]; then
    emit_output_line "$id" "$stream" "$chunk" ''
  fi
}

# Strict POSIX awk recursive-descent JSON-RPC 2.0 request parser.
# Reads the JSON frame from stdin (no 128 KiB MAX_ARG_STRLEN cap on Linux),
# enforces the 1 MiB frame limit, parses in O(N) time, and writes strictly
# single-quoted allowlisted shell assignments to $1.
parse_request_to_file() {
  out_file="$1"
  raw_line="$2"
  printf '%s\n' "$raw_line" | LC_ALL=C awk '
  function fail(code, msg) {
    if (err == "") {
      err_code = code
      err = msg
    }
  }
  function skip_ws() {
    while (pos <= slen) {
      ch = substr(s, pos, 1)
      if (ch == " " || ch == "\t" || ch == "\r" || ch == "\n") pos++
      else break
    }
  }
  function hex_digit(c,    idx) {
    idx = index("0123456789abcdefABCDEF", c)
    if (idx == 0) return -1
    if (idx <= 16) return idx - 1
    return idx - 7
  }
  function hex4(p,    d1, d2, d3, d4) {
    if (p + 3 > slen) return -1
    d1 = hex_digit(substr(s, p, 1))
    d2 = hex_digit(substr(s, p + 1, 1))
    d3 = hex_digit(substr(s, p + 2, 1))
    d4 = hex_digit(substr(s, p + 3, 1))
    if (d1 < 0 || d2 < 0 || d3 < 0 || d4 < 0) return -1
    return ((d1 * 16 + d2) * 16 + d3) * 16 + d4
  }
  function utf8_encode(cp) {
    if (cp < 128) return sprintf("%c", cp)
    if (cp < 2048) return sprintf("%c%c", 192 + int(cp / 64), 128 + (cp % 64))
    if (cp < 65536) return sprintf("%c%c%c", 224 + int(cp / 4096), 128 + (int(cp / 64) % 64), 128 + (cp % 64))
    return sprintf("%c%c%c%c", 240 + int(cp / 262144), 128 + (int(cp / 4096) % 64), 128 + (int(cp / 64) % 64), 128 + (cp % 64))
  }
  function parse_string(    res, run_start, c, cp, cp2) {
    if (substr(s, pos, 1) != "\"") { fail(-32700, "expected string"); return "" }
    pos++
    res = ""
    run_start = pos
    while (pos <= slen) {
      c = substr(s, pos, 1)
      if (c == "\"") {
        if (pos > run_start) res = res substr(s, run_start, pos - run_start)
        pos++
        return res
      }
      if (index(ctrl, c) > 0) {
        fail(-32700, "unescaped control character in string")
        return ""
      }
      if (c == "\\") {
        if (pos > run_start) res = res substr(s, run_start, pos - run_start)
        pos++
        if (pos > slen) { fail(-32700, "unterminated escape"); return "" }
        c = substr(s, pos, 1)
        pos++
        if (c == "\"") res = res "\""
        else if (c == "\\") res = res "\\"
        else if (c == "/") res = res "/"
        else if (c == "b") res = res "\b"
        else if (c == "f") res = res "\f"
        else if (c == "n") res = res "\n"
        else if (c == "r") res = res "\r"
        else if (c == "t") res = res "\t"
        else if (c == "u") {
          cp = hex4(pos)
          if (cp < 0) { fail(-32700, "invalid unicode escape"); return "" }
          pos += 4
          if (cp == 0) { fail(-32602, "NUL byte not supported in shell string"); return "" }
          if (cp >= 55296 && cp <= 56319) {
            if (substr(s, pos, 2) != "\\u") { fail(-32700, "lone high surrogate"); return "" }
            cp2 = hex4(pos + 2)
            if (cp2 < 56320 || cp2 > 57343) { fail(-32700, "invalid low surrogate"); return "" }
            pos += 6
            cp = 65536 + (cp - 55296) * 1024 + (cp2 - 56320)
          } else if (cp >= 56320 && cp <= 57343) {
            fail(-32700, "lone low surrogate")
            return ""
          }
          res = res utf8_encode(cp)
        } else {
          fail(-32700, "bad escape")
          return ""
        }
        run_start = pos
      } else {
        pos++
      }
    }
    fail(-32700, "unterminated string")
    return ""
  }
  function parse_number(    start, num) {
    start = pos
    if (substr(s, pos, 1) == "-") pos++
    if (pos > slen) { fail(-32700, "expected digit"); return "" }
    if (substr(s, pos, 1) == "0") {
      pos++
      if (pos <= slen && substr(s, pos, 1) ~ /[0-9]/) {
        fail(-32700, "leading zero in number")
        return ""
      }
    } else if (substr(s, pos, 1) ~ /[1-9]/) {
      while (pos <= slen && substr(s, pos, 1) ~ /[0-9]/) pos++
    } else {
      fail(-32700, "invalid number")
      return ""
    }
    if (pos <= slen && substr(s, pos, 1) == ".") {
      pos++
      if (pos > slen || substr(s, pos, 1) !~ /[0-9]/) { fail(-32700, "invalid fraction"); return "" }
      while (pos <= slen && substr(s, pos, 1) ~ /[0-9]/) pos++
    }
    if (pos <= slen && substr(s, pos, 1) ~ /[eE]/) {
      pos++
      if (pos <= slen && substr(s, pos, 1) ~ /[+-]/) pos++
      if (pos > slen || substr(s, pos, 1) !~ /[0-9]/) { fail(-32700, "invalid exponent"); return "" }
      while (pos <= slen && substr(s, pos, 1) ~ /[0-9]/) pos++
    }
    num = substr(s, start, pos - start)
    return num
  }
  function parse_value(path,    c, v, k, idx) {
    if (err != "") return
    skip_ws()
    if (pos > slen) { fail(-32700, "unexpected end"); return }
    c = substr(s, pos, 1)
    if (c == "\"") {
      v = parse_string()
      store_scalar(path, v, "string")
      return
    }
    if (c == "{") {
      pos++
      skip_ws()
      if (substr(s, pos, 1) == "}") { pos++; return }
      while (err == "") {
        skip_ws()
        k = parse_string()
        if (err != "") return
        skip_ws()
        if (substr(s, pos, 1) != ":") { fail(-32700, "expected :"); return }
        pos++
        if (path == "params.env") {
          skip_ws()
          if (substr(s, pos, 1) == "\"") {
            v = parse_string()
            if (err != "") return
            if (k ~ /^[A-Za-z_][A-Za-z0-9_]*$/) {
              env_k[env_n] = k
              env_v[env_n] = v
              env_n++
            }
          } else {
            parse_value("_skip")
          }
        } else {
          parse_value(path == "" ? k : path "." k)
        }
        if (err != "") return
        skip_ws()
        c = substr(s, pos, 1)
        if (c == ",") { pos++; continue }
        if (c == "}") { pos++; return }
        fail(-32700, "expected , or }")
        return
      }
      return
    }
    if (c == "[") {
      pos++
      skip_ws()
      if (substr(s, pos, 1) == "]") { pos++; return }
      idx = 0
      while (err == "") {
        skip_ws()
        if (path == "params.argv") {
          v = parse_string()
          if (err != "") return
          argv_items[argv_n++] = v
        } else if (path == "params.names") {
          v = parse_string()
          if (err != "") return
          name_items[name_n++] = v
        } else {
          parse_value(path "[" idx "]")
        }
        idx++
        if (err != "") return
        skip_ws()
        c = substr(s, pos, 1)
        if (c == ",") { pos++; continue }
        if (c == "]") { pos++; return }
        fail(-32700, "expected , or ]")
        return
      }
      return
    }
    if (substr(s, pos, 4) == "true") { pos += 4; store_scalar(path, "true", "bool"); return }
    if (substr(s, pos, 5) == "false") { pos += 5; store_scalar(path, "false", "bool"); return }
    if (substr(s, pos, 4) == "null") { pos += 4; store_scalar(path, "", "null"); return }
    if (c == "-" || (c >= "0" && c <= "9")) {
      v = parse_number()
      store_scalar(path, v, "number")
      return
    }
    fail(-32700, "unexpected token")
  }
  function store_scalar(path, v, t) {
    vals[path] = v
    types[path] = t
  }
  function shq(v) {
    gsub(/\047/, "\047\\\047\047", v)
    return "\047" v "\047"
  }
  function emit_var(name, key) {
    printf "%s=%s\n", name, shq((key in vals) ? vals[key] : "")
  }
  BEGIN {
    ctrl = ARGV[1]
    ARGV[1] = ""
    ARGC = 1
    s = ""
  }
  NR == 1 { s = $0 }
  END {
    slen = length(s)
    pos = 1
    err = ""
    err_code = -32700
    argv_n = 0
    name_n = 0
    env_n = 0
    if (slen > 1048576) {
      printf "PARSE_CODE=-32600\n"
      printf "PARSE_ERR=%s\n", shq("frame too large")
      printf "REQ_ID=null\n"
      exit 1
    }
    skip_ws()
    if (substr(s, pos, 1) != "{") {
      fail(-32700, "expected JSON object")
    } else {
      parse_value("")
      skip_ws()
      if (err == "" && pos <= slen) fail(-32700, "trailing characters")
    }
    if (err != "") {
      id_out = "null"
      if (("id" in vals) && types["id"] == "number" && vals["id"] ~ /^-?(0|[1-9][0-9]*)$/) {
        id_out = vals["id"]
      }
      printf "PARSE_CODE=%d\n", err_code
      printf "PARSE_ERR=%s\n", shq(err)
      printf "REQ_ID=%s\n", id_out
      exit 1
    }
    if (!(("jsonrpc" in vals) && types["jsonrpc"] == "string" && vals["jsonrpc"] == "2.0")) {
      printf "PARSE_CODE=-32600\n"
      printf "PARSE_ERR=%s\n", shq("invalid request: jsonrpc must be 2.0")
      printf "REQ_ID=null\n"
      exit 1
    }
    if (!(("id" in vals) && types["id"] == "number" && vals["id"] ~ /^-?(0|[1-9][0-9]*)$/)) {
      printf "PARSE_CODE=-32600\n"
      printf "PARSE_ERR=%s\n", shq("invalid request: missing integer id")
      printf "REQ_ID=null\n"
      exit 1
    }
    if (!(("method" in vals) && types["method"] == "string" && length(vals["method"]) > 0)) {
      printf "PARSE_CODE=-32600\n"
      printf "PARSE_ERR=%s\n", shq("invalid request: missing method")
      printf "REQ_ID=%s\n", vals["id"]
      exit 1
    }
    printf "PARSE_CODE=0\n"
    printf "PARSE_ERR=\047\047\n"
    printf "REQ_ID=%s\n", vals["id"]
    emit_var("REQ_METHOD", "method")
    emit_var("P_PROTOCOL_VERSION", "params.protocolVersion")
    emit_var("P_PROFILE_DIR", "params.profileDir")
    emit_var("P_PROBE_CLI", "params.probeCli")
    emit_var("P_SANDBOX", "params.sandbox")
    emit_var("P_NAME", "params.name")
    emit_var("P_CWD", "params.cwd")
    emit_var("P_SNAPSHOT", "params.snapshot")
    emit_var("P_TIMEOUT_MINUTES", "params.timeoutMinutes")
    emit_var("P_VCPUS", "params.vcpus")
    emit_var("P_EXEC_ID", "params.execId")
    emit_var("P_GRACE_MS", "params.graceMs")
    emit_var("P_LOCAL_PATH", "params.localPath")
    emit_var("P_REMOTE_PATH", "params.remotePath")
    emit_var("P_PREFIX", "params.prefix")
    emit_var("P_INCLUDE_STOPPED", "params.includeStopped")
    emit_var("P_LIMIT", "params.limit")
    emit_var("P_CURSOR", "params.cursor")
    emit_var("P_DELETE_ORPHAN", "params.deleteOrphanSnapshots")
    emit_var("P_MINUTES", "params.minutes")
    emit_var("P_STOP", "params.stop")
    emit_var("P_EXPIRATION", "params.expiration")
    printf "FX_EXEC_ENV_COUNT=%d\n", env_n
    for (i = 0; i < env_n; i++) {
      printf "FX_EXEC_ENV_KEY_%d=%s\n", i, shq(env_k[i])
      printf "FX_EXEC_ENV_VAL_%d=%s\n", i, shq(env_v[i])
    }
    printf "P_NAMES_COUNT=%d\n", name_n
    for (i = 0; i < name_n; i++) {
      printf "P_NAME_%d=%s\n", i, shq(name_items[i])
    }
    printf "set --"
    for (i = 0; i < argv_n; i++) {
      printf " %s", shq(argv_items[i])
    }
    printf "\n"
    exit 0
  }' "$CTRL_BYTES" > "$out_file"
}

features_json() {
  out="["
  first=1
  for f in $PROVIDER_FEATURES; do
    if [ "$first" -eq 0 ]; then
      out="${out},"
    fi
    out="${out}$(json_quote "$f")"
    first=0
  done
  printf '%s]' "$out"
}

handle_initialize() {
  qname=$(json_quote "$PROVIDER_NAME")
  qver=$(json_quote "$PROVIDER_VERSION")
  fjson=$(features_json)
  send_result "$REQ_ID" "{\"protocolVersion\":1,\"name\":${qname},\"version\":${qver},\"features\":${fjson}}"
}

handle_auth_status() {
  provider_auth_status
  res="{\"signedIn\":${AUTH_SIGNED_IN},\"ready\":${AUTH_READY}"
  if [ -n "$AUTH_ACCOUNT" ]; then
    res="${res},\"account\":$(json_quote "$AUTH_ACCOUNT")"
  fi
  if [ -n "$AUTH_LOGIN_HINT" ]; then
    res="${res},\"loginHint\":$(json_quote "$AUTH_LOGIN_HINT")"
  fi
  if [ -n "$AUTH_SETUP_HINT" ]; then
    res="${res},\"setupHint\":$(json_quote "$AUTH_SETUP_HINT")"
  fi
  res="${res},\"version\":$(json_quote "$PROVIDER_VERSION"),\"notes\":[]}"
  send_result "$REQ_ID" "$res"
}

handle_create() {
  if [ -z "$P_NAME" ]; then
    send_error "$REQ_ID" -32602 "sandbox/create requires params.name"
    return
  fi
  err_file="$TMP_ROOT/create.${REQ_ID}.err"
  CREATE_WORKDIR="/work"
  provider_create "$P_NAME" "${P_TIMEOUT_MINUTES:-30}" "$P_SNAPSHOT" "$P_VCPUS" 2>"$err_file"
  rc=$?
  err_msg=""
  if [ -f "$err_file" ]; then
    err_msg=$(cat "$err_file" 2>/dev/null)
    rm -f -- "$err_file"
  fi
  if [ "$rc" -eq 0 ]; then
    qbox=$(json_quote "$P_NAME")
    qwd=$(json_quote "${CREATE_WORKDIR:-/work}")
    send_result "$REQ_ID" "{\"sandbox\":${qbox},\"workdir\":${qwd}}"
  elif [ "$rc" -eq 17 ]; then
    send_error "$REQ_ID" -32010 "${err_msg:-sandbox already exists}"
  elif [ "$rc" -eq 18 ]; then
    send_error "$REQ_ID" -32011 "${err_msg:-base snapshot not found}"
  else
    send_error "$REQ_ID" -32014 "${err_msg:-sandbox/create failed}"
  fi
}

handle_exec_bg() {
  req_id="$1"
  run_dir="$2"
  # Subshell owns only its own exec, not the provider's shared TMP_ROOT.
  trap - EXIT HUP INT TERM
  out_fifo="$run_dir/out.fifo"
  err_fifo="$run_dir/err.fifo"
  mkfifo "$out_fifo" "$err_fifo" || {
    send_error "$req_id" -32014 "could not create output streams"
    rm -rf -- "$run_dir"
    return
  }

  stream_pipe "$req_id" "stdout" < "$out_fifo" &
  out_pid=$!
  stream_pipe "$req_id" "stderr" < "$err_fifo" &
  err_pid=$!

  if command -v setsid >/dev/null 2>&1; then
    setsid "$0" --fx-exec-child "$run_dir" > "$out_fifo" 2> "$err_fifo" &
    child_pgid=$!
    printf 'pgrp:%s\n' "$child_pgid" > "$RUNS_DIR/${req_id}.pgid"
  elif command -v perl >/dev/null 2>&1; then
    perl -MPOSIX -e 'POSIX::setsid() > 0 or die; exec @ARGV' -- "$0" --fx-exec-child "$run_dir" > "$out_fifo" 2> "$err_fifo" &
    child_pgid=$!
    printf 'pgrp:%s\n' "$child_pgid" > "$RUNS_DIR/${req_id}.pgid"
  else
    "$0" --fx-exec-child "$run_dir" > "$out_fifo" 2> "$err_fifo" &
    child_pgid=$!
    printf 'pid:%s\n' "$child_pgid" > "$RUNS_DIR/${req_id}.pgid"
  fi

  wait "$child_pgid" 2>/dev/null
  rc=$?
  # Wait for both stream readers so every exec/output notification flushes before result.
  wait "$out_pid" "$err_pid" 2>/dev/null || true
  rm -f -- "$RUNS_DIR/${req_id}.pgid" "$RUNS_DIR/${req_id}.wpid"
  rm -rf -- "$run_dir"

  if [ "$rc" -lt 0 ] || [ "$rc" -gt 255 ]; then
    rc=1
  fi
  send_result "$req_id" "{\"exitCode\":${rc}}"
}

handle_kill() {
  target_spec=""
  tries=0
  while [ "$tries" -lt 20 ]; do
    if [ -f "$RUNS_DIR/${P_EXEC_ID}.pgid" ]; then
      target_spec=$(cat "$RUNS_DIR/${P_EXEC_ID}.pgid" 2>/dev/null)
      [ -n "$target_spec" ] && break
    fi
    tries=$((tries + 1))
    sleep 0.01 2>/dev/null || break
  done
  if provider_kill "$P_SANDBOX" "$P_EXEC_ID" "$target_spec" "${P_GRACE_MS:-5000}"; then
    send_result "$REQ_ID" "{\"killed\":true}"
  else
    send_result "$REQ_ID" "{\"killed\":false}"
  fi
}

handle_upload() {
  if [ -z "$P_SANDBOX" ] || [ -z "$P_LOCAL_PATH" ] || [ -z "$P_REMOTE_PATH" ]; then
    send_error "$REQ_ID" -32602 "fs/upload requires sandbox, localPath, and remotePath"
    return
  fi
  if [ ! -f "$P_LOCAL_PATH" ]; then
    send_error "$REQ_ID" -32016 "local file not found"
    return
  fi
  if provider_upload "$P_SANDBOX" "$P_LOCAL_PATH" "$P_REMOTE_PATH" 2>/dev/null; then
    bytes=$(wc -c < "$P_LOCAL_PATH" | tr -d '[:space:]')
    send_result "$REQ_ID" "{\"bytes\":${bytes:-0}}"
  else
    send_error "$REQ_ID" -32016 "fs/upload failed"
  fi
}

handle_download() {
  if [ -z "$P_SANDBOX" ] || [ -z "$P_REMOTE_PATH" ] || [ -z "$P_LOCAL_PATH" ]; then
    send_error "$REQ_ID" -32602 "fs/download requires sandbox, remotePath, and localPath"
    return
  fi
  if provider_download "$P_SANDBOX" "$P_REMOTE_PATH" "$P_LOCAL_PATH" 2>/dev/null && [ -f "$P_LOCAL_PATH" ]; then
    bytes=$(wc -c < "$P_LOCAL_PATH" | tr -d '[:space:]')
    send_result "$REQ_ID" "{\"bytes\":${bytes:-0}}"
  else
    send_error "$REQ_ID" -32016 "fs/download failed"
  fi
}

handle_list() {
  list_file="$TMP_ROOT/list.${REQ_ID}.txt"
  if ! provider_list "$P_PREFIX" "${P_INCLUDE_STOPPED:-true}" > "$list_file" 2>/dev/null; then
    rm -f -- "$list_file"
    send_error "$REQ_ID" -32603 "sandbox/list failed"
    return
  fi
  items=""
  first=1
  TAB=$(printf '\t')
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    bname="${row%%"$TAB"*}"
    bstat="${row#*"$TAB"}"
    if [ "$bstat" = "$row" ] || [ -z "$bstat" ]; then
      bstat="running"
    fi
    case "$bname" in
      "$P_PREFIX"*)
        if [ "$first" -eq 0 ]; then
          items="${items},"
        fi
        items="${items}{\"name\":$(json_quote "$bname"),\"status\":$(json_quote "$bstat")}"
        first=0
        ;;
    esac
  done < "$list_file"
  rm -f -- "$list_file"
  send_result "$REQ_ID" "{\"sandboxes\":[${items}],\"truncated\":false}"
}

handle_remove() {
  rem_json=""
  fail_json=""
  rem_first=1
  fail_first=1
  i=0
  bname=""
  while [ "$i" -lt "${P_NAMES_COUNT:-0}" ]; do
    eval "bname=\$P_NAME_$i"
    if provider_remove "$bname" "${P_DELETE_ORPHAN:-false}" 2>/dev/null; then
      if [ "$rem_first" -eq 0 ]; then rem_json="${rem_json},"; fi
      rem_json="${rem_json}$(json_quote "$bname")"
      rem_first=0
    else
      if [ "$fail_first" -eq 0 ]; then fail_json="${fail_json},"; fi
      fail_json="${fail_json}{\"name\":$(json_quote "$bname"),\"message\":\"remove failed\"}"
      fail_first=0
    fi
    i=$((i + 1))
  done
  send_result "$REQ_ID" "{\"removed\":[${rem_json}],\"failed\":[${fail_json}]}"
}

# Main JSON-RPC 2.0 request loop (stdin -> dispatch -> stdout).
req_seq=0
while IFS= read -r line; do
  line="${line%"$CR"}"
  [ -n "$line" ] || continue
  req_seq=$((req_seq + 1))
  req_file="$TMP_ROOT/req.${req_seq}.sh"
  if ! parse_request_to_file "$req_file" "$line"; then
    # shellcheck disable=SC1090
    [ -f "$req_file" ] && . "$req_file"
    rm -f -- "$req_file"
    send_error "${REQ_ID:-null}" "${PARSE_CODE:--32700}" "${PARSE_ERR:-invalid JSON-RPC request}"
    continue
  fi
  # shellcheck disable=SC1090
  . "$req_file"

  case "$REQ_METHOD" in
    initialize)
      rm -f -- "$req_file"
      handle_initialize
      ;;
    auth/status)
      rm -f -- "$req_file"
      handle_auth_status
      ;;
    sandbox/create)
      rm -f -- "$req_file"
      handle_create
      ;;
    sandbox/exec)
      run_dir="$RUNS_DIR/exec-${REQ_ID}-${req_seq}"
      mkdir -p "$run_dir"
      mv -- "$req_file" "$run_dir/req.sh"
      handle_exec_bg "$REQ_ID" "$run_dir" &
      printf '%s\n' "$!" > "$RUNS_DIR/${REQ_ID}.wpid"
      ;;
    sandbox/kill)
      rm -f -- "$req_file"
      handle_kill
      ;;
    fs/upload)
      rm -f -- "$req_file"
      handle_upload
      ;;
    fs/download)
      rm -f -- "$req_file"
      handle_download
      ;;
    sandbox/list)
      rm -f -- "$req_file"
      handle_list
      ;;
    sandbox/remove)
      rm -f -- "$req_file"
      handle_remove
      ;;
    sandbox/extend|sandbox/connect|snapshot/create|snapshot/remove|setup/options|setup/apply)
      rm -f -- "$req_file"
      send_error "$REQ_ID" -32003 "feature not implemented in ${PROVIDER_NAME}"
      ;;
    *)
      rm -f -- "$req_file"
      send_error "$REQ_ID" -32601 "method not found: ${REQ_METHOD}"
      ;;
  esac
done

# Stdin EOF: tear down any in-flight exec process groups immediately so no orphans survive.
cleanup_all
exit 0
