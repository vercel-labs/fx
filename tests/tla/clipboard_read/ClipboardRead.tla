---------------------------- MODULE ClipboardRead ----------------------------
(***************************************************************************)
(* Reading a macOS clipboard image for /paste and Ctrl+V                   *)
(* (src/core/images/clipboard_read.zig, wired through                      *)
(* src/core/images/image_commands.zig, src/core/app/app_input_runtime.zig, *)
(* src/core/app/app_agents_runtime.zig, and src/main.zig).                 *)
(*                                                                         *)
(* The input loop starts a read and returns at once. An std.Io task runs   *)
(* osascript, stops it at a deadline or when shutdown sets the cancel      *)
(* flag, and leaves the outcome for the loop, which takes it in its fact   *)
(* collection and attaches the image to the agent that asked: on screen,   *)
(* or in the draft that agent keeps while hidden. Only an agent that has   *)
(* closed loses the image, with a notice and a trace line. A read that     *)
(* finds no image ends as its mode says: /paste and an empty paste         *)
(* ("paste") show a notice, and Ctrl+V ("ctrlv") pastes the clipboard text *)
(* into the same place an image would go. /paste says "reading clipboard"  *)
(* when its read starts; Ctrl+V starts silently, as a text paste shows     *)
(* nothing first, and its result is its feedback. The text read itself is *)
(* host's bounded read (a 2 second deadline), which this model does not    *)
(* count as the loop waiting.                                              *)
(*                                                                         *)
(* Each event the code handles is one action: Press (the terminal delivers *)
(* a key), ReadText, Paste, Quit, ChildExits, TimeOut, CancelKill,         *)
(* Collect, Exit, Switch, Close, CloseFirst, Reopen, Borrow, Handoff,      *)
(* KeyField, and Hide. The environment acts through Press, ChildExits      *)
(* (osascript may also never exit: the action has no fairness), Switch,    *)
(* Close, CloseFirst, Reopen, Borrow, Handoff, KeyField, and Hide. Agent   *)
(* "main" is the first instance: /close may close it while another agent   *)
(* is open in slot "sub", which then takes the screen, and it never opens  *)
(* again. Slot "sub" holds one other agent at a time, and a new one opened *)
(* after a close has the next generation, as a reused address would.       *)
(* Handoff is a scrollback handoff (/clear or /new) that a frame has not   *)
(* finished: its rows own the screen, so no hidden agent's transcript may  *)
(* be swapped onto it. KeyField opens or closes a secret entry: the inline *)
(* masked key field (a typed `/provider ... api-key `, or a worker's       *)
(* Gemini key prompt), whose line holds the composer until its key saves,  *)
(* or, in the sign-in picker, which takes the composer's place, its staged *)
(* key field or its sign-in code entry ("staged"). Hide is a turn that     *)
(* does not wait for the sign-in picker starting or ending: while it runs  *)
(* the entry waits unseen ("hidden"), and the composer takes the person's  *)
(* keys and pastes (#5646), so a paste key starts a read and its result    *)
(* lands there. While an entry holds the composer (inline, or staged and   *)
(* shown) nothing else writes it, so a read that would attach an image or  *)
(* paste text ends then is dropped with a notice, never held: held, Ctrl+V *)
(* would read the clipboard text once the entry closes, when it may hold   *)
(* the key just pasted there. For the same reason a read that an entry     *)
(* opened during never lands, even once the entry has closed or while it   *)
(* is hidden. A read that writes nothing (no image for /paste, a timeout,  *)
(* a failure) says how it ended. While an entry takes keys, its keys go to *)
(* it, so no paste key reaches fx then. While the inline field's key       *)
(* saves, its line still holds the composer but keys reach the composer:   *)
(* Ctrl+V is refused with a notice before any read, and /paste, which      *)
(* reads only an image, is let through, a superset of fx.                  *)
(*                                                                         *)
(* Variant selects the design or one planted defect:                       *)
(*   fixed            the design                                           *)
(*   blocking         fx before this change: the loop runs osascript       *)
(*                    itself, with no deadline and no cancel               *)
(*   no_guard         a second paste starts a second osascript             *)
(*   no_timeout       nothing stops an osascript that never exits          *)
(*   no_cancel        shutdown does not set the cancel flag                *)
(*   screen_agent     the image goes to whichever agent is on screen       *)
(*   drop_hidden      the image is dropped when its agent is hidden        *)
(*   no_forget        a closed agent is not forgotten, so a new agent at   *)
(*                    the same address takes its image                     *)
(*   no_forget_first  closing the first instance neither forgets its read  *)
(*                    nor hides it from the lookup, so the image goes into *)
(*                    the closed first instance                            *)
(*   no_borrow_check  the image goes into the composer the model picker    *)
(*                    holds                                                *)
(*   no_handoff_check the image goes to a hidden agent while a scrollback  *)
(*                    handoff is pending                                   *)
(*   silent_drop      shutdown frees an uncollected read without logging   *)
(*   text_to_screen   Ctrl+V's clipboard text goes to the agent on screen  *)
(*   paste_reads_text /paste pastes the clipboard text when it finds no    *)
(*                    image, as Ctrl+V does                                *)
(*   no_key_check     a read that ends while a key field takes keys lands  *)
(*                    as it would with no field                            *)
(*   inline_only      only the inline key field drops a read, not the      *)
(*                    staged one                                           *)
(*   no_open_mark     a read that a key field opened during lands once the *)
(*                    field has closed or while it is hidden               *)
(*   hidden_drops     a read the person started while a turn hides a       *)
(*                    staged field is dropped as if the field showed       *)
(*   no_press_check   Ctrl+V pressed while the inline field's key saves    *)
(*                    starts a read, whose text lands once the save ends   *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS Variant, MaxPastes, MaxGen

Variants == {"fixed", "blocking", "no_guard", "no_timeout", "no_cancel", "screen_agent",
             "drop_hidden", "no_forget", "no_forget_first", "no_borrow_check",
             "no_handoff_check", "silent_drop", "text_to_screen", "paste_reads_text",
             "no_key_check", "inline_only", "no_open_mark", "hidden_drops", "no_press_check"}
Slots == {"main", "sub"}
\* "paste" is /paste or an empty paste, "ctrlv" is Ctrl+V.
Keys == {"text", "paste", "ctrlv", "quit"}
PasteKeys == {"paste", "ctrlv"}
Results == {"image", "no_image", "failed"}
\* "hidden" is a staged field that a running turn hides.
KeyKinds == {"inline", "staged", "hidden"}
Agents == [slot: Slots, gen: 0..MaxGen]
NoAgent == [slot |-> "none", gen |-> 0]
Outs == {"none", "reading", "busy", "skipped", "search", "inserted", "text", "no_image",
         "failed", "timed_out", "dropped", "freed"}

VARIABLES
    app,       \* "running", "stopping" (shutdown started), or "exited"
    loop,      \* "free", or "waiting" while the input loop itself waits on osascript
    job,       \* the runtime: "idle", "reading", or "done" (outcome waiting for the loop)
    alive,     \* osascript processes running
    cancel,    \* the runtime's cancel flag
    result,    \* the outcome the runtime holds: "none", a Result, "timed_out", or "cancelled"
    req,       \* the agent that asked, or NoAgent
    mode,      \* what the read does with no image: "none", "notice", or "paste_text"
    gone,      \* the agent that asked has closed and was forgotten
    screen,    \* the slot on screen
    mainOpen,  \* the first instance, in slot "main", is open
    open,      \* slot "sub" holds an open agent
    gen,       \* the generation of the agent in slot "sub"
    borrowed,  \* a menu or the model picker holds the composer as its search
    handoff,   \* a scrollback handoff is pending
    key,       \* a key the terminal delivered and the loop has not read: "none" or a Key
    pastes,    \* paste keys delivered, bounded by MaxPastes
    started,   \* reads started
    settled,   \* reads whose outcome reached the user or the trace log
    wrong,     \* an image or clipboard text went to an agent that did not ask for it
    misdropped,\* an image or Ctrl+V's text was dropped while the agent that asked was open
    clobbered, \* an image or clipboard text went into the composer the model picker held
    lost,      \* an image or clipboard text went into an agent that had closed
    swapped,   \* a hidden agent's transcript was swapped in during a scrollback handoff
    textForPaste, \* /paste pasted clipboard text
    waited,    \* shutdown waited for the read's deadline
    keyField,  \* a masked key field takes keys, and its line holds the composer
    keyed,     \* an image or clipboard text landed while a key field took keys
    keyKind,   \* the open key field's kind, a KeyKind, or "none"
    openedDuring, \* a key field opened while the read ran or waited to be collected
    leaked,    \* an image or clipboard text landed from a read a key field opened during
    heldStart, \* the running read began while a key entry held the composer
    heldText,  \* Ctrl+V read the clipboard text for a press made while a key entry held the composer
    out        \* what the last step showed

vars == <<app, loop, job, alive, cancel, result, req, mode, gone, screen, mainOpen, open, gen,
          borrowed, handoff, key, pastes, started, settled, wrong, misdropped, clobbered, lost,
          swapped, textForPaste, waited, keyField, keyed, keyKind, openedDuring, leaked, heldStart, heldText,
          out>>

Current(s) == [slot |-> s, gen |-> IF s = "sub" THEN gen ELSE 0]
IsOpen(a) == (a.slot = "main" /\ mainOpen) \/ (a.slot = "sub" /\ open /\ gen = a.gen)
\* What the code can tell about the agent that asked: forgotten when it
\* closed, and found by the lookup only while it is open. Without the
\* forget hook only whether its slot is taken; with neither guard for the
\* first instance, only whether it was forgotten.
Seems(a) ==
    CASE Variant = "no_forget" -> IF a.slot = "main" THEN mainOpen ELSE open
      [] Variant = "no_forget_first" -> ~gone
      [] OTHER -> ~gone /\ (a.slot = "main" => mainOpen)

Init ==
    /\ app = "running" /\ loop = "free" /\ job = "idle" /\ alive = 0 /\ cancel = FALSE
    /\ result = "none" /\ req = NoAgent /\ mode = "none" /\ gone = FALSE /\ screen = "main"
    /\ mainOpen = TRUE /\ open = FALSE /\ gen = 0 /\ borrowed = FALSE /\ handoff = FALSE
    /\ key = "none" /\ pastes = 0 /\ started = 0 /\ settled = 0 /\ wrong = FALSE
    /\ misdropped = FALSE /\ clobbered = FALSE /\ lost = FALSE /\ swapped = FALSE
    /\ textForPaste = FALSE /\ waited = FALSE /\ keyField = FALSE /\ keyed = FALSE
    /\ keyKind = "none" /\ openedDuring = FALSE /\ leaked = FALSE /\ heldStart = FALSE
    /\ heldText = FALSE
    /\ out = "none"

Running == app = "running" /\ loop = "free"

\* A key entry holds the composer: the inline field, or a staged field or
\* the sign-in code entry that shows.
KeyHolds == keyField /\ keyKind # "hidden"

Press(k) ==
    /\ app = "running" /\ key = "none" /\ k \in Keys
    /\ (k \in PasteKeys => pastes < MaxPastes)
    /\ key' = k
    /\ pastes' = IF k \in PasteKeys THEN pastes + 1 ELSE pastes
    /\ out' = "none"
    /\ UNCHANGED <<app, loop, job, alive, cancel, result, req, mode, gone, screen, mainOpen, open,
                   gen, borrowed, handoff, started, settled, wrong, misdropped, clobbered, lost,
                   swapped, textForPaste, waited, keyField, keyed, keyKind, openedDuring, leaked, heldStart, heldText>>

ReadText ==
    /\ Running /\ key = "text"
    /\ key' = "none" /\ out' = "none"
    /\ UNCHANGED <<app, loop, job, alive, cancel, result, req, mode, gone, screen, mainOpen, open,
                   gen, borrowed, handoff, pastes, started, settled, wrong, misdropped, clobbered,
                   lost, swapped, textForPaste, waited, keyField, keyed, keyKind, openedDuring, leaked, heldStart, heldText>>

\* Ctrl+V or /paste. While a key entry holds the composer, Ctrl+V is refused
\* with a notice before any read (`app_input_runtime` `refuseCtrlVOverKeyEntry`):
\* the clipboard may hold the key the entry takes or saves. While a menu or
\* the model picker holds the composer as
\* its search, no image read starts: Ctrl+V pastes the clipboard text into
\* the search with the host's bounded text read ("search"), and /paste is
\* skipped. Only /paste shows that its read started; a refused second read
\* shows "busy" for either key.
Paste ==
    /\ Running /\ key \in PasteKeys
    /\ key' = "none"
    /\ IF key = "ctrlv" /\ KeyHolds /\ Variant # "no_press_check"
          THEN /\ out' = "dropped"
               /\ UNCHANGED <<loop, job, alive, req, mode, gone, started, heldStart, heldText>>
       ELSE IF borrowed
          THEN /\ out' = IF key = "ctrlv" THEN "search" ELSE "skipped"
               /\ heldText' = (heldText \/ (key = "ctrlv" /\ KeyHolds))
               /\ UNCHANGED <<loop, job, alive, req, mode, gone, started, heldStart>>
       ELSE IF job = "idle" \/ Variant = "no_guard"
          THEN /\ job' = "reading" /\ alive' = alive + 1 /\ req' = Current(screen)
               /\ mode' = IF key = "ctrlv" THEN "paste_text" ELSE "notice"
               /\ gone' = FALSE /\ started' = started + 1
               /\ out' = IF key = "ctrlv" THEN "none" ELSE "reading"
               /\ loop' = IF Variant = "blocking" THEN "waiting" ELSE "free"
               /\ heldStart' = KeyHolds
               /\ UNCHANGED heldText
          ELSE /\ out' = "busy"
               /\ UNCHANGED <<loop, job, alive, req, mode, gone, started, heldStart, heldText>>
    /\ UNCHANGED <<app, cancel, result, screen, mainOpen, open, gen, borrowed, handoff, pastes,
                   settled, wrong, misdropped, clobbered, lost, swapped, textForPaste, waited, keyField, keyed, keyKind, openedDuring, leaked>>

Quit ==
    /\ Running /\ key = "quit"
    /\ key' = "none" /\ app' = "stopping"
    /\ cancel' = (Variant \notin {"no_cancel", "blocking"})
    /\ out' = "none"
    /\ UNCHANGED <<loop, job, alive, result, req, mode, gone, screen, mainOpen, open, gen, borrowed,
                   handoff, pastes, started, settled, wrong, misdropped, clobbered, lost, swapped,
                   textForPaste, waited, keyField, keyed, keyKind, openedDuring, leaked, heldStart, heldText>>

\* osascript ends on its own with result r.
ChildExits(r) ==
    /\ job = "reading" /\ alive > 0 /\ r \in Results
    /\ alive' = alive - 1 /\ job' = "done" /\ result' = r /\ out' = "none"
    /\ UNCHANGED <<app, loop, cancel, req, mode, gone, screen, mainOpen, open, gen, borrowed,
                   handoff, key, pastes, started, settled, wrong, misdropped, clobbered, lost,
                   swapped, textForPaste, waited, keyField, keyed, keyKind, openedDuring, leaked, heldStart, heldText>>

\* The task checks the cancel flag before the deadline, so after Quit only
\* CancelKill stops the child.
TimeOut ==
    /\ job = "reading" /\ alive > 0 /\ ~cancel /\ Variant \notin {"no_timeout", "blocking"}
    /\ alive' = alive - 1 /\ job' = "done" /\ result' = "timed_out" /\ out' = "none"
    /\ waited' = (waited \/ app = "stopping")
    /\ UNCHANGED <<app, loop, cancel, req, mode, gone, screen, mainOpen, open, gen, borrowed,
                   handoff, key, pastes, started, settled, wrong, misdropped, clobbered, lost,
                   swapped, textForPaste, keyField, keyed, keyKind, openedDuring, leaked, heldStart, heldText>>

CancelKill ==
    /\ job = "reading" /\ alive > 0 /\ cancel
    /\ alive' = alive - 1 /\ job' = "done" /\ result' = "cancelled" /\ out' = "none"
    /\ UNCHANGED <<app, loop, cancel, req, mode, gone, screen, mainOpen, open, gen, borrowed,
                   handoff, key, pastes, started, settled, wrong, misdropped, clobbered, lost,
                   swapped, textForPaste, waited, keyField, keyed, keyKind, openedDuring, leaked, heldStart, heldText>>

\* The loop's fact collection takes the outcome. It waits while a scrollback
\* handoff is pending. While a key field holds the composer it drops an
\* outcome that would land with a notice, and shows any other as it ended;
\* otherwise it waits while the model picker holds the composer. A read
\* that a key field opened during is dropped with a notice instead of
\* landing (`provider_picker_runtime.Runtime.lateComposerWrite`). The fx
\* before this change took it inside the paste, with the loop waiting.
KeyDrops ==
    /\ (IF Variant = "hidden_drops" THEN keyField ELSE KeyHolds)
    /\ Variant # "no_key_check" /\ (Variant # "inline_only" \/ keyKind = "inline")

Collect ==
    /\ app = "running" /\ job = "done"
    /\ (IF Variant = "blocking" THEN TRUE ELSE loop = "free")
    /\ (~handoff \/ Variant = "no_handoff_check")
    /\ (KeyDrops \/ ~borrowed \/ Variant = "no_borrow_check")
    /\ LET pastesText == result = "no_image" /\ (mode = "paste_text" \/ Variant = "paste_reads_text")
           lands == result = "image" \/ pastesText
           target == IF Variant = "screen_agent" \/ (Variant = "text_to_screen" /\ pastesText)
                        THEN Current(screen)
                     ELSE IF Variant = "no_forget" /\ req.slot = "sub" THEN Current("sub")
                     ELSE req
           keep == IF Variant = "screen_agent" THEN TRUE
                   ELSE IF Variant = "drop_hidden" THEN req.slot = screen /\ ~gone
                   ELSE Seems(req)
           refused == openedDuring /\ Variant # "no_open_mark"
       \* A read for an agent that closed is dropped, with a notice on screen
       \* only when it held an image; anything else goes to the agent that
       \* asked, which a hidden one shows on its own transcript: an image,
       \* Ctrl+V's clipboard text when there is none, or a notice.
       IN IF ~keep
             THEN /\ out' = "dropped"
                  /\ misdropped' = (misdropped \/ (lands /\ IsOpen(req)))
                  /\ UNCHANGED <<wrong, clobbered, lost, swapped, textForPaste, keyed, leaked, heldText>>
          ELSE IF lands /\ (KeyDrops \/ refused)
             THEN /\ out' = "dropped"
                  \* Dropped with neither reason: the person's own paste.
                  /\ misdropped' = (misdropped \/ (~KeyHolds /\ ~openedDuring))
                  /\ UNCHANGED <<wrong, clobbered, lost, swapped, textForPaste, keyed, leaked, heldText>>
          ELSE IF lands
             THEN /\ out' = IF result = "image" THEN "inserted" ELSE "text"
                  /\ wrong' = (wrong \/ target # req)
                  /\ clobbered' = (clobbered \/ (borrowed /\ target.slot = screen))
                  /\ lost' = (lost \/ ~IsOpen(target))
                  /\ swapped' = (swapped \/ (handoff /\ target.slot # screen))
                  /\ textForPaste' = (textForPaste \/ (pastesText /\ mode = "notice"))
                  /\ keyed' = (keyed \/ KeyHolds)
                  /\ leaked' = (leaked \/ openedDuring)
                  /\ heldText' = (heldText \/ (heldStart /\ pastesText))
                  /\ UNCHANGED misdropped
             ELSE /\ out' = result
                  /\ swapped' = (swapped \/ (handoff /\ req.slot # screen))
                  /\ UNCHANGED <<wrong, misdropped, clobbered, lost, textForPaste, keyed, leaked, heldText>>
    /\ job' = "idle" /\ result' = "none" /\ req' = NoAgent /\ mode' = "none" /\ gone' = FALSE
    /\ openedDuring' = FALSE /\ heldStart' = FALSE
    /\ settled' = settled + 1 /\ loop' = "free"
    /\ UNCHANGED <<app, alive, cancel, screen, mainOpen, open, gen, borrowed, handoff, key, pastes,
                   started, waited, keyField, keyKind>>

\* Shutdown awaits the task, which has ended its child, and frees an
\* outcome nobody collected, logging it as dropped.
Exit ==
    /\ app = "stopping" /\ job # "reading"
    /\ app' = "exited"
    /\ settled' = IF result # "none" /\ Variant # "silent_drop" THEN settled + 1 ELSE settled
    /\ out' = IF result # "none" THEN "freed" ELSE "none"
    /\ job' = "idle" /\ result' = "none" /\ req' = NoAgent /\ mode' = "none" /\ gone' = FALSE
    /\ openedDuring' = FALSE /\ heldStart' = FALSE
    /\ UNCHANGED <<loop, alive, cancel, screen, mainOpen, open, gen, borrowed, handoff, key, pastes,
                   started, wrong, misdropped, clobbered, lost, swapped, textForPaste, waited, keyField, keyed,
                   keyKind, leaked, heldText>>

Switch ==
    /\ Running /\ open /\ mainOpen
    /\ screen' = IF screen = "main" THEN "sub" ELSE "main"
    /\ out' = "none"
    /\ UNCHANGED <<app, loop, job, alive, cancel, result, req, mode, gone, mainOpen, open, gen,
                   borrowed, handoff, key, pastes, started, settled, wrong, misdropped, clobbered,
                   lost, swapped, textForPaste, waited, keyField, keyed, keyKind, openedDuring, leaked, heldStart, heldText>>

\* The agent in slot "sub" closes; the forget hook marks it gone when it is
\* the agent that asked. Closing the only open agent ends fx, as Quit does.
Close ==
    /\ Running /\ open /\ mainOpen
    /\ open' = FALSE /\ screen' = "main"
    /\ gone' = (gone \/ (req.slot = "sub" /\ req.gen = gen))
    /\ out' = "none"
    /\ UNCHANGED <<app, loop, job, alive, cancel, result, req, mode, mainOpen, gen, borrowed,
                   handoff, key, pastes, started, settled, wrong, misdropped, clobbered, lost,
                   swapped, textForPaste, waited, keyField, keyed, keyKind, openedDuring, leaked, heldStart, heldText>>

\* /close on the first instance while another agent is open: that agent
\* takes the screen, and the forget hook marks the first instance gone when
\* it is the agent that asked.
CloseFirst ==
    /\ Running /\ mainOpen /\ open
    /\ mainOpen' = FALSE /\ screen' = "sub"
    /\ gone' = (gone \/ (req.slot = "main" /\ Variant # "no_forget_first"))
    /\ out' = "none"
    /\ UNCHANGED <<app, loop, job, alive, cancel, result, req, mode, open, gen, borrowed, handoff,
                   key, pastes, started, settled, wrong, misdropped, clobbered, lost, swapped,
                   textForPaste, waited, keyField, keyed, keyKind, openedDuring, leaked, heldStart, heldText>>

Reopen ==
    /\ Running /\ ~open /\ gen < MaxGen
    /\ open' = TRUE /\ gen' = gen + 1 /\ out' = "none"
    /\ UNCHANGED <<app, loop, job, alive, cancel, result, req, mode, gone, screen, mainOpen,
                   borrowed, handoff, key, pastes, started, settled, wrong, misdropped, clobbered,
                   lost, swapped, textForPaste, waited, keyField, keyed, keyKind, openedDuring, leaked, heldStart, heldText>>

Borrow ==
    /\ Running
    /\ borrowed' = ~borrowed /\ out' = "none"
    /\ UNCHANGED <<app, loop, job, alive, cancel, result, req, mode, gone, screen, mainOpen, open,
                   gen, handoff, key, pastes, started, settled, wrong, misdropped, clobbered, lost,
                   swapped, textForPaste, waited, keyField, keyed, keyKind, openedDuring, leaked, heldStart, heldText>>

\* /clear or /new starts a scrollback handoff, and a later frame ends it.
Handoff ==
    /\ Running
    /\ handoff' = ~handoff /\ out' = "none"
    /\ UNCHANGED <<app, loop, job, alive, cancel, result, req, mode, gone, screen, mainOpen, open,
                   gen, borrowed, key, pastes, started, settled, wrong, misdropped, clobbered, lost,
                   swapped, textForPaste, waited, keyField, keyed, keyKind, openedDuring, leaked, heldStart, heldText>>

\* A key field of kind k opens, or the open one takes its last key and
\* closes. One that opens while a read runs or waits to be collected marks
\* that read (`clipboard_read.Runtime.noteKeyEntriesOpened`).
KeyField(k) ==
    /\ Running /\ k \in KeyKinds
    /\ keyField' = ~keyField
    /\ keyKind' = IF keyField THEN "none" ELSE k
    /\ openedDuring' = (openedDuring \/ (~keyField /\ job # "idle"))
    /\ out' = "none"
    /\ UNCHANGED <<app, loop, job, alive, cancel, result, req, mode, gone, screen, mainOpen, open,
                   gen, borrowed, handoff, key, pastes, started, settled, wrong, misdropped,
                   clobbered, lost, swapped, textForPaste, waited, keyed, leaked, heldStart, heldText>>

\* A turn that does not wait for the staged field starts, and hides it, or
\* ends, and shows it. No key field opens, so no read is marked.
Hide ==
    /\ Running /\ keyKind \in {"staged", "hidden"}
    /\ keyKind' = IF keyKind = "staged" THEN "hidden" ELSE "staged"
    /\ out' = "none"
    /\ UNCHANGED <<app, loop, job, alive, cancel, result, req, mode, gone, screen, mainOpen, open,
                   gen, borrowed, handoff, key, pastes, started, settled, wrong, misdropped,
                   clobbered, lost, swapped, textForPaste, waited, keyField, keyed, openedDuring, leaked, heldStart, heldText>>

Next ==
    \/ \E k \in Keys : Press(k)
    \/ ReadText \/ Paste \/ Quit
    \/ \E r \in Results : ChildExits(r)
    \/ TimeOut \/ CancelKill \/ Collect \/ Exit
    \/ Switch \/ Close \/ CloseFirst \/ Reopen \/ Borrow \/ Handoff \/ \E k \in KeyKinds : KeyField(k)
    \/ Hide

\* osascript may hang, so ChildExits has no fairness, and the person may
\* never quit or close the picker. Everything fx does itself is fair.
Fairness ==
    /\ WF_vars(ReadText) /\ WF_vars(Paste) /\ WF_vars(Quit)
    /\ WF_vars(TimeOut) /\ WF_vars(CancelKill) /\ WF_vars(Collect) /\ WF_vars(Exit)

Spec == Init /\ [][Next]_vars /\ Fairness

TypeOK ==
    /\ app \in {"running", "stopping", "exited"} /\ loop \in {"free", "waiting"}
    /\ job \in {"idle", "reading", "done"} /\ alive \in 0..MaxPastes /\ cancel \in BOOLEAN
    /\ result \in {"none", "timed_out", "cancelled"} \cup Results
    /\ req \in Agents \cup {NoAgent} /\ mode \in {"none", "notice", "paste_text"}
    /\ gone \in BOOLEAN /\ screen \in Slots /\ mainOpen \in BOOLEAN /\ open \in BOOLEAN
    /\ textForPaste \in BOOLEAN /\ gen \in 0..MaxGen /\ borrowed \in BOOLEAN
    /\ handoff \in BOOLEAN /\ lost \in BOOLEAN /\ swapped \in BOOLEAN
    /\ keyField \in BOOLEAN /\ keyed \in BOOLEAN /\ keyKind \in KeyKinds \cup {"none"}
    /\ (keyField <=> keyKind # "none") /\ openedDuring \in BOOLEAN /\ leaked \in BOOLEAN
    /\ heldStart \in BOOLEAN /\ heldText \in BOOLEAN
    /\ key \in Keys \cup {"none"} /\ pastes \in 0..MaxPastes /\ started \in 0..MaxPastes
    /\ settled \in 0..MaxPastes /\ out \in Outs

\* The agent on screen is open, and one always is.
ScreenShowsOpenAgent == IsOpen(Current(screen))
\* I414: the input loop never waits on osascript.
LoopNeverWaits == loop = "free"
\* One read at a time: a second paste is refused, never a second osascript.
OneChild == alive <= 1
ChildOnlyWhileReading == alive > 0 => job = "reading"
\* The image, or Ctrl+V's clipboard text, goes to the agent that asked, on
\* screen or hidden.
ImageToRequester == ~wrong
\* It is dropped only when that agent has closed, while a key field holds
\* the composer (KeyFieldUntouched), or when a key field opened during the
\* read (NoWriteAfterKeyFieldOpened): the person's own Ctrl+V or /paste
\* while a turn hides a staged field lands in the composer they see.
DropOnlyWhenClosed == ~misdropped
\* And then it is dropped: it never goes into the closed agent.
NothingIntoClosed == ~lost
\* Never into the composer the model picker holds.
PickerComposerUntouched == ~clobbered
\* Nothing lands while a key field holds the composer: neither in its line,
\* where the key would mix with clipboard text, nor anywhere else, where
\* Ctrl+V's text read could take the key the person just pasted into it.
KeyFieldUntouched == ~keyed
\* And a read that a key field opened during never lands, even once the
\* field has closed or while a turn hides it: the clipboard may now hold the
\* key the person copied for it.
NoWriteAfterKeyFieldOpened == ~leaked
\* Ctrl+V never reads the clipboard text for a press made while a key entry
\* held the composer, then or once the entry has closed: the clipboard may
\* hold the key the entry takes or saves.
NoTextReadUnderKeyEntry == ~heldText
\* No hidden agent's transcript goes onto the screen a scrollback handoff
\* still owns (src/ui/transcript/runtime.zig swapSlot).
NoSwapDuringHandoff == ~swapped
\* /paste stays image only: with no image it shows a notice and pastes no text.
PasteStaysImageOnly == ~textForPaste
\* Shutdown stops osascript through the cancel flag, never by waiting out
\* the deadline.
ShutdownNeverWaitsForDeadline == ~waited
\* Every read reaches the user or the trace log, and no child outlives fx.
EveryReadSettles == app = "exited" => (settled = started /\ alive = 0)
NoReadAfterExit == app = "exited" => job = "idle"

\* A key the person types is read.
KeysAreRead == key # "none" ~> key = "none"
\* No read lasts forever, even when osascript never exits.
ReadEnds == job = "reading" ~> job # "reading"
ShutdownEnds == app = "stopping" ~> app = "exited"
=============================================================================
