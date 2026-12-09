// TypeScript port of wes/diff/side_by_side.py from the dotfiles repo
// (dotfiles/tools/wes_package/wes/diff/side_by_side.py), so the web viewer shows
// Edit Predictions the same way the python viewer shows them: a side-by-side
// diff rendered from a unified patch, exactly like `wes-diff -y`.
//
// Differences from the python original:
// - No ANSI/rich layout: instead of wrapping rows to a terminal width and
//   emitting colored bytes, this builds a structured block model the Svelte
//   component styles with CSS (wrapping/scrolling is left to the browser).
// - difflib.SequenceMatcher is ported below (autojunk off, as both viewers use)
//   so line pairing and word emphasis pick the same matches as the python
//   viewer; the jsdiff package finds equally valid but different alignments.
// - Git subprocess drivers, case catalogs, and viewer comparisons stay in the
//   python CLI; only the rendering core is ported.

const HUNK = /^@@ -(\d+(?:,\d+)?) \+(\d+(?:,\d+)?) @@/
const COMMIT = /^(?:commit [0-9a-f]{7,64}(?: |$)|[0-9a-f]{7,64} )/
// Words keep their trailing whitespace so re-joining segments reproduces the text.
// (JS \w is ASCII-only; python's was unicode-aware, so non-ASCII code splits a
// little finer here — a cosmetic difference in emphasis only.)
const WORDS = /\w+|[=!<>]=|[^\w\s]|\s+/gu
const NO_NEWLINE = '\\ No newline at end of file'
// Unquoted same-path rename marker; quoted paths with spaces fall through to text
const SAME_GIT_PATH = /^diff --git a\/(.+) b\/(.+)$/
// Ambiguous 1↔n replacements this small still get anchor-shift pairing
const SHIFTED_EDIT_MAX_LINES = 32
// Below this word similarity a shifted-edit candidate is not paired
const SHIFTED_EDIT_MIN_RATIO = 0.6

export interface DiffLine {
  number: number
  text: string
  noNewline?: boolean
}

export interface DiffHunk {
  header: string
  old: DiffLine[]
  new: DiffLine[]
}

export type PatchSection = string | DiffHunk

export function isHunk(section: PatchSection): section is DiffHunk {
  return typeof section !== 'string'
}

/** Yield metadata strings and hunks. Counts keep file markers out of hunk bodies. */
export function* parsePatchSections(patch: string): Generator<PatchSection> {
  let hunk: DiffHunk | null = null
  // Lines of the hunk currently being counted, for "\ No newline" bookkeeping
  let previous: DiffLine[] = []
  // Per-side line counters the current hunk still expects, from its @@ header
  let ranges: { start: number; remaining: number }[] = []
  const rows = patch.endsWith('\n') ? patch.slice(0, -1).split('\n') : patch.split('\n')
  for (const text of rows) {
    const match = HUNK.exec(text)
    if (match) {
      if (hunk !== null) yield hunk
      ranges = [match[1], match[2]].map((value) => {
        const [start, count] = value.split(',')
        return { start: Number(start), remaining: count === undefined ? 1 : Number(count) }
      })
      hunk = { header: text, old: [], new: [] }
      previous = []
      continue
    }
    if (hunk !== null) {
      const active = hunk
      if (text === NO_NEWLINE && previous.length) {
        for (const line of previous) line.noNewline = true
        continue
      }
      // A context line belongs to both sides; - and + to one
      const sides = text.startsWith(' ') ? [0, 1] : text.startsWith('-') ? [0] : text.startsWith('+') ? [1] : []
      if (sides.length && sides.every((side) => ranges[side].remaining > 0)) {
        previous = sides.map((side) => {
          const line: DiffLine = { number: ranges[side].start, text: text.slice(1) }
          ;(side === 0 ? active.old : active.new).push(line)
          ranges[side].start += 1
          ranges[side].remaining -= 1
          return line
        })
        continue
      }
      yield active
      hunk = null
    }
    yield text
  }
  if (hunk !== null) yield hunk
}

interface Opcode {
  change: 'equal' | 'delete' | 'insert' | 'replace'
  oldStart: number
  oldEnd: number
  newStart: number
  newEnd: number
}

