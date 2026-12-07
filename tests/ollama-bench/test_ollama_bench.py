#!/usr/bin/env python3
"""Offline tests for scripts/ollama-bench.sh.

Every test runs the harness against tests/ollama-bench/mock_ollama.py on
127.0.0.1. Nothing here contacts a real Ollama server or uses a GPU, so these
tests check the harness logic, not inference performance.

Run from the repository root:
    python3 -m unittest discover -s tests/ollama-bench -v
"""

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
SCRIPT = REPO / "scripts" / "ollama-bench.sh"
MOCK = HERE / "mock_ollama.py"
MODEL = "mock:1b"


class MockServer:
    def __init__(self, tmp, *extra):
        self.log = Path(tmp) / "mock-requests.jsonl"
        self.proc = subprocess.Popen(
            [sys.executable, "-I", str(MOCK), "--log", str(self.log), *extra],
            stdout=subprocess.PIPE,
            text=True,
        )
        self.port = int(self.proc.stdout.readline())
        self.url = f"http://127.0.0.1:{self.port}"

    def requests(self):
        if not self.log.exists():
            return []
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def generate_requests(self):
        return [r for r in self.requests() if r["path"] == "/api/generate"]

    def stop(self):
        self.proc.terminate()
        self.proc.wait(timeout=5)
        self.proc.stdout.close()


class HarnessTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = Path(self._tmp.name)
        self.out = self.tmp / "results"
        self.server = None

    def tearDown(self):
        if self.server:
            self.server.stop()
        self._tmp.cleanup()

    def start(self, *extra):
        self.server = MockServer(self.tmp, *extra)
        return self.server

    def run_bench(self, *args, host=None, env=None):
        full_env = {k: v for k, v in os.environ.items()
                    if k not in ("OLLAMA_HOST", "BENCH_OUTPUT_DIR")}
        full_env.update(env or {})
        cmd = [str(SCRIPT), "--output-dir", str(self.out)]
        if host is not None:
            cmd += ["--host", host]
        elif self.server:
            cmd += ["--host", self.server.url]
        cmd += list(args)
        return subprocess.run(cmd, capture_output=True, text=True,
                              timeout=60, env=full_env, cwd=self.tmp)

    def run_dirs(self):
        if not self.out.exists():
            return []
        return sorted(p for p in self.out.iterdir() if p.is_dir())

    def only_run_dir(self):
        dirs = self.run_dirs()
        self.assertEqual(len(dirs), 1, dirs)
        return dirs[0]

    def summary(self):
        return json.loads((self.only_run_dir() / "summary.json").read_text())

    def results(self):
        path = self.only_run_dir() / "results.jsonl"
        return [json.loads(line) for line in path.read_text().splitlines()]


class UsageTests(HarnessTest):
    def test_help(self):
        proc = self.run_bench("--help")
        self.assertEqual(proc.returncode, 0)
        self.assertIn("Usage:", proc.stdout)

    def test_missing_model_is_a_usage_error(self):
        proc = self.run_bench(host="http://127.0.0.1:1")
        self.assertEqual(proc.returncode, 1)
        self.assertIn("no model given", proc.stderr)

    def test_invalid_values_are_rejected(self):
        cases = [
            ("--rounds", "0"), ("--rounds", "x"), ("--concurrency", "-1"),
            ("--num-ctx", "4k"), ("--temperature", "-1"), ("--seed", "1.5"),
            ("--top-p", "0"), ("--top-p", "1.5"), ("--think", "maybe"),
            ("--cache-state", "warm"), ("--request-timeout", "0"),
            ("--prompt-file", "/nonexistent"),
        ]
        for option, value in cases:
            with self.subTest(option=option, value=value):
                proc = self.run_bench(option, value, MODEL, host="http://127.0.0.1:1")
                self.assertEqual(proc.returncode, 1, proc.stderr)
                self.assertFalse(self.out.exists())

    def test_unsupported_host_scheme(self):
        proc = self.run_bench(MODEL, host="ftp://127.0.0.1:11434")
        self.assertEqual(proc.returncode, 1)
        self.assertIn("unsupported scheme", proc.stderr)

    def test_empty_prompt_file(self):
        prompt = self.tmp / "empty.txt"
        prompt.write_text("\n \n")
        proc = self.run_bench("--prompt-file", str(prompt), "--dry-run", MODEL,
                              host="127.0.0.1:1")
        self.assertEqual(proc.returncode, 1)
        self.assertIn("prompt file is empty", proc.stderr)


