------------------------------ MODULE AcpJoin -------------------------------
(***************************************************************************)
(* The join of a second connection to a session that another connection of *)
(* the same process has open, as the sh.fx spec's "Following a session"    *)
(* section sets it out (src/protocol/spec/sh-fx.md), and as src/acp/       *)
(* sessions.zig and src/acp/server.zig carry it out.                       *)
(*                                                                         *)
(* - A session can be open on several connections of one process. A        *)
(*   connection that sends session/load or session/resume for a session    *)
(*   another connection has open joins it.                                 *)
(* - A load replays the saved turns, then the running turn's kept updates, *)
(*   then a notice when the copy dropped any, then the answer. A resume    *)
(*   gives only the answer. After its answer, a joined connection gets     *)
(*   each update once, in order.                                           *)
(* - A join is two steps under one audience lock: the replay and the      *)
(*   listing, then the answer. Until the answer is written, no update      *)
(*   reaches the joiner: Send and SendTail wait (sessions.zig joinSession, *)
(*   which holds audience_mutex from the listing to the answer).           *)
(* - The running copy keeps the running turn's updates in order, up to     *)
(*   its limit. After it drops one, it keeps no later one. Saving the      *)
(*   turn commits it to the log and frees the copy in the same step.       *)
(* - The turn's end sends its tail through the copy, and the copy is freed *)
(*   when the turn's end finishes. A load gets a tail from the copy while  *)
(*   the copy holds it.                                                    *)
(* - A joined connection that closes the session, or ends, leaves the      *)
(*   audience. A follower's mode or config request is refused and changes  *)
(*   nothing; its hooks change is ignored. Its systemPrompt applies from    *)
(*   the next turn, as an owner's does; AcpSystemPrompt models that.        *)
(*   A follower's prompt is not here. It enters the session's one input    *)
(*   order (sh-fx.md, Following a session); this spec does not model it.   *)
(* - With Rules = FALSE (fx before the join), a second connection's        *)
(*   load is refused as busy, so no connection joins.                      *)
(*                                                                         *)
(* One tail item stands for a turn's title and usage updates. The title is *)
(* sent by sendSessionInfoUpdate (sessions.zig), and the usage update is   *)
(* built in types.zig. The usage update may be absent: prompt.zig sends    *)
(* none for a turn whose completions report no tokens. The model counts    *)
(* one unit per update. fx counts bytes against the copy's limit. Every    *)
(* joiner takes every kept update, each in its own connection's version:   *)
(* the joiners in Listing take the version with the extension (ver, and    *)
(* OwnVersion). The join's saved-title update is not modelled. A           *)
(* repeat load and a load after a close are not modelled. A load replays a *)
(* saved turn's messages without its tail (sendHistoryTurnAsUpdates in     *)
(* sessions.zig), so a joiner gets no earlier tail.                        *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS
    Joiners,    \* the other connections of the process that may join
    MaxTurns,   \* the turns the model runs, one after another
    MaxSends,   \* the updates a turn sends before it ends
    Limit,      \* the running copy's capacity, in updates
    Rules,      \* TRUE: fx joins; FALSE: before the join, a load is refused
    Outbox,     \* TRUE: the outbox join (s14a3 part 4); FALSE: the replay is written in the hold
    Cap,        \* the frames a connection's FIFO, or a pending outbox, may hold (Outbox)
    Listing,    \* the joiners whose initialize listed the extension, so they take its version
    JoinPlanted \* the planted bug, or "none"

\* The join's answer and the notice are messages of no turn (t = 0), so every
\* message in a joiner's sequence is a record of two integers.
Ans == [t |-> 0, k |-> 0]      \* the join's answer, written after the replay
Note == [t |-> 0, k |-> 1]     \* the notice that the copy dropped an update

VARIABLES
    turn,       \* the current or last turn's number
    phase,      \* "idle", "running", "saved" (tail not sent), or "ending"
    sent,       \* the updates the running turn has sent
    runItems,   \* ghost: the updates the running turn has sent, in order
    copy,       \* the running copy: the updates it keeps, in order
    dropped,    \* the copy has dropped an update, so it keeps no more
    log,        \* ghost: the saved turns' updates in order, without tails
    owner,      \* every update the owner's connection received, in order
    joiner,     \* per joiner: "out", "loaded", "resumed", or "closed"
    got,        \* per joiner: every message its connection received, in order
    mark,       \* per joiner: the owner's length when it joined
    skip,       \* ghost: per joiner: the owner's updates it is not sent
    closedLen,  \* ghost: per joiner: the length of got when it closed
    early,      \* ghost: per joiner: an update reached it before its answer
    changed,    \* ghost: a follower changed the session
    fifo,       \* per joiner: frames queued for its connection, not yet written (Outbox)
    pend,       \* per joiner: a pending member's outbox (Outbox)
    replay,     \* per joiner: what its join writes before live frames, answer last (Outbox)
    holdWrote,  \* ghost: a client write ran while the audience lock was held
    ver         \* ghost: per joiner: the version of each copy or live update it was given, in order (TRUE: with the extension)

outboxVars == <<fifo, pend, replay, holdWrote>>
vars == <<turn, phase, sent, runItems, copy, dropped, log, owner, joiner,
          got, mark, skip, closedLen, early, changed, outboxVars, ver>>

\* The tail a turn sends at its end. One item stands for its title and its
\* usage updates, which the code sends in turn (prompt.zig:1552-1553;
\* sendToAudience, sessions.zig:2278 and :2325); the usage one may be absent.
\* It is numbered after the turn's updates, so every item is a pair of integers.
TailItem(t) == [t |-> t, k |-> MaxSends + 1]

\* The items the model can hold: the turn's updates and its tail.
Items == {[t |-> t, k |-> k] : t \in 1..MaxTurns, k \in 1..(MaxSends + 1)}

\* The update the running turn sends next.
SendItem == [t |-> turn, k |-> sent + 1]

\* A joined connection gets every update: a loaded or a resumed one.
Audience(j) == joiner[j] \in {"loaded", "resumed"}

\* A joiner is listed, or resuming, and its answer is not written yet. fx holds the
\* audience lock until the answer is written (sessions.zig joinSession), so no
\* update waits in between: Send and SendTail wait while a join is open.
Joining == \E j \in Joiners : joiner[j] \in {"listed", "resuming"}

\* The audience lock is held: Send and SendTail wait. The planted early-answer
\* drops it for every join. The planted early-resume drops it for a resume only,
\* so a load keeps it.
Blocked ==
    IF Outbox THEN FALSE
    ELSE IF JoinPlanted = "early-answer" THEN FALSE
    ELSE IF JoinPlanted = "early-resume" THEN (\E j \in Joiners : joiner[j] = "listed")
    ELSE Joining

\* What a joiner is sent. The planted bugs also send to a joiner whose answer is
\* not written yet: early-answer to either kind, early-resume to a resume.
Hears(j) ==
    Audience(j)
    \/ (JoinPlanted = "early-answer" /\ joiner[j] \in {"listed", "resuming"})
    \/ (JoinPlanted = "early-resume" /\ joiner[j] = "resuming")

\* The outbox join (Outbox): a hold only appends to memory. A pending member (listed,
\* its replay not written yet: "pending", or written: "answered") takes live frames in its
\* outbox; a live member ("loaded") takes them in its connection's FIFO; each up to Cap,
\* past which the member is dropped. The connection's drain thread writes the FIFO to the
\* client with no lock held (Drain). The planted listed-after-replay gives a pending member
\* nothing; outbox-no-cap never drops; write-under-hold writes a live member's frame to the
\* client inside the hold.
Pending(j) == joiner[j] \in {"pending", "answered"}
OHears(j) == joiner[j] = "loaded" \/ (Pending(j) /\ JoinPlanted /= "listed-after-replay")
Over(q) == JoinPlanted /= "outbox-no-cap" /\ Len(q) >= Cap
ODirect(j) == JoinPlanted = "write-under-hold" /\ joiner[j] = "loaded"
ODrop(j) ==
    \/ (joiner[j] = "loaded" /\ ~ODirect(j) /\ Over(fifo[j]))
    \/ (Pending(j) /\ OHears(j) /\ Over(pend[j]))

\* The version of an update that joiner j is given: its own connection's (Listing). The
\* planted joiner-shared-filter gives every joiner one connection's version.
Pick(j) ==
    IF JoinPlanted = "joiner-shared-filter" THEN (CHOOSE x \in Joiners : TRUE) \in Listing
    ELSE j \in Listing

\* The versions of the n copy updates a load replays to joiner j.
Versions(j, n) == [i \in 1..n |-> Pick(j)]

\* One live frame x, delivered in the hold that the turn's send runs in.
Deliver(x) ==
    IF Outbox
    THEN /\ fifo' = [j \in Joiners |-> IF joiner[j] = "loaded" /\ ~ODirect(j) /\ ~ODrop(j) THEN Append(fifo[j], x) ELSE fifo[j]]
         /\ pend' = [j \in Joiners |-> IF Pending(j) /\ OHears(j) /\ ~ODrop(j) THEN Append(pend[j], x) ELSE pend[j]]
         /\ joiner' = [j \in Joiners |-> IF ODrop(j) THEN "dropped" ELSE joiner[j]]
         /\ got' = [j \in Joiners |-> IF ODirect(j) THEN Append(got[j], x) ELSE got[j]]
         /\ holdWrote' = (holdWrote \/ \E j \in Joiners : ODirect(j))
         /\ ver' = [j \in Joiners |->
                      IF ODirect(j) \/ (~ODrop(j) /\ (joiner[j] = "loaded" \/ (Pending(j) /\ OHears(j))))
                      THEN Append(ver[j], Pick(j)) ELSE ver[j]]
         /\ UNCHANGED <<replay, early>>
    ELSE /\ got' = [j \in Joiners |-> IF Hears(j) THEN Append(got[j], x) ELSE got[j]]
         /\ early' = [j \in Joiners |-> early[j] \/ (joiner[j] \in {"listed", "resuming"} /\ Hears(j))]
         /\ holdWrote' = (holdWrote \/ \E j \in Joiners : Hears(j))
         /\ ver' = [j \in Joiners |-> IF Hears(j) THEN Append(ver[j], Pick(j)) ELSE ver[j]]
         /\ UNCHANGED <<fifo, pend, replay, joiner>>

\* The copy keeps the next update while it has room and has dropped none.
Keeps == ~dropped /\ Len(copy) < Limit

\* What a join records as missed: the turn's updates the copy did not keep.
MissedAtJoin ==
    IF phase = "running" THEN SubSeq(runItems, Len(copy) + 1, Len(runItems))
    ELSE <<>>

\* The sequence s without the members of the set drop, in order.
RECURSIVE Keep(_, _)
Keep(s, drop) ==
    IF s = <<>> THEN <<>>
    ELSE IF Head(s) \in drop THEN Keep(Tail(s), drop)
    ELSE <<Head(s)>> \o Keep(Tail(s), drop)

\* The members of the sequence s.
Range(s) == {s[i] : i \in DOMAIN s}

\* What a connection holds of the updates, without its answer and its notice.
Visible(s) == Keep(s, {Ans, Note})

\* What a join does not send from the owner's updates: the running turn's
\* updates its copy did not keep, and every tail in the owner that the copy no
\* longer holds. A load replays a saved turn's messages without its tail
\* (sessions.zig:1791), and a tail the copy still holds is replayed from it.
SkipAtJoin ==
    Range(MissedAtJoin) \cup (({TailItem(t) : t \in 1..turn} \cap Range(owner)) \ Range(copy))

Init ==
    /\ turn = 0
    /\ phase = "idle"
    /\ sent = 0
    /\ runItems = <<>>
    /\ copy = <<>>
    /\ dropped = FALSE
    /\ log = <<>>
    /\ owner = <<>>
    /\ joiner = [j \in Joiners |-> "out"]
    /\ got = [j \in Joiners |-> <<>>]
    /\ mark = [j \in Joiners |-> 0]
    /\ skip = [j \in Joiners |-> {}]
    /\ closedLen = [j \in Joiners |-> 0]
    /\ early = [j \in Joiners |-> FALSE]
    /\ changed = FALSE
    /\ fifo = [j \in Joiners |-> <<>>]
    /\ pend = [j \in Joiners |-> <<>>]
    /\ replay = [j \in Joiners |-> <<>>]
    /\ holdWrote = FALSE
    /\ ver = [j \in Joiners |-> <<>>]

\* A turn starts: the session's prompt is set (server.zig:3447, startPrompt).
Start ==
    /\ phase = "idle"
    /\ turn < MaxTurns
    /\ turn' = turn + 1
    /\ phase' = "running"
    /\ sent' = 0
    /\ runItems' = <<>>
    /\ copy' = <<>>
    /\ dropped' = FALSE
    /\ UNCHANGED <<log, owner, joiner, got, mark, skip, closedLen, early, changed, outboxVars, ver>>

\* The running turn sends an update: the owner and every joined connection get
\* it, and the copy keeps it while it has room (server.zig:1018-1027,
\* Audience.deliver; server.zig:1158, RunningCopy.add).
Send ==
    /\ phase = "running"
    /\ sent < MaxSends
    /\ ~Blocked
    /\ sent' = sent + 1
    /\ runItems' = Append(runItems, SendItem)
    /\ owner' = Append(owner, SendItem)
    /\ Deliver(SendItem)
    /\ copy' = IF Keeps THEN Append(copy, SendItem) ELSE copy
    /\ dropped' = (dropped \/ ~Keeps)
    /\ UNCHANGED <<turn, phase, log, mark, skip, closedLen, changed>>

\* The turn is saved: the log takes its updates, and the copy is freed in the
\* same step (prompt.zig:3518, persistAcpHistoryTurn, with releases_copy;
\* server.zig:1238, releaseRunningCopy).
Save ==
    /\ phase = "running"
    /\ phase' = "saved"
    /\ log' = log \o runItems
    /\ copy' = <<>>
    /\ dropped' = FALSE
    /\ UNCHANGED <<turn, sent, runItems, owner, joiner, got, mark, skip, closedLen, early, changed, outboxVars, ver>>

\* The turn's end sends its tail: the owner and every joined connection get it,
\* and the copy keeps it under the same rule as Send (prompt.zig:1552-1553,
\* sendToAudience; server.zig:1018-1027, Audience.deliver; server.zig:1158,
\* RunningCopy.add).
SendTail ==
    /\ phase = "saved"
    /\ ~Blocked
    /\ phase' = "ending"
    /\ owner' = Append(owner, TailItem(turn))
    /\ Deliver(TailItem(turn))
    /\ copy' = IF Keeps THEN Append(copy, TailItem(turn)) ELSE copy
    /\ dropped' = (dropped \/ ~Keeps)
    /\ UNCHANGED <<turn, sent, runItems, log, mark, skip, closedLen, changed>>

\* The turn's end frees its copy, so the tail is no longer replayed from it
\* (server.zig:3648, promptWorkerMain's release).
Release ==
    /\ phase = "ending"
    /\ phase' = "idle"
    /\ copy' = <<>>
    /\ dropped' = FALSE
    /\ runItems' = <<>>
    /\ UNCHANGED <<turn, sent, log, owner, joiner, got, mark, skip, closedLen, early, changed, outboxVars, ver>>

\* A connection loads a session another connection has open. It gets the saved
\* turns' messages without their tails, the copy (which holds the turn's tail
\* until the release), a notice if the copy dropped an update, and the answer,
\* in one step under session_write_mutex and audience_mutex (sessions.zig:830,
\* joinSession; server.zig:1385, replayRunningCopy). Refused when Rules is FALSE
\* (server.zig:419, the second store fails as busy).
Load(j) ==
    /\ Rules
    /\ joiner[j] = "out"
    /\ joiner' = [joiner EXCEPT ![j] = "loaded"]
    /\ got' = [got EXCEPT ![j] = log \o copy \o (IF dropped THEN <<Note>> ELSE <<>>) \o <<Ans>>]
    /\ mark' = [mark EXCEPT ![j] = Len(owner)]
    /\ skip' = [skip EXCEPT ![j] = SkipAtJoin]
    /\ ver' = [ver EXCEPT ![j] = Versions(j, Len(copy))]
    /\ holdWrote' = TRUE
    /\ UNCHANGED <<turn, phase, sent, runItems, copy, dropped, log, owner, closedLen, early, changed, fifo, pend, replay>>

\* A connection resumes a session another connection has open: it gets the
\* answer and the updates from now on, with no replay (sessions.zig:830,
\* joinSession, which takes audience_mutex only for a resume).
Resume(j) ==
    /\ Rules
    /\ joiner[j] = "out"
    /\ joiner' = [joiner EXCEPT ![j] = "resumed"]
    /\ got' = [got EXCEPT ![j] = <<Ans>>]
    /\ mark' = [mark EXCEPT ![j] = Len(owner)]
    /\ holdWrote' = TRUE
    /\ UNCHANGED <<turn, phase, sent, runItems, copy, dropped, log, owner, skip, closedLen, early, changed, fifo, pend, replay, ver>>

\* The join in its two steps, as fx writes it under the audience lock. A load
\* writes the saved turns, the running copy, and the notice, and lists the joiner
\* (sessions.zig joinSession, replayRunningCopy, then listMemberLocked). The answer
\* is written after that, and only then is the joiner in the audience. A resume
\* lists the joiner and gives its answer.
LoadList(j) ==
    /\ Rules /\ ~Outbox /\ joiner[j] = "out"
    /\ joiner' = [joiner EXCEPT ![j] = "listed"]
    /\ got' = [got EXCEPT ![j] = log \o copy \o (IF dropped THEN <<Note>> ELSE <<>>)]
    /\ mark' = [mark EXCEPT ![j] = Len(owner)]
    /\ skip' = [skip EXCEPT ![j] = SkipAtJoin]
    /\ ver' = [ver EXCEPT ![j] = Versions(j, Len(copy))]
    /\ holdWrote' = TRUE
    /\ UNCHANGED <<turn, phase, sent, runItems, copy, dropped, log, owner, closedLen, early, changed, fifo, pend, replay>>

AnswerLoad(j) ==
    /\ joiner[j] = "listed"
    /\ joiner' = [joiner EXCEPT ![j] = "loaded"]
    /\ got' = [got EXCEPT ![j] = Append(got[j], Ans)]
    /\ holdWrote' = TRUE
    /\ UNCHANGED <<turn, phase, sent, runItems, copy, dropped, log, owner, mark, skip, closedLen, early, changed, fifo, pend, replay, ver>>

ResumeList(j) ==
    /\ Rules /\ ~Outbox /\ joiner[j] = "out"
    /\ joiner' = [joiner EXCEPT ![j] = "resuming"]
    /\ mark' = [mark EXCEPT ![j] = Len(owner)]
    /\ UNCHANGED <<turn, phase, sent, runItems, copy, dropped, log, owner, got, skip, closedLen, early, changed, outboxVars, ver>>

AnswerResume(j) ==
    /\ joiner[j] = "resuming"
    /\ joiner' = [joiner EXCEPT ![j] = "resumed"]
    /\ got' = [got EXCEPT ![j] = Append(got[j], Ans)]
    /\ holdWrote' = TRUE
    /\ UNCHANGED <<turn, phase, sent, runItems, copy, dropped, log, owner, mark, skip, closedLen, early, changed, fifo, pend, replay, ver>>

\* A joined connection closes the session, or ends: it leaves the audience
\* (server.zig:4915, handleCloseSession; server.zig:1471, detachFollower).
Close(j) ==
    /\ Audience(j)
    /\ joiner' = [joiner EXCEPT ![j] = "closed"]
    /\ closedLen' = [closedLen EXCEPT ![j] = Len(got[j])]
    /\ fifo' = [fifo EXCEPT ![j] = <<>>]
    /\ UNCHANGED <<turn, phase, sent, runItems, copy, dropped, log, owner, got, mark, skip, early, changed, pend, replay, holdWrote, ver>>

\* A joined connection sends the session a mode or a config option. fx refuses
\* each one, and it changes nothing (server.zig:3959,
\* requireParsedSessionTarget). A joined connection's hooks change is ignored
\* and changes nothing (sessions.zig:813, traceIgnoredFollowerHooks). Its
\* systemPrompt is not modeled here: it applies from the next turn
\* (sessions.zig:802, commitClientSystemPrompt). A follower's prompt is not a
\* change here: it enters the session's one input order (sh-fx.md, "Following
\* a session"), which this spec does not model.
FollowerChange(j) ==
    /\ Audience(j)
    /\ changed' = changed
    /\ UNCHANGED <<turn, phase, sent, runItems, copy, dropped, log, owner, joiner, got, mark, skip, closedLen, early, outboxVars, ver>>

\* The outbox join's first hold (memory only): the member is listed as pending, and its
\* replay is fixed from the log up to its position and the copy as it is now; a resume's
\* replay is its answer alone, and it skips every update sent so far.
ORestore(j, load) ==
    /\ Rules /\ Outbox /\ joiner[j] = "out"
    /\ joiner' = [joiner EXCEPT ![j] = "pending"]
    /\ replay' = [replay EXCEPT ![j] =
          IF load THEN log \o copy \o (IF dropped THEN <<Note>> ELSE <<>>) \o <<Ans>> ELSE <<Ans>>]
    /\ mark' = [mark EXCEPT ![j] = Len(owner)]
    /\ skip' = [skip EXCEPT ![j] = IF load THEN SkipAtJoin ELSE Range(owner)]
    /\ pend' = [pend EXCEPT ![j] = <<>>]
    /\ ver' = [ver EXCEPT ![j] = IF load THEN Versions(j, Len(copy)) ELSE <<>>]
    /\ UNCHANGED <<turn, phase, sent, runItems, copy, dropped, log, owner, got, closedLen, early, changed, fifo, holdWrote>>

\* The joining connection's own thread, with no lock: the walk up to the position, the
\* copy, the notice and the answer, into its FIFO (its write waits for room, not a hold).
OWalk(j) ==
    /\ joiner[j] = "pending"
    /\ joiner' = [joiner EXCEPT ![j] = "answered"]
    /\ fifo' = [fifo EXCEPT ![j] = fifo[j] \o replay[j]]
    /\ UNCHANGED <<turn, phase, sent, runItems, copy, dropped, log, owner, got, mark, skip, closedLen, early, changed, pend, replay, holdWrote, ver>>

\* The second hold (memory only): the outbox moves into the FIFO and the member is live,
\* or it is dropped when that passes Cap.
OLive(j) ==
    /\ joiner[j] = "answered"
    /\ IF JoinPlanted /= "outbox-no-cap" /\ Len(fifo[j]) + Len(pend[j]) > Cap
       THEN /\ joiner' = [joiner EXCEPT ![j] = "dropped"]
            /\ UNCHANGED fifo
       ELSE /\ joiner' = [joiner EXCEPT ![j] = "loaded"]
            /\ fifo' = [fifo EXCEPT ![j] = fifo[j] \o pend[j]]
    /\ pend' = [pend EXCEPT ![j] = <<>>]
    /\ UNCHANGED <<turn, phase, sent, runItems, copy, dropped, log, owner, got, mark, skip, closedLen, early, changed, replay, holdWrote, ver>>

\* The connection's drain thread writes its next frame to the client, holding no lock.
Drain(j) ==
    /\ joiner[j] \in {"pending", "answered", "loaded"}
    /\ fifo[j] /= <<>>
    /\ got' = [got EXCEPT ![j] = Append(got[j], Head(fifo[j]))]
    /\ fifo' = [fifo EXCEPT ![j] = Tail(fifo[j])]
    /\ UNCHANGED <<turn, phase, sent, runItems, copy, dropped, log, owner, joiner, mark, skip, closedLen, early, changed, pend, replay, holdWrote, ver>>

Next ==
    \/ Start
    \/ Send
    \/ Save
    \/ SendTail
    \/ Release
    \/ \E j \in Joiners :
        \/ LoadList(j)
        \/ AnswerLoad(j)
        \/ ResumeList(j)
        \/ AnswerResume(j)
        \/ Close(j)
        \/ FollowerChange(j)
        \/ ORestore(j, TRUE) \/ ORestore(j, FALSE) \/ OWalk(j) \/ OLive(j) \/ Drain(j)

\* Weak fairness: a joiner that may load does so.
Spec == Init /\ [][Next]_vars
    /\ \A j \in Joiners : WF_vars(LoadList(j)) /\ WF_vars(AnswerLoad(j)) /\ WF_vars(AnswerResume(j))
                         /\ WF_vars(ORestore(j, TRUE)) /\ WF_vars(OWalk(j)) /\ WF_vars(OLive(j)) /\ WF_vars(Drain(j))

-----------------------------------------------------------------------------
\* Forbids a variable outside its type.
TypeOK ==
    /\ turn \in 0..MaxTurns
    /\ phase \in {"idle", "running", "saved", "ending"}
    /\ sent \in 0..MaxSends
    /\ dropped \in BOOLEAN
    /\ changed \in BOOLEAN
    /\ joiner \in [Joiners -> {"out", "listed", "resuming", "loaded", "resumed", "closed", "pending", "answered", "dropped"}]
    /\ fifo \in [Joiners -> Seq(Items \cup {Ans, Note})]
    /\ pend \in [Joiners -> Seq(Items)]
    /\ replay \in [Joiners -> Seq(Items \cup {Ans, Note})]
    /\ holdWrote \in BOOLEAN
    /\ ver \in [Joiners -> Seq(BOOLEAN)]
    /\ early \in [Joiners -> BOOLEAN]
    /\ mark \in [Joiners -> Nat]
    /\ closedLen \in [Joiners -> Nat]
    /\ owner \in Seq(Items)
    /\ log \in Seq(Items)
    /\ runItems \in Seq(Items)
    /\ copy \in Seq(Items)
    /\ got \in [Joiners -> Seq(Items \cup {Ans, Note})]
    /\ skip \in [Joiners -> SUBSET Items]

\* Forbids a loaded connection's gaps, repeats, or misplaced notice.
LoadSeesAll ==
    \A j \in Joiners :
        (joiner[j] = "loaded" /\ ~Outbox) =>
            (Visible(got[j]) = Keep(owner, skip[j])
             /\ \A i \in DOMAIN got[j] :
                    got[j][i] = Note => (i + 1 \in DOMAIN got[j] /\ got[j][i + 1] = Ans))

\* Forbids a resumed connection's old updates, or a missed live one.
ResumeSeesLive ==
    \A j \in Joiners :
        joiner[j] = "resumed" => Visible(got[j]) = SubSeq(owner, mark[j] + 1, Len(owner))

\* Forbids an update that reaches a connection before its answer.
AnswerFirst == \A j \in Joiners : ~early[j]

\* Forbids a closed connection that gets anything after it closed.
ClosedGetsNothing == \A j \in Joiners : joiner[j] = "closed" => Len(got[j]) = closedLen[j]

\* A follower's refused mode or config request, and its ignored hooks, change
\* nothing. Its system prompt applies from the next turn and is outside this
\* property.
RefusedFollowerChangeChangesNothing == ~changed

\* Forbids a running copy that holds more updates than its limit.
CopyBounded == Len(copy) <= Limit

\* Forbids a running copy that lacks an update without marking it dropped.
DropIsNoted == phase = "running" => (Len(copy) < Len(runItems) => dropped)

\* Forbids a run in which no connection that asks to join ever gets its answer.
JoinWorks == <>(\E j \in Joiners : joiner[j] \in {"loaded", "resumed"})

\* Forbids a client write while a thread holds the audience lock (s14a3 part 4): the UI
\* thread that takes the lock never waits on a client.
NoWriteUnderHold == ~holdWrote

\* Forbids a live member's gap, repeat, or misplaced frame: what its connection was sent
\* and has queued is its replay (the log up to its position, the copy, the notice, the
\* answer), then every live update after its position, each once, in order.
EachFrameOnceInOrder ==
    Outbox =>
        \A j \in Joiners :
            joiner[j] = "loaded" =>
                LET r == got[j] \o fifo[j] IN
                    /\ Len(r) >= Len(replay[j])
                    /\ SubSeq(r, 1, Len(replay[j])) = replay[j]
                    /\ Visible(r) = Keep(owner, skip[j])

\* Forbids a copy or live update given to a joiner in another connection's version: each
\* joiner's version follows its own initialize (G3, the per-connection extension filter).
OwnVersion == \A j \in Joiners : \A i \in DOMAIN ver[j] : ver[j][i] = (j \in Listing)

\* Forbids a pending member's outbox past its cap.
OutboxBounded == \A j \in Joiners : Len(pend[j]) <= Cap

\* Witness: a joiner's answer is pending while the audience lock is held. It must
\* be violated, so the window that AnswerFirst guards is reached.
WitnessListed == ~(\E j \in Joiners : joiner[j] \in {"listed", "resuming"})

=============================================================================
