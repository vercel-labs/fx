"""Differential check: compare PGSO candidate against plain ReleaseSafe control.

Runs every deterministic corpus scenario (direct CLI commands and repeatable
workloads) on both the plain ReleaseSafe control binary and the PGSO candidate
binary from the same commit, normalizes only per-run ephemeral tokens (temp
paths, localhost ports, session IDs, timestamps), and fails closed on any
divergence in exit code, output, workspace files, or saved sessions.
"""

from __future__ import annotations

import contextlib
import dataclasses
import difflib
import hashlib
import json
import os
import pathlib
import re
import sys
import time
from collections.abc import Callable, Mapping, Sequence

from scripts.pgso.corpus import (
    Corpus,
    Scenario,
    _cleanup_tmux,
    _installed_training_binary,
    _new_tmux_dir,
    _prepare_runtime_home,
    _resolve_cwd,
    _scenario_argv,
    _scenario_environment,
)
from scripts.pgso.model import (
    PgsoError,
    checked_is_file,
    make_folder,
    path_error,
    present,
    read_bytes,
    read_text,
    remove_file,
    write_text_replacing,
)
from scripts.pgso.runner import (
    CommandFailed,
    CommandResult,
    PipelineCancelled,
    display_line,
    emit_progress,
    error_with_notes,
    run_checked,
    show,
)
from scripts.zig_imports import display

_EPHEMERAL_TIMESTAMP_KEYS = frozenset({
    "ts",
    "timestamp",
    "at_ms",
    "created_at",
    "created_at_ms",
    "updated_at",
    "updated_at_ms",
    "started_at",
    "started_at_ms",
    "ended_at",
    "ended_at_ms",
    "completed_at_ms",
    "saved_at",
    "modified_at",
})
_EPHEMERAL_DURATION_KEYS = frozenset({
    "elapsed_ms",
    "duration_ms",
    "latency_ms",
    "elapsed_seconds",
    "thinking_duration_ms",
    "turn_duration_ms",
})
_EPHEMERAL_PID_KEYS = frozenset({"pid", "ppid"})
_EPHEMERAL_PORT_KEYS = frozenset({"port"})
_EPHEMERAL_HASH_KEYS = frozenset({"crc", "command_replay_bytes"})

_UUID_RE = re.compile(r"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b")
_ISO_TS_RE = re.compile(r"\b\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})\b")
_LOCALHOST_PORT_RE = re.compile(r"\b(127\.0\.0\.1|localhost):\d+\b")
_WORKLOAD_OK_RE = re.compile(r"^(\[pgso-workload\] [a-z0-9-]+: ok )\(\d+ms\)$", re.MULTILINE)
_REPLAY_HANDLE_RE = re.compile(r"\bfx-command-replay-[0-9a-f]{12}-[0-9a-f]{64}\.bin\b")
_RESULT_ARTIFACT_RE = re.compile(r"\bresult-[0-9a-f]{64}\.txt\b")
_EMBEDDED_DURATION_RE = re.compile(r'"duration_ms":\d+')
_PLAIN_SHELL_TIMING_RE = re.compile(r"\b(duration_ms|running_ms|quiet_ms)=\d+\b")
_HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
_MAX_DIFF_LINES = 80
_MAX_MISMATCHES_PER_SCENARIO = 50
# src/core/session/result_store.zig (`summary_preview_bytes = 4 * 1024`) cuts
# `data.preview` (and the `fx ask --json` tool-result `text` preview) on a UTF-8
# boundary at or just below 4096 bytes. When an ephemeral token inside that
# prefix (such as `"duration_ms":\d+` or a temp root path) changes byte width
# across runs, the raw cut shifts by a few bytes at the tail.
_SUMMARY_PREVIEW_BYTES = 4096
_SUMMARY_PREVIEW_MIN_BYTES = 4088
_SUMMARY_PREVIEW_COMPARE_BYTES = 4000


@dataclasses.dataclass(frozen=True)
class Mismatch:
    path: str
    control: object
    candidate: object
    diff: str | None = None


@dataclasses.dataclass(frozen=True)
class ScenarioDiffResult:
    name: str
    status: str
    control_elapsed_seconds: float
    candidate_elapsed_seconds: float
    mismatches: tuple[Mismatch, ...]
    error: str | None = None


@dataclasses.dataclass(frozen=True)
class DifferentialResult:
    status: str
    passed: int
    failed: int
    results: tuple[ScenarioDiffResult, ...]


def _map_id(raw: str, id_map: dict[str, str], prefix: str = "ID") -> str:
    existing = id_map.get(raw)
    if existing is not None:
        return existing
    token = f"<{prefix}_{len(id_map) + 1}>"
    id_map[raw] = token
    return token


