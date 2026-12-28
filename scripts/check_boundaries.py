"""Fail CI when a module's code crosses its boundary.

Each module boundary in docs/reference.md is one rule below, written as data, and
scripts/check-<name>-boundary.sh runs this check for it:

    python3 -B -m scripts.check_boundaries NAME...

Every rule reads Zig source the way Zig does: each fact about a file, such
as its imports, tests, container-level variables, std.mem.eql calls, process
starts, @field names, switches, calls, which of its text is code and which
is strings, and, with --names, every name, function, and binding, comes from
Zig's own parser (scripts/zig_facts.py, which lists every fact). Every
rule reads a path as its exact bytes and applies to the file Zig reads: each
import path is resolved by its rule, from the folder of the importing file
as written (`import_path`), and as the file it really is when it is a link
(`real_path`). A rule matches folders and files, never the text of a path,
so `my_recovery/plan.zig` is not in `recovery/`, and a name with a line break
or a byte that is not UTF-8 is matched and shown whole.

The check reads every Zig file git lists for a rule, tracked or untracked but
not ignored: for a front door, every one in the repository outside the
module. It prints each finding with every byte that could drive a terminal
written as \\xNN, and each character that changes the layout around it as
\\uNNNN, and exits 1 when a rule finds any, or 2 when it cannot read
a file or git, when Zig cannot parse a file or rejects one of its import
paths, when a folder or a file a rule names is not in the tree, or when an
import path holds a NUL byte.
"""

from __future__ import annotations

import bisect
import enum
import os
import json
import posixpath
import re
import stat
import subprocess
import sys
from collections.abc import Callable, Iterable
import dataclasses
from dataclasses import dataclass
from pathlib import Path

from scripts import child_process, zig_facts, zig_text
from scripts.clean_git import clean_git_environment, git_command
from scripts.zig_imports import ImportPathError, display, import_path, real_path

# A generated, test-only list that imports every file with tests for the unit
# test shards; it is not a dependency.
UNIT_TEST_LIST = "src/unit_test_files.zig"
# The root of the `zig build fuzz` test binary. It imports the very file that
# holds each fuzz target (scripts/tests/test_fuzz_nightly.py), which can be an
# inner file of a module, and holds only that test block of imports; it is not
# a dependency either.
FUZZ_ROOT = "src/fuzz_targets.zig"
# How long `git ls-files` may take. A git that hangs, such as on a lock or a
# file system that does not answer, fails the check instead.
GIT_SECONDS = 60

# tmux's commands and their aliases (scripts/tmux_commands.json, which
# tests/e2e/tmux-call-scan.ts reads too), longest first, so a shell command's
# text names one whole. The tmux-door rule reads tmux as a program before one
# of them. The rule cannot read a name built at comptime, such as
# "tm" ++ "ux", or written with an escape; a review still checks those.
TMUX = json.loads((Path(__file__).resolve().parent / "tmux_commands.json").read_text(encoding="utf-8"))


def _tmux_command() -> str:
    # Each name and alias, and each prefix tmux takes of a name with a dash
    # that keeps its first word and the dash, such as kill-ser.
    names = set(TMUX["commands"])
    for name in TMUX["commands"]:
        if "-" in name:
            names.update(name[:end] for end in range(name.index("-") + 1, len(name)))
    return TMUX["shell_text"]["command"].replace("{commands}", "|".join(sorted(names, key=lambda name: (-len(name), name))))


def tmux_shell_text() -> str:
    """tmux in a shell command's text, as tests/e2e/tmux-call-scan.ts builds
    it from the same parts (scripts/tmux_commands.json shell_text), so the two
    scans catch the same text (scripts/tmux_scan_cases.json)."""
    shell = TMUX["shell_text"]
    return shell["tmux"] + shell["after"].replace("{command}", _tmux_command())


def tmux_argv_next() -> str:
    """What follows a quoted tmux in an argv that runs it, after any wrapper,
    as tests/e2e/tmux-call-scan.ts builds it (scripts/tmux_commands.json)."""
    return TMUX["shell_text"]["argv_next"].replace("{command}", _tmux_command()).replace("{quote}", '"')



@dataclass(frozen=True)
class FrontDoor:
    """Code outside `folder` imports only its front door, `door`, from it."""

    folder: str
    door: str
    message: str


@dataclass(frozen=True)
class OwnImports:
    """The files of `sources`, a folder or a list of files, import only the
    modules `names`, the files in their own folder when `own` is set, and the
    files `paths`."""

    sources: str | tuple[str, ...]
    message: str
    names: frozenset[str] = frozenset({"std"})
    own: bool = True
    paths: tuple[str, ...] = ()


@dataclass(frozen=True)
class NoReach:
    """The files of `folder` import nothing in `banned`, and a file outside
    the folder that they import imports nothing in `step_banned` itself."""

    folder: str
    banned: tuple[str, ...]
    message: str
    step_banned: tuple[str, ...]
    step_message: str


@dataclass(frozen=True)
class Scan:
    """No line of the files of `sources`, a folder or a list of files, holds
    one of `patterns`, and none declares a container-level variable, mutable
    global state, when `globals` is set: in every byte outside each file's
    top-level tests when `outside_tests` is set, or in the whole file when it
    is not. A test holds the bytes from its first token to the end of its
    last one, so code before it on its first line and code after it on its
    last line are the module's. The rule reads the part of each file
    that `view` names, as Zig's tokenizer reads it: "code", outside
    comments and strings; "strings", its strings alone; "code_and_strings",
    all but its comments; or "text", every byte. The files and folders
    `allowed`, each of which must be in the tree, may hold them, and so may
    each top-level declaration that `allowed_in` names with its file, which
    must be in the tree too. With `multiline`, a pattern matches across line
    breaks, as `\\s` does, so a chain that zig fmt splits over lines is still
    one match, found on the line it starts on."""

    sources: str | tuple[str, ...]
    patterns: tuple[str, ...]
    message: str
    view: str = "code"
    globals: bool = False
    allowed: tuple[str, ...] = ()
    outside_tests: bool = True
    allowed_in: tuple[tuple[str, str], ...] = ()
    multiline: bool = False


@dataclass(frozen=True)
class DoorScan:
    """Outside the top-level tests of the files of `sources`, a folder or a
    list of files, no call is one that `matches` names and no line of their
    code holds one of `patterns`, but in the files and folders `allowed`, in
    the functions that `allowed_in` names with their file, and in the
    top-level declarations that `allowed_decls` names with their file, such
    as a test's fixture struct after the file's first test, whose methods'
    names other functions of the file share. A test holds its bytes as Scan
    says, so a call or a pattern before a test on its first line, or after
    it on its last line, is the module's. A line belongs to the innermost
    function that holds it. Zig's own parser reads the calls
    and the functions, so a call that zig fmt splits over lines is one call;
    a pattern reads one line of the code view (see Scan)."""

    sources: str | tuple[str, ...]
    matches: Callable[[zig_facts.Call], bool]
    patterns: tuple[str, ...]
    message: str
    allowed: tuple[str, ...] = ()
    allowed_in: tuple[tuple[str, str], ...] = ()
    allowed_decls: tuple[tuple[str, str], ...] = ()
    # A pattern that binds a local name to what the rule guards, and the
    # patterns that write through such a name, with NAME in its place. A
    # name holds from its line to the end of the function that binds it.
    alias: str | None = None
    alias_writes: tuple[str, ...] = ()


@dataclass(frozen=True)
class FieldSwitchScan:
    """No @field call that can read a field `fields` names, and no switch
    whose operand can end in a name `switch_on` names, in the files of
    `sources` outside their top-level tests. Zig's own parser reads both
    (zig_facts' `fields` and `switches`), so a call or an operand that zig
    fmt splits over lines, or that holds a comment, is one; a field name is
    read as Zig decodes it, through a constant, a branch, or `++` too; and
    text in a string or a comment is neither. The files and folders `allowed`, each of which must be in
    the tree, may hold them."""

    sources: str | tuple[str, ...]
    message: str
    fields: tuple[str, ...] = ()
    switch_on: tuple[str, ...] = ()
    allowed: tuple[str, ...] = ()


@dataclass(frozen=True)
class TargetPickScan:
    """No function in the files of `sources`, outside a test, that picks the
    build target beside store work: the sink picks the store by the build
    target once. Each function `picks_allowed_in` names in its file may, as it
    picks far more than the store by the target. A pick is a name in
    `picks`, or the name of a `const` or `var` outside a test whose value
    holds a pick and, read through parentheses, `comptime`, and `@as`, is one
    of `alias_kinds`, or, written in parentheses or `comptime`, also inside
    `@as`, is any kind but `wrapped_not_alias_kinds`, as the old check took
    such a value; until no new name comes. A value of `field_name_kinds`, an
    @field call, holds a pick only in the names it gives itself, not in its
    object. Store work is a name in `store_calls`, or a field and its object in
    `store_fields`, such as `open` of `Store`, with the object read through
    each side of an `if`, `orelse`, or `catch`. Zig's own parser reads every
    name (zig_facts' `names`): a quoted name is decoded, an @field call's
    name is read through a constant, a branch, `++`, or a multiline string,
    and a comment or another string is no name. Not read, as before: an
    @field name that only a run gives, such as a call's result, a `switch`,
    a labeled block, `@as`, a parameter, or a constant of another file;
    store work named through a constant bound to `Store` or to
    `Store.open`; and a pick beside store work outside any function. A
    `switch` or a labeled block that holds a pick, and a value in
    parentheses or `comptime` that holds one, is an alias even when it only
    uses the pick to choose a type: a false alarm, which a code change
    answers, where a miss would let a store pick through."""

    sources: str | tuple[str, ...]
    message: str
    picks: tuple[str, ...]
    alias_kinds: tuple[str, ...]
    store_calls: tuple[str, ...]
    store_fields: tuple[tuple[str, str], ...] = ()
    wrapped_not_alias_kinds: tuple[str, ...] = ()
    field_name_kinds: tuple[str, ...] = ()
    picks_allowed_in: tuple[tuple[str, str], ...] = ()


TMUX_DOOR_MESSAGE = (
    "fx runs no tmux command, in code or in tests: a unit test that ran tmux itself cleared a live pane's "
    "history on the developer's server. Remove the tmux call:"
)

# A literal HTTP method, as std.http.Client.request's first argument.
REQUEST_METHOD = re.compile(r"\.[A-Z]+")
# A name that ends in uri, such as uri, target_uri, targetUri, or std.Uri.
NAMES_URI = re.compile(r"(?:\b|_)uri\b|Uri\b")
# An Io value as a call's argument: io, the_io, self.io, or io_mod.getIo().
NAMES_IO = re.compile(r"(?:\w+\.)*(?:io|\w+_io|getIo\(\))")


