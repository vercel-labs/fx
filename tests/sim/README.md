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
mine  PERM-2: the deny rule "rm *" stops "rm *.log" by itself  BROKEN  (10 s)
  result  BROKEN  files left: keep.txt
  way     BROKEN  the rule stopped it
  way     BROKEN  fx did not ask the reviewer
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

The clock moves in small steps, and only while fx and the fake model are idle. It never passes the end of a long wait. So a slow or busy Mac makes a run longer, but nothing late.

The box removes its folder and its disk at the end, and stops only the processes that it started. When fx crashes, macOS also saves a report in `~/Library/Logs/DiagnosticReports`.

`SAVE-1` is broken on a Mac: fx saves with a plain `fsync`, which macOS does not keep in a power cut. That is decision D3 in `tests/tla/session_manager/system-design.md`.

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

A story checks both the result and the way: a right answer can come from a wrong path. Check what fx did, such as the memory it used, and not only a word in its log.

After every story, the simulator also checks that fx did not crash.

| Control | How |
|---|---|
| Memory (Linux only) and disk size | `setup: { memoryMb: 512, diskMb: 64 }` |
| Pull out the disk | `fx.box.unplugDisk()` |
| Power cut, then start again | `fx.cutPower()` |
| Clock | `fx.wait(600)`. Waits jump on Linux, and run 100 times faster on a Mac. |
| Env and settings | `setup: { env, settings, mode }` |
| Sign-in | `setup: { login: true }` gives fx a fake Vercel login with two teams |
| Model | `fx.model.says(text, seconds)`, `fx.model.runs(command)`, `fx.model.calls(tool, input)`, `fx.model.subagentSays(text)` |
| Keys and screen | `fx.type(text)`, `fx.press(key)`, `fx.shows(pattern)`, `fx.screen()` |
| What happened | `fx.look()`, then `fx.count("trace.armed")` or `fx.all("model.ping")` |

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
