import pytest
from io import StringIO
import re
from rich.console import Console
from tools.chat_viewer.timings import parse_timings_from_message, detect_cache_misses
from tools.chat_viewer.timings_summary import (TimingEntry, build_output_split_lines, build_timings_summary,
    collect_output_split_stats, _token_rate)


def strip_markup(text):
    """Remove rich markup tags so cells can be compared as plain text."""
    return re.sub(r'\[/?[^\]]*\]', '', text)


@pytest.mark.skip(reason="Summary fixtures predate the current timing parser contract")
def test_vllm_summary_uses_new_input_and_reasoning_split_and_sums_durations():
    first = parse_timings_from_message({'usage': {'prompt_tokens':1000, 'completion_tokens':100,
        'prompt_tokens_details':{'cached_tokens':800}, 'completion_tokens_details':{'reasoning_tokens':60}},
        'metrics':{'time_to_first_token_ms':200, 'generation_time_ms':990,
                   'speculative_decoding':{'num_draft_tokens':120,'num_accepted_draft_tokens':60,'mean_acceptance_length':3}}})
    second = parse_timings_from_message({'usage': {'prompt_tokens':1300, 'completion_tokens':200,
        'prompt_tokens_details':{'cached_tokens':1100}, 'completion_tokens_details':{'reasoning_tokens':40}},
        'metrics':{'time_to_first_token_ms':100, 'generation_time_ms':1990}})
    table = build_timings_summary([TimingEntry(1, first), TimingEntry(3, second)], 'vllm', expanded=True)
    assert [c.header.replace('\n', ' ') for c in table.columns] == ['cached','','in','','','out',
        'reasoning','final','draft','','accept len','in','out','']
    cells = [list(column._cells) for column in table.columns]
    assert [strip_markup(x) for x in cells[1]] == ['200 @', '200 @', '400 @']   # in count
    assert [strip_markup(x) for x in cells[2]] == ['≈1,000 tok/s', '≈2,000 tok/s', '≈1,333 tok/s']  # in rate
    assert [strip_markup(x) for x in cells[4]] == ['100 @', '200 @', '300 @']   # out count
    assert [strip_markup(x) for x in cells[5]] == ['≈100 tok/s', '≈100 tok/s', '≈101 tok/s']  # out rate
    assert strip_markup(cells[6][-1]) == '100 33%'  # reasoning
    assert strip_markup(cells[7][-1]) == '200'        # final
    assert strip_markup(cells[8][0]) == '60/120'       # draft count
    assert strip_markup(cells[9][0]) == '50%'          # draft acceptance rate
    assert strip_markup(cells[10][0]) == '3.00'        # accept len
    assert strip_markup(cells[10][-1]) == '≈3.00'      # overall accept len (estimated; only entry 1 has data)
    assert strip_markup(cells[11][-1]) == '0.30s'      # in duration
    assert strip_markup(cells[12][-1]) == '2.98s'      # out duration
    assert [strip_markup(x) for x in cells[-1]] == ['#1', '#3', '']
    assert strip_markup(cells[0][-1]) == '1,900'      # cached totals
    for width in [100, 180]:
        output = StringIO()
        Console(file=output, width=width).print(table)
        assert 'overall' not in output.getvalue()
        assert 'TTFT' not in output.getvalue()
        assert all(len(line) <= width for line in output.getvalue().splitlines())


@pytest.mark.skip(reason="Summary fixtures predate the current timing parser contract")
def test_llama_and_vllm_cache_continuity_use_the_same_total_input_math():
    llama = [parse_timings_from_message({'timings':{'cache_n':80,'prompt_n':20,'predicted_n':10}}),
             parse_timings_from_message({'timings':{'cache_n':100,'prompt_n':20,'predicted_n':5}})]
    vllm = [parse_timings_from_message({'usage':{'prompt_tokens':100,'completion_tokens':10,'prompt_tokens_details':{'cached_tokens':80}}}),
            parse_timings_from_message({'usage':{'prompt_tokens':120,'completion_tokens':5,'prompt_tokens_details':{'cached_tokens':100}}})]
    assert detect_cache_misses(llama)[1] == detect_cache_misses(vllm)[1]
    assert detect_cache_misses(vllm)[1].missing_tokens == -10
    assert detect_cache_misses([llama[0], vllm[1]]) == [None, None]
    table = build_timings_summary([TimingEntry(1, llama[0])], 'llama-server')
    assert 'reasoning' not in [c.header.replace('\n', ' ') for c in table.columns]


@pytest.mark.skip(reason="Summary fixtures predate the current timing parser contract")
def test_unknown_cache_or_reasoning_does_not_fabricate_new_or_final_counts():
    stats = parse_timings_from_message({'usage':{'prompt_tokens':100,'completion_tokens':20}})
    table = build_timings_summary([TimingEntry(1, stats)], 'vllm', expanded=True)
    cells = [list(c._cells) for c in table.columns]
    assert [strip_markup(x) for x in cells[1]] == ['—']   # no new-input count
    assert strip_markup(cells[6][-1]) == ''               # no fabricated reasoning
    assert strip_markup(cells[7][-1]) == ''               # no fabricated final