def opens_socket(call: zig_facts.Call) -> bool:
    """Whether `call` opens a connection or looks up a host name:
    std.http.Client's request, which takes a method and a URI (a literal
    method, or any method with the URI next), its fetch, which opens
    through it, its connect on a client (host, port, protocol) and its
    connectTcp and connectProxied forms, each also called on the type (`std.http.Client.request(
    client, ...)`); HostName's connect and lookup, on the type or as methods,
    called on a value with an Io first; a raw connect(2) through posix,
    system, linux, or std.c; getaddrinfo and getnameinfo; and a DNS lookup of
    fx's own. A local socket, such as an
    IpAddress.connect to fx's own listener or a Unix socket to a local
    helper, sends nothing off the machine and is not one. The check reads
    names, not types, so a call it cannot tell from its callee and
    arguments, such as `client.request(method, target, .{})`, passes it."""
    parts = call.callee.split(".")
    name = parts[-1]
    args = call.args
    if name in ("connectTcp", "connectTcpOptions", "connectProxied"):
        return True
    if name in ("request", "fetch", "connect") and "Client" in parts[:-1]:
        return True
    if name in ("connect", "lookup") and ("HostName" in parts[:-1] or (len(parts) > 1 and len(args) == 3 and NAMES_IO.fullmatch(args[0]))):
        return True
    if name == "connect" and len(parts) > 1 and len(args) == 3 and (args[2] in (".plain", ".tls") or "rotocol" in args[2]):
        return True
    if name == "connect" and (parts[-2:-1] in (["posix"], ["system"], ["linux"]) or parts[-3:-1] == ["std", "c"]):
        return True
    if name in ("getaddrinfo", "getnameinfo"):
        return True
    if name == "request" and args:
        return bool(REQUEST_METHOD.fullmatch(args[0]) or (len(args) > 1 and NAMES_URI.search(args[1])))
    return name == "fetch" and bool(args) and args[0].startswith(".{")


def appends_session_log(call: zig_facts.Call) -> bool:
    """Whether `call` appends lines to a session's log through a value
    named `handle`, a session's field or a plain name. The check reads names,
    not types, so the same call through another name passes it."""
    return call.callee.split(".")[-2:] in (["handle", "append"], ["handle", "appendAt"])


# The notebook's lists, whose content every byte the transcript shows comes
# from, and the list methods that change them.
TRANSCRIPT_LISTS = ("entries", "tool_details", "command_output_blocks")
TRANSCRIPT_LIST_CHANGES = frozenset(
    {
        "append",
        "appendAssumeCapacity",
        "appendSlice",
        "appendSliceAssumeCapacity",
        "addOne",
        "addOneAssumeCapacity",
        "insert",
        "insertAssumeCapacity",
        "insertSlice",
        "orderedRemove",
        "swapRemove",
        "replaceRange",
        "replaceRangeAssumeCapacity",
        "pop",
        "resize",
        "clearRetainingCapacity",
        "clearAndFree",
        "shrinkRetainingCapacity",
        "shrinkAndFree",
        "toOwnedSlice",
        "deinit",
    }
)
_LISTS = r"notebook\.(?:entries|tool_details|command_output_blocks)"
# The methods that change an entry, a detail, a block, or a list inside one,
# such as a reply's text.
_ITEM_CHANGES = "|".join(sorted(TRANSCRIPT_LIST_CHANGES | {"hideInline"}))
TRANSCRIPT_WRITE_PATTERNS = (
    # A pointer to a list or to one of its items.
    rf"&[\w.]*\b{_LISTS}\b",
    # A loop that takes each item by pointer.
    rf"\b{_LISTS}\.items(?:\[[^\]\n]*\])?(?:\s*,[^)\n]*)?\)\s*\|\s*\*",
    # An assignment to an item, a field of one, a list, or its length.
    rf"\b{_LISTS}\.items\[[^\]\n]*\][\w.]*\s*=[^=]",
    rf"\b{_LISTS}\s*=[^=]",
    rf"\b{_LISTS}\.items\.len\s*[-+]?=[^=]",
    # A method that changes an item or a list inside one.
    rf"\b{_LISTS}\.items\[[^\]\n]*\](?:\.\w+)*\.(?:{_ITEM_CHANGES})\(",
    rf"@memset\([\w.]*\b{_LISTS}\b",
)
# A local name for a list, its items, or a slice of them, such as
# `const entries = self.notebook.entries.items;`.
TRANSCRIPT_ALIAS = rf"\b(?:const|var)\s+(\w+)\s*(?::[^=]*)?=\s*&?[\w.()]*\b{_LISTS}(?:\.items)?(?:\[[^\]\n]*\])?\s*;"
# A write through such a name: a pointer into it, a loop by pointer, an
# assignment, a changing method, its length, or a fill.
TRANSCRIPT_ALIAS_WRITES = (
    r"&NAME\b(?:\.items)?\[",
    r"\bfor\s*\(\s*NAME\b(?:\.items)?(?:\[[^\]\n]*\])?(?:\s*,[^)\n]*)?\)\s*\|\s*\*",
    r"(?<![\w.])NAME(?:\.items)?\[[^\]\n]*\][\w.]*\s*=[^=]",
    rf"(?<![\w.])NAME(?:\.items)?\[[^\]\n]*\](?:\.\w+)*\.(?:{_ITEM_CHANGES})\(",
    rf"(?<![\w.])NAME\.(?:{_ITEM_CHANGES})\(",
    r"(?<![\w.])NAME(?:\.items)?\.len\s*[-+]?=[^=]",
    r"@memset\(\s*NAME\b",
)


# The setters of src/ui/transcript/runtime.zig that change a tool detail in
# place, each through toolDetailPtr.
TRANSCRIPT_DETAIL_SETTERS = (
    "attachHistoricalBridgeCall",
    "attachHistoricalCancelledCallDetail",
    "attachHistoricalCancelledCommandDetail",
    "attachHistoricalCommandOutput",
    "attachHistoricalMcpToolName",
    "attachHistoricalToolCallWithoutResult",
    "attachHistoricalToolDetailResolved",
    "attachSubagentReportDetail",
    "commitCompactToolRows",
    "commitToolDetailTerminal",
    "commitToolPresentationGroup",
    "keepCancelledSummary",
    "keepShownToolDetail",
    "nameMcpTool",
    "setToolCommandMetadataForEntry",
    "setToolDetailEnd",
    "settleToolDetailAfterTerminal",
)
# The functions of src/ui/transcript/runtime.zig that change the notebook's
# lists themselves: they add, remove, or free details and entries, or hand
# out a pointer to one.
TRANSCRIPT_DETAIL_DOOR = (
    "appendTurnSummaryEntry",
    "attachCommandOutputEntryForLifecycle",
    "clearToolDetails",
    "commitCommandProcessPresentationEntry",
    "commitToolDetailStart",
    "deinit",
    "discardAssistantAttempt",
    "pruneToolDetailsForRetainedEntries",
    "shrinkSpareEntriesCapacity",
    "toolDetailForEntry",
    "toolDetailPtr",
    "trimTranscriptArchiveToNewestPage",
    # A test helper that builds a notebook directly.
    "checkToolDetailResultReplacementAllocationFailures",
)


def writes_transcript(call: zig_facts.Call) -> bool:
    """Whether `call` changes a notebook's entries, tool details, or command
    output blocks with a list method. The check reads names, not types, so
    the same call through another name passes it."""
    parts = call.callee.split(".")
    return len(parts) >= 3 and parts[-3] == "notebook" and parts[-2] in TRANSCRIPT_LISTS and parts[-1] in TRANSCRIPT_LIST_CHANGES


def opens_tool_detail(call: zig_facts.Call) -> bool:
    """Whether `call` takes a tool detail to change, with toolDetailPtr."""
    return call.callee.split(".")[-1] == "toolDetailPtr"


@dataclass(frozen=True)
class NameFrontDoor:
    """Production code outside `module`, everything outside its files'
    top-level test blocks, compares no name with the module's `constant`, through any import
    of the module or a constant bound to it, or with the text `value`: only
    the module's own functions read such a name."""

    module: str
    constant: str
    value: str
    message: str


@dataclass(frozen=True)
class StartDoor:
    """Production code in `sources` starts a process only through the door:
    no call that spawns, runs, execs, or forks (Zig's call facts) outside the
    files `allowed`, except one in a top-level test, one with an argument in
    std.testing, one in a function whose name ends in ForTest, and one in a
    function that `exceptions` names, as (file, function, reason). Each named
    file must be in the tree."""

    sources: str | tuple[str, ...]
    message: str
    allowed: tuple[str, ...] = ()
    exceptions: tuple[tuple[str, str, str], ...] = ()


