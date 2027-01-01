---------------------------- MODULE CommitRebase ----------------------------
\* When a store commit may keep the committed anchor without a rebase
\* (`commitAuthoritativeRecordedMutationStateKeepingSource` in
\* `src/ui/transcript/store.zig`).
\*
\* The anchor holds the rows the terminal committed: each row's text and the
\* entry that drew it. A commit replaces the store's entries. When the anchor's
\* text is no longer a prefix of the new rows, or an entry it names moved or
\* left, the commit rebases: the anchor becomes the rows its entries draw now.
\* Otherwise it keeps the anchor as it is, which is what the rebase would give.
\*
\* An entry draws its rows, one or two, or none when it is hidden, as a
\* command's output row that the tool's end trimmed. A command's end then drops
\* those rows (`Fold`). An entry renders whole, as a tool status or a notice
\* does, so the terminal commits whole entries; text that the rebase cuts to
\* its committed extent is out of scope here. An entry can grow or shrink by a
\* row (`Grow`, `Shrink`), as a notice that gains a detail row does.
\*
\* Variants (the rule a commit uses to skip the rebase):
\*   "main"              the entries' ids before are a prefix of the ids after,
\*                       and the anchor's text is a prefix of the new rows.
\*   "design"            main's rule, or: the commit only drops entries and
\*                       appends new ones, keeps the others in order, keeps
\*                       every entry the anchor names, each drawing as many
\*                       rows as the anchor has of it, and the anchor's text is
\*                       a prefix (`commitKeepsCommittedEntries`).
\*   "mutant_no_text"    the design without the row counts.
\*   "mutant_flow_only"  the anchor's text is a prefix; nothing else.
\*   "mutant_no_order"   the anchor's text is a prefix and every entry it names
\*                       is still there, in any order.
\*
\* Laws:
\*   AnchorEntriesExist  every entry the anchor names is in the store.
\*   AnchorInOrder       those entries are in the store in the anchor's order.
\*   KeptRowOwners       a commit that keeps the anchor while an entry left or
\*                       came keeps, for each row, the entry that the rebase
\*                       would name. The row's text is the prefix check's.
\*   DropOnlySkips       a commit that only drops entries the anchor names no
\*                       row of, while the others draw the anchor's rows,
\*                       keeps the anchor without a rebase.
\* "main" breaks DropOnlySkips: a command's end drops its hidden rows and main
\* rebases. "mutant_no_text" breaks KeptRowOwners: an entry grows a row
\* after the anchor's last one, and a later drop keeps the anchor without it.
\* Each other mutant breaks AnchorEntriesExist or AnchorInOrder.

EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS Texts, MaxEntries, MaxSteps, Variant

VARIABLES entries, anchor, nextId, steps, lastCommit

vars == <<entries, anchor, nextId, steps, lastCommit>>

MaxRows == 2

Entry == [id: Nat, rows: Seq(Texts), hidden: BOOLEAN]
Row == [id: Nat, text: Texts]

Ids(es) == {es[i].id : i \in DOMAIN es}
AnchorIds == {anchor[i].id : i \in DOMAIN anchor}

\* The rows one entry draws.
EntryRows(e) == IF e.hidden THEN <<>> ELSE [j \in DOMAIN e.rows |-> [id |-> e.id, text |-> e.rows[j]]]

\* The rows a sequence of entries draws.
RECURSIVE Rows(_)
Rows(es) == IF es = <<>> THEN <<>> ELSE EntryRows(Head(es)) \o Rows(Tail(es))

Texts_(rows) == [i \in DOMAIN rows |-> rows[i].text]
IdSeq(es) == [i \in DOMAIN es |-> es[i].id]
RowsOf(rows, id) == SelectSeq(rows, LAMBDA r : r.id = id)

\* `s` without a repeat of the element before.
RECURSIVE Distinct(_)
Distinct(s) == IF Len(s) <= 1 THEN s
               ELSE IF s[1] = s[2] THEN Distinct(Tail(s)) ELSE <<s[1]>> \o Distinct(Tail(s))

IsPrefix(a, b) == Len(a) <= Len(b) /\ SubSeq(b, 1, Len(a)) = a

\* The ids of `es` that are in `keep`, in order.
Restrict(es, keep) == SelectSeq(IdSeq(es), LAMBDA id : id \in keep)

FlowPrefix(next) == IsPrefix(Texts_(anchor), Texts_(Rows(next)))
IdsPrefix(next) == IsPrefix(IdSeq(entries), IdSeq(next))

\* The commit only drops entries and appends new ones after the others, and
\* keeps the others in order.
DropsAndAppends(next) ==
    LET old == Ids(entries)
        kept == Restrict(next, old)
    IN /\ kept = Restrict(entries, Ids(next))
       /\ \A i \in DOMAIN next : next[i].id \notin old =>
              \A j \in i..Len(next) : next[j].id \notin old

KeepsAnchored(next) == AnchorIds \subseteq Ids(next)

\* Each entry the anchor names draws as many rows as the anchor has of it, as
\* `commitKeepsCommittedEntries` counts the lines of each entry it renders
\* whole.
TextKept(next) == \A id \in AnchorIds : Len(RowsOf(Rows(next), id)) = Len(RowsOf(anchor, id))

