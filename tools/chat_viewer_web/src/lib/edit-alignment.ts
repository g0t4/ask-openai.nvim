// Port of tools/chat_viewer/edit_prediction.py (itself a port of
// lua/ask-openai/predictions/edit_alignment.lua) so both viewers show the same
// edit the plugin would apply.
//
// Edit Predictions replaced the FIM contract: instead of text filling a hole at
// the cursor, the model leads with a verbatim anchor line, gives the new code,
// and may replace lines rather than insert into a gap.

export const CURSOR_IS_HERE = '<|CURSOR_IS_HERE|>'
// The prompt the Edit Predictions frontend sends (as opposed to the old FIM prompts)
export const EDIT_PREDICTION_INSTRUCTION = 'Please suggest an edit to the following code.'
// Lines either side of the cursor the anchor search is willing to consider
export const SEARCH_RADIUS_LINES = 30
// Lines of unchanged code shown around the edit in the TLDR
export const CONTEXT_LINES = 10

const fenceLine = /^```\S*$/

export interface EditAlignment {
  /** Buffer line the model repeated verbatim to position the edit. */
  anchorLine: number
  /** The genuinely new lines (echoes of unchanged context removed). */
  insertionLines: string[]
  /** Where the edit begins. */
  insertLine: number
  insertCol: number
  /** Exclusive end of the replaced span; null means a pure insertion. */
  replaceEndLine: number | null
  /** Everything the model returned from the anchor onwards. */
  completionAfterAnchor: string[]
}

export function replacesLines(alignment: EditAlignment): boolean {
  return alignment.replaceEndLine !== null
}

export function splitLines(text: string): string[] {
  return text.split('\n')
}

/** Drop a leading and a trailing code fence (models wrap edits anyway). */
export function stripFences(lines: string[]): string[] {
  const stripped = [...lines]
  if (stripped.length > 1 && fenceLine.test(stripped[0])) stripped.shift()

  let trailingBlanks = 0
  while (stripped.length && stripped[stripped.length - 1] === '') {
    trailingBlanks++
    stripped.pop()
  }
  if (stripped.length && stripped[stripped.length - 1] === '```') {
    stripped.pop()
  } else {
    // no closing fence, so those trailing blanks may be real content
    stripped.push(...Array(trailingBlanks).fill(''))
  }
  return stripped
}

/** Find `line` in the buffer near the cursor, alternating before/after. */
export function findLineInBuffer(line: string, bufferLines: string[], cursorLine: number, searchRadius = SEARCH_RADIUS_LINES): number | null {
  const low = Math.max(0, cursorLine - searchRadius)
  const high = Math.min(bufferLines.length - 1, cursorLine + searchRadius)
  for (let offset = 0; offset <= searchRadius; offset++) {
    for (const candidate of [cursorLine - offset, cursorLine + offset]) {
      if (candidate >= low && candidate <= high && bufferLines[candidate] === line) return candidate
    }
  }
  return null
}

/** First non-empty completion line that matches a buffer line near the cursor. */
export function findAnchor(completionLines: string[], bufferLines: string[], cursorLine: number): { anchorLine: number; anchorIndex: number } | null {
  for (const [index, line] of completionLines.entries()) {
    // Blank lines match everywhere, so they are never useful anchors
    if (line === '') continue
    const anchorLine = findLineInBuffer(line, bufferLines, cursorLine)
    if (anchorLine !== null) return { anchorLine, anchorIndex: index }
  }
  return null
}

/** Longest suffix of the delta that repeats a run of buffer lines. */
function findTrailingEchoes(delta: string[], bufferContext: string[], leadingEchoes: number): { echoes: number; start: number | null } {
  let deltaLength = delta.length - leadingEchoes
  // A trailing newline in the completion is noise, not an echo
  while (deltaLength > 0 && delta[leadingEchoes + deltaLength - 1] === '') deltaLength--
  if (deltaLength <= 0) return { echoes: 0, start: null }

  for (let echoLength = deltaLength; echoLength > 0; echoLength--) {
    const deltaStart = leadingEchoes + deltaLength - echoLength
    for (const contextStart of range(0, bufferContext.length - echoLength + 1)) {
      const run = bufferContext.slice(contextStart, contextStart + echoLength)
      if (delta.slice(deltaStart, deltaStart + echoLength).join('\n') === run.join('\n')) return { echoes: echoLength, start: contextStart }
    }
  }
  return { echoes: 0, start: null }
}