# The functions whose raw thread start, or detach, predates the thread-start
# check; each still has to move to an owned std.Io task and off this list. The
# closer's thread is kept apart: it ends the process, so nothing waits for it.
# The rule reads every line outside the top-level tests, so the list holds
# starts below a file's first test too; some are helpers that only tests call.
THREAD_STARTS_BEFORE: tuple[tuple[str, str], ...] = (
    ("src/acp/server.zig", "startPromptWithInputId"),
    ("src/builtins/gateway/typesafe_permission_reviewer.zig", "start"),
    ("src/builtins/skills.zig", "copyFileRace"),
    ("src/core/agent/runtime/closer.zig", "start"),
    ("src/core/agent/runtime/parallel_execution.zig", "runParallelCalls"),
    ("src/core/agent/runtime/request_recovery.zig", "heldWhenCloseComesFirst"),
    ("src/core/agent/runtime/request_recovery.zig", "heldWhileClosing"),
    ("src/core/agent/worker_runtime.zig", "startQuestionAsker"),
    ("src/core/app/app_agent_runtime.zig", "askMcpQuestion"),
    ("src/core/app/app_mcp_runtime.zig", "startMenuTools"),
    ("src/core/app/app_mcp_runtime.zig", "startVerbs"),
    ("src/core/app/app_process_runtime.zig", "startAgentWorkerThread"),
    ("src/core/app/app_session_runtime.zig", "installDetached"),
    ("src/core/auth/auth_runtime.zig", "leaveForExit"),
    ("src/core/auth/auth_runtime.zig", "leavePreparationForExit"),
    ("src/core/auth/auth_runtime.zig", "start"),
    ("src/core/auth/browser_callback.zig", "expectResetPreconnectSurvives"),
    ("src/core/auth/google_oauth.zig", "concurrentRefreshCase"),
    ("src/core/auth/login_flow.zig", "start"),
    ("src/core/cli/doctor_probes.zig", "arm"),
    ("src/core/execution/command_runner.zig", "runForegroundSessionBootstrap"),
    ("src/core/execution/managed_execution.zig", "admitCaptured"),
    ("src/core/flight_recorder/flight_recorder.zig", "expectHostileSummaryReplaced"),
    ("src/core/flight_recorder/lab.zig", "runEmit"),
    ("src/core/flight_recorder/lab_script.zig", "executeScriptAction"),
    ("src/core/gateway/gateway_provider.zig", "releaseAfter"),
    ("src/core/gateway/gateway_provider.zig", "start"),
    ("src/core/indexer/scan.zig", "runMain"),
    ("src/core/mcp_host/host.zig", "stop"),
    ("src/core/mcp_host/runtime.zig", "startOwner"),
    ("src/core/notifications/sound.zig", "startDetachedWaiter"),
    ("src/core/permissions/direct_command.zig", "runDirectReadOnly"),
    ("src/core/runner/vercel/test_server.zig", "start"),
    ("src/core/session/session_adapter.zig", "close"),
    ("src/core/session/session_adapter.zig", "crashSession"),
    ("src/core/session/session_adapter.zig", "dropImport"),
    ("src/core/session/session_adapter.zig", "putBodies"),
    ("src/core/session/session_adapter.zig", "start"),
    ("src/core/session/session_catalog_cache.zig", "listActionableCatalog"),
    ("src/core/session/session_persistence.zig", "start"),
    ("src/core/session/session_title_generation.zig", "spawn"),
    # A start in a test that a container holds: Zig's facts mark only
    # top-level tests, and such a start is in no named function.
    ("src/core/session_manager/api.zig", ""),
    # A start in a test that a container holds: Zig's facts mark only
    # top-level tests, and such a start is in no named function.
    ("src/core/session_manager/session.zig", ""),
    ("src/core/session_manager/session.zig", "writeFromTwoThreads"),
    ("src/core/shared/bounded_process.zig", "runLateOutputAfterCancel"),
    ("src/core/shared/cond_wait.zig", "spawnRun"),
    ("src/core/shared/debug_trace.zig", "ensureParentDirRace"),
    ("src/core/shared/http_pool.zig", "warmAsync"),
    ("src/core/shared/io.zig", "makeDirRecursiveRace"),
    ("src/core/shared/net_connect.zig", "start"),
    ("src/core/shared/testing_close_hold.zig", "heldAfterSave"),
    ("src/core/shared/testing_fifo.zig", "start"),
    ("src/core/shared/testing_listener.zig", "start"),
    ("src/core/shared/testing_signal_storm.zig", "start"),
    ("src/core/shared/testing_threads.zig", "spawn"),
    ("src/core/subagent/approval_registry.zig", "expectChangeEndsWait"),
    ("src/core/subagent/managed_owner.zig", "startSlot"),
    ("src/core/subagent/managed_owner.zig", "testCancellationJoin"),
    ("src/core/subagent/tool_host.zig", "start"),
    ("src/core/terminal/client.zig", "admit"),
    ("src/core/terminal/client.zig", "workerMain"),
    ("src/core/terminal/native_session.zig", "afterStop"),
    ("src/core/terminal/native_session.zig", "runLauncher"),
    ("src/core/terminal/native_session.zig", "startBackend"),
    ("src/core/terminal/native_session.zig", "startTimeoutWatcher"),
    ("src/core/terminal/shell_snapshot.zig", "startCaptureLocked"),
    ("src/core/tool_bridge/bridge.zig", "startCalls"),
    ("src/core/tooling/tool_runtime.zig", "nestedBridgeStatus"),
    ("src/core/upgrade/auto_upgrade.zig", "start"),
    ("src/core/upgrade/upgrade_helpers.zig", "start"),
    ("src/core/upgrade/upgrade_runtime.zig", "runInner"),
    ("src/core/workspace/capture_store.zig", "captureBesideFifo"),
    ("src/core/workspace/capture_store.zig", "captureConcurrently"),
    ("src/core/workspace/directory_completion_job.zig", "spawn"),
    ("src/core/workspace/file_index.zig", "expectReapReturnsDuringCleanup"),
    ("src/core/workspace/file_index.zig", "installTestLoader"),
    ("src/core/workspace/file_index.zig", "startLoad"),
    ("src/core/workspace/grep_search.zig", "runParallelScan"),
    ("src/gateway/client.zig", "escFromStuckPooledOpen"),
    ("src/gateway/client.zig", "escFromStuckUnpooledOpen"),
    ("src/gateway/client.zig", "expectBoundedLoopbackCancellation"),
    ("src/gateway/client.zig", "expectCancellableGatewayJsonCancellation"),
    ("src/gateway/client.zig", "expectDirectLoopbackCancellation"),
    ("src/gateway/client.zig", "expectWalkAwayStopsStalledTlsSetup"),
    ("src/gateway/client.zig", "readWatchedBody"),
    ("src/gateway/client.zig", "start"),
    ("src/gateway/configured_transport.zig", "start"),
    ("src/gateway/google_gemini.zig", "start"),
    ("src/gateway/google_gemini_models.zig", "start"),
    ("src/gateway/raw_answer_testing.zig", "abandon"),
    ("src/gateway/raw_answer_testing.zig", "serve"),
    ("src/gateway/stuck_lookup_testing.zig", "cancelOnceStuck"),
    ("src/gateway/xai_grok.zig", "start"),
    ("src/gateway/xai_grok_models.zig", "start"),
    ("src/main.zig", "expectCrashReportSkipsBusySubagent"),
    ("src/main.zig", "expectTraceSnapshotSkipsBusySubagent"),
    ("src/main.zig", "start"),
    ("src/napi_core_main.zig", "createRuntime"),
    ("src/tools/shell/shell.zig", "caseBeforeSlotReserved"),
    ("src/tools/shell/shell.zig", "caseFailsAfterStart"),
    ("src/tools/shell/shell.zig", "caseNamesForgottenTerminal"),
    ("src/tools/shell/shell.zig", "caseWideWindow"),
    ("src/tools/web/http_fetch.zig", "start"),
    ("src/usage/usage.zig", "maybeStartLocked"),
)


# The session log's case of the sink, a plain `*Session` that src/acp could
# use, is reached by its name as a string, which `@field` takes, or by a
# switch over the sink itself, whose `inline else` takes any case; the
# session-store rule's FieldSwitchScan reads both with Zig's parser.
# session_sink.zig's test finds a `.v2` field. The journal's and the snapshot
# store's cases are opaque handles that only session_sink.zig opens, so the
# build refuses every reach into them, and the rule checks only that src/acp
# imports no file that holds a store: the journal's, the snapshot store's,
# and session_persistence.zig, whose JsHostSessionStore also loads and
# commits the host's snapshots.
SESSION_LOG_NAMES = (
    # A host import declared here, such as the snapshot store's own
    # `fx_session_load`, reaches a store with no import of its file at all.
    # Any `extern`, since a string escape can spell the library's name
    # (`"\x66x"`); src/acp declares none.
    r"\bextern\b",
    r"@extern\s*\(",
    # The build target's store pick, which the sink's case types make once
    # (`v2` is `noreturn` where a host keeps no session logs). The rule's
    # TargetPickScan finds a pick of the build target beside store work in
    # src/acp, by `is_wasm`, a name given one, or a wasm architecture check.
    r"\bhas_v2_session_store\b",
    r"\bdurable_sessions\b",
)


# WorkerRuntime's wait methods, the one door to its condition: a one-thread
# host runs its pulse there instead of waiting on a condition no other thread
# can wake.
WORKER_WAIT_DOOR: tuple[tuple[str, str], ...] = (
    ("src/core/agent/worker_runtime.zig", "waitForChange"),
    ("src/core/agent/worker_runtime.zig", "waitForChangeTimeout"),
    ("src/core/agent/worker_runtime.zig", "waitForChangeUntil"),
)


def waits_on_worker_condition(call: zig_facts.Call) -> bool:
    """Whether `call` waits on a worker's condition, `worker_cond`: its wait,
    waitUncancelable, or waitTimeout, or a cond_wait.waitUntil given it. The
    check reads names, not types, so the same wait through another name
    passes it."""
    parts = call.callee.split(".")
    if len(parts) > 1 and parts[-2] == "worker_cond" and parts[-1] in ("wait", "waitUncancelable", "waitTimeout"):
        return True
    return parts[-1] == "waitUntil" and any(arg.lstrip("&").split(".")[-1] == "worker_cond" for arg in call.args)


def starts_thread(call: zig_facts.Call) -> bool:
    """A raw thread start or detach: std.Thread.spawn, under any name that ends
    in Thread, or a handle's detach."""
    return call.callee.endswith("Thread.spawn") or call.callee.endswith(".detach")


# What a module that decides and never acts may not hold in its production
# code: I/O, clocks, threads, allocation, or mutable globals (`globals`).
ACTS = (
    r"std\.(?:Io|fs|posix|os|process|Thread|time|heap|crypto\.random)(?![A-Za-z0-9_])",
    r"std\.debug\.print",
    r"Allocator",
)

# What the session usage module may not hold in its production code: ACTS but
# an allocator, which its caller hands in to read and write the saved record,
# and std.Io.Writer, which writes only to the memory or stream its owner gives
# it, such as an amount formatted into a buffer.
SESSION_USAGE_ACTS = (
    r"std\.(?:fs|posix|os|process|Thread|time|heap|crypto\.random)(?![A-Za-z0-9_])",
    r"std\.Io(?![A-Za-z0-9_]|\.Writer(?![A-Za-z0-9_]))",
    r"std\.debug\.print",
)

# What Zig allows between `pub` and `fn`.
FN_QUALIFIERS = r'(?:(?:inline|noinline|export|extern(?:\s+"[^"\n]*")?)\s+)*'

