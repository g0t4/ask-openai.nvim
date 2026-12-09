# Let the agent repair a failed tool call

**Prefer ordinary recovery and compaction at the usual boundary.** A warm prefix cache makes it cheap to carry a failed call briefly. Compaction can then retain the successful outcome and drop the failed attempt from the model’s working context. This uses the existing recovery path and may also be faster and cheaper per completed job. That cost and latency advantage is a hypothesis.

Defer targeted repair unless traces show that regenerating large calls repeatedly costs enough to matter. Revisit it if the comparison below shows meaningful savings over ordinary recovery plus compaction at comparable task success.

In [Qwen's patch trace](https://github.com/g0t4/datasets/blob/master/ask_traces/agents/2026-12/2026-12-06_002/1796555458-trace.jsonl), the agent put another file operation after a patch footer. After the call failed, it split the edit into two calls. A repair may need more than one replacement call.

Explore offering the same agent a repair turn after selected failures. Reuse the conversation prefix so the inference server can benefit from prefix caching. Give the agent the diagnostic and let it keep an expected failure or propose a correction. If the correction succeeds, the final conversation could show just the successful call or calls.

For a design session:

- Try a narrow trigger first. Offer repair only when the tool arguments are large and the failure is incidental to the task. A long edit rejected for a misplaced patch delimiter is a candidate. The same rejection during a test of malformed patches is useful evidence. Use past traces to pick a size threshold and compare against ordinary recovery.
- Which failures are safe to retry? A parser rejecting a call before execution is a promising first case. A command that already changed files needs different handling.
- When does the failure carry information worth keeping, such as an intentional probe or a test expected to fail?
- Could we keep the original attempt and its link to the repair in the raw event log while replacing it in the model-facing history and exported conversation? How would tool-call IDs and any sibling calls stay consistent?
- Compare three runs of the same 200-line file addition with a malformed patch header. Let the agent recover normally in the first, compact at the usual boundary after ordinary recovery in the second, and offer a targeted repair in the third. Give each run the same follow-up task so retaining or removing the failed call can affect the result.
- Measure recovery and follow-up separately. A warm prefix cache can make retaining the failed call cheap on the next turn. Regenerating the file still costs output tokens, and rewriting history can break cache reuse from the edit onward. Check file contents and task completion, then compare latency, cached and uncached input tokens, and output tokens per completed job, including compaction and failed repairs.