/**
 * Port of difflib.SequenceMatcher (autojunk off, matching both viewers' usage):
 * the same longest-matching-block search, so opcodes and ratio() agree with
 * the python viewer's pairing and word emphasis.
 */
class SequenceMatcher {
  private a: string[]
  private b: string[]
  private b2j = new Map<string, number[]>()

  constructor(a: string[], b: string[]) {
    this.b = b
    this.a = a
    b.forEach((token, index) => {
      const positions = this.b2j.get(token)
      if (positions) positions.push(index)
      else this.b2j.set(token, [index])
    })
  }

  /** Longest run of consecutive matches in a[alo:ahi] × b[blo:bhi], earliest first. */
  private findLongestMatch(alo: number, ahi: number, blo: number, bhi: number): { oldStart: number; size: number; newStart: number } {
    let bestOld = alo
    let bestNew = blo
    let bestSize = 0
    // Length of the longest match ending at a[i-1], b[j-1], carried across rows
    const lengthsBefore = new Map<number, number>()
    for (let oldIndex = alo; oldIndex < ahi; oldIndex++) {
      const newPositions = this.b2j.get(this.a[oldIndex])
      if (!newPositions) continue
      for (const newIndex of newPositions) {
        if (newIndex < blo) continue
        if (newIndex >= bhi) break
        const length = (lengthsBefore.get(newIndex - 1) ?? 0) + 1
        lengthsBefore.set(newIndex, length)
        if (length > bestSize) {
          bestSize = length
          bestOld = oldIndex - length + 1
          bestNew = newIndex - length + 1
        }
      }
    }
    return { oldStart: bestOld, size: bestSize, newStart: bestNew }
  }

  /** difflib get_matching_blocks, including its trailing (len a, len b, 0) sentinel. */
  private allMatchingBlocks(): [number, number, number][] {
    return [...this.matchingBlocks(0, this.a.length, 0, this.b.length), [this.a.length, this.b.length, 0]]
  }

  private matchingBlocks(alo: number, ahi: number, blo: number, bhi: number): [number, number, number][] {
    const match = this.findLongestMatch(alo, ahi, blo, bhi)
    if (!match.size) return []
    const blocks: [number, number, number][] = []
    if (alo < match.oldStart && blo < match.newStart) blocks.push(...this.matchingBlocks(alo, match.oldStart, blo, match.newStart))
    blocks.push([match.oldStart, match.newStart, match.size])
    if (match.oldStart + match.size < ahi && match.newStart + match.size < bhi) {
      blocks.push(...this.matchingBlocks(match.oldStart + match.size, ahi, match.newStart + match.size, bhi))
    }
    return blocks
  }

  /** difflib get_opcodes: gaps between matching blocks become delete/insert/replace. */
  getOpcodes(): Opcode[] {
    const opcodes: Opcode[] = []
    let oldIndex = 0
    let newIndex = 0
    for (const [blockOld, blockNew, size] of this.allMatchingBlocks()) {
      if (oldIndex < blockOld && newIndex < blockNew) opcodes.push({ change: 'replace', oldStart: oldIndex, oldEnd: blockOld, newStart: newIndex, newEnd: blockNew })
      else if (oldIndex < blockOld) opcodes.push({ change: 'delete', oldStart: oldIndex, oldEnd: blockOld, newStart: newIndex, newEnd: newIndex })
      else if (newIndex < blockNew) opcodes.push({ change: 'insert', oldStart: oldIndex, oldEnd: oldIndex, newStart: newIndex, newEnd: blockNew })
      if (size) opcodes.push({ change: 'equal', oldStart: blockOld, oldEnd: blockOld + size, newStart: blockNew, newEnd: blockNew + size })
      oldIndex = blockOld + size
      newIndex = blockNew + size
      if (!size) break
    }
    return opcodes
  }

  /** difflib ratio(): 2 * matching tokens / total tokens. */
  ratio(): number {
    const total = this.a.length + this.b.length
    if (!total) return 1
    let matches = 0
    for (const [, , size] of this.allMatchingBlocks()) matches += size
    return (2 * matches) / total
  }
}

