#
# z rag
# time python3 -m lsp.notes.hosted.sockets.server

print('imports starting...')

import asyncio
import logging
import rich
import signal
import socket
import sys
from pathlib import Path

from inference.server import qwen3_embeddings

qwen3_embeddings.dump_device_memory_stats("before rerank")
from inference.server import qwen3_rerank

qwen3_embeddings.dump_device_memory_stats("after rerank")

from logs import Timer, get_logger, logging_fwk_to_console, print_code
from inference.comms import recv_len_then_msg_async, send_len_then_msg_async

print('imports done')

# * command line args
verbose = "--verbose" in sys.argv or "--debug" in sys.argv
info = "--info" in sys.argv

level = logging.DEBUG if verbose else (logging.INFO if info else logging.WARNING)
logging_fwk_to_console(level)
logger = get_logger(__name__)

token_count_since_restart: int = 0  # cumulative tokens processed during this run
LIFETIME_TOKEN_COUNT_FILE = Path(__file__).with_name("lifetime_token_counter.txt")

def _dump_lifetime():
    # * let it error
    # right now the file should always exist so let that kill it too
    # I can touch it if need be, I want this file to not be screwed up
    # PRN maybe I should just store token count and timestamp of restart... that way I don't need to think about totaling and can just append?
    lifetime_total = int(LIFETIME_TOKEN_COUNT_FILE.read_text().strip())
    rich.print(f"[magenta]LIFETIME tokens processed: {lifetime_total:,}[/]")

_dump_lifetime()

def _persist_lifetime_token_count() -> None:
    # * let it error
    previous_lifetime = int(LIFETIME_TOKEN_COUNT_FILE.read_text().strip())
    new_lifetime = previous_lifetime + token_count_since_restart
    LIFETIME_TOKEN_COUNT_FILE.write_text(str(new_lifetime))
    rich.print(f"[magenta]NEW LIFETIME tokens processed: {new_lifetime:,}[/]")

def clear_iterm_scrollback():
    clear_iterm_scrollback = "\x1b]1337;ClearScrollback\a"
    print(clear_iterm_scrollback)

def colorful_ms(ms: float) -> str:
    if ms < 20:
        color = "green"
    elif ms > 100:
        color = "red"
    else:
        color = "yellow"
    return f"[{color}]{ms:.2f} ms[/]"

def log_phase_breakdown(phase_ms: dict[str, float], total_ms: float) -> None:
    """One line per request showing where request time actually goes (see inference/client/bench.py)."""
    parts = " ".join(f"{name}={value:.2f}" for name, value in phase_ms.items())
    # plain print (no rich): this line is machine-parsed from the journal, so it must not
    # wrap at console width, and rich.print here does not accept soft_wrap
    print(f"phases(ms): {parts} total={total_ms:.2f}")

def dump_token_details(input_texts):
    if not logger.isEnabledFor(logging.DEBUG):
        return

    # PRN async for log delays?

    total_actual_tokens = 0
    biggest = 0
    for t in input_texts:
        current = len(t)
        total_actual_tokens += current
        if current > biggest:
            biggest = current
            print_code(f"  {current}: {t}")  # NEVER print code with rich's print function (b/c it might have markup in it! [/] owns me every time!)

    avg_tokens = total_actual_tokens / len(input_texts)
    rich.print(f"  avg_tokens={avg_tokens:.2f} longest={biggest}")

    # PRN move this into encoder logic and validate the numbers using attention mask
    wasted_tokens_percent = 100 * (biggest - avg_tokens) / biggest
    rich.print(f"  wasted_tokens={wasted_tokens_percent:.2f}%")

    # if logger.isEnabledFor(logging.DEBUG):
    #     logger.debug(f"  input_ids={...}")

def enable_keepalive(writer: asyncio.StreamWriter):
    # for py3.12 and older, keep alive must be set on socket level
    sock = writer.get_extra_info("socket")
    if sock is None:
        raise Exception("Failed to get socket to set keep alive, aborting")

    sock.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
    # FYI socket options: https://www.man7.org/linux/man-pages/man7/socket.7.html

    try:
        # TODO research what values I should use here... mostly suggested to me and not yet vetted
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPIDLE, 30)
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPINTVL, 10)
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPCNT, 3)
    except AttributeError as e:
        logger.warning(f"Failed to set KEEP ALIVE socket options, will try to set on transport level {e}")

async def disconnect(writer):
    writer.close()
    await writer.wait_closed()

async def hotpath_done():
    # FYI put notes in todos.md

    # await asyncio.sleep(3) # test if client blocked

    import torch
    import gc

    rich.print("[yellow bold]hotpath done - clearing caches...")
    qwen3_embeddings.dump_device_memory_stats("before hotpath_done")

    torch.cuda.empty_cache()
    gc.collect()
    torch.cuda.reset_peak_memory_stats()

    qwen3_embeddings.dump_device_memory_stats("after hotpath_done")

