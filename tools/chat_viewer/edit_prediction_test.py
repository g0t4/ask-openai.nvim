from tools.chat_viewer.edit_prediction import (
    CURSOR_IS_HERE,
    EditAlignment,
    align,
    extract_cursor_code_block,
    find_edit_prediction,
    is_edit_prediction_prompt,
    strip_fences,
    word_diff_sides,
    word_diff_spans,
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


def test_anchor_on_the_cursor_line_edits_mid_line():
    alignment = align("    x = 1\n    y = 2\ndef after():", ["    x = 1", "def after():"], 0, 4)
    assert alignment is not None
    assert alignment.anchor_line == 0
    assert (alignment.insert_line, alignment.insert_col) == (0, 4)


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


def test_word_diff_reconstructs_both_sides():
    old = "    if content is table then"
    new = "        for _, part in ipairs(content) do"
    spans = word_diff_spans(old, new)
    assert "".join(text for kind, text in spans if kind != "added") == old
    assert "".join(text for kind, text in spans if kind != "removed") == new
    assert {kind for kind, _ in spans} == {"same", "removed", "added"}


def test_word_diff_reads_a_reindent_as_a_small_change():
    spans = word_diff_spans("    return 1", "        return 1")
    # the words stay put; only the indentation is added
    assert "return 1" in "".join(text for kind, text in spans if kind == "same")
    assert "".join(text for kind, text in spans if kind == "removed") == "    "
    assert "".join(text for kind, text in spans if kind == "added") == "        "


def test_word_diff_sides_only_stand_out_their_own_words():
    was, now = word_diff_sides("a = 1", "a = 2")
    assert [kind for kind, _ in was] == ["same", "removed"]
    assert [kind for kind, _ in now] == ["same", "added"]
    # each side keeps the words it shares with the other
    assert "".join(text for kind, text in was if kind == "same") == "a = "
    assert "".join(text for kind, text in now if kind == "same") == "a = "
