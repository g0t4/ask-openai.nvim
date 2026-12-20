import { test } from 'node:test'
import assert from 'node:assert/strict'
import { parseTraceText, parseJsonlRecords, recordToMessage, tracePatches, traceReviews } from './trace-parse.ts'
import { normalizeStats, formatResponseStats } from './response-stats.ts'
import { timingSummaries } from './timings-summary.ts'

// Mirrors the shape written by the JSONL trace writer: records carry the message
// plus its timings under metadata.response (openai `token_usage` + vLLM `metrics`).
const jsonlTrace = [
  { type: 'version', sequence: 0, version: 1 },
  { type: 'session', sequence: 1, session_id: 'abc', trace_type: 'clanker_mode' },
  { type: 'message', sequence: 2, message: { role: 'system', content: 'you are helpful' }, metadata: {} },
  {
    type: 'message',
    sequence: 3,
    message: { role: 'assistant', content: '', tool_calls: [] },
    metadata: {
      response: {
        model_name: 'inkling-2-mini',
        token_usage: {
          prompt_tokens: 2321,
          completion_tokens: 161,
          total_tokens: 2482,
          prompt_tokens_details: { cached_tokens: 2240 },
          completion_tokens_details: { reasoning_tokens: 38 }
        },
        metrics: {
          time_to_first_token_ms: 73,
          generation_time_ms: 354,
          queue_time_ms: 0.1,
          speculative_decoding: { num_draft_tokens: 203, num_accepted_draft_tokens: 132, mean_acceptance_length: 5.55 }
        }
      }
    }
  },
  { type: 'turn_end', sequence: 4 }
].map(record => JSON.stringify(record)).join('\n')

test('JSONL records become messages with timings copied off the record metadata', () => {
  const parsed = parseTraceText(jsonlTrace)
  assert.equal(parsed.format, 'jsonl-records')
  assert.equal(parsed.model, 'inkling-2-mini')
  assert.deepEqual(parsed.messages.map(message => message.role), ['system', 'assistant'])
  assert.equal(parsed.records.length, 5)

  const assistant = parsed.messages[1]
  assert.equal(assistant.model, 'inkling-2-mini')
  const stats = normalizeStats(assistant)!
  assert.equal(stats.backend, 'vllm')
  assert.equal(stats.prompt, 2321)
  assert.equal(stats.cached, 2240)
  assert.equal(stats.newInput, 81)
  assert.equal(stats.output, 161)
  assert.equal(stats.reasoning, 38)
  assert.equal(stats.proposed, 203)
  assert.equal(stats.accepted, 132)
  assert.ok(formatResponseStats(assistant).some(line => line.includes('TTFT: 73.0 ms')))
})

test('langchain usage field names map onto the openai ones', () => {
  const record = {
    type: 'message',
    message: { role: 'assistant', content: 'hi' },
    metadata: {
      usage: {
        input_tokens: 1519,
        output_tokens: 231,
        input_token_details: { cache_read: 1024 },
        output_token_details: { reasoning: 0 }
      }
    }
  }
  const stats = normalizeStats(recordToMessage(record as any))!
  assert.equal(stats.prompt, 1519)
  assert.equal(stats.output, 231)
  assert.equal(stats.cached, 1024)
  assert.equal(stats.newInput, 495)
  // 0 is a reported count, not a missing one
  assert.equal(stats.reasoning, 0)
})

test('a zero cached count is not treated as missing', () => {
  const record = {
    type: 'message',
    message: { role: 'assistant', content: 'hi' },
    metadata: { response: { token_usage: { prompt_tokens: 10, completion_tokens: 5, prompt_tokens_details: { cached_tokens: 0 } } } }
  }
  const stats = normalizeStats(recordToMessage(record as any))!
  assert.equal(stats.cached, 0)
  assert.equal(stats.newInput, 10)
})

test('records without timing metadata keep their message untouched', () => {
  const record = { type: 'message', message: { role: 'user', content: 'hello' }, metadata: { finished_at: 'now' } }
  const message = recordToMessage(record as any)!
  assert.equal(message.role, 'user')
  assert.equal(normalizeStats(message), null)
})

test('a single JSON document still parses as an agent trace', () => {
  const document = JSON.stringify({
    request_body: { messages: [{ role: 'user', content: 'hi' }] },
    response_message: { role: 'assistant', content: 'there', usage: { prompt_tokens: 3, completion_tokens: 4 } },
    last_sse: { model: 'qwen3' }
  })
  const parsed = parseTraceText(document)
  assert.equal(parsed.format, 'agent-trace')
  assert.equal(parsed.model, 'qwen3')
  assert.deepEqual(parsed.messages.map(message => message.role), ['user', 'assistant'])
  assert.equal(normalizeStats(parsed.messages[1])!.output, 4)
})

