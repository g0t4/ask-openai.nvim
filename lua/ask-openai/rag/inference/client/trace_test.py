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
