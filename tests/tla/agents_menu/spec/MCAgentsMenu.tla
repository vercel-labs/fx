---- MODULE MCAgentsMenu ----
\* Small constants for TLC. agents-menu.cfg: two instances, the first with
\* two subagents and the second with one, one subagent open at the start.
\* agents-menu-three.cfg: three instances, so a closed instance gives way to
\* the next one in launch order, wrapping. Both have the environment and the
\* person's searches. agents-menu-drive.cfg: the world
\* tests/tla/drivers/agents_menu/spec-to-binary.ts starts, two instances and
\* the first's subagents alpha and beta, with only the person's steps and no
\* search, whose state graph the driver walks on the binary.
EXTENDS AgentsMenu

MCInstanceOrder == <<"i1", "i2">>
MCSubs == {"s1", "s2", "s3"}
MCParent == [s \in MCSubs |-> IF s = "s3" THEN "i2" ELSE "i1"]
MCInitOrder == <<"i1", "s1", "i2">>

MC3InstanceOrder == <<"i1", "i2", "i3">>
MC3Subs == {"s1", "s2"}
MC3Parent == [s \in MC3Subs |-> IF s = "s1" THEN "i1" ELSE "i3"]
MC3InitOrder == <<"i1", "s1", "i2", "i3", "s2">>

MCDriveInstanceOrder == <<"i1", "i2">>
MCDriveSubs == {"alpha", "beta"}
MCDriveParent == [s \in MCDriveSubs |-> "i1"]
MCDriveInitOrder == <<"i1", "alpha", "beta", "i2">>

\* Activity projection. Check each possible refresh independently, including
\* an exit between arming Delete and pressing it again. The two shells have
\* the same local ID but different owners.
Shells == {"i1/shell-1", "i2/shell-1"}
Monitors == {"i1/monitor-1"}
Tree == <<"i1", "i1/shell-1", "i1/monitor-1", "i2", "i2/shell-1">>
Work == Shells \cup Monitors
Categories == {Range(Tree), Instances, Shells, Monitors}

ActivityInit ==
    /\ Init
    /\ order = Tree

ActivityRefresh ==
    /\ act = "init"
    /\ \E tab \in Categories, matches \in SUBSET Range(Tree),
          enabled \in BOOLEAN, previous \in Range(Tree) :
        LET allowed == IF enabled THEN tab ELSE tab \ Monitors
            visible == SelectSeq(Tree, LAMBDA r : r \in allowed \cap matches)
            target == IF visible = <<>> THEN None ELSE Pick(visible, previous, onScreen)
        IN /\ order' = visible
           /\ sel' = target
           /\ armed' = IF previous = target /\ previous \in Work THEN previous ELSE None
           /\ onScreen' = IF target \in Instances \/ (Mutation = "preview_work" /\ target \in Work)
                          THEN target ELSE onScreen
           /\ act' = "list"
           /\ open' = TRUE
           /\ origin' = onScreen
    /\ UNCHANGED <<searching, hidden, run, pressed>>

\* Hover can start from the original session or a previously previewed agent.
ActivityHover ==
    /\ act = "list"
    /\ sel' \in Range(order) \cap Work
    /\ origin' = onScreen
    /\ onScreen' = IF Mutation = "preview_work" THEN sel' ELSE onScreen
    /\ armed' = None
    /\ act' = "hover"
    /\ UNCHANGED <<order, open, searching, hidden, run, pressed>>

ActivityEnter ==
    /\ act \in {"list", "hover"} /\ sel # None
    /\ act' = IF sel \in Work THEN "ignored" ELSE "switch"
    /\ open' = (sel \in Work)
    /\ armed' = None
    /\ UNCHANGED <<order, onScreen, sel, origin, searching, hidden, run, pressed>>

ActivitySpec == ActivityInit /\ [][ActivityRefresh \/ ActivityHover \/ ActivityEnter]_vars
ActivityScreen == act # "init" => onScreen = IF sel \in Instances THEN sel ELSE origin
ActivitySelection == act # "init" =>
    /\ IF order = <<>> THEN sel = None ELSE sel \in Range(order)
    /\ armed # None => armed = sel /\ armed \in Work
    /\ sel \in Work => open /\ act \in {"list", "hover", "ignored"}
    /\ act = "switch" => sel = onScreen
====