/** difflib-style opcodes over token arrays. */
function tokenOpcodes(oldTokens: string[], newTokens: string[]): Opcode[] {
  return new SequenceMatcher(oldTokens, newTokens).getOpcodes()
}

/** SequenceMatcher.ratio over token arrays. */
function tokenRatio(oldTokens: string[], newTokens: string[]): number {
  return new SequenceMatcher(oldTokens, newTokens).ratio()
}

function indentOf(text: string): string {
  return /^[ \t]*/.exec(text)![0]
}

function expandTabs(text: string, tabSize = 4): string {
  let result = ''
  let column = 0
  for (const char of text) {
    if (char === '\t') {
      const pad = tabSize - (column % tabSize)
      result += ' '.repeat(pad)
      column += pad
    } else {
      result += char
      column += 1
    }
  }
  return result
}

function indentWidth(text: string): number {
  return expandTabs(indentOf(text)).length
}

/** Indent shift across an equal block, scanned from whichever end pairs with the edit. */
function anchorShift(hunk: DiffHunk, opcode: Opcode, reverse = false): number | null {
  if (opcode.change !== 'equal') return null
  const offsets = range(opcode.oldEnd - opcode.oldStart)
  if (reverse) offsets.reverse()
  for (const offset of offsets) {
    const old = hunk.old[opcode.oldStart + offset]
    if (old.text.trim()) {
      return indentWidth(hunk.new[opcode.newStart + offset].text) - indentWidth(old.text)
    }
  }
  return null
}

function range(length: number): number[] {
  return Array.from({ length }, (_, index) => index)
}

function zipLongest(oldLines: DiffLine[], newLines: DiffLine[]): [DiffLine | null, DiffLine | null][] {
  const rows: [DiffLine | null, DiffLine | null][] = []
  const length = Math.max(oldLines.length, newLines.length)
  for (let index = 0; index < length; index++) {
    rows.push([oldLines[index] ?? null, newLines[index] ?? null])
  }
  return rows
}

function wordsOf(text: string): string[] {
  return text.match(WORDS) ?? []
}

/**
 * Pair one changed line in a shifted block with its closest counterpart, so a
 * re-indented line does not read as a total rewrite of both neighbors.
 */
function shiftedEdit(oldLines: DiffLine[], newLines: DiffLine[], shift: number): [DiffLine | null, DiffLine | null][] {
  const [single, choices] = oldLines.length === 1 ? [oldLines, newLines] : [newLines, oldLines]
  const reference = wordsOf(single[0].text.replace(/^[ \t]+/, ''))
  let bestScore = SHIFTED_EDIT_MIN_RATIO
  let bestIndex: number | null = null
  choices.forEach((choice, index) => {
    const [before, after] = oldLines.length === 1 ? [single[0], choice] : [choice, single[0]]
    if (indentWidth(after.text) - indentWidth(before.text) !== shift) return
    const candidate = wordsOf(choice.text.replace(/^[ \t]+/, ''))
    const score = tokenRatio(reference, candidate)
    if (score > bestScore) {
      bestScore = score
      bestIndex = index
    } else if (score === bestScore) {
      bestIndex = null
    }
  })
  if (bestIndex === null) return zipLongest(oldLines, newLines)
  if (oldLines.length === 1) {
    return newLines.map((line, index): [DiffLine | null, DiffLine | null] => [index === bestIndex ? single[0] : null, line])
  }
  return oldLines.map((line, index): [DiffLine | null, DiffLine | null] => [line, index === bestIndex ? single[0] : null])
}

/** Pair the two sides within a hunk using indentation-insensitive anchors. */
export function* alignedLines(hunk: DiffHunk): Generator<[DiffLine | null, DiffLine | null]> {
  const oldText = hunk.old.map((line) => line.text.replace(/^[ \t]+/, ''))
  const newText = hunk.new.map((line) => line.text.replace(/^[ \t]+/, ''))
  const opcodes = tokenOpcodes(oldText, newText)
  for (const [index, opcode] of opcodes.entries()) {
    const oldLines = hunk.old.slice(opcode.oldStart, opcode.oldEnd)
    const newLines = hunk.new.slice(opcode.newStart, opcode.newEnd)
    const smaller = Math.min(oldLines.length, newLines.length)
    const larger = Math.max(oldLines.length, newLines.length)
    const ambiguous = smaller === 1 && larger > 1 && larger <= SHIFTED_EDIT_MAX_LINES
    if (opcode.change === 'replace' && ambiguous && index > 0 && index < opcodes.length - 1) {
      const before = anchorShift(hunk, opcodes[index - 1], true)
      const after = anchorShift(hunk, opcodes[index + 1])
      if (before !== null && before === after) {
        yield* shiftedEdit(oldLines, newLines, before)
        continue
      }
    }
    yield* zipLongest(oldLines, newLines)
  }
}