RULES: dict[str, tuple[FrontDoor | OwnImports | NoReach | Scan | DoorScan | FieldSwitchScan | TargetPickScan | NameFrontDoor | StartDoor, ...]] = {
    "agents": (
        FrontDoor("src/core/agents", "agents.zig", "Only src/core/agents/agents.zig may be imported from outside the agents folder:"),
        NoReach(
            "src/core/agents",
            ("src/ui", "src/core/terminal", "src/main.zig"),
            "An agent holds no screen or terminal state, so src/core/agents may not import src/ui, the terminal runtime, or main.zig:",
            ("src/ui", "src/main.zig"),
            "An agent reaches no screen through the files it imports:",
        ),
    ),
    "child-env": (
        FrontDoor("src/core/child_env", "child_env.zig", "Only src/core/child_env/child_env.zig may be imported from outside the child_env module:"),
        OwnImports("src/core/child_env", "The child_env module may import only std and its own files:"),
    ),
    "compactor": (
        FrontDoor("src/core/compactor", "compactor.zig", "Only src/core/compactor/compactor.zig may be imported from outside the compactor:"),
        OwnImports(
            "src/core/compactor",
            "The compactor may import only shared basics; hand anything else in through its API:",
            names=frozenset({"std", "fuzz_seed", "fuzz_corpus"}),
            paths=tuple(f"src/core/shared/{name}.zig" for name in ("types", "debug_trace", "token_estimate", "text_utils", "io", "history_range", "testing_allocator", "json_decode", "sort_utils", "chat_totals", "agent_frame"))
            + ("src/core/config/model_capabilities.zig", "src/core/config/model_provider.zig", "src/core/config/auto_compact_percent.zig"),
        ),
    ),
    "continuation": (
        FrontDoor("src/core/continuation", "continuation.zig", "Only src/core/continuation/continuation.zig may be imported from outside the continuation module:"),
        OwnImports("src/core/continuation", "The continuation module may import only std and its own files:"),
        Scan("src/core/continuation", ACTS, "The continuation module decides and never acts: no I/O, clocks, threads, allocation, or mutable globals outside its tests:", globals=True),
    ),
    "gateway-routing": (
        Scan(
            "src",
            (
                # A hand copy of GatewayRouting.on: the provider_order or
                # provider_strict a request gets, set when the provider is
                # AI Gateway, on one line either way round.
                r"\bprovider_(?:order|strict)\s*=[^=;]*==\s*\.gateway\b",
                r"\.gateway\b[^;]*\bprovider_(?:order|strict)\s*=[^=]",
                # A request's options routed by hand rather than by
                # GatewayRouting.apply.
                r"\b\w*options\.provider_(?:order|strict)\s*=[^=]",
            ),
            "Only GatewayRouting in src/core/config/model_capabilities.zig decides the AI Gateway routing a request "
            "sends (RULES.md A4): take the session's routing for the request's own provider with GatewayRouting.on, "
            "and give it to the request with GatewayRouting.apply, not by hand:",
            # Code after a file's first test too: the hand copies in fx ask,
            # fx acp, and the subagent adapter sat below tests.
            outside_tests=False,
            allowed=("src/core/config/model_capabilities.zig",),
        ),
    ),
    "folder-trust": (
        FrontDoor("src/core/folder_trust", "folder_trust.zig", "Only src/core/folder_trust/folder_trust.zig may be imported from outside the folder trust module:"),
        OwnImports(
            "src/core/folder_trust",
            "The folder trust module may import only std, its own files, shared basics, the workspace path helpers, the file identity type, and the fuzz helpers:",
            names=frozenset({"std", "builtin", "fuzz_seed", "fuzz_corpus"}),
            paths=tuple(f"src/core/shared/{name}.zig" for name in ("fmt_rt", "collections", "io", "profile_paths", "debug_trace", "text_utils", "testing_fifo", "testing_tmpfs"))
            + ("src/core/workspace/pathing.zig", "src/core/tooling/file_mutation_contract.zig"),
        ),
    ),
    "hooks": (
        FrontDoor("src/hooks", "hooks.zig", "Only src/hooks/hooks.zig may be imported from outside the hooks engine:"),
        OwnImports(
            "src/hooks",
            "The hooks engine may import only std, its own files, and the regex front door:",
            paths=("src/core/regex/regex.zig",),
        ),
        OwnImports(
            ("src/core/regex/regex.zig",),
            "The regex front door that hooks import may import only std:",
            own=False,
        ),
        Scan(
            "src/hooks",
            (
                # The engine writes through a writer its host hands in.
                r"std\.Io(?!\.Writer)",
                r"std\.(?:fs|posix|os|process|Thread|time|net)(?![A-Za-z0-9_])",
                r"std\.crypto\.random(?![A-Za-z0-9_])",
                r"std\.debug\.print",
                r"std\.heap\.(?:page_allocator|c_allocator|raw_c_allocator|smp_allocator|wasm_allocator|DebugAllocator|GeneralPurposeAllocator)(?![A-Za-z0-9_])",
            ),
            "The hooks engine does no I/O of its own: no files, processes, threads, clocks, random numbers, printing, or mutable globals outside its tests:",
            globals=True,
        ),
        Scan(
            ("src/core/regex/regex.zig",),
            (
                r"std\.(?:Io|fs|posix|os|process|Thread|time|net)(?![A-Za-z0-9_])",
                r"std\.crypto\.random(?![A-Za-z0-9_])",
                r"std\.debug\.print",
                r"std\.heap\.(?:page_allocator|c_allocator|raw_c_allocator|smp_allocator|wasm_allocator|DebugAllocator|GeneralPurposeAllocator)(?![A-Za-z0-9_])",
            ),
            "The regex front door that hooks import does no I/O of its own: no files, processes, threads, clocks, random numbers, printing, or mutable globals outside its tests:",
            globals=True,
        ),
        OwnImports(
            "src/libfx/hooks",
            "The libfx hooks module decides and imports only std and its own files:",
        ),
        Scan(
            "src/libfx/hooks",
            (
                r"std\.Io(?!\.Writer)",
                r"std\.(?:fs|posix|os|process|Thread|time|net)(?![A-Za-z0-9_])",
                r"std\.crypto\.random(?![A-Za-z0-9_])",
                r"std\.debug\.print",
                r"std\.heap\.(?:page_allocator|c_allocator|raw_c_allocator|smp_allocator|wasm_allocator|DebugAllocator|GeneralPurposeAllocator)(?![A-Za-z0-9_])",
            ),
            "The libfx hooks module does no I/O of its own: no files, processes, threads, clocks, random numbers, printing, or mutable globals:",
            globals=True,
        ),
        FrontDoor("src/host/hooks", "hooks.zig", "Only src/host/hooks/hooks.zig may be imported from outside the host hooks module:"),
        OwnImports(
            "src/host/hooks",
            "The host hooks module may import only std, its own files, the libfx hooks module, and the shared helpers it runs on:",
            names=frozenset({"std", "builtin", "libfx_hooks"}),
            paths=(
                "src/core/shared/debug_trace.zig",
                "src/core/shared/error_words.zig",
                "src/core/shared/input_loop_guard.zig",
                "src/core/shared/json_depth.zig",
                "src/core/shared/net_connect.zig",
                "src/core/shared/poll_once.zig",
                "src/core/shared/process_group.zig",
                "src/core/execution/process_tree.zig",
                "src/core/shared/testing_fifo.zig",
                "src/core/shared/testing_pid.zig",
                "src/core/shared/testing_signal_storm.zig",
                "src/core/folder_trust/folder_trust.zig",
                "src/core/shared/io.zig",
                "src/core/shared/profile_paths.zig",
                "src/core/shared/text_utils.zig",
                "src/core/child_env/child_env.zig",
                "src/core/config/config_runtime.zig",
                "src/core/config/experiment_build.zig",
                "src/core/hosts/target.zig",
            ),
        ),
    ),
    "indexer": (
        FrontDoor("src/core/indexer", "indexer.zig", "Only src/core/indexer/indexer.zig may be imported from outside the indexer:"),
        OwnImports(
            "src/core/indexer",
            "The indexer may import only std, its own files, io.zig and debug_trace.zig:",
            names=frozenset({"std", "builtin", "fuzz_seed", "fuzz_corpus"}),
            paths=("src/core/shared/io.zig", "src/core/shared/debug_trace.zig"),
        ),
        Scan(
            "src/core/indexer",
            (r"std\.process", r"posix_spawn", r"execv[pe]*\(", r"fork\(", r"popen\("),
            "The indexer must never start a process:",
            outside_tests=False,
            view="text",
        ),
        Scan(
            (
                "src/core/workspace/file_index.zig",
                "src/core/workspace/tool_files.zig",
                "src/core/workspace/grep_search.zig",
                "src/tools/filesystem/glob_files.zig",
                "src/tools/filesystem/grep_files.zig",
            ),
            (r"std\.process\.(?:run|spawn|Child)", r"safe_git"),
            "@-completion, glob_files and grep_files must list files through the indexer and never start a process:",
            view="text",
            # Test helpers after their file's first test, which run git to
            # set up a repository for the tests.
            allowed_in=(
                ("src/core/workspace/file_index.zig", "runGitForTest"),
                ("src/core/workspace/grep_search.zig", "runGitForTest"),
                ("src/tools/filesystem/glob_files.zig", "runGitForTest"),
            ),
        ),
    ),
    "live-steering": (
        FrontDoor("src/core/live_steering", "live_steering.zig", "Only src/core/live_steering/live_steering.zig may be imported from outside the live steering module:"),
        OwnImports("src/core/live_steering", "The live steering module may import only std and its own files:"),
        Scan("src/core/live_steering", ACTS, "The live steering module decides and never acts: no I/O, clocks, threads, allocation, or mutable globals outside its tests:", globals=True),
        Scan(
            ("src/core/live_steering/live_steering.zig",),
            (
                # A second operation: any public function but State.step.
                rf"\bpub\s+{FN_QUALIFIERS}fn\s+(?!step\s*\()",
                # A re-export: a public constant whose value is an import, a
                # name in another namespace, or a function under another name,
                # such as `pub const decide = State.step;`.
                r"\bpub\s+const\s+\w+\s*(?::[^=]*)?=\s*&?\s*(?:@import\b|[a-z_]\w*\s*\.|(?:[A-Z]\w*\s*\.\s*)+[a-z_]\w*\s*;)",
            ),
            "State.step is the only operation of the live steering module, so every host decides each event the same way "
            "(RULES.md A1, RULES A3). Keep other functions private, and declare public types and constants in "
            "live_steering.zig itself rather than re-exporting them:",
        ),
        Scan(
            "src/core/live_steering",
            # A method of a type: zig fmt indents every declaration inside one.
            (rf"^\s+pub\s+{FN_QUALIFIERS}fn\b",),
            "A type in a private live steering file has no public methods: State's fields reach every caller, so a "
            "method there would be a second operation. Give the front door a top-level function instead:",
            allowed=("src/core/live_steering/live_steering.zig",),
        ),
    ),
    "process-door": (
        StartDoor(
            "src",
            "Every child fx starts goes through the process door, src/core/shared/process_group.zig (spawn, runChild, "
            "run, spawnOutliving): from a close's save no child starts, and a close stops every child the door lists "
            "(tests/tla/recovery/HeadlessClose.tla CloseStop, NoStepAfterClose). Start the child there, not with "
            "std.process or a raw spawn, exec, or fork:",
            allowed=(
                "src/core/shared/process_group.zig",
                # The posix_spawn shim that the door's spawns reach on macOS.
                "src/core/shared/darwin_process_spawn.zig",
            ),
            exceptions=(
                ("src/core/app/app_entry_runtime.zig", "replaceProcessDefault", "an exec of fx itself, which starts no child"),
                ("src/core/execution/command_runner.zig", "runForegroundSessionBootstrap", "runs in the foreground supervisor's own process, not fx's"),
                ("src/core/terminal/native_session.zig", "runLauncher", "runs in the terminal launcher's own process, not fx's"),
                ("src/mcp/io/process.zig", "directSpawn", "the MCP engine's default for its own lab; fx hands in the door"),
                ("src/mcp/io/process.zig", "directOutliving", "the MCP engine's default for its own lab; fx hands in the door"),
            ),
        ),
    ),
    "image-fit": (
        FrontDoor("src/core/images/image_fit", "image_fit.zig", "Only src/core/images/image_fit/image_fit.zig may be imported from outside the image_fit module:"),
        OwnImports(
            "src/core/images/image_fit",
            "The image_fit module may import only std and its own files; its tests may also use the shared fuzz and allocator helpers:",
            names=frozenset({"std", "fuzz_seed", "fuzz_corpus"}),
            paths=("src/core/shared/testing_allocator.zig",),
        ),
    ),
    "recovery": (
        FrontDoor("src/core/recovery", "recovery.zig", "Only src/core/recovery/recovery.zig may be imported from outside the recovery module:"),
        OwnImports("src/core/recovery", "The recovery module may import only std and its own files:"),
        Scan("src/core/recovery", ACTS, "The recovery module decides and never acts: no I/O, clocks, threads, allocation, or mutable globals outside its tests:", globals=True),
    ),
    "request-door": (
        DoorScan(
            "src",
            opens_socket,
            (),
            "Every request fx sends opens through net_proxy.open, and web_fetch's own lookups and connects go through "
            "src/tools/web/http_fetch.zig; both hold once a close saved the turns "
            "(tests/tla/recovery/HeadlessClose.tla NoStepAfterClose). Open requests and connections there, not with "
            "std.http.Client or a raw connect(2):",
            allowed=(
                "src/core/shared/net_proxy.zig",
                "src/core/shared/ipv6_loopback.zig",
                # fx's connect for the process std.Io, which std.http's
                # connects reach only under net_proxy.open.
                "src/core/shared/net_connect.zig",
                # web_fetch's pinned client, which holds before each lookup
                # and each connect.
                "src/tools/web/http_fetch.zig",
                # The MCP engine imports only std. Its host hands in how a
                # request opens, and fx's hands in net_proxy.open; this is
                # the default for the engine's own lab, and the one place the
                # engine opens a socket.
                "src/mcp/host.zig",
            ),
            # Test fixtures after their file's first test.
            allowed_decls=(
                ("src/gateway/client.zig", "FirstOpenStalls"),
                ("src/gateway/client.zig", "RequestOpenProbe"),
                ("src/gateway/client.zig", "StuckLookupOpen"),
                ("src/mcp/io/http.zig", "bypassingRequest"),
            ),
        ),
    ),
    "session-log-writer": (
        DoorScan(
            "src",
            appends_session_log,
            (),
            "Only Session.writeHeld appends to a session's log: once a close reached the session, Session.admit refuses every "
            "end of a turn that did not complete, so the turn stays open for the next launch "
            "(tests/tla/recovery/HeadlessClose.tla CloseResumes). Write through it:",
            allowed=("src/core/session_manager",),
            allowed_in=(("src/core/session/session_adapter.zig", "writeHeld"),),
        ),
    ),
    "thread-start": (
        # Every line outside the top-level tests: production code
        # below a file's first test starts threads too.
        DoorScan(
            "src",
            starts_thread,
            (),
            "Every thread fx starts has one owner that stops it and waits for it (RULES.md D7): run new background "
            "work as a std.Io task (io.concurrent or std.Io.Group) that its owner awaits or cancels, not with "
            "std.Thread.spawn or .detach(). The sites in the rule's list predate this check and still have to move "
            "to owned std.Io tasks:",
            allowed_in=THREAD_STARTS_BEFORE,
        ),
    ),
    "worker-wait": (
        DoorScan(
            "src",
            waits_on_worker_condition,
            (),
            "Every wait on a worker's condition goes through WorkerRuntime.waitForChange, waitForChangeTimeout, or "
            "waitForChangeUntil: on a one-thread host, the browser terminal, no other thread can wake the condition, so "
            "those waits run the app's pulse instead, which shows a question, takes its answer, and stops the turn. "
            "Wait there:",
            allowed_in=WORKER_WAIT_DOOR,
            # Test helpers after their file's first test.
            allowed_decls=(
                ("src/core/agent/worker_runtime.zig", "waitForPermissionsInLine"),
                ("src/core/subagent/managed_owner.zig", "waitForStopRequest"),
                ("src/core/subagent/tool_host.zig", "FixtureRelease"),
                ("src/core/subagent/tool_host.zig", "waitForBlockedOnUser"),
            ),
        ),
    ),
    "tmux-door": (
        Scan(
            "src",
            (
                # tmux as a program's name: the first word of an argv, also
                # after env, nice, or the like by name or path, a constant or
                # a variable set to it, a default or a fallback, a return
                # value, an argv append, insert, or index, a field named for a
                # program, or a call argument before its arguments.
                r'(?:^|\{)\s*"tmux"\s*[,}]',
                r'"(?:[^"\s]*/)?(?:env|exec|nice|nohup|setsid|stdbuf|sudo|timeout)"\s*,[^;\n]*"tmux"\s*[,}]',
                # tmux as any word of an argv before one of its options or
                # commands, whatever wrapper comes before it.
                r'"(?:[^"\s/]*/)*tmux"' + tmux_argv_next(),
                r'\b(?:const|var)\s+\w+\s*(?::[^=\n]+)?=\s*"tmux"\s*;',
                r'^\s*\w+\s*=\s*"tmux"\s*;',
                r'\]\s*=\s*"tmux"\s*;',
                r'\b(?:return|orelse|else|catch)\s+"tmux"',
                r'\b(?:append|insert)\w*\([^;\n]*"tmux"\s*\)',
                r'\b(?:program|exe|executable|cmd|command|binary|bin)\s*(?::[^=\n]+)?=\s*"tmux"',
                r'[(,]\s*"tmux"\s*,\s*&',
                # tmux by its path: "/usr/bin/tmux".
                r'/tmux"',
            ),
            TMUX_DOOR_MESSAGE,
            # Tests too: the test that cleared a live pane's history was one.
            outside_tests=False,
            # The command's name is a string; a comment runs nothing.
            view="code_and_strings",
        ),
        Scan(
            "src",
            (
                # tmux in a shell command's text, in a string or a multiline
                # string, with a flag, one of its commands, or a shell
                # variable: "tmux -L x ls", "tmux -Ldefault ls", "cd /tmp &&
                # tmux kill-server; true", "tmux clearhist", "tmux $cmd". A
                # command ends at any character but a letter, a digit, "_",
                # or "-", so "tmux ls-files" is not "tmux ls". A message that
                # names tmux, such as "tmux allow-passthrough is off", is not
                # one.
                r'(?:"|\\\\)[^"\n]*' + tmux_shell_text(),
            ),
            TMUX_DOOR_MESSAGE,
            outside_tests=False,
            # Only a string holds a shell command's text, so text after a
            # string, such as a comment, is not one.
            view="strings",
        ),
    ),
    "tool-bridge": (
        FrontDoor("src/core/tool_bridge", "tool_bridge.zig", "Only src/core/tool_bridge/tool_bridge.zig may be imported from outside the tool bridge module:"),
        OwnImports(
            "src/core/tool_bridge",
            "The tool bridge may import only std, its own files, shared basics, the JSON depth limits, command_runner.zig, the child_env front door, and the fx mcp call client that bridge.zig's tests drive:",
            names=frozenset({"std", "builtin", "fuzz_seed", "fuzz_corpus"}),
            paths=tuple(f"src/core/shared/{name}.zig" for name in ("types", "io", "fmt_rt", "debug_trace", "poll_once", "text_utils", "json_depth"))
            + ("src/core/mcp/server_json_depth.zig", "src/core/execution/command_runner.zig", "src/core/child_env/child_env.zig", "src/core/mcp_host/mcp_call_client.zig"),
        ),
    ),
    "toolbox": (
        NameFrontDoor(
            "src/core/tooling/toolbox.zig",
            "tool_name",
            "toolbox",
            "Only src/core/tooling/toolbox.zig compares a name with the toolbox tool's; ask toolbox.isCall or toolbox.isAdvertised, which a build without toolbox answers too:",
        ),
    ),
    "session-store": (
        NoReach(
            "src/acp",
            (
                "src/core/session/libfx_journal.zig",
                "src/core/session/js_host_session_store.zig",
                # Its JsHostSessionStore reaches the wasm host's snapshot store too.
                "src/core/session/session_persistence.zig",
                # The wasm host's wait for its journal, which fx-core.wasm's
                # entry gives as `acp_runner.Config.journal_flush`.
                "src/core/hosts/js_host_journal.zig",
            ),
            "src/acp reaches a session's store only through its sink (src/core/session/session_sink.zig), so no code "
            "here holds a journal or a snapshot, and every fact a session keeps names its barrier once (RULES.md A4). "
            "Call the sink:",
            (),
            "",
        ),
        Scan(
            "src/acp",
            SESSION_LOG_NAMES,
            "src/acp reaches a session's store only through its sink (src/core/session/session_sink.zig): no host "
            "import declared here, and no pick of the store by the build target, which the sink's case types make "
            "once (RULES.md A4). Call the sink:",
            # Every pattern is code: a string that names one is text.
            view="code",
            outside_tests=True,
            multiline=True,
        ),
        FieldSwitchScan(
            "src/acp",
            "src/acp reaches a session's store only through its sink (src/core/session/session_sink.zig): no switch "
            "over the sink, no @field of its session log's case, `v2`, and no @field that picks the store by the "
            "build target (RULES.md A4). Call the sink:",
            # The store picks the Scan above finds as names, named by a string.
            fields=("v2", "durable_sessions", "has_v2_session_store"),
            switch_on=("sink",),
        ),
        TargetPickScan(
            "src/acp",
            "src/acp reaches a session's store only through its sink (src/core/session/session_sink.zig): no function "
            "picks the build target beside store work, which the sink's case types pick once (RULES.md A4). Call "
            "the sink:",
            # host_target.is_wasm, a wasm architecture check such as
            # builtin.target.cpu.arch.isWasm() or .wasm32, and the session
            # log's host capability.
            picks=("is_wasm", "isWasm", "wasm32", "wasm64", "durable_sessions"),
            # A value that only an `if` chooses by the pick, such as an import,
            # is no alias, nor is a builtin call but @field, the pick itself. A
            # switch or a labeled block can give the pick itself, such as a
            # switch on the CPU arch to true or false, so each is one: a miss
            # lets a store pick through, and a false alarm only asks for a
            # code change.
            alias_kinds=(
                "identifier", "field_access", "bool_not", "bool_and", "bool_or", "equal_equal", "bang_equal",
                "call_one", "call_one_comma", "call", "call_comma", "try", "unwrap_optional", "orelse", "catch", "@field",
                "switch", "switch_comma", "block", "block_semicolon", "block_two", "block_two_semicolon",
            ),
            # The old check took any value in parentheses or `comptime` that
            # holds a pick, such as `comptime @intFromBool(pick) > 0`; so does
            # this one, but for an `if` that chooses by the pick and a builtin
            # that takes only its type.
            wrapped_not_alias_kinds=("if", "if_simple", "@TypeOf", "@typeInfo", "@typeName", "@sizeOf", "@bitSizeOf", "@alignOf"),
            # @field(if (host_target.is_wasm) A else B, "name") picks by
            # the target but gives the name `name`, which picks nothing.
            field_name_kinds=("@field",),
            # The sink's calls, the stores' constructors and doors, and the
            # session/* handlers whose store depends on the build target.
            store_calls=(
                "wholeSessionChanged", "wholeSessionCompacted", "commitWasmSessionLocked", "createSnapshot",
                "loadSnapshot", "listSnapshots", "removeSnapshot", "createLog", "openLog", "openLogStore",
                "openFromEnv", "preferenceChosen", "snapshot_door", "journal_flush", "js_host_journal",
                "handleNewWasmSession", "handleLoadWasmSession", "handleListWasmSessions", "handleRemoveWasmSession",
            ),
            # The session log store's constructor.
            store_fields=(("Store", "open"),),
            # The session/* dispatch picks fx-core.wasm's handler set, which
            # differs from the native one in far more than the store (hooks,
            # MCP, the client's system prompt, catalogs): host kind.
            picks_allowed_in=(("src/acp/server.zig", "dispatch"),),
        ),
    ),
    "session-usage": (
        FrontDoor("src/core/session_usage", "session_usage.zig", "Only src/core/session_usage/session_usage.zig may be imported from outside the session usage module:"),
        OwnImports(
            "src/core/session_usage",
            "The session usage module may import only std and its own files, so tests/tla/drivers/session_usage/walk.ts builds it alone:",
            names=frozenset({"std", "fuzz_seed", "fuzz_corpus"}),
        ),
        Scan(
            "src/core/session_usage",
            SESSION_USAGE_ACTS,
            "The session usage module is pure: no I/O, clocks, threads, heaps of its own, or mutable globals outside its tests:",
            globals=True,
            # The fuzz test's body, which std.testing.fuzz takes as a
            # function, so it cannot sit inside the test block.
            allowed_in=(("src/core/session_usage/session_usage.zig", "fuzzSavedValue"),),
        ),
    ),
    "task-snapshot": (
        FrontDoor("src/core/task_snapshot", "task_snapshot.zig", "Only src/core/task_snapshot/task_snapshot.zig may be imported from outside the task snapshot module:"),
        OwnImports("src/core/task_snapshot", "The task snapshot module may import only std and its own files:"),
        Scan(
            "src/core/task_snapshot",
            ACTS,
            "The task snapshot board only keeps facts, so a report never waits: no I/O, clocks, threads, allocation, or mutable globals outside its tests:",
            globals=True,
        ),
    ),
    "team-readiness": (
        FrontDoor("src/core/team_readiness", "team_readiness.zig", "Only src/core/team_readiness/team_readiness.zig may be imported from outside the team readiness module:"),
        OwnImports("src/core/team_readiness", "The team readiness module may import only std and its own files:"),
        Scan("src/core/team_readiness", ACTS, "The team readiness module decides and never acts: no I/O, clocks, threads, allocation, or mutable globals outside its tests:", globals=True),
    ),
    "turn-settings": (
        Scan(
            "src",
            (r"\.agent_turn_settings\b",),
            "Only WorkerRuntime reads or writes its agent_turn_settings, and only under worker_mutex, because its worker "
            "thread reads and changes them while a turn runs. Use its locked methods, such as fastMode, ultrafastMode, "
            "turnSettingsCopy, or a syncQueuedPrompt setter:",
            # Production code below a file's first test, too; a test sets up a
            # worker that runs no thread.
            outside_tests=True,
            allowed=("src/core/agent/worker_runtime.zig",),
        ),
        # The same field named by a string: @field(worker, "agent_turn_settings").
        FieldSwitchScan(
            "src",
            "Only WorkerRuntime reads or writes its agent_turn_settings, and only under worker_mutex, because its worker "
            "thread reads and changes them while a turn runs. Use its locked methods, such as fastMode, ultrafastMode, "
            "turnSettingsCopy, or a syncQueuedPrompt setter:",
            fields=("agent_turn_settings",),
            allowed=("src/core/agent/worker_runtime.zig",),
        ),
    ),
    "transcript-write": (
        DoorScan(
            ("src", "benchmarks"),
            writes_transcript,
            TRANSCRIPT_WRITE_PATTERNS,
            "Only the transcript store, the command output runtime, and the detail door of src/ui/transcript/runtime.zig "
            "change a notebook's entries, tool details, or command output blocks, so each change passes one place that "
            "knows what it changed (RULES.md A3). Change them there, through a store function or a detail setter:",
            allowed=(
                "src/ui/transcript/store.zig",
                "src/ui/transcript/command_output_runtime.zig",
                # Fixtures, which build a notebook directly before its first
                # preparation.
                "src/ui/transcript/runtime_tests.zig",
                "benchmarks/approval_review.zig",
            ),
            allowed_in=tuple(("src/ui/transcript/runtime.zig", name) for name in TRANSCRIPT_DETAIL_DOOR),
            alias=TRANSCRIPT_ALIAS,
            alias_writes=TRANSCRIPT_ALIAS_WRITES,
        ),
        DoorScan(
            ("src", "benchmarks"),
            opens_tool_detail,
            (),
            "Only the detail setters of src/ui/transcript/runtime.zig take a tool detail to change with toolDetailPtr. "
            "Read one with toolDetailForEntry, or add a setter:",
            allowed_in=tuple(("src/ui/transcript/runtime.zig", name) for name in TRANSCRIPT_DETAIL_SETTERS),
        ),
    ),
    "transcript-derived": (
        FrontDoor(
            "src/ui/transcript/derived",
            "derived.zig",
            "Only src/ui/transcript/derived/derived.zig may be imported from outside the transcript's derived state:",
        ),
        OwnImports(
            "src/ui/transcript/derived",
            "The transcript's derived state may import only std, the transcript entries, and the tool-group projection:",
            paths=(
                "src/ui/render_engine/transcript_blocks.zig",
                "src/ui/transcript/tool_group_projection.zig",
                "src/core/shared/testing_allocator.zig",
            ),
        ),
    ),
    "capability-resolver": (
        Scan(
            "src",
            (r"\b\w*resolver\.state\b",),
            "Only CapabilityResolver reads its own state. Ask it whether the catalog answered with answered(), the one "
            "rule for every check that depends on the catalog, or for the models it lists with catalogEntries():",
            outside_tests=False,
            allowed=("src/core/gateway/gateway_provider.zig",),
        ),
    ),
}


