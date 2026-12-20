from io import StringIO

from rich.console import Console
from tools.chat_viewer import __main__ as viewer
from tools.chat_viewer.investigations import mark_work, nested_messages


def call(name):
    return {
        "role": "assistant",
        "content": "",
        "tool_calls": [
            {
                "id": name,
                "type": "function",
                "function": {"name": name, "arguments": "{}"},
            }
        ],
    }


def test_manual_investigation_in_full_trace_and_live_suffix():
    messages = [
        call("begin_investigation"),
        {"role": "tool", "tool_call_id": "begin_investigation", "content": "open"},
        {"role": "assistant", "content": "inside"},
        call("conclude_investigation"),
        {"role": "tool", "tool_call_id": "conclude_investigation", "content": "done"},
        {"role": "assistant", "content": "outside"},
    ]
    assert list(nested_messages(map(viewer.as_trace_message, messages))) == [
        False,
        False,
        True,
        True,
        True,
        False,
    ]
    for index, indent in [(2, 4), (5, 0)]:
        output = StringIO()
        viewer.render_messages_to_console(
            Console(file=output, width=80),
            [messages[index]],
            start_index=index + 1,
            context_messages=messages,
        )
        assert output.getvalue().index("╭") == indent


def test_auto_summary_returns_to_main_margin():
    records = [
        dict(type="message", sequence=i, message=m)
        for i, m in enumerate(
            [
                {"role": "user", "content": "task"},
                call("inspect"),
                {"role": "tool", "content": "found"},
                {"role": "assistant", "content": "answer"},
            ]
        )
    ]
    records.append(
        dict(
            type="context_investigation",
            projection="automatic",
            begin_sequence=1,
            result_sequence=3,
        )
    )
    assert [r["message"].get("_investigating", False) for r in mark_work(records)] == [
        False,
        True,
        True,
        False,
    ]
    assert "_investigating" not in records[1]["message"]


def test_batch_markers_in_unfinished_automatic_investigation():
    first = call("inspect")
    first["tool_calls"].extend(call("search")["tool_calls"])
    records = [
        {"type": "message", "metadata": {"investigating": True}, "message": first},
        {"type": "message", "message": call("again")},
        {"type": "message", "message": {"role": "assistant", "content": "finished"}},
    ]
    output = StringIO()
    viewer.render_messages_to_console(
        Console(file=output, width=90), [r["message"] for r in mark_work(records)]
    )
    lines = output.getvalue().splitlines()
    assert [line.rstrip() for line in lines if "↳" in line] == [
        "    ↳ 1 · Assistant · 2 tool calls",
        "    ↳ 2 · Assistant · 1 tool call",
    ]
    assert any(line.startswith("╭") and "3:" in line for line in lines)


def test_reasoning_header_shows_count_without_a_second_marker():
    msg = call("inspect")
    msg["tool_calls"].extend(call("search")["tool_calls"])
    msg["reasoning_content"] = "Looking in two places"
    output = StringIO()
    viewer.render_messages_to_console(Console(file=output, width=90), [msg])
    assert output.getvalue().count("2 tool calls") == 1
    assert "↳" not in output.getvalue()


def test_restore_and_retry_wrap_only_inherited_messages(tmp_path, capsys):
    import json

    for kind, label in [("context_restore", "Restored conversation · [sample]"),
                        ("context_fork", "Retry context · first.jsonl")]:
        records = [
            dict(type=kind, sequence=2, title="[sample]", source_trace="first.jsonl", message_count=2),
            dict(type="message", sequence=3, message=dict(role="user", content="old question"),
                 metadata=dict(restored=True, context_sequence=2)),
            dict(type="message", sequence=4, message=dict(role="assistant", content="old answer"),
                 metadata=dict(restored=True, context_sequence=2)),
            dict(type="message", sequence=5, message=dict(role="user", content="new question")),
            dict(type="message", sequence=6, message=dict(role="assistant", content="new answer"),
                 metadata=dict(response=dict(model="current", usage={"total_tokens": 5}))),
        ]
        path = tmp_path / "sample.jsonl"
        path.write_text("".join(json.dumps(r) + "\n" for r in records))
        trace = viewer.load_trace_messages_from_path(path)
        assert trace.model_name == "current"
        assert not capsys.readouterr().out
        output = StringIO()
        viewer.render_messages_to_console(Console(file=output, width=90), trace.messages)
        text = output.getvalue()
        assert text.index(label) < text.index("old answer") < text.index("End restored context") < text.index("new question")
