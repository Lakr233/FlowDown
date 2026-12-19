#!/usr/bin/env python3
"""Scripted OpenAI-compatible chat completions server for the fd6-seed test suites.

It answers in DeepSeek's streaming wire format (reasoning_content and content deltas, tool_calls deltas split
across chunks, finish chunk carrying usage, `data: [DONE]`), replaying the chunking of real DeepSeek replies
recorded by fdconv_seed_record.py where a template fits. The reply is picked by the scenario marker the test
puts in a user message (`[seed:NAME]`), the turn (how many user messages carry that marker) and the round
(how many assistant messages follow the last of them). Scenarios can also return HTTP 500, end the stream
with an error event, stall until the client goes away, emit Gemini-style `extra_content` on tool calls and
stream a generated image.

Standard library only. Binds 127.0.0.1 on a free port and writes the chat completions URL to --port-file.
"""

from __future__ import annotations

import argparse
import base64
import json
import random
import re
import struct
import sys
import threading
import time
import uuid
import zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Callable

MARKER_RE = re.compile(r"\[seed:([a-z0-9][a-z0-9-]*)\]")
TOKEN_RE = re.compile(
    r"[\u3400-\u9fff\uf900-\ufaff]{1,2}|[\u3000-\u303f\uff00-\uffef]|\s*[A-Za-z]+|\s*[0-9]{1,3}|\s+|[\U0001F000-\U0001FAFF]\uFE0F?|."
)
FINGERPRINT = "73542ed2c8053d571c85d712aa4ac397"


def log(message: str) -> None:
    print(message, file=sys.stderr, flush=True)


# MARK: - Templates


class Templates:
    def __init__(self, fixture_dir: Path) -> None:
        self.data: dict[str, dict[str, Any]] = {}
        for path in sorted(fixture_dir.glob("*.json")):
            self.data[path.stem] = json.loads(path.read_text(encoding="utf-8"))

    def deltas(self, name: str) -> list[tuple[str, str]]:
        return [(d[0], d[1]) for d in self.data[name]["deltas"] if d[0] in ("r", "c")]

    def text(self, name: str, kind: str = "c") -> str:
        return "".join(t for k, t in self.deltas(name) if k == kind)


def tokenize(text: str) -> list[str]:
    return TOKEN_RE.findall(text)


def slices(text: str, size: int) -> list[str]:
    return [text[i : i + size] for i in range(0, len(text), size)]


def split_arguments(arguments: str) -> list[str]:
    """Splits tool arguments the way DeepSeek streams them: `{"`, `city`, `"`, `: "`, `Tokyo`, `"`, `}`."""
    pieces = re.findall(r'\{"|": "|", "|":|"\}|\s*[A-Za-z]+|\s*[0-9]+|[^A-Za-z0-9]', arguments)
    return pieces if "".join(pieces) == arguments else slices(arguments, 4)


def tool_call_id(index: int) -> str:
    alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
    return f"call_{index:02d}_" + "".join(random.choice(alphabet) for _ in range(24))


