---------------------------- MODULE MCAcpTuiLeader ----------------------------
(***************************************************************************)
(* Exhaustive model of AcpTuiLeader: two or three processes, each a TUI or  *)
(* fx acp, with one reader connection and one TUI-led turn, in every order  *)
(* of starts, listens, locks, takeovers, records, clears, unlocks, exits,   *)
(* crashes, and reader steps. The configs set the constants.               *)
(***************************************************************************)
EXTENDS AcpTuiLeader
=============================================================================
