"""Parse and format model inference timings from trace data."""
import rich

from dataclasses import dataclass
from typing import Any, Literal

from langchain_openai_compatible.stats import acceptance_rate, calculate_report_stats, uncached_tokens


USAGE_BACKENDS = ("sglang", "vllm", "openai")
FLAT_TIMING_BACKENDS = ("llama-server", "muse-inference", "basalt")


@dataclass
class AssistantMessageTimingsDTO:
    """Parsed timing information from a model inference response."""

    prompt_tokens: int = 0
    predicted_tokens: int = 0
    cached_tokens: int | None = None
    draft_tokens: int | None = None
    draft_tokens_accepted: int | None = None
    prompt_ms: float = 0.0
    predicted_ms: float = 0.0
    prompt_tokens_per_second: float = 0.0
    predicted_tokens_per_second: float = 0.0
    backend: Literal["llama-server", "muse-inference", "basalt", "vllm", "sglang", "openai"] = "llama-server"
    time_to_first_token_ms: float | None = None
    queue_time_ms: float | None = None
    generation_time_ms: float | None = None
    wall_ms: float | None = None
    mean_itl_ms: float | None = None
    overall_output_tokens_per_second: float | None = None
    reasoning_tokens: int | None = None
    mean_acceptance_length: float | None = None
    reported_draft_acceptance_rate: float | None = None

    estimated_input_tokens_per_second: float | None = None
    estimated_decode_tokens_per_second: float | None = None

    @property
    def uncached_prompt_tokens(self) -> int | None:
        if self.backend in FLAT_TIMING_BACKENDS:
            return self.prompt_tokens
        return uncached_tokens(self.prompt_tokens, self.cached_tokens)

    @property
    def input_tokens(self) -> int:
        """vLLM prompt usage includes cached input; llama-server prompt_n does not."""
        return self.prompt_tokens + ((self.cached_tokens or 0) if self.backend in FLAT_TIMING_BACKENDS else 0)

    @property
    def context_tokens(self) -> int:
        return self.input_tokens + self.predicted_tokens

    @property
    def total_tokens(self) -> int:
        """Total tokens = prompt + predicted."""
        return self.prompt_tokens + self.predicted_tokens

    @property
    def draft_acceptance_rate(self) -> float | None:
        """Calculate draft token acceptance rate.

        Returns:
            Acceptance rate as a percentage (0-100), or None if draft data
            is unavailable or draft_tokens is zero.
        """
        if self.reported_draft_acceptance_rate is not None:
            return self.reported_draft_acceptance_rate * 100
        fraction = acceptance_rate(self.draft_tokens, self.draft_tokens_accepted)
        return fraction * 100 if fraction is not None else None

    @property
    def formatted_acceptance_rate(self) -> str | None:
        """Human-readable draft acceptance rate, e.g. '81%'.

        Returns None if draft data is unavailable or rate cannot be computed.
        """
        rate = self.draft_acceptance_rate
        if rate is None:
            return None
        return f"{rate:.0f}%"


@dataclass
class CacheState:
    """Cache continuity between two consecutive assistant generations.

    The cache is expected to carry forward every token from the prior
    generation: the previously cached prefix plus the newly processed prompt
    plus the newly generated output. If the next generation's ``cache_n``
    differs, some cached context was dropped (or a cache miss occurred).
    """

    expected_cache_tokens: int | None
    actual_cache_tokens: int | None
    is_cache_miss: bool
    missing_tokens: int | None

    @property
    def formatted_missing_tokens(self) -> str | None:
        """Human-readable cache delta, e.g. '-680' or '+1'."""
        if self.missing_tokens is None:
            return None
        if self.missing_tokens >= 0:
            return f"+{_humanize_int(self.missing_tokens)}"
        return _humanize_int(self.missing_tokens)


def expected_next_cache(prev: AssistantMessageTimingsDTO) -> int | None:
    """Expected ``cache_n`` for the request following ``prev``'s generation.

    Use total input (cached plus new), so OpenAI prompt usage is not double counted.
    Every token the model saw or produced in the prior generation should be
    available in the prompt cache for the next one:

        expected_next_cache = prev.cache_n + prev.prompt_n + prev.predicted_n

    Returns None if the prior generation has no cache data to carry forward.
    """
    if prev.cached_tokens is None:
        return None
    return prev.input_tokens + prev.predicted_tokens


