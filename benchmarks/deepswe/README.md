# Run fx on one DeepSWE task

Use this runner to measure fx on [Datacurve’s `abs-stepped-slices` task](https://github.com/datacurve-ai/deep-swe/tree/0b9fabbb63b9104d678fe965e1632f2dd9eaa2ea/tasks/abs-stepped-slices). This task exercises editing, testing, and committing a change to the ABS language. The runner uses Datacurve’s instruction and verifier at revision `0b9fabbb63b9104d678fe965e1632f2dd9eaa2ea`, with ABS starting at `cb1b3b671d0ee9fa9da9f7b02f86967953ffd10a`. It checks the official Linux x86-64 image digest and builds this checkout’s `x86_64-linux-musl` fx in `ReleaseSafe` mode.

## Check the integration without inference

From the repository root, put Python 3.9 or later, Zig 0.17.1, and `uv` on `PATH`. The Docker trial needs a local Linux x86-64 Docker daemon at `/var/run/docker.sock`, Docker Compose installed system-wide or with `docker-compose` on `PATH`, and room for the image and verifier build. `uv` installs Python 3.12 and `datacurve-pier==0.3.1` in the checkout’s ignored cache as needed. Setup downloads public benchmark files and dependencies. No Gateway credential is needed.

```sh
python3 benchmarks/deepswe/run.py --smoke
```

`--smoke` is also the default. The agent container has no network access beyond loopback, where a fixture returns one response without tool calls. Pier collects a patch from `HEAD` and runs Datacurve’s unchanged verifier in a separate container with no network. An empty patch, reward `0`, and no trial exception confirm the integration. They do not measure fx’s problem-solving ability.

If the local daemon, required architecture, or image is unavailable, the runner builds and runs `./zig-out/bin/fx` with the same loopback fixture in a disposable workspace. A `native-smoke` result confirms only the fx invocation. It does not verify container execution, patch collection, or grading.

## Run a scored trial

This command can incur AI Gateway charges. Set `AI_GATEWAY_API_KEY` in the environment before running it. Set `FX_EVAL_MODEL` to the Gateway `provider/model` ID you want to evaluate.

```sh
python3 benchmarks/deepswe/run.py --scored --model "$FX_EVAL_MODEL"
```

The scored run requires Docker and does not fall back to the native fixture. It gives `fx ask` the task’s three-hour agent budget and uses auto permissions. Pier’s restricted proxy allows only `ai-gateway.vercel.sh` for the agent. The loopback bridge forwards Gateway requests for the selected model through this proxy. The verifier remains offline. The runner never passes the Gateway key through argv, and the adapter keeps it out of the fx child environment and trial results.

Each run keeps its `summary.json` and local artifacts in a new directory under `.zig-cache/deepswe/`. A scored summary includes the task and revision, image and fx binary digests, selected model, verifier reward, and paths to the trial result, collected patch, and verifier artifacts. `agent_elapsed_seconds` uses the host’s monotonic clock around the agent invocation. It includes launching fx inside the running container but excludes image setup, adapter setup, patch collection, and grading. Setup and verifier times are separate. Reported `0` is a valid non-pass. A missing reward, missing patch, or infrastructure exception fails the runner instead of recording a score.

To compare binaries, repeat scored trials from fresh containers with the same task revision, image, model, agent budget, and runner resources. Report how many trials earned each reward, keep infrastructure failures separate, and compare agent time independently of setup and verification. Exclude smoke runs and keep transcripts and local artifacts private. One task does not establish an overall DeepSWE score.
