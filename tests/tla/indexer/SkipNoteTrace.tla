---- MODULE SkipNoteTrace ----
\* Replays what tests/tla/drivers/indexer/skip_note.ts saw the built fx do.
\* Each observation is one glob_files or grep_files result: the folder as it
\* was, whether it is a repository, which snapshot was on disk, whether fx
\* reused it (from its trace log), the search root, whether hidden folders
\* were kept, whether the search was filtered (with Pass files and the root
\* folder names MatchNames that can match), and the files and note fx
\* returned. An observation matches when SkipNoteRules gives the same files
\* and an allowed note from the same tree: the saved workspace tree when fx
\* reused the snapshot, which needs a current one and a root the walk
\* entered, or a fresh scan of the root otherwise. A saved complete tree can
\* answer a filtered search with a note that still names skipped entries
\* inside folders a fresh filtered scan would prune; both that note and the
\* fresh filtered note are allowed on reuse. A listing the tool cut short is
\* compared by its note alone. AllMatched is violated once every observation
\* has matched; an observation that cannot match stops the trace first.
EXTENDS SkipNoteRules, SkipNoteObserved

VARIABLE i

TreeOf(o) ==
    LET whole == Scan(o.repo, o.fs, o.files, o.folders, <<>>)
    IN IF ~o.reused THEN Scanned(o.repo, o.fs, o.files, o.folders, o.root, o.filtered, o.pass, o.match_names)
       ELSE IF o.snapshot = "v3" THEN SavedOld(whole)
       ELSE Saved(whole)

Matches(o) ==
    LET tree == TreeOf(o)
        a == Answer(o.repo, tree, o.root, o.keep, o.filtered, o.pass)
    IN /\ o.reused => (o.snapshot = "v4" \/ (o.snapshot = "v3" /\ Bug = "old_format"))
       /\ o.reused => (o.root = <<>> \/ o.root \in tree.folders)
       /\ (o.truncated \/ a.files = o.listed)
       /\ (o.note = a.note
           \/ (o.filtered /\ o.reused
               /\ o.note = TrueFilteredNote(o.repo, o.fs, o.folders, o.root, o.keep, o.match_names)))

TraceInit == i = 0
TraceNext == i < Len(Observed) /\ Matches(Observed[i + 1]) /\ i' = i + 1
TraceSpec == TraceInit /\ [][TraceNext]_i

AllMatched == i < Len(Observed)
====
