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
                  \*     and the scheme request
                  \*   "clear_dirty_before_wait": a switch while a read waits clears the
                  \*     mark of a newer report
                  \*   "keep_dirty_after_same": a reply that a report of its own mode
                  \*     came before leaves the mark set
                  \*   "drop_held_writes": a switch during a hold never sends what it held
                  \*   "held_after_read": the loop sends what a switch held only once the
                  \*     read is done, and a guess never waits for it, so the read's guess
                  \*     settles before the report
                  \*   "paint_before_read": a frame gives the terminal fx's background
                  \*     while a read waits to write its query, as during a hold, so the
                  \*     read asks nothing and settles on the guess
                  \*   "paint_over_owed_read": a frame gives the terminal fx's background
                  \*     while a query is out and a read is owed again since it went out,
                  \*     so fx drops the reply and the read after it asks nothing
                  \*   "bg_in_hold": a frame sets or gives back the background during a
                  \*     hold once no read keeps it, as after a read's deadline in the
                  \*     native clear probe
                  \*   "clear_dirty_with_no_guess": a read's deadline during a hold clears
                  \*     the mark of the read a switch left to the loop when no guess
                  \*     waits
                  \*   "guess_over_held_read": a read's deadline settles a switch's guess
                  \*     while the read that switch's hold left to the loop is still
                  \*     owed, as after the loop sent the held scheme request
                  \*   "da1_before_996": a switch writes the DA1 fence ahead of the scheme
                  \*     request, so a reporting terminal is marked unsupported
                  \*   "timeout_marks_unsupported": a probe timeout marks an unknown
                  \*     capability unsupported
                  \*   "focus_leaks_on_pin": entering a pin leaves focus reporting enabled
                  \*   "focus_in_hold": focus reporting toggles during an input hold
                  \*   "solicited_drops_bg": a solicited 997 reply of the opposite mode
                  \*     settles instead of the OSC 11 reply in the same fenced probe
                  \*   "two_fences": a fallback probe fires while another fence is out
    MaxSwitches, MaxFlips, MaxHolds,
    MaxBgs,       \* how many times fx gives the terminal its background or gives it back
    FallbackEnabled, \* model capability discovery, focus reporting, pinning, and timeouts
    MaxFallbacks  \* how many fallback probes or probe timeouts may occur

Modes == {"dark", "light"}
Caps == {"unknown", "supported", "unsupported"}
Mode(light) == IF light THEN "light" ELSE "dark"
Msg(k, old) == [k |-> k, old |-> old]
Answer(k, m) == [k |-> k, m |-> m]
CountKind(seq, k) ==
    LET RECURSIVE Go(_)
        Go(i) == IF i > Len(seq) THEN 0
                 ELSE (IF seq[i].k = k THEN 1 ELSE 0) + Go(i + 1)
    IN Go(1)
KeepKinds(seq, kinds) ==
    LET RECURSIVE Go(_)
        Go(i) == IF i > Len(seq) THEN <<>>
                 ELSE (IF seq[i].k \in kinds THEN <<seq[i]>> ELSE <<>>) \o Go(i + 1)
    IN Go(1)

VARIABLES
    term_light,   \* the terminal's mode, of its background and of its reports
    notif_on,     \* the terminal sends color-scheme reports
    toTerm,       \* what fx wrote that the terminal has not read
    toFx,         \* what the terminal sent that fx has not read
    hold,         \* a paste or the native clear probe holds fx's input
    q,            \* the read: "idle", "fence" (a drain fence out), "ready" (its answer
                  \* came), "bg" (a background query out), "scheme" (a scheme fence out),
                  \* or "report" (fx asked nothing, and a guess waits for a report)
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
    cap_scheme,   \* discovered DEC 2031 support: unknown, supported, or unsupported
    cap_osc11,    \* discovered OSC 11 support: unknown, supported, or unsupported
    scheme_fenced, \* the fence in flight also fences a 996n request
    soliciting,   \* a solicited 997 reply from the current combined probe is still expected
    rearm_seen,   \* term_light seen at TermRead(Rearm) right before a combined Query
    pinned,       \* theme is pinned (light, dark, or off)
    focus_on,     \* focus reporting (DEC 1004) is currently enabled
    fallback_due, \* a fallback OSC 11 probe (focus-in, submit, periodic) is pending
    fallbacks,    \* fallback triggers fired so far
    timeouts,     \* probe timeouts with a dropped fence so far
    timeout_marked, \* a timeout wrongly marked an unknown capability unsupported
    switches, flips, holds, bgs

