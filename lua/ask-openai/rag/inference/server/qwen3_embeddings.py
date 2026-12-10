from dataclasses import dataclass

import sys
import torch
import torch.nn.functional as F
import numpy as np

from torch import Tensor
from transformers import AutoTokenizer, AutoModel

from inference.qwen3.known import get_known_inputs, verify_qwen3_known_embeddings
from inference.server.helpers import auto_device
from logs import Timer, get_logger, logging_fwk_to_console

logger = get_logger(__name__)
enable_memory_logs = '--memory' in sys.argv

if __name__ == '__main__':
    logging_fwk_to_console("INFO")

# FYI! this is designed ONLY for cuda/5090s for socket server (remote embeddings)
#

def dump_device_memory_stats(message: str = ""):
    if not enable_memory_logs:
        return
    message = "" if message == "" else f" - {message}"  # add space

    # FYI https://docs.pytorch.org/docs/stable/torch_cuda_memory.html#torch-cuda-memory

    # TODO check which device is displayed for stats, should I explicitly choose or is current_device sufficient?

    torch.cuda.synchronize()
    allocated = torch.cuda.memory_allocated() / 1e9
    reserved = torch.cuda.memory_reserved() / 1e9
    max_allocated = torch.cuda.max_memory_allocated()
    max_reserved = torch.cuda.max_memory_reserved() / 1e9
    # cached = torch.cuda.memory_cached() / 1e9 # replaced by memory_reserved
    # stats = torch.cuda.memory_stats() # advanced stats
    # summary = torch.cuda.memory_summary() # nice table like nvidia-smi output
    # print(summary)
    # usage = torch.cuda.memory_usage() / 1e9 # usage stats in real time, how many GB read per last 1 second (or other unit of time)
    print(
        f"alloc={allocated:.2f} GB (max {max_allocated/1e9:.2f} GB), " \
        + f"reserv={reserved:.2f} GB (max {max_reserved:.2f} GB)" \
        + message \
    )
    # if reserved > 12:
    #     re-ranker is causing the explosion in cache...
    #     however it also appears to be caching with FIM at least partly?
    #     sending signal hotpath in batch rerank queries now
    #     consider a threshold to clean up here?
    #     OR set use_cache = False entirely for re-ranker
    #     torch.cuda.empty_cache()

dump_device_memory_stats("before embedding model load")

# FYI - warnings... I believe both of these are false positives...
#   reproduce by running inference server on linux and connect with neovim LSP (change a doc and save it) ... during update it will show warning first time
#   FYI your initial known embeddings test cases might cause this to happen before you clear history and so in that case you might not see this warning.. not sure, just a heads up to maybe disable the clear scrollback if having trouble finding this
# TODO - You're using a Qwen2TokenizerFast tokenizer. Please note that with a fast tokenizer, using the `__call__` method is faster than using a method to encode the text followed by a call to the `pad` method to get a padded encoding.
# TODO - .venv/lib/python3.13/site-packages/transformers/tokenization_utils_base.py:2696: UserWarning: `max_length` is ignored when `padding`=`True` and there is no truncation strategy. To pad to max length, use `padding='max_length'`.

def last_token_pool(last_hidden_states: Tensor, attention_mask: Tensor) -> Tensor:
    left_padding = (attention_mask[:, -1].sum() == attention_mask.shape[0])
    if left_padding:
        result = last_hidden_states[:, -1]
        return result
    else:
        raise ValueError("Expected left padding, this code for right padding is carry over from prior example, make sure its correct if you switch to right padding")
        sequence_lengths = attention_mask.sum(dim=1) - 1
        batch_size = last_hidden_states.shape[0]
        return last_hidden_states[torch.arange(batch_size, device=last_hidden_states.device), sequence_lengths]
        # FYI ok to use device here b/c forward pass already placed onto device so keep on that one

# sizes: 0.6B (remember this is big for embeddings), also 4B and 8B
model_path = 'Qwen/Qwen3-Embedding-0.6B'
tokenizer = AutoTokenizer.from_pretrained(model_path, padding_side='left')
dump_device_memory_stats("after tokenizer loaded")

device = auto_device()
if device.type == 'cuda':
    # FYI this block exists largely to set best precision for a given device type
    # TODO would bfloat16 work better on 5090s? IIRC no but I should check again
    model_kwargs = dict(
        torch_dtype=torch.float16,
        attn_implementation="flash_attention_2",  # cuda only
        # only set device_map if using accelerate to shard
        # device_map= {"": "cuda:0"},  # accelerate ONLY (also remove .to(device) below)
    )
