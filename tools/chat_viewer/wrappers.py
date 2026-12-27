from __future__ import annotations

import json
from typing import Any


def pop(mapping, key: str, default=None):
    """
    Safe version of `dict.pop` that doesn't throw if the key is not present
    think `pop(key) + get(key)` combined
    """
    value = mapping.get(key, default)
    if key in mapping:
        del mapping[key]
    return value


class ToolCallRequest:
    """Parsed view of a tool call request.

    Especially useful to avoid parsing tool call arguments repeatedly/inconsistently.
    Supports fan out of custom tool call handlers without the headache.

    Expects the request dict to look like
    ``{"function": {"name": str, "arguments": str | dict}}``; the name and raw
    arguments are extracted here so callers don't have to dig into the dict.
    """

    def __init__(self, raw_request: dict[str, Any] | None):
        # FYI if we had other formats to load from, i.e. yaml, we could add those here too
        # avoid blowing up if something is amiss or the wrong type
        #
        self.raw_request: dict | None = raw_request
        #
        # * function/name
        function = raw_request.get("function") if isinstance(raw_request, dict) else None
        function = function if isinstance(function, dict) else {}
        self.func_name = function.get("name")
        #
        self.rationale: str | None = None
        self._decode_error: Exception | None = None
        #
        # * raw arguments (usually a string)
        raw = function.get("arguments")
        self.raw_arguments = raw
        #
        # * parsed arguments
        self.arguments: dict[str, Any] | None = None  # PRN add other types? (list/number/boolean?)
        if isinstance(raw, dict):
            # again, be forgiving if raw is not expected string value
            self.arguments = raw
        elif isinstance(raw, str):
            # when raw is a JSON string, then load it
            # and be forgiving... track the error but don't spam because some consumers might not care
            try:
                parsed = json.loads(raw)
                self.arguments = parsed
                #
                # for now don't both to check value after parsing
                # but, we could log if it is not a dict
                # though I would imagine list would be fine too depending on the tool
                # if not isinstance(parsed, dict):
                #    ?
                # also could be a number => allow for now
                # PRN add tests if I need to ensure this is allowed
                # FYI IIRC there was a case where parsing the args (or maybe was result) as JSON was an issue... if you find it, document and test it
            except (json.JSONDecodeError, ValueError) as err:
                self._decode_error = err
        if self.arguments is None:
            return
        # rationale is displayed separately by add_tool_call_request, so remove it from the args helpers see
        if isinstance(self.arguments, dict):
            self.rationale = pop(self.arguments, "rationale")
        # PRN if there are other common fields for rationale, include them here
        #   might also be helpful to have the ability for tool calls to override how this is parsed out and not be universal across tools...

    def add_parse_error(self, child: TreeWrapper):
        if self._decode_error is not None:
            return child.add_error("Failed parsing arguments", self._decode_error, self.raw_arguments)
        # valid JSON that wasn't an object, or missing arguments
        if self.raw_arguments is None:
            return child.add_with_markup("[red]missing arguments[/]")
        return child.add(self.raw_arguments)


class ToolCallResult:
    """Parsed view of a tool call result.

    Mirrors ToolCallRequest: the raw content is kept, and if it looks like a
    JSON string it is parsed in a forgiving way. Failures to decode are
    captured in ``_decode_error`` rather than raised or logged, so consumers
    that care can inspect it and consumers that don't don't need to handle it.
    """

    def __init__(self, raw_content: Any):
        self.raw_content: Any = raw_content
        self.parsed_content: Any = None
        self._decode_error: Exception | None = None
        #
        # * parse raw content as JSON if it is a string; non-string content is kept as-is
        if isinstance(raw_content, str):
            try:
                self.parsed_content = json.loads(raw_content)
            except (json.JSONDecodeError, ValueError) as err:
                self._decode_error = err
        elif raw_content is not None:
            self.parsed_content = raw_content
