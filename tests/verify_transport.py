#!/usr/bin/env python3
"""Exercise the Codex executable against a synthetic Responses API on loopback."""

import argparse
import base64
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import socket
import struct
import subprocess
import tempfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from urllib.parse import urlsplit


WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
DONE_TEXT = "loopback transport check passed"
SYNTHETIC_TOKEN = "loopback-test-token"
DEFAULT_GRACE = 30
SCENARIOS = ("fallback", "initial-slow", "reconnected-slow")


def response_created(response_id):
    return {"type": "response.created", "response": {"id": response_id}}


def response_completed(response_id):
    return {
        "type": "response.completed",
        "response": {
            "id": response_id,
            "usage": {"input_tokens": 10, "output_tokens": 4, "total_tokens": 14},
        },
    }


def output_events():
    item = {
        "type": "message",
        "role": "assistant",
        "id": "loopback-message",
        "content": [{"type": "output_text", "text": DONE_TEXT}],
    }
    return [
        {"type": "response.output_item.added", "item": item},
        {"type": "response.output_item.done", "item": item},
    ]


class MockResponses(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, scenario, wait):
        super().__init__(("127.0.0.1", 0), ResponsesHandler)
        self.scenario = scenario
        self.wait = wait
        self.lock = threading.Lock()
        self.ready = threading.Event()
        self.generations = 0
        self.connections = 0
        self.events = []
        self.problems = []

    def event(self, name, connection=None):
        with self.lock:
            self.events.append((name, time.monotonic(), connection))

    def start_generation(self, connection):
        with self.lock:
            self.generations += 1
            self.events.append(("generate", time.monotonic(), connection))
            return self.generations

    def start_connection(self):
        with self.lock:
            self.connections += 1
            return self.connections

    def problem(self, error):
        with self.lock:
            self.problems.append(str(error))


class ResponsesHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def is_responses_request(self):
        if urlsplit(self.path).path != "/v1/responses":
            self.send_error(404)
            return False
        if self.headers.get("Authorization") != f"Bearer {SYNTHETIC_TOKEN}":
            self.server.problem("the mock request used unexpected authentication")
            self.send_error(401)
            return False
        return True

    def do_POST(self):
        if not self.is_responses_request():
            return
        self.rfile.read(int(self.headers.get("Content-Length", "0")))
        self.server.event("http")
        events = [
            response_created("resp-http"),
            *output_events(),
            response_completed("resp-http"),
        ]
        payload = "".join(f"data: {json.dumps(event)}\n\n" for event in events)
        payload = payload.encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def read_exactly(self, size):
        data = self.rfile.read(size)
        if len(data) != size:
            raise EOFError("WebSocket closed")
        return data

    def read_message(self):
        while True:
            first, second = self.read_exactly(2)
            opcode = first & 0x0F
            size = second & 0x7F
            if size == 126:
                size = struct.unpack("!H", self.read_exactly(2))[0]
            elif size == 127:
                size = struct.unpack("!Q", self.read_exactly(8))[0]
            if not second & 0x80 or not first & 0x80 or size > 8 * 1024 * 1024:
                raise ValueError("unexpected WebSocket frame")
            mask = self.read_exactly(4)
            masked = self.read_exactly(size)
            data = bytes(byte ^ mask[index % 4] for index, byte in enumerate(masked))
            if opcode == 0x8:
                raise EOFError("WebSocket close frame")
            if opcode == 0x9:
                self.write_frame(0xA, data)
            if opcode == 0x1:
                return json.loads(data)

    def write_frame(self, opcode, data):
        length = len(data)
        if length <= 125:
            header = bytes((0x80 | opcode, length))
        elif length <= 65535:
            header = bytes((0x80 | opcode, 126)) + struct.pack("!H", length)
        else:
            header = bytes((0x80 | opcode, 127)) + struct.pack("!Q", length)
        self.wfile.write(header + data)
        self.wfile.flush()

    def send_events(self, *events):
        for event in events:
            self.write_frame(0x1, json.dumps(event).encode())

    def do_GET(self):
        if not self.is_responses_request():
            return
        key = self.headers.get("Sec-WebSocket-Key")
        if self.headers.get("Upgrade", "").lower() != "websocket" or not key:
            self.send_error(400)
            return
        accept = base64.b64encode(hashlib.sha1((key + WS_GUID).encode()).digest())
        self.send_response(101)
        self.send_header("Upgrade", "websocket")
        self.send_header("Connection", "Upgrade")
        self.send_header("Sec-WebSocket-Accept", accept.decode())
        self.end_headers()
        connection = self.server.start_connection()
        self.close_connection = True
        try:
            while True:
                request = self.read_message()
                if request.get("type") != "response.create":
                    raise ValueError(f"unexpected request type {request.get('type')!r}")
                if request.get("generate") is False:
                    self.send_events(
                        response_created("resp-prewarm"), response_completed("resp-prewarm")
                    )
                    continue
                generation = self.server.start_generation(connection)
                scenario = self.server.scenario
                response_id = f"resp-ws-{generation}"
                if scenario != "initial-slow" and generation == 1:
                    self.server.event("disconnect", connection)
                    self.connection.shutdown(socket.SHUT_RDWR)
                    return
                if scenario == "fallback":
                    # Answer transport ping frames without sending a Responses event.
                    # The HTTP request must arrive while this attempt remains silent.
                    continue
                if scenario == "initial-slow":
                    self.server.ready.wait(self.server.wait)
                self.send_events(response_created(response_id))
                self.server.event("created", connection)
                if scenario == "reconnected-slow":
                    self.server.ready.wait(self.server.wait)
                self.send_events(*output_events(), response_completed(response_id))
                self.server.event("completed", connection)
        except (EOFError, ConnectionError, TimeoutError):
            pass
        except (ValueError, OSError) as error:
            self.server.problem(error)


