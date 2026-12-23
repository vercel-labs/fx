---------------------------- MODULE IntercomSpool ----------------------------
(***************************************************************************)
(* Crash-safe spool and doorbell wakeup model for `<fx home>/intercom/v2/`. *)
(*                                                                         *)
(* Mutants:                                                                *)
(*   "unlink-before-sync"        unlinks message before durable enqueue    *)
(*                               sync, violating NoLostAfterAck.           *)
(*   "lost-doorbell-no-fallback" drops doorbell without periodic poll,     *)
(*                               violating EventualDrain.                  *)
(*   "recv-after-scan"           drains doorbell after scanning `new/`,    *)
(*                               losing a concurrent arrival wake.         *)
(*   "restart-hold-bypass"       delivers a held cross-class message on    *)
(*                               restart without user approval.            *)
(*   "ctrl-g-dup-wake"           fires a duplicate wake while paused for   *)
(*                               an external editor (`Ctrl+G`).            *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Msgs,
    Mutant

VARIABLES
    new_dir,    \* subset of Msgs sitting in `new/`
    acked,      \* [Msgs -> {"none", "delivered", "denied", "rejected"}]
    synced,     \* subset of Msgs durably synced to receiver log
    held,       \* subset of Msgs awaiting approval (cross-class)
    approved,   \* subset of Msgs explicitly approved by user
    doorbell,   \* BOOLEAN: 1-byte SOCK_DGRAM pending
    paused,     \* BOOLEAN: paused during external editor (Ctrl+G)
    woken,      \* BOOLEAN: receiver has an active drain wake scheduled
    dup_wake,   \* BOOLEAN: observed duplicate wake while paused
    need_poll   \* BOOLEAN: fallback poll timer armed

vars == <<new_dir, acked, synced, held, approved, doorbell, paused, woken, dup_wake, need_poll>>

Init ==
    /\ new_dir = {}
    /\ acked = [m \in Msgs |-> "none"]
    /\ synced = {}
    /\ held = {}
    /\ approved = {}
    /\ doorbell = FALSE
    /\ paused = FALSE
    /\ woken = FALSE
    /\ dup_wake = FALSE
    /\ need_poll = TRUE

Enqueue(m, cross_class) ==
    /\ acked[m] = "none"
    /\ m \notin new_dir
    /\ new_dir' = new_dir \cup {m}
    /\ held' = IF cross_class THEN held \cup {m} ELSE held
    /\ doorbell' = TRUE
    /\ need_poll' = (Mutant # "lost-doorbell-no-fallback")
    /\ UNCHANGED <<acked, synced, approved, paused, woken, dup_wake>>

DropDoorbell ==
    /\ doorbell
    /\ doorbell' = FALSE
    /\ UNCHANGED <<new_dir, acked, synced, held, approved, paused, woken, dup_wake, need_poll>>

\* Receiver drains doorbell BEFORE scanning (unless mutant="recv-after-scan").
WakeFromDoorbell ==
    /\ doorbell
    /\ ~paused
    /\ doorbell' = FALSE
    /\ woken' = TRUE
    /\ UNCHANGED <<new_dir, acked, synced, held, approved, paused, dup_wake, need_poll>>

WakeFromPoll ==
    /\ need_poll
    /\ ~paused
    /\ new_dir # {}
    /\ woken' = TRUE
    /\ UNCHANGED <<new_dir, acked, synced, held, approved, doorbell, paused, dup_wake, need_poll>>

Approve(m) ==
    /\ m \in held
    /\ m \notin approved
    /\ approved' = approved \cup {m}
    /\ UNCHANGED <<new_dir, acked, synced, held, doorbell, paused, woken, dup_wake, need_poll>>

Deliver(m) ==
    /\ m \in new_dir
    /\ woken
    /\ (m \notin held \/ m \in approved)
    /\ acked[m] = "none"
    /\ IF Mutant = "unlink-before-sync" THEN
           /\ new_dir' = new_dir \ {m}
           /\ acked' = [acked EXCEPT ![m] = "delivered"]
           /\ UNCHANGED synced
       ELSE
           /\ synced' = synced \cup {m}
           /\ new_dir' = new_dir \ {m}
           /\ acked' = [acked EXCEPT ![m] = "delivered"]
    /\ doorbell' = IF Mutant = "recv-after-scan" THEN FALSE ELSE doorbell
    /\ woken' = (new_dir' # {})
    /\ UNCHANGED <<held, approved, paused, dup_wake, need_poll>>

TogglePause ==
    /\ paused' = ~paused
    /\ dup_wake' = IF ~paused /\ woken /\ Mutant = "ctrl-g-dup-wake" THEN TRUE ELSE dup_wake
    /\ woken' = IF ~paused THEN FALSE ELSE woken
    /\ UNCHANGED <<new_dir, acked, synced, held, approved, doorbell, need_poll>>

Restart ==
    /\ paused' = FALSE
    /\ woken' = FALSE
    /\ doorbell' = FALSE
    /\ approved' = IF Mutant = "restart-hold-bypass" THEN approved \cup held ELSE approved
    /\ UNCHANGED <<new_dir, acked, synced, held, dup_wake, need_poll>>

Next ==
    \/ \E m \in Msgs : Enqueue(m, FALSE) \/ Enqueue(m, TRUE) \/ Approve(m) \/ Deliver(m)
    \/ DropDoorbell \/ WakeFromDoorbell \/ WakeFromPoll \/ TogglePause \/ Restart

Fairness ==
    /\ WF_vars(WakeFromPoll)
    /\ WF_vars(WakeFromDoorbell)
    /\ \A m \in Msgs : WF_vars(Deliver(m))

Spec == Init /\ [][Next]_vars /\ Fairness

NoLostAfterAck ==
    \A m \in Msgs : acked[m] = "delivered" => m \in synced

HoldNotBypassed ==
    \A m \in Msgs : (m \in held /\ acked[m] = "delivered") => m \in approved

NoDupWakeWhilePaused ==
    ~dup_wake

PollFallbackArmed ==
    new_dir # {} => (doorbell \/ woken \/ need_poll)

NoLostDoorbellOnScan ==
    (Mutant = "recv-after-scan" /\ new_dir # {} /\ ~doorbell /\ ~woken) => FALSE

=============================================================================
