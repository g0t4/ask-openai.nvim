"""Trace browser actions for private snapshots and trash."""
from types import SimpleNamespace
from unittest.mock import Mock

import pytest

from tools.chat_viewer.browser import __main__ as browser_module


@pytest.mark.parametrize('platform,command', [
    ('darwin', ['/opt/homebrew/bin/trash', '-F']),
    ('linux', ['trash']),
])
def test_delete_trace_preserves_put_back_and_literal_paths(monkeypatch, tmp_path, platform, command):
    trace = tmp_path / 'a "take" $ café.jsonl'
    trace.touch()
    browser = object.__new__(browser_module.TraceBrowser)
    browser.traces = [trace]
    browser.current_trace = Mock(return_value=trace)
    browser.older = Mock()
    run = Mock(return_value=SimpleNamespace(returncode=0))
    monkeypatch.setattr(browser_module.sys, 'platform', platform)
    monkeypatch.setattr(browser_module.subprocess, 'run', run)
    for _ in range(20):
        browser.on_char(b'd')
    run.assert_not_called()
    assert browser.traces == [trace]
    browser.on_char(b'D')
    run.assert_called_once_with([*command, str(trace.resolve())], capture_output=True, text=True, check=False)
    assert browser.traces == []
    browser.older.assert_called_once()
    assert trace.exists(), 'Tests must never really trash files'


@pytest.mark.parametrize('failure', [FileNotFoundError('missing'), SimpleNamespace(returncode=1, stderr='denied')])
def test_failed_trash_keeps_trace_selected(monkeypatch, tmp_path, failure):
    trace = tmp_path / 'trace.jsonl'
    trace.touch()
    browser = object.__new__(browser_module.TraceBrowser)
    browser.traces = [trace]
    browser.current_trace = Mock(return_value=trace)
    browser.older = Mock()
    run = Mock(side_effect=failure) if isinstance(failure, Exception) else Mock(return_value=failure)
    monkeypatch.setattr(browser_module.sys, 'platform', 'darwin')
    monkeypatch.setattr(browser_module.subprocess, 'run', run)
    browser.delete_current_trace()
    assert browser.traces == [trace]
    browser.older.assert_not_called()
    assert run.call_count == 1


@pytest.mark.parametrize("filename", ["1797758105-trace.jsonl", "1797758105-trace.json"])
def test_keep_key_saves_independent_browsable_snapshots(monkeypatch, tmp_path, filename):
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.delenv("WES_REPOS", raising=False)
    home = tmp_path / "knowledge"
    home.mkdir()
    trace = tmp_path / filename
    trace.write_bytes(b'{"text":"first"}\n')
    browser = browser_module.TraceBrowser(str(tmp_path))
    browser.on_char(b"k")
    browser.on_char(b"k")
    directory = home / "traces"
    saved = directory / filename
    assert browser_module.find_trace_files(directory) == [saved]
    assert browser.current_trace() == trace
    assert not saved.samefile(trace)
    trace.write_bytes(b'{"text":"other"}\n')
    browser.on_char(b"k")
    trace.unlink()
    assert saved.read_bytes() == b'{"text":"first"}\n'
    assert len(browser_module.find_trace_files(directory)) == 2
    private = browser_module.TraceBrowser(str(directory))
    for key in (b"c", b"t"):
        private.copy = Mock()
        private.on_char(key)
        private.copy.assert_called_once_with(private.current_trace().resolve())


def test_keep_without_knowledge_home_leaves_source_alone(monkeypatch, tmp_path, capsys):
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.delenv("WES_REPOS", raising=False)
    trace = tmp_path / "one.jsonl"
    trace.write_text("data")
    browser = browser_module.TraceBrowser(str(tmp_path))
    browser.on_char(b"k")
    assert "Could not keep trace" in capsys.readouterr().out
    assert trace.read_text() == "data"
    assert not (tmp_path / "knowledge").exists()


