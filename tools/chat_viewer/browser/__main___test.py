"""Trace deletion uses Finder-compatible Trash on macOS without PATH fallback."""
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