else:
    raise ValueError("ONLY setup for CUDA device")

# remove .to(device) if using accelerate
model = AutoModel.from_pretrained(model_path, **model_kwargs).to(device).eval()  # type: ignore

# disable cache altogether
# - cuts peak reserved memory by 50%, and 40% less allocated
# - caching should happen client side by not even requesting a re-embed of the exact same chunk
model.config.use_cache = False
# TODO! model.eval() too?

dump_device_memory_stats("after embedding model loaded")

# logger.debug(f'{model.hf_device_map=}') # only use w/ accelerate
logger.info(f'[red bold] %s', model.device)

torch.cuda.reset_peak_memory_stats()

@dataclass
class EncodeMeta:
    num_sequences: int
    total_tokens: int  # actual tokens across all texts (no padding)
    max_seq_len: int   # longest actual sequence (no padding)
    num_forwards: int  # length-bucketed sub-batch forwards performed

# A single forward has a large FIXED cost (~11ms measured on the 5090-class GPU even for
# trivial batches), so big requests are split into MANY similar-length sub-batches to
# amortize it. Groups keep size ratio <= LENGTH_GROUP_RATIO to minimize padding waste and
# stay within per-forward budgets so one huge request can't blow activation VRAM.
# FYI MAX_TOKENS_PER_FORWARD also guards the single-forward path (see
# _prefer_length_grouping) so no forward ever exceeds the budget, grouped or not.
LENGTH_GROUP_RATIO = 1.25
MAX_SEQUENCES_PER_FORWARD = 64
MAX_TOKENS_PER_FORWARD = 32_768

# Measured estimates (5090-class GPU, shared with other jobs) used ONLY to decide whether
# splitting a request into length groups is worth the extra fixed costs. Re-measure with
# inference/client/bench.py if hardware changes; the decision is a rough comparison, so
# being off by ~2x still picks the right side except near break-even (where either wins).
FIXED_FORWARD_COST_MS = 11.0    # fixed cost of one forward, even for trivial batches
MARGINAL_TOKEN_COST_MS = 0.005  # ~marginal cost per padded token across a batch

def _group_by_similar_length(token_lengths: list[int]) -> list[list[int]]:
    """Group text indices by similar token length, sorted, within per-forward budgets."""
    order = sorted(range(len(token_lengths)), key=lambda i: token_lengths[i])
    groups: list[list[int]] = []
    current: list[int] = []
    for index in order:
        if current:
            group_min_length = token_lengths[current[0]]
            would_exceed_budget = (
                len(current) >= MAX_SEQUENCES_PER_FORWARD
                or token_lengths[index] * (len(current) + 1) > MAX_TOKENS_PER_FORWARD
                or token_lengths[index] > group_min_length * LENGTH_GROUP_RATIO
            )
            if would_exceed_budget:
                groups.append(current)
                current = []
        current.append(index)
    if current:
        groups.append(current)
    return groups

def _left_pad_group(group_token_lengths: list[list[int]], group_attention_masks: list[list[int]]) -> tuple[Tensor, Tensor]:
    """Left-pad a group of variable-length sequences into (input_ids, attention_mask) tensors.

    Left padding matches tokenizer(padding_side='left') so last_token_pool takes [:, -1].
    """
    max_len = max(len(ids) for ids in group_token_lengths)
    pad_id = tokenizer.pad_token_id
    padded_ids = [
        [pad_id] * (max_len - len(ids)) + ids
        for ids in group_token_lengths
    ]
    padded_masks = [
        [0] * (max_len - len(mask)) + mask
        for mask in group_attention_masks
    ]
    return torch.tensor(padded_ids, dtype=torch.long), torch.tensor(padded_masks, dtype=torch.long)

