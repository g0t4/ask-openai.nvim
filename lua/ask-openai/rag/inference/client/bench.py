"""Benchmarks for the RAG inference (embedding) server.

Fixtures are carved out of the repo's `.rag/*/chunks.json`, but that directory is
REWRITTEN whenever code files change, so it cannot be a stable source for repeatable
benchmarks. `make-fixtures` copies the selected chunks OUT to the dropbox sync dir:

    $dropbox_sync_dir/ask-openai-research/semantic_search/encode-bench/

Fixture sets:
    uniform_8    - 8 chunks of ~equal size (no padding waste in an 8-chunk encode batch)
    mixed_8      - same total content as uniform_8, re-sliced into wildly different
                   sizes (1:2:4:...:128) to measure padding/size-mismatch overhead
    uniform_100  - 100 ~equal-size chunks for sustained throughput
    uniform_1000 - 1000 chunks for a stable average over many batches

Usage (run from lua/ask-openai/rag so `inference`/`logs` are importable):
    python -m inference.client.bench make-fixtures [--rag-dir PATH]
    python -m inference.client.bench run uniform_8 [--batch-size 8] [--repeat 3]
    python -m inference.client.bench run-all [--batch-size 8] [--repeat 3]
    python -m inference.client.bench probe

Wall clock is measured client-side (includes TCP connect, since production opens a
new connection per batch). Server-side encode time + VRAM come from the server logs
(`journalctl --user -u rag.service` on build21.lan, server runs with --memory).
"""

import argparse
import asyncio
import json
import os
import socket
import statistics
import subprocess
import time
from dataclasses import asdict, dataclass
from pathlib import Path

from logs import get_logger
from inference.client import AsyncInferenceClient

logger = get_logger(__name__)

BENCH_SET_NAME = "encode-bench"
SYNC_DIR_ENV_VAR = "dropbox_sync_dir"
DEFAULT_HOST = "rag.lan"
DEFAULT_PORT = 8015

# uniform set name -> chunk count (sizes cluster around the target size, see below)
UNIFORM_SET_SPECS: dict[str, int] = {
    "uniform_8": 8,
    "uniform_100": 100,
    "uniform_1000": 1000,
}
# chunks smaller than this are degenerate for benchmarking (e.g. stray punctuation)
MIN_POOL_CHUNK_CHARS = 100
# mixed_8 pieces grow geometrically (1:2:4:8:16:32:64:128) so the largest is ~half the set
MIXED_SIZE_WEIGHTS: list[int] = [1, 2, 4, 8, 16, 32, 64, 128]
PROBE_TEXT = "def hello() -> int:\n    return 1\n"


@dataclass
class PoolChunk:
    text: str
    file: str
    domain: str
    id: str
    chars: int


@dataclass
class BatchResult:
    set_name: str
    batch_size: int
    repeat: int
    batch_index: int
    wall_ms: float
    num_vectors: int
    vector_dim: int


def fixtures_dir() -> Path:
    sync_dir_value = os.environ.get(SYNC_DIR_ENV_VAR)
    if not sync_dir_value:
        raise SystemExit(
            f"env var {SYNC_DIR_ENV_VAR} must point at your sync dir "
            "(benchmark fixtures live there, never hard-code the path)"
        )
    return Path(sync_dir_value) / "ask-openai-research" / "semantic_search" / BENCH_SET_NAME


