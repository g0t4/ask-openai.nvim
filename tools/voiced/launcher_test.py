import asyncio
import numpy as np
import pytest

from tools.voiced.launcher import LauncherWorker


@pytest.mark.asyncio
async def test_disconnect_enters_backoff(tmp_path):
    script = tmp_path / "worker"
    script.write_text("#!/bin/sh\necho ready\nexit 0\n")
    script.chmod(0o700)
    worker = LauncherWorker(str(script))
    assert await asyncio.wait_for(worker.transcribe(np.ones(32)), 2) is None
    assert worker.process is None
    assert worker.retry_at > 0
    assert await worker.transcribe(np.ones(32)) is None