def _prefer_length_grouping(lengths: list[int]) -> bool:
    """Estimate single-padded-forward vs length-grouped-forwards cost; group only if cheaper.

    A fixed ~11ms per forward means small/mixed batches can be FASTER as one padded
    forward (padding waste < extra fixed costs), while big batches win big from grouping.
    """
    if len(lengths) <= 1:
        return False
    # VRAM guard: the single-padded-forward path BYPASSES the per-forward token budget
    # the grouping path enforces, and the cost model below only weighs time, not memory.
    # Never let a single forward's padded total exceed the budget either, or a batch of
    # many long chunks could OOM the GPU (e.g. 512 x ~6000-token chunks = ~3M tokens).
    single_forward_padded_tokens = len(lengths) * max(lengths)
    if single_forward_padded_tokens > MAX_TOKENS_PER_FORWARD:
        return True
    single_forward_estimate = FIXED_FORWARD_COST_MS + len(lengths) * max(lengths) * MARGINAL_TOKEN_COST_MS
    groups = _group_by_similar_length(lengths)
    grouped_estimate = sum(
        FIXED_FORWARD_COST_MS
        + len(group) * max(lengths[i] for i in group) * MARGINAL_TOKEN_COST_MS
        for group in groups
    )
    return grouped_estimate < single_forward_estimate

def encode(input_texts: list[str]) -> tuple[np.ndarray, EncodeMeta, dict[str, float]]:
    """Encode texts to L2-normalized embeddings.

    Returns (norm ndarray [SEQ, DIM] in input order, EncodeMeta, per-phase ms timings).
    Phase timings exist to find where request latency actually goes (see bench.py).

    Requests larger than one forward are split into length-sorted sub-batches (see
    _group_by_similar_length) to amortize the fixed forward cost without padding waste
    or unbounded activation VRAM.
    """
    phase_ms: dict[str, float] = {}
    if not input_texts:
        empty = np.zeros((0, 0), dtype=np.float32)
        return empty, EncodeMeta(0, 0, 0, 0), phase_ms

    with torch.inference_mode():
        with Timer() as tokenize_timer:
            tokenized = tokenizer(
                input_texts,
                padding=False,  # pad per length group below instead of padding everything to the request max
                truncation=True,
                max_length=8192,
            )
        phase_ms["tokenize"] = tokenize_timer.elapsed_ms()

        group_token_lengths: list[list[int]] = tokenized['input_ids']
        group_attention_masks: list[list[int]] = tokenized['attention_mask']
        lengths = [len(ids) for ids in group_token_lengths]
        if _prefer_length_grouping(lengths):
            length_groups = _group_by_similar_length(lengths)
        else:
            # one padded forward for the whole request: padding waste is cheaper than
            # paying the fixed forward cost per length group (see _prefer_length_grouping)
            length_groups = [list(range(len(lengths)))]

        embeddings_by_index: list[np.ndarray | None] = [None] * len(input_texts)
        forward_ms_total = 0.0
        post_ms_total = 0.0
        for group in length_groups:
            with Timer() as forward_timer:
                input_ids_tensor, attention_mask_tensor = _left_pad_group(
                    [group_token_lengths[i] for i in group],
                    [group_attention_masks[i] for i in group],
                )
                input_ids_tensor = input_ids_tensor.to(model.device) # COMMENT OUT if using accelerate
                attention_mask_tensor = attention_mask_tensor.to(model.device)
                outputs = model(input_ids=input_ids_tensor, attention_mask=attention_mask_tensor)
            forward_ms_total += forward_timer.elapsed_ms()

            with Timer() as post_timer:
                group_embeddings = last_token_pool(outputs.last_hidden_state, attention_mask_tensor)
                group_norm: np.ndarray = F.normalize(group_embeddings, p=2, dim=1).cpu().numpy()
            post_ms_total += post_timer.elapsed_ms()

            for position, original_index in enumerate(group):
                embeddings_by_index[original_index] = group_norm[position]

        phase_ms["forward"] = forward_ms_total
        phase_ms["post"] = post_ms_total

    # norm is ndarray (SEQ,EMBEDDING DIMENSION) in ORIGINAL input order
    norm = np.stack(embeddings_by_index)
    meta = EncodeMeta(
        num_sequences=len(input_texts),
        total_tokens=sum(lengths),
        max_seq_len=max(lengths),
        num_forwards=len(length_groups),
    )
    return norm, meta, phase_ms

def test_known_embeddings_in_process():
    from rich import print

    print("TESTING known embeddings from Qwen3 README...")
    input_texts = get_known_inputs()
    embeddings, _, _ = encode(input_texts)
    verify_qwen3_known_embeddings(embeddings, model_path)

if __name__ == "__main__":
    test_known_embeddings_in_process()