def write_config(codex_home, port, idle_timeout, retries):
    (codex_home / "config.toml").write_text(
        f"""model_provider = "loopback"
model = "gpt-5.4"
chatgpt_base_url = "http://127.0.0.1:{port}"
check_for_update_on_startup = false
web_search = "disabled"
approval_policy = "never"
cli_auth_credentials_store = "file"

[model_providers.loopback]
name = "Loopback transport test"
base_url = "http://127.0.0.1:{port}/v1"
wire_api = "responses"
supports_websockets = true
env_key = "CODEX_TEST_TOKEN"
stream_idle_timeout_ms = {round(idle_timeout * 1000)}
stream_max_retries = {retries}

[analytics]
enabled = false

[feedback]
enabled = false

[otel]
exporter = "none"
trace_exporter = "none"
metrics_exporter = "none"
"""
    )


def run_executable(binary, server, idle_timeout, retries, limit):
    with tempfile.TemporaryDirectory(prefix="codex-loopback-") as sandbox:
        root = Path(sandbox)
        for location in (root / "codex", root / "tmp", root / "project"):
            location.mkdir()
        write_config(root / "codex", server.server_port, idle_timeout, retries)
        env = {
            "PATH": os.defpath,
            "HOME": sandbox,
            "TMPDIR": str(root / "tmp"),
            "CODEX_HOME": str(root / "codex"),
            "CODEX_TEST_TOKEN": SYNTHETIC_TOKEN,
            "RUST_LOG": "warn",
            "TERM": "dumb",
        }
        return subprocess.run(
            [
                str(binary),
                "exec",
                "--ephemeral",
                "--skip-git-repo-check",
                "Reply with the deterministic smoke-test answer.",
            ],
            cwd=root / "project",
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=limit,
            text=True,
        )


