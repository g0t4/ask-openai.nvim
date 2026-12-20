"""Exercise the shared CLI/Textual renderer with usage-only and mixed traces."""
from io import StringIO
from rich.console import Console
from tools.chat_viewer import __main__ as viewer
from tools.chat_viewer.timings import parse_timings_from_message


def test_usage_metrics_render_per_message_and_summary(monkeypatch):
    monkeypatch.setattr(viewer.args, "show_all", True)
    response = {
        "role": "assistant", "content": "OK",
        "usage": {"prompt_tokens": 100, "completion_tokens": 20,
                  "prompt_tokens_details": {"cached_tokens": 80}},
        "metrics": {"time_to_first_token_ms": 118.64, "generation_time_ms": 52.29,
                    "tokens_per_second": 11.7},
    }
    output = StringIO()
    viewer.render_trace_to_console(Console(file=output, width=300, color_system=None),
                                   viewer.TraceDTO(messages=[viewer.TraceMessageDTO.from_dict(response)], model_name="deepseek-v4.1-flash",))
    text = output.getvalue()
    assert "overall output" not in text
    assert "TTFT: 118.6 ms" in text
    assert "vLLM + deepseek-v4.1-flash timings" in text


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
                                   viewer.TraceDTO(messages=[viewer.TraceMessageDTO.from_dict(message) for message in messages], model_name="mixed"))
    text = output.getvalue()
    assert "llama-server + mixed timings" in text
    assert "vLLM + mixed timings" in text
    assert "MISS" not in text


def test_jsonl_projects_separate_sglang_draft_report():
    record = {
        "message": {"role": "assistant", "content": "answer"},
        "metadata": {"response": {
            "timings": {"choices": [{"prompt_tokens": 10, "completion_tokens": 3}]},
            "sglext": {"spec_tokens_details": {"spec_num_proposed_drafts": 4, "spec_num_correct_drafts": 3}},
        }},
    }
    message = viewer.hack_copy_jsonl_record_timings_to_raw_message_like_nvim_harness(record)
    assert parse_timings_from_message(message).formatted_acceptance_rate == "75%"


def test_responses_trace_projects_content_blocks_and_langchain_usage(tmp_path, capsys):
    import json
    from io import StringIO
    from rich.console import Console
    from tools.chat_viewer import __main__ as viewer

    record = {
        "type": "message",
        "message": {"role": "assistant", "content": [
            {"type": "text", "text": "Pretty ", "index": 1},
            {"type": "output_text", "text": "good overall."},
        ]},
        "metadata": {"response": {
            "object": "response", "model_provider": "openai", "model_name": "mini",
            "langchain_usage": {"input_tokens": 1929, "output_tokens": 199,
                                "input_token_details": {"cache_read": 1792},
                                "output_token_details": {"reasoning": 15}},
        }},
    }
    path = tmp_path / "responses.jsonl"
    path.write_text(json.dumps(record) + "\n")
    trace = viewer.load_trace_messages_from_path(path)
    assert not capsys.readouterr().out
    stats = trace.messages[0].timings
    assert (stats.backend, stats.input_tokens, stats.cached_tokens, stats.reasoning_tokens) == ("openai", 1929, 1792, 15)
    for partial in (True, False):
        trace.messages[0].partial = partial
        output = StringIO()
        viewer.render_messages_to_console(Console(file=output, width=100), trace.messages)
        assert "Pretty good overall." in output.getvalue()