def normalize_text(
    text: str,
    *,
    roots: Sequence[str] = (),
    id_map: dict[str, str],
) -> str:
    out = text
    # Assign stable tokens by caller-provided order, then replace longest path
    # first so a nested path never gets partially replaced by a parent path.
    root_tokens: list[tuple[str, str]] = []
    seen_roots: set[str] = set()
    for root in roots:
        if root and root not in seen_roots:
            seen_roots.add(root)
            root_tokens.append((root, f"<ROOT_{len(root_tokens)}>"))
    for root, token in sorted(root_tokens, key=lambda pair: len(pair[0]), reverse=True):
        out = out.replace(root, token)
    # Replace already-registered exact session IDs first so opaque non-UUID IDs
    # (such as ulid/hex session folder names) map consistently everywhere.
    for raw_id, token in sorted(id_map.items(), key=lambda pair: len(pair[0]), reverse=True):
        if raw_id:
            out = out.replace(raw_id, token)
    out = _UUID_RE.sub(lambda m: _map_id(m.group(0), id_map, "UUID"), out)
    out = _ISO_TS_RE.sub("<TS>", out)
    out = _LOCALHOST_PORT_RE.sub(r"\1:<PORT>", out)
    out = _WORKLOAD_OK_RE.sub(r"\1(<DURATION>)", out)
    out = _REPLAY_HANDLE_RE.sub("<REPLAY_HANDLE>", out)
    out = _RESULT_ARTIFACT_RE.sub("<ARTIFACT_REF>", out)
    out = _EMBEDDED_DURATION_RE.sub('"duration_ms":<DURATION>', out)
    out = _PLAIN_SHELL_TIMING_RE.sub(r"\1=<DURATION>", out)
    return out


_ANSI_ESCAPE_RE = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]")
_TUI_TURN_ELAPSED_RE = re.compile(r"\b\d+s(?=\s+\(↑\d+\s+↓\d+\))")


def _normalize_tui_pane_event(
    event: Mapping[str, object],
    *,
    roots: Sequence[str],
    id_map: dict[str, str],
) -> dict[str, object]:
    raw_pane = str(event.get("pane", ""))
    cleaned = _ANSI_ESCAPE_RE.sub("", raw_pane)
    lines = [
        _TUI_TURN_ELAPSED_RE.sub("<ELAPSED>", normalize_text(line.rstrip(), roots=roots, id_map=id_map))
        for line in cleaned.splitlines()
    ]
    non_empty = [line for line in lines if line.strip()]
    return {
        "kind": "tui_pane",
        "workload": event.get("workload"),
        "label": event.get("label"),
        "line_count": len(lines),
        "non_empty_lines": len(non_empty),
        "lines": lines,
    }


def _normalize_summary_preview(
    value: str,
    *,
    roots: Sequence[str],
    id_map: dict[str, str],
) -> str:
    raw_bytes = len(value.encode("utf-8"))
    normalized = normalize_text(value, roots=roots, id_map=id_map)
    if (
        _SUMMARY_PREVIEW_MIN_BYTES <= raw_bytes <= _SUMMARY_PREVIEW_BYTES
        and normalized != value
    ):
        encoded = normalized.encode("utf-8")
        if len(encoded) > _SUMMARY_PREVIEW_COMPARE_BYTES:
            return encoded[:_SUMMARY_PREVIEW_COMPARE_BYTES].decode("utf-8", errors="ignore") + "<TRUNCATED_TAIL>"
    return normalized


def normalize_json_value(
    value: object,
    *,
    roots: Sequence[str] = (),
    id_map: dict[str, str],
    key: str | None = None,
) -> object:
    if key in _EPHEMERAL_TIMESTAMP_KEYS and isinstance(value, (int, float, str)):
        return "<TS>"
    if key in _EPHEMERAL_DURATION_KEYS and isinstance(value, (int, float)):
        return "<DURATION>"
    if key in _EPHEMERAL_PID_KEYS and isinstance(value, int) and not isinstance(value, bool):
        return "<PID>"
    if key in _EPHEMERAL_PORT_KEYS and isinstance(value, int) and not isinstance(value, bool):
        return "<PORT>"
    if key in _EPHEMERAL_HASH_KEYS and isinstance(value, (int, str)):
        return f"<{key.upper()}>"
    if key == "compaction_offset" and isinstance(value, int) and not isinstance(value, bool):
        return "<BYTE_OFFSET>"
    if key == "request_estimate" and isinstance(value, dict):
        return "<REQUEST_ESTIMATE>"
    if key == "blobs" and isinstance(value, list):
        return [
            "<BLOB_SHA>" if isinstance(item, str) and _HEX64_RE.fullmatch(item) else normalize_json_value(item, roots=roots, id_map=id_map)
            for item in value
        ]
    if key == "record" and isinstance(value, str) and _HEX64_RE.fullmatch(value):
        return "<RECOVERY_RECORD>"
    if key in ("preview", "text") and isinstance(value, str):
        return _normalize_summary_preview(value, roots=roots, id_map=id_map)
    if key == "session_id" and isinstance(value, str) and value:
        return _map_id(value, id_map, "SESSION")
    if isinstance(value, str):
        return normalize_text(value, roots=roots, id_map=id_map)
    if isinstance(value, list):
        return [normalize_json_value(item, roots=roots, id_map=id_map) for item in value]
    if isinstance(value, dict):
        if value.get("kind") == "tui_pane":
            return _normalize_tui_pane_event(value, roots=roots, id_map=id_map)
        has_timed_payload = any(
            isinstance(value.get(field), str)
            and ('"duration_ms"' in str(value.get(field)) or _PLAIN_SHELL_TIMING_RE.search(str(value.get(field))) is not None)
            for field in ("text", "preview")
        )
        normalized_items: list[tuple[str, object]] = []
        for k, v in value.items():
            raw_k = str(k)
            norm_k = normalize_text(raw_k, roots=roots, id_map=id_map)
            if has_timed_payload and raw_k in ("bytes", "output_bytes", "stored_bytes") and isinstance(v, int):
                norm_v: object = "<TIMED_BYTES>"
            else:
                norm_v = normalize_json_value(v, roots=roots, id_map=id_map, key=raw_k)
            normalized_items.append((norm_k, norm_v))
        out_dict: dict[str, object] = {}
        for norm_k, norm_v in sorted(normalized_items, key=lambda pair: pair[0]):
            out_dict[norm_k] = norm_v
        return out_dict
    return value