bg_vars == <<own_bg, term_own, own_at_switch, reports, bgs>>
fb_vars == <<cap_scheme, cap_osc11, scheme_fenced, soliciting, rearm_seen,
             pinned, focus_on, fallback_due, fallbacks, timeouts, timeout_marked>>
cap_vars == <<cap_scheme, cap_osc11, timeout_marked>>

vars == <<term_light, notif_on, toTerm, toFx, hold, q, bg_reply, dirty, notif, reread, rearm_due,
          pending, shown, wrote_in_hold, last_report, stale_settle, answers, early, guess_due, switches, flips,
          holds, bg_vars, hold_read, fb_vars>>

WantsFocus == FallbackEnabled /\ ~pinned /\ cap_scheme = "unsupported" /\ cap_osc11 = "supported"
FallbackActive == WantsFocus /\ ~own_bg

TypeOK ==
    /\ term_light \in BOOLEAN /\ notif_on \in BOOLEAN /\ hold \in BOOLEAN
    /\ q \in {"idle", "fence", "ready", "bg", "scheme", "report"}
    /\ bg_reply \in Modes \cup {"none"} /\ notif \in Modes \cup {"none"}
    /\ pending \in Modes \cup {"none"} /\ shown \in Modes \cup {"none"}
    /\ dirty \in BOOLEAN /\ reread \in BOOLEAN /\ rearm_due \in BOOLEAN /\ wrote_in_hold \in BOOLEAN
    /\ last_report \in Modes \cup {"none"} /\ stale_settle \in BOOLEAN
    /\ answers \in BOOLEAN /\ early \in BOOLEAN /\ guess_due \in BOOLEAN
    /\ own_bg \in BOOLEAN /\ term_own \in BOOLEAN /\ own_at_switch \in BOOLEAN /\ reports \in BOOLEAN
    /\ bgs \in 0..MaxBgs /\ hold_read \in BOOLEAN
    /\ cap_scheme \in Caps /\ cap_osc11 \in Caps
    /\ scheme_fenced \in BOOLEAN /\ soliciting \in BOOLEAN
    /\ rearm_seen \in Modes \cup {"none"}
    /\ pinned \in BOOLEAN /\ focus_on \in BOOLEAN /\ fallback_due \in BOOLEAN
    /\ fallbacks \in 0..MaxFallbacks /\ timeouts \in 0..MaxFallbacks
    /\ timeout_marked \in BOOLEAN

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
    /\ cap_scheme = "unknown" /\ cap_osc11 = "unknown"
    /\ scheme_fenced = FALSE /\ soliciting = FALSE /\ rearm_seen = "none"
    /\ pinned = FALSE /\ focus_on = FALSE /\ fallback_due = FALSE
    /\ fallbacks = 0 /\ timeouts = 0 /\ timeout_marked = FALSE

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
    /\ shown' = (IF pending # "none" /\ ~pinned THEN pending ELSE shown) /\ pending' = "none"
    /\ pinned' = FALSE
    /\ fallback_due' = FALSE
    /\ notif' = (IF pinned THEN "none" ELSE notif)
    /\ guess_due' \in BOOLEAN
    /\ IF hold
         THEN /\ dirty' = TRUE /\ reread' = TRUE /\ hold_read' = TRUE
              /\ UNCHANGED <<q, bg_reply, scheme_fenced, soliciting>>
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
              /\ UNCHANGED wrote_in_hold
              /\ CASE q \in {"bg", "fence", "scheme"} ->
                        \* A read is out: it answers this one too, and the mark of a
                        \* report newer than its reply, or of a read owed since, stays.
                        /\ IF FallbackEnabled
                             THEN /\ rearm_due' = TRUE
                                  /\ dirty' = (IF ~own_bg /\ q = "bg" THEN TRUE ELSE dirty)
                                  /\ reread' = TRUE
                                  /\ UNCHANGED <<q, bg_reply, hold_read, toTerm, scheme_fenced, soliciting>>
                             ELSE /\ rearm_due' = FALSE
                                  /\ dirty' = (IF Variant = "clear_dirty_before_wait" /\ q = "bg" THEN FALSE ELSE dirty)
                                  /\ UNCHANGED <<q, bg_reply, reread, hold_read, scheme_fenced, soliciting>>
                                  /\ toTerm' = Append(toTerm, Rearm)
                   [] own_bg ->
                        \* A query would read fx's color, so fx asks only for the scheme.
                        /\ rearm_due' = FALSE
                        /\ dirty' = FALSE /\ reread' = FALSE /\ hold_read' = FALSE
                        /\ bg_reply' = "none" /\ soliciting' = FALSE
                        /\ IF FallbackEnabled
                             THEN /\ q' = "scheme" /\ scheme_fenced' = TRUE
                                  /\ toTerm' = toTerm \o (IF Variant = "da1_before_996"
                                                          THEN <<Fence, Rearm>>
                                                          ELSE <<Rearm, Fence>>)
                             ELSE /\ q' = "report" /\ scheme_fenced' = FALSE
                                  /\ toTerm' = Append(toTerm, Rearm)
                   [] OTHER ->
                        \* Its read does the one a hold or a give-back left too, with DA1 last.
                        /\ rearm_due' = FALSE
                        /\ dirty' = FALSE /\ reread' = FALSE /\ hold_read' = FALSE
                        /\ q' = "bg" /\ bg_reply' = "none"
                        /\ scheme_fenced' = FallbackEnabled
                        /\ IF Variant = "da1_before_996"
                             THEN /\ soliciting' = FALSE
                                  /\ toTerm' = toTerm \o <<Query, Fence, Rearm>>
                             ELSE /\ soliciting' = TRUE
                                  /\ toTerm' = toTerm \o <<Rearm, Query, Fence>>
    /\ own_at_switch' = own_bg
    /\ UNCHANGED <<term_light, notif_on, toFx, hold, flips, holds, last_report, stale_settle,
                   answers, early, own_bg, term_own, reports, bgs,
                   cap_vars, rearm_seen, focus_on, fallbacks, timeouts>>

