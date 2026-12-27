import io
import json
import re

import pytest
from rich.console import Console
from rich.syntax import Syntax
from rich.text import Text

from tools.chat_viewer.__main__ import ToolCallRequest, _markdown, add_tool_call_request
from wes.printing.tree_wrapper import TreeWrapper
from wes.syntax import load_palette


def tool_call_request(name: str, arguments):
    return {'id': 'call_1', 'type': 'function', 'function': {'name': name, 'arguments': arguments}}


def foreground(role):
    color = load_palette()[role].removeprefix('#')
    return '38;2;' + ';'.join(str(int(color[i:i + 2], 16)) for i in (0, 2, 4))


def test_markdown_uses_shared_palette_with_wrapping_and_no_background():
    source = '# Project\n\n**Important** `inline`\n\n```python\ndef greet():\n    return "hi\\n"\n```\n'
    rendered = _markdown(source)
    assert rendered.word_wrap if isinstance(rendered, Syntax) else rendered.no_wrap is False
    output = io.StringIO()
    Console(file=output, width=100, force_terminal=True, no_color=False, color_system='truecolor').print(rendered)
    ansi = output.getvalue()
    assert foreground('keyword') in ansi
    assert foreground('escape') in ansi
    assert foreground('string') in ansi
    assert not re.search(r'\x1b\[(?:1m|1;|3m|3;|48;)', ansi)
    assert '# Project' in re.sub(r'\x1b\[[0-9;]*m', '', ansi)


def test_process_and_xonsh_arguments_use_shared_rendering_without_bat(monkeypatch):
    def reject_subprocess(*args, **kwargs):
        raise AssertionError('Tool input rendering must not launch bat')

    monkeypatch.setattr('tools.chat_viewer.__main__.subprocess.run', reject_subprocess)
    cases = [
        ('run_bash', {'command_line': 'if true; then printf "hello"; fi', 'cwd': '/tmp', 'stdin_text': 'input'}, 'bash'),
        ('run_process', {'command_line': 'echo "hello" | cat', 'cwd': '/tmp', 'stdin_text': 'input'}, 'bash'),
        ('run_process', {'argv': ['echo', 'hello world'], 'cwd': '/tmp'}, 'bash'),
        ('run_xonsh', {'code': 'import os\nvalue = $(echo "hello")', 'cwd': '/tmp'}, 'xonsh'),
    ]
    for tool, arguments, language in cases:
        tree = TreeWrapper.hidden_root()
        add_tool_call_request(ToolCallRequest(tool_call_request(tool, json.dumps(arguments))), tree)
        call = tree.children[0]
        snippet = call.children[0].label
        if isinstance(snippet, Syntax):
            assert language in snippet.lexer.aliases
            assert snippet.word_wrap
            displayed = snippet.code
        else:
            assert isinstance(snippet, Text)
            assert snippet.no_wrap is False
            displayed = snippet.plain

        if language == 'xonsh':
            assert displayed == arguments['code']
        elif 'command_line' in arguments:
            assert displayed == arguments['command_line']
            heredoc = call.children[-1].children[0].label
            assert 'STDIN_TEXT' in (heredoc.code if isinstance(heredoc, Syntax) else heredoc.plain)
        else:
            assert displayed == 'echo "hello world"'
        output = io.StringIO()
        Console(file=output, width=100, force_terminal=True, no_color=False, color_system='truecolor').print(tree)
        assert '/tmp' in output.getvalue()
        assert foreground('string') in output.getvalue()
        if tool == 'run_bash':
            assert foreground('keyword') in output.getvalue()
            assert foreground('builtin') in output.getvalue()


def test_run_bash_uses_neovim_function_call_color_for_external_commands():
    tree = TreeWrapper.hidden_root()
    add_tool_call_request(
        ToolCallRequest(tool_call_request('run_bash', json.dumps({'command_line': "git status --short | jq -r '.code' trace.json"}))),
        tree,
    )
    output = io.StringIO()
    Console(file=output, width=100, force_terminal=True, no_color=False, color_system='truecolor').print(tree)
    ansi = output.getvalue()
    if isinstance(tree.children[0].children[0].label, Syntax):
        pytest.skip('Neovim Bash queries unavailable')
    assert f"{foreground('function_call')}mgit" in ansi
    assert f"{foreground('function_call')}mjq" in ansi
    assert f"{foreground('text')}mstatus" in ansi