def detect_cache_misses(
    timings_list: list[AssistantMessageTimingsDTO], tolerance: int = 1
) -> list[CacheState | None]:
    """Compare each generation's cache against the prior generation's state.

    Args:
        timings_list: Assistant generations in trace order.
        tolerance: Absolute delta at or below this value is treated as a
            cache hit. The default of 1 absorbs benign off-by-one token
            counting artifacts while still flagging real cache drops.

    Returns:
        A list with one entry per generation. The first entry is always None
        (no prior state to compare against). Entries may also be None when
        cache data is unavailable on either side.
    """
    states: list[CacheState | None] = []
    prev: AssistantMessageTimingsDTO | None = None
    for timings in timings_list:
        if prev is None or timings.backend != prev.backend:
            states.append(None)
        else:
            expected = expected_next_cache(prev)
            actual = timings.cached_tokens
            if expected is None or actual is None:
                states.append(None)
            else:
                states.append(
                    CacheState(
                        expected_cache_tokens=expected,
                        actual_cache_tokens=actual,
                        is_cache_miss=abs(actual - expected) > tolerance,
                        missing_tokens=actual - expected,
                    )
                )
        prev = timings
    return states


def parse_timings_from_message(message: dict[str, Any] | None) -> AssistantMessageTimingsDTO | None:
    """Adapt the loaders' projected reports to the historical viewer's display fields."""
    if not message or message.get("role") != "assistant":
        return None
    report = {key: message[key] for key in ("backend", "usage", "metrics", "timings", "sglext")
              if key in message}
    if not any(report.get(key) for key in ("usage", "timings", "sglext")):
        return None
    # Some older vLLM records explicitly store null metrics.
    if report.get("backend") is None and "metrics" in report and report["metrics"] is None:
        report["metrics"] = {}
    stats = calculate_report_stats(report)
    backend = stats.backend
    inp, out = stats.input, stats.output
    flat = backend in FLAT_TIMING_BACKENDS
    if not flat and backend not in USAGE_BACKENDS:
        rich.print("[red]MISSING STATS BACKEND CONFIG as FLAT_TIMING_BACKENDS or USAGE_BACKENDS[/]")
        return None
    if flat and not report.get("timings"):
        return None
    if not flat and (inp.tokens is None or out.tokens is None):
        return None
    draft = out.draft
    # The flat viewer field counts only newly evaluated input. OpenAI usage
    # includes cached tokens. Keep cache continuity and context sizes unchanged.
    return AssistantMessageTimingsDTO(
        backend=backend,
        wall_ms=message.get("wall_ms"),
        prompt_tokens=(inp.uncached_tokens if flat else inp.tokens) or 0,
        cached_tokens=inp.cached_tokens,
        predicted_tokens=out.tokens or 0,
        reasoning_tokens=out.reasoning_tokens,
        prompt_ms=(inp.prefill_ms or 0) if flat else 0,
        predicted_ms=(out.decode_ms or 0) if flat else 0,
        prompt_tokens_per_second=(inp.tokens_per_second or 0) if flat else 0,
        predicted_tokens_per_second=(out.tokens_per_second or 0) if flat else 0,
        estimated_input_tokens_per_second=inp.estimated_tokens_per_second,
        estimated_decode_tokens_per_second=None if flat else out.tokens_per_second,
        time_to_first_token_ms=stats.time_to_first_token_ms,
        queue_time_ms=stats.queue_ms,
        generation_time_ms=None if flat else out.decode_ms,
        mean_itl_ms=out.mean_itl_ms,
        overall_output_tokens_per_second=out.overall_tokens_per_second,
        draft_tokens=draft.drafted_tokens if draft else None,
        draft_tokens_accepted=draft.accepted_tokens if draft else None,
        reported_draft_acceptance_rate=draft.acceptance_rate if draft else None,
        mean_acceptance_length=draft.mean_accept_length if draft else None,
    )


def _humanize_int(value: int) -> str:
    """Format an integer with comma separators for readability.

    Examples:
        1000 => "1,000"
        1000000 => "1,000,000"
    """
    return f"{value:,}"


def _humanize_float(value: float, decimals: int = 1) -> str:
    """Format a float with comma separators and specified decimal places.

    Examples:
        1234.5 => "1,234.5"
        1234.567 => "1,234.6"
    """
    return f"{value:,.{decimals}f}"


def format_timings_display(timings: AssistantMessageTimingsDTO | None) -> str:
    if not timings:
        return ""

    parts: list[str] = []

    # Token counts: total + cached + prompt vs predicted breakdown
    token_parts = [f"{_humanize_int(timings.context_tokens)} tokens"]

    if timings.cached_tokens is not None and timings.cached_tokens > 0:
        token_parts.insert(0, f"{_humanize_int(timings.cached_tokens)} cached")

    parts.append(" ".join(token_parts))

    if timings.backend in USAGE_BACKENDS:
        if timings.time_to_first_token_ms is not None:
            parts.append(f"{_humanize_float(timings.time_to_first_token_ms)}ms TTFT")
        if timings.generation_time_ms is not None:
            parts.append(f"{_humanize_float(timings.generation_time_ms)}ms decode")

    # Add timing info
    if timings.prompt_ms > 0:
        parts.append(f"{_humanize_float(timings.prompt_ms, 0)}ms prompt")

    if timings.predicted_ms > 0:
        parts.append(f"{_humanize_float(timings.predicted_ms, 0)}ms predicted")

    return " | ".join(parts)


