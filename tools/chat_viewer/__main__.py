# PYTHON_ARGCOMPLETE_OK

import atexit
import json
import difflib
import os
import sys
import subprocess
import re
from dataclasses import dataclass, field
from pathlib import Path
from rich.console import Console, Group
from rich.align import Align
from rich.syntax import Syntax
from tools.chat_viewer.message_panel import construct_message_panel
from wes.syntax import load_palette, markdown_tables
from wes.syntax.highlighting import highlight_source
from wes.syntax.neovim_highlight import NeovimSession
from wes.diff.apply_patch import render_apply_patch
from rich.panel import Panel
from rich.padding import Padding
from rich.pretty import Pretty
from rich.text import Text
from rich.table import Table
from rich.segment import Segment
import rich
from collections.abc import Iterable
from typing import Any
import hashlib
from copy import deepcopy

from tools.chat_viewer.cli import (
    ChatViewerArgs,
    build_parser,
    enable_argcomplete,
)
from tools.chat_viewer.markdown_utils import split_h2_markdown_sections
from tools.chat_viewer.markdown_inline import style_markdown_text
from wes.printing.tree_wrapper import TreeWrapper
from tools.chat_viewer.run_bash_formatter import commandline_equivalent_for_argv, format_heredoc_stdin
from tools.chat_viewer.xonsh_formatter import parse_run_xonsh_arguments
from tools.chat_viewer.timings import AssistantMessageTimingsDTO, parse_timings_from_message, format_stats_line
from tools.chat_viewer.timing_utils import parse_tool_call_timings
from tools.chat_viewer.edit_prediction import (
    CONTEXT_LINES,
    build_edit_patch,
    is_edit_prediction_prompt,
)
from tools.chat_viewer.theme import (
    header_bar,
    role_color,
    role_icon,
    tool_icon,
)

# ``force_terminal=True`` keeps rich from dropping control segments (the iTerm2
# inline-image escape) when the console's file is not a real TTY; otherwise
# ``Console._render_buffer`` strips ``control=True`` segments entirely.
_console = Console(color_system="truecolor", force_terminal=True)

preapproved_file_patterns: list[re.Pattern] = []
# When False, agent reasoning is rendered verbatim (no inline markdown styling)
# for the rare case where a long/ambiguous block is easier to read as-is.

EXCLUDED_CONTENT_HASHES: list[str] = [
    # FYI careful w/ trailing \n when computing by hand
    #   cat 1776320801-trace.json | jq --raw-output --join-output .request_body.messages[0].content | sha256
    #      use jq's --join-output which joins lines thus removing \n on end
    #
    # * Rewrites
    "4601994390a24a63f5e38160e15dd11c02361ed2be2af84d1a2ae8e77bc7392b",  # Rewrite msg1 - System Message - #1 "Ground rules" (short list of 9 bullets)
    "f7dae2933320d80989f18d7f3b973ca2fb8b57cfdfa8525736aec8e8c85a1482",  #   ground rules updated
    #
    "832293045d2b0ff4a19379aa4bfd15de6dc268434f85e01306741ca23a0f566c",  # Rewrite msg3 - ## General Code Preferences (very short)
    "3213ad85a96c3647b5ff593803be3f0f412187237932208647df3c4db75bb20d",  # Rewrite -msg? - Lua Code Preferences user message
    "0ebaabd61583d43b3f53e5452e2e14be2ecf8cd75d252c4b1eaa91d6e8b9933c",  ## Lua Code Preferences
    "6390f850273cc37a33b54af2656867da990953aa8a77a93b2a5c1331d1acb71e",  ## Lua Code Preferences FIM
    "276286fd2b2f82efa9c50bfe0ca84c66e7eef8d04553570d583ee9c003408690",  ## Lua Code Preferences FIM
    "078f633b1025188833185d8775ad8645be15ff9761cc513a9ca59860ed75ea2d",  ## Lua Code Preferences
    "8311b6b8cce26e1b8f303715cdce15971d11acf00c4489b26649b9ba5674c66a",  ## Lua Code Preferences FIM
    "ca7378d1ca7f4d5422db4b9b07a76757f969560326b87c8cdad01991cceb9e67",  ## Lua Code Preferences Rewrite
    "6371e09bb0e3805cdc9ac8b814d7b5963208272d643559b72fc8febb6e4a37e1",  ## Lua Code Preferences FIM
    #
    # * FIMs
    "7da90487ce9c82207d7f5a884bc68ae2dae75ce0b72b9636b2296760b8633d7d",  # FIM System Message - appears not to have unique values
    "71675b1a7166d68175033a5f256cfa7fe6097d25a9ed1167d3c0d884f03d438e",  # FIM msg 2 - "context that's automatically provided" - matches if NO yanks
    # - won't always match b/c IIRC yanks go at end...
    # OR I could literally do a find on blobs of text to ignore (and use current prompt values for that?)
    # TODO split markdown on headers and look for common sections within the markdown! i.e. here in FIM message 2 it has all context in one message (unlike Rewrite which puts each context item into its own user message)...
    #   so I could also go the route of separate user message for each context item type?
    #
    # * Agents/Tools
    # Agents msg1 System Message
    "771937c4c06bbd93ed1e1a0386a8b8ae0f7ce56f684d1ebf2ed25f084af2f49e",  # intro blurb before ## sections
    #
    "ec8f0516513ef8c3ddfd7a6760b44874f8b8665316323feb104f7aae0df1a00e",  # Ground rules
    "89dfb9bec0ec8587e2c9e9f80480375ddc189b36d515f1d2fae59cd6ad3909dc",  # Ground rules (FIM no \n\n)
    #
    # FYI Tool use will remain b/c it shows directories (well worth seeing each time too)
    "248d4a2751e309453b476914b6ecf1ddb2750a9033e3ecb7eb12f04c14fbd917",  # semantic_grep
    "f81ca64540efef46c8f15087775bcd0497cfc9705fc25b77fbfda98c526fa696",  # top shelf nerd commands
    "8723daf9f8aefcf1372fa7b721bacee4b75e1024fc4badcfeed8e3d4317b1b8b",  # bad commands
    "96523710d3fe5348152bffddb4c28b3a668bdfd4ef1d5530d826949e83f88afb",  ## BAD COMMANDS
    #
    "27d69e723de7d4ed60e5d8c0b0ef5f9fcae2d4de5d0c152a6c50feb1a021630d",  # apply_patch instructs (huge - worth updating)
    "febf26dcfb6df81560cdb9efe38c9c3691064cb3e2d0b6fc3fe89d0091a508d3",  # 2026-04-16 apply_patch changes (current version)
    "f468af805b3d4832b64ba516ca94b729ec5332524564b4c5e2fc7b4ffaa2c112",  #  agents apply_patch instruction 2026-05-09
    #
    # python code prefs:
    "2a29088b7b85f47b3f55caf9adff674f5e0ab345e4b3a01443f9bef29ff933b3",  # agents user msg3 -  python code preferences (short)
    "7f579161c8af585c55ea5dcc35b79bbee399a3b2f4d0461f4df50e17f34a0866",  # python code prefs updated
    "bd6abb18b2eb841a0fe1e6a89e93227744a24dec391c11034966bd5032716147",  # Python Code Preferences (FIM)
    "c43c46905fcf70315ff3929e76ba70d5190002abc20a24cfb8d2f6d44e11d60f",  ## Python Code Preferences
    "fc581a8b5aa1c4d88597127dd96b7efbdf42251fa914981850a763fc1331d875",  ## Python Code Preferences
    "a844f2839047f9959d06f26720378f57124635fc89d691d376147926c5ff7c6b",  ## Python Code Preferences
    "741d8c7d24f66cae2957a7e856cf6656bacce97cdfddd8febe41071d16014b35",  ## Python Code Preferences
    "0b17741fc0ab82348b6a377b7fcdfd27d91fa63039b35207c53ff04d2a8fbe48",  # ## Python Code Preferences
    #
    "232276fe3bb7baf13ede0343f5c076774b2dbd64be3b010a314b85816f718f31",  # rewrite - fish user prefs
    "4f20f6289174db47cefe46f27829c02078f22ce8717594b10c2551c18a57fca6",  # manually added exclusion
    #
    "0136a4aa31976d7f7e35778c4a94356836e189ceb4f37ccf5fe3aed94dda9780",  # Fish syntax examples
    "b1b230c60a363b6e44b6135d15ff1e8d30e83df41d2adfd079d7209ab6e7234e",  # Fish syntax examples (todo is there a difference in how split sections is working that causes the whole match to be different than partial match for same section content?)... NBD just a possible thing to consider
    #
    #
    "b6726077e8204487d5b12facab182f5dc48b85def2dcf72987573cfab3599d22",  ## Fish Shell
    "f696757ba196454bbde350bc52c480d87a747f4fc3374b9ef86e0be26997b3da",  ## Fish Shell
    #
    "511f32b9bf45f71b8a1a807d3636e9694c2c6ad13cc68166ca6741455eb72df7",  # General project code rules
    "8f9ce1c508b6ed7f217818da62222e65643092d1e679f31cb738153edec72cb0",  # General Code Preferences (FIM one + trailing \n\n) # TODO strip trail new lines before compute hash?
    "f2fea7d3d5637345a1862e068f59c3ac597bb70dbf95d30c32830b082f921cfc",  # General Code Preferences (latest in FIM so no \n\n)
    "06cac07ff8d9db3035a3d154c21a3088e5ef31342d120e64f0eecc2ee2f71c63",  ## General Code Preferences
    "a67e2c61120110849d3b81f51a76c3ecdcf7b39045da84b92e3055d2016c49ba",  ## General Code Preferences
    #
    "b870ef7225f0a2b973f266c40ceba102867224ce64709d96ad01c9e532f15ba4",  ## Committing (gptoss author)
    "2ddf6ba106f6c037ee986e69a1f0df37b64b8e2501388fff1933a8ffd49333ba",  ## Committing (qwen author)
    "a44326d06b491c9406c0b9d560aed11df0cd36e3bcb9afe0e574e8582245a56c",  ## Committing
    "667c5c7b600b24bb3516bef99ba0b9af69af16f1c5941892f7e69d57137218a1",  ## Committing (deepseek)
    #
    "5b4513e0987158cfbc9225e1535f437eb054f5ca5455759984dcbf7631f56197",  ## Fetch tool
    "a9e229dae529161fe195077c1d6c79cc66ab3c37e287a20d9203616f13596d0a",  ## Fetch Tool
    #
    "8413badb34e5ddcff9e8789486a47d6f7cf4d3e9a65a353af54af6b489d84483",  ## Tool use
    #
    # system message common directories I modify:
    "d19df70165c3e1214bfe6ca4fc12c03abf07b1dba26df369f2340e7387e33864",  ## Current directory - dotfiles
    #
    # FIM system prompt
    "fb1842d9f11887b8a23baf27c8faa6c1ee58ed9047b8b6431ef8b277787dd156",  ## You are completing code from a Neovim plugin...
    "80c4c3b46c1c387c83a08d102d4a89a869b006ed8bf054a6c3217c9dca1d0a49",  ## Example: suggest middle of line (cursor has existing code before and after it)
    "21e6255cbed477f7d444b57093d4a3a5ad517eab0f0c5a65b78ac1cb1033bb07",  ## Example: cursor is indented
    #
    "8d81ff4c004007e887bee0462ab6e1de3d712c62d856c3b004b3771c1784501e",  # Here is context that's automatically provided, that MAY be relevant.
]

