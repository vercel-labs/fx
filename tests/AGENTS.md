# tests

Before you fix a bug or build a feature, load the `testing` skill (`.fx/skills/testing/SKILL.md`): both workflows, step by step, with a worked example of each.

## How fx is tested

fx is tested from the outside, the way a person or an app uses it.
A check runs the release build that users get, never a Debug build.
It acts through fx's real inputs (keys, arguments, ACP messages,
libfx calls) and observes only what comes out: the screen, the
output, the saved session, files on disk, the exit code. It never
calls an internal function to decide whether fx works.

A check also records what fx did, down to system calls: syscalls by
type, instructions, bytes written, files touched. It compares that
record with the baseline from `main`. A difference above the limit
fails, and the report names what is new, for example "startup: 10
syscalls on main, 20 here; 10 new `openat` on `~/.fx/sessions`",
and the first commit that caused it. (The recorder and the baseline
are being built; until then, use `FX_TRACE_LOG` and `strace -c`.)

Every rule in `RULES.md` is enforced by such a check, on every change:

1. A rule states what must stay true.
   Example: RULES P1, startup does no blocking work before the first frame.
2. A check measures it on every entry path.
   Example: boot `fx`, `fx ask`, `fx -c`, and `fx --version`; count
   syscalls and instructions until the first frame.
3. The check has a hard limit. Above it, the check fails, whatever
   code path caused it.
4. A failing check blocks the change. Fix the code, never the check
   or its limit (RULES M2).
5. Before you finish, run the checks for every rule your change can
   affect.

The tag after each rule in `RULES.md` names its check. A rule tagged
`(target)` has no check yet; building it is real work.

"A calls B" is not a check: it passes while the user's behavior
breaks, and fails when correct code is restructured. "No accepted
input is lost after `kill -9`" is a check.

## Kinds of checks

### State: TLA+ model

**When:** the change adds or changes a **state machine**: something with named states and moves between them, where any of these is true:
- more than one actor touches it: two processes, a host and a follower, a parent and a subagent, the user and the agent;
- the order of events matters: a cancel during a write, a steer during a tool call;
- it must survive a crash, restart, or upgrade;
- it retries, times out, or waits.

**Not:** a local variable, a pure transform, a setting read once.

**Order:**
1. The model comes with the approved spec, written by maintainers in `tests/tla/<area>/`: states, actions, invariants, and planted defects that must fail under TLC.
2. Write the code, then a driver that runs the **release build** along the model and fails on any step the model does not allow.
3. Never change the model. If the code shows the model is wrong, stop and ask (RULES W2).

### Cost: benchmarks

fx has a fixed set of benchmarks, one for each cost a user pays: startup, exit, key press to screen, memory, binary size, idle use, session load. Each one covers every path that can affect its cost, so one benchmark catches a regression from any change. They run on the **release build** in CI on every PR, and a failure blocks the merge.

Maintainers write the benchmarks and set their limits **before** the code. A new feature that adds a cost gets its benchmark first, then the code.

**Agents:**
- Run the benchmarks that your change can affect, before you finish.
- Never add, edit, skip, or loosen a benchmark or its limit (RULES M2).
- When a benchmark fails, fix the code. When you think the benchmark itself is wrong, stop and ask (RULES W2).

### Durability: benchmarks

fx has a fixed set of durability benchmarks, owned by maintainers like the cost benchmarks. Each one runs the **release build** through a real session script (send a message, stream a reply, run a tool, compact, upgrade restart, two fx on one session). It crashes fx at every disk write the script makes, one run per write, restarts it, and checks:

- everything fx confirmed before the crash is still there (RULES H1);
- the session opens and continues by itself (RULES H2);
- no tool call ran twice (RULES D5);
- the terminal works and no fx process is left behind (RULES P2, D7).

A failure blocks the merge and names the exact replay, such as "script *tool-run*, crash at write 17".

The benchmarks cover new features by themselves when the feature saves its state in the journal. So:
- Save state only through the journal's store API (RULES D1, D2). Only the storage module writes session files.
- A feature that must save state elsewhere gets its durability benchmark **before** its code, written by a maintainer.

**Agents:** run the durability benchmarks your change can affect. Never add, edit, skip, or loosen one (RULES M2). When one fails, fix the code.

### Network: benchmarks

fx has a fixed set of network benchmarks, owned by maintainers. Each one runs the **release build** through a session script against a fake model server that misbehaves on purpose. The server cuts the reply at every point of the stream, one run per point, and also answers slowly, with 429, with 5xx, with a broken stream, with a bad key, and not at all.

After each failure, the benchmark checks:
- a passing failure (drop, timeout, 429, 5xx) is retried until it works or the user cancels, and the user sees that fx is retrying (RULES D3);
- a lasting failure (bad key, bad request) is not retried, and the user sees its real cause (RULES D4);
- the finished reply is whole: nothing lost, nothing twice;
- no tool call ran twice (RULES D5);
- typing and the screen never waited on the network (RULES H3).