class CheckError(Exception):
    """A file or a git listing the check cannot read, with the reason."""


@dataclass(frozen=True)
class Import:
    """One @import: the file that holds it, its line, its decoded target, the
    path of the file it names (None for a module), and that file's real path
    when it is inside the repository."""

    file: str
    line: int
    target: str
    path: str | None
    real: str | None

    def shown(self) -> str:
        return f'{display(self.file)}:{self.line}:@import("{display(self.target)}")'

    def paths(self) -> tuple[str, ...]:
        """The paths this import names: as written, and the file it really is."""
        if self.path is None:
            return ()
        return (self.path,) if self.real in (None, self.path) else (self.path, self.real)


def plain_rule_path(path: str) -> bool:
    """Whether a rule may name `path`: each part between its slashes is a
    name other than `.` and `..`. So it is relative to the repository and is
    its own normal form, the spelling git, `import_path`, and `real_path`
    give each file, which `inside` and the rules' lists compare as written.
    `src/core/recovery/`, `./src`, `..`, `/src`, and `//src` each name a
    folder that can be there, but no file of the tree by that spelling. A
    NUL byte names no file at all."""
    return "\0" not in path and all(part not in ("", ".", "..") for part in path.split("/"))


def pathspec(path: str, *, exclude: bool = False) -> str:
    """The git pathspec that names `path` as written, to list it or, with
    `exclude`, to leave it out. git reads a pathspec that starts with `:` as
    magic, and one with `*`, `?`, or `[` as a pattern, an excluded one too,
    and then lists or leaves out other files than the rule names, so each
    is `literal`. Every pathspec the check gives git is built here."""
    magic = "exclude,literal" if exclude else "literal"
    return f":({magic}){path}"


