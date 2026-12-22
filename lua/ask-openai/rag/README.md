POC to test how rag based context would help FIM (or even ask questions / rewrites)

## LSP server notes

```lu
vim.lsp.get_log_path()
```

```sh
tail -F ~/.local/state/nvim/lsp.log
```

### If we ever want external edits to refresh the index

The current behavior works well for my workflow. `ask_ls` loads the saved index at startup and queues file updates when I open or save a document. Two questions to revisit if stale results become noticeable:

- **While Neovim is running**, would it help to pick up edits from another editor, Codex, or a branch switch? Neovim can watch workspace globs and send `workspace/didChangeWatchedFiles`. Each changed URI could feed the existing per-file debounce and chunk dedupe. An external write raises a choice when that file also has unsaved buffer edits: which version should the index represent? For a disk-based update, checking the path when the queue drains would distinguish a deletion from an atomic save that replaced the file.
- **When Neovim starts**, how often has the working tree changed since the saved index was built? A watcher only sees events after registration. If those gaps matter, startup could compare files with the saved index and queue added, changed, or deleted paths. The cost of that check is worth weighing against how often a stale match actually gets in the way.

### Comparing retrieval candidates in traces

Successful semantic searches record a top-level `candidates` array alongside
`response.result.matches`. Candidates contain the complete eligible embedding
shortlist sent to the reranker, in final rerank order, before `topK` truncation.
For `embedTopK=20` and `topK=5`, up to 20 candidates are retained even though only
five matches are returned to the caller. Each candidate includes its full `text`,
chunk ID, file/range, type/signature, embedding and rerank scores/ranks, and a
`returned` boolean. This does not include missing chunks, same-file exclusions,
or extra per-domain oversampling discarded before the reranking shortlist.
Existing response fields and viewer behavior remain unchanged. Older traces lack
`candidates`; no historical data is reconstructed.

Run the trace and shortlist regression checks from the repository root:

```sh
PYTHONPATH=lua/ask-openai/rag .venv/bin/python -m pytest \
  lua/ask-openai/rag/inference/client/trace_test.py \
  lua/ask-openai/rag/inference/client/retrieval_test.py -q
```

## Telescope Semantic Grep prefixes

Telescope defaults to Qwen reranking and filters conventional test paths
before FAISS selects candidates. Other callers still include tests by default.

- `/test cat override` includes tests alongside implementation files.
- `/jina cat override` sends the complete candidate list to the standalone
  Jina reranker on port 18015. Embeddings still use the existing server.
- `/test /jina cat override` combines both. Use `/qwen` to select Qwen explicitly.

Only leading whitespace-separated directives are consumed. The last model
directive wins. Traces store the clean query, reranker and excludeTests flag.
The test filter uses directory and filename conventions, so it cannot separate
inline tests from other code in the same file. No reindex is necessary.

Use `<leader>agq` or `<leader>agj` to pin Qwen or Jina for the current
filetype. The model stays in the prompt prefix even when you clear the
query. The pin takes precedence over model directives. `/test` still works.
Use `<leader>ag` for an editable model choice.
