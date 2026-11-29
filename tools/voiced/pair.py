"""Continuous, owner-only voice input with one serialized Whisper decoder."""

import asyncio
from collections import deque

import numpy as np

from tools.voiced.config import SAMPLE_RATE
from tools.voiced.vad import VadConfig, VoiceActivityDetector


class PairCapture:
    def __init__(self, transcribe, send, step_seconds, max_samples):
        self.transcribe = transcribe
        self.send = send
        self.interval = int(step_seconds * SAMPLE_RATE)
        self.max_samples = max_samples
        self.jobs = asyncio.Queue()
        self.worker = asyncio.create_task(self.decode())
        self.epoch = 0
        self.utterance = 0
        self.reset(True)

    def reset(self, muted):
        self.muted = muted
        self.epoch += 1
        self.vad = VoiceActivityDetector(VadConfig(stop_frames=25))
        self.frame_size = int(self.vad.cfg.frame_ms * SAMPLE_RATE / 1000)
        self.remainder = np.empty(0, dtype=np.float32)
        self.onset = deque(maxlen=10)
        self.frames = []
        self.next_partial = self.interval
        while not self.jobs.empty():
            self.jobs.get_nowait()

    async def control(self, command):
        self.reset(command == "pair_mute")
        await self.send({"type": "pair_ack", "command": command,
                         "state": "muted" if self.muted else "armed"})

    def feed(self, samples, epoch):
        if self.muted or epoch != self.epoch:
            return
        data = np.concatenate((self.remainder, samples))
        end = len(data) - len(data) % self.frame_size
        self.remainder = data[end:]
        for i in range(0, end, self.frame_size):
            frame = data[i:i + self.frame_size]
            event = self.vad.feed(frame)
            if not self.frames:
                self.onset.append(frame)
                if event != "start":
                    continue
                self.frames = list(self.onset)
                self.onset.clear()
                self.utterance += 1
                asyncio.create_task(self.status("listening", epoch, self.utterance))
            else:
                self.frames.append(frame)
            size = len(self.frames) * self.frame_size
            final = event == "stop" or size >= self.max_samples
            if final or (size >= self.next_partial and self.jobs.empty()):
                self.jobs.put_nowait((epoch, self.utterance, final, np.concatenate(self.frames)))
                self.next_partial = size + self.interval
            if final:
                self.frames = []
                self.next_partial = self.interval
                asyncio.create_task(self.status("finalizing", epoch, self.utterance))

    async def status(self, state, epoch, utterance):
        if epoch == self.epoch and utterance == self.utterance:
            await self.send({"type": "status", "state": state})

    async def decode(self):
        while True:
            job = await self.jobs.get()
            if job is None:
                return
            epoch, utterance, final, audio = job
            if epoch != self.epoch or (not final and utterance != self.utterance):
                continue
            try:
                text = await self.transcribe(audio)
            except Exception as error:
                if epoch == self.epoch:
                    await self.send({"type": "error", "message": str(error)})
                continue
            if epoch != self.epoch:
                continue
            if text and (final or utterance == self.utterance):
                await self.send({"type": "transcription", "text": text, "final": final})
            if final and not self.frames:
                await self.status("armed", epoch, utterance)

    async def close(self):
        self.reset(True)
        self.jobs.put_nowait(None)
        await self.worker
