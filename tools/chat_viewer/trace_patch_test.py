import json
from io import StringIO

from rich.console import Console
from tools.chat_viewer import __main__ as viewer


def test_only_recorded_patches_render_in_order(tmp_path):
    path = tmp_path / "trace.jsonl"
    messages = [
        {"type": "message", "message": {"role": "user", "content": "Please suggest an edit to the following code.\n```\na<|CURSOR_IS_HERE|>\n```"}},
        {"type": "message", "message": {"role": "assistant", "content": "a\nguess"}, "metadata": {}},
    ]

    def render(records):
        path.write_text("".join(json.dumps(r) + "\n" for r in records))
        trace = viewer.load_trace_messages_from_path(path)
        output = StringIO()
        viewer.render_trace_to_console(Console(file=output, width=160, color_system=None), trace)
        return output.getvalue()

    assert "TLDR" not in render(messages)
    patch = "--- a/buffer\n+++ b/buffer\n@@ -1,1 +1,1 @@\n-original\n+recorded\n"
    output = render(messages + [
        {"type": "patch", "title": "Prediction", "patch": patch},
        {"type": "patch", "summary": "No matching anchor"},
    ])
    assert output.count("TLDR") == 2
    assert output.index("original") < output.index("recorded") < output.index("No matching anchor")