async def on_client_connected(reader: asyncio.StreamReader, writer: asyncio.StreamWriter):
    logger.info("client connected")
    # FYI connection is long-lived now: client may send several requests (batches) on it,
    # server answers each and loops back to recv until the client closes (EOF)

    enable_keepalive(writer)

    global token_count_since_restart
    try:
        while True:
            # TODO pass timeout values to read/drain?
            try:
                with Timer() as recv_timer:
                    request = await recv_len_then_msg_async(reader)
            except (asyncio.IncompleteReadError, ConnectionError):
                # client closed the connection (normal end of a reused-connection session)
                logger.info("client disconnected")
                return
            if request is None:
                logger.warning("empty request, disconnecting")
                return await disconnect(writer)

            request_type = request['type']
            phase_ms: dict[str, float] = {"recv": recv_timer.elapsed_ms()}

            def after_send():
                pass

            with Timer() as encode_timer:
                # PRN split out this section to a socket agnostic dispatcher
                # TODO handle OutOfMemoryError: CUDA out of memory. Tried to allocate 4.1 GiB... (replicate and make sure warning gets to LSP client so it shows in neovim)
                #   add error message to response
                if request_type == 'embed':
                    texts = request['texts']
                    # PRN async encode?... really all I want async for is in the LSP to cancel pending buf_requests... this server side was just practice for asyncifying socket
                    embeddings, meta, encode_phase_ms = qwen3_embeddings.encode(texts)
                    phase_ms.update(encode_phase_ms)
                    token_count_since_restart += meta.total_tokens
                    with Timer() as serialize_timer:
                        response = {'embeddings': embeddings.tolist()}
                    phase_ms["serialize"] = serialize_timer.elapsed_ms()

                    def after_send():
                        rich.print(f"[blue]embedded {meta.num_sequences} sequences (max {meta.max_seq_len} tokens, {meta.num_forwards} forwards) in {colorful_ms(operation_elapsed_ms)} ms")
                        dump_token_details(texts)
                        qwen3_embeddings.dump_device_memory_stats()

                elif request_type == 'rerank':
                    instruct: str = request['instruct']
                    query: str = request['query']
                    docs: list[str] = request['docs']
                    # PRN async rerank?
                    scores, input_ids = qwen3_rerank.rerank(instruct, query, docs)
                    token_count_since_restart += sum(len(seq) for seq in input_ids)
                    response = {'scores': scores}

                    def after_send():
                        num_docs = len(docs)
                        num_tokens = len(input_ids[0])
                        rich.print(f"[blue]re-ranked {num_docs} docs of {num_tokens=} tokens in {colorful_ms(operation_elapsed_ms)} ms")
                        qwen3_embeddings.dump_device_memory_stats()  # FYI shows for devices (not model specific), so assuming I am hitting the same current_device then I should be fine to cover everything

                elif request_type == "hotpath_done":
                    # no response
                    await disconnect(writer)
                    await hotpath_done()  # TODO is this blocking client still?
                    return

                else:
                    logger.error(f'unsupported {request_type=}')
                    return await disconnect(writer)

                # PRN combine encode and rerank! do batches of both! and can abort between too

            operation_elapsed_ms = encode_timer.elapsed_ms()

            with Timer() as send_timer:
                await send_len_then_msg_async(writer, response)
            phase_ms["send"] = send_timer.elapsed_ms()

            log_phase_breakdown(phase_ms, operation_elapsed_ms + phase_ms["send"])
            after_send()
            # loop back to recv: client can keep sending batches on this connection
    finally:
        await disconnect(writer)

async def main():

    logger.info('testing known embeddings in-process before server start...')
    qwen3_embeddings.test_known_embeddings_in_process()

    print('starting server socket')
    server = await asyncio.start_server(
        on_client_connected,
        host="0.0.0.0",
        port=8015,
        family=socket.AF_INET,

        # set REUSEADDR so TIME-WAIT ports don't block restarting server, else wait upwards of a minute
        reuse_address=True,  # default=True on *nix
        # reuse_port=True ... default=false, use this for load balancing though batching is gonna be a first fix for parallelism

        # py 3.13 has new arg but how about just set it socket level so you don't have to change if you change py version?
        # keep_alive=True  # since connections are long-lived from LSP, this can help with zombie client connections (close them down when heartbeat fails)
        #   will help when I move to long-lived connections across requests where it's not just one request/response per connection
    )

    if not qwen3_embeddings.enable_memory_logs:
        clear_iterm_scrollback()

    addrs = ', '.join(str(sock.getsockname()) for sock in server.sockets)
    rich.print(f"[green bold]Server ready on {addrs}...")

    loop = asyncio.get_running_loop()
    stop = asyncio.Event()

    def graceful_stop(message):
        rich.print("[red bold] " + message + "\n  Shutting down server...")
        stop.set()
        _persist_lifetime_token_count()

    # adding signal handler via loop means the handler can interact with the event loop (unlike using signal.signal())
    loop.add_signal_handler(signal.SIGINT, graceful_stop, f"received signal SIGINT - Ctrl-C")
    loop.add_signal_handler(signal.SIGTERM, graceful_stop, f"received signal SIGTERM")

    async with server:
        await stop.wait()

        # PRN cancel/close open connections to shutdown.. with short lived, connection per request, this is not as important
        # PRN does async context manager call close when leaving the "async with" block?
        server.close()
        await server.wait_closed()

if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        pass  # extra guard
