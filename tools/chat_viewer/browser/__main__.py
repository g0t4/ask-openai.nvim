# PYTHON_ARGCOMPLETE_OK

from ctypes import ArgumentError
import json
import shutil
from itertools import count
import os
import rich
import subprocess
import sys
import termios
import tty
from datetime import datetime, timezone
from pathlib import Path
from rich.table import Table
from typing import List, Optional
from tools.chat_viewer.humanize import humanize_size, relative_age

from wes.printing.tree_wrapper import TreeWrapper
from tools.chat_viewer.browser import annotation, critique
from tools.chat_viewer.browser.review import append_record, append_review, edit_review, latest_review, matches_snapshot, replace_review
from tools.chat_viewer.browser.cli import build_parser, enable_argcomplete

def private_traces_dir() -> Path:
    return Path.home() / "knowledge" / "traces"


def saved_snapshot(trace: Path) -> Path | None:
    directory = private_traces_dir()
    if not directory.is_dir():
        return None
    target = directory / trace.name
    if not target.is_symlink() and target.is_file() and matches_snapshot(trace, target):
        return target
    # Same-name collisions can leave gaps when a previous snapshot is trashed.
    for candidate in directory.iterdir():
        number = candidate.stem.removeprefix(trace.stem + "-")
        if (candidate.suffix == trace.suffix and candidate.stem.startswith(trace.stem + "-")
                and number.isdigit() and not candidate.is_symlink() and candidate.is_file()
                and matches_snapshot(trace, candidate)):
            return candidate
    return None


def keep_trace(trace: Path) -> Path:
    """Keep an independent snapshot. Repeated keys reuse identical copies."""
    directory = private_traces_dir()
    directory.mkdir(mode=0o700, exist_ok=True)
    if trace.suffix == ".jsonl" and (existing := saved_snapshot(trace)):
        return existing
    suffix = "-trace.json" if trace.name.endswith("-trace.json") else trace.suffix
    stem = trace.name.removesuffix(suffix)
    for number in count(1):
        target = directory / (trace.name if number == 1 else f"{stem}-{number}{suffix}")
        try:
            output = target.open("xb")
        except FileExistsError:
            if not target.is_symlink() and target.is_file() and matches_snapshot(trace, target):
                return target
            continue
        try:
            with output, trace.open("rb") as source:
                shutil.copyfileobj(source, output)
        except BaseException:
            target.unlink(missing_ok=True)
            raise
        return target


def find_trace_files(path: Path) -> List[Path]:
    """
    Walk ``path`` looking for <unix_timestamp>-trace.json files and .jsonl files
    Returns a sorted list of Paths ordered chronologically.
    """
    pattern_json = "**/[0-9]*-trace.json"
    pattern_jsonl = "**/*.jsonl"
    files_json = list(path.glob(pattern_json))
    files_jsonl = list(path.glob(pattern_jsonl))
    files = files_json + files_jsonl
    def sort_key(p):
        name = p.stem
        try:
            # try timestamp prefix
            ts = int(name.split("-")[0])
        except Exception:
            ts = 0
        return (ts, p.name)
    return sorted(files, key=sort_key)