def verify(binary, scenario, grace, stock_probe, stock_stall):
    wait = 0.7 if stock_probe else grace + 1
    idle_timeout = 2 if stock_probe else grace * 3 + 10
    retries = 1 if stock_probe else 4
    expect_stalled_attempt = stock_stall and scenario == "fallback"
    limit = grace + 9 if expect_stalled_attempt else wait + 16
    observed_at = None

    with MockResponses(scenario, wait) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            result = run_executable(binary, server, idle_timeout, retries, limit)
        except subprocess.TimeoutExpired as error:
            if not expect_stalled_attempt:
                raise RuntimeError(
                    f"{scenario}: executable exceeded {limit:g}s; events: {server.events}"
                ) from error
            result = None
            observed_at = time.monotonic()
        finally:
            server.ready.set()
            server.shutdown()
            thread.join()
        events = server.events[:]
        problems = server.problems[:]
    if expect_stalled_attempt:
        return verify_stalled_attempt(result, events, problems, observed_at, grace)
    if result.returncode or DONE_TEXT not in result.stdout or problems:
        raise RuntimeError(
            f"{scenario}: no successful completion; events: {events}; "
            f"server problems: {problems}; executable output:\n{result.stdout}"
        )
    generations = [record for record in events if record[0] == "generate"]
    http = [record for record in events if record[0] == "http"]
    if scenario == "initial-slow":
        expected_events = ["generate", "created", "completed"]
        seconds = events[-1][1] - events[0][1]
    elif scenario == "reconnected-slow":
        expected_events = ["generate", "disconnect", "generate", "created", "completed"]
        seconds = events[-1][1] - generations[-1][1]
    else:
        expected_events = ["generate", "disconnect", "generate", "http"]
        seconds = http[0][1] - generations[-1][1] if http else 0
    if [record[0] for record in events] != expected_events:
        raise RuntimeError(f"{scenario}: unexpected request sequence: {events}")
    if len(generations) > 1 and generations[0][2] == generations[1][2]:
        raise RuntimeError(f"{scenario}: retry did not open a new WebSocket")
    if not stock_probe and scenario == "fallback" and not grace - 0.5 <= seconds <= grace + 5:
        raise RuntimeError(
            f"{scenario}: HTTP arrived {seconds:.2f}s after reconnect, expected ≈{grace:g}s"
        )
    if not stock_probe and scenario != "fallback" and seconds < grace:
        raise RuntimeError(f"{scenario}: simulated slow response did not exceed the grace interval")
    return f"{scenario}: {' → '.join(expected_events)} ({seconds:.2f}s)"


def verify_stalled_attempt(result, events, problems, observed_at, grace):
    attempt_names = [record[0] for record in events]
    if result is not None or problems or attempt_names != ["generate", "disconnect", "generate"]:
        raise RuntimeError(
            f"stock baseline: expected the retry to stay silent; events: {events}; {problems}"
        )
    _, retried_at, retry_connection = events[-1]
    seconds = observed_at - retried_at
    if seconds < grace + 5 or retry_connection == events[0][2]:
        raise RuntimeError(
            f"stock baseline: did not observe a reconnected WebSocket for long enough: {events}"
        )
    return f"stock baseline: no HTTP request after {seconds:.2f}s on the silent reconnected WebSocket"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("codex", type=Path, help="Codex executable to test")
    parser.add_argument("--grace-seconds", type=float, default=DEFAULT_GRACE)
    baseline = parser.add_mutually_exclusive_group()
    baseline.add_argument(
        "--probe-stock",
        action="store_true",
        help="verify the mock protocol with stock Codex using short upstream retry settings",
    )
    baseline.add_argument(
        "--expect-stock-stall",
        action="store_true",
        help="verify that stock Codex keeps waiting beyond the patched reconnect deadline",
    )
    args = parser.parse_args()
    if args.grace_seconds <= 0:
        parser.error("--grace-seconds must be positive")
    binary = args.codex.resolve()
    with ThreadPoolExecutor(max_workers=len(SCENARIOS)) as pool:
        checks = [
            pool.submit(
                verify, binary, case, args.grace_seconds, args.probe_stock, args.expect_stock_stall
            )
            for case in SCENARIOS
        ]
        for check in checks:
            print(check.result())


if __name__ == "__main__":
    main()