def _try_parse_json(text: str) -> tuple[bool, object]:
    stripped = text.strip()
    if not stripped or stripped[0] not in "{[":
        return False, None
    try:
        return True, json.loads(stripped)
    except ValueError:
        return False, None


def _normalize_output_stream(text: str, *, roots: Sequence[str], id_map: dict[str, str]) -> object:
    ok, parsed = _try_parse_json(text)
    if ok:
        return {"json": normalize_json_value(parsed, roots=roots, id_map=id_map)}
    return normalize_text(text, roots=roots, id_map=id_map)


def _normalize_jsonl(text: str, *, roots: Sequence[str], id_map: dict[str, str]) -> list[object]:
    records: list[object] = []
    for line in text.splitlines():
        if not line.strip():
            continue
        ok, parsed = _try_parse_json(line)
        if ok:
            records.append(normalize_json_value(parsed, roots=roots, id_map=id_map))
        else:
            records.append(normalize_text(line, roots=roots, id_map=id_map))
    return records


def _session_sort_key(sess: Mapping[str, object], *, roots: Sequence[str]) -> str:
    """Canonical content signature of one session independent of its random UUID
    and filesystem mtime tick, so same-mtime sessions always receive the same
    `<SESSION_N>` numbering across runs."""
    temp_map: dict[str, str] = {}
    sid = sess.get("id")
    if isinstance(sid, str) and sid:
        temp_map[sid] = "<SELF_SESSION>"
    files = sess.get("files") if isinstance(sess.get("files"), dict) else {}
    normalized: dict[str, object] = {}
    for fname, content in sorted(files.items()):
        if not isinstance(content, str):
            continue
        if fname.endswith(".jsonl"):
            normalized[fname] = _normalize_jsonl(content, roots=roots, id_map=temp_map)
        else:
            normalized[fname] = _normalize_output_stream(content, roots=roots, id_map=temp_map)
    return json.dumps(normalized, sort_keys=True)


