import asyncio
from unittest.mock import Mock

from langchain_core.messages import AIMessageChunk

from tools.clankerd.agent import ClankerAgent


def test_finished_model_run_reports_stats_once_without_stream_content(monkeypatch):
    monkeypatch.setenv("CLANKERD_STREAM_SPEECH", "0")
    trace = Mock()
    agent = ClankerAgent(trace=trace)

    class Graph:
        async def astream_events(self, *args, **kwargs):
            yield {"event": "on_chat_model_stream", "run_id": "one",
                   "data": {"chunk": AIMessageChunk(content="test answer")}}
            output = AIMessageChunk(content="test answer", response_metadata={
                "timings": {"cache_n": 10, "prompt_n": 2, "predicted_n": 3, "predicted_per_second": 42},
            })
            yield {"event": "on_chat_model_end", "run_id": "one", "data": {"output": output}}

    agent._agent = Graph()
    assert asyncio.run(agent.run("question", is_final=True)) == "test answer"
    report, = [call.kwargs for call in trace.event.call_args_list if call.args == ("model_stats",)]
    assert report["run_id"] == "one"
    assert report["stats"]["total_tokens"] == 15
    assert report["stats"]["output"]["tokens_per_second"] == 42
    assert "test answer" not in str(report)
