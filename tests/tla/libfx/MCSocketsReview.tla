---- MODULE MCSocketsReview ----
\* Small constants for the review part: one call, so the socket part stays
\* small, with the review part on (ReviewOn). MCTrue turns on the engine's own
\* call of the host's reused-hold record for sockets-review-today.cfg.
EXTENDS Sockets

MCMaxCalls == 1
MCNames == {"t1", "t2"}
MCProviders == {"web"}
MCReviewOn == TRUE
MCTrue == TRUE
====
