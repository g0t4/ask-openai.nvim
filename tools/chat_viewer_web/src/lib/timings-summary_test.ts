import test from 'node:test'
import assert from 'node:assert/strict'
import { timingSummaries } from './timings-summary.ts'

const vllmTurn = (prompt: number, cached: number, completion: number, reasoning: number | null) => ({
  role: 'assistant',
  usage: {
    prompt_tokens: prompt, completion_tokens: completion,
    prompt_tokens_details: { cached_tokens: cached },
    ...(reasoning == null ? {} : { completion_tokens_details: { reasoning_tokens: reasoning } })
  },
  metrics: { time_to_first_token_ms: 200, generation_time_ms: 990 }
})

test('matching columns use uncached input, split output, and summed seconds', () => {
  const first = {
    ...vllmTurn(1000, 800, 100, 60),
    metrics: { ...vllmTurn(0, 0, 0, null).metrics, speculative_decoding: { num_draft_tokens: 120, num_accepted_draft_tokens: 60, mean_acceptance_length: 3 } }
  }
  const second = vllmTurn(1300, 1100, 200, 40)
  const [summary] = timingSummaries([{ role: 'user' }, first, { role: 'assistant', content: 'no stats' }, second])
  // column order mirrors the python viewer: cached, in, out, then the split
  assert.deepEqual(summary.headers, ['cached tokens', 'in tokens', 'out tokens', 'reasoning tokens', 'thinking %', 'final tokens', 'draft', 'mean accept len', 'in duration', 'out duration', '#'])
  assert.equal(summary.rows[0][1], '200 @ ≈1,000.0 tok/s')
  assert.equal(summary.rows[0][3], '60')
  assert.equal(summary.rows[0][6], '60/120 50.0%')
  // message numbers are positions in the trace, not assistant ordinals
  assert.equal(summary.rows[1].at(-1), '#4')
  // vLLM cache deltas never line up, so no MISS is claimed for them
  assert.ok(!summary.rows[1][0].includes('MISS'))
  assert.deepEqual(summary.totals, ['1,900', '400', '300', '100', '33.3%', '200', '', '', '0.40 s', '1.98 s', 'total'])
  assert.ok(!summary.headers.includes('overall output'))
  assert.ok(!summary.headers.includes('TTFT'))
})

test('a single turn gets no totals row', () => {
  const [summary] = timingSummaries([vllmTurn(1000, 800, 100, 60)])
  assert.equal(summary.rows.length, 1)
  assert.deepEqual(summary.totals, [])
})

test('cache MISS is only reported for llama-server', () => {
  const llamaTurn = (cache: number, prompt: number, predicted: number) =>
    ({ role: 'assistant', timings: { cache_n: cache, prompt_n: prompt, predicted_n: predicted, prompt_ms: 100, predicted_ms: 200 } })
  // llama-server expects the next cache to carry prior input (cached + new) + output = 80 + 20 + 10
  const [summary] = timingSummaries([llamaTurn(80, 20, 10), llamaTurn(80, 30, 5)])
  assert.equal(summary.name, 'llama-server')
  assert.ok(!summary.rows[0][0].includes('MISS'))
  assert.ok(summary.rows[1][0].includes('MISS -30'), summary.rows[1][0])
})

test('draft and acceptance columns only appear when a turn reported them', () => {
  const withDraft = timingSummaries([{ ...vllmTurn(100, 0, 20, null), metrics: { speculative_decoding: { num_draft_tokens: 10, num_accepted_draft_tokens: 5 } } }])[0]
  assert.ok(withDraft.headers.includes('draft'))
  assert.ok(withDraft.headers.includes('mean accept len') === false)

  const withoutDraft = timingSummaries([vllmTurn(100, 0, 20, null)])[0]
  assert.ok(!withoutDraft.headers.includes('draft'))
  assert.ok(!withoutDraft.headers.includes('mean accept len'))
})

test('a turn without reasoning leaves the split blank', () => {
  const [summary] = timingSummaries([vllmTurn(1000, 0, 100, 0), vllmTurn(1000, 0, 100, 25)])
  assert.equal(summary.rows[0][3], '')
  assert.equal(summary.rows[0][4], '')
  assert.equal(summary.rows[1][3], '25')
  assert.equal(summary.rows[1][4], '25.0%')
})

test('SGLang stays separate with no invented durations and llama has no reasoning split', () => {
  const messages = [{ role: 'assistant', timings: { cache_n: 80, prompt_n: 20, predicted_n: 10, prompt_ms: 100, predicted_ms: 200 } },
    { role: 'assistant', usage: { prompt_tokens: 100, completion_tokens: 20, reasoning_tokens: 7, prompt_tokens_details: { cached_tokens: 80 } },
      sglext: { spec_tokens_details: { spec_num_correct_drafts: 12, spec_num_proposed_drafts: 18, spec_accept_rate: 2 / 3, spec_accept_length: 8 / 3 } } }]
  const summaries = timingSummaries(messages)
  assert.equal(summaries[0].name, 'llama-server')
  assert.ok(!summaries[0].headers.includes('reasoning tokens'))
  assert.equal(summaries[1].name, 'SGLang')
  assert.equal(summaries[1].rows[0][6], '12/18 66.7%')
  assert.equal(summaries[1].rows[0][8], '—')
  assert.equal(summaries[1].rows[0][9], '—')
  // one SGLang turn: no totals row to total the reasoning split into
  assert.deepEqual(summaries[1].totals, [])
})

test('summary reports unique input vs output and the output split', () => {
  const toolCall = {
    id: 'c1', type: 'function', function: { name: 'run_bash', arguments: 'x'.repeat(36) }
  }
  const [summary] = timingSummaries([
    { role: 'user' },
    {
      ...vllmTurn(1000, 500, 1000, 300),
      tool_calls: [toolCall]
    },
    { ...vllmTurn(1000, 500, 500, 100), tool_calls: [] }
  ])
  // unique in = (1000-500) + (1000-500) = 1,000; out = 1,500
  // out = reasoning 400 + tool calls 11 (44 chars / 4) + content 1,089
  assert.deepEqual(summary.splitLines, [
    'unique in 1,000  ·  out 1,500  ·  out : unique in 1.50× (150% of unique in)',
    'out split: reasoning 400 (27% of out) · tool calls ≈11 (1% of out) · content 1,089 (73% of out)',
    'out ÷ unique in: reasoning 0.40× · tool calls ≈0.01× · content 1.09×'
  ])
})

test('a missing tool_calls field counts as no tool calls', () => {
  const [summary] = timingSummaries([vllmTurn(100, 0, 100, 40)])
  assert.deepEqual(summary.splitLines[1], 'out split: reasoning 40 (40% of out) · tool calls ≈0 (0% of out) · content 60 (60% of out)')
  assert.deepEqual(summary.splitLines[2], 'out ÷ unique in: reasoning 0.40× · tool calls ≈0.00× · content 0.60×')
})
