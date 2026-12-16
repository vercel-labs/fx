---- MODULE MenuSelection ----
\* The selection on a server's screen in fx's `/mcp` menu: one of the
\* server's choices (Log in, Approve, Reject, Remove...), one of the tools the
\* typed filter keeps, or nothing.
\*
\* Code (vercel-labs/fx):
\*   - src/core/mcp_host/menu_selection.zig: Selection, opened, filtered,
\*     fit, up, down, selected (Design = "region").
\*   - src/core/mcp_host/menu.zig: open and press call opened, up, and down;
\*     filterChanged calls filtered; settle calls fit after every refresh,
\*     which is when the server's choices or its tools change.
\*   - src/ui/footer/mcp_host_menu_presentation.zig: draws `selected`, and
\*     Enter runs only a selected choice.
\*
\* The person types a tool filter to search the server's tools. While a
\* filter is typed, only Up or Down puts the selection on a choice: typing,
\* tools that load late, a reload that changes the tools, and a login or an
\* approval that changes the choices never do, so Enter never opens a removal
\* question that only the search led to (FXC-4452).
\*
\* Design picks the rule the model follows:
\*   "current"  fx before the fix: one index over the choices, then the
\*              tools. A filter that keeps no tool goes back to the first
\*              choice, and every refresh clamps the index into what the
\*              screen has.
\*   "index"    the same index, but a filter keeps it past the choices, where
\*              no kept tool means nothing is selected. A change in the
\*              number of choices still moves a selected tool onto a choice.
\*   "region"   the selection keeps whether it is on a choice or a tool, and
\*              its place there. This is the code.
\*
\* The filter is abstract: "none" (nothing typed), "some" (it keeps every
\* tool), or "zero" (it keeps none). Tools count only once loaded.
EXTENDS Naturals

CONSTANTS
    MaxChoices,  \* the most choices a server offers (Log in, Reject, Remove)
    MaxTools,    \* the most tools a server lists
    Design       \* "current", "index", or "region"

ASSUME Design \in {"current", "index", "region"}

Filters == {"none", "some", "zero"}
Regions == {"choice", "tool"}

VARIABLES
    choices,  \* how many choices the server offers now
    loaded,   \* whether its tools came in
    total,    \* how many tools it has, once loaded
    filter,   \* the tool filter typed in the composer
    sel,      \* the menu's selection: [region, i] ("region"), or [region |-> "index", i]
    byKey,    \* history: what the last Up or Down landed on, "none" after a filter change
    fresh     \* history: no key moved the selection since it opened or the filter changed

vars == <<choices, loaded, total, filter, sel, byKey, fresh>>

Min(a, b) == IF a < b THEN a ELSE b

Kept == IF ~loaded \/ filter = "zero" THEN 0 ELSE total
Filtering == filter # "none"

\* What the screen draws selected, and what Enter acts on.
None == [kind |-> "none", i |-> 0]
Item(kind, i) == [kind |-> kind, i |-> i]

Selected ==
    IF sel.region = "index" THEN
        IF sel.i < choices THEN Item("choice", sel.i)
        ELSE IF sel.i - choices < Kept THEN Item("tool", sel.i - choices)
        ELSE None
    ELSE IF sel.region = "choice" /\ sel.i < choices THEN Item("choice", sel.i)
    ELSE IF sel.region = "tool" /\ sel.i < Kept THEN Item("tool", sel.i)
    ELSE None

\* ---- the region design: menu_selection.zig ----

AtChoice(i) == [region |-> "choice", i |-> i]
AtTool(i) == [region |-> "tool", i |-> i]

\* Keeps a selection inside what the screen has (fit). With a filter typed,
\* a selection among the tools stays there, and selects nothing while no
\* tool is kept.
RegionFit(s, c, k, f) ==
    IF s.region = "choice" THEN
        IF c > 0 THEN AtChoice(Min(s.i, c - 1)) ELSE AtTool(0)
    ELSE IF k > 0 THEN AtTool(Min(s.i, k - 1))
    ELSE IF f THEN AtTool(0)
    ELSE IF c > 0 THEN AtChoice(c - 1)
    ELSE AtTool(0)

RegionOpened(c, k) == RegionFit(AtChoice(0), c, k, FALSE)
RegionFiltered(c, k, f) == IF f THEN AtTool(0) ELSE RegionFit(AtChoice(0), c, k, f)

RegionUp(s, c, k) ==
    IF s.region = "choice" THEN AtChoice(IF s.i > 0 THEN s.i - 1 ELSE 0)
    ELSE IF s.i > 0 THEN AtTool(s.i - 1)
    ELSE IF c > 0 THEN AtChoice(c - 1)
    ELSE s

RegionDown(s, c, k) ==
    IF s.region = "choice" THEN
        IF s.i + 1 < c THEN AtChoice(s.i + 1)
        ELSE IF k > 0 THEN AtTool(0)
        ELSE s
    ELSE IF s.i + 1 < k THEN AtTool(s.i + 1)
    ELSE s

\* ---- the index designs: one cursor over the choices, then the tools ----

At(i) == [region |-> "index", i |-> i]

IndexFit(s, c, k, f) ==
    IF Design = "index" /\ f /\ s.i >= c
    THEN At(c + Min(s.i - c, IF k > 0 THEN k - 1 ELSE 0))
    ELSE IF c + k > 0 THEN At(Min(s.i, c + k - 1)) ELSE At(0)

