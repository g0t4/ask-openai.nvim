// Port of wes/diff/side_by_side_test.py cases that cover the rendering core
import test from 'node:test'
import assert from 'node:assert/strict'
import {
  alignedLines,
  fileHeading,
  isHunk,
  parsePatchSections,
  renderSideBySide,
  wordSegments,
  type DiffHunk,
  type DiffLine
} from './side-by-side.ts'

function lines(...texts: string[]): DiffLine[] {
  return texts.map((text, index) => ({ number: index + 1, text }))
}

function hunk(oldTexts: string[], newTexts: string[]): DiffHunk {
  return { header: '@@ -1 @@', old: lines(...oldTexts), new: lines(...newTexts) }
}

function pairs(h: DiffHunk): [string | null, string | null][] {
  return [...alignedLines(h)].map(([oldLine, newLine]) => [oldLine?.text ?? null, newLine?.text ?? null])
}

const SAMPLE_PATCH = [
  '--- code shown',
  '+++ with suggestion',
  '@@ -1,5 +1,6 @@',
  ' def helper():',
  '     return 1',
  '-    x = 1',
  '+    x = 42',
  '+    y = 7',
  ' def after():',
  '     return 2'
].join('\n')

test('parsePatchSections yields metadata and counted hunks', () => {
  const sections = [...parsePatchSections(SAMPLE_PATCH)]
  const hunks = sections.filter(isHunk)
  assert.equal(hunks.length, 1)
  const hunkSection = hunks[0] as DiffHunk
  // context lines land on both sides; - and + on one
  assert.deepEqual(hunkSection.old.map((line) => line.text), ['def helper():', '    return 1', '    x = 1', 'def after():', '    return 2'])
  assert.deepEqual(hunkSection.new.map((line) => line.text), ['def helper():', '    return 1', '    x = 42', '    y = 7', 'def after():', '    return 2'])
  assert.deepEqual(hunkSection.old.map((line) => line.number), [1, 2, 3, 4, 5])
  assert.deepEqual(hunkSection.new.map((line) => line.number), [1, 2, 3, 4, 5, 6])
  assert.deepEqual(sections.filter((section) => typeof section === 'string'), ['--- code shown', '+++ with suggestion'])
})

test('parsePatchSections keeps no-newline notes out of hunk bodies', () => {
  const sections = [...parsePatchSections('@@ -1 +1 @@\n-a\n+b\n\\ No newline at end of file')]
  const hunkSection = sections.filter(isHunk)[0] as DiffHunk
  // like the python original, the note marks the lines of the last patch row
  assert.equal(hunkSection.new[0].noNewline, true)
  assert.equal(hunkSection.old[0].noNewline, undefined)
  assert.equal(sections.filter((section) => typeof section === 'string').length, 0)
})

test('alignedLines pairs changed lines side by side', () => {
  const result = pairs(hunk(['def f():', '  a = 1'], ['def f():', '  a = 2']))
  assert.deepEqual(result, [
    ['def f():', 'def f():'],
    ['  a = 1', '  a = 2']
  ])
})

test('alignedLines pairs a shifted re-indent edit with its closest counterpart', () => {
  // Both equal blocks shift +2 columns, so the 1→2 replace between them is an
  // ambiguous re-indent edit: pair "b = 2" with the similar "bb = 2" only.
  const h = hunk(
    ['def f():', '  a = 1', '  b = 2', '  c = 3', 'def g():'],
    ['def f():', '    a = 1', '    bb = 2', '    extra = 9', '    c = 3', 'def g():']
  )
  const result = pairs(h)
  assert.deepEqual(result, [
    ['def f():', 'def f():'],
    ['  a = 1', '    a = 1'],
    // the lone old line pairs with its closest new counterpart on one row
    ['  b = 2', '    bb = 2'],
    [null, '    extra = 9'],
    ['  c = 3', '    c = 3'],
    ['def g():', 'def g():']
  ])
})

test('wordSegments reconstruct both sides of the change', () => {
  const oldText = '    if content is table then'
  const newText = '        for _, part in ipairs(content) do'
  const { left, right } = wordSegments(oldText, newText)
  assert.equal(left.map((segment) => segment.text).join(''), oldText)
  assert.equal(right.map((segment) => segment.text).join(''), newText)
  // each side keeps the words it shares with the other unstyled
  assert.ok(left.some((segment) => segment.kind === 'same' && segment.text.includes('content')))
  assert.ok(right.some((segment) => segment.kind === 'changed' && segment.text.includes('ipairs')))
})

test('fileHeading reads the unified path pair and git renames', () => {
  assert.deepEqual(fileHeading(['--- code shown', '+++ with suggestion']), { text: 'code shown → with suggestion', role: 'diff_header' })
  assert.deepEqual(fileHeading(['--- a/x.py', '+++ b/y.py'], ['before', 'after']), { text: 'before → after', role: 'diff_header' })
  assert.deepEqual(fileHeading(['--- /dev/null', '+++ b/new.py']), { text: 'Added new.py', role: 'diff_add' })
  assert.deepEqual(fileHeading(['rename from old.py', 'rename to new.py', 'similarity index 87%']), {
    text: 'Renamed old.py → new.py (87% similar)',
    role: 'diff_rename'
  })
  assert.equal(fileHeading(['plain text']), null)
})

test('renderSideBySide builds heading and paired rows for the sample patch', () => {
  const blocks = renderSideBySide(SAMPLE_PATCH)
  assert.deepEqual(blocks[0], { kind: 'heading', text: 'code shown → with suggestion', role: 'diff_header' })
  const hunkBlock = blocks.find((block) => block.kind === 'hunk')
  assert.ok(hunkBlock && hunkBlock.kind === 'hunk')
  assert.equal(hunkBlock.numberWidth, 1)
  // 5 old / 6 new lines paired into 6 rows (one right-only insertion row)
  assert.equal(hunkBlock.rows.length, 6)
  const changed = hunkBlock.rows.filter((row) => row.left?.kind === 'removed' || row.right?.kind === 'added')
  assert.equal(changed.length, 2)
  // the changed rows carry word-level emphasis
  assert.ok(changed.every((row) => row.left?.segments !== null || row.right?.segments !== null))
})