export interface WordSegment {
  kind: 'same' | 'changed'
  text: string
}

function commonPrefix(first: string, second: string): string {
  let index = 0
  while (index < first.length && index < second.length && first[index] === second[index]) index += 1
  return first.slice(0, index)
}

/**
 * Word-level emphasis for a paired, differing line: each side keeps the words it
 * shares with the other unstyled, so only its own changes stand out. Indentation
 * differences are styled like any other change.
 */
export function wordSegments(oldText: string, newText: string): { left: WordSegment[]; right: WordSegment[] } {
  const left: WordSegment[] = []
  const right: WordSegment[] = []
  const append = (segments: WordSegment[], kind: WordSegment['kind'], text: string) => {
    if (!text) return
    const last = segments[segments.length - 1]
    if (last && last.kind === kind) last.text += text
    else segments.push({ kind, text })
  }

  const oldIndent = indentOf(oldText)
  const newIndent = indentOf(newText)
  const shared = commonPrefix(oldIndent, newIndent)
  for (const [segments, indent] of [
    [left, oldIndent],
    [right, newIndent]
  ] as const) {
    append(segments, 'same', shared)
    append(segments, 'changed', indent.slice(shared.length))
  }

  const oldWords = wordsOf(oldText.slice(oldIndent.length))
  const newWords = wordsOf(newText.slice(newIndent.length))
  for (const opcode of tokenOpcodes(oldWords, newWords)) {
    const kind: WordSegment['kind'] = opcode.change === 'equal' ? 'same' : 'changed'
    append(left, kind, oldWords.slice(opcode.oldStart, opcode.oldEnd).join(''))
    append(right, kind, newWords.slice(opcode.newStart, opcode.newEnd).join(''))
  }
  return { left, right }
}

export type HeadingRole = 'diff_header' | 'diff_add' | 'diff_delete' | 'diff_rename'

/** Build a display heading from Git rename metadata or the unified path pair. */
export function fileHeading(lines: string[], labels?: [string, string]): { text: string; role: HeadingRole } | null {
  const prefixes = ['rename from ', 'rename to ', 'similarity index ', '--- ', '+++ ']
  const fields: Record<string, string> = {}
  for (const line of lines) {
    for (const prefix of prefixes) {
      if (line.startsWith(prefix)) fields[prefix.trimEnd()] = line.slice(prefix.length)
    }
  }
  if ('rename from' in fields && 'rename to' in fields) {
    const score = fields['similarity index']
    const suffix = score ? ` (${score} similar)` : ''
    return { text: `Renamed ${fields['rename from']} → ${fields['rename to']}${suffix}`, role: 'diff_rename' }
  }
  if ('---' in fields && '+++' in fields) {
    // Each side carries its own git prefix ("a/" old, "b/" new)
    const strip = (marker: string, prefix: string) => {
      const path = fields[marker].split('\t', 1)[0]
      return path.startsWith(prefix) ? path.slice(prefix.length) : path
    }
    let oldPath = strip('---', 'a/')
    let newPath = strip('+++', 'b/')
    if (oldPath === '/dev/null') return { text: `Added ${labels ? labels[1] : newPath}`, role: 'diff_add' }
    if (newPath === '/dev/null') return { text: `Deleted ${labels ? labels[0] : oldPath}`, role: 'diff_delete' }
    ;[oldPath, newPath] = labels ?? [oldPath, newPath]
    return { text: oldPath === newPath ? oldPath : `${oldPath} → ${newPath}`, role: 'diff_header' }
  }
  for (const line of lines) {
    const match = SAME_GIT_PATH.exec(line)
    if (match && match[1] === match[2]) {
      if (lines.some((entry) => entry.startsWith('new file mode '))) return { text: `Added ${match[1]}`, role: 'diff_add' }
      if (lines.some((entry) => entry.startsWith('deleted file mode '))) return { text: `Deleted ${match[1]}`, role: 'diff_delete' }
      return { text: match[1], role: 'diff_header' }
    }
  }
  return null
}

