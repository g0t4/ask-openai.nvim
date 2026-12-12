import pytest

from mcp_server import __main__ as server


@pytest.mark.asyncio
async def test_handle_semantic_grep_labels_mcp_trace_source(monkeypatch):
    requests = []

    async def semantic_grep(*, args, datasets):
        requests.append((args, datasets))
        return []

    monkeypatch.setattr(server, "_semantic_grep", semantic_grep)

    result = await server.handle_semantic_grep(
        "find retrieval", instruct="Find relevant code",
    )

    assert requests[0][0].trace_source == "mcp"
    assert result[0].text == "No matches found for the given query."