Skips(next) ==
    CASE Variant = "main" -> FlowPrefix(next) /\ IdsPrefix(next)
      [] Variant = "design" -> FlowPrefix(next) /\ (IdsPrefix(next) \/ (DropsAndAppends(next) /\ KeepsAnchored(next) /\ TextKept(next)))
      [] Variant = "mutant_no_text" -> FlowPrefix(next) /\ (IdsPrefix(next) \/ (DropsAndAppends(next) /\ KeepsAnchored(next)))
      [] Variant = "mutant_flow_only" -> FlowPrefix(next)
      [] Variant = "mutant_no_order" -> FlowPrefix(next) /\ KeepsAnchored(next)

\* The rebase: the anchor becomes the rows the entries it names draw now.
Rebased(next) == SelectSeq(Rows(next), LAMBDA r : r.id \in AnchorIds)

\* The commit drops only hidden entries that the anchor names no row of, the
\* others draw the anchor's rows, and the anchor's text is a prefix of the
\* rows: a command's end.
DropOnly(next) ==
    /\ Len(next) < Len(entries)
    /\ Restrict(entries, Ids(next)) = IdSeq(next)
    /\ \A i \in DOMAIN entries : entries[i].id \notin Ids(next) =>
           entries[i].hidden /\ entries[i].id \notin AnchorIds
    /\ \A id \in AnchorIds : RowsOf(Rows(next), id) = RowsOf(anchor, id)
    /\ FlowPrefix(next)

Commit(next, kind) ==
    /\ steps < MaxSteps
    /\ entries' = next
    /\ anchor' = IF Skips(next) THEN anchor ELSE Rebased(next)
    /\ lastCommit' = [kind |-> kind, skipped |-> Skips(next), dropOnly |-> DropOnly(next),
                      kept |-> Skips(next) /\ ~IdsPrefix(next), owners |-> IdSeq(Rebased(next)) = IdSeq(anchor)]
    /\ steps' = steps + 1

\* The terminal commits the rows the first entries draw.
Paint ==
    /\ steps < MaxSteps
    /\ \E n \in 0..Len(entries) : anchor' = Rows(SubSeq(entries, 1, n))
    /\ steps' = steps + 1
    /\ lastCommit' = [kind |-> "paint", skipped |-> TRUE, dropOnly |-> FALSE, kept |-> FALSE, owners |-> TRUE]
    /\ UNCHANGED <<entries, nextId>>

AppendEntry ==
    /\ Len(entries) < MaxEntries
    /\ \E t \in Texts, h \in BOOLEAN :
        Commit(Append(entries, [id |-> nextId, rows |-> <<t>>, hidden |-> h]), "append")
    /\ nextId' = nextId + 1

\* Any entry leaves, as a retention or a pin's cleanup drops it.
Drop == \E i \in DOMAIN entries :
    /\ Commit(SubSeq(entries, 1, i - 1) \o SubSeq(entries, i + 1, Len(entries)), "drop")
    /\ UNCHANGED nextId

\* A command's end drops every hidden row.
Fold ==
    /\ \E i \in DOMAIN entries : entries[i].hidden
    /\ Commit(SelectSeq(entries, LAMBDA e : ~e.hidden), "fold")
    /\ UNCHANGED nextId

\* A row is trimmed: it draws nothing now.
Hide == \E i \in DOMAIN entries :
    /\ ~entries[i].hidden
    /\ Commit([entries EXCEPT ![i].hidden = TRUE], "hide")
    /\ UNCHANGED nextId

\* An entry moves after the next one, as a lifecycle reposition does.
Move == \E i \in DOMAIN entries :
    /\ i < Len(entries)
    /\ Commit([entries EXCEPT ![i] = entries[i + 1], ![i + 1] = entries[i]], "move")
    /\ UNCHANGED nextId

Retext == \E i \in DOMAIN entries : \E j \in DOMAIN entries[i].rows, t \in Texts :
    /\ t # entries[i].rows[j]
    /\ Commit([entries EXCEPT ![i].rows[j] = t], "retext")
    /\ UNCHANGED nextId

\* An entry gains a row, as a tool status that gains a line does.
Grow == \E i \in DOMAIN entries, t \in Texts :
    /\ Len(entries[i].rows) < MaxRows
    /\ Commit([entries EXCEPT ![i].rows = Append(@, t)], "grow")
    /\ UNCHANGED nextId

\* An entry loses its last row, as a line that settles shorter does.
Shrink == \E i \in DOMAIN entries :
    /\ Len(entries[i].rows) > 1
    /\ Commit([entries EXCEPT ![i].rows = SubSeq(@, 1, Len(@) - 1)], "shrink")
    /\ UNCHANGED nextId

Init ==
    /\ entries = <<>>
    /\ anchor = <<>>
    /\ nextId = 1
    /\ steps = 0
    /\ lastCommit = [kind |-> "none", skipped |-> TRUE, dropOnly |-> FALSE, kept |-> FALSE, owners |-> TRUE]

Next == Paint \/ AppendEntry \/ Drop \/ Fold \/ Hide \/ Move \/ Retext \/ Grow \/ Shrink

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ entries \in Seq(Entry)
    /\ \A i \in DOMAIN entries : Len(entries[i].rows) \in 1..MaxRows
    /\ anchor \in Seq(Row)
    /\ nextId \in Nat
    /\ steps \in 0..MaxSteps

AnchorEntriesExist == AnchorIds \subseteq Ids(entries)

AnchorInOrder == AnchorEntriesExist => Restrict(entries, AnchorIds) = Distinct(IdSeq(anchor))

KeptRowOwners == lastCommit.kept => lastCommit.owners

DropOnlySkips == lastCommit.dropOnly => lastCommit.skipped

=============================================================================