IndexFiltered(c, k, f) ==
    IF Design = "current"
    THEN IndexFit(At(IF f /\ k > 0 THEN c ELSE 0), c, k, f)
    ELSE IndexFit(At(IF f THEN c ELSE 0), c, k, f)

IndexUp(s) == At(IF s.i > 0 THEN s.i - 1 ELSE 0)
IndexDown(s, c, k) == IF s.i + 1 < c + k THEN At(s.i + 1) ELSE s

\* ---- the design the model follows ----

Fit(s, c, k, f) == IF Design = "region" THEN RegionFit(s, c, k, f) ELSE IndexFit(s, c, k, f)
Opened(c, k) == IF Design = "region" THEN RegionOpened(c, k) ELSE IndexFit(At(0), c, k, FALSE)
Filtered(c, k, f) == IF Design = "region" THEN RegionFiltered(c, k, f) ELSE IndexFiltered(c, k, f)
Up(s, c, k) == IF Design = "region" THEN RegionUp(s, c, k) ELSE IndexUp(s)
Down(s, c, k) == IF Design = "region" THEN RegionDown(s, c, k) ELSE IndexDown(s, c, k)

KeptWith(l, t, f) == IF ~l \/ f = "zero" THEN 0 ELSE t

\* The person opens a server: its tools load in the background.
Init ==
    /\ choices \in 0..MaxChoices
    /\ loaded = FALSE
    /\ total \in 0..MaxTools
    /\ filter = "none"
    /\ sel = Opened(choices, 0)
    /\ byKey = "none"
    /\ fresh = TRUE

\* Up or Down: the only steps that may put the selection on a choice while a
\* filter is typed. Moved is what both do besides moving it.
Moved ==
    /\ byKey' = IF sel'.region = "index"
                THEN IF sel'.i < choices THEN "choice" ELSE "tool"
                ELSE sel'.region
    /\ fresh' = FALSE
    /\ UNCHANGED <<choices, loaded, total, filter>>

KeyUp ==
    /\ sel' = Up(sel, choices, Kept)
    /\ Moved

KeyDown ==
    /\ sel' = Down(sel, choices, Kept)
    /\ Moved

\* The person types or deletes, so the filter changes (filterChanged).
Type(f) ==
    /\ f # filter
    /\ filter' = f
    /\ sel' = Filtered(choices, KeptWith(loaded, total, f), f # "none")
    /\ byKey' = "none"
    /\ fresh' = TRUE
    /\ UNCHANGED <<choices, loaded, total>>

\* The server's tools come in, late or not (takeMenuTools, then settle).
Load ==
    /\ ~loaded
    /\ loaded' = TRUE
    /\ sel' = Fit(sel, choices, KeptWith(TRUE, total, filter), Filtering)
    /\ UNCHANGED <<choices, total, filter, byKey, fresh>>

\* The server's tool list changes after a reload or a list change (settle).
Tools(n) ==
    /\ loaded
    /\ n # total
    /\ total' = n
    /\ sel' = Fit(sel, choices, KeptWith(loaded, n, filter), Filtering)
    /\ UNCHANGED <<choices, loaded, filter, byKey, fresh>>

\* A login, a sign-out, or an approval changes the choices (refresh, then
\* settle). A screen that opened with no filter is no longer as it opened; a
\* filter's search goes on.
Choices(c) ==
    /\ c # choices
    /\ choices' = c
    /\ sel' = Fit(sel, c, Kept, Filtering)
    /\ fresh' = (fresh /\ Filtering)
    /\ UNCHANGED <<loaded, total, filter, byKey>>

Next ==
    \/ KeyUp
    \/ KeyDown
    \/ \E f \in Filters : Type(f)
    \/ Load
    \/ \E n \in 0..MaxTools : Tools(n)
    \/ \E c \in 0..MaxChoices : Choices(c)

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ choices \in 0..MaxChoices
    /\ loaded \in BOOLEAN
    /\ total \in 0..MaxTools
    /\ filter \in Filters
    /\ sel.region \in Regions \cup {"index"}
    /\ sel.i \in 0..(MaxChoices + MaxTools)
    /\ byKey \in Regions \cup {"none"}
    /\ fresh \in BOOLEAN

\* While a filter is typed, the selection is on a choice only when Up or
\* Down put it on one. Enter never runs, or asks to run, a choice that only
\* the search, a late tool list, or a change of the choices selected.
SearchNeverPicksChoice ==
    (Filtering /\ Selected.kind = "choice") => byKey = "choice"

\* A new filter selects the first tool it keeps, and nothing while it keeps
\* none, until a key moves the selection; tools that come in later are
\* selected the same way.
FilterSelectsFirstTool ==
    (fresh /\ Filtering) => Selected = IF Kept > 0 THEN Item("tool", 0) ELSE None

\* A server's screen opens on its next step, its first choice, and so does
\* clearing the filter, until a key moves the selection or the choices change.
OpensOnFirstChoice ==
    (fresh /\ ~Filtering) =>
        Selected = IF choices > 0 THEN Item("choice", 0)
                   ELSE IF Kept > 0 THEN Item("tool", 0)
                   ELSE None
====
