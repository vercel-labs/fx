# tests/fuzz

Fuzzing feeds random and broken bytes to the code that reads bytes from outside fx, to find crashes, hangs, and lost data. fx fuzzes at two levels.

**Inside:** one fuzz test next to one decoder in `src/`. It calls the decoder directly with millions of random byte strings, so it is fast and finds bugs inside that one function. Example: the settings decoder gets random bytes; it must return settings or refuse, and never crash or hang.

**Outside:** the release build of fx, with broken bytes fed through a real way in: a damaged session file in `~/.fx`, a broken settings file, a fake model server that sends a broken stream, broken ACP messages from a fake editor, broken replies from a fake MCP server, random terminal keys. It finds bugs in what fx does around the decoder. Example: the settings decoder correctly refuses a broken file, but fx then writes default settings over it, and the user's settings are gone. The outside check catches that, because it checks what the user gets: no crash or hang, a clear error, the broken file never rewritten, and no session lost.

A failing input is saved, and every later PR replays it.

Why fx is tested this way: `tests/AGENTS.md`, "Outside bytes: fuzz".

## When one is needed

| The change | Inside | Outside |
|---|---|---|
| A new decoder for a way in that exists, such as a new field in settings | You write one (RULES H8) | Run the one for that way in |
| A new way in: a new file fx reads, a new protocol, a new kind of server | You write one for its decoder | Stop and ask: maintainers add it before the code |
| A crash or hang on bad input | Save the input with the decoder's saved inputs | Save it with the outside saved inputs too |

A changed decoder keeps its test, and gets seeds for the new format.

Not for code that reads only fx's own data in memory.

The outside set is new and is being built. Until a way in has its outside check, write the inside test, and say in the PR that the outside check is missing (RULES V8).

## The workflow, in order

Never work blind: keep every failing input and its log.

For a new or changed decoder:

1. Write the inside test with one check from this list. Never invent another:
   - it decodes or refuses, and never crashes or hangs;
   - what it decodes encodes back the same;
   - what it writes reads back the same.
2. Add seeds: real examples of good input, and of each kind of broken input you know.
3. Register the target (see "Write one").
4. Replay the seeds and the saved inputs. They must pass.
5. Search for new failing inputs with `--fuzz`, and read the output (see "Run").
6. Run the outside check for that way in, if it exists.

For a failing input, from your search, the nightly run, or a bug report:

1. Save it in `tests/fuzz/corpus/<target>/`, and keep its log.
2. Replay it, and see it fail for the reason in the log (RULES V4).
3. Fix the code.
4. Replay it again. It must pass. Keep the input in the PR, so every later PR replays it.

## Run

```sh
zig build test                                                    # every fuzz test once, on its seeds and saved inputs
zig build fuzz -Dfuzz-target=<target>                             # replay one target's seeds and saved inputs
zig build fuzz -Dfuzz-target=<target> --fuzz=200K                 # search 200,000 new inputs
zig build fuzz -Dfuzz-target=<target> -Dfuzz-extra-input=<file>   # replay one more input, without saving it
```

Read the output. When the search finds a failure, Zig prints `error: test '...'` but still exits with 0. Without a number, `--fuzz` runs until you stop it.

CI replays every saved input on each PR, and searches each target for about 20 minutes every night.

## Write one

1. Write a `test` block that calls `std.testing.fuzz`, in the same file as the decoder it covers.
2. Pass the seeds and the saved inputs:
   `.corpus = &(@import("fuzz_seed").slices(.{ <seeds> }) ++ @import("fuzz_corpus").<target>.*)`
3. Write each seed through `fuzz_seed.slices`, never as a plain string. A saved input holds the values the test reads, in order; a test that starts with `smith.slice` reads a 4-byte length first, so a plain string loses its first 4 bytes.
4. A target whose first read is `smith.slice` names its buffer size once, as a constant, and checks its saved inputs in a test next to it:
   `try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").<target>, <buffer_bytes>);`
5. Add an entry to `tests/fuzz/targets.json`: `name`, `module`, the exact `test` name, and `iterations`, set so that one `--fuzz` round takes about 30 seconds on a developer machine.
6. Import the file in `src/fuzz_targets.zig`.

Two exceptions:

- The session manager imports nothing from fx. Its targets keep their seeds as files in `tests/fuzz/corpus/<target>/`, pass `.corpus = &(.{""} ++ @import("build_options").fuzz_corpus_<target>.*)`, and use `testing_corpus.expectSavedSlicesWithin`.
- The MCP engine in `src/mcp/` imports only the standard library. Its targets live in `src/core/mcp_host/wire_tests.zig`.

`scripts/tests/test_fuzz_nightly.py` fails when an entry names a test that does not exist or that `zig build fuzz` cannot reach.

## Never

- Never weaken a target's check, cut its iterations, or delete a saved input (RULES M2).
- Never invent a check outside the list in "The workflow, in order".
- Never write a seed as a plain string (see "Write one").
- Never judge a search by its exit code. Read the output.
- Never add or change an outside check. Maintainers own them (RULES M2); if one seems wrong, stop and ask.
- Never put personal data or credentials in a seed or a saved input. They are public.

## Before you finish

- Replay every target you added or changed, then search it for at least one round (`--fuzz=<its iterations>`), and read the output.
- Run `zig build test`, so every saved input replays.
- In the PR, show: which targets ran and how many inputs each search tried; each failing input you saved, with its log, failing before the fix and passing after; and whether the outside check for that way in ran, or is still missing (RULES V8).
