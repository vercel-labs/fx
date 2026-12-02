-------------------------- MODULE ImportRulesTrace --------------------------
(***************************************************************************)
(* One pull request on fx's real import graph, as a behavior of            *)
(* ImportRules.tla: the base commit's graph is the first state, and one    *)
(* step sets every variable to the head's graph. TLC checks the rules in   *)
(* both states and BaselineShrinks on the step.                            *)
(*                                                                         *)
(* tests/tla/drivers/import_rules/driver.ts writes ImportRulesObs from     *)
(* scripts/import_graph.py's report of each commit. A file is a number,    *)
(* TName gives its path, and its place is its module's folder, "cli" for   *)
(* the CLI side, or "engine".                                              *)
(***************************************************************************)
EXTENDS ImportRules, ImportRulesObs

TraceInit ==
    /\ present = BasePresent
    /\ imports = BaseImports
    /\ home = THome
    /\ baseline = BaseBaseline
    /\ changes = 0

TraceStep ==
    /\ changes = 0
    /\ present' = HeadPresent
    /\ imports' = HeadImports
    /\ home' = THome
    /\ baseline' = HeadBaseline
    /\ changes' = 1

TraceSpec == TraceInit /\ [][TraceStep]_vars

=============================================================================
