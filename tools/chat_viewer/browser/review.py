"""Private JSONL trace reviews. The source may still be in use by its writer."""

import getpass
import json
import os
import shlex
import subprocess
from datetime import datetime
from pathlib import Path
from tempfile import TemporaryDirectory


def matches_snapshot(source: Path, saved: Path) -> bool:
    """Allow extra review records, but never mistake a longer chat for this snapshot."""
    with source.open("rb") as original, saved.open("rb") as copy:
        while chunk := original.read(65536):
            if chunk != copy.read(len(chunk)):
                return False
        if source.suffix != ".jsonl":
            return not copy.read(1)
        for line in copy:
            if not line.strip():
                continue
            try:
                record = json.loads(line)
            except ValueError:
                return False
            if not isinstance(record, dict) or record.get("type") != "review":
                return False
        return True


def edit_review() -> str:
    editor = os.environ.get("EDITOR") or os.environ.get("VISUAL") or "nvim"
    with TemporaryDirectory() as directory:
        draft = Path(directory) / "review.md"
        draft.touch()
        subprocess.run([*shlex.split(editor), str(draft)], check=True)
        return draft.read_text(encoding="utf-8").removesuffix("\n")


def append_review(path: Path, content: str) -> None:
    record = {
        "type": "review",
        "author": os.environ.get("GIT_AUTHOR_NAME") or getpass.getuser(),
        "created_at": datetime.now().astimezone().isoformat(timespec="seconds"),
        "content": content,
    }
    with path.open("ab+") as file:
        separator = b""
        if file.tell():
            file.seek(-1, os.SEEK_END)
            if file.read(1) != b"\n":
                separator = b"\n"
        file.write(separator + json.dumps(record, ensure_ascii=False).encode("utf-8") + b"\n")
