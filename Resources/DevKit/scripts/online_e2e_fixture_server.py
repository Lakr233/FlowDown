#!/usr/bin/env python3

from __future__ import annotations

import argparse
import json
import os
import subprocess
import tempfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from socketserver import TCPServer
from typing import Any

REMINDER_TOOLS = ("add_reminder", "query_reminders", "update_reminder", "delete_reminder", "complete_reminder")
TEXT_SCENARIOS = (
    (("five words or fewer",), "reasoning_sky_short"),
    (("why the sky is blue",), "reasoning_sky"),
    (("favorite drink", "answer with just the drink"), "memory_drink"),
    (("what did i tell you my name was",), "memory_name"),
    (("my name is priya",), "memory_ack"),
    (("say hello",), "reasoning_hello"),
)


def write_json(path: Path, payload: Any) -> None:
    path.write_text(json.dumps(payload, ensure_ascii=False, indent=2, sort_keys=True) + "\n", encoding="utf-8")


class FixtureStore:
    def __init__(
        self,
        fixture_dir: Path,
        mode: str,
        upstream_endpoint: str | None,
        upstream_model: str | None,
        api_key: str | None,
    ) -> None:
        self.case_dir = fixture_dir / "cases"
        self.mode = mode
        self.upstream_endpoint = upstream_endpoint
        self.upstream_model = upstream_model
        self.api_key = api_key
        self.case_dir.mkdir(parents=True, exist_ok=True)

    def response_for(self, body: dict[str, Any]) -> tuple[int, str, bytes]:
        key = scenario_key(body)
        stream = bool(body.get("stream", False))
        return self.record(key, body, stream) if self.mode == "record" else self.replay(key, stream)

    def fixture_paths(self, key: str, stream: bool) -> tuple[Path, Path]:
        suffix = "sse" if stream else "json"
        return self.case_dir / f"{key}.response.{suffix}", self.case_dir / f"{key}.meta.json"

    def record(self, key: str, body: dict[str, Any], stream: bool) -> tuple[int, str, bytes]:
        if not self.upstream_endpoint or not self.upstream_model or not self.api_key:
            return self.error_response(500, "record mode requires upstream endpoint, model, and api key")

        request_body = {**body, "model": self.upstream_model}
        status, data = self.capture_with_curl(request_body)
        content_type = "text/event-stream" if stream else "application/json"
        response_path, metadata_path = self.fixture_paths(key, stream)

        write_json(self.case_dir / f"{key}.request.json", request_body)
        response_path.write_bytes(data)
        write_json(
            metadata_path,
            {
                "key": key,
                "status": status,
                "content_type": content_type,
                "stream": stream,
                "upstream_endpoint": self.upstream_endpoint,
                "upstream_model": self.upstream_model,
            },
        )
        return status, content_type, data

    def replay(self, key: str, stream: bool) -> tuple[int, str, bytes]:
        response_path, metadata_path = self.fixture_paths(key, stream)
        if not response_path.exists() or not metadata_path.exists():
            return self.error_response(503, f"missing captured online e2e fixture: {key}")

        metadata = json.loads(metadata_path.read_text(encoding="utf-8"))
        return int(metadata["status"]), str(metadata["content_type"]), response_path.read_bytes()

    def capture_with_curl(self, body: dict[str, Any]) -> tuple[int, bytes]:
        with tempfile.TemporaryDirectory(prefix="flowdown-e2e-capture.") as directory:
            root = Path(directory)
            request_path, header_path, response_path = root / "request.json", root / "headers.txt", root / "response.body"
            request_path.write_text(
                json.dumps(body, ensure_ascii=False, separators=(",", ":"), sort_keys=True),
                encoding="utf-8",
            )
            header_path.write_text(
                f"Authorization: Bearer {self.api_key}\nContent-Type: application/json\n",
                encoding="utf-8",
            )
            command = [
                "curl", "--silent", "--show-error", "--no-buffer",
                "--output", str(response_path), "--write-out", "%{http_code}",
                "--request", "POST", "--url", self.upstream_endpoint or "",
                "--header", f"@{header_path}", "--data", f"@{request_path}",
            ]
            result = subprocess.run(command, check=False, capture_output=True, text=True)
            if result.returncode != 0:
                raise RuntimeError(result.stderr.strip() or "curl capture failed")
            return int(result.stdout.strip() or "0"), response_path.read_bytes()

    def error_response(self, status: int, message: str) -> tuple[int, str, bytes]:
        return status, "application/json", json.dumps({"error": message}, separators=(",", ":")).encode("utf-8")


