---- MODULE MCSocketsRender ----
\* Small constants for the render part: one call, so the socket part stays
\* small, with the render part on (RenderOn). MCTrue turns on the engine's own
\* render for sockets-render-today.cfg.
EXTENDS Sockets

MCMaxCalls == 1
MCNames == {"t1", "t2"}
MCProviders == {"web"}
MCRenderOn == TRUE
MCTrue == TRUE
====
