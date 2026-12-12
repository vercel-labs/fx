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
(* into the same place an image would go. The task reads that text too,    *)
(* after it finds no image, so the loop never waits on a clipboard tool.   *)
(* /paste says "reading clipboard" when its read starts; Ctrl+V starts     *)
(* silently, as a text paste shows nothing first, and its result is its    *)
(* feedback. While a menu or the model picker holds the composer as its    *)
(* search, Ctrl+V starts a read of the text alone, for that search: the    *)
(* text lands there only while that search still holds the composer for    *)
(* the agent that asked, on screen, and is dropped with a notice           *)
(* otherwise, never put in the composer, where the person did not paste    *)
(* it. Where in the composer the text or image lands, at the place the     *)
(* person pressed Ctrl+V, is checked by the unit tests of                  *)
(* src/core/input/editor_state.zig and app_input_runtime.zig, not here.    *)
(*                                                                         *)
(* Each event the code handles is one action: Press (the terminal delivers *)
(* a key), ReadText, Paste, Quit, ChildExits, TimeOut, CancelKill,         *)
(* Collect, Exit, Switch, Close, CloseFirst, Reopen, Borrow, Handoff, and  *)
(* KeyField. The environment acts through Press, ChildExits (osascript may *)
(* also never exit: the action has no fairness), Switch, Close,            *)
(* CloseFirst, Reopen, Borrow, Handoff, and KeyField. Agent "main" is the  *)
(* first instance: /close may close it while another agent is open in slot *)
(* "sub", which then takes the screen, and it never opens again. Slot      *)
(* "sub" holds one other agent at a time, and a new one opened after a     *)
(* close has the next generation, as a reused address would. Handoff is a  *)
(* scrollback handoff (/clear or /new) that a frame has not finished: its  *)
(* rows own the screen, so no hidden agent's transcript may be swapped     *)
(* onto it. KeyField opens or closes a masked key field (a typed           *)
(* `/provider ... api-key `, or a worker's Gemini key prompt). While it    *)
(* takes keys, its line holds the composer and nothing else writes there,  *)
(* so a read that ends then is dropped with a notice, never held: held,    *)
(* Ctrl+V would read the clipboard text once the field closes, when it may *)
(* hold the key just pasted there. The keys go to the field, so no paste   *)
(* key starts a read then; the model lets one through, a superset of fx.   *)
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
(*   blocking_text    fx before this change: the loop reads a search's     *)
(*                    clipboard text itself, within the read's deadline    *)
(*   search_to_composer a search's text whose search closed goes into the  *)
(*                    composer, as Ctrl+V's text with no image does        *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS Variant, MaxPastes, MaxGen

Variants == {"fixed", "blocking", "no_guard", "no_timeout", "no_cancel", "screen_agent",
             "drop_hidden", "no_forget", "no_forget_first", "no_borrow_check",
             "no_handoff_check", "silent_drop", "text_to_screen", "paste_reads_text",
             "no_key_check", "blocking_text", "search_to_composer"}
Slots == {"main", "sub"}
\* "paste" is /paste or an empty paste, "ctrlv" is Ctrl+V.
Keys == {"text", "paste", "ctrlv", "quit"}
PasteKeys == {"paste", "ctrlv"}
Results == {"image", "no_image", "failed"}
Agents == [slot: Slots, gen: 0..MaxGen]
NoAgent == [slot |-> "none", gen |-> 0]
Outs == {"none", "reading", "busy", "skipped", "search", "search_closed", "inserted", "text",
         "no_image", "failed", "timed_out", "dropped", "freed"}

VARIABLES
    app,       \* "running", "stopping" (shutdown started), or "exited"
    loop,      \* "free", or "waiting" while the input loop itself waits on a clipboard tool
    job,       \* the runtime: "idle", "reading", or "done" (outcome waiting for the loop)
    alive,     \* clipboard tools running: osascript, then the text read
    cancel,    \* the runtime's cancel flag
    result,    \* the outcome the runtime holds: "none", a Result, "timed_out", or "cancelled"
    req,       \* the agent that asked, or NoAgent
    mode,      \* what the read does with no image: "none", "notice", or "paste_text";
               \* "search_text" reads the text alone for a search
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
    leaked,    \* a search's clipboard text went into the composer
    out        \* what the last step showed

vars == <<app, loop, job, alive, cancel, result, req, mode, gone, screen, mainOpen, open, gen,
          borrowed, handoff, key, pastes, started, settled, wrong, misdropped, clobbered, lost,
          swapped, textForPaste, waited, keyField, keyed, leaked, out>>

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
    /\ leaked = FALSE /\ out = "none"

Running == app = "running" /\ loop = "free"

Press(k) ==
    /\ app = "running" /\ key = "none" /\ k \in Keys
    /\ (k \in PasteKeys => pastes < MaxPastes)
    /\ key' = k
    /\ pastes' = IF k \in PasteKeys THEN pastes + 1 ELSE pastes
    /\ out' = "none"
    /\ UNCHANGED <<app, loop, job, alive, cancel, result, req, mode, gone, screen, mainOpen, open,
                   gen, borrowed, handoff, started, settled, wrong, misdropped, clobbered, lost,
                   swapped, textForPaste, waited, keyField, keyed, leaked>>

ReadText ==
    /\ Running /\ key = "text"
    /\ key' = "none" /\ out' = "none"
    /\ UNCHANGED <<app, loop, job, alive, cancel, result, req, mode, gone, screen, mainOpen, open,
                   gen, borrowed, handoff, pastes, started, settled, wrong, misdropped, clobbered,
                   lost, swapped, textForPaste, waited, keyField, keyed, leaked>>

\* Ctrl+V or /paste. While a menu or the model picker holds the composer as
\* its search, no image read starts: Ctrl+V starts a read of the clipboard
\* text alone for the search, and /paste is skipped. Only /paste shows that
\* its read started; a refused second read shows "busy" for either key.
Paste ==
    /\ Running /\ key \in PasteKeys
    /\ key' = "none"
    /\ IF borrowed /\ key = "paste"
          THEN /\ out' = "skipped"
               /\ UNCHANGED <<loop, job, alive, req, mode, gone, started>>
       ELSE IF job = "idle" \/ Variant = "no_guard"
          THEN /\ job' = "reading" /\ alive' = alive + 1 /\ req' = Current(screen)
               /\ mode' = IF key = "paste" THEN "notice"
                          ELSE IF borrowed THEN "search_text"
                          ELSE "paste_text"
               /\ gone' = FALSE /\ started' = started + 1
               /\ out' = IF key = "ctrlv" THEN "none" ELSE "reading"
               /\ loop' = IF Variant = "blocking" \/ (Variant = "blocking_text" /\ borrowed)
                          THEN "waiting" ELSE "free"
          ELSE /\ out' = "busy"
               /\ UNCHANGED <<loop, job, alive, req, mode, gone, started>>
    /\ UNCHANGED <<app, cancel, result, screen, mainOpen, open, gen, borrowed, handoff, pastes,
                   settled, wrong, misdropped, clobbered, lost, swapped, textForPaste, waited, keyField, keyed, leaked>>

Quit ==
    /\ Running /\ key = "quit"
    /\ key' = "none" /\ app' = "stopping"
    /\ cancel' = (Variant \notin {"no_cancel", "blocking"})
    /\ out' = "none"
    /\ UNCHANGED <<loop, job, alive, result, req, mode, gone, screen, mainOpen, open, gen, borrowed,
                   handoff, pastes, started, settled, wrong, misdropped, clobbered, lost, swapped,
                   textForPaste, waited, keyField, keyed, leaked>>

\* The read's clipboard tool ends on its own with result r. A read of the
\* text alone finds no image: "no_image" is its answer, with or without
\* text.
ChildExits(r) ==
    /\ job = "reading" /\ alive > 0 /\ r \in Results
    /\ (mode = "search_text" => r # "image")
    /\ alive' = alive - 1 /\ job' = "done" /\ result' = r /\ out' = "none"
    /\ UNCHANGED <<app, loop, cancel, req, mode, gone, screen, mainOpen, open, gen, borrowed,
                   handoff, key, pastes, started, settled, wrong, misdropped, clobbered, lost,
                   swapped, textForPaste, waited, keyField, keyed, leaked>>

\* The task checks the cancel flag before the deadline, so after Quit only
\* CancelKill stops the child.
TimeOut ==
    /\ job = "reading" /\ alive > 0 /\ ~cancel /\ Variant \notin {"no_timeout", "blocking"}
    /\ alive' = alive - 1 /\ job' = "done" /\ result' = "timed_out" /\ out' = "none"
    /\ waited' = (waited \/ app = "stopping")
    /\ UNCHANGED <<app, loop, cancel, req, mode, gone, screen, mainOpen, open, gen, borrowed,
                   handoff, key, pastes, started, settled, wrong, misdropped, clobbered, lost,
                   swapped, textForPaste, keyField, keyed, leaked>>

CancelKill ==
    /\ job = "reading" /\ alive > 0 /\ cancel
    /\ alive' = alive - 1 /\ job' = "done" /\ result' = "cancelled" /\ out' = "none"
    /\ UNCHANGED <<app, loop, cancel, req, mode, gone, screen, mainOpen, open, gen, borrowed,
                   handoff, key, pastes, started, settled, wrong, misdropped, clobbered, lost,
                   swapped, textForPaste, waited, keyField, keyed, leaked>>

\* The loop's fact collection takes the outcome. It waits while a scrollback
\* handoff is pending. While a key field takes keys it drops the outcome
\* with a notice; otherwise a read for the composer waits while the model
\* picker holds it, and a search's read does not. The fx before this change
\* took it inside the paste, with the loop waiting.
KeyDrops == keyField /\ Variant # "no_key_check"

Collect ==
    /\ app = "running" /\ job = "done"
    /\ (IF Variant \in {"blocking", "blocking_text"} THEN TRUE ELSE loop = "free")
    /\ (~handoff \/ Variant = "no_handoff_check")
    /\ (KeyDrops \/ ~borrowed \/ mode = "search_text" \/ Variant = "no_borrow_check")
    /\ LET forSearch == mode = "search_text"
           inSearch == forSearch /\ borrowed /\ req.slot = screen /\ Seems(req)
           pastesText == result = "no_image" /\ (mode = "paste_text" \/ Variant = "paste_reads_text")
           lands == result = "image" \/ pastesText
           target == IF Variant = "screen_agent" \/ (Variant = "text_to_screen" /\ pastesText)
                        THEN Current(screen)
                     ELSE IF Variant = "no_forget" /\ req.slot = "sub" THEN Current("sub")
                     ELSE req
           keep == IF Variant = "screen_agent" THEN TRUE
                   ELSE IF Variant = "drop_hidden" THEN req.slot = screen /\ ~gone
                   ELSE Seems(req)
       \* A read for an agent that closed is dropped, with a notice on screen
       \* only when it held an image; anything else goes to the agent that
       \* asked, which a hidden one shows on its own transcript: an image,
       \* Ctrl+V's clipboard text when there is none, or a notice.
       IN IF KeyDrops
             THEN /\ out' = "dropped"
                  /\ UNCHANGED <<wrong, misdropped, clobbered, lost, swapped, textForPaste, keyed, leaked>>
          \* A search's text goes into the search that asked for it, which is
          \* the composer's query, not its draft; once that search has closed
          \* it has nowhere to go and is dropped with a notice.
          ELSE IF forSearch
             THEN IF inSearch
                     THEN /\ out' = IF result = "no_image" THEN "search" ELSE result
                          /\ wrong' = (wrong \/ Current(screen) # req)
                          /\ lost' = (lost \/ ~IsOpen(req))
                          /\ UNCHANGED <<misdropped, clobbered, swapped, textForPaste, keyed, leaked>>
                  ELSE IF Variant = "search_to_composer" /\ result = "no_image" /\ Seems(req)
                     THEN /\ out' = "text"
                          /\ leaked' = TRUE
                          /\ UNCHANGED <<wrong, misdropped, clobbered, lost, swapped, textForPaste, keyed>>
                  ELSE /\ out' = "search_closed"
                       /\ UNCHANGED <<wrong, misdropped, clobbered, lost, swapped, textForPaste, keyed, leaked>>
          ELSE IF ~keep
             THEN /\ out' = "dropped"
                  /\ misdropped' = (misdropped \/ (lands /\ IsOpen(req)))
                  /\ UNCHANGED <<wrong, clobbered, lost, swapped, textForPaste, keyed, leaked>>
          ELSE IF lands
             THEN /\ out' = IF result = "image" THEN "inserted" ELSE "text"
                  /\ wrong' = (wrong \/ target # req)
                  /\ clobbered' = (clobbered \/ (borrowed /\ target.slot = screen))
                  /\ lost' = (lost \/ ~IsOpen(target))
                  /\ swapped' = (swapped \/ (handoff /\ target.slot # screen))
                  /\ textForPaste' = (textForPaste \/ (pastesText /\ mode = "notice"))
                  /\ keyed' = (keyed \/ keyField)
                  /\ UNCHANGED <<misdropped, leaked>>
             ELSE /\ out' = result
                  /\ swapped' = (swapped \/ (handoff /\ req.slot # screen))
                  /\ UNCHANGED <<wrong, misdropped, clobbered, lost, textForPaste, keyed, leaked>>
    /\ job' = "idle" /\ result' = "none" /\ req' = NoAgent /\ mode' = "none" /\ gone' = FALSE
    /\ settled' = settled + 1 /\ loop' = "free"
    /\ UNCHANGED <<app, alive, cancel, screen, mainOpen, open, gen, borrowed, handoff, key, pastes,
                   started, waited, keyField>>

\* Shutdown awaits the task, which has ended its child, and frees an
\* outcome nobody collected, logging it as dropped.
Exit ==
    /\ app = "stopping" /\ job # "reading"
    /\ app' = "exited"
    /\ settled' = IF result # "none" /\ Variant # "silent_drop" THEN settled + 1 ELSE settled
    /\ out' = IF result # "none" THEN "freed" ELSE "none"
    /\ job' = "idle" /\ result' = "none" /\ req' = NoAgent /\ mode' = "none" /\ gone' = FALSE
    /\ UNCHANGED <<loop, alive, cancel, screen, mainOpen, open, gen, borrowed, handoff, key, pastes,
                   started, wrong, misdropped, clobbered, lost, swapped, textForPaste, waited, keyField, keyed, leaked>>

Switch ==
    /\ Running /\ open /\ mainOpen
    /\ screen' = IF screen = "main" THEN "sub" ELSE "main"
    /\ out' = "none"
    /\ UNCHANGED <<app, loop, job, alive, cancel, result, req, mode, gone, mainOpen, open, gen,
                   borrowed, handoff, key, pastes, started, settled, wrong, misdropped, clobbered,
                   lost, swapped, textForPaste, waited, keyField, keyed, leaked>>

\* The agent in slot "sub" closes; the forget hook marks it gone when it is
\* the agent that asked. Closing the only open agent ends fx, as Quit does.
Close ==
    /\ Running /\ open /\ mainOpen
    /\ open' = FALSE /\ screen' = "main"
    /\ gone' = (gone \/ (req.slot = "sub" /\ req.gen = gen))
    /\ out' = "none"
    /\ UNCHANGED <<app, loop, job, alive, cancel, result, req, mode, mainOpen, gen, borrowed,
                   handoff, key, pastes, started, settled, wrong, misdropped, clobbered, lost,
                   swapped, textForPaste, waited, keyField, keyed, leaked>>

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
                   textForPaste, waited, keyField, keyed, leaked>>

Reopen ==
    /\ Running /\ ~open /\ gen < MaxGen
    /\ open' = TRUE /\ gen' = gen + 1 /\ out' = "none"
    /\ UNCHANGED <<app, loop, job, alive, cancel, result, req, mode, gone, screen, mainOpen,
                   borrowed, handoff, key, pastes, started, settled, wrong, misdropped, clobbered,
                   lost, swapped, textForPaste, waited, keyField, keyed, leaked>>

Borrow ==
    /\ Running
    /\ borrowed' = ~borrowed /\ out' = "none"
    /\ UNCHANGED <<app, loop, job, alive, cancel, result, req, mode, gone, screen, mainOpen, open,
                   gen, handoff, key, pastes, started, settled, wrong, misdropped, clobbered, lost,
                   swapped, textForPaste, waited, keyField, keyed, leaked>>

\* /clear or /new starts a scrollback handoff, and a later frame ends it.
Handoff ==
    /\ Running
    /\ handoff' = ~handoff /\ out' = "none"
    /\ UNCHANGED <<app, loop, job, alive, cancel, result, req, mode, gone, screen, mainOpen, open,
                   gen, borrowed, key, pastes, started, settled, wrong, misdropped, clobbered, lost,
                   swapped, textForPaste, waited, keyField, keyed, leaked>>

\* A masked key field opens, or takes its last key and closes.
KeyField ==
    /\ Running
    /\ keyField' = ~keyField /\ out' = "none"
    /\ UNCHANGED <<app, loop, job, alive, cancel, result, req, mode, gone, screen, mainOpen, open,
                   gen, borrowed, handoff, key, pastes, started, settled, wrong, misdropped,
                   clobbered, lost, swapped, textForPaste, waited, keyed, leaked>>

Next ==
    \/ \E k \in Keys : Press(k)
    \/ ReadText \/ Paste \/ Quit
    \/ \E r \in Results : ChildExits(r)
    \/ TimeOut \/ CancelKill \/ Collect \/ Exit
    \/ Switch \/ Close \/ CloseFirst \/ Reopen \/ Borrow \/ Handoff \/ KeyField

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
    /\ req \in Agents \cup {NoAgent} /\ mode \in {"none", "notice", "paste_text", "search_text"}
    /\ gone \in BOOLEAN /\ screen \in Slots /\ mainOpen \in BOOLEAN /\ open \in BOOLEAN
    /\ textForPaste \in BOOLEAN /\ gen \in 0..MaxGen /\ borrowed \in BOOLEAN
    /\ handoff \in BOOLEAN /\ lost \in BOOLEAN /\ swapped \in BOOLEAN
    /\ keyField \in BOOLEAN /\ keyed \in BOOLEAN /\ leaked \in BOOLEAN
    /\ key \in Keys \cup {"none"} /\ pastes \in 0..MaxPastes /\ started \in 0..MaxPastes
    /\ settled \in 0..MaxPastes /\ out \in Outs

\* The agent on screen is open, and one always is.
ScreenShowsOpenAgent == IsOpen(Current(screen))
\* I414, N904: the input loop never waits on a clipboard tool.
LoopNeverWaits == loop = "free"
\* One read at a time: a second paste is refused, never a second osascript.
OneChild == alive <= 1
ChildOnlyWhileReading == alive > 0 => job = "reading"
\* The image, or Ctrl+V's clipboard text, goes to the agent that asked, on
\* screen or hidden.
ImageToRequester == ~wrong
\* It is dropped only when that agent has closed, while a key field takes
\* keys (KeyFieldUntouched), or, read for a search, once that search has
\* closed (SearchTextStaysInSearch).
DropOnlyWhenClosed == ~misdropped
\* And then it is dropped: it never goes into the closed agent.
NothingIntoClosed == ~lost
\* Never into the composer the model picker holds.
PickerComposerUntouched == ~clobbered
\* Nothing lands while a key field takes keys: neither in its line, where the
\* key would mix with clipboard text, nor anywhere else, where Ctrl+V's text
\* read could take the key the person just pasted into the field.
KeyFieldUntouched == ~keyed
\* No hidden agent's transcript goes onto the screen a scrollback handoff
\* still owns (src/ui/transcript/runtime.zig swapSlot).
NoSwapDuringHandoff == ~swapped
\* Text read for a search goes only into that search, never into the
\* composer, where the person did not paste it.
SearchTextStaysInSearch == ~leaked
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