def format_stats_line(timings: AssistantMessageTimingsDTO | None, color: str = "dim") -> str:
    """Format multi-line stats for display (similar to AskRewrite format).

    Args:
        color: Rich color name used for the lines (e.g. a role color).

    Returns:
        Multi-line stats string, or empty string if no timings.
    """
    if not timings:
        return ""

    lines: list[str] = []

    # Cache tokens (if present and > 0)
    if timings.cached_tokens is not None and timings.cached_tokens > 0:
        lines.append(f"[{color}]cached: {_humanize_int(timings.cached_tokens)} tokens[/]")

    if timings.backend in USAGE_BACKENDS:
        uncached = timings.uncached_prompt_tokens
        input_label = "in (includes cached)" if uncached is None else "in"
        input_count = timings.prompt_tokens if uncached is None else uncached
        input_rate = timings.estimated_input_tokens_per_second
        input_speed = f" @ ≈{_humanize_float(input_rate)} tok/s" if input_rate is not None else ""
        lines.append(f"[{color}]{input_label}: {_humanize_int(input_count)}{input_speed}[/]")
        for label, value in (("TTFT", timings.time_to_first_token_ms), ("queue", timings.queue_time_ms)):
            if value is not None and (label != "queue" or value >= 0.05):
                lines.append(f"[{color}]{label}: {_humanize_float(value)} ms[/]")
        output_rate = timings.estimated_decode_tokens_per_second
        output_speed = f" @ ≈{_humanize_float(output_rate)} tok/s" if output_rate is not None else ""
        lines.append(f"[{color}]out: {_humanize_int(timings.predicted_tokens)}{output_speed}[/]")
        if timings.reasoning_tokens is not None and timings.reasoning_tokens > 0:
            lines.append(f"[{color}]  reasoning: {_humanize_int(timings.reasoning_tokens)} tokens[/]")

    # Inbound speed
    if timings.prompt_tokens_per_second > 0:
        lines.append(f"[{color}]in: {_humanize_int(timings.prompt_tokens)} @ {_humanize_float(timings.prompt_tokens_per_second)} tok/s[/]")

    # Outbound speed
    if timings.backend in FLAT_TIMING_BACKENDS and timings.predicted_tokens_per_second > 0:
        lines.append(f"[{color}]out: {_humanize_int(timings.predicted_tokens)} @ {_humanize_float(timings.predicted_tokens_per_second)} tok/s[/]")

    # Draft tokens (speculative decoding / MTP)
    if timings.draft_tokens is not None and timings.draft_tokens > 0:
        draft_accepted = timings.draft_tokens_accepted or 0
        acceptance_rate = timings.formatted_acceptance_rate
        if timings.draft_tokens_accepted is None:
            suffix = f", {acceptance_rate} accepted" if acceptance_rate else ""
            lines.append(f"[{color}]  draft: {_humanize_int(timings.draft_tokens)} proposed{suffix}[/]")
        elif acceptance_rate:
            lines.append(f"[{color}]  draft: {acceptance_rate} accepted ({_humanize_int(draft_accepted)} / {_humanize_int(timings.draft_tokens)} tokens)[/]")
        else:
            lines.append(f"[{color}]  draft: {_humanize_int(draft_accepted)} accepted ({_humanize_int(draft_accepted)} / {_humanize_int(timings.draft_tokens)} tokens)[/]")

    if timings.backend in USAGE_BACKENDS:
        if timings.mean_acceptance_length is not None:
            lines.append(f"[{color}]    mean acceptance length: {_humanize_float(timings.mean_acceptance_length)} tokens[/]")
        for label, value, unit in (
            ("  decode", timings.generation_time_ms, "ms"),
            ("  mean ITL", timings.mean_itl_ms, "ms"),
        ):
            if value is not None:
                lines.append(f"[{color}]{label}: {_humanize_float(value)} {unit}[/]")

    if timings.wall_ms is not None:
        lines.append(f"[{color}]wall: {timings.wall_ms / 1000:.2f} s[/]")
    duration = timings.prompt_ms + timings.predicted_ms
    if duration > 0:
        lines.append(f"[dim {color}]⏱️ {_humanize_float(duration, 0)}ms[/]")

    return "\n".join(lines)
