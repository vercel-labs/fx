---- MODULE CompactionHold_TTrace_1797784916 ----
EXTENDS Sequences, TLCExt, Toolbox, Naturals, TLC, CompactionHold

_expression ==
    LET CompactionHold_TEExpression == INSTANCE CompactionHold_TEExpression
    IN CompactionHold_TEExpression!expression
----

_trace ==
    LET CompactionHold_TETrace == INSTANCE CompactionHold_TETrace
    IN CompactionHold_TETrace!trace
----

_inv ==
    ~(
        TLCGet("level") = Len(_TETrace)
        /\
        before = (0)
        /\
        pending = ("none")
        /\
        noProgress = (4)
        /\
        holdUntil = (14)
        /\
        turn = ("running")
        /\
        lastSent = (12)
        /\
        rebuilt = (FALSE)
        /\
        ghostBefore = (0)
        /\
        forcedHeld = (FALSE)
        /\
        loop = (FALSE)
        /\
        stuck = (4)
        /\
        mark = (14)
        /\
        req = (12)
    )
----

_init ==
    /\ pending = _TETrace[1].pending
    /\ mark = _TETrace[1].mark
    /\ loop = _TETrace[1].loop
    /\ lastSent = _TETrace[1].lastSent
    /\ noProgress = _TETrace[1].noProgress
    /\ rebuilt = _TETrace[1].rebuilt
    /\ holdUntil = _TETrace[1].holdUntil
    /\ req = _TETrace[1].req
    /\ before = _TETrace[1].before
    /\ turn = _TETrace[1].turn
    /\ stuck = _TETrace[1].stuck
    /\ ghostBefore = _TETrace[1].ghostBefore
    /\ forcedHeld = _TETrace[1].forcedHeld
----

_next ==
    /\ \E i,j \in DOMAIN _TETrace:
        /\ \/ /\ j = i + 1
              /\ i = TLCGet("level")
        /\ pending  = _TETrace[i].pending
        /\ pending' = _TETrace[j].pending
        /\ mark  = _TETrace[i].mark
        /\ mark' = _TETrace[j].mark
        /\ loop  = _TETrace[i].loop
        /\ loop' = _TETrace[j].loop
        /\ lastSent  = _TETrace[i].lastSent
        /\ lastSent' = _TETrace[j].lastSent
        /\ noProgress  = _TETrace[i].noProgress
        /\ noProgress' = _TETrace[j].noProgress
        /\ rebuilt  = _TETrace[i].rebuilt
        /\ rebuilt' = _TETrace[j].rebuilt
        /\ holdUntil  = _TETrace[i].holdUntil
        /\ holdUntil' = _TETrace[j].holdUntil
        /\ req  = _TETrace[i].req
        /\ req' = _TETrace[j].req
        /\ before  = _TETrace[i].before
        /\ before' = _TETrace[j].before
        /\ turn  = _TETrace[i].turn
        /\ turn' = _TETrace[j].turn
        /\ stuck  = _TETrace[i].stuck
        /\ stuck' = _TETrace[j].stuck
        /\ ghostBefore  = _TETrace[i].ghostBefore
        /\ ghostBefore' = _TETrace[j].ghostBefore
        /\ forcedHeld  = _TETrace[i].forcedHeld
        /\ forcedHeld' = _TETrace[j].forcedHeld

\* Uncomment the ASSUME below to write the states of the error trace
\* to the given file in Json format. Note that you can pass any tuple
\* to `JsonSerialize`. For example, a sub-sequence of _TETrace.
    \* ASSUME
    \*     LET J == INSTANCE Json
    \*         IN J!JsonSerialize("CompactionHold_TTrace_1797784916.json", _TETrace)

=============================================================================

 Note that you can extract this module `CompactionHold_TEExpression`
  to a dedicated file to reuse `expression` (the module in the 
  dedicated `CompactionHold_TEExpression.tla` file takes precedence 
  over the module `CompactionHold_TEExpression` below).