def need_plain(path: str) -> None:
    """Fails the check unless a rule may name `path` (`plain_rule_path`). It
    names the plain spelling only when there is one a rule may name."""
    if plain_rule_path(path):
        return
    plain = posixpath.normpath(path)
    hint = f": write {plain}" if plain_rule_path(plain) else ""
    shown = path or '""'
    raise CheckError(f"{shown} is named in a boundary rule but no path matches it as written{hint}")


def inside(path: str, place: str) -> bool:
    """Whether `path` is the file `place` or lies in the folder `place`."""
    return path == place or path.startswith(place + "/")


# The facts a read gives only when asked (zig_facts.read's flags).
VIEWS = ("code", "calls", "functions", "strings", "names", "fn_spans", "bindings")


class Tree:
    """The repository the check reads, each file read once."""

    def __init__(self, root: Path) -> None:
        self.root = root
        self.resolved = root.resolve()
        self.facts: dict[str, zig_facts.Facts] = {}
        self.parsed: dict[str, list[Import]] = {}
        self.reals: dict[str, str | None] = {}
        self.listings: dict[tuple[str, ...], list[str]] = {}
        self.listed: dict[tuple[str, ...], list[str]] = {}

    def listing(self, *pathspecs: str) -> list[str]:
        """Every name git lists for `pathspecs`, tracked or untracked but not
        ignored by a committed .gitignore, as git writes it, and nothing read
        from the disk. The check runs git only here, on this tree alone
        (`clean_git`): a variable such as GIT_LITERAL_PATHSPECS or GIT_DIR, or
        a personal ignore file, such as the clone's own .git/info/exclude,
        would make git list other files or none, and the check pass on
        them."""
        if pathspecs in self.listings:
            return self.listings[pathspecs]
        try:
            result = child_process.run(
                git_command(self.root, "ls-files", "-z", "--cached", "--others", "--exclude-per-directory=.gitignore", "--", *pathspecs),
                timeout_s=GIT_SECONDS,
                env=clean_git_environment(),
            )
        except subprocess.TimeoutExpired:
            raise CheckError(f"git ls-files did not finish in {GIT_SECONDS} s") from None
        except OSError as error:
            # A git that cannot start, such as one whose interpreter is
            # missing, fails the check with the reason, not a traceback.
            raise CheckError(f"cannot run git ls-files: {error.strerror or error}") from None
        if result.returncode != 0:
            reason = result.stderr.decode("utf-8", "surrogateescape").strip()
            raise CheckError(f"git ls-files failed with status {result.returncode}" + (f": {reason}" if reason else ""))
        self.listings[pathspecs] = [os.fsdecode(name) for name in result.stdout.split(b"\0") if name]
        return self.listings[pathspecs]

    def files(self, *pathspecs: str) -> list[str]:
        """Every Zig file git lists for `pathspecs` (`listing`), by its exact
        name, that is a file."""
        if pathspecs not in self.listed:
            self.listed[pathspecs] = sorted({name for name in self.listing(*pathspecs) if name.endswith(".zig") and self.is_file(name)})
        return self.listed[pathspecs]

    def mode(self, path: str) -> int | None:
        """The file mode of `path`, through any link, or None when nothing is
        there: a name git lists that is gone, such as a file deleted but not
        yet staged, or a link to nothing. A link loop or a folder that cannot
        be searched fails the check."""
        try:
            return os.stat(self.root / path).st_mode
        except (FileNotFoundError, NotADirectoryError):
            return None
        except OSError as error:
            raise CheckError(f"cannot read {path}: {error.strerror or error}") from None

    def is_file(self, path: str) -> bool:
        """Whether `path` names a regular file, through any link (`mode`)."""
        mode = self.mode(path)
        return mode is not None and stat.S_ISREG(mode)

    def plain(self, path: str) -> None:
        """Fails the check unless `path` is one a rule may name (`need_plain`),
        after git listed the tree once, with nothing in the tree read: a file
        that cannot be read elsewhere in the tree fails only a rule that reads
        it. Outside a repository git's error is
        the one shown, whatever the order a rule checks its paths in: a rule
        path is not in the tree there only because git cannot say what is.
        git is asked for the whole tree, never for `path`,
        which can hold a NUL byte. Every check of a rule path starts here."""
        self.listing(".")
        need_plain(path)

    def need(self, path: str, folder: bool = False) -> None:
        """Fails the check unless `path` is in the tree, as a folder or a file:
        a rule about a module that moved would check nothing. Every path a
        rule names comes here: it must be one a rule may name (`Tree.plain`,
        which `Tree.sources`, `front_door`, and `name_front_door` also call
        before git reads the path), and it must not lead through a link.
        Otherwise the rule would guard nothing."""
        self.plain(path)
        there = (self.root / path).is_dir() if folder else self.is_file(path)
        if not there:
            raise CheckError(f"{path} is named in a boundary rule but is not in the tree")
        # git lists no file through a link to a folder, and an import is
        # read as the file it really is, so a rule path that leads through
        # a link matches nothing either.
        real = self.real(path)
        if real != path:
            hint = f": write {real}" if real is not None and plain_rule_path(real) else ""
            raise CheckError(f"{path} is named in a boundary rule but leads through a link, so no path matches it as written{hint}")

    def real(self, path: str) -> str | None:
        """The real path of `path` (`real_path`), found once for each path."""
        if path not in self.reals:
            self.reals[path] = real_path(self.resolved, path)
        return self.reals[path]

    def sources(self, sources: str | tuple[str, ...]) -> list[str]:
        """The files of a folder, or the files a rule lists by name, each of
        which must be there."""
        # A path no file matches fails before git reads it, which could
        # refuse it as outside the repository or list nothing for it.
        for name in (sources,) if isinstance(sources, str) else sources:
            self.plain(name)
        if isinstance(sources, str):
            # git is asked first, so outside a repository its error is the one shown.
            files = self.files(pathspec(sources))
            self.need(sources, folder=True)
            return files
        # git is asked for every folder before any name is needed, so a file
        # listed before a folder does not hide git's error.
        listed = {name: self.files(pathspec(name)) for name in sources if not name.endswith(".zig")}
        found = []
        for name in sources:
            if name.endswith(".zig"):
                self.need(name)
                found.append(name)
            else:
                self.need(name, folder=True)
                found += listed[name]
        return found

    def text(self, path: str) -> str:
        """The text of the file `path`, as `zig_text.read` gives it. It is
        read when asked, so the check never holds the whole tree's text at
        once."""
        try:
            return zig_text.read(self.root / path)
        except OSError as error:
            raise CheckError(f"cannot read {path}: {error.strerror or error}") from None

    def load(self, paths: Iterable[str], code: bool = False, calls: bool = False, strings: bool = False, names: bool = False) -> None:
        """Reads the facts of each file of `paths` not read yet, all in one run
        of Zig's parser; with `code`, each file's code view too, with `calls`,
        its calls, with `strings`, its strings view, and with `names`, its
        names, functions, and bindings. A file read again keeps the views it
        had, and only the views it lacks are read: a view is read only when
        a file of the run lacks it."""
        wanted = [view for view, asked in (("code", code), ("calls", calls), ("strings", strings), ("names", names)) if asked]

        def lacking(path: str) -> list[str]:
            facts = self.facts.get(path)
            if facts is None:
                # Not read yet: the default facts and every view asked for.
                return [*wanted, ""]
            if facts.error is not None:
                return []
            return [view for view in wanted if getattr(facts, view) is None]

        lacked = {path: lacking(path) for path in dict.fromkeys(paths)}
        missing = [path for path, views in lacked.items() if views]
        if not missing:
            return
        views = {view for path in missing for view in lacked[path]}
        try:
            read = zig_facts.read(self.root, missing, "code" in views, "calls" in views, "strings" in views, "names" in views)
        except zig_facts.FactsError as error:
            raise CheckError(str(error)) from None
        for path, facts in read.items():
            old = self.facts.get(path)
            if old is not None and old.error is None and facts.error is None:
                # The default facts are the same in every read; a view read
                # before stays when this read did not ask for it.
                facts = dataclasses.replace(
                    facts,
                    **{view: getattr(old, view) for view in VIEWS if getattr(facts, view) is None},
                )
            self.facts[path] = facts

    def facts_of(self, path: str, code: bool = False, calls: bool = False, strings: bool = False, names: bool = False) -> zig_facts.Facts:
        """What Zig reads in the file `path`; a file Zig cannot read fails the check."""
        self.load([path], code, calls, strings, names)
        facts = self.facts[path]
        if facts.error is not None:
            raise CheckError(f"{path}: {facts.error}")
        return facts

    def imports(self, path: str) -> list[Import]:
        """Each @import of the file `path`, read once."""
        if path in self.parsed:
            return self.parsed[path]
        found = []
        for line, target in self.facts_of(path).imports:
            try:
                named = import_path(path, target)
                real = None if named is None else self.real(named)
            except ImportPathError as error:
                raise CheckError(f"{path}:{line}: {error}") from None
            found.append(Import(path, line, target, named, real))
        self.parsed[path] = found
        return found


