# Simulator

Runs fx, with no change, in a box, and checks what came out and how fx got there. A story controls the box: its disk, power, and clock. A fake model and a fake sign-in run inside it, so no request leaves the box.

| | Linux | macOS |
|---|---|---|
| The box | A small virtual machine (QEMU) | A folder on this Mac, with a disk image, a tmux server, a port, and a clock of its own |
| Code | `box.ts`, `image/` | `mac/` |
| Memory limit | Yes | No |

The stories are the same on both.

## Run it on Linux

It needs Ubuntu 24.04 or later on x86_64, `sudo`, and Bun.

```sh
cd tests/sim
bash image/build.sh        # once: Linux, tmux, git, and the latest fx release
bun run.ts                 # every story
bun run.ts WARM            # the stories whose name starts with WARM
```

To test your own fx, put a Linux build in `builds/<name>.gz`, run `image/build.sh` again, and name it:

```sh
gzip -c zig-out/bin/fx > builds/mine.gz
bash image/build.sh
bun run.ts --fx mine
```

```
mine  PERM-4: the reviewer stops a command, and confirms it  BROKEN  (3 s)
  result  ok      files left: a.log b.log keep.txt
  way     ok      fx did each step, in order
  way     BROKEN  fx asked the reviewer 1 times, and should 2 times
  screen  ok      of 22 screens, some show Working, then Held rm a.log b.log, then ALL DONE
  kept    out/mine-PERM-4-3: tree.txt, screens.txt, log.txt, model.txt
```

| Word | Meaning |
|---|---|
| `holds` | Every check passed |
| `BROKEN` | A check failed, so fx did something wrong |
| `ERROR` | The run did not work, so it says nothing about fx |

## Run it on a Mac

It needs an Apple silicon Mac with the command line tools, tmux, and Bun. Put a Mac build of fx in `builds/mac/<name>.gz`:

```sh
cd tests/sim
mkdir -p builds/mac && gzip -c ../../zig-out/bin/fx > builds/mac/mine.gz
bun run.ts --fx mine --jobs 3
```

There is no virtual machine. dyld loads `mac/clock.c` before fx, and it stands between fx and the five system functions that fx uses for time. macOS ignores it for an fx with the hardened runtime, so a signed release cannot run here.

The clock moves in small steps, and only while every thread of fx and of the fake model waits for something other than the disk. It never passes the end of a long wait. So a slow or busy Mac makes a run longer, but nothing late.

The box removes its folder and its disk at the end, and stops only the processes that it started. When fx crashes, macOS also saves a report in `~/Library/Logs/DiagnosticReports`.

`SAVE-1` is broken on a Mac: fx saves with a plain `fsync`, which macOS does not keep in a power cut. That is decision D3 in `tests/tla/session_manager/system-design.md`. `WAIT-7` is broken on a Mac for the same reason: after the power cut the saved session is gone, so `fx -c` has nothing to resume.

## Write a story

A story is one entry in a file in `stories/`:

```ts
{
  name: "WARM-3: a model change stops the ping",
  async run(fx, check) {
    fx.model.says("FIRST ANSWER");
    fx.model.says("SECOND ANSWER");
    await fx.open();
    await fx.type("one");
    await fx.shows("FIRST ANSWER");
    await fx.type("/model anthropic/claude-sonnet-5.5");
    await fx.shows("medium"); // fx asks for the effort too
    await fx.press("Enter");
    await fx.wait(600); // 10 minutes in the machine, about 1 second here
    await fx.type("two");
    await fx.shows("SECOND ANSWER");
    await fx.look();
    check.result("no ping after the change", fx.count("model.ping") === 0);
    check.way("the new model got the request", fx.all("model.request")[1]!.data.model.includes("sonnet"));
  },
}
```

A story checks both the result and the way: a right answer can come from a wrong path. Check what fx did, such as the memory it used, and not only a word in its log. `AGENTS.md` says when a story is needed, and how to prove one.

