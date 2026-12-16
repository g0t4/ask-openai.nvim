"""Streaming transcription via whisper.cpp (pywhispercpp wrapper)."""

from __future__ import annotations

from pathlib import Path

import numpy as np
from pywhispercpp.model import Model


class Transcriber:
    """Wraps a loaded whisper.cpp model and transcribes float32 PCM."""

    def __init__(self, model_path: str, n_threads: int = 4) -> None:
        self._vad_path = Path(model_path).with_name("ggml-silero-v6.2.0.bin")
        self._model = Model(model_path, n_threads=n_threads)

    def transcribe(self, audio: np.ndarray, *, launcher: bool = False) -> str:
        """Transcribe mono float32 PCM (16kHz) and return joined text."""
        if audio.size == 0:
            return ""
        if launcher and not self._vad_path.is_file():
            raise RuntimeError("Install the launcher speech detector first")
        segments = self._model.transcribe(
            audio,
            single_segment=True,
            vad=launcher,
            vad_model_path=str(self._vad_path) if launcher else "",
            initial_prompt="Codex. Clanker. Apps. Codex." if launcher else "",
            no_timestamps=True,
            print_progress=False,
            print_realtime=False,
        )
        return " ".join(segment.text for segment in segments).strip()