FIM_PREFIX = "<|fim_prefix|>"
FIM_MIDDLE = "<|fim_middle|>"
FIM_SUFFIX = "<|fim_suffix|>"
CURSOR_IS_HERE = "<|CURSOR_IS_HERE|>"


@dataclass
class TraceMessageDTO:
    """Standardized projection of a raw message dict for chat viewer consumers.

    Input sources map each raw message dict onto this contract so consumers
    can rely on dot access instead of dict lookups. The original dict is kept
    on ``raw`` for anything the projection does not cover (i.e. experiments).
    """

    role: str = ""
    content: Any = None
    tool_calls: list[dict[str, Any]] = field(default_factory=list)
    tool_call_id: str | None = None
    reasoning_content: str | None = None
    partial: bool = False
    output_json: bool = False
    timings: AssistantMessageTimingsDTO | None = None
    raw: dict[str, Any] = field(default_factory=dict)

    @classmethod
    def from_dict(cls, raw: dict[str, Any]) -> "TraceMessageDTO":
        return cls(
            role=raw.get("role", "").lower(),
            content=raw.get("content"),
            tool_calls=raw.get("tool_calls") or [],
            tool_call_id=raw.get("tool_call_id"),
            reasoning_content=raw.get("reasoning_content"),
            partial=bool(raw.get("_partial")),
            output_json="output.json" in raw,
            timings=parse_timings_from_message(raw),
            raw=raw,
        )


@dataclass
class TraceDTO:
    """Information extracted from a trace file or stream."""

    messages: list[TraceMessageDTO]
    model_name: str | None = None
    # FYI this `timings` is just last_assistant_timings... I don't care about supporting this right now... if I do, I can move this into loader logic that maps this to the last assistant message object (raw/DTO)... tracking it here is super confusing, especially plural timings
    #   nice thing about this DTO is it brought out this oddity!


def is_raw_completion_fim(data: dict) -> bool:
    """Check if this is a raw completion trace with FIM marker."""
    if not is_raw_completion_trace(data):
        return False

    request_body = data.get("request_body", {})
    prompt = request_body.get("prompt", "")
    return FIM_MIDDLE in prompt


def _extract_fim_code_block(text: str) -> str | None:
    """Extract the fenced code block containing the chat-style FIM cursor marker."""
    for match in re.finditer(r"```[^\n]*\n(.*?)\n```", text, re.DOTALL):
        code_block = match.group(1)
        if CURSOR_IS_HERE in code_block:
            return code_block
    return None


def _parse_native_fim(prompt: str, completion: str) -> dict | None:
    """Parse native FIM (FIM_PREFIX/FIM_SUFFIX/FIM_MIDDLE tokens) into diff components."""
    middle_idx = prompt.find(FIM_MIDDLE)
    prefix_idx = prompt.find(FIM_PREFIX)
    suffix_idx = prompt.find(FIM_SUFFIX)
    if middle_idx < 0 or prefix_idx < 0 or suffix_idx < 0:
        return None

    # we skip everything before FIM_PREFIX (it's only used in repo level FIM where you have other files included before the FIM PSM request
    # prefix is FIM_PREFIX until FIM_SUFFIX
    prefix = prompt[prefix_idx + len(FIM_PREFIX):suffix_idx]
    # suffix is FIM_SUFFIX until FIM_MIDDLE
    suffix = prompt[suffix_idx + len(FIM_SUFFIX):middle_idx]
    return {
        "prefix": prefix,
        "suffix": suffix,
        "completion": completion,
        "diff_type": "fim",
    }


def _parse_chat_style_fim(prompt: str, completion: str) -> dict | None:
    """Parse chat-style FIM (CURSOR_IS_HERE marker in a fenced code block) into diff components."""
    code_block = _extract_fim_code_block(prompt)
    if code_block is None:
        return None
    # The code block's CURSOR_IS_HERE marker is the actual cursor position; the
    # intro ("Please suggest text to replace <|CURSOR_IS_HERE|>:") also uses it,
    # so grab the LAST occurrence (inside the code block).
    cursor_idx = code_block.rfind(CURSOR_IS_HERE)
    if cursor_idx < 0:
        return None
    prefix = code_block[:cursor_idx]
    suffix = code_block[cursor_idx + len(CURSOR_IS_HERE):]
    return {
        "prefix": prefix,
        "suffix": suffix,
        "completion": completion,
        "diff_type": "fim",
    }


def parse_fim_diff(prompt: str, completion: str) -> dict | None:
    """Parse a FIM-style prompt into diff components (native or chat-style)."""
    if CURSOR_IS_HERE in prompt:
        return _parse_chat_style_fim(prompt, completion)
    return _parse_native_fim(prompt, completion)


def print_fim_diff(prompt: str, completion: str) -> None:
    """Print a FIM completion diff (native FIM tokens or chat-style CURSOR_IS_HERE)."""
    parsed = parse_fim_diff(prompt, completion)
    if not parsed:
        return

    # Edit Predictions replaced the FIM contract: the completion is an anchored
    # edit of the code shown, not text filling a hole at the cursor.
    if is_edit_prediction_prompt(prompt):
        print_edit_prediction_diff(prompt, completion)
        return

    before_lines = parsed["prefix"].split("\n")
    before_omitted = len(before_lines) - CONTEXT_LINES if len(before_lines) > CONTEXT_LINES else 0
    prefix = "\n".join(before_lines[-CONTEXT_LINES:]) if before_omitted > 0 else parsed["prefix"]

    after_lines = parsed["suffix"].split("\n")
    after_omitted = len(after_lines) - CONTEXT_LINES if len(after_lines) > CONTEXT_LINES else 0
    suffix = "\n".join(after_lines[:CONTEXT_LINES]) if after_omitted > 0 else parsed["suffix"]

    old_text = prefix + suffix
    new_text = prefix + completion + suffix

    _console.print(header_bar("TLDR - FIM DIFF", "cyan", _console.width))
    # FYI not a fan of both tree + console.print/rule uses... usually I like trees when I defer print until full output is built... meh for now
    root = TreeWrapper.hidden_root()
    if before_omitted or after_omitted:
        root.add_with_markup("[dim] • Showing 10 lines of context before/after[/]")

    # completions are always INSERTIONS only... so just mark it as green! no need to run a diff
    final_text = Text(prefix) + Text(completion, style="bold italic green") + Text(suffix)
    root.add(final_text)
    root.blank_line()
    _console.print(root)


