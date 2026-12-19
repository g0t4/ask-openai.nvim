"""Trace writer for clankerd: appends JSON events per line to a trace file."""

from __future__ import annotations

from langchain_openai_compatible import JsonlTrace

from tools.clankerd.config import traces_dir
from tools.clankerd.logger import get_logger

logger = get_logger(__name__)


class TraceWriter(JsonlTrace):
    """Keep tracing best-effort when the daemon cannot write an event."""

    def __init__(self, trace_id: str | None = None) -> None:
        super().__init__(traces_dir(), trace_id)

    def _write(self, event: dict) -> None:
        try:
            super()._write(event)
        except OSError as error:
            logger.warning("trace write failed: %s", error)