def test_private_keep_hint_appears_only_at_startup(tmp_path, capsys):
    for name in ("one.jsonl", "two.jsonl"):
        (tmp_path / name).touch()
    browser = browser_module.TraceBrowser(str(tmp_path))
    assert "Worth keeping?" in capsys.readouterr().out
    browser.older()
    browser.newer()
    assert "Worth keeping?" not in capsys.readouterr().out


def test_review_key_keeps_notes_together_and_enter_replays_them(monkeypatch, tmp_path):
    import json
    from datetime import datetime

    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.setenv("GIT_AUTHOR_NAME", "Wes")
    (tmp_path / "knowledge").mkdir()
    trace = tmp_path / "123-trace.jsonl"
    original = b'{"type":"message","message":{"role":"user","content":"hello"}}'
    trace.write_bytes(original)
    browser = browser_module.TraceBrowser(str(tmp_path))
    monkeypatch.setattr(browser_module, "edit_review", Mock(side_effect=["first\n  café", "next", "last"]))
    launch = Mock()
    monkeypatch.setattr(browser_module, "launch_chat_viewer", launch)
    for key in (b"r", b"k", b"R", b"\n"):
        browser.on_char(key)
    directory = tmp_path / "knowledge" / "traces"
    saved = directory / trace.name
    assert list(directory.iterdir()) == [saved]
    launch.assert_called_once_with(saved)
    private = browser_module.TraceBrowser(str(directory))
    private.on_char(b"R")
    assert trace.read_bytes() == original
    records = [json.loads(line) for line in saved.read_bytes().splitlines()]
    assert records[0] == json.loads(original)
    assert [r["content"] for r in records[1:]] == ["first\n  café", "next", "last"]
    for r in records[1:]:
        assert r["type"] == "review" and r["author"] == "Wes"
        assert datetime.fromisoformat(r["created_at"]).tzinfo
    trace.write_bytes(original + b'\n{"type":"tools"}\n')
    browser.on_char(b"\n")
    launch.assert_called_with(trace)


@pytest.mark.parametrize("editor", ["true", "false"])
def test_blank_or_failed_editor_leaves_nothing_behind(monkeypatch, tmp_path, editor):
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.setenv("EDITOR", editor)
    (tmp_path / "knowledge").mkdir()
    (tmp_path / "abc.jsonl").touch()
    browser_module.TraceBrowser(str(tmp_path)).on_char(b"r")
    assert not (tmp_path / "knowledge" / "traces").exists()


@pytest.mark.parametrize("from_private", [True, False])
def test_r_edits_latest_own_review_preserving_other_records(monkeypatch, tmp_path, from_private):
    import json

    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.setenv("GIT_AUTHOR_NAME", "Wes")
    directory = tmp_path / "knowledge" / "traces"
    directory.mkdir(parents=True)
    source = tmp_path / "123-trace.jsonl"
    original = b'{"type":"message","message":{"role":"user","content":"hello"}}\n'
    source.write_bytes(original)
    saved = directory / source.name
    prefix = original + b'{"type":"review","author":"Wes","content":"older"}\n'
    current = {"type": "review", "author": "Wes", "content": "line one\n  café", "created_at": "then", "extra": 1}
    suffix = b'{"type":"review","author":"Kit","content":"later"}\n'
    saved.write_bytes(prefix + json.dumps(current).encode() + b"\n" + suffix)
    browser = browser_module.TraceBrowser(str(directory if from_private else tmp_path))
    browser.traces = [saved if from_private else source]
    browser.index = 0
    editor = Mock(return_value="revised")
    monkeypatch.setattr(browser_module, "edit_review", editor)
    browser.on_char(b"r")
    editor.assert_called_once_with(current["content"])
    result = saved.read_bytes()
    assert result.startswith(prefix) and result.endswith(suffix)
    assert json.loads(result[len(prefix):-len(suffix)]) == {**current, "content": "revised"}
    assert source.read_bytes() == original
    assert list(directory.iterdir()) == [saved]
    for cancelled in ("", "   ", "revised"):
        editor.return_value = cancelled
        browser.on_char(b"r")
        assert saved.read_bytes() == result