def load_trace_json(trace_path: Path) -> dict:
    try:
        with trace_path.open("r", encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return {}

def launch_chat_viewer(trace_path: Path) -> None:
    subprocess.run(["fish", "-i", "-c", f"view_trace '{trace_path}'"], check=False)

def launch_chat_viewer_all(trace_path: Path) -> None:
    subprocess.run(["fish", "-i", "-c", f"view_trace --all '{trace_path}'"], check=False)


def file_age(path: Path):
    if path.name.endswith("-trace.json"):
        # ? should we use created timestamp here too?
        return datetime.fromtimestamp(int(path.stem.split("-")[0]))
        # use the file's created timestamp (i.e. for *.jsonl)
    return datetime.fromtimestamp(path.stat().st_ctime, tz=timezone.utc)


def resolve_trace_directory(passed_dir: str | None) -> Path:
    if passed_dir is None or passed_dir.strip() == "":
        work_dir = Path(".").resolve()
        rich.print(f"[yellow italic]⚠️ assuming {work_dir=} b/c you did not pass a directory[/]")
        return work_dir
    local_state_path = Path("~/.local/state/nvim/ask-openai").expanduser() / passed_dir
    if local_state_path.is_dir():
        # local state dir should win
        return local_state_path
    path = Path(passed_dir)
    if path.is_dir():
        # path is fallback if both are valid (i.e. pass `agents` as in local state dir + CWD has `agents` dir)
        return path
    raise ArgumentError(f"Invalid path {passed_dir}, and no {local_state_path} either")


class TraceBrowser:

    def __init__(self, passed_dir: str|None, *, profile=None) -> None:
        """
        Args:
            passed_dir: either a path to a folder, or a directory name in the ~/.local/state/nvim/ask-openai/[name] where traces are automatically captured
        """

        self.source_traces_dir = resolve_trace_directory(passed_dir)

        self.profile = profile
        self.reviewed: dict[Path, Path] = {}
        self.traces = find_trace_files(self.source_traces_dir)
        self.index = len(self.traces) - 1  # start at most recent
        rich.print(
            "[bold bright_magenta]♥ Worth keeping?[/]  [bold black on bright_cyan] k [/]"
            "  [bright_green]Save a private copy[/] [bright_yellow]~/knowledge/traces[/] [bright_magenta]♥[/]"
        )
        self.show_current()

    def print_help(self) -> None:
        table = Table(expand=False, title="Help")
        table.add_column(header="Key", justify="right", style="cyan", no_wrap=True)
        table.add_column(header="Description", style="white")

        table.add_row("q", "quit")
        table.add_row("c / t", "copy current trace path")
        table.add_row("k", "keep a private copy in ~/knowledge/traces")
        table.add_row("r", "edit your latest private review or start one (JSONL)")
        table.add_row("R", "append a new review in $EDITOR (blank cancels)")
        model = self.profile or annotation.GLIMMER.name
        table.add_row("C", f"blind critique, including strengths ({self.profile or 'original model if available'})")
        table.add_row("s / S", f"summarize / recap for resumption ({model})")
        table.add_row("m", f"ask {model} about this trace in $EDITOR")
        table.add_row("D", "move current trace to Trash (Shift+D)")
        table.add_row("Enter", "open current trace in chat_viewer")
        table.add_row("a", "open current trace in chat_viewer with --all flag")
        table.add_row("j", "dump current trace JSON pretty-printed via jq")
        table.add_row("←/→", "older / newer")
        table.add_row("h", "help")

        rich.print(table)

    def current_trace(self) -> Optional[Path]:
        if 0 <= self.index < len(self.traces):
            return self.traces[self.index]
        return None

    def show_current(self) -> None:
        trace = self.current_trace()
        if not trace:
            print("No trace files found.")
            return

        dataset_root = self.source_traces_dir.parent
        trace_path_str = str(trace.resolve())
        prefix_path_str = str(Path(dataset_root).resolve())
        display_path = trace_path_str \
            .removeprefix(prefix_path_str) \
            .removeprefix(os.sep)

        index_base1 = self.index + 1
        count = len(self.traces)
        position = f"[{index_base1}/{count}]"
        #
        size = humanize_size(trace)
        #
        created_timestamp = file_age(trace)
        age = relative_age(created_timestamp)
        #
        trace_info = f"{position} {display_path} - {age} - {size}"

        sys.stdout.write(trace_info)
        sys.stdout.write("\n")
        sys.stdout.flush()

        # meta = load_trace_json(trace)
        # print(f"  summary: {meta.get('summary', 'n/a')}")

    def newer(self):
        self.move(1)

    def older(self):
        self.move(-1)

    def move(self, step: int) -> None:
        new_index = self.index + step
        if 0 <= new_index < len(self.traces):
            self.index = new_index
            self.show_current()
        else:
            rich.print("[dim]No more traces in that direction.[/]")

    def copy_trace_file_path(self):
        trace = self.current_trace()
        if not trace:
            rich.print("[dim]No trace to copy.[/]")
            return
        self.copy(trace.resolve())

    def keep_current_trace(self):
        trace = self.current_trace()
        if not trace:
            print("No trace to keep.")
            return
        try:
            print(f"Kept privately: {keep_trace(trace)}")
        except OSError as error:
            print(f"Could not keep trace: {error}")

    def review_current_trace(self, *, new=False):
        trace = self.current_trace()
        if not trace or trace.suffix != ".jsonl":
            print("Select a JSONL trace to review.")
            return
        try:
            saved = saved_snapshot(trace)
            previous = latest_review(saved) if saved and not new else None
            current = previous[1]["content"] if previous else ""
            content = edit_review(current)
            if content == current:
                print("Review unchanged.")
                return
            if not content.strip():
                print("Review cancelled.")
                return
            if previous:
                replace_review(saved, previous, content)
            else:
                saved = saved or keep_trace(trace)
                append_review(saved, content)
            self.reviewed[trace] = saved
            print(f"Review saved privately: {saved}")
        except (OSError, ValueError, subprocess.CalledProcessError) as error:
            print(f"Could not save review: {error}")

    def annotate_current_trace(self, key: bytes) -> None:
        trace = self.current_trace()
        if not trace:
            print("No trace to annotate.")
            return
        try:
            if key == b"C":
                kind, prompt = "critique", critique.PROMPT
            elif key == b"s":
                kind, prompt = "summary", annotation.SUMMARY
            elif key == b"S":
                kind, prompt = "recap", annotation.RECAP
            else:
                kind, prompt = "annotation", edit_review(filename="question.md")
                if not prompt.strip():
                    return
            with annotation.record_source(trace) as source:
                saved = saved_snapshot(source)
                selected = saved or source
                before = selected.stat()
                record = annotation.ask(selected, kind, prompt, self.profile)
                after = selected.stat()
                if (before.st_ino, before.st_mtime_ns) != (after.st_ino, after.st_mtime_ns):
                    print("Trace changed during generation. Retry to annotate the latest version.")
                    return
                saved = saved or keep_trace(source)
                append_record(saved, record)
                self.reviewed[trace] = saved
                print(f"{kind.title()} saved privately: {saved}")
        except KeyboardInterrupt:
            print("\nCancelled.")
        except Exception as error:
            # A failed local endpoint must not take down the interactive browser.
            print(f"Could not annotate trace: {error}")

    def replay_path(self, trace: Path) -> Path:
        # Enter can show the new review without changing what copy/delete operate on.
        saved = self.reviewed.get(trace)
        if saved and saved.is_file():
            with annotation.record_source(trace) as source:
                if matches_snapshot(source, saved):
                    return saved
        return trace

    def copy(self, what):
        try:
            import subprocess, sys
            cmd = "pbcopy" if sys.platform == "darwin" else "xclip -selection clipboard"
            subprocess.run(
                cmd,
                input=str(what),
                text=True,
                shell=True,
                check=False,
            )
            print(f"Copied {what}")
        except Exception:
            print(f"Path: {what}")

    def show_chat(self):
        trace = self.current_trace()
        if trace:
            launch_chat_viewer(self.replay_path(trace))
        else:
            print("No trace to display.")

    def show_chat_all(self):
        trace = self.current_trace()
        if trace:
            launch_chat_viewer_all(self.replay_path(trace))
        else:
            print("No trace to display.")

    def delete_current_trace(self) -> None:
        trace = self.current_trace()
        if not trace:
            rich.print("[dim]No trace to delete.[/]")
            return

        trace_path = trace.resolve()
        try:
            result = subprocess.run(
                (["/opt/homebrew/bin/trash", "-F", str(trace_path)]
                 if sys.platform == "darwin" else ["trash", str(trace_path)]),
                capture_output=True,
                text=True,
                check=False,
            )
            if result.returncode == 0:
                print(f"Moved to trash: {trace_path.name}")
                self.traces.remove(trace)
                # move back to prior chat (older)
                self.older()
            else:
                print(f"Trash failed: {result.stderr}")
        except FileNotFoundError:
            print("Homebrew trash missing: brew install trash" if sys.platform == "darwin"
                  else "trash command not found in PATH")
        except Exception as e:
            print(f"Error deleting trace: {e}")

    def dump_trace_pretty(self) -> None:
        trace = self.current_trace()
        if not trace:
            rich.print("[dim]No trace to dump.[/]")
            return
        try:
            subprocess.run(["jq", ".", str(trace)], check=False)
        except FileNotFoundError:
            print("jq command not found in PATH")

    def on_char(self, char):
        if char == b'h':
            self.print_help()
        elif char in (b'c', b't'):
            self.copy_trace_file_path()
        elif char == b'k':
            self.keep_current_trace()
        elif char in (b'r', b'R'):
            self.review_current_trace(new=char == b'R')
        elif char in (b's', b'S', b'm', b'C'):
            self.annotate_current_trace(char)
        elif char == b'd':
            return  # Ignore home-row key repeat without flooding the terminal.
        elif char == b'D':
            self.delete_current_trace()
        elif char == b'j':
            self.dump_trace_pretty()
        elif char == b'a':
            self.show_chat_all()
        elif char == b'\n':
            self.show_chat()
        elif char == b'q':
            print("Exiting.")
            sys.exit()
        else:
            rich.print(f"[dim]no handler for {char=}[/]")

    def on_csi(self, sequence):
        UP_ARROW = b'\x1b[A'
        DOWN_ARROW = b'\x1b[B'
        RIGHT_ARROW = b'\x1b[C'
        LEFT_ARROW = b'\x1b[D'

        if sequence == DOWN_ARROW:
            pass
        elif sequence == UP_ARROW:
            pass
        elif sequence == LEFT_ARROW:
            self.older()
        elif sequence == RIGHT_ARROW:
            self.newer()

def input_loop(browser: TraceBrowser):
    fd = sys.stdin.fileno()
    old = termios.tcgetattr(fd)
    tty.setcbreak(fd)
    try:
        # Read one key at a time so a launched viewer can use the same terminal.
        while char := os.read(fd, 1):
            if char != b'\x1b':
                browser.on_char(char)
                continue

            next_byte = os.read(fd, 1)
            if not next_byte:
                break
            sequence = char + next_byte
            if next_byte == b'[':
                final_byte = os.read(fd, 1)
                if not final_byte:
                    break
                sequence += final_byte
            browser.on_csi(sequence)
    finally:
        termios.tcsetattr(fd, termios.TCSADRAIN, old)

def main() -> None:
    parser = build_parser()
    enable_argcomplete(parser)
    args = parser.parse_args()
    browser = TraceBrowser(args.from_dir, profile=args.profile)
    input_loop(browser)

if __name__ == "__main__":
    main()