\* Switching into a pinned theme locks out fallback probes and disables focus
\* reporting immediately unless a hold defers the write.
PinEnter ==
    /\ FallbackEnabled /\ ~pinned /\ fallbacks < MaxFallbacks
    /\ pinned' = TRUE
    /\ pending' = "none"
    /\ fallback_due' = FALSE
    /\ dirty' = (IF hold_read THEN dirty ELSE FALSE)
    /\ reread' = (IF hold_read THEN reread ELSE FALSE)
    /\ soliciting' = FALSE
    /\ focus_on' = (IF hold \/ Variant = "focus_leaks_on_pin" THEN focus_on ELSE FALSE)
    /\ fallbacks' = fallbacks + 1
    /\ UNCHANGED <<term_light, notif_on, toTerm, toFx, hold, q, bg_reply, notif, rearm_due, shown,
                   wrote_in_hold, last_report, stale_settle, answers, early, guess_due,
                   switches, flips, holds, bg_vars, hold_read,
                   cap_vars, scheme_fenced, rearm_seen, timeouts>>

\* One pass of the loop sends what a switch held before the read's fence or
\* query, so the report comes ahead of the read's deadline.
HeldFirst == Variant = "held_after_read" \/ ~rearm_due

LoopHeld ==
    /\ ~hold /\ ~pinned /\ rearm_due
    /\ Variant = "held_after_read" => (~dirty /\ q = "idle")
    /\ rearm_due' = FALSE
    /\ toTerm' = Append(toTerm, Rearm)
    /\ UNCHANGED <<term_light, notif_on, toFx, hold, q, bg_reply, dirty, notif, reread, pending, shown,
                   wrote_in_hold, switches, flips, holds, last_report, stale_settle, answers, early, guess_due,
                   bg_vars, hold_read, fb_vars>>

