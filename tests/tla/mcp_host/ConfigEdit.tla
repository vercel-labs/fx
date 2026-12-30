---- MODULE ConfigEdit ----
\* How `fx mcp add` and `fx mcp remove` edit ~/.fx/mcp.json (the profile) and
\* a project's .mcp.json, and what fx's reader then loads from the result.
\*
\* Code:
\*   - src/core/mcp_host/config_file.zig update: under the profile lock, read
\*     the file, make the pure edit (`add`, `remove`), run the reader on the
\*     text it would write, and write only when the reader loads the new entry
\*     and the profile's servers key isn't misspelled. A refusal writes
\*     nothing. The existing refusals (a file that isn't JSON, both "mcp" and
\*     "mcpServers", a name that is already there) come first, and so does one
\*     for a file nested past `json_depth.max_depth`: the edit writes the whole
\*     file back, and the JSON writer aborts well before the depth a file can
\*     reach, so fx never renders such a file. The reader has no such limit.
\*   - src/core/mcp/project_config.zig: the reader. An entry it skips is of a
\*     class below; a misspelled key is one `scanSuspiciousProfileKeys` finds.
\*     The scan the reader runs at load gives up on a big file (more than 64
\*     top-level keys, or 64 entries under one key); the scan an edit runs
\*     reads every key.
\*   - src/builtins/mcp.zig inspectLocalConfig, which `fx status` and `fx doctor` read the files with: the reader
\*     `fx mcp list` and the runtime use, so an entry it skips is left out and noted, and never hides another
\*     entry or the other file's (`InspectShown`, `InspectNoted`). A profile that is not JSON stops the runtime, but
\*     the inspection still lists the project's servers beside the error, and `fx doctor mcp` says they were not
\*     checked. The inspection only reads, so it adds no state: its invariants hold in every state.
\*   - src/builtins/mcp.zig composeHostConfigs, and src/acp/sessions.zig appendMcpConfigs: the terminal app's host and an
\*     ACP session that sets `_meta.fx.profileMcpServers` read the files with that reader and compose them with this
\*     one function, so an entry the reader skips never hides a good one from either (`AcpKeepsGood`,
\*     `AcpRunsWhatTheTerminalRuns`). A profile that is not JSON stops the terminal app's host, and costs an ACP
\*     session only the profile's servers. `${VAR}` and names a terminal can't print are not classes here: they are
\*     steps of the same function, which its unit tests and the ACP e2e tests check.
\*   - src/core/app/app_mcp_runtime.zig refreshHost, gateReload, takeReload, holdReloadPastTurn,
\*     src/core/app/app_mcp_reload_job.zig, and src/core/app/input_submit_runtime.zig mcpReloadStillHolds: the
\*     running terminal app's reload of a changed config, off its input loop, and the prompt that waits for it (the
\*     part after `Reload` below).
\*   - src/core/mcp_host/verbs.zig add, remove: print the refusal and exit 1. A remove that
\*     finds no entry exits 1 with "No MCP server named ..." and leaves the file as it was; when
\*     the profile's misspelled servers key holds a server by that name, it adds one line that
\*     names the key and the fix ("hinted"). It reads the key with the scan an edit runs, which
\*     reads every key, and writes nothing.
\*
\* File states. "ok" is JSON the reader loads, "deep" is the same nested past
\* the limit an edit writes back, and "broken" is not JSON, or repeats a key. `NoWriteOfDeep` is a
\* property of one file, whatever the number of names, so the stress config sets Deep = FALSE:
\* the fourth file state alone would more than double its states.
\*
\* Entry classes. "ok" loads from either file. "bad" is skipped from either: a
\* URL that isn't https or loopback http, a user name in the URL, a
\* reserved or duplicate header, a malformed ${ }. "auth" is an Authorization
\* header, which the profile skips and .mcp.json loads. An unset ${VAR} is not
\* a class: the reader holds that server back until the variable is set, and
\* add still saves it.
\*
\* The switches. Checked, KeyScan = "complete", GuardRemove and Atomic = TRUE
\* are that code. The code before it ran no reader check (Checked = FALSE) and
\* never read the profile's keys (KeyScan = "none"). "bounded" is the load
\* scan used for an edit, and Atomic = FALSE a dry run before `update`, which
\* reads the file outside the lock. fx uses neither design: the load scan gives up
\* on a big file, and a dry run misses a key that another fx adds before the write.
EXTENDS Naturals, FiniteSets

CONSTANTS
    Names,        \* server names
    Classes,      \* the entry classes a command can save
    Checked,      \* BOOLEAN: add runs the reader on the new entry
    KeyScan,      \* "none", "bounded" or "complete": what the profile's keys are checked with
    GuardRemove,  \* BOOLEAN: remove checks the key too
    Atomic,       \* BOOLEAN: the reader check and the write are one step under the lock
    Deep          \* BOOLEAN: a file can be nested past the edit's limit (the "deep" state, Deepens and Flattens)

