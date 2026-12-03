---- MODULE MCSocketsLease ----
\* Small constants for the lease part: one call, so the socket part stays
\* small, and two writes, so a second write meets the lease an earlier one
\* left. The lease part runs (LeasesOn).
EXTENDS Sockets

MCMaxCalls == 1
MCNames == {"t1", "t2"}
MCProviders == {"web"}
MCLeasesOn == TRUE
MCLeaseWrites == 2
====
