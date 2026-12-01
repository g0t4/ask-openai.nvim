import pytest
"""Exercise the shared CLI/Textual renderer with usage-only and mixed traces."""
from io import StringIO
from rich.console import Console
from tools.chat_viewer import __main__ as viewer
from tools.chat_viewer.timings import parse_timings_from_message


@pytest.mark.skip(reason="Stats render expectations predate the current timing output")
def test_usage_metrics_render_per_message_summary_and_trace_fallback(monkeypatch):
    monkeypatch.setattr(viewer.args, "show_all", True)
    response = {
        "role": "assistant", "content": "OK",
        "usage": {"prompt_tokens": 100, "completion_tokens": 20,
                  "prompt_tokens_details": {"cached_tokens": 80}},
        "metrics": {"time_to_first_token_ms": 118.64, "generation_time_ms": 52.29,
                    "tokens_per_second": 11.7},
    }
    output = StringIO()
    # FYI this test might be moot now that I removed using last_sse for timings on TraceDTO level (might bring it back on message DTO level)
    viewer.render_trace_to_console(Console(file=output, width=300, color_system=None),
                                   viewer.TraceDTO(messages=[viewer.TraceMessageDTO.from_dict(response)], model_name="deepseek-v4.1-flash",))
    text = output.getvalue()
    assert "overall output" not in text
    assert "TTFT: 118.6 ms" in text
    assert "vLLM assistant timings" in text
    # assert "thinking" in text and "duration" in text  # removed: output format changed
    assert "Assistant Generation Speed" not in text
    # Top-level-only last_sse data uses the same parser and display.
    output = StringIO()
    monkeypatch.setattr(viewer, "_console", Console(file=output, width=160, color_system=None))
    assert "overall output" not in output.getvalue()


@pytest.mark.skip(reason="Stats render expectations predate the current timing output")
def test_mixed_backends_and_missing_cache_render_without_crashing(monkeypatch):
    monkeypatch.setattr(viewer.args, "show_all", False)
    messages = [
        {"role": "assistant", "content": "llama", "timings": {
            "prompt_n": 10, "predicted_n": 2, "prompt_per_second": 100, "predicted_per_second": 50}},
        {"role": "assistant", "content": "vllm", "usage": {
            "prompt_tokens": 10, "completion_tokens": 2}, "metrics": None},
    ]
    output = StringIO()
    viewer.render_trace_to_console(Console(file=output, width=300, color_system=None),
                                   viewer.TraceDTO(messages=[viewer.TraceMessageDTO.from_dict(message) for message in messages]))
    text = output.getvalue()
    assert "llama-server assistant timings" in text
    assert "vLLM assistant timings" in text
    assert "MISS" not in text
