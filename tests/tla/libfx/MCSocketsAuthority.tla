---- MODULE MCSocketsAuthority ----
\* Small constants for the authority part: two calls, so a second call can
\* meet the authority an earlier one got, with the live tool authority socket
\* filled (AuthorityOn).
EXTENDS Sockets

MCMaxCalls == 2
MCNames == {"t1", "t2"}
MCProviders == {"web"}
MCAuthorityOn == TRUE
====