\* Shared settlement when a read ends without an OSC 11 reply.
SettleUnanswered ==
    /\ notif' = "none"
    /\ LET owed == hold_read /\ Variant # "clear_dirty_with_no_guess" IN
       CASE pinned ->
              /\ dirty' = owed /\ guess_due' = FALSE
              /\ UNCHANGED <<pending, early>>
         [] notif # "none" ->
              /\ pending' = notif /\ dirty' = owed /\ guess_due' = FALSE
              /\ UNCHANGED early
         [] guess_due /\ (rearm_due \/ (hold_read /\ Variant # "guess_over_held_read"))
                      /\ Variant # "held_after_read" ->
              /\ dirty' = TRUE
              /\ UNCHANGED <<pending, early, guess_due>>
         [] guess_due ->
              \E guess \in Modes :
                /\ pending' = guess /\ dirty' = owed /\ guess_due' = FALSE
                /\ early' = (early \/ rearm_due \/ hold_read)
         [] OTHER ->
              /\ dirty' = owed
              /\ UNCHANGED <<pending, early, guess_due>>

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
    /\ ~hold /\ ~pinned /\ q = "idle" /\ dirty /\ HeldFirst
    /\ IF own_bg
         THEN SettleWithoutAsking
         ELSE /\ q' = "fence" /\ reread' = FALSE /\ hold_read' = FALSE
              /\ toTerm' = Append(toTerm, Fence)
              /\ UNCHANGED <<bg_reply, dirty, notif, pending, guess_due>>
    /\ UNCHANGED <<term_light, notif_on, toFx, hold, rearm_due, shown,
                   wrote_in_hold, switches, flips, holds, last_report, stale_settle, answers, early, bg_vars,
                   fb_vars>>

LoopQuery ==
    /\ ~hold /\ ~pinned /\ q = "ready" /\ HeldFirst
    /\ IF own_bg
         THEN SettleWithoutAsking
         ELSE /\ q' = "bg" /\ bg_reply' = "none" /\ dirty' = FALSE
              \* The query reads the terminal now, also for a switch a hold made
              \* wait since the fence went out.
              /\ toTerm' = toTerm \o <<Query, Fence>> /\ hold_read' = FALSE
              /\ UNCHANGED <<notif, reread, pending, guess_due>>
    /\ UNCHANGED <<term_light, notif_on, toFx, hold, rearm_due, shown,
                   wrote_in_hold, switches, flips, holds, last_report, stale_settle, answers, early, bg_vars,
                   fb_vars>>

\* Sync DEC 1004 focus reporting when entering fallback mode (or during a hold
\* in the planted focus_in_hold mutant).
LoopFocus ==
    /\ FallbackEnabled
    /\ (Variant = "focus_in_hold" \/ ~hold)
    /\ focus_on # WantsFocus
    /\ focus_on' = WantsFocus
    /\ wrote_in_hold' = (wrote_in_hold \/ hold)
    /\ UNCHANGED <<term_light, notif_on, toTerm, toFx, hold, q, bg_reply, dirty, notif, reread, rearm_due,
                   pending, shown, last_report, stale_settle, answers, early, guess_due,
                   switches, flips, holds, bg_vars, hold_read,
                   cap_vars, scheme_fenced, soliciting, rearm_seen, pinned, fallback_due, fallbacks, timeouts>>

\* A focus-in, prompt submit, or periodic timer queues a 1-step OSC 11 check.
FallbackTrigger ==
    /\ FallbackActive /\ fallbacks < MaxFallbacks /\ ~fallback_due
    /\ (Variant = "two_fences" \/ q = "idle")
    /\ fallback_due' = TRUE
    /\ fallbacks' = fallbacks + 1
    /\ UNCHANGED <<term_light, notif_on, toTerm, toFx, hold, q, bg_reply, dirty, notif, reread, rearm_due,
                   pending, shown, wrote_in_hold, last_report, stale_settle, answers, early, guess_due,
                   switches, flips, holds, bg_vars, hold_read,
                   cap_vars, scheme_fenced, soliciting, rearm_seen, pinned, focus_on, timeouts>>

LoopFallback ==
    /\ FallbackEnabled /\ ~hold /\ ~pinned /\ fallback_due /\ ~own_bg /\ HeldFirst
    /\ (Variant = "two_fences" \/ q = "idle")
    /\ fallback_due' = FALSE
    /\ q' = "bg" /\ bg_reply' = "none"
    /\ scheme_fenced' = FALSE /\ soliciting' = FALSE
    /\ toTerm' = toTerm \o <<Query, Fence>>
    /\ UNCHANGED <<term_light, notif_on, toFx, hold, dirty, notif, reread, rearm_due, pending, shown,
                   wrote_in_hold, last_report, stale_settle, answers, early, guess_due,
                   switches, flips, holds, bg_vars, hold_read,
                   cap_vars, rearm_seen, pinned, focus_on, fallbacks, timeouts>>

\* A read of the terminal's own background is owed and its query is not out
\* yet (theme_monitor.zig keepsTerminalBackground). A mark set while a query
\* is out owes a second read: FxRead drops that query's reply for it, and the
\* loop asks again.
ReadWaitsToAsk ==
    ~pinned /\ (
        \/ q \in {"fence", "ready"}
        \/ (dirty \/ fallback_due) /\ (q = "idle" \/ (q \in {"bg", "scheme"} /\ Variant # "paint_over_owed_read"))
    )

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
                   guess_due, term_own, own_at_switch, reports, hold_read, fb_vars>>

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
    /\ dirty' = (IF pinned THEN dirty ELSE TRUE)
    /\ reread' = (IF pinned THEN reread ELSE TRUE)
    /\ q' = (IF q = "report" THEN "idle" ELSE q)
    /\ UNCHANGED <<term_light, notif_on, toFx, hold, bg_reply, notif, rearm_due, pending, shown,
                   switches, flips, holds, last_report, stale_settle, answers, early, guess_due,
                   term_own, reports, hold_read, fb_vars>>

LoopApply ==
    /\ pending # "none"
    /\ shown' = (IF pinned THEN shown ELSE pending) /\ pending' = "none"
    /\ UNCHANGED <<term_light, notif_on, toTerm, toFx, hold, q, bg_reply, dirty, notif, reread, rearm_due,
                   wrote_in_hold, switches, flips, holds, last_report, stale_settle, answers, early, guess_due,
                   bg_vars, hold_read, fb_vars>>

\* The read's deadline passes with no reply, or, for a read that asked
\* nothing, with no report yet: everything on the wire has come, as the
\* deadline is long next to a terminal's answer. The report that waits
\* settles, else the guess a switch left, which COLORFGBG gives and can be wrong.
Deadline ==
    /\ q \in {"bg", "report"} /\ bg_reply = "none" /\ toTerm = <<>> /\ toFx = <<>>
    /\ q' = "idle"
    /\ scheme_fenced' = FALSE /\ soliciting' = FALSE
    /\ SettleUnanswered
    /\ UNCHANGED <<term_light, notif_on, toTerm, toFx, hold, bg_reply, reread, rearm_due, shown,
                   wrote_in_hold, switches, flips, holds, last_report, stale_settle, answers, bg_vars, hold_read,
                   cap_vars, rearm_seen, pinned, focus_on, fallback_due, fallbacks, timeouts>>

\* A fenced probe times out without its DA1 fence (RTT past 1,000 ms or DA1
\* dropped in a paste suffix). Capabilities stay unknown rather than flipping
\* to unsupported.
Timeout ==
    /\ FallbackEnabled /\ timeouts < MaxFallbacks /\ q \in {"bg", "scheme", "fence"}
    /\ timeouts' = timeouts + 1
    /\ toTerm' = KeepKinds(toTerm, {"rearm", "ownbg", "giveback"})
    /\ toFx' = KeepKinds(toFx, {"report", "sol_report"})
    /\ q' = "idle" /\ bg_reply' = "none"
    /\ scheme_fenced' = FALSE /\ soliciting' = FALSE /\ rearm_seen' = "none"
    /\ IF Variant = "timeout_marks_unsupported"
         THEN /\ cap_osc11' = (IF q = "bg" /\ cap_osc11 = "unknown" THEN "unsupported" ELSE cap_osc11)
              /\ cap_scheme' = (IF scheme_fenced /\ cap_scheme = "unknown" THEN "unsupported" ELSE cap_scheme)
              /\ timeout_marked' = (timeout_marked
                                    \/ (q = "bg" /\ cap_osc11 = "unknown")
                                    \/ (scheme_fenced /\ cap_scheme = "unknown"))
              /\ focus_on' = (IF q = "bg" /\ cap_osc11 = "unknown" THEN FALSE ELSE focus_on)
         ELSE UNCHANGED <<cap_vars, focus_on>>
    /\ IF q \in {"bg", "scheme"}
         THEN SettleUnanswered
         ELSE /\ dirty' = (hold_read /\ Variant # "clear_dirty_with_no_guess")
              /\ notif' = "none" /\ guess_due' = FALSE
              /\ UNCHANGED <<pending, early>>
    /\ UNCHANGED <<term_light, notif_on, hold, reread, rearm_due, shown, wrote_in_hold,
                   switches, flips, holds, last_report, stale_settle, answers, bg_vars, hold_read,
                   pinned, fallback_due, fallbacks>>

\* A hold starts with nothing on the wire, so every reply it could catch is
\* one that fx wrote during it.
HoldStart ==
    /\ ~hold /\ holds < MaxHolds /\ toTerm = <<>> /\ toFx = <<>>
    /\ hold' = TRUE /\ holds' = holds + 1
    /\ UNCHANGED <<term_light, notif_on, toTerm, toFx, q, bg_reply, dirty, notif, reread, rearm_due,
                   pending, shown, wrote_in_hold, switches, flips, last_report, stale_settle, answers, early, guess_due,
                   bg_vars, hold_read, fb_vars>>

HoldEnd ==
    /\ hold /\ hold' = FALSE
    /\ focus_on' = (IF ~FallbackEnabled \/ WantsFocus \/ Variant = "focus_leaks_on_pin"
                    THEN focus_on ELSE FALSE)
    /\ UNCHANGED <<term_light, notif_on, toTerm, toFx, q, bg_reply, dirty, notif, reread, rearm_due,
                   pending, shown, wrote_in_hold, switches, flips, holds, last_report, stale_settle, answers, early, guess_due,
                   bg_vars, hold_read,
                   cap_vars, scheme_fenced, soliciting, rearm_seen, pinned, fallback_due, fallbacks, timeouts>>

FxRead ==
    /\ ~hold /\ toFx # <<>>
    /\ toFx' = Tail(toFx)
    /\ LET r == Head(toFx) IN
         CASE r.k = "reply" ->
                /\ bg_reply' = (IF q = "bg" THEN r.m ELSE bg_reply)
                /\ cap_osc11' = (IF FallbackEnabled THEN "supported" ELSE cap_osc11)
                /\ soliciting' = (IF q = "bg" THEN FALSE ELSE soliciting)
                /\ UNCHANGED <<q, dirty, notif, pending, last_report, stale_settle, guess_due, hold_read, early,
                               cap_scheme, timeout_marked, scheme_fenced, focus_on, fallback_due>>
           [] r.k = "fence" /\ q = "fence" ->
                /\ q' = (IF pinned THEN "idle" ELSE "ready")
                /\ UNCHANGED <<bg_reply, dirty, notif, pending, last_report, stale_settle, guess_due, hold_read, early,
                               cap_vars, scheme_fenced, soliciting, focus_on, fallback_due>>
           [] r.k = "fence" /\ q = "bg" /\ bg_reply # "none" ->
                /\ q' = "idle" /\ bg_reply' = "none" /\ UNCHANGED <<last_report, early, timeout_marked, cap_osc11, focus_on>>
                /\ cap_scheme' = (IF FallbackEnabled /\ scheme_fenced /\ cap_scheme = "unknown"
                                  THEN "unsupported" ELSE cap_scheme)
                /\ scheme_fenced' = FALSE /\ soliciting' = FALSE
                /\ CASE pinned ->
                          /\ fallback_due' = FALSE
                          /\ UNCHANGED <<dirty, notif, pending, stale_settle, guess_due, hold_read>>
                     [] Variant = "solicited_drops_bg" /\ notif # "none" /\ notif # bg_reply ->
                          /\ pending' = notif /\ notif' = "none" /\ guess_due' = FALSE
                          /\ dirty' = FALSE /\ hold_read' = FALSE /\ fallback_due' = FALSE
                          /\ UNCHANGED stale_settle
                     [] dirty /\ notif # bg_reply ->
                          \* A newer report, or a read owed since, wins over the reply.
                          /\ UNCHANGED <<dirty, notif, pending, stale_settle, guess_due, hold_read, fallback_due>>
                     [] OTHER ->
                          /\ pending' = bg_reply /\ notif' = "none" /\ guess_due' = FALSE
                          /\ dirty' = (IF Variant = "keep_dirty_after_same" THEN dirty ELSE FALSE)
                          /\ fallback_due' = FALSE
                          /\ hold_read' = FALSE
                          /\ stale_settle' = (stale_settle \/ last_report \notin {"none", bg_reply})
           [] r.k = "fence" /\ q = "bg" /\ bg_reply = "none" ->
                \* Bare DA1 closes the OSC 11 probe immediately without waiting for the deadline.
                /\ q' = "idle" /\ bg_reply' = "none"
                /\ cap_osc11' = (IF FallbackEnabled THEN "unsupported" ELSE cap_osc11)
                /\ cap_scheme' = (IF FallbackEnabled /\ scheme_fenced /\ cap_scheme = "unknown"
                                  THEN "unsupported" ELSE cap_scheme)
                /\ focus_on' = (IF FallbackEnabled THEN FALSE ELSE focus_on)
                /\ scheme_fenced' = FALSE /\ soliciting' = FALSE
                /\ SettleUnanswered
                /\ UNCHANGED <<last_report, stale_settle, hold_read, timeout_marked, fallback_due>>
           [] r.k = "fence" /\ q = "scheme" ->
                /\ q' = "idle" /\ bg_reply' = "none"
                /\ cap_scheme' = (IF FallbackEnabled /\ scheme_fenced /\ cap_scheme = "unknown"
                                  THEN "unsupported" ELSE cap_scheme)
                /\ scheme_fenced' = FALSE /\ soliciting' = FALSE
                /\ IF ~pinned /\ ~own_bg /\ (dirty \/ hold_read \/ fallback_due)
                     THEN UNCHANGED <<dirty, notif, pending, guess_due, early>>
                     ELSE SettleUnanswered
                /\ UNCHANGED <<last_report, stale_settle, hold_read, cap_osc11, timeout_marked, focus_on, fallback_due>>
           [] r.k \in {"report", "sol_report"} ->
                /\ cap_scheme' = (IF FallbackEnabled THEN "supported" ELSE cap_scheme)
                /\ focus_on' = (IF FallbackEnabled THEN FALSE ELSE focus_on)
                /\ fallback_due' = (IF FallbackEnabled THEN FALSE ELSE fallback_due)
                /\ CASE pinned ->
                          /\ soliciting' = FALSE
                          /\ UNCHANGED <<q, bg_reply, dirty, notif, pending, last_report>>
                     [] q = "bg" /\ soliciting ->
                          \* First report in a combined probe is solicited: keep as fallback
                          \* without marking dirty or overwriting last_report.
                          /\ soliciting' = FALSE
                          /\ notif' = r.m
                          /\ UNCHANGED <<q, bg_reply, dirty, pending, last_report>>
                     [] OTHER ->
                          \* fx cannot distinguish "sol_report" from "report" on the wire,
                          \* so protocol state updates identically; ghost last_report only
                          \* records reports that reflect a terminal background mode.
                          /\ soliciting' = soliciting
                          /\ last_report' = (IF r.k = "report" THEN r.m ELSE last_report)
                          \* A report of the waiting update's mode leaves it.
                          /\ IF pending = r.m
                               THEN UNCHANGED <<q, bg_reply, dirty, notif, pending>>
                               ELSE /\ pending' = "none"
                                    /\ notif' = r.m /\ dirty' = TRUE
                                    /\ UNCHANGED <<q, bg_reply>>
                /\ UNCHANGED <<stale_settle, guess_due, hold_read, early, cap_osc11, timeout_marked, scheme_fenced>>
           [] OTHER -> UNCHANGED <<q, bg_reply, dirty, notif, pending, last_report, stale_settle, guess_due, hold_read, early,
                                   cap_vars, scheme_fenced, soliciting, focus_on, fallback_due>>
    /\ UNCHANGED <<term_light, notif_on, toTerm, hold, reread, rearm_due, shown, wrote_in_hold,
                   switches, flips, holds, answers, bg_vars, rearm_seen, pinned, fallbacks, timeouts>>

