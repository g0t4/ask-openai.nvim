"""Persist semantic retrieval traces at the shared execution boundary."""

from __future__ import annotations

import json
import re
import time
from dataclasses import asdict, is_dataclass
from pathlib import Path
from typing import Any

import attrs

from logs import get_logger
from logs.xdg import XDG_STATE_HOME


logger = get_logger(__name__)
_UNSAFE_SOURCE = re.compile(r"[^A-Za-z0-9._-]+")


def _source_dir(source: str) -> str:
    return _UNSAFE_SOURCE.sub("_", source).strip("._-") or "unknown"


def _jsonable(value: Any) -> Any:
    if attrs.has(type(value)):
        return attrs.asdict(value, value_serializer=lambda _, __, item: _jsonable(item))
    if is_dataclass(value) and not isinstance(value, type):
        return _jsonable(asdict(value))
    if isinstance(value, list):
        return [_jsonable(item) for item in value]
    if isinstance(value, dict):
        return {key: _jsonable(item) for key, item in value.items()}
    return value


def save_retrieval_trace(
    request: Any,
    response: dict[str, Any],
    *,
    started_ns: int,
    state_home: Path | None = None,
    candidates: list[Any] | None = None,
) -> Path | None:
    """Save one viewer-compatible trace without affecting retrieval success."""
    try:
        now_ns = time.time_ns()
        source = getattr(request, "trace_source", "") or "unknown"
        trace = {
            "session_id": str(now_ns // 1_000),
            "type": "rag",
            "source": source,
            "start_time": now_ns // 1_000_000_000,
            "duration_ms": (time.monotonic_ns() - started_ns) // 1_000_000,
            "request_body": _jsonable(request),
            "response": _jsonable(response),
        }
        if candidates is not None:
            returned_ids = {match.id for match in response["result"]["matches"]}
            trace["candidates"] = [
                {**_jsonable(candidate), "returned": candidate.id in returned_ids}
                for candidate in candidates
            ]
        directory = (state_home or XDG_STATE_HOME()) / "nvim/ask-openai/rag" / _source_dir(source)
        directory.mkdir(parents=True, exist_ok=True)
        collision = 0
        while True:
            suffix = f"-{collision}" if collision else ""
            path = directory / f"{trace['session_id']}{suffix}-trace.json"
            try:
                with path.open("x", encoding="utf-8") as output:
                    output.write(json.dumps(trace, indent=2, ensure_ascii=False) + "\n")
                break
            except FileExistsError:
                collision += 1
        return path
    except (OSError, TypeError, ValueError) as error:
        logger.warning(f"failed to save semantic grep trace: {error}")
        return None
