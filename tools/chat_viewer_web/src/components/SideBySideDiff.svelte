<script lang="ts">
import { renderSideBySide, type SideBySideBlock, type SideBySideCell, type WordSegment } from '../lib/wes-diff/side-by-side'

interface Props {
  /** A unified patch, rendered like `wes-diff -y` */
  patch: string
  labels?: [string, string]
}

let { patch, labels }: Props = $props()

const blocks = $derived(renderSideBySide(patch, labels ? { labels } : {}))

const headingClass: Record<string, string> = {
  diff_header: 'text-sky-300',
  diff_add: 'text-green-400',
  diff_delete: 'text-red-300',
  diff_rename: 'text-yellow-300',
  diff_hunk: 'text-teal-300',
  text: 'text-gray-500'
}

/** Changed words stand out on their side's color; whole-line kinds get the
 * background emphasis the old word-diff rows used. */
function segmentClass(segment: WordSegment, kind: SideBySideCell['kind']): string {
  if (segment.kind === 'same') return kind === 'removed' ? 'text-red-300' : kind === 'added' ? 'text-green-300' : 'text-gray-300'
  if (kind === 'removed') return 'bg-red-900/60 text-red-300 line-through'
  if (kind === 'added') return 'bg-green-900/60 text-green-300 font-semibold'
  return 'text-gray-300'
}

const sides = ['left', 'right'] as const
</script>

<div class="overflow-x-auto font-mono text-sm leading-6">
  {#each blocks as block (blocks.indexOf(block))}
    {#if block.kind === 'heading'}
      <div class={headingClass[block.role] ?? 'text-gray-300'}>{block.text}</div>
    {:else}
      <div class="pl-2 text-teal-300">{block.header}</div>
      {#each block.rows as row}
        {#if row.note !== undefined}
          <div class="pl-6 text-gray-500">{row.note}</div>
        {:else}
          <div class="grid grid-cols-2">
            {#each sides as side}
              {@const cellData = side === 'left' ? row.left : row.right}
              <div class="flex min-w-0">
                <span class="select-none whitespace-pre text-gray-600">{side === 'left' ? '  │ ' : '   │ '}</span>
                {#if cellData !== null}
                  <span
                    class="select-none whitespace-pre text-right tabular-nums"
                    class:text-red-400={cellData.kind === 'removed'}
                    class:text-green-400={cellData.kind === 'added'}
                    style="width: {block.numberWidth + 1}ch"
                  >{cellData.number}</span>
                  <span class="min-w-0 whitespace-pre-wrap break-words">
                    {#if cellData.segments !== null}
                      {#each cellData.segments as segment}
                        <span class={segmentClass(segment, cellData.kind)}>{segment.text}</span>
                      {/each}
                    {:else}
                      <span class={cellData.kind === 'removed' ? 'text-red-300' : cellData.kind === 'added' ? 'text-green-300' : 'text-gray-300'}>
                        {cellData.text}
                      </span>
                    {/if}
                  </span>
                {/if}
              </div>
            {/each}
          </div>
        {/if}
      {/each}
    {/if}
  {/each}
</div>