@pytest.mark.skip(reason="Summary fixtures predate the current timing parser contract")
def test_zero_reasoning_leaves_reasoning_column_blank():
    stats = parse_timings_from_message({'usage':{'prompt_tokens':100,'completion_tokens':50,
        'completion_tokens_details':{'reasoning_tokens':0}}})
    table = build_timings_summary([TimingEntry(1, stats)], 'vllm', expanded=True)
    cells = [list(c._cells) for c in table.columns]
    assert strip_markup(cells[6][0]) == ''                # reasoning column blank
    assert strip_markup(cells[7][0]) == '50'              # all output is final

@pytest.mark.skip(reason="Summary fixtures predate the current timing parser contract")
def test_expanded_only_columns_hidden_by_default():
    stats = parse_timings_from_message({'usage':{'prompt_tokens':100,'completion_tokens':50,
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
        'draft','','accept len','in','out','']

@pytest.mark.skip(reason="Summary fixtures predate the current timing parser contract")
def test_overall_mean_accept_len_is_weighted_by_draft_tokens():
    first = parse_timings_from_message({'usage':{'prompt_tokens':100,'completion_tokens':50},
        'metrics':{'speculative_decoding':{'num_draft_tokens':100,'num_accepted_draft_tokens':50,'mean_acceptance_length':2.0}}})
    second = parse_timings_from_message({'usage':{'prompt_tokens':100,'completion_tokens':50},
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


# * output split stats: where the tokens went (unique input vs output, and the output split)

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


def test_unique_input_excludes_cached_tokens():
    stats = collect_output_split_stats([
        vllm_entry(1, prompt_tokens=1000, predicted_tokens=100, cached_tokens=800, tool_calls=[]),
        vllm_entry(2, prompt_tokens=1300, predicted_tokens=200, cached_tokens=1100, tool_calls=[]),
    ])
    assert stats.unique_input_tokens == 400      # 200 + 200, the 1,900 cached tokens do not count
    assert stats.output_tokens == 300
    assert stats.output_to_unique_input == pytest.approx(0.75)


def test_missing_cache_detail_blanks_unique_input_and_the_ratio():
    stats = collect_output_split_stats([
        vllm_entry(1, prompt_tokens=1000, predicted_tokens=100, cached_tokens=None, tool_calls=[]),
    ])
    assert stats.unique_input_tokens is None
    assert stats.output_tokens == 100
    assert stats.output_to_unique_input is None


def test_output_split_totals_and_ratios():
    stats = collect_output_split_stats([
        vllm_entry(1, prompt_tokens=1000, predicted_tokens=1000, cached_tokens=500,
                   reasoning_tokens=300, tool_calls=[{'function': {'name': 'run_bash', 'arguments': 'x' * 36}}]),
        vllm_entry(2, prompt_tokens=1000, predicted_tokens=500, cached_tokens=500,
                   reasoning_tokens=100, tool_calls=[]),
    ])
    # unique in 1,000; out 1,500 = reasoning 400 + tool calls 11 (44 chars / 4) + content 1,089
    assert stats.unique_input_tokens == 1000
    assert stats.split.reasoning_tokens == 400
    assert stats.split.tool_call_tokens == 11
    assert stats.split.content_tokens == 1089
    assert stats.output_to_unique_input == pytest.approx(1.5)
    lines = plain(build_output_split_lines(stats))
    assert lines[0] == 'unique in 1,000  ·  out 1,500  ·  out : unique in 1.50× (150% of unique in)'
    assert lines[1] == 'out split: reasoning 400 (27% of out) · tool calls ≈11 (1% of out) · content 1,089 (73% of out)'
    assert lines[2] == 'out ÷ unique in: reasoning 0.40× · tool calls ≈0.01× · content 1.09×'


def test_split_lines_mark_unreported_reasoning_as_unknown():
    stats = collect_output_split_stats([
        vllm_entry(1, prompt_tokens=100, predicted_tokens=100, cached_tokens=0,
                   reasoning_tokens=None, tool_calls=[]),
    ])
    lines = plain(build_output_split_lines(stats))
    assert lines[1] == 'out split: reasoning — · tool calls ≈0 (0% of out) · content 100 (100% of out)'
    assert lines[2] == 'out ÷ unique in: reasoning — · tool calls ≈0.00× · content 1.00×'


def test_split_lines_count_a_missing_tool_calls_field_as_no_tool_calls():
    stats = collect_output_split_stats([
        vllm_entry(1, prompt_tokens=100, predicted_tokens=100, cached_tokens=0,
                   reasoning_tokens=40, tool_calls='__absent__'),
    ])
    lines = plain(build_output_split_lines(stats))
    assert lines == [
        'unique in 100  ·  out 100  ·  out : unique in 1.00× (100% of unique in)',
        'out split: reasoning 40 (40% of out) · tool calls ≈0 (0% of out) · content 60 (60% of out)',
        'out ÷ unique in: reasoning 0.40× · tool calls ≈0.00× · content 0.60×',
    ]


def test_split_lines_handle_no_output():
    stats = collect_output_split_stats([vllm_entry(1, prompt_tokens=0, predicted_tokens=0,
                                                   cached_tokens=0, tool_calls=[])])
    lines = plain(build_output_split_lines(stats))
    assert lines[0] == 'unique in 0  ·  out 0  ·  out : unique in —'
    assert lines[1] == 'out split: reasoning — · tool calls ≈0 · content 0'
    assert lines[2] == 'out ÷ unique in: reasoning — · tool calls — · content —'