def normalize_workload_snapshot(raw: Mapping[str, object], *, extra_roots: Sequence[str] = ()) -> dict[str, object]:
    """Normalize a FX_PGSO_DIFF_OUT workload snapshot into a deterministic structure."""
    id_map: dict[str, str] = {}
    roots_list: list[str] = list(extra_roots)
    raw_roots = raw.get("roots") if isinstance(raw.get("roots"), list) else []
    ordered_sessions_per_root: list[list[dict[str, object]]] = []
    for entry in raw_roots:
        if not isinstance(entry, dict):
            ordered_sessions_per_root.append([])
            continue
        root_path = entry.get("root_path")
        if isinstance(root_path, str) and root_path:
            roots_list.append(root_path)
        valid_sessions: list[dict[str, object]] = []
        sessions = entry.get("sessions")
        if isinstance(sessions, list):
            for sess in sessions:
                if not isinstance(sess, dict):
                    raise PgsoError("workload session snapshot entry must be an object")
                sid = sess.get("id")
                # src/core/session_manager/schema.zig (validId) reserves names
                # starting with `.` (such as `.tmp` and `.trash`) for layout use.
                if isinstance(sid, str) and sid.startswith("."):
                    continue
                files = sess.get("files")
                if not isinstance(files, dict) or not isinstance(files.get("log.jsonl"), str):
                    raise PgsoError(f"workload session snapshot {sid!r} is missing log.jsonl")
                valid_sessions.append(sess)
        ordered_sessions_per_root.append(valid_sessions)

    # Canonicalize session order by normalized content BEFORE assigning <SESSION_N>
    # IDs so two sessions written in the same mtime tick get identical IDs.
    for valid_sessions in ordered_sessions_per_root:
        valid_sessions.sort(key=lambda s: _session_sort_key(s, roots=roots_list))
        for sess in valid_sessions:
            if isinstance(sess.get("id"), str) and sess["id"]:
                _map_id(sess["id"], id_map, "SESSION")

    normalized_invocations: list[dict[str, object]] = []
    raw_invocations = raw.get("invocations") if isinstance(raw.get("invocations"), list) else []
    for inv in raw_invocations:
        if not isinstance(inv, dict):
            continue
        args = [
            normalize_text(str(a), roots=roots_list, id_map=id_map)
            for a in (inv.get("args") if isinstance(inv.get("args"), list) else [])
        ]
        normalized_invocations.append({
            "args": args,
            "code": inv.get("code"),
            "stdout": _normalize_output_stream(str(inv.get("stdout", "")), roots=roots_list, id_map=id_map),
            "stderr": _normalize_output_stream(str(inv.get("stderr", "")), roots=roots_list, id_map=id_map),
        })

    normalized_events = normalize_json_value(
        raw.get("events", []),
        roots=roots_list,
        id_map=id_map,
    )

    normalized_roots: list[dict[str, object]] = []
    for root_index, entry in enumerate(raw_roots):
        if not isinstance(entry, dict):
            continue
        settings_raw = entry.get("settings")
        settings_norm = (
            _normalize_output_stream(settings_raw, roots=roots_list, id_map=id_map)
            if isinstance(settings_raw, str)
            else settings_raw
        )
        norm_sessions: list[dict[str, object]] = []
        for sess in ordered_sessions_per_root[root_index]:
            files = sess.get("files") if isinstance(sess.get("files"), dict) else {}
            sid = _map_id(str(sess.get("id", "")), id_map, "SESSION") if sess.get("id") else ""
            files_norm: dict[str, object] = {}
            for fname, content in sorted(files.items()):
                if not isinstance(content, str):
                    continue
                if fname.endswith(".jsonl"):
                    files_norm[fname] = _normalize_jsonl(content, roots=roots_list, id_map=id_map)
                else:
                    files_norm[fname] = _normalize_output_stream(content, roots=roots_list, id_map=id_map)
            norm_sessions.append({"id": sid, "files": files_norm})

        ws_norm: dict[str, object] = {}
        ws_files = entry.get("workspace_files") if isinstance(entry.get("workspace_files"), dict) else {}
        for rel_path, meta in sorted(ws_files.items()):
            if not isinstance(meta, dict):
                continue
            if isinstance(meta.get("text"), str):
                ws_norm[rel_path] = {
                    "text": normalize_text(meta["text"], roots=roots_list, id_map=id_map),
                }
            else:
                ws_norm[rel_path] = {
                    "size": meta.get("size"),
                    "sha256": meta.get("sha256"),
                }

        normalized_roots.append({
            "prefix": entry.get("prefix"),
            "settings": settings_norm,
            "sessions": norm_sessions,
            "workspace_files": ws_norm,
        })

    return {
        "workload": raw.get("workload"),
        "error": normalize_text(str(raw["error"]), roots=roots_list, id_map=id_map) if raw.get("error") is not None else None,
        "invocations": normalized_invocations,
        "events": normalized_events,
        "roots": normalized_roots,
    }


def _snapshot_direct_home(scenario_home: pathlib.Path, *, roots: Sequence[str], id_map: dict[str, str]) -> dict[str, object]:
    fx_dir = scenario_home / ".fx"
    try:
        if not present(fx_dir):
            return {}
    except OSError as error:
        raise PgsoError(f"could not inspect direct scenario .fx folder: {path_error(fx_dir, error)}") from error

    def stop(error: OSError) -> None:
        raise error

    discovered: list[pathlib.Path] = []
    try:
        for folder, _dirs, filenames in os.walk(fx_dir, onerror=stop):
            for name in filenames:
                candidate = pathlib.Path(folder) / name
                if checked_is_file(candidate):
                    discovered.append(candidate)
    except OSError as error:
        raise PgsoError(f"could not read direct scenario .fx folder: {path_error(fx_dir, error)}") from error

    files: dict[str, object] = {}
    for path in sorted(discovered):
        rel = str(path.relative_to(fx_dir))
        raw = read_bytes(path, "direct scenario .fx file")
        try:
            text = raw.decode("utf-8")
        except UnicodeDecodeError:
            files[rel] = {
                "size": len(raw),
                "sha256": hashlib.sha256(raw).hexdigest(),
            }
        else:
            files[rel] = _normalize_output_stream(text, roots=roots, id_map=id_map)
    return files


def _unified_diff(left: str, right: str) -> str | None:
    if "\n" not in left and "\n" not in right:
        return None
    lines = list(
        difflib.unified_diff(
            left.splitlines(keepends=True),
            right.splitlines(keepends=True),
            fromfile="control",
            tofile="candidate",
            n=2,
        )
    )
    if not lines:
        return None
    if len(lines) > _MAX_DIFF_LINES:
        lines = [*lines[:_MAX_DIFF_LINES], f"... ({len(lines) - _MAX_DIFF_LINES} more diff lines)\n"]
    return "".join(lines)