test('summary groups records by backend and totals only multi-turn traces', () => {
  const messages = parseJsonlRecords(jsonlTrace).messages
  const [summary] = timingSummaries(messages)
  assert.equal(summary.name, 'vLLM')
  assert.equal(summary.rows.length, 1)
  assert.deepEqual(summary.totals, [])
  assert.ok(summary.headers.includes('draft'))
})

test('JSONL preserves separate SGLang draft reports', () => {
  const message = recordToMessage({
    type: 'message', message: { role: 'assistant', content: 'answer' },
    metadata: { response: {
      timings: { choices: [{ prompt_tokens: 10, completion_tokens: 3 }] },
      sglext: { spec_tokens_details: { spec_num_proposed_drafts: 4, spec_num_correct_drafts: 3 } }
    } }
  })
  assert.equal(normalizeStats(message)!.accepted, 3)
})

test('patches come only from explicit records, preserving whitespace and order', () => {
  const patches = [
    { type: 'patch', title: 'Prediction', patch: '--- a/buffer\n+++ b/buffer\n@@ -1,1 +1,1 @@\n-old\n+  café  \n' },
    { type: 'patch', summary: 'No changes' }
  ]
  assert.deepEqual(tracePatches(parseTraceText(jsonlTrace).records), [])
  const parsed = parseTraceText([jsonlTrace, ...patches.map(record => JSON.stringify(record))].join('\n'))
  assert.deepEqual(tracePatches(parsed.records), patches)
  assert.deepEqual(parsed.messages, parseTraceText(jsonlTrace).messages)
})

test('review notes stay in order outside the conversation', () => {
  const reviews = [
    { type: 'review', author: 'Wes', created_at: '2026-12-20T04:00:00-06:00', content: 'one\ntwo' },
    { type: 'summary', model: 'glimmer', content: 'Summary' },
    { type: 'recap', model: 'glimmer', content: 'Next steps' },
    { type: 'annotation', prompt: 'Why?', model: 'glimmer', content: 'Reasons' },
    { type: 'critique', model: 'glimmer', content: '[]' },
    { type: 'review', content: 'another look' },
  ]
  const parsed = parseTraceText([jsonlTrace, ...reviews.map(r => JSON.stringify(r))].join('\n'))
  assert.deepEqual(traceReviews(parsed.records), reviews)
  assert.deepEqual(parsed.messages, parseTraceText(jsonlTrace).messages)
})

test('restored messages are labeled without rewriting the trace', () => {
  const message = { role: 'user', content: 'earlier' }
  const row = { type: 'message', message, metadata: { restored: true } }
  assert.deepEqual(recordToMessage(row), { ...message, restored: true })
  assert.equal('restored' in row.message, false)
})

test('Responses content blocks and LangChain usage render without a raw JSON dump', async () => {
  const { extractContent } = await import('./types.ts')
  const msg = recordToMessage({
    type: 'message',
    message: { role: 'assistant', content: [{ type: 'text', text: 'Pretty ' }, { type: 'output_text', text: 'good overall.' }] },
    metadata: { response: { object: 'response', model_provider: 'openai',
      langchain_usage: { input_tokens: 1929, output_tokens: 199, input_token_details: { cache_read: 1792 } } } },
  })!
  assert.equal(extractContent(msg), 'Pretty good overall.')
  assert.equal(normalizeStats(msg)?.backend, 'openai')
  assert.equal(normalizeStats(msg)?.cached, 1792)
  assert.equal(extractContent({ role: 'assistant', content: [] }), '')
})

test('wall time belongs to a completed response, excluding tool execution and interrupted calls', () => {
  const round = { type: 'model_round', turn_id: 1, completion: { outcome: 'completed', client_timing: { elapsed_ms: 1250 } } }
  const reply = { type: 'message', turn_id: 1, message: { role: 'assistant', content: 'reply' },
    metadata: { response: { backend: 'openai', usage: { prompt_tokens: 30, completion_tokens: 8 } } } }
  const rows = [round, reply, { type: 'message', message: { role: 'tool', content: 'result' } }, round, reply,
    { ...round, completion: { ...round.completion, outcome: 'error' } }, reply, round, { ...reply, turn_id: 2 }]
  const { messages } = parseJsonlRecords(rows.map(r => JSON.stringify(r)).join('\n'))
  assert.deepEqual(messages.map(m => m.wall_ms), [1250, undefined, 1250, undefined, undefined])
  assert.ok(formatResponseStats(messages[0]).includes('wall: 1.25 s'))
  assert.equal(normalizeStats(messages[0])?.outputRate, undefined)
  const [summary] = timingSummaries(messages.slice(0, 3))
  assert.equal(summary.totals[summary.headers.indexOf('wall')], '2.50 s')
})