class DryRunTests(HarnessTest):
    def dry(self, *args, host="http://127.0.0.1:1", env=None):
        proc = self.run_bench("--dry-run", *args, host=host, env=env)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertFalse(self.out.exists(), "dry run must not write")
        return json.loads(proc.stdout)

    def test_request_body_is_explicit(self):
        plan = self.dry(MODEL)
        request = plan["request"]
        self.assertEqual(request["model"], MODEL)
        self.assertIs(request["stream"], False)
        self.assertIs(request["think"], False)
        self.assertNotIn("keep_alive", request)
        self.assertEqual(request["options"], {
            "num_ctx": 4096, "num_predict": 512, "temperature": 0, "seed": 42,
        })
        fixture = (REPO / "benchmarks/fixtures/ollama/short-generation.txt").read_text()
        self.assertEqual(request["prompt"], fixture.rstrip("\n"))

    def test_optional_settings(self):
        plan = self.dry("--top-k", "64", "--top-p", "0.95", "--think", "omit",
                        "--temperature", "0.7", MODEL)
        request = plan["request"]
        self.assertNotIn("think", request)
        self.assertEqual(request["options"]["top_k"], 64)
        self.assertEqual(request["options"]["top_p"], 0.95)
        self.assertEqual(request["options"]["temperature"], 0.7)

    def test_model_without_tag_means_latest(self):
        self.assertEqual(self.dry("mock")["model"], "mock:latest")
        self.assertEqual(self.dry("ns/mock")["model"], "ns/mock:latest")

    def test_host_forms(self):
        cases = {
            "172.17.0.1:11434": "http://172.17.0.1:11434",
            "172.17.0.1": "http://172.17.0.1:11434",
            "http://172.17.0.1:11434/": "http://172.17.0.1:11434",
            "https://ollama.internal": "https://ollama.internal:11434",
        }
        for given, expected in cases.items():
            with self.subTest(given=given):
                self.assertEqual(self.dry(MODEL, host=given)["settings"]["host"], expected)

    def test_default_host_follows_ollama_override(self):
        proc = subprocess.run([str(SCRIPT), "--dry-run", MODEL], capture_output=True,
                              text=True, timeout=30, cwd=self.tmp,
                              env={k: v for k, v in os.environ.items()
                                   if k != "OLLAMA_HOST"})
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(json.loads(proc.stdout)["settings"]["host"],
                         "http://172.17.0.1:11434")

    def test_ollama_host_environment_is_used(self):
        proc = subprocess.run([str(SCRIPT), "--dry-run", MODEL], capture_output=True,
                              text=True, timeout=30, cwd=self.tmp,
                              env={**os.environ, "OLLAMA_HOST": "10.0.0.5:11434"})
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(json.loads(proc.stdout)["settings"]["host"],
                         "http://10.0.0.5:11434")