def diff_values(
    control: object,
    candidate: object,
    path: str = "$",
    *,
    out: list[Mismatch] | None = None,
) -> list[Mismatch]:
    """Recursively compare two normalized JSON-compatible values."""
    mismatches = out if out is not None else []
    if len(mismatches) >= _MAX_MISMATCHES_PER_SCENARIO:
        return mismatches
    if type(control) is not type(candidate):
        mismatches.append(Mismatch(path=path, control=control, candidate=candidate))
        return mismatches
    if isinstance(control, dict):
        assert isinstance(candidate, dict)
        for key in sorted(set(control) | set(candidate)):
            child = f"{path}.{key}"
            if key not in control:
                mismatches.append(Mismatch(path=child, control="<MISSING>", candidate=candidate[key]))
            elif key not in candidate:
                mismatches.append(Mismatch(path=child, control=control[key], candidate="<MISSING>"))
            else:
                diff_values(control[key], candidate[key], child, out=mismatches)
            if len(mismatches) >= _MAX_MISMATCHES_PER_SCENARIO:
                return mismatches
        return mismatches
    if isinstance(control, list):
        assert isinstance(candidate, list)
        if len(control) != len(candidate):
            mismatches.append(Mismatch(path=f"{path}.length", control=len(control), candidate=len(candidate)))
        for idx in range(min(len(control), len(candidate))):
            diff_values(control[idx], candidate[idx], f"{path}[{idx}]", out=mismatches)
            if len(mismatches) >= _MAX_MISMATCHES_PER_SCENARIO:
                return mismatches
        return mismatches
    if control != candidate:
        udiff = _unified_diff(control, candidate) if isinstance(control, str) and isinstance(candidate, str) else None
        mismatches.append(Mismatch(path=path, control=control, candidate=candidate, diff=udiff))
    return mismatches


def _run_one_side(
    corpus: Corpus,
    scenario: Scenario,
    binary: pathlib.Path,
    *,
    side: str,
    run_root: pathlib.Path,
    bun: pathlib.Path | str,
    command_runner: Callable[..., CommandResult],
) -> tuple[dict[str, object], float, int, str | None]:
    """Execute `scenario` once on `binary` and return (normalized_snapshot, elapsed_s, returncode, error)."""
    side_root = run_root / side
    runtime_home = side_root / "home"
    log_dir = side_root / "logs"
    trace_dir = side_root / "traces"
    make_folder(runtime_home, f"differential {side} home")
    make_folder(log_dir, f"differential {side} logs")
    make_folder(trace_dir, f"differential {side} traces")

    scenario_home = runtime_home / scenario.name
    _prepare_runtime_home(scenario_home, allow_keychain=scenario.allow_keychain)
    env = _scenario_environment(scenario_home)
    for key in scenario.env_unset:
        env.pop(key, None)
    env.update(dict(scenario.env_set))
    env["HOME"] = str(scenario_home)
    env["FX_E2E_DISABLE_DOTENV"] = "1"
    trace_path = trace_dir / f"{scenario.name}.log"
    remove_file(trace_path, "differential trace", missing_ok=True)
    env["FX_TRACE_LOG"] = str(trace_path)

    diff_out_path: pathlib.Path | None = None
    if scenario.workload_file is not None:
        diff_out_path = side_root / "workloads" / f"{scenario.name}.json"
        make_folder(diff_out_path.parent, f"differential {side} workload snapshots")
        env["FX_PGSO_DIFF_OUT"] = str(diff_out_path)

    tmux_dir: pathlib.Path | None = None
    if scenario.requires_tmux:
        tmux_dir = _new_tmux_dir()
        env["TMUX_TMPDIR"] = str(tmux_dir)

    started = time.monotonic()
    returncode = 0
    stdout = ""
    stderr = ""
    error_text: str | None = None
    try:
        install_ctx = (
            _installed_training_binary(corpus, binary)
            if scenario.workload_file is not None or scenario.test_file is not None
            else contextlib.nullcontext(binary)
        )
        with install_ctx as active_binary:
            result = command_runner(
                _scenario_argv(scenario, active_binary, bun),
                cwd=_resolve_cwd(corpus.repo_root, scenario.cwd),
                env=env,
                timeout_s=scenario.timeout_seconds,
                log_path=log_dir / f"{scenario.name}.json",
                allowed_returncodes=(scenario.expected_exit,),
            )
        returncode = result.returncode
        stdout = result.stdout
        stderr = result.stderr
        elapsed = result.elapsed_seconds
    except PipelineCancelled:
        raise
    except CommandFailed as error:
        try:
            logged = json.loads(read_text(log_dir / f"{scenario.name}.json", "differential command log"))
        except (PgsoError, OSError, ValueError):
            logged = {}
        returncode = int(logged.get("returncode", -1)) if isinstance(logged, dict) else -1
        stdout = str(logged.get("stdout", "")) if isinstance(logged, dict) else ""
        stderr = str(logged.get("stderr", "")) if isinstance(logged, dict) else ""
        elapsed = float(logged.get("elapsed_seconds", time.monotonic() - started)) if isinstance(logged, dict) else time.monotonic() - started
        error_text = error_with_notes(error)
    except (PgsoError, OSError) as error:
        returncode = -1
        elapsed = time.monotonic() - started
        error_text = error_with_notes(error)
    finally:
        if tmux_dir is not None:
            _cleanup_tmux(env, tmux_dir)

    id_map: dict[str, str] = {}
    extra_roots = [str(scenario_home), str(binary)]
    snapshot: dict[str, object] = {
        "scenario": scenario.name,
        "kind": scenario.kind,
        "exit_code": returncode,
        "stdout": _normalize_output_stream(stdout, roots=extra_roots, id_map=id_map),
        "stderr": _normalize_output_stream(stderr, roots=extra_roots, id_map=id_map),
    }
    if scenario.workload_file is not None:
        if diff_out_path is not None and checked_is_file(diff_out_path):
            try:
                raw_workload = json.loads(read_text(diff_out_path, "workload differential snapshot"))
                if not isinstance(raw_workload, Mapping):
                    raise PgsoError("workload differential snapshot must be a JSON object")
                snapshot["workload"] = normalize_workload_snapshot(raw_workload, extra_roots=extra_roots)
            except (PgsoError, ValueError) as error:
                snapshot["workload"] = None
                if error_text is None:
                    error_text = f"invalid FX_PGSO_DIFF_OUT snapshot: {error_with_notes(error)}"
        else:
            snapshot["workload"] = None
            if error_text is None:
                error_text = f"workload did not write FX_PGSO_DIFF_OUT snapshot: {diff_out_path}"
    else:
        snapshot["home_fx"] = _snapshot_direct_home(scenario_home, roots=extra_roots, id_map=id_map)
    return snapshot, elapsed, returncode, error_text


