import type {
  Message,
  ParsedTrace,
  RecordMetadata,
  ResponseStats,
  ShellTraceJson,
  TraceJson,
  TraceRecord,
} from './types'

function isObject(value: unknown): value is Record<string, unknown> {
  return value != null && typeof value === 'object' && !Array.isArray(value)
}

// * JSONL records (the current trace format)
//
// Each line is a record; only `message` records hold a chat message, and the
// assistant's timings live on the record's `metadata` rather than on the message
// (legacy traces kept them under `last_sse`/`response_message`).
// This mirrors the python viewer's load_jsonl_records + hack_copy_jsonl_record_timings_to_raw_message.
export function recordToMessage(record: TraceRecord): Message | null {
  const message = record.message
  if (!isObject(message) || typeof message.role !== 'string') return null
  if (record.metadata?.restored === true) return { ...message, restored: true } as Message
  if (message.role !== 'assistant') return message as Message

  const metadata: RecordMetadata | null = isObject(record.metadata) ? record.metadata : null
  if (!metadata) return message as Message
  const response = isObject(metadata.response) ? metadata.response : {}

  // Backend is set by the trace writer when known; only default it when absent.
  if (message.backend == null) {
    const backend = response.backend ?? metadata.backend ??
      (response.object === 'response' && response.model_provider === 'openai' ? 'openai' : undefined)
    if (backend != null) message.backend = backend as string
  }
  // Show the model per message: it is handy to see it at a glance and to notice
  // when the server serves a different model than the client asked for.
  const model = response.model ?? response.model_name
  if (model != null) message.model = model as string

  const hasTimingData =
    response.langchain_usage != null ||
    response.token_usage != null ||
    response.usage != null ||
    metadata.usage != null ||
    response.timings != null ||
    response.metrics != null ||
    response.sglext != null
  if (!hasTimingData) return message as Message

  // langchain maps openai's `usage` to `response.token_usage` (and re-derives
  // its own `usage` with renamed fields), so take the original when available.
  const usage = response.token_usage ?? response.usage ?? metadata.usage ?? response.langchain_usage
  if (usage != null) message.usage = usage as ResponseStats['usage']
  if (response.metrics != null) message.metrics = response.metrics as ResponseStats['metrics']
  if (response.sglext != null) message.sglext = response.sglext as ResponseStats['sglext']
  if (response.timings != null) message.timings = response.timings as ResponseStats['timings']
  return message as Message
}

// Model of the first assistant response, matching the python viewer.
export function modelFromRecords(records: TraceRecord[]): string | undefined {
  for (const record of records) {
    if (record.type !== 'message') continue
    const message = record.message
    if (!isObject(message) || message.role !== 'assistant') continue
    const metadata = isObject(record.metadata) ? record.metadata : null
    const response = metadata && isObject(metadata.response) ? metadata.response : null
    if (!response) continue
    const model = response.model ?? response.model_name
    return typeof model === 'string' && model ? model : undefined
  }
  return undefined
}

export interface ReviewRecord extends TraceRecord {
  type: 'review' | 'summary' | 'recap' | 'annotation' | 'critique'
  model?: string
  prompt?: string
  content: string
  author?: string
  created_at?: string
}

export function traceReviews(records: TraceRecord[]): ReviewRecord[] {
  return records.filter((r): r is ReviewRecord => ['review', 'summary', 'recap', 'annotation', 'critique'].includes(r.type) &&
    typeof r.content === 'string' &&
    (r.model === undefined || typeof r.model === 'string') &&
    (r.prompt === undefined || typeof r.prompt === 'string') &&
    (r.author === undefined || typeof r.author === 'string') &&
    (r.created_at === undefined || typeof r.created_at === 'string'))
}

export interface PatchRecord extends TraceRecord {
  type: 'patch'
  title?: string
  patch?: string
  summary?: string
}

export function tracePatches(records: TraceRecord[]): PatchRecord[] {
  return records.filter((r): r is PatchRecord => r.type === 'patch' &&
    (typeof r.patch === 'string' || (r.patch == null && typeof r.summary === 'string')))
}