export interface SideBySideCell {
  /** 1-based line number */
  number: number
  text: string
  /** Word-level emphasis when both sides are paired and differ; null = whole line */
  segments: WordSegment[] | null
  kind: 'same' | 'removed' | 'added'
  noNewline?: boolean
}

export interface SideBySideRow {
  left: SideBySideCell | null
  right: SideBySideCell | null
  /** Standalone note row (e.g. "\ No newline at end of file") */
  note?: string
}

export type SideBySideBlock =
  | { kind: 'heading'; text: string; role: HeadingRole | 'diff_hunk' | 'text' }
  | { kind: 'hunk'; header: string; numberWidth: number; rows: SideBySideRow[] }

function cell(line: DiffLine, kind: SideBySideCell['kind'], segments: WordSegment[] | null): SideBySideCell {
  return { number: line.number, text: line.text, segments, kind, noNewline: line.noNewline }
}

/**
 * Turn a unified patch into side-by-side blocks: file headings, hunk headers,
 * and paired rows with line numbers and word-level emphasis.
 */
export function renderSideBySide(patch: string, options: { labels?: [string, string]; wordDiff?: boolean } = {}): SideBySideBlock[] {
  const { labels, wordDiff = true } = options
  const blocks: SideBySideBlock[] = []
  let metadata: string[] = []

  const flushMetadata = () => {
    while (metadata.length && metadata[metadata.length - 1] === '') metadata.pop()
    if (!metadata.length) return
    const heading = fileHeading(metadata, labels)
    if (heading) blocks.push({ kind: 'heading', text: heading.text, role: heading.role })
    for (const line of metadata) {
      // Redundant once the heading carries the same information
      if (heading && (line.startsWith('diff --git ') || line.startsWith('index ') || line.startsWith('--- ') || line.startsWith('+++ '))) continue
      if (heading && heading.role === 'diff_rename' && (line.startsWith('rename ') || line.startsWith('similarity index '))) continue
      blocks.push({ kind: 'heading', text: line, role: 'text' })
    }
    metadata = []
  }

  for (const section of parsePatchSections(patch)) {
    if (typeof section === 'string') {
      if (COMMIT.test(section)) {
        flushMetadata()
        blocks.push({ kind: 'heading', text: section, role: 'diff_header' })
      } else if (section || metadata.length) {
        if (section.startsWith('diff --git ') || (section.startsWith('--- ') && metadata.length && !metadata[0].startsWith('diff --git '))) {
          flushMetadata()
        }
        metadata.push(section)
      }
      continue
    }
    flushMetadata()
    const rows: SideBySideRow[] = []
    for (const [oldLine, newLine] of alignedLines(section)) {
      const same = oldLine !== null && newLine !== null && oldLine.text === newLine.text
      let leftSegments: WordSegment[] | null = null
      let rightSegments: WordSegment[] | null = null
      if (!same && wordDiff && oldLine !== null && newLine !== null) {
        const segments = wordSegments(oldLine.text, newLine.text)
        leftSegments = segments.left
        rightSegments = segments.right
      }
      const row: SideBySideRow = {
        left: oldLine === null ? null : cell(oldLine, same ? 'same' : 'removed', leftSegments),
        right: newLine === null ? null : cell(newLine, same ? 'same' : 'added', rightSegments)
      }
      rows.push(row)
      if (oldLine?.noNewline || newLine?.noNewline) rows.push({ left: null, right: null, note: NO_NEWLINE })
    }
    const largest = Math.max(section.old.at(-1)?.number ?? 0, section.new.at(-1)?.number ?? 0)
    blocks.push({ kind: 'hunk', header: section.header, numberWidth: String(largest).length, rows })
  }
  flushMetadata()
  return blocks
}