---------------------------------------------------------------------------
\* The terminal

TermRead ==
    /\ toTerm # <<>>
    /\ toTerm' = Tail(toTerm)
    /\ LET m == Head(toTerm)
           nextIsQuery == Tail(toTerm) # <<>> /\ Head(Tail(toTerm)).k = "query"
       IN
         CASE m.k = "query" /\ ~answers ->
                /\ rearm_seen' = "none"
                /\ UNCHANGED <<toFx, notif_on, term_own>>
           [] m.k = "query" /\ term_own ->
                \* It shows fx's background, and a theme's can be of either mode.
                /\ rearm_seen' = "none"
                /\ \E answer \in Modes :
                     /\ toFx' = Append(toFx, Answer("reply", answer)) /\ UNCHANGED <<notif_on, term_own>>
           [] m.k = "query" ->
                \* A query in the same combined write cannot return a mode strictly
                \* older than what Rearm observed just before it.
                /\ rearm_seen' = "none"
                /\ \E answer \in (IF rearm_seen # "none" THEN {rearm_seen, Mode(term_light)}
                                  ELSE {m.old, Mode(term_light)}) :
                     /\ toFx' = Append(toFx, Answer("reply", answer)) /\ UNCHANGED <<notif_on, term_own>>
           [] m.k = "fence" ->
                /\ rearm_seen' = "none"
                /\ toFx' = Append(toFx, Answer("fence", "none")) /\ UNCHANGED <<notif_on, term_own>>
           [] m.k = "ownbg" ->
                /\ term_own' = TRUE /\ UNCHANGED <<toFx, notif_on, rearm_seen>>
           [] m.k = "giveback" ->
                /\ term_own' = FALSE /\ UNCHANGED <<toFx, notif_on, rearm_seen>>
           [] OTHER ->
                \* The request turns the notifications on, also in a terminal
                \* that never sends a report. When a combined OSC 11 query follows
                \* on a terminal that answers OSC 11, a single-theme terminal may
                \* report an opposite solicited mode (gated on answers and no prior
                \* unread report so OSC 11 still settles the true background).
                /\ notif_on' = TRUE /\ UNCHANGED term_own
                /\ rearm_seen' = (IF nextIsQuery THEN Mode(term_light) ELSE rearm_seen)
                /\ IF reports
                     THEN LET allowOpposite ==
                                  /\ FallbackEnabled /\ answers /\ ~term_own /\ nextIsQuery
                                  /\ flips = 0
                                  /\ CountKind(toFx, "report") + CountKind(toFx, "sol_report") = 0
                          IN \E rep \in (IF allowOpposite THEN Modes ELSE {Mode(term_light)}) :
                               toFx' = Append(toFx, Answer(
                                   IF rep = Mode(term_light) THEN "report" ELSE "sol_report",
                                   rep))
                     ELSE toFx' = toFx
    /\ UNCHANGED <<term_light, hold, q, bg_reply, dirty, notif, reread, rearm_due, pending, shown,
                   wrote_in_hold, switches, flips, holds, last_report, stale_settle, answers, early, guess_due,
                   own_bg, own_at_switch, reports, bgs, hold_read,
                   cap_vars, scheme_fenced, soliciting, pinned, focus_on, fallback_due, fallbacks, timeouts>>

