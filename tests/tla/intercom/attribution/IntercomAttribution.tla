---------------------------- MODULE IntercomAttribution ----------------------------
(***************************************************************************)
(* Who wrote each message of a session that receives Intercom messages     *)
(* from a linked peer session (FXC-4541).                                  *)
(*                                                                         *)
(* The receiver's person types prompts and steering; a peer's agent sends  *)
(* explicit text that opens a turn when the receiver is idle, or joins the *)
(* running turn as steering when it is busy. fx saves every message as it  *)
(* goes, a compaction can fold older messages into a summary, a close or a *)
(* crash can stop the running turn, and a later launch reads the log back. *)
(* Two readers read it: this fx ("new") and the last stable release        *)
(* ("old"), which knows no peer.                                           *)
(*                                                                         *)
(* An entry of the log is what fx writes for one message:                  *)
(*   origin  who wrote it: "user", "peer", or "summary"                    *)
(*   place   "opener" (opens a turn) or "steer" (joins one)                *)
(*   by      the opener's author item: "none" (the user's), "peer", or     *)
(*           "child" (a subagent's)                                        *)
(*   frame   how the text starts: "bare" (no frame), "msg" (the subagent   *)
(*           message header), "msg_peer" (that header with the Intercom    *)
(*           source field), or "peer_new" (a header of its own)            *)
(*   label   the sender name fx writes in its own field                    *)
(*   marks   what the text holds: "private" (the sending person's own      *)
(*           words), "peer" (the peer agent's explicit text), "forge"      *)
(*           (peer text that imitates a frame and names another sender)    *)
(*                                                                         *)
(* Design is how fx writes a peer message:                                 *)
(*   "current"  the subagent message path a parent reads today, which     *)
(*              adds what the sender's person typed (user_typed)           *)
(*   "a"        a new peer header and the author item "peer"               *)
(*   "b"        the subagent message header, which the old reader already  *)
(*              knows, with fx's Intercom source field, and the author     *)
(*              item "peer"                                                *)
(* Bug plants one defect in design b.                                      *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Design,     \* "current", "a", or "b"
    Bug,        \* "none" or a planted defect, see below
    MaxLog,     \* the most entries a log holds in a run
    MaxReloads, \* the most launches that read the log back
    Faults      \* whether closes, crashes, and compactions happen

Readers == {"new", "old"}
Label == "frontend"
Forged == "admin"

VARIABLES
    log,        \* Seq of entries, as saved
    phase,      \* "idle" or "busy": whether the receiver runs a turn
    opener,     \* who opened the newest turn: "none", "user", or "peer"
    stopped,    \* the newest turn was stopped by a close or a crash
    reloads,    \* launches so far
    replayWork  \* who opened each turn a launch went on with by itself

vars == <<log, phase, opener, stopped, reloads, replayWork>>

Entry(origin, place, by, frame, label, marks) ==
    [origin |-> origin, place |-> place, by |-> by, frame |-> frame,
     label |-> label, marks |-> marks]

(* What fx writes for the person's message: no author item, no frame. *)
UserEntry(place) == Entry("user", place, "none", "bare", "none", {"private"})

(* What fx writes for a peer's message with the explicit text `marks`. *)
PeerEntry(place, marks) ==
    LET by    == IF place = "opener"
                 THEN (IF Design = "current" THEN "child" ELSE "peer")
                 ELSE "none"
        frame == CASE Design = "current" -> "msg"
                   [] Design = "a" -> "peer_new"
                   [] Design = "b" -> IF place = "steer" /\ Bug = "steer_envelope"
                                      THEN "bare" ELSE "msg_peer"
        extra == IF Design = "current" \/ Bug = "copy_typed" THEN {"private"} ELSE {}
    IN Entry("peer", place, by, frame, Label, marks \cup extra)

(***************************************************************************)
(* How a reader takes an entry: "user" (the user's words, which carry the  *)
(* user's authority), "peer", "agent" (another agent's, untrusted), or     *)
(* "summary" (a compaction's summary, never authority).                    *)
(***************************************************************************)
Classify(r, e) ==
    IF e.origin = "summary" THEN "summary"
    ELSE IF e.place = "opener" THEN
        CASE e.by = "none" -> "user"
          [] r = "old" -> "agent"            \* old fx reads any other author as a subagent's
          [] e.by = "peer" -> IF Bug = "decode_as_user" THEN "user" ELSE "peer"
          [] e.by = "child" -> "agent"
    ELSE
        CASE e.frame = "bare" -> "user"       \* restored steering without a frame is the user's
          [] e.frame = "msg" -> "agent"
          [] e.frame = "msg_peer" -> IF r = "old" THEN "agent" ELSE "peer"
          [] e.frame = "peer_new" -> IF r = "old" THEN "user" ELSE "peer"

(* The sender a reader shows: fx's own field, never the text. *)
ShownLabel(e) ==
    IF Bug = "label_from_text" /\ "forge" \in e.marks THEN Forged ELSE e.label

PeerTexts == {{"peer"}, {"peer", "forge"}}

Init ==
    /\ log = <<>>
    /\ phase = "idle"
    /\ opener = "none"
    /\ stopped = FALSE
    /\ reloads = 0
    /\ replayWork = {}

Room == Len(log) < MaxLog

UserPrompt ==
    /\ Room /\ phase = "idle"
    /\ log' = Append(log, UserEntry("opener"))
    /\ phase' = "busy" /\ opener' = "user" /\ stopped' = FALSE
    /\ UNCHANGED <<reloads, replayWork>>

UserSteer ==
    /\ Room /\ phase = "busy"
    /\ log' = Append(log, UserEntry("steer"))
    /\ UNCHANGED <<phase, opener, stopped, reloads, replayWork>>

(* A peer's message wakes an idle receiver. *)
PeerIdle ==
    /\ Room /\ phase = "idle"
    /\ \E marks \in PeerTexts : log' = Append(log, PeerEntry("opener", marks))
    /\ phase' = "busy" /\ opener' = "peer" /\ stopped' = FALSE
    /\ UNCHANGED <<reloads, replayWork>>

(* A peer's message joins the running turn at a step boundary. *)
PeerBusy ==
    /\ Room /\ phase = "busy"
    /\ \E marks \in PeerTexts : log' = Append(log, PeerEntry("steer", marks))
    /\ UNCHANGED <<phase, opener, stopped, reloads, replayWork>>

TurnEnd ==
    /\ phase = "busy"
    /\ phase' = "idle" /\ stopped' = FALSE
    /\ UNCHANGED <<log, opener, reloads, replayWork>>

(* A close or a crash stops the running turn. *)
Stop ==
    /\ Faults /\ phase = "busy"
    /\ phase' = "idle" /\ stopped' = TRUE
    /\ UNCHANGED <<log, opener, reloads, replayWork>>

(* A compaction folds the first k entries into one summary; the rest stay   *)
(* as they were saved.                                                      *)
Compact ==
    /\ Faults /\ Len(log) >= 2
    /\ \E k \in 1..(Len(log) - 1) :
        LET folded == UNION {log[i].marks : i \in 1..k}
            summary == Entry("summary", "opener", "none", "bare", "none", folded)
            kept(e) == IF Bug = "compaction_bare" /\ e.place = "steer"
                       THEN [e EXCEPT !.frame = "bare"] ELSE e
        IN log' = <<summary>> \o [i \in 1..(Len(log) - k) |-> kept(log[k + i])]
    /\ UNCHANGED <<phase, opener, stopped, reloads, replayWork>>

(* A later launch reads the log back. A turn the person's message opened    *)
(* and a close or crash stopped goes on by itself (D108); one a peer's      *)
(* message opened does not.                                                 *)
Reload ==
    /\ phase = "idle" /\ reloads < MaxReloads
    /\ reloads' = reloads + 1
    /\ IF stopped /\ (opener = "user" \/ (opener = "peer" /\ Bug = "resume_peer_turn"))
       THEN /\ replayWork' = replayWork \cup {opener}
            /\ phase' = "busy"
       ELSE UNCHANGED <<replayWork, phase>>
    /\ stopped' = FALSE
    /\ UNCHANGED <<log, opener>>

Next ==
    \/ UserPrompt \/ UserSteer \/ PeerIdle \/ PeerBusy
    \/ TurnEnd \/ Stop \/ Compact \/ Reload

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
Origins == {"user", "peer", "summary"}
Marks == {"private", "peer", "forge"}

TypeOK ==
    /\ \A i \in DOMAIN log :
        /\ log[i].origin \in Origins
        /\ log[i].place \in {"opener", "steer"}
        /\ log[i].by \in {"none", "peer", "child"}
        /\ log[i].frame \in {"bare", "msg", "msg_peer", "peer_new"}
        /\ log[i].marks \subseteq Marks
    /\ phase \in {"idle", "busy"}
    /\ opener \in {"none", "user", "peer"}
    /\ stopped \in BOOLEAN
    /\ replayWork \subseteq {"user", "peer"}

(* No reader ever takes a peer's message for the user's words. *)
PeerNeverUser ==
    \A r \in Readers, i \in DOMAIN log :
        log[i].origin = "peer" => Classify(r, log[i]) # "user"

(* The person's words stay the person's for both readers. *)
UserStaysUser ==
    \A r \in Readers, i \in DOMAIN log :
        log[i].origin = "user" => Classify(r, log[i]) = "user"

(* This fx reads every peer message as the peer's, with the sender fx wrote. *)
LabelSurvives ==
    \A i \in DOMAIN log :
        log[i].origin = "peer" =>
            /\ Classify("new", log[i]) = "peer"
            /\ ShownLabel(log[i]) = Label

(* A peer record holds only the peer's explicit text. *)
OnlyExplicit ==
    \A i \in DOMAIN log :
        log[i].origin = "peer" => log[i].marks \subseteq {"peer", "forge"}

(* Reading the log back never starts work for a peer's message. *)
ReplayStartsNoPeerWork == "peer" \notin replayWork

(* Witness: a launch goes on with the person's stopped turn (D108). *)
NoUserReplayWork == "user" \notin replayWork

(* Witness: a peer's message joins a busy turn after a compaction. *)
NoPeerSteerAfterCompaction ==
    ~(\E i, j \in DOMAIN log :
        /\ i < j /\ log[i].origin = "summary"
        /\ log[j].origin = "peer" /\ log[j].place = "steer")
=============================================================================
