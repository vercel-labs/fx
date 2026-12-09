---------------------------- MODULE OpenTurnParts ----------------------------
(***************************************************************************)
(* One long turn that fx compacts many times before it ends, and what each *)
(* compaction saves on disk (src/core/compactor/summarize.zig compactPart, *)
(* src/core/compactor/checkpoint.zig OpenTurn, src/core/session/            *)
(* session_adapter.zig commitCompaction). The turn's items reach the       *)
(* session log as they come. A compaction covers the items so far and      *)
(* writes one `compacted` line; when the turn has ended, a later           *)
(* compaction saves the turn word for word as M<n>, which must be the      *)
(* whole turn. fx can be killed at any step and resumed. An older fx,      *)
(* which knows only the inline text, may open the session at any time.     *)
(*                                                                          *)
(* Design "current" keeps the turn's text so far inline in every line.     *)
(* Design "a" saves the text each compaction adds as a part record P<j>,   *)
(* numbered past every part saved, that names the part before it, and the *)
(* line names the newest part. Design "b" keeps no text: when the turn     *)
(* ends, the host reads the covered items back from the session log. In    *)
(* both, the first line without the inline text raises the session's      *)
(* format version, which every later line keeps, so an older fx opens the  *)
(* session read-only (`session_manager/log.zig` newer_version).            *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS Design, Mutant, MaxItems, StepCap, MaxCrashes

ASSUME Design \in {"current", "a", "b"}
ASSUME Mutant \in {"none", "a_reuse_name", "a_line_first", "b_reader_skips", "no_raise",
                    "not_sticky"}

VARIABLES
    items,     \* items of the turn in the log so far
    covered,   \* items the newest committed line covers
    previous,  \* items the line before it covered
    ended,     \* the turn's end is in the log
    lines,     \* the committed compacted lines, oldest first
    parts,     \* the saved part records (design a)
    pending,   \* a part saved for the compaction in progress, not cited yet
    saved,     \* the turn's M<n>: <<>> until saved
    version,   \* the format version the session writes its lines with
    tailv,     \* the version of the newest line in the log, of any kind
    crashes

vars == <<items, covered, previous, ended, lines, parts, pending, saved, version, tailv, crashes>>

Interval(lo, hi) == [i \in 1..(IF hi >= lo THEN hi - lo + 1 ELSE 0) |-> lo + i - 1]
Max(S) == IF S = {} THEN 0 ELSE CHOOSE m \in S : \A n \in S : n <= m
NoPart == [name |-> 0, lo |-> 1, hi |-> 0, prev |-> 0]
Names == {p.name : p \in parts}
Newest == IF lines = <<>> THEN [text |-> <<>>, part |-> 0, v |-> 1] ELSE lines[Len(lines)]
PartNamed(n) == IF \E p \in parts : p.name = n THEN CHOOSE p \in parts : p.name = n ELSE NoPart

\* The text a chain of parts holds, newest last; a name that holds no part
\* ends it (PartsCited says that never happens).
RECURSIVE Chain(_, _)
Chain(n, depth) ==
    IF n = 0 \/ depth = 0 THEN <<>>
    ELSE LET p == PartNamed(n) IN Chain(p.prev, depth - 1) \o Interval(p.lo, p.hi)

\* The turn's text before the newest line's cut, as this fx reads it.
Earlier ==
    CASE Design = "current" -> Newest.text
      [] Design = "a" -> Chain(Newest.part, MaxItems + 1)
      [] Design = "b" -> IF Mutant = "b_reader_skips" THEN Interval(previous + 1, covered)
                         ELSE Interval(1, covered)

NewForm == Design # "current"
RaisedVersion == IF NewForm /\ Mutant # "no_raise" THEN 2 ELSE version
\* The version of a line that is not a compacted line. Mutant "not_sticky"
\* writes such lines with the old version.
OtherLineVersion == IF Mutant = "not_sticky" THEN 1 ELSE version

Init ==
    /\ items = 0
    /\ covered = 0
    /\ previous = 0
    /\ ended = FALSE
    /\ lines = <<>>
    /\ parts = {}
    /\ pending = 0
    /\ saved = <<>>
    /\ version = 1
    /\ tailv = 1
    /\ crashes = 0

\* An item of the turn reaches the log. A compaction comes before the turn
\* runs past StepCap new items, and the turn waits while one runs.
Item ==
    /\ ~ended /\ pending = 0
    /\ items < MaxItems
    /\ items - covered < StepCap
    /\ items' = items + 1
    /\ tailv' = OtherLineVersion
    /\ UNCHANGED <<covered, previous, ended, lines, parts, pending, saved, version, crashes>>

\* Design a, first step: save the new text as a part, numbered past every
\* part saved. Mutant "a_reuse_name" numbers it after the part the newest
\* line names, as a counter kept in the line would.
SavePart ==
    /\ Design = "a" /\ Mutant # "a_line_first"
    /\ ~ended /\ pending = 0 /\ items > covered
    /\ LET j == IF Mutant = "a_reuse_name" THEN Newest.part + 1 ELSE Max(Names) + 1
       IN /\ parts' = parts \cup {[name |-> j, lo |-> covered + 1, hi |-> items, prev |-> Newest.part]}
          /\ pending' = j
    /\ UNCHANGED <<items, covered, previous, ended, lines, saved, version, tailv, crashes>>

\* The compaction's line, the step that commits it.
WriteLine ==
    /\ ~ended /\ items > covered
    /\ CASE Design = "current" ->
              lines' = Append(lines, [text |-> Interval(1, items), part |-> 0, v |-> version])
         [] Design = "a" /\ Mutant = "a_line_first" ->
              \* The line names a part it saves after it.
              /\ pending = 0
              /\ lines' = Append(lines, [text |-> <<>>, part |-> Max(Names) + 1, v |-> RaisedVersion])
         [] Design = "a" ->
              /\ pending # 0
              /\ lines' = Append(lines, [text |-> <<>>, part |-> pending, v |-> RaisedVersion])
         [] Design = "b" ->
              lines' = Append(lines, [text |-> <<>>, part |-> 0, v |-> RaisedVersion])
    /\ version' = IF Design = "current" THEN version ELSE RaisedVersion
    /\ tailv' = lines'[Len(lines')].v
    /\ previous' = covered
    /\ covered' = items
    /\ pending' = 0
    /\ UNCHANGED <<items, ended, parts, saved, crashes>>

\* Mutant "a_line_first": the part goes in after the line that names it.
SavePartLate ==
    /\ Design = "a" /\ Mutant = "a_line_first"
    /\ lines # <<>> /\ Newest.part \notin Names /\ Newest.part # 0
    /\ parts' = parts \cup {[name |-> Newest.part, lo |-> previous + 1, hi |-> covered,
                             prev |-> IF Len(lines) > 1 THEN lines[Len(lines) - 1].part ELSE 0]}
    /\ UNCHANGED <<items, covered, previous, ended, lines, pending, saved, version, tailv, crashes>>

TurnEnds ==
    /\ ~ended /\ items > 0 /\ pending = 0
    /\ ended' = TRUE
    /\ tailv' = OtherLineVersion
    /\ UNCHANGED <<items, covered, previous, lines, parts, pending, saved, version, crashes>>

\* A later compaction saves the ended turn as M<n>.
SaveTurn ==
    /\ ended /\ saved = <<>> /\ pending = 0
    /\ saved' = Earlier \o Interval(covered + 1, items)
    /\ UNCHANGED <<items, covered, previous, ended, lines, parts, pending, version, tailv, crashes>>

\* fx is killed: what it saved stays, what it had not committed is lost.
\* The next launch takes the version to write from the log's tail.
Crash ==
    /\ crashes < MaxCrashes
    /\ crashes' = crashes + 1
    /\ pending' = 0
    /\ version' = tailv
    /\ UNCHANGED <<items, covered, previous, ended, lines, parts, saved, tailv>>

\* An older fx opens the session. It checks only the log's tail: a line of
\* a newer version there makes it read-only (`session_manager/log.zig`
\* `inspectTail`). Otherwise it reads the newest compacted line's inline
\* text, which a new-form line leaves empty, and saves the turn from it.
OlderSaves ==
    /\ ended /\ saved = <<>>
    /\ tailv = 1
    /\ saved' = Newest.text \o Interval(covered + 1, items)
    /\ UNCHANGED <<items, covered, previous, ended, lines, parts, pending, version, tailv, crashes>>

Next ==
    \/ Item \/ SavePart \/ WriteLine \/ SavePartLate \/ TurnEnds \/ SaveTurn
    \/ Crash \/ OlderSaves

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

\* Once a line has the newer version, every later line of any kind has it.
VersionSticky == (\E k \in 1..Len(lines) : lines[k].v = 2) => tailv = 2
=============================================================================
