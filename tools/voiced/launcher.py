"""Optional persistent private transport for launcher audio only."""

import asyncio
import json
import struct
import time

import numpy as np

from tools.voiced.voiced_logger import get_logger

log = get_logger(__name__)


class LauncherWorker:
    def __init__(self, command):
        self.command = command
        self.process = None
        self.retry_at = 0

    async def close(self):
        process, self.process = self.process, None
        if process and process.returncode is None:
            process.terminate()
            await process.wait()

    async def connect(self):
        if self.process and self.process.returncode is None:
            return
        self.process = await asyncio.create_subprocess_exec(
            self.command, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE
        )
        if await self.process.stdout.readline() != b"ready\n":
            raise ConnectionError("Missing worker handshake")

    async def request(self, samples):
        await self.connect()
        data = (np.clip(samples, -1, 1) * 32767).astype("<i2").tobytes()
        self.process.stdin.write(struct.pack("!I", len(data)) + data)
        await self.process.stdin.drain()
        value = json.loads(await self.process.stdout.readline())
        if not isinstance(value, str):
            raise ValueError("Invalid worker response")
        return value

    async def transcribe(self, audio):
        if time.monotonic() < self.retry_at:
            return None
        start = time.monotonic()
        try:
            text = await asyncio.wait_for(self.request(audio), timeout=1.2)
        except (OSError, ValueError, asyncio.TimeoutError) as error:
            await self.close()
            self.retry_at = time.monotonic() + 30
            log.warning(
                "Launcher worker unavailable (%s), using local model",
                type(error).__name__,
            )
            return None
        log.info(
            "Launcher worker round trip %.1f ms", (time.monotonic() - start) * 1000
        )
        return text
