from io import StringIO
import re
from rich.console import Console
from tools.chat_viewer.timings import parse_timings_from_message, detect_cache_misses
from tools.chat_viewer.timings_summary import (TimingEntry, build_token_flow_lines, build_timings_summary,
    collect_token_flow_stats, _token_rate)


def strip_markup(text):
    """Remove rich markup tags so cells can be compared as plain text."""
    return re.sub(r'\[/?[^\]]*\]', '', text)


def test_vllm_summary_uses_new_input_and_reasoning_split_and_sums_durations():
    first = parse_timings_from_message({'role':'assistant','backend':'vllm','usage': {'prompt_tokens':1000, 'completion_tokens':100,
        'prompt_tokens_details':{'cached_tokens':800}, 'completion_tokens_details':{'reasoning_tokens':60}},
        'metrics':{'time_to_first_token_ms':200, 'generation_time_ms':990,
                   'speculative_decoding':{'num_draft_tokens':120,'num_accepted_draft_tokens':60,'mean_acceptance_length':3}}})
    second = parse_timings_from_message({'role':'assistant','backend':'vllm','usage': {'prompt_tokens':1300, 'completion_tokens':200,
        'prompt_tokens_details':{'cached_tokens':1100}, 'completion_tokens_details':{'reasoning_tokens':40}},
        'metrics':{'time_to_first_token_ms':100, 'generation_time_ms':1990}})
    table = build_timings_summary([TimingEntry(1, first), TimingEntry(3, second)], 'vllm', expanded=True)
    assert [c.header.replace('\n', ' ') for c in table.columns] == ['cached','','in','','','out',
        'reasoning','final','draft','','accept len','in','out','','total']
    cells = [list(column._cells) for column in table.columns]
    assert [strip_markup(x) for x in cells[1]] == ['200 @', '200 @', '400 @']   # in count
    assert [strip_markup(x) for x in cells[2]] == ['≈1,000 tok/s', '≈2,000 tok/s', '≈1,333 tok/s']  # in rate
    assert [strip_markup(x) for x in cells[4]] == ['100 @', '200 @', '300 @']   # out count
    assert [strip_markup(x) for x in cells[5]] == ['≈100 tok/s', '≈100 tok/s', '≈100 tok/s']  # out rate
    assert strip_markup(cells[6][-1]) == '100 33%'  # reasoning
    assert strip_markup(cells[7][-1]) == '200'        # final
    assert strip_markup(cells[8][0]) == '60/120'       # draft count
    assert strip_markup(cells[9][0]) == '50%'          # draft acceptance rate
    assert strip_markup(cells[10][0]) == '3.00'        # accept len
    assert strip_markup(cells[10][-1]) == '≈3.00'      # overall accept len (estimated; only entry 1 has data)
    assert strip_markup(cells[11][-1]) == '0.30s'      # in duration
    assert strip_markup(cells[12][-1]) == '2.98s'      # out duration
    assert [strip_markup(x) for x in cells[-2]] == ['#1', '#3', '']
    assert strip_markup(cells[0][-1]) == '1,900'      # cached totals
    for width in [100, 180]:
        output = StringIO()
        Console(file=output, width=width).print(table)
        assert 'overall' not in output.getvalue()
        assert 'TTFT' not in output.getvalue()
        assert all(len(line) <= width for line in output.getvalue().splitlines())


def test_llama_and_vllm_cache_continuity_use_the_same_total_input_math():
    llama = [parse_timings_from_message({'role':'assistant','timings':{'cache_n':80,'prompt_n':20,'predicted_n':10}}),
             parse_timings_from_message({'role':'assistant','timings':{'cache_n':100,'prompt_n':20,'predicted_n':5}})]
    vllm = [parse_timings_from_message({'role':'assistant','backend':'vllm','usage':{'prompt_tokens':100,'completion_tokens':10,'prompt_tokens_details':{'cached_tokens':80}}}),
            parse_timings_from_message({'role':'assistant','backend':'vllm','usage':{'prompt_tokens':120,'completion_tokens':5,'prompt_tokens_details':{'cached_tokens':100}}})]
    assert detect_cache_misses(llama)[1] == detect_cache_misses(vllm)[1]
    assert detect_cache_misses(vllm)[1].missing_tokens == -10
    assert detect_cache_misses([llama[0], vllm[1]]) == [None, None]
    table = build_timings_summary([TimingEntry(1, llama[0])], 'llama-server')
    assert 'reasoning' not in [c.header.replace('\n', ' ') for c in table.columns]


