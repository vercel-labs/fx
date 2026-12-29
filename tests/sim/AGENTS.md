# tests/sim

A story is one thing that a user does with fx. The simulator runs it on an fx with no change, in a box that the story controls, and records everything: what the model saw, fx's own log, and every byte that fx drew. Then the story checks three things:

- **Outside:** what came out, such as the files, the requests, and the saved chat.
- **Inside:** each step that fx took, in order, as a tree.
- **Screen:** every screen that fx drew, also one that was there for a millisecond.

`README.md` says how to run stories and lists every control. Why fx is tested this way: `tests/AGENTS.md`, "How fx is tested".

## When one is needed

| The change | What to write |
|---|---|
| A user can see it or change it in the terminal UI | A story for each branch |
| It waits, repeats, or runs out: minutes, hours, a retry limit | A story. Its clock is the box's own |
| It must survive a power cut, a lost disk, or a restart | A story |
| It could cost memory or work | A story with `check.cost` |
| A pure function | A unit test next to the code |
| The order of two or more actors matters | A TLA+ model first (`tests/tla/AGENTS.md`), then a story for the main path |
| `fx ask`, ACP, MCP servers, a window resize, or a bad network | `tests/e2e/`. The simulator cannot start or control these yet |

## The workflow, in order

1. **Draw the feature as a tree** before you write a story: who decides, what follows, and where it splits. Each branch is one story.
2. **Write one story for the first branch** with a tree that you expect, and run it. Where fx does something else, find out why before you change the expectation.
3. **Write a story for each other branch.** `stories/permissions.ts` is the example: a rule, the reviewer, and the person are its branches.
4. **Prove each story.** Put a small bug into fx that breaks this branch, and see the story fail for that reason (RULES V4). For a bug fix, run it on the old build.
5. **Prove that it is steady:** `--times 10` on Linux and on a Mac.
6. Take the bug out, and run every story once.

For a bug: write the story with the steps of the report first, see it fail, then fix the code.

## Write one

```ts
{
  name: 'PERM-1: the deny rule "rm *" stops "rm a.log" by itself',
  setup: { mode: "auto", settings: { permission: { bash: { "rm *": "deny" } } } },
  async run(fx, check) {
    await fx.box.run("touch /data/ws/a.log");
    fx.model.runs("rm a.log");                       // what the fake model answers
    fx.model.says("ALL DONE");
    await fx.open();
    await fx.type("Clean up.");                      // what the user does
    await fx.until("trace.prompt_finish", 1, 30);    // the turn is over
    await fx.look();                                 // reads the recording

    check.result("the file is still there", (await fx.box.run("test -e /data/ws/a.log")).code === 0);
    check.tree(`
      turn
        step 1
          chat saved
          request sent
          model answered: tool-calls
          tool shell
            permission: policy_denied
            tool ends
        step 2
          chat saved
          request sent
          model answered: stop
        turn ends
    `);
    check.screens(await fx.screens(), ["Working", "Denied", "ALL DONE"]);
  },
}
```

`check.tree` compares every turn. A step that is missing, extra, in the wrong place, or without its parent fails. `tree.ts` lists the steps that it knows, and ignores other log lines, so fx may log more. When a story needs another step, add one line there.

When fx logs nothing at a step, the tree has a gap. Add the log line to fx in the same change, and say so in the pull request.

## Keep it steady

- **Record first, check later.** Do what the user does, wait for the end of the turn, `fx.look()`, and then check. Never try to catch a short moment while it happens: `check.screens` has all of them.
- **Wait for an event, not for a text,** when both exist. A text can be on the screen before fx has finished, or saved.
- **Never wait a fixed time for work.** `fx.wait` is for time that the user lets pass.
- **`ERROR` says nothing about fx.** The run itself did not work. Fix the simulator.

## When a story breaks

It prints the tree with a mark at each difference and the log line there:

```
      tool shell
-       permission: policy_denied   <- fx did not do this
+       permission: once   <- fx did this
      log: [permission] event=permission_decision ... approval_source=auto_classifier
```

`out/<build>-<story>-<n>/` keeps the tree, every screen, fx's log, and what the model saw. CI keeps it for 3 days with the run. Read the log from the first mark on. Then fix the code, not the story.

## Replace an E2E test

An old test may go only when the stories catch every planted bug that the old test catches. Show both results in the pull request, one line for each bug. When the old test catches one more, keep it, or write the story that is missing.

## Never

- Never add a switch to `src/` for a story.
- Never change an expected tree, drop a check, or raise a cost limit to make a change pass (RULES M2). If one seems wrong, stop and ask.
- Never write a story that checks only the result: a right answer can come from a wrong path.
- Never stop a process by its name, and never write outside the box. On a Mac the box is the person's own computer.
- Never use a real model or a real network service.

## Before you finish

- Every story holds on Linux and on a Mac, or `README.md` says why not.
- `bun test ./tree.test.ts` passes when you changed `tree.ts`.
- The pull request says which branches have a story, which planted bug each new story caught, and which branches have none (RULES V8).
