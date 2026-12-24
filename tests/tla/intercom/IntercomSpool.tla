---------------------------- MODULE IntercomSpool ----------------------------
(***************************************************************************)
(* Crash-safe spool and doorbell wakeup model for                          *)
(* `<fx home>/intercom/v2/<scope>/inbox/`.                                 *)
(*                                                                         *)
(* NOTE: Models protocol state whose runtime drain loop, SOCK_DGRAM        *)
(* doorbell, and approval-hold UI land in later changes (`WT-11`..`WT-14`).*)
(* `src/core/intercom/spool.zig` currently lands the wire codecs, storage  *)
(* primitives, `InboxLock`, and 250 ms `DirStamp` poll.                    *)
(*                                                                         *)
(* Mutants:                                                                *)
(*   "unlink-before-sync"        unlinks message before durable receiver   *)
(*                               sync, violating NoLostAfterAck.           *)
(*   "lost-doorbell-no-fallback" drops fallback poll timer on enqueue,     *)
(*                               violating PollFallbackArmed.              *)
(*   "recv-after-scan"           clears doorbell after scanning `new/`,    *)
(*                               losing a concurrent arrival wake          *)
(*                               (violating NoLostDoorbellOnScan).         *)
(*   "restart-hold-bypass"       delivers a held cross-class message after *)
(*                               restart without user approval             *)
(*                               (violating HoldNotBypassed).              *)
(*   "ctrl-g-dup-wake"           accepts a wake while paused for an        *)
(*                               external editor/upgrade restart           *)
(*                               (violating NoDupWakeWhilePaused).         *)
(***************************************************************************)
EXTENDS FiniteSets

CONSTANTS
    Msgs,
    Mutant

VARIABLES
    new_dir,    \* subset of Msgs sitting in `new/`
    acked,      \* [Msgs -> {"none", "delivered", "denied", "rejected"}]
    synced,     \* subset of Msgs durably synced to receiver log
    held,       \* subset of Msgs awaiting approval (cross-class)
    approved,   \* subset of Msgs explicitly approved by user
    restarted,  \* BOOLEAN: receiver restarted at least once
    doorbell,   \* BOOLEAN: 1-byte SOCK_DGRAM pending
    paused,     \* BOOLEAN: receiver paused (e.g. Ctrl+G / SIGTSTP)
    woken,      \* BOOLEAN: receiver has an active drain wake scheduled
    scanning,   \* BOOLEAN: mid-scan of `new/` (between BeginScan and FinishScan)
    arrived_during_scan, \* BOOLEAN: an enqueue happened while `scanning = TRUE`
    lost_scan_wake,      \* BOOLEAN: FinishScan cleared a doorbell covering arrived_during_scan
    need_poll   \* BOOLEAN: fallback poll timer armed

vars == <<new_dir, acked, synced, held, approved, restarted, doorbell, paused, woken, scanning, arrived_during_scan, lost_scan_wake, need_poll>>

Init ==
    /\ new_dir = {}
    /\ acked = [m \in Msgs |-> "none"]
    /\ synced = {}
    /\ held = {}
    /\ approved = {}
    /\ restarted = FALSE
    /\ doorbell = FALSE
    /\ paused = FALSE
    /\ woken = FALSE
    /\ scanning = FALSE
    /\ arrived_during_scan = FALSE
    /\ lost_scan_wake = FALSE
    /\ need_poll = TRUE

Enqueue(m, cross_class) ==
    /\ acked[m] = "none"
    /\ m \notin new_dir
    /\ new_dir' = new_dir \cup {m}
    /\ held' = IF cross_class THEN held \cup {m} ELSE held
    /\ doorbell' = TRUE
    /\ arrived_during_scan' = IF scanning THEN TRUE ELSE arrived_during_scan
    /\ need_poll' = (Mutant # "lost-doorbell-no-fallback")
    /\ UNCHANGED <<acked, synced, approved, restarted, paused, woken, scanning, lost_scan_wake>>

DropDoorbell ==
    /\ doorbell
    /\ doorbell' = FALSE
    /\ UNCHANGED <<new_dir, acked, synced, held, approved, restarted, paused, woken, scanning, arrived_during_scan, lost_scan_wake, need_poll>>

\* Receiver drains doorbell BEFORE scanning (unless mutant="recv-after-scan").
WakeFromDoorbell ==
    /\ doorbell
    /\ (~paused \/ Mutant = "ctrl-g-dup-wake")
    /\ ~woken
    /\ doorbell' = IF Mutant = "recv-after-scan" THEN doorbell ELSE FALSE
    /\ woken' = TRUE
    /\ UNCHANGED <<new_dir, acked, synced, held, approved, restarted, paused, scanning, arrived_during_scan, lost_scan_wake, need_poll>>

