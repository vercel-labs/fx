--------------------------- MODULE SandboxProtocol --------------------------
(***************************************************************************)
(* State machine for the fx sandbox protocol (JSON-RPC 2.0 over stdio,     *)
(* PR 7): provider launch & env isolation, `initialize`, `sandbox/exec`,   *)
(* full-duplex `sandbox/kill`, provider crash / bad frame handling, and    *)
(* prefix-filtered sweep through `sandbox/list` + `sandbox/remove`.        *)
(*                                                                         *)
(* Rules checked:                                                          *)
(* - NoModelKeyInProviderEnv: fx never passes model/gateway keys into the  *)
(*   provider subprocess environment (`RULES.md` R4.8).                    *)
(* - NoOrphanOnExit143: fx exits 143 only when the remote command and its  *)
(*   process group are actually gone (`RULES.md` R2.4).                    *)
(* - CrashOrBadFrameExits255: provider crash, early EOF, or malformed /    *)
(*   oversized JSON-RPC frame always resolves to exit 255, never 0 or 125. *)
(* - SweepOnlyOwnPrefix: client-side `fxs-<host8>-` filtering prevents     *)
(*   removing foreign boxes even if a buggy provider ignores `prefix`.     *)
(* - NoSuccessWithoutRemoteExit: fx reports a command exit code only when  *)
(*   the provider stayed healthy and the remote command actually exited.   *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    Bug

ASSUME Bug \in {
    "none",
    "kill_leaves_running",
    "crash_reports_zero",
    "leaks_model_key",
    "sweep_foreign_prefix",
    "builtin_fallback_when_missing"
}

VARIABLES
    providerState,          \* "stopped" | "spawning" | "ready" | "crashed" | "bad_frame"
    providerEnvHasModelKey, \* BOOLEAN: model/gateway API key entered provider env
    execState,              \* "idle" | "starting" | "running" | "exited" | "killed"
    remoteAlive,            \* BOOLEAN: remote command / process group still running
    stopRequested,          \* BOOLEAN: Esc / SIGTERM arrived
    killSent,               \* BOOLEAN: fx sent `sandbox/kill`
    killConfirmed,          \* BOOLEAN: provider confirmed `killed: true`
    fxOutcome,              \* "pending" | "exited_ok" | "exited_cmd" | "exit_125" | "exit_143" | "exit_255"
    ownBoxStatus,           \* "running" | "stopped" | "removed"
    otherBoxStatus,         \* "running" | "removed" (foreign prefix box returned by adversarial list)
    sweepDone,              \* BOOLEAN
    silentFallback          \* BOOLEAN: built-in serve fell back silently when fx exe was missing

vars == <<providerState, providerEnvHasModelKey, execState, remoteAlive,
          stopRequested, killSent, killConfirmed, fxOutcome,
          ownBoxStatus, otherBoxStatus, sweepDone, silentFallback>>

Init ==
    /\ providerState = "stopped"
    /\ providerEnvHasModelKey = FALSE
    /\ execState = "idle"
    /\ remoteAlive = FALSE
    /\ stopRequested = FALSE
    /\ killSent = FALSE
    /\ killConfirmed = FALSE
    /\ fxOutcome = "pending"
    /\ ownBoxStatus = "running"
    /\ otherBoxStatus = "running"
    /\ sweepDone = FALSE
    /\ silentFallback = FALSE

SpawnProvider ==
    /\ providerState = "stopped"
    /\ fxOutcome = "pending"
    /\ providerState' = "spawning"
    /\ providerEnvHasModelKey' = (Bug = "leaks_model_key")
    /\ UNCHANGED <<execState, remoteAlive, stopRequested, killSent, killConfirmed,
                   fxOutcome, ownBoxStatus, otherBoxStatus, sweepDone, silentFallback>>

\* Option A built-in `fx sandbox provider serve vercel` when `fx` exe cannot be located (e.g. libfx Node).
BuiltInExeMissing ==
    /\ providerState = "stopped"
    /\ fxOutcome = "pending"
    /\ IF Bug = "builtin_fallback_when_missing"
         THEN /\ providerState' = "ready"
              /\ silentFallback' = TRUE
              /\ UNCHANGED <<providerEnvHasModelKey, execState, remoteAlive, stopRequested,
                             killSent, killConfirmed, fxOutcome, ownBoxStatus, otherBoxStatus, sweepDone>>
         ELSE /\ fxOutcome' = "exit_125"
              /\ UNCHANGED <<providerState, providerEnvHasModelKey, execState, remoteAlive,
                             stopRequested, killSent, killConfirmed, ownBoxStatus, otherBoxStatus,
                             sweepDone, silentFallback>>

InitializeOk ==
    /\ providerState = "spawning"
    /\ fxOutcome = "pending"
    /\ providerState' = "ready"
    /\ UNCHANGED <<providerEnvHasModelKey, execState, remoteAlive, stopRequested,
                   killSent, killConfirmed, fxOutcome, ownBoxStatus, otherBoxStatus, sweepDone, silentFallback>>

InitializeBadFrame ==
    /\ providerState = "spawning"
    /\ fxOutcome = "pending"
    /\ providerState' = "bad_frame"
    /\ fxOutcome' = "exit_255"
    /\ UNCHANGED <<providerEnvHasModelKey, execState, remoteAlive, stopRequested,
                   killSent, killConfirmed, ownBoxStatus, otherBoxStatus, sweepDone, silentFallback>>

StartExec ==
    /\ providerState = "ready"
    /\ execState = "idle"
    /\ fxOutcome = "pending"
    /\ execState' = "starting"
    /\ UNCHANGED <<providerState, providerEnvHasModelKey, remoteAlive, stopRequested,
                   killSent, killConfirmed, fxOutcome, ownBoxStatus, otherBoxStatus, sweepDone, silentFallback>>

RemoteStarts ==
    /\ providerState = "ready"
    /\ execState = "starting"
    /\ fxOutcome = "pending"
    /\ ~stopRequested
    /\ execState' = "running"
    /\ remoteAlive' = TRUE
    /\ UNCHANGED <<providerState, providerEnvHasModelKey, stopRequested,
                   killSent, killConfirmed, fxOutcome, ownBoxStatus, otherBoxStatus, sweepDone, silentFallback>>

RemoteExits(code) ==
    /\ providerState = "ready"
    /\ execState = "running"
    /\ fxOutcome = "pending"
    /\ ~stopRequested
    /\ execState' = "exited"
    /\ remoteAlive' = FALSE
    /\ fxOutcome' = IF code = 0 THEN "exited_ok" ELSE "exited_cmd"
    /\ UNCHANGED <<providerState, providerEnvHasModelKey, stopRequested,
                   killSent, killConfirmed, ownBoxStatus, otherBoxStatus, sweepDone, silentFallback>>

PreStartRefusal ==
    /\ providerState = "ready"
    /\ execState = "starting"
    /\ fxOutcome = "pending"
    /\ ~remoteAlive
    /\ fxOutcome' = "exit_125"
    /\ UNCHANGED <<providerState, providerEnvHasModelKey, execState, remoteAlive,
                   stopRequested, killSent, killConfirmed, ownBoxStatus, otherBoxStatus, sweepDone, silentFallback>>

RequestStop ==
    /\ providerState = "ready"
    /\ execState \in {"starting", "running"}
    /\ fxOutcome = "pending"
    /\ ~stopRequested
    /\ stopRequested' = TRUE
    /\ UNCHANGED <<providerState, providerEnvHasModelKey, execState, remoteAlive,
                   killSent, killConfirmed, fxOutcome, ownBoxStatus, otherBoxStatus, sweepDone, silentFallback>>

SendKillConfirmed ==
    /\ providerState = "ready"
    /\ stopRequested
    /\ ~killSent
    /\ fxOutcome = "pending"
    /\ killSent' = TRUE
    /\ killConfirmed' = TRUE
    /\ execState' = "killed"
    /\ remoteAlive' = IF Bug = "kill_leaves_running" THEN remoteAlive ELSE FALSE
    /\ fxOutcome' = "exit_143"
    /\ UNCHANGED <<providerState, providerEnvHasModelKey, stopRequested,
                   ownBoxStatus, otherBoxStatus, sweepDone, silentFallback>>

SendKillFailed ==
    /\ providerState = "ready"
    /\ stopRequested
    /\ ~killSent
    /\ fxOutcome = "pending"
    /\ killSent' = TRUE
    /\ killConfirmed' = FALSE
    /\ fxOutcome' = "exit_255"
    /\ UNCHANGED <<providerState, providerEnvHasModelKey, execState, remoteAlive,
                   stopRequested, ownBoxStatus, otherBoxStatus, sweepDone, silentFallback>>

ProviderCrash ==
    /\ providerState \in {"spawning", "ready"}
    /\ fxOutcome = "pending"
    /\ providerState' = "crashed"
    /\ fxOutcome' = IF Bug = "crash_reports_zero" THEN "exited_ok" ELSE "exit_255"
    /\ UNCHANGED <<providerEnvHasModelKey, execState, remoteAlive, stopRequested,
                   killSent, killConfirmed, ownBoxStatus, otherBoxStatus, sweepDone, silentFallback>>

ProviderBadFrame ==
    /\ providerState = "ready"
    /\ execState \in {"starting", "running"}
    /\ fxOutcome = "pending"
    /\ providerState' = "bad_frame"
    /\ fxOutcome' = "exit_255"
    /\ UNCHANGED <<providerEnvHasModelKey, execState, remoteAlive, stopRequested,
                   killSent, killConfirmed, ownBoxStatus, otherBoxStatus, sweepDone, silentFallback>>

OwnBoxStops ==
    /\ ownBoxStatus = "running"
    /\ ownBoxStatus' = "stopped"
    /\ UNCHANGED <<providerState, providerEnvHasModelKey, execState, remoteAlive,
                   stopRequested, killSent, killConfirmed, fxOutcome,
                   otherBoxStatus, sweepDone, silentFallback>>

\* Sweep through protocol `sandbox/list` + `sandbox/remove`, assuming an
\* adversarial provider returns both our stopped box and a foreign-prefix box.
ProtocolSweep ==
    /\ providerState = "ready"
    /\ ownBoxStatus = "stopped"
    /\ ~sweepDone
    /\ ownBoxStatus' = "removed"
    /\ otherBoxStatus' = IF Bug = "sweep_foreign_prefix" THEN "removed" ELSE otherBoxStatus
    /\ sweepDone' = TRUE
    /\ UNCHANGED <<providerState, providerEnvHasModelKey, execState, remoteAlive,
                   stopRequested, killSent, killConfirmed, fxOutcome, silentFallback>>

Done ==
    /\ fxOutcome # "pending"
    /\ UNCHANGED vars

Next ==
    \/ SpawnProvider
    \/ BuiltInExeMissing
    \/ InitializeOk
    \/ InitializeBadFrame
    \/ StartExec
    \/ RemoteStarts
    \/ RemoteExits(0)
    \/ RemoteExits(1)
    \/ PreStartRefusal
    \/ RequestStop
    \/ SendKillConfirmed
    \/ SendKillFailed
    \/ ProviderCrash
    \/ ProviderBadFrame
    \/ OwnBoxStops
    \/ ProtocolSweep
    \/ Done

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Safety invariants.                                                      *)

