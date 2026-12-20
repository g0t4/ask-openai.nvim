"""Choose a reviewer locally and hide attribution from its evidence."""

import json
import re
from pathlib import Path

from wes.ai.profiles import GLIMMER, LOCAL_PROFILES

PROMPT = """Independently review the assistant's work against the user's actual goals.
Try to disprove important claims. Check tool results, constraints, missed edge cases and
whether the evidence supports the reported outcome. Give credit for a specific decision
or technique worth repeating when the transcript shows why it helped.
Report only material, actionable observations. For each, point to concrete evidence,
explain the impact, and say what to change or keep. Use concise bullets. No quotas,
generic praise, forced balance or speculative faults. Don't penalize an earlier mistake
as unresolved if it was fixed. Do not guess who did the work or claim to have run checks.
Positive feedback alone, criticism alone, and no feedback are equally desirable.
If nothing stands out, reply with [] alone. That is a complete, successful review."""


def source_models(path: Path) -> set[str]:
    names = set()
    with path.open(encoding="utf-8") as file:
        for line in file:
            if not line.strip():
                continue
            record = json.loads(line)
            if record.get("type") == "message" and record["message"].get("role") == "assistant":
                response = (record.get("metadata") or {}).get("response") or {}
                name = response.get("model") or response.get("model_name") or record["message"].get("model")
            elif record.get("type") == "turn_start":
                name = (record.get("profile_settings") or {}).get("model")
            else:
                continue
            if isinstance(name, str) and name:
                names.add(name)
    return names


def reviewer(names: set[str]) -> str:
    if len(names) == 1:
        name = next(iter(names))
        for profile in LOCAL_PROFILES.values():
            if profile.model == name or profile.name == name:
                return profile.name
    return GLIMMER.name


def blind(records: list[dict], names: set[str]) -> list[dict]:
    # Also mask other model names so the one hidden name doesn't signal the author.
    # Keep labels stable within a review so comparisons can still be followed.
    aliases = {name for name in names if name.strip()}
    aliases.update(p.model for p in LOCAL_PROFILES.values() if p.model)
    exact = "|".join(re.escape(name) for name in sorted(aliases, key=len, reverse=True))
    pattern = re.compile(
        rf"(?<![a-z0-9])(?:{exact}|(?:muse|glimmer|qwen|deepseek|inkling|claude|codex|gemma|"
        r"chatgpt[a-z]*|gpt|gemini|llama|glm|opus|sonnet|haiku)(?:[0-9][a-z0-9.-]*|[-.][a-z0-9.-]+)?|meta[- ](?:ai|models)|"
        r"openai|anthropic)(?:(?-i:[A-Z])[a-z0-9]*)?(?![a-z0-9])", re.IGNORECASE)
    labels = {}

    def mask(match):
        return labels.setdefault(match[0].casefold(), f"[model {len(labels) + 1}]")

    def redact(value):
        if isinstance(value, str):
            return pattern.sub(mask, value)
        if isinstance(value, list):
            return [redact(v) for v in value]
        if isinstance(value, dict):
            return {k: redact(v) for k, v in value.items()}
        return value

    evidence = []
    for record in records:
        if record["type"] == "message":
            message = record["message"].copy()
            if message.get("role") != "tool":
                message.pop("name", None)
            evidence.append({"type": "message", "message": message})
        elif record["type"] == "patch":
            evidence.append({k: record[k] for k in ("type", "patch", "summary") if k in record})
    return redact(evidence)
