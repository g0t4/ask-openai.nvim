"""Investigation layout for full JSONL traces and incremental raw-message views."""


from math import isfinite


def _response_wall_ms(previous, record):
    # Clanker flushes a completed model_round immediately before its assistant
    # message. Never carry a duration across other records or into a restore.
    if (previous.get("type") != "model_round"
            or previous.get("turn_id") != record.get("turn_id")
            or record["message"].get("role") != "assistant"
            or (record.get("metadata") or {}).get("restored")):
        return None
    completion = previous.get("completion") or {}
    if completion.get("outcome") != "completed":
        return None
    ms = (completion.get("client_timing") or {}).get("elapsed_ms")
    return ms if type(ms) in (int, float) and isfinite(ms) and ms >= 0 else None


def mark_work(records):
    # Automatic investigations have no opening tool. The final summary is
    # already back in the parent. While streaming, follow the request flag.
    ranges = {
        r["begin_sequence"]: r["result_sequence"]
        for r in records
        if r.get("type") == "context_investigation"
        and r.get("projection") == "automatic"
    }
    boundaries = {
        r["sequence"]: r for r in records
        if r.get("type") in ("context_restore", "context_fork") and r.get("message_count")
    }
    automatic = active = False
    end = None
    reset = False
    for index, record in enumerate(records):
        if record.get("type") in ("turn_start", "turn_end", "context_reset", "context_restore", "context_fork"):
            reset = True
            automatic = active = False
            end = None
        if record.get("type") != "message" or "message" not in record:
            continue
        msg = record["message"]
        if index and (ms := _response_wall_ms(records[index - 1], record)) is not None:
            msg = {**msg, "wall_ms": ms}
            record = {**record, "message": msg}
        seq = record.get("sequence")
        meta = record.get("metadata") or {}
        if meta.get("restored"):
            boundary = boundaries.get(meta.get("context_sequence"))
            msg = {**msg, "_restored": True}
            if boundary:
                offset = seq - boundary["sequence"]
                if offset == 1:
                    msg["_restore_start"] = (
                        f"Restored conversation · {boundary.get('title', '')}"
                        if boundary["type"] == "context_restore"
                        else f"Retry context · {boundary.get('source_trace', '')}"
                    )
                if offset == boundary["message_count"]:
                    msg["_restore_end"] = True
            record = {**record, "message": msg}
        if meta.get("automatic") or meta.get("investigating"):
            automatic = True
        if seq in ranges:
            end = ranges[seq]
        if end is not None:
            active = seq != end
            if not active:
                end = None
                automatic = False
        elif automatic and msg.get("role") == "assistant":
            active = bool(msg.get("tool_calls"))
        if active or reset:
            record = {
                **record,
                "message": {**msg, "_investigating": active, "_turn_start": reset},
            }
            reset = False
        yield record


def nested_messages(messages):
    # Match the live display: start after the opening result, finish after
    # the closing result. A rejected boundary must not change indentation.
    active = False
    pending = {}
    for msg in messages:
        if msg.role == "system" or msg.raw.get("_turn_start"):
            active = False
            pending.clear()
        yield active or bool(msg.raw.get("_investigating"))
        if msg.role == "assistant" and len(msg.tool_calls) == 1:
            call = msg.tool_calls[0]
            name = call.get("function", {}).get("name")
            if name in ("begin_investigation", "conclude_investigation"):
                pending[call.get("id")] = name
        elif msg.role == "tool":
            name = pending.pop(msg.tool_call_id, None) or msg.raw.get("name")
            if name not in ("begin_investigation", "conclude_investigation"):
                continue
            if str(msg.content).startswith(
                (
                    "ValueError:",
                    "Call this investigation",
                    "Skipped.",
                    "Tool not executed",
                    "Tool execution interrupted",
                )
            ):
                continue
            active = name == "begin_investigation"
