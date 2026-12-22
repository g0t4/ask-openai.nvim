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
@pytest.mark.parametrize("engine", ["qwen", "jina"])
async def test_capture_precedes_top_k_truncation(monkeypatch, engine):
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

    batches = []

    class Reranker:
        def __init__(self, port=8015):
            assert port == (18015 if engine == "jina" else 8015)

        async def signal_hotpath_done(self):
            assert engine == "jina"

        async def __aenter__(self):
            return self

        async def __aexit__(self, *_):
            pass

        async def rerank(self, request):
            batches.append(len(request.docs))
            return [1 - int(doc.rsplit(' ', 1)[1]) / 20 for doc in request.docs]

    async def done():
        pass

    monkeypatch.setattr(retrieval, 'encode_query', encode)
    monkeypatch.setattr(retrieval, 'AsyncInferenceClient', Reranker)
    monkeypatch.setattr(retrieval.workspace, 'get_relative_path_to', lambda p: p)
    monkeypatch.setattr(retrieval, 'signal_hotpath_done_in_background', done)
    recorded = []
    monkeypatch.setattr(retrieval, 'save_retrieval_trace', lambda *a, **kw: recorded.append(kw['candidates']))
    matches = await retrieval.semantic_grep(retrieval.LSPSemanticGrepRequest(query='q', instruct='i', topK=5, embedTopK=20, reranker=engine), datasets)
    assert batches == ([20] if engine == 'jina' else [8, 8, 4])
    assert [m.id for m in matches] == [f'chunk-{i}' for i in range(5)]
    assert [m.id for m in recorded[0]] == [f'chunk-{i}' for i in range(20)]
    assert [m.rerank_rank for m in recorded[0]] == list(range(20))
    assert recorded[0][-1].text == 'candidate 19'


def test_faiss_filters_test_ids_before_top_k(monkeypatch):
    import faiss
    import numpy as np
    from types import SimpleNamespace

    monkeypatch.setattr(retrieval.workspace, "get_relative_path_to", lambda path: path)
    index = faiss.IndexIDMap(faiss.IndexFlatIP(2))
    files = ["tests/example.py", "test_util.py", "foo_test.lua", "app.spec.ts",
             "lib/__tests__/main.js", "src/latest.py"]
    vectors = np.asarray([[1, 0]] * 5 + [[0, 1]], dtype="float32")
    ids = np.arange(101, 107, dtype="int64")
    index.add_with_ids(vectors, ids)
    dataset = SimpleNamespace(index=index, chunks_by_file={
        path: [SimpleNamespace(faiss_id=i)] for path, i in zip(files, ids)
    })
    assert retrieval.search_candidates(dataset, vectors[:1], 1, True)[1].tolist() == [[106]]
    assert retrieval.search_candidates(dataset, vectors[:1], 6, False)[1].shape == (1, 6)
    assert retrieval.search_candidates(dataset, vectors[:1], 1, False)[1][0, 0] != 106
    request = retrieval.LSPSemanticGrepRequest(query='q', instruct='i')
    assert not request.excludeTests and request.reranker == "qwen"
