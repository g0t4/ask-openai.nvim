import pytest

from inference.client import retrieval


@pytest.mark.asyncio
async def test_semantic_grep_traces_successful_results(monkeypatch):
    request = retrieval.LSPSemanticGrepRequest(
        query="find it", instruct="Find relevant code", trace_source="test-source",
    )
    matches = [object()]
    recorded = []

    async def retrieve(*_):
        return matches

    monkeypatch.setattr(retrieval, "_semantic_grep", retrieve)
    monkeypatch.setattr(
        retrieval,
        "save_retrieval_trace",
        lambda request, response, **timing: recorded.append((request, response, timing)),
    )

    assert await retrieval.semantic_grep(request, object()) is matches
    assert recorded[0][0] is request
    assert recorded[0][1] == {"result": {"matches": matches}}
    assert isinstance(recorded[0][2]["started_ns"], int)


@pytest.mark.asyncio
async def test_semantic_grep_does_not_trace_failures(monkeypatch):
    request = retrieval.LSPSemanticGrepRequest(query="find it", instruct="Find code")

    async def fail(*_):
        raise RuntimeError("backend unavailable")

    monkeypatch.setattr(retrieval, "_semantic_grep", fail)
    monkeypatch.setattr(
        retrieval,
        "save_retrieval_trace",
        lambda *_args, **_kwargs: pytest.fail("failed retrieval should not be traced"),
    )

    with pytest.raises(RuntimeError, match="backend unavailable"):
        await retrieval.semantic_grep(request, object())
