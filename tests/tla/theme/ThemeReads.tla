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
(*   LoopQuery   holds the input, in that order in one pass. While the     *)
(*               terminal shows fx's background, they ask nothing          *)
(*               (theme_monitor.zig settleWithoutAsking).                  *)
(*   FrameBg     core/app/app_render_runtime.zig renderFrameAttempt, and   *)
(*               the /new scrollback handoff (core/app/                    *)
(*               app_session_runtime.zig applyIdleLiveSessionTransition):  *)
(*               a frame gives the terminal the theme's background (OSC    *)
(*               11), unless a read of the terminal's own still has to     *)
(*               write its query (theme_monitor.zig                        *)
(*               keepsTerminalBackground) or a hold keeps theme writes     *)
(*               (themeWritesHeld).                                        *)
(*   GiveBack    theme_monitor.zig noteOwnBackground: fx gives its         *)
(*               background back, and the read must be done again. A      *)
(*               frame writes it, so it waits for a hold to end too.       *)
(*   Deadline    theme_monitor.zig poll and failQuery: a read with no      *)
(*               reply settles the report that waits, else the guess       *)
(*               (COLORFGBG), which waits while a switch's scheme request  *)
(*               is held or its read is left to the loop, and that read    *)
(*               is then owed (settleNotificationFallback).                *)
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
                  \*   "paint_before_read": a frame gives the terminal fx's background
                  \*     while a read waits to write its query, as during a hold, so the
                  \*     read asks nothing and settles on the guess (#5367's gate, F1)
                  \*   "paint_over_owed_read": a frame gives the terminal fx's background
                  \*     while a query is out and a read is owed again since it went out,
                  \*     so fx drops the reply and the read after it asks nothing
                  \*     (#5441's deep review)
                  \*   "bg_in_hold": a frame sets or gives back the background during a
                  \*     hold once no read keeps it, as after a read's deadline in the
                  \*     native clear probe (#5441's gate, F1)
                  \*   "clear_dirty_with_no_guess": a read's deadline during a hold clears
                  \*     the mark of the read a switch left to the loop when no guess
                  \*     waits (#5367's deep review, follow-up 2)
                  \*   "guess_over_held_read": a read's deadline settles a switch's guess
                  \*     while the read that switch's hold left to the loop is still
                  \*     owed, as after the loop sent the held scheme request
                  \*     (#5740's deep review, B1)
    MaxSwitches, MaxFlips, MaxHolds,
    MaxBgs        \* how many times fx gives the terminal its background or gives it back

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
                  \* "bg" (a background query out), or "report" (fx asked nothing, as the
                  \* terminal shows fx's background, and a guess waits for a report)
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
    early,        \* a guess settled while fx still owed the scheme request a switch held,
                  \* or the read a switch's hold left to the loop
    guess_due,    \* a switch left a guess (unanswered_light: COLORFGBG) for its read's deadline
    own_bg,       \* own_background: fx gave the terminal its background
    term_own,     \* the terminal shows fx's background
    own_at_switch, \* the last switch came while the terminal showed fx's background, and
                  \* fx has not given it back since, so fx asks nothing by design
    reports,      \* the terminal sends the color-scheme reports it is asked for
    hold_read,    \* a switch during a hold left its read to the loop, which has not done it
    switches, flips, holds, bgs

bg_vars == <<own_bg, term_own, own_at_switch, reports, bgs>>

vars == <<term_light, notif_on, toTerm, toFx, hold, q, bg_reply, dirty, notif, reread, rearm_due,
          pending, shown, wrote_in_hold, last_report, stale_settle, answers, early, guess_due, switches, flips,
          holds, bg_vars, hold_read>>

TypeOK ==
    /\ term_light \in BOOLEAN /\ notif_on \in BOOLEAN /\ hold \in BOOLEAN
    /\ q \in {"idle", "fence", "ready", "bg", "report"}
    /\ bg_reply \in Modes \cup {"none"} /\ notif \in Modes \cup {"none"}
    /\ pending \in Modes \cup {"none"} /\ shown \in Modes \cup {"none"}
    /\ dirty \in BOOLEAN /\ reread \in BOOLEAN /\ rearm_due \in BOOLEAN /\ wrote_in_hold \in BOOLEAN
    /\ last_report \in Modes \cup {"none"} /\ stale_settle \in BOOLEAN
    /\ answers \in BOOLEAN /\ early \in BOOLEAN /\ guess_due \in BOOLEAN
    /\ own_bg \in BOOLEAN /\ term_own \in BOOLEAN /\ own_at_switch \in BOOLEAN /\ reports \in BOOLEAN
    /\ bgs \in 0..MaxBgs /\ hold_read \in BOOLEAN

Init ==
    /\ term_light \in BOOLEAN
    /\ notif_on \in BOOLEAN
    /\ answers \in BOOLEAN
    /\ reports \in BOOLEAN
    /\ toTerm = <<>> /\ toFx = <<>>
    /\ hold = FALSE /\ q = "idle" /\ bg_reply = "none" /\ dirty = FALSE /\ notif = "none"
    /\ reread = FALSE /\ rearm_due = FALSE /\ pending = "none" /\ shown = "none"
    /\ wrote_in_hold = FALSE /\ last_report = "none" /\ stale_settle = FALSE /\ early = FALSE
    /\ guess_due = FALSE
    /\ own_bg = FALSE /\ term_own = FALSE /\ own_at_switch = FALSE
    /\ switches = 0 /\ flips = 0 /\ holds = 0 /\ bgs = 0 /\ hold_read = FALSE

Query == Msg("query", Mode(term_light))
Fence == Msg("fence", "none")
Rearm == Msg("rearm", "none")
OwnBg == Msg("ownbg", "none")
GiveBackBg == Msg("giveback", "none")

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
         THEN /\ dirty' = TRUE /\ reread' = TRUE /\ hold_read' = TRUE
              /\ UNCHANGED <<q, bg_reply>>
              /\ CASE Variant = "write_in_hold" ->
                        /\ toTerm' = Append(toTerm, Rearm) /\ wrote_in_hold' = TRUE
                        /\ rearm_due' = rearm_due
                   [] Variant = "drop_held_writes" ->
                        /\ UNCHANGED <<toTerm, wrote_in_hold, rearm_due>>
                   [] OTHER ->
                        /\ rearm_due' = TRUE
                        /\ UNCHANGED <<toTerm, wrote_in_hold>>
         ELSE \* It sends the request at once, also one an earlier switch held,
              \* so the loop owes none (app_render_runtime.zig watchTerminalMode).
              /\ rearm_due' = FALSE
              /\ UNCHANGED wrote_in_hold
              /\ CASE q \in {"bg", "fence"} ->
                        \* A read is out: it answers this one too, and the mark of a
                        \* report newer than its reply, or of a read owed since, stays.
                        /\ dirty' = (IF Variant = "clear_dirty_before_wait" /\ q = "bg" THEN FALSE ELSE dirty)
                        /\ UNCHANGED <<q, bg_reply, reread, hold_read>>
                        /\ toTerm' = Append(toTerm, Rearm)
                   [] own_bg ->
                        \* A query would read fx's color, so the guess waits for a
                        \* report until the read's deadline.
                        /\ dirty' = FALSE /\ reread' = FALSE /\ hold_read' = FALSE
                        /\ q' = "report" /\ bg_reply' = "none"
                        /\ toTerm' = Append(toTerm, Rearm)
                   [] OTHER ->
                        \* Its read does the one a hold or a give-back left too.
                        /\ dirty' = FALSE /\ reread' = FALSE /\ hold_read' = FALSE
                        /\ q' = "bg" /\ bg_reply' = "none"
                        /\ toTerm' = toTerm \o <<Query, Fence, Rearm>>
    /\ own_at_switch' = own_bg
    /\ UNCHANGED <<term_light, notif_on, toFx, hold, notif, flips, holds, last_report, stale_settle,
                   answers, early, own_bg, term_own, reports, bgs>>

\* One pass of the loop sends what a switch held before the read's fence or
\* query, so the report comes ahead of the read's deadline.
HeldFirst == Variant = "held_after_read" \/ ~rearm_due

LoopHeld ==
    /\ ~hold /\ rearm_due
    /\ Variant = "held_after_read" => (~dirty /\ q = "idle")
    /\ rearm_due' = FALSE
    /\ toTerm' = Append(toTerm, Rearm)
    /\ UNCHANGED <<term_light, notif_on, toFx, hold, q, bg_reply, dirty, notif, reread, pending, shown,
                   wrote_in_hold, switches, flips, holds, last_report, stale_settle, answers, early, guess_due,
                   bg_vars, hold_read>>

\* While the terminal shows fx's background a query would read fx's color, so
\* fx asks nothing (theme_monitor.zig settleWithoutAsking): a report that
\* waits settles, a guess waits for a report until the read's deadline, and
\* else nothing settles.
SettleWithoutAsking ==
    /\ dirty' = FALSE /\ reread' = FALSE /\ hold_read' = FALSE
    /\ IF notif = "none" /\ guess_due
         THEN /\ q' = "report"
              /\ UNCHANGED <<notif, pending, guess_due>>
         ELSE /\ q' = "idle" /\ notif' = "none" /\ guess_due' = FALSE
              /\ pending' = (IF notif # "none" THEN notif ELSE pending)
    /\ UNCHANGED <<toTerm, bg_reply>>

LoopFence ==
    /\ ~hold /\ q = "idle" /\ dirty /\ HeldFirst
    /\ IF own_bg
         THEN SettleWithoutAsking
         ELSE /\ q' = "fence" /\ reread' = FALSE /\ hold_read' = FALSE
              /\ toTerm' = Append(toTerm, Fence)
              /\ UNCHANGED <<bg_reply, dirty, notif, pending, guess_due>>
    /\ UNCHANGED <<term_light, notif_on, toFx, hold, rearm_due, shown,
                   wrote_in_hold, switches, flips, holds, last_report, stale_settle, answers, early, bg_vars>>

LoopQuery ==
    /\ ~hold /\ q = "ready" /\ HeldFirst
    /\ IF own_bg
         THEN SettleWithoutAsking
         ELSE /\ q' = "bg" /\ bg_reply' = "none" /\ dirty' = FALSE
              \* The query reads the terminal now, also for a switch a hold made
              \* wait since the fence went out.
              /\ toTerm' = toTerm \o <<Query, Fence>> /\ hold_read' = FALSE
              /\ UNCHANGED <<notif, reread, pending, guess_due>>
    /\ UNCHANGED <<term_light, notif_on, toFx, hold, rearm_due, shown,
                   wrote_in_hold, switches, flips, holds, last_report, stale_settle, answers, early, bg_vars>>

\* A read of the terminal's own background is owed and its query is not out
\* yet (theme_monitor.zig keepsTerminalBackground). A mark set while a query
\* is out owes a second read: FxRead drops that query's reply for it, and the
\* loop asks again.
ReadWaitsToAsk ==
    \/ q \in {"fence", "ready"}
    \/ dirty /\ (q = "idle" \/ (q = "bg" /\ Variant # "paint_over_owed_read"))

\* A frame gives the terminal the theme's background. It keeps the
\* terminal's own while a read waits to ask: once the query is out, the
\* terminal answers it first, as it answers in order. It also keeps it
\* during a hold: OSC 11 has no reply, but tmux derives its color-scheme
\* report from the background, and the report would go into the held bytes.
FrameBg ==
    /\ ~own_bg /\ bgs < MaxBgs
    /\ Variant = "paint_before_read" \/ ~ReadWaitsToAsk
    /\ Variant = "bg_in_hold" \/ ~hold
    /\ own_bg' = TRUE /\ bgs' = bgs + 1
    /\ toTerm' = Append(toTerm, OwnBg)
    /\ wrote_in_hold' = (wrote_in_hold \/ hold)
    /\ UNCHANGED <<term_light, notif_on, toFx, hold, q, bg_reply, dirty, notif, reread, rearm_due, pending,
                   shown, switches, flips, holds, last_report, stale_settle, answers, early,
                   guess_due, term_own, own_at_switch, reports, hold_read>>

\* fx gives its background back (OSC 111), which marks the read
\* (theme_monitor.zig noteOwnBackground), at any time, also while the session
\* picker holds the update that waits (main.zig holdSettledUpdate), so an
\* update can wait while a read is out: LoopApply may come late. A guess that
\* waited for a report only because fx could not ask waits no more.
GiveBack ==
    /\ own_bg /\ bgs < MaxBgs
    /\ Variant = "bg_in_hold" \/ ~hold
    /\ own_bg' = FALSE /\ bgs' = bgs + 1 /\ own_at_switch' = FALSE
    /\ toTerm' = Append(toTerm, GiveBackBg)
    /\ wrote_in_hold' = (wrote_in_hold \/ hold)
    /\ dirty' = TRUE /\ reread' = TRUE
    /\ q' = (IF q = "report" THEN "idle" ELSE q)
    /\ UNCHANGED <<term_light, notif_on, toFx, hold, bg_reply, notif, rearm_due, pending, shown,
                   switches, flips, holds, last_report, stale_settle, answers, early, guess_due,
                   term_own, reports, hold_read>>

LoopApply ==
    /\ pending # "none"
    /\ shown' = pending /\ pending' = "none"
    /\ UNCHANGED <<term_light, notif_on, toTerm, toFx, hold, q, bg_reply, dirty, notif, reread, rearm_due,
                   wrote_in_hold, switches, flips, holds, last_report, stale_settle, answers, early, guess_due,
                   bg_vars, hold_read>>

\* The read's deadline passes with no reply, or, for a read that asked
\* nothing, with no report yet: everything on the wire has come, as the
\* deadline is long next to a terminal's answer. The report that waits
\* settles (the code settles it as soon as it comes, which ends the same),
\* else the guess a switch left, which COLORFGBG gives and can be wrong.
Deadline ==
    /\ q \in {"bg", "report"} /\ bg_reply = "none" /\ toTerm = <<>> /\ toFx = <<>>
    /\ q' = "idle" /\ notif' = "none"
    \* The read a switch during a hold left to the loop stays owed until the
    \* loop starts it (theme_monitor.zig read_held).
    /\ LET owed == hold_read /\ Variant # "clear_dirty_with_no_guess" IN
       CASE notif # "none" ->
              /\ pending' = notif /\ dirty' = owed /\ guess_due' = FALSE
              /\ UNCHANGED early
         [] guess_due /\ (rearm_due \/ (hold_read /\ Variant # "guess_over_held_read"))
                      /\ Variant # "held_after_read" ->
              \* The report the held request asks for can still answer, and so
              \* can the read a held switch left to the loop, so the guess waits
              \* for the read the loop does, also once it sent that request
              \* (theme_monitor.zig settleNotificationFallback).
              /\ dirty' = TRUE
              /\ UNCHANGED <<pending, early, guess_due>>
         [] guess_due ->
              \E guess \in Modes :
                /\ pending' = guess /\ dirty' = owed /\ guess_due' = FALSE
                /\ early' = (early \/ rearm_due \/ hold_read)
         [] OTHER ->
              /\ dirty' = owed
              /\ UNCHANGED <<pending, early, guess_due>>
    /\ UNCHANGED <<term_light, notif_on, toTerm, toFx, hold, bg_reply, reread, rearm_due, shown,
                   wrote_in_hold, switches, flips, holds, last_report, stale_settle, answers, bg_vars, hold_read>>

\* A hold starts with nothing on the wire, so every reply it could catch is
\* one that fx wrote during it.
HoldStart ==
    /\ ~hold /\ holds < MaxHolds /\ toTerm = <<>> /\ toFx = <<>>
    /\ hold' = TRUE /\ holds' = holds + 1
    /\ UNCHANGED <<term_light, notif_on, toTerm, toFx, q, bg_reply, dirty, notif, reread, rearm_due,
                   pending, shown, wrote_in_hold, switches, flips, last_report, stale_settle, answers, early, guess_due,
                   bg_vars, hold_read>>

HoldEnd ==
    /\ hold /\ hold' = FALSE
    /\ UNCHANGED <<term_light, notif_on, toTerm, toFx, q, bg_reply, dirty, notif, reread, rearm_due,
                   pending, shown, wrote_in_hold, switches, flips, holds, last_report, stale_settle, answers, early, guess_due,
                   bg_vars, hold_read>>

FxRead ==
    /\ ~hold /\ toFx # <<>>
    /\ toFx' = Tail(toFx)
    /\ LET r == Head(toFx) IN
         CASE r.k = "reply" ->
                /\ bg_reply' = (IF q = "bg" THEN r.m ELSE bg_reply)
                /\ UNCHANGED <<q, dirty, notif, pending, last_report, stale_settle, guess_due, hold_read>>
           [] r.k = "fence" /\ q = "fence" ->
                /\ q' = "ready"
                /\ UNCHANGED <<bg_reply, dirty, notif, pending, last_report, stale_settle, guess_due, hold_read>>
           [] r.k = "fence" /\ q = "bg" /\ bg_reply # "none" ->
                /\ q' = "idle" /\ bg_reply' = "none" /\ UNCHANGED last_report
                /\ IF dirty /\ notif # bg_reply
                     \* A newer report, or a read owed since, wins over the reply.
                     THEN UNCHANGED <<dirty, notif, pending, stale_settle, guess_due, hold_read>>
                     ELSE /\ pending' = bg_reply /\ notif' = "none" /\ guess_due' = FALSE
                          /\ dirty' = (IF Variant = "keep_dirty_after_same" THEN dirty ELSE FALSE)
                          \* The reply reads the terminal's own background, so it
                          \* also ends a read a switch during a hold left to the
                          \* loop (theme_monitor.zig finishResponseFence). A hold
                          \* starts with nothing on the wire, so here the model
                          \* never has one.
                          /\ hold_read' = FALSE
                          /\ stale_settle' = (stale_settle \/ last_report \notin {"none", bg_reply})
           [] r.k = "report" ->
                /\ last_report' = r.m
                \* A report of the waiting update's mode leaves it.
                /\ IF pending = r.m
                     THEN UNCHANGED <<q, bg_reply, dirty, notif, pending>>
                     ELSE /\ pending' = (IF pending = r.m THEN pending ELSE "none")
                          /\ notif' = r.m /\ dirty' = TRUE
                          /\ UNCHANGED <<q, bg_reply>>
                /\ UNCHANGED <<stale_settle, guess_due, hold_read>>
           [] OTHER -> UNCHANGED <<q, bg_reply, dirty, notif, pending, last_report, stale_settle, guess_due, hold_read>>
    /\ UNCHANGED <<term_light, notif_on, toTerm, hold, reread, rearm_due, shown, wrote_in_hold,
                   switches, flips, holds, answers, early, bg_vars>>

---------------------------------------------------------------------------
\* The terminal

TermRead ==
    /\ toTerm # <<>>
    /\ toTerm' = Tail(toTerm)
    /\ LET m == Head(toTerm) IN
         CASE m.k = "query" /\ ~answers ->
                UNCHANGED <<toFx, notif_on, term_own>>
           [] m.k = "query" /\ term_own ->
                \* It shows fx's background, and a theme's can be of either mode.
                \E answer \in Modes :
                    /\ toFx' = Append(toFx, Answer("reply", answer)) /\ UNCHANGED <<notif_on, term_own>>
           [] m.k = "query" ->
                \E answer \in {m.old, Mode(term_light)} :
                    /\ toFx' = Append(toFx, Answer("reply", answer)) /\ UNCHANGED <<notif_on, term_own>>
           [] m.k = "fence" ->
                /\ toFx' = Append(toFx, Answer("fence", "none")) /\ UNCHANGED <<notif_on, term_own>>
           [] m.k = "ownbg" ->
                /\ term_own' = TRUE /\ UNCHANGED <<toFx, notif_on>>
           [] m.k = "giveback" ->
                /\ term_own' = FALSE /\ UNCHANGED <<toFx, notif_on>>
           [] OTHER ->
                \* The request turns the notifications on, also in a terminal
                \* that never sends a report.
                /\ notif_on' = TRUE /\ UNCHANGED term_own
                /\ toFx' = (IF reports THEN Append(toFx, Answer("report", Mode(term_light))) ELSE toFx)
    /\ UNCHANGED <<term_light, hold, q, bg_reply, dirty, notif, reread, rearm_due, pending, shown,
                   wrote_in_hold, switches, flips, holds, last_report, stale_settle, answers, early, guess_due,
                   own_bg, own_at_switch, reports, bgs, hold_read>>

TermFlip ==
    /\ flips < MaxFlips
    /\ flips' = flips + 1
    /\ term_light' = ~term_light
    /\ toFx' = (IF notif_on /\ reports THEN Append(toFx, Answer("report", Mode(~term_light))) ELSE toFx)
    /\ UNCHANGED <<notif_on, toTerm, hold, q, bg_reply, dirty, notif, reread, rearm_due, pending, shown,
                   wrote_in_hold, switches, holds, last_report, stale_settle, answers, early, guess_due,
                   bg_vars, hold_read>>

Next ==
    \/ SwitchOut \/ LoopHeld \/ LoopFence \/ LoopQuery \/ LoopApply \/ Deadline
    \/ FrameBg \/ GiveBack
    \/ HoldStart \/ HoldEnd
    \/ FxRead \/ TermRead \/ TermFlip

Spec == Init /\ [][Next]_vars

---------------------------------------------------------------------------
\* Rules

Quiet == ~hold /\ toTerm = <<>> /\ toFx = <<>> /\ q = "idle" /\ ~dirty /\ pending = "none" /\ ~rearm_due

\* fx writes no theme byte while a hold holds its input (RULES.md R3.8).
WritesHeld == ~wrote_in_hold

\* What a switch held is sent once the hold ends: with nothing left to do,
\* the terminal has turned its reports on.
HeldSent == (Quiet /\ switches > 0) => notif_on

\* The mark stands only while a report waits, a read is owed, or a read is
\* out, so a read that is done asks nothing more.
DirtyHasReason == dirty => (notif # "none" \/ reread \/ q # "idle")

\* A reply never settles against a report fx read after the reply's query
\* went out: a newer report wins (`tests/tla/theme/TerminalColors.tla` Follows).
NoStaleSettle == ~stale_settle

\* A guess never settles while fx still owes the terminal the scheme request
\* a switch held, whose report would answer the read, or the read that
\* switch's hold left to the loop (`TerminalColors.tla` GuessLast).
GuessLast == ~early

\* With nothing left to do, the loop has done the read that a switch during
\* a hold left to it (theme_monitor.zig settleNotificationFallback keeps the
\* mark while the guess waits for the request the switch held or for the
\* read it left).
ReadDone == Quiet => ~hold_read

\* With nothing left to do and the reports on, fx shows the terminal's mode.
Follows == (Quiet /\ notif_on /\ reports /\ shown # "none") => shown = Mode(term_light)

\* A switch reads the terminal's own background, also when a hold made it
\* wait: with nothing left to do, fx shows the mode of a terminal that
\* answers the query and has not changed, with no report and no guess
\* needed. Only a switch that came while the terminal already showed fx's
\* background, so that fx could ask nothing, may end on the guess.
ReadsTerminal ==
    (Quiet /\ answers /\ flips = 0 /\ switches > 0 /\ ~own_at_switch) => shown = Mode(term_light)
==============================================================================