def test_unknown_cache_or_reasoning_does_not_fabricate_new_or_final_counts():
    stats = parse_timings_from_message({'role':'assistant','backend':'vllm','usage':{'prompt_tokens':100,'completion_tokens':20}})
    table = build_timings_summary([TimingEntry(1, stats)], 'vllm', expanded=True)
    cells = [list(c._cells) for c in table.columns]
    assert [strip_markup(x) for x in cells[1]] == ['—']   # no new-input count
    assert strip_markup(cells[6][-1]) == ''               # no fabricated reasoning
    assert strip_markup(cells[7][-1]) == ''               # no fabricated final

def test_zero_reasoning_leaves_reasoning_column_blank():
    stats = parse_timings_from_message({'role':'assistant','backend':'vllm','usage':{'prompt_tokens':100,'completion_tokens':50,
        'completion_tokens_details':{'reasoning_tokens':0}}})
    table = build_timings_summary([TimingEntry(1, stats)], 'vllm', expanded=True)
    cells = [list(c._cells) for c in table.columns]
    assert strip_markup(cells[6][0]) == ''                # reasoning column blank
    assert strip_markup(cells[7][0]) == '50'              # all output is final

def test_expanded_only_columns_hidden_by_default():
    stats = parse_timings_from_message({'role':'assistant','backend':'vllm','usage':{'prompt_tokens':100,'completion_tokens':50,
        'completion_tokens_details':{'reasoning_tokens':20}},
        'metrics':{'speculative_decoding':{'num_draft_tokens':120,'num_accepted_draft_tokens':60,'mean_acceptance_length':3}}})
    # without --all the expanded columns are omitted
    table = build_timings_summary([TimingEntry(1, stats)], 'vllm')
    headers = [c.header.replace('\n', ' ') for c in table.columns]
    assert headers == ['cached','','in','','','out','in','out','']
    # with --all they appear
    expanded = build_timings_summary([TimingEntry(1, stats)], 'vllm', expanded=True)
    headers_expanded = [c.header.replace('\n', ' ') for c in expanded.columns]
    assert headers_expanded == ['cached','','in','','','out','reasoning','final',
        'draft','','accept len','in','out','','total']

def test_overall_mean_accept_len_is_weighted_by_draft_tokens():
    first = parse_timings_from_message({'role':'assistant','backend':'vllm','usage':{'prompt_tokens':100,'completion_tokens':50},
        'metrics':{'speculative_decoding':{'num_draft_tokens':100,'num_accepted_draft_tokens':50,'mean_acceptance_length':2.0}}})
    second = parse_timings_from_message({'role':'assistant','backend':'vllm','usage':{'prompt_tokens':100,'completion_tokens':50},
        'metrics':{'speculative_decoding':{'num_draft_tokens':300,'num_accepted_draft_tokens':150,'mean_acceptance_length':4.0}}})
    table = build_timings_summary([TimingEntry(1, first), TimingEntry(2, second)], 'vllm', expanded=True)
    cells = [list(c._cells) for c in table.columns]
    assert strip_markup(cells[10][-1]) == '≈3.50'  # (2.0*100 + 4.0*300) / 400

def test_tokens_rate_under10_includes_decimal():
    _, rate = _token_rate(1, 9.3)
    assert "9.3" in strip_markup(rate)

def test_tokens_rate_above10__rounds_and_shows_no_decimal():
    _, rate = _token_rate(1, 11.3)
    assert "11" in strip_markup(rate)
    assert "11.3" not in strip_markup(rate)

    # rounds up
    _, rate = _token_rate(1, 11.6)
    assert "12" in strip_markup(rate)

def test_tokens_rate_over_one_thousand__shows_comma_on_rate():
    _, rate = _token_rate(1, 1001)
    assert "1,001" in strip_markup(rate)