def make_png(width: int, height: int, seed: int) -> bytes:
    """A small RGBA gradient PNG, written with zlib so no imaging library is needed."""
    rows = bytearray()
    for y in range(height):
        rows.append(0)
        for x in range(width):
            rows += bytes(((x * 255 // width + seed * 40) % 256, (y * 255 // height) % 256, (seed * 77) % 256, 255))

    def chunk(kind: bytes, payload: bytes) -> bytes:
        return struct.pack(">I", len(payload)) + kind + payload + struct.pack(">I", zlib.crc32(kind + payload) & 0xFFFFFFFF)

    header = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(bytes(rows), 9)) + chunk(b"IEND", b"")


# MARK: - Plans


class Plan:
    """What one response streams. Pieces are (kind, text) with kind "r" for reasoning and "c" for content."""

    def __init__(self) -> None:
        self.pieces: list[tuple[str, str]] = []
        self.tool_calls: list[dict[str, Any]] = []
        self.images: list[str] = []
        self.finish = "stop"
        self.http_error: tuple[int, dict[str, Any]] | None = None
        self.stream_error: dict[str, Any] | None = None
        self.stall_after: int | None = None
        self.reasoning_seconds = 0.0

    def reason(self, text: str) -> "Plan":
        self.pieces += [("r", t) for t in tokenize(text)]
        return self

    def say(self, text: str, size: int | None = None) -> "Plan":
        parts = slices(text, size) if size else tokenize(text)
        self.pieces += [("c", t) for t in parts]
        return self

    def template(self, templates: Templates, name: str, kinds: str = "rc") -> "Plan":
        self.pieces += [(k, t) for k, t in templates.deltas(name) if k in kinds]
        return self

    def call(self, name: str, arguments: dict[str, Any] | str, gemini: bool = False) -> "Plan":
        args = arguments if isinstance(arguments, str) else json.dumps(arguments, ensure_ascii=False)
        self.tool_calls.append({"name": name, "arguments": args, "gemini": gemini})
        self.finish = "tool_calls"
        return self


class Context:
    def __init__(self, scenario: str, turn: int, round_: int, attempt: int, model: str, tools: list[str], port: int, body: dict[str, Any]) -> None:
        self.scenario = scenario
        self.turn = turn
        self.round = round_
        self.attempt = attempt
        self.model = model
        self.tools = tools
        self.port = port
        self.body = body

    def count_parts(self, part_type: str) -> int:
        total = 0
        for message in self.body.get("messages", []):
            content = message.get("content")
            if isinstance(content, list):
                total += sum(1 for part in content if isinstance(part, dict) and part.get("type") == part_type)
        return total


def message_text(message: dict[str, Any]) -> str:
    content = message.get("content")
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "\n".join(part.get("text", "") for part in content if isinstance(part, dict))
    return ""


# MARK: - Scenarios

LOREM_EN = (
    "Durable storage needs a clear story for what happens when power fails halfway through a write. "
    "A journal records intent first, then applies it, so recovery can always finish or undo the change. "
)


def english_answer(templates: Templates, label: str) -> str:
    return f"**{label}**\n\n" + templates.text("chat_en")


def scenario_chat_zh(ctx: Context, t: Templates) -> Plan:
    if ctx.turn == 1:
        return Plan().template(t, "chat_zh_markdown")
    if ctx.turn == 2:
        return Plan().template(t, "chat_en")
    return Plan().say("\u597d\u7684\uff0c\u5df2\u7ecf\u8bb0\u4e0b\u4e86 \U0001F44D \u2014 \u4e0b\u6b21\u89c1\uff01")


def scenario_reasoning(ctx: Context, t: Templates) -> Plan:
    name = "reasoner_zh" if ctx.turn % 2 == 1 else "reasoner_en"
    plan = Plan().template(t, name)
    plan.reasoning_seconds = 2.3
    return plan


EDGE_REPLIES = [
    # Right-to-left scripts mixed with emoji sequences.
    "\u0645\u0631\u062d\u0628\u064b\u0627 \u0628\u0627\u0644\u0639\u0627\u0644\u0645! \u05e9\u05dc\u05d5\u05dd \u05e2\u05d5\u05dc\u05dd! "
    "Mixed \u202bRTL \u05e2\u05d1\u05e8\u05d9\u05ea\u202c text, family \U0001F468\u200D\U0001F469\u200D\U0001F467\u200D\U0001F466, "
    "flags \U0001F1EF\U0001F1F5\U0001F1EB\U0001F1F7, skin tones \U0001F44B\U0001F3FD and keycap 1\uFE0F\u20E3.",
    "\U0001F44D",
    "Unclosed fence follows, with zero-width\u200b\u200bspaces and combining marks: e\u0301 a\u0308 \u0928\u093f\n\n```swift\nlet x = 1\n// the fence never closes",
    "\n \n",
    "| \u5217 A | Column B | \u0639\u0645\u0648\u062f |\n|---|:---:|--:|\n| `code` | **bold** | $e^{i\\pi}+1=0$ |\n| \U0001F600 | \u2014 | \\| pipe |\n\n> quote\n>> nested\n\n- [ ] todo\n- [x] done",
    "",
]


def scenario_edge_text(ctx: Context, t: Templates) -> Plan:
    index = (ctx.turn - 1) % len(EDGE_REPLIES)
    text = EDGE_REPLIES[index]
    if text == "":
        return Plan().reason("Only thinking, no visible answer this time.")
    return Plan().say(text)


def scenario_long_reply(ctx: Context, t: Templates) -> Plan:
    zh = t.text("chat_zh_markdown")
    en = t.text("chat_en")
    parts: list[str] = ["# Long reply (seed)\n"]
    index = 0
    while sum(len(p.encode("utf-8")) for p in parts) < 120 * 1024:
        index += 1
        body = zh if index % 2 else en
        parts.append(f"\n\n## Part {index}\n\n{body}\n\n```text\nchecksum {index:04d} {'#' * (index % 40)}\n```\n")
    return Plan().say("".join(parts), size=48)


def scenario_parallel_tools(ctx: Context, t: Templates) -> Plan:
    if ctx.round == 0:
        return (
            Plan()
            .say("I'll look through your other conversations, open the two pictures in your shared folder and read the page at the same time.")
            .call("flowdown_script", {"script": "var list = FlowDown.listConversations({limit: 3});\nreturn list.map(function (c) { return c.title; });", "timeout": 10, "reason": "List recent chats"})
            .call("flowdown_script", {"script": 'var a = FlowDown.readImage("photo.jpg");\nvar b = FlowDown.readImage("alpha.png");\nreturn [a.width, b.width];', "reason": "Open the pictures"})
            .call("scrape_web_page", {"url": "notaurl", "reason": "Read the page"})
        )
    return Plan().say(english_answer(t, "Summary after three parallel calls"))


def scenario_tool_failures(ctx: Context, t: Templates) -> Plan:
    if ctx.round == 0:
        plan = Plan().reason("The user wants the calendar, the weather and a script run. I will call all three tools; the weather tool may not exist.")
        plan.call("query_calendar_events", {"start_date": "2026-12-15", "end_date": "2026-12-22", "reason": "Check next week"}, gemini=True)
        plan.call("get_weather", {"city": "Tokyo"}, gemini=True)
        plan.call("flowdown_script", {"script": 'throw new Error("seed failure: the disk is full")', "reason": "Run the cleanup"}, gemini=True)
        return plan
    return Plan().say("None of the three calls worked: the calendar call was declined, there is no weather tool, and the script failed. \u26a0\ufe0f")


def scenario_tool_cancel(ctx: Context, t: Templates) -> Plan:
    if ctx.round == 0:
        return Plan().say("Running the long job now.").call("flowdown_script", {"script": "var n = 0; for (var i = 0; i < 1000; i++) { n += i; } return n;", "reason": "Long job"})
    return Plan().say("Done.")


def scenario_tool_round_limit(ctx: Context, t: Templates) -> Plan:
    plan = Plan()
    if ctx.round % 16 == 0:
        plan.say(f"Trying again (round {ctx.round + 1}).")
    return plan.call("scrape_web_page", {"url": f"bad-url-{ctx.round + 1}"})


def scenario_generated_image(ctx: Context, t: Templates) -> Plan:
    png = make_png(96, 64, ctx.turn)
    url = "data:image/png;base64," + base64.b64encode(png).decode("ascii")
    plan = Plan()
    if ctx.turn % 2 == 1:
        plan.say("Here is the picture you asked for \U0001F3A8")
    plan.images.append(url)
    return plan


def scenario_errors(ctx: Context, t: Templates) -> Plan:
    plan = Plan()
    if ctx.turn == 1:
        plan.http_error = (500, {"error": {"message": "Internal server error (seed scenario)", "type": "server_error", "param": None, "code": "internal_error"}})
        return plan
    if ctx.turn == 2:
        plan.reason("Let me think about this carefully before answering")
        plan.stream_error = {"error": {"message": "Stream interrupted: upstream overloaded (seed scenario)", "type": "service_unavailable_error", "param": None, "code": "overloaded"}}
        return plan
    return plan.say("Back to normal now. \u2705")


def scenario_cancel_stream(ctx: Context, t: Templates) -> Plan:
    plan = Plan().reason("Planning a long answer").say("This answer will be cut short because the user stops it")
    plan.stall_after = len(plan.pieces)
    return plan


def scenario_retry(ctx: Context, t: Templates) -> Plan:
    if ctx.turn >= 2:
        return Plan().say("Glad that version works for you. \U0001F44D")
    styles = ["plain", "bulleted", "with an emoji", "in one sentence", "formal"]
    style = styles[(ctx.attempt - 1) % len(styles)]
    return Plan().reason(f"Attempt {ctx.attempt}: answer {style}.").say(f"Version {ctx.attempt} ({style}): " + LOREM_EN)


def scenario_edit_delete(ctx: Context, t: Templates) -> Plan:
    return Plan().say(f"Reply to message {ctx.turn} (attempt {ctx.attempt}). " + LOREM_EN)


def scenario_attachments(ctx: Context, t: Templates) -> Plan:
    images = ctx.count_parts("image_url")
    audio = ctx.count_parts("input_audio")
    names = re.findall(r"^\[([^\]\n]+)\]", "\n".join(message_text(m) for m in ctx.body.get("messages", []) if m.get("role") == "user"), re.M)
    listed = ", ".join(n for n in names if not n.startswith("seed:"))
    return Plan().say(f"I received {images} image(s) and {audio} audio clip(s) in this request. Text attachments: {listed or 'none'}.")


def scenario_prompt_cache_trim(ctx: Context, t: Templates) -> Plan:
    # Trimmed requests no longer show every earlier turn, so the user text names the turn.
    users = [message_text(m) for m in ctx.body.get("messages", []) if m.get("role") == "user"]
    found = re.search(r"Turn (\d+):", users[-1]) if users else None
    turn = int(found.group(1)) if found else ctx.turn
    return Plan().say(f"Turn {turn}. " + (LOREM_EN * 40), size=32)


def scenario_prompt_cache_reset(ctx: Context, t: Templates) -> Plan:
    return Plan().say(f"Turn {ctx.turn}: noted. The cache state is whatever the client decided.")


def scenario_template(ctx: Context, t: Templates) -> Plan:
    return Plan().say("Bonjour ! \u2192 Hello! (translated by the seed template)")


def scenario_default(ctx: Context, t: Templates) -> Plan:
    return Plan().template(t, "chat_en" if ctx.turn % 2 else "chat_zh_markdown")


SCENARIOS: dict[str, Callable[[Context, Templates], Plan]] = {
    "chat-zh": scenario_chat_zh,
    "reasoning": scenario_reasoning,
    "edge-text": scenario_edge_text,
    "long-reply": scenario_long_reply,
    "parallel-tools": scenario_parallel_tools,
    "tool-failures": scenario_tool_failures,
    "tool-cancel": scenario_tool_cancel,
    "tool-round-limit": scenario_tool_round_limit,
    "generated-image": scenario_generated_image,
    "errors": scenario_errors,
    "cancel-stream": scenario_cancel_stream,
    "retry-restore": scenario_retry,
    "edit-delete": scenario_edit_delete,
    "attachments-vision": scenario_attachments,
    "attachments-text": scenario_attachments,
    "prompt-cache-trim": scenario_prompt_cache_trim,
    "prompt-cache-reset": scenario_prompt_cache_reset,
    "template": scenario_template,
}


# MARK: - Server


class SeedServer(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, address: tuple[str, int], templates: Templates) -> None:
        super().__init__(address, Handler)
        self.templates = templates
        self.lock = threading.Lock()
        self.attempts: dict[tuple[str, int, int], int] = {}
        self.request_count = 0

    def next_attempt(self, key: tuple[str, int, int]) -> int:
        with self.lock:
            self.request_count += 1
            self.attempts[key] = self.attempts.get(key, 0) + 1
            return self.attempts[key]


class Handler(BaseHTTPRequestHandler):
    server: SeedServer
    protocol_version = "HTTP/1.1"

    def log_message(self, format: str, *args: Any) -> None:  # noqa: A002 - signature from BaseHTTPRequestHandler
        return

    def do_GET(self) -> None:  # noqa: N802
        if self.path.rstrip("/").endswith("/models"):
            body = {"object": "list", "data": [{"id": m, "object": "model", "owned_by": "deepseek"} for m in ("deepseek-chat", "deepseek-reasoner")]}
            return self.send_json(200, body)
        if self.path == "/healthz":
            return self.send_json(200, {"ok": True})
        return self.send_json(404, {"error": {"message": "not found"}})

    def do_POST(self) -> None:  # noqa: N802
        length = int(self.headers.get("Content-Length") or 0)
        try:
            body = json.loads(self.rfile.read(length) or b"{}")
        except json.JSONDecodeError:
            return self.send_json(400, {"error": {"message": "invalid JSON body", "type": "invalid_request_error"}})
        if not self.path.rstrip("/").endswith("chat/completions"):
            return self.send_json(404, {"error": {"message": "not found"}})
        model = str(body.get("model") or "deepseek-chat")
        reasoner = "reasoner" in model
        plan, label = self.plan_for(body, model)
        log(f"[fdseed] {label} model={model} messages={len(body.get('messages', []))}")
        if plan.http_error:
            status, payload = plan.http_error
            return self.send_json(status, payload)
        if body.get("stream"):
            return self.stream(plan, model, reasoner, body)
        return self.send_json(200, self.non_stream(plan, model))

    # Picks the plan: metadata and compression requests are recognised by their shape, everything else by marker.
    def plan_for(self, body: dict[str, Any], model: str) -> tuple[Plan, str]:
        messages = body.get("messages", [])
        tools = [((tool.get("function") or {}).get("name") or "") for tool in body.get("tools") or []]
        templates = self.server.templates
        system_text = "\n".join(message_text(m) for m in messages if m.get("role") in ("system", "developer"))
        all_user = "\n".join(message_text(m) for m in messages if m.get("role") == "user")

        if "save_conversation_metadata" in tools:
            found = MARKER_RE.findall(all_user)
            scenario = found[-1] if found else "conversation"
            icons = {"auto-rename": "\U0001F98A", "template": "\U0001F310"}
            title = f"Seed {scenario} renamed"
            return Plan().call("save_conversation_metadata", {"title": title, "icon": icons.get(scenario, "\U0001F4AC")}), f"metadata scenario={scenario}"
        if "summarization assistant" in system_text:
            summary = "## Summary\n\n- The user asked for a word-count tutorial in Python \U0001F4CA\n- The assistant explained `collections.Counter` with a code sample and a comparison table\n- Follow-up: a short English explanation of write-ahead logging\n\n**Open items:** none."
            return Plan().say(summary), "compress"

        marker_index = None
        scenario = None
        turn = 0
        for index, message in enumerate(messages):
            if message.get("role") != "user":
                continue
            found = MARKER_RE.findall(message_text(message))
            if found:
                scenario = found[-1]
                marker_index = index
                turn += 1
        if scenario is None or marker_index is None:
            return Plan().template(templates, "chat_en"), "unmarked"
        round_ = sum(1 for m in messages[marker_index + 1 :] if m.get("role") == "assistant")
        attempt = self.server.next_attempt((scenario, turn, round_))
        ctx = Context(scenario, turn, round_, attempt, model, tools, self.server.server_address[1], body)
        handler = SCENARIOS.get(scenario, scenario_default)
        return handler(ctx, templates), f"scenario={scenario} turn={turn} round={round_} attempt={attempt}"

    def envelope(self, completion_id: str, created: int, model: str, delta: dict[str, Any], finish: str | None = None, usage: Any = None) -> dict[str, Any]:
        return {
            "id": completion_id,
            "object": "chat.completion.chunk",
            "created": created,
            "model": model,
            "system_fingerprint": FINGERPRINT,
            "choices": [{"index": 0, "delta": delta, "logprobs": None, "finish_reason": finish}],
            "usage": usage,
        }

    def stream(self, plan: Plan, model: str, reasoner: bool, body: dict[str, Any]) -> None:
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        completion_id = str(uuid.uuid4())
        created = int(time.time())

        def send(payload: Any) -> None:
            data = payload if isinstance(payload, str) else json.dumps(payload, ensure_ascii=False, separators=(",", ":"))
            self.wfile.write(f"data: {data}\n\n".encode("utf-8"))
            self.wfile.flush()

        try:
            first = {"role": "assistant", "content": None, "reasoning_content": ""} if reasoner else {"role": "assistant", "content": ""}
            send(self.envelope(completion_id, created, model, first))
            reasoning_pieces = sum(1 for kind, _ in plan.pieces if kind == "r")
            reasoning_pause = plan.reasoning_seconds / reasoning_pieces if reasoning_pieces else 0
            completion_text = ""
            for index, (kind, text) in enumerate(plan.pieces):
                if plan.stall_after is not None and index >= plan.stall_after:
                    break
                if kind == "r":
                    delta = {"content": None, "reasoning_content": text}
                    if reasoning_pause:
                        time.sleep(reasoning_pause)
                else:
                    delta = {"content": text, "reasoning_content": None} if reasoner else {"content": text}
                completion_text += text
                send(self.envelope(completion_id, created, model, delta))
            if plan.stall_after is not None:
                # Keep the connection open, as a stalled upstream would, until the client cancels.
                deadline = time.time() + 120
                while time.time() < deadline:
                    time.sleep(0.5)
                    self.wfile.write(b": keep-alive\n\n")
                    self.wfile.flush()
                return
            for image in plan.images:
                send(self.envelope(completion_id, created, model, {"content": "", "images": [{"type": "image_url", "image_url": {"url": image}}]}))
            for index, call in enumerate(plan.tool_calls):
                head: dict[str, Any] = {"index": index, "id": tool_call_id(index), "type": "function", "function": {"name": call["name"], "arguments": ""}}
                if call["gemini"]:
                    signature = base64.b64encode(f"seed-thought-signature-{index}-{uuid.uuid4()}".encode()).decode("ascii")
                    head["extra_content"] = {"google": {"thought_signature": signature}}
                send(self.envelope(completion_id, created, model, {"tool_calls": [head]}))
                for piece in split_arguments(call["arguments"]):
                    send(self.envelope(completion_id, created, model, {"tool_calls": [{"index": index, "function": {"arguments": piece}}]}))
                completion_text += call["arguments"]
            if plan.stream_error:
                send(plan.stream_error)
                return
            prompt_tokens = max(1, len(json.dumps(body.get("messages", []), ensure_ascii=False)) // 4)
            completion_tokens = max(1, len(completion_text) // 3)
            usage: dict[str, Any] = {
                "prompt_tokens": prompt_tokens,
                "completion_tokens": completion_tokens,
                "total_tokens": prompt_tokens + completion_tokens,
                "prompt_tokens_details": {"cached_tokens": 0},
                "prompt_cache_hit_tokens": 0,
                "prompt_cache_miss_tokens": prompt_tokens,
            }
            if reasoner:
                usage["completion_tokens_details"] = {"reasoning_tokens": max(0, sum(len(t) for k, t in plan.pieces if k == "r") // 3)}
            last = {"content": "", "reasoning_content": None} if reasoner else {"content": ""}
            send(self.envelope(completion_id, created, model, last, plan.finish, usage))
            send("[DONE]")
        except (BrokenPipeError, ConnectionResetError):
            log("[fdseed] client went away")

    def non_stream(self, plan: Plan, model: str) -> dict[str, Any]:
        content = "".join(t for k, t in plan.pieces if k == "c")
        reasoning = "".join(t for k, t in plan.pieces if k == "r")
        message: dict[str, Any] = {"role": "assistant", "content": content or None}
        if reasoning:
            message["reasoning_content"] = reasoning
        if plan.tool_calls:
            message["tool_calls"] = [
                {"index": i, "id": tool_call_id(i), "type": "function", "function": {"name": c["name"], "arguments": c["arguments"]}}
                for i, c in enumerate(plan.tool_calls)
            ]
        return {
            "id": str(uuid.uuid4()),
            "object": "chat.completion",
            "created": int(time.time()),
            "model": model,
            "system_fingerprint": FINGERPRINT,
            "choices": [{"index": 0, "message": message, "logprobs": None, "finish_reason": plan.finish}],
            "usage": {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2},
        }

    def send_json(self, status: int, payload: Any) -> None:
        data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fixture-dir", required=True, type=Path)
    parser.add_argument("--port-file", required=True, type=Path)
    parser.add_argument("--port", type=int, default=0)
    args = parser.parse_args()
    server = SeedServer(("127.0.0.1", args.port), Templates(args.fixture_dir))
    host, port = server.server_address[:2]
    args.port_file.parent.mkdir(parents=True, exist_ok=True)
    args.port_file.write_text(f"http://{host}:{port}/v1/chat/completions\n", encoding="utf-8")
    log(f"[fdseed] listening on {host}:{port} with {len(server.templates.data)} templates")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
