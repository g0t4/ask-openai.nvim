from logs import get_logger
from typing import Optional
import numpy as np
from inference.client import AsyncInferenceClient
import asyncio

logger = get_logger(__name__)

# Encoder batch size. The server splits big requests into length-grouped sub-batches
# (inference/server/qwen3_embeddings.py), so large batches amortize the fixed ~11ms
# per-forward cost: measured ~3.5x throughput vs batch_size=8 on a 1000-chunk set
# (see .agents/recaps/2026-12-rag-server-optimizations.md). One connection is reused
# for all batches of a single encode call (server loops on requests until EOF).
DEFAULT_ENCODE_BATCH_SIZE = 512

async def signal_hotpath_done_in_background() -> None:
    # FYI 0.01 ms if triggered in background
    # FYI 1 to 1.5ms if signal is sent while blocking response here (sans create_task)
    async def send_hotpath_in_background():
        async with AsyncInferenceClient() as client:
            await client.signal_hotpath_done()

    asyncio.create_task(send_hotpath_in_background())

async def _encode_batch(texts: list[str], batch_size: int = DEFAULT_ENCODE_BATCH_SIZE) -> np.ndarray:
    # PRN capture sequence length distribution data so I can see how variable it is
    #   and if small batch size would help to avoid padding for longest sequence in a bigger batch?
    #   => server now length-groups big requests itself (qwen3_embeddings.encode), so this
    #      client-side batching is just about bounding response size per request
    all_vecs = []
    total = len(texts)
    # FYI one connection reused across all batches (server handles multiple requests per
    #   connection now; it loops on recv until the client closes)
    async with AsyncInferenceClient() as client:
        for i in range(0, total, batch_size):
            logger.info(f"    batch {i}-{i+batch_size} of {total}")
            batch = texts[i:i + batch_size]
            vecs = await client.encode({"texts": batch})
            all_vecs.append(vecs)

    return np.concatenate(all_vecs)

async def encode_passages(passages: list[str]) -> np.ndarray:
    # FYI Qwen3 has NO passage/document label, only query side has Query:/Instruct:
    return await _encode_batch(passages)

def qwen3_format_query(query: str, instruct: Optional[str]) -> str:
    if instruct:
        return f'Instruct: {instruct}\nQuery:{query}'
    return f"Query: {query}"

async def encode_query(query: str, instruct: Optional[str]) -> np.ndarray:
    return await _encode_batch([
        qwen3_format_query(query, instruct),
    ])

async def get_shape() -> int:
    # create a dummy vector to get dimensions (1024 for Qwen3-Embedding-0.6B)...
    # only used when first creating an index so NBD to leave it this way
    sample_text = "sample"
    sample_vec = await _encode_batch([
        sample_text,
    ])
    shape = sample_vec.shape[1]
    return shape