class FixtureHTTPServer(ThreadingHTTPServer):
    def server_bind(self) -> None:
        TCPServer.server_bind(self)
        host, port = self.server_address[:2]
        self.server_name, self.server_port = str(host), int(port)


class FixtureHandler(BaseHTTPRequestHandler):
    store: FixtureStore

    def do_POST(self) -> None:
        if self.path != "/v1/chat/completions":
            self.send_error(404)
            return
        raw_body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        try:
            body = json.loads(raw_body.decode("utf-8"))
        except json.JSONDecodeError:
            self.send_error(400, "invalid json")
            return
        try:
            status, content_type, data = self.store.response_for(body)
        except Exception as error:
            status, content_type, data = self.store.error_response(500, str(error))

        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, format: str, *args: Any) -> None:
        return


def scenario_key(body: dict[str, Any]) -> str:
    messages = body.get("messages", [])
    text = flatten_messages(messages).lower()
    names = tool_names(body.get("tools") or [])

    if "save_conversation_metadata" in names:
        return "conversation_metadata"
    if "save_chat_template" in names:
        return "template_rewrite" if "[current template name]" in text and "weekly status" in text else "template_generation"
    if not body.get("stream", False):
        return "cache_usage"
    for name in REMINDER_TOOLS:
        if name in names:
            return f"reminder_{name}"
    if {"lookup_population", "add_numbers"}.issubset(names):
        return f"tool_population_round_{len(tool_outputs(messages))}"
    if "add_numbers" in names:
        return "tool_add_numbers_call"
    if "add_numbers" in text and "42" in text:
        return "tool_add_numbers_final"
    if "professional conversation summarization assistant" in text or "project atlas ships" in text:
        return "conversation_compression"
    for needles, key in TEXT_SCENARIOS:
        if all(needle in text for needle in needles):
            return key
    raise ValueError("unclassified online e2e request; add an explicit scenario key before recording")


def flatten_messages(messages: list[dict[str, Any]]) -> str:
    values: list[str] = []
    for message in messages:
        content = message.get("content")
        if isinstance(content, str):
            values.append(content)
        elif isinstance(content, list):
            values.extend(part["text"] for part in content if isinstance(part, dict) and isinstance(part.get("text"), str))
    return "\n".join(values)


def tool_outputs(messages: list[dict[str, Any]]) -> list[str]:
    return [m.get("content", "") for m in messages if m.get("role") == "tool" and isinstance(m.get("content"), str)]


def tool_names(tools: list[dict[str, Any]]) -> set[str]:
    return {
        fn["name"]
        for tool in tools
        if isinstance(fn := tool.get("function"), dict) and isinstance(fn.get("name"), str)
    }


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--port-file", required=True)
    parser.add_argument("--fixture-dir", required=True)
    parser.add_argument("--mode", choices=["replay", "record"], default="replay")
    parser.add_argument("--upstream-endpoint", default="https://api.fireworks.ai/inference/v1/chat/completions")
    parser.add_argument("--upstream-model")
    args = parser.parse_args()

    FixtureHandler.store = FixtureStore(
        Path(args.fixture_dir), args.mode, args.upstream_endpoint, args.upstream_model, os.environ.get("FIREWORKS_API_KEY")
    )
    server = FixtureHTTPServer((args.host, args.port), FixtureHandler)
    host, port = server.server_address
    Path(args.port_file).write_text(f"http://{host}:{port}/v1/chat/completions\n", encoding="utf-8")
    server.serve_forever()


if __name__ == "__main__":
    main()