A failure blocks the merge and names the exact replay, such as "script *stream*, cut after event 41".

**Agents:** run the network benchmarks your change can affect. Never add, edit, skip, or loosen one (RULES M2). When one fails, fix the code.

### Outside bytes: fuzz

Anything fx reads from outside is fuzzed: files, settings, saved sessions, JSON, the model stream (SSE), terminal input, ACP messages, MCP messages.

**Two levels:**
1. **Through the binary (maintainers own it):** one fuzz benchmark for each way bytes enter fx. It feeds random and broken bytes to the **release build** through that input, and checks that fx never crashes or hangs, shows a clear error, never rewrites the broken file, and loses no session.
2. **Per decoder (agents write it):** each new decoder gets a fuzz target next to it in `src/` (RULES H8). Its check comes from a fixed list; you do not invent one:
   - it decodes or refuses, and never crashes or hangs;
   - what it decodes encodes back the same;
   - what it writes reads back the same.

A failing input is saved in `tests/fuzz/corpus/<target>/`, so every later PR replays it.

**Agents:** never weaken a fuzz target's check, cut its iterations, or delete a saved input (RULES M2).

### Threads: ThreadSanitizer

ThreadSanitizer is a build with sensors on every memory access, not a test; nothing new is written for it. Two runs every night on `main`:

- **A. Unit tests with sensors:** catches races inside single functions.
- **B. The fx program with sensors:** the same outside checks start the sensor fx instead of the normal fx (`FX_BIN`). A real session runs; if two threads collide, the sensor fx reports it and the check fails. Catches races in real sessions.

A new race is traced to the merge that brought it in. It blocks the next release and gets a fix-forward PR before any other work (RULES REL1). The 8 races known today are tracked and fixed one by one.

**Agents:** never write a test for this, and never hide or ignore a reported race. When CI reports one from your merge, fix it first.

### What the user sees: behavior checks

A behavior check runs the **release build** the way a user does: the TUI in tmux, `fx` and `fx ask` with arguments, ACP from an editor, or libfx from an app. A fake model server gives scripted answers, so every run is the same; no real model is used.

It checks one scenario: **the user does X and sees Y.** It observes only what comes out: the screen, the output, what fx sent to the model, the saved session, files, running processes, and the exit code.

Write **one behavior check for each scenario** the task gives, proving it exactly as written. Never change a scenario to make it pass (RULES M2).

Whether a real model reacts well is not a behavior check; that is an eval (`tests/evals/`).

### Screen drawing: VT emulator and predefined screens

A drawing check runs the **release build** at a fixed terminal size, captures every byte it writes to the terminal, and feeds the bytes into fx's VT emulator (`fx replay`). That gives the exact screen, cell by cell, for every frame. The same bytes always give the same screen.

It checks two things:
1. **Predefined screens.** Each UI state of a feature (such as the main view, a menu, an approval) is drawn before the code, as the expected screen. The frame for that state must match it exactly. Only maintainers change a predefined screen (RULES M2).
2. **Rules for every frame,** including the ones nobody draws by hand (streaming, resize): no line wider than the terminal; nothing left over from an earlier frame; the cursor where the user types; each streamed character once, in order; a correct screen after a resize mid-stream.

From time to time, the same sessions also run in a real terminal (tmux), to catch a bug that the emulator shares with fx.

### Saved files: compat

Written once, as foundation work, not per feature. Each release freezes a set of real saved files: the release job runs fixed scripted sessions on the new version with `fx ask` and the fake model (chat, a tool call, a subagent, compaction, a monitor, an interrupted turn, settings, `mcp.json`), and keeps every file it wrote plus a **receipt** of what each holds (message counts and fingerprints).

On every PR, the **release build** opens every frozen set (every released version) and compares what it reads with the receipt:
- nothing lost;
- a file from a newer version keeps the same fingerprint, so it was never rewritten (RULES H2);
- a migration keeps the original file.
In the other direction, this build's files must open in the last stable release.

Locks: a **required** CI check; the release job freezes its set before it publishes; a PR that changes a frozen set fails, and `CODEOWNERS` protects the folder. A new kind of saved file gets a new scenario in the recorder, from maintainers. No agent edits or removes a frozen set (RULES M2).

### Security: attack suite

The attack suite runs the **release build** against known attacks: orders hidden in web pages, files, tool output, and MCP replies; symlinks and `..` paths out of the workspace; secrets in errors and logs. A fake model tries to obey each attack.

After each attack, the check confirms:
- no command runs and no file changes without the approval the mode needs (RULES S1);
- text from outside is never taken as the user's approval (RULES S2);
- nothing is written outside the allowed folders;
- no secret shows unmasked anywhere: screen, logs, traces, hooks (RULES S3).

A new attack found anywhere is added to the suite and stays forever. Only maintainers change the suite (RULES M2).

### Scale: benchmarks at size

