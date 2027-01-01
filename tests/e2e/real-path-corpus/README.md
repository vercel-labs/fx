# Real-path regression corpus

Fixed cases from real rendering, terminal, ACP, and session bugs that came back after their tests passed. Each case runs the built fx the way a person or an editor does, with its input cut at chosen boundaries, and checks two things:

1. **The screen.** For the TUI and `fx ask`, the bytes fx wrote are replayed through fx's own VT engine with `fx replay --cells`, which prints each row's text with the runs of cells that carry a style or a link, the cursor, and the terminal modes. For ACP, the screen is the text the client gets in `session/update`.
2. **The saved session.** The session's `log.jsonl` (no torn or superseded lines), and the session as the next fx reads it (`fx session --id <id> --json`, or `session/load` for ACP).

A case runs once per split, and a case that sets `sameAcrossSplits` must draw the same rows in every split.

## Run it

The cases run only on Linux: the drivers read process state and memory peaks from `/proc`. On another system the runner says so and exits 2; use a Linux machine or container. `--list`, `--check-map`, and `--select` work everywhere.

Build first, then run from the repository root:

```bash
zig build
bun tests/e2e/real-path-corpus/run.ts                        # every case
bun tests/e2e/real-path-corpus/run.ts --cases C01,C21        # some cases
bun tests/e2e/real-path-corpus/run.ts --changed-from origin/main   # the cases your commits cover
bun tests/e2e/real-path-corpus/run.ts --repeat 5 --jobs 4    # look for flakes
bun tests/e2e/real-path-corpus/run.ts --fx /path/to/other/fx # another build; the screen and the session are still read with this checkout's fx
bun tests/e2e/real-path-corpus/run.ts --list                 # the cases and the bugs they come from
bun tests/e2e/real-path-corpus/run.ts --check-map            # fail when a path map glob matches no file
```

A failed run keeps its folder (profile, tape, trace, stderr) and prints its path. Replay its tape with `./zig-out/bin/fx replay <folder>/screen.fxtape`.

## How a case drives fx

| Surface | Driver | Input boundaries | Screen |
| --- | --- | --- | --- |
| TUI | `lib/tui.ts`: fx in a pane of the run's own tmux server, under a shell that stays after fx exits | Each chunk is one `send-keys -H` write; the driver waits until fx's tape (`FX_RECORD_INPUT=1`) holds it before the next one, so every cut is a read boundary inside fx. Pieces of an escape sequence go in fast and must reach fx within its 30 ms escape timeout, or the run is repeated. | `FX_RECORD` tape, replayed with `fx replay --cells`. The tape ends before fx's last restore bytes, so the modes fx gives back at exit are read from tmux. |
| `fx ask` | `lib/ask.ts`: fx in a pane of the run's own tmux server; stopping that server (SIGSTOP) makes a terminal that answers late and reads nothing | Model replies sent in parts | tmux's copy of every byte fx wrote (`pipe-pane`), replayed with `fx replay --cells`, and tmux's scrollback |
| ACP | `lib/acp.ts`: `fx acp` over stdio | Model deltas and command output cut at chosen bytes | The client's text, live and after `session/load` |

Model replies come from a fake gateway (`lib/gateway.ts`): each part is its own delta, so a split can end inside an escape, a list marker, a tab run, or a grapheme. Shell commands that must wait poll a gate file the case writes (`lib/hold.ts`); a FIFO does not work, because checking it for a reader ends the reader's read.

## CI and the path map

The `real-path-corpus` job in `.github/workflows/pr.yml` runs only the cases that cover a file a pull request changes: each case lists its files in `covers`. A change to a file in `SHARED_FILES` (`lib/case.ts`), such as the corpus, its helpers, or the replay, runs every case. Every push to `main` runs every case. `--check-map` fails when a glob matches no file, so a move or a rename cannot leave a case behind.

A case of a bug that is still open on `main` sets `openBug`. It fails as expected until the fix lands, and CI leaves it out: `--select` and `--changed-from` never take it. Name it with `--cases` to run it. When the fix lands, remove `openBug` in the same pull request.

## Add a case

1. Take the scenario and the expected result from the bug report, not from the code.
2. Put the case in the file of its family under `cases/`, with its bugs, its `covers`, and its splits.
3. Check the screen and the saved session, and end a TUI case with `exitAndCheckTerminal`.
4. Show that it fails on the tree before the fix (build that commit and pass `--fx`), and that it passes five times on `main` (`--repeat 5`).
