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


@pytest.mark.asyncio
async def test_capture_precedes_top_k_truncation(monkeypatch):
    from types import SimpleNamespace
    from index.storage import ChunkType

    class Score(float):
        def item(self):
            return float(self)

    chunks = [SimpleNamespace(
        id=f'chunk-{i}', id_int=str(i), text=f'candidate {i}', file='example.py',
        base0=SimpleNamespace(start_line=i, end_line=i+1, start_column=0, end_column=0),
        type=ChunkType.TREESITTER, signature=f'function_{i}',
    ) for i in range(20)]
    index = SimpleNamespace(search=lambda *_: ([[Score(i / 20) for i in range(20)]], [list(range(20))]))
    datasets = SimpleNamespace(for_file=lambda *a, **kw: SimpleNamespace(index=index), get_chunk_by_faiss_id=lambda i: chunks[i])

    async def encode(*_):
        return 'query vector'

    class Reranker:
        async def __aenter__(self):
            return self

        async def __aexit__(self, *_):
            pass

        async def rerank(self, request):
            return [1 - int(doc.rsplit(' ', 1)[1]) / 20 for doc in request.docs]

    async def done():
        pass

    monkeypatch.setattr(retrieval, 'encode_query', encode)
    monkeypatch.setattr(retrieval, 'AsyncInferenceClient', Reranker)
    monkeypatch.setattr(retrieval.workspace, 'get_relative_path_to', lambda p: p)
    monkeypatch.setattr(retrieval, 'signal_hotpath_done_in_background', done)
    recorded = []
    monkeypatch.setattr(retrieval, 'save_retrieval_trace', lambda *a, **kw: recorded.append(kw['candidates']))
    matches = await retrieval.semantic_grep(retrieval.LSPSemanticGrepRequest(query='q', instruct='i', topK=5, embedTopK=20), datasets)
    assert [m.id for m in matches] == [f'chunk-{i}' for i in range(5)]
    assert [m.id for m in recorded[0]] == [f'chunk-{i}' for i in range(20)]
    assert [m.rerank_rank for m in recorded[0]] == list(range(20))
    assert recorded[0][-1].text == 'candidate 19'
