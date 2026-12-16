"""Entry point for the voiced daemon: ``python -m tools.voiced``."""

from __future__ import annotations

import argparse
import asyncio
import socket

from tools.voiced.config import DEFAULT_MODEL_PATH
from tools.voiced.daemon import VoicedDaemon


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        prog="voiced",
        description="Speech-to-text daemon (whisper.cpp) with push-to-talk, hands-free VAD, and wake-word activation.",
    )
    parser.add_argument(
        "--model",
        default=DEFAULT_MODEL_PATH,
        help="path to a whisper.cpp ggml model file",
    )
    parser.add_argument(
        "--threads",
        type=int,
        default=4,
        help="number of whisper.cpp inference threads",
    )
    parser.add_argument(
        "--step-ms",
        type=int,
        default=1500,
        help="how often (ms) to transcribe while listening",
    )
    parser.add_argument(
        "--max-length-ms",
        type=int,
        default=30000,
        help="max audio (ms) to feed each transcription",
    )
    parser.add_argument(
        "--device",
        type=int,
        default=None,
        help="input device index (default: system default)",
    )
    parser.add_argument(
        "--handsfree",
        action="store_true",
        help="enable hands-free activation: auto start/stop listening on voice activity",
    )
    parser.add_argument(
        "--wake-words",
        action="store_true",
        help="enable wake-word activation: say 'clanker, clanker' to start and 'over'/'out' to stop",
    )
    parser.add_argument("--launcher-worker", help="Optional persistent launcher transcription executable")
    parser.add_argument("--on-demand", action="store_true",
                        help="Keep Whisper loaded, open the mic only for socket requests")
    parser.add_argument("--private-fd", type=int, help="serve only this connected client, then exit")
    return parser.parse_args()


def main() -> None:
    args = parse_args()
    daemon = VoicedDaemon(
        model_path=args.model,
        on_demand=args.on_demand,
        launcher_worker=args.launcher_worker,
        n_threads=args.threads,
        step_ms=args.step_ms,
        max_length_ms=args.max_length_ms,
        device=args.device,
        handsfree=args.handsfree,
        wake_words=args.wake_words,
    )
    if args.private_fd is None:
        asyncio.run(daemon.run())
    else:
        asyncio.run(daemon.run_private(socket.socket(fileno=args.private_fd)))


if __name__ == "__main__":
    main()
