# Agent capacity

A single-turn test shows what one request costs. It does not show what fx
keeps after many agents work at the same time and then close. This benchmark
measures one terminal app through repeated rounds of concurrent subagent work,
and it fails unless every subagent's answer arrives.

## Run it

On Linux, build the native binary and run the benchmark against its local
Gateway fixture:

```sh
zig build -Doptimize=ReleaseSafe
python3 benchmarks/agent_capacity.py --output /tmp/fx-capacity --children 64 --rounds 10
```

The output folder must not exist yet. The benchmark makes a fresh profile in
it, drives fx on a 200×50 pseudo-terminal, and never contacts a model. A run
with 64 subagents and 10 rounds takes about two minutes. Use `--children 8
--rounds 2` for a short smoke run, and `--binary` to measure another build.
`--children` and `--rounds` take 1 or more, and `--timeout` takes a finite
number of seconds above 0. When a flag is out of range or the output folder
exists, the benchmark prints the problem and exits with code 2 before it
starts fx.

To run it on a CI runner, start the benchmark workflow on a branch:

```sh
gh workflow run nightly.yml --ref your-branch -f suite=agent-capacity
```

The `Agent capacity` job writes the table to its summary and uploads
`measurements.json` and fx's host trace, `trace.log`, also when the run fails.

## What each round does

1. `/launch` opens a new chat.
2. The chat's model starts `--children` subagents in one step. Each subagent
   gets its own token, such as `CAP-3-17`.
3. The fixture holds every subagent's request until all of them wait. The
   benchmark takes the `waiting` sample.
4. The fixture releases the requests. Each subagent answers with its token,
   and fx delivers the reports to the chat. When the chat's model has read
   every report and fx sends no request for three seconds, the benchmark takes
   the `answered` sample.
5. `/close` closes the chat and its subagents. Three seconds later, the
   benchmark takes the `closed` sample.

The first sample, `idle`, is fx with one empty chat before round 1. After the
last round, the benchmark sends `/quit`.

## What a run checks

A run completes only when fx exits with code 0 and every token passes three
checks:

* The fixture answered the subagent's request.
* A report that the chat's model read holds the answer.
* The subagent's own saved session holds its task, its answer, and a
  committed turn.

On stderr, the benchmark prints the first 20 missing tokens, each with the
checks it failed, and it exits with code 1. `measurements.json` lists every
missing token.

When a round times out, or fx ends or stops reading its terminal, the run
stops there and fails the same way. The benchmark stops fx, writes
`measurements.json` with the samples it took, prints the error and the table,
and names the tokens that have not passed all three checks. A request that
the fixture still held when fx stopped counts as not answered.

## Read the results

`measurements.json` records the binary's path and SHA-256, the settings, every
sample, the missing tokens, fx's exit code, the `error` that stopped a failed
run, and whether the run completed. Each sample holds:

| Field | Meaning |
| --- | --- |
| `rss_kib`, `pss_kib`, `anon_kib` | Resident, proportional, and anonymous memory of the fx process |
| `threads`, `fds` | Threads and open file descriptors |
| `heap_kib` | Resident pages of glibc's main heap, `[heap]` |
| `arena_kib`, `arenas` | Resident pages and count of glibc's other arenas: anonymous, writable, 64 MiB-aligned reservations of 64 MiB |
| `anon_other_kib` | Other anonymous memory, mostly thread stacks and thread-local storage |
| `file_kib` | File-backed pages, mostly the fx binary |

Compare `closed` samples across rounds to see what fx keeps after its agents
close. Resident arena pages can hold memory that fx already freed, because
glibc keeps free pages in its arenas, so growth in `arena_kib` alone does not
prove a leak. Thread counts include the I/O pool's threads, which stay after
the work that started them ends.

The arena split depends on glibc's layout on 64-bit Linux. On another libc,
`arena_kib` stays 0 and that memory counts as `anon_other_kib`.
