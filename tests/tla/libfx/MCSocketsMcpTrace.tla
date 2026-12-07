---- MODULE MCSocketsMcpTrace ----
\* Small constants for the MCP trace part: one call, so the socket part stays
\* small, with the MCP trace part on (McpTraceOn).
EXTENDS Sockets

MCMaxCalls == 1
MCNames == {"t1", "t2"}
MCProviders == {"web"}
MCMcpTraceOn == TRUE
====