def repo_root_dir() -> Path:
    git_output = subprocess.run(
        ["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True, check=True
    )
    return Path(git_output.stdout.strip())


def load_chunk_pool(rag_dir: Path) -> list[PoolChunk]:
    pool: list[PoolChunk] = []
    for chunks_path in sorted(rag_dir.glob("*/chunks.json")):
        domain = chunks_path.parent.name
        chunks_by_file: dict[str, list[dict]] = json.loads(chunks_path.read_text())
        for file_path, chunks in chunks_by_file.items():
            for chunk in chunks:
                text: str = chunk["text"]
                pool.append(PoolChunk(
                    text=text,
                    file=file_path,
                    domain=domain,
                    id=chunk["id"],
                    chars=len(text),
                ))
    return pool


def select_chunks_near_target(
    pool: list[PoolChunk], count: int, target_chars: int,
) -> list[PoolChunk]:
    """Pick the `count` chunks whose size is closest to `target_chars`.

    Prefers chunks from distinct files for content diversity. Char length is used as
    the size proxy (tokens track it closely enough for code; the server logs exact
    token counts per batch).
    """
    eligible = [c for c in pool if c.chars >= MIN_POOL_CHUNK_CHARS]
    if len(eligible) < count:
        raise SystemExit(f"only {len(eligible)} chunks >= {MIN_POOL_CHUNK_CHARS} chars, need {count}")

    by_distance_to_target = sorted(eligible, key=lambda c: (abs(c.chars - target_chars), c.chars))

    picked: list[PoolChunk] = []
    picked_files: set[str] = set()
    picked_ids: set[str] = set()
    for chunk in by_distance_to_target:
        if chunk.file in picked_files:
            continue
        picked.append(chunk)
        picked_files.add(chunk.file)
        picked_ids.add(chunk.id)
        if len(picked) == count:
            return picked
    for chunk in by_distance_to_target:
        if chunk.id not in picked_ids:
            picked.append(chunk)
            picked_ids.add(chunk.id)
            if len(picked) == count:
                return picked
    raise AssertionError("unreachable: eligible pool smaller than count")


def make_mixed_chunks_from(uniform_chunks: list[PoolChunk]) -> list[PoolChunk]:
    """Re-slice the SAME content into wildly different sizes with the SAME total size.

    Content is irrelevant for perf measurement, so the uniform set's text is
    concatenated and cut into geometrically growing pieces (1:2:4:...:128).
    """
    joined = "\n\n".join(chunk.text for chunk in uniform_chunks)
    total_chars = len(joined)
    weight_total = sum(MIXED_SIZE_WEIGHTS)
    piece_sizes = [total_chars * weight // weight_total for weight in MIXED_SIZE_WEIGHTS]
    piece_sizes[-1] = total_chars - sum(piece_sizes[:-1])  # last piece absorbs rounding

    mixed_chunks: list[PoolChunk] = []
    position = 0
    for index, piece_size in enumerate(piece_sizes):
        piece = joined[position:position + piece_size]
        position += piece_size
        source_chunk = uniform_chunks[index % len(uniform_chunks)]
        mixed_chunks.append(PoolChunk(
            text=piece,
            file=source_chunk.file,
            domain=source_chunk.domain,
            id=f"mixed_{index}",
            chars=len(piece),
        ))
    return mixed_chunks


def set_stats(set_name: str, chunks: list[PoolChunk]) -> dict:
    char_lengths = [c.chars for c in chunks]
    return {
        "count": len(chunks),
        "chars_min": min(char_lengths),
        "chars_max": max(char_lengths),
        "chars_mean": round(statistics.mean(char_lengths), 1),
        "chars_total": sum(char_lengths),
        "size_ratio_max_over_min": round(max(char_lengths) / max(1, min(char_lengths)), 2),
    }


def make_fixtures(rag_dir: Path, out_dir: Path, target_chars: int | None) -> None:
    pool = load_chunk_pool(rag_dir)
    print(f"chunk pool: {len(pool)} chunks from {rag_dir}")
    if not pool:
        raise SystemExit("no chunks found - index the repo first")

    if target_chars is None:
        target_chars = int(statistics.median(c.chars for c in pool))
        print(f"target chunk size: {target_chars} chars (pool median; override with --target-chars)")

    sets: dict[str, list[PoolChunk]] = {}
    for set_name, count in UNIFORM_SET_SPECS.items():
        sets[set_name] = select_chunks_near_target(pool, count, target_chars)
        print(f"  {set_name}: {set_stats(set_name, sets[set_name])}")
    sets["mixed_8"] = make_mixed_chunks_from(sets["uniform_8"])
    print(f"  mixed_8: {set_stats('mixed_8', sets['mixed_8'])}")

    out_dir.mkdir(parents=True, exist_ok=True)
    manifest: dict[str, dict] = {}
    for set_name, chunks in sets.items():
        set_payload = {"name": set_name, **set_stats(set_name, chunks), "chunks": [asdict(c) for c in chunks]}
        (out_dir / f"{set_name}.json").write_text(json.dumps(set_payload, indent=1))
        manifest[set_name] = set_stats(set_name, chunks)
    (out_dir / "manifest.json").write_text(json.dumps(manifest, indent=2))
    print(f"wrote {len(sets)} fixture sets to {out_dir}")


def load_set(set_name: str) -> list[PoolChunk]:
    set_path = fixtures_dir() / f"{set_name}.json"
    if not set_path.exists():
        raise SystemExit(
            f"missing fixture set {set_path}\n"
            "run: python -m inference.client.bench make-fixtures"
        )
    payload = json.loads(set_path.read_text())
    return [PoolChunk(**chunk) for chunk in payload["chunks"]]


async def encode_batch_timed(
    client: AsyncInferenceClient,
    set_name: str, batch_size: int, repeat: int, batch_index: int,
    texts: list[str],
) -> BatchResult:
    start = time.perf_counter()
    vectors = await client.encode({"texts": texts})
    wall_ms = (time.perf_counter() - start) * 1000

    if vectors is None:
        raise RuntimeError(f"server returned no embeddings for {set_name} batch {batch_index}")
    num_vectors = len(vectors)
    vector_dim = len(vectors[0]) if num_vectors else 0
    if num_vectors != len(texts):
        raise RuntimeError(f"expected {len(texts)} vectors, got {num_vectors}")
    return BatchResult(set_name, batch_size, repeat, batch_index, wall_ms, num_vectors, vector_dim)


async def run_set(
    set_name: str, chunks: list[PoolChunk], batch_size: int, repeat: int,
    host: str, port: int, hotpath_done_between_repeats: bool, connection_mode: str,
) -> list[BatchResult]:
    batch_texts_all = [chunk.text for chunk in chunks]
    stats = set_stats(set_name, chunks)
    num_batches = (len(chunks) + batch_size - 1) // batch_size
    print(f"\n== {set_name}: {len(chunks)} chunks, batch_size={batch_size} "
          f"({num_batches} batches/repeat), repeat={repeat}, connection={connection_mode}, "
          f"chars {stats['chars_min']}..{stats['chars_max']} (ratio {stats['size_ratio_max_over_min']})")

    results: list[BatchResult] = []
    for repeat_number in range(repeat):
        repeat_start = time.perf_counter()
        if connection_mode == "reused":
            # mirrors production: one connection for every batch of the run
            async with AsyncInferenceClient(host=host, port=port) as client:
                for batch_index, batch_start in enumerate(range(0, len(batch_texts_all), batch_size)):
                    batch = batch_texts_all[batch_start:batch_start + batch_size]
                    results.append(await encode_batch_timed(
                        client, set_name, batch_size, repeat_number, batch_index, batch
                    ))
        else:
            # legacy production behavior: new connection per batch
            for batch_index, batch_start in enumerate(range(0, len(batch_texts_all), batch_size)):
                batch = batch_texts_all[batch_start:batch_start + batch_size]
                async with AsyncInferenceClient(host=host, port=port) as client:
                    results.append(await encode_batch_timed(
                        client, set_name, batch_size, repeat_number, batch_index, batch
                    ))
        repeat_wall_ms = (time.perf_counter() - repeat_start) * 1000
        print(f"  repeat {repeat_number}: {repeat_wall_ms:.1f} ms total "
              f"({repeat_wall_ms / len(chunks):.2f} ms/chunk)")
        if hotpath_done_between_repeats:
            async with AsyncInferenceClient(host=host, port=port) as client:
                await client.signal_hotpath_done()
    return results


def report_markdown(all_results: list[BatchResult]) -> None:
    print("\n## Results (wall clock, client-side)\n")
    print("| set | batch_size | repeats | batches | total_ms | mean_ms | median_ms | min_ms | max_ms | ms/chunk | chunks/s |")
    print("|-----|-----------|---------|---------|----------|---------|-----------|--------|--------|----------|----------|")
    groups: dict[tuple[str, int], list[BatchResult]] = {}
    for result in all_results:
        groups.setdefault((result.set_name, result.batch_size), []).append(result)
    for (set_name, batch_size), group in groups.items():
        wall_ms_list = [r.wall_ms for r in group]
        num_chunks = sum(r.num_vectors for r in group)
        total_ms = sum(wall_ms_list)
        repeats = len({r.repeat for r in group})
        print(f"| {set_name} | {batch_size} | {repeats} | {len(group)} | {total_ms:.1f} | "
              f"{statistics.mean(wall_ms_list):.1f} | {statistics.median(wall_ms_list):.1f} | "
              f"{min(wall_ms_list):.1f} | {max(wall_ms_list):.1f} | "
              f"{total_ms / num_chunks:.2f} | {num_chunks / (total_ms / 1000):.1f} |")


async def signal_hotpath_done(host: str, port: int) -> None:
    async with AsyncInferenceClient(host=host, port=port) as client:
        await client.signal_hotpath_done()


async def run_benchmark(
    set_names: list[str], batch_size: int, repeat: int,
    host: str, port: int, hotpath_done_between_repeats: bool, connection_mode: str,
) -> None:
    print(f"bench: host={host}:{port} batch_size={batch_size} repeat={repeat} connection={connection_mode} "
          f"fixtures={fixtures_dir()}")
    all_results: list[BatchResult] = []
    for set_name in set_names:
        chunks = load_set(set_name)
        results = await run_set(
            set_name, chunks, batch_size, repeat, host, port, hotpath_done_between_repeats, connection_mode
        )
        all_results.extend(results)
    report_markdown(all_results)
    if hotpath_done_between_repeats:
        await signal_hotpath_done(host, port)


async def probe_overhead(host: str, port: int, repeat: int) -> None:
    """Quantify fixed per-request overhead: TCP connect vs full encode round trip."""
    tiny_text = PROBE_TEXT

    connect_ms_list: list[float] = []
    for _ in range(repeat):
        start = time.perf_counter()
        reader, writer = await asyncio.open_connection(host=host, port=port, family=socket.AF_INET)
        writer.close()
        await writer.wait_closed()
        connect_ms_list.append((time.perf_counter() - start) * 1000)

    one_ms_list: list[float] = []
    eight_ms_list: list[float] = []
    eight_reused_ms_list: list[float] = []
    for _ in range(repeat):
        start = time.perf_counter()
        async with AsyncInferenceClient(host=host, port=port) as client:
            await client.encode({"texts": [tiny_text]})
        one_ms_list.append((time.perf_counter() - start) * 1000)

        start = time.perf_counter()
        async with AsyncInferenceClient(host=host, port=port) as client:
            await client.encode({"texts": [tiny_text] * 8})
        eight_ms_list.append((time.perf_counter() - start) * 1000)

        # reused connection: one connect, then `repeat` encodes on the same connection
        async with AsyncInferenceClient(host=host, port=port) as client:
            for _ in range(repeat):
                start = time.perf_counter()
                await client.encode({"texts": [tiny_text] * 8})
                eight_reused_ms_list.append((time.perf_counter() - start) * 1000)

    print("## Probe (tiny payloads, isolates fixed overhead)\n")
    print(f"| op | median_ms | mean_ms | min_ms | max_ms |")
    print(f"|----|-----------|---------|--------|--------|")
    for label, samples in [
        ("tcp connect+close", connect_ms_list),
        ("encode 1 tiny chunk", one_ms_list),
        ("encode 8 tiny chunks", eight_ms_list),
        ("encode 8 tiny chunks (reused conn)", eight_reused_ms_list),
    ]:
        print(f"| {label} | {statistics.median(samples):.2f} | {statistics.mean(samples):.2f} | "
              f"{min(samples):.2f} | {max(samples):.2f} |")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    subparsers = parser.add_subparsers(dest="command", required=True)

    fixtures_parser = subparsers.add_parser("make-fixtures", help="carve benchmark sets out of .rag into the sync dir")
    fixtures_parser.add_argument("--rag-dir", type=Path, default=None, help="defaults to <repo root>/.rag")
    fixtures_parser.add_argument("--target-chars", type=int, default=None, help="default: pool median char length")

    def add_run_args(run_parser: argparse.ArgumentParser) -> None:
        run_parser.add_argument("--batch-size", type=int, default=8, help="encode batch size for this bench run (production default is now 512, see embedder.DEFAULT_ENCODE_BATCH_SIZE)")
        run_parser.add_argument("--repeat", type=int, default=3)
        run_parser.add_argument("--host", default=DEFAULT_HOST)
        run_parser.add_argument("--port", type=int, default=DEFAULT_PORT)
        run_parser.add_argument(
            "--connection", choices=["reused", "per-batch"], default="reused",
            help="reused: one connection for the whole run (new production behavior); "
                 "per-batch: new connection per batch (legacy)",
        )
        run_parser.add_argument(
            "--hotpath-done", action="store_true",
            help="signal the server to release caches between repeats (and at the end)",
        )

    run_parser = subparsers.add_parser("run", help="run one fixture set")
    run_parser.add_argument("set_name", choices=[*UNIFORM_SET_SPECS.keys(), "mixed_8"])
    add_run_args(run_parser)

    run_all_parser = subparsers.add_parser("run-all", help="run every fixture set")
    add_run_args(run_all_parser)

    probe_parser = subparsers.add_parser("probe", help="measure fixed per-request overhead")
    probe_parser.add_argument("--repeat", type=int, default=5)
    probe_parser.add_argument("--host", default=DEFAULT_HOST)
    probe_parser.add_argument("--port", type=int, default=DEFAULT_PORT)

    args = parser.parse_args()

    if args.command == "make-fixtures":
        rag_dir = args.rag_dir or (repo_root_dir() / ".rag")
        make_fixtures(rag_dir, fixtures_dir(), args.target_chars)
        return

    if args.command == "probe":
        asyncio.run(probe_overhead(args.host, args.port, args.repeat))
        return

    set_names = [args.set_name] if args.command == "run" else [*UNIFORM_SET_SPECS.keys(), "mixed_8"]
    asyncio.run(run_benchmark(
        set_names, args.batch_size, args.repeat, args.host, args.port, args.hotpath_done, args.connection
    ))


if __name__ == "__main__":
    main()
