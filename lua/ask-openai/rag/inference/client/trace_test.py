import json
import time

from inference.client.retrieval import LSPSemanticGrepRequest, LSPRankedMatch
from inference.client.trace import save_retrieval_trace
from index.storage import ChunkType


def test_save_retrieval_trace_uses_source_and_viewer_schema(tmp_path):
    request = LSPSemanticGrepRequest(
        query="trace semantic results",
        instruct="Find the retrieval trace implementation",
        trace_source="semantic-grep-cli",
    )
    match = LSPRankedMatch(
        id="chunk", id_int="1", text="def save(): pass", file="trace.py",
        start_line_base0=2, start_column_base0=0, end_line_base0=2,
        end_column_base0=16, type=ChunkType.TREESITTER, signature="save()",
        embed_score=0.7, rerank_score=0.9, embed_rank=2, rerank_rank=0,
    )

    path = save_retrieval_trace(
        request,
        {"result": {"matches": [match]}},
        started_ns=time.monotonic_ns(),
        state_home=tmp_path,
    )

    assert path is not None
    assert path.parent == tmp_path / "nvim/ask-openai/rag/semantic-grep-cli"
    saved = json.loads(path.read_text())
    assert saved["source"] == "semantic-grep-cli"
    assert saved["request_body"]["trace_source"] == "semantic-grep-cli"
    assert saved["response"]["result"]["matches"][0]["rerank_score"] == 0.9
    assert isinstance(saved["duration_ms"], int)


def test_save_retrieval_trace_sanitizes_source_directory(tmp_path):
    request = LSPSemanticGrepRequest(query="q", instruct="i", trace_source="../../outside")

    path = save_retrieval_trace(
        request, {"result": {"matches": []}},
        started_ns=time.monotonic_ns(), state_home=tmp_path,
    )

    assert path is not None
    assert path.parent == tmp_path / "nvim/ask-openai/rag/outside"


def test_trace_keeps_all_candidates_with_text_scores_and_returned_flag(tmp_path):
    request = LSPSemanticGrepRequest(query='q', instruct='i', topK=5, embedTopK=20)
    candidates = [
        LSPRankedMatch(
            id=f'chunk-{i}', id_int=str(i), text=f'candidate source {i}',
            file='example.py', start_line_base0=i, start_column_base0=0,
            end_line_base0=i+1, end_column_base0=0,
            type=ChunkType.TREESITTER, signature=f'function_{i}',
            embed_score=i / 20, rerank_score=(20-i) / 20,
            embed_rank=19-i, rerank_rank=i,
        ) for i in range(20)
    ]
    path = save_retrieval_trace(
        request, {'result': {'matches': candidates[:5]}},
        candidates=candidates, started_ns=time.monotonic_ns(), state_home=tmp_path,
    )
    saved = json.loads(path.read_text())
    assert len(saved['response']['result']['matches']) == 5
    assert len(saved['candidates']) == 20
    for i, candidate in enumerate(saved['candidates']):
        assert candidate['text'] == f'candidate source {i}'
        assert candidate['embed_score'] == i / 20
        assert candidate['rerank_score'] == (20-i) / 20
        assert candidate['embed_rank'] == 19-i
        assert candidate['rerank_rank'] == i
        assert candidate['returned'] == (i < 5)
