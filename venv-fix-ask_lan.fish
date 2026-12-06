#!/usr/bin/env fish
# build21's rag.service runs the Qwen3 embedder and reranker from
# lua/ask-openai/rag/.venv, a separate Linux x86_64 / Python 3.12 uv project.
# The RAG lock pins Torch 2.8.0 (CUDA 12.8) and the matching FlashAttention
# 2.8.3 wheel. This is the pair verified on build21's Blackwell GPU.
#
# Run this script to sync the RAG environment. On the initial migration, also
# install the updated rag.service unit from wes-bootstrap and daemon-reload.
# Restart rag.service when ready to load the new environment.
#
# The root uv project is for the plugin and tools. The PII scanner's optional
# Transformers mode needs Torch and Transformers supplied separately.
set -l rag_dir (dirname (status filename))/lua/ask-openai/rag
uv sync --locked --project "$rag_dir"