---- MODULE CompactionHold_TEExpression ----
EXTENDS Sequences, TLCExt, Toolbox, Naturals, TLC, CompactionHold

expression == 
    [
        \* To hide variables of the `CompactionHold` spec from the error trace,
        \* remove the variables below.  The trace will be written in the order
        \* of the fields of this record.
        pending |-> pending
        ,mark |-> mark
        ,loop |-> loop
        ,lastSent |-> lastSent
        ,noProgress |-> noProgress
        ,rebuilt |-> rebuilt
        ,holdUntil |-> holdUntil
        ,req |-> req
        ,before |-> before
        ,turn |-> turn
        ,stuck |-> stuck
        ,ghostBefore |-> ghostBefore
        ,forcedHeld |-> forcedHeld
        
        \* Put additional constant-, state-, and action-level expressions here:
        \* ,_stateNumber |-> _TEPosition
        \* ,_pendingUnchanged |-> pending = pending'
        
        \* Format the `pending` variable as Json value.
        \* ,_pendingJson |->
        \*     LET J == INSTANCE Json
        \*     IN J!ToJson(pending)
        
        \* Lastly, you may build expressions over arbitrary sets of states by
        \* leveraging the _TETrace operator.  For example, this is how to
        \* count the number of times a spec variable changed up to the current
        \* state in the trace.
        \* ,_pendingModCount |->
        \*     LET F[s \in DOMAIN _TETrace] ==
        \*         IF s = 1 THEN 0
        \*         ELSE IF _TETrace[s].pending # _TETrace[s-1].pending
        \*             THEN 1 + F[s-1] ELSE F[s-1]
        \*     IN F[_TEPosition - 1]
    ]

=============================================================================



Parsing and semantic processing can take forever if the trace below is long.
 In this case, it is advised to uncomment the module below to deserialize the
 trace from a generated binary file.

\*
\*---- MODULE CompactionHold_TETrace ----
\*EXTENDS IOUtils, TLC, CompactionHold
\*
\*trace == IODeserialize("CompactionHold_TTrace_1797784916.bin", TRUE)
\*
\*=============================================================================
\*

---- MODULE CompactionHold_TETrace ----
EXTENDS TLC, CompactionHold