export function parseJsonlRecords(text: string): ParsedTrace {
  const records: TraceRecord[] = []
  for (const line of text.split('\n')) {
    const isBlankLine = line.trim() === ''
    if (isBlankLine) continue
    const record = JSON.parse(line)
    // A record must be an object carrying a `type`; anything else means the file
    // is not a JSONL trace, so stop and let the caller report it.
    if (!isObject(record) || typeof record.type !== 'string') break
    records.push(record as TraceRecord)
  }

  const messages: Message[] = []
  for (const [index, record] of records.entries()) {
    if (record.type !== 'message') continue
    const message = recordToMessage(record)
    if (!message) continue
    const previous = records[index - 1]
    const completion = previous?.completion
    if (message.role === 'assistant' && !message.restored && previous?.type === 'model_round'
      && previous.turn_id === record.turn_id && isObject(completion) && completion.outcome === 'completed'
      && isObject(completion.client_timing)) {
      const ms = completion.client_timing.elapsed_ms
      if (typeof ms === 'number' && Number.isFinite(ms) && ms >= 0) {
        messages.push({ ...message, wall_ms: ms })
        continue
      }
    }
    messages.push(message)
  }

  return { format: 'jsonl-records', messages, model: modelFromRecords(records), responseStats: null, records }
}

// * Legacy single-document traces
export function parseTraceDocument(document: unknown): ParsedTrace {
  // Bare list of messages (old output.json style traces)
  if (Array.isArray(document)) {
    return { format: 'message-list', messages: document as Message[], model: undefined, responseStats: null, records: [] }
  }

  // Raw server response: { choices: [{ message }], model, usage, timings }
  //   single-shot completions have no conversation of their own, and the server
  //   timings/usage describe that one generation, so hang them off the message.
  if (isObject(document) && Array.isArray(document.choices)) {
    const choice = document.choices[0]
    const message = isObject(choice?.message) ? (choice.message as unknown as Message) : null
    if (message) {
      const stats = message as ResponseStats
      if (document.usage != null) stats.usage = document.usage as ResponseStats['usage']
      if (document.timings != null) stats.timings = document.timings as ResponseStats['timings']
      if (document.metrics != null) stats.metrics = document.metrics as ResponseStats['metrics']
      const model = typeof document.model === 'string' ? document.model : undefined
      if (model != null) stats.model = model
      return { format: 'raw-completion', messages: [message], model, responseStats: null, records: [] }
    }
  }

  // Shell trace format: { messages: [...], response: {...} }
  if (isObject(document) && 'messages' in document) {
    const shellData = document as unknown as ShellTraceJson
    const response = shellData.response
    const model = response?.model_name ?? response?.model
    return {
      format: 'shell-trace',
      messages: shellData.messages ?? [],
      model: typeof model === 'string' ? model : undefined,
      responseStats: null,
      records: []
    }
  }

  const data = (isObject(document) ? document : {}) as unknown as TraceJson
  let messages: Message[] = data.request_body?.messages ?? []
  let format: ParsedTrace['format'] = 'agent-trace'

  // Display a raw completion as a user/assistant pair.
  const rawPrompt = (data.request_body as Record<string, unknown> | undefined)?.prompt
  const rawContent = (document as Record<string, unknown> | null)?.content
  if (rawPrompt) {
    format = 'raw-completion'
    messages = [
      { role: 'user', content: rawPrompt as string },
      { role: 'assistant', content: typeof rawContent === 'string' ? rawContent : '' }
    ]
  }

  if (data.response_message) messages = [...messages, data.response_message]

  const lastSse = data.last_sse
  return {
    format,
    messages,
    model: lastSse?.model,
    responseStats: lastSse ?? null,
    records: []
  }
}

// Detect the format by content rather than by file name: JSONL does not parse
// as a single document, everything else does.
export function parseTraceText(text: string): ParsedTrace {
  const trimmed = text.trim()
  if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
    try {
      return parseTraceDocument(JSON.parse(trimmed))
    } catch {
      // fall through to line-delimited parsing below
    }
  }
  return parseJsonlRecords(text)
}
