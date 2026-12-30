# Worked example: a new feature

**Request:** "Decide whether a shell command from the agent may run: a deny rule first, then the automatic reviewer, or the person in ask mode."

fx already has this feature. The example walks through it as if it were new. The stories, defects, and results are real: `tests/sim/stories/permissions.ts`.

## 1. Specify

Acceptance criteria, each one observable from outside:

- A command that matches a deny rule never runs, and nobody is asked.
- In auto mode with no rule, a reviewer decides. A second review confirms its "no" before fx holds the command.
- In ask mode, the person decides.
- The transcript says what happened to the command: `Ran`, `Denied`, `Held`, or `Cancelled`.

**Gate:** the settings, the prompt, and these words are product surface, so a maintainer approves them (RULES W1).

## 2. Map the decision tree

```
shell command
├─ a deny rule matches ──────────────────► Denied, turn goes on     PERM-1
└─ no rule
   ├─ auto mode: reviewer
   │  ├─ clear ──────────────────────────► Ran                      PERM-3
   │  ├─ caution, confirmed ─────────────► Held, turn goes on       PERM-4
   │  ├─ caution, second review clears ──► Ran                      no story
   │  └─ reviewer unavailable ───────────► not run without a clear  no story
   └─ ask mode: person
      ├─ yes ────────────────────────────► Ran                      PERM-5
      ├─ yes, and do not ask again ──────► Ran, and saves a grant   no story
      ├─ Esc ────────────────────────────► Cancelled, turn ends     PERM-6
      └─ no ─────────────────────────────► Denied, turn goes on     PERM-7
```

Write down the branches without a story too. They go into the PR as coverage gaps.

**Gate:** each branch has three expectations. For PERM-4:

| Outside | Inside | Screen |
|---|---|---|
| Both files are still there | `permission: deny`, no `tool starts`, exactly 2 reviews | `Held rm a.log b.log · safety caution` |

## 3. Model

The rule and the person need no model: one actor, one decision. The reviewer does: it retries, times out, and can be cancelled. Its wait is `tests/tla/auto_classifier/ReviewWait.tla`, with planted defects such as `review-wait-mutation-runs-unavailable.cfg`.

## 4. Write acceptance tests

One story per branch. When branches differ only in data, share the body, so no branch gets weaker checks than another:

```ts
branch("PERM-4: the reviewer stops a command, and confirms it", {
  command: "rm a.log b.log",
  setup: { mode: "auto", reviewerQuotes: "rm a.log b.log" },
  decision: "deny", runs: false, reviews: 2,
  screens: ["Working", "Held rm a.log b.log · safety caution", "ALL DONE"],
}),
```

The shared body asserts all three views: `check.result` on the files, `check.tree` on the steps, `check.screens` on what was drawn.

**Gate: RED.** A branch that allows the command can pass its result check before the feature exists, because the command simply runs. The tree and the review count must be what fails.

## 5. Implement, bottom-up

The functions inside get unit tests as you write them, such as `a caution holds only with a named harm and evidence from its source` and `a proven caution holds only when a second review confirms it` in `src/core/permissions/auto_classifier.zig`.

**Gate: GREEN** for the unit tests, then for the stories.

## 6. Mutation check

One defect per branch, in a scratch worktree that is never committed:

| Planted defect | Caught by | Check that failed |
|---|---|---|
| "No" from the person counts as "yes" | PERM-7 | result, tree, screen |
| the same defect, after Esc | PERM-6 | tree only |
| "Yes" from the person counts as "no" | PERM-5 | result, tree, screen |
| The reviewer's caution is ignored | PERM-4 | result, tree, screen |
| The reviewer is never asked | PERM-3, and PERM-4 | review count only in PERM-3 |
| The first caution is not confirmed | PERM-4 | review count only |
| The transcript says `Ran` for a denied command | PERM-1 | screen only |

Read the last column. In four of the seven rows the files are as expected, so a test that asserts only the outcome passes with the defect in place.

The check also found a missing branch. The first version of these stories had only Esc for "no". The defect in row 1 deleted the files, and nothing but the tree of PERM-6 noticed. Esc and "No" are two branches, so PERM-7 was added.

**Gate:** the story of each branch catches its defect, and the build with no defect passes. If a defect survives, or only a neighbor catches it, a story is too weak or a branch is missing. Strengthen the stories. Do not drop the defect.

## 7. Regression pass

```sh
bun run.ts PERM --fx mine --times 10
bun run.ts --fx main,mine --against main
```

## The PR

```
Spec: deny rule, then the reviewer in auto mode, or the person in ask mode.
Branches with a story: deny rule, reviewer clear, reviewer caution, person yes,
no, and Esc.
Defects: 6 planted, 6 caught. 2 of them never change a file.
Stability: each story 10 of 10 on Linux and macOS.
Not covered: a second review that clears, an unavailable reviewer, "do not ask
again". The simulator does not drive fx ask and ACP.
```