TermFlip ==
    /\ flips < MaxFlips
    /\ flips' = flips + 1
    /\ term_light' = ~term_light
    /\ toFx' = (IF notif_on /\ reports THEN Append(toFx, Answer("report", Mode(~term_light))) ELSE toFx)
    /\ UNCHANGED <<notif_on, toTerm, hold, q, bg_reply, dirty, notif, reread, rearm_due, pending, shown,
                   wrote_in_hold, switches, holds, last_report, stale_settle, answers, early, guess_due,
                   bg_vars, hold_read, fb_vars>>

Next ==
    \/ SwitchOut \/ PinEnter \/ LoopHeld \/ LoopFence \/ LoopQuery
    \/ LoopFocus \/ FallbackTrigger \/ LoopFallback
    \/ LoopApply \/ Deadline \/ Timeout
    \/ FrameBg \/ GiveBack
    \/ HoldStart \/ HoldEnd
    \/ FxRead \/ TermRead \/ TermFlip

Spec == Init /\ [][Next]_vars

---------------------------------------------------------------------------
\* Rules

Quiet ==
    /\ ~hold /\ toTerm = <<>> /\ toFx = <<>> /\ q = "idle"
    /\ ~dirty /\ ~fallback_due /\ pending = "none" /\ ~rearm_due

