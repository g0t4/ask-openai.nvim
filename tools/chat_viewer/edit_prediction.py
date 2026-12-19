"""Align an Edit Predictions completion against the code it was shown.

Port of ``lua/ask-openai/predictions/edit_alignment.lua`` so the trace viewers
show the same edit the plugin would apply.

The Edit Predictions contract asks the model to lead with a verbatim context
line (an "anchor") immediately before the lines it wants to change, then give
the new code, then optionally repeat the following line as a trailing anchor.
That differs from the old FIM contract, where the completion was simply the
text missing at the cursor: here the completion *replaces* a span of the buffer
instead of being inserted into a hole.
"""

from __future__ import annotations

import difflib
import re
from dataclasses import dataclass

CURSOR_IS_HERE = "<|CURSOR_IS_HERE|>"
# The prompt the Edit Predictions frontend sends (as opposed to the old FIM prompts)
EDIT_PREDICTION_INSTRUCTION = "Please suggest an edit to the following code."
# Lines either side of the cursor the anchor search is willing to consider
SEARCH_RADIUS_LINES = 30
# Lines of unchanged code shown around the edit in the TLDR
CONTEXT_LINES = 10

_FENCE_LINE = re.compile(r"^```\S*$")


@dataclass
class EditAlignment:
    """Where a completion's edit lands in the buffer it was shown against.

    Line/column indices are 0-based, matching the Lua aligner.
    """

    anchor_line: int
    """Buffer line the model repeated verbatim to position the edit."""

    insertion_lines: list[str]
    """The genuinely new lines (echoes of unchanged context removed)."""

    insert_line: int
    insert_col: int
    """First editable row, after the unchanged anchor and leading context."""

    replace_end_line: int | None = None
    """Exclusive end of the replaced span; ``None`` means a pure insertion."""

    completion_after_anchor: list[str] | None = None
    """Everything the model returned from the anchor onwards."""

    @property
    def replaces_lines(self) -> bool:
        return self.replace_end_line is not None


def split_lines(text: str) -> list[str]:
    return text.split("\n")


def strip_fences(lines: list[str]) -> list[str]:
    """Drop a leading and a trailing code fence (models wrap edits anyway)."""
    stripped = list(lines)
    if len(stripped) > 1 and _FENCE_LINE.match(stripped[0]):
        stripped.pop(0)

    trailing_blanks = 0
    while stripped and stripped[-1] == "":
        trailing_blanks += 1
        stripped.pop()
    if stripped and stripped[-1] == "```":
        stripped.pop()
    else:
        # No trailing fence, so those blanks may be real content
        stripped.extend([""] * trailing_blanks)
    return stripped


def find_line_in_buffer(line: str, buffer_lines: list[str], cursor_line: int, search_radius: int = SEARCH_RADIUS_LINES) -> int | None:
    """Find ``line`` in the buffer near the cursor, alternating before/after."""
    low = max(0, cursor_line - search_radius)
    high = min(len(buffer_lines) - 1, cursor_line + search_radius)
    for offset in range(search_radius + 1):
        for candidate in (cursor_line - offset, cursor_line + offset):
            if low <= candidate <= high and buffer_lines[candidate] == line:
                return candidate
    return None


def find_anchor(completion_lines: list[str], buffer_lines: list[str], cursor_line: int) -> tuple[int | None, int | None]:
    """First non-empty completion line that matches a buffer line near the cursor.

    Returns the anchor's buffer line and its (0-based) index in the completion.
    """
    for index, line in enumerate(completion_lines):
        # Blank lines match everywhere, so they are never useful anchors
        if not line or line.isspace():
            continue
        buffer_line = find_line_in_buffer(line, buffer_lines, cursor_line)
        if buffer_line is not None:
            return buffer_line, index
    return None, None


def trim_repeated_context(delta: list[str], buffer_lines: list[str], anchor_line: int) -> tuple[list[str], int, int | None]:
    """Return changed lines and absolute start and end rows, matching edit_alignment.lua."""
    first = anchor_line + 1
    leading = 0
    while leading < len(delta) and first < len(buffer_lines) and delta[leading] == buffer_lines[first]:
        leading += 1
        first += 1

    last = len(delta)
    while last > leading and delta[last - 1] == "":
        last -= 1
    count, stop = 0, None
    if last > leading and not delta[last - 1].isspace():
        for row in range(first, min(first + SEARCH_RADIUS_LINES + 1, len(buffer_lines))):
            for n in range(min(last - leading, len(buffer_lines) - row), count, -1):
                if delta[last - n:last] == buffer_lines[row:row + n]:
                    count, stop = n, row
                    break
        if not count and delta[last - 1] == buffer_lines[anchor_line]:
            count = 1
    finish = last - count if count or last == leading else len(delta)
    return delta[leading:finish], first, stop


