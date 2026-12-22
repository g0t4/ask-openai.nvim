from dataclasses import dataclass
import time
from pathlib import Path

import attrs
import faiss
import numpy as np
from inference.client.embedder import encode_query, signal_hotpath_done_in_background
from language_server.stoppers import Stopper
from index.storage import ChunkType, Datasets
from inference.client import *
from index import workspace
from inference.client.trace import save_retrieval_trace


@dataclass
class LSPRankedMatch:
    id: str
    id_int: str
    text: str
    file: str
    # using _base0 b/c this is serialized to clients so it must be clear as base0, clients can wrap and add .base0.start_line or .base1.start_line if desired
    # also server side I am not doing much with this, mostly just serialize responses to client so I don't need easy access to base1 on this type
    start_line_base0: int
    start_column_base0: int | None
    end_line_base0: int
    end_column_base0: int | None
    type: ChunkType
    signature: str
    # file_hash: str # not used

    # score from 0 to 1
    embed_score: float = -1
    rerank_score: float = -1

    # order relative to other matches
    embed_rank: int = -1
    rerank_rank: int = -1


FAKE_STOPPER = Stopper("fake")


@attrs.define
class LSPSemanticGrepRequest:
    query: str
    instruct: str
    currentFileAbsolutePath: str | None = None
    vimFiletype: str | None = None
    msgId: str = ""  # cannot bind underscores... this is not a bound param (LS handler sets it)
    domains: str = ""
    skipSameFile: bool = False
    topK: int = 50
    embedTopK: int | None = None
    trace_source: str = "unknown"
    excludeTests: bool = False
    reranker: str = "qwen"
    # MAKE SURE TO GIVE DEFAULT VALUES IF NOT REQUIRED


def is_test_file(path: Path) -> bool:
    name = path.stem.lower()
    return (any(part.lower() in {"test", "tests", "__tests__"} for part in path.parts[:-1])
            or name in {"test", "tests", "conftest"}
            or name.startswith("test_")
            or name.endswith(("_test", "_tests", "_spec", ".test", ".spec", "_testcase"))
            or path.name.endswith("Test.java"))


def search_candidates(dataset, vector, count, exclude_tests):
    if exclude_tests:
        excluded = [chunk.faiss_id for path, chunks in dataset.chunks_by_file.items()
                    if is_test_file(Path(workspace.get_relative_path_to(path)))
                    for chunk in chunks]
        if excluded:
            # Filter external chunk IDs inside IndexIDMap, before the top-k cutoff.
            blocked = faiss.IDSelectorBatch(np.asarray(excluded, dtype=np.int64))
            allowed = faiss.IDSelectorNot(blocked)
            params = faiss.SearchParameters(sel=allowed)
            return dataset.index.search(vector, count, params=params)
    return dataset.index.search(vector, count)


async def semantic_grep(
    args: LSPSemanticGrepRequest,
    datasets: Datasets,
    stopper: Stopper = FAKE_STOPPER,
) -> list[LSPRankedMatch]:
    started_ns = time.monotonic_ns()
    candidates = []
    matches = await _semantic_grep(args, datasets, stopper, candidates)
    save_retrieval_trace(args, {"result": {"matches": matches}}, started_ns=started_ns, candidates=candidates)
    return matches


