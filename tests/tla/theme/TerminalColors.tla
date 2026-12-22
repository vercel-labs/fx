---------------------------- MODULE TerminalColors ----------------------------
(***************************************************************************)
(* The terminal's background while fx shows a theme that sets one, with   *)
(* the terminal as a second actor.                                         *)
(*                                                                         *)
(* fx sets the background with OSC 11 and gives it back with OSC 111. The  *)
(* bytes fx writes reach the terminal in order (toTerm), and its replies   *)
(* reach fx in order (toFx), so a reply to a query that fx wrote before    *)
(* its own background describes the terminal's own, and a reply to one     *)
(* written after it is fx's echo, whenever fx reads it.                    *)
(*                                                                         *)
(* Code (src/):                                                            *)
(*   Frame        ui/render_engine/terminal_diff.zig writeThemeBackground: *)
(*                a frame sends the theme's background when the shadow     *)
(*                (core/terminal/engine.zig default_background) says the   *)
(*                terminal has another, and OSC 111 for a theme without.   *)
(*   Exit         core/app/app_lifecycle.zig normal and abnormal restore,  *)
(*                ui/ask_presentation.zig restoreTerminal at fx ask's end, *)
(*                and giveBackTerminal on its close signals (SIGTERM,      *)
(*                SIGHUP; core/cli/cli_ask.zig closeFinish).               *)
(*   Suspend      app_lifecycle.zig suspendTerminalForJobControl, and fx   *)
(*                ask's SIGTSTP handler (ask_presentation.zig giveback);   *)
(*                the shadow forgets what fx set, so the resume frame sets *)
(*                it again.                                                *)
(*   Ris          fx's own RIS (ESC c), as on a redraw that resets the     *)
(*                terminal. xterm, tmux, VTE, and kitty keep fx's color    *)
(*                over it and others drop it, so the frame sets the        *)
(*                theme's color again or gives back the one fx set         *)
(*                (terminal_diff.zig colorAfterReset).                     *)
(*   FxRead       ui/terminal/theme_monitor.zig: a color-scheme report     *)
(*                (DEC 2031) and the OSC 11 reply to fx's query.           *)
(*   ReadOnSwitch core/app/app_render_runtime.zig watchTerminalMode: a     *)
(*                switch out of a pin looks at the shadow and writes its   *)
(*                background query before its frame, and COLORFGBG's       *)
(*                guess waits for the answer (theme_monitor.zig            *)
(*                startBackgroundRead; FxGuessDeadline).                   *)
(*   FxGiveUp     theme_monitor.zig poll and failQuery: a query the        *)
(*                terminal never answered, as tmux does when it does not   *)
(*                know the outer terminal's background, ends at its        *)
(*                deadline (settleNotificationFallback).                   *)
(*   Observe      main.zig collectThemeFacts: fx reads the shadow before   *)
(*                it decides on a report, and reads the terminal's own     *)
(*                background again once it gave its own back.              *)
(*   kind         "app" reports its own appearance, as the fx app's        *)
(*                Ghostty does; "tmux" derives every report from the       *)
(*                pane's background, fx's OSC 11 included, so fx drops     *)
(*                reports there while it holds its background.             *)
(*   ProgramMode  core/shared/theme.zig backgroundLight: COLORFGBG for the *)
(*                programs fx's agent starts.                              *)
(*   FillBase     ui/render.zig applyTheme: the background the message     *)
(*                fill tints.                                              *)
(*                                                                         *)
(* Kill -9 leaves the terminal with fx's color until its next reset; no    *)
(* rule covers it, as fx runs no code then.                                *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS
    ResetOnSwitch,   \* a frame sends OSC 111 for a theme without a background
    ResetOnExit,     \* every controlled exit writes OSC 111
    ResetOnSuspend,  \* the suspend restore writes OSC 111
    ForgetOnSuspend, \* the suspend clears the shadow's record, so resume sets it again
    QueryWhileOwned, \* fx asks the terminal's background (OSC 11 ?) while it holds its own
    TagAt,           \* "none": take every reply; "send": drop a reply to a query sent
                     \* while fx held its background; "reply": drop it only when fx holds
                     \* its background as the reply arrives
    ModeFromTheme,   \* COLORFGBG and the message fill follow the theme's background
    StartUnknown,    \* the startup probe may get no answer, so fx guesses dark
    DropReportsInTmux, \* inside tmux, while fx holds its background, fx drops
                     \* color-scheme reports and does not rearm
    ReadOnRelease,   \* when fx gives its background back, it reads the terminal's
                     \* own again (fence and OSC 11)
    ResetAfterRis,   \* a RIS frame to a theme without a background gives back the one
                     \* fx set, for a terminal that keeps it over RIS
    EchoWaits,       \* inside tmux, while fx holds its background, a report waits as
                     \* the mode of the query in flight, and the query's deadline
                     \* settles it, as the monitor did before it dropped the report
    DeadlineAfterRelease, \* also check a query's deadline after fx gave its background
                     \* back: an echo tmux sent before that reads as the terminal's
                     \* report, which no design here can tell apart (open)
    Kinds,           \* the terminals to check: "app" reports its own appearance, as
                     \* the fx app's Ghostty does; "tmux" derives every report from
                     \* the pane's background, which fx's OSC 11 changes; "poll"
                     \* ignores DEC 2031 and uses OSC 11 polling with DEC 1004 focus
                     \* reporting, as Terminal.app does
    Faults,          \* allow kill -9, suspend, fx's own RIS, and a query the terminal
                     \* never answers
    PreviewOn,       \* the /theme list shows the highlighted theme on screen before a choice
    PreviewEndRestores, \* the end of a preview gives the screen the setting's theme again
    SwitchRead,      \* "now": a switch out of a pin writes its background query before
                     \* its frame; "deferred": the loop asks after the frame
    RestoreModesOnRis, \* a RIS frame re-enables focus reporting inside the same write
    DisableFocusOnExit, \* every controlled exit and suspend writes DEC 1004l
    ResetWorks,      \* OSC 111 resets the terminal's background (TRUE for BEL; FALSE models
                     \* Terminal.app ignoring ST-terminated OSC 111)
    MaxSwitches, MaxFlips, MaxRearms

Colors == {"c1", "c2"}
ThemeLight == [c \in Colors |-> c = "c2"]
Names == {"plain", "pair", "solo"}

\* "plain" sets no background; "pair" has a dark variant on c1 and a light
\* variant on c2, as xmas-dark.json and xmas-light.json; "solo" is one dark
\* file on c1, as xmas.json, which loads in a light terminal too because it
\* brings its own background (src/core/themes/source.zig resolveFromDir).
Resolve(n, light) ==
    CASE n = "plain" -> "none"
      [] n = "pair" -> (IF light THEN "c2" ELSE "c1")
      [] OTHER -> "c1"

Msg(k, c, owned) == [k |-> k, c |-> c, owned |-> owned]
Reply(k, v, light, owned) == [k |-> k, v |-> v, light |-> light, owned |-> owned]

VARIABLES
    kind,        \* the terminal: "app" or "tmux"
    was_owned,   \* whether the shadow held fx's background when fx last looked
    notif_echo,  \* the waiting report came from fx's own background
    fx,          \* "running", "suspended", "exited", or "killed"
    name,        \* the theme setting
    preview,     \* the theme the /theme list shows on screen, or "none"
    want,        \* the background the shown theme sets, or "none"
    shadow,      \* what fx's committed frames gave the terminal, or "none"
    term_bg,     \* the terminal's background: "own" or a color fx set
    term_light,  \* the terminal's own mode
    toTerm,      \* bytes fx wrote that the terminal has not read
    toFx,        \* replies the terminal sent that fx has not read
    noted_known, \* fx knows the terminal's mode
    noted_light, \* the terminal's mode, as fx last learned it
    noted_bg,    \* the background fx last read: "own" or, when wrong, a color fx set
    notif,       \* a color-scheme report waiting for its OSC 11 reply: "none", or its mode
    lost,        \* 0; 1 once the terminal read an OSC 11 query it never answers;
                 \* 2 once that query's deadline passed
    guess,       \* COLORFGBG's mode, waiting for the read a switch out of a pin
                 \* started: "none", "dark", or "light"
    read_due,    \* a "deferred" switch left its read to the loop
    early,       \* a guess settled while the terminal could still answer
    focus_on,    \* fx expects DEC 1004 focus reporting to be enabled (poll kind only)
    term_focus,  \* the terminal currently has DEC 1004 focus reporting enabled
    switches, flips, rearms, faults

focus_vars == <<focus_on, term_focus>>

vars == <<kind, was_owned, notif_echo, fx, name, preview, want, shadow, term_bg, term_light, toTerm, toFx,
          noted_known, noted_light, noted_bg, notif, lost, guess, read_due, early, focus_vars, switches, flips,
          rearms, faults>>

Owned == shadow # "none"

Query == Msg("query", "none", Owned)

\* The mode a report gives: tmux reads the pane's background, fx's color
\* included; the app reports its own appearance.
Scheme(bg) == IF kind = "tmux" /\ bg # "own" THEN ThemeLight[bg] ELSE term_light
ReportSource(bg) == IF kind = "tmux" THEN bg ELSE "own"
DropsReports == DropReportsInTmux /\ kind = "tmux" /\ Owned

\* fx's guess when nothing said: dark.
GuessLight == noted_known /\ noted_light

\* The theme on screen: the one the /theme list previews, else the setting's.
Shown == IF preview # "none" THEN preview ELSE name

TypeOK ==
    /\ fx \in {"running", "suspended", "exited", "killed"}
    /\ name \in Names
    /\ preview \in Names \cup {"none"}
    /\ want \in Colors \cup {"none"}
    /\ shadow \in Colors \cup {"none"}
    /\ term_bg \in Colors \cup {"own"}
    /\ term_light \in BOOLEAN
    /\ noted_known \in BOOLEAN /\ noted_light \in BOOLEAN
    /\ noted_bg \in Colors \cup {"own", "unknown"}
    /\ notif \in {"none", "dark", "light"}
    /\ lost \in 0..2
    /\ kind \in {"app", "tmux", "poll"} /\ was_owned \in BOOLEAN /\ notif_echo \in BOOLEAN
    /\ guess \in {"none", "dark", "light"} /\ read_due \in BOOLEAN /\ early \in BOOLEAN
    /\ focus_on \in BOOLEAN /\ term_focus \in BOOLEAN

Init ==
    /\ kind \in Kinds
    /\ was_owned = FALSE
    /\ notif_echo = FALSE
    /\ fx = "running"
    /\ term_light \in BOOLEAN
    /\ term_bg = "own"
    /\ focus_on = (kind = "poll")
    /\ term_focus = (kind = "poll")
    \* The startup probe runs before fx writes any color, so it reads the
    \* terminal's own background (theme_detection.zig detectTheme).
    /\ noted_known \in (IF StartUnknown THEN BOOLEAN ELSE {TRUE})
    /\ noted_light = (noted_known /\ term_light)
    /\ noted_bg = (IF noted_known THEN "own" ELSE "unknown")
    /\ name \in Names
    /\ preview = "none"
    /\ want = Resolve(name, noted_known /\ term_light)
    /\ shadow = "none"
    /\ toTerm = <<>> /\ toFx = <<>>
    /\ notif = "none"
    /\ lost = 0
    /\ guess = "none" /\ read_due = FALSE /\ early = FALSE
    /\ switches = 0 /\ flips = 0 /\ rearms = 0 /\ faults = 0

---------------------------------------------------------------------------
\* fx

\* A pin ("light", "dark", or "off") sets no background, so it is "plain"
\* here, and a launch with one never learns the terminal's mode.
LeavesPin == name = "plain" /\ ~noted_known

\* A switch out of a pin reads the terminal's mode, and COLORFGBG's guess, of
\* either mode, waits for its answer (theme_monitor.zig startBackgroundRead).
\* "now": fx looks at the shadow and writes the query at once, before the
\* switch's frame can give the terminal a theme's background, so the reply
\* is the terminal's own; while the shadow holds fx's background it asks
\* nothing. "deferred": the loop asks later (FxAskDeferred).
ReadOnSwitch ==
    /\ guess' \in {"dark", "light"}
    /\ IF SwitchRead = "now"
         THEN /\ was_owned' = Owned
              /\ read_due' = FALSE
              /\ toTerm' = toTerm
                               \o (IF DropsReports THEN <<>> ELSE <<Msg("scheme_query", "none", FALSE)>>)
                               \o (IF Owned THEN <<>> ELSE <<Query>>)
         ELSE /\ was_owned' = was_owned
              /\ read_due' = TRUE
              /\ toTerm' = IF DropsReports THEN toTerm ELSE Append(toTerm, Msg("scheme_query", "none", FALSE))

Switch(n) ==
    /\ fx = "running" /\ switches < MaxSwitches
    /\ name' = n
    /\ preview' = "none"
    /\ want' = Resolve(n, GuessLight)
    /\ switches' = switches + 1
    /\ IF LeavesPin THEN ReadOnSwitch ELSE UNCHANGED <<was_owned, toTerm, guess, read_due>>
    /\ UNCHANGED <<lost, kind, notif_echo, fx, shadow, term_bg, term_light, toFx,
                   noted_known, noted_light, noted_bg, notif, flips, rearms, faults, early, focus_vars>>

\* The /theme list shows theme n on screen without choosing it: frames give
\* the terminal n's background, fx reads nothing from the terminal, and the
\* setting stays (src/core/app/app_theme_preview_runtime.zig show). A move
\* to another row is one more Preview.
Preview(n) ==
    /\ PreviewOn /\ fx = "running" /\ switches < MaxSwitches
    /\ preview' = n
    /\ want' = Resolve(n, GuessLight)
    /\ switches' = switches + 1
    /\ UNCHANGED <<lost, kind, was_owned, notif_echo, fx, name, shadow, term_bg, term_light, toTerm, toFx,
                   noted_known, noted_light, noted_bg, notif, flips, rearms, faults, guess, read_due, early, focus_vars>>

\* Esc, an edit that hides the list, or a move back to the theme in use: the
\* screen shows the setting's theme again (stopShowing).
EndPreview ==
    /\ fx = "running" /\ preview # "none"
    /\ preview' = "none"
    /\ want' = IF PreviewEndRestores THEN Resolve(name, GuessLight) ELSE want
    /\ UNCHANGED <<lost, kind, was_owned, notif_echo, fx, name, shadow, term_bg, term_light, toTerm, toFx,
                   noted_known, noted_light, noted_bg, notif, switches, flips, rearms, faults, guess, read_due, early, focus_vars>>

\* A frame gives the terminal what the theme wants when the shadow says it
\* has another. A frame cut before the color is the same as no frame: the
\* shadow takes exactly the bytes the terminal took (shadowAfterCut).
Frame ==
    /\ fx = "running" /\ want # shadow
    /\ IF want = "none"
         THEN toTerm' = IF ResetOnSwitch THEN Append(toTerm, Msg("reset", "none", FALSE)) ELSE toTerm
         ELSE toTerm' = Append(toTerm, Msg("set", want, FALSE))
    /\ shadow' = want
    /\ UNCHANGED <<preview, lost, kind, was_owned, notif_echo, fx, name, want, term_bg, term_light, toFx,
                   noted_known, noted_light, noted_bg, notif, switches, flips, rearms, faults, guess, read_due, early, focus_vars>>

\* fx looks at the shadow before it asks the terminal anything
\* (main.zig collectThemeFacts). When its background is gone, it reads the
\* terminal's own again: the bytes go after the reset, so the reply is real.
Observe ==
    /\ fx = "running" /\ was_owned # Owned
    /\ was_owned' = Owned
    /\ toTerm' = IF was_owned /\ ReadOnRelease THEN Append(toTerm, Msg("query", "none", FALSE)) ELSE toTerm
    /\ UNCHANGED <<preview, lost, kind, notif_echo, fx, name, want, shadow, term_bg, term_light, toFx,
                   noted_known, noted_light, noted_bg, notif, switches, flips, rearms, faults, guess, read_due, early, focus_vars>>

\* fx learned the terminal's mode: the shown theme follows it.
Settle(light, bg) ==
    /\ noted_known' = TRUE
    /\ noted_light' = light
    /\ noted_bg' = bg
    /\ want' = Resolve(Shown, light)
    /\ notif' = "none"
    /\ notif_echo' = FALSE
    /\ guess' = "none"

\* fx decides on a report right after it looked at the shadow (Observe).
FxReadScheme ==
    /\ fx = "running" /\ was_owned = Owned /\ toFx # <<>> /\ Head(toFx).k = "scheme"
    /\ toFx' = Tail(toFx)
    /\ LET r == Head(toFx) IN
         CASE DropsReports /\ EchoWaits ->
                /\ notif' = IF r.light THEN "light" ELSE "dark"
                /\ notif_echo' = (r.v \in Colors)
                /\ toTerm' = toTerm
                /\ UNCHANGED <<preview, lost, kind, was_owned, fx, name, want, shadow, term_bg, term_light,
                               noted_known, noted_light, noted_bg, switches, flips, rearms,
                               faults, guess, read_due, early, focus_vars>>
           [] DropsReports ->
                \* tmux read fx's own color for this report, so it changes nothing.
                /\ toTerm' = toTerm
                /\ UNCHANGED <<preview, lost, kind, was_owned, notif_echo, fx, name, want, shadow, term_bg,
                               term_light, noted_known, noted_light, noted_bg, notif, switches,
                               flips, rearms, faults, guess, read_due, early, focus_vars>>
           [] Owned /\ ~QueryWhileOwned ->
                \* The terminal would answer with fx's own color, so fx takes
                \* the report's mode and asks nothing.
                /\ Settle(r.light, IF r.v \in Colors THEN r.v ELSE noted_bg)
                /\ toTerm' = toTerm
                /\ UNCHANGED <<preview, lost, kind, was_owned, fx, name, shadow, term_bg, term_light, switches,
                               flips, rearms, faults, read_due, early, focus_vars>>
           [] OTHER ->
                /\ notif' = IF r.light THEN "light" ELSE "dark"
                /\ notif_echo' = (r.v \in Colors)
                /\ toTerm' = Append(toTerm, Query)
                /\ UNCHANGED <<preview, lost, kind, was_owned, fx, name, want, shadow, term_bg, term_light,
                               noted_known, noted_light, noted_bg, switches, flips, rearms,
                               faults, guess, read_due, early, focus_vars>>

Echo(r) ==
    CASE TagAt = "send" -> r.owned
      [] TagAt = "reply" -> Owned
      [] OTHER -> FALSE

FxReadBackground ==
    /\ fx = "running" /\ toFx # <<>> /\ Head(toFx).k = "bg"
    /\ toFx' = Tail(toFx)
    /\ LET r == Head(toFx) IN
         IF Echo(r)
           THEN IF notif = "none"
                  THEN UNCHANGED <<preview, lost, kind, was_owned, notif_echo, fx, name, want, shadow, term_bg,
                                   term_light, toTerm, noted_known, noted_light, noted_bg, notif,
                                   switches, flips, rearms, faults, guess, read_due, early, focus_vars>>
                  \* A color stands for "read from fx's own background".
                  ELSE /\ Settle(notif = "light", IF notif_echo THEN "c1" ELSE noted_bg)
                       /\ UNCHANGED <<preview, lost, kind, was_owned, fx, name, shadow, term_bg, term_light,
                                      toTerm, switches, flips, rearms, faults, read_due, early, focus_vars>>
           ELSE /\ Settle(r.light, r.v)
                /\ UNCHANGED <<preview, lost, kind, was_owned, fx, name, shadow, term_bg, term_light, toTerm,
                               switches, flips, rearms, faults, read_due, early, focus_vars>>

\* A query the terminal never answers reaches its deadline once no bytes
\* wait unread (app_input_runtime.zig pollThemeMonitor), and the waiting
\* report settles. While reports are fx's own echo, the waiting one may be
\* too, so it is dropped, as at the report.
FxGiveUp ==
    /\ fx = "running" /\ was_owned = Owned /\ lost = 1 /\ toFx = <<>>
    /\ Owned \/ DeadlineAfterRelease
    /\ lost' = 2
    /\ IF notif = "none" \/ (DropsReports /\ ~EchoWaits)
         THEN /\ notif' = "none" /\ notif_echo' = FALSE
              /\ UNCHANGED <<preview, noted_known, noted_light, noted_bg, want, guess>>
         ELSE Settle(notif = "light", IF notif_echo THEN "c1" ELSE noted_bg)
    /\ UNCHANGED <<preview, kind, was_owned, fx, name, shadow, term_bg, term_light, toTerm, toFx,
                   switches, flips, rearms, faults, read_due, early, focus_vars>>

\* COLORFGBG's guess settles at its read's deadline, once the terminal has
\* nothing left to answer (theme_monitor.zig settleNotificationFallback).
FxGuessDeadline ==
    /\ fx = "running" /\ was_owned = Owned /\ guess # "none" /\ ~read_due /\ notif = "none"
    /\ toTerm = <<>> /\ toFx = <<>>
    /\ Settle(guess = "light", noted_bg)
    /\ UNCHANGED <<preview, lost, kind, was_owned, fx, name, shadow, term_bg, term_light, toTerm, toFx,
                   switches, flips, rearms, faults, read_due, early, focus_vars>>

\* The loop asks for the read a "deferred" switch left it, right after it
\* looked at the shadow (main.zig collectThemeFacts). By then the switch's
\* frame may have given the terminal fx's background, so fx asks nothing and
\* the guess settles at once, while the terminal may still answer.
FxAskDeferred ==
    /\ fx = "running" /\ read_due /\ was_owned = Owned
    /\ read_due' = FALSE
    /\ CASE ~Owned ->
              /\ toTerm' = Append(toTerm, Query)
              /\ UNCHANGED <<preview, noted_known, noted_light, noted_bg, want, notif, notif_echo, guess,
                             early>>
         [] guess # "none" ->
              /\ Settle(guess = "light", noted_bg)
              /\ early' = (toTerm # <<>> \/ toFx # <<>>)
              /\ toTerm' = toTerm
         [] OTHER ->
              UNCHANGED <<preview, toTerm, noted_known, noted_light, noted_bg, want, notif, notif_echo, guess,
                          early>>
    /\ UNCHANGED <<preview, lost, kind, was_owned, fx, name, shadow, term_bg, term_light, toFx,
                   switches, flips, rearms, faults, focus_vars>>

\* fx turns the color-scheme report on again and asks for it (CSI ?996n).
Rearm ==
    /\ kind # "poll" /\ fx = "running" /\ was_owned = Owned /\ rearms < MaxRearms /\ ~DropsReports
    /\ toTerm' = Append(toTerm, Msg("scheme_query", "none", FALSE))
    /\ rearms' = rearms + 1
    /\ UNCHANGED <<preview, lost, kind, was_owned, notif_echo, fx, name, want, shadow, term_bg, term_light,
                   toFx, noted_known, noted_light, noted_bg, notif, switches, flips, faults, guess, read_due, early, focus_vars>>

\* On a non-notifying terminal, focus-in, prompt submit, or the periodic timer
\* sends an OSC 11 probe while fx shows no background of its own.
PollFocus ==
    /\ kind = "poll" /\ fx = "running" /\ was_owned = Owned /\ ~Owned /\ rearms < MaxRearms
    /\ toTerm' = Append(toTerm, Query)
    /\ rearms' = rearms + 1
    /\ UNCHANGED <<preview, lost, kind, was_owned, notif_echo, fx, name, want, shadow, term_bg, term_light,
                   toFx, noted_known, noted_light, noted_bg, notif, switches, flips, faults, guess, read_due, early, focus_vars>>

Exit ==
    /\ fx = "running"
    /\ fx' = "exited"
    /\ focus_on' = FALSE
    /\ toTerm' = toTerm
                     \o (IF ResetOnExit THEN <<Msg("reset", "none", FALSE)>> ELSE <<>>)
                     \o (IF focus_on /\ DisableFocusOnExit THEN <<Msg("focus_off", "none", FALSE)>> ELSE <<>>)
    /\ UNCHANGED <<preview, lost, kind, was_owned, notif_echo, name, want, shadow, term_bg, term_light, toFx,
                   noted_known, noted_light, noted_bg, notif, switches, flips, rearms, faults, guess, read_due, early, term_focus>>

Kill ==
    /\ Faults /\ fx \in {"running", "suspended"}
    /\ fx' = "killed"
    /\ UNCHANGED <<preview, lost, kind, was_owned, notif_echo, name, want, shadow, term_bg, term_light, toTerm,
                   toFx, noted_known, noted_light, noted_bg, notif, switches, flips, rearms,
                   faults, guess, read_due, early, focus_vars>>

Suspend ==
    /\ Faults /\ fx = "running" /\ faults < 1
    /\ fx' = "suspended"
    /\ focus_on' = FALSE
    /\ toTerm' = toTerm
                     \o (IF ResetOnSuspend THEN <<Msg("reset", "none", FALSE)>> ELSE <<>>)
                     \o (IF focus_on /\ DisableFocusOnExit THEN <<Msg("focus_off", "none", FALSE)>> ELSE <<>>)
    /\ shadow' = IF ForgetOnSuspend THEN "none" ELSE shadow
    /\ faults' = faults + 1
    /\ UNCHANGED <<preview, lost, kind, was_owned, notif_echo, name, want, term_bg, term_light, toFx,
                   noted_known, noted_light, noted_bg, notif, switches, flips, rearms, guess, read_due, early, term_focus>>

\* Resume asks for the color scheme again, since the suspend turned the
\* report off and the terminal may have flipped meanwhile. On a poll terminal,
\* resume re-enables focus reporting and probes OSC 11 when unowned.
Resume ==
    /\ fx = "suspended"
    /\ fx' = "running"
    /\ focus_on' = (kind = "poll")
    /\ toTerm' = toTerm
                     \o (IF kind = "poll" THEN <<Msg("focus_on", "none", FALSE)>> ELSE <<>>)
                     \o (IF DropsReports THEN <<>>
                         ELSE IF kind = "poll" THEN (IF Owned THEN <<>> ELSE <<Query>>)
                         ELSE <<Msg("scheme_query", "none", FALSE)>>)
    /\ UNCHANGED <<preview, lost, kind, was_owned, notif_echo, name, want, shadow, term_bg, term_light, toFx,
                   noted_known, noted_light, noted_bg, notif, switches, flips, rearms, faults, guess, read_due, early, term_focus>>

\* fx's own RIS (ESC c) starts a frame, which then restores active theme modes
\* and sets the theme's background again in the same write, or gives back the
\* one fx set (terminal_diff.zig appendFrameReset, colorAfterReset).
AfterRis ==
    (IF focus_on /\ RestoreModesOnRis THEN <<Msg("focus_on", "none", FALSE)>> ELSE <<>>)
        \o (IF want # "none" THEN <<Msg("set", want, FALSE)>>
            ELSE IF ResetAfterRis /\ shadow # "none" THEN <<Msg("reset", "none", FALSE)>>
            ELSE <<>>)

Ris ==
    /\ Faults /\ fx = "running" /\ faults < 1
    /\ toTerm' = Append(toTerm, Msg("ris", "none", FALSE)) \o AfterRis
    /\ shadow' = want
    /\ faults' = faults + 1
    /\ UNCHANGED <<preview, lost, kind, was_owned, notif_echo, fx, name, want, term_bg, term_light, toFx,
                   noted_known, noted_light, noted_bg, notif, switches, flips, rearms, guess, read_due, early, focus_vars>>

---------------------------------------------------------------------------
\* The terminal

Report(bg) == Reply("scheme", ReportSource(bg), Scheme(bg), FALSE)

\* tmux tells a program with the report on when its pane's mode changes,
\* also when the program's own OSC 11 or OSC 111 changed it.
Notify(old_bg, new_bg) ==
    IF kind = "tmux" /\ fx = "running" /\ Scheme(old_bg) # Scheme(new_bg)
      THEN Append(toFx, Report(new_bg)) ELSE toFx

TermRead ==
    /\ toTerm # <<>>
    /\ toTerm' = Tail(toTerm)
    /\ LET m == Head(toTerm) IN
         CASE m.k = "set" ->
                /\ term_bg' = m.c /\ toFx' = Notify(term_bg, m.c)
                /\ UNCHANGED <<faults, lost, term_focus>>
           [] m.k = "reset" ->
                /\ LET nextBg == IF ResetWorks THEN "own" ELSE term_bg IN
                     /\ term_bg' = nextBg /\ toFx' = Notify(term_bg, nextBg)
                /\ UNCHANGED <<faults, lost, term_focus>>
           \* tmux keeps fx's color over RIS, as xterm, VTE, and kitty do; the fx
           \* app's terminal may drop it. RIS wipes DEC 1004 focus reporting.
           [] m.k = "ris" ->
                /\ faults' = faults /\ lost' = lost /\ term_focus' = FALSE
                /\ \E bg \in (IF kind = "tmux" THEN {term_bg} ELSE {term_bg, "own"}) :
                       /\ term_bg' = bg /\ toFx' = Notify(term_bg, bg)
           [] m.k = "query" ->
                /\ term_bg' = term_bg /\ term_focus' = term_focus
                /\ \/ /\ toFx' = Append(toFx, Reply("bg", term_bg,
                                                    IF term_bg = "own" THEN term_light ELSE ThemeLight[term_bg],
                                                    m.owned))
                      /\ faults' = faults /\ lost' = lost
                   \* tmux may never answer, as when it does not know the outer
                   \* terminal's background.
                   \/ /\ Faults /\ kind = "tmux" /\ faults < 1
                      /\ toFx' = toFx /\ faults' = faults + 1 /\ lost' = 1
           [] m.k = "scheme_query" ->
                /\ term_bg' = term_bg /\ term_focus' = term_focus
                /\ toFx' = IF kind = "poll" \/ fx \in {"exited", "killed"}
                             THEN toFx ELSE Append(toFx, Report(term_bg))
                /\ faults' = faults /\ lost' = lost
           [] m.k = "focus_on" ->
                /\ term_focus' = TRUE /\ UNCHANGED <<term_bg, toFx, faults, lost>>
           [] m.k = "focus_off" ->
                /\ term_focus' = FALSE /\ UNCHANGED <<term_bg, toFx, faults, lost>>
    /\ UNCHANGED <<preview, kind, was_owned, notif_echo, fx, name, want, shadow, term_light, noted_known,
                   noted_light, noted_bg, notif, switches, flips, rearms, guess, read_due, early, focus_on>>

\* The person flips the terminal between light and dark. While fx runs, the
\* report tells it; tmux tells only when the pane shows its own background;
\* a poll terminal sends no automatic report.
TermFlip ==
    /\ flips < MaxFlips
    /\ term_light' = ~term_light
    /\ toFx' = IF fx = "running" /\ (kind = "app" \/ (kind = "tmux" /\ term_bg = "own"))
                 THEN Append(toFx, Reply("scheme", "own", ~term_light, FALSE)) ELSE toFx
    /\ flips' = flips + 1
    /\ UNCHANGED <<preview, lost, kind, was_owned, notif_echo, fx, name, want, shadow, term_bg, toTerm,
                   noted_known, noted_light, noted_bg, notif, switches, rearms, faults, guess, read_due, early, focus_vars>>

Next ==
    \/ \E n \in Names : Switch(n)
    \/ \E n \in Names : Preview(n)
    \/ EndPreview
    \/ Frame \/ Observe \/ FxReadScheme \/ FxReadBackground \/ FxGiveUp \/ Rearm \/ PollFocus
    \/ FxGuessDeadline \/ FxAskDeferred
    \/ Exit \/ Kill \/ Suspend \/ Resume \/ Ris
    \/ TermRead \/ TermFlip

Spec == Init /\ [][Next]_vars

---------------------------------------------------------------------------
\* What the person sees

\* COLORFGBG for the agent's programs: "dark", "light", or "inherit" when fx
\* does not know and passes the inherited value on.
ProgramMode ==
    IF ModeFromTheme /\ want # "none" THEN (IF ThemeLight[want] THEN "light" ELSE "dark")
    ELSE IF noted_known THEN (IF noted_light THEN "light" ELSE "dark")
    ELSE "inherit"

ShownLight == IF want # "none" THEN ThemeLight[want] ELSE GuessLight

FillBase == IF ModeFromTheme /\ want # "none" THEN want ELSE noted_bg

Quiet == toTerm = <<>> /\ shadow = want

\* Every controlled exit, every suspend, and every switch to a theme without
\* a background gives the terminal its own background back.
GivesBack ==
    /\ (fx \in {"exited", "suspended"} /\ toTerm = <<>>) => term_bg = "own"
    /\ (fx = "running" /\ want = "none" /\ Quiet) => term_bg = "own"

\* fx never takes its own background for the terminal's.
NoOwnEcho == noted_bg \notin Colors

\* While fx shows a background, the theme's type is the one mode: the colors
\* fx draws, the mode its programs get, and the background the fill tints.
OneMode ==
    (fx = "running" /\ want # "none") =>
        /\ ShownLight = ThemeLight[want]
        /\ ProgramMode = (IF ThemeLight[want] THEN "light" ELSE "dark")
        /\ FillBase = want

\* Once its frame is out, the terminal shows the theme's background, after a
\* resume and after fx's own RIS too.
Shows == (fx = "running" /\ Quiet) => term_bg = (IF want = "none" THEN "own" ELSE want)

\* With nothing in flight, fx knows the terminal's real mode: always in the
\* app, and in tmux once fx shows no background of its own, as tmux tells
\* nothing of the outer terminal while the pane shows fx's. A poll terminal
\* does not push flips until the next probe, and a terminal that left a query
\* unanswered may have kept a flip from fx.
Follows ==
    (fx = "running" /\ kind # "poll" /\ toFx = <<>> /\ toTerm = <<>> /\ notif = "none" /\ noted_known /\ lost = 0
        /\ was_owned = Owned /\ (kind = "app" \/ ~Owned))
        => noted_light = term_light

\* COLORFGBG's guess settles only once the terminal has nothing left to
\* answer, so a reply or a report never redraws the theme the guess drew.
GuessLast == ~early

\* The background frames give the terminal is the one of the theme on
\* screen, in the mode fx knows: a preview's while it shows, the setting's
\* once it ends.
WantFollowsShown == want = Resolve(Shown, GuessLight)

\* Once fx's frame is out, the terminal has focus reporting enabled whenever
\* fx expects it, including after fx's own RIS.
FocusRestoredAfterRis == (fx = "running" /\ toTerm = <<>>) => (term_focus = focus_on)

\* Every controlled exit and suspend leaves focus reporting disabled.
FocusOffOnExit == (fx \in {"exited", "suspended"} /\ toTerm = <<>>) => ~term_focus

Invariants ==
    /\ TypeOK /\ GivesBack /\ NoOwnEcho /\ OneMode /\ Shows /\ Follows
    /\ GuessLast /\ WantFollowsShown /\ FocusRestoredAfterRis /\ FocusOffOnExit
=============================================================================
