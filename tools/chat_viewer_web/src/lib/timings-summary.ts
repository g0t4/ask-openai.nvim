import type { Message } from './types'
import { flatTimingBackends, normalizeStats, humanizeInt, humanizeFloat } from './response-stats.ts'
import { ratio, splitOutputTokens, sumOutputSplits, sumUniqueInputTokens, toolCallTokensForMessage } from './output-split.ts'

const count = (n?: number | null) => n == null ? '—' : humanizeInt(n)
const seconds = (n?: number | null) => n == null ? '—' : `${(n / 1000).toFixed(2)} s`
const sumKnown = (values: (number | null | undefined)[]) => values.every(n => n != null) ? values.reduce<number>((sum, n) => sum + n!, 0) : undefined

// Column groups mirror the python viewer: the input side reads as one hue, the
// output side as another, and the reasoning/draft detail recedes behind them.
export type ColumnTint = 'in' | 'out' | 'dim' | null

interface Column {
  label: string
  tint: ColumnTint
}

export function timingSummaries(messages: Message[]) {
  const groups = new Map<string, { ordinal: number; message: Message; stats: NonNullable<ReturnType<typeof normalizeStats>> }[]>()
  // Numbering matches the python viewer: the message's position in the trace,
  // not just among the assistant turns that happen to carry timings.
  for (const [index, message] of messages.entries()) {
    if (message.role !== 'assistant') continue
    const stats = normalizeStats(message)
    if (!stats) continue
    const ordinal = index + 1
    if (!groups.has(stats.backend)) groups.set(stats.backend, [])
    groups.get(stats.backend)!.push({ ordinal, message, stats })
  }
  return [...groups].map(([backend, entries]) => {
    const split = backend !== 'llama-server'
    // Draft and acceptance detail only earns a column when some turn reported it
    const showDraft = entries.some(({ stats: s }) => s.proposed != null)
    const showMeanAccept = entries.some(({ stats: s }) => s.meanAccept != null)

    // Column order matches build_timings_summary in the python viewer
    const columns: Column[] = [
      { label: 'cached tokens', tint: 'in' },
      { label: 'in tokens', tint: 'in' },
      { label: 'out tokens', tint: 'out' }
    ]
    if (split) columns.push({ label: 'reasoning tokens', tint: 'dim' }, { label: 'thinking %', tint: 'dim' }, { label: 'final tokens', tint: 'dim' })
    if (showDraft) columns.push({ label: 'draft', tint: 'dim' })
    if (showMeanAccept) columns.push({ label: 'mean accept len', tint: 'dim' })
    const showPhases = backend !== 'openai'
    const showWall = entries.some(({ message }) => message.wall_ms != null)
    if (showPhases) columns.push({ label: 'in duration', tint: 'in' }, { label: 'out duration', tint: 'out' })
    if (showWall) columns.push({ label: 'wall', tint: null })
    columns.push({ label: '#', tint: null })

    const tokenRate = (n?: number | null, rate?: number | null) => count(n) + (n != null && rate != null && rate > 0 ? ` @ ${flatTimingBackends.includes(backend) ? '' : '≈'}${humanizeFloat(rate)} tok/s` : '')
    const reasoning = entries.map(({ stats: s }) => s.reasoning != null && s.output != null && s.reasoning >= 0 && s.reasoning <= s.output ? s.reasoning : undefined)
    const finals = entries.map(({ stats: s }, i) => reasoning[i] != null && s.output != null ? s.output - reasoning[i]! : undefined)
    // A turn with no reasoning leaves the split blank rather than shouting a 0
    const reasoningCell = (n?: number | null) => n == null || n === 0 ? '' : count(n)
    const percentage = (reasoning?: number | null, output?: number | null) => reasoning != null && reasoning > 0 && output != null && output > 0 ? `${humanizeFloat(reasoning / output * 100)}%` : ''

    const rows = entries.map(({ ordinal, message, stats: s }, i) => {
      let cached = count(s.cached)
      if (s.cached != null && s.totalInput != null && s.totalInput > 0) cached += `\n${humanizeFloat(s.cached / s.totalInput * 100)}% hit`
      // Cache continuity only lines up for llama-server; elsewhere the expected/actual
      // delta is almost never aligned, so a MISS on every row says nothing.
      // No news is good news: only report misses, never the "ok" rows.
      if (backend === 'llama-server') {
        const previous = i > 0 ? entries[i - 1].stats : null
        if (previous?.cached != null && previous.totalInput != null && previous.output != null && s.cached != null) {
          const delta = s.cached - previous.totalInput - previous.output
          if (Math.abs(delta) > 1) cached += `\nMISS ${delta >= 0 ? '+' : ''}${humanizeInt(delta)}`
        }
      }
      const acceptance = s.acceptanceRate != null ? s.acceptanceRate * 100 : s.accepted != null && s.proposed ? s.accepted / s.proposed * 100 : undefined
      const draft = s.proposed != null ? `${count(s.accepted)}/${count(s.proposed)}${acceptance != null ? ` ${humanizeFloat(acceptance)}%` : ''}` : '—'
      const cells = [cached, tokenRate(s.newInput, s.inputRate), tokenRate(s.output, s.outputRate)]
      if (split) cells.push(reasoningCell(reasoning[i]), percentage(reasoning[i], s.output), count(finals[i]))
      if (showDraft) cells.push(draft)
      if (showMeanAccept) cells.push(s.meanAccept == null ? '—' : s.meanAccept.toFixed(2))
      if (showPhases) cells.push(seconds(s.inputMs), seconds(s.outputMs))
      if (showWall) cells.push(seconds(message.wall_ms))
      cells.push(`#${ordinal}`)
      return cells
    })

    const output = sumKnown(entries.map(({ stats: s }) => s.output))

    // Where the tokens went: unique input vs output, and the output split.
    // "Unique input" is the prompt the model had to process (prompt minus cached).
    const outputSplit = sumOutputSplits(entries.map(({ message, stats: s }) =>
      splitOutputTokens(s.output, s.reasoning, toolCallTokensForMessage(message))))
    const uniqueIn = sumUniqueInputTokens(entries.map(({ stats: s }) => s.newInput))
    const outTotal = outputSplit.predicted
    const outRatio = ratio(outTotal, uniqueIn)
    const ratioText = (value: number | undefined, estimated = false) =>
      value == null ? '—' : `${estimated ? '≈' : ''}${value.toFixed(2)}×`
    const shareText = (value: number | undefined, estimated = false) => {
      if (value == null) return '—'
      const approx = estimated ? '≈' : ''
      if (!outTotal) return `${approx}${count(value)}`
      return `${approx}${count(value)} (${(value / outTotal * 100).toFixed(0)}% of out)`
    }
    // Tool-call tokens are always the text heuristic; everything else is reported.
    const buckets: [string, number | undefined, boolean][] = [
      ['reasoning', outputSplit.reasoning, false],
      ['tool calls', outputSplit.toolCalls, true],
      ['content', outputSplit.content, false]
    ]
    const splitLines = [
      `unique in ${count(uniqueIn)}  ·  out ${count(outTotal)}  ·  out : unique in ${ratioText(outRatio)}${outRatio == null ? '' : ` (${(outRatio * 100).toFixed(0)}% of unique in)`}`,
      `out split: ${buckets.map(([name, value, estimated]) => `${name} ${shareText(value, estimated)}`).join(' · ')}`,
      `out ÷ unique in: ${buckets.map(([name, value, estimated]) => `${name} ${ratioText(ratio(value, uniqueIn), estimated)}`).join(' · ')}`
    ]

    const totalReasoning = sumKnown(reasoning)
    const totals: string[] = []
    // A single turn needs no totals row: the row above already is the total
    if (entries.length > 1) {
      totals.push(
        count(sumKnown(entries.map(({ stats: s }) => s.cached))),
        count(sumKnown(entries.map(({ stats: s }) => s.newInput))),
        count(output))
      if (split) totals.push(reasoningCell(totalReasoning), percentage(totalReasoning, output), count(sumKnown(finals)))
      if (showDraft) totals.push('')
      if (showMeanAccept) totals.push('')
      if (showPhases) totals.push(
        seconds(sumKnown(entries.map(({ stats: s }) => s.inputMs))),
        seconds(sumKnown(entries.map(({ stats: s }) => s.outputMs))))
      if (showWall) totals.push(seconds(sumKnown(entries.map(({ message }) => message.wall_ms))))
      totals.push('total')
    }

    return {
      backend,
      name: backend === 'vllm' ? 'vLLM' : backend === 'sglang' ? 'SGLang' : backend,
      headers: columns.map(column => column.label),
      tints: columns.map(column => column.tint),
      rows,
      totals,
      splitLines
    }
  })
}
