---- MODULE MCSocketsProfiles ----
\* Small constants for the profiles part: one call, so the socket part stays
\* small, with the profiles part on (ProfilesOn). MCTrue turns on the engine's
\* own read of a child's profile files for sockets-profiles-today.cfg.
EXTENDS Sockets

MCMaxCalls == 1
MCNames == {"t1", "t2"}
MCProviders == {"web"}
MCProfilesOn == TRUE
MCTrue == TRUE
====