trace == 
    <<
    ([before |-> 0,pending |-> "none",noProgress |-> 0,holdUntil |-> 0,turn |-> "running",lastSent |-> 0,rebuilt |-> FALSE,ghostBefore |-> 0,forcedHeld |-> FALSE,loop |-> FALSE,stuck |-> 0,mark |-> 0,req |-> 1]),
    ([before |-> 0,pending |-> "none",noProgress |-> 0,holdUntil |-> 0,turn |-> "running",lastSent |-> 1,rebuilt |-> FALSE,ghostBefore |-> 0,forcedHeld |-> FALSE,loop |-> FALSE,stuck |-> 0,mark |-> 0,req |-> 2]),
    ([before |-> 0,pending |-> "none",noProgress |-> 0,holdUntil |-> 0,turn |-> "running",lastSent |-> 2,rebuilt |-> FALSE,ghostBefore |-> 0,forcedHeld |-> FALSE,loop |-> FALSE,stuck |-> 0,mark |-> 0,req |-> 3]),
    ([before |-> 0,pending |-> "none",noProgress |-> 0,holdUntil |-> 0,turn |-> "running",lastSent |-> 3,rebuilt |-> FALSE,ghostBefore |-> 0,forcedHeld |-> FALSE,loop |-> FALSE,stuck |-> 0,mark |-> 0,req |-> 4]),
    ([before |-> 0,pending |-> "none",noProgress |-> 0,holdUntil |-> 0,turn |-> "running",lastSent |-> 4,rebuilt |-> FALSE,ghostBefore |-> 0,forcedHeld |-> FALSE,loop |-> FALSE,stuck |-> 0,mark |-> 0,req |-> 5]),
    ([before |-> 4,pending |-> "none",noProgress |-> 0,holdUntil |-> 0,turn |-> "running",lastSent |-> 4,rebuilt |-> TRUE,ghostBefore |-> 4,forcedHeld |-> FALSE,loop |-> FALSE,stuck |-> 0,mark |-> 0,req |-> 6]),
    ([before |-> 0,pending |-> "none",noProgress |-> 1,holdUntil |-> 8,turn |-> "running",lastSent |-> 6,rebuilt |-> FALSE,ghostBefore |-> 0,forcedHeld |-> FALSE,loop |-> FALSE,stuck |-> 1,mark |-> 8,req |-> 7]),
    ([before |-> 0,pending |-> "none",noProgress |-> 1,holdUntil |-> 8,turn |-> "running",lastSent |-> 7,rebuilt |-> FALSE,ghostBefore |-> 0,forcedHeld |-> FALSE,loop |-> FALSE,stuck |-> 1,mark |-> 8,req |-> 8]),
    ([before |-> 7,pending |-> "none",noProgress |-> 1,holdUntil |-> 8,turn |-> "running",lastSent |-> 7,rebuilt |-> TRUE,ghostBefore |-> 7,forcedHeld |-> FALSE,loop |-> FALSE,stuck |-> 1,mark |-> 8,req |-> 9]),
    ([before |-> 0,pending |-> "none",noProgress |-> 2,holdUntil |-> 11,turn |-> "running",lastSent |-> 9,rebuilt |-> FALSE,ghostBefore |-> 0,forcedHeld |-> FALSE,loop |-> FALSE,stuck |-> 2,mark |-> 11,req |-> 10]),
    ([before |-> 0,pending |-> "none",noProgress |-> 2,holdUntil |-> 11,turn |-> "running",lastSent |-> 10,rebuilt |-> FALSE,ghostBefore |-> 0,forcedHeld |-> FALSE,loop |-> FALSE,stuck |-> 2,mark |-> 11,req |-> 11]),
    ([before |-> 10,pending |-> "none",noProgress |-> 2,holdUntil |-> 11,turn |-> "running",lastSent |-> 10,rebuilt |-> TRUE,ghostBefore |-> 10,forcedHeld |-> FALSE,loop |-> FALSE,stuck |-> 2,mark |-> 11,req |-> 12]),
    ([before |-> 0,pending |-> "none",noProgress |-> 3,holdUntil |-> 14,turn |-> "running",lastSent |-> 12,rebuilt |-> FALSE,ghostBefore |-> 0,forcedHeld |-> FALSE,loop |-> FALSE,stuck |-> 3,mark |-> 14,req |-> 13]),
    ([before |-> 12,pending |-> "none",noProgress |-> 3,holdUntil |-> 14,turn |-> "running",lastSent |-> 12,rebuilt |-> TRUE,ghostBefore |-> 12,forcedHeld |-> FALSE,loop |-> FALSE,stuck |-> 3,mark |-> 14,req |-> 12]),
    ([before |-> 0,pending |-> "none",noProgress |-> 4,holdUntil |-> 14,turn |-> "running",lastSent |-> 12,rebuilt |-> FALSE,ghostBefore |-> 0,forcedHeld |-> FALSE,loop |-> FALSE,stuck |-> 4,mark |-> 14,req |-> 12])
    >>
----


=============================================================================

---- CONFIG CompactionHold_TTrace_1797784916 ----
CONSTANTS
    Usable = 12
    CompactAt = 5
    Regrowth = 2
    MaxNoProgress = 3
    MaxRequest = 16
    Mode = "no_cap"

INVARIANT
    _inv

CHECK_DEADLOCK
    \* CHECK_DEADLOCK off because of PROPERTY or INVARIANT above.
    FALSE

INIT
    _init

NEXT
    _next

CONSTANT
    _TETrace <- _trace

ALIAS
    _expression
=============================================================================
\* Generated on Sun Dec 20 16:41:57 UTC 2026