def front_door(tree: Tree, rule: FrontDoor) -> list[str]:
    door = f"{rule.folder}/{rule.door}"
    # Before git reads the folder (Tree.sources).
    tree.plain(rule.folder)
    tree.plain(rule.door)
    sources = tree.files(".", pathspec(rule.folder, exclude=True), pathspec(UNIT_TEST_LIST, exclude=True), pathspec(FUZZ_ROOT, exclude=True))
    tree.need(rule.folder, folder=True)
    tree.need(door)
    tree.load(sources)
    found = []
    for source in sources:
        for imported in tree.imports(source):
            crossing = next((p for p in imported.paths() if inside(p, rule.folder) and p != door), None)
            if crossing is not None:
                link = f", a link to {display(crossing)}" if crossing != imported.path else ""
                found.append(imported.shown() + link)
    return found


def own_imports(tree: Tree, rule: OwnImports) -> list[str]:
    found = []
    sources = tree.sources(rule.sources)
    # A path the rule allows must be one a rule may name, there, and not
    # through a link, as every rule path is: otherwise it allows nothing.
    need_paths(tree, rule)
    tree.load(sources)
    for source in sources:
        home = source.rsplit("/", 1)[0] if isinstance(rule.sources, tuple) else rule.sources

        def allowed(path: str) -> bool:
            return (rule.own and inside(path, home)) or path in rule.paths

        for imported in tree.imports(source):
            if imported.path is None:
                ok = imported.target in rule.names
            else:
                # A file outside the repository, as written or through a
                # link, is never the module's own.
                ok = imported.real is not None and all(allowed(p) for p in imported.paths())
            if not ok:
                found.append(imported.shown())
    return found


class PathKind(enum.Enum):
    """What a list of paths in a rule may hold."""

    # A file only.
    FILE = enum.auto()
    # A folder, or a file when the path ends in `.zig`.
    PLACE = enum.auto()


# Each list of paths of each kind of rule, in the order its scan needs
# them, and what the list may hold. An entry of a list is a path, or a
# tuple whose first item is the path.
RULE_PATHS: dict[type, tuple[tuple[str, PathKind], ...]] = {
    OwnImports: (("paths", PathKind.FILE),),
    NoReach: (("banned", PathKind.PLACE), ("step_banned", PathKind.PLACE)),
    Scan: (("allowed", PathKind.PLACE), ("allowed_in", PathKind.FILE)),
    DoorScan: (("allowed", PathKind.PLACE), ("allowed_in", PathKind.FILE), ("allowed_decls", PathKind.FILE)),
    FieldSwitchScan: (("allowed", PathKind.PLACE),),
    TargetPickScan: (("picks_allowed_in", PathKind.FILE),),
    StartDoor: (("allowed", PathKind.FILE), ("exceptions", PathKind.FILE)),
}


def need_paths(tree: Tree, rule: object) -> None:
    """Fails the check unless each path of the rule's lists is in the tree as
    its list may hold it (`RULE_PATHS`), asking for each path and kind once,
    in the rule's order, so a missing one is named the same way on every
    run. A folder in a list of files fails, even when another list of the
    rule names it as a place."""
    wanted: dict[tuple[str, bool], None] = {}
    for field, kind in RULE_PATHS[type(rule)]:
        for entry in getattr(rule, field):
            path = entry if isinstance(entry, str) else entry[0]
            wanted[(path, kind is PathKind.PLACE and not path.endswith(".zig"))] = None
    for path, folder in wanted:
        tree.need(path, folder=folder)


def no_reach(tree: Tree, rule: NoReach) -> tuple[list[str], list[str]]:
    # git is asked first, so outside a repository its error is the one shown.
    sources = tree.sources(rule.folder)
    # A banned file or folder that moved would leave the rule nothing to guard.
    need_paths(tree, rule)
    own = set(sources)
    tree.load(sources)
    direct, steps = [], []
    for source in sources:
        for imported in tree.imports(source):
            paths = imported.paths()
            if any(inside(p, place) for p in paths for place in rule.banned):
                direct.append(imported.shown())
                continue
            # A module, a path out of the repository, a file that is not
            # there, or one of the folder's own files, which is checked as a
            # source, leads nowhere. A file reached through a link to a
            # folder, such as agents/sub/x.zig when agents/sub is a link out
            # of the folder, is not one of them: Zig reads it, and its
            # imports, from agents/sub as written. A path that is there but
            # is not a regular file, such as a folder or a named pipe, fails
            # the check: its imports cannot be read.
            if imported.real is None or imported.path in own:
                continue
            mode = tree.mode(imported.path)
            if mode is None:
                continue
            if not stat.S_ISREG(mode):
                raise CheckError(f"{display(imported.file)}:{imported.line} imports {display(imported.path)}, which is not a regular file")
            steps.append(imported)
    tree.load(imported.path for imported in steps)
    one_step = []
    for imported in steps:
        for step in tree.imports(imported.path):
            if any(inside(p, place) for p in step.paths() for place in rule.step_banned):
                one_step.append(f"{imported.shown()} leads to {step.shown()}")
    return direct, one_step


def scan(tree: Tree, rule: Scan) -> list[str]:
    patterns = [re.compile(pattern) for pattern in rule.patterns]
    found = []
    sources = tree.sources(rule.sources)
    need_paths(tree, rule)
    sources = [source for source in sources if not any(inside(source, place) for place in rule.allowed)]
    code = rule.view in ("code", "code_and_strings")
    strings = rule.view in ("strings", "code_and_strings")
    tree.load(sources, code=code, strings=strings)
    for source in sources:
        facts = tree.facts_of(source, code=code, strings=strings)
        text = tree.text(source)
        lines = zig_text.lines(text)
        viewed = view_of(rule.view, facts, text)
        spans = test_spans(facts) if rule.outside_tests else []
        searched = blanked(viewed, spans)
        if rule.multiline:
            joined = zig_text.decode(searched)
            hits = {joined.count("\n", 0, match.start()) + 1 for pattern in patterns for match in pattern.finditer(joined)}
        else:
            read = zig_text.lines(zig_text.decode(searched))
            hits = {number for number, line in enumerate(read, start=1) if any(pattern.search(line) for pattern in patterns)}
        if rule.globals:
            hits |= {line for line, start in facts.globals if not any(first <= start < last for first, last in spans)}
        if rule.allowed_in:
            listed = [(first, last) for first, last, is_test, _reach, name in facts.decls if not is_test and (source, name) in rule.allowed_in]
            hits = {number for number in hits if not any(first <= number <= last for first, last in listed)}
        found += [f"{display(source)}:{number}: {display(lines[number - 1])}" for number in sorted(hits)]
    return found


def test_spans(facts: zig_facts.Facts) -> list[tuple[int, int]]:
    """The bytes of each top-level test of the file: from its first token to
    the end of its last one (see Scan)."""
    return [(start, end) for start, end in facts.test_bytes]


def blanked(searched: bytes, spans: list[tuple[int, int]]) -> bytes:
    """`searched` with every byte in `spans` but a line break blanked to a
    space, as `view_of` blanks the bytes outside a view, so its bytes and
    lines stay the file's."""
    if not spans:
        return searched
    out = bytearray(searched)
    for start, end in spans:
        out[start:end] = out[start:end].translate(BLANK_BUT_LINE_BREAKS)
    return bytes(out)