\* fx writes no theme byte while a hold holds its input (RULES.md R3.8).
WritesHeld == ~wrote_in_hold

\* What a switch held is sent once the hold ends: with nothing left to do,
\* the terminal has turned its reports on.
HeldSent == (Quiet /\ ~pinned /\ switches > 0) => notif_on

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
ReadDone == (Quiet /\ ~pinned) => ~hold_read

\* With nothing left to do and the reports on, fx shows the terminal's mode.
Follows == (Quiet /\ ~pinned /\ timeouts = 0 /\ notif_on /\ reports /\ shown # "none") => shown = Mode(term_light)

\* A switch reads the terminal's own background, also when a hold made it
\* wait: with nothing left to do, fx shows the mode of a terminal that
\* answers the query and has not changed, with no report and no guess
\* needed. Only a switch that came while the terminal already showed fx's
\* background, so that fx could ask nothing, may end on the guess.
ReadsTerminal ==
    (Quiet /\ ~pinned /\ timeouts = 0 /\ answers /\ flips = 0 /\ switches > 0 /\ ~own_at_switch)
        => shown = Mode(term_light)

\* At most one DA1 fence is in flight between fx and the terminal.
AtMostOneFenceInFlight == CountKind(toTerm, "fence") + CountKind(toFx, "fence") <= 1

\* Discovered capabilities never contradict the terminal's true behavior.
CapabilitiesSound ==
    /\ (cap_scheme = "supported") => reports
    /\ (cap_scheme = "unsupported") => ~reports
    /\ (cap_osc11 = "supported") => answers
    /\ (cap_osc11 = "unsupported") => ~answers

\* A probe timeout leaves unknown capabilities unknown.
TimeoutNeverMarksUnsupported == ~timeout_marked

\* Outside an input hold, focus reporting stays enabled only in fallback mode.
FocusOnlyInFallback == (~hold /\ focus_on) => WantsFocus

\* Fallback probes are queued only while fallback mode is active and unpinned.
NoIdleSpam == fallback_due => (FallbackEnabled /\ ~pinned /\ cap_scheme = "unsupported" /\ cap_osc11 = "supported")
==============================================================================