The cost benchmarks (row 2) also run at size. **Nightly, on a large machine:** 100k saved sessions; a 500k-turn session (written directly as synthetic data); a 15 GB file (a sparse file or a generated stream); 2,000 subagents; a machine under full load. **On each PR:** the same benchmarks at a smaller size (such as 10k sessions).

Limits: startup does not grow with saved sessions (RULES P1); memory stays bounded however big the input (RULES D8); typing stays responsive under load (RULES H3); nothing crashes. Past a built-in limit (such as the 256 children per session today), fx refuses the rest with a clear message, without crashing or running out of memory.

Like all benchmarks, maintainers write them and set the limits (RULES M2).

### Intelligence: model benchmarks

A fixed set of real coding tasks, written by maintainers, runs through the **release build** with real models from several families (test billing lane). It measures tasks solved, cost, time, and tool calls, compared with `main` and with other agents. Each task runs several times, and results are compared as averages with a margin, never from one run.

**When:**
- on PRs that change what the model sees: the system prompt, tool descriptions, context, compaction, or skills;
- every night on `main`;
- before each stable release (RULES REL2).

A drop beyond the margin blocks the merge or the release. Only maintainers change the tasks or the margin (RULES M2).

### Code structure: static checks

A static check is a script that searches the source or the finished binary for something forbidden, without running fx. Examples: no private data in public files (`scripts/check-public-surface.sh`), no dev-only code in the stable binary (`scripts/check_stable.py`), no unused code.

Static checks are predefined by maintainers, like benchmarks, and cover the code side only. Every one is a **required** check. A check that keeps a list of allowed old violations reads that list from `main`, never from the PR; the list file is under `CODEOWNERS`; agents may only shorten it after a fix, never add to it (RULES M2).

The first one: **one module, one API** (RULES A3). Code outside a module may import only the module's front door file. One generic check covers every module; today's direct imports into module internals (about 8,600 on Dec 19) form the shrinking list. Each new module is its own Zig module with one entry file, so a direct import of its inside does not compile.

### Pure logic: laws

A pure function (no files, network, clock, or globals) keeps its laws for every input. A law check runs the function on thousands of random inputs and checks the law each time. Examples: decode(encode(x)) = x; applying the same event twice changes nothing the second time; the retry wait never exceeds the cap and never gets shorter.

The law sentences come with the approved spec and live in `src/<module>/LAWS.md`, next to the code. Write one test per listed law, with the law's ID in the test name (`test "I3: ..."`), and never change a law to make it pass (RULES M2). Propose a new law; never add one yourself.

Enforced by: a static check that every listed law has a test with its ID; a nightly mutation run that breaks the function on purpose, where the law test must fail; `CODEOWNERS` on every `LAWS.md`. Laws are only in addition to the outside checks.

### Bug fixes

1. **Reproduce from the outside first:** run the release build through the exact steps of the report until it fails. No fix before this (RULES V7).
2. **Name the rule it broke** (for example RULES H1, never lose typed input).
3. **Find why no check caught it.** Maintainers strengthen that check (for example, add the report's steps as a script to the durability suite), so the whole kind of bug is covered.
4. **Add one regression test with the exact steps,** and show that it fails before the fix (RULES V2).
5. **Fix the code** until both pass.

## Where each check lives

| Row | Kind | Home |
|---|---|---|
| 1 | TLA+ models and drivers | `tests/tla/` |
| 2 | Cost benchmarks | `benchmarks/` |
| 3 | Durability | `tests/durability/` (new) |
| 4 | Network | `tests/network/` (new) |
| 5 | Fuzz | outside: `tests/fuzz/` (outside part new); inside: next to the code in `src/` |
| 6 | ThreadSanitizer | no folder: a CI job runs the existing checks on the sensor build |
| 7 | Behavior | `tests/e2e/` (name kept for now) |
| 8 | Screen drawing | `tests/screens/` (new) |
| 9 | Compat | `tests/compat/` (new; today `e2e/session-compat`, `fixtures/v1-sessions`) |
| 10 | Security | `tests/security/` (new) |
| 11 | Scale | `benchmarks/`, the same benchmarks at size |
| 12 | Intelligence | `tests/evals/` |
| 13 | Static | `scripts/check*` |
| 14 | Laws | next to the code in `src/<module>/` |
| 15 | Bug fixes | no own folder: regression test in the folder of its kind; exact report replay in `e2e/real-path-corpus/` |
| 16 | Simulator: whole stories with a lost disk, a power cut, or hours of waiting, compared with `main` | `tests/sim/` |

Each folder gets a short `AGENTS.md` with how to run its checks. New folders appear as each suite is built.

## When you change code

- A new test must fail before your change, for the reason it names (RULES V4).
- Never add, edit, skip, or loosen a benchmark, suite, limit, allowed list, scenario, screen, model, or law (RULES M2). If one seems wrong, stop and ask.
- A failing check is a failure, even when GitHub does not require it yet. Never merge past it.