def print_edit_prediction_diff(prompt: str, completion: str) -> None:
    """Print an Edit Predictions suggestion as a ``wes-diff -y`` side-by-side diff.

    Unlike a FIM completion (an insertion at the cursor), the model leads with a
    verbatim anchor line and its edit may *replace* lines, so the TLDR builds a
    unified patch of the code shown before → after the edit and renders it through
    ``wes.diff`` the same way the ``wes-diff`` command would.
    """
    _console.print(header_bar("TLDR - EDIT PREDICTION", "green", _console.width))
    root = TreeWrapper.hidden_root()

    patch = build_edit_patch(prompt, completion)
    if patch is None:
        root.add_with_markup("[yellow] • no anchor matched the code shown, so the suggestion is not aligned[/]")
        root.add(Text(completion, style="bold italic green"))
        root.blank_line()
        _console.print(root)
        return
    if not patch:
        root.add_with_markup("[dim] • the suggestion is identical to the code shown[/]")
        root.blank_line()
        _console.print(root)
        return

    from wes.diff.side_by_side import render_side_by_side

    rendered = render_side_by_side(patch, width=_console.width, colored=True, word_diff=True)
    # The renderer already wrapped every row to the console width; print the ANSI
    # as styled segments without letting rich re-wrap them.
    _console.print(Text.from_ansi(rendered.decode("utf-8")), soft_wrap=True)
    _console.print()


def find_fim_diff(messages: list[TraceMessageDTO]) -> tuple[str, str] | None:
    """Find the FIM prompt + completion pair in messages for the diff summary.

    Supports both native raw completions (``user_raw``/``assistant_raw`` with
    ``FIM_MIDDLE``) and chat-style FIM (``user``/``assistant`` messages with the
    ``CURSOR_IS_HERE`` marker).
    """
    if len(messages) < 2:
        return None

    # Native raw completion: user_raw (FIM_MIDDLE) followed by assistant_raw
    first_msg = messages[0]
    if first_msg.role == "user_raw" and FIM_MIDDLE in _extract_content(first_msg):
        second_msg = messages[1]
        if second_msg.role == "assistant_raw":
            return _extract_content(first_msg), _extract_content(second_msg)

    # Chat-style FIM: last user message w/ CURSOR_IS_HERE followed by an assistant message
    last_user_idx = -1
    for idx, msg in enumerate(messages):
        if msg.role == "user" and CURSOR_IS_HERE in _extract_content(msg):
            last_user_idx = idx
    if last_user_idx < 0:
        return None
    for msg in messages[last_user_idx + 1:]:
        if msg.role == "assistant":
            return _extract_content(messages[last_user_idx]), _extract_content(msg)
    return None


REWRITE_SELECTION_MARKER = "Here is the code I selected:"


def _extract_first_code_block(text: str) -> str | None:
    """Extract the first fenced code block from text (returns None if absent)."""
    match = re.search(r"```[^\n]*\n([\s\S]+?)```", text)
    if match:
        return match.group(1)
    return None


def find_rewrite_diff(messages: list[TraceMessageDTO]) -> tuple[str, str] | None:
    """Find the user-selected code + assistant rewrite pair for the diff summary."""
    if not messages:
        return None

    # Find the last user message carrying the rewrite selection marker
    last_user_idx = -1
    for idx, msg in enumerate(messages):
        if msg.role == "user" and REWRITE_SELECTION_MARKER in _extract_content(msg):
            last_user_idx = idx
    if last_user_idx < 0:
        return None

    # Extract the selected code from the user message
    user_content = _extract_content(messages[last_user_idx])
    selection_match = re.search(
        r"Here is the code I selected:\s*```[^\n]*\n([\s\S]+?)```",
        user_content,
    )
    if not selection_match:
        return None
    old_text = selection_match.group(1)

    # Find the assistant's rewrite after the user message
    for msg in messages[last_user_idx + 1:]:
        if msg.role == "assistant":
            assistant_content = _extract_content(msg)
            # Prefer the first code block, else treat the whole response as the rewrite
            new_text = _extract_first_code_block(assistant_content) or assistant_content
            return old_text, new_text
    return None


def print_rewrite_diff(old_text: str, new_text: str) -> None:
    """Print a rewrite diff (red = removed, green = added)."""
    _console.print(header_bar("TLDR - REWRITE DIFF", "magenta", _console.width))
    root = TreeWrapper.hidden_root()

    for line in difflib.ndiff(old_text.splitlines(), new_text.splitlines()):
        if line.startswith("+ "):
            root.add(Text(line[2:], style="green"))
        elif line.startswith("- "):
            root.add(Text(line[2:], style="red"))
        else:
            root.add(Text(line[2:]))
    root.blank_line()
    _console.print(root)


def is_raw_completion_trace(data: dict) -> bool:
    """Check if this is a raw completion trace (llamacpp /completions endpoint).

    Raw traces have no messages array but have request_body.prompt and top-level content.
    """
    request_body = data.get("request_body", {})
    if not isinstance(request_body, dict):
        return False

    has_prompt = "prompt" in request_body and request_body["prompt"] is not None and request_body["prompt"] != ""
    has_messages = "messages" in request_body
    has_content = "content" in data and data["content"] is not None and data["content"] != ""

    # Raw = has prompt + top-level content, but NO messages
    return has_prompt and has_content and not has_messages


def create_raw_completion_messages(data: dict) -> list[TraceMessageDTO]:
    """Create synthetic messages for raw completions (llamacpp /completions endpoint)."""
    messages = []
    request_body = data.get("request_body", {})
    prompt = request_body.get("prompt", "")
    completion = data.get("content", "")

    if prompt:
        messages.append(TraceMessageDTO.from_dict({"role": "user_raw", "content": prompt}))

    if completion:
        messages.append(TraceMessageDTO.from_dict({"role": "assistant_raw", "content": completion}))

    return messages


def load_preapproved_files() -> None:
    sync_dir = os.getenv("dropbox_sync_dir")
    if not sync_dir:
        return
    preapproved_path = Path(sync_dir) / "dotfiles" / "preapproved.txt"
    if not preapproved_path.is_file():
        return
    for raw in preapproved_path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()

        is_comment_line = bool(re.match(r'\s*#', line))
        if not line or is_comment_line:
            continue

        try:
            preapproved_file_patterns.append(re.compile(line))
        except re.error as exc:
            sys.exit(f"Invalid regular expression '{line}': {exc}\n\nFix this (or comment out the line) to continue...")


def is_preapproved(file_path: str) -> bool:
    return any(pat.search(file_path) for pat in preapproved_file_patterns)


@dataclass
class SectionDTO:
    # message.content or subset of message.content to show/hide
    content: str
    content_hash: str = field(init=False)
    is_excluded: bool = field(init=False)

    def __post_init__(self) -> None:
        # Compute hash and exclusion flag based on the content.
        self.content_hash = hashlib.sha256(self.content.encode("utf-8")).hexdigest()
        self.is_excluded = not args.show_all and self.content_hash in EXCLUDED_CONTENT_HASHES

    def get_renderable(self):
        # return RenderGroup(Text(self.content))
        lines = self.content.splitlines()
        header_line = lines[0]  # should be ## line always
        body = "\n".join(lines[1:])

        # * special emphasis on key sections
        emphasize_headings: dict[str, str] = {
            "## Recent yanks (copy to clipboard):": "gray0 bold on deep_pink1",
            # add other mappings here as needed
        }

        override_header_style = next(
            (style for heading, style in emphasize_headings.items() if heading in header_line),  # note "in" not "==" for matching
            None,
        )
        if override_header_style:
            return Group(Text(header_line, style=override_header_style), _markdown(body))

        # else treat header as markdown too:
        return _markdown(self.content)


def _split_content_into_sections(content: str) -> list[SectionDTO]:
    whole_hash = hashlib.sha256(content.encode("utf-8")).hexdigest()
    if not args.show_all and whole_hash in EXCLUDED_CONTENT_HASHES:
        # TODO why not just return it with is_excluded = True???
        return []

    return [SectionDTO(content=sec) for sec in split_h2_markdown_sections(content)]


def build_user_auto_rag_matches_message(raw_content: str) -> (bool, TreeWrapper | None):
    """Build Semantic Grep matches into a tree, or None if nothing is visible.

    Returns None when the content isn't a Semantic Grep block, or when every
    match is excluded (e.g. public files) so the parent message can be hidden.
    """
    if not raw_content.strip().startswith('# Semantic Grep matches:'):
        return False, None

    # FYI no indentation with RAG matches so just use a root tree and everything is top level (headers differentiate sections)
    root = TreeWrapper.hidden_root()
    root.add_with_markup("[dim]Semantic Grep matches:[/]")
    has_visible_match = add_semantic_grep_markdown_sections(root, raw_content)

    if has_visible_match:
        return True, root
    return True, None


