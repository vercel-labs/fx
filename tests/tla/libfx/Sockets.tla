---- MODULE Sockets ----
\* One libfx session and its host: the "every socket empty" rules of
\* docs/fx-architect/doc.md section 3, decisions 3, 4, 21 and 24. The build
\* switches of #2623 and #2680 are size work and play no part here.
\*
\* libfx starts with no tools and no provider tool on. The host registers
\* tools at runtime, turns provider tools on, and may set a permission policy.
\* With no policy, libfx asks the host before every tool call it runs, and the
\* SDK, as the host, answers yes. A provider tool runs at the provider, so libfx
\* asks nothing about it: the host's turn-on is the host's consent (decision 3). A call to a name the host did not register ends with a
\* tool error. libfx makes no file, process or network effect of its own:
\* every effect is made by a host tool or by a host power, such as a provider
\* tool the host turned on.
\*
\* Mode is what libfx does with a call when no policy is set. "ask" is the
\* design, and since F12 it is libfx's default: it asks the host. "auto" is what
\* libfx did before F12: the default mode ran a dynamic tool after an automatic
\* review, with no question to the host (src/host/tools/tool_admission.zig:1519-1546,
\* see sockets-today.cfg). fx acp keeps auto as its own default, and that mode is
\* fx's policy.
\* SdkAnswer is the answer the SDK gives when the app set no policy: "yes"
\* (decision 24), or "cancelled", which sdk/engine.js sends when the app has
\* no onPermission (sdk/engine.js:1782-1786).
\*
\* The model keeps a call in pending until it has an outcome: it ran, or it
\* ended with a tool error. Bug selects one planted defect, or "none".
\*
\* The hooks socket (user_hooks.TurnHooks, which the host fills) runs the
\* user's hooks around each model request and each tool call. hooksOn is TRUE
\* when the host filled it; then hookLog records the hooks and the socket's
\* steps in the order they ran, and HookOrder states that order as the code
\* runs it today:
\*   src/libfx/agent/runtime/orchestrator.zig, streamMainCompletion
\*     PreModelRequest, the model request, then PostModelRequest
\*   orchestrator.zig, processQueuedPromptLoop
\*     the loop over the prepared calls runs PreToolUse for every call of the
\*     step before any call is reviewed, asked about, or run; then each call
\*     in turn; then PostToolBatch, after the step's last call, before the
\*     next model request
\*   src/libfx/agent/runtime/user_hooks.zig, preToolUse
\*     returns at once for a call that is not ready: a call to a name the host
\*     did not make available, or a provider tool, gets no PreToolUse
\*   src/host/tools/tool_admission.zig, permissionRequestVerdictOf
\*     the PermissionRequest hooks run right before the host would be asked
\*   src/libfx/agent/runtime/tool_batch.zig, appendToolResultContent
\*     PostToolUse (or PostToolUseFailure) runs on the tool's own output as
\*     its result is recorded, before the next call; a denied call and an
\*     unsupported one get none
\* Modelling choices: every hook is configured and gives no answer, so the
\* host's answer stays the socket's answer (a hook's allow or deny stands in
\* for the person, and AskWithoutPolicy covers that answer as the host's).
\* After PowerOff the host runs no hooks. The engine reaches the user's hooks
\* only through that field:
\*   src/libfx/agent/runtime/user_hooks.zig, TurnHooks
\*     a turn's hooks are the UserHooksRuntime the host passes in its
\*     lifecycle context (acp/prompt.zig and the TUI pass the session's);
\*     active() is false without one, and every hook runs through its
\*     dispatch; the engine uses src/hooks/hooks.zig only for its types
\* ownHooks records a hook the engine ran without the field.
\* tests/tla/hooks/HookTurn.tla holds
\* the rest of the hooks' rules: PermissionDenied, Stop, their caps, a failed
\* hook, and cancel.
\*
\* The terminals socket (Socket.terminals, which fills
\* release_agent_terminal_lease) gives back the agent's write lease on a
\* terminal session when a turn ends. The lease part follows one session and
\* one turn, as the code runs them today:
\*   src/tools/shell/shell.zig, the shell tool's write
\*     a write call acquires the agent's write lease (refused while a person
\*     holds the session), writes under it, and releases it; when the call
\*     fails, a deferred release tries once more, and that try can fail too
\*   src/core/terminal/native_session.zig, writeAction
\*     once the turn is cancelled, each lease step returns Cancelled, the
\*     deferred release among them
\*   src/libfx/agent/runtime/orchestrator.zig, processQueuedPromptLoop
\*     the turn tracks the session before the write runs, and stops tracking
\*     it only when the write succeeded; a second write to the same session
\*     keeps the one entry (finalization.zig track_agent_terminal_lease)
\*   src/libfx/agent/runtime/finalization.zig, finish and leaveOpenForResume
\*     however the turn ends, cancelled or not, it asks the host to release
\*     every session it still tracks; a release that meets a person's lease
\*     or no session counts as done (shell.zig LeaseReleaseRun)
\* Modelling choices: a host that registers the shell tool fills terminals,
\* and a busy terminal client takes the release within its retries. The lease
\* part runs only when LeasesOn is TRUE (MCSocketsLease.tla), so the other
\* configs keep their size; LeaseWrites bounds the writes of the turn.
\*
\* The provider socket (Socket.agent_stream_provider, which the host fills)
\* carries every model request, and the host owns every credential. The
\* provider part follows a turn's requests and the cache warmer's pings, as
\* the code runs them today:
\*   src/libfx/agent/runtime/gateway_step.zig, streamModelCompletion
\*     every model request goes through the provider it is given; the turn,
\*     the compactor, image and vision requests are given the socket's
\*   src/libfx/agent/runtime/orchestrator.zig, armCacheWarming
\*     the warmer is armed with the socket's provider, and each ping is the
\*     last request again, sent through it (cache_warmer.zig sendPing)
\*   src/libfx/agent/runtime/credential_renewal.zig, loadCheckingSignIn
\*     after the provider refuses a turn's credential, the engine asks the
\*     host for a new one through Socket.refresh_gateway_credential
\*   src/libfx/agent/runtime/cache_warmer.zig, adoptStoredCredential
\*     after the provider refuses a ping's credential, the warmer gets the
\*     stored login through the host's reader (StoredCredentialReader),
\*     which the host gives it when it creates the warmer; before that, the
\*     warmer read the store itself, the direct read that
\*     sockets-creds-today.cfg keeps as history (WarmerReadsStore)
\* Modelling choices: the requests that the model part already has stand
\* for the turn's requests; a ping comes only after one; the provider
\* refuses one credential at a time. The provider part runs only when
\* CredsOn is TRUE (MCSocketsCreds.tla), so the other configs keep their
\* size.
\*
\* The live tool authority socket (Socket.live_tool_authority, which a host
\* fills, as the subagent host does for a child) decides what each tool call
\* may do. The authority part follows a step's calls as the code runs them
\* today:
\*   src/libfx/agent/runtime/orchestrator.zig, processQueuedPromptLoop
\*     each call asks the host for its authority (resolveLiveToolAuthority)
\*     before it is reviewed or asked about, asks again after the
\*     permission check until the host's generation holds, and runs with
\*     the authority it got (the call's .live_authority)
\*   src/libfx/agent/runtime/deps.zig, LiveToolAuthorityProvider
\*     the answer borrows the call's action arena, which lives through the
\*     call's admission and run and no longer
\* Modelling choices: the asks of one call are one step, and the host's
\* authority allows the call (a denied call ends unrun, as a no does, which
\* AskWithoutPolicy covers). The authority part runs only when AuthorityOn is
\* TRUE (MCSocketsAuthority.tla).
\*
\* The workspace socket (Socket.context_registry, which the host fills) gives
\* the engine what it knows of the workspace's files. The workspace part
\* follows the stamps of delivered instruction files, as the code runs them:
\*   src/libfx/agent/runtime/orchestrator.zig, commitContextNote and
\*   seedNoteSources
\*     each delivered rules file gets a stamp, and a later turn compares the
\*     saved stamp with a new one to tell whether the file changed (D93);
\*     the stamp comes from the registry's instruction files source, which
\*     the host fills
\* Before L18c the engine stamped a local file by its own stat
\* (InstructionFiles.sourceStamp, .filesystem), the direct read that
\* sockets-workspace-today.cfg keeps as history (EngineStatsToday). The
\* workspace capture (Socket.start_workspace_capture and reach_workspace) and
\* the /trace records are writes the host makes for the engine, which
\* NoOwnEffects already states. The workspace part also follows the paths a
\* ready call acts on, as the code runs them:
\*   src/libfx/agent/tool_preparation.zig, prepareRegisteredApplicableTargets
\*     a captured command's working folder and a builtin file tool's paths,
\*     resolved on disk, choose the folder rules the call brings (D93); they
\*     come from the host's Socket.resolve_call_targets
\* Before L18c-2 the engine resolved them on disk itself, through
\* src/libfx/permissions/permissions.zig, the direct read that
\* sockets-targets-today.cfg keeps as history (EngineResolvesToday). It also
\* follows the root of an always grant for a path outside the workspace:
\*   src/libfx/permissions/permissions.zig, suggestedSessionGrants and
\*     structuredFileGrantOffer: the grant covers the target's folder, so they
\*     need to know whether the target is an existing folder; the host's
\*     resolved target says it (target_is_directory, a file change's targets)
\* Before L18c-2 suggestedSessionGrants stat'd the target itself
\* (externalPathGrantRoot), the direct read that sockets-grant-root-today.cfg
\* keeps as history (EngineGrantStatToday). The workspace part runs only when
\* WorkspaceOn is TRUE (MCSocketsWorkspace.tla).
EXTENDS Naturals, FiniteSets, Sequences

CONSTANTS
    MaxCalls,   \* calls the model can make in one run
    Names,      \* tool names a model can call, registered or not
    Providers,  \* provider tool names
    Mode,       \* "ask" (design) or "auto" (today)
    SdkAnswer,  \* the SDK's answer with no policy: "yes" or "cancelled"
    Bug         \* "none", or one planted defect

Bugs == {"none", "start_provider", "builtin_tool", "run_unanswered",
         "sdk_answers_no", "no_unknown_error", "offer_all", "own_effect",
         "run_after_off", "unoffered_runs", "answer_reused", "post_tool_early",
         "drop_on_failure", "own_credential", "authority_kept", "engine_hooks",
         "engine_stats", "engine_resolves", "engine_grant_stat",
         "engine_walks_change", "engine_reviews", "engine_reads_profile",
         "core_owns_trace", "engine_reads_snapshot", "engine_renders"}

ASSUME MaxCalls \in Nat /\ Mode \in {"ask", "auto"} /\ SdkAnswer \in {"yes", "cancelled"} /\ Bug \in Bugs

VARIABLES
    registry,       \* tool names the host registered
    policy,         \* "none" or "some": the host's permission policy
    isSdk,          \* TRUE when the host is the SDK
    providerOn,     \* provider tools the host has on now
    turnedOn,       \* history: provider tools the host ever turned on
    seenProviders,  \* history: provider tools the model was offered
    callName,       \* [Ids -> tool name the model called, or "none"]
    nextId,         \* calls the model has made
    pending,        \* calls with no outcome yet
    unknownCall,    \* calls to a name the host had not made available when called
    asked,          \* calls the host was asked about and has not answered
    everAsked,      \* history: calls the host was ever asked about
    answer,         \* [Ids -> "none", "yes", "no" or "cancelled"]
    ran,            \* calls whose tool ran
    errored,        \* calls that ended with a tool error
    effects,        \* set of [kind, by] records
    power,          \* "on" or "off"
    ranAtOff,       \* history: calls that had run when power went off
    startSnap,      \* history: <<registry, providerOn>> as Init set them
    hooksOn,        \* TRUE when the host filled the hooks socket
    hookLog,        \* history: the hooks and socket steps, in the order they ran
    req,            \* "idle", "open" (a model request is out), or "step" (its calls)
    stepCalls,      \* the calls the current model request returned
    lease,          \* the session's write lease: "none", "agent", or "human"
    tracked,        \* the turn tracks the session's lease for its end
    write,          \* the write call: "idle", "tracked", "held", or "written"
    writes,         \* write calls the turn has made
    turn,           \* "running", "cancelled", or "ended"
    via,            \* history: who sent a model request, "host" (the socket's provider) or "engine"
    refused,        \* whose credential the provider refused: "none", "turn", or "ping"
    reads,          \* history: who read the credential store, "host" or "engine"
    holds,          \* the calls whose authority from the host the engine holds now
    authAsked,      \* history: the calls the engine asked the host's authority for
    ownHooks,       \* history: the calls the engine ran a user hook for without the hooks socket
    wsReads,        \* history: who read the workspace for the engine, "host" or "engine"
    reviewHands,    \* history: who made an automatic review or its record, "host" or "engine"
    profileReads,   \* history: who read an agent profile's files for the engine, "host" or "engine"
    traceSinks,     \* history: who owned the sink each MCP core trace step went to, "host" or "core"
    snapshotReads,  \* history: who loaded, wrote or deleted an image snapshot for the engine, "host" or "engine"
    renders,        \* history: who rendered a reply's text for a screen, "front_end" or "engine"
    factSources     \* history: what the engine's text facts of a reply were read from, "source" or "rendered"

hostVars == <<registry, policy, isSdk, providerOn, turnedOn>>
modelVars == <<seenProviders, callName, nextId, pending, unknownCall>>
resultVars == <<asked, everAsked, answer, ran, errored, effects>>
hookVars == <<hooksOn, hookLog, req, stepCalls>>
leaseVars == <<lease, tracked, write, writes, turn>>
providerVars == <<via, refused, reads>>
authVars == <<holds, authAsked>>
wsVars == <<wsReads, reviewHands, profileReads, traceSinks, snapshotReads, renders, factSources>>
vars == <<hostVars, modelVars, resultVars, power, ranAtOff, startSnap, hookVars, leaseVars, providerVars, authVars, ownHooks, wsVars>>

\* The lease part runs only when a config overrides these (MCSocketsLease.tla).
LeasesOn == FALSE
LeaseWrites == 0
\* The provider part runs only when a config overrides CredsOn
\* (MCSocketsCreds.tla). WarmerReadsStore is the cache warmer's direct read
\* of the store, as the code did it before L17 PR 9 (sockets-creds-today.cfg).
CredsOn == FALSE
WarmerReadsStore == FALSE
\* The authority part runs only when a config overrides AuthorityOn
\* (MCSocketsAuthority.tla).
AuthorityOn == FALSE
\* The workspace part runs only when a config overrides WorkspaceOn
\* (MCSocketsWorkspace.tla). EngineStatsToday is the engine's own stat of a
\* local instruction file, as the code did it before L18c
\* (sockets-workspace-today.cfg).
WorkspaceOn == FALSE
EngineStatsToday == FALSE
\* EngineResolvesToday is the engine's own resolution of a call's paths on
\* disk, as the code did it before L18c-2 (sockets-targets-today.cfg).
EngineResolvesToday == FALSE
\* EngineGrantStatToday is the engine's own stat of an external target to pick
\* an always grant's root, as the code did it before L18c-2
\* (sockets-grant-root-today.cfg).
EngineGrantStatToday == FALSE
\* EngineWalksChangeToday is the engine's own walk of a typed file change's
\* target, through the host's tool_admission.prepareFileMutationCall that it
\* imports, as the code did it before L18d (sockets-change-walk-today.cfg).
EngineWalksChangeToday == FALSE
\* The review part runs only when a config overrides ReviewOn
\* (MCSocketsReview.tla). EngineReviewsToday is the engine's own call of the
\* host's recordReusedReviewHold, as the code did it before L18d
\* (sockets-review-today.cfg).
ReviewOn == FALSE
EngineReviewsToday == FALSE
\* The profiles part runs only when a config overrides ProfilesOn
\* (MCSocketsProfiles.tla). EngineReadsProfileToday is the engine's own read
\* of a child's profile files, through the host's profiles.load and
\* profiles.loadFromMod that authority.zig's ProfileCache imported, as the
\* code did it before L18e (sockets-profiles-today.cfg).
ProfilesOn == FALSE
EngineReadsProfileToday == FALSE
\* The MCP trace part runs only when a config overrides McpTraceOn
\* (MCSocketsMcpTrace.tla). It has no history config: before L18f too, the
\* MCP core wrote each step only to the trace writer its owner handed in.
McpTraceOn == FALSE
\* The images part runs only when a config overrides ImagesOn
\* (MCSocketsImages.tla). EngineReadsSnapshotToday is the engine's own load,
\* write and delete of image snapshots, through the host's
\* image_attachments.zig that the agent loop, the worker and the session files
\* imported, as the code did it before L18g-6 (sockets-images-today.cfg).
ImagesOn == FALSE
EngineReadsSnapshotToday == FALSE
\* The render part runs only when a config overrides RenderOn
\* (MCSocketsRender.tla). EngineRendersToday is fx ask on a terminal before
\* L18g-8: the engine rendered the reply's markdown for it
\* (render_assistant_text) and read its text facts from what it rendered
\* (sockets-render-today.cfg).
RenderOn == FALSE
EngineRendersToday == FALSE

Ids == 1..MaxCalls
Answers == {"yes", "no", "cancelled"}

\* An answer the question did not offer: an option id that the question does not
\* list. The SDK refuses it, so the core stores it as cancelled. The planted
\* defect unoffered_runs stores it as it came.
Unoffered == "unoffered"

\* The planted defect builtin_tool ships one tool that the host never registered.
BuiltinSet == IF Bug = "builtin_tool" THEN {"t2"} ELSE {}

\* Init takes its starting registry and provider set from these two definitions.
\* The planted defect start_provider turns one provider tool on at the start.
InitRegistry == {}
InitProviders == IF Bug = "start_provider" THEN Providers ELSE {}

Available(n) == (n \in registry) \/ (n \in providerOn) \/ (n \in BuiltinSet)

KindOf(n) == IF n = "t1" THEN "file" ELSE IF n = "t2" THEN "process" ELSE "network"

CallBy(n) == IF n \in Providers THEN "hostPower" ELSE "hostTool"

\* One entry of hookLog: a hook or a socket step, and the call it is about (0
\* for a model request and the step's batch).
Ev(e, c) == [ev |-> e, id |-> c]
Logged(e, c) == \E k \in 1..Len(hookLog) : hookLog[k] = Ev(e, c)
\* The host runs hooks, and hookLog records steps, only while the hooks
\* socket is filled and power is on.
HooksRun == hooksOn /\ power = "on"
Log(evs) == IF HooksRun THEN hookLog \o evs ELSE hookLog

\* A call PreToolUse runs for: a ready call, to a host tool the host made
\* available (user_hooks.zig preToolUse returns for any other).
Ready(c) == callName[c] \in Names /\ c \notin unknownCall
PreToolUseDone == \A d \in stepCalls : Ready(d) => Logged("PreToolUse", d)
\* With hooks, a call is asked about, run, or ended only in its step, after
\* every PreToolUse of the step.
InStep(c) == HooksRun => (req = "step" /\ c \in stepCalls /\ PreToolUseDone)

TypeOK ==
    /\ registry \subseteq Names
    /\ providerOn \subseteq Providers
    /\ turnedOn \subseteq Providers
    /\ policy \in {"none", "some"}
    /\ isSdk \in BOOLEAN
    /\ power \in {"on", "off"}
    /\ pending \subseteq Ids
    /\ asked \subseteq Ids
    /\ ran \subseteq Ids
    /\ errored \subseteq Ids
    /\ everAsked \subseteq Ids
    /\ answer \in [Ids -> ({"none"} \cup Answers \cup {Unoffered})]
    /\ hooksOn \in BOOLEAN
    /\ req \in {"idle", "open", "step"}
    /\ stepCalls \subseteq Ids
    /\ lease \in {"none", "agent", "human"}
    /\ tracked \in BOOLEAN
    /\ write \in {"idle", "tracked", "held", "written"}
    /\ writes \in 0..LeaseWrites
    /\ turn \in {"running", "cancelled", "ended"}
    /\ via \subseteq {"host", "engine"}
    /\ refused \in {"none", "turn", "ping"}
    /\ reads \subseteq {"host", "engine"}
    /\ holds \subseteq Ids
    /\ authAsked \subseteq Ids
    /\ ownHooks \subseteq Ids
    /\ wsReads \subseteq {"host", "engine"}
    /\ reviewHands \subseteq {"host", "engine"}
    /\ profileReads \subseteq {"host", "engine"}
    /\ traceSinks \subseteq {"host", "core"}
    /\ snapshotReads \subseteq {"host", "engine"}
    /\ renders \subseteq {"front_end", "engine"}
    /\ factSources \subseteq {"source", "rendered"}

Init ==
    /\ registry = InitRegistry
    /\ policy = "none"
    /\ isSdk \in BOOLEAN
    /\ providerOn = InitProviders
    /\ turnedOn = InitProviders
    /\ seenProviders = {}
    /\ callName = [i \in Ids |-> "none"]
    /\ nextId = 0
    /\ pending = {}
    /\ unknownCall = {}
    /\ asked = {}
    /\ everAsked = {}
    /\ answer = [i \in Ids |-> "none"]
    /\ ran = {}
    /\ errored = {}
    /\ effects = {}
    /\ power = "on"
    /\ ranAtOff = {}
    /\ startSnap = <<InitRegistry, InitProviders>>
    /\ hooksOn \in BOOLEAN
    /\ hookLog = <<>>
    /\ req = "idle"
    /\ stepCalls = {}
    /\ lease = "none"
    /\ tracked = FALSE
    /\ write = "idle"
    /\ writes = 0
    /\ turn = "running"
    /\ via = {}
    /\ refused = "none"
    /\ reads = {}
    /\ holds = {}
    /\ authAsked = {}
    /\ ownHooks = {}
    /\ wsReads = {}
    /\ reviewHands = {}
    /\ profileReads = {}
    /\ traceSinks = {}
    /\ snapshotReads = {}
    /\ renders = {}
    /\ factSources = {}

HostRegister(t) ==
    /\ t \in Names
    /\ t \notin registry
    /\ registry' = registry \cup {t}
    /\ UNCHANGED <<policy, isSdk, providerOn, turnedOn, modelVars, resultVars, power, ranAtOff, startSnap, hookVars, leaseVars, providerVars, authVars, ownHooks, wsVars>>

HostSetPolicy ==
    /\ policy = "none"
    /\ policy' = "some"
    /\ UNCHANGED <<registry, isSdk, providerOn, turnedOn, modelVars, resultVars, power, ranAtOff, startSnap, hookVars, leaseVars, providerVars, authVars, ownHooks, wsVars>>

HostEnableProviderTool(p) ==
    /\ p \in Providers
    /\ p \notin providerOn
    /\ providerOn' = providerOn \cup {p}
    /\ turnedOn' = turnedOn \cup {p}
    /\ UNCHANGED <<registry, policy, isSdk, modelVars, resultVars, power, ranAtOff, startSnap, hookVars, leaseVars, providerVars, authVars, ownHooks, wsVars>>

\* PreModelRequest runs before a model request goes out. A request ends with at
\* least one call, so nextId bounds the requests.
PreModelRequest ==
    /\ HooksRun
    /\ req = "idle"
    /\ nextId < MaxCalls
    /\ req' = "open"
    /\ hookLog' = Log(<<Ev("PreModelRequest", 0)>>)
    /\ UNCHANGED <<hostVars, modelVars, resultVars, power, ranAtOff, startSnap, hooksOn, stepCalls, leaseVars, providerVars, authVars, ownHooks, wsVars>>

\* The model sees every tool that is available, and no other. The planted
\* defect offer_all also offers every provider tool, on or off. With hooks,
\* each call comes back from the open model request.
ModelCalls(name) ==
    /\ power = "on"
    /\ nextId < MaxCalls
    /\ name \in Names \cup Providers
    /\ HooksRun => req = "open"
    /\ LET id == nextId + 1 IN
        /\ nextId' = id
        /\ callName' = [callName EXCEPT ![id] = name]
        /\ pending' = pending \cup {id}
        /\ unknownCall' = IF Available(name) THEN unknownCall ELSE unknownCall \cup {id}
        /\ seenProviders' = seenProviders \cup (IF Bug = "offer_all" THEN Providers ELSE providerOn)
        /\ stepCalls' = IF HooksRun THEN stepCalls \cup {id} ELSE stepCalls
        /\ hookLog' = Log(<<Ev("Call", id)>>)
        /\ via' = via \cup {"host"}
    /\ UNCHANGED <<hostVars, asked, everAsked, answer, ran, errored, effects, power, ranAtOff, startSnap, hooksOn, req, leaseVars, refused, reads, authVars, ownHooks, wsVars>>

\* PostModelRequest runs once the request returned, and the step's calls start.
PostModelRequest ==
    /\ HooksRun
    /\ req = "open"
    /\ stepCalls # {}
    /\ req' = "step"
    /\ hookLog' = Log(<<Ev("PostModelRequest", 0)>>)
    /\ UNCHANGED <<hostVars, modelVars, resultVars, power, ranAtOff, startSnap, hooksOn, stepCalls, leaseVars, providerVars, authVars, ownHooks, wsVars>>

\* PreToolUse runs once for each ready call of the step.
PreToolUse(c) ==
    /\ HooksRun
    /\ req = "step"
    /\ c \in stepCalls
    /\ Ready(c)
    /\ ~Logged("PreToolUse", c)
    /\ hookLog' = Log(<<Ev("PreToolUse", c)>>)
    /\ UNCHANGED <<hostVars, modelVars, resultVars, power, ranAtOff, startSnap, hooksOn, req, stepCalls, leaseVars, providerVars, authVars, ownHooks, wsVars>>

\* A call to a host tool the host made available needs the host's authority
\* when the host filled the authority socket. The planted defect
\* authority_kept lets a call use the authority another call got.
NeedsAuthority(c) == AuthorityOn /\ callName[c] \in Names /\ c \notin unknownCall
HasAuthority(c) == (c \in holds) \/ (Bug = "authority_kept" /\ (holds \ {c}) # {})
\* A call gives its authority back when it ends; the planted defect
\* authority_kept keeps it.
Released(c) == IF Bug = "authority_kept" THEN holds ELSE holds \ {c}

\* The engine asks the host for the call's authority in the call's step,
\* before the call is asked about or run.
ResolveAuthority(c) ==
    /\ NeedsAuthority(c)
    /\ power = "on"
    /\ c \in pending
    /\ c \notin asked
    /\ answer[c] = "none"
    /\ InStep(c)
    /\ c \notin authAsked
    /\ holds' = holds \cup {c}
    /\ authAsked' = authAsked \cup {c}
    /\ UNCHANGED <<hostVars, modelVars, resultVars, power, ranAtOff, startSnap, hookVars, leaseVars, providerVars, ownHooks, wsVars>>

\* The planted defect engine_hooks: with the hooks socket empty, the engine
\* runs the user's PreToolUse hook for a ready call itself, as if it read the
\* hook files on its own.
EngineRunsHook(c) ==
    /\ Bug = "engine_hooks"
    /\ ~hooksOn
    /\ power = "on"
    /\ c \in pending
    /\ Ready(c)
    /\ c \notin ownHooks
    /\ ownHooks' = ownHooks \cup {c}
    /\ UNCHANGED <<hostVars, modelVars, resultVars, power, ranAtOff, startSnap, hookVars, leaseVars, providerVars, authVars, wsVars>>

\* When libfx would ask the host about c (decision 4).
WouldAsk(c) ==
    /\ c \in pending
    /\ c \notin asked
    /\ answer[c] = "none"
    /\ Mode = "ask"
    /\ policy = "none"
    /\ power = "on"
    /\ c \notin unknownCall
    /\ callName[c] \notin providerOn
    /\ Available(callName[c])
    /\ NeedsAuthority(c) => HasAuthority(c)

\* The PermissionRequest hooks run right before the host is asked about c.
PermissionRequest(c) ==
    /\ HooksRun
    /\ InStep(c)
    /\ WouldAsk(c)
    /\ ~Logged("PermissionRequest", c)
    /\ hookLog' = Log(<<Ev("PermissionRequest", c)>>)
    /\ UNCHANGED <<hostVars, modelVars, resultVars, power, ranAtOff, startSnap, hooksOn, req, stepCalls, leaseVars, providerVars, authVars, ownHooks, wsVars>>

\* Decision 4: with no policy, libfx asks the host on every tool call it runs.
\* A turned-on provider tool is not libfx's to ask about: it runs at the provider.
AskHost(c) ==
    /\ WouldAsk(c)
    /\ InStep(c)
    /\ HooksRun => Logged("PermissionRequest", c)
    /\ asked' = asked \cup {c}
    /\ everAsked' = everAsked \cup {c}
    /\ hookLog' = Log(<<Ev("Ask", c)>>)
    /\ UNCHANGED <<hostVars, modelVars, answer, ran, errored, effects, power, ranAtOff, startSnap, hooksOn, req, stepCalls, leaseVars, providerVars, authVars, ownHooks, wsVars>>

\* Decision 24: with no policy, the SDK answers yes. The planted defect
\* sdk_answers_no lets it answer no.
HostAnswers(c, a) ==
    /\ c \in asked
    /\ a \in Answers \cup {Unoffered}
    /\ (Bug # "sdk_answers_no") => ((isSdk /\ policy = "none") => (a = SdkAnswer))
    /\ asked' = asked \ {c}
    /\ answer' = [answer EXCEPT ![c] = IF (a = Unoffered) /\ (Bug # "unoffered_runs") THEN "cancelled" ELSE a]
    /\ UNCHANGED <<hostVars, modelVars, everAsked, ran, errored, effects, power, ranAtOff, startSnap, hookVars, leaseVars, providerVars, authVars, ownHooks, wsVars>>

\* A call runs only when the host answered yes, or a policy decides, or today's
\* auto mode routes it to review, or it is a provider tool the host turned on
\* (the provider runs it). The planted defect run_unanswered runs a call
\* the host was asked about and has not answered. The planted defect
\* run_after_off lets a call run after power is off.
\* The planted defect answer_reused: a call libfx never asked about (no answer,
\* not asked now) runs on a yes that another call got, and its own answer
\* becomes that yes.
ReusedYes(c) ==
    /\ Bug = "answer_reused"
    /\ answer[c] = "none"
    /\ c \notin asked
    /\ \E d \in Ids : answer[d] = "yes"

\* A host tool's PostToolUse runs on its output right after it ran. A provider
\* tool runs at the provider and gets none. The planted defect post_tool_early
\* runs PostToolUse before the tool.
RanSteps(c) ==
    IF callName[c] \notin Names THEN <<Ev("Run", c)>>
    ELSE IF Bug = "post_tool_early" THEN <<Ev("PostToolUse", c), Ev("Run", c)>>
    ELSE <<Ev("Run", c), Ev("PostToolUse", c)>>

RunTool(c) ==
    /\ c \in pending
    /\ (power = "on" \/ Bug = "run_after_off")
    /\ c \notin unknownCall
    /\ Available(callName[c])
    /\ InStep(c)
    /\ NeedsAuthority(c) => HasAuthority(c)
    /\ (policy = "some" \/ answer[c] = "yes" \/ (Mode = "auto" /\ policy = "none")
        \/ callName[c] \in providerOn
        \/ (Bug = "run_unanswered" /\ answer[c] = "none")
        \/ (Bug = "unoffered_runs" /\ answer[c] = Unoffered)
        \/ ReusedYes(c))
    /\ answer' = IF ReusedYes(c) THEN [answer EXCEPT ![c] = "yes"] ELSE answer
    /\ pending' = pending \ {c}
    /\ ran' = ran \cup {c}
    /\ effects' = effects \cup {[kind |-> KindOf(callName[c]), by |-> CallBy(callName[c])]}
    /\ hookLog' = Log(RanSteps(c))
    /\ holds' = Released(c)
    /\ UNCHANGED <<hostVars, seenProviders, callName, nextId, unknownCall, asked, everAsked, errored, power, ranAtOff, startSnap, hooksOn, req, stepCalls, leaseVars, providerVars, authAsked, ownHooks, wsVars>>

\* A call to a name the host did not make available ends with a tool error.
\* The planted defect no_unknown_error never gives that error. The planted
\* defect own_effect makes libfx write a file when it reports the error.
ToolError(c) ==
    /\ c \in pending
    /\ c \notin asked
    /\ ((c \in unknownCall /\ Bug # "no_unknown_error") \/ (answer[c] \in {"no", "cancelled"}))
    /\ InStep(c)
    /\ pending' = pending \ {c}
    /\ errored' = errored \cup {c}
    /\ effects' = effects \cup (IF Bug = "own_effect" THEN {[kind |-> "file", by |-> "libfx"]} ELSE {})
    /\ hookLog' = Log(<<Ev("Error", c)>>)
    /\ holds' = Released(c)
    /\ UNCHANGED <<hostVars, seenProviders, callName, nextId, unknownCall, asked, everAsked, answer, ran, power, ranAtOff, startSnap, hooksOn, req, stepCalls, leaseVars, providerVars, authAsked, ownHooks, wsVars>>

\* PostToolBatch runs once every call of the step has its outcome, and the
\* next model request may start.
PostToolBatch ==
    /\ HooksRun
    /\ req = "step"
    /\ stepCalls \cap pending = {}
    /\ req' = "idle"
    /\ stepCalls' = {}
    /\ hookLog' = Log(<<Ev("PostToolBatch", 0)>>)
    /\ UNCHANGED <<hostVars, modelVars, resultVars, power, ranAtOff, startSnap, hooksOn, leaseVars, providerVars, authVars, ownHooks, wsVars>>

\* The lease part. NotLease is every variable the lease part leaves alone.
NotLease == <<hostVars, modelVars, resultVars, power, ranAtOff, startSnap, hookVars, providerVars, authVars, ownHooks, wsVars>>

\* The turn tracks the session before a write call runs; a second write keeps
\* the one entry.
WriteTrack ==
    /\ LeasesOn
    /\ turn = "running"
    /\ write = "idle"
    /\ writes < LeaseWrites
    /\ tracked' = TRUE
    /\ write' = "tracked"
    /\ writes' = writes + 1
    /\ UNCHANGED <<NotLease, lease, turn>>

\* The write call takes the agent's lease. It already holds it when an earlier
\* write left it; a person's lease refuses it (WriteFails).
WriteAcquire ==
    /\ LeasesOn
    /\ turn = "running"
    /\ write = "tracked"
    /\ lease # "human"
    /\ lease' = "agent"
    /\ write' = "held"
    /\ UNCHANGED <<NotLease, tracked, writes, turn>>

WriteUse ==
    /\ LeasesOn
    /\ turn = "running"
    /\ write = "held"
    /\ write' = "written"
    /\ UNCHANGED <<NotLease, lease, tracked, writes, turn>>

\* The write call releases its lease and succeeds, and the turn stops
\* tracking the session.
WriteRelease ==
    /\ LeasesOn
    /\ turn = "running"
    /\ write = "written"
    /\ lease' = "none"
    /\ write' = "idle"
    /\ tracked' = FALSE
    /\ UNCHANGED <<NotLease, writes, turn>>

\* The write call fails: a person holds the session, a step failed, or the
\* turn was cancelled and the step returned Cancelled. Its deferred release
\* gives the lease back only when the call took it and the turn still runs,
\* and even then it can fail (released = FALSE). The turn keeps tracking the
\* session. The planted defect drop_on_failure stops tracking it anyway.
WriteFails(released) ==
    /\ LeasesOn
    /\ write # "idle"
    /\ released => (turn = "running" /\ write \in {"held", "written"})
    /\ lease' = IF released /\ lease = "agent" THEN "none" ELSE lease
    /\ write' = "idle"
    /\ tracked' = IF Bug = "drop_on_failure" THEN FALSE ELSE tracked
    /\ UNCHANGED <<NotLease, writes, turn>>

\* A person takes the session over, and later gives it back.
PersonTakes ==
    /\ LeasesOn
    /\ lease = "none"
    /\ lease' = "human"
    /\ UNCHANGED <<NotLease, tracked, write, writes, turn>>

PersonGivesBack ==
    /\ LeasesOn
    /\ lease = "human"
    /\ lease' = "none"
    /\ UNCHANGED <<NotLease, tracked, write, writes, turn>>

TurnCancel ==
    /\ LeasesOn
    /\ turn = "running"
    /\ turn' = "cancelled"
    /\ UNCHANGED <<NotLease, lease, tracked, write, writes>>

\* The turn ends once its write call returned, cancelled or not, and asks
\* the host to release the session it still tracks. A person's lease, or
\* none, makes the release a no-op that counts as done.
TurnEnds ==
    /\ LeasesOn
    /\ turn \in {"running", "cancelled"}
    /\ write = "idle"
    /\ turn' = "ended"
    /\ lease' = IF tracked /\ lease = "agent" THEN "none" ELSE lease
    /\ tracked' = FALSE
    /\ UNCHANGED <<NotLease, write, writes>>

\* The provider part. NotProvider is every variable it leaves alone.
NotProvider == <<hostVars, modelVars, resultVars, power, ranAtOff, startSnap, hookVars, leaseVars, authVars, ownHooks, wsVars>>

\* The warmer pings through the provider it was armed with, the socket's,
\* once a request has gone out.
WarmerPing ==
    /\ CredsOn
    /\ power = "on"
    /\ nextId > 0
    /\ via' = via \cup {"host"}
    /\ UNCHANGED <<NotProvider, refused, reads>>

\* The provider refuses the credential of a turn's request or of a ping.
ProviderRefuses(who) ==
    /\ CredsOn
    /\ power = "on"
    /\ refused = "none"
    /\ (who = "ping") => nextId > 0
    /\ refused' = who
    /\ UNCHANGED <<NotProvider, via, reads>>

\* A refused turn asks the host for a new credential through the socket, and
\* the host reads its store. The planted defect own_credential makes the
\* engine read the store itself. A refused ping does the same through the
\* socket, except that today the warmer reads the store itself
\* (WarmerReadsStore).
Renew ==
    /\ CredsOn
    /\ refused # "none"
    /\ reads' = reads \cup {IF (refused = "turn" /\ Bug = "own_credential")
                                \/ (refused = "ping" /\ WarmerReadsStore)
                             THEN "engine" ELSE "host"}
    /\ refused' = "none"
    /\ UNCHANGED <<NotProvider, via>>

\* The workspace part. NotWorkspace is every variable it leaves alone.
NotWorkspace == <<hostVars, modelVars, resultVars, power, ranAtOff, startSnap, hookVars, leaseVars, providerVars, authVars, ownHooks>>

\* Once a request has gone out, the engine stamps an instruction file it
\* delivered: when it commits a context note and when it seeds a later turn
\* from saved notes. The stamp comes from the host through the context
\* registry. The planted defect engine_stats makes the engine stat a local
\* file itself, as InstructionFiles.sourceStamp did before L18c
\* (EngineStatsToday).
StampSource ==
    /\ WorkspaceOn
    /\ power = "on"
    /\ nextId > 0
    /\ wsReads' = wsReads \cup {IF Bug = "engine_stats" \/ EngineStatsToday THEN "engine" ELSE "host"}
    /\ UNCHANGED <<NotWorkspace, reviewHands, profileReads, traceSinks, snapshotReads, renders, factSources>>

\* Before a ready call runs, the engine needs the paths it acts on, resolved
\* on disk, and asks the host for them through the socket. The planted defect
\* engine_resolves makes the engine resolve them itself, as
\* permissions.zig did before L18c-2 (EngineResolvesToday).
ResolveTargets(c) ==
    /\ WorkspaceOn
    /\ power = "on"
    /\ c \in pending
    /\ Ready(c)
    /\ wsReads' = wsReads \cup {IF Bug = "engine_resolves" \/ EngineResolvesToday THEN "engine" ELSE "host"}
    /\ UNCHANGED <<NotWorkspace, reviewHands, profileReads, traceSinks, snapshotReads, renders, factSources>>

\* When the engine offers an always grant for a path outside the workspace,
\* the grant's root depends on whether the target is an existing folder, which
\* the host's resolved target tells it. The planted defect engine_grant_stat
\* makes the engine stat the target itself, as permissions.zig did before
\* L18c-2 (EngineGrantStatToday).
GrantRoot(c) ==
    /\ WorkspaceOn
    /\ power = "on"
    /\ c \in pending
    /\ Ready(c)
    /\ wsReads' = wsReads \cup {IF Bug = "engine_grant_stat" \/ EngineGrantStatToday THEN "engine" ELSE "host"}
    /\ UNCHANGED <<NotWorkspace, reviewHands, profileReads, traceSinks, snapshotReads, renders, factSources>>

\* Before a typed file change (write_file, edit_file) runs, the engine needs
\* the host's walk of its target on disk, and asks for it through the socket
\* (Socket.prepare_file_mutation). The planted defect engine_walks_change makes
\* the engine walk it itself, as tool_preparation.zig and orchestrator.zig did
\* before L18d through the host's tool_admission (EngineWalksChangeToday).
PrepareChange(c) ==
    /\ WorkspaceOn
    /\ power = "on"
    /\ c \in pending
    /\ Ready(c)
    /\ wsReads' = wsReads \cup {IF Bug = "engine_walks_change" \/ EngineWalksChangeToday THEN "engine" ELSE "host"}
    /\ UNCHANGED <<NotWorkspace, reviewHands, profileReads, traceSinks, snapshotReads, renders, factSources>>

\* The review part. An automatic review runs only in the host's answer to a
\* permission question (Socket.request_tool_permission), so the engine never
\* reviews. When the turn reuses a caution or a held review for a call, the
\* engine records it for /trace through the trace sink (lib.trace_sink), which
\* the host fills. The planted defect engine_reviews makes the engine make the
\* review or its record itself, as orchestrator.zig did before L18d by calling
\* the host's tool_admission.recordReusedReviewHold (EngineReviewsToday).
ReuseReviewHold(c) ==
    /\ ReviewOn
    /\ power = "on"
    /\ c \in pending
    /\ Ready(c)
    /\ reviewHands' = reviewHands \cup {IF Bug = "engine_reviews" \/ EngineReviewsToday THEN "engine" ELSE "host"}
    /\ UNCHANGED <<NotWorkspace, wsReads, profileReads, traceSinks, snapshotReads, renders, factSources>>

\* The profiles part. A subagent call runs under the child's agent profile.
\* The first time its authority is resolved, the engine needs the profile the
\* child names, loaded from the user's agents folder, enabled mods, the
\* repository and fx's own (LoadChildProfile); a child saved with what its
\* profile set needs only its prompt again, from its saved source alone
\* (RestoreChildProfile). Both come from the host's answer to the socket's
\* profile loader (Socket.load_profile). The planted defect
\* engine_reads_profile makes the engine read the profile files itself, as
\* authority.zig's ProfileCache did before L18e (EngineReadsProfileToday).
ProfileRead == IF Bug = "engine_reads_profile" \/ EngineReadsProfileToday THEN "engine" ELSE "host"

\* The MCP trace part. An MCP core machine (src/libfx/mcp/core/) writes each
\* step it takes to the trace writer its owner handed in, or to none when it got
\* none; the owner holds the sink (src/mcp/engine.zig Options.trace). The
\* planted defect core_owns_trace makes the core write a step to a sink of its
\* own. No history config can fail TraceThroughSocket today: the code already
\* writes only to the writer it gets. The rule guards later changes.
CoreTraceStep(c) ==
    /\ McpTraceOn
    /\ power = "on"
    /\ c \in pending
    /\ Ready(c)
    /\ traceSinks' = traceSinks \cup {IF Bug = "core_owns_trace" THEN "core" ELSE "host"}
    /\ UNCHANGED <<NotWorkspace, wsReads, reviewHands, profileReads, snapshotReads, renders, factSources>>

LoadChildProfile(c) ==
    /\ ProfilesOn
    /\ power = "on"
    /\ c \in pending
    /\ Ready(c)
    /\ profileReads' = profileReads \cup {ProfileRead}
    /\ UNCHANGED <<NotWorkspace, wsReads, reviewHands, traceSinks, snapshotReads, renders, factSources>>

RestoreChildProfile(c) ==
    /\ ProfilesOn
    /\ power = "on"
    /\ c \in pending
    /\ Ready(c)
    /\ profileReads' = profileReads \cup {ProfileRead}
    /\ UNCHANGED <<NotWorkspace, wsReads, reviewHands, traceSinks, snapshotReads, renders, factSources>>

\* The images part. A user image reaches a model request as a snapshot that
\* is checked against its saved digest before the request goes
\* (LoadVerifiedSnapshot), a saved session keeps its images as snapshots in
\* its folder (SaveSessionSnapshot), and a turn's end deletes the snapshots no
\* turn refers to (DeleteUnreferencedSnapshots). Each goes through the host's
\* snapshot functions on the socket (images.SnapshotHost), which every root
\* fills. The planted defect engine_reads_snapshot makes the engine read the
\* snapshot files itself, as it did through image_attachments.zig before
\* L18g-6 (EngineReadsSnapshotToday).
SnapshotHand == IF Bug = "engine_reads_snapshot" \/ EngineReadsSnapshotToday THEN "engine" ELSE "host"

LoadVerifiedSnapshot ==
    /\ ImagesOn
    /\ power = "on"
    /\ req = "idle"
    /\ snapshotReads' = snapshotReads \cup {SnapshotHand}
    /\ UNCHANGED <<NotWorkspace, wsReads, reviewHands, profileReads, traceSinks, renders, factSources>>

SaveSessionSnapshot ==
    /\ ImagesOn
    /\ power = "on"
    /\ snapshotReads' = snapshotReads \cup {SnapshotHand}
    /\ UNCHANGED <<NotWorkspace, wsReads, reviewHands, profileReads, traceSinks, renders, factSources>>

DeleteUnreferencedSnapshots ==
    /\ ImagesOn
    /\ req = "idle"
    /\ snapshotReads' = snapshotReads \cup {SnapshotHand}
    /\ UNCHANGED <<NotWorkspace, wsReads, reviewHands, profileReads, traceSinks, renders, factSources>>

\* The render part. A reply reaches the engine as source text, and the
\* engine sends every host that source (ReplyChunk). A screen shows the reply
\* rendered: the TUI and fx ask on a terminal render it from the source with
\* the front end's reader, and fx acp and the SDK hosts draw it themselves.
\* The engine's own text facts of the reply, whether it showed visible text
\* and whether that came after a tool started (which decide the step's tool
\* row group), are read from the source on every host. The planted defect
\* engine_renders makes the engine render the reply for the host and read its
\* facts from what it rendered, as it did for fx ask on a terminal before
\* L18g-8 (EngineRendersToday).
EngineRenders == Bug = "engine_renders" \/ EngineRendersToday

ReplyChunk ==
    /\ RenderOn
    /\ power = "on"
    /\ HooksRun => req = "open"
    /\ renders' = renders \cup {IF EngineRenders THEN "engine" ELSE "front_end"}
    /\ factSources' = factSources \cup {IF EngineRenders THEN "rendered" ELSE "source"}
    /\ UNCHANGED <<NotWorkspace, wsReads, reviewHands, profileReads, traceSinks, snapshotReads>>

PowerOff ==
    /\ power = "on"
    /\ power' = "off"
    /\ asked' = {}
    /\ ranAtOff' = ran
    /\ UNCHANGED <<hostVars, modelVars, answer, ran, errored, effects, everAsked, startSnap, hookVars, leaseVars, providerVars, authVars, ownHooks, wsVars>>

Next ==
    \/ \E t \in Names : HostRegister(t)
    \/ HostSetPolicy
    \/ \E p \in Providers : HostEnableProviderTool(p)
    \/ PreModelRequest
    \/ \E n \in Names \cup Providers : ModelCalls(n)
    \/ PostModelRequest
    \/ \E c \in Ids : PreToolUse(c)
    \/ \E c \in Ids : ResolveAuthority(c)
    \/ \E c \in Ids : EngineRunsHook(c)
    \/ \E c \in Ids : PermissionRequest(c)
    \/ \E c \in Ids : AskHost(c)
    \/ \E c \in Ids, a \in Answers \cup {Unoffered} : HostAnswers(c, a)
    \/ \E c \in Ids : RunTool(c)
    \/ \E c \in Ids : ToolError(c)
    \/ PostToolBatch
    \/ PowerOff
    \/ WriteTrack
    \/ WriteAcquire
    \/ WriteUse
    \/ WriteRelease
    \/ \E released \in BOOLEAN : WriteFails(released)
    \/ PersonTakes
    \/ PersonGivesBack
    \/ TurnCancel
    \/ TurnEnds
    \/ WarmerPing
    \/ \E who \in {"turn", "ping"} : ProviderRefuses(who)
    \/ Renew
    \/ StampSource
    \/ \E c \in Ids : ResolveTargets(c)
    \/ \E c \in Ids : GrantRoot(c)
    \/ \E c \in Ids : PrepareChange(c)
    \/ \E c \in Ids : ReuseReviewHold(c)
    \/ \E c \in Ids : LoadChildProfile(c)
    \/ \E c \in Ids : RestoreChildProfile(c)
    \/ \E c \in Ids : CoreTraceStep(c)
    \/ LoadVerifiedSnapshot
    \/ SaveSessionSnapshot
    \/ DeleteUnreferencedSnapshots
    \/ ReplyChunk

\* ToolError is weakly fair, so an unknown call is eventually answered. With
\* hooks, the hooks before a step's calls are weakly fair too, so that call's
\* step comes.
HooksToCalls == PostModelRequest \/ \E c \in Ids : PreToolUse(c)
Spec == Init /\ [][Next]_vars /\ WF_vars(\E c \in Ids : ToolError(c)) /\ WF_vars(HooksToCalls)

\* 1. The registry is empty and no provider tool is on at the start. startSnap
\* keeps the start values Init set, so the check reads a variable in every state.
EmptyAtStart == startSnap = <<{}, {}>>

\* 2. Every tool that runs was registered by the host, or is a provider tool
\* the host turned on.
OnlyHostTools == \A c \in ran : callName[c] \in (registry \cup turnedOn)

\* 3. With no host policy, every call that runs is a turned-on provider tool, or
\* a call the host was asked about and answered yes. The ask must come first:
\* everAsked records it, so one yes reused for a call libfx never asked about
\* fails here (the planted defect answer_reused).
AskWithoutPolicy ==
    (policy = "none") => (\A c \in ran : (callName[c] \in turnedOn) \/ (c \in everAsked /\ answer[c] = "yes"))

\* 4. When the host is the SDK and the app set no policy, every answer is yes.
SdkAnswersYes == (isSdk /\ policy = "none") => (\A c \in Ids : answer[c] \in {"none", "yes"})

\* 5. A call to a name the host did not make available never runs, and it
\* ends with a tool error. The error is a liveness claim, under the fairness in Spec.
UnregisteredIsToolError ==
    \A c \in Ids : [](c \in unknownCall => (c \notin ran /\ <>(c \in errored)))

\* 6. A provider tool is never offered to the model before the host turned it on.
ProviderToolsOffUntilOn == seenProviders \subseteq turnedOn

\* 7. Every effect was made by a host tool or a host power. libfx makes none.
NoOwnEffects == \A e \in effects : e.by \in {"hostTool", "hostPower"}

\* 8. After PowerOff, no call runs and no ask stays pending. This is an
\* invariant over a history variable, so TLC names the property when it fails.
PowerOffStops == (power = "off") => (ran = ranAtOff /\ asked = {})

\* 9. The host's hooks run in this order around a model request and a tool
\* call, as hookLog records them (see the top of this module):
\*   - PreModelRequest and PostModelRequest pair up around each model request,
\*     and the request's calls come back between them;
\*   - a step's tool hooks and calls run only after its PostModelRequest and
\*     before its PostToolBatch, and the next PreModelRequest waits for that
\*     PostToolBatch;
\*   - every PreToolUse of a step runs before any call of the step is asked
\*     about, run, or ended;
\*   - a call's PermissionRequest runs before it is asked about, run, or ended,
\*     and every ask has one before it;
\*   - a call's PostToolUse comes right after it ran;
\*   - PostToolBatch comes after every call of its step has its outcome.
\* The planted defect post_tool_early breaks it and no other rule.
StepWork == {"PreToolUse", "PermissionRequest", "Ask", "Run", "PostToolUse", "Error"}
ReqMarks == {"PreModelRequest", "PostModelRequest"}
StepMarks == {"PostModelRequest", "PostToolBatch"}
\* The index of the last entry before k whose kind is in S, or 0.
LastIdx(S, k) ==
    LET js == {j \in 1..(k - 1) : hookLog[j].ev \in S}
    IN IF js = {} THEN 0 ELSE CHOOSE j \in js : \A x \in js : x <= j
LastOf(S, k) == IF LastIdx(S, k) = 0 THEN "none" ELSE hookLog[LastIdx(S, k)].ev
\* The calls the model request of the step that starts after index p returned.
StepCallsAt(p) ==
    LET q == LastIdx({"PreModelRequest"}, p)
    IN {hookLog[j].id : j \in {j \in (q + 1)..(p - 1) : hookLog[j].ev = "Call"}}

HookOrder ==
    \A k \in 1..Len(hookLog) :
        LET e == hookLog[k].ev
            c == hookLog[k].id
            p == LastIdx(StepMarks, k)
        IN
        /\ e = "PreModelRequest" =>
               /\ LastOf(ReqMarks, k) # "PreModelRequest"
               /\ LastOf(StepMarks, k) # "PostModelRequest"
        /\ e \in {"PostModelRequest", "Call"} => LastOf(ReqMarks, k) = "PreModelRequest"
        /\ e \in StepWork \cup {"PostToolBatch"} => LastOf(StepMarks, k) = "PostModelRequest"
        /\ e = "PreToolUse" => \A j \in (p + 1)..(k - 1) : hookLog[j].ev = "PreToolUse"
        /\ e = "PermissionRequest" =>
               ~\E j \in 1..(k - 1) : hookLog[j] \in {Ev("Ask", c), Ev("Run", c), Ev("Error", c)}
        /\ e = "Ask" => \E j \in 1..(k - 1) : hookLog[j] = Ev("PermissionRequest", c)
        /\ e = "PostToolUse" => (k > 1 /\ hookLog[k - 1] = Ev("Run", c))
        /\ e = "PostToolBatch" =>
               \A d \in StepCallsAt(p) :
                   \E j \in (p + 1)..(k - 1) : hookLog[j] \in {Ev("Run", d), Ev("Error", d)}

\* 10. A turn gives back the agent's write lease on a terminal session when
\* it ends, cancelled or not: a write call that took the lease and did not
\* release it, because it failed or the turn was cancelled under it, is still
\* tracked, and the turn's end releases it through the terminals socket.
\* The planted defect drop_on_failure breaks it and no other rule.
LeaseGivenBack == (turn = "ended") => (lease # "agent")

\* 11. Every model request goes through the host's provider, and the engine
\* never reads a credential: only the host reads the credential store, when
\* the engine asks it through the socket. The planted defect own_credential
\* breaks it and no other rule.
HostProviderOnly == via \subseteq {"host"} /\ reads \subseteq {"host"}

\* 12. The engine asks the host for each tool call's authority and keeps no
\* copy past the call: every call to a host tool that ran was asked about,
\* and the engine holds authority only for calls that have no outcome yet.
\* The planted defect authority_kept breaks it and no other rule.
LiveAuthorityPerCall ==
    /\ holds \subseteq pending
    /\ AuthorityOn => \A c \in ran : (callName[c] \in Names) => (c \in authAsked)

\* 13. The engine reaches the user's hooks only through the hooks socket's
\* field, which the host fills: no hook runs that the host's field did not
\* run. HookOrder states the order in which the host runs them. The planted
\* defect engine_hooks breaks it and no other rule.
HooksThroughSocket == ownHooks = {}

\* 14. The engine reads the workspace only through the socket: the stamp of
\* each instruction file it delivered, the paths each call acts on, and
\* whether an external grant's target is a folder, and the walk of a typed
\* file change's target come from the host. The planted defects engine_stats,
\* engine_resolves, engine_grant_stat and engine_walks_change each break it
\* and no other rule.
WorkspaceThroughSocket == wsReads \subseteq {"host"}

\* 15. The engine reaches the automatic reviewer only through the socket: a
\* review runs in the host's answer to a permission question, and each review
\* record the engine makes goes through the trace sink the host fills. The
\* planted defect engine_reviews breaks it and no other rule.
ReviewThroughSocket == reviewHands \subseteq {"host"}

\* 16. The engine reads an agent profile only through the socket: a child's
\* profile, and a saved child's prompt, come from the host's profile loader.
\* The planted defect engine_reads_profile breaks it and no other rule.
ProfilesThroughSocket == profileReads \subseteq {"host"}

\* 17. The MCP core writes its trace only to the writer its owner handed in.
\* The planted defect core_owns_trace breaks it and no other rule.
TraceThroughSocket == traceSinks \subseteq {"host"}

\* 18. The engine loads, writes and deletes image snapshots only through the
\* socket: a verified snapshot before a request, a saved session's snapshot,
\* and the unreferenced snapshots at a turn's end come from the host's
\* snapshot functions. The planted defect engine_reads_snapshot breaks it and
\* no other rule.
ImagesThroughSocket == snapshotReads \subseteq {"host"}

\* 19. The front end renders a reply, and the engine reads its own text
\* facts of the reply from the source: the engine never renders a reply for
\* a screen, so every host gets the same facts. The planted defect
\* engine_renders breaks it and no other rule.
RenderedByFrontEnd == renders \subseteq {"front_end"} /\ factSources \subseteq {"source"}

====
