import http.client
import io
import json
from pathlib import Path
import tempfile
import unittest
from contextlib import redirect_stderr
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

import gateway
import run


class InvocationTest(unittest.TestCase):
    def test_only_explicit_mode_accepts_a_model(self):
        for argv in ([], ["--smoke"]):
            self.assertFalse(run.parse_args(argv).scored)
        for argv in (["--scored"], ["--model", "example/model"], ["--smoke", "--scored"], ["--scor", "--model", "example/model"]):
            with self.subTest(argv=argv), redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                run.parse_args(argv)

    def test_smoke_never_passes_host_key_or_enables_scored_mode(self):
        with tempfile.TemporaryDirectory() as directory:
            cache = Path(directory)
            with patch.object(run, "ROOT", cache), patch.object(run, "CACHE", cache / "cache"), \
                    patch.dict(run.os.environ, {"AI_GATEWAY_API_KEY": "synthetic-ignored-key"}), \
                    patch.object(run, "check_docker"), patch.object(run, "pull_image"), \
                    patch.object(run, "download_task"), patch.object(run, "prepare_pier"), \
                    patch.object(run, "build_fx", return_value=Path(__file__)), \
                    patch.object(run, "trial_summary", return_value={}), \
                    patch.object(run, "start_pier", return_value=0) as start, \
                    patch("builtins.print"):
                run.main(["--smoke"])
            argv, env, _, key = start.call_args.args
            self.assertIsNone(key)
            self.assertNotIn("AI_GATEWAY_API_KEY", env)
            self.assertIn("mode=smoke", argv)

    def test_scored_cli_parses_with_pier_without_starting_a_job(self):
        from pier.agents.factory import AgentFactory
        from pier.cli.main import app
        from pier.cli.utils import parse_kwargs
        from pier.models.trial.config import AgentConfig
        from typer.main import get_command

        options = run.parse_args(["--scored", "--model", "example/dummy"])
        argv = run.pier_argv(Path("pier"), Path("task"), Path("jobs"), Path(__file__).resolve(), "scored", options.model)
        root_command = get_command(app)
        with root_command.make_context("pier", ["run"]) as root:
            command = root_command.get_command(root, "run")
            with command.make_context("run", argv[2:], parent=root) as ctx:
                params = ctx.params
        self.assertEqual(params["environment_type"], "docker")
        self.assertFalse(params["disable_verification"])
        self.assertEqual(params["max_retries"], 0)
        self.assertEqual(params["model_names"], ["example/dummy"])
        with tempfile.TemporaryDirectory() as directory:
            for mode in ("scored", "smoke"):
                config = AgentConfig(
                    import_path=params["agent_import_path"],
                    kwargs={**parse_kwargs(params["agent_kwargs"]), "mode": mode},
                    model_name=options.model if mode == "scored" else gateway.SMOKE_MODEL,
                )
                agent = AgentFactory.create_agent_from_config(config, logs_dir=Path(directory))
                self.assertEqual(agent.network_allowlist().domains, [gateway.GATEWAY_HOST] if mode == "scored" else [])

    def test_gateway_tunnel_has_one_destination_and_checks_proxy(self):
        with patch.object(http.client, "HTTPSConnection") as connection:
            tls = object()
            gateway.gateway_connection("http://agent:dummy@pier-egress-proxy:8080", tls)
            connection.assert_called_once_with("pier-egress-proxy", 8080, timeout=180, context=tls)
            connection.return_value.set_tunnel.assert_called_once_with(
                "ai-gateway.vercel.sh", 443, headers={"Proxy-Authorization": "Basic YWdlbnQ6ZHVtbXk="},
            )
            with self.assertRaises(RuntimeError):
                gateway.gateway_connection("http://agent:dummy@other.example:8080", tls)


class ScoredTransportTest(unittest.IsolatedAsyncioTestCase):
    async def test_mock_docker_only_receives_the_key_over_stdin(self):
        from fx_agent import scored_exec

        proxy = "http://agent:dummy@pier-egress-proxy:8080"
        env = SimpleNamespace(session_id="datacurve/abs__trial", agent_process_env=lambda _: {"HTTPS_PROXY": proxy})
        read_fd, write_fd = run.os.pipe()
        key = "synthetic-key-not-for-argv"
        with run.os.fdopen(write_fd, "wb") as writer:
            writer.write(key.encode())
        processes = AsyncMock(side_effect=[b"0123456789ab\n", b'{"fx_exit": 0}'])
        with patch.dict(run.os.environ, {run.KEY_FD_ENV: str(read_fd)}), patch("fx_agent.docker", processes):
            result = await scored_exec(env, ["python3", "fixture"], 1)
        self.assertEqual(result["fx_exit"], 0)
        lookup, execute = [call.args for call in processes.await_args_list]
        self.assertIn("label=com.docker.compose.project=datacurve-abs__trial", lookup[0])
        self.assertEqual(execute[0], ["exec", "-i", "-w", "/app", "0123456789ab", "python3", "fixture"])
        self.assertEqual(json.loads(execute[2]), {"proxy_url": proxy, "gateway_key": key})


class TrialResultTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.job = Path(directory.name)
        self.trial = self.job / "trial"
        self.patch = self.trial / "artifacts/model.patch"
        self.patch.parent.mkdir(parents=True)
        self.patch.touch()
        self.reward = self.trial / "verifier/reward.json"
        self.reward.parent.mkdir()
        self.reward.write_text('{"reward": 0}')
        self.digest = "a" * 64
        self.result = {
            "verifier_result": {"rewards": {"reward": 0}},
            "agent_result": {"metadata": {
                "fx_binary_sha256": self.digest, "fx_exit": 0, "agent_elapsed_seconds": 2.5,
                "fixture_requests": 1, "fixture_reply_ok": True,
            }},
        }

    def summarize(self, mode="scored"):
        (self.trial / "result.json").write_text(json.dumps(self.result))
        return run.trial_summary(self.job, mode, self.digest, 0)

    def test_zero_reward_is_valid_and_smoke_is_not_score(self):
        scored = self.summarize()
        self.assertEqual(scored["verifier_reward"], 0)
        self.assertEqual(scored["agent_elapsed_seconds"], 2.5)
        smoke = self.summarize("smoke")
        self.assertEqual(smoke["baseline_reward"], 0)
        self.assertNotIn("verifier_reward", smoke)
        self.assertNotIn("agent_elapsed_seconds", smoke)

    def test_trial_exception_is_not_a_score_even_if_reward_exists(self):
        self.result["exception_info"] = {"exception_type": "VerifierTimeoutError"}
        with self.assertRaisesRegex(RuntimeError, "trial exception"):
            self.summarize()

    def test_missing_patch_reward_and_result_are_infrastructure_errors(self):
        with self.assertRaisesRegex(RuntimeError, "one Pier trial result"):
            run.trial_summary(self.job, "scored", self.digest, 0)
        self.reward.unlink()
        with self.assertRaisesRegex(RuntimeError, "reward artifact"):
            self.summarize()
        self.patch.unlink()
        with self.assertRaisesRegex(RuntimeError, "model.patch"):
            self.summarize()


if __name__ == "__main__":
    unittest.main()
