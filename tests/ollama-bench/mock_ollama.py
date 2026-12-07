#!/usr/bin/env python3
"""Minimal mock of the Ollama HTTP API for offline tests of ollama-bench.sh.

Serves /api/version, /api/tags, /api/show, /api/ps and /api/generate on
127.0.0.1 only. Every request is appended as one JSON line to --log, so tests
can check exactly what the harness sent. The port is printed on stdout once
the server is listening.

This is a mock: its timings are made up and say nothing about real hardware.
"""

import argparse
import json
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SCENARIOS = (
    "ok",
    "http-500",
    "api-error",
    "truncated",
    "empty-generation",
    "not-done",
    "slow",
    "fail-second",
)


class State:
    def __init__(self, args):
        self.args = args
        self.loaded = args.loaded
        self.loaded_ctx = args.loaded_ctx
        self.generate_calls = 0
        self.lock = threading.Lock()

    def log(self, entry):
        with self.lock:
            with open(self.args.log, "a", encoding="utf-8") as handle:
                handle.write(json.dumps(entry) + "\n")


def make_handler(state):
    args = state.args

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *_):
            pass

        def send_json(self, status, payload):
            body = json.dumps(payload).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def read_body(self):
            length = int(self.headers.get("Content-Length") or 0)
            raw = self.rfile.read(length) if length else b""
            try:
                return json.loads(raw) if raw else None
            except json.JSONDecodeError:
                return {"_invalid_json": raw.decode(errors="replace")}

        def do_GET(self):
            state.log({"method": "GET", "path": self.path})
            if self.path == "/api/version":
                self.send_json(200, {"version": "0.0.0-mock"})
            elif self.path == "/api/tags":
                self.send_json(200, {"models": [{
                    "name": args.model,
                    "model": args.model,
                    "modified_at": "2026-01-01T00:00:00Z",
                    "size": 1000,
                    "digest": "sha256-mockdigest",
                    "details": {
                        "format": "gguf",
                        "family": "mock",
                        "parameter_size": "1B",
                        "quantization_level": "Q4_K_M",
                    },
                }]})
            elif self.path == "/api/ps":
                models = []
                if state.loaded:
                    entry = {"name": args.model, "model": args.model,
                             "size": 1000, "size_vram": 1000}
                    if state.loaded_ctx:
                        entry["context_length"] = state.loaded_ctx
                    models.append(entry)
                self.send_json(200, {"models": models})
            else:
                self.send_json(404, {"error": "not found"})

        def do_POST(self):
            body = self.read_body()
            state.log({"method": "POST", "path": self.path, "body": body})
            if self.path == "/api/show":
                self.send_json(200, {
                    "parameters": "stop \"<end>\"\ntop_k 64",
                    "details": {
                        "format": "gguf",
                        "family": "mock",
                        "parameter_size": "1B",
                        "quantization_level": "Q4_K_M",
                    },
                    "capabilities": ["completion"],
                })
            elif self.path == "/api/generate":
                self.generate(body or {})
            else:
                self.send_json(404, {"error": "not found"})

        def generate(self, body):
            with state.lock:
                state.generate_calls += 1
                call = state.generate_calls
                was_loaded = state.loaded
                state.loaded = True
                state.loaded_ctx = (body.get("options") or {}).get("num_ctx")

            scenario = args.scenario
            if scenario == "fail-second" and call == 2:
                scenario = "http-500"

            if scenario == "http-500":
                self.send_json(500, {"error": "mock internal error"})
                return
            if scenario == "api-error":
                self.send_json(200, {"error": "mock model failure"})
                return
            if scenario == "slow":
                time.sleep(args.delay)

            num_predict = (body.get("options") or {}).get("num_predict", 16)
            payload = {
                "model": body.get("model"),
                "created_at": "2026-01-01T00:00:00Z",
                "response": "mock " * 4,
                "done": scenario != "not-done",
                "done_reason": "length",
                "total_duration": 2_000_000_000,
                "load_duration": 50_000_000 if was_loaded else 1_500_000_000,
                "prompt_eval_count": 30,
                "prompt_eval_duration": 100_000_000,
                "eval_count": num_predict,
                "eval_duration": 1_000_000_000,
            }
            if scenario == "empty-generation":
                payload.update(response="", eval_count=0, eval_duration=0)

            if scenario == "truncated":
                raw = json.dumps(payload).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw[: len(raw) // 2])
                self.wfile.flush()
                self.close_connection = True
                return
            self.send_json(200, payload)

    return Handler


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--scenario", choices=SCENARIOS, default="ok")
    parser.add_argument("--model", default="mock:1b")
    parser.add_argument("--loaded", action="store_true",
                        help="model is resident when the server starts")
    parser.add_argument("--loaded-ctx", type=int, default=None)
    parser.add_argument("--delay", type=float, default=3.0)
    parser.add_argument("--log", required=True)
    args = parser.parse_args()

    server = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(State(args)))
    server.daemon_threads = True
    print(server.server_address[1], flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
