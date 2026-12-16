--------------------------- MODULE ClipboardTraces ---------------------------
(***************************************************************************)
(* Sample runs for TraceClipboardRead, which check.sh requires to be       *)
(* accepted or rejected. The driver writes its own ClipboardTraces.tla,    *)
(* with DriverTrace, next to a copy of the specs for each run it checks.   *)
(***************************************************************************)

\* Ctrl+V, which starts silently, typing while osascript runs, a refused
\* second Ctrl+V, the image.
ImageTrace == <<
    [name |-> "Press", key |-> "ctrlv"], [name |-> "Paste", seen |-> "none"],
    [name |-> "Press", key |-> "text"], [name |-> "Read"],
    [name |-> "Press", key |-> "ctrlv"], [name |-> "Paste", seen |-> "busy"],
    [name |-> "ChildExits", result |-> "image"], [name |-> "Collect", seen |-> "inserted"]
>>

\* A hung osascript stops at the deadline, and the next Ctrl+V reads again;
\* with no image the loop goes on with the text read, and pastes the text.
TimeoutTrace == <<
    [name |-> "Press", key |-> "ctrlv"], [name |-> "Paste", seen |-> "none"],
    [name |-> "TimeOut"], [name |-> "Collect", seen |-> "timed_out"],
    [name |-> "Press", key |-> "ctrlv"], [name |-> "Paste", seen |-> "none"],
    [name |-> "ChildExits", result |-> "no_image"], [name |-> "Collect", seen |-> "none"],
    [name |-> "TextStart"], [name |-> "ChildExits", result |-> "no_image"],
    [name |-> "Collect", seen |-> "text"]
>>

\* /paste says it is reading and, with no image, shows the notice; Ctrl+V
\* starts silently and, with no image, goes on with the text read and
\* pastes the text.
NoImageTrace == <<
    [name |-> "Press", key |-> "paste"], [name |-> "Paste", seen |-> "reading"],
    [name |-> "ChildExits", result |-> "no_image"], [name |-> "Collect", seen |-> "no_image"],
    [name |-> "Press", key |-> "ctrlv"], [name |-> "Paste", seen |-> "none"],
    [name |-> "ChildExits", result |-> "no_image"], [name |-> "Collect", seen |-> "none"],
    [name |-> "TextStart"], [name |-> "ChildExits", result |-> "no_image"],
    [name |-> "Collect", seen |-> "text"]
>>

\* A /paste that pastes clipboard text is not the design.
PasteTextTrace == <<
    [name |-> "Press", key |-> "paste"], [name |-> "Paste", seen |-> "reading"],
    [name |-> "ChildExits", result |-> "no_image"], [name |-> "Collect", seen |-> "text"]
>>

\* /quit during a read: osascript is killed, then fx exits.
QuitTrace == <<
    [name |-> "Press", key |-> "ctrlv"], [name |-> "Paste", seen |-> "none"],
    [name |-> "Press", key |-> "quit"], [name |-> "Quit"],
    [name |-> "CancelKill"], [name |-> "Exit"]
>>

\* fx before this change: /paste shows nothing while osascript runs.
SilentPasteTrace == <<
    [name |-> "Press", key |-> "paste"], [name |-> "Paste", seen |-> "none"]
>>

\* fx before this change: a key typed while osascript runs is not read.
StalledTrace == <<
    [name |-> "Press", key |-> "ctrlv"], [name |-> "Paste", seen |-> "none"],
    [name |-> "Press", key |-> "text"], [name |-> "Stalled"]
>>
=============================================================================
