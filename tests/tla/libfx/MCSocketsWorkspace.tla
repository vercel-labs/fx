---- MODULE MCSocketsWorkspace ----
\* Small constants for the workspace part: one call, so the socket part stays
\* small, with the workspace part on (WorkspaceOn). MCTrue turns on the
\* engine's own stat of a local instruction file for sockets-workspace-today.cfg.
EXTENDS Sockets

MCMaxCalls == 1
MCNames == {"t1", "t2"}
MCProviders == {"web"}
MCWorkspaceOn == TRUE
MCTrue == TRUE
====