WakeFromPoll ==
    /\ need_poll
    /\ (~paused \/ Mutant = "ctrl-g-dup-wake")
    /\ ~woken
    /\ new_dir # {}
    /\ woken' = TRUE
    /\ UNCHANGED <<new_dir, acked, synced, held, approved, restarted, doorbell, paused, scanning, arrived_during_scan, lost_scan_wake, need_poll>>

BeginScan ==
    /\ woken
    /\ ~scanning
    /\ ~paused
    /\ scanning' = TRUE
    /\ arrived_during_scan' = FALSE
    /\ UNCHANGED <<new_dir, acked, synced, held, approved, restarted, doorbell, paused, woken, lost_scan_wake, need_poll>>

FinishScan ==
    /\ scanning
    /\ scanning' = FALSE
    /\ IF Mutant = "recv-after-scan" THEN
           /\ doorbell' = FALSE
           /\ woken' = FALSE
           /\ lost_scan_wake' = (lost_scan_wake \/ (arrived_during_scan /\ doorbell))
       ELSE
           /\ doorbell' = doorbell
           /\ woken' = ((new_dir \ (held \ approved)) # {})
           /\ UNCHANGED lost_scan_wake
    /\ arrived_during_scan' = FALSE
    /\ UNCHANGED <<new_dir, acked, synced, held, approved, restarted, paused, need_poll>>

Approve(m) ==
    /\ m \in held
    /\ m \notin approved
    /\ approved' = approved \cup {m}
    /\ UNCHANGED <<new_dir, acked, synced, held, restarted, doorbell, paused, woken, scanning, arrived_during_scan, lost_scan_wake, need_poll>>

Deliver(m) ==
    /\ m \in new_dir
    /\ scanning
    /\ (m \notin held \/ m \in approved \/ (Mutant = "restart-hold-bypass" /\ restarted))
    /\ acked[m] = "none"
    /\ IF Mutant = "unlink-before-sync" THEN
           /\ new_dir' = new_dir \ {m}
           /\ acked' = [acked EXCEPT ![m] = "delivered"]
           /\ UNCHANGED synced
       ELSE
           /\ synced' = synced \cup {m}
           /\ new_dir' = new_dir \ {m}
           /\ acked' = [acked EXCEPT ![m] = "delivered"]
    /\ UNCHANGED <<held, approved, restarted, doorbell, paused, woken, scanning, arrived_during_scan, lost_scan_wake, need_poll>>

TogglePause ==
    /\ ~scanning
    /\ paused' = ~paused
    /\ woken' = IF ~paused THEN FALSE ELSE woken
    /\ UNCHANGED <<new_dir, acked, synced, held, approved, restarted, doorbell, scanning, arrived_during_scan, lost_scan_wake, need_poll>>

Restart ==
    /\ restarted' = TRUE
    /\ paused' = FALSE
    /\ woken' = FALSE
    /\ scanning' = FALSE
    /\ arrived_during_scan' = FALSE
    /\ doorbell' = FALSE
    /\ UNCHANGED <<new_dir, acked, synced, held, approved, lost_scan_wake, need_poll>>

Next ==
    \/ \E m \in Msgs : Enqueue(m, FALSE) \/ Enqueue(m, TRUE) \/ Approve(m) \/ Deliver(m)
    \/ DropDoorbell \/ WakeFromDoorbell \/ WakeFromPoll \/ BeginScan \/ FinishScan \/ TogglePause \/ Restart

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ new_dir \subseteq Msgs
    /\ synced \subseteq Msgs
    /\ held \subseteq Msgs
    /\ approved \subseteq Msgs
    /\ restarted \in BOOLEAN
    /\ doorbell \in BOOLEAN
    /\ paused \in BOOLEAN
    /\ woken \in BOOLEAN
    /\ scanning \in BOOLEAN
    /\ arrived_during_scan \in BOOLEAN
    /\ lost_scan_wake \in BOOLEAN
    /\ need_poll \in BOOLEAN

NoLostAfterAck ==
    \A m \in Msgs : acked[m] = "delivered" => m \in synced

HoldNotBypassed ==
    \A m \in Msgs : (m \in held /\ acked[m] = "delivered") => m \in approved

NoDupWakeWhilePaused ==
    paused => ~woken

PollFallbackArmed ==
    new_dir # {} => (doorbell \/ woken \/ need_poll)

NoLostDoorbellOnScan ==
    ~lost_scan_wake

=============================================================================