def align(completion_text: str, buffer_lines: list[str], cursor_line: int, cursor_col: int) -> EditAlignment | None:
    """The cursor locates the anchor. The edit itself covers whole lines."""
    completion_lines = strip_fences(split_lines(completion_text))
    anchor_line, anchor_index = find_anchor(completion_lines, buffer_lines, cursor_line)
    if anchor_line is None or anchor_index is None:
        return None

    lines, first, stop = trim_repeated_context(completion_lines[anchor_index + 1:], buffer_lines, anchor_line)
    if stop is None and lines and first == cursor_line and first < len(buffer_lines):
        if not buffer_lines[first] or buffer_lines[first].isspace():
            stop = first + 1
    return EditAlignment(
        anchor_line=anchor_line,
        insertion_lines=lines,
        insert_line=first,
        insert_col=0,
        replace_end_line=stop if stop is not None and stop > first else None,
        completion_after_anchor=completion_lines[anchor_index:],
    )


def extract_cursor_code_block(prompt: str) -> tuple[list[str], int, int] | None:
    """Pull the code block holding the cursor marker out of an Edit Predictions prompt.

    The marker is stripped so the lines match the buffer the plugin would align
    against (the marker is an editor artifact, not code).

    Returns the buffer lines plus the cursor's line/column within that block.
    """
    marker_index = prompt.rfind(CURSOR_IS_HERE)
    if marker_index < 0:
        return None

    block_start = prompt.rfind("```", 0, marker_index)
    if block_start < 0:
        return None
    newline_index = prompt.find("\n", block_start)
    if newline_index < 0:
        return None
    code_start = newline_index + 1

    fence_after = prompt.find("\n```", marker_index)
    code_end = len(prompt) if fence_after < 0 else fence_after

    before_cursor = prompt[code_start:marker_index]
    code = before_cursor + prompt[marker_index + len(CURSOR_IS_HERE) : code_end]
    line_start = before_cursor.rfind("\n") + 1
    return split_lines(code), before_cursor.count("\n"), len(before_cursor) - line_start


def is_edit_prediction_prompt(prompt: str) -> bool:
    """True for the Edit Predictions prompt (as opposed to the older FIM prompts)."""
    return EDIT_PREDICTION_INSTRUCTION in prompt and CURSOR_IS_HERE in prompt


def find_edit_prediction(prompt: str, completion: str) -> EditAlignment | None:
    """Align an Edit Predictions completion against the code shown in its prompt."""
    if not is_edit_prediction_prompt(prompt):
        return None
    extracted = extract_cursor_code_block(prompt)
    if extracted is None:
        return None
    buffer_lines, cursor_line, cursor_col = extracted
    return align(completion, buffer_lines, cursor_line, cursor_col)


def build_edit_patch(prompt: str, completion: str, *, context_lines: int = CONTEXT_LINES) -> bytes | None:
    """A unified diff of the code shown before → after applying the suggested edit.

    The patch is shaped like what ``wes-diff`` consumes (``--- ``/``+++ `` headers
    plus hunks) so viewers can render it through ``wes.diff`` — e.g.
    ``wes-diff -y`` for a side-by-side view. ``None`` means the completion had no
    anchor, so no edit could be aligned; ``b""`` means the edit changes nothing.
    """
    alignment = find_edit_prediction(prompt, completion)
    extracted = extract_cursor_code_block(prompt)
    if alignment is None or extracted is None:
        return None

    buffer_lines, _cursor_line, _cursor_col = extracted
    edit_start = alignment.insert_line
    edit_end = alignment.replace_end_line if alignment.replace_end_line is not None else edit_start
    edited_lines = buffer_lines[:edit_start] + alignment.insertion_lines + buffer_lines[edit_end:]

    patch_rows = difflib.unified_diff(
        buffer_lines,
        edited_lines,
        fromfile="code shown",
        tofile="with suggestion",
        n=context_lines,
        lineterm="",
    )
    return "\n".join(patch_rows).encode("utf-8")