async def _semantic_grep(
    args: LSPSemanticGrepRequest,
    datasets: Datasets,
    stopper: Stopper = FAKE_STOPPER,
    candidates: list[LSPRankedMatch] | None = None,
) -> list[LSPRankedMatch]:
    logger.info(f"semantic_grep query: {args}")
    global_search = args.domains == "GLOBAL"
    everything_search = args.domains == "EVERYTHING"

    rerank_top_k = args.topK
    embed_top_k = args.embedTopK or args.topK
    query_embed_top_k = embed_top_k * 3 if args.skipSameFile else embed_top_k

    instruct = args.instruct
    if instruct is None:
        # FYI I have noticed instruct can become part of query (not just instructions) so be careful
        #  => i.e. b/c I had "semantic_grep telescope picker references, I was getting hits for semantic_grep tool (when in ask-openai.nvim repo) when query had nothing to do with finding semantic_grep codes
        raise ValueError("instruct must be passed, and specific to a given query type")
    logger.info(f"using instruct: {instruct}")

    stopper.throw_if_stopped()
    # * encode query vector
    with logger.timer("encoding query"):
        query_vector = await encode_query(args.query, instruct)
        stopper.throw_if_stopped()  # PRN add in cancel/stop logic... won't matter though if the real task isn't cancellable (and just keeps running to completion)

    # * search embeddings
    if global_search or everything_search:
        scores = []
        ids = []

        # * top_k_per_domain
        # crude calculations for splitting top_k... these can and will be changed long-term
        #   consider just configuring how much per domain in the global_domains config list (make each a configurable object)
        config = workspace.get_config()
        filter_global_domains = global_search and config.global_query_domains and len(config.global_query_domains) > 0
        if filter_global_domains:
            num_domains = 0
            for domain in config.global_query_domains:
                if domain in datasets.all_datasets:
                    num_domains += 1
        else:
            num_domains = len(datasets.all_datasets)
        if num_domains == 0:
            message = f"No domains for multi-domain Semantic Grep using: {args.domains=}"
            logger.error(message)
            raise Exception(message)
        top_k_per_domain = max(1, round(1.5 * query_embed_top_k / num_domains))  # over sample each domain by 50%
        # logger.info(f"{top_k_per_domain=}")

        for domain, ds in datasets.all_datasets.items():
            if filter_global_domains and domain not in config.global_query_domains:
                logger.warning(f"skipping dataset for {domain=}")
                continue

            logger.info(f"searching dataset for {domain=}")
            _scores, _ids = search_candidates(ds, query_vector, top_k_per_domain, args.excludeTests)
            scores.extend(_scores[0])
            ids.extend(_ids[0])
    else:
        # ? rework to use domains for one domain?
        dataset = datasets.for_file(args.currentFileAbsolutePath, vim_filetype=args.vimFiletype)
        if dataset is None:
            logger.error(f"No dataset for currentFileAbsolutePath='{args.currentFileAbsolutePath}' and vim_filetype='{args.vimFiletype}'")

            # return {"failed": True, "error": f"No dataset for {current_file_abs}"} # TODO return failure?
            raise Exception(f"No dataset for {args.currentFileAbsolutePath}")
            # TODO! show warning in client so I don't have to see logs for this! => window/showMessage IIRC?
            #  to test this, just delete the .rag/xyz domain dir and try to edit an xyz file

        scores, ids = search_candidates(dataset, query_vector, query_embed_top_k, args.excludeTests)
        ids = ids[0]
        scores = scores[0]

    logger.info(f"ids len {len(ids)}")

    # * lookup matching chunks (filter any exclusions on metadata)
    id_score_pairs = zip(ids, scores)
    if global_search or everything_search:
        # IIRC within each domain, the results are sorted by score
        #   thus need to sort across domains when there are multiple
        id_score_pairs = sorted(id_score_pairs, key=lambda x: x[1], reverse=True)

    matches: list[LSPRankedMatch] = []
    num_embeds = 0
    for idx, (id, embed_score) in enumerate(id_score_pairs):

        if id == -1:  # FAISS padding when fewer eligible chunks remain
            continue
        chunk = datasets.get_chunk_by_faiss_id(id)
        if chunk is None:
            logger.warning("skipping missing chunk for id: %s", id)
            continue

        chunk_file_abs = chunk.file
        is_same_file = args.currentFileAbsolutePath == chunk_file_abs
        if args.skipSameFile and is_same_file:
            logger.warning(f"Skip match in same file")
            continue

        logger.debug(f"matched {chunk.file}:base0-L{chunk.base0.start_line}-{chunk.base0.end_line}")

        match = LSPRankedMatch(
            id=chunk.id,
            id_int=chunk.id_int,
            text=chunk.text,
            file=chunk.file,
            start_line_base0=chunk.base0.start_line,
            start_column_base0=chunk.base0.start_column,
            end_line_base0=chunk.base0.end_line,
            end_column_base0=chunk.base0.end_column,
            type=chunk.type,
            signature=chunk.signature,

            # capture idx as rank before any sorting (i.e. text len below)
            embed_score=embed_score.item(),  # numpy.float32 not serializable, use .item()
            embed_rank=idx,
        )

        matches.append(match)

        num_embeds += 1
        if num_embeds >= embed_top_k:
            # this is the case when we need to skipSameFile
            # - over query with query_embed_top_k
            # - also over query when doing global_domains/everything_domains (not just top_k/num_domains)
            break

    if len(matches) == 0:
        logger.warning(f"No matches found for {args.currentFileAbsolutePath=}")

    # * sort len(chunk.text)
    # so similar lengths are batched together given longest text (in tokens) dictates sequence length
    if args.reranker not in ("qwen", "jina"):
        raise ValueError("Unknown reranker")
    listwise = args.reranker == "jina"
    if not listwise:
        matches.sort(key=lambda c: len(c.text))

    def rerank_document(chunk: LSPRankedMatch):
        file = workspace.get_relative_path_to(chunk.file)
        start_line_base1 = chunk.start_line_base0 + 1
        end_line_base1 = chunk.end_line_base0 + 1
        # example:   [file: utils.py | lines 120–145]\n...
        return f"[ file: {file} | lines {start_line_base1}-{end_line_base1} ]\n" + chunk.text

    # * rerank batches
    # Jina compares the entire list in embedding order. Never combine independent lists.
    BATCH_SIZE = len(matches) if listwise else 8
    if listwise and len(matches) > 125:
        raise ValueError("Jina supports at most 125 candidates per request")
    # FYI one connection reused across all rerank batches (server loops on requests until EOF)
    backend = AsyncInferenceClient(port=18015) if listwise else AsyncInferenceClient()
    async with backend as client:
        for batch_num in range(0, len(matches), BATCH_SIZE):
            stopper.throw_if_stopped()
            batch = matches[batch_num:batch_num + BATCH_SIZE]
            docs = [rerank_document(c) for c in batch]
            logger.info(f"{args.msgId} re-rank batch {batch_num} len={len(batch)}")

            request = RerankRequest(instruct=instruct, query=args.query, docs=docs)
            scores = await client.rerank(request)
            if not scores or len(scores) != len(batch):
                raise ValueError(f"{args.reranker} returned an invalid score count")
            # assign new scores back to objects
            for c, rerank_score in zip(batch, scores):
                c.rerank_score = rerank_score

        if listwise:
            await client.signal_hotpath_done()

    stopper.throw_if_stopped()

    # * sort score => then mark ranks
    matches.sort(key=lambda c: c.rerank_score, reverse=True)
    for idx, c in enumerate(matches):
        c.rerank_rank = idx

    if candidates is not None:
        candidates.extend(matches)

    if embed_top_k > rerank_top_k:
        logger.warning(f"{embed_top_k=} > {rerank_top_k=} truncating")
        matches = matches[:rerank_top_k]

    await signal_hotpath_done_in_background()

    return matches
