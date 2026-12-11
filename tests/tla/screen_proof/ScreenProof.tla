------------------------------ MODULE ScreenProof ------------------------------
\* What fx may believe about the terminal's screen when it plans a frame, and
\* what a busy terminal that takes any prefix of a frame does with that belief.
\*
\* The screen has S rows: the transcript area on top and the footer under it
\* (`foot` rows). The flow is the transcript's rows, each with a version that
\* a rewrite raises (a replaced notice, a retint). Scrollback gets the
\* screen's top row each time the screen scrolls. `ledger` is how many flow
\* rows fx counts in scrollback.
\*
\* A frame repairs the area's leading rows that it does not trust, scrolls the
\* rows that no longer fit, then paints the view and the footer. A cut keeps
\* any prefix of those steps. The variant says what fx trusts:
\*   "design_derive"   design A: the run of leading area rows whose cells
\*                     equal the flow rows after the ledger, computed from
\*                     the shadow (the screen here) at each frame.
\*   "design_kept"     design B: the same run, computed after each frame and
\*                     kept until the next one; a rewrite clears it.
\*   "current"         today's class: fx keeps the run its plan meant, also
\*                     after a cut (the planned endpoint, the view top), and
\*                     clears the rows below the area of the last frame the
\*                     terminal took whole (`committed_frame_layout`).
\*   "current_layout"  design A's run, but the clears read that kept layout
\*                     (FXC-3545).
\*   "mutant_derive_by_identity"  design A that compares rows by identity
\*                     alone, not by their cells (#5141 review, B2).
\*   "mutant_kept_stale"  design B with no clear on a rewrite.
\*   "mutant_trust_stale_shadow"  design A that reads the shadow also
\*                     where it is known not to follow the terminal.
\*
\* With ShadowFaults, the screen can change in a way the shadow does not
\* follow (an external clear, a frame whose feed to the shadow failed), and
\* fx knows only that the shadow is stale (`stale`: the frame's repaint for
\* an `external_clear` or a `shadow_feed_failure`). Design A trusts no row
\* while the shadow is stale; the next frame the terminal takes whole brings
\* the shadow back, since a frame writes every row.
\* Requirements: ScrollbackOrdered (scrollback holds the flow's rows from the
\* first, once, in order, each in its current version) and LiveShown (after a
\* frame the terminal took whole, the area shows the rows after the ledger).

EXTENDS Naturals, Sequences

CONSTANTS N, S, MaxVer, Variant, ShadowFaults

ASSUME N \in 1..8 /\ S \in 3..6 /\ MaxVer \in 1..3 /\ ShadowFaults \in BOOLEAN

VARIABLES screen, sb, ver, ledger, foot, keptRun, keptBottom, framed, shadow, stale

vars == <<screen, sb, ver, ledger, foot, keptRun, keptBottom, framed, shadow, stale>>

Blank == <<"blank">>
Foot == <<"footer">>
Row(i, v) == <<"row", i, v>>
Min(a, b) == IF a < b THEN a ELSE b
Max(a, b) == IF a > b THEN a ELSE b

Area(f) == S - f
FlowRow(i) == Row(i, ver[i])
\* What area row r shows when the area continues the ledger `l`.
Want(l, r) == IF l + r <= Len(ver) THEN FlowRow(l + r) ELSE Blank

Same(x, y, byId) ==
    IF byId THEN x[1] = "row" /\ y[1] = "row" /\ x[2] = y[2] ELSE x = y

\* The leading area rows of `scr` that hold the flow rows after ledger `l`.
RECURSIVE RunFrom(_, _, _, _, _)
RunFrom(scr, l, a, r, byId) ==
    IF r > a \/ l + r > Len(ver) THEN r - 1
    ELSE IF Same(scr[r], FlowRow(l + r), byId) THEN RunFrom(scr, l, a, r + 1, byId)
    ELSE r - 1
Run(scr, l, a, byId) == RunFrom(scr, l, a, 1, byId)

Put(r, v) == [k |-> "put", r |-> r, v |-> v]
ScrollOp == [k |-> "scroll", r |-> 0, v |-> Blank]
Puts(from, to, f(_)) ==
    [j \in 1..Max(0, to - from + 1) |-> Put(from + j - 1, f(from + j - 1))]
Scrolls(n) == [j \in 1..n |-> ScrollOp]

\* Applies the first n ops: the screen, scrollback, and rows scrolled.
RECURSIVE Apply(_, _, _, _, _)
Apply(scr, back, ops, n, scrolled) ==
    IF n = 0 THEN <<scr, back, scrolled>>
    ELSE LET op == Head(ops) IN
        IF op.k = "put"
            THEN Apply([scr EXCEPT ![op.r] = op.v], back, Tail(ops), n - 1, scrolled)
            ELSE Apply(Append(Tail(scr), Blank), Append(back, Head(scr)), Tail(ops), n - 1, scrolled + 1)

\* What fx trusts is read from its shadow, never from the screen itself.
Trust ==
    CASE Variant \in {"design_derive", "current_layout"} -> IF stale THEN 0 ELSE Run(shadow, ledger, Area(foot), FALSE)
      [] Variant = "mutant_trust_stale_shadow" -> Run(shadow, ledger, Area(foot), FALSE)
      [] Variant = "mutant_derive_by_identity" -> Run(shadow, ledger, Area(foot), TRUE)
      [] OTHER -> keptRun

\* Rows the kept layout did not count as the area: the clears before a
\* scroll erase them.
Clears ==
    IF Variant \in {"current", "current_layout"}
        THEN Puts(keptBottom + 1, Area(foot), LAMBDA r: Blank)
        ELSE <<>>

FrameOps ==
    LET a == Area(foot)
        k == Min(Max(0, Len(ver) - ledger - a), a)
        l2 == ledger + k
    IN Clears
       \o Puts(Trust + 1, k, LAMBDA r: FlowRow(ledger + r))
       \o Scrolls(k)
       \o Puts(1, a, LAMBDA r: Want(l2, r))
       \o Puts(a + 1, S, LAMBDA r: Foot)

\* The shadow takes the same bytes as the terminal. A stale shadow follows
\* them from its own wrong rows until a frame lands whole.
Frame ==
    /\ ~framed
    /\ LET ops == FrameOps
           a == Area(foot)
       IN \E n \in 0..Len(ops):
            LET res == Apply(screen, sb, ops, n, 0)
                fed == Apply(shadow, sb, ops, n, 0)
                l2 == ledger + res[3]
            IN /\ screen' = res[1]
               /\ sb' = res[2]
               /\ ledger' = l2
               /\ framed' = (n = Len(ops))
               /\ stale' = (stale /\ n < Len(ops))
               /\ shadow' = IF stale /\ n < Len(ops) THEN fed[1] ELSE res[1]
               /\ keptRun' = CASE Variant \in {"design_kept", "mutant_kept_stale"} -> Run(res[1], l2, a, FALSE)
                               [] Variant = "current" -> Min(a, Max(0, Len(ver) - (ledger + Min(Max(0, Len(ver) - ledger - a), a))))
                               [] OTHER -> 0
               /\ keptBottom' = IF n = Len(ops) THEN a ELSE keptBottom
    /\ UNCHANGED <<ver, foot>>

\* The terminal's screen changes in a way the shadow does not follow: an
\* external clear, or the bytes of a frame whose feed to the shadow failed.
\* fx knows only that the shadow is stale, and owes a repaint.
ShadowDiverges ==
    /\ ShadowFaults
    /\ \E r \in 1..S: screen' = [screen EXCEPT ![r] = Blank]
    /\ stale' = TRUE
    /\ framed' = FALSE
    /\ UNCHANGED <<sb, ver, ledger, foot, keptRun, keptBottom, shadow>>

\* A row not yet in scrollback gets new bytes: a replaced notice, a retint.
Rewrite ==
    /\ \E i \in (ledger + 1)..Len(ver):
        /\ ver[i] < MaxVer
        /\ ver' = [ver EXCEPT ![i] = @ + 1]
    /\ keptRun' = IF Variant = "design_kept" THEN 0 ELSE keptRun
    /\ framed' = FALSE
    /\ UNCHANGED <<screen, sb, ledger, foot, keptBottom, shadow, stale>>

LiveAppend ==
    /\ Len(ver) < N
    /\ ver' = Append(ver, 1)
    /\ framed' = FALSE
    /\ UNCHANGED <<screen, sb, ledger, foot, keptRun, keptBottom, shadow, stale>>

\* The composer grows or shrinks by a row.
FooterChange ==
    /\ foot' = 3 - foot
    /\ framed' = FALSE
    /\ UNCHANGED <<screen, sb, ver, ledger, keptRun, keptBottom, shadow, stale>>

Init ==
    /\ foot = 1
    /\ screen = [r \in 1..S |-> IF r <= Area(1) THEN Blank ELSE Foot]
    /\ sb = <<>>
    /\ ver = <<>>
    /\ ledger = 0
    /\ keptRun = 0
    /\ keptBottom = Area(1)
    /\ framed = TRUE
    /\ shadow = screen
    /\ stale = FALSE

Next == Frame \/ ShadowDiverges \/ Rewrite \/ LiveAppend \/ FooterChange
Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ Len(screen) = S
    /\ ledger \in 0..N
    /\ foot \in {1, 2}
    /\ keptRun \in 0..S
    /\ keptBottom \in 0..S
    /\ framed \in BOOLEAN
    /\ Len(shadow) = S
    /\ stale \in BOOLEAN

\* The shadow is the screen, except while fx knows it is stale.
ShadowFollows == ~stale => shadow = screen

ScrollbackOrdered ==
    /\ Len(sb) <= Len(ver)
    /\ \A i \in 1..Len(sb): sb[i] = FlowRow(i)

LedgerExact == ledger = Len(sb)

LiveShown == framed =>
    /\ \A r \in 1..Area(foot): screen[r] = Want(ledger, r)
    /\ \A r \in (Area(foot) + 1)..S: screen[r] = Foot
=============================================================================
