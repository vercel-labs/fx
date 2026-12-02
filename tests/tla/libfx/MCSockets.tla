---- MODULE MCSockets ----
\* Small constants for TLC: two calls, two host tool names (t2 is the one a
\* model may call without the host registering it), and one provider tool.
EXTENDS Sockets

MCMaxCalls == 2
MCNames == {"t1", "t2"}
MCProviders == {"web"}
====