def test_apply_patch_renders_side_by_side_with_shared_diff_colors():
    patch = '*** Begin Patch\n*** Add File: new.py\n+hello\n*** Update File: old.py\n*** Move to: renamed.py\n@@\n-old\n+new\n context\n*** Delete File: gone.py\n*** End Patch\n'
    tree = TreeWrapper.hidden_root()
    add_tool_call_request(ToolCallRequest(tool_call_request('apply_patch', json.dumps({'patch': patch}))), tree)
    snippet = tree.children[0].children[0].label
    # wes.diff.apply_patch renders a side-by-side preview (like the Clanker
    # live display) instead of the raw patch syntax highlighting
    assert isinstance(snippet, Text)
    plain = snippet.plain
    assert 'Added new.py' in plain
    assert 'Renamed old.py → renamed.py' in plain
    assert 'Deleted gone.py' in plain
    output = io.StringIO()
    Console(file=output, force_terminal=True, no_color=False, color_system='truecolor', width=120).print(tree)
    ansi = output.getvalue()
    for role, line in (
        ('diff_add', 'Added new.py'),
        ('diff_rename', 'Renamed old.py → renamed.py'),
        ('diff_delete', 'Deleted gone.py'),
        ('diff_hunk', '@@'),
    ):
        assert re.search(rf'\x1b\[{foreground(role)}(?:;\d+)*m[^\x1b]*{re.escape(line)}', ansi)
    # changed lines get word-level emphasis (fg + bg) on each pane
    assert re.search(rf'\x1b\[{foreground("diff_delete")};48;2;\d+;\d+;\d+mold', ansi)
    assert re.search(rf'\x1b\[{foreground("diff_add")};48;2;\d+;\d+;\d+mnew', ansi)


def test_apply_patch_falls_back_to_syntax_highlighting_for_unrenderable_payload():
    # missing *** End Patch => render_apply_patch declines => raw apply-patch highlighting
    patch = '*** Begin Patch\n*** Update File: old.py\n@@\n-old\n+new\n'
    tree = TreeWrapper.hidden_root()
    add_tool_call_request(ToolCallRequest(tool_call_request('apply_patch', json.dumps({'patch': patch}))), tree)
    snippet = tree.children[0].children[0].label
    assert isinstance(snippet, Syntax)
    assert snippet.code == patch
    assert snippet.lexer.name == 'Apply Patch'

def test_tool_call_request_parses_function_name_and_arguments():
    request = ToolCallRequest(tool_call_request('run_bash', json.dumps({'command_line': 'ls'})))
    assert request.func_name == 'run_bash'
    assert request.arguments == {'command_line': 'ls'}
    assert request._decode_error is None


def test_tool_call_request_accepts_dict_arguments():
    request = ToolCallRequest(tool_call_request('run_bash', {'command_line': 'ls'}))
    assert request.arguments == {'command_line': 'ls'}


def test_tool_call_request_with_invalid_json_reports_decode_error():
    request = ToolCallRequest(tool_call_request('run_bash', 'not json'))
    assert request.arguments is None
    assert request._decode_error is not None


def test_tool_call_request_with_non_object_json_has_no_args():
    request = ToolCallRequest(tool_call_request('run_bash', '["a", "b"]'))
    assert request.arguments is None
    assert request._decode_error is None


def test_tool_call_request_with_missing_arguments():
    request = ToolCallRequest({'id': 'call_1', 'function': {'name': 'run_bash'}})
    assert request.func_name == 'run_bash'
    assert request.raw_arguments is None
    assert request.arguments is None


def test_add_tool_call_request_renders_invalid_json_arguments():
    tree = TreeWrapper.hidden_root()
    add_tool_call_request(ToolCallRequest(tool_call_request('run_bash', 'not json')), tree)
    output = io.StringIO()
    Console(file=output, force_terminal=True, no_color=False, color_system='truecolor', width=100).print(tree)
    assert 'Failed parsing arguments' in output.getvalue()


def test_add_tool_call_request_renders_missing_arguments():
    tree = TreeWrapper.hidden_root()
    add_tool_call_request(ToolCallRequest({'id': 'call_1', 'function': {'name': 'run_bash'}}), tree)
    output = io.StringIO()
    Console(file=output, force_terminal=True, no_color=False, color_system='truecolor', width=100).print(tree)
    assert 'missing arguments' in output.getvalue()
