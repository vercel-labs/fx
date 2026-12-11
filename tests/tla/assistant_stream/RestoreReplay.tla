---------------------------- MODULE RestoreReplay ----------------------------
(***************************************************************************)
(* The paced reply's restore after a live /theme, against the transcript's *)
(* retint (FXC-3667): the pacer keeps every SGR since the last reset       *)
(* (RestoreLog), and after a flip it replays them, retinted by the         *)
(* transcript's own rule (theme_retint.Retint).                            *)
(*                                                                         *)
(* fx draws a span as its open, its text, and closingFor(open), or the     *)
(* off code of an attribute it opens on its own, as a link's underline; a  *)
(* heading draws its color again after inline code or a link. The         *)
(* transcript retint (src/core/shared/theme_retint.zig rewrite) maps each  *)
(* slot's open to the new theme's, and the close after it to closingFor of *)
(* the new open, by a stack of the spans it saw open: a close ends the     *)
(* innermost span when it ends something that span set, an open the same  *)
(* as the innermost one is no new span, and a full stack drops its oldest  *)
(* span (MaxSpans stands for max_open_spans). The pacer                    *)
(* (src/ui/assistant/pacer.zig)                                            *)
(* writes a reset and a restore before each tick's bytes (emitLen), and at *)
(* a flip it rewrites the text not shown yet (retintForTheme). It writes   *)
(* the restore only while its tracked SGR state (SgrState) is active, and  *)
(* other frame work can reset the terminal between ticks, so a tick starts *)
(* from a reset either way. A flip rebuilds the tracked state from the     *)
(* retinted log, so the gate reads what the restore would draw.            *)
(*                                                                         *)
(* The pacer clears its log after an SGR that leaves nothing in it that    *)
(* can still matter (Spent): the style is the default and the retint's     *)
(* span stack is empty, so neither the restore nor the tail's close        *)
(* pairing reads it (FXC-3759). The replies hold no line end and never     *)
(* fill the stack, which end a span without its close; the pacer keeps its *)
(* log after either, and tests in src/ui/assistant/pacer.zig pin both.     *)
(*                                                                         *)
(* A log past its bound, MaxLog tokens for the 256 bytes of the code,      *)
(* collapses (Collapse, RestoreLog.collapse) to a short text that leaves   *)
(* the same style: bold set apart from the colors' opens, and the          *)
(* underline, opened first, as the text opens an outer style before an     *)
(* inner one; each color's open, in the order the text set them; then the  *)
(* closes of what those opens set and the style has not. A flip retints a  *)
(* collapsed log as text too, so the restore and the tail's closes read    *)
(* one rule (FXC-3798). A collapsed log keeps no open that a later one     *)
(* overrode, so after a flip it can miss what that open's new style sets:  *)
(* the collapse configs check one span, whose collapsed log is its whole   *)
(* history, and tests in src/ui/assistant/pacer.zig pin the rest.          *)
(*                                                                         *)
(* The floor is the whole reply rewritten through each flip, as if it had  *)
(* been drawn before them. RestoreMatchesRetint: the cells shown so far    *)
(* are the floor's first cells. Each slot's open sets any mix of a         *)
(* foreground, a background, and bold, in each theme, so TLC checks every *)
(* pair of themes. Colors are unique to a slot and a theme, so no two      *)
(* slots share bytes (FXC-3677 is out of scope), and italic, which closes  *)
(* as bold does, is left out.                                              *)
(*                                                                         *)
(* Variant:                                                                *)
(*   "design"             the restore log, retinted and replayed after     *)
(*                        each flip, and a tail whose closes pair with the *)
(*                        spans the log leaves open                        *)
(*   "one_per_channel"    the last escape of each channel, as SgrState     *)
(*                        keeps them today                                 *)
(*   "color_only"         the log, but a flip gives each entry only the    *)
(*                        new color and keeps the old attributes, as       *)
(*                        SgrState.retint does today                       *)
(*   "tail_keeps_closes"  the log, with a tail that keeps its old closes   *)
(*                        (theme_retint.rewriteOpens) under a restore that *)
(*                        replays the new attributes                       *)
(*   "attr_closingfor"    the retint takes closingFor as the close of an   *)
(*                        attribute fx opens on its own, as #5311 did      *)
(*   "reopen_pushes"      an open the same as the innermost pushes a span, *)
(*                        and a full stack stops rewriting closes, as      *)
(*                        #5311 did                                        *)
(*   "stale_gate"         a flip maps the tracked state color by color and *)
(*                        drops a color the new open does not set, so the  *)
(*                        gate can close while the log still draws a       *)
(*                        style, as #5375 did                              *)
(*   "collapsed_color_only"                                                *)
(*                        a flip maps a collapsed log color by color and   *)
(*                        keeps its old attributes, as SgrState.retint did *)
(*                        before FXC-3798                                  *)
(*   "clear_on_state"     the log clears whenever the style is the         *)
(*                        default, though an outer span whose close is     *)
(*                        still to come is open                            *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS Variant, MaxFlips, Structures, MaxLog

Slots == {"h", "c"}
Themes == {"A", "B"}
Other(t) == IF t = "A" THEN "B" ELSE "A"
\* What a slot's open sets: at least one color.
Attrs == {r \in [fg : BOOLEAN, bg : BOOLEAN, bold : BOOLEAN] : r.fg \/ r.bg}

VARIABLES
    th,      \* what each slot's open sets in each theme
    cur,     \* the active theme
    pending, \* the reply's tokens not shown yet
    store,   \* the transcript's tokens: what the pacer wrote, retinted at each flip
    floor,   \* the whole reply, retinted at each flip
    log,     \* the pacer's restore state
    sgr,     \* the pacer's tracked SGR state, as the terminal draws it
    shape,   \* the reply's structure
    flips,
    collapsed \* the log passed its bound since the last reset

vars == <<th, cur, pending, store, floor, log, sgr, shape, flips, collapsed>>

Range(s) == {s[i] : i \in DOMAIN s}
IsPrefix(p, s) == Len(p) <= Len(s) /\ SubSeq(s, 1, Len(p)) = p

---------------------------------------------------------------------------
\* Tokens. An open is a slot's escape in a theme; a plain token is one close,
\* or what is left of one, by its SGR codes; an sgr token is any other open,
\* such as a heading's own bold.

Cell == [k |-> "cell"]
Reset == [k |-> "reset"]
\* An attribute fx opens on its own, an underline, closed by ESC[24m.
Underline == [k |-> "attr"]
Open(s, t) == [k |-> "open", s |-> s, t |-> t]
Plain(codes) == [k |-> "plain", codes |-> codes]
Sgr(fg, bg, bold) == [k |-> "sgr", fg |-> fg, bg |-> bg, bold |-> bold]
BoldOn == Sgr("keep", "keep", TRUE)

CloseCodes(bg, bold) ==
    <<"39">> \o (IF bg THEN <<"49">> ELSE <<>>) \o (IF bold THEN <<"22">> ELSE <<>>)

\* closingFor of what a token opens.
CloseOf(tok) ==
    IF tok.k = "open" THEN CloseCodes(th[tok.s][tok.t].bg, th[tok.s][tok.t].bold)
    ELSE CloseCodes(tok.bg # "keep", tok.bold)

\* The close fx draws after a span of slot s in theme t.
CloseAfter(s, t) == Plain(CloseOf(Open(s, t)))

\* The replies, as fx draws them in theme t: a paragraph with inline code,
\* and a level-2 heading around inline code, whose color it draws again
\* after the code (inline_render.zig restore_after_close). Each ends with a
\* cell, so a style that passes a span shows.
Reply(name, t) ==
    CASE name = "para_code" ->
            <<Cell, Open("c", t), Cell, Cell, CloseAfter("c", t), Cell>>
      [] name = "heading_code" ->
            <<BoldOn, Open("h", t), Cell, Open("c", t), Cell, Cell, CloseAfter("c", t),
              Open("h", t), Cell, CloseAfter("h", t), Plain(<<"22">>), Cell>>
      \* A link in a heading, with slot c as the link's color: its underline
      \* ends with ESC[24m, then its color with closingFor.
      [] name = "heading_link" ->
            <<BoldOn, Open("h", t), Cell, Open("c", t), Underline, Cell, Plain(<<"24">>),
              CloseAfter("c", t), Open("h", t), Cell, CloseAfter("h", t), Plain(<<"22">>), Cell>>
      \* A heading around three inline code spans, drawn again after each.
      [] name = "heading_codes" ->
            <<BoldOn, Open("h", t), Cell,
              Open("c", t), Cell, CloseAfter("c", t), Open("h", t), Cell,
              Open("c", t), Cell, CloseAfter("c", t), Open("h", t), Cell,
              Open("c", t), Cell, CloseAfter("c", t), Open("h", t), Cell,
              CloseAfter("h", t), Plain(<<"22">>), Cell>>

---------------------------------------------------------------------------
\* What the terminal draws.

Default == [fg |-> "d", bg |-> "d", bold |-> FALSE, ul |-> FALSE]
FgColor(s, t) == "f" \o s \o t
BgColor(s, t) == "b" \o s \o t

Apply(st, tok) ==
    CASE tok.k = "open" ->
            LET a == th[tok.s][tok.t] IN
            [fg |-> IF a.fg THEN FgColor(tok.s, tok.t) ELSE st.fg,
             bg |-> IF a.bg THEN BgColor(tok.s, tok.t) ELSE st.bg,
             bold |-> st.bold \/ a.bold, ul |-> st.ul]
      [] tok.k = "sgr" ->
            [fg |-> IF tok.fg = "keep" THEN st.fg ELSE tok.fg,
             bg |-> IF tok.bg = "keep" THEN st.bg ELSE tok.bg,
             bold |-> st.bold \/ tok.bold, ul |-> st.ul]
      [] tok.k = "attr" -> [st EXCEPT !.ul = TRUE]
      [] tok.k = "plain" ->
            [fg |-> IF "39" \in Range(tok.codes) THEN "d" ELSE st.fg,
             bg |-> IF "49" \in Range(tok.codes) THEN "d" ELSE st.bg,
             bold |-> IF "22" \in Range(tok.codes) THEN FALSE ELSE st.bold,
             ul |-> IF "24" \in Range(tok.codes) THEN FALSE ELSE st.ul]
      [] tok.k = "reset" -> Default
      [] OTHER -> st

\* The style of each cell, in order.
RECURSIVE DrawFrom(_, _, _)
DrawFrom(text, st, out) ==
    IF text = <<>> THEN out
    ELSE IF Head(text).k = "cell" THEN DrawFrom(Tail(text), st, Append(out, st))
    ELSE DrawFrom(Tail(text), Apply(st, Head(text)), out)

Draw(text) == DrawFrom(text, Default, <<>>)

\* The style the terminal holds after `text`, from `st`.
RECURSIVE StyleAfter(_, _)
StyleAfter(text, st) == IF text = <<>> THEN st ELSE StyleAfter(Tail(text), Apply(st, Head(text)))

---------------------------------------------------------------------------
\* The transcript's retint (theme_retint.rewrite): each open of `from` maps
\* to `to`; every open pushes its span, but an open the same as the
\* innermost one; a close that starts with a close of the innermost span
\* becomes its new close, and the rest of it stays; a reset ends every span.
\* `pair` FALSE keeps every close (rewriteOpens).

MaxSpans == 3

Map(tok, from, to) == IF tok.k = "open" /\ tok.t = from THEN Open(tok.s, to) ELSE tok
\* An attribute's own off code, which the retint leaves as it is.
AttrClose == IF Variant = "attr_closingfor" THEN <<"39">> ELSE <<"24">>
\* The bold of a heading's level ends with ESC[22m as well as closingFor.
BoldClose(tok) == IF tok.k = "sgr" /\ tok.bold /\ Variant # "attr_closingfor" THEN <<"22">> ELSE <<"x">>
Span(tok, from, to) ==
    IF tok.k = "attr" THEN [open |-> tok, old |-> AttrClose, new |-> AttrClose, own |-> <<"x">>]
    ELSE [open |-> tok, old |-> CloseOf(tok), new |-> CloseOf(Map(tok, from, to)), own |-> BoldClose(tok)]
\* A full stack that stopped rewriting: its close matches nothing.
Stuck == [open |-> Reset, old |-> <<"x">>, new |-> <<"x">>, own |-> <<"x">>]

Push(stack, tok, from, to) ==
    IF stack # <<>> /\ stack[1] = Stuck THEN stack
    ELSE IF Variant # "reopen_pushes" /\ stack # <<>> /\ stack[Len(stack)].open = tok THEN stack
    ELSE IF Len(stack) < MaxSpans THEN Append(stack, Span(tok, from, to))
    ELSE IF Variant = "reopen_pushes" THEN <<Stuck>>
    ELSE Append(SubSeq(stack, 2, Len(stack)), Span(tok, from, to))

\* The innermost span's close at the start of `codes`: what it was, and
\* what it becomes, or none.
CloseAt(stack, codes) ==
    IF stack = <<>> THEN [hit |-> FALSE]
    ELSE LET top == stack[Len(stack)] IN
         IF IsPrefix(top.old, codes) THEN [hit |-> TRUE, old |-> top.old, new |-> top.new]
         ELSE IF IsPrefix(top.own, codes) THEN [hit |-> TRUE, old |-> top.own, new |-> top.own]
         ELSE [hit |-> FALSE]

RECURSIVE Rewrite(_, _, _, _, _, _)
Rewrite(text, from, to, pair, stack, out) ==
    IF text = <<>> THEN out
    ELSE LET tok == Head(text)
             rest == Tail(text)
             close == IF tok.k = "plain" THEN CloseAt(stack, tok.codes) ELSE [hit |-> FALSE]
         IN CASE pair /\ close.hit ->
                    LET left == SubSeq(tok.codes, Len(close.old) + 1, Len(tok.codes))
                    IN Rewrite(IF left = <<>> THEN rest ELSE <<Plain(left)>> \o rest, from, to, pair,
                               SubSeq(stack, 1, Len(stack) - 1), out \o <<Plain(close.new)>>)
              [] tok.k \in {"open", "sgr", "attr"} ->
                    Rewrite(rest, from, to, pair, Push(stack, tok, from, to), Append(out, Map(tok, from, to)))
              [] tok.k = "reset" -> Rewrite(rest, from, to, pair, <<>>, Append(out, tok))
              [] OTHER -> Rewrite(rest, from, to, pair, stack, Append(out, tok))

Retint(text, from, to) == Rewrite(text, from, to, TRUE, <<>>, <<>>)

---------------------------------------------------------------------------
\* The restore log: every SGR since the last reset, in order. A log that
\* only kept the spans still open would be wrong: fx's text does not nest
\* strictly, as a heading draws its color again after inline code and ends
\* its bold with a plain ESC[22m, so a span can end without its own close.

Logged(lg, tok) ==
    CASE tok.k \in {"open", "sgr", "plain", "attr"} -> Append(lg, tok)
      [] tok.k = "reset" -> <<>>
      [] OTHER -> lg

\* The spans the retint's stack still holds after `text`.
RECURSIVE StackAfter(_, _, _, _)
StackAfter(text, from, to, stack) ==
    IF text = <<>> THEN stack
    ELSE LET tok == Head(text)
             close == IF tok.k = "plain" THEN CloseAt(stack, tok.codes) ELSE [hit |-> FALSE]
         IN CASE close.hit ->
                 LET left == SubSeq(tok.codes, Len(close.old) + 1, Len(tok.codes))
                 IN StackAfter(IF left = <<>> THEN Tail(text) ELSE <<Plain(left)>> \o Tail(text), from, to,
                               SubSeq(stack, 1, Len(stack) - 1))
           [] tok.k \in {"open", "sgr", "attr"} -> StackAfter(Tail(text), from, to, Push(stack, tok, from, to))
           [] tok.k = "reset" -> StackAfter(Tail(text), from, to, <<>>)
           [] OTHER -> StackAfter(Tail(text), from, to, stack)

\* The tail's close pairing starts with the spans the log leaves open.
LogSeed(lg, from, to) == StackAfter(lg, from, to, <<>>)

\* A log that holds nothing that can still matter: replayed from a reset it
\* draws the default style, and it leaves the retint no open span, whose
\* close a flip would rewrite. The stack's shape does not depend on the
\* themes, only its new closes do.
Spent(lg) ==
    /\ StyleAfter(lg, Default) = Default
    /\ (Variant = "clear_on_state" \/ StackAfter(lg, "A", "A", <<>>) = <<>>)

\* The last place in lg of a token that P holds for, or 0.
LastAt(lg, P(_)) ==
    LET at == {i \in DOMAIN lg : P(lg[i])}
    IN IF at = {} THEN 0 ELSE CHOOSE i \in at : \A j \in at : j <= i

SetsFg(tok) == \/ tok.k = "open" /\ th[tok.s][tok.t].fg
               \/ tok.k = "sgr" /\ tok.fg # "keep"
SetsBg(tok) == \/ tok.k = "open" /\ th[tok.s][tok.t].bg
               \/ tok.k = "sgr" /\ tok.bg # "keep"
IsBoldOn(tok) == tok = BoldOn
EndsBold(tok) == tok.k = "plain" /\ "22" \in Range(tok.codes)

\* The open whose color a channel holds: colors are unique to a slot and a
\* theme.
Opens == {Open(s, t) : s \in Slots, t \in Themes}
FgOpen(st) == CHOOSE o \in Opens : th[o.s][o.t].fg /\ FgColor(o.s, o.t) = st.fg
BgOpen(st) == CHOOSE o \in Opens : th[o.s][o.t].bg /\ BgColor(o.s, o.t) = st.bg

\* What a log past its bound becomes (SgrState.writeRestore): bold that an
\* sgr set apart from any color, or that no color's open sets, and the
\* underline, opened first; each color's open, in the order the text set
\* them; then the closes of what those opens set and the style has not.
Collapse(lg) ==
    LET st == StyleAfter(lg, Default)
        f == IF st.fg = "d" THEN <<>> ELSE <<FgOpen(st)>>
        b == IF st.bg = "d" THEN <<>> ELSE <<BgOpen(st)>>
        opens == IF f = b THEN f
                 ELSE IF LastAt(lg, SetsBg) > LastAt(lg, SetsFg) THEN f \o b
                 ELSE b \o f
        openBold == \E i \in DOMAIN opens : th[opens[i].s][opens[i].t].bold
        apartBold == st.bold /\ (LastAt(lg, IsBoldOn) > LastAt(lg, EndsBold) \/ ~openBold)
        apart == (IF apartBold THEN <<BoldOn>> ELSE <<>>) \o (IF st.ul THEN <<Underline>> ELSE <<>>)
        drawn == StyleAfter(apart \o opens, Default)
        closes == (IF drawn.bold /\ ~st.bold THEN <<Plain(<<"22">>)>> ELSE <<>>)
                  \o (IF drawn.fg # st.fg THEN <<Plain(<<"39">>)>> ELSE <<>>)
                  \o (IF drawn.bg # st.bg THEN <<Plain(<<"49">>)>> ELSE <<>>)
    IN apart \o opens \o closes

Bounded(lg) == IF Len(lg) > MaxLog THEN Collapse(lg) ELSE lg

\* The pacer's log after one more token: it starts again empty once spent,
\* and past its bound it collapses.
LogAfter(lg, tok) == LET next == Logged(lg, tok) IN IF Spent(next) THEN <<>> ELSE Bounded(next)

\* A flip that gives an entry only the new color, with the old attributes.
ColorOnly(tok, from, to) ==
    IF tok.k = "open" /\ tok.t = from
    THEN LET a == th[tok.s][from]
             b == th[tok.s][to]
         IN Sgr(IF a.fg /\ b.fg THEN FgColor(tok.s, to) ELSE "keep",
                IF a.bg /\ b.bg THEN BgColor(tok.s, to) ELSE "keep",
                a.bold)
    ELSE tok

\* The last escape of each channel, and whether bold is on.
NoTok == [k |-> "none"]
OneEmpty == [fg |-> NoTok, bg |-> NoTok, bold |-> FALSE, bg_after |-> FALSE]

OneAfter(r, tok) ==
    CASE tok.k = "open" ->
            LET a == th[tok.s][tok.t] IN
            [fg |-> IF a.fg THEN tok ELSE r.fg,
             bg |-> IF a.bg THEN tok ELSE r.bg,
             bold |-> r.bold \/ a.bold,
             bg_after |-> IF a.bg THEN TRUE ELSE IF a.fg THEN FALSE ELSE r.bg_after]
      [] tok.k = "sgr" -> [r EXCEPT !.bold = r.bold \/ tok.bold]
      [] tok.k = "plain" ->
            [fg |-> IF "39" \in Range(tok.codes) THEN NoTok ELSE r.fg,
             bg |-> IF "49" \in Range(tok.codes) THEN NoTok ELSE r.bg,
             bold |-> IF "22" \in Range(tok.codes) THEN FALSE ELSE r.bold,
             bg_after |-> r.bg_after]
      [] tok.k = "reset" -> OneEmpty
      [] OTHER -> r

OneOpens(r) ==
    LET f == IF r.fg = NoTok THEN <<>> ELSE <<r.fg>>
        b == IF r.bg = NoTok THEN <<>> ELSE <<r.bg>>
    IN IF r.fg = r.bg THEN f ELSE IF r.bg_after THEN f \o b ELSE b \o f

OneRestore(r) == <<Reset>> \o (IF r.bold THEN <<BoldOn>> ELSE <<>>) \o OneOpens(r)
OneMap(r, from, to) ==
    [r EXCEPT !.fg = IF @ = NoTok THEN @ ELSE Map(@, from, to),
              !.bg = IF @ = NoTok THEN @ ELSE Map(@, from, to)]
OneSeed(r, from, to) == LET l == OneOpens(r) IN [i \in DOMAIN l |-> Span(l[i], from, to)]

\* A flip that maps the tracked state color by color (SgrState.retint): a
\* color of slot h takes h's new color, or none when h's new open sets none
\* of that channel; slot c's foreground, inline code's or a link's, stays
\* tracked, as the pacer looks it up in the active theme; its background
\* goes as h's does. Bold stays.
StaleMap(st, from, to) ==
    [st EXCEPT
        !.fg = IF @ = FgColor("h", from) THEN (IF th["h"][to].fg THEN FgColor("h", to) ELSE "d")
               ELSE IF @ = FgColor("c", from) THEN FgColor("c", to)
               ELSE @,
        !.bg = IF @ = BgColor("h", from) THEN (IF th["h"][to].bg THEN BgColor("h", to) ELSE "d")
               ELSE IF @ = BgColor("c", from) THEN (IF th["c"][to].bg THEN BgColor("c", to) ELSE "d")
               ELSE @]

\* The tick's reset, the pacer's or other frame work's, then the restore,
\* which the pacer writes only while its tracked state is active.
Restore(lg, st) ==
    IF Variant = "one_per_channel" THEN OneRestore(lg)
    ELSE <<Reset>> \o (IF st # Default THEN lg ELSE <<>>)
After(lg, tok) == IF Variant = "one_per_channel" THEN OneAfter(lg, tok) ELSE LogAfter(lg, tok)

---------------------------------------------------------------------------

Init ==
    /\ th \in [Slots -> [Themes -> Attrs]]
    /\ cur = "A"
    /\ shape \in Structures
    /\ pending = Reply(shape, "A")
    /\ floor = pending
    /\ store = <<>>
    /\ log = IF Variant = "one_per_channel" THEN OneEmpty ELSE <<>>
    /\ sgr = Default
    /\ flips = 0
    /\ collapsed = FALSE

\* One tick: a reset, the restore while the tracked state is active, then the
\* next token.
Emit ==
    /\ pending # <<>>
    /\ store' = store \o Restore(log, sgr) \o <<Head(pending)>>
    /\ log' = After(log, Head(pending))
    \* A reset, or a log that is spent, starts the log again.
    /\ collapsed' = IF Variant = "one_per_channel" \/ Head(pending).k = "reset"
                       \/ Spent(Logged(log, Head(pending)))
                    THEN FALSE
                    ELSE collapsed \/ Len(Logged(log, Head(pending))) > MaxLog
    /\ sgr' = Apply(sgr, Head(pending))
    /\ pending' = Tail(pending)
    /\ UNCHANGED <<th, cur, floor, shape, flips>>

\* A live /theme: the transcript retints what it holds, and the pacer its
\* tail and its restore state.
Flip ==
    /\ flips < MaxFlips
    /\ LET to == Other(cur) IN
       /\ store' = Retint(store, cur, to)
       /\ floor' = Retint(floor, cur, to)
       /\ pending' = CASE Variant = "tail_keeps_closes" -> Rewrite(pending, cur, to, FALSE, <<>>, <<>>)
                       [] Variant = "one_per_channel" -> Rewrite(pending, cur, to, TRUE, OneSeed(log, cur, to), <<>>)
                       [] OTHER -> Rewrite(pending, cur, to, TRUE, LogSeed(log, cur, to), <<>>)
       /\ log' = CASE Variant = "one_per_channel" -> OneMap(log, cur, to)
                   [] Variant = "color_only" -> [i \in DOMAIN log |-> ColorOnly(log[i], cur, to)]
                   [] Variant = "collapsed_color_only" /\ collapsed -> [i \in DOMAIN log |-> ColorOnly(log[i], cur, to)]
                   [] OTHER -> Bounded(Retint(log, cur, to))
       /\ collapsed' = IF Variant = "one_per_channel" THEN FALSE
                       ELSE collapsed \/ Len(Retint(log, cur, to)) > MaxLog
       \* one_per_channel keeps its own restore and reads no tracked state.
       /\ sgr' = CASE Variant = "stale_gate" -> StaleMap(sgr, cur, to)
                   [] Variant = "one_per_channel" -> sgr
                   [] OTHER -> StyleAfter(log', Default)
       /\ cur' = to
    /\ flips' = flips + 1
    /\ UNCHANGED <<th, shape>>

Next == Emit \/ Flip

Spec == Init /\ [][Next]_vars

---------------------------------------------------------------------------

\* The cells shown so far are the floor's first cells: after any flips, the
\* paced part of a span draws what the retinted text draws.
RestoreMatchesRetint ==
    LET shown == Draw(store)
        all == Draw(floor)
    IN Len(shown) <= Len(all) /\ shown = SubSeq(all, 1, Len(shown))

\* The floor draws what the reply drawn in the active theme draws, so the
\* check above compares the paced reply with a direct render too.
FloorIsDirect == Draw(floor) = Draw(Reply(shape, cur))

\* The tracked state is the style the log draws, also after a collapse, so
\* the gate on the restore reads what the restore draws.
TrackedStateReadsLog == Variant # "one_per_channel" => sgr = StyleAfter(log, Default)
=============================================================================
