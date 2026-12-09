// Where the model spends its output tokens: reasoning vs tool calls vs content.
//
// Backends report one output total (`completion_tokens`) and, for some, a
// `reasoning_tokens` detail. Nothing reports tool-call tokens, so those are
// estimated from the tool-call payload text (tool name + arguments) and content
// becomes whatever is left of the reported total. Mirrors the python viewer's
// `tools/chat_viewer/output_split.py`.

import type { Message, ToolCall } from './types'

// Rough tokenizer-free heuristic used only for the tool-call estimate; the
// content bucket absorbs the error so the total always matches the reported one.
export const CHARS_PER_TOKEN = 4.0

// Trace fields are optional and may be explicitly null, so accept both.
export type MaybeNumber = number | null | undefined

export interface OutputTokenSplit {
  predicted: number | undefined
  reasoning: number | undefined
  toolCalls: number
  content: number | undefined
}

const EMPTY: OutputTokenSplit = { predicted: undefined, reasoning: undefined, toolCalls: 0, content: undefined }

const textLength = (value: unknown): number =>
  value == null ? 0 : typeof value === 'string' ? value.length : JSON.stringify(value).length

/** Characters the model emitted to invoke a tool: its name plus its arguments. */
export function toolCallPayloadLength(toolCall: ToolCall): number {
  const fn = toolCall?.function ?? ({} as ToolCall['function'])
  return (fn.name ?? '').length + textLength(fn.arguments)
}

/** Estimated output tokens spent on tool calls; an empty list is a real 0. */
export function estimateToolCallTokens(toolCalls: ToolCall[] | undefined): number {
  const characters = (toolCalls ?? []).reduce((sum, call) => sum + toolCallPayloadLength(call), 0)
  return Math.round(characters / CHARS_PER_TOKEN)
}

/**
 * Tool-call tokens for an assistant message. The nvim harness always records
 * `tool_calls` on assistant messages (empty when the model invoked nothing), so
 * a missing field means no tool calls.
 */
export function toolCallTokensForMessage(message: Message): number {
  return estimateToolCallTokens(message.tool_calls)
}

/**
 * Split a reported output total into reasoning, tool calls and content. Content
 * is the remainder, floored at 0 when the tool-call estimate overshoots.
 * `reasoning` stays undefined when the backend did not report it — a fabricated
 * 0 would move the other buckets' shares around.
 */
export function splitOutputTokens(
  predicted: MaybeNumber,
  reasoning: MaybeNumber = null,
  toolCalls = 0
): OutputTokenSplit {
  if (predicted == null) return { ...EMPTY }
  return {
    predicted,
    reasoning: reasoning ?? undefined,
    toolCalls,
    content: Math.max(0, predicted - (reasoning ?? 0) - toolCalls)
  }
}

const sumKnown = (values: MaybeNumber[]): number | undefined =>
  values.every(value => value != null) ? values.reduce<number>((sum, value) => sum + value!, 0) : undefined

/** Add splits across turns; any bucket is undefined if some turn lacks it. */
export function sumOutputSplits(splits: OutputTokenSplit[]): OutputTokenSplit {
  if (!splits.length) return { ...EMPTY }
  return {
    predicted: sumKnown(splits.map(s => s.predicted)),
    reasoning: sumKnown(splits.map(s => s.reasoning)),
    toolCalls: splits.reduce((sum, s) => sum + s.toolCalls, 0),
    content: sumKnown(splits.map(s => s.content))
  }
}

/** `numerator` as a multiple of `denominator`; undefined when not computable. */
export function ratio(numerator: MaybeNumber, denominator: MaybeNumber): number | undefined {
  if (numerator == null || denominator == null || denominator === 0) return undefined
  return numerator / denominator
}

/**
 * Total prompt tokens the model had to process this turn (prompt minus cached).
 * Cache hits are excluded on purpose: they were produced earlier and cost
 * nothing now, so only new tokens are compared against output.
 */
export function sumUniqueInputTokens(values: MaybeNumber[]): number | undefined {
  return sumKnown(values)
}
