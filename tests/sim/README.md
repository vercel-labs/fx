# Simulator

Runs fx, with no change, in a small virtual machine, and checks what came out and how fx got there. The host controls the machine: its memory, disk, power, clock, and network. A fake model and a fake sign-in run inside it, so no request leaves the machine.

## Run it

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
| Memory and disk size | `setup: { memoryMb: 512, diskMb: 64 }` |
| Pull out the disk | `fx.box.unplugDisk()` |
| Power cut, then start again | `fx.cutPower()` |
| Clock | `fx.wait(600)`. Waits jump, about 500 times faster than real time. |
| Env and settings | `setup: { env, settings, mode }` |
| Sign-in | `setup: { login: true }` gives fx a fake Vercel login with two teams |
| Model | `fx.model.says(text, seconds)`, `fx.model.runs(command)`, `fx.model.calls(tool, input)`, `fx.model.subagentSays(text)` |
| Keys and screen | `fx.type(text)`, `fx.press(key)`, `fx.shows(pattern)`, `fx.screen()` |
| What happened | `fx.look()`, then `fx.count("trace.armed")` or `fx.all("model.ping")` |

A new control is often one QEMU option or one QEMU command in `box.ts`.

## Compare two versions

`check.cost("peak memory in MB", value, 8)` keeps a number, and lets it grow 8% at most. With `--against`, only a new problem counts: a story that holds on that version, or a cost that grew more than its limit.

```sh
bun run.ts --fx main,pr --against main
```

```
New problems:

pr: work for each step in ms grew 12.5%
```

The machine counts work in CPU instructions, so the number does not change with the speed of the host.

The exit code is 0 with no new problem, 1 with one, and 2 when a run did not work. `.github/workflows/simulator.yml` does this for each pull request that changes fx, and only reports.

## What it does not do

- It runs Linux. How macOS keeps freed memory, and the keychain, need a Mac.
- It does not control the order of fx's threads. Use `--times 20`, and TLA+ for every order.
- Heavy work is about 40 times slower in the machine than on the host.
