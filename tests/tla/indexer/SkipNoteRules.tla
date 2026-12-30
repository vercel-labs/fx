---- MODULE SkipNoteRules ----
\* What glob_files and grep_files list, and what their note says about the
\* entries a scan skipped by name (src/core/indexer/scan.zig listDirectory,
\* src/core/workspace/tool_files.zig collect and Completeness.writeNotes).
\* SkipNote.tla runs these rules across the life of the @-completion
\* snapshot; SkipNoteTrace.tla checks runs of the built fx against them.
\*
\* A path is a sequence of names from the workspace root. Outside a git
\* repository, and below an ignored root, the scan leaves out every entry
\* whose name is in Skip and never reads below a skipped folder. Inside a
\* repository it skips nothing by name. The listing then keeps the search
\* root's subtree and drops files below a hidden folder unless hidden
\* folders are kept.
\*
\* A filtered search (Filtered = TRUE) has a file filter Pass and a root
\* folder filter MatchNames. A fresh filtered scan enters only top-level
\* folders of its root whose name can match (Last(d) in MatchNames), and
\* lists only files in Pass that pass the skip and hidden rules. Its tree is
\* pruned (pruned = TRUE): it does not hold files or skipped entries below a
\* pruned top-level folder, so the note names exactly the skipped entries
\* outside pruned folders. A saved unfiltered workspace snapshot can still
\* answer a filtered search: its tree was never pruned, so file collection
\* applies Pass but the note still names skipped entries inside folders a
\* fresh filtered walk would prune. Both notes are allowed on reuse (the
\* fresh one and the full snapshot one) because the saved tree predates the
\* filter's pruning; no file is lost. A pruned tree is never saved
\* (NoPrunedSnapshot; snapshot.zig refuses Tree.dir_filtered). An unfiltered
\* search keeps the old rules.
\*
\* Bug names the behavior: "none" is fx with the note, "today" is fx before
\* it, which notes nothing. The others are planted mistakes: "flag" prints a
\* fixed note whenever names apply, "unsaved" saves no skipped list in the
\* snapshot, "whole_tree" reports skips outside the searched folder,
\* "hidden" reports skips the hidden filter would have dropped anyway,
\* "old_format" reuses a snapshot an older fx saved without the list,
\* "prunes_match" prunes a top-level folder whose name can match, and
\* "saves_pruned" saves a pruned tree.
EXTENDS Integers, Sequences, FiniteSets

CONSTANTS Skip, Hidden, Bug

Last(p) == p[Len(p)]
\* p lies strictly below root.
Under(root, p) == Len(p) > Len(root) /\ SubSeq(p, 1, Len(root)) = root
\* p is a direct child of root.
TopChild(root, p) ==
    /\ Len(p) = Len(root) + 1
    /\ (Len(root) = 0 \/ SubSeq(p, 1, Len(root)) = root)
\* The names of p strictly below root, without p's own name.
Between(root, p) == {p[k] : k \in (Len(root) + 1)..(Len(p) - 1)}
\* The names of p strictly below root, with p's own name.
Below(root, p) == {p[k] : k \in (Len(root) + 1)..Len(p)}
\* The walk from root reaches p: no folder on the way down was skipped.
Reached(repo, root, p) == Under(root, p) /\ (repo \/ Between(root, p) \cap Skip = {})
SkippedAt(repo, root, p) == ~repo /\ Reached(repo, root, p) /\ Last(p) \in Skip
HiddenBelow(root, p) == Between(root, p) \cap Hidden # {}

\* One scan of root over the existing paths fs: the files it lists, the
\* folders it read, the entries it skipped by name, and whether the tree is
\* pruned.
Scan(repo, fs, files, folders, root) ==
    [files |-> {f \in fs \cap files : Reached(repo, root, f) /\ (repo \/ Last(f) \notin Skip)},
     folders |-> {d \in fs \cap folders : Reached(repo, root, d) /\ (repo \/ Last(d) \notin Skip)},
     skipped |-> {p \in fs : SkippedAt(repo, root, p)},
     pruned |-> FALSE]

\* A top-level folder of root that the folder filter cannot match. A skipped
\* top-level folder is skipped before the folder filter runs and is named.
CorrectPrunedTop(repo, fs, folders, root, match_names) ==
    {d \in fs \cap folders :
        /\ TopChild(root, d)
        /\ ~SkippedAt(repo, root, d)
        /\ Last(d) \notin match_names}

\* The planted "prunes_match" mistake prunes matching top-level folders
\* instead of keeping them.
ImplementationPrunedTop(repo, fs, folders, root, match_names) ==
    LET top == {d \in fs \cap folders : TopChild(root, d) /\ ~SkippedAt(repo, root, d)}
    IN IF Bug = "prunes_match"
       THEN {d \in top : Last(d) \in match_names}
       ELSE {d \in top : Last(d) \notin match_names}

AtOrBelow(d, p) == p = d \/ Under(d, p)