def add_semantic_grep_markdown_sections(root: TreeWrapper, markdown: str) -> bool:
    """Render Semantic Grep markdown sections into ``root``.

    Each ``## <file>:<start>-<end>`` section becomes a MATCH header plus a
    syntax-highlighted snippet (language inferred from the file extension).
    Returns True if at least one section was rendered.
    """
    has_visible_match = False
    for section in split_h2_markdown_sections(markdown):
        lines = section.splitlines()
        if not lines:
            continue
        header = lines[0]

        # just strip leading `## ` and keep the rest, which is the file with its position
        #   /foo/bar.json:1-10 or /foo/boo.js:10:4-20:8 (latter includes column offsets too)
        file_location = re.sub(r"^##\s+", "", header)

        # TODO extract and add tests, return DTO
        match = re.match(r"^(.+?):(\d+)(:\d+)?-(\d+)(:\d+)?", file_location)
        if not match:
            continue

        file_path = match.group(1)

        if not args.show_all and is_preapproved(str(file_path)):
            continue

        root.add_with_markup(f"🔍 MATCH {file_location}")  # keep the original format!
        md_fence = "\n".join(lines[1:]).strip("\n")  # strip("\n") strips blanks before/after fence indicators (NOT within the code chunk, I do not want within stripping)
        root.add(_markdown(md_fence))
        root.blank_line()
        has_visible_match = True
    return has_visible_match


def _pretty_no_truncate(text: Any):
    # ?? was I relying on soft_wrap=True from pprint (this replaced pprint)? if yes, what makes sense in a Tree instead?
    return Pretty(
        text,
        indent_guides=False,
        expand_all=True,
    )


def yank(mapping, key: str, default=None):
    value = mapping.get(key, default)
    if key in mapping:
        del mapping[key]
    return value


def load_jsonl_records(path: Path) -> Iterable[dict[str, Any]]:
    # https://jsonlines.org/
    # aka new line delimited JSON
    # each line is a record
    with open(path, "r", encoding="utf-8") as f:
        lines = f.readlines()
    for line in lines:
        if line.strip() == "":
            continue
        record = json.loads(line)

        # data pre-conditions, abort if violated
        if not isinstance(record, dict):
            # `list` is not allowed
            _console.print(f"record must be a dict (object)... aborting:")
            _console.print(f"  actual type: {type(record)}")
            _console.print(f"  {record=}")
            return  # stop for now so user sees the problem (not glossed over)
        if not "type" in record:
            _console.print(f"record is missing type:")
            _console.print(f"  {record=}")
            return
        yield record


def get_model_name_from_jsonl_messages(records) -> str | None:
    # TODO turn this into a print_model_name so we dont pass it around
    # TODO lets take old formats and wrap them as records too? so I can pass records into the main loop to print messages (and then I can print other recrod info) and long term move to records
    assistant_records = [r for r in records if r["type"] == "message" and r["message"]["role"] == "assistant"]
    # _console.print(assistant_records)
    if not any(assistant_records):
        print("none")
        return None
    first = assistant_records[0]
    # _console.print(first["metadata"])
    # TODO defensive checks... I'd love to not use dictionaries TBH
    # TODO check if diff model name than first and if so print that variation on assistant chat boxes? I don't currently do this but I could see a time to do this
    # ... TODO actually we should track that as a model change record type (could be logical off of asssistant responses too b/c the server can use a diff model than client asked for)
    metadata = first['metadata']
    if not metadata:
        return ""
    response = metadata['response']
    return response.get('model') or response.get('model_name')


def hack_copy_jsonl_record_timings_to_raw_message_like_nvim_harness(record):
    raw_message = record.get("message")

    # # TODO move away from hiding record's metadata too:
    # # TODO either copy it here or restructure the inner format to TraceRecord and not just a TraceMessageDto
    #   TODO and then have the legacy trace format map to the record style instead of right now where jsonl records are mapped to legacy format-ish
    # raw_message["metadata"] = record.get("metadata", {}) # append metadata to all records now

    if raw_message["role"] != "assistant":
        # no warnings, cuz no timing :)
        return raw_message

    # if not "clanker_mode" in str(trace_file):
    #     rich.print("[yellow]not ready to support JSON outside clanker_mode[/]")
    #     rich.print(record)
    #     return raw_message

    if not "metadata" in record:
        rich.print("[yellow]missing metadata, cannot find record's timing[/]")
        rich.print(record)
        return raw_message

    metadata = record.get("metadata")
    if not isinstance(metadata, dict):
        rich.print("[yellow]missing metadata.response, cannot find record's timing[/]")
        rich.print(record)
        return raw_message

    response = metadata.get("response") or {}

    # FYI backend is set in traces by the nvim harness and the new ChatOpenAICompatible client
    # only set a default when the trace itself doesn't carry one
    if "backend" not in raw_message:
        backend = response.get("backend") or metadata.get("backend")
        if backend:
            raw_message["backend"] = backend

    # TODO would be better to reformat to use the metadata object directly me thinks! now that I have cut over to JSONL for new traces I can use this new format as primary and drop supporting old traces (or add adapters for those, not this)
    if "model" in response:
        raw_message["model"] = response.get("model")

    has_timing_data = (
        "token_usage" in response
        or "usage" in response
        or "usage" in metadata
        or "timings" in response
        or "metrics" in response
    )
    if not has_timing_data:
        rich.print("[yellow]no timing data found in record.metadata, cannot find record's timing[/]")
        rich.print(record)
        return raw_message

    # FYI metadata["usage"] is langchain's mapping if it was a langchain client (not original openai formatted usage)
    # langchain takes openai's `usage` and returns it under `response.token_usage`
    # likewise `metrics` is put under `response.metrics` (not renamed in this case)
    # then langchain creates a new `usage` by transforming names in `response.token_usage`
    # IOTW if I want the original `usage` then take it from `token_usage`
    if "token_usage" in response:
        raw_message["usage"] = response["token_usage"]
    elif "usage" in response:
        raw_message["usage"] = response["usage"]
    elif "usage" in metadata:
        raw_message["usage"] = metadata["usage"]
    if "metrics" in response:
        raw_message["metrics"] = response["metrics"]
    if "timings" in response:
        raw_message["timings"] = response["timings"]
    return raw_message


def load_trace_messages_from_path(trace_file: Path) -> TraceDTO:
    if not trace_file.is_file():
        print(f"File not found: {trace_file}")
        sys.exit(1)
    if str(trace_file).endswith(".jsonl"):
        records = list(load_jsonl_records(trace_file))
        model_name = get_model_name_from_jsonl_messages(records)
        messages = [ \
            TraceMessageDTO.from_dict(hack_copy_jsonl_record_timings_to_raw_message_like_nvim_harness(r))
            for r in records
            if "message" in r and "type" in r and r["type"] == "message"
        ]
        return TraceDTO(messages=messages, model_name=model_name)

    with trace_file.open("r", encoding="utf-8") as f:
        data = json.load(f)

    # FYI if you want to support old traces that had last_see for only the last assistant message timings then graft that onto the last message's raw/DTO object
    messages = load_messages(data)
    model_name = get_model_name_from_legacy_nvim_trace(messages, data)

    # * include response message at end of trace
    if "response_message" in data:
        # * trace.json
        response = data["response_message"]
        if isinstance(response, dict):
            response["output.json"] = True
            messages.append(TraceMessageDTO.from_dict(response))
    else:
        # * legacy output.json
        output_path = trace_file.parent / "output.json"
        if output_path.is_file():
            with output_path.open("r", encoding="utf-8") as f:
                response = json.load(f)
                if isinstance(response, dict):
                    response["output.json"] = True
                    messages.append(TraceMessageDTO.from_dict(response))

    return TraceDTO(messages=messages, model_name=model_name)


def get_model_name_from_legacy_nvim_trace(messages, data):
    # when I say legacy nvim I mean before (if we do) convert to langchain tooling in neovim
    # legacy nvim traces stored per model (after removing last_sse)
    # with last_sse (older format) the model was only stored for last assistant message via global last_sse
    return messages[-1].raw.get("model") \
        or data.get("last_sse", {}).get("model")


def show_rest_of_request_body_properties(data):
    # typical request body, has messages, tools, temp, etc
    # FYI print other properties at the top (i.e. tools)... if some of these nag me I can always write handlers for them to make them pretty too
    #   primary is going to be tools list and that tends to look good as is in JSON b/c it is itself a JSON schema
    # only show rest of request body in verbose mode (--all)
    print_section_header("UNPROCESSED request.body properties", color="cyan")
    _pretty_no_truncate(data)


def load_messages(data) -> list[TraceMessageDTO]:
    if isinstance(data, list):
        # * only has list of messages
        return [TraceMessageDTO.from_dict(message) for message in data]
    if isinstance(data, dict):
        # Check for raw completions first (llamacpp /completions endpoint)
        if is_raw_completion_trace(data):
            return create_raw_completion_messages(data)

        if "request_body" in data:
            # * -trace.json has request_body.messages
            data = data["request_body"]
        if "messages" in data:
            messages = data["messages"]
            del data["messages"]
            if args.show_all:
                show_rest_of_request_body_properties(data)
            return [TraceMessageDTO.from_dict(message) for message in messages]
    return []


