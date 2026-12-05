---- MODULE MCSocketsCreds ----
\* Small constants for the provider part: one call, so the socket part stays
\* small, with the provider part on (CredsOn). MCTrue turns on the cache
\* warmer's direct read of the store for sockets-creds-today.cfg.
EXTENDS Sockets

MCMaxCalls == 1
MCNames == {"t1", "t2"}
MCProviders == {"web"}
MCCredsOn == TRUE
MCTrue == TRUE
====
