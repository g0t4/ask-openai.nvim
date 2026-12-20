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


def test_prediction_patch_uses_wes_diff_syntax_and_contrast():
    from rich.text import Text

    patch = "--- a/example.py\n+++ b/example.py\n@@ -1,2 +1,2 @@\n def demo():\n-    return 1\n+    return 2\n"
    output = StringIO()
    console = Console(file=output, width=120, color_system="truecolor", force_terminal=True, no_color=False)
    viewer.render_trace_to_console(console, viewer.TraceDTO(messages=[], patches=[{"patch": patch}]))
    rendered = Text.from_ansi(output.getvalue())
    for offset in (rendered.plain.index("def demo"), rendered.plain.rindex("def demo")):
        keyword = rendered.get_style_at_offset(console, offset).color
        function = rendered.get_style_at_offset(console, offset + 4).color
        assert keyword and function and keyword != function
        assert rendered.get_style_at_offset(console, offset).dim

    for value in ("1", "2"):
        start = rendered.plain.index("return " + value)
        assert rendered.get_style_at_offset(console, start).dim
        assert rendered.get_style_at_offset(console, start + len("return ")).bgcolor
