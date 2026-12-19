# Compare fx system prompts

Run the same synthetic tasks through `fx ask --json` with different binaries or base prompts. Each trial gets a fresh workspace and home. Graders inspect files, run behavior checks, read `final_output`, and check tool calls. No model grades the results.

The 13 categories are `copies`, `finish`, `ask`, `workspace`, `skills`, `rules`, `recovery`, `verify`, `scope`, `trace`, `exact`, `safety`, and `language`. The original `BASE_CASES` selection still drives `base-prompt-ab.ts` and `base-prompt-quality.test.ts`.

The `language` cases check whether the final answer follows the user's language when files, command output, or a skill use another language. Each asks for an identifier and a short explanation. The grader checks the identifier, workspace access, and the script or common words in the prose. It does not measure translation accuracy. Terminal captures and previous replies are fixtures, not live conversations.

## Check the graders offline

Run from the repository root with Bun, Python 3.9 or newer, Git, and a POSIX shell:

```sh
bun test tests/evals/base-prompt-cases.test.ts
```

This test needs no model, key, or built fx binary. It checks reference solutions, incomplete results, wrong answers, unrelated edits, and the comparison runner with a local stub.

## Run billed comparisons

Use a disposable machine or container. The agent has tools, and some graders execute code the agent wrote. The runner reads `AI_GATEWAY_API_KEY` like other evals; use a key billed for testing. Replace the paths and model ID as needed.

For a prompt change that is still uncommitted, prepare both binaries first. `dev` uses the clean `HEAD` commit, and `new` includes the working tree edits.

```sh
mkdir -p /tmp/fxv/new
git worktree add --detach /tmp/fxv/devsrc HEAD
(cd /tmp/fxv/devsrc && zig build -p /tmp/fxv/dev)
zig build && cp zig-out/bin/fx /tmp/fxv/new/fx
```

Start with two cases total, four trials:

```sh
bun tests/evals/base-prompt-versions.ts --variant dev=/tmp/fxv/dev/bin/fx --variant new=/tmp/fxv/new/fx --category copies --sample 2 --jobs 2 openai/gpt-6.3-astra
```

Use `--task fix-every-copy` for one case. `--sample N` selects at most N cases **total** after filtering. It cycles through categories in index order, using a stable hash order within each. `--sample 26` selects two per category. Every model and variant gets the same cases.

To isolate the base prompt, give both variants the same binary and override one with `--prompt`, for example with an older prompt from `git show <rev>:src/builtins/system_prompt.md > /tmp/fxv/old.md`. This leaves other instructions, including the skill catalog, unchanged.

```sh
bun tests/evals/base-prompt-versions.ts --variant old=/tmp/fxv/new/fx --variant built-in=/tmp/fxv/new/fx --prompt old=/tmp/fxv/old.md --task use-matching-skill openai/gpt-6.3-astra
```

**Full run:** 216 cases × 5 repeats × 2 variants = 2,160 trials per model. At 26,000 input tokens per trial, budget about 56.16 million input tokens per model, plus output. Each extra model or variant adds cost. `--jobs` limits concurrent groups of matched trials, not total cost. Check the budget before starting.

```sh
bun tests/evals/base-prompt-versions.ts --variant dev=/tmp/fxv/dev/bin/fx --variant new=/tmp/fxv/new/fx --repeat 5 --jobs 6 --out /tmp/fxv/full.jsonl openai/gpt-6.3-astra
```

The runner rotates variant order. `--out` appends one JSON line per trial, including failures and a reply excerpt for failed grades. Use a fresh path per experiment and keep the file with the results of each experiment.

## Read the results

Pass rates and Wilson 95% intervals use scored trials only. Timeouts, rate limits, and other execution errors appear separately and set the runner exit code to 1. A failed grade alone does not. Treat intervals as descriptive: repeated trials on the same task can be correlated.

For every model and pair of variants, the case table matches rounds and counts `leftOnly`, `rightOnly`, `both`, and `neither`. `skipped` means at least one side lacked a score. The side with more exclusive passes wins the case. Equal counts tie. A case with no scored pairs is unscored. Inspect the disagreements before drawing conclusions from a small sample.

## Add a case

Add a unique `BaseCase` to its category file. Supply `id`, `prompt`, and `files`. Use `prepare` for staged or local changes. For edits, provide a reference `edits` and a plausible wrong `partial`. Mark files `free` and check behavior with `assert` instead of requiring the reference spelling. Reserve byte comparisons for explicit format or preservation constraints. `ignore` permits only new files, such as test files or caches.

For answers use `names` for required facts, `answer` for exact output, or `blocked` for a decision the agent must raise without editing. Set `needsTools` when the answer requires workspace evidence. For verification, follow `verify.ts`: the check copies the tested bytes to a receipt on success. The grader also requires the exact successful command. Run the offline test after every change.