def test_estimated_rate_dims_the_approx_marker():
    _, rate = _token_rate(1, 100, estimated=True)
    assert '[dim]≈[/]' in rate
    _, exact_rate = _token_rate(1, 100, estimated=False)
    assert '≈' not in exact_rate


# * token flow: read (prompt) vs write (output) vs total, below the table

def vllm_entry(message_number, prompt_tokens, predicted_tokens, cached_tokens=None,
               reasoning_tokens=None, tool_calls='__absent__'):
    usage = {'prompt_tokens': prompt_tokens, 'completion_tokens': predicted_tokens}
    if cached_tokens is not None:
        usage['prompt_tokens_details'] = {'cached_tokens': cached_tokens}
    if reasoning_tokens is not None:
        usage['completion_tokens_details'] = {'reasoning_tokens': reasoning_tokens}
    message = {'role': 'assistant', 'usage': usage, 'metrics': {}}  # metrics makes the vllm parser engage
    if tool_calls != '__absent__':
        message['tool_calls'] = tool_calls
    return TimingEntry(message_number=message_number,
                       timings=parse_timings_from_message(message), message=message)


def plain(lines):
    return [strip_markup(line) for line in lines]


def test_token_flow_uses_last_turn_context_minus_all_output():
    stats = collect_token_flow_stats([
        vllm_entry(1, prompt_tokens=1000, predicted_tokens=100, cached_tokens=800, tool_calls=[]),
        vllm_entry(2, prompt_tokens=1300, predicted_tokens=200, cached_tokens=1100, tool_calls=[]),
    ])
    # total is a running total: the last turn's context, never a cross-turn sum
    assert stats.total_tokens == 1500   # last turn: prompt 1,300 + predicted 200
    assert stats.write_tokens == 300    # output is additive, not a running total
    assert stats.read_tokens == 1200    # 1,500 - 300: everything the model did not write


def test_single_turn_token_flow_matches_its_own_prompt_and_output():
    stats = collect_token_flow_stats([
        vllm_entry(1, prompt_tokens=1000, predicted_tokens=100, cached_tokens=800, tool_calls=[]),
    ])
    assert (stats.read_tokens, stats.write_tokens, stats.total_tokens) == (1000, 100, 1100)


def test_token_flow_lines_render_aligned_shares_and_ratios():
    stats = collect_token_flow_stats([
        vllm_entry(1, prompt_tokens=10400, predicted_tokens=5500, tool_calls=[]),
    ])
    lines = plain(build_token_flow_lines(stats))
    assert lines == [
        'read_tokens   10,400 ( 65%)',
        'write_tokens   5,500 ( 35%)',
        'total_tokens  15,900 (100%)',
        'write_tokens/read_tokens  0.53×',
        'read_tokens/write_tokens  1.89×',
        "⚠ read_tokens is derived: backends report output per turn but not unique new input, "
        "so read = last turn's context − all output; assumes an append-only history "
        "(invalid for traces whose messages were removed, e.g. /compact); "
        "** assumes preserve-thinking",
    ]


def test_token_flow_lines_handle_zero_totals():
    stats = collect_token_flow_stats([
        vllm_entry(1, prompt_tokens=0, predicted_tokens=0, tool_calls=[]),
    ])
    lines = plain(build_token_flow_lines(stats))
    assert lines == [
        'read_tokens        0',
        'write_tokens       0',
        'total_tokens       0',
        'write_tokens/read_tokens  —',
        'read_tokens/write_tokens  —',
        "⚠ read_tokens is derived: backends report output per turn but not unique new input, "
        "so read = last turn's context − all output; assumes an append-only history "
        "(invalid for traces whose messages were removed, e.g. /compact); "
        "** assumes preserve-thinking",
    ]


def test_total_tokens_column_only_in_expanded_mode():
    entry = vllm_entry(1, prompt_tokens=1000, predicted_tokens=300, cached_tokens=800, tool_calls=[])
    default_table = build_timings_summary([entry], 'vllm')
    assert 'total' not in [column.header for column in default_table.columns]
    table = build_timings_summary([entry], 'vllm', expanded=True)
    assert [column.header for column in table.columns][-1] == 'total'
    cells = [list(column._cells) for column in table.columns]
    assert strip_markup(cells[-1][0]) == '1,300'   # prompt + predicted, cached included