def load_trace_messages_from_stream(stream) -> TraceDTO:
    # assume stream can be:
    #   jq .messages | this
    #   cat *-trace.json | this
    #   cat input-messages.json | this
    data = json.load(stream)
    # FYI if you want to support old traces that had last_see for only the last assistant message timings then graft that onto the last message's raw/DTO object
    messages = load_messages(data)
    model_name = get_model_name_from_legacy_nvim_trace(messages, data)

    if "response_message" in data:
        # * trace
        response = data["response_message"]
        if isinstance(response, dict):
            response["output.json"] = True
            messages.append(TraceMessageDTO.from_dict(response))
    # FYI cannot assume output.json is related (or any othe file) given this data is from STDIN

    return TraceDTO(messages=messages, model_name=model_name)


def insert_newlines(content: str) -> str:
    return content.replace("\\n", "\n")


def _format_json(content: Any) -> str:
    try:
        return json.dumps(content, indent=2)
    except Exception:
        return str(content)


def _extract_content(msg: TraceMessageDTO) -> Any:
    content = msg.content or ""
    if isinstance(content, dict) and "text" in content:
        return content["text"]
    return content


def build_user_message(msg: TraceMessageDTO) -> TreeWrapper | None:
    """
    Build messages from a user: user message or system/developer instructions message.
    Assume content may be markdown
    """
    raw_content = _extract_content(msg)

    # ? maybe add HiddenMessage type that replaces None so I can use None to decide if a given matcher applied or not?
    if not raw_content:
        return build_empty_user_message(msg)

    if isinstance(raw_content, list):
        root = TreeWrapper.hidden_root()
        for item in raw_content:
            if item.get("type") == "image_url":
                _add_mcp_image_item(root, deepcopy(item))
            elif item.get("type") == "text":
                text_tree = build_user_message(TraceMessageDTO(content=item.get("text", "")))
                if text_tree is not None:
                    root.children.extend(text_tree.children)
        return root

    # this method exists to make explicit there are two builders for user messages by dispatching one here)
    # FYI can add more if they arise in future (special user message types)

    # * short-circuit for user message that contains auto RAG matches
    is_auto_rag, message = build_user_auto_rag_matches_message(raw_content)
    if is_auto_rag:
        return message

    return build_default_user_message(raw_content)


def build_empty_user_message(msg: TraceMessageDTO):
    root = TreeWrapper.hidden_root()
    # FYI you can remove this warning entirely and return None if you want... just leave this until you see how often you encounter this...
    # only thing I can think of would be submitting an empty message but even then my tooling would prepend interrupt and/or other automatic guidance, so I don't think this would ever happen
    # but I wanna know about it when it does
    root.add_with_markup("[dim italic]empty content (was this intentional? does this ever happen?)[/]")
    # root.add(_syntax(_format_json(msg), "json"))
    return root


def build_default_user_message(raw_content: str) -> TreeWrapper | None:
    sections = _split_content_into_sections(raw_content)
    if not sections:
        return None

    root = TreeWrapper.hidden_root()
    for sec in sections:
        if sec.is_excluded:
            continue
        if args.show_all:
            hash_comment = (sec.content.splitlines()[0] or "")[0:30]  # limit # of characters
            if not hash_comment.startswith("#"):
                hash_comment = ""
            root.add(f'[dim]"{sec.content_hash}",  # {hash_comment}[/]')
        root.add(sec.get_renderable())

    if not root.children:
        # hide the message entirely, the number in the chat viewer will signal hidden messages
        return None
    return root


def decode_if_json(content):
    if isinstance(content, str):
        try:
            # return dict/object (or w/e it parses into, if it parses)
            return json.loads(content)
        except Exception:
            # return as str if parse fails
            return insert_newlines(content)
    # keep w/e type (dict, list, etc... don't care)
    return content


def build_semantic_grep_markdown_result(root: TreeWrapper, content: str, request: dict[str, Any] | None = None) -> bool:
    """Render the flattened markdown format (``## file:loc`` + fenced code block)."""
    if not isinstance(content, str):
        return False

    query = _extract_semantic_grep_query(request)
    if query:
        root.add_with_markup(f"🔎 [bold]query:[/] {query}")
        root.blank_line()

    if add_semantic_grep_markdown_sections(root, content):
        return True

    # not the expected H2-section format; fall back to plain markdown rendering
    root.add(_markdown(content))
    return True


def build_semantic_grep_result(root: TreeWrapper, content: Any, request: dict[str, Any] | None = None) -> bool:
    """Dispatch a semantic_grep result to the builder matching its content format.

    We only reach this for literal ``semantic_grep`` requests, so the format can
    be inferred from the content type alone:
      - str  => the flattened markdown format (## file:loc + fenced code block)
      - dict with "matches" => the legacy Language Server matches objects format
    """

    def _unhandled():
        rich.print(f"[bold white on red]Unsupported semantic_grep content type, should be str or dict, but was {type(content)}[/]")
        return False

    return build_semantic_grep_markdown_result(root, content, request) \
        or _unhandled()
    # or build_semantic_grep_lsp_matches_result(root, content, request) \


def _extract_semantic_grep_query(request: dict[str, Any] | None) -> str | None:
    """Pull the ``query`` argument out of a semantic_grep tool call request."""
    if not request:
        return None
    arguments = (request.get("function") or {}).get("arguments")
    if not arguments:
        return None
    try:
        parsed = json.loads(arguments) if isinstance(arguments, str) else arguments
    except Exception:
        return None
    if isinstance(parsed, dict):
        query = parsed.get("query")
        if isinstance(query, str) and query:
            return query
    return None


def build_semantic_grep_lsp_matches_result(root: TreeWrapper, content: Any, request: dict[str, Any] | None = None):
    has_lsp_matches = isinstance(content, dict) \
        and "matches" in content \
        and isinstance(content["matches"], list)
    if not has_lsp_matches:
        return False

    # * use the tool call request (query) to give the results context
    query = _extract_semantic_grep_query(request)
    if query:
        root.add_with_markup(f"🔎 [bold]query:[/] {query}")
        root.blank_line()

    matches = content["matches"]
    counter = 1  # show counter for easily tracking where I am at in the list
    for match in matches:
        # FYI only file/text are relevant for review (skip rest)
        file = match.get("file")
        end_line_base0 = match.get('end_line_base0')
        start_line_base0 = match.get('start_line_base0')

        skip = not args.show_all and is_preapproved(str(file))
        if skip:
            continue

        header = f"🔍 MATCH {counter}"
        if file:
            header += f": [bold]{file}[/]"
            if isinstance(start_line_base0, int) and isinstance(end_line_base0, int):
                header += f":{start_line_base0+1}-{end_line_base0+1}"
        root.add_with_markup(header)
        # root.add_pretty(match) # useful for troubleshooting... dump it all, beautifully!

        text = match.get("text", "")
        if isinstance(text, str):
            ext = os.path.splitext(file)[1].lstrip('.').lower() if file else ""
            # CAREFUL this uses pygment to syntax highlight (color)... and I am opting into defaults whereas my tree.add_syntax() sets a diff theme
            root.add(_syntax(text, ext or "text"))
        else:
            root.add_with_markup(f"[red bold]UNEXPECTED 'text' field type (rag matches s/b str only):[/]") \
                .add(_pretty_no_truncate(text))
        root.blank_line()

        counter += 1

    #  FYI could add a verbose flag to dump full matches (so can see all fields):
    # pprint_asis(content) # for dumping full content
    return True


def build_tool_call_requests_by_id(messages: list[TraceMessageDTO]) -> dict[str, dict[str, Any]]:
    """Map each assistant tool_call id -> its request dict (function name + arguments).

    A tool *result* message only carries ``tool_call_id``; looking up the matching
    assistant tool call here lets the result renderer make formatting decisions
    based on the *request* (e.g. dispatch on ``function.name``, show the query).
    """
    requests_by_id: dict[str, dict[str, Any]] = {}
    for msg in messages:
        if msg.role != "assistant":
            continue
        for call in msg.tool_calls:
            call_id = call.get("id")
            if call_id:
                requests_by_id[call_id] = deepcopy(call)  # copy so other mods to original don't affect this copy
    return requests_by_id


def get_tool_call_request(
    msg: TraceMessageDTO,
    requests_by_id: dict[str, dict[str, Any]],
) -> dict[str, Any] | None:
    """Resolve the tool call request that produced ``msg`` via ``tool_call_id``."""
    call_id = msg.tool_call_id
    if not call_id:
        return None
    return requests_by_id.get(call_id)


def get_tool_call_name(request: dict[str, Any] | None) -> str | None:
    if not request:
        return None
    function = request.get("function") or {}
    return function.get("name")


