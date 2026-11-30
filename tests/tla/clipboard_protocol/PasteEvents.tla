---------------------------- MODULE PasteEvents ----------------------------
(***************************************************************************)
(* Kitty paste events (DECSET ?5522h / OSC 5522) for fx, Design A of       *)
(* docs/ghostty-paste-events/plan.md.                                      *)
(*                                                                         *)
(* fx sets mode 5522 at startup (non-tmux) and resets it on every exit     *)
(* path (normal exit, signal/hangup, Ctrl+Z suspend; set again on resume). *)
(* When the person pastes with mode 5522 on, the terminal sends an         *)
(* unsolicited listing: OK(pw) -> DATA(mime list) -> DONE. fx records the  *)
(* input owner when the listing finishes (DONE), picks text first (even  *)
(* if image/png is also listed), picks image/png only when the list has no *)
(* text and that recorded owner is composer (else notice/drop), and sends  *)
(* one read with pw.                                                      *)
(*                                                                         *)
(* Keys the person types can arrive between any two packets and may change *)
(* the current owner; they are never mistaken for reply bytes, and listing *)
(* or reply bytes never reach a text box. At most one clipboard request is *)
(* outstanding at a time (a listing arriving while Ctrl+V or an earlier    *)
(* paste read is open is dropped with a busy notice). Passwords are        *)
(* single-use: a second read with the same password gets EPERM. When a   *)
(* paste event's read ends with EPERM (clipboard-read = deny), fx turns    *)
(* mode 5522 off for the rest of the session (?5522l; later re-arms, frame *)
(* resets, and Ctrl+Z resumes must not turn it back on), settles that      *)
(* paste with a notice, and receives later pastes as bracketed text pastes *)
(* to the current owner with no read.                                      *)
(*                                                                         *)
(* `Mutation` enables one deliberately broken rule (or `current_today`):   *)
(*   "current_today"               mode 5522 never set, listings dropped   *)
(*   "paste_uses_current_owner"    routes text to current owner at reply   *)
(*   "no_exit_mode_reset"          exit/suspend leaves mode 5522 on        *)
(*   "paste_attach_in_modal"       allows image/png when owner is modal    *)
(*   "listing_while_busy_accepted" accepts listing while read is open      *)
(*   "no_reply_deadline"           no timeout on stalled reply             *)
(*   "rearm_after_denial"          re-arm or resume re-enables after EPERM *)
(*   "overlap_fails_listing"       a second listing fails the open one         *)
(*   "dup_ok_busy"                 a repeat of the open listing's OK is busy  *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS MaxPastes, MaxKeys, MaxCtrlV, Mutation

ASSUME MaxPastes \in Nat \ {0}
ASSUME MaxKeys \in Nat
ASSUME MaxCtrlV \in Nat
ASSUME Mutation \in {"none", "current_today", "paste_uses_current_owner",
                     "no_exit_mode_reset", "paste_attach_in_modal",
                     "listing_while_busy_accepted", "no_reply_deadline",
                     "rearm_after_denial", "ctrl_v_always_asks",
                     "overlap_fails_listing", "dup_ok_busy"}

Owners == {"composer", "modal", "decision"}
MimeLists == {"png_only", "png_text", "text", "unknown", "empty"}
Settlements == {"attach", "text_paste", "notice"}

VARIABLES
    mode5522,         \* "off" or "on"
    pasteEventsDenied,\* TRUE once an EPERM denial disables 5522 for the session
    lifecycle,        \* "running", "suspended", "exited"
    activeOwner,      \* current UI input owner: "composer", "modal", "decision"
    pasteOwner,       \* owner recorded at listing DONE, or "none"
    recordedOwner,    \* [1..MaxPastes -> Owners \cup {"none"}]: recorded owner per paste
    phase,            \* "idle", "listing", "await_reply", "receiving"
    discardListing,   \* TRUE while consuming a busy-dropped listing's DATA/DONE
    ctrlVOpen,        \* TRUE while a Ctrl+V read is open
    openReads,        \* count of accepted open clipboard requests (Ctrl+V or paste)
    listingMimes,     \* MIME list from current listing, or "none"
    readKind,         \* "none", "image", "text"
    pwState,          \* "none", "fresh", "used", "expired"
    term,             \* packets waiting to be put on wire by the terminal
    wire,             \* tokens on their way to fx
    leaked,           \* TRUE if listing or reply bytes reached a text box
    pastesStarted,    \* number of paste events started
    activePaste,      \* paste index (1..MaxPastes) owning current listing/read, or 0
    settledCount,     \* [1..MaxPastes -> Nat]: number of settlements per paste
    imgCompPaste,     \* [1..MaxPastes -> BOOLEAN]: paste was png-only in composer
    pngTextCompPaste, \* [1..MaxPastes -> BOOLEAN]: paste was png+text in composer
    postDenialPaste,  \* [1..MaxPastes -> BOOLEAN]: paste arrived after denial
    attachedPaste,    \* [1..MaxPastes -> BOOLEAN]: paste settled as attach
    failedPaste,      \* [1..MaxPastes -> BOOLEAN]: paste failed / dropped busy
    lastSettlement,   \* last settlement kind, or "none"
    textOwner,        \* [1..MaxPastes -> Owners \cup {"none"}]: owner that got text_paste
    lastAttachOwner,  \* owner when last attach occurred, or "none"
    keys,             \* keys typed so far
    ctrlVs,           \* Ctrl+V reads started so far
    suspends,         \* Ctrl+Z suspends so far
    rearms,           \* mode re-arms / frame resets so far
    proven,           \* TRUE once a paste-event listing was accepted (paste events proven)
    askedUnproven     \* ghost: a Ctrl+V read started without that proof

vars == <<mode5522, pasteEventsDenied, lifecycle, activeOwner, pasteOwner,
          recordedOwner, phase, discardListing, ctrlVOpen, openReads,
          listingMimes, readKind, pwState, term, wire, leaked, pastesStarted,
          activePaste, settledCount, imgCompPaste, pngTextCompPaste,
          postDenialPaste, attachedPaste, failedPaste, lastSettlement,
          textOwner, lastAttachOwner, keys, ctrlVs, suspends, rearms, proven, askedUnproven>>

Tokens ==
    {<<"key", o>> : o \in Owners}
    \cup {<<"list_ok", p, m>> : p \in 1..MaxPastes, m \in MimeLists}
    \cup {<<"bracketed_paste", p>> : p \in 1..MaxPastes}
    \cup {<<"list_ok_dup">>, <<"list_data">>, <<"list_done">>,
          <<"reply_ok">>, <<"reply_data">>, <<"reply_done">>, <<"reply_eperm">>}

TypeOK ==
    /\ mode5522 \in {"off", "on"}
    /\ pasteEventsDenied \in BOOLEAN
    /\ lifecycle \in {"running", "suspended", "exited"}
    /\ activeOwner \in Owners
    /\ pasteOwner \in Owners \cup {"none"}
    /\ recordedOwner \in [1..MaxPastes -> Owners \cup {"none"}]
    /\ phase \in {"idle", "listing", "await_reply", "receiving"}
    /\ discardListing \in BOOLEAN
    /\ ctrlVOpen \in BOOLEAN
    /\ openReads \in Nat
    /\ listingMimes \in MimeLists \cup {"none"}
    /\ readKind \in {"none", "image", "text"}
    /\ pwState \in {"none", "fresh", "used", "expired"}
    /\ term \in Seq(Tokens)
    /\ wire \in Seq(Tokens)
    /\ leaked \in BOOLEAN
    /\ pastesStarted \in 0..MaxPastes
    /\ activePaste \in 0..MaxPastes
    /\ settledCount \in [1..MaxPastes -> 0..2]
    /\ imgCompPaste \in [1..MaxPastes -> BOOLEAN]
    /\ pngTextCompPaste \in [1..MaxPastes -> BOOLEAN]
    /\ postDenialPaste \in [1..MaxPastes -> BOOLEAN]
    /\ attachedPaste \in [1..MaxPastes -> BOOLEAN]
    /\ failedPaste \in [1..MaxPastes -> BOOLEAN]
    /\ lastSettlement \in Settlements \cup {"none"}
    /\ textOwner \in [1..MaxPastes -> Owners \cup {"none"}]
    /\ lastAttachOwner \in Owners \cup {"none"}
    /\ keys \in 0..MaxKeys
    /\ ctrlVs \in 0..MaxCtrlV
    /\ suspends \in 0..1
    /\ rearms \in 0..1
    /\ proven \in BOOLEAN
    /\ askedUnproven \in BOOLEAN

Init ==
    /\ mode5522 = IF Mutation = "current_today" THEN "off" ELSE "on"
    /\ pasteEventsDenied = FALSE
    /\ lifecycle = "running"
    /\ activeOwner = "composer"
    /\ pasteOwner = "none"
    /\ recordedOwner = [p \in 1..MaxPastes |-> "none"]
    /\ phase = "idle"
    /\ discardListing = FALSE
    /\ ctrlVOpen = FALSE
    /\ openReads = 0
    /\ listingMimes = "none"
    /\ readKind = "none"
    /\ pwState = "none"
    /\ term = <<>>
    /\ wire = <<>>
    /\ leaked = FALSE
    /\ pastesStarted = 0
    /\ activePaste = 0
    /\ settledCount = [p \in 1..MaxPastes |-> 0]
    /\ imgCompPaste = [p \in 1..MaxPastes |-> FALSE]
    /\ pngTextCompPaste = [p \in 1..MaxPastes |-> FALSE]
    /\ postDenialPaste = [p \in 1..MaxPastes |-> FALSE]
    /\ attachedPaste = [p \in 1..MaxPastes |-> FALSE]
    /\ failedPaste = [p \in 1..MaxPastes |-> FALSE]
    /\ lastSettlement = "none"
    /\ textOwner = [p \in 1..MaxPastes |-> "none"]
    /\ lastAttachOwner = "none"
    /\ keys = 0
    /\ ctrlVs = 0
    /\ suspends = 0
    /\ rearms = 0
    /\ proven = FALSE
    /\ askedUnproven = FALSE

-----------------------------------------------------------------------------
(* Person & lifecycle actions.                                             *)

TypeKey ==
    /\ lifecycle = "running"
    /\ keys < MaxKeys
    /\ \E nextOwner \in Owners :
        wire' = Append(wire, <<"key", nextOwner>>)
    /\ keys' = keys + 1
    /\ UNCHANGED <<mode5522, pasteEventsDenied, lifecycle, activeOwner,
                   pasteOwner, recordedOwner, phase, discardListing, ctrlVOpen,
                   openReads, listingMimes, readKind, pwState, term, leaked,
                   pastesStarted, activePaste, settledCount, imgCompPaste,
                   pngTextCompPaste, postDenialPaste, attachedPaste,
                   failedPaste, lastSettlement, textOwner, lastAttachOwner,
                   ctrlVs, suspends, rearms, proven, askedUnproven>>

\* Ctrl+V asks the terminal for its image only after a paste-event listing was
\* accepted and paste events were not denied. Local Linux only: macOS reads the
\* clipboard itself and SSH always asks, and neither is modelled here. Without
\* the proof, Ctrl+V is the text paste, which this model does not open a read for.
CtrlVAsksTerminal == proven /\ ~pasteEventsDenied

StartCtrlV ==
    /\ lifecycle = "running"
    /\ ctrlVs < MaxCtrlV
    /\ phase = "idle"
    /\ ~ctrlVOpen
    /\ (Mutation = "ctrl_v_always_asks" \/ CtrlVAsksTerminal)
    /\ askedUnproven' = (askedUnproven \/ ~CtrlVAsksTerminal)
    /\ ctrlVOpen' = TRUE
    /\ openReads' = openReads + 1
    /\ ctrlVs' = ctrlVs + 1
    /\ UNCHANGED <<mode5522, pasteEventsDenied, lifecycle, activeOwner,
                   pasteOwner, recordedOwner, phase, discardListing,
                   listingMimes, readKind, pwState, term, wire, leaked,
                   pastesStarted, activePaste, settledCount, imgCompPaste,
                   pngTextCompPaste, postDenialPaste, attachedPaste,
                   failedPaste, lastSettlement, textOwner, lastAttachOwner,
                   keys, suspends, rearms, proven>>

FinishCtrlV ==
    /\ lifecycle = "running"
    /\ ctrlVOpen
    /\ ctrlVOpen' = FALSE
    /\ openReads' = IF openReads > 0 THEN openReads - 1 ELSE 0
    /\ UNCHANGED <<mode5522, pasteEventsDenied, lifecycle, activeOwner,
                   pasteOwner, recordedOwner, phase, discardListing,
                   listingMimes, readKind, pwState, term, wire, leaked,
                   pastesStarted, activePaste, settledCount, imgCompPaste,
                   pngTextCompPaste, postDenialPaste, attachedPaste,
                   failedPaste, lastSettlement, textOwner, lastAttachOwner,
                   keys, ctrlVs, suspends, rearms, proven, askedUnproven>>

PersonPaste ==
    /\ lifecycle = "running"
    /\ pastesStarted < MaxPastes
    /\ term = <<>>
    /\ LET p == pastesStarted + 1 IN
       /\ pastesStarted' = p
       /\ postDenialPaste' = [postDenialPaste EXCEPT ![p] = pasteEventsDenied]
       /\ \E m \in MimeLists :
            /\ imgCompPaste' = [imgCompPaste EXCEPT ![p] =
                                (activeOwner = "composer" /\ m = "png_only"
                                 /\ ~ctrlVOpen /\ phase = "idle" /\ wire = <<>>
                                 /\ ~pasteEventsDenied)]
            /\ IF mode5522 = "on"
               THEN /\ term' = <<<<"list_ok", p, m>>, <<"list_data">>, <<"list_done">>>>
                    /\ pwState' = "fresh"
               ELSE IF pasteEventsDenied
               THEN /\ term' = <<<<"bracketed_paste", p>>>>
                    /\ UNCHANGED <<pwState, proven, askedUnproven>>
               ELSE /\ UNCHANGED <<term, pwState, proven, askedUnproven>>
    /\ UNCHANGED <<mode5522, pasteEventsDenied, lifecycle, activeOwner,
                   pasteOwner, recordedOwner, phase, discardListing, ctrlVOpen,
                   openReads, listingMimes, readKind, wire, leaked, activePaste,
                   settledCount, pngTextCompPaste, attachedPaste, failedPaste,
                   lastSettlement, textOwner, lastAttachOwner, keys, ctrlVs,
                   suspends, rearms, proven, askedUnproven>>

ExitNormal ==
    /\ lifecycle = "running"
    /\ lifecycle' = "exited"
    /\ mode5522' = IF Mutation = "no_exit_mode_reset" THEN mode5522 ELSE "off"
    /\ UNCHANGED <<pasteEventsDenied, activeOwner, pasteOwner, recordedOwner,
                   phase, discardListing, ctrlVOpen, openReads, listingMimes,
                   readKind, pwState, term, wire, leaked, pastesStarted,
                   activePaste, settledCount, imgCompPaste, pngTextCompPaste,
                   postDenialPaste, attachedPaste, failedPaste, lastSettlement,
                   textOwner, lastAttachOwner, keys, ctrlVs, suspends, rearms, proven, askedUnproven>>

ExitSignalOrHangup ==
    /\ lifecycle = "running"
    /\ lifecycle' = "exited"
    /\ mode5522' = IF Mutation = "no_exit_mode_reset" THEN mode5522 ELSE "off"
    /\ UNCHANGED <<pasteEventsDenied, activeOwner, pasteOwner, recordedOwner,
                   phase, discardListing, ctrlVOpen, openReads, listingMimes,
                   readKind, pwState, term, wire, leaked, pastesStarted,
                   activePaste, settledCount, imgCompPaste, pngTextCompPaste,
                   postDenialPaste, attachedPaste, failedPaste, lastSettlement,
                   textOwner, lastAttachOwner, keys, ctrlVs, suspends, rearms, proven, askedUnproven>>

Suspend ==
    /\ lifecycle = "running"
    /\ suspends < 1
    /\ suspends' = suspends + 1
    /\ lifecycle' = "suspended"
    /\ mode5522' = IF Mutation = "no_exit_mode_reset" THEN mode5522 ELSE "off"
    /\ UNCHANGED <<pasteEventsDenied, activeOwner, pasteOwner, recordedOwner,
                   phase, discardListing, ctrlVOpen, openReads, listingMimes,
                   readKind, pwState, term, wire, leaked, pastesStarted,
                   activePaste, settledCount, imgCompPaste, pngTextCompPaste,
                   postDenialPaste, attachedPaste, failedPaste, lastSettlement,
                   textOwner, lastAttachOwner, keys, ctrlVs, rearms, proven, askedUnproven>>

Resume ==
    /\ lifecycle = "suspended"
    /\ lifecycle' = "running"
    /\ mode5522' = IF Mutation = "current_today"
                   THEN "off"
                   ELSE IF pasteEventsDenied /\ Mutation # "rearm_after_denial"
                        THEN "off"
                        ELSE "on"
    /\ UNCHANGED <<pasteEventsDenied, activeOwner, pasteOwner, recordedOwner,
                   phase, discardListing, ctrlVOpen, openReads, listingMimes,
                   readKind, pwState, term, wire, leaked, pastesStarted,
                   activePaste, settledCount, imgCompPaste, pngTextCompPaste,
                   postDenialPaste, attachedPaste, failedPaste, lastSettlement,
                   textOwner, lastAttachOwner, keys, ctrlVs, suspends, rearms, proven, askedUnproven>>

RearmOrResetMode ==
    /\ lifecycle = "running"
    /\ mode5522 = "off"
    /\ rearms < 1
    /\ rearms' = rearms + 1
    /\ mode5522' = IF Mutation = "current_today"
                   THEN mode5522
                   ELSE IF pasteEventsDenied /\ Mutation # "rearm_after_denial"
                        THEN "off"
                        ELSE "on"
    /\ UNCHANGED <<pasteEventsDenied, lifecycle, activeOwner, pasteOwner,
                   recordedOwner, phase, discardListing, ctrlVOpen, openReads,
                   listingMimes, readKind, pwState, term, wire, leaked,
                   pastesStarted, activePaste, settledCount, imgCompPaste,
                   pngTextCompPaste, postDenialPaste, attachedPaste,
                   failedPaste, lastSettlement, textOwner, lastAttachOwner,
                   keys, ctrlVs, suspends, proven, askedUnproven>>

-----------------------------------------------------------------------------
(* Terminal packet transmission (keys may interleave between any packets). *)

TerminalSendPacket ==
    /\ lifecycle = "running"
    /\ term # <<>>
    /\ wire' = Append(wire, Head(term))
    /\ term' = Tail(term)
    /\ UNCHANGED <<mode5522, pasteEventsDenied, lifecycle, activeOwner,
                   pasteOwner, recordedOwner, phase, discardListing, ctrlVOpen,
                   openReads, listingMimes, readKind, pwState, leaked,
                   pastesStarted, activePaste, settledCount, imgCompPaste,
                   pngTextCompPaste, postDenialPaste, attachedPaste,
                   failedPaste, lastSettlement, textOwner, lastAttachOwner,
                   keys, ctrlVs, suspends, rearms, proven, askedUnproven>>

TerminalPrepareReply ==
    /\ lifecycle = "running"
    /\ phase = "await_reply"
    /\ term = <<>>
    /\ wire = <<>>
    /\ IF pwState = "fresh"
       THEN \E outcome \in {"ok", "eperm", "stall", "too_large"} :
            IF outcome = "ok"
            THEN /\ term' = <<<<"reply_ok">>, <<"reply_data">>, <<"reply_done">>>>
                 /\ pwState' = "used"
                 /\ UNCHANGED <<failedPaste, proven, askedUnproven>>
            ELSE IF outcome = "eperm"
            THEN /\ term' = <<<<"reply_eperm">>>>
                 /\ pwState' = "expired"
                 /\ failedPaste' = [failedPaste EXCEPT ![activePaste] = TRUE]
            ELSE IF outcome = "too_large"
            THEN /\ term' = <<<<"reply_ok">>, <<"reply_data">>>>
                 /\ pwState' = "used"
                 /\ failedPaste' = [failedPaste EXCEPT ![activePaste] = TRUE]
            ELSE /\ term' = <<>>
                 /\ failedPaste' = [failedPaste EXCEPT ![activePaste] = TRUE]
                 /\ UNCHANGED <<pwState, proven, askedUnproven>>
       ELSE \* Second read with the same password gets EPERM.
            /\ term' = <<<<"reply_eperm">>>>
            /\ failedPaste' = [failedPaste EXCEPT ![activePaste] = TRUE]
            /\ UNCHANGED <<pwState, proven, askedUnproven>>
    /\ UNCHANGED <<mode5522, pasteEventsDenied, lifecycle, activeOwner,
                   pasteOwner, recordedOwner, phase, discardListing, ctrlVOpen,
                   openReads, listingMimes, readKind, wire, leaked,
                   pastesStarted, activePaste, settledCount, imgCompPaste,
                   pngTextCompPaste, postDenialPaste, attachedPaste,
                   lastSettlement, textOwner, lastAttachOwner, keys, ctrlVs,
                   suspends, rearms, proven, askedUnproven>>

-----------------------------------------------------------------------------
(* fx reads tokens from the input stream.                                  *)

Settle(p, kind, owner) ==
    /\ settledCount' = [settledCount EXCEPT ![p] = @ + 1]
    /\ lastSettlement' = kind
    /\ IF kind = "attach"
       THEN /\ attachedPaste' = [attachedPaste EXCEPT ![p] = TRUE]
            /\ lastAttachOwner' = owner
            /\ UNCHANGED <<textOwner, askedUnproven>>
       ELSE IF kind = "text_paste"
       THEN /\ textOwner' = [textOwner EXCEPT ![p] = owner]
            /\ UNCHANGED <<attachedPaste, lastAttachOwner, askedUnproven>>
       ELSE UNCHANGED <<attachedPaste, textOwner, lastAttachOwner, askedUnproven>>

Read ==
    /\ lifecycle = "running"
    /\ wire # <<>>
    /\ LET tok == Head(wire) IN
       /\ wire' = Tail(wire)
       /\ CASE tok[1] = "key" ->
                /\ activeOwner' = tok[2]
                /\ UNCHANGED <<mode5522, pasteEventsDenied, pasteOwner,
                               recordedOwner, phase, discardListing, openReads,
                               listingMimes, readKind, activePaste,
                               settledCount, imgCompPaste, pngTextCompPaste,
                               attachedPaste, failedPaste, lastSettlement,
                               textOwner, lastAttachOwner, proven, askedUnproven>>
            [] tok[1] = "bracketed_paste" ->
                LET p == tok[2] IN
                /\ recordedOwner' = [recordedOwner EXCEPT ![p] = activeOwner]
                /\ Settle(p, "text_paste", activeOwner)
                /\ UNCHANGED <<mode5522, pasteEventsDenied, activeOwner,
                               pasteOwner, phase, discardListing, openReads,
                               listingMimes, readKind, activePaste,
                               imgCompPaste, pngTextCompPaste, failedPaste, proven, askedUnproven>>
            [] tok[1] = "list_ok" ->
                LET p == tok[2]
                    m == tok[3]
                IN /\ UNCHANGED <<mode5522, pasteEventsDenied, activeOwner, proven, askedUnproven>>
                   /\ (IF Mutation = "current_today"
                       THEN UNCHANGED <<pasteOwner, recordedOwner, phase,
                                      discardListing, openReads, listingMimes,
                                      readKind, activePaste, settledCount,
                                      imgCompPaste, pngTextCompPaste,
                                      attachedPaste, failedPaste,
                                      lastSettlement, textOwner, lastAttachOwner, proven, askedUnproven>>
                       ELSE IF phase = "listing" /\ Mutation = "overlap_fails_listing"
                       THEN \* Mutant: a second listing fails the open one as malformed,
                            \* and its own packets are discarded without a busy notice.
                            /\ discardListing' = TRUE
                            /\ phase' = "idle"
                            /\ pasteOwner' = "none"
                            /\ listingMimes' = "none"
                            /\ readKind' = "none"
                            /\ openReads' = IF openReads > 0 THEN openReads - 1 ELSE 0
                            /\ failedPaste' = [failedPaste EXCEPT ![activePaste] = TRUE]
                            /\ Settle(activePaste, "notice", "none")
                            /\ activePaste' = 0
                            /\ UNCHANGED <<recordedOwner, imgCompPaste, pngTextCompPaste>>
                       ELSE IF (ctrlVOpen \/ phase # "idle")
                               /\ Mutation # "listing_while_busy_accepted"
                       THEN \* Busy: drop incoming listing with a busy notice.
                            /\ discardListing' = TRUE
                            /\ failedPaste' = [failedPaste EXCEPT ![p] = TRUE]
                            /\ Settle(p, "notice", "none")
                            /\ UNCHANGED <<pasteOwner, recordedOwner, phase,
                                           openReads, listingMimes, readKind,
                                           activePaste, imgCompPaste,
                                           pngTextCompPaste, proven, askedUnproven>>
                       ELSE
                            /\ phase' = "listing"
                            /\ activePaste' = p
                            /\ listingMimes' = m
                            /\ openReads' = openReads + 1
                            /\ UNCHANGED <<pasteOwner, recordedOwner,
                                           discardListing, readKind,
                                           settledCount, imgCompPaste,
                                           pngTextCompPaste, attachedPaste,
                                           failedPaste, lastSettlement,
                                           textOwner, lastAttachOwner, proven, askedUnproven>>)
            [] tok[1] = "list_ok_dup" ->
                /\ UNCHANGED <<mode5522, pasteEventsDenied, activeOwner, proven, askedUnproven>>
                /\ (IF phase # "listing"
                    THEN UNCHANGED <<pasteOwner, recordedOwner, phase, discardListing,
                                   openReads, listingMimes, readKind, activePaste,
                                   settledCount, imgCompPaste, pngTextCompPaste,
                                   attachedPaste, failedPaste, lastSettlement,
                                   textOwner, lastAttachOwner>>
                    ELSE IF Mutation = "dup_ok_busy"
                    THEN \* Mutant: the repeat is busy, so the open listing keeps
                         \* waiting while its own DATA and DONE are discarded.
                         /\ discardListing' = TRUE
                         /\ failedPaste' = [failedPaste EXCEPT ![activePaste] = TRUE]
                         /\ Settle(activePaste, "notice", "none")
                         /\ UNCHANGED <<pasteOwner, recordedOwner, phase, openReads,
                                        listingMimes, readKind, activePaste,
                                        imgCompPaste, pngTextCompPaste>>
                    ELSE \* The repeat fails the open listing once. Its remaining
                         \* packets are discarded until DONE.
                         /\ discardListing' = TRUE
                         /\ phase' = "idle"
                         /\ pasteOwner' = "none"
                         /\ listingMimes' = "none"
                         /\ readKind' = "none"
                         /\ openReads' = IF openReads > 0 THEN openReads - 1 ELSE 0
                         /\ failedPaste' = [failedPaste EXCEPT ![activePaste] = TRUE]
                         /\ Settle(activePaste, "notice", "none")
                         /\ activePaste' = 0
                         /\ UNCHANGED <<recordedOwner, imgCompPaste, pngTextCompPaste>>)
            [] tok[1] = "list_data" ->
                UNCHANGED <<mode5522, pasteEventsDenied, activeOwner, pasteOwner,
                               recordedOwner, phase, discardListing, openReads,
                               listingMimes, readKind, activePaste,
                               settledCount, imgCompPaste, pngTextCompPaste,
                               attachedPaste, failedPaste, lastSettlement,
                               textOwner, lastAttachOwner, proven, askedUnproven>>
            [] tok[1] = "list_done" ->
                /\ UNCHANGED <<mode5522, pasteEventsDenied, activeOwner, askedUnproven>>
                /\ (IF discardListing
                    THEN /\ discardListing' = FALSE
                         /\ UNCHANGED <<pasteOwner, recordedOwner, phase, openReads,
                                        listingMimes, readKind, activePaste,
                                        settledCount, imgCompPaste,
                                        pngTextCompPaste, attachedPaste,
                                        failedPaste, lastSettlement, textOwner,
                                        lastAttachOwner, proven, askedUnproven>>
                    ELSE IF phase = "listing"
                    THEN LET owner == activeOwner
                             canAttach == (owner = "composer")
                                          \/ (Mutation = "paste_attach_in_modal"
                                              /\ owner = "modal")
                             hasText == listingMimes \in {"png_text", "text"}
                             pickImage == ~hasText /\ listingMimes = "png_only" /\ canAttach
                         IN /\ recordedOwner' = [recordedOwner EXCEPT ![activePaste] = owner]
                            /\ IF owner # "composer"
                               THEN imgCompPaste' = [imgCompPaste EXCEPT ![activePaste] = FALSE]
                               ELSE UNCHANGED <<imgCompPaste, askedUnproven>>
                            /\ IF owner = "composer" /\ listingMimes = "png_text"
                               THEN pngTextCompPaste' = [pngTextCompPaste EXCEPT ![activePaste] = TRUE]
                               ELSE UNCHANGED <<pngTextCompPaste, askedUnproven>>
                            /\ IF owner = "decision" \/ (~hasText /\ ~pickImage)
                               THEN /\ phase' = "idle"
                                    /\ pasteOwner' = "none"
                                    /\ listingMimes' = "none"
                                    /\ readKind' = "none"
                                    /\ openReads' = IF openReads > 0 THEN openReads - 1 ELSE 0
                                    /\ Settle(activePaste, "notice", owner)
                                    /\ activePaste' = 0
                                    /\ proven' = TRUE
                                    /\ UNCHANGED <<discardListing, failedPaste, askedUnproven>>
                               ELSE LET chosen == IF pickImage THEN "image" ELSE "text"
                                    IN /\ phase' = "await_reply"
                                       /\ readKind' = chosen
                                       /\ listingMimes' = "none"
                                       /\ pasteOwner' = owner
                                       /\ proven' = TRUE
                                       /\ UNCHANGED <<discardListing,
                                                      openReads, activePaste,
                                                      settledCount,
                                                      attachedPaste, failedPaste,
                                                      lastSettlement, textOwner,
                                                      lastAttachOwner, askedUnproven>>
                    ELSE UNCHANGED <<pasteOwner, recordedOwner, phase, discardListing,
                                   openReads, listingMimes, readKind, activePaste,
                                   settledCount, imgCompPaste, pngTextCompPaste,
                                   attachedPaste, failedPaste, lastSettlement,
                                   textOwner, lastAttachOwner, proven, askedUnproven>>)
            [] tok[1] = "reply_ok" ->
                /\ IF phase = "await_reply"
                   THEN phase' = "receiving"
                   ELSE phase' = phase
                /\ UNCHANGED <<mode5522, pasteEventsDenied, activeOwner,
                               pasteOwner, recordedOwner, discardListing,
                               openReads, listingMimes, readKind, activePaste,
                               settledCount, imgCompPaste, pngTextCompPaste,
                               attachedPaste, failedPaste, lastSettlement,
                               textOwner, lastAttachOwner, proven, askedUnproven>>
            [] tok[1] = "reply_data" ->
                UNCHANGED <<mode5522, pasteEventsDenied, activeOwner, pasteOwner,
                               recordedOwner, phase, discardListing, openReads,
                               listingMimes, readKind, activePaste,
                               settledCount, imgCompPaste, pngTextCompPaste,
                               attachedPaste, failedPaste, lastSettlement,
                               textOwner, lastAttachOwner, proven, askedUnproven>>
            [] tok[1] = "reply_done" ->
                /\ UNCHANGED <<mode5522, pasteEventsDenied, activeOwner, proven, askedUnproven>>
                /\ (IF phase = "receiving"
                    THEN LET kind == IF readKind = "image" THEN "attach" ELSE "text_paste"
                             dest == IF kind = "text_paste" /\ Mutation = "paste_uses_current_owner"
                                     THEN activeOwner ELSE pasteOwner
                         IN /\ phase' = "idle"
                            /\ pasteOwner' = "none"
                            /\ readKind' = "none"
                            /\ openReads' = IF openReads > 0 THEN openReads - 1 ELSE 0
                            /\ Settle(activePaste, kind, dest)
                            /\ activePaste' = 0
                            /\ UNCHANGED <<recordedOwner, discardListing,
                                           listingMimes, imgCompPaste,
                                           pngTextCompPaste, failedPaste, proven, askedUnproven>>
                    ELSE UNCHANGED <<pasteOwner, recordedOwner, phase, discardListing,
                                   openReads, listingMimes, readKind, activePaste,
                                   settledCount, imgCompPaste, pngTextCompPaste,
                                   attachedPaste, failedPaste, lastSettlement,
                                   textOwner, lastAttachOwner, proven, askedUnproven>>)
            [] tok[1] = "reply_eperm" ->
                /\ UNCHANGED <<activeOwner, proven, askedUnproven>>
                /\ (IF phase \in {"await_reply", "receiving"}
                    THEN /\ mode5522' = "off"
                         /\ pasteEventsDenied' = TRUE
                         /\ phase' = "idle"
                         /\ pasteOwner' = "none"
                         /\ readKind' = "none"
                         /\ openReads' = IF openReads > 0 THEN openReads - 1 ELSE 0
                         /\ failedPaste' = [failedPaste EXCEPT ![activePaste] = TRUE]
                         /\ Settle(activePaste, "notice", "none")
                         /\ activePaste' = 0
                         /\ UNCHANGED <<recordedOwner, discardListing, listingMimes,
                                        imgCompPaste, pngTextCompPaste, proven, askedUnproven>>
                    ELSE UNCHANGED <<mode5522, pasteEventsDenied, pasteOwner,
                                   recordedOwner, phase, discardListing,
                                   openReads, listingMimes, readKind, activePaste,
                                   settledCount, imgCompPaste, pngTextCompPaste,
                                   attachedPaste, failedPaste, lastSettlement,
                                   textOwner, lastAttachOwner, proven, askedUnproven>>)
    /\ UNCHANGED <<lifecycle, ctrlVOpen, pwState, term, leaked, pastesStarted,
                   postDenialPaste, keys, ctrlVs, suspends, rearms, askedUnproven>>

(* While a listing is open and its packets are still to come, the terminal may
   start another listing: a new paste with its own password, or a repeat of the
   open listing's password. Its three packets come before the open listing's
   rest, so fx reads them while the open listing is still open. *)
TerminalOverlap ==
    /\ lifecycle = "running"
    /\ phase = "listing"
    /\ wire = <<>>
    /\ term # <<>>
    /\ \/ /\ pastesStarted < MaxPastes
          /\ wire' = <<<<"list_ok", pastesStarted + 1, "text">>, <<"list_data">>, <<"list_done">>>>
          /\ pastesStarted' = pastesStarted + 1
       \/ /\ wire' = <<<<"list_ok_dup">>, <<"list_data">>, <<"list_done">>>>
          /\ UNCHANGED pastesStarted
    /\ UNCHANGED <<mode5522, pasteEventsDenied, lifecycle, activeOwner,
                   pasteOwner, recordedOwner, phase, discardListing, ctrlVOpen,
                   openReads, listingMimes, readKind, pwState, term, leaked,
                   activePaste, settledCount, imgCompPaste, pngTextCompPaste,
                   postDenialPaste, attachedPaste, failedPaste, lastSettlement,
                   textOwner, lastAttachOwner, keys, ctrlVs, suspends, rearms,
                   proven, askedUnproven>>

ReplyTimeout ==
    /\ lifecycle = "running"
    /\ Mutation # "no_reply_deadline"
    /\ phase \in {"await_reply", "receiving"}
    /\ term = <<>>
    /\ wire = <<>>
    /\ phase' = "idle"
    /\ pasteOwner' = "none"
    /\ readKind' = "none"
    /\ openReads' = IF openReads > 0 THEN openReads - 1 ELSE 0
    /\ failedPaste' = [failedPaste EXCEPT ![activePaste] = TRUE]
    /\ Settle(activePaste, "notice", "none")
    /\ activePaste' = 0
    /\ UNCHANGED <<mode5522, pasteEventsDenied, lifecycle, activeOwner,
                   recordedOwner, discardListing, ctrlVOpen, listingMimes,
                   pwState, term, wire, leaked, pastesStarted, imgCompPaste,
                   pngTextCompPaste, postDenialPaste, keys, ctrlVs, suspends,
                   rearms, proven, askedUnproven>>

-----------------------------------------------------------------------------

Next ==
    \/ TypeKey \/ StartCtrlV \/ FinishCtrlV \/ PersonPaste
    \/ ExitNormal \/ ExitSignalOrHangup \/ Suspend \/ Resume \/ RearmOrResetMode
    \/ TerminalSendPacket \/ TerminalPrepareReply \/ Read \/ ReplyTimeout
    \/ TerminalOverlap

Fairness ==
    /\ WF_vars(TerminalSendPacket)
    /\ WF_vars(Read)
    /\ WF_vars(ReplyTimeout)
    /\ WF_vars(Resume)

Spec == Init /\ [][Next]_vars /\ Fairness
SafetySpec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Invariants & Liveness.                                                  *)

NoListingOrReplyInTextBox == ~leaked

OneSettlementPerPasteEvent ==
    \A p \in 1..MaxPastes : settledCount[p] <= 1

\* Ctrl+V reads the terminal's clipboard only once paste events are proven.
NoUnprovenCtrlVRead == ~askedUnproven

NoImageOutsideComposer ==
    lastAttachOwner \in {"none", "composer"}

PasteTextToRecordedOwner ==
    \A p \in 1..MaxPastes :
        (textOwner[p] # "none") => (textOwner[p] = recordedOwner[p])

OneRequestAtATime ==
    openReads <= 1

ModeOffAfterExit ==
    (lifecycle \in {"suspended", "exited"}) => (mode5522 = "off")

DeniedStaysOff ==
    pasteEventsDenied => (mode5522 = "off")

EveryPasteEventSettles ==
    (\E p \in 1..pastesStarted : settledCount[p] = 0 /\ lifecycle = "running") ~>
        ((\A p \in 1..pastesStarted : settledCount[p] = 1) \/ lifecycle = "exited")

ImageOnlyPasteAttaches ==
    \A p \in 1..MaxPastes :
        (imgCompPaste[p] /\ ~failedPaste[p] /\ lifecycle = "running") ~>
            (attachedPaste[p] \/ failedPaste[p] \/ ~imgCompPaste[p] \/ lifecycle = "exited")

PngTextPasteIsText ==
    \A p \in 1..MaxPastes :
        pngTextCompPaste[p] =>
            /\ ~attachedPaste[p]
            /\ (settledCount[p] = 1 /\ ~failedPaste[p]) => (textOwner[p] = "composer")

PostDenialPasteIsText ==
    \A p \in 1..MaxPastes :
        (postDenialPaste[p] /\ lifecycle = "running") ~>
            ((textOwner[p] # "none") \/ lifecycle = "exited")

=============================================================================
