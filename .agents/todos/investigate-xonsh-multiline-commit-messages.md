---
priority: low
---

# Investigate DeepSeek’s multiline Git commit messages in Xonsh

Revisit the week of December 14, 2026. DeepSeek twice passed literal newlines inside an ordinary double-quoted `git commit -m` argument. Xonsh pointed at `~` and then `$PWD`. The retry changed the path expression and repeated the quoting error. Priority is low because the third attempt succeeded, though it committed only the subject. See messages 75, 77, and 79 (one-based) in the [trace](https://github.com/g0t4/datasets/blob/4431893/ask_traces/clanker_mode/2026-12/2026-12-09_001/2026-12-09_1603.jsonl) and the [review notes](https://github.com/g0t4/datasets/blob/21b02c0/ask_traces/model-observations/2026-12-09-apply-patch.md).

Count distinct commit episodes and failed calls separately by model. Reuse the multiline commit eval to compare current behavior with a targeted hint after the parse error. Check whether the commit succeeds, how many retries it takes, and whether the intended body survives. Include a genuine path error to check whether the hint would mislead.
