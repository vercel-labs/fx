---- MODULE CompactionHold_TTrace_1797783160 ----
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
        rebuilt = (FALSE)
        /\
        ghostBefore = (0)
        /\
        before = (0)
        /\
        forcedHeld = (FALSE)
        /\
        loop = (FALSE)
        /\
        pending = ("none")
        /\
        noProgress = (3)
        /\
        stuck = (2)
        /\
        holdUntil = (7)
        /\
        turn = ("stopped")
        /\
        mark = (7)
        /\
        req = (7)
    )
----

_init ==
    /\ pending = _TETrace[1].pending
    /\ mark = _TETrace[1].mark
    /\ loop = _TETrace[1].loop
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
    \*         IN J!JsonSerialize("CompactionHold_TTrace_1797783160.json", _TETrace)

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
\*trace == IODeserialize("CompactionHold_TTrace_1797783160.bin", TRUE)
\*
\*=============================================================================
\*

---- MODULE CompactionHold_TETrace ----
EXTENDS TLC, CompactionHold

trace == 
    <<
    ([rebuilt |-> FALSE,ghostBefore |-> 0,before |-> 0,forcedHeld |-> FALSE,loop |-> FALSE,pending |-> "none",noProgress |-> 0,stuck |-> 0,holdUntil |-> 0,turn |-> "running",mark |-> 0,req |-> 1]),
    ([rebuilt |-> FALSE,ghostBefore |-> 0,before |-> 0,forcedHeld |-> FALSE,loop |-> FALSE,pending |-> "none",noProgress |-> 0,stuck |-> 0,holdUntil |-> 0,turn |-> "running",mark |-> 0,req |-> 2]),
    ([rebuilt |-> FALSE,ghostBefore |-> 0,before |-> 0,forcedHeld |-> FALSE,loop |-> FALSE,pending |-> "none",noProgress |-> 0,stuck |-> 0,holdUntil |-> 0,turn |-> "running",mark |-> 0,req |-> 3]),
    ([rebuilt |-> FALSE,ghostBefore |-> 0,before |-> 0,forcedHeld |-> FALSE,loop |-> FALSE,pending |-> "none",noProgress |-> 0,stuck |-> 0,holdUntil |-> 0,turn |-> "running",mark |-> 0,req |-> 4]),
    ([rebuilt |-> FALSE,ghostBefore |-> 0,before |-> 0,forcedHeld |-> FALSE,loop |-> FALSE,pending |-> "none",noProgress |-> 0,stuck |-> 0,holdUntil |-> 0,turn |-> "running",mark |-> 0,req |-> 5]),
    ([rebuilt |-> TRUE,ghostBefore |-> 5,before |-> 5,forcedHeld |-> FALSE,loop |-> FALSE,pending |-> "none",noProgress |-> 0,stuck |-> 0,holdUntil |-> 0,turn |-> "running",mark |-> 0,req |-> 5]),
    ([rebuilt |-> FALSE,ghostBefore |-> 0,before |-> 0,forcedHeld |-> FALSE,loop |-> FALSE,pending |-> "none",noProgress |-> 1,stuck |-> 1,holdUntil |-> 7,turn |-> "running",mark |-> 7,req |-> 6]),
    ([rebuilt |-> FALSE,ghostBefore |-> 0,before |-> 0,forcedHeld |-> FALSE,loop |-> FALSE,pending |-> "none",noProgress |-> 1,stuck |-> 1,holdUntil |-> 7,turn |-> "running",mark |-> 7,req |-> 7]),
    ([rebuilt |-> TRUE,ghostBefore |-> 7,before |-> 7,forcedHeld |-> FALSE,loop |-> FALSE,pending |-> "none",noProgress |-> 1,stuck |-> 1,holdUntil |-> 7,turn |-> "running",mark |-> 7,req |-> 3]),
    ([rebuilt |-> FALSE,ghostBefore |-> 0,before |-> 0,forcedHeld |-> FALSE,loop |-> FALSE,pending |-> "none",noProgress |-> 2,stuck |-> 1,holdUntil |-> 5,turn |-> "running",mark |-> 0,req |-> 4]),
    ([rebuilt |-> FALSE,ghostBefore |-> 0,before |-> 0,forcedHeld |-> FALSE,loop |-> FALSE,pending |-> "none",noProgress |-> 2,stuck |-> 1,holdUntil |-> 5,turn |-> "running",mark |-> 0,req |-> 5]),
    ([rebuilt |-> TRUE,ghostBefore |-> 5,before |-> 5,forcedHeld |-> FALSE,loop |-> FALSE,pending |-> "none",noProgress |-> 2,stuck |-> 1,holdUntil |-> 5,turn |-> "running",mark |-> 0,req |-> 5]),
    ([rebuilt |-> FALSE,ghostBefore |-> 0,before |-> 0,forcedHeld |-> FALSE,loop |-> FALSE,pending |-> "none",noProgress |-> 3,stuck |-> 2,holdUntil |-> 7,turn |-> "running",mark |-> 7,req |-> 6]),
    ([rebuilt |-> FALSE,ghostBefore |-> 0,before |-> 0,forcedHeld |-> FALSE,loop |-> FALSE,pending |-> "none",noProgress |-> 3,stuck |-> 2,holdUntil |-> 7,turn |-> "running",mark |-> 7,req |-> 7]),
    ([rebuilt |-> FALSE,ghostBefore |-> 0,before |-> 0,forcedHeld |-> FALSE,loop |-> FALSE,pending |-> "none",noProgress |-> 3,stuck |-> 2,holdUntil |-> 7,turn |-> "stopped",mark |-> 7,req |-> 7])
    >>
----


=============================================================================

---- CONFIG CompactionHold_TTrace_1797783160 ----
CONSTANTS
    Usable = 12
    CompactAt = 5
    Regrowth = 2
    MaxNoProgress = 3
    MaxRequest = 16
    Mode = "counts_every"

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
\* Generated on Sun Dec 20 16:12:41 UTC 2026