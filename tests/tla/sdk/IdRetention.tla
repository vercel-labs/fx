------------------------------ MODULE IdRetention ------------------------------
(***************************************************************************)
(* What a durable session remembers of the message ids it took, across     *)
(* checkpoints: `foldSessionLog` and `checkpointIds` in sdk/durable.js.    *)
(*                                                                         *)
(* The app sends prompts and steers, each with its own id, and may send    *)
(* any of them again with the same id, as a retry after a lost response.   *)
(* The sender writes an input only for an id its read of the log does not  *)
(* know. A queue may also deliver a message again; a delivery that found   *)
(* its id known looks at the log once more after the turns it ran.         *)
(*                                                                         *)
(* The worker starts a turn for a pending prompt, and the open turn        *)
(* accepts a pending steer: it holds the steer until its model request     *)
(* carries it (Place), or hands it back unplaced (Withdraw), and then the  *)
(* steer waits for a turn again. The turn lifecycle itself is left out:    *)
(* only which ids are taken matters here.                                  *)
(*                                                                         *)
(* A read folds the log from its latest checkpoint, so a checkpoint must   *)
(* stand for every id taken before it. It lists the newest Window taken    *)
(* ids in the order they were taken (`recent`, 256 in the code), and the   *)
(* steers the open turn holds (`held`). With KeepOlder it also keeps every *)
(* other taken id (`older`); without it, as libfx did, an id past the      *)
(* window is forgotten (IdRetention-Window.cfg). A held steer never goes   *)
(* into `older`, since a withdrawal must be able to hand it back; with     *)
(* OlderTakesHeld it does (IdRetention-OlderTakesHeld.cfg). And `older`    *)
(* takes every taken id the checkpoint does not list, not only those the   *)
(* ordered list drops: a steer placed after it left the window while held  *)
(* is in no list; with OlderFromOrder it is forgotten                      *)
(* (IdRetention-OlderFromOrder.cfg).                                       *)
(*                                                                         *)
(* With WorkerWrites, a delivery whose id the log no longer knows writes   *)
(* the input itself, with no content, as libfx's worker did through        *)
(* `earlyStart` (IdRetention-WorkerWrites.cfg). Only the sender writes an  *)
(* input: a queued message names its input and holds none.                 *)
(*                                                                         *)
(* Each id is sent again and delivered again at most once, and each steer *)
(* withdrawn at most once, so the state graph has no cycle and every walk  *)
(* of it ends.                                                             *)
(* `act` names each step and its id, so                                    *)
(* tests/tla/drivers/sdk/id-retention.ts can walk any path of the state    *)
(* graph against the real fold.                                            *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Prompts,         \* ids the app sends as prompts
    Steers,          \* ids the app sends as steers
    Window,          \* taken ids a checkpoint lists in order
    MaxCheckpoints,  \* bound on checkpoints, for a finite graph
    KeepOlder,       \* a checkpoint keeps every taken id past its window
    OlderTakesHeld,  \* a held steer past the window goes into `older` too
    OlderFromOrder,  \* `older` takes only the ids the ordered list drops
    WorkerWrites     \* a delivery the log forgot writes its input itself

ASSUME Window \in Nat \ {0} /\ MaxCheckpoints \in Nat
ASSUME Prompts \cap Steers = {}
ASSUME KeepOlder \in BOOLEAN /\ OlderTakesHeld \in BOOLEAN /\ OlderFromOrder \in BOOLEAN /\ WorkerWrites \in BOOLEAN

Ids == Prompts \cup Steers

VARIABLES
    sent,        \* ids the app has sent at least once
    visible,     \* ids whose input the fold reads: pending at the checkpoint, or written since
    blank,       \* inputs among them a worker wrote, with no content
    recent,      \* taken ids in the order taken, as the fold lists them
    consumed,    \* taken ids the fold knows from the checkpoint's list, its held steers, and since
    held,        \* steers the open turn accepted and has not placed
    older,       \* taken ids the latest checkpoint keeps past its window
    inflight,    \* deliveries that found their id known and look again later
    retried,     \* ids the app sent again, each at most once
    delivered,   \* ids delivered again, each at most once
    withdrawals, \* steers withdrawn, each at most once
    took,        \* ids taken and not handed back, as the app would count them
    runs,        \* turns each prompt started
    placed,      \* times each steer reached a model request
    blankTurn,   \* whether a turn started from an input with no content
    checkpoints, \* checkpoints written
    act          \* the last step, for the driver

vars == <<sent, visible, blank, recent, consumed, held, older, inflight, retried, delivered, withdrawals, took, runs, placed, blankTurn, checkpoints, act>>

Range(s) == {s[k] : k \in DOMAIN s}

\* Whether the fold knows `i` as taken.
Taken(i) == i \in consumed \/ (KeepOlder /\ i \in older)
\* Whether the fold knows `i` at all: taken, or an input it reads.
Known(i) == Taken(i) \/ i \in visible
Pending == {i \in visible : ~Taken(i)}

\* The newest Window ids of `s`, in order.
Last(s) == IF Len(s) <= Window THEN s ELSE SubSeq(s, Len(s) - Window + 1, Len(s))

TypeOK ==
    /\ sent \subseteq Ids /\ visible \subseteq Ids /\ blank \subseteq visible
    /\ Range(recent) \subseteq Ids /\ consumed \subseteq Ids /\ held \subseteq Steers
    /\ older \subseteq Ids /\ inflight \subseteq Ids /\ took \subseteq Ids
    /\ retried \subseteq Ids /\ delivered \subseteq Ids /\ withdrawals \subseteq Steers
    /\ runs \in [Prompts -> Nat] /\ placed \in [Steers -> Nat]
    /\ blankTurn \in BOOLEAN /\ checkpoints \in Nat

Init ==
    /\ sent = {} /\ visible = {} /\ blank = {}
    /\ recent = <<>> /\ consumed = {} /\ held = {} /\ older = {}
    /\ inflight = {} /\ retried = {} /\ delivered = {} /\ withdrawals = {} /\ took = {}
    /\ runs = [p \in Prompts |-> 0] /\ placed = [s \in Steers |-> 0]
    /\ blankTurn = FALSE /\ checkpoints = 0
    /\ act = <<"Init">>

\* The app sends `i` for the first time; the sender writes its input.
Send(i) ==
    /\ i \notin sent
    /\ sent' = sent \cup {i}
    /\ visible' = visible \cup {i}
    /\ act' = <<"Send", i>>
    /\ UNCHANGED <<retried, delivered, withdrawals, blank, recent, consumed, held, older, inflight, took, runs, placed, blankTurn, checkpoints>>

\* The app sends `i` again with the same id. The sender writes its input
\* again only when its read of the log does not know it.
Retry(i) ==
    /\ i \in sent /\ i \notin retried
    /\ retried' = retried \cup {i}
    /\ visible' = IF Known(i) THEN visible ELSE visible \cup {i}
    /\ act' = <<"Retry", i>>
    /\ UNCHANGED <<delivered, withdrawals, sent, blank, recent, consumed, held, older, inflight, took, runs, placed, blankTurn, checkpoints>>

\* A queue delivers `i` again; the worker acts only on an id the log knows.
Deliver(i) ==
    /\ i \in sent /\ i \notin delivered /\ Known(i)
    /\ inflight' = inflight \cup {i}
    /\ delivered' = delivered \cup {i}
    /\ act' = <<"Deliver", i>>
    /\ UNCHANGED <<retried, sent, visible, blank, recent, consumed, held, older, withdrawals, took, runs, placed, blankTurn, checkpoints>>

\* That delivery reads the log again after the turns it ran.
LookAgain(i) ==
    /\ i \in inflight
    /\ inflight' = inflight \ {i}
    /\ IF WorkerWrites /\ ~Known(i)
         THEN /\ visible' = visible \cup {i}
              /\ blank' = blank \cup {i}
         ELSE UNCHANGED <<visible, blank>>
    /\ act' = <<"LookAgain", i>>
    /\ UNCHANGED <<retried, delivered, withdrawals, sent, recent, consumed, held, older, took, runs, placed, blankTurn, checkpoints>>

\* The worker starts a turn for a pending prompt.
Start(p) ==
    /\ p \in Prompts \cap Pending
    /\ consumed' = consumed \cup {p}
    /\ recent' = Append(recent, p)
    /\ took' = took \cup {p}
    /\ runs' = [runs EXCEPT ![p] = @ + 1]
    /\ blankTurn' = (blankTurn \/ p \in blank)
    /\ act' = <<"Start", p>>
    /\ UNCHANGED <<retried, delivered, withdrawals, sent, visible, blank, held, older, inflight, placed, checkpoints>>

\* The open turn accepts a pending steer and holds it.
Accept(s) ==
    /\ s \in Steers \cap Pending
    /\ consumed' = consumed \cup {s}
    /\ held' = held \cup {s}
    /\ recent' = Append(recent, s)
    /\ took' = took \cup {s}
    /\ act' = <<"Accept", s>>
    /\ UNCHANGED <<retried, delivered, withdrawals, sent, visible, blank, older, inflight, runs, placed, blankTurn, checkpoints>>

\* Its model request carries the held steer.
Place(s) ==
    /\ s \in held
    /\ held' = held \ {s}
    /\ placed' = [placed EXCEPT ![s] = @ + 1]
    /\ act' = <<"Place", s>>
    /\ UNCHANGED <<retried, delivered, withdrawals, sent, visible, blank, recent, consumed, older, inflight, took, runs, blankTurn, checkpoints>>

\* The turn ends without placing the held steer, which waits for a turn again.
Withdraw(s) ==
    /\ s \in held /\ s \notin withdrawals
    /\ withdrawals' = withdrawals \cup {s}
    /\ held' = held \ {s}
    /\ consumed' = consumed \ {s}
    /\ recent' = SelectSeq(recent, LAMBDA x : x # s)
    /\ took' = took \ {s}
    /\ act' = <<"Withdraw", s>>
    /\ UNCHANGED <<retried, delivered, sent, visible, blank, older, inflight, runs, placed, blankTurn, checkpoints>>

\* A checkpoint lands, and every later read folds from it alone.
Checkpoint ==
    LET window == Last(recent)
        dropped == {recent[k] : k \in 1..(Len(recent) - Len(window))}
        past == IF OlderFromOrder THEN dropped \ held
                ELSE IF OlderTakesHeld THEN consumed \ Range(window)
                ELSE (consumed \ held) \ Range(window)
        nextOlder == IF KeepOlder THEN older \cup past ELSE older
        \* The inputs it keeps: those no turn took, and the held ones.
        kept == {i \in visible : ~Taken(i)} \cup (held \cap visible)
    IN
    /\ checkpoints < MaxCheckpoints
    /\ checkpoints' = checkpoints + 1
    /\ recent' = window
    /\ older' = nextOlder
    /\ consumed' = Range(window) \cup held
    /\ visible' = kept
    /\ blank' = blank \cap kept
    /\ act' = <<"Checkpoint">>
    /\ UNCHANGED <<retried, delivered, withdrawals, sent, held, inflight, took, runs, placed, blankTurn>>

Next ==
    \/ \E i \in Ids : Send(i) \/ Retry(i) \/ Deliver(i) \/ LookAgain(i)
    \/ \E p \in Prompts : Start(p)
    \/ \E s \in Steers : Accept(s) \/ Place(s) \/ Withdraw(s)
    \/ Checkpoint

Spec == Init /\ [][Next]_vars

(* Each prompt's turn runs once, however often its id comes again. *)
RunsOnce == \A p \in Prompts : runs[p] <= 1
(* Each steer reaches a model request once. *)
PlacedOnce == \A s \in Steers : placed[s] <= 1
(* No turn runs from an input with no content. *)
NoBlankTurn == ~blankTurn
(* Every id taken and not handed back stays known as taken. *)
RemembersTaken == \A i \in took : Taken(i)
(* Every sent id no turn holds waits as pending: a withdrawn steer is not lost. *)
NothingLost == \A i \in sent : i \notin took => i \in Pending
================================================================================
