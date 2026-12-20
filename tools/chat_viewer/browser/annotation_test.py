import json
from io import StringIO
from unittest.mock import Mock

import pytest
from langchain_core.messages import AIMessageChunk
from rich.console import Console

from tools.chat_viewer import __main__ as viewer
from tools.chat_viewer.browser import __main__ as browser
from tools.chat_viewer.browser import annotation
from wes.ai import models


@pytest.fixture
def trace(tmp_path, monkeypatch):
    monkeypatch.setattr(browser, "private_traces_dir", lambda: tmp_path / "knowledge" / "traces")
    (tmp_path / "knowledge").mkdir()
    path = tmp_path / "123-trace.jsonl"
    path.write_text(json.dumps({"type": "message", "message": {"role": "user", "content": "check foo"},
                                "metadata": {"debug": "do not send"}}))
    return path


def test_local_questions_follow_previous_notes_and_replay_at_end(trace, monkeypatch):
    original = trace.read_bytes()
    client = Mock()
    client.stream.side_effect = lambda messages: iter([
        AIMessageChunk(content="the "), AIMessageChunk(content="answer", response_metadata={"finish_reason": "stop"}),
    ])
    connect = Mock(return_value=client)
    monkeypatch.setattr(models, "connect", connect)
    monkeypatch.setattr(browser, "edit_review", lambda **kwargs: "What changed?")
    bt = browser.TraceBrowser(str(trace.parent))
    for key in (b"s", b"S", b"m", b"k"):
        bt.on_char(key)
    assert connect.call_args.args[1] == "glimmer"
    request = client.stream.call_args.args[0][-1][1]
    assert "check foo" in request and "do not send" not in request
    assert "the answer" in request and request.endswith("What changed?")
    saved = bt.replay_path(trace)
    assert trace.read_bytes() == original
    assert list(browser.private_traces_dir().iterdir()) == [saved]
    dto = viewer.load_trace_messages_from_path(saved)
    assert len(dto.messages) == 1
    assert [r["type"] for r in dto.reviews] == ["summary", "recap", "annotation"]
    assert all(r["content"] == "the answer" and r["model"] == "glimmer" and r["created_at"]
               and r["prompt"] for r in dto.reviews)
    output = StringIO()
    viewer.render_trace_to_console(Console(file=output, width=120, color_system=None), dto)
    text = output.getvalue()
    assert text.index("check foo") < text.index("Summary") < text.index("Recap") < text.index("What changed?")
    assert text.rstrip().endswith("the answer")


@pytest.mark.parametrize("reason", ["length", "stop", None])
def test_incomplete_or_empty_stream_does_not_save(trace, monkeypatch, reason):
    client = Mock()
    client.stream.return_value = iter([AIMessageChunk(content="" if reason == "stop" else "partial",
                                                     response_metadata={"finish_reason": reason})])
    monkeypatch.setattr(models, "connect", lambda *a, **kw: client)
    browser.TraceBrowser(str(trace.parent)).on_char(b"S")
    assert not browser.private_traces_dir().exists()


def test_cancel_and_unknown_profile_do_not_connect(trace, monkeypatch):
    monkeypatch.setattr(browser, "edit_review", lambda **kwargs: " ")
    connect = Mock()
    monkeypatch.setattr(models, "connect", connect)
    bt = browser.TraceBrowser(str(trace.parent), profile="unknown")
    bt.on_char(b"m")
    bt.on_char(b"s")
    connect.assert_not_called()
    assert not browser.private_traces_dir().exists()


def test_legacy_dump_converts_to_private_jsonl_for_recap(trace, monkeypatch):
    old = trace.with_suffix(".json")
    trace.unlink()
    data = {"request_body": {"messages": [{"role": "user", "content": "question"}]},
            "response_message": {"role": "assistant", "content": "response"}}
    old.write_text(json.dumps(data))
    def answer(path, *args):
        assert "response" in annotation.transcript(path)
        return {"type": "recap", "content": "continue"}
    monkeypatch.setattr(annotation, "ask", answer)
    bt = browser.TraceBrowser(str(old.parent))
    bt.on_char(b"S")
    saved = bt.replay_path(old)
    assert saved == browser.private_traces_dir() / trace.name
    assert json.loads(old.read_text()) == data
    dto = viewer.load_trace_messages_from_path(saved)
    assert [msg.content for msg in dto.messages] == ["question", "response"]
    assert dto.reviews[0]["content"] == "continue"


def test_list_dump_and_changed_or_cancelled_trace_never_persist_partial_answers(trace, monkeypatch):
    old = trace.with_suffix(".json")
    old.write_text('[{"role": "user", "content": "question"}]')
    with annotation.record_source(old) as source:
        assert "question" in annotation.transcript(source)

    def change(path, *args):
        with path.open("a") as file:
            file.write('\n{"type":"tools"}\n')
        return {"type": "summary", "content": "stale"}

    bt = browser.TraceBrowser(str(trace.parent))
    bt.index = bt.traces.index(trace)
    monkeypatch.setattr(annotation, "ask", change)
    bt.on_char(b"s")
    monkeypatch.setattr(annotation, "ask", Mock(side_effect=KeyboardInterrupt))
    bt.on_char(b"S")
    assert not browser.private_traces_dir().exists()
