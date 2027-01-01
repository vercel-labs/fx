---- MODULE LoginPerTeamMC ----
\* The model values and maps the LoginPerTeam-*.cfg configs use: process p1
\* has chats c1 and c2, process p2 has chat c3; keys kA and kB; accounts aX
\* and aY; o1 and o2 are credentials of their own.
EXTENDS LoginPerTeam

CONSTANTS c1, c2, c3, p1, p2, kA, kB, aX, aY, o1, o2

MCProcOf == [c \in Chats |-> IF c = c3 THEN p2 ELSE p1]
\* Today's code: every chat starts on the one saved login's team.
MCStartAll == [c \in Chats |-> kA]
\* Designs A and B: c2 shares p1 with c1 but uses another team.
MCStartMixed == [c \in Chats |-> IF c = c2 THEN kB ELSE kA]
\* Each process on one key: p1's chats on kA, p2's on kB (Hold's start, and a
\* resume or a pick that moves a chat off its window's one key).
MCStartProc == [c \in Chats |-> IF c = c3 THEN kB ELSE kA]
\* Both teams on one account: one credential, team picks between them.
MCAcctOne == [k \in Keys |-> aX]
\* Each team on its own account: two credentials.
MCAcctTwo == [k \in Keys |-> IF k = kB THEN aY ELSE aX]
====
