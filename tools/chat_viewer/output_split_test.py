import pytest

from tools.chat_viewer.output_split import (
    CHARS_PER_TOKEN,
    OutputTokenSplit,
    estimate_tool_call_tokens,
    ratio,
    split_output_tokens,
    sum_output_splits,
    sum_unique_input_tokens,
    tool_call_payload_length,
    tool_call_tokens_for_message,
)


def tool_call(name: str, arguments: str) -> dict:
    return {'id': 'call_1', 'type': 'function', 'function': {'name': name, 'arguments': arguments}}


class TestToolCallEstimate:
    def test_counts_name_and_arguments(self):
        call = tool_call('run_bash', 'x' * 36)  # 8 name chars + 36 argument chars = 44
        assert tool_call_payload_length(call) == 44
        assert estimate_tool_call_tokens([call]) == round(44 / CHARS_PER_TOKEN)

    def test_empty_list_is_zero(self):
        assert estimate_tool_call_tokens([]) == 0

    def test_multiple_calls_are_summed_and_rounded_once(self):
        first = tool_call('a', 'x' * 3)   # 1 + 3 = 4 chars
        second = tool_call('b', 'y' * 5)  # 1 + 5 = 6 chars
        assert estimate_tool_call_tokens([first, second]) == round(10 / CHARS_PER_TOKEN)

    def test_dict_arguments_are_serialized(self):
        call = {'function': {'name': 't', 'arguments': {'path': 'ab'}}}
        # tight json.dumps: {"path":"ab"} => 13 chars, plus the 1-char name
        assert estimate_tool_call_tokens([call]) == round(14 / CHARS_PER_TOKEN)

    def test_bare_name_without_arguments(self):
        assert estimate_tool_call_tokens([{'function': {'name': 'stop'}}]) == round(4 / CHARS_PER_TOKEN)

    def test_message_without_tool_calls_field_made_no_tool_calls(self):
        # the harness always records tool_calls on assistant messages; absent means none
        assert tool_call_tokens_for_message({'role': 'assistant', 'content': 'hi'}) == 0

    def test_message_with_empty_tool_calls_is_zero(self):
        assert tool_call_tokens_for_message({'role': 'assistant', 'tool_calls': []}) == 0

    def test_message_dto_reads_the_raw_dict(self):
        class FakeDTO:
            raw = {'tool_calls': [tool_call('run_bash', 'x' * 36)]}

        assert tool_call_tokens_for_message(FakeDTO()) == estimate_tool_call_tokens(FakeDTO.raw['tool_calls'])


class TestSplit:
    def test_reasoning_and_tools_leave_content_as_remainder(self):
        split = split_output_tokens(1000, reasoning_tokens=300, tool_call_tokens=250)
        assert (split.predicted_tokens, split.reasoning_tokens,
                split.tool_call_tokens, split.content_tokens) == (1000, 300, 250, 450)
        assert split.is_complete

    def test_buckets_reconcile_with_the_reported_total(self):
        # With everything reported, the three buckets add up to exactly the total.
        for predicted in (0, 1, 999, 5000):
            for reasoning in (0, 120):
                for tools in (0, 37):
                    if reasoning + tools > predicted:
                        continue
                    split = split_output_tokens(predicted, reasoning, tools)
                    assert split.reasoning_tokens + split.tool_call_tokens + split.content_tokens == predicted

    def test_unreported_reasoning_is_not_treated_as_zero(self):
        split = split_output_tokens(500, reasoning_tokens=None, tool_call_tokens=100)
        assert split.reasoning_tokens is None
        assert split.content_tokens == 400  # only tools come off the total
        assert not split.is_complete

    def test_no_tools_leaves_the_whole_remainder_as_content(self):
        split = split_output_tokens(500, reasoning_tokens=100)
        assert split.tool_call_tokens == 0
        assert split.content_tokens == 400
        assert split.is_complete

    def test_no_output_total_means_no_split(self):
        assert split_output_tokens(None) == OutputTokenSplit()

    def test_overestimated_tools_floor_content_at_zero(self):
        split = split_output_tokens(100, tool_call_tokens=250)
        assert split.content_tokens == 0

    def test_shares_are_fractions_of_the_reported_total(self):
        split = split_output_tokens(1000, reasoning_tokens=300, tool_call_tokens=250)
        assert split.share_of_output('reasoning_tokens') == pytest.approx(0.3)
        assert split.share_of_output('tool_call_tokens') == pytest.approx(0.25)
        assert split.share_of_output('content_tokens') == pytest.approx(0.45)

    def test_share_of_unreported_reasoning_is_unknown(self):
        split = split_output_tokens(1000, reasoning_tokens=None, tool_call_tokens=250)
        assert split.share_of_output('reasoning_tokens') is None

    def test_zero_output_has_no_shares(self):
        split = split_output_tokens(0, reasoning_tokens=0, tool_call_tokens=0)
        assert split.share_of_output('content_tokens') is None
        assert split.is_complete


class TestSumSplits:
    def test_sums_every_bucket(self):
        total = sum_output_splits([
            split_output_tokens(1000, reasoning_tokens=300, tool_call_tokens=250),
            split_output_tokens(500, reasoning_tokens=100, tool_call_tokens=50),
        ])
        assert (total.predicted_tokens, total.reasoning_tokens,
                total.tool_call_tokens, total.content_tokens) == (1500, 400, 300, 800)
        assert total.is_complete

    def test_a_missing_reasoning_turn_blanks_the_reasoning_total(self):
        total = sum_output_splits([
            split_output_tokens(1000, reasoning_tokens=300, tool_call_tokens=250),
            split_output_tokens(500, tool_call_tokens=50),
        ])
        assert total.reasoning_tokens is None
        assert total.predicted_tokens == 1500
        assert total.content_tokens == 900  # 450 + (500 - 0 - 50)
        assert not total.is_complete

    def test_empty_trace(self):
        assert sum_output_splits([]) == OutputTokenSplit()


class TestRatios:
    def test_ratio_divides(self):
        assert ratio(250, 1000) == pytest.approx(0.25)

    def test_ratio_is_unknown_without_a_numerator_or_denominator(self):
        assert ratio(None, 1000) is None
        assert ratio(250, None) is None
        assert ratio(250, 0) is None


class TestUniqueInput:
    def test_sums_known_values(self):
        assert sum_unique_input_tokens([100, 250, 0]) == 350

    def test_any_unknown_turn_blanks_the_total(self):
        assert sum_unique_input_tokens([100, None, 250]) is None

    def test_empty_trace_is_zero(self):
        assert sum_unique_input_tokens([]) == 0
