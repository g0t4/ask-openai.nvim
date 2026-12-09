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
    """Where the edit begins (mid-line when the anchor is the cursor line)."""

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
        if line == "":
            continue
        buffer_line = find_line_in_buffer(line, buffer_lines, cursor_line)
        if buffer_line is not None:
            return buffer_line, index
    return None, None


def _find_trailing_echoes(delta: list[str], buffer_context: list[str], leading_echoes: int) -> tuple[int, int | None]:
    """Longest suffix of the delta that repeats a run of buffer lines.

    Returns the number of echoed lines and where that run starts in
    ``buffer_context`` (0-based, or ``None`` when nothing echoed).
    """
    delta_len = len(delta) - leading_echoes
    # A trailing newline in the completion is noise, not an echo
    while delta_len > 0 and delta[leading_echoes + delta_len - 1] == "":
        delta_len -= 1
    if delta_len <= 0:
        return 0, None

    for echo_len in range(delta_len, 0, -1):
        delta_start = leading_echoes + delta_len - echo_len
        for context_start in range(len(buffer_context) - echo_len + 1):
            run = buffer_context[context_start : context_start + echo_len]
            if delta[delta_start : delta_start + echo_len] == run:
                return echo_len, context_start
    return 0, None


def trim_repeated_context(delta: list[str], buffer_lines: list[str], anchor_line: int) -> tuple[list[str], int]:
    """Drop the unchanged lines the model echoed around its edit.

    Returns the trimmed delta and how many leading lines were echoes.
    """
    buffer_context = buffer_lines[anchor_line + 1 :]
    trailing_context = buffer_lines[anchor_line:]

    leading_echoes = 0
    while (
        leading_echoes < len(delta)
        and leading_echoes < len(buffer_context)
        and delta[leading_echoes] == buffer_context[leading_echoes]
    ):
        leading_echoes += 1

    trailing_echoes, echo_start = _find_trailing_echoes(delta, trailing_context, leading_echoes)

    trimmed_end = len(delta)
    while trimmed_end > leading_echoes and delta[trimmed_end - 1] == "":
        trimmed_end -= 1

    trimmed = delta[leading_echoes : max(trimmed_end - trailing_echoes, leading_echoes)]
    return trimmed, echo_start if trailing_echoes else None


def align(completion_text: str, buffer_lines: list[str], cursor_line: int, cursor_col: int) -> EditAlignment | None:
    """Align a completion against the buffer, or ``None`` when no anchor matched."""
    completion_lines = strip_fences(split_lines(completion_text))
    anchor_line, anchor_index = find_anchor(completion_lines, buffer_lines, cursor_line)
    if anchor_line is None or anchor_index is None:
        return None

    delta = completion_lines[anchor_index + 1 :]
    insertion_lines, echo_start = trim_repeated_context(delta, buffer_lines, anchor_line)

    if anchor_line == cursor_line:
        # The model anchored on the cursor line, so the edit is mid-line there
        edit_line, edit_col = anchor_line, cursor_col
    else:
        edit_line = anchor_line + 1
        edit_col = cursor_col if anchor_line + 1 == cursor_line else 0

    alignment = EditAlignment(
        anchor_line=anchor_line,
        insertion_lines=insertion_lines,
        insert_line=edit_line,
        insert_col=edit_col,
        completion_after_anchor=completion_lines[anchor_index:],
    )

    # The trailing echo tells us where the edit ends in the buffer; an echo that
    # starts on the anchor itself means nothing was replaced (pure insertion).
    if echo_start is not None and echo_start > 0:
        alignment.replace_end_line = anchor_line + echo_start
    return alignment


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
    # An echo right after the anchor leaves an empty replaced span: pure insertion
    replaces_span = alignment.replaces_lines and alignment.replace_end_line > edit_start
    if replaces_span:
        # A replacement swaps the span for the suggested lines
        edit_end = alignment.replace_end_line
        edited_lines = buffer_lines[:edit_start] + alignment.insertion_lines + buffer_lines[edit_end:]
    elif alignment.anchor_line == edit_start:
        # A pure insertion anchored on the cursor line lands after that line
        # (the mid-line column is an editor detail a line diff cannot show)
        edited_lines = buffer_lines[: edit_start + 1] + alignment.insertion_lines + buffer_lines[edit_start + 1 :]
    else:
        edited_lines = buffer_lines[:edit_start] + alignment.insertion_lines + buffer_lines[edit_start:]

    patch_rows = difflib.unified_diff(
        buffer_lines,
        edited_lines,
        fromfile="code shown",
        tofile="with suggestion",
        n=context_lines,
        lineterm="",
    )
    return "\n".join(patch_rows).encode("utf-8")