def _append_diff_step_summary(results: Sequence[ScenarioDiffResult]) -> None:
    summary_path = os.environ.get("GITHUB_STEP_SUMMARY")
    if not summary_path:
        return
    failed = [item for item in results if item.status != "passed"]
    if not failed:
        return
    lines = [
        "### PGSO Corpus Differential Mismatch",
        "",
        "| Scenario | Mismatches | First Divergence |",
        "| --- | ---: | --- |",
    ]
    for item in failed:
        if item.mismatches:
            first = item.mismatches[0]
            detail = f"`{display_line(first.path)}`: control={display_line(repr(first.control)[:80])} vs candidate={display_line(repr(first.candidate)[:80])}"
        else:
            detail = display_line(item.error or "failed")
        lines.append(f"| `{item.name}` | {len(item.mismatches)} | {detail} |")
    lines.append("")
    try:
        with open(summary_path, "a", encoding="utf-8") as stream:
            stream.write("\n".join(lines) + "\n")
    except OSError as error:
        show(sys.stderr, f"Differential check could not write step summary: {display(str(error))}\n")


_ANSI_ESCAPE_RE = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]")
_BUN_TEST_RESULT_RE = re.compile(r"^\((pass|skip|fail)\)\s+(.+?)(?:\s+\[[0-9.]+m?s\])?$")
# Verification files whose entire suite is gated on `process.platform === "darwin"`.
_DARWIN_ONLY_VERIFICATION_FILES = frozenset({"oauth-keychain-migration.test.ts"})


def parse_bun_test_results(text: str) -> dict[str, str]:
    """Parse per-test `(pass|skip|fail) <name>` lines from `bun test` output."""
    outcomes: dict[str, str] = {}
    counts: dict[str, int] = {}
    cleaned = _ANSI_ESCAPE_RE.sub("", text)
    for raw_line in cleaned.splitlines():
        line = raw_line.strip()
        match = _BUN_TEST_RESULT_RE.match(line)
        if not match:
            continue
        status, name = match.group(1), match.group(2).strip()
        seen = counts.get(name, 0) + 1
        counts[name] = seen
        key = name if seen == 1 else f"{name} #{seen}"
        outcomes[key] = status
    return outcomes