| Check | What it checks |
|---|---|
| `check.result(text, ok)` | What came out |
| `check.way(text, ok)` | How fx got there |
| `check.tree(expected)` | Each step of each turn, in order, with its parent |
| `check.screens(await fx.screens(), texts)` | These texts were drawn, in this order |
| `check.cost(name, value, limit)` | A number that may grow only `limit` percent |

`fx.piece("Denied")` gives the row, the column, and the color of a text on the last screen.

After every story, the simulator also checks that fx did not crash.

When a story breaks, `out/` keeps its tree, every screen, fx's log, and what the model saw, until the next run.

| Control | How |
|---|---|
| Memory (Linux only) and disk size | `setup: { memoryMb: 512, diskMb: 64 }` |
| Pull out the disk | `fx.box.unplugDisk()` |
| Power cut, then start again | `fx.cutPower()` |
| Clock | `fx.wait(600)`. Waits jump on Linux, and run 100 times faster on a Mac. |
| Env and settings | `setup: { env, settings, mode }` |
| Sign-in | `setup: { login: true }` gives fx a fake Vercel login with two teams |
| Reviewer of auto mode | It allows every command. `setup: { reviewerQuotes: "rm a.log" }` stops one, with that part of it as proof |
| Model | `fx.model.says(text, seconds)`, `fx.model.runs(command)`, `fx.model.calls(tool, input)`, `fx.model.subagentSays(text)`, `fx.model.subagentCalls(tool, input)`, `fx.model.refuses(status, body, chat)`, `fx.model.filters(count, chat)`, `fx.model.models(ids)` |
| Keys and screen | `fx.type(text)`, `fx.press(key)`, `fx.shows(pattern)`, `fx.screen()` |
| What happened | `fx.look()`, then `fx.count("trace.armed")` or `fx.all("model.ping")` |

`fx.model.refuses` answers the next request from `chat` (`"main"`, the default, or `"subagent"`) with that HTTP status and JSON body, instead of a reply, as a provider refuses a request. `fx.model.filters(count, chat)` answers the next `count` requests from `chat` (`"subagent"` by default) with the content filter's finish reason instead of a reply. `fx.model.models` sets the list the gateway's `/models` returns; each id is listed without effort or speed options, so picking one in the model picker needs no second choice, and each entry may also be `{ id, contextWindow, maxTokens, tags }`. `says`, `runs`, and `calls` also accept an optional `{ inputTokens, encryptedReasoningBytes }` object. Under `setup: { login: true }`, a refused request makes fx try to refresh its fake login, and the fake issuer answers `invalid_grant`, so a 401 request waits for a sign-in. The fake issuer also gives sign-in a device code (`TEST-CODE`) and keeps it pending, so a sign-in opened from a card shows its code until Esc closes it, and an expired sign-in opens that sign-in itself before its card shows.

A new control is often one QEMU option or one QEMU command in `box.ts`. Give it to `mac/box.ts` too, or say in this file that a Mac has none.

## Compare two versions

`check.cost("peak memory in MB", value, 8)` keeps a number, and lets it grow 8% at most. With `--against`, only a new problem counts: a story that holds on that version, or a cost that grew more than its limit.

```sh
bun run.ts --fx main,pr --against main
```

```
New problems:

pr: work for each step in ms grew 12.5%
```

Both boxes count work in CPU instructions, so the number does not change with the speed of the host. Never compare a number from Linux with one from a Mac. A virtual Mac, as in CI, counts no instructions, so it reports only the memory.

The exit code is 0 with no new problem, 1 with one, and 2 when a run did not work. `.github/workflows/simulator.yml` does this on Linux for each pull request that changes fx, and on a Mac when `pr.yml` made a Mac build for it. It only reports.

## What it does not do

- It does not use the keychain.
- It does not control the order of fx's threads. Use `--times 20`, and TLA+ for every order.
- Heavy work is about 40 times slower in the Linux box than on the host.
