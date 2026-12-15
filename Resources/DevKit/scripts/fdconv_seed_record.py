#!/usr/bin/env python3
"""Records a handful of real DeepSeek streaming replies as templates for fdconv_seed_server.py.

The API key is read from the first line of stdin and only ever placed in the Authorization header
of the outgoing request. It is never printed, logged or written anywhere. Usage:

    password-book get "DeepSeek API" --field "API Key" | \
        python3 Resources/DevKit/scripts/fdconv_seed_record.py --out Resources/DevKit/fixtures/fdconv_seed

Each fixture keeps response bodies only: the delta sequence with its original chunk boundaries, one
verbatim sample of every distinct chunk shape (first chunk, tool-call chunks, finish chunk, usage
chunk) so the replay server can reproduce DeepSeek's wire format, and the recording date. Request
headers are never stored; the prompt is stored so the template is self-describing.
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import sys
import urllib.request
from pathlib import Path
from typing import Any

ENDPOINT = "https://api.deepseek.com/chat/completions"

# Prompts are escaped so the script itself stays ASCII (repository rule for scripts).
ZH_MARKDOWN_PROMPT = (
    "\u8bf7\u7528 Markdown \u5199\u4e00\u7bc7\u7b80\u77ed\u7684\u6559\u7a0b\uff1a\u5982\u4f55\u7528 Python "
    "\u7edf\u8ba1\u4e00\u4e2a\u6587\u672c\u6587\u4ef6\u91cc\u6bcf\u4e2a\u5355\u8bcd\u51fa\u73b0\u7684\u6b21\u6570\u3002"
    "\u8981\u6c42\uff1a\u6709\u4e8c\u7ea7\u6807\u9898\u3001\u4e00\u4e2a Python \u4ee3\u7801\u5757\u3001\u4e00\u4e2a\u5bf9\u6bd4"
    "\u4e0d\u540c\u65b9\u6cd5\u7684\u8868\u683c\uff0c\u5e76\u5728\u5408\u9002\u7684\u5730\u65b9\u4f7f\u7528\u4e00\u4e9b emoji\u3002"
    "\u63a7\u5236\u5728 600 \u5b57\u4ee5\u5185\u3002"
)
EN_PROMPT = (
    "In about 150 words, explain what a write-ahead log is in a database and why SQLite uses one. "
    "Use one short bulleted list."
)
REASONER_ZH_PROMPT = "\u4e00\u4e2a\u6570\u5217\u7684\u524d\u4e09\u9879\u662f 2\u30016\u300112\uff0c\u7b2c\u56db\u9879\u6700\u53ef\u80fd\u662f\u591a\u5c11\uff1f\u8bf7\u7b80\u8981\u8bf4\u660e\u7406\u7531\u3002"
REASONER_PROMPT = "Which is larger, 9.11 or 9.9? Answer in one sentence."
TOOLS_PROMPT = "What's the weather like in Tokyo and in Paris right now? Check both cities."
REASONER_TOOLS_PROMPT = "What time is it in Shanghai right now? Use the tool."

WEATHER_TOOL = {
    "type": "function",
    "function": {
        "name": "get_weather",
        "description": "Get the current weather for a city.",
        "parameters": {
            "type": "object",
            "properties": {"city": {"type": "string", "description": "City name, e.g. Tokyo"}},
            "required": ["city"],
        },
    },
}
TIME_TOOL = {
    "type": "function",
    "function": {
        "name": "get_time",
        "description": "Get the current local time in a timezone.",
        "parameters": {
            "type": "object",
            "properties": {"timezone": {"type": "string", "description": "IANA timezone, e.g. Asia/Shanghai"}},
            "required": ["timezone"],
        },
    },
}

CASES: list[dict[str, Any]] = [
    {
        "name": "chat_zh_markdown",
        "body": {"model": "deepseek-chat", "max_tokens": 1400, "messages": [{"role": "user", "content": ZH_MARKDOWN_PROMPT}]},
    },
    {
        "name": "chat_en",
        "body": {"model": "deepseek-chat", "max_tokens": 600, "messages": [{"role": "user", "content": EN_PROMPT}]},
    },
    {
        "name": "reasoner_en",
        "body": {"model": "deepseek-reasoner", "max_tokens": 3000, "messages": [{"role": "user", "content": REASONER_PROMPT}]},
    },
    {
        "name": "reasoner_zh",
        "body": {"model": "deepseek-reasoner", "max_tokens": 4000, "messages": [{"role": "user", "content": REASONER_ZH_PROMPT}]},
    },
    {
        "name": "chat_parallel_tools",
        "body": {
            "model": "deepseek-chat",
            "max_tokens": 400,
            "messages": [{"role": "user", "content": TOOLS_PROMPT}],
            "tools": [WEATHER_TOOL, TIME_TOOL],
        },
    },
    {
        "name": "reasoner_tools",
        "body": {
            "model": "deepseek-reasoner",
            "max_tokens": 3000,
            "messages": [{"role": "user", "content": REASONER_TOOLS_PROMPT}],
            "tools": [WEATHER_TOOL, TIME_TOOL],
        },
        "optional": True,
    },
]


def shape_of(chunk: dict[str, Any]) -> str:
    """Names the shape of a chunk so one verbatim sample of each is kept."""
    if not chunk.get("choices"):
        return "usage" if chunk.get("usage") else "empty"
    choice = chunk["choices"][0]
    delta = choice.get("delta") or {}
    if choice.get("finish_reason"):
        return "finish_with_usage" if chunk.get("usage") else "finish"
    if delta.get("role"):
        return "first"
    if delta.get("tool_calls"):
        call = delta["tool_calls"][0]
        return "tool_call_head" if call.get("id") else "tool_call_arguments"
    if delta.get("reasoning_content") is not None and delta.get("content") is None:
        return "reasoning"
    return "content"


def record(case: dict[str, Any], key: str) -> dict[str, Any]:
    body = dict(case["body"])
    body["stream"] = True
    body["stream_options"] = {"include_usage": True}
    request = urllib.request.Request(
        ENDPOINT,
        data=json.dumps(body).encode("utf-8"),
        method="POST",
        headers={"Content-Type": "application/json", "Authorization": "Bearer " + key, "Accept": "text/event-stream"},
    )
    deltas: list[list[Any]] = []
    samples: dict[str, Any] = {}
    finish_reason = None
    usage = None
    keepalives = 0
    with urllib.request.urlopen(request, timeout=300) as response:
        for raw in response:
            line = raw.decode("utf-8").rstrip("\r\n")
            if not line:
                continue
            if line.startswith(":"):
                keepalives += 1
                continue
            if not line.startswith("data:"):
                continue
            payload = line[5:].strip()
            if payload == "[DONE]":
                break
            chunk = json.loads(payload)
            shape = shape_of(chunk)
            samples.setdefault(shape, chunk)
            if chunk.get("usage"):
                usage = chunk["usage"]
            for choice in chunk.get("choices") or []:
                delta = choice.get("delta") or {}
                if choice.get("finish_reason"):
                    finish_reason = choice["finish_reason"]
                if delta.get("reasoning_content"):
                    deltas.append(["r", delta["reasoning_content"]])
                if delta.get("content"):
                    deltas.append(["c", delta["content"]])
                for call in delta.get("tool_calls") or []:
                    fn = call.get("function") or {}
                    deltas.append(["t", call.get("index"), call.get("id"), fn.get("name"), fn.get("arguments")])
    return {
        "name": case["name"],
        "recorded_at": dt.date.today().isoformat(),
        "source": "api.deepseek.com chat/completions, stream=true (response bodies only, no request headers)",
        "request": {k: v for k, v in body.items() if k not in ("stream", "stream_options")},
        "finish_reason": finish_reason,
        "usage": usage,
        "sse_keepalive_comments": keepalives,
        "samples": samples,
        "deltas": deltas,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--only", nargs="*", default=None)
    args = parser.parse_args()
    key = sys.stdin.readline().strip()
    if not key:
        print("no API key on stdin", file=sys.stderr)
        return 2
    args.out.mkdir(parents=True, exist_ok=True)
    for case in CASES:
        if args.only and case["name"] not in args.only:
            continue
        try:
            fixture = record(case, key)
        except Exception as error:  # noqa: BLE001 - report the case and carry on with the others
            # Never include the request object or headers in the message.
            print(f"{case['name']}: failed ({type(error).__name__}: {getattr(error, 'code', '')})", file=sys.stderr)
            if not case.get("optional"):
                return 1
            continue
        path = args.out / f"{case['name']}.json"
        path.write_text(json.dumps(fixture, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
        print(f"{case['name']}: {len(fixture['deltas'])} deltas, finish={fixture['finish_reason']}, {path.stat().st_size} bytes")
    return 0


if __name__ == "__main__":
    sys.exit(main())