def _run_parity_e2e_file(
    corpus: Corpus,
    scenario: Scenario,
    binary: pathlib.Path,
    *,
    side: str,
    run_root: pathlib.Path,
    bun: pathlib.Path | str,
    command_runner: Callable[..., CommandResult],
) -> tuple[int, str, str, float]:
    """Execute one headless E2E verification file on `binary` and return (code, stdout, stderr, elapsed_s)."""
    side_root = run_root / side
    runtime_home = side_root / "home"
    log_dir = side_root / "logs"
    trace_dir = side_root / "traces"
    make_folder(runtime_home, f"parity {side} home")
    make_folder(log_dir, f"parity {side} logs")
    make_folder(trace_dir, f"parity {side} traces")

    scenario_home = runtime_home / scenario.name
    _prepare_runtime_home(scenario_home, allow_keychain=scenario.allow_keychain)
    env = _scenario_environment(scenario_home)
    for key in scenario.env_unset:
        env.pop(key, None)
    env.update(dict(scenario.env_set))
    env["HOME"] = str(scenario_home)
    env["FX_E2E_DISABLE_DOTENV"] = "1"
    trace_path = trace_dir / f"{scenario.name}.log"
    remove_file(trace_path, "parity trace", missing_ok=True)
    env["FX_TRACE_LOG"] = str(trace_path)

    tmux_dir: pathlib.Path | None = None
    if scenario.requires_tmux:
        tmux_dir = _new_tmux_dir()
        env["TMUX_TMPDIR"] = str(tmux_dir)

    started = time.monotonic()
    try:
        with _installed_training_binary(corpus, binary) as active_binary:
            result = command_runner(
                _scenario_argv(scenario, active_binary, bun),
                cwd=_resolve_cwd(corpus.repo_root, scenario.cwd),
                env=env,
                timeout_s=scenario.timeout_seconds,
                log_path=log_dir / f"{scenario.name}.json",
                allowed_returncodes=(scenario.expected_exit,),
            )
        return result.returncode, result.stdout, result.stderr, result.elapsed_seconds
    except PipelineCancelled:
        raise
    except CommandFailed:
        try:
            logged = json.loads(read_text(log_dir / f"{scenario.name}.json", "parity command log"))
        except (PgsoError, OSError, ValueError):
            logged = {}
        returncode = int(logged.get("returncode", -1)) if isinstance(logged, dict) else -1
        stdout = str(logged.get("stdout", "")) if isinstance(logged, dict) else ""
        stderr = str(logged.get("stderr", "")) if isinstance(logged, dict) else ""
        elapsed = float(logged.get("elapsed_seconds", time.monotonic() - started)) if isinstance(logged, dict) else time.monotonic() - started
        return returncode, stdout, stderr, elapsed
    except (PgsoError, OSError) as error:
        return -1, "", error_with_notes(error), time.monotonic() - started
    finally:
        if tmux_dir is not None:
            _cleanup_tmux(env, tmux_dir)


def _compare_parity_outcomes(
    scenario: Scenario,
    ctrl_code: int,
    ctrl_out: str,
    ctrl_err: str,
    cand_code: int,
    cand_out: str,
    cand_err: str,
) -> tuple[dict[str, object], dict[str, object], tuple[Mismatch, ...], str | None]:
    ctrl_tests = parse_bun_test_results(ctrl_out + "\n" + ctrl_err)
    cand_tests = parse_bun_test_results(cand_out + "\n" + cand_err)
    ctrl_snap: dict[str, object] = {
        "scenario": scenario.name,
        "kind": "verification_parity",
        "test_file": scenario.test_file,
        "exit_code": ctrl_code,
        "test_count": len(ctrl_tests),
        "tests": ctrl_tests,
    }
    cand_snap: dict[str, object] = {
        "scenario": scenario.name,
        "kind": "verification_parity",
        "test_file": scenario.test_file,
        "exit_code": cand_code,
        "test_count": len(cand_tests),
        "tests": cand_tests,
    }
    mismatches = tuple(diff_values(ctrl_snap, cand_snap))
    if mismatches:
        first = mismatches[0]
        return (
            ctrl_snap,
            cand_snap,
            mismatches,
            f"{scenario.name} diverged ({len(mismatches)} mismatches); first at {first.path}: control={first.control!r} vs candidate={first.candidate!r}",
        )
    if ctrl_code != scenario.expected_exit or cand_code != scenario.expected_exit:
        return (
            ctrl_snap,
            cand_snap,
            mismatches,
            f"{scenario.name} failed on both binaries: control(exit={ctrl_code}); candidate(exit={cand_code})",
        )
    if not ctrl_tests or any(status == "fail" for status in ctrl_tests.values()):
        return (
            ctrl_snap,
            cand_snap,
            mismatches,
            f"{scenario.name} produced no passing bun test cases (parsed={len(ctrl_tests)})",
        )
    if not any(status == "pass" for status in ctrl_tests.values()):
        allow_all_skipped = (
            sys.platform != "darwin"
            and scenario.test_file in _DARWIN_ONLY_VERIFICATION_FILES
        )
        if not allow_all_skipped:
            return (
                ctrl_snap,
                cand_snap,
                mismatches,
                f"{scenario.name} skipped all bun test cases (parsed={len(ctrl_tests)})",
            )
    return ctrl_snap, cand_snap, (), None


