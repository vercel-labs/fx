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
(* ("paste") show a notice, and for Ctrl+V ("ctrlv") the loop checks the   *)
(* secret entries, then goes on with a read of the clipboard text alone in *)
(* a new task ("ctrlv_text"), whose text it pastes into the same place an  *)
(* image would go, so the loop never waits on a clipboard tool. /paste     *)
(* says "reading clipboard" when its read starts; Ctrl+V starts silently,  *)
(* as a text paste shows nothing first, and its result is its feedback.    *)
(* While a menu or the model picker holds the composer as its search,      *)
(* Ctrl+V starts a read of the text alone, for that search                 *)
(* ("search_text"): the text lands there only while that search still      *)
(* holds the composer for the agent that asked, on screen, and is dropped  *)
(* with a notice otherwise, never put in the composer, where the person    *)
(* did not paste it. Where in the composer the text or image lands, at the *)
(* place the person pressed Ctrl+V, is checked by the unit tests of        *)
(* src/core/input/editor_state.zig and app_input_runtime.zig, not here.    *)
(* The text read itself is the host's bounded read (a 2 second deadline),  *)
(* which does not see the cancel flag: the model ends it by ChildExits or  *)
(* TimeOut, never CancelKill. Shutdown waits for no text read whose host   *)
(* read runs: Exit leaves it, the exit's stop of every child ends its      *)
(* child, and the trace log says the read was left                         *)
(* (`clipboard_read.Runtime.leaveForExit`).                                *)
(*                                                                         *)
(* Each event the code handles is one action: Press (the terminal delivers *)
(* a key), ReadText, Paste, Quit, ChildExits, TimeOut, CancelKill,         *)
(* TextStart, Collect, Exit, Switch, Close, CloseFirst, Reopen, Borrow,    *)
(* Handoff, KeyField, and Hide. The environment acts through Press,        *)
(* ChildExits (osascript may also never exit: the action has no fairness), *)
(* Switch, Close, CloseFirst, Reopen, Borrow, Handoff, KeyField, and Hide. *)
(* Agent "main" is the first instance: /close may close it while another   *)
(* agent is open in slot "sub", which then takes the screen, and it never  *)
(* opens again. Slot "sub" holds one other agent at a time, and a new one  *)
(* opened after a close has the next generation, as a reused address       *)
(* would. Handoff is a scrollback handoff (/clear or /new) that a frame    *)
(* has not finished: its rows own the screen, so no hidden agent's         *)
(* transcript may be swapped onto it. KeyField opens or closes a secret    *)
(* entry: the inline masked key field (a typed `/provider ... api-key `,   *)
(* or a worker's Gemini key prompt), whose line holds the composer until   *)
(* its key saves, or, in the sign-in picker, which takes the composer's    *)
(* place, its staged key field or its sign-in code entry ("staged"). Hide  *)
(* is a turn that does not wait for the sign-in picker starting or ending: *)
(* while it runs the entry waits unseen ("hidden"), and the composer takes *)
(* the person's keys and pastes (#5646), so a paste key starts a read and  *)
(* its result lands there. While an entry holds the composer (inline, or   *)
(* staged and shown) nothing else writes it, so a read that would attach   *)
(* an image or paste text ends then is dropped with a notice, never held:  *)
(* held, Ctrl+V would read the clipboard text once the entry closes, when  *)
(* it may hold the key just pasted there. For the same reason a read that  *)
(* an entry opened during never lands, even once the entry has closed or   *)
(* while it is hidden, and no clipboard text read starts once an entry     *)
(* opened since the press. A read that writes nothing (no image for        *)
(* /paste, a timeout, a failure) says how it ended. While an entry takes   *)
(* keys, its keys go to it, so no paste key reaches fx then. While the     *)
(* inline field's key saves, its line still holds the composer but keys    *)
(* reach the composer: Ctrl+V is refused with a notice before any read,    *)
(* and /paste, which reads only an image, is let through, a superset of    *)
(* fx.                                                                     *)
(*                                                                         *)
(* A text read checks the secret entries twice. The loop checks before it  *)
(* starts the read, and the read's task checks again, right before it      *)
(* starts the host's read (TextStart, `clipboard_read.SecretGuard`): an    *)
(* entry may open between the two, after the loop's check. The task's     *)
(* check and the start of the host's read are one step here; in the code   *)
(* they are consecutive statements on the task's thread, and the host's    *)
(* read takes the clipboard as it is when it runs.                         *)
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
(*   paste_reads_text /paste goes on to read the clipboard text when it    *)
(*                    finds no image, as Ctrl+V does                       *)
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
(*   blocking_text    fx before N904: the loop reads a search's clipboard  *)
(*                    text itself, within the read's deadline              *)
(*   search_to_composer a search's text whose search closed goes into the  *)
(*                    composer, as Ctrl+V's text with no image does        *)
(*   no_task_check    the text read's task skips its own check, so a       *)
(*                    secret entry that opens after the loop's check does  *)
(*                    not stop the read                                    *)
(*   await_text       fx after #5781: shutdown awaits a text read, whose   *)
(*                    host read does not see the cancel flag               *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS Variant, MaxPastes, MaxGen

Variants == {"fixed", "blocking", "no_guard", "no_timeout", "no_cancel", "screen_agent",
             "drop_hidden", "no_forget", "no_forget_first", "no_borrow_check",
             "no_handoff_check", "silent_drop", "text_to_screen", "paste_reads_text",
             "no_key_check", "inline_only", "no_open_mark", "hidden_drops", "no_press_check",
             "blocking_text", "search_to_composer", "no_task_check", "await_text"}
Slots == {"main", "sub"}
\* "paste" is /paste or an empty paste, "ctrlv" is Ctrl+V.
Keys == {"text", "paste", "ctrlv", "quit"}
PasteKeys == {"paste", "ctrlv"}
Results == {"image", "no_image", "failed"}
\* A read of the clipboard text alone: the one Ctrl+V's image read goes on
\* with, and a search's.
TextModes == {"ctrlv_text", "search_text"}
\* "hidden" is a staged field that a running turn hides.
KeyKinds == {"inline", "staged", "hidden"}
Agents == [slot: Slots, gen: 0..MaxGen]
NoAgent == [slot |-> "none", gen |-> 0]
Outs == {"none", "reading", "busy", "skipped", "search", "search_closed", "inserted", "text",
         "no_image", "failed", "timed_out", "dropped", "freed", "left"}

VARIABLES
    app,       \* "running", "stopping" (shutdown started), or "exited"
    loop,      \* "free", or "waiting" while the input loop itself waits on a clipboard tool
    job,       \* the runtime: "idle", "reading", or "done" (outcome waiting for the loop)
    alive,     \* clipboard tools running: osascript, or the host's text read
    cancel,    \* the runtime's cancel flag
    result,    \* the outcome the runtime holds: "none", a Result, "timed_out", "cancelled",
               \* or "refused" (the text read's task saw a secret entry open and read nothing)
    req,       \* the agent that asked, or NoAgent
    mode,      \* what the read is: "none", "notice" (/paste), "paste_text" (Ctrl+V's
               \* image read), or a TextMode
    textStep,  \* a text read's task: "check" before its own check, "reading" after it
               \* started the host's read, or "none"
    gone,      \* the agent that asked has closed and was forgotten
    screen,    \* the slot on screen
    mainOpen,  \* the first instance, in slot "main", is open
    open,      \* slot "sub" holds an open agent
    gen,       \* the generation of the agent in slot "sub"
    borrowed,  \* a menu or the model picker holds the composer as its search
    handoff,   \* a scrollback handoff is pending
    key,       \* a key the terminal delivered and the loop has not read: "none" or a Key
    pastes,    \* paste keys delivered, bounded by MaxPastes
    started,   \* reads started; Ctrl+V's text read counts with its image read
    settled,   \* reads whose outcome reached the user or the trace log
    wrong,     \* an image or clipboard text went to an agent that did not ask for it
    misdropped,\* an image or Ctrl+V's text was dropped while the agent that asked was open
    clobbered, \* an image or clipboard text went into the composer the model picker held
    lost,      \* an image or clipboard text went into an agent that had closed
    swapped,   \* a hidden agent's transcript was swapped in during a scrollback handoff
    textForPaste, \* /paste read or pasted clipboard text
    waited,    \* shutdown waited for the read's deadline
    keyField,  \* a secret entry is open
    keyed,     \* an image or clipboard text landed while a key entry held the composer
    keyKind,   \* the open entry's kind, a KeyKind, or "none"
    openedDuring, \* a secret entry opened since the press, while a read ran or waited
    leaked,    \* an image or clipboard text landed from a read a secret entry opened during
    heldStart, \* the running read began while a key entry held the composer
    heldText,  \* the clipboard text was read for a press made while a key entry held the composer
    lateText,  \* a clipboard text read started after a secret entry opened since the press
    searchLeaked, \* a search's clipboard text went into the composer
    out        \* what the last step showed

vars == <<app, loop, job, alive, cancel, result, req, mode, textStep, gone, screen, mainOpen, open,
          gen, borrowed, handoff, key, pastes, started, settled, wrong, misdropped, clobbered, lost,
          swapped, textForPaste, waited, keyField, keyed, keyKind, openedDuring, leaked, heldStart,
          heldText, lateText, searchLeaked, out>>

\* What the checks record.
marks == <<wrong, misdropped, clobbered, lost, swapped, textForPaste, waited, keyed, leaked,
           heldText, lateText, searchLeaked>>
\* What only the agents, the composer, and the person change.
world == <<screen, mainOpen, open, gen, borrowed, handoff, keyField, keyKind>>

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
    /\ result = "none" /\ req = NoAgent /\ mode = "none" /\ textStep = "none" /\ gone = FALSE
    /\ screen = "main" /\ mainOpen = TRUE /\ open = FALSE /\ gen = 0 /\ borrowed = FALSE
    /\ handoff = FALSE /\ key = "none" /\ pastes = 0 /\ started = 0 /\ settled = 0
    /\ wrong = FALSE /\ misdropped = FALSE /\ clobbered = FALSE /\ lost = FALSE
    /\ swapped = FALSE /\ textForPaste = FALSE /\ waited = FALSE /\ keyField = FALSE
    /\ keyed = FALSE /\ keyKind = "none" /\ openedDuring = FALSE /\ leaked = FALSE
    /\ heldStart = FALSE /\ heldText = FALSE /\ lateText = FALSE /\ searchLeaked = FALSE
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
    /\ UNCHANGED <<app, loop, job, alive, cancel, result, req, mode, textStep, gone, started,
                   settled, openedDuring, heldStart>>
    /\ UNCHANGED world /\ UNCHANGED marks

ReadText ==
    /\ Running /\ key = "text"
    /\ key' = "none" /\ out' = "none"
    /\ UNCHANGED <<app, loop, job, alive, cancel, result, req, mode, textStep, gone, pastes,
                   started, settled, openedDuring, heldStart>>
    /\ UNCHANGED world /\ UNCHANGED marks

\* Ctrl+V or /paste. While a key entry holds the composer, Ctrl+V is refused
\* with a notice before any read (`app_input_runtime` `refuseCtrlVOverKeyEntry`):
\* the clipboard may hold the key the entry takes or saves. While a menu or
\* the model picker holds the composer as its search, no image read starts:
\* Ctrl+V starts a read of the clipboard text alone for the search, whose
\* task checks the secret entries before it reads, and /paste is skipped.
\* Only /paste shows that its read started; a refused second read shows
\* "busy" for either key.
Paste ==
    /\ Running /\ key \in PasteKeys
    /\ key' = "none"
    /\ IF key = "ctrlv" /\ KeyHolds /\ Variant # "no_press_check"
          THEN /\ out' = "dropped"
               /\ UNCHANGED <<loop, job, alive, req, mode, textStep, gone, started, heldStart>>
       ELSE IF borrowed /\ key = "paste"
          THEN /\ out' = "skipped"
               /\ UNCHANGED <<loop, job, alive, req, mode, textStep, gone, started, heldStart>>
       ELSE IF job = "idle" \/ Variant = "no_guard"
          THEN LET forSearch == key = "ctrlv" /\ borrowed
               IN /\ job' = "reading" /\ req' = Current(screen)
                  \* A text read starts the host's read only after its task's check.
                  /\ alive' = IF forSearch THEN alive ELSE alive + 1
                  /\ textStep' = IF forSearch THEN "check" ELSE "none"
                  /\ mode' = IF key = "paste" THEN "notice"
                             ELSE IF forSearch THEN "search_text"
                             ELSE "paste_text"
                  /\ gone' = FALSE /\ started' = started + 1
                  /\ out' = IF key = "ctrlv" THEN "none" ELSE "reading"
                  /\ loop' = IF Variant = "blocking" \/ (Variant = "blocking_text" /\ forSearch)
                             THEN "waiting" ELSE "free"
                  /\ heldStart' = KeyHolds
          ELSE /\ out' = "busy"
               /\ UNCHANGED <<loop, job, alive, req, mode, textStep, gone, started, heldStart>>
    /\ UNCHANGED <<app, cancel, result, pastes, settled, openedDuring>>
    /\ UNCHANGED world /\ UNCHANGED marks

Quit ==
    /\ Running /\ key = "quit"
    /\ key' = "none" /\ app' = "stopping"
    /\ cancel' = (Variant \notin {"no_cancel", "blocking"})
    /\ out' = "none"
    /\ UNCHANGED <<loop, job, alive, result, req, mode, textStep, gone, pastes, started, settled,
                   openedDuring, heldStart>>
    /\ UNCHANGED world /\ UNCHANGED marks

\* The read's clipboard tool ends on its own with result r. A read of the
\* text alone finds no image: "no_image" is its answer, with or without
\* text.
ChildExits(r) ==
    /\ job = "reading" /\ alive > 0 /\ r \in Results
    /\ (mode \in TextModes => r # "image")
    /\ alive' = alive - 1 /\ job' = "done" /\ result' = r /\ out' = "none"
    /\ UNCHANGED <<app, loop, cancel, req, mode, textStep, gone, key, pastes, started, settled,
                   openedDuring, heldStart>>
    /\ UNCHANGED world /\ UNCHANGED marks

\* The exit waits for no text read whose host read runs: that read does not
\* see the cancel flag and could run to its deadline.
ExitLeavesText == mode \in TextModes /\ textStep = "reading" /\ Variant # "await_text"

\* osascript's task checks the cancel flag before the deadline, so after
\* Quit only CancelKill stops it. The host's text read does not see the
\* flag and runs to its own deadline.
TimeOut ==
    /\ job = "reading" /\ alive > 0 /\ (~cancel \/ mode \in TextModes)
    /\ Variant \notin {"no_timeout", "blocking"}
    /\ alive' = alive - 1 /\ job' = "done" /\ result' = "timed_out" /\ out' = "none"
    /\ waited' = (waited \/ (app = "stopping" /\ ~ExitLeavesText))
    /\ UNCHANGED <<app, loop, cancel, req, mode, textStep, gone, key, pastes, started, settled,
                   openedDuring, heldStart>>
    /\ UNCHANGED world
    /\ UNCHANGED <<wrong, misdropped, clobbered, lost, swapped, textForPaste, keyed, leaked,
                   heldText, lateText, searchLeaked>>

CancelKill ==
    /\ job = "reading" /\ alive > 0 /\ cancel /\ mode \notin TextModes
    /\ alive' = alive - 1 /\ job' = "done" /\ result' = "cancelled" /\ out' = "none"
    /\ UNCHANGED <<app, loop, cancel, req, mode, textStep, gone, key, pastes, started, settled,
                   openedDuring, heldStart>>
    /\ UNCHANGED world /\ UNCHANGED marks

\* A text read's task checks, right before it starts the host's read, that
\* no secret entry opened since the press (`clipboard_read.SecretGuard`),
\* whose count the loop bumps the moment one opens. When one did, it reads
\* nothing and ends as "refused"; otherwise it starts the host's read.
TextStart ==
    /\ job = "reading" /\ textStep = "check"
    /\ IF openedDuring /\ Variant # "no_task_check"
          THEN /\ job' = "done" /\ result' = "refused" /\ textStep' = "none"
               /\ UNCHANGED <<alive, heldText, lateText>>
          ELSE /\ alive' = alive + 1 /\ textStep' = "reading"
               /\ lateText' = (lateText \/ openedDuring)
               /\ heldText' = (heldText \/ heldStart)
               /\ UNCHANGED <<job, result>>
    /\ out' = "none"
    /\ UNCHANGED <<app, loop, cancel, req, mode, gone, key, pastes, started, settled,
                   openedDuring, heldStart>>
    /\ UNCHANGED world
    /\ UNCHANGED <<wrong, misdropped, clobbered, lost, swapped, textForPaste, waited, keyed,
                   leaked, searchLeaked>>

\* The loop's fact collection takes the outcome. It waits while a scrollback
\* handoff is pending. While a key entry holds the composer it drops an
\* outcome that would write the composer with a notice, and shows any other
\* as it ended; otherwise a read for the composer waits while the model
\* picker holds it, and a search's read does not. An outcome that a secret
\* entry opened during is dropped with a notice instead of landing
\* (`provider_picker_runtime.Runtime.lateComposerWrite`). When Ctrl+V's
\* image read found no image and nothing drops it, the loop goes on with
\* the text read, for the same agent, in the same step. The fx before this
\* change took the read inside the paste, with the loop waiting.
KeyDrops ==
    /\ (IF Variant = "hidden_drops" THEN keyField ELSE KeyHolds)
    /\ Variant # "no_key_check" /\ (Variant # "inline_only" \/ keyKind = "inline")

\* Ctrl+V's image read found no image, so its text read is next.
GoesOn == /\ mode \notin TextModes /\ result = "no_image"
          /\ (mode = "paste_text" \/ Variant = "paste_reads_text")

\* What the loop's check refuses: a secret entry opened during the read, or
\* the text read's task saw one open.
Refused == (openedDuring /\ Variant # "no_open_mark") \/ result = "refused"

Keep == IF Variant = "screen_agent" THEN TRUE
        ELSE IF Variant = "drop_hidden" THEN req.slot = screen /\ ~gone
        ELSE Seems(req)

CollectGuard ==
    /\ app = "running" /\ job = "done"
    /\ (IF Variant \in {"blocking", "blocking_text"} THEN TRUE ELSE loop = "free")
    /\ (~handoff \/ Variant = "no_handoff_check")
    /\ (KeyDrops \/ ~borrowed \/ mode = "search_text" \/ Variant = "no_borrow_check")

\* The loop's check passes, and the text read starts in a new task, which
\* checks again before it reads (TextStart).
CollectGoesOn ==
    /\ CollectGuard /\ GoesOn /\ Keep /\ ~KeyDrops /\ ~Refused
    /\ job' = "reading" /\ mode' = "ctrlv_text" /\ textStep' = "check"
    /\ result' = "none" /\ out' = "none" /\ loop' = "free"
    /\ textForPaste' = (textForPaste \/ mode = "notice")
    /\ UNCHANGED <<app, alive, cancel, req, gone, key, pastes, started, settled, openedDuring,
                   heldStart>>
    /\ UNCHANGED world
    /\ UNCHANGED <<wrong, misdropped, clobbered, lost, swapped, waited, keyed, leaked, heldText,
                   lateText, searchLeaked>>

\* The loop takes the outcome and the read ends. A read for an agent that
\* closed is dropped, with a notice on screen only when it held an image;
\* anything else goes to the agent that asked, which a hidden one shows on
\* its own transcript: an image, Ctrl+V's clipboard text, or a notice.
CollectEnds ==
    /\ CollectGuard /\ ~(GoesOn /\ Keep /\ ~KeyDrops /\ ~Refused)
    /\ LET forSearch == mode = "search_text"
           inSearch == forSearch /\ borrowed /\ req.slot = screen /\ Seems(req)
           textLands == mode = "ctrlv_text" /\ result = "no_image"
           lands == result = "image" \/ textLands
           writes == lands \/ GoesOn \/ result = "refused" \/ (forSearch /\ result = "no_image")
           target == IF Variant = "screen_agent" \/ (Variant = "text_to_screen" /\ textLands)
                        THEN Current(screen)
                     ELSE IF Variant = "no_forget" /\ req.slot = "sub" THEN Current("sub")
                     ELSE req
       IN IF ~forSearch /\ ~Keep
             THEN /\ out' = "dropped"
                  /\ misdropped' = (misdropped \/ ((lands \/ GoesOn) /\ IsOpen(req)))
                  /\ UNCHANGED <<wrong, clobbered, lost, swapped, keyed, leaked, searchLeaked>>
          ELSE IF writes /\ (KeyDrops \/ Refused)
             THEN /\ out' = "dropped"
                  \* Dropped with neither reason: the person's own paste.
                  /\ misdropped' = (misdropped \/ (~KeyHolds /\ ~openedDuring))
                  /\ UNCHANGED <<wrong, clobbered, lost, swapped, keyed, leaked, searchLeaked>>
          \* A search's text goes into the search that asked for it, which is
          \* the composer's query, not its draft; once that search has closed
          \* it has nowhere to go and is dropped with a notice.
          ELSE IF forSearch /\ inSearch
             THEN /\ out' = IF result = "no_image" THEN "search" ELSE result
                  /\ wrong' = (wrong \/ Current(screen) # req)
                  /\ lost' = (lost \/ ~IsOpen(req))
                  /\ keyed' = (keyed \/ (KeyHolds /\ result = "no_image"))
                  /\ leaked' = (leaked \/ (openedDuring /\ result = "no_image"))
                  /\ UNCHANGED <<misdropped, clobbered, swapped, searchLeaked>>
          ELSE IF forSearch /\ Variant = "search_to_composer" /\ result = "no_image" /\ Seems(req)
             THEN /\ out' = "text"
                  /\ searchLeaked' = TRUE
                  /\ UNCHANGED <<wrong, misdropped, clobbered, lost, swapped, keyed, leaked>>
          ELSE IF forSearch
             THEN /\ out' = "search_closed"
                  /\ UNCHANGED <<wrong, misdropped, clobbered, lost, swapped, keyed, leaked,
                                 searchLeaked>>
          ELSE IF lands
             THEN /\ out' = IF result = "image" THEN "inserted" ELSE "text"
                  /\ wrong' = (wrong \/ target # req)
                  /\ clobbered' = (clobbered \/ (borrowed /\ target.slot = screen))
                  /\ lost' = (lost \/ ~IsOpen(target))
                  /\ swapped' = (swapped \/ (handoff /\ target.slot # screen))
                  /\ keyed' = (keyed \/ KeyHolds)
                  /\ leaked' = (leaked \/ openedDuring)
                  /\ UNCHANGED <<misdropped, searchLeaked>>
             ELSE /\ out' = result
                  /\ swapped' = (swapped \/ (handoff /\ req.slot # screen))
                  /\ UNCHANGED <<wrong, misdropped, clobbered, lost, keyed, leaked, searchLeaked>>
    /\ job' = "idle" /\ result' = "none" /\ req' = NoAgent /\ mode' = "none"
    /\ textStep' = "none" /\ gone' = FALSE /\ openedDuring' = FALSE /\ heldStart' = FALSE
    /\ settled' = settled + 1 /\ loop' = "free"
    /\ UNCHANGED <<app, alive, cancel, key, pastes, started, textForPaste, waited, heldText,
                   lateText>>
    /\ UNCHANGED world

Collect == CollectGoesOn \/ CollectEnds

\* Shutdown frees an outcome nobody collected, logging it as dropped, and
\* leaves a text read whose host read still runs, logging it as left: the
\* exit's stop of every child ends its child (`closer.finishExit`).
Exit ==
    /\ app = "stopping" /\ (job # "reading" \/ ExitLeavesText)
    /\ app' = "exited"
    /\ settled' = IF (result # "none" \/ job = "reading") /\ Variant # "silent_drop"
                  THEN settled + 1 ELSE settled
    /\ out' = CASE job = "reading" -> "left"
                 [] result # "none" -> "freed"
                 [] OTHER -> "none"
    /\ alive' = 0
    /\ job' = "idle" /\ result' = "none" /\ req' = NoAgent /\ mode' = "none" /\ textStep' = "none"
    /\ gone' = FALSE /\ openedDuring' = FALSE /\ heldStart' = FALSE
    /\ UNCHANGED <<loop, cancel, key, pastes, started>>
    /\ UNCHANGED world /\ UNCHANGED marks

\* The read's own variables, which the agents and the person leave alone.
readVars == <<app, loop, job, alive, cancel, result, req, mode, textStep, key, pastes, started,
              settled, heldStart>>

Switch ==
    /\ Running /\ open /\ mainOpen
    /\ screen' = IF screen = "main" THEN "sub" ELSE "main"
    /\ out' = "none"
    /\ UNCHANGED readVars
    /\ UNCHANGED <<gone, mainOpen, open, gen, borrowed, handoff, keyField, keyKind, openedDuring>>
    /\ UNCHANGED marks

\* The agent in slot "sub" closes; the forget hook marks it gone when it is
\* the agent that asked. Closing the only open agent ends fx, as Quit does.
Close ==
    /\ Running /\ open /\ mainOpen
    /\ open' = FALSE /\ screen' = "main"
    /\ gone' = (gone \/ (req.slot = "sub" /\ req.gen = gen))
    /\ out' = "none"
    /\ UNCHANGED readVars
    /\ UNCHANGED <<mainOpen, gen, borrowed, handoff, keyField, keyKind, openedDuring>>
    /\ UNCHANGED marks

\* /close on the first instance while another agent is open: that agent
\* takes the screen, and the forget hook marks the first instance gone when
\* it is the agent that asked.
CloseFirst ==
    /\ Running /\ mainOpen /\ open
    /\ mainOpen' = FALSE /\ screen' = "sub"
    /\ gone' = (gone \/ (req.slot = "main" /\ Variant # "no_forget_first"))
    /\ out' = "none"
    /\ UNCHANGED readVars
    /\ UNCHANGED <<open, gen, borrowed, handoff, keyField, keyKind, openedDuring>>
    /\ UNCHANGED marks

Reopen ==
    /\ Running /\ ~open /\ gen < MaxGen
    /\ open' = TRUE /\ gen' = gen + 1 /\ out' = "none"
    /\ UNCHANGED readVars
    /\ UNCHANGED <<gone, screen, mainOpen, borrowed, handoff, keyField, keyKind, openedDuring>>
    /\ UNCHANGED marks

Borrow ==
    /\ Running
    /\ borrowed' = ~borrowed /\ out' = "none"
    /\ UNCHANGED readVars
    /\ UNCHANGED <<gone, screen, mainOpen, open, gen, handoff, keyField, keyKind, openedDuring>>
    /\ UNCHANGED marks

\* /clear or /new starts a scrollback handoff, and a later frame ends it.
Handoff ==
    /\ Running
    /\ handoff' = ~handoff /\ out' = "none"
    /\ UNCHANGED readVars
    /\ UNCHANGED <<gone, screen, mainOpen, open, gen, borrowed, keyField, keyKind, openedDuring>>
    /\ UNCHANGED marks

\* A secret entry of kind k opens, or the open one takes its last key and
\* closes. One that opens while a read runs or waits to be collected marks
\* that read for the loop (`clipboard_read.Runtime.noteKeyEntriesOpened`),
\* and the count a text read's task checks moves at once
\* (`auth_runtime.Runtime.secretEntriesCounter`).
KeyField(k) ==
    /\ Running /\ k \in KeyKinds
    /\ keyField' = ~keyField
    /\ keyKind' = IF keyField THEN "none" ELSE k
    /\ openedDuring' = (openedDuring \/ (~keyField /\ job # "idle"))
    /\ out' = "none"
    /\ UNCHANGED readVars
    /\ UNCHANGED <<gone, screen, mainOpen, open, gen, borrowed, handoff>>
    /\ UNCHANGED marks

\* A turn that does not wait for the staged field starts, and hides it, or
\* ends, and shows it. No secret entry opens, so no read is marked.
Hide ==
    /\ Running /\ keyKind \in {"staged", "hidden"}
    /\ keyKind' = IF keyKind = "staged" THEN "hidden" ELSE "staged"
    /\ out' = "none"
    /\ UNCHANGED readVars
    /\ UNCHANGED <<gone, screen, mainOpen, open, gen, borrowed, handoff, keyField, openedDuring>>
    /\ UNCHANGED marks

Next ==
    \/ \E k \in Keys : Press(k)
    \/ ReadText \/ Paste \/ Quit
    \/ \E r \in Results : ChildExits(r)
    \/ TimeOut \/ CancelKill \/ TextStart \/ Collect \/ Exit
    \/ Switch \/ Close \/ CloseFirst \/ Reopen \/ Borrow \/ Handoff \/ \E k \in KeyKinds : KeyField(k)
    \/ Hide

\* osascript may hang, so ChildExits has no fairness, and the person may
\* never quit or close the picker. Everything fx does itself is fair.
Fairness ==
    /\ WF_vars(ReadText) /\ WF_vars(Paste) /\ WF_vars(Quit)
    /\ WF_vars(TimeOut) /\ WF_vars(CancelKill) /\ WF_vars(TextStart) /\ WF_vars(Collect)
    /\ WF_vars(Exit)

Spec == Init /\ [][Next]_vars /\ Fairness

TypeOK ==
    /\ app \in {"running", "stopping", "exited"} /\ loop \in {"free", "waiting"}
    /\ job \in {"idle", "reading", "done"} /\ alive \in 0..MaxPastes /\ cancel \in BOOLEAN
    /\ result \in {"none", "timed_out", "cancelled", "refused"} \cup Results
    /\ req \in Agents \cup {NoAgent} /\ mode \in {"none", "notice", "paste_text"} \cup TextModes
    /\ textStep \in {"none", "check", "reading"}
    /\ gone \in BOOLEAN /\ screen \in Slots /\ mainOpen \in BOOLEAN /\ open \in BOOLEAN
    /\ textForPaste \in BOOLEAN /\ gen \in 0..MaxGen /\ borrowed \in BOOLEAN
    /\ handoff \in BOOLEAN /\ lost \in BOOLEAN /\ swapped \in BOOLEAN
    /\ keyField \in BOOLEAN /\ keyed \in BOOLEAN /\ keyKind \in KeyKinds \cup {"none"}
    /\ (keyField <=> keyKind # "none") /\ openedDuring \in BOOLEAN /\ leaked \in BOOLEAN
    /\ heldStart \in BOOLEAN /\ heldText \in BOOLEAN /\ lateText \in BOOLEAN
    /\ searchLeaked \in BOOLEAN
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
\* It is dropped only when that agent has closed, while a key entry holds
\* the composer (KeyFieldUntouched), when a secret entry opened during the
\* read (NoWriteAfterKeyFieldOpened), or, read for a search, once that
\* search has closed (SearchTextStaysInSearch): the person's own Ctrl+V or
\* /paste while a turn hides a staged field lands in the composer they see.
DropOnlyWhenClosed == ~misdropped
\* And then it is dropped: it never goes into the closed agent.
NothingIntoClosed == ~lost
\* Never into the composer the model picker holds.
PickerComposerUntouched == ~clobbered
\* Nothing lands while a key entry holds the composer: neither in its line,
\* where the key would mix with clipboard text, nor anywhere else, where
\* Ctrl+V's text read could take the key the person just pasted into it.
KeyFieldUntouched == ~keyed
\* And a read that a secret entry opened during never lands, even once the
\* entry has closed or while a turn hides it: the clipboard may now hold the
\* key the person copied for it.
NoWriteAfterKeyFieldOpened == ~leaked
\* Ctrl+V never reads the clipboard text for a press made while a key entry
\* held the composer, then or once the entry has closed: the clipboard may
\* hold the key the entry takes or saves.
NoTextReadUnderKeyEntry == ~heldText
\* No clipboard text read starts once a secret entry opened since the
\* press, even one that opened after the loop's own check (`RULES.md`
\* R4.8).
NoTextReadAfterSecretEntryOpened == ~lateText
\* No hidden agent's transcript goes onto the screen a scrollback handoff
\* still owns (src/ui/transcript/runtime.zig swapSlot).
NoSwapDuringHandoff == ~swapped
\* Text read for a search goes only into that search, never into the
\* composer, where the person did not paste it.
SearchTextStaysInSearch == ~searchLeaked
\* /paste stays image only: with no image it shows a notice and reads no text.
PasteStaysImageOnly == ~textForPaste
\* Shutdown stops osascript through the cancel flag and leaves a text read
\* to the exit's stop, never waiting out either deadline.
ShutdownNeverWaitsForDeadline == ~waited
\* Every read reaches the user or the trace log, and no child outlives fx.
EveryReadSettles == app = "exited" => (settled = started /\ alive = 0)
NoReadAfterExit == app = "exited" => job = "idle"

\* For clipboard-read-mutation-no-task-check-image.cfg: no menu search, so
\* the only text read is the one Ctrl+V's image read goes on with.
WithoutSearch == ~borrowed

\* A key the person types is read.
KeysAreRead == key # "none" ~> key = "none"
\* No read lasts forever, even when osascript never exits.
ReadEnds == job = "reading" ~> job # "reading"
ShutdownEnds == app = "stopping" ~> app = "exited"
=============================================================================
