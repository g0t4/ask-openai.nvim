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
    browser.delete_current_trace()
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