def add_tool_result_gap(tree: TreeWrapper) -> None:
    """Ensure exactly one blank line separates the tool call args from its result.

    ``blank_line`` only inspects ``Text``/``str`` labels for a trailing newline;
    the tool call formatters often attach a ``Syntax`` renderable whose code ends
    in a newline (e.g. apply_patch). That already yields a trailing blank line, so
    adding another would double the gap. This helper checks Syntax/Text/str and
    only adds a blank line when the args do not already end on one.
    """
    if not tree.children:
        tree.add_no_markup("")
        return
    last = tree.children[-1]
    label = last.label
    if isinstance(label, Text):
        ends_newline = label.plain.endswith("\n")
    elif isinstance(label, Syntax):
        ends_newline = label.code.endswith("\n")
    else:
        ends_newline = isinstance(label, str) and label.endswith("\n")
    if not ends_newline:
        tree.add_no_markup("")


class ToolResultOutput(Padding):
    """Render the result under the call with a marker in its first indent."""

    def __init__(self, output: TreeWrapper) -> None:
        super().__init__(output, (0, 0, 0, 4))

    def __rich_console__(self, console, options):
        lines = console.render_lines(
            self.renderable,
            options.update(width=max(1, options.max_width - self.left), height=None),
            pad=options.justify is not None,
        )
        marker = "+" if options.ascii_only else "└"
        for index, line in enumerate(lines):
            yield Segment(f"  {marker} " if index == 0 else " " * self.left)
            yield from line
            yield Segment.line()


def build_tool_result_message(
    msg: TraceMessageDTO,
    color: str,
    requests_by_id: dict[str, dict[str, Any]],
) -> TreeWrapper | None:
    root = TreeWrapper.hidden_root()

    timings = parse_tool_call_timings(msg.raw)
    if args.show_all and timings:
        root.add(Align.right((f"[dim {color}]⏱️  {timings.formatted_duration}[/]")))

    # * always resolve the tool call request so formatting is driven by the
    #   request (function.name), never reverse-engineered from the result content
    request = get_tool_call_request(msg, requests_by_id)
    if request is None:
        rich.print(
            f"[red]WARNING: no tool call request found for tool result tool_call_id={msg.tool_call_id!r}",
            file=sys.stderr,
        )

    func_name = get_tool_call_name(request)
    # if a given tool should not use JSON decode then register it here:
    # PRN add more explicit registrations (i.e. run_xonsh? run_bash?)
    if func_name == "execute_in_current_xonsh":
        content = msg.content
    else:
        content = decode_if_json(msg.content or "")

    # Merge the originating tool call into this result box (post-fact review):
    # render the request name + arguments above the result so each result is
    # self-contained (matches the Clanker live display).
    content_root = root
    if request is not None and func_name:
        function = request.get("function") or {}
        arguments = function.get("arguments")
        if arguments:
            add_tool_call_request(func_name, arguments, root)
        else:
            add_tool_call_request(func_name, "{}", root)
        # The formatter appends the call node (title + args) to root.
        if root.children:
            content_root = root.children[-1]

    # Consistent single-blank-line gap between the tool call (args) and the
    # result output, regardless of which formatter rendered the call.
    add_tool_result_gap(content_root)
    output = TreeWrapper.hidden_root() if content_root is not root else root

    rendered = func_name == "semantic_grep" and build_semantic_grep_result(output, content, request)
    if not rendered and not build_mcp_tool_result(output, content):
        if func_name != "inspect_video":
            content_root.add("[yellow bold]⚠️ UNRECOGNIZED RESULT TYPE[/]")
        output.list_key_value_pairs(content)

    if output is not root and output.children:
        root.add(ToolResultOutput(output))

    return root


def build_mcp_tool_result(root: TreeWrapper, content: Any) -> bool:
    is_flattened_string = isinstance(content, str)
    if is_flattened_string:
        render_flat_string_tool_output(root, content)
        return True

    if not isinstance(content, list):
        return False

    for item in content:
        item_type = yank(item, "type")
        name = yank(item, "name")

        if item_type == "image_url":
            _add_mcp_image_item(root, item)
            continue

        if name:
            root.add(f"[white]{name}:[/]")
        elif item_type == "text":
            item_text = yank(item, "text")
            item_text = insert_newlines(item_text)
            # recognizing markup on tool output is a disaster! that output is never intended for rich printing!
            # you could add tool specific detection or output guessing for syntax highlighting but not worth it for now
            root.add_no_markup(item_text)

    return True


def render_flat_string_tool_output(root: TreeWrapper, content: Any) -> Text:
    if not isinstance(content, str):
        content = str(content)
    # Parse ANSI sequences so Rich measures visual width correctly
    rendered = Text.from_ansi(content)
    # TODO augment other detected fields
    #   TODO or consider a reverse parse of flattened representation (well tested) into a content list once again so I can have one formatter
    #   and fallback to text with no mods if it doesn't match easily... which is 100% fine for one off messages (i.e. if prompt or response has EXIT_CODE/STDOUT/STDERR etc then I cannot reasonably expect to handle that cleanly, nor should I)
    #   the flattened format is two fold: easier for agent to reason about (avoids stringifying JSON in JSON crap)
    #     also easy to display it plain text for humans... so I only need to augment it if I can cleanly identify sections that I care about calling out!
    rendered = annotate_exit_codes(rendered, content)
    root.add(rendered)


def annotate_exit_codes(rendered: Text, content: str) -> Text:
    # Use plain text for reliable offsets; rendered is already Text.from_ansi
    plain = rendered.plain
    pattern = r"(?m)^[ \t]*EXIT_CODE:[ \t]*([^\r\n]*)"
    inserts = []
    for m in re.finditer(pattern, plain):
        success = m.group(1).strip() == "0"
        indicator = Text(" " if success else " ", style="green" if success else "red")
        inserts.append((m.start(), indicator))
    # Apply from end to start to keep indices stable
    for pos, indicator in reversed(inserts):
        rendered = rendered[:pos] + indicator + rendered[pos:]
    return rendered


class RawEscape:
    """Render a raw terminal escape sequence (e.g. an iTerm2 inline image).

    Yields a ``control`` segment so rich never line-wraps/crops it (control
    segments have ``cell_length == 0``). Combined with the console's
    ``force_terminal=True`` this survives ``Console._render_buffer``'s
    control-segment filtering even when the file is not a real TTY.
    """

    def __init__(self, value: str):
        self.value = value

    def __rich_console__(self, console, options):
        yield Segment(self.value, control=True)


def _add_mcp_image_item(root: TreeWrapper, item: dict[str, Any]) -> None:
    """Render an MCP ``image`` content item inside a tool result.

    The base64 image is decoded and saved to a temp file so it can be opened
    outside the terminal, and (when running under iTerm.app) it is also
    embedded inline via the iTerm2 image protocol.
    """
    image_url = yank(item, "image_url")
    if image_url is None:
        rich.print("image_url is missing")
        return
    url = image_url["url"]

    if not url:
        root.add_with_markup("[red]missing image data[/]")
        return

    base64 = url.split(",", 1)[1] if "," in url else url

    escape_sequence = f"\x1b]1337;File=inline=1:{base64}\x07"
    root.add(RawEscape(escape_sequence))


def _add_apply_patch(arguments: str, tree: TreeWrapper):
    child = tree.add(format_call_title("apply_patch"))

    try:
        parsed = json.loads(arguments)
    except Exception as err:
        return child.add_error("Failed parsing arguments", err, arguments)

    if isinstance(parsed, dict) and "patch" in parsed:
        patch_content = str(parsed["patch"])
        # Mirror the Clanker live display (dotfiles clanker_display.tool_panel):
        # show the patch as a side-by-side diff via wes.diff, falling back to
        # plain apply-patch syntax highlighting when the renderer declines it.
        preview = render_apply_patch(patch_content, width=_apply_patch_preview_width())
        if preview is not None:
            # The renderer already wrapped every row to the budget width, so
            # keep the ANSI as-is and never let rich re-wrap or crop it.
            rendered = Text.from_ansi(preview.decode("utf-8").removesuffix("\n"), overflow="fold")
            return child.add(rendered)
        try:
            syntax = _syntax(patch_content, "apply-patch")
            return child.add(syntax)
        except Exception as err:
            return child.add_error("Failed adding patch", err, patch_content)

    if isinstance(parsed, dict):
        return child.add(json.dumps(parsed, ensure_ascii=False))

    return child.add(str(parsed))


def _apply_patch_preview_width() -> int:
    """Horizontal budget for the side-by-side apply_patch preview.

    Mirrors ``construct_message_panel`` in full-width borderless mode: the tool
    panel spans 90% of the console and adds 4 columns of padding, and the tree
    adds a 4-column guide per level (call title + preview child = 8). The 160
    column lane cap matches the Clanker live display.
    """
    lane = min(int(_console.width * 0.9), 160)
    return lane - 4 - 8


_source_highlight_session = NeovimSession()
_source_highlight_colors = None
atexit.register(_source_highlight_session.close)


def _syntax(source: str, language: str) -> Text | Syntax:
    return highlight_source(
        source, language, session=_source_highlight_session, colors=_source_highlight_colors,
        use_neovim=language != "apply-patch", refresh_cache=args.refresh_cache,
    ).rich()


def _markdown(source: str):
    # FYI markdown must use word_wrap=True (often has really long paragraphs that must wrap)
    if not args.show_all:
        # for now lets assume show_all means as-is (as much as possible), so no table padding
        source = markdown_tables.pad_tables(source)
    return _syntax(source, "markdown")