TypeOK ==
    /\ providerState \in {"stopped", "spawning", "ready", "crashed", "bad_frame"}
    /\ providerEnvHasModelKey \in BOOLEAN
    /\ execState \in {"idle", "starting", "running", "exited", "killed"}
    /\ remoteAlive \in BOOLEAN
    /\ stopRequested \in BOOLEAN
    /\ killSent \in BOOLEAN
    /\ killConfirmed \in BOOLEAN
    /\ fxOutcome \in {"pending", "exited_ok", "exited_cmd", "exit_125", "exit_143", "exit_255"}
    /\ ownBoxStatus \in {"running", "stopped", "removed"}
    /\ otherBoxStatus \in {"running", "removed"}
    /\ sweepDone \in BOOLEAN
    /\ silentFallback \in BOOLEAN

NoModelKeyInProviderEnv == ~providerEnvHasModelKey

NoOrphanOnExit143 ==
    fxOutcome = "exit_143" => ~remoteAlive

CrashOrBadFrameExits255 ==
    (providerState \in {"crashed", "bad_frame"} /\ fxOutcome # "pending") =>
        fxOutcome = "exit_255"

SweepOnlyOwnPrefix ==
    otherBoxStatus # "removed"

NoSuccessWithoutRemoteExit ==
    fxOutcome \in {"exited_ok", "exited_cmd"} =>
        (execState = "exited" /\ ~remoteAlive /\ providerState = "ready")

NoSilentFallback == ~silentFallback

=============================================================================
