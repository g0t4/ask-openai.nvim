# Let the agent repair a failed tool call

In [Qwen's patch trace](https://github.com/g0t4/datasets/blob/master/ask_traces/agents/2026-12/2026-12-06_002/1796555458-trace.jsonl), the agent put another file operation after a patch footer. After the call failed, it split the edit into two calls. A repair may need more than one replacement call.

Explore offering the same agent a repair turn after selected failures. Reuse the conversation prefix so the inference server can benefit from prefix caching. Give the agent the diagnostic and let it keep an expected failure or propose a correction. If the correction succeeds, the final conversation could show just the successful call or calls.

For a design session:

- Try a narrow trigger first. Offer repair only when the tool arguments are large and the failure is incidental to the task. A long edit rejected for a misplaced patch delimiter is a candidate. The same rejection during a test of malformed patches is useful evidence. Use past traces to pick a size threshold and compare against ordinary recovery.
- Which failures are safe to retry? A parser rejecting a call before execution is a promising first case. A command that already changed files needs different handling.
- When does the failure carry information worth keeping, such as an intentional probe or a test expected to fail?
- Could we keep the original attempt and its link to the repair in the raw event log while replacing it in the model-facing history and exported conversation? How would tool-call IDs and any sibling calls stay consistent?
- Compare ordinary recovery with a repair turn on the same prefix. Measure task completion, latency, and tokens per completed job, including failed repairs.
