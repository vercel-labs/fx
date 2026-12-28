# tests/sim

Read `README.md` for how to run and write a story.

- A story runs an fx that has no change for it. Never add a switch to `src/` for a story.
- A new story must fail on the old code or on a planted defect (RULES V4). Say which one in the pull request.
- Check the result and the way. Name only the steps that matter, so fx may change the others.
- A story must hold on Linux and on a Mac, or `README.md` says why not.
- On a Mac the box runs on the person's own computer. It may stop only a process that it started, by its PID, and may write only under its own folder.
- `ERROR` is a fault of the run, not of fx. Fix the simulator; never count it as a found bug.
- Never raise a cost limit, or drop a check, to make a change pass (RULES M2).
