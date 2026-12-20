"""Private JSONL trace reviews. The source may still be in use by its writer."""

import getpass
import json
import os
import shlex
import subprocess
from datetime import datetime
from pathlib import Path
from tempfile import NamedTemporaryFile, TemporaryDirectory


from tools.chat_viewer import TRACE_NOTES


def matches_snapshot(source: Path, saved: Path) -> bool:
    """Allow extra annotation records, but never mistake a longer chat for this snapshot."""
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
            if not isinstance(record, dict) or record.get("type") not in TRACE_NOTES:
                return False
        return True


def review_author() -> str:
    return os.environ.get("GIT_AUTHOR_NAME") or getpass.getuser()


def latest_review(path: Path) -> tuple[int, dict] | None:
    author = review_author()
    latest = None
    with path.open("rb") as file:
        for index, line in enumerate(file):
            if not line.strip():
                continue
            record = json.loads(line)
            if (isinstance(record, dict) and record.get("type") == "review" and record.get("author") == author
                    and isinstance(record.get("content"), str)):
                latest = index, record
    return latest


def replace_review(path: Path, previous: tuple[int, dict], content: str) -> None:
    """Replace just one JSONL row, preserving all other bytes and review metadata."""
    index, record = previous
    with NamedTemporaryFile(dir=path.parent, delete=False) as output:
        temporary = Path(output.name)
        try:
            with path.open("rb") as source:
                before = os.fstat(source.fileno())
                found = False
                for i, line in enumerate(source):
                    if i == index:
                        if json.loads(line) != record:
                            raise ValueError("Review changed while editing. Reopen it with r.")
                        found = True
                        ending = line[len(line.rstrip(b"\r\n")):]
                        line = json.dumps({**record, "content": content}, ensure_ascii=False).encode() + ending
                    output.write(line)
            output.flush()
            after = path.stat()
            if not found or before.st_ino != after.st_ino or before.st_mtime_ns != after.st_mtime_ns:
                raise ValueError("Trace changed while editing. Reopen it with r.")
            temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)


def edit_review(current: str = "", *, filename="review.md") -> str:
    editor = os.environ.get("EDITOR") or os.environ.get("VISUAL") or "nvim"
    with TemporaryDirectory() as directory:
        draft = Path(directory) / filename
        draft.write_text(current + "\n" if current else "", encoding="utf-8")
        subprocess.run([*shlex.split(editor), str(draft)], check=True)
        return draft.read_text(encoding="utf-8").removesuffix("\n")


def append_review(path: Path, content: str) -> None:
    record = {
        "type": "review",
        "author": review_author(),
        "created_at": datetime.now().astimezone().isoformat(timespec="seconds"),
        "content": content,
    }
    append_record(path, record)


def append_record(path: Path, record: dict) -> None:
    with path.open("ab+") as file:
        separator = b""
        if file.tell():
            file.seek(-1, os.SEEK_END)
            if file.read(1) != b"\n":
                separator = b"\n"
        file.write(separator + json.dumps(record, ensure_ascii=False).encode("utf-8") + b"\n")