Files == {"profile", "project"}
\* What the profile's misspelled servers key holds: no such key, a server that is not one of Names, or the
\* server of that name.
NoTypo == "no-typo"
OtherTypo == "other"
HeldValues == Names \cup {NoTypo, OtherTypo}
NoEntry == "none"
Entries == Classes \cup {NoEntry}
FileStates == IF Deep THEN {"absent", "ok", "deep", "broken"} ELSE {"absent", "ok", "broken"}
NoPend == [none |-> TRUE]

VARIABLES
    st,         \* each file: "absent", "ok", "deep" (readable, nested past the edit's limit), or "broken" (not JSON, or repeats a key)
    held,       \* the profile's key that looks like a misspelled servers key: what it holds (HeldValues)
    both,       \* the profile has both "mcp" and "mcpServers"
    big,        \* the profile is past the load scan's bound: over 64 top-level keys, or 64 entries under a key
    ent,        \* each file's servers: the entry's class, or NoEntry
    added,      \* ghost: the names an add saved to each file and nothing has changed since
    pend,       \* the dry-run design's verdict, between its check and its write
    last,       \* ghost: how the last step ended: "none", "added", "removed", "refused", "missing", "tamper"
    same,       \* ghost: the last step left the file's bytes as they were
    others,     \* ghost: the last step changed no entry but the one it named
    wroteTypo,  \* ghost: an add or remove wrote a profile whose servers key was misspelled
    wroteDeep,  \* ghost: an add or remove rendered a file nested past the limit, where the JSON writer aborts
    heldHit     \* ghost: the last remove that found no entry was for a name the misspelled key holds

vars == <<st, held, both, big, ent, added, pend, last, same, others, wroteTypo, wroteDeep, heldHit>>

\* The profile has a key that looks like a misspelled servers key, holding servers.
typo == held # NoTypo

Loads(f, c) == c = "ok" \/ (c = "auth" /\ f = "project")

\* What `fx mcp list` shows from file f: nothing from a file the reader can't read.
LoadedNames(f) ==
    IF st[f] \in {"ok", "deep"} THEN {n \in Names : ent[f][n] # NoEntry /\ Loads(f, ent[f][n])} ELSE {}

\* The entries of file f that the reader skips: the file is readable, and the entry's class is one it does not load.
SkippedNames(f) ==
    IF st[f] \in {"ok", "deep"} THEN {n \in Names : ent[f][n] # NoEntry /\ ~Loads(f, ent[f][n])} ELSE {}

\* A profile that is not JSON stops the terminal app's host, whole.
InspectFailed == st["profile"] = "broken"

\* The servers `fx status` and `fx doctor` list from file f, and the entries they note as skipped: each file the
\* reader can read, even beside a profile that is not JSON, so a broken profile hides no server of the project.
InspectShown(f) == LoadedNames(f)
InspectNoted(f) == SkippedNames(f)

\* The servers a host loads from file f: the reader's, which the terminal app's host (`loadHost`) and an ACP session that
\* asks for the profile's servers (`_meta.fx.profileMcpServers`, sessions.zig appendMcpConfigs) both read the files with,
\* and both compose with the same `composeHostConfigs`. So one operator says what each runs. A profile that is not JSON
\* stops the terminal app's host load, whole; an ACP session goes on without the profile's servers.
HostLoads(f) == LoadedNames(f)
TuiRuns(f) == IF InspectFailed THEN {} ELSE HostLoads(f)
AcpRuns(f) == HostLoads(f)

\* The edit finds the misspelled key.
KeyBlocks == typo /\ (KeyScan = "complete" \/ (KeyScan = "bounded" /\ ~big))

\* Refusals `update` already had, from the file as it is.
BaseRefused(f, n) == st[f] \in {"broken", "deep"} \/ (f = "profile" /\ both) \/ ent[f][n] # NoEntry

\* Refusals the reader's check adds, from the file as it is.
ReaderRefused(f, c) == (Checked /\ ~Loads(f, c)) \/ (f = "profile" /\ KeyBlocks)

TypeOK ==
    /\ st \in [Files -> FileStates]
    /\ held \in HeldValues
    /\ both \in BOOLEAN
    /\ big \in BOOLEAN
    /\ ent \in [Files -> [Names -> Entries]]
    /\ added \in [Files -> SUBSET Names]
    /\ pend = NoPend \/ pend \in [f : Files, n : Names, c : Classes, reader : BOOLEAN]
    /\ last \in {"none", "added", "removed", "refused", "missing", "hinted", "tamper"}
    /\ same \in BOOLEAN
    /\ others \in BOOLEAN
    /\ wroteTypo \in BOOLEAN
    /\ wroteDeep \in BOOLEAN
    /\ heldHit \in BOOLEAN

\* Any starting files. A file that isn't readable holds no servers, and only a
\* readable profile has the keys the flags describe.
Init ==
    /\ st \in [Files -> FileStates]
    /\ ent \in [Files -> [Names -> Entries]]
    /\ held \in HeldValues
    /\ both \in BOOLEAN
    /\ big \in BOOLEAN
    /\ \A f \in Files : st[f] \notin {"ok", "deep"} => \A n \in Names : ent[f][n] = NoEntry
    /\ st["profile"] \notin {"ok", "deep"} => ~typo /\ ~both /\ ~big
    /\ added = [f \in Files |-> {}]
    /\ pend = NoPend
    /\ last = "none"
    /\ same = TRUE
    /\ others = TRUE
    /\ wroteTypo = FALSE
    /\ wroteDeep = FALSE
    /\ heldHit = FALSE

\* The end of an add: refused, or written.
AddStep(f, n, c, refused) ==
    /\ IF refused
       THEN /\ UNCHANGED <<st, ent, added, wroteTypo, wroteDeep>>
            /\ last' = "refused"
            /\ same' = TRUE
       ELSE /\ st' = [st EXCEPT ![f] = "ok"]
            /\ ent' = [ent EXCEPT ![f][n] = c]
            /\ added' = [added EXCEPT ![f] = added[f] \cup {n}]
            /\ wroteTypo' = (wroteTypo \/ (f = "profile" /\ typo))
            /\ wroteDeep' = (wroteDeep \/ st[f] = "deep")
            /\ last' = "added"
            /\ same' = FALSE
    /\ others' = \A m \in Names \ {n} : ent'[f][m] = ent[f][m]
    /\ UNCHANGED <<held, both, big, heldHit>>

\* `fx mcp add`: lock, read, edit, reader check, write, as one step.
Add(f, n, c) ==
    /\ Atomic
    /\ pend = NoPend
    /\ AddStep(f, n, c, BaseRefused(f, n) \/ ReaderRefused(f, c))
    /\ UNCHANGED pend

\* The dry-run design: the reader's check, read outside the lock, and then
\* `update`, which has only the refusals it always had.
AddCheck(f, n, c) ==
    /\ ~Atomic
    /\ pend = NoPend
    /\ pend' = [f |-> f, n |-> n, c |-> c, reader |-> ReaderRefused(f, c)]
    /\ UNCHANGED <<st, held, both, big, ent, added, last, same, others, wroteTypo, wroteDeep, heldHit>>

AddCommit ==
    /\ ~Atomic
    /\ pend # NoPend
    /\ AddStep(pend.f, pend.n, pend.c, BaseRefused(pend.f, pend.n) \/ pend.reader)
    /\ pend' = NoPend

\* The profile's misspelled key holds a server by the name `n`. A remove that finds no entry in `f` says so
\* with one more line, and only then.
HintFor(f, n) == f = "profile" /\ held = n

\* `fx mcp remove`: it finds the name by reading the file, and writes only
\* when the name is there. A file it can't read, or that has both "mcp" and
\* "mcpServers", holds no name it can find: it says "No MCP server named",
\* and, when the profile's misspelled key holds that name, where it is. A
\* deep file is read like any other, so it does hold the name, and the edit
\* refuses it.
Remove(f, n) ==
    /\ pend = NoPend
    /\ IF st[f] \notin {"ok", "deep"} \/ ent[f][n] = NoEntry \/ (f = "profile" /\ both)
       THEN /\ last' = IF HintFor(f, n) THEN "hinted" ELSE "missing"
            /\ heldHit' = HintFor(f, n)
            /\ same' = TRUE
            /\ others' = TRUE
            /\ UNCHANGED <<st, ent, added, wroteTypo, wroteDeep>>
       ELSE IF st[f] = "deep"
            THEN /\ last' = "refused"
                 /\ same' = TRUE
                 /\ others' = TRUE
                 /\ UNCHANGED <<heldHit>>
                 /\ UNCHANGED <<st, ent, added, wroteTypo, wroteDeep>>
       ELSE IF f = "profile" /\ GuardRemove /\ KeyBlocks
            THEN /\ last' = "refused"
                 /\ same' = TRUE
                 /\ others' = TRUE
                 /\ UNCHANGED <<heldHit>>
                 /\ UNCHANGED <<st, ent, added, wroteTypo, wroteDeep>>
            ELSE /\ ent' = [ent EXCEPT ![f][n] = NoEntry]
                 /\ added' = [added EXCEPT ![f] = {m \in added[f] : ent'[f][m] # NoEntry}]
                 /\ wroteTypo' = (wroteTypo \/ (f = "profile" /\ typo))
                 /\ wroteDeep' = (wroteDeep \/ st[f] = "deep")
                 /\ last' = "removed"
                 /\ same' = FALSE
                 /\ others' = \A m \in Names \ {n} : ent'[f][m] = ent[f][m]
                 /\ UNCHANGED <<st, heldHit>>
    /\ UNCHANGED <<held, both, big, pend>>

\* Something that doesn't take the lock changes a file between fx's commands:
\* a person's editor, a script, a git checkout.
Edited(f) ==
    /\ added' = [added EXCEPT ![f] = {}]
    /\ last' = "tamper"
    /\ same' = TRUE
    /\ others' = TRUE

TypoAppears(h) ==
    /\ st["profile"] = "ok"
    /\ ~typo
    /\ h # NoTypo
    /\ held' = h
    /\ Edited("profile")
    /\ UNCHANGED <<st, both, big, ent, pend, wroteTypo, wroteDeep, heldHit>>

TypoFixed ==
    /\ typo
    /\ held' = NoTypo
    /\ Edited("profile")
    /\ UNCHANGED <<st, both, big, ent, pend, wroteTypo, wroteDeep, heldHit>>

Grows ==
    /\ st["profile"] = "ok"
    /\ ~big
    /\ big' = TRUE
    /\ Edited("profile")
    /\ UNCHANGED <<st, held, both, ent, pend, wroteTypo, wroteDeep, heldHit>>

BothAppear ==
    /\ st["profile"] = "ok"
    /\ ~both
    /\ both' = TRUE
    /\ Edited("profile")
    /\ UNCHANGED <<st, held, big, ent, pend, wroteTypo, wroteDeep, heldHit>>

BothMerged ==
    /\ both
    /\ both' = FALSE
    /\ Edited("profile")
    /\ UNCHANGED <<st, held, big, ent, pend, wroteTypo, wroteDeep, heldHit>>

\* A hand-written entry, of any class, in a file that is readable or missing.
HandEntry(f, n, c) ==
    /\ st[f] \in {"absent", "ok"}
    /\ st' = [st EXCEPT ![f] = "ok"]
    /\ ent' = [ent EXCEPT ![f][n] = c]
    /\ Edited(f)
    /\ UNCHANGED <<held, both, big, pend, wroteTypo, wroteDeep, heldHit>>

\* A person's editor nests a readable file past the limit an edit writes back, or flattens it again.
Deepens(f) ==
    /\ Deep
    /\ st[f] = "ok"
    /\ st' = [st EXCEPT ![f] = "deep"]
    /\ Edited(f)
    /\ UNCHANGED <<held, both, big, ent, pend, wroteTypo, wroteDeep, heldHit>>

Flattens(f) ==
    /\ st[f] = "deep"
    /\ st' = [st EXCEPT ![f] = "ok"]
    /\ Edited(f)
    /\ UNCHANGED <<held, both, big, ent, pend, wroteTypo, wroteDeep, heldHit>>

\* The file stops being JSON, is repaired to an empty one, or is deleted.
Breaks(f) ==
    /\ st[f] # "broken"
    /\ st' = [st EXCEPT ![f] = "broken"]
    /\ ent' = [ent EXCEPT ![f] = [n \in Names |-> NoEntry]]
    /\ held' = IF f = "profile" THEN NoTypo ELSE held
    /\ both' = IF f = "profile" THEN FALSE ELSE both
    /\ big' = IF f = "profile" THEN FALSE ELSE big
    /\ Edited(f)
    /\ UNCHANGED <<pend, wroteTypo, wroteDeep, heldHit>>

Repairs(f) ==
    /\ st[f] = "broken"
    /\ st' = [st EXCEPT ![f] = "ok"]
    /\ Edited(f)
    /\ UNCHANGED <<held, both, big, ent, pend, wroteTypo, wroteDeep, heldHit>>

Deletes(f) ==
    /\ st[f] # "absent"
    /\ st' = [st EXCEPT ![f] = "absent"]
    /\ ent' = [ent EXCEPT ![f] = [n \in Names |-> NoEntry]]
    /\ held' = IF f = "profile" THEN NoTypo ELSE held
    /\ both' = IF f = "profile" THEN FALSE ELSE both
    /\ big' = IF f = "profile" THEN FALSE ELSE big
    /\ Edited(f)
    /\ UNCHANGED <<pend, wroteTypo, wroteDeep, heldHit>>

FileNext ==
    \/ \E f \in Files, n \in Names, c \in Classes : Add(f, n, c) \/ AddCheck(f, n, c)
    \/ AddCommit
    \/ \E f \in Files, n \in Names : Remove(f, n)
    \/ (\E h \in HeldValues \ {NoTypo} : TypoAppears(h)) \/ TypoFixed \/ Grows \/ BothAppear \/ BothMerged
    \/ \E f \in Files, n \in Names, c \in Classes : HandEntry(f, n, c)
    \/ \E f \in Files : Deepens(f) \/ Flattens(f)
    \/ \E f \in Files : Breaks(f) \/ Repairs(f) \/ Deletes(f)

\* ---- The running terminal app's reload ----
\* The terminal app reads the files' stamp at a check (`refreshHost`): before a prompt, when a person opens /mcp,
\* runs a /mcp command, or /trust, and after a /mcp command changed the config. A changed stamp starts a reload,
\* which runs as a task and never on the input loop: it reads the profile,
\* then reads the project's file, and changes the host once its gate lets it. The stamp it keeps is of the bytes it
\* read, file by file (`builtins/mcp.zig` `loadNativeConfigs`, `config_stamp.zig`), never of a later read of the
\* files, so a change after a file's read, such as a removal while the reload reads the project's file, always reads as a
\* change at the next check. A reload a prompt started
\* waits at its gate while any turn runs, so a turn keeps the servers it started with; a person's check opens the
\* gate. Each pass of the loop opens a waiting gate while no turn runs and closes it again while one does. A prompt
\* waits for the reload that runs, and the one more after it, so its turn has the change; it never starts one of its
\* own. Past its limit it closes the gate for its turn and goes with the servers fx had, which the trace records,
\* unless the reload is changing the host right then, which it waits for. The pass takes the outcome. One reload runs at a time: a change
\* a check sees while one runs makes one more run after it. Exit cancels the reload, which then changes no host, and
\* none starts.
\* The configs above leave it off (`Reload == FALSE`), so its variables keep fixed values; ConfigEdit.reload.cfg
\* turns it on with `Reload <- On`.
On == TRUE
Reload == FALSE

\* What the terminal app's host loads from the files now: each file's servers, or Failed when the profile is not
\* JSON, which fails the load, so the host keeps its servers. NoView is a reload that has read nothing yet, and a
\* Partial view one that has read only the profile.
NoServers == [f \in Files |-> {}]
Failed == [kind |-> "failed", runs |-> NoServers]
NoView == [kind |-> "none", runs |-> NoServers]
DiskView == IF InspectFailed THEN Failed ELSE [kind |-> "loaded", runs |-> [f \in Files |-> LoadedNames(f)]]
Views == {[kind |-> "loaded", runs |-> r] : r \in [Files -> SUBSET Names]} \cup {Failed}
Partial == {[kind |-> "profile", runs |-> r] : r \in [Files -> SUBSET Names]}
ProfileRead == [kind |-> "profile", runs |-> [f \in Files |-> IF f = "profile" THEN LoadedNames(f) ELSE {}]]
ProjectRead(v) == [kind |-> "loaded", runs |-> [v.runs EXCEPT !["project"] = LoadedNames("project")]]

VARIABLES
    host,          \* what the host runs
    stamp,         \* the files as fx last saw them: at a check that started or marked a reload, or as a reload read them
    job,           \* the reload: "none"; "reading", before it read the profile; "profile_read", after reading the
                   \* profile and before reading the project's file; "read", at its gate; "changing", past its gate;
                   \* "done", its outcome waiting for the input loop
    snap,          \* what the reload read, or NoView
    taken,         \* the stamp the reload keeps: of each file's bytes as it read them, or NoView
    gate,          \* "wait", "go", "passed" once the reload went on to change the host, or "cancelled"
    now,           \* the running reload changes the host at once: a person asked for MCP
    due,           \* "no", or "now" or "between": a change came while a reload ran, so one more runs after it
    turn,          \* a turn of some agent runs or is queued
    waiting,       \* a prompt waits to start its turn
    late,          \* the waiting prompt is past its limit
    closing,       \* exit began
    missed,        \* ghost: a check saw a change the running reload had already read past
    changedInTurn, \* ghost: a reload a prompt started changed the host while a turn ran
    changedAtExit, \* ghost: a reload went on to change the host after exit began
    early          \* ghost: a prompt's turn started before its limit while a reload still ran or was due

rvars == <<host, stamp, job, snap, taken, gate, now, due, turn, waiting, late, closing, missed, changedInTurn,
           changedAtExit, early>>

RTypeOK ==
    /\ host \in [Files -> SUBSET Names]
    /\ stamp \in Views \cup {NoView}
    /\ job \in {"none", "reading", "profile_read", "read", "changing", "done"}
    /\ snap \in Views \cup Partial \cup {NoView}
    /\ taken \in Views \cup Partial \cup {NoView}
    /\ gate \in {"wait", "go", "passed", "cancelled"}
    /\ now \in BOOLEAN
    /\ due \in {"no", "now", "between"}
    /\ turn \in BOOLEAN /\ waiting \in BOOLEAN /\ late \in BOOLEAN /\ closing \in BOOLEAN /\ missed \in BOOLEAN
    /\ changedInTurn \in BOOLEAN /\ changedAtExit \in BOOLEAN /\ early \in BOOLEAN

\* fx starts with what the files give, and loads its host from them on the input loop (`loadHost`).
RInit ==
    /\ host = IF Reload THEN DiskView.runs ELSE NoServers
    /\ stamp = IF Reload THEN DiskView ELSE NoView
    /\ job = "none" /\ snap = NoView /\ taken = NoView /\ gate = "go" /\ now = TRUE /\ due = "no"
    /\ turn = FALSE /\ waiting = FALSE /\ late = FALSE /\ closing = FALSE /\ missed = FALSE
    /\ changedInTurn = FALSE /\ changedAtExit = FALSE /\ early = FALSE

Running == job # "none"

\* The reload has not gone on to change the host: it reads the profile, reads the project's file, or waits at its gate.
Before == job \in {"reading", "profile_read", "read"}

\* What a waiting prompt waits for (`State.reloadPending`): the reload that runs, or the one more after it.
Pending == Running \/ due # "no"

\* ConfigEdit.reload.cfg leaves out what only the edits read: the misspelled key, both keys, and size.
ReloadFiles == held = NoTypo /\ ~both /\ ~big

\* A gate a reload still waits at opens, or closes again for a turn unless it went on or a person asked.
Opened == IF Before /\ gate = "wait" THEN "go" ELSE gate
Closed == IF Before /\ gate = "go" /\ ~now THEN "wait" ELSE gate

\* The running reload read a file past a change: the profile, before reading the project's file, or either file after.
ReadPast ==
    \/ job = "profile_read" /\ (InspectFailed \/ snap.runs["profile"] # LoadedNames("profile"))
    \/ job \in {"read", "done"} /\ snap # DiskView

\* The input loop's check (`refreshHost`), from a person ("now": `.files`, or `.requested` after a /mcp command's
\* own change, which is `force`) or from a prompt ("between": `.prompt`). The stamp is read before the reload
\* reads the files. A prompt's check leaves the gate: the prompt closes it right before its turn.
CheckSteps(mode, force) ==
    LET changed == force \/ (~Running /\ due # "no") \/ stamp # DiskView
        kind == IF mode = "now" \/ due = "now" THEN "now" ELSE "between"
        g == IF mode = "now" THEN Opened ELSE gate
        n == now \/ (mode = "now" /\ Running)
    IN
    IF ~changed
    THEN /\ gate' = g /\ now' = n
         /\ UNCHANGED <<stamp, job, snap, taken, due, missed>>
    ELSE /\ stamp' = DiskView
         /\ IF Running
            THEN /\ due' = kind
                 /\ gate' = g /\ now' = n
                 \* The running reload may have read the files before this change.
                 /\ missed' = (missed \/ ReadPast)
                 /\ UNCHANGED <<job, snap, taken>>
            ELSE IF closing
                 THEN /\ due' = "no"
                      /\ UNCHANGED <<job, snap, taken, gate, now, missed>>
                 ELSE /\ job' = "reading" /\ snap' = NoView /\ taken' = NoView
                      /\ gate' = IF kind = "now" THEN "go" ELSE "wait"
                      /\ now' = (kind = "now")
                      /\ due' = "no"
                      /\ UNCHANGED missed

\* A person opens /mcp, runs a /mcp command or /trust, or a /mcp command changed the config itself.
Person(force) ==
    /\ Reload
    /\ CheckSteps("now", force)
    /\ UNCHANGED <<host, turn, waiting, late, closing, changedInTurn, changedAtExit, early>>

\* A prompt while no turn runs (`refreshMcpHostForPrompt`): it waits to start its turn.
Prompt ==
    /\ Reload /\ ~turn /\ ~waiting /\ ~closing
    /\ CheckSteps("between", FALSE)
    /\ waiting' = TRUE /\ late' = FALSE
    /\ UNCHANGED <<host, turn, closing, changedInTurn, changedAtExit, early>>

\* The waiting prompt's limit passes (`submission_state.mcp_reload_wait_ms`).
Limit ==
    /\ Reload /\ waiting /\ ~late
    /\ late' = TRUE
    /\ UNCHANGED <<host, stamp, job, snap, taken, gate, now, due, turn, waiting, closing, missed, changedInTurn,
                   changedAtExit, early>>

\* The waiting prompt's turn starts (`collectPendingMcpReload`, then `holdMcpReloadPastTurn`): with the change once
\* no reload runs or is due, or past its limit with the servers fx had, closing the gate for its turn, unless the
\* reload is changing the host right then.
PromptGoes ==
    /\ Reload /\ waiting /\ ~closing
    /\ IF ~Pending
       THEN UNCHANGED <<gate, due, early>>
       ELSE /\ late /\ gate # "passed"
            /\ gate' = Closed
            /\ due' = due
            /\ early' = (early \/ ~late)
    /\ waiting' = FALSE /\ late' = FALSE /\ turn' = TRUE
    /\ UNCHANGED <<host, stamp, job, snap, taken, now, closing, missed, changedInTurn, changedAtExit>>

\* Ctrl+C withdraws the waiting prompt (`cancelPendingSubmission`); the reload goes on.
Withdraw ==
    /\ Reload /\ waiting
    /\ waiting' = FALSE /\ late' = FALSE
    /\ UNCHANGED <<host, stamp, job, snap, taken, gate, now, due, turn, closing, missed, changedInTurn, changedAtExit,
                   early>>

TurnEnds ==
    /\ Reload /\ turn
    /\ turn' = FALSE
    /\ UNCHANGED <<host, stamp, job, snap, taken, gate, now, due, waiting, late, closing, missed, changedInTurn,
                   changedAtExit, early>>

\* Each pass of the loop opens the gate while no turn runs and closes it while one does (`gateReload`). A waiting
\* prompt is no turn yet.
PassGate ==
    /\ Reload
    /\ gate' = IF turn THEN Closed ELSE Opened
    /\ gate' # gate
    /\ UNCHANGED <<host, stamp, job, snap, taken, now, due, turn, waiting, late, closing, missed, changedInTurn,
                   changedAtExit, early>>

\* The reload reads the profile first (`loadNativeConfigsStamped`) and stamps the bytes it read. A profile that is
\* not JSON fails the load at once, and the host keeps its servers. The stamp it keeps is of that profile, so a
\* repair loads at the next check and the failure is said once.
ReadProfile ==
    /\ Reload /\ job = "reading"
    /\ IF InspectFailed
       THEN /\ snap' = Failed /\ taken' = Failed /\ job' = "done"
       ELSE /\ snap' = ProfileRead /\ taken' = ProfileRead /\ job' = "profile_read"
    /\ missed' = FALSE
    /\ UNCHANGED <<host, stamp, gate, now, due, turn, waiting, late, closing, changedInTurn, changedAtExit, early>>

\* Next it reads the project's file and stamps it too. Its stamp of the profile stays the one
\* of the bytes it read earlier.
ReadProject ==
    /\ Reload /\ job = "profile_read"
    /\ snap' = ProjectRead(snap)
    /\ taken' = ProjectRead(taken)
    /\ job' = "read"
    /\ UNCHANGED <<host, stamp, gate, now, due, turn, waiting, late, closing, missed, changedInTurn, changedAtExit,
                   early>>

\* The reload's hook: it goes on to change the host once its gate lets it, and a cancel ends it with nothing
\* changed and no stamp kept.
Pass ==
    /\ Reload /\ job = "read"
    /\ gate \in {"go", "cancelled"}
    /\ IF gate = "go"
       THEN /\ gate' = "passed" /\ job' = "changing"
            /\ changedAtExit' = (changedAtExit \/ closing)
            /\ UNCHANGED taken
       ELSE /\ job' = "done"
            /\ taken' = NoView
            /\ UNCHANGED <<gate, changedAtExit>>
    /\ UNCHANGED <<host, stamp, snap, now, due, turn, waiting, late, closing, missed, changedInTurn, early>>

\* It changes the host: in place, or with a new one the pass takes.
Changed ==
    /\ Reload /\ job = "changing"
    /\ host' = snap.runs
    /\ job' = "done"
    /\ changedInTurn' = (changedInTurn \/ (turn /\ ~now /\ snap.runs # host))
    /\ UNCHANGED <<stamp, snap, taken, gate, now, due, turn, waiting, late, closing, missed, changedAtExit, early>>

\* The pass takes the outcome (`takeReload`). The stamp becomes the one the reload took of what it read, so a change
\* since it read a file, even one back to the files as the check saw them, loads at the next check. A reload that
\* kept no stamp leaves the check's.
Take ==
    /\ Reload /\ job = "done"
    /\ stamp' = IF taken = NoView THEN stamp ELSE taken
    /\ job' = "none" /\ snap' = NoView /\ taken' = NoView /\ gate' = "go" /\ now' = TRUE
    /\ UNCHANGED <<host, due, turn, waiting, late, closing, missed, changedInTurn, changedAtExit, early>>

\* The pass after starts the one more reload a change during the last one asked for.
StartDue ==
    /\ Reload /\ ~Running /\ due # "no"
    /\ stamp' = DiskView
    /\ due' = "no"
    /\ IF closing
       THEN UNCHANGED <<job, snap, taken, gate, now>>
       ELSE /\ job' = "reading" /\ snap' = NoView /\ taken' = NoView
            /\ gate' = IF due = "now" THEN "go" ELSE "wait"
            /\ now' = (due = "now")
    /\ UNCHANGED <<host, turn, waiting, late, closing, missed, changedInTurn, changedAtExit, early>>

\* Exit cancels the reload first (`cancelReload`): one that has not gone on changes no host.
Exit ==
    /\ Reload /\ ~closing
    /\ closing' = TRUE
    /\ gate' = IF Before /\ gate # "passed" THEN "cancelled" ELSE gate
    /\ UNCHANGED <<host, stamp, job, snap, taken, now, due, turn, waiting, late, missed, changedInTurn, changedAtExit,
                   early>>

ReloadNext ==
    \/ Person(FALSE) \/ Person(TRUE) \/ Prompt \/ Limit \/ PromptGoes \/ Withdraw \/ TurnEnds \/ PassGate
    \/ ReadProfile \/ ReadProject \/ Pass \/ Changed \/ Take \/ StartDue \/ Exit

Next ==
    \/ FileNext /\ UNCHANGED rvars
    \/ ReloadNext /\ UNCHANGED vars

Spec == Init /\ RInit /\ [][Next]_<<vars, rvars>>

\* An add that succeeded is followed by a load that holds the entry: fx never
\* says "Added" for a server it then skips.
AddedIsLoaded == \A f \in Files : \A n \in added[f] : n \in LoadedNames(f)

\* A command that refuses leaves the file's bytes as they were.
RefusedLeavesFile == last = "refused" => same

\* No add or remove writes a profile whose servers key looks misspelled, whatever
\* the file's size.
NoRewriteOfMisspelled == ~wroteTypo

\* No add or remove renders a file nested past the limit: the JSON writer aborts there, so fx would
\* crash on a file that a cloned repository can supply. `src/core/mcp_host/config_file.zig` `requireShallow`.
NoWriteOfDeep == ~wroteDeep

\* A remove that finds no entry says where the name is when the profile's misspelled key holds a server by
\* that name, and says nothing more when it does not.
HintMatchesHeldName == last \in {"missing", "hinted"} => ((last = "hinted") <=> heldHit)

\* An add or remove changes only the entry it names.
OthersKept == last \in {"added", "removed"} => others

\* Whatever else a file holds, every entry the reader loads shows in `fx status` and `fx doctor`, and no skipped
\* entry does: one bad entry of the profile never hides a good one, or a server of the project.
InspectKeepsGood ==
    \A f \in Files, n \in Names :
            (st[f] \in {"ok", "deep"} /\ ent[f][n] # NoEntry /\ Loads(f, ent[f][n])) <=> n \in InspectShown(f)

\* Every entry the reader skips is noted, and nothing else is: the note is how a person learns of it.
InspectNotesSkipped ==
    \A f \in Files, n \in Names :
            (st[f] \in {"ok", "deep"} /\ ent[f][n] # NoEntry /\ ~Loads(f, ent[f][n])) <=> n \in InspectNoted(f)

\* An entry the reader skips never hides one it loads from an ACP session that asks for the profile's servers.
AcpKeepsGood == \A f \in Files : LoadedNames(f) \subseteq AcpRuns(f)

\* The terminal app and an ACP session run the same servers from a file both can read.
AcpRunsWhatTheTerminalRuns == ~InspectFailed => \A f \in Files : AcpRuns(f) = TuiRuns(f)

\* Once no reload runs or is due, the host runs what the files give, or fx's stamp says the files changed, so the
\* next check loads them: no edit is lost, also one made while a reload ran.
HostCurrent ==
    (~Running /\ due = "no" /\ ~closing /\ DiskView # Failed) => (host = DiskView.runs \/ stamp # DiskView)

\* Once no reload runs or is due, no change a check saw is left that a reload read past.
NoChangeMissed == (~Running /\ due = "no" /\ ~closing) => ~missed

\* A reload a prompt started never changes the host under a turn.
TurnKeepsServers == ~changedInTurn

\* No reload goes on to change the host once exit began.
ExitChangesNothing == ~changedAtExit

\* A prompt goes without the change a reload loads only past its limit, which is when the trace records it.
PromptWaitsForReload == ~early
====
