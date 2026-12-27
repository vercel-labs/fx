# tests/sim

Read `README.md` for how to run and write a story.

- A story runs an fx that has no change for it. Never add a switch to `src/` for a story.
- A new story must fail on the old code or on a planted defect (RULES V4). Say which one in the pull request.
- Check the result and the way. Name only the steps that matter, so fx may change the others.
- `ERROR` is a fault of the run, not of fx. Fix the simulator; never count it as a found bug.
- Never raise a cost limit, or drop a check, to make a change pass (RULES M2).