WithinPruned(repo, fs, folders, root, match_names, p) ==
    \E d \in ImplementationPrunedTop(repo, fs, folders, root, match_names) : AtOrBelow(d, p)
WithinCorrectPruned(repo, fs, folders, root, match_names, p) ==
    \E d \in CorrectPrunedTop(repo, fs, folders, root, match_names) : AtOrBelow(d, p)

\* A fresh filtered scan: only top-level folders whose name can match are
\* entered, and only files in pass are listed. Files, folders, and skipped
\* entries below a pruned top-level folder are not in the tree. Its tree is
\* marked pruned, so it must never be saved.
FilteredScan(repo, fs, files, folders, root, pass, match_names) ==
    [files |-> {f \in fs \cap files :
                    /\ Reached(repo, root, f)
                    /\ (repo \/ Last(f) \notin Skip)
                    /\ ~WithinPruned(repo, fs, folders, root, match_names, f)
                    /\ f \in pass},
     folders |-> {d \in fs \cap folders :
                    /\ Reached(repo, root, d)
                    /\ (repo \/ Last(d) \notin Skip)
                    /\ ~WithinPruned(repo, fs, folders, root, match_names, d)},
     skipped |-> {p \in fs :
                    /\ SkippedAt(repo, root, p)
                    /\ ~WithinPruned(repo, fs, folders, root, match_names, p)},
     pruned |-> TRUE]

Scanned(repo, fs, files, folders, root, filtered, pass, match_names) ==
    IF filtered THEN FilteredScan(repo, fs, files, folders, root, pass, match_names)
    ELSE Scan(repo, fs, files, folders, root)

\* tool_files.collect: files in the subtree, then the hidden filter. A
\* skipped entry is reported only where its files would have been listed:
\* not below a hidden folder, and not itself a hidden name, unless hidden
\* folders are kept.
Listed(tree, root, keep) == {f \in tree.files : Under(root, f) /\ (keep \/ ~HiddenBelow(root, f))}
Reported(tree, root, keep) ==
    {p \in tree.skipped :
        /\ (Bug = "whole_tree" \/ Under(root, p))
        /\ (keep \/ Bug = "hidden" \/ (~HiddenBelow(root, p) /\ Last(p) \notin Hidden))}
NoNote == [count |-> 0, names |-> {}]
Note(repo, tree, root, keep) ==
    CASE Bug = "today" -> NoNote
      [] Bug = "flag" -> IF repo THEN NoNote ELSE [count |-> 1, names |-> Skip]
      [] OTHER -> LET r == Reported(tree, root, keep)
                  IN [count |-> Cardinality(r), names |-> {Last(p) : p \in r}]

\* A filtered search applies its file filter to the tree it uses. A fresh
\* filtered tree already holds only passing files; a reused complete snapshot
\* holds all files, so Pass selects the entries that pass the filter. Its note
\* follows the tree's skipped entries.
Answer(repo, tree, root, keep, filtered, pass) ==
    LET files == Listed(tree, root, keep)
    IN [files |-> IF filtered THEN {f \in files : f \in pass} ELSE files,
        note |-> Note(repo, tree, root, keep)]

\* The tree a current (v4) snapshot keeps.
Saved(tree) == IF Bug = "unsaved" THEN [tree EXCEPT !.skipped = {}] ELSE tree
\* The tree a v3 snapshot from an older fx keeps: no skipped list.
SavedOld(tree) == [tree EXCEPT !.skipped = {}]

\* What the person should see, read from the folder itself.
TrueFiles(repo, fs, files, root, keep, filtered, pass) ==
    {f \in fs \cap files :
        /\ Under(root, f)
        /\ (keep \/ ~HiddenBelow(root, f))
        /\ (repo \/ Below(root, f) \cap Skip = {})
        /\ (~filtered \/ f \in pass)}
TrueSkipped(repo, fs, root, keep) ==
    {p \in fs : SkippedAt(repo, root, p) /\ (keep \/ (~HiddenBelow(root, p) /\ Last(p) \notin Hidden))}
TrueNote(repo, fs, root, keep) ==
    LET s == TrueSkipped(repo, fs, root, keep)
    IN [count |-> Cardinality(s), names |-> {Last(p) : p \in s}]
\* The fresh filtered note names exactly the skipped entries outside pruned
\* folders.
TrueFilteredSkipped(repo, fs, folders, root, keep, match_names) ==
    {p \in fs :
        /\ SkippedAt(repo, root, p)
        /\ (keep \/ (~HiddenBelow(root, p) /\ Last(p) \notin Hidden))
        /\ ~WithinCorrectPruned(repo, fs, folders, root, match_names, p)}
TrueFilteredNote(repo, fs, folders, root, keep, match_names) ==
    LET s == TrueFilteredSkipped(repo, fs, folders, root, keep, match_names)
    IN [count |-> Cardinality(s), names |-> {Last(p) : p \in s}]
====
