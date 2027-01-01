---------------------------- MODULE GatewayCharge ----------------------------
(***************************************************************************)
(* What fx counts for each AI Gateway request it sends: the Gateway's      *)
(* confirmed debit, read from the stream's finish frame, and nothing else. *)
(*                                                                         *)
(* Code: src/gateway/gateway_charge.zig (the decoder's rule),              *)
(* consumeSseStreamTraced in src/gateway/client.zig (the stream decoder    *)
(* that native and host transports share), `Receipt` in                    *)
(* src/core/session_usage/session_usage.zig (what a stop keeps), and the   *)
(* usage record in src/core/agent/runtime/orchestrator.zig.                *)
(*                                                                         *)
(* A request's finish frame names, in `providerMetadata.gateway`, what     *)
(* the Gateway charged: `gatewayCost` is the debit from the Gateway        *)
(* balance in USD, surcharges included. `cost` (inference without          *)
(* surcharges), `marketCost` (list price), and a BYOK request's upstream   *)
(* inference cost are other numbers. Amounts here are thousandths of a     *)
(* dollar: a $0.011 base and a $0.001 surcharge debit $0.012.              *)
(*                                                                         *)
(* Each request is sent once. Its receipt is chosen when it is sent: a     *)
(* valid generation id or none, metadata that conflicts (a second          *)
(* generation id, so the frame may be another request's) or not, a         *)
(* `gatewayCost` that is absent, malformed, zero, or an amount, and BYOK   *)
(* or not. The stream reaches its finish, or a stop ends it first; a       *)
(* second finish frame can follow the first; fx records the request; a     *)
(* stop can come after the finish and before the record; and the same      *)
(* receipt can be recorded again, as a replayed request that the Gateway   *)
(* answers with the same generation.                                       *)
(*                                                                         *)
(* The session's record of each request is SessionUsage.tla's: a request   *)
(* with a generation id is replaced when it comes again, and one without   *)
(* is a new entry each time. A request whose metadata conflicts is         *)
(* recorded without an id: its first frame can name an earlier request's   *)
(* generation id.                                                          *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Requests,       \* the requests one session sends
    Debits,         \* the gatewayCost cases a receipt can carry
    Conflicts,      \* whether a receipt's metadata can conflict
    Design,         \* "a": gatewayCost only; "b": cost + surchargeCost when gatewayCost is absent
    Bug             \* "none", or one planted defect (see Decode and the actions)

Base == 11          \* `cost`: inference, $0.011
Surcharge == 1      \* `surchargeCost`: $0.001
Upstream == 11      \* a BYOK request's upstream inference cost
Forged == 99        \* the gatewayCost a conflicting frame carries

\* What the Gateway really debited. A BYOK request is billed upstream; the
\* Gateway debits only its own surcharge.
TrueDebit(rc) ==
    IF rc.debit = "zero" THEN 0
    ELSE IF rc.byok THEN Surcharge ELSE Base + Surcharge

\* The finish frame's gatewayCost: the true debit, unless the metadata
\* conflicts and the frame may be another request's.
FrameDebit(rc) == IF rc.conflict THEN Forged ELSE TrueDebit(rc)

\* The `cost` field of the same frame: BYOK's is the upstream inference.
FrameCost(rc) == IF rc.debit = "zero" THEN 0 ELSE IF rc.byok THEN Upstream ELSE Base

Price(kind, amount) == [kind |-> kind, amount |-> amount]
NoPrice == Price("none", 0)

Receipts == [id: {"none", "valid"}, conflict: Conflicts, debit: Debits, byok: BOOLEAN]

\* A conflict is a second generation id, so a receipt that conflicts has one.
ValidReceipt(rc) == rc.conflict => rc.id = "valid"

(***************************************************************************)
(* The decoder's rule (`gateway_charge.price`): what the finish frame says *)
(* this request cost.                                                      *)
(***************************************************************************)
Decode(rc) ==
    LET pending == IF rc.id = "valid" /\ Bug # "drop-id" THEN Price("pending", 0) ELSE Price("unavailable", 0)
    IN
    IF Bug = "current" THEN Price("unavailable", 0)
    ELSE IF rc.conflict /\ Bug # "trust-conflict" THEN Price("unavailable", 0)
    ELSE IF rc.debit = "malformed" THEN
        (IF Bug = "malformed-zero" THEN Price("reported", 0) ELSE pending)
    ELSE IF rc.debit = "zero" /\ Bug = "zero-missing" THEN pending
    ELSE IF rc.debit \in {"zero", "amount"} THEN
        CASE Bug = "base-cost" -> Price("reported", FrameCost(rc))
          [] Bug = "add-surcharge" -> Price("reported", FrameDebit(rc) + Surcharge)
          [] Bug = "byok-upstream" /\ rc.byok -> Price("reported", Upstream)
          [] OTHER -> Price("reported", FrameDebit(rc))
    ELSE IF Design = "b" THEN Price("reported", FrameCost(rc) + Surcharge)
    ELSE pending

VARIABLES
    phase,      \* idle, streaming, finished, done, stopped
    receipt,    \* each request's receipt, once sent
    decoded,    \* what the decoder read from the finish frame
    reply,      \* the reply reached the person
    finishes,   \* finish frames the stream carried
    entries,    \* the session's entries for each request
    price,      \* the price the session holds for each request
    replays     \* times the same receipt was recorded again

vars == <<phase, receipt, decoded, reply, finishes, entries, price, replays>>

Init ==
    /\ phase = [r \in Requests |-> "idle"]
    /\ receipt = [r \in Requests |-> [id |-> "none", conflict |-> FALSE, debit |-> "absent", byok |-> FALSE]]
    /\ decoded = [r \in Requests |-> NoPrice]
    /\ reply = [r \in Requests |-> FALSE]
    /\ finishes = [r \in Requests |-> 0]
    /\ entries = [r \in Requests |-> 0]
    /\ price = [r \in Requests |-> NoPrice]
    /\ replays = [r \in Requests |-> 0]

\* The request's own generation id, which fx records it under. Frames that
\* conflict may be another request's, so fx trusts no id they name
\* (`ModelCompletion.trustedGenerationId` in src/core/shared/types.zig).
TrustedId(r) == receipt[r].id = "valid" /\ ~receipt[r].conflict

\* An earlier request whose generation id a conflicting request's first
\* frame can name.
Named(r, o) == o # r /\ entries[o] > 0 /\ TrustedId(o)

\* `Ledger.record`: a request with a trusted id already counted is replaced;
\* anything else is a new entry. Bug "conflict-id" records a conflicting
\* request under the id its first frame named, an earlier request's, so it
\* replaces that request's entry.
Record(r) ==
    IF Bug = "conflict-id" /\ receipt[r].conflict /\ \E o \in Requests : Named(r, o)
    THEN LET o == CHOOSE x \in Requests : Named(r, x)
         IN /\ price' = [price EXCEPT ![o] = decoded[r]]
            /\ UNCHANGED entries
    ELSE /\ entries' = [entries EXCEPT ![r] =
                IF TrustedId(r) /\ @ > 0 /\ Bug # "no-dedupe" THEN @ ELSE @ + 1]
         /\ price' = [price EXCEPT ![r] = decoded[r]]

Send(r) ==
    /\ phase[r] = "idle"
    /\ \E rc \in Receipts :
        /\ ValidReceipt(rc)
        /\ receipt' = [receipt EXCEPT ![r] = rc]
    /\ phase' = [phase EXCEPT ![r] = "streaming"]
    /\ UNCHANGED <<decoded, reply, finishes, entries, price, replays>>

\* The finish frame arrives and the decoder reads it. Bad metadata never
\* fails the stream, so the reply still reaches the person.
Finish(r) ==
    /\ phase[r] = "streaming"
    /\ phase' = [phase EXCEPT ![r] = "finished"]
    /\ decoded' = [decoded EXCEPT ![r] = Decode(receipt[r])]
    /\ reply' = [reply EXCEPT ![r] =
            ~(Bug = "reject-reply" /\ (receipt[r].debit = "malformed" \/ receipt[r].conflict))]
    /\ finishes' = [finishes EXCEPT ![r] = 1]
    /\ UNCHANGED <<receipt, entries, price, replays>>

\* A second finish frame follows the first. The decoder ends the stream at
\* the first, so the second changes nothing.
SecondFinish(r) ==
    /\ phase[r] = "finished"
    /\ finishes[r] = 1
    /\ finishes' = [finishes EXCEPT ![r] = 2]
    /\ decoded' = [decoded EXCEPT ![r] =
            IF Bug = "sum-finishes" /\ @.kind = "reported" THEN Price("reported", @.amount + @.amount) ELSE @]
    /\ UNCHANGED <<phase, receipt, reply, entries, price, replays>>

RecordReply(r) ==
    /\ phase[r] = "finished"
    /\ phase' = [phase EXCEPT ![r] = "done"]
    /\ Record(r)
    /\ UNCHANGED <<receipt, decoded, reply, finishes, replays>>

\* A stop ends the request. A confirmed price the stream read is kept and
\* recorded; today's native transport drops it with the completion. Before
\* the finish, or with no confirmed price, nothing is recorded: a later
\* generation lookup owns that case.
Stop(r) ==
    /\ phase[r] \in {"streaming", "finished"}
    /\ phase' = [phase EXCEPT ![r] = "stopped"]
    /\ IF phase[r] = "finished" /\ decoded[r].kind = "reported" /\ Bug \notin {"drop-on-stop", "current"}
         THEN Record(r)
         ELSE UNCHANGED <<entries, price>>
    /\ UNCHANGED <<receipt, decoded, reply, finishes, replays>>

\* The same generation's receipt is recorded again. Only a trusted id can
\* tell fx that it is the same generation.
Replay(r) ==
    /\ phase[r] = "done"
    /\ TrustedId(r)
    /\ replays[r] = 0
    /\ replays' = [replays EXCEPT ![r] = 1]
    /\ Record(r)
    /\ UNCHANGED <<phase, receipt, decoded, reply, finishes>>

Next ==
    \E r \in Requests :
        \/ Send(r) \/ Finish(r) \/ SecondFinish(r) \/ RecordReply(r) \/ Stop(r) \/ Replay(r)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
Recorded == {r \in Requests : entries[r] > 0}

Reported(r) == IF price[r].kind = "reported" THEN price[r].amount ELSE 0

RECURSIVE SessionUsd(_)
SessionUsd(S) ==
    IF S = {} THEN 0
    ELSE LET r == CHOOSE x \in S : TRUE IN entries[r] * Reported(r) + SessionUsd(S \ {r})

RECURSIVE DebitSum(_)
DebitSum(S) ==
    IF S = {} THEN 0
    ELSE LET r == CHOOSE x \in S : TRUE
         IN (IF price[r].kind = "reported" THEN TrueDebit(receipt[r]) ELSE 0) + DebitSum(S \ {r})

TypeOK ==
    /\ phase \in [Requests -> {"idle", "streaming", "finished", "done", "stopped"}]
    /\ \A r \in Requests : phase[r] # "idle" => receipt[r] \in Receipts
    /\ reply \in [Requests -> BOOLEAN]
    /\ finishes \in [Requests -> 0..2]
    /\ entries \in [Requests -> 0..2]
    /\ replays \in [Requests -> 0..1]

\* A reported price is what the Gateway debited: never the base cost, the
\* market or upstream cost, a surcharge added twice, a frame that may be
\* another request's, or two finish frames added together.
SoundPrice ==
    \A r \in Recorded : price[r].kind = "reported" => price[r].amount = TrueDebit(receipt[r])

\* A malformed gatewayCost never becomes a price, zero included.
MalformedNeverPriced ==
    \A r \in Recorded : receipt[r].debit = "malformed" => price[r].kind # "reported"

\* A valid gatewayCost in a request's own frames is its price, zero too.
ConfirmedUsed ==
    \A r \in Recorded :
        (receipt[r].debit \in {"zero", "amount"} /\ ~receipt[r].conflict) => price[r].kind = "reported"

\* With no confirmed debit, a valid generation id keeps the request pending
\* for a later confirmation.
PendingKeepsId ==
    \A r \in Recorded :
        (price[r].kind # "reported" /\ receipt[r].id = "valid" /\ ~receipt[r].conflict) => price[r].kind = "pending"

\* Each request counts once, however often its receipt comes.
CountedOnce == \A r \in Requests : entries[r] <= 1

\* The session's USD is the sum of the debits, each once.
SessionSum == SessionUsd(Recorded) = DebitSum(Recorded)

\* A stop after the finish keeps the confirmed price.
StopKeepsConfirmed ==
    \A r \in Requests :
        (phase[r] = "stopped" /\ finishes[r] > 0 /\ decoded[r].kind = "reported") => r \in Recorded

\* Invalid or conflicting metadata never costs the person the reply.
ReplyKept == \A r \in Requests : finishes[r] > 0 => reply[r]

=============================================================================
