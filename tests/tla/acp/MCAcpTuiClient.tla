---------------------------- MODULE MCAcpTuiClient ----------------------------
(***************************************************************************)
(* Exhaustive model of AcpTuiClient: one turn with an event of each hook   *)
(* point and a local host event, read by the TUI and by one joiner in      *)
(* every order. The configs set the mode and the planted bug.              *)
(***************************************************************************)
EXTENDS AcpTuiClient

MCKinds == <<"event", "exec", "deferred", "output", "local", "mcp", "web", "compaction", "report", "finish">>

\* Every turn is emitted and read in full.
TurnRead == <>Done
=============================================================================