def test_total_tokens_column_has_no_totals_row_value():
    # summing total across turns would re-count the cached context each pass
    entries = [
        vllm_entry(1, prompt_tokens=1000, predicted_tokens=300, cached_tokens=800, tool_calls=[]),
        vllm_entry(3, prompt_tokens=2000, predicted_tokens=400, cached_tokens=1000, tool_calls=[]),
    ]
    table = build_timings_summary(entries, 'vllm', expanded=True)
    cells = [list(column._cells) for column in table.columns]
    assert [strip_markup(x) for x in cells[-1]] == ['1,300', '2,400', '']  # totals row blank


def test_llama_server_total_counts_cached_prompt_tokens():
    # llama-server prompt_n excludes cache_n, so the full context needs both
    entry = TimingEntry(1, parse_timings_from_message(
        {'role': 'assistant', 'timings': {'prompt_n': 340, 'predicted_n': 140, 'cache_n': 124287}}))
    table = build_timings_summary([entry], 'llama-server', expanded=True)
    cells = [list(column._cells) for column in table.columns]
    assert strip_markup(cells[-1][0]) == '124,767'   # 124,287 + 340 + 140


def test_token_flow_llama_server_total_uses_full_last_prompt():
    stats = collect_token_flow_stats([
        TimingEntry(1, parse_timings_from_message(
            {'role': 'assistant', 'timings': {'prompt_n': 100, 'predicted_n': 50, 'cache_n': 900}})),
        TimingEntry(3, parse_timings_from_message(
            {'role': 'assistant', 'timings': {'prompt_n': 200, 'predicted_n': 75, 'cache_n': 1000}})),
    ])
    assert stats.total_tokens == 1275   # last turn: 1,000 cached + 200 new + 75 out
    assert stats.write_tokens == 125
    assert stats.read_tokens == 1150


def test_missing_acceptance_and_cache_are_unknown_in_totals():
    stats = parse_timings_from_message({
        "role": "assistant", "usage": {"prompt_tokens": 20, "completion_tokens": 5},
        "metrics": {"speculative_decoding": {"num_draft_tokens": 10}},
    })
    table = build_timings_summary([TimingEntry(1, stats), TimingEntry(2, stats)], "vllm", expanded=True)
    totals = [strip_markup(list(column._cells)[-1]) for column in table.columns]
    assert totals[0] == "—"
    assert totals[8:10] == ["—/20", ""]


def test_wall_time_is_local_to_completed_response_and_never_a_decode_rate(tmp_path):
    import json
    from tools.chat_viewer.__main__ import load_trace_messages_from_path
    from tools.chat_viewer.timings import format_stats_line

    def pair(ms, outcome="completed"):
        return [
            dict(type="model_round", turn_id=1, completion=dict(outcome=outcome, client_timing=dict(elapsed_ms=ms))),
            dict(type="message", turn_id=1, message=dict(role="assistant", content="reply"),
                 metadata=dict(response=dict(backend="openai", usage=dict(prompt_tokens=30, completion_tokens=8)))),
        ]

    path = tmp_path / "wall.jsonl"
    rows = pair(1250) + pair(250) + pair(999, "cancelled") + pair(555)
    rows[-1]["turn_id"] = 2
    path.write_text("".join(json.dumps(row) + "\n" for row in rows))
    messages = load_trace_messages_from_path(path).messages
    assert [m.timings.wall_ms for m in messages] == [1250, 250, None, None]
    detail = format_stats_line(messages[0].timings)
    assert "wall: 1.25 s" in detail and "tok/s" not in detail
    entries = [TimingEntry(i, m.timings) for i, m in enumerate(messages)]
    table = build_timings_summary(entries[:2], "openai")
    assert table.columns[-2].header == "wall"
    assert [strip_markup(s) for s in table.columns[-2]._cells] == ["1.25s", "0.25s", "1.50s"]
    assert build_timings_summary(entries, "openai").columns[-2]._cells[-1] == "—"
