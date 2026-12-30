---------------------------- MODULE OpenTurnParts ----------------------------
(***************************************************************************)
(* One long turn that fx compacts many times before it ends, and what each *)
(* compaction saves on disk (src/core/compactor/summarize.zig compactPart, *)
(* src/core/compactor/checkpoint.zig OpenTurn, src/core/session/            *)
(* session_adapter.zig commitCompaction). The turn's items reach the       *)
(* session log as they come. A compaction covers the items in fx's view    *)
(* and writes one `compacted` line; when the turn has ended, a later       *)
(* compaction saves the turn word for word as M<n>, which must be the      *)
(* whole turn. fx can be killed at any step and resumed: the resume        *)
(* continues the stopped turn in a new log turn, which either extends the  *)
(* stopped one (its number stays) or copies fx's view of it under a new    *)
(* number (`Session.continuedSkip`), and a compaction can run before that  *)
(* turn is on disk. An older fx, which knows only the inline text, may     *)
(* open the session, or fork it, at any time.                              *)
(*                                                                          *)
(* Design "current" keeps the turn's text so far inline in every line.     *)
(* Design "a" saves the text each compaction adds as a part record P<j>,   *)
(* numbered past every part saved, that names the part before it, and the *)
(* line names the newest part. Design "b", dropped, kept no text: when the *)
(* turn ended, the host read the covered items back from the log, from the *)
(* start of the log turn the newest line names.                            *)
(*                                                                          *)
(* WriteRule "first", as built: every line has the first format version,   *)
(* so an older fx opens the session, and when it saves the turn from a     *)
(* new-form line the record says by its marker that it is partial. A       *)
(* session whose last lines a development build raised to version 2        *)
(* (StartRaised) opens in an older fx again once a newer fx writes two      *)
(* lines, since an open checks only the last two lines                     *)
(* (`session_manager/log.zig` inspectTail). WriteRule "raise" is fx from    *)
(* the first raise until its fix: the first new-form line raised the       *)
(* version and every later line kept it, so an older fx refused the        *)
(* session (`OlderReads` breaks).                                          *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS Design, Mutant, MaxItems, StepCap, MaxCrashes,
    \* An older fx may fork the session (`fx session fork`): it copies the
    \* lines byte for byte and appends its own, of the first version.
    OlderFork,
    \* What a new-form line keeps as its text: "none", or "marker", one fixed
    \* marker, so a turn an older fx saves from it says it is partial.
    Remedy,
    \* The version a newer fx writes its lines with: "first", always 1
    \* (`session_manager/schema.zig` first_version); "raise", 2 from the
    \* first new-form line on, kept through every resume.
    WriteRule,
    \* The session's last lines have version 2 at the start, from a
    \* development build of WriteRule "raise".
    StartRaised

ASSUME Design \in {"current", "a", "b"}
\* Mutant "resume_keeps_raise" takes the version to write from the log's
\* last lines on each open, as fx did with WriteRule "raise".
ASSUME Mutant \in {"none", "a_reuse_name", "a_line_first", "a_chain_restart",
                    "copy_trimmed_again", "prewrite_names_none", "resume_keeps_raise"}
ASSUME OlderFork \in BOOLEAN
ASSUME Remedy \in {"none", "marker"}
ASSUME WriteRule \in {"first", "raise"}
ASSUME StartRaised \in BOOLEAN

VARIABLES
    items,     \* items of the turn in the log so far
    covered,   \* items the newest committed line covers
    view,      \* the first item fx's view of the turn holds
    ended,     \* the turn's end is in the log
    lines,     \* the committed compacted lines, oldest first
    parts,     \* the saved part records (design a)
    pending,   \* a part saved for the compaction in progress, not cited yet
    saved,     \* the turn's M<n>: <<>> until saved
    version,   \* the format version the session writes its lines with
    tail,      \* the versions of the log's last two lines, of any kind
    written,   \* lines a newer fx wrote since the start, up to 2
    crashes,
    bases,     \* for each log turn of the turn, the items before its own
    logturn,   \* the log turn that holds the turn now
    ondisk,    \* that log turn is on disk
    forked,    \* an older fx forked the session
    holder,    \* who has the session open: "newer" or "none"
    saved_by   \* who saved M<n>: "none", "newer", or "older"

vars == <<items, covered, view, ended, lines, parts, pending, saved, version, tail, written,
          crashes, bases, logturn, ondisk, forked, holder, saved_by>>

Interval(lo, hi) == [i \in 1..(IF hi >= lo THEN hi - lo + 1 ELSE 0) |-> lo + i - 1]
Max(S) == IF S = {} THEN 0 ELSE CHOOSE m \in S : \A n \in S : n <= m
Min2(a, b) == IF a < b THEN a ELSE b
NoPart == [name |-> 0, lo |-> 1, hi |-> 0, prev |-> 0]
Names == {p.name : p \in parts}
Newest == IF lines = <<>> THEN [text |-> <<>>, part |-> 0, v |-> 1, turn |-> 1, at |-> 0] ELSE lines[Len(lines)]
PartNamed(n) == IF \E p \in parts : p.name = n THEN CHOOSE p \in parts : p.name = n ELSE NoPart

\* The text a chain of parts holds, newest last; a name that holds no part
\* ends it (PartsCited says that never happens).
RECURSIVE Chain(_, _)
Chain(n, depth) ==
    IF n = 0 \/ depth = 0 THEN <<>>
    ELSE LET p == PartNamed(n) IN Chain(p.prev, depth - 1) \o Interval(p.lo, p.hi)

\* The turn's text before the newest line's cut, as this fx reads it. Design
\* b replays the log turn the newest line names from its start, and a line
\* written before the continuation's turn was on disk names none.
Earlier ==
    CASE Design = "current" -> Newest.text
      [] Design = "a" -> Chain(Newest.part, MaxItems + 1)
      [] Design = "b" -> IF Newest.turn = 0 THEN <<>> ELSE Interval(bases[Newest.turn] + 1, covered)

NewForm == Design # "current"
RaisedVersion == IF NewForm /\ WriteRule = "raise" THEN 2 ELSE version
TailRaised == tail[1] = 2 \/ tail[2] = 2
\* The version a newer fx writes with once it opens the session.
OpenVersion == IF WriteRule = "raise" \/ Mutant = "resume_keeps_raise"
               THEN Max({tail[1], tail[2], Newest.v})
               ELSE 1
\* A newer fx writes one line of version v.
Wrote(v) == /\ tail' = <<tail[2], v>>
            /\ written' = Min2(written + 1, 2)
\* The text a new-form line keeps: none, or with Remedy "marker" one fixed
\* marker, item 0, that is not an item of the turn.
NewFormText == IF Remedy = "marker" THEN <<0>> ELSE <<>>
Newer == holder = "newer"
\* The log turn a line names: the turn's own, even while a continuation's
\* log turn is not on disk, whose chain it is (`Session.commitCompaction`).
\* Mutant "prewrite_names_none" names none then, as fx did before, so a
\* restore from that line starts after the stopped log turn.
LineTurn == IF ondisk \/ Mutant # "prewrite_names_none" THEN logturn ELSE 0

Init ==
    /\ items = 0
    /\ covered = 0
    /\ view = 1
    /\ ended = FALSE
    /\ lines = <<>>
    /\ parts = {}
    /\ pending = 0
    /\ saved = <<>>
    /\ tail = IF StartRaised THEN <<2, 2>> ELSE <<1, 1>>
    /\ version = IF StartRaised /\ (WriteRule = "raise" \/ Mutant = "resume_keeps_raise") THEN 2 ELSE 1
    /\ written = 0
    /\ crashes = 0
    /\ bases = <<0>>
    /\ logturn = 1
    /\ ondisk = TRUE
    /\ forked = FALSE
    /\ holder = "newer"
    /\ saved_by = "none"

\* An item of the turn reaches the log, in its log turn. A compaction comes
\* before fx's view runs past StepCap new items, and the turn waits while
\* one runs.
Item ==
    /\ Newer
    /\ ~ended /\ pending = 0
    /\ items < MaxItems
    /\ items + 1 - view < StepCap
    /\ items' = items + 1
    /\ ondisk' = TRUE
    /\ Wrote(version)
    /\ UNCHANGED <<covered, view, ended, lines, parts, pending, saved, version, crashes, bases, logturn, forked, holder, saved_by>>

\* A continuation's first write puts its log turn on disk before any new item.
ContinuationOpens ==
    /\ Newer /\ ~ended /\ ~ondisk /\ pending = 0
    /\ ondisk' = TRUE
    /\ Wrote(version)
    /\ UNCHANGED <<items, covered, view, ended, lines, parts, pending, saved, version, crashes, bases, logturn, forked, holder, saved_by>>

\* Design a, first step: save the text fx's view adds as a part, numbered
\* past every part saved, after the part the newest line names. Mutant
\* "a_reuse_name" numbers it after the part the newest line names, as a
\* counter kept in the line would. Mutant "a_chain_restart" links it to the
\* part before only when the newest line names the turn's log turn, as a
\* chain kept per log turn would.
SavePart ==
    /\ Design = "a" /\ Mutant # "a_line_first" /\ Newer
    /\ ~ended /\ pending = 0 /\ items >= view
    /\ \E k \in view..items :
       LET j == IF Mutant = "a_reuse_name" THEN Newest.part + 1 ELSE Max(Names) + 1
           prev == IF Mutant = "a_chain_restart" /\ Newest.turn # LineTurn THEN 0 ELSE Newest.part
       IN /\ parts' = parts \cup {[name |-> j, lo |-> view, hi |-> k, prev |-> prev]}
          /\ pending' = j
    /\ UNCHANGED <<items, covered, view, ended, lines, saved, version, tail, written, crashes, bases, logturn, ondisk, forked, holder, saved_by>>

\* The compaction's line, the step that commits it. It covers fx's view up
\* to item k and keeps the items after it; design a's part ends at k too.
WriteLine ==
    /\ Newer
    /\ ~ended /\ items >= view
    /\ \E k \in view..items :
       /\ (Design = "a" /\ Mutant # "a_line_first") => (pending # 0 /\ k = PartNamed(pending).hi)
       /\ LET line(text, part, v) == [text |-> text, part |-> part, v |-> v, turn |-> LineTurn, at |-> items]
          IN CASE Design = "current" ->
                    lines' = Append(lines, line(Interval(1, k), 0, version))
               [] Design = "a" /\ Mutant = "a_line_first" ->
                    \* The line names a part it saves after it.
                    /\ pending = 0
                    /\ lines' = Append(lines, line(NewFormText, Max(Names) + 1, RaisedVersion))
               [] Design = "a" ->
                    lines' = Append(lines, line(NewFormText, pending, RaisedVersion))
               [] Design = "b" ->
                    lines' = Append(lines, line(NewFormText, 0, RaisedVersion))
       /\ covered' = k
       /\ view' = k + 1
    /\ version' = IF Design = "current" THEN version ELSE RaisedVersion
    /\ Wrote(lines'[Len(lines')].v)
    /\ pending' = 0
    /\ UNCHANGED <<items, ended, parts, saved, crashes, bases, logturn, ondisk, forked, holder, saved_by>>

\* Mutant "a_line_first": the part goes in after the line that names it.
SavePartLate ==
    /\ Design = "a" /\ Mutant = "a_line_first" /\ Newer
    /\ lines # <<>> /\ Newest.part \notin Names /\ Newest.part # 0
    /\ parts' = parts \cup {[name |-> Newest.part,
                             lo |-> IF Len(lines) > 1 THEN Max({p.hi : p \in parts}) + 1 ELSE 1,
                             hi |-> covered,
                             prev |-> IF Len(lines) > 1 THEN lines[Len(lines) - 1].part ELSE 0]}
    /\ UNCHANGED <<items, covered, view, ended, lines, pending, saved, version, tail, written, crashes, bases, logturn, ondisk, forked, holder, saved_by>>

TurnEnds ==
    /\ Newer
    /\ ~ended /\ items > 0 /\ pending = 0
    /\ ended' = TRUE
    /\ ondisk' = TRUE
    /\ Wrote(version)
    /\ UNCHANGED <<items, covered, view, lines, parts, pending, saved, version, crashes, bases, logturn, forked, holder, saved_by>>

\* A later compaction saves the ended turn as M<n>: the earlier text, then
\* what fx's view holds since the newest cut.
SaveTurn ==
    /\ Newer
    /\ ended /\ saved = <<>> /\ pending = 0
    /\ saved' = Earlier \o Interval(view, items)
    /\ saved_by' = "newer"
    /\ UNCHANGED <<items, covered, view, ended, lines, parts, pending, version, tail, written, crashes, bases, logturn, ondisk, forked, holder>>

\* fx is killed: what it saved stays, what it had not committed is lost. It
\* is also how a newer fx opens a session an older fx forked. The launch
\* takes the version to write (OpenVersion) and rebuilds its
\* view of the stopped turn from the log: the items after the newest cut
\* (`restoreFrom`, `trimFirstKept`). A copy holds fx's view from its start,
\* and the cut it names counts from there; mutant "copy_trimmed_again"
\* counts it from the turn's start, so the view skips the copy's base. A
\* line that names no log turn starts the restore after the items before it.
\* An unfinished turn goes on in a new log turn: one that extends it keeps
\* its number, a copy of fx's view takes a new one, and neither is on disk
\* before its first write.
Crash ==
    /\ crashes < MaxCrashes
    /\ crashes' = crashes + 1
    /\ pending' = 0
    /\ version' = OpenVersion
    /\ holder' = "newer"
    /\ LET restored == CASE Mutant = "copy_trimmed_again" /\ bases[logturn] > 0 ->
                                Min2(items, bases[logturn] + covered) + 1
                         [] lines # <<>> /\ Newest.turn = 0 -> Newest.at + 1
                         [] OTHER -> covered + 1
       IN /\ view' = restored
          /\ IF ended
             THEN UNCHANGED <<bases, logturn, ondisk>>
             ELSE /\ ondisk' = FALSE
                  /\ \E copy \in BOOLEAN :
                       IF copy
                       THEN /\ bases' = Append(bases, restored - 1)
                            /\ logturn' = Len(bases) + 1
                       ELSE UNCHANGED <<bases, logturn>>
    /\ UNCHANGED <<items, covered, ended, lines, parts, saved, tail, written, forked, saved_by>>

\* An older fx opens the session. It checks only the log's tail: a line of
\* a newer version there makes it read-only (`session_manager/log.zig`
\* `inspectTail`). Otherwise it reads the newest compacted line's inline
\* text, which a new-form line leaves empty or a marker, and saves the turn
\* from it.
OlderSaves ==
    /\ holder = "none"
    /\ ended /\ saved = <<>>
    /\ ~TailRaised
    /\ saved' = Newest.text \o Interval(covered + 1, items)
    /\ saved_by' = "older"
    /\ UNCHANGED <<items, covered, view, ended, lines, parts, pending, version, tail, written, crashes, bases, logturn, ondisk, forked, holder>>

\* The newer fx closes the session; another fx may open it then (the
\* writer lock lets one fx at a time hold it).
NewerCloses ==
    /\ Newer /\ pending = 0
    /\ holder' = "none"
    /\ UNCHANGED <<items, covered, view, ended, lines, parts, pending, saved, version, tail, written, crashes, bases, logturn, ondisk, forked, saved_by>>

\* An older fx forks the session at its tail. It copies every line byte for
\* byte, then appends its own of the first version: one `input_withdrawn`
\* for each input still waiting at the fork point, then `set` and `closed`
\* (`session_manager/session.zig` `copyFolded`). With a waiting input the
\* lines its tail check sees are all its own; with none, a copied raised
\* line may stay among them. The newer fx's process is not on the fork
\* until a newer fx opens it.
OlderForks ==
    /\ OlderFork /\ ~forked /\ pending = 0
    /\ forked' = TRUE
    /\ holder' = "none"
    /\ \E waiting_input \in BOOLEAN :
         tail' = IF waiting_input \/ ~TailRaised THEN <<1, 1>> ELSE <<2, 1>>
    /\ UNCHANGED <<items, covered, view, ended, lines, parts, pending, saved, version, written, crashes, bases, logturn, ondisk, saved_by>>

Next ==
    \/ Item \/ ContinuationOpens \/ SavePart \/ WriteLine \/ SavePartLate \/ TurnEnds
    \/ SaveTurn \/ Crash \/ OlderSaves \/ OlderForks \/ NewerCloses

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
\* The saved turn is the whole turn, word for word.
SavedTurnExact == saved # <<>> => saved = Interval(1, items)

\* A part name never holds two different texts.
NoNameReuse == \A p, q \in parts : p.name = q.name => p = q

\* Every part a committed line names is saved, and so is each part before it.
PartsCited == \A k \in 1..Len(lines) : lines[k].part = 0 \/ lines[k].part \in Names

\* A line holds at most the text of the items since the line before it.
BoundedLine == \A k \in 1..Len(lines) : Len(lines[k].text) <= StepCap

\* A part holds at most the text of the items one compaction covered.
BoundedPart == \A p \in parts : p.hi - p.lo + 1 <= StepCap

\* A turn a newer fx saves is the whole turn, word for word.
NewerSavedExact == saved_by = "newer" => saved = Interval(1, items)

\* A saved turn is the whole turn, or says by its marker that it is partial.
SavedTurnExactOrLabeled == saved # <<>> => (saved = Interval(1, items) \/ saved[1] = 0)

\* Once a newer fx wrote two lines, an older fx's tail check sees no line it
\* refuses: it opens the session (RULES H2).
OlderReads == written = 2 => ~TailRaised
=============================================================================
