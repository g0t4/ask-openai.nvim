import test from 'node:test'
import assert from 'node:assert/strict'
import {
  CURSOR_IS_HERE,
  align,
  buildEditPatch,
  extractCursorCodeBlock,
  findEditPrediction,
  isEditPredictionPrompt,
  replacesLines,
  stripFences
} from './edit-alignment.ts'

const BUFFER = ['def helper():', '    return 1', '    x = 1', 'def after():', '    return 2']

function promptWith(cursorLine: string): string {
  const lines = [...BUFFER]
  lines[2] = cursorLine
  return `Please suggest an edit to the following code.\n\n\`\`\`py\n${lines.join('\n')}\n\`\`\`\n`
}

test('stripFences drops wrapper noise but keeps real blanks', () => {
  assert.deepEqual(stripFences(['```py', 'a', 'b', '```']), ['a', 'b'])
  // no closing fence: those trailing blanks may be real content
  assert.deepEqual(stripFences(['a', '', '']), ['a', '', ''])
  assert.deepEqual(stripFences(['```py', 'a', '']), ['a', ''])
})

test('isEditPredictionPrompt distinguishes it from FIM', () => {
  assert.ok(isEditPredictionPrompt(promptWith(`    x = 1${CURSOR_IS_HERE}`)))
  assert.ok(!isEditPredictionPrompt('fill in the middle <|fim_middle|> here'))
})

test('extractCursorCodeBlock reports the cursor position', () => {
  const extracted = extractCursorCodeBlock(promptWith(`    x = 1${CURSOR_IS_HERE}`))!
  // the marker is stripped from the code, so the cursor sits at the line's end
  assert.deepEqual(extracted.bufferLines, BUFFER)
  assert.equal(extracted.cursorLine, 2)
  assert.equal(extracted.cursorCol, '    x = 1'.length)
})

test('a completion replacing a line reports the replaced span', () => {
  const alignment = align('    return 1\n    x = 42\n    y = 7\ndef after():', BUFFER, 2, '    x = 1'.length)!
  assert.equal(alignment.anchorLine, 1)
  assert.deepEqual(alignment.insertionLines, ['    x = 42', '    y = 7'])
  assert.ok(replacesLines(alignment))
  assert.equal(alignment.insertLine, 2)
  assert.equal(alignment.replaceEndLine, 3)
})

test('an unchanged completion replaces nothing', () => {
  const alignment = align('    return 1\n    x = 1\ndef after():', BUFFER, 2, 0)!
  assert.deepEqual(alignment.insertionLines, [])
  assert.ok(!replacesLines(alignment))
})

test('a cursor anchor stays outside the edit', () => {
  const alignment = align('    x = 1\n    y = 2\ndef after():', ['    x = 1', 'def after():'], 0, 4)!
  assert.equal(alignment.anchorLine, 0)
  assert.equal(alignment.insertLine, 1)
  assert.equal(alignment.insertCol, 0)
  assert.equal(alignment.replaceEndLine, null)
})

test('an unaligned completion returns null', () => {
  assert.equal(align('totally different code\nthat matches nothing', BUFFER, 2, 0), null)
})

test('a fenced completion aligns the same way', () => {
  const fenced = '```\n    return 1\n    x = 42\ndef after():\n```'
  const unfenced = '    return 1\n    x = 42\ndef after():'
  assert.deepEqual(align(fenced, BUFFER, 2, 0), align(unfenced, BUFFER, 2, 0))
})

test('findEditPrediction needs an Edit Predictions prompt', () => {
  assert.equal(findEditPrediction('not a prompt', 'whatever'), null)
  assert.ok(findEditPrediction(promptWith(`    x = 1${CURSOR_IS_HERE}`), '    return 1\n    x = 42\ndef after():'))
})

test('buildEditPatch describes the replaced span', () => {
  const completion = '    return 1\n    x = 42\n    y = 7\ndef after():'
  const patch = buildEditPatch(promptWith(`    x = 1${CURSOR_IS_HERE}`), completion)
  assert.ok(patch)
  // shaped like a unified patch so the wes-diff renderer can consume it
  assert.ok(patch.startsWith('--- code shown\n+++ with suggestion\n'))
  assert.ok(patch.includes('-    x = 1'))
  assert.ok(patch.includes('+    x = 42'))
  assert.ok(patch.includes('+    y = 7'))
})

test('buildEditPatch inserts after the anchor line', () => {
  // the echoed line right after the anchor means nothing is replaced:
  // the edit is a pure insertion between the anchor and that echo
  const completion = '    return 1\n    y = 7\n    x = 1\ndef after():'
  const patch = buildEditPatch(promptWith(`    x = 1${CURSOR_IS_HERE}`), completion)
  assert.ok(patch)
  assert.ok(patch.includes('+    y = 7'))
  // a pure insertion removes nothing (the "---" header aside)
  assert.deepEqual(patch.split('\n').filter((row) => row.startsWith('-') && !row.startsWith('---')), [])
})

test('buildEditPatch is empty when the suggestion changes nothing', () => {
  const completion = '    return 1\n    x = 1\ndef after():'
  assert.equal(buildEditPatch(promptWith(`    x = 1${CURSOR_IS_HERE}`), completion), '')
})

test('buildEditPatch is null without an anchor', () => {
  assert.equal(buildEditPatch('not a prompt', 'whatever'), null)
})

test('trimming the completion breaks the anchor: indentation is significant', () => {
  // Real trace bug (1796695530-trace.jsonl): the app trimmed the assistant
  // response, so the anchor "    if content is table then" lost its indent,
  // matched nothing, and the search latched onto a later identical line —
  // making a real edit look like a no-op.
  const completion = '    return 1\n    x = 42\ndef after():'
  const prompt = promptWith(`    x = 1${CURSOR_IS_HERE}`)
  const untrimmed = findEditPrediction(prompt, completion)
  assert.ok(untrimmed)
  assert.deepEqual(untrimmed.insertionLines, ['    x = 42'])
  const trimmed = findEditPrediction(prompt, completion.trim())
  // anchored on "def after():" instead, with an empty delta: looks unchanged
  assert.deepEqual(trimmed?.insertionLines, [])
})

test('leading echoes and trailing context stay outside the patch', () => {
  const patch = buildEditPatch(promptWith('    x = 1' + CURSOR_IS_HERE), 'def helper():\n    return 1\n    new  \ndef after():\n')
  assert.ok(patch)
  assert.deepEqual(patch.split('\n').slice(3).filter(line => /^[+-]/.test(line)), ['-    x = 1', '+    new  '])
})

test('adjacent anchors insert and separated anchors delete', () => {
  const lines = ['a', 'old', 'end']
  const added = align('a\nnew\nold\nend', lines, 0, 1)!
  const removed = align('a\nend', lines, 1, 0)!
  assert.deepEqual([added.insertLine, added.replaceEndLine, added.insertionLines], [1, null, ['new']])
  assert.deepEqual([removed.insertLine, removed.replaceEndLine, removed.insertionLines], [1, 2, []])
})