def _lua(source: str) -> Text | Syntax:
    return _syntax(source, "lua")


def _bash(source: str):
    return _syntax(source, "bash")


def _diff(source: str) -> Text | Syntax:
    return _syntax(source, "diff")


def _commandline_via_bat_high_contrast(
    content: str,
    language: str | None = None,
    *,
    theme: str = "GitHub",  # use bat
    plain: bool = True,
):
    # material overhead like 20ms per call to bat... fine for now as the thread viewer loads super fast for now
    #  ~400ms => 800ms for 90 message thread (most tool calls were run_bash)

    cmd = [
        "bat",
        "--color=always",
        f"--theme={theme}",
    ]

    if plain:
        cmd.append("--style=plain")

    if language:
        cmd.append(f"--language={language}")

    proc = subprocess.run(
        cmd,
        input=content,
        capture_output=True,
        text=True,
        check=True,
    )
    return Panel(  # panel adds border around the code, thicker which helps readability
        Text.from_ansi(proc.stdout),
        style="bold on #EAF4FF",  # High contrast light bg + bold foreground
        border_style="#C8B8A8",
    )
    # return Text.from_ansi(
    #     proc.stdout,
    #     style="bold on #EAF4FF", # High contrast light bg + bold foreground
    # )


def _json(data: dict) -> Text | Syntax:
    # PRN add _pprint_syntax?
    pretty = json.dumps(data, ensure_ascii=False, indent=2)
    return _syntax(pretty, "json")


def add_run_bash__and_legacy_shell_tools(arguments: str, call_tree: TreeWrapper):
    try:
        obj = json.loads(arguments)
        # child.add(_json(loaded)) # debugging
        mode = yank(obj, "mode")
        if mode:
            call_tree.add(Text.from_markup(f"[bold]legacy {mode=}[/]"))  # Ok to drop this too

        def get_display_command():
            # load all available values so I can look for invalid combinations
            command_line = yank(obj, "command_line", None)
            argv = yank(obj, "argv", [])
            command = yank(obj, "command", None)

            if command_line and argv:
                raise ValueError("Ambiguous run_bash - both command_line and argv are set")
            if command_line:
                return command_line
            if argv:
                return commandline_equivalent_for_argv(argv)
            if command:
                return command
            raise ValueError("No command found")

        cmds = get_display_command()

        # # TODO capture the max line length and return that somehow? so we can use it to negotitate splits?
        # # TODO lets just make assistant messages (tool calls at least) allow to span as much left to right as needed?
        # #    TODO and then do not wrap (+ warn if overflow) ... or allow wrap and indicate it? or is wrap ever an issue for understanding the commands?
        # lines = cmds.split("\n")
        # longest_line = max(len(line) for line in lines)
        # print(f'{longest_line=}')
        call_tree.add(_bash(cmds))

        # remove fields with special handling
        stdin_text = yank(obj, "stdin_text")

        # rest of fields before stdin_text (TODO or show after?)
        call_tree.list_key_value_pairs(obj)

        # stdin_text as a special nested "file" like block (don't want first line to start after label)
        if stdin_text:
            # btw test case: ~/repos/github/g0t4/datasets/ask_traces/agents/2026-06/2026-06-05_005/1780704102-trace.json
            # FYI I could inline this into the bash command text... but then I cannot differentiate if the model passed the `stdin_text` arg vs literally including the heredoc in the command_line arg
            # the difference might seem subtle but it is the same as knowing wheter the model uses `cwd: 'path/to/foo'` tool arg vs prepending `cd path/to/foo`
            stdin_text = _bash(format_heredoc_stdin(stdin_text))
            # make it look kinda like a HEREDOC but keep it isolated from the command so it is easier to discern
            call_tree.add().add(stdin_text)

    except Exception as err:
        call_tree.add_error("Failed parsing command", err, arguments)


def _add_run_in_neovim(arguments: str, tree: TreeWrapper):
    try:
        obj = json.loads(arguments)
    except Exception as err:
        return tree.add_error("Failed parsing arguments", err, arguments)

    code = obj.get("lua")
    if not isinstance(code, str):
        return tree.add_error("Missing or invalid lua argument", Exception("lua must be a string"), arguments)

    try:
        syntax = _lua(code)
        return tree.add(syntax)
    except Exception as err:
        return tree.add_error("Failed adding Lua code", err, code)


def _add_run_xonsh(arguments: str, tree: TreeWrapper):
    try:
        code, remaining_arguments = parse_run_xonsh_arguments(arguments)
        tree.add(_syntax(code, "xonsh"))
        tree.list_key_value_pairs(remaining_arguments)
    except Exception as err:
        tree.add_error("Failed parsing run_xonsh arguments", err, arguments)


def format_call_title(title):
    return f"{tool_icon(title)} [bold]{title}[/]"


def _add_generic_tool(func_name: str, args_json_str: str, tree: TreeWrapper):
    child = tree.add(format_call_title(func_name))
    child.list_json_key_value_pairs(args_json_str)


def _handle_unknown_tool(arguments: str):
    return arguments


def warn(tree: TreeWrapper, message: str):
    tree.add(message + "\n", style="dim italic")


def add_tool_call_request(func_name: str, arguments: str, tree: TreeWrapper):
    if func_name == "apply_patch":
        return _add_apply_patch(arguments, tree)

    if func_name in ("run_bash", "run_process", "run_command"):
        child = tree.add(format_call_title(func_name))
        return add_run_bash__and_legacy_shell_tools(arguments, child)

    if func_name == "execute_in_current_xonsh":
        child = tree.add(format_call_title(func_name))
        return _add_run_xonsh(arguments, child)

    if func_name == "run_xonsh":
        child = tree.add(format_call_title(func_name))
        return _add_run_xonsh(arguments, child)

    if func_name == "run_in_neovim":
        child = tree.add(format_call_title(func_name))
        return _add_run_in_neovim(arguments, child)

    if func_name != "semantic_grep":
        # FYI mark the allowed tool names like semantic_grep here so we only warn on new tools
        warn(tree, f"No formatter for `{func_name}`, using generic fallback")

    # FYI semantic_grep works good with generic right now:
    return _add_generic_tool(func_name, arguments, tree)


def build_raw_completion_message(msg: TraceMessageDTO) -> TreeWrapper | None:
    """Print raw completion message (prompt or completion) verbatim."""
    raw_content = _extract_content(msg)
    if not raw_content:
        return None

    root = TreeWrapper.hidden_root()
    root.add_no_markup(raw_content)
    return root


def _reasoning_row(text: Text) -> Table:
    row = Table.grid(padding=0, expand=True)
    row.add_column(width=4, no_wrap=True)
    row.add_column(ratio=1)
    row.add_row(Text("💭", style="dim bright_black italic"), text)
    return row


def build_assistant_message(msg: TraceMessageDTO, color: str) -> TreeWrapper:
    root = TreeWrapper.hidden_root()

    if msg.partial:
        # Incomplete Markdown and tool arguments are displayed verbatim.
        reasoning = msg.reasoning_content
        if reasoning:
            root.add(_reasoning_row(Text(reasoning, style="bright_black italic")))
            root.blank_line()
        if msg.content:
            root.add_no_markup(msg.content)
        for call in msg.tool_calls:
            function = call.get("function") or {}
            # Preserve the recognizable SSE boundary without parsing partial JSON.
            root.add_no_markup(function.get("name") or "tool call")
            root.add_no_markup(function.get("arguments") or "")
        return root

    # Show per-message timings if present
    if args.show_all or args.show_stats:
        msg_timings = msg.timings
        if msg_timings:
            # Skip the compact one-liner (format_timings_display); the verbose
            # per-second stats + draft acceptance lines below are more useful.
            stats = format_stats_line(msg_timings, f"dim {color}")
            if stats:
                # stats already contains markup, add as is
                root.add(stats)
            root.blank_line()

    reasoning = msg.reasoning_content
    if reasoning:
        # Subtle markdown emphasis: inline code + bold pop, while backticks,
        # fence markers and list markers are dimmed so they recede. The rest
        # is shown verbatim (no rich markup interpretation).
        reasoning_text = style_markdown_text(
            insert_newlines(reasoning),
            base_style="bright_black italic",
            code_style="bold bright_black italic",
            backtick_style="dim bright_black italic",
            bold_style="bold bright_black italic",
        )
        root.add(_reasoning_row(reasoning_text))
        root.blank_line()

    content = msg.content or ""
    if content:
        # FYI if markdown causes issues, get rid of it here...
        #   perhaps look for ## or ``` before applying markdown? and even then if it confuses me to review what was generated then go back to no markdown in content
        #   mostly I am worried about FIM/Rewrites, when this might obscure the changes the agent applied... but lets wait to see that before we worry about it...
        root.add(_markdown(insert_newlines(content)))
        root.blank_line()

    # Tool calls are rendered inside their merged result box (post-fact review),
    # not here. So an assistant message that only made tool calls (no reasoning
    # or content) collapses to nothing and the bubble is skipped.
    has_content = bool(reasoning or content)
    if not has_content:
        return None

    return root


