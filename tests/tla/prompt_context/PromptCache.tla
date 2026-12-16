---------------------------- MODULE PromptCache ----------------------------
(***************************************************************************)
(* How fx lays out a model request and how an explicit-caching provider    *)
(* (Anthropic through AI Gateway with providerOptions.gateway.caching =    *)
(* "auto") reuses it across steps, turns, sessions, worktrees and repos.   *)
(*                                                                         *)
(* fx side: src/core/agent/runtime/orchestrator.zig appendStablePromptContext *)
(* builds the stable instructions, the per-step overlay follows them, and  *)
(* src/core/agent/runtime/prompt_context.zig buildProviderPrompt puts the  *)
(* history after both. src/gateway/vercel_protocol.zig sends the request.  *)
(*                                                                         *)
(* Provider side, as AI Gateway documents automatic caching and as live    *)
(* measurements through it confirmed:                                      *)
(*   - the cached prefix is tools, then system, then messages;             *)
(*   - an entry is written only at a breakpoint, covering the prefix up to *)
(*     and including that block;                                           *)
(*   - a request reads the longest written entry that is a prefix of it    *)
(*     and ends at or before one of its breakpoints;                       *)
(*   - with caching "auto" the Gateway marks the last message and the      *)
(*     message before the last user message (the last system message on a  *)
(*     first request);                                                     *)
(*   - at most Limit blocks may carry a marker (Anthropic: 4).             *)
(*                                                                         *)
(* Design = "proposed" is fx: one marker after the repo-independent        *)
(* instructions (MarkProfile) and one at the end of the stable             *)
(* instructions, before the per-step overlay (MarkStable). Design =        *)
(* "current" is fx before those markers. Mutation plants known-bad         *)
(* designs:                                                                *)
(*   "mark_every_system"   a marker on every system block, turn context    *)
(*                         and runtime notes too: fx marked every          *)
(*                         system message before a0b393743;                *)
(*   "fence_after_context" the stable marker placed after the turn context;*)
(*   "no_auto"             the manual markers without caching "auto".      *)
(*                                                                         *)
(* Family = "openai" models OpenAI GPT-5.6 and later instead, as OpenAI's  *)
(* prompt caching guide documents and live measurements through AI Gateway *)
(* confirmed:                                                              *)
(*   - implicit mode writes at the latest eligible message (a user message *)
(*     or the last tool result of a step), and the request's explicit      *)
(*     breakpoints write too;                                              *)
(*   - the end of the leading developer block is reused with no marker, so *)
(*     the model writes an entry there too; of the two rules that fit the  *)
(*     measurements, this one never grants a read the other would deny;    *)
(*   - a read needs an entry ending exactly at a lookup candidate: an      *)
(*     explicit or the implicit breakpoint, an earlier eligible message    *)
(*     ending, or the end of the leading developer block;                  *)
(*   - Mutation "no_auto" there is explicit-only mode: no implicit or      *)
(*     developer-block write, and only explicit breakpoints are looked up; *)
(*   - at most Limit breakpoints per request, the implicit one included    *)
(*     (OpenAI: 4).                                                        *)
(*                                                                         *)
(* Design = "current" with Family = "openai" also models the families fx   *)
(* sends no markers to, whose provider caches prefixes by itself: Grok,    *)
(* GLM, Kimi, Gemini, DeepSeek and MiniMax.                               *)
(*                                                                         *)
(* PathScoped = FALSE is fx: the toolbox menu and the project rules name   *)
(* workspace paths relative to the workspace root, so worktrees of one     *)
(* repository send the same bytes there. TRUE models absolute paths, fx    *)
(* before that change; mutant-absolute-paths.cfg keeps it failing.         *)
(*                                                                         *)
(* Events lists the mid-session events a behavior may contain: "switch"    *)
(* (the agent switches branches during a tool step), "deliver" (a tool     *)
(* step reaches a folder with its own AGENTS.md, so fx delivers its scoped *)
(* rules) and "skill" (a user turn names a skill). Notes = FALSE is fx     *)
(* before P6: delivered rules are appended to the stable instructions for  *)
(* that turn and move into them on the next turn, a named skill sits in    *)
(* the overlay for its turn only, and a branch switch rewrites the turn    *)
(* context. With Notes = TRUE the instructions stay as the session         *)
(* started, and Carrier says where a change goes:                          *)
(*   "message"  on the message that caused it: the tool result of the step *)
(*              that reached the rules or switched the branch, or the user *)
(*              message that named the skill. The fixed instructions say   *)
(*              what such a block is. This is fx for delivered rules       *)
(*              (src/core/agent/stream_provider.zig carryContextNotes).    *)
(*   "note"     a system message of its own after the latest message, the  *)
(*              design fx had before. Two measured provider facts make it  *)
(*              fail: through AI Gateway, Claude reads no further than the *)
(*              instructions when a note sits right before a user message, *)
(*              and on OpenAI a note is not an eligible message, so it is  *)
(*              cached only after the next one.                            *)
(* A named skill's text stays on its turn's message in later turns, as     *)
(* the turn sent it (D95). Mutation "skill_swapped" is fx before that: the *)
(* next turn swaps the text for a short note.                              *)
(* Event "remind" is a tool step in a later turn that reaches a folder      *)
(* whose rules an earlier turn delivered: fx appends a one-line reminder   *)
(* to that step's tool result (src/builtins/context.zig                    *)
(* renderRuleReminders), at most once per folder per turn.                 *)
(* Mutation "note_not_saved" drops each change at the next user turn, as   *)
(* if it were not saved with the session. Mutation "contract_late" adds    *)
(* the fixed contract to the instructions only once rules arrive.          *)
(* Mutation "remind_old_result" adds the reminder to the tool result that  *)
(* carried the rules instead of the step's own result.                     *)
(* Event "resume" is the first user turn after fx restarted, when the      *)
(* restored history names shell handles the new process does not own: fx  *)
(* tells the model once, on that turn's user message                       *)
(* (src/core/agent/runtime/orchestrator.zig, session.zig                   *)
(* stale_shell_handles_note). Mutation "stale_in_instructions" is fx       *)
(* before that: the notice joins the runtime block of the instructions     *)
(* and stays there.                                                        *)
(* Event "attach" is a user turn that attaches a file from a folder with   *)
(* its own AGENTS.md, as an ACP client such as Zed does: fx carries the    *)
(* folder's rules on that turn's own message, once                         *)
(* (src/core/agent/runtime/orchestrator.zig queueAttachedFolderRules),     *)
(* and needs Notes. Mutation "attach_in_instructions" is fx before that:   *)
(* the rules join the instructions for that turn and are gone from the     *)
(* next one, which MidSessionKeepsHistory catches.                         *)
(* Event "edit" is a user turn after the person edited a rule file the     *)
(* instructions hold, between turns. With Notes the instructions keep the  *)
(* rules the conversation took, and the change rides on that turn's user   *)
(* message (src/core/agent/runtime/orchestrator.zig queueRuleUpdates).     *)
(* Mutation "edit_in_instructions" is fx before that: the turn gathers the *)
(* rules again into the instructions, for that turn and every later one.  *)
(* Event "closed_edit" is the first user turn after fx restarted, when the *)
(* person edited such a rule file while fx was closed. With Notes the      *)
(* session saved the rules it sent and the copies the model holds, so the  *)
(* new process sends the same instructions and the change rides on the     *)
(* turn's user message, as for "edit" (src/core/agent/runtime/agent.zig    *)
(* restoreSentRules). Mutation "regather_on_resume" is fx before that: the *)
(* new process gathers the rules again into the instructions. Mutation     *)
(* "closed_edit_not_noted" keeps the instructions but not the copies, so   *)
(* the edit never reaches the model, which EditReachesModel catches.       *)
(* Event "closed_deny" is the first user turn after fx restarted, when an  *)
(* InstructionsLoaded hook installed while fx was closed denies a rule     *)
(* file the saved instructions hold. The new process gathers the rules     *)
(* again without it, so that one request misses the cache past the        *)
(* repo-independent part (src/core/agent/runtime/agent.zig                 *)
(* restoreSentRules, sent_rules.zig allLoadNow). Mutation                  *)
(* "denied_restored" is fx before that: the new process sends the saved    *)
(* rules, file included, which DeniedNeverSent catches.                    *)
(* Event "outside" is a user turn after the runtime context changed        *)
(* outside the session's own tool steps: the date rolled over, the branch  *)
(* was switched outside fx, or the permission mode or workspace            *)
(* directories changed. With Notes the turn context and runtime block stay *)
(* as the session started, saved with the session, and a change the model  *)
(* has not seen rides on the message where fx noticed it: that turn's user *)
(* message, or the tool result of a step that switched the branch          *)
(* (src/core/agent/runtime/orchestrator.zig runtime context update).       *)
(* Mutation "overlay_rebuilt" is fx before that: the turn context and      *)
(* runtime block follow the current values on every request. Mutation      *)
(* "overlay_not_saved" freezes them but recaptures them when fx restarts.  *)
(* Event "effort" is a user turn that asks for another reasoning effort,   *)
(* for a model that takes the change as a message (GPT-6 and later, D106). *)
(* The request's own effort is part of the provider's cache key, so it is  *)
(* modeled as part of the first block. With Notes the request keeps the    *)
(* session's first effort and an update block, "eff", comes right before   *)
(* that turn's message (src/gateway/vercel_protocol.zig). Mutation         *)
(* "effort_follows_current" is fx before that: the request's own effort    *)
(* follows the turn's. fx's own summary restarts that first effort at the  *)
(* running turn's (D106, src/core/agent/runtime/effort_anchor.zig          *)
(* sessionAnchor): the request right after it may miss the stable prefix,  *)
(* the one miss D106 accepts. Mutation "anchor_restarts_at_effort" also    *)
(* restarts it at an "effort" turn, which no exception covers.             *)
(*                                                                         *)
(* Event "summary" is fx's own summary written inside a turn: it replaces  *)
(* the history, and fx sends it as a user message. A turn that sent an     *)
(* earlier turn's copy of the turn context and runtime block captures the  *)
(* current values there and saves them with the summary, so the rest of    *)
(* the turn and every later turn send the same bytes; a turn that captured *)
(* its own copy keeps it (src/core/agent/runtime/runtime_context.zig       *)
(* restartAfterSummary, src/core/compactor/checkpoint.zig runtime_context). *)
(* Mutation "summary_stale" is fx before that: the turn keeps the earlier  *)
(* copy and saves none, so the next turn captures the current values ahead *)
(* of what the turn sent after its summary.                                *)
(*                                                                         *)
(* When a rule file the instructions hold was edited earlier in the        *)
(* session ("edit") and fx's own summary then replaces the history         *)
(* ("summary"), the summary refreshes the project block in the stable      *)
(* prefix to the edited rules so the rest of the turn and the next turn    *)
(* send the current rules and reuse the new prefix; that one summary       *)
(* request still reads the repo-independent profile prefix (PosProfile).   *)
(* Mutation "summary_stale_edit" is fx before that: the summary keeps the  *)
(* stale project rules in the stable prefix and only the next turn         *)
(* refreshes them.                                                         *)
(*                                                                         *)
(* With Notes, fx's own summary also removes any scoped rules carried in   *)
(* the replaced history, so delivery and reminder eligibility reset at the *)
(* summary: revisiting the folder delivers its rules again instead of      *)
(* staying silent or sending a reminder for removed rules. Mutation        *)
(* "summary_keeps_scoped_state" is fx before that: delivery and reminder   *)
(* state stay set after the summary removed the rules from the history.    *)
(* Provider compaction blocks are out of scope of "summary" and remain     *)
(* governed by tests/tla/compaction/ProviderCompaction.tla.                *)
(*                                                                         *)
(* Abstraction: a block is a [k, v] record; equal v means equal bytes.     *)
(* Tokens, cache lifetime, eviction and the provider's 20-block lookback   *)
(* window are not modeled: every modeled request is shorter than the       *)
(* window and every request happens inside the cache lifetime.             *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets, TLC

CONSTANTS
  Design,       \* "current" | "proposed"
  Mutation,     \* "none" | "mark_every_system" | "fence_after_context" | "no_auto"
  Worktrees,    \* worktree ids
  RepoOf,       \* [Worktrees -> repository ids]
  MaxSessions,  \* sessions started in one behavior
  MaxSteps,     \* model requests after the first in one session
  Limit,        \* blocks per request that may carry a cache marker
  PathScoped,   \* toolbox menu and project rules embed the worktree path
  Family,       \* "anthropic" | "openai": the provider's cache rules
  Events,       \* mid-session events: a subset of {"switch", "deliver", "skill", "remind", "resume", "outside", "attach", "edit", "closed_edit", "closed_deny", "effort", "summary"}
  Notes,        \* mid-session changes join the conversation, not the instructions
  Carrier       \* "message" | "note": where such a change goes

ASSUME Design \in {"current", "proposed"}
ASSUME Family \in {"anthropic", "openai"}
ASSUME Mutation \in {"none", "mark_every_system", "fence_after_context", "no_auto",
                     "note_not_saved", "contract_late", "remind_old_result",
                     "stale_in_instructions", "overlay_rebuilt", "overlay_not_saved",
                     "skill_swapped", "attach_in_instructions", "effort_follows_current",
                     "summary_stale", "anchor_restarts_at_effort", "edit_in_instructions",
                     "regather_on_resume", "closed_edit_not_noted",
                     "summary_stale_edit", "summary_keeps_scoped_state", "denied_restored"}
ASSUME Carrier \in {"message", "note"}
ASSUME MaxSessions \in Nat /\ MaxSteps \in Nat /\ Limit \in Nat
ASSUME PathScoped \in BOOLEAN
ASSUME Events \subseteq {"switch", "deliver", "skill", "remind", "resume", "outside", "attach", "edit", "closed_edit", "closed_deny", "effort", "summary"} /\ Notes \in BOOLEAN
ASSUME "attach" \in Events => Notes

Block(k, v) == [k |-> k, v |-> v]

(* Provider prefix order for one request. Every value is a string so TLC   *)
(* compares like with like.                                                *)
(*   tools    tool schemas: the same for one profile and fx version        *)
(*   base     system prompt and custom tool guidance                       *)
(*   menu     toolbox menu: the skills, MCP servers and tools behind       *)
(*            toolbox, by name, kept as the session first sent it          *)
(*   project  AGENTS.md project context, tagged with the file's path       *)
(*   ctx      <fx-turn-context>: worktree path, date, branch               *)
(*   rt       permission, verification and response-language notes         *)
(*   scoped   rules from a subfolder AGENTS.md, delivered at tool time     *)
(*   skill    a named skill's text for its turn                            *)
(*   note     a mid-session change after the conversation (Carrier note)   *)
(*   eff      an effort update right before its turn's message             *)
(* A message that carries a change has kind "userc" or "asstc" (Carrier    *)
(* message); the change is part of its bytes.                              *)
Scoped(w) == IF PathScoped THEN w ELSE RepoOf[w]

Stable(w) ==
  << Block("tools", "p"), Block("base", "p"), Block("menu", Scoped(w)),
     Block("project", Scoped(w)) >>

Overlay(w, br) == << Block("ctx", w \o "@" \o br), Block("rt", "p") >>

Instructions(w, br) == Stable(w) \o Overlay(w, br)

PosProfile == 2   \* last repo-independent block: base
PosStable  == 4   \* last stable block of a session's first request: project

(* Where a block kind sits in req. Every request has one of each           *)
(* instruction kind, so positions follow today's mid-session insertions.   *)
PosOf(req, kind) == CHOOSE i \in 1..Len(req) : req[i].k = kind
NInstr(req) == PosOf(req, "rt")

Max(S) == CHOOSE x \in S : \A y \in S : y <= x

UserKinds == {"user", "userc"}
MessageKinds == UserKinds \cup {"asst", "asstc"}

LastUser(req) == Max({i \in 1..Len(req) : req[i].k \in UserKinds})

Manual(req) ==
  CASE Mutation = "mark_every_system" -> 2..NInstr(req)
    [] Design = "current" -> {}
    [] Mutation = "fence_after_context" -> {PosProfile, PosOf(req, "ctx")}
    [] OTHER -> {PosProfile, PosOf(req, "project")}

(* OpenAI eligible message endings after the instructions.                 *)
Eligible(req) == {j \in (NInstr(req) + 1)..Len(req) : req[j].k \in MessageKinds}

(* The provider's own breakpoints: Gateway caching "auto" for Anthropic,   *)
(* the implicit breakpoint for OpenAI, at the latest eligible message.     *)
Auto(req) ==
  CASE Mutation = "no_auto" -> {}
    [] Family = "anthropic" -> {Len(req), LastUser(req) - 1}
    [] OTHER -> {Max(Eligible(req) \cup {NInstr(req)})}

(* Breakpoints of req when its manual markers are man.                     *)
BpsWith(req, man) == man \cup Auto(req)

Breakpoints(req) == BpsWith(req, Manual(req))

(* Positions where req leaves a cache entry.                               *)
WritesWith(req, man) ==
  IF Family = "openai" /\ Mutation # "no_auto"
  THEN BpsWith(req, man) \cup {NInstr(req)}
  ELSE BpsWith(req, man)

(* Anthropic: the longest written entry that is a prefix of req and ends at *)
(* or before one of its breakpoints.                                        *)
Hit(req, bps, c) ==
  IF bps = {} THEN 0 ELSE
    LET found == {n \in 1..Max(bps) : SubSeq(req, 1, n) \in c}
    IN IF found = {} THEN 0 ELSE Max(found)

(* OpenAI: the longest written entry that ends exactly at a lookup          *)
(* candidate of req.                                                        *)
Candidates(req, man) ==
  IF Mutation = "no_auto" THEN man
  ELSE BpsWith(req, man) \cup Eligible(req) \cup {NInstr(req)}

Lookup(req, man, c) ==
  LET found == {n \in Candidates(req, man) : SubSeq(req, 1, n) \in c}
  IN IF found = {} THEN 0 ELSE Max(found)

(* Measured through AI Gateway: when a note sits right before a user       *)
(* message, Claude reads no further than the instructions.                  *)
NoteBeforeUser(req) ==
  \E i \in 1..(Len(req) - 1) : req[i].k = "note" /\ req[i + 1].k \in UserKinds

(* How much of req the provider reads from cache c.                        *)
ReadWith(req, man, c) ==
  IF Family = "anthropic"
  THEN LET h == Hit(req, BpsWith(req, man), c)
       IN IF NoteBeforeUser(req) /\ h > NInstr(req) THEN NInstr(req) ELSE h
  ELSE Lookup(req, man, c)

VARIABLES cache, sessions, active, log, branchOf
vars == <<cache, sessions, active, log, branchOf>>

NoSession == [on |-> FALSE, w |-> "none", s |-> 0, n |-> 0, br |-> "b1", br0 |-> "b1",
              hist |-> <<>>, last |-> <<>>, switched |-> FALSE, delivered |-> FALSE,
              skilled |-> FALSE, scopedTurn |-> FALSE, scopedStable |-> FALSE,
              skill |-> FALSE, skillText |-> 0,
              carrierAt |-> 0, remindable |-> FALSE, reminded |-> FALSE,
              resumed |-> FALSE, stale |-> FALSE, out |-> FALSE, out0 |-> FALSE,
              attached |-> FALSE, attach |-> FALSE, effort |-> "e1", effortChanged |-> FALSE, anchor |-> "e1",
              own |-> FALSE, pending |-> FALSE, summarized |-> FALSE,
              edited |-> FALSE, closedEdited |-> FALSE, editInLead |-> FALSE,
              editSummarized |-> FALSE, pendingEdit |-> FALSE,
              denied |-> FALSE, deniedInLead |-> FALSE]

(* Whether the request's turn context and runtime block show the outside  *)
(* change, and which branch they show.                                    *)
OutInLead(a) == IF ~Notes \/ Mutation = "overlay_rebuilt" THEN a.out ELSE a.out0
LeadBranch(a) == IF ~Notes \/ Mutation = "overlay_rebuilt" THEN a.br ELSE a.br0

(* The runtime block: the stale-shell notice where fx had it, and the      *)
(* outside change when the block shows it.                                *)
WithRt(a, lead) ==
  IF a.stale \/ OutInLead(a)
  THEN [lead EXCEPT ![PosOf(lead, "rt")] =
          Block("rt", "p" \o (IF a.stale THEN "+stale" ELSE "")
                          \o (IF OutInLead(a) THEN "+out" ELSE ""))]
  ELSE lead

LeadBlocks(a) ==
  IF Notes THEN
    IF Mutation = "contract_late" /\ a.delivered
    THEN [Instructions(a.w, LeadBranch(a)) EXCEPT ![2] = Block("base", "p+contract")]
    ELSE IF a.attach
    THEN Stable(a.w) \o << Block("scoped", Scoped(a.w)) >> \o Overlay(a.w, LeadBranch(a))
    ELSE Instructions(a.w, LeadBranch(a))
  ELSE Stable(a.w)
         \o (IF a.scopedStable THEN << Block("scoped", Scoped(a.w)) >> ELSE << >>)
         \o (IF a.scopedTurn THEN << Block("scoped", Scoped(a.w)) >> ELSE << >>)
         \o (IF a.skill THEN << Block("skill", "k") >> ELSE << >>)
         \o Overlay(a.w, LeadBranch(a))

(* The project rules as the request's instructions hold them: edited, or  *)
(* without the denied file, once a turn gathered them again.               *)
WithEdit(a, lead) ==
  IF a.editInLead \/ a.deniedInLead
  THEN [lead EXCEPT ![PosOf(lead, "project")] =
          Block("project", Scoped(a.w) \o (IF a.editInLead THEN "+edit" ELSE "")
                                       \o (IF a.deniedInLead THEN "-denied" ELSE ""))]
  ELSE lead

(* The effort the request itself names. With Notes it is the anchor: the   *)
(* session's first, "e1", until fx's own summary restarts it; before that  *)
(* it follows the turn.                                                    *)
RequestEffort(a) == IF Notes /\ Mutation # "effort_follows_current" THEN a.anchor ELSE a.effort

(* The first block with the request's own effort, which is part of the     *)
(* provider's cache key.                                                    *)
WithEffort(a, lead) ==
  IF RequestEffort(a) = "e1" THEN lead
  ELSE [lead EXCEPT ![1] = Block("tools", "p@" \o RequestEffort(a))]

(* The instructions of session a's next request. With Notes they stay as   *)
(* the session started; otherwise they carry today's mid-session           *)
(* insertions.                                                             *)
Lead(a) == WithEffort(a, WithEdit(a, WithRt(a, LeadBlocks(a))))

(* The end of prev without the notes after its last message: what the next *)
(* request must read. A trailing note is cheap, and OpenAI caches it only  *)
(* after the next eligible message.                                        *)
LastKept(prev) ==
  Max({i \in 1..Len(prev) : prev[i].k \notin {"note", "skilltext"}} \cup {0})

Init ==
  /\ cache = {}
  /\ sessions = 0
  /\ active = NoSession
  /\ log = <<>>
  /\ branchOf = [w \in Worktrees |-> "b1"]

(* Send one request and record what the provider read. edit says that the  *)
(* request is the turn after a rule file edit, and told that it shows it.  *)
(* regathered says that the request gathered the rules again on a resume,  *)
(* denied that a hook denies a rule file, and dropped that the request's   *)
(* instructions leave that file out.                                       *)
Send(w, s, req, first, prev, changed, keep, restarted, edit, told, regathered, denied, dropped) ==
  LET bps == Breakpoints(req)
  IN /\ cache' = cache \cup {SubSeq(req, 1, n) : n \in WritesWith(req, Manual(req))}
     /\ log' = Append(log, [w |-> w, s |-> s, first |-> first, req |-> req, bps |-> bps,
                            read |-> ReadWith(req, Manual(req), cache), prev |-> prev, changed |-> changed,
                            keep |-> keep, restarted |-> restarted, edit |-> edit, told |-> told,
                            regathered |-> regathered, denied |-> denied, dropped |-> dropped,
                            repoSeen |-> \E i \in 1..Len(log) : RepoOf[log[i].w] = RepoOf[w],
                            worktreeSeen |-> \E i \in 1..Len(log) : log[i].w = w,
                            anySeen |-> Len(log) > 0])

(* A session starts on the branch its worktree was left on. Its first turn  *)
(* captures the turn context and runtime block: own.                       *)
Start(w) ==
  LET s == sessions + 1
      br == branchOf[w]
      hist == << Block("user", ToString(s) \o ".0") >>
      a == [NoSession EXCEPT !.on = TRUE, !.w = w, !.s = s, !.br = br, !.br0 = br,
                             !.hist = hist, !.own = TRUE]
      req == Lead(a) \o hist
  IN /\ ~active.on
     /\ sessions < MaxSessions
     /\ sessions' = s
     /\ active' = [a EXCEPT !.last = req]
     /\ Send(w, s, req, TRUE, <<>>, FALSE, 0, FALSE, FALSE, FALSE, FALSE, FALSE, FALSE)
     /\ UNCHANGED branchOf

(* A message without the change it carried.                               *)
Uncarried(b) ==
  CASE b.k = "asstc" -> Block("asst", b.v)
    [] b.k = "userc" -> Block("user", b.v)
    [] OTHER -> b

(* The next request of the session. "step" is a tool step and "turn" a new *)
(* user turn; "switch", "deliver", "skill", "remind", "resume", "outside", *)
(* "attach", "edit", "closed_edit", "closed_deny", "effort" and "summary"  *)
(* are the events                                                          *)
(* in Events, described above. Each event happens at most once per        *)
(* session, and "remind" only after a user turn that                       *)
(* followed the delivery. Before P6 (Notes = FALSE) the rules sit in the   *)
(* instructions and "remind" is a plain step; there, as with mutation      *)
(* "stale_in_instructions", "resume" puts the notice in the instructions,  *)
(* and as with mutation "overlay_rebuilt", "switch" and "outside" change   *)
(* the turn context or runtime block ahead of the history.                 *)
Continue(kind) ==
  LET a == active
      n == a.n + 1
      isTurn == kind \in {"turn", "skill", "resume", "outside", "attach", "edit", "closed_edit", "closed_deny", "effort"}
      summarizing == kind = "summary"
      summaryAfterEdit == summarizing /\ (a.edited \/ a.closedEdited)
      editRefresh == summaryAfterEdit /\ Notes /\ Mutation # "summary_stale_edit"
      editInLead == \/ kind = "edit" /\ (~Notes \/ Mutation = "edit_in_instructions")
                    \/ kind = "closed_edit" /\ (~Notes \/ Mutation = "regather_on_resume")
                    \/ editRefresh \/ (isTurn /\ a.pendingEdit)
      clearScoped == summarizing /\ Notes /\ Mutation # "summary_keeps_scoped_state"
      \* The new process kept the instructions but lost the copies the model
      \* holds, so it sees no change.
      unnoted == kind = "closed_edit" /\ Notes /\ Mutation = "closed_edit_not_noted"
      staleInLead == kind = "resume" /\ (~Notes \/ Mutation = "stale_in_instructions")
      \* The new process gathers the rules again, without the denied file.
      deniedInLead == kind = "closed_deny" /\ Mutation # "denied_restored"
      \* The change shows up ahead of the history instead of on a message.
      inLead == staleInLead \/ (kind \in {"switch", "outside"} /\ (~Notes \/ Mutation = "overlay_rebuilt"))
                \/ (kind = "attach" /\ Mutation = "attach_in_instructions") \/ editInLead \/ deniedInLead
      event == \/ kind \in {"switch", "deliver", "skill", "resume", "outside", "attach", "edit", "closed_deny", "effort", "summary"}
               \/ (kind = "remind" /\ Notes)
               \/ (kind = "closed_edit" /\ ~unnoted)
      \* The turn's message follows an update; the request keeps its effort.
      effortUpdate == kind = "effort" /\ Notes /\ Mutation # "effort_follows_current"
      \* The effort the turn asks for.
      turnEffort == IF kind = "effort" THEN "e2" ELSE a.effort
      carried == Notes /\ Carrier = "message"
      \* fx's summary in a turn that sent an earlier turn's copy captures the
      \* current values; with "summary_stale" the next turn does instead.
      restart == summarizing /\ ~a.own /\ Mutation # "summary_stale"
      recapture == (kind = "resume" /\ Mutation = "overlay_not_saved") \/ restart \/ (isTurn /\ a.pending)
      misplaced == kind = "remind" /\ carried /\ Mutation = "remind_old_result"
      br == IF kind = "switch" THEN "b2" ELSE a.br
      swapped == IF isTurn /\ Notes /\ a.skillText > 0 /\ Mutation = "skill_swapped"
                 THEN [a.hist EXCEPT ![a.skillText] =
                         IF carried THEN Block("userc", @.v \o "short")
                         ELSE Block("skillnote", "k")]
                 ELSE a.hist
      kept == IF isTurn /\ Notes /\ Mutation = "note_not_saved"
              THEN IF carried THEN [i \in 1..Len(swapped) |-> Uncarried(swapped[i])]
                   ELSE SelectSeq(swapped, LAMBDA b : b.k # "note")
              ELSE swapped
      reminded == IF misplaced
                  THEN [kept EXCEPT ![a.carrierAt] = Block(@.k, @.v \o "+remind")]
                  ELSE kept
      msgKind == CASE kind = "effort" -> "user"
                   [] isTurn /\ carried /\ event /\ ~inLead -> "userc"
                   [] isTurn -> "user"
                   [] carried /\ event /\ ~misplaced /\ ~inLead -> "asstc"
                   [] OTHER -> "asst"
      updated == IF effortUpdate THEN Append(reminded, Block("eff", "e2")) ELSE reminded
      withMsg == Append(updated, Block(msgKind, ToString(a.s) \o "." \o ToString(n)))
      hist == CASE summarizing -> << Block("user", "sum" \o ToString(a.s) \o "." \o ToString(n)) >>
                [] ~Notes \/ carried -> withMsg
                [] kind = "switch" /\ ~inLead -> Append(withMsg, Block("note", "branch"))
                [] kind = "deliver" -> Append(withMsg, Block("note", "scoped"))
                [] kind = "skill" -> Append(withMsg, Block("skilltext", "k"))
                [] kind = "remind" -> Append(withMsg, Block("note", "remind"))
                [] kind = "resume" /\ ~staleInLead -> Append(withMsg, Block("note", "stale"))
                [] kind = "outside" /\ ~inLead -> Append(withMsg, Block("note", "outside"))
                [] kind \in {"edit", "closed_edit"} /\ event /\ ~inLead -> Append(withMsg, Block("note", "edit"))
                [] OTHER -> withMsg
      next == [a EXCEPT !.n = n, !.br = br, !.hist = hist,
                        !.switched = a.switched \/ kind = "switch",
                        !.delivered = IF clearScoped THEN FALSE ELSE a.delivered \/ kind = "deliver",
                        !.skilled = a.skilled \/ kind = "skill",
                        !.scopedStable = a.scopedStable \/ (isTurn /\ a.scopedTurn),
                        !.scopedTurn = (IF isTurn THEN FALSE
                                        ELSE a.scopedTurn \/ (~Notes /\ kind = "deliver")),
                        !.skill = (IF isTurn THEN ~Notes /\ kind = "skill" ELSE a.skill),
                        !.skillText = (IF Notes /\ kind = "skill" THEN Len(hist)
                                       ELSE IF isTurn \/ summarizing THEN 0 ELSE a.skillText),
                        !.carrierAt = (IF kind = "deliver" /\ carried THEN Len(withMsg)
                                       ELSE IF summarizing THEN 0 ELSE a.carrierAt),
                        !.remindable = IF clearScoped THEN FALSE ELSE a.remindable \/ (isTurn /\ a.delivered),
                        !.reminded = IF clearScoped THEN FALSE ELSE a.reminded \/ kind = "remind",
                        !.resumed = a.resumed \/ kind = "resume",
                        !.stale = a.stale \/ staleInLead,
                        !.out = a.out \/ kind = "outside",
                        !.effort = turnEffort,
                        !.effortChanged = a.effortChanged \/ kind = "effort",
                        !.anchor = IF summarizing \/ (kind = "effort" /\ Mutation = "anchor_restarts_at_effort")
                                   THEN turnEffort ELSE a.anchor,
                        !.attached = a.attached \/ kind = "attach",
                        !.attach = (IF isTurn THEN kind = "attach" /\ Mutation = "attach_in_instructions"
                                    ELSE a.attach),
                        !.br0 = IF recapture THEN a.br ELSE a.br0,
                        !.out0 = IF recapture THEN a.out ELSE a.out0,
                        !.own = IF isTurn THEN a.pending ELSE a.own \/ restart,
                        !.pending = IF isTurn THEN FALSE
                                    ELSE a.pending \/ (summarizing /\ ~a.own /\ Mutation = "summary_stale"),
                        !.summarized = a.summarized \/ summarizing,
                        !.edited = a.edited \/ kind = "edit",
                        !.closedEdited = a.closedEdited \/ kind = "closed_edit",
                        !.editInLead = a.editInLead \/ editInLead,
                        !.editSummarized = a.editSummarized \/ summaryAfterEdit,
                        !.pendingEdit = IF isTurn THEN FALSE
                                        ELSE a.pendingEdit \/ (summaryAfterEdit /\ Notes /\ Mutation = "summary_stale_edit"),
                        !.denied = a.denied \/ kind = "closed_deny",
                        !.deniedInLead = a.deniedInLead \/ deniedInLead]
      req == Lead(next) \o hist
      \* The one miss D106 accepts: fx's own summary restarts the anchor at
      \* the running turn's effort (effort_anchor.zig sessionAnchor), so the
      \* request right after it names another effort and reads nothing. A
      \* summary after an edited project rule refreshes the project block in
      \* the stable prefix and still reads the profile prefix (PosProfile).
      effortRestart == summarizing /\ RequestEffort(next) # RequestEffort(a)
      projectRefresh == summarizing /\ next.editInLead /\ ~a.editInLead
      restarted == effortRestart \/ projectRefresh
      \* A summary replaces the history: only the stable instructions stay
      \* (or PosProfile when the summary refreshes an edited project rule).
      \* Rules gathered again on a resume change the instructions themselves.
      keep == IF effortRestart \/ deniedInLead THEN 0
              ELSE IF projectRefresh THEN PosProfile
              ELSE IF summarizing THEN PosStable ELSE LastKept(a.last)
      \* The turn after an edit shows it: in the instructions, or on its message.
      edit == kind \in {"edit", "closed_edit"}
      told == editInLead \/ (event /\ ~inLead)
  IN /\ a.on
     /\ a.n < MaxSteps
     /\ kind \in {"switch", "deliver", "skill", "remind", "resume", "outside", "attach", "edit", "closed_edit", "closed_deny", "effort", "summary"} => kind \in Events
     /\ kind = "switch" => ~a.switched
     /\ kind = "deliver" => ~a.delivered
     /\ kind = "skill" => ~a.skilled
     /\ kind = "remind" => a.remindable /\ ~a.reminded
     /\ kind = "resume" => ~a.resumed
     /\ kind = "outside" => ~a.out
     /\ kind = "attach" => ~a.attached
     /\ kind = "edit" => ~a.edited
     /\ kind = "closed_edit" => ~a.closedEdited
     /\ kind = "closed_deny" => ~a.denied
     /\ kind = "effort" => ~a.effortChanged
     /\ kind = "summary" => ~a.summarized
     /\ active' = [next EXCEPT !.last = req]
     /\ Send(a.w, a.s, req, FALSE, a.last, event, keep, restarted, edit, told, deniedInLead, next.denied, next.deniedInLead)
     /\ branchOf' = [branchOf EXCEPT ![a.w] = br]
     /\ UNCHANGED sessions

End ==
  /\ active.on
  /\ active' = NoSession
  /\ UNCHANGED <<cache, sessions, log, branchOf>>

(* The user switches a worktree's branch outside fx between sessions: the  *)
(* next session's turn context differs with no request in between.         *)
ExternalSwitch(w) ==
  /\ ~active.on
  /\ branchOf[w] = "b1"
  /\ branchOf' = [branchOf EXCEPT ![w] = "b2"]
  /\ UNCHANGED <<cache, sessions, active, log>>

Next ==
  \/ \E w \in Worktrees : Start(w)
  \/ \E kind \in {"step", "turn", "switch", "deliver", "skill", "remind", "resume", "outside", "attach", "edit", "closed_edit", "closed_deny", "effort", "summary"} : Continue(kind)
  \/ End
  \/ \E w \in Worktrees : ExternalSwitch(w)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Properties. Each is an invariant over the request log.                   *)

TypeOK ==
  /\ sessions \in 0..MaxSessions
  /\ \A i \in 1..Len(log) : log[i].read \in 0..Len(log[i].req)

(* Never more markers than the provider accepts.                           *)
Budget == \A i \in 1..Len(log) : Cardinality(log[i].bps) <= Limit

(* A new session in a worktree that already ran reads at least the stable  *)
(* instructions, even when the worktree is now on another branch.          *)
SameWorktreeReuse ==
  \A i \in 1..Len(log) : log[i].first /\ log[i].worktreeSeen => log[i].read >= PosStable

(* A new session in a worktree of a repository that already ran reads at    *)
(* least the stable instructions. Needs PathScoped = FALSE.                 *)
WorktreeReuse ==
  \A i \in 1..Len(log) : log[i].first /\ log[i].repoSeen => log[i].read >= PosStable

(* A new session in any repository reads at least the repo-independent part *)
(* once anything has run.                                                   *)
CrossRepoReuse ==
  \A i \in 1..Len(log) : log[i].first /\ log[i].anySeen => log[i].read >= PosProfile

(* Within a session, a request whose instructions did not change reads all  *)
(* of the previous request.                                                 *)
SessionReuse ==
  \A i \in 1..Len(log) : ~log[i].first /\ ~log[i].changed => log[i].read >= Len(log[i].prev)

(* When the turn context changes mid-session, the stable instructions are   *)
(* still read, except when the summary restarts the request's effort       *)
(* (D106) or refreshes the edited project rules (D93), and on the resumed  *)
(* turn that gathered the rules again without a file a hook now denies     *)
(* (see regathered above).                                                 *)
ContextChangeKeepsStable ==
  \A i \in 1..Len(log) : log[i].changed /\ ~log[i].restarted /\ ~log[i].regathered => log[i].read >= PosStable

(* When the turn context changes mid-session, the history is still read,   *)
(* the turn after a named skill included. Only the notes design has it;    *)
(* elsewhere the turn context sits ahead of the history, and               *)
(* gap-history.cfg keeps that gap visible.                                 *)
ContextChangeKeepsHistory ==
  \A i \in 1..Len(log) :
    log[i].changed => log[i].read >= Len(log[i].prev)

(* Within a session, each request reads all of the previous one except the *)
(* notes at its end, the turn after a named skill included. fx before P6   *)
(* missed it: mid-session changes sat ahead of the history.                *)
MidSessionKeepsHistory ==
  \A i \in 1..Len(log) : ~log[i].first => log[i].read >= log[i].keep

(* Within a session, each request reads all of the previous one, changes   *)
(* included. The message carrier has it on both families; a note is not an *)
(* eligible OpenAI message.                                                *)
PreviousFullyReused ==
  \A i \in 1..Len(log) :
    ~log[i].first => log[i].read >= Len(log[i].prev)

(* The turn after a rule file edit, in one process or while fx was closed, *)
(* shows the edit: in the instructions or on its own message. Keeping the  *)
(* cache never hides a rule change from the model.                          *)
EditReachesModel ==
  \A i \in 1..Len(log) : log[i].edit => log[i].told

(* Once fx's own summary has replaced a session's history after a project  *)
(* rule edit, the current edited project rule appears in the stable prefix *)
(* on that summary request and every later request of the session.         *)
CurrentProjectRuleAfterSummary ==
  (active.on /\ active.editSummarized) =>
    active.last[PosOf(active.last, "project")] = Block("project", Scoped(active.w) \o "+edit")

(* With Notes and message carrier, scoped-rule delivery and reminder       *)
(* eligibility reflect what the active history still holds: after fx's     *)
(* summary removes delivered scoped rules, neither delivered nor           *)
(* remindable claims they are still present, so revisiting the folder      *)
(* delivers them again instead of sending a reminder for removed rules.    *)
ScopedRulesConsistent ==
  (active.on /\ Notes /\ Carrier = "message") =>
    /\ (active.delivered => active.carrierAt > 0)
    /\ (active.remindable => active.delivered /\ active.carrierAt > 0)

(* Once an InstructionsLoaded hook denies a rule file the saved            *)
(* instructions hold, no request's instructions hold it: keeping the cache *)
(* never sends a file a hook left out.                                     *)
DeniedNeverSent ==
  \A i \in 1..Len(log) : log[i].denied => log[i].dropped
=============================================================================
