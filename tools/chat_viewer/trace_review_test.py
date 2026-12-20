import json
from io import StringIO

from rich.console import Console

from tools.chat_viewer import __main__ as viewer


def test_reviews_follow_the_dump_in_record_order_without_becoming_messages(tmp_path):
    trace = tmp_path / "trace.jsonl"
    records = [
        {"type": "message", "message": {"role": "user", "content": "hello"}},
        {"type": "review", "author": "Wes", "created_at": "2026-12-20T04:00:00-06:00",
         "content": "[red]first[/red]\n  café"},
        {"type": "patch", "summary": "No changes"},
        {"type": "review", "content": "second"},
    ]
    trace.write_text("".join(json.dumps(record) + "\n" for record in records))
    dto = viewer.load_trace_messages_from_path(trace)
    assert len(dto.messages) == 1
    output = StringIO()
    viewer.render_trace_to_console(Console(file=output, width=120, color_system=None), dto)
    text = output.getvalue()
    assert text.index("hello") < text.index("No changes") < text.index("Wes · 2026-12-20")
    assert text.index("[red]first[/red]\n  café") < text.index("second")
    assert text.rstrip().endswith("second")
