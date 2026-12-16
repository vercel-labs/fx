-------------------------- MODULE ResponseLanguage --------------------------
(***************************************************************************)
(* The response language guard of one root fx turn                         *)
(* (src/core/agent/runtime/response_language.zig, used by the step loop in *)
(* src/core/agent/runtime/orchestrator.zig).                               *)
(*                                                                         *)
(* When a turn starts, fx reads the prompt and expects a Latin reply only  *)
(* when the prompt reads as English (infer_expectation). After each        *)
(* completed reply it decides. A reply in the expected script, or one whose *)
(* script is unclear, is kept. A reply in another script with tool calls    *)
(* keeps the calls and drops its prose. Any other reply in another script   *)
(* is dropped and replaced once with a correction request; a second one     *)
(* ends the turn without saving it.                                         *)
(*                                                                         *)
(* A prompt is a record of what the rule sees in it:                       *)
(*   lang    "english" or "other": the language the person wrote in        *)
(*   ascii   every byte is printable ASCII, a tab, or a line break (rule a) *)
(*   marks   it has a quotation mark, a code span, a bracket, or a single   *)
(*           quote at the edge of a token (rule b)                         *)
(*   named   it names a language or a script, or asks for a translation    *)
(*           (rule c)                                                      *)
(*   word    it has an exact English authority word, such as "the" or     *)
(*           "what's" (rule e)                                             *)
(*   bare    it has a clause of three or more words and no exact English   *)
(*           word (rule f)                                                 *)
(*   prefix  it has a word that only starts with an authority word, such   *)
(*           as "whatever" or "What'a". Not exact, so word is FALSE        *)
(*   digit   it has a digit before a word, such as "2what" or "1and", that  *)
(*           the guard before this change read as an English word          *)
(*                                                                         *)
(* Rule d (at least five letters) is not modeled. Every prompt the driver  *)
(* runs has five letters, and a shorter prompt only makes fx keep more     *)
(* replies.                                                                *)
(*                                                                         *)
(* A reply has the script the guard reads from its prose, and english,     *)
(* which says its prose holds an English word. A reply with an English word *)
(* is never read as another script, so it is kept (EnglishReplyKept),      *)
(* unless the planted defect english_reply_ignored reads it so.            *)
(*                                                                         *)
(* AllowUnmarked = TRUE admits one case that no text rule can remove.      *)
(* It is an other-language prompt that is ascii, unmarked, names           *)
(* nothing, has a word, and has no bare clause. The guard expects Latin for *)
(* it, and response-language-limit.cfg shows that it rejects the reply.    *)
(*                                                                         *)
(* Bug plants one defect; check.sh names the property that must catch each *)
(* one. The defect digit_words is the guard before this change: a digit    *)
(* before a word made a clause English, so the model of that guard          *)
(* (response-language-today.cfg) rejects the request of "2what yaz.".       *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS Bug, MaxRequests, AllowUnmarked

Langs == {"english", "other"}
AllPrompts == [lang : Langs, ascii : BOOLEAN, marks : BOOLEAN, named : BOOLEAN,
               word : BOOLEAN, bare : BOOLEAN, prefix : BOOLEAN, digit : BOOLEAN]

\* A prompt that is not in the set has a label the rule cannot produce together.
Prompts == {p \in AllPrompts :
              /\ p.prefix => ~p.word
              /\ (p.lang = "other" /\ p.ascii /\ ~p.marks /\ ~p.named /\ p.word /\ ~p.bare)
                     => AllowUnmarked}

\* The planted defects. Each one changes one condition of infer_expectation.
AsciiIgnored == Bug = "ascii_ignored"
MarksIgnored == Bug = "marks_ignored"
NamedIgnored == Bug = "named_ignored"
\* prefix_words: a word counts when it only starts with an authority word.
PrefixWords == Bug = "prefix_words"
\* digit_words: a digit before a word counts as the English word, so the
\* clause is not bare. This is the guard before this change.
DigitWords == Bug = "digit_words"
\* english_reply_ignored: the reply's English word does not keep it.
EnglishReplyIgnored == Bug = "english_reply_ignored"

\* A reply: the script the guard reads from its prose, whether it has tool
\* calls, and whether its prose holds an English word.
Scripts == {"latin", "nonlatin", "unclear"}
AllReplies == [script : Scripts, tools : BOOLEAN, english : BOOLEAN]
Replies == {r \in AllReplies : ~(r.english /\ r.script = "nonlatin") \/ EnglishReplyIgnored}
\* What each request carries: the prompt, tool results, or the correction.
Carries == {"prompt", "tools", "correction"}
\* What fx kept of each reply.
Kept == {"prose", "calls_only", "dropped"}
Outcomes == {"none", "answered", "failed_language"}

VARIABLES
    prompt,     \* the turn's prompt
    expected,   \* the inferred script, "latin" or "none"
    corrected,  \* the turn's one correction was sent
    sent,       \* what each request carried, in order
    replies,    \* each reply, in order; replies[i] answers sent[i]
    kept,       \* what fx kept of each reply
    phase,      \* "waiting" for a reply, or "done"
    outcome     \* how the turn ended

vars == <<prompt, expected, corrected, sent, replies, kept, phase, outcome>>

\* Rule e and rule f as the guard reads them.
WordSeen(p) == p.word \/ (PrefixWords /\ p.prefix) \/ (DigitWords /\ p.digit)
BareSeen(p) == p.bare /\ ~(DigitWords /\ p.digit)

\* infer_expectation: Latin only for a prompt that reads as English.
Expect(p) ==
    IF /\ Bug # "abstain_all"
       /\ (p.ascii \/ AsciiIgnored)
       /\ (~p.marks \/ MarksIgnored)
       /\ (~p.named \/ NamedIgnored)
       /\ WordSeen(p)
       /\ ~BareSeen(p)
    THEN "latin" ELSE "none"

InitWith(p) ==
    /\ prompt = p
    /\ expected = Expect(p)
    /\ corrected = FALSE
    /\ sent = <<"prompt">>
    /\ replies = <<>>
    /\ kept = <<>>
    /\ phase = "waiting"
    /\ outcome = "none"

Init == \E p \in Prompts : InitWith(p)

\* A fresh turn, for trace validation of several runs in a row.
Reset(p) ==
    /\ prompt' = p
    /\ expected' = Expect(p)
    /\ corrected' = FALSE
    /\ sent' = <<"prompt">>
    /\ replies' = <<>>
    /\ kept' = <<>>
    /\ phase' = "waiting"
    /\ outcome' = "none"

Continue(carry) == /\ sent' = Append(sent, carry)
                   /\ phase' = "waiting"
                   /\ UNCHANGED outcome

Finish(o) == /\ phase' = "done"
             /\ outcome' = o
             /\ UNCHANGED sent

\* decide: a reply in another script than the expected one.
Mismatch(r) == expected = "latin" /\ r.script = "nonlatin"

Reply(r) ==
    /\ phase = "waiting"
    /\ replies' = Append(replies, r)
    /\ UNCHANGED <<prompt, expected>>
    /\ IF ~Mismatch(r)
         THEN /\ kept' = Append(kept, "prose")
              /\ UNCHANGED corrected
              /\ IF r.tools THEN Continue("tools") ELSE Finish("answered")
       \* tools_reject: a reply with tool calls is replaced like one without.
       ELSE IF r.tools /\ Bug # "tools_reject"
         THEN /\ kept' = Append(kept, "calls_only")
              /\ UNCHANGED corrected
              /\ Continue("tools")
       \* retry_twice: the correction is not capped at one per turn.
       ELSE IF ~corrected \/ Bug = "retry_twice"
         THEN /\ kept' = Append(kept, "dropped")
              /\ corrected' = TRUE
              /\ Continue("correction")
       ELSE /\ kept' = Append(kept, "dropped")
            /\ UNCHANGED corrected
            /\ Finish("failed_language")

Ended == phase = "done" /\ UNCHANGED vars

Next == (\E r \in Replies : Reply(r)) \/ Ended

Spec == Init /\ [][Next]_vars

Bounded == Len(sent) <= MaxRequests

-----------------------------------------------------------------------------

TypeOK ==
    /\ prompt \in AllPrompts
    /\ expected \in {"latin", "none"}
    /\ corrected \in BOOLEAN
    /\ sent \in Seq(Carries)
    /\ replies \in Seq(AllReplies)
    /\ kept \in Seq(Kept)
    /\ Len(kept) = Len(replies)
    /\ phase \in {"waiting", "done"}
    /\ outcome \in Outcomes

\* A prompt that reads as English throughout.
ClearEnglish(p) ==
    /\ p.lang = "english"
    /\ p.ascii
    /\ ~p.marks
    /\ ~p.named
    /\ p.word
    /\ ~p.bare

\* #809: the expectation follows the request's language. fx never expects a
\* script for, and so never rejects the reply to, a request written in another
\* language that shows it, whatever English it quotes.
RequestedLanguageAccepted ==
    prompt.lang = "other" =>
        /\ expected = "none"
        /\ outcome # "failed_language"
        /\ \A i \in 1..Len(sent) : sent[i] # "correction"

\* Plain English keeps the guard: fx never keeps prose in another script.
EnglishGuardKept ==
    ClearEnglish(prompt) =>
        \A i \in 1..Len(replies) :
            replies[i].script = "nonlatin" => kept[i] # "prose"

\* A reply whose prose holds an English word is never dropped, replaced, or
\* failed: its prose is kept.
EnglishReplyKept ==
    \A i \in 1..Len(replies) : replies[i].english => kept[i] = "prose"

\* At most one correction per turn.
OneCorrection ==
    \A i, j \in 1..Len(sent) :
        (sent[i] = "correction" /\ sent[j] = "correction") => i = j

\* The tool calls of a reply are never thrown away.
CallsKept ==
    \A i \in 1..Len(replies) : replies[i].tools => kept[i] # "dropped"

\* A turn fails for its language only after its one correction.
FailOnlyAfterCorrection ==
    outcome = "failed_language" => \E i \in 1..Len(sent) : sent[i] = "correction"
=============================================================================