def run_differential_corpus(
    corpus: Corpus,
    control_binary: pathlib.Path,
    candidate_binary: pathlib.Path,
    output_dir: pathlib.Path,
    *,
    bun: pathlib.Path | str = "bun",
    command_runner: Callable[..., CommandResult] = run_checked,
    scenario_names: Sequence[str] | None = None,
    include_verification: bool = True,
) -> DifferentialResult:
    """Run corpus differential scenarios and headless verification parity files on control and candidate."""
    if scenario_names is None:
        selected_corpus = corpus.scenarios
        selected_verification = corpus.verification_scenarios if include_verification else ()
    else:
        corpus_by_name = {s.name: s for s in corpus.scenarios}
        verify_by_name = {s.name: s for s in corpus.verification_scenarios}
        missing = [name for name in scenario_names if name not in corpus_by_name and name not in verify_by_name]
        if missing:
            raise PgsoError(f"unknown differential scenarios: {', '.join(missing)}")
        selected_corpus = tuple(corpus_by_name[name] for name in scenario_names if name in corpus_by_name)
        selected_verification = tuple(verify_by_name[name] for name in scenario_names if name in verify_by_name)

    diff_dir = output_dir / "diff"
    make_folder(diff_dir, "differential output folder")

    def run_snapshot_scenario(scenario: Scenario) -> ScenarioDiffResult:
        emit_progress(f"differential scenario: {scenario.name}")
        ctrl_snap, ctrl_elapsed, ctrl_code, ctrl_err = _run_one_side(
            corpus,
            scenario,
            control_binary,
            side="control",
            run_root=output_dir,
            bun=bun,
            command_runner=command_runner,
        )
        cand_snap, cand_elapsed, cand_code, cand_err = _run_one_side(
            corpus,
            scenario,
            candidate_binary,
            side="candidate",
            run_root=output_dir,
            bun=bun,
            command_runner=command_runner,
        )
        mismatches = tuple(diff_values(ctrl_snap, cand_snap))
        both_expected = (ctrl_code == scenario.expected_exit and cand_code == scenario.expected_exit and ctrl_err is None and cand_err is None)
        if mismatches:
            status = "failed"
            first = mismatches[0]
            err_msg = (
                f"{scenario.name} diverged ({len(mismatches)} mismatches); "
                f"first at {first.path}: control={first.control!r} vs candidate={first.candidate!r}"
            )
            show(sys.stderr, f"PGSO differential mismatch: {display(err_msg)}\n")
        elif not both_expected:
            status = "failed"
            err_msg = (
                f"{scenario.name} failed on both binaries: "
                f"control(exit={ctrl_code}, err={ctrl_err}); candidate(exit={cand_code}, err={cand_err})"
            )
            show(sys.stderr, f"PGSO differential failure: {display(err_msg)}\n")
        else:
            status = "passed"
            err_msg = None

        scenario_record = {
            "schema_version": 1,
            "scenario": scenario.name,
            "kind": scenario.kind,
            "status": status,
            "control_elapsed_seconds": ctrl_elapsed,
            "candidate_elapsed_seconds": cand_elapsed,
            "control": ctrl_snap,
            "candidate": cand_snap,
            "mismatches": [dataclasses.asdict(m) for m in mismatches],
            "error": err_msg,
        }
        write_text_replacing(
            diff_dir / f"{scenario.name}.json",
            json.dumps(scenario_record, indent=2) + "\n",
            f"differential report for {scenario.name}",
        )
        return ScenarioDiffResult(
            name=scenario.name,
            status=status,
            control_elapsed_seconds=ctrl_elapsed,
            candidate_elapsed_seconds=cand_elapsed,
            mismatches=mismatches,
            error=err_msg,
        )

    results: list[ScenarioDiffResult] = []
    for scenario in selected_corpus:
        results.append(run_snapshot_scenario(scenario))

    for scenario in selected_verification:
        if scenario.workload_file is not None:
            results.append(run_snapshot_scenario(scenario))
            continue
        emit_progress(f"verification parity scenario: {scenario.name}")
        ctrl_code, ctrl_out, ctrl_err, ctrl_elapsed = _run_parity_e2e_file(
            corpus,
            scenario,
            control_binary,
            side="control",
            run_root=output_dir,
            bun=bun,
            command_runner=command_runner,
        )
        cand_code, cand_out, cand_err, cand_elapsed = _run_parity_e2e_file(
            corpus,
            scenario,
            candidate_binary,
            side="candidate",
            run_root=output_dir,
            bun=bun,
            command_runner=command_runner,
        )
        ctrl_snap, cand_snap, mismatches, err_msg = _compare_parity_outcomes(
            scenario, ctrl_code, ctrl_out, ctrl_err, cand_code, cand_out, cand_err
        )
        status = "passed" if err_msg is None else "failed"
        if err_msg is not None:
            show(sys.stderr, f"PGSO parity mismatch: {display(err_msg)}\n")
        scenario_record = {
            "schema_version": 1,
            "scenario": scenario.name,
            "kind": "verification_parity",
            "status": status,
            "control_elapsed_seconds": ctrl_elapsed,
            "candidate_elapsed_seconds": cand_elapsed,
            "control": ctrl_snap,
            "candidate": cand_snap,
            "mismatches": [dataclasses.asdict(m) for m in mismatches],
            "error": err_msg,
        }
        write_text_replacing(
            diff_dir / f"{scenario.name}.json",
            json.dumps(scenario_record, indent=2) + "\n",
            f"parity report for {scenario.name}",
        )
        results.append(
            ScenarioDiffResult(
                name=scenario.name,
                status=status,
                control_elapsed_seconds=ctrl_elapsed,
                candidate_elapsed_seconds=cand_elapsed,
                mismatches=mismatches,
                error=err_msg,
            )
        )

    passed = sum(1 for item in results if item.status == "passed")
    failed = len(results) - passed
    overall = "passed" if failed == 0 else "failed"
    summary = DifferentialResult(status=overall, passed=passed, failed=failed, results=tuple(results))
    if failed > 0:
        _append_diff_step_summary(results)
        failed_names = ", ".join(item.name for item in results if item.status != "passed")
        raise PgsoError(f"PGSO differential check failed on {failed}/{len(results)} scenarios: {failed_names}")
    return summary