# Maps every byte to a space but a line break, which stays.
BLANK_BUT_LINE_BREAKS = bytes(byte if byte == 0x0A else 0x20 for byte in range(256))


def view_of(view: str, facts: zig_facts.Facts, text: str) -> bytes:
    """The part of a file's bytes that `view` names (see Scan), every other
    byte but a line break blanked to a space. Each view keeps every byte in
    its place, so its bytes and lines are the file's."""
    if view == "text":
        return text.encode("utf-8", "surrogateescape")
    code = None if facts.code is None else facts.code.encode("utf-8", "surrogateescape")
    strings = None if facts.strings is None else facts.strings.encode("utf-8", "surrogateescape")
    if view == "code" and code is not None:
        return code
    if view == "strings" and strings is not None:
        return strings
    if view == "code_and_strings" and code is not None and strings is not None:
        # A byte is in a code token, in a string, or in neither, so taking the
        # string's byte wherever the code view blanked one joins them.
        return bytes(string if byte == 0x20 else byte for byte, string in zip(code, strings))
    raise CheckError(f"{facts.path}: no {view} view")


def alias_write_lines(rule: DoorScan, code_lines: list[str], functions: Iterable[tuple[int, int, str]]) -> set[int]:
    """The lines that write through a name `rule.alias` binds, from the
    binding to the end of the function that holds it."""
    assert rule.alias is not None
    binding = re.compile(rule.alias)
    found = set()
    for number, line in enumerate(code_lines, start=1):
        match = binding.search(line)
        if match is None:
            continue
        ends = [last for first, last, _ in functions if first <= number <= last]
        end = min(ends) if ends else len(code_lines)
        writes = [re.compile(pattern.replace("NAME", re.escape(match.group(1)))) for pattern in rule.alias_writes]
        found |= {later for later in range(number, end + 1) if any(write.search(code_lines[later - 1]) for write in writes)}
    return found


def door_scan(tree: Tree, rule: DoorScan) -> list[str]:
    patterns = [re.compile(pattern) for pattern in rule.patterns]
    # A rule that reads only calls needs no code view, which costs most of a
    # scan of all of src/ in time and memory.
    code = bool(patterns) or rule.alias is not None
    found = []
    # git is asked first, so outside a repository its error is the one shown.
    every = tree.sources(rule.sources)
    need_paths(tree, rule)
    sources = [source for source in every if not any(inside(source, place) for place in rule.allowed)]
    tree.load(sources, code=code, calls=True)
    for source in sources:
        facts = tree.facts_of(source, code=code, calls=True)
        listed = [(first, last) for first, last, is_test, _public, name in facts.decls if not is_test and (source, name) in rule.allowed_decls]

        def innermost(number: int) -> str:
            holding = [(first, name) for first, last, name in facts.functions or () if first <= number <= last]
            return max(holding)[1] if holding else ""

        spans = test_spans(facts)

        def in_test(start: int) -> bool:
            return any(first <= start < last for first, last in spans)

        def allowed_here(number: int) -> bool:
            return (source, innermost(number)) in rule.allowed_in or any(first <= number <= last for first, last in listed)

        hits = {call.line for call in facts.calls or () if rule.matches(call) and not in_test(call.start)}
        if code:
            code_lines = zig_text.lines(zig_text.decode(blanked(view_of("code", facts, tree.text(source)), spans)))
            hits |= {number for number, line in enumerate(code_lines, start=1) if any(pattern.search(line) for pattern in patterns)}
            if rule.alias is not None:
                hits |= alias_write_lines(rule, code_lines, facts.functions or ())
        hits = {number for number in hits if not allowed_here(number)}
        if hits:
            lines = zig_text.lines(tree.text(source))
            found += [f"{display(source)}:{number}: {display(lines[number - 1])}" for number in sorted(hits)]
    return found


def field_switch_scan(tree: Tree, rule: FieldSwitchScan) -> list[str]:
    found = []
    # git is asked first, so outside a repository its error is the one shown.
    every = tree.sources(rule.sources)
    need_paths(tree, rule)
    sources = [source for source in every if not any(inside(source, place) for place in rule.allowed)]
    tree.load(sources)
    for source in sources:
        facts = tree.facts_of(source)
        # Zig's parser says which calls a top-level test holds, so code on the
        # same line as a test, before or after it, still counts.
        hits = {line for line, in_test, names in facts.fields if not in_test and any(name in rule.fields for name in names)}
        hits |= {line for line, in_test, names in facts.switches if not in_test and any(name in rule.switch_on for name in names)}
        if hits:
            lines = zig_text.lines(tree.text(source))
            found += [f"{display(source)}:{number}: {display(lines[number - 1])}" for number in sorted(hits)]
    return found


def names_between(names: tuple[zig_facts.NameAt, ...], starts: list[int], start: int, end: int) -> tuple[zig_facts.NameAt, ...]:
    """The names of `names`, which zig_facts gives by start, with `starts`
    their starts, that start in the bytes from `start` to `end`."""
    return names[bisect.bisect_left(starts, start) : bisect.bisect_left(starts, end)]


def target_pick_scan(tree: Tree, rule: TargetPickScan) -> list[str]:
    found = []
    # git is asked first, so outside a repository its error is the one shown.
    sources = tree.sources(rule.sources)
    allowed = set(rule.picks_allowed_in)
    need_paths(tree, rule)
    tree.load(sources, names=True)
    for source in sources:
        facts = tree.facts_of(source, names=True)
        assert facts.names is not None and facts.fn_spans is not None and facts.bindings is not None
        starts = [name.start for name in facts.names]
        picks = set(rule.picks)
        aliases = [
            binding
            for binding in facts.bindings
            if not binding.in_test
            and (binding.kind in rule.alias_kinds or (binding.wrapped and binding.kind not in rule.wrapped_not_alias_kinds))
        ]
        added = True
        while added:
            added = False
            for binding in aliases:
                if binding.name in picks:
                    continue
                held = names_between(facts.names, starts, binding.start, binding.end)
                if binding.kind in rule.field_name_kinds:
                    # The call's own names are at its first token; its
                    # arguments' names come after it.
                    held = tuple(name for name in held if name.start == binding.start)
                if any(name.name in picks for name in held):
                    picks.add(binding.name)
                    added = True
        hits = set()
        for span in facts.fn_spans:
            if span.in_test or (source, span.name) in allowed:
                continue
            inside = names_between(facts.names, starts, span.start, span.end)
            picked = any(name.name in picks for name in inside)
            stores = any(
                name.name in rule.store_calls or any((obj, name.name) in rule.store_fields for obj in name.objects) for name in inside
            )
            if picked and stores:
                hits.add(span.line)
        if hits:
            lines = zig_text.lines(tree.text(source))
            found += [f"{display(source)}:{number}: {display(lines[number - 1])}" for number in sorted(hits)]
    return found


def names_constant(tree: Tree, source: str, value: tuple[str, ...], rule: NameFrontDoor) -> bool:
    """Whether `value`, one value an argument of a std.mem.eql call in
    `source` names, is the module's constant or its text."""
    if value[0] == "str":
        return value[1] == rule.value
    if value[0] != "import" or value[2:] != (rule.constant,):
        return False
    try:
        named = import_path(source, value[1])
    except ImportPathError:
        return False
    return named is not None and rule.module in (named, tree.real(named))


def name_front_door(tree: Tree, rule: NameFrontDoor) -> list[str]:
    # Before git reads it (Tree.sources).
    tree.plain(rule.module)
    sources = tree.files(".", pathspec(rule.module, exclude=True))
    tree.need(rule.module)
    tree.load([*sources, rule.module])
    # A constant that the module renamed, made a function, or gave another
    # text would leave the rule matching the wrong name. The value is the one
    # Zig's parser gives the constant, not text on its lines, which a comment
    # or a type can hold.
    if not any(
        public and name == rule.constant and value == rule.value
        for _line, public, name, value in tree.facts_of(rule.module).const_strings
    ):
        raise CheckError(f'{rule.module} does not declare pub const {rule.constant} = "{rule.value}" that a boundary rule names')
    found = []
    for source in sources:
        # An import path that names no file fails the check here too.
        tree.imports(source)
        calls = [call for call in tree.facts_of(source).eql if not call.in_test and any(names_constant(tree, source, value, rule) for value in call.values)]
        if not calls:
            continue
        lines = zig_text.lines(tree.text(source))
        found += [f"{display(source)}:{call.line}: {display(lines[call.line - 1].strip())}" for call in calls]
    return found


def start_door(tree: Tree, rule: StartDoor) -> list[str]:
    # git is asked first, so outside a repository its error is the one shown.
    every = tree.sources(rule.sources)
    need_paths(tree, rule)
    excepted: dict[str, set[str]] = {}
    for path, function, _reason in rule.exceptions:
        excepted.setdefault(path, set()).add(function)
    sources = [source for source in every if source not in rule.allowed]
    tree.load(sources)
    found = []
    for source in sources:
        lines = zig_text.lines(tree.text(source))
        for call in tree.facts_of(source).starts:
            if call.in_test or call.testing:
                continue
            if call.function is not None and (call.function.endswith("ForTest") or call.function in excepted.get(source, ())):
                continue
            found.append(f"{display(source)}:{call.line}: {display(lines[call.line - 1].strip())}")
    return found


def check(tree: Tree, name: str) -> list[tuple[str, list[str]]]:
    """Each broken rule of the boundary `name`, with its message and findings."""
    broken = []
    for rule in RULES[name]:
        if isinstance(rule, FrontDoor):
            broken.append((rule.message, front_door(tree, rule)))
        elif isinstance(rule, OwnImports):
            broken.append((rule.message, own_imports(tree, rule)))
        elif isinstance(rule, NoReach):
            direct, one_step = no_reach(tree, rule)
            broken += [(rule.message, direct), (rule.step_message, one_step)]
        elif isinstance(rule, NameFrontDoor):
            broken.append((rule.message, name_front_door(tree, rule)))
        elif isinstance(rule, DoorScan):
            broken.append((rule.message, door_scan(tree, rule)))
        elif isinstance(rule, StartDoor):
            broken.append((rule.message, start_door(tree, rule)))
        elif isinstance(rule, FieldSwitchScan):
            broken.append((rule.message, field_switch_scan(tree, rule)))
        elif isinstance(rule, TargetPickScan):
            broken.append((rule.message, target_pick_scan(tree, rule)))
        else:
            broken.append((rule.message, scan(tree, rule)))
    return [(message, found) for message, found in broken if found]


def say(line: str) -> None:
    """Writes one line to stderr as UTF-8, whatever the locale's encoding."""
    sys.stderr.buffer.write(line.encode("utf-8", "surrogateescape") + b"\n")
    sys.stderr.buffer.flush()


def main(argv: list[str] | None = None) -> int:
    names = sys.argv[1:] if argv is None else argv
    if not names or any(name not in RULES for name in names):
        say(f"usage: python3 -B -m scripts.check_boundaries NAME..., where NAME is one of {', '.join(RULES)}")
        return 2
    tree = Tree(Path("."))
    try:
        broken = [result for name in names for result in check(tree, name)]
    except CheckError as error:
        say(f"boundary check: {display(str(error))}")
        return 2
    for message, found in broken:
        say(message)
        for line in found:
            say(line)
    return 1 if broken else 0


if __name__ == "__main__":
    sys.exit(main())
