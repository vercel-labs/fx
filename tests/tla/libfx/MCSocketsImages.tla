---- MODULE MCSocketsImages ----
\* Small constants for the images part: one call, so the socket part stays
\* small, with the images part on (ImagesOn). MCTrue turns on the engine's own
\* snapshot reads for sockets-images-today.cfg.
EXTENDS Sockets

MCMaxCalls == 1
MCNames == {"t1", "t2"}
MCProviders == {"web"}
MCImagesOn == TRUE
MCTrue == TRUE
====