class RunTests(HarnessTest):
    def test_resident_model_runs_rounds_only(self):
        server = self.start("--loaded", "--loaded-ctx", "4096")
        proc = self.run_bench("--rounds", "2", "--cache-state", "resident", MODEL)
        self.assertEqual(proc.returncode, 0, proc.stderr)

        summary = self.summary()
        self.assertEqual(summary["status"], "ok")
        self.assertEqual(summary["requests"], 2)
        self.assertEqual(summary["failed_requests"], 0)
        self.assertIsNone(summary["phases"]["load"])
        self.assertEqual(summary["phases"]["resident"]["ok"], 2)
        self.assertAlmostEqual(summary["phases"]["resident"]["generation_tps"]["median"], 512)
        self.assertEqual(summary["model"]["digest"], "sha256-mockdigest")
        self.assertEqual(summary["model"]["quantization"], "Q4_K_M")
        self.assertEqual(summary["server_version"], "0.0.0-mock")
        self.assertTrue(summary["cache"]["resident_at_start"])
        self.assertEqual(len(server.generate_requests()), 2)

        run = self.only_run_dir()
        for name in ("settings.json", "environment.json", "model.json", "prompt.txt",
                     "request.json", "api-version.json", "api-tags.json", "api-show.json",
                     "api-ps-before.json", "api-ps-after.json", "cache-state.json",
                     "gpu-before.csv", "gpu-after.csv", "results.jsonl", "rounds.jsonl"):
            self.assertTrue((run / name).exists(), name)
        self.assertFalse((run / "STATUS").exists())
        responses = sorted((run / "requests").glob("*.response.json"))
        self.assertEqual(len(responses), 2)
        self.assertTrue(all(json.loads(p.read_text())["done"] for p in responses))

        settings = json.loads((run / "settings.json").read_text())
        self.assertEqual(len(settings["prompt_sha256"]), 64)

    def test_not_resident_adds_one_load_request(self):
        server = self.start()
        proc = self.run_bench("--rounds", "2", "--cache-state", "model-cold", MODEL)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        summary = self.summary()
        self.assertEqual(summary["phases"]["load"]["requests"], 1)
        self.assertEqual(summary["phases"]["resident"]["requests"], 2)
        self.assertAlmostEqual(summary["phases"]["load"]["load_duration_s"]["median"], 1.5)
        self.assertAlmostEqual(summary["phases"]["resident"]["load_duration_s"]["median"], 0.05)
        self.assertEqual([r["phase"] for r in self.results()], ["load", "resident", "resident"])
        self.assertEqual(len(server.generate_requests()), 3)

    def test_context_mismatch_counts_as_reload(self):
        self.start("--loaded", "--loaded-ctx", "8192")
        proc = self.run_bench("--rounds", "1", MODEL)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        summary = self.summary()
        self.assertTrue(summary["cache"]["reload_expected"])
        self.assertEqual(summary["phases"]["load"]["requests"], 1)

    def test_storage_cold_is_recorded_as_declared(self):
        self.start()
        proc = self.run_bench("--rounds", "1", "--cache-state", "storage-cold", MODEL)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        cache = self.summary()["cache"]
        self.assertEqual(cache["declared"], "storage-cold")
        self.assertIn("not verifiable", cache["declared_verified"])

    def test_concurrency(self):
        server = self.start("--loaded", "--loaded-ctx", "4096")
        proc = self.run_bench("--rounds", "2", "--concurrency", "3", MODEL)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        summary = self.summary()
        self.assertEqual(summary["requests"], 6)
        self.assertEqual(len(summary["rounds"]), 2)
        for round_ in summary["rounds"]:
            self.assertEqual(round_["requests"], 3)
            self.assertEqual(round_["generated_tokens"], 3 * 512)
            self.assertGreater(round_["aggregate_generation_tps"], 0)
        self.assertEqual(len(server.generate_requests()), 6)

    def test_request_body_reaches_server_unchanged(self):
        server = self.start("--loaded", "--loaded-ctx", "2048")
        proc = self.run_bench("--rounds", "1", "--num-ctx", "2048", "--num-predict", "64",
                              MODEL)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        sent = server.generate_requests()[0]["body"]
        stored = json.loads((self.only_run_dir() / "request.json").read_text())
        self.assertEqual(sent, stored)
        self.assertEqual(sent["options"]["num_ctx"], 2048)
        self.assertNotIn("keep_alive", sent)

    def test_each_run_gets_a_new_directory(self):
        self.start("--loaded", "--loaded-ctx", "4096")
        for _ in range(2):
            proc = self.run_bench("--rounds", "1", MODEL)
            self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(len(self.run_dirs()), 2)


