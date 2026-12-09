import test from 'node:test'
import assert from 'node:assert/strict'
import {
  CHARS_PER_TOKEN,
  estimateToolCallTokens,
  ratio,
  splitOutputTokens,
  sumOutputSplits,
  sumUniqueInputTokens,
  toolCallPayloadLength,
  toolCallTokensForMessage
} from './output-split.ts'

const call = (name: string, args: string) =>
  ({ id: 'c1', type: 'function', function: { name, arguments: args } }) as const

test('tool-call estimate counts name and arguments', () => {
  assert.equal(toolCallPayloadLength(call('run_bash', 'x'.repeat(36))), 44)
  assert.equal(estimateToolCallTokens([call('run_bash', 'x'.repeat(36))]), Math.round(44 / CHARS_PER_TOKEN))
})

test('no tool calls is a real zero, not unknown', () => {
  assert.equal(estimateToolCallTokens([]), 0)
  assert.equal(estimateToolCallTokens(undefined), 0)
  assert.equal(toolCallTokensForMessage({ role: 'assistant', content: 'hi' }), 0)
})

test('multiple calls are summed before rounding', () => {
  assert.equal(estimateToolCallTokens([call('a', 'xxx'), call('b', 'yyyyy')]), Math.round(10 / CHARS_PER_TOKEN))
})

test('split leaves content as the remainder', () => {
  const split = splitOutputTokens(1000, 300, 250)
  assert.deepEqual(split, { predicted: 1000, reasoning: 300, toolCalls: 250, content: 450 })
})

test('buckets reconcile with the reported total', () => {
  for (const predicted of [0, 1, 999, 5000]) {
    for (const reasoning of [0, 120]) {
      for (const tools of [0, 37]) {
        if (reasoning + tools > predicted) continue
        const split = splitOutputTokens(predicted, reasoning, tools)
        assert.equal(split.reasoning! + split.toolCalls + split.content!, predicted)
      }
    }
  }
})

test('unreported reasoning stays undefined instead of becoming 0', () => {
  const split = splitOutputTokens(500, undefined, 100)
  assert.equal(split.reasoning, undefined)
  assert.equal(split.content, 400)
})

test('no output total means no split', () => {
  assert.deepEqual(splitOutputTokens(undefined), { predicted: undefined, reasoning: undefined, toolCalls: 0, content: undefined })
})

test('overestimated tools floor content at zero', () => {
  assert.equal(splitOutputTokens(100, undefined, 250).content, 0)
})

test('summing keeps a missing bucket undefined', () => {
  const total = sumOutputSplits([splitOutputTokens(1000, 300, 250), splitOutputTokens(500, undefined, 50)])
  assert.equal(total.reasoning, undefined)
  assert.equal(total.predicted, 1500)
  assert.equal(total.content, 900)
  assert.equal(sumOutputSplits([]).predicted, undefined)
})

test('ratios and unique input sums', () => {
  assert.equal(ratio(250, 1000), 0.25)
  assert.equal(ratio(250, 0), undefined)
  assert.equal(ratio(250, undefined), undefined)
  assert.equal(sumUniqueInputTokens([100, 250, 0]), 350)
  assert.equal(sumUniqueInputTokens([100, undefined]), undefined)
})
