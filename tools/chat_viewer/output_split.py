"""Where the model spends its output tokens: reasoning vs tool calls vs content.

Backends report one output total (``completion_tokens``) and, for some, a
``reasoning_tokens`` detail. Nothing reports tool-call tokens, so those are
estimated from the tool-call payload text (tool name + arguments) and the
content bucket becomes whatever is left of the reported total.

The other half of the story is the input side: "unique input" tokens are the
prompt tokens the model actually had to process, i.e. prompt tokens minus cached
tokens. Cached-vs-miss bookkeeping is deliberately ignored here — a cache hit is
still context the model read, but it cost nothing to produce, so only the new
tokens are compared against the output.
"""

import json
from dataclasses import dataclass
from typing import Any

# Rough tokenizer-free heuristic used only for the tool-call estimate. The
# content bucket absorbs the error, so the total always matches the reported one.
CHARS_PER_TOKEN = 4.0


def _text_length(value: Any) -> int:
    """Character count of a tool-call field, whether it holds text or a structure."""
    if value is None:
        return 0
    if isinstance(value, str):
        return len(value)
    # Arguments are normally a JSON string; be tolerant of an already-decoded dict.
    return len(json.dumps(value, separators=(',', ':'), default=str))


def tool_call_payload_length(tool_call: dict[str, Any]) -> int:
    """Characters the model emitted to invoke a tool: its name plus its arguments."""
    function = tool_call.get('function') or {}
    name = function.get('name') or tool_call.get('name') or ''
    return len(str(name)) + _text_length(function.get('arguments', tool_call.get('arguments')))


def estimate_tool_call_tokens(tool_calls: list[dict[str, Any]]) -> int:
    """Estimate the output tokens a turn spent on tool calls.

    An empty list is a real answer of 0: the turn spent its output on reasoning
    or content instead.
    """
    characters = sum(tool_call_payload_length(tool_call) for tool_call in tool_calls)
    return round(characters / CHARS_PER_TOKEN)


def tool_call_tokens_for_message(message: Any) -> int:
    """Tool-call tokens for an assistant message (raw dict or ``TraceMessageDTO``).

    The nvim harness always records ``tool_calls`` on assistant messages (empty
    when the model invoked nothing), so a missing field means no tool calls.
    """
    raw = getattr(message, 'raw', message)
    if not isinstance(raw, dict):
        return 0
    return estimate_tool_call_tokens(raw.get('tool_calls') or [])


@dataclass(frozen=True)
class OutputTokenSplit:
    """One turn's output, broken into the three buckets.

    ``None`` means "the backends did not tell us"; it is never silently treated
    as 0, because a fabricated 0 would move the other buckets' shares around.
    """

    predicted_tokens: int | None = None
    reasoning_tokens: int | None = None
    tool_call_tokens: int = 0
    content_tokens: int | None = None

    @property
    def is_complete(self) -> bool:
        """True when every bucket is known, so the shares add up to the total."""
        return all(value is not None for value in (
            self.predicted_tokens, self.reasoning_tokens,
            self.tool_call_tokens, self.content_tokens))

    def share_of_output(self, bucket: str) -> float | None:
        """What fraction of the reported output this bucket took (0.0-1.0)."""
        value = getattr(self, bucket)
        total = self.predicted_tokens
        if value is None or not total:
            return None
        return value / total


def split_output_tokens(
    predicted_tokens: int | None,
    reasoning_tokens: int | None = None,
    tool_call_tokens: int = 0,
) -> OutputTokenSplit:
    """Split a reported output total into reasoning, tool calls and content.

    Content is the remainder, so the three buckets always reconcile with the
    reported total. Reasoning is only subtracted when it was reported, and the
    remainder is floored at 0 when the tool-call estimate overshoots (it is a
    heuristic, so an overestimate is possible on tool-heavy turns).
    """
    if predicted_tokens is None:
        return OutputTokenSplit()

    reasoning = reasoning_tokens if reasoning_tokens is not None else 0
    content = predicted_tokens - reasoning - tool_call_tokens
    return OutputTokenSplit(
        predicted_tokens=predicted_tokens,
        reasoning_tokens=reasoning_tokens,
        tool_call_tokens=tool_call_tokens,
        content_tokens=max(0, content),
    )


def sum_output_splits(splits: list[OutputTokenSplit]) -> OutputTokenSplit:
    """Add splits across turns, keeping any bucket None if some turn lacks it."""
    def _sum(values: list[int | None]) -> int | None:
        if not values:
            return None
        return sum(values) if all(value is not None for value in values) else None

    return OutputTokenSplit(
        predicted_tokens=_sum([s.predicted_tokens for s in splits]),
        reasoning_tokens=_sum([s.reasoning_tokens for s in splits]),
        tool_call_tokens=sum([s.tool_call_tokens for s in splits]),
        content_tokens=_sum([s.content_tokens for s in splits]),
    )


def ratio(numerator: int | None, denominator: int | None) -> float | None:
    """``numerator`` as a multiple of ``denominator``; None when it cannot be computed."""
    if numerator is None or denominator in (None, 0):
        return None
    return numerator / denominator


def sum_unique_input_tokens(uncached_values: list[int | None]) -> int | None:
    """Total prompt tokens that were not already cached, or None if any turn lacks it.

    Cache hits are excluded on purpose: they were produced earlier and cost
    nothing this turn, so "unique input" is what the model had to read anew.
    """
    if any(value is None for value in uncached_values):
        return None
    return sum(uncached_values)
