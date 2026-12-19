from tools.chat_viewer.edit_prediction import (
    CURSOR_IS_HERE,
    EditAlignment,
    align,
    build_edit_patch,
    extract_cursor_code_block,
    find_edit_prediction,
    is_edit_prediction_prompt,
    strip_fences,
)

BUFFER = ["def helper():", "    return 1", "    x = 1", "def after():", "    return 2"]


def prompt_with(cursor_line: str) -> str:
    """An Edit Predictions prompt whose code block holds the cursor marker."""
    lines = list(BUFFER)
    lines[2] = cursor_line
    buffer = "\n".join(lines)
    return f"Please suggest an edit to the following code.\n\n```py\n{buffer}\n```\n"


def test_strip_fences_drops_wrapper_noise_but_keeps_real_blanks():
    assert strip_fences(["```py", "a", "b", "```"]) == ["a", "b"]
    # no closing fence: those trailing blanks may be real content
    assert strip_fences(["a", "", ""]) == ["a", "", ""]
    assert strip_fences(["```py", "a", ""]) == ["a", ""]


def test_is_edit_prediction_prompt_distinguishes_it_from_fim():
    assert is_edit_prediction_prompt(prompt_with(f"    x = 1{CURSOR_IS_HERE}"))
    assert not is_edit_prediction_prompt("fill in the middle <|fim_middle|> here")


def test_extract_cursor_code_block_reports_cursor_position():
    cursor_line = f"    x = 1{CURSOR_IS_HERE}"  # marker at end of the line
    extracted = extract_cursor_code_block(prompt_with(cursor_line))
    assert extracted is not None
    buffer_lines, cursor_line_index, cursor_col = extracted
    assert buffer_lines == BUFFER
    # the marker is stripped from the code, so the cursor sits at the line's end
    assert buffer_lines == BUFFER
    assert (cursor_line_index, cursor_col) == (2, len("    x = 1"))


def test_completion_replacing_a_line_reports_the_replaced_span():
    # anchor on the line above, replace the cursor line, echo the line after
    completion = "    return 1\n    x = 42\n    y = 7\ndef after():"
    alignment = align(completion, BUFFER, 2, len(f"    x = {CURSOR_IS_HERE}"))
    assert alignment is not None
    assert alignment.anchor_line == 1
    assert alignment.insertion_lines == ["    x = 42", "    y = 7"]
    assert alignment.replaces_lines
    assert (alignment.insert_line, alignment.replace_end_line) == (2, 3)


def test_unchanged_completion_replaces_nothing():
    # the model echoed the code around the cursor verbatim: no edit at all
    completion = "    return 1\n    x = 1\ndef after():"
    alignment = align(completion, BUFFER, 2, 0)
    assert alignment is not None
    assert alignment.insertion_lines == []
    assert not alignment.replaces_lines


def test_cursor_anchor_stays_outside_the_edit():
    alignment = align("    x = 1\n    y = 2\ndef after():", ["    x = 1", "def after():"], 0, 4)
    assert alignment is not None
    assert alignment.anchor_line == 0
    assert (alignment.insert_line, alignment.insert_col) == (1, 0)
    assert not alignment.replaces_lines


def test_unaligned_completion_returns_none():
    assert align("totally different code\nthat matches nothing", BUFFER, 2, 0) is None


def test_fenced_completion_is_aligned_the_same_way():
    fenced = "```\n    return 1\n    x = 42\ndef after():\n```"
    unfenced = "    return 1\n    x = 42\ndef after():"
    assert align(fenced, BUFFER, 2, 0) == align(unfenced, BUFFER, 2, 0)


def test_find_edit_prediction_needs_an_edit_prediction_prompt():
    assert find_edit_prediction("not a prompt", "whatever") is None
    alignment = find_edit_prediction(
        prompt_with(f"    x = 1{CURSOR_IS_HERE}"),
        "    return 1\n    x = 42\ndef after():",
    )
    assert isinstance(alignment, EditAlignment)


def test_build_edit_patch_describes_the_replaced_span():
    completion = "    return 1\n    x = 42\n    y = 7\ndef after():"
    patch = build_edit_patch(prompt_with(f"    x = 1{CURSOR_IS_HERE}"), completion)
    assert patch is not None
    text = patch.decode()
    # shaped like a unified patch so wes.diff can render it (wes-diff -y)
    assert text.startswith("--- code shown\n+++ with suggestion\n")
    assert "-    x = 1" in text
    assert "+    x = 42" in text
    assert "+    y = 7" in text


def test_build_edit_patch_inserts_after_the_anchor_line():
    # the echoed line right after the anchor means nothing is replaced:
    # the edit is a pure insertion between the anchor and that echo
    completion = "    return 1\n    y = 7\n    x = 1\ndef after():"
    patch = build_edit_patch(prompt_with(f"    x = 1{CURSOR_IS_HERE}"), completion)
    assert patch is not None
    text = patch.decode()
    assert "+    y = 7" in text
    # a pure insertion removes nothing (the "---" header and "@@ -1,5 @@" aside)
    assert not [row for row in text.split("\n") if row.startswith("-") and not row.startswith("---")]


def test_build_edit_patch_is_empty_when_the_suggestion_changes_nothing():
    completion = "    return 1\n    x = 1\ndef after():"
    assert build_edit_patch(prompt_with(f"    x = 1{CURSOR_IS_HERE}"), completion) == b""


def test_build_edit_patch_is_none_without_an_anchor():
    assert build_edit_patch("not a prompt", "whatever") is None


def test_leading_echoes_and_trailing_context_stay_outside_the_patch():
    prompt = prompt_with(f"    x = 1{CURSOR_IS_HERE}")
    patch = build_edit_patch(prompt, "def helper():\n    return 1\n    new  \ndef after():\n")
    assert patch is not None
    assert [line for line in patch.decode().splitlines()[3:] if line.startswith(("-", "+"))] == ["-    x = 1", "+    new  "]


def test_adjacent_anchors_insert_and_separated_anchors_delete():
    lines = ["a", "old", "end"]
    added = align("a\nnew\nold\nend", lines, 0, 1)
    removed = align("a\nend", lines, 1, 0)
    assert added and (added.insert_line, added.replace_end_line, added.insertion_lines) == (1, None, ["new"])
    assert removed and (removed.insert_line, removed.replace_end_line, removed.insertion_lines) == (1, 2, [])