def get_message_title(msg: TraceMessageDTO, idx: int) -> str:
    """Build the full header title for the message."""
    if msg.role == "tool":
        # Merged call+result box: no header/number — the call name + args are
        # shown inline and the result indents beneath them, Clanker style.
        title = ""
    else:
        icon = role_icon(msg.role)
        if msg.role == "user_raw":
            label = "PROMPT"
        elif msg.role == "assistant_raw":
            label = "COMPLETION"
        elif msg.role == "assistant":
            label = msg.raw.get("model") or "ASSISTANT"
        else:
            label = msg.role.upper()
        title = f"{idx}: {icon} {label}"
    if msg.output_json:
        title = f"{title} (output.json)"
    return title


def print_section_header(title, color, font_color=None):
    _console.print(header_bar(title, color, _console.width, font_color=font_color))


def is_model_input(role: str) -> bool:
    """Return True for messages that flow *into* the model (right-aligned).

    User, tool results, system and developer directives all come from the user
    side, so they hug the right edge like a chat app. Assistant output (and raw
    completions) are the model speaking, so they stay on the left.
    """
    return role in ("user", "user_raw", "tool", "system", "developer")


def print_message(msg: TraceMessageDTO, idx: int, requests_by_id: dict[str, dict[str, Any]], *, full_width: bool = False):
    msg = deepcopy(msg)  # some builders progressively strip key/value pairs off msg.raw and then use a final generic dump for the rest, so clone first so we don't wipe out the message that we might need to use elsewhere
    # TBH I'd prefer each builder handle its own title so we don't need the hack for empty titles on tool result messages
    title = get_message_title(msg, idx)
    color = role_color(msg.role)

    match msg.role:
        case "tool":
            root = build_tool_result_message(msg, color, requests_by_id)
        case "assistant_raw" | "user_raw":
            root = build_raw_completion_message(msg)
        case "assistant":
            root = build_assistant_message(msg, color)
        case "system" | "developer" | "user" | _:
            root = build_user_message(msg)

    if root is None:
        return

    is_tool = msg.role == "tool"
    # Tool results are merged call+result boxes rendered borderless, left-aligned
    # and indented a little to nest under the assistant bubble (Clanker style).
    align = "right" if (is_model_input(msg.role) and not is_tool) else "left"
    panel = construct_message_panel(
        title, color, root, align, _console=_console,
        full_width=full_width, borderless=is_tool,
    )
    if is_tool:
        panel = Padding(panel, (0, 0, 0, 4), expand=False)
    _console.print(panel)
    _console.print()  # blank line between messages


def render_messages_to_console(console, messages, *, start_index=1, context_messages=None, full_width=False) -> None:
    """Render one or more messages using the same formatting as a full trace.

    Messages may be raw message dicts or ``TraceMessageDTO`` projections; raw
    dicts are mapped onto the standardized contract at this boundary so every
    consumer below it sees the same dottable shape.

    Pass the full history as context_messages when rendering a changed suffix,
    so tool results still resolve their originating request.
    """
    global _console
    previous_console = _console
    _console = console
    try:
        messages = [as_trace_message(message) for message in messages]
        context = [as_trace_message(message) for message in context_messages] if context_messages is not None else None
        requests_by_id = build_tool_call_requests_by_id( \
            messages if context is None else context
        )
        for index, message in enumerate(messages, start=start_index):
            print_message(message, index, requests_by_id, full_width=full_width)
    finally:
        _console = previous_console


def as_trace_message(message: TraceMessageDTO | dict[str, Any]) -> TraceMessageDTO:
    """Map a raw message dict onto the standardized contract (pass DTOs through)."""
    if isinstance(message, TraceMessageDTO):
        return message
    return TraceMessageDTO.from_dict(message)


def show_model_info(model_name):
    if model_name:
        _console.print(f"[dim]Model:[/] [bold]{model_name}[/]")
        _console.print()


def render_trace_to_console(console, trace: TraceDTO, *, full_width=False) -> None:
    """Render a full trace to the given rich Console.

    Shared by the CLI entrypoint (``main``) and the Textual viewer
    (``textual_viewer``). Everything that renders a trace goes through here so
    the interactive viewer shows exactly the same content as the CLI dump.
    """
    global _console
    _console = console

    messages = trace.messages
    show_model_info(trace.model_name)

    render_messages_to_console(console, messages, full_width=full_width)

    from tools.chat_viewer.timings_summary import TimingEntry, build_timings_summary
    summaries = {}
    for message_number, message in enumerate(messages, start=1):
        if message.role != "assistant":
            continue
        stats = message.timings
        if stats is not None:
            summaries.setdefault(stats.backend, []).append(
                TimingEntry(message_number=message_number, timings=stats, message=message))
    names = {"llama-server": "llama-server", "vllm": "vLLM", "sglang": "SGLang"}
    for backend, entries in summaries.items():
        model_name = trace.model_name
        if model_name is None or model_name.strip() == "":
            model_name = "(unnamed model)"
        title = f"{names.get(backend, backend)} + {model_name} timings"

        color = "#77c676"
        # color = "#7677c6"
        # color = "#b576c6"
        # color = "#bbbbe3"
        # color = "#76bfc6"
        # color = "#769fc6"
        color = "#c6c576"
        # color = "#c69676" # orange (got by dragging hue while holding S/L constant with purple above
        #
        # color = "#d91c7b"
        # color = "#e14995" # * fav but its too bold, not enough space for contrasting color so I can't use it (plus my overall theme is pastel/desaturated so this isn't a fit in that regard either)
        # color = "#ea80b5"
        # color = "#ed92bf"
        # color = "#f0a4ca"
        # font_color = "#371224"
        font_color = "#000000"
        #
        _console.print()
        print_section_header(title, color, font_color=font_color)
        _console.print(build_timings_summary(entries, backend, expanded=args.show_all))
        from tools.chat_viewer.timings_summary import build_token_flow_lines, collect_token_flow_stats
        for line in build_token_flow_lines(collect_token_flow_stats(entries)):
            # highlight=False: the lines carry explicit colors, and rich's default
            # highlighter otherwise styles "/compact" as a file path (magenta)
            _console.print(line, highlight=False)
        _console.print()
    # Consider optional TTFT, queue time, and mean ITL columns in a future view.
    # vLLM's overall output rate includes prefill and is intentionally omitted.

    # show summaries at end since command line the last part shows first (unlike web viewer where summary is best at top)
    fim_diff = find_fim_diff(messages)
    if fim_diff:
        prompt, completion = fim_diff
        print_fim_diff(prompt, completion)

    rewrite_diff = find_rewrite_diff(messages)
    if rewrite_diff:
        old_text, new_text = rewrite_diff
        print_rewrite_diff(old_text, new_text)


class CenteredOutput:
    """Indent streamed ANSI output without decoding image or color escapes."""

    def __init__(self, stream, margin: int):
        self.stream = stream
        self.margin = margin
        self.line_start = True

    def write(self, text: str) -> int:
        for part in text.splitlines(keepends=True):
            if self.line_start:
                self.stream.write(" " * self.margin)
            self.stream.write(part)
            self.line_start = part.endswith("\n")
        return len(text)

    def flush(self):
        self.stream.flush()


args = ChatViewerArgs()
SHOW_ALL = False


def main() -> None:
    global _console, _source_highlight_colors, _source_highlight_session, args

    parser = build_parser()
    enable_argcomplete(parser)
    args = parser.parse_args(namespace=ChatViewerArgs())

    load_preapproved_files()

    if args.watch is not None or (not args.trace_file and sys.stdin.isatty()):
        if args.trace_file:
            parser.error("--watch cannot be combined with a trace file ")
        from tools.chat_viewer.live_viewer import run_live, default_trace_directory
        directory = Path(args.watch).expanduser() if args.watch else default_trace_directory()
        run_live(directory)
        return

    trace_file_path = Path(args.trace_file) if args.trace_file else None

    if trace_file_path is None and not sys.stdin.isatty():
        # No file arg and stdin has data (piped)
        trace = load_trace_messages_from_stream(sys.stdin)
    elif trace_file_path is not None:
        trace = load_trace_messages_from_path(trace_file_path)
    else:
        parser.print_help()
        return

    terminal_width = _console.width
    width = min(terminal_width, args.max_width) if args.max_width else terminal_width
    margin = max(0, (terminal_width - width) // 2)
    _console = Console(file=CenteredOutput(_console.file, margin), width=width, color_system="truecolor", force_terminal=True)
    previous_session = _source_highlight_session
    previous_colors = _source_highlight_colors
    with NeovimSession(cache_spans=True) as session:
        try:
            _source_highlight_session = session
            _source_highlight_colors = load_palette()
            render_trace_to_console(_console, trace, full_width=True)
        finally:
            _source_highlight_session = previous_session
            _source_highlight_colors = previous_colors


if __name__ == "__main__":
    main()
