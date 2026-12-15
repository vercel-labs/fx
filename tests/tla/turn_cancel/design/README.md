# Cancel a turn

How you stop a turn in fx, what fx shows you, and what you get back after a crash, for the person at the terminal and for an agent that runs subagents.

## How to use

Press Esc while a turn runs:

```text
› Find every caller of parseConfig
  ⠋ Running · grep_files parseConfig
  Esc
  Cancelling…
  Cancelled · What can fx do differently?
```

You get:
- the turn you saw stops at once, and no other turn stops;
- "Cancelling…" until the cancel is saved, then "Cancelled";
- after a crash or a `kill -9` once it said "Cancelled", that turn never starts again on `fx -c`.

### Stop a subagent's work

An agent stops one of its subagents' works with the `subagent` tool:

```json
{ "request": { "action": "stop", "agent": "reviewer" } }
```

It answers `Stopped reviewer: its turn ended.` Only that work's turn stops. A turn you typed on the reviewer's screen, and a report from the reviewer's own subagent, go on. A stop that comes before the work's turn starts makes that turn start stopped: it sends no request.

### Close a subagent

```json
{ "request": { "action": "close", "agent": "reviewer" } }
```

Every turn of the reviewer ends, and what waits for it is dropped.

### Cancel in `fx ask` and ACP

Ctrl+C in `fx ask`, or `session/cancel` in an ACP client, cancels the turn in flight the same way, and the session keeps the cancel.

### Switch sessions

`/new` or `/resume` after Esc: the new session's screen never says "Cancelled" for the old session's turn. The old session keeps the cancel.

### After a crash

```text
$ fx -c
```

- A turn that said "Cancelled" does not start again.
- A turn that said "Cancelling…" when fx died may start again, because its cancel was not saved yet.
- A turn nobody cancelled starts again where it stopped, also when an earlier turn was cancelled.

### Errors

When fx cannot save the cancel, because the disk is full or memory ran out:

```text
  Cancelling…
  Couldn't save this turn: the disk is full.
```

The line keeps saying "Cancelling…", because fx cannot promise that the turn will not start again. Once fx can save again, the next turn's first save also ends this turn, and the line then says "Cancelled".

On Linux a full disk does not stop the cancel: each session log keeps a little space past its end, and the cancel is saved there, so the line says "Cancelled". On macOS this waits for a test on APFS.

TODO: Q1 in `DESIGN.md`: after a crash on a full disk, is it fine that the session log keeps a superseded copy of the crashed turn's continuation?
