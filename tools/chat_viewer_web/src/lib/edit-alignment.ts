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
    if (!/\S/.test(line)) continue
    const anchorLine = findLineInBuffer(line, bufferLines, cursorLine)
    if (anchorLine !== null) return { anchorLine, anchorIndex: index }
  }
  return null
}

/** Skip leading echoes before looking for a nearby, non-overlapping suffix. */
export function trimRepeatedContext(delta: string[], buffer: string[], anchor: number) {
  let first = anchor + 1
  let leading = 0
  while (leading < delta.length && delta[leading] === buffer[first]) {
    leading++
    first++
  }

  let last = delta.length
  while (last > leading && delta[last - 1] === '') last--
  let count = 0
  let stop: number | null = null
  if (last > leading && /\S/.test(delta[last - 1])) {
    for (let row = first; row <= first + SEARCH_RADIUS_LINES && row < buffer.length; row++) {
      for (let n = Math.min(last - leading, buffer.length - row); n > count; n--) {
        let i = 0
        while (i < n && delta[last - n + i] === buffer[row + i]) i++
        if (i === n) {
          count = n
          stop = row
          break
        }
      }
    }
    if (!count && delta[last - 1] === buffer[anchor]) count = 1
  }
  const finish = count || last === leading ? last - count : delta.length
  return { lines: delta.slice(leading, finish), first, stop }
}

/** The cursor locates the anchor. The edit itself covers whole lines. */
export function align(completionText: string, bufferLines: string[], cursorLine: number, _cursorCol: number): EditAlignment | null {
  const completionLines = stripFences(splitLines(completionText))
  const anchor = findAnchor(completionLines, bufferLines, cursorLine)
  if (!anchor) return null

  const delta = completionLines.slice(anchor.anchorIndex + 1)
  const { lines, first, stop } = trimRepeatedContext(delta, bufferLines, anchor.anchorLine)
  const reuseBlank = stop === null && lines.length > 0 && first === cursorLine &&
    first < bufferLines.length && !/\S/.test(bufferLines[first])
  const end = reuseBlank ? first + 1 : stop
  return {
    anchorLine: anchor.anchorLine,
    insertionLines: lines,
    insertLine: first,
    insertCol: 0,
    replaceEndLine: end !== null && end > first ? end : null,
    completionAfterAnchor: completionLines.slice(anchor.anchorIndex)
  }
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

/** "ed" range format per the diff spec: length 1 omits the count, empty ranges step back one line. */
function formatRange(start: number, count: number): string {
  if (count === 1) return `${start + 1}`
  const beginning = count === 0 ? start : start + 1
  return `${beginning},${count}`
}

/**
 * A unified diff of the code shown before → after applying the suggested edit.
 *
 * The patch is shaped like what `wes-diff` consumes (`--- `/`+++ ` headers plus
 * hunks) so viewers can render it through the ported wes-diff side-by-side
 * renderer. `null` means the completion had no anchor, so no edit could be
 * aligned; `''` means the edit changes nothing.
 */
export function buildEditPatch(prompt: string, completion: string, contextLines = CONTEXT_LINES): string | null {
  const alignment = findEditPrediction(prompt, completion)
  const extracted = extractCursorCodeBlock(prompt)
  if (!alignment || !extracted) return null

  const bufferLines = extracted.bufferLines
  const editStart = alignment.insertLine
  const contextAfterStart = alignment.replaceEndLine ?? editStart
  const oldSpan = bufferLines.slice(editStart, contextAfterStart)
  const editedLines = [...bufferLines.slice(0, editStart), ...alignment.insertionLines, ...bufferLines.slice(contextAfterStart)]

  const unchanged =
    editedLines.length === bufferLines.length && editedLines.every((line, index) => line === bufferLines[index])
  if (unchanged) return ''

  const contextStart = Math.max(0, editStart - contextLines)
  const before = bufferLines.slice(contextStart, editStart)
  const after = bufferLines.slice(contextAfterStart, contextAfterStart + contextLines)

  const rows = ['--- code shown', '+++ with suggestion']
  const oldCount = before.length + oldSpan.length + after.length
  const newCount = before.length + alignment.insertionLines.length + after.length
  rows.push(`@@ -${formatRange(contextStart, oldCount)} +${formatRange(contextStart, newCount)} @@`)
  for (const line of before) rows.push(` ${line}`)
  for (const line of oldSpan) rows.push(`-${line}`)
  for (const line of alignment.insertionLines) rows.push(`+${line}`)
  for (const line of after) rows.push(` ${line}`)
  return rows.join('\n')
}
