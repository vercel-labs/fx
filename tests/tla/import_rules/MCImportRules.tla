--------------------------- MODULE MCImportRules ---------------------------
(***************************************************************************)
(* The small graph of the configs in this folder. Two libfx roots, three   *)
(* engine files, two CLI files, and one module with its door and an inner  *)
(* file; x does not exist yet, so a pull request can add it.               *)
(*                                                                         *)
(*   r1 -> e1 -> c1 -> e3 -> c2      e1 -> c1 is the one crossing; e3 is   *)
(*   r1 -> d -> i                    reached only through the CLI file c1  *)
(*   r2 -> e2                                                              *)
(***************************************************************************)
EXTENDS ImportRules

MCFiles == {"r1", "r2", "e1", "e2", "e3", "c1", "c2", "d", "i", "x"}
MCRoots == {"r1", "r2"}
MCPlaces == {"core", "ui", "agents"}
MCPlaceSide == [p \in MCPlaces |-> IF p = "ui" THEN "cli" ELSE "engine"]
MCPlaceModule == [p \in MCPlaces |-> IF p = "agents" THEN "agents" ELSE "none"]
MCDoors == [m \in {"agents"} |-> "d"]
MCInitPresent == MCFiles \ {"x"}

MCInitImports == [f \in MCFiles |->
    CASE f = "r1" -> {"e1", "d"}
      [] f = "r2" -> {"e2"}
      [] f = "e1" -> {"c1"}
      [] f = "c1" -> {"e3"}
      [] f = "e3" -> {"c2"}
      [] f = "d" -> {"i"}
      [] OTHER -> {}]

MCInitHome == [f \in MCFiles |->
    CASE f \in {"c1", "c2"} -> "ui"
      [] f \in {"d", "i"} -> "agents"
      [] OTHER -> "core"]

=============================================================================