const range = (from: number, to: number) => Array.from({ length: Math.max(to - from, 0) }, (_, index) => from + index)

/** Drop the unchanged lines the model echoed around its edit. */
export function trimRepeatedContext(delta: string[], bufferLines: string[], anchorLine: number): { lines: string[]; echoStart: number | null } {
  const bufferContext = bufferLines.slice(anchorLine + 1)
  const trailingContext = bufferLines.slice(anchorLine)

  let leadingEchoes = 0
  while (leadingEchoes < delta.length && leadingEchoes < bufferContext.length && delta[leadingEchoes] === bufferContext[leadingEchoes]) {
    leadingEchoes++
  }

  const { echoes, start } = findTrailingEchoes(delta, trailingContext, leadingEchoes)

  let trimmedEnd = delta.length
  while (trimmedEnd > leadingEchoes && delta[trimmedEnd - 1] === '') trimmedEnd--

  return { lines: delta.slice(leadingEchoes, Math.max(trimmedEnd - echoes, leadingEchoes)), echoStart: echoes ? start : null }
}

/** Align a completion against the buffer, or null when no anchor matched. */
export function align(completionText: string, bufferLines: string[], cursorLine: number, cursorCol: number): EditAlignment | null {
  const completionLines = stripFences(splitLines(completionText))
  const anchor = findAnchor(completionLines, bufferLines, cursorLine)
  if (!anchor) return null

  const delta = completionLines.slice(anchor.anchorIndex + 1)
  const { lines: insertionLines, echoStart } = trimRepeatedContext(delta, bufferLines, anchor.anchorLine)

  // The model anchored on the cursor line, so the edit is mid-line there
  const insertLine = anchor.anchorLine === cursorLine ? anchor.anchorLine : anchor.anchorLine + 1
  const insertCol = insertLine === cursorLine ? cursorCol : 0

  const alignment: EditAlignment = {
    anchorLine: anchor.anchorLine,
    insertionLines,
    insertLine,
    insertCol,
    replaceEndLine: null,
    completionAfterAnchor: completionLines.slice(anchor.anchorIndex)
  }

  // The trailing echo tells us where the edit ends in the buffer; an echo that
  // starts on the anchor itself means nothing was replaced (pure insertion).
  if (echoStart !== null && echoStart > 0) alignment.replaceEndLine = anchor.anchorLine + echoStart
  return alignment
}

/** Pull the code block holding the cursor marker out of an Edit Predictions prompt. */
export function extractCursorCodeBlock(prompt: string): { bufferLines: string[]; cursorLine: number; cursorCol: number } | null {
  const markerIndex = prompt.lastIndexOf(CURSOR_IS_HERE)
  if (markerIndex < 0) return null

  const blockStart = prompt.lastIndexOf('```', markerIndex)
  if (blockStart < 0) return null
  const newlineIndex = prompt.indexOf('\n', blockStart)
  if (newlineIndex < 0) return null
  const codeStart = newlineIndex + 1

  const fenceAfter = prompt.indexOf('\n```', markerIndex)
  const codeEnd = fenceAfter < 0 ? prompt.length : fenceAfter

  // The marker is stripped so the lines match the buffer the plugin aligns against
  const beforeCursor = prompt.slice(codeStart, markerIndex)
  const code = beforeCursor + prompt.slice(markerIndex + CURSOR_IS_HERE.length, codeEnd)
  const lineStart = beforeCursor.lastIndexOf('\n') + 1
  return { bufferLines: splitLines(code), cursorLine: beforeCursor.split('\n').length - 1, cursorCol: beforeCursor.length - lineStart }
}

/** True for the Edit Predictions prompt (as opposed to the older FIM prompts). */
export function isEditPredictionPrompt(prompt: string): boolean {
  return prompt.includes(EDIT_PREDICTION_INSTRUCTION) && prompt.includes(CURSOR_IS_HERE)
}

/** Align an Edit Predictions completion against the code shown in its prompt. */
export function findEditPrediction(prompt: string, completion: string): EditAlignment | null {
  if (!isEditPredictionPrompt(prompt)) return null
  const extracted = extractCursorCodeBlock(prompt)
  if (!extracted) return null
  return align(completion, extracted.bufferLines, extracted.cursorLine, extracted.cursorCol)
}
