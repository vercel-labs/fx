------------------------------ MODULE ThemeReads ------------------------------
(***************************************************************************)
(* How fx reads the terminal's mode, with the terminal as a second actor:  *)
(* the response fence, the background query (OSC 11 and a DA1 fence), the  *)
(* color-scheme report (DEC 2031), and the mark that the read must be done *)
(* again (theme_dirty), while a paste or the native clear probe can hold    *)
(* fx's input, during which a reply would go into the held bytes.          *)
(*                                                                         *)
(* Code (src/):                                                            *)
(*   SwitchOut   core/app/app_render_runtime.zig watchTerminalMode and     *)
(*               ui/terminal/theme_monitor.zig startBackgroundRead: a      *)
(*               switch out of a pin reads the terminal at once, then      *)
(*               turns the notifications on and asks for the scheme; during *)
(*               a hold it writes nothing and leaves both to the loop.     *)
(*   LoopHeld,   main.zig collectThemeFacts: takeHeldSchemeRequest, then   *)
(*   LoopFence,  takeQueryRequest, which the loop runs only while no hold  *)
(*   LoopQuery   holds the input, in that order in one pass.               *)
(*   LoopReadDue theme_monitor.zig noteOwnBackground: fx gives its         *)
(*               background back, and the read must be done again.         *)
(*   Deadline    theme_monitor.zig poll: a read with no reply settles the  *)
(*               report that waits, else the guess (COLORFGBG), which      *)
(*               waits while a switch's scheme request is held.            *)
(*   FxRead      theme_monitor.zig feed: queueRefresh for a report,        *)
(*               finishResponseFence for a fence.                          *)
(*   TermRead    The terminal answers in order. A reply may describe the   *)
(*               background the terminal had when fx wrote the query, as   *)
(*               tmux answers from what it last knew of the pane, and a    *)
(*               terminal may answer no OSC 11 query at all.               *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS
    Variant,      \* "design", or one planted bug:
                  \*   "write_in_hold": a switch during a hold writes the notifications
                  \*     and the scheme request (#5329's first blocking item)
                  \*   "clear_dirty_before_wait": a switch while a read waits clears the
                  \*     mark of a newer report (second blocking item)
                  \*   "keep_dirty_after_same": a reply that a report of its own mode
                  \*     came before leaves the mark set (third blocking item)
                  \*   "drop_held_writes": a switch during a hold never sends what it held
                  \*   "held_after_read": the loop sends what a switch held only once the
                  \*     read is done, and a guess never waits for it, so the read's guess
                  \*     settles before the report
    MaxSwitches, MaxFlips, MaxHolds

Modes == {"dark", "light"}
Mode(light) == IF light THEN "light" ELSE "dark"
Msg(k, old) == [k |-> k, old |-> old]
Answer(k, m) == [k |-> k, m |-> m]

VARIABLES
    term_light,   \* the terminal's mode, of its background and of its reports
    notif_on,     \* the terminal sends color-scheme reports
    toTerm,       \* what fx wrote that the terminal has not read
    toFx,         \* what the terminal sent that fx has not read
    hold,         \* a paste or the native clear probe holds fx's input
    q,            \* the read: "idle", "fence" (a fence out), "ready" (its answer came),
                  \* or "bg" (a background query out)
    bg_reply,     \* the reply the query out got: "none" or a mode
    dirty,        \* theme_dirty: the read must be done again
    notif,        \* notification_light: the mode of a report that waits, or "none"
    reread,       \* a switch during a hold left its read to the loop
    rearm_due,    \* the loop owes the notifications and the scheme request
    pending,      \* the settled update the loop has not taken: "none" or a mode
    shown,        \* the mode fx shows: "none" or a mode
    wrote_in_hold, \* fx wrote a theme byte while a hold held its input
    last_report,  \* the mode of the last report fx read, or "none"
    stale_settle, \* a reply settled against a report fx had read since its query
    answers,      \* the terminal answers OSC 11 queries
    early,        \* a guess settled while fx still owed the scheme request a switch held
    guess_due,    \* a switch left a guess (unanswered_light: COLORFGBG) for its read's deadline
    switches, flips, holds

vars == <<term_light, notif_on, toTerm, toFx, hold, q, bg_reply, dirty, notif, reread, rearm_due,
          pending, shown, wrote_in_hold, last_report, stale_settle, answers, early, guess_due, switches, flips,
          holds>>

TypeOK ==
    /\ term_light \in BOOLEAN /\ notif_on \in BOOLEAN /\ hold \in BOOLEAN
    /\ q \in {"idle", "fence", "ready", "bg"}
    /\ bg_reply \in Modes \cup {"none"} /\ notif \in Modes \cup {"none"}
    /\ pending \in Modes \cup {"none"} /\ shown \in Modes \cup {"none"}
    /\ dirty \in BOOLEAN /\ reread \in BOOLEAN /\ rearm_due \in BOOLEAN /\ wrote_in_hold \in BOOLEAN
    /\ last_report \in Modes \cup {"none"} /\ stale_settle \in BOOLEAN
    /\ answers \in BOOLEAN /\ early \in BOOLEAN /\ guess_due \in BOOLEAN

Init ==
    /\ term_light \in BOOLEAN
    /\ notif_on \in BOOLEAN
    /\ answers \in BOOLEAN
    /\ toTerm = <<>> /\ toFx = <<>>
    /\ hold = FALSE /\ q = "idle" /\ bg_reply = "none" /\ dirty = FALSE /\ notif = "none"
    /\ reread = FALSE /\ rearm_due = FALSE /\ pending = "none" /\ shown = "none"
    /\ wrote_in_hold = FALSE /\ last_report = "none" /\ stale_settle = FALSE /\ early = FALSE
    /\ guess_due = FALSE
    /\ switches = 0 /\ flips = 0 /\ holds = 0

Query == Msg("query", Mode(term_light))
Fence == Msg("fence", "none")
Rearm == Msg("rearm", "none")

---------------------------------------------------------------------------
\* fx

\* The pass that runs a switch takes the update that waits right after it
\* (main.zig collectThemeFacts: collect, then takeSettledUpdate), so the
\* switch's guess never meets an update from before the switch.
SwitchOut ==
    /\ switches < MaxSwitches
    /\ switches' = switches + 1
    /\ shown' = (IF pending # "none" THEN pending ELSE shown) /\ pending' = "none"
    /\ guess_due' \in BOOLEAN
    /\ IF hold
         THEN /\ dirty' = TRUE /\ reread' = TRUE
              /\ UNCHANGED <<q, bg_reply>>
              /\ CASE Variant = "write_in_hold" ->
                        /\ toTerm' = Append(toTerm, Rearm) /\ wrote_in_hold' = TRUE
                        /\ rearm_due' = rearm_due
                   [] Variant = "drop_held_writes" ->
                        /\ UNCHANGED <<toTerm, wrote_in_hold, rearm_due>>
                   [] OTHER ->
                        /\ rearm_due' = TRUE
                        /\ UNCHANGED <<toTerm, wrote_in_hold>>
         ELSE /\ UNCHANGED <<reread, rearm_due, wrote_in_hold>>
              /\ IF q \in {"bg", "fence"}
                   \* A read is out: it answers this one too, and the mark of a
                   \* report newer than its reply stays.
                   THEN /\ dirty' = (IF Variant = "clear_dirty_before_wait" /\ q = "bg" THEN FALSE ELSE dirty)
                        /\ UNCHANGED <<q, bg_reply>>
                        /\ toTerm' = Append(toTerm, Rearm)
                   ELSE /\ dirty' = FALSE
                        /\ q' = "bg" /\ bg_reply' = "none"
                        /\ toTerm' = toTerm \o <<Query, Fence, Rearm>>
    /\ UNCHANGED <<term_light, notif_on, toFx, hold, notif, flips, holds, last_report, stale_settle,
                   answers, early>>

\* One pass of the loop sends what a switch held before the read's fence or
\* query, so the report comes ahead of the read's deadline.
HeldFirst == Variant = "held_after_read" \/ ~rearm_due

LoopHeld ==
    /\ ~hold /\ rearm_due
    /\ Variant = "held_after_read" => (~dirty /\ q = "idle")
    /\ rearm_due' = FALSE
    /\ toTerm' = Append(toTerm, Rearm)
    /\ UNCHANGED <<term_light, notif_on, toFx, hold, q, bg_reply, dirty, notif, reread, pending, shown,
                   wrote_in_hold, switches, flips, holds, last_report, stale_settle, answers, early, guess_due>>

LoopFence ==
    /\ ~hold /\ q = "idle" /\ dirty /\ HeldFirst
    /\ q' = "fence" /\ reread' = FALSE
    /\ toTerm' = Append(toTerm, Fence)
    /\ UNCHANGED <<term_light, notif_on, toFx, hold, bg_reply, dirty, notif, rearm_due, pending, shown,
                   wrote_in_hold, switches, flips, holds, last_report, stale_settle, answers, early, guess_due>>

LoopQuery ==
    /\ ~hold /\ q = "ready" /\ HeldFirst
    /\ q' = "bg" /\ bg_reply' = "none" /\ dirty' = FALSE
    /\ toTerm' = toTerm \o <<Query, Fence>>
    /\ UNCHANGED <<term_light, notif_on, toFx, hold, notif, reread, rearm_due, pending, shown,
                   wrote_in_hold, switches, flips, holds, last_report, stale_settle, answers, early, guess_due>>

\* fx gives its background back, which marks the read (theme_monitor.zig
\* noteOwnBackground), at any time, also while the session picker holds the
\* update that waits (main.zig holdSettledUpdate), so an update can wait
\* while a read is out: LoopApply may come late.
LoopReadDue ==
    /\ dirty' = TRUE /\ reread' = TRUE
    /\ UNCHANGED <<term_light, notif_on, toTerm, toFx, hold, q, bg_reply, notif, rearm_due, pending, shown,
                   wrote_in_hold, switches, flips, holds, last_report, stale_settle, answers, early, guess_due>>

LoopApply ==
    /\ pending # "none"
    /\ shown' = pending /\ pending' = "none"
    /\ UNCHANGED <<term_light, notif_on, toTerm, toFx, hold, q, bg_reply, dirty, notif, reread, rearm_due,
                   wrote_in_hold, switches, flips, holds, last_report, stale_settle, answers, early, guess_due>>

\* The read's deadline passes with no reply: everything on the wire has come,
\* as the deadline is long next to a terminal's answer. The report that waits
\* settles, else the guess a switch left, which COLORFGBG gives and can be
\* wrong.
Deadline ==
    /\ q = "bg" /\ bg_reply = "none" /\ toTerm = <<>> /\ toFx = <<>>
    /\ q' = "idle" /\ notif' = "none"
    /\ CASE notif # "none" ->
              /\ pending' = notif /\ dirty' = FALSE /\ guess_due' = FALSE
              /\ UNCHANGED early
         [] guess_due /\ rearm_due /\ Variant # "held_after_read" ->
              \* The report the held request asks for can still answer, so the
              \* guess waits for the read the loop does after it sends that.
              /\ dirty' = TRUE
              /\ UNCHANGED <<pending, early, guess_due>>
         [] guess_due ->
              \E guess \in Modes :
                /\ pending' = guess /\ dirty' = FALSE /\ guess_due' = FALSE
                /\ early' = (early \/ rearm_due)
         [] OTHER ->
              /\ dirty' = FALSE
              /\ UNCHANGED <<pending, early, guess_due>>
    /\ UNCHANGED <<term_light, notif_on, toTerm, toFx, hold, bg_reply, reread, rearm_due, shown,
                   wrote_in_hold, switches, flips, holds, last_report, stale_settle, answers>>

\* A hold starts with nothing on the wire, so every reply it could catch is
\* one that fx wrote during it.
HoldStart ==
    /\ ~hold /\ holds < MaxHolds /\ toTerm = <<>> /\ toFx = <<>>
    /\ hold' = TRUE /\ holds' = holds + 1
    /\ UNCHANGED <<term_light, notif_on, toTerm, toFx, q, bg_reply, dirty, notif, reread, rearm_due,
                   pending, shown, wrote_in_hold, switches, flips, last_report, stale_settle, answers, early, guess_due>>

HoldEnd ==
    /\ hold /\ hold' = FALSE
    /\ UNCHANGED <<term_light, notif_on, toTerm, toFx, q, bg_reply, dirty, notif, reread, rearm_due,
                   pending, shown, wrote_in_hold, switches, flips, holds, last_report, stale_settle, answers, early, guess_due>>

FxRead ==
    /\ ~hold /\ toFx # <<>>
    /\ toFx' = Tail(toFx)
    /\ LET r == Head(toFx) IN
         CASE r.k = "reply" ->
                /\ bg_reply' = (IF q = "bg" THEN r.m ELSE bg_reply)
                /\ UNCHANGED <<q, dirty, notif, pending, last_report, stale_settle, guess_due>>
           [] r.k = "fence" /\ q = "fence" ->
                /\ q' = "ready"
                /\ UNCHANGED <<bg_reply, dirty, notif, pending, last_report, stale_settle, guess_due>>
           [] r.k = "fence" /\ q = "bg" /\ bg_reply # "none" ->
                /\ q' = "idle" /\ bg_reply' = "none" /\ UNCHANGED last_report
                /\ IF dirty /\ notif # bg_reply
                     \* A newer report, or a read owed since, wins over the reply.
                     THEN UNCHANGED <<dirty, notif, pending, stale_settle, guess_due>>
                     ELSE /\ pending' = bg_reply /\ notif' = "none" /\ guess_due' = FALSE
                          /\ dirty' = (IF Variant = "keep_dirty_after_same" THEN dirty ELSE FALSE)
                          /\ stale_settle' = (stale_settle \/ last_report \notin {"none", bg_reply})
           [] r.k = "report" ->
                /\ last_report' = r.m
                \* A report of the waiting update's mode leaves it.
                /\ IF pending = r.m
                     THEN UNCHANGED <<q, bg_reply, dirty, notif, pending>>
                     ELSE /\ pending' = (IF pending = r.m THEN pending ELSE "none")
                          /\ notif' = r.m /\ dirty' = TRUE
                          /\ UNCHANGED <<q, bg_reply>>
                /\ UNCHANGED <<stale_settle, guess_due>>
           [] OTHER -> UNCHANGED <<q, bg_reply, dirty, notif, pending, last_report, stale_settle, guess_due>>
    /\ UNCHANGED <<term_light, notif_on, toTerm, hold, reread, rearm_due, shown, wrote_in_hold,
                   switches, flips, holds, answers, early>>

---------------------------------------------------------------------------
\* The terminal

TermRead ==
    /\ toTerm # <<>>
    /\ toTerm' = Tail(toTerm)
    /\ LET m == Head(toTerm) IN
         CASE m.k = "query" /\ ~answers ->
                UNCHANGED <<toFx, notif_on>>
           [] m.k = "query" ->
                \E answer \in {m.old, Mode(term_light)} :
                    /\ toFx' = Append(toFx, Answer("reply", answer)) /\ UNCHANGED notif_on
           [] m.k = "fence" ->
                /\ toFx' = Append(toFx, Answer("fence", "none")) /\ UNCHANGED notif_on
           [] OTHER ->
                /\ notif_on' = TRUE
                /\ toFx' = Append(toFx, Answer("report", Mode(term_light)))
    /\ UNCHANGED <<term_light, hold, q, bg_reply, dirty, notif, reread, rearm_due, pending, shown,
                   wrote_in_hold, switches, flips, holds, last_report, stale_settle, answers, early, guess_due>>

TermFlip ==
    /\ flips < MaxFlips
    /\ flips' = flips + 1
    /\ term_light' = ~term_light
    /\ toFx' = (IF notif_on THEN Append(toFx, Answer("report", Mode(~term_light))) ELSE toFx)
    /\ UNCHANGED <<notif_on, toTerm, hold, q, bg_reply, dirty, notif, reread, rearm_due, pending, shown,
                   wrote_in_hold, switches, holds, last_report, stale_settle, answers, early, guess_due>>

Next ==
    \/ SwitchOut \/ LoopHeld \/ LoopFence \/ LoopQuery \/ LoopReadDue \/ LoopApply \/ Deadline
    \/ HoldStart \/ HoldEnd
    \/ FxRead \/ TermRead \/ TermFlip

Spec == Init /\ [][Next]_vars

---------------------------------------------------------------------------
\* Rules

Quiet == ~hold /\ toTerm = <<>> /\ toFx = <<>> /\ q = "idle" /\ ~dirty /\ pending = "none" /\ ~rearm_due

\* fx writes no theme byte while a hold holds its input (RULES.md R3.8).
WritesHeld == ~wrote_in_hold

\* What a switch held is sent once the hold ends: with nothing left to do,
\* the terminal sends its reports.
HeldSent == (Quiet /\ switches > 0) => notif_on

\* The mark stands only while a report waits, a read is owed, or a read is
\* out, so a read that is done asks nothing more.
DirtyHasReason == dirty => (notif # "none" \/ reread \/ q # "idle")

\* A reply never settles against a report fx read after the reply's query
\* went out: a newer report wins (`tests/tla/theme/TerminalColors.tla` Follows).
NoStaleSettle == ~stale_settle

\* A guess never settles while fx still owes the terminal the scheme request
\* a switch held, whose report would answer the read (`TerminalColors.tla`
\* GuessLast).
GuessLast == ~early

\* With nothing left to do and the reports on, fx shows the terminal's mode.
Follows == (Quiet /\ notif_on /\ shown # "none") => shown = Mode(term_light)
==============================================================================