class PreflightTests(HarnessTest):
    def assert_preflight_failure(self, proc, message):
        self.assertEqual(proc.returncode, 2, proc.stderr)
        self.assertIn(message, proc.stderr)
        run = self.only_run_dir()
        self.assertEqual((run / "STATUS").read_text().strip(), "preflight-failed")
        if self.server:
            self.assertEqual(self.server.generate_requests(), [])

    def test_unreachable_server(self):
        proc = self.run_bench(MODEL, host="http://127.0.0.1:9", env=None)
        self.assert_preflight_failure(proc, "cannot reach Ollama")

    def test_missing_model_is_not_pulled(self):
        server = self.start()
        proc = self.run_bench("other:7b")
        self.assert_preflight_failure(proc, "does not pull models")
        self.assertFalse(any(r["path"] == "/api/pull" for r in server.requests()))

    def test_declared_resident_but_not_loaded(self):
        self.start()
        proc = self.run_bench("--cache-state", "resident", MODEL)
        self.assert_preflight_failure(proc, "is not loaded")

    def test_declared_resident_with_other_context(self):
        self.start("--loaded", "--loaded-ctx", "8192")
        proc = self.run_bench("--cache-state", "resident", MODEL)
        self.assert_preflight_failure(proc, "context 8192")

    def test_declared_cold_but_loaded(self):
        for state in ("model-cold", "storage-cold"):
            with self.subTest(state=state):
                self.start("--loaded")
                proc = self.run_bench("--cache-state", state, MODEL)
                self.assert_preflight_failure(proc, "does not unload models")
                self.server.stop()
                self.server = None
                for run in self.run_dirs():
                    for path in sorted(run.rglob("*"), reverse=True):
                        path.rmdir() if path.is_dir() else path.unlink()
                    run.rmdir()


class FailureTests(HarnessTest):
    def run_failing(self, scenario, *args, failure):
        self.start("--loaded", "--loaded-ctx", "4096", "--scenario", scenario, "--delay", "3")
        proc = self.run_bench("--rounds", "3", *args, MODEL)
        self.assertEqual(proc.returncode, 3, proc.stderr)
        summary = self.summary()
        self.assertEqual(summary["status"], "failed")
        self.assertGreaterEqual(summary["failed_requests"], 1)
        failed = [r for r in self.results() if not r["ok"]]
        self.assertTrue(any(failure in f for r in failed for f in r["failures"]),
                        failed)
        return summary

    def test_http_error(self):
        summary = self.run_failing("http-500", failure="HTTP status 500")
        self.assertEqual(summary["requests"], 1, "must stop after the failed round")

    def test_api_error_field(self):
        self.run_failing("api-error", failure="API error: mock model failure")

    def test_truncated_body(self):
        self.run_failing("truncated", failure="curl exit 18")

    def test_empty_generation(self):
        self.run_failing("empty-generation", failure="no generated tokens")

    def test_not_done(self):
        self.run_failing("not-done", failure="not marked done")

    def test_timeout(self):
        self.run_failing("slow", "--request-timeout", "1", failure="curl exit 28")

    def test_failure_in_a_later_round_keeps_earlier_results(self):
        summary = self.run_failing("fail-second", failure="HTTP status 500")
        self.assertEqual(summary["requests"], 2)
        self.assertEqual(summary["phases"]["resident"]["ok"], 1)
        responses = list((self.only_run_dir() / "requests").glob("*.response.json"))
        self.assertEqual(len(responses), 2, "raw bodies of both requests are kept")


if __name__ == "__main__":
    unittest.main()
