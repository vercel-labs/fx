------------------------- MODULE MCAcpSubagents -------------------------
(* Bounds for AcpSubagents: at most four unread messages, or seven while a  *)
(* reload's burst (its replay, its waiting requests, and its response) is   *)
(* unread.                                                                   *)
EXTENDS AcpSubagents

ChanBound == Len(chan) <= 4 \/ (\E i \in 1..Len(chan) : chan[i].kind = "loaded" /\ Len(chan) <= 7)
=============================================================================
