<script lang="ts">
import { CONTEXT_LINES, extractCursorCodeBlock, findEditPrediction, replacesLines } from '../lib/edit-alignment'

interface Props {
  userMessage: string
  assistantResponse: string
}

let { userMessage, assistantResponse }: Props = $props()

const preview = $derived.by(() => {
  const alignment = findEditPrediction(userMessage, assistantResponse)
  const extracted = extractCursorCodeBlock(userMessage)
  if (!alignment || !extracted) return { aligned: false as const, alignment: null, extracted }

  const { bufferLines } = extracted
  const editStart = alignment.insertLine
  // a pure insertion replaces nothing, so both ends of the old span are the same line
  const editEnd = replacesLines(alignment) ? alignment.replaceEndLine! : editStart

  const omittedBefore = Math.max(editStart - CONTEXT_LINES, 0)
  const omittedAfter = Math.max(bufferLines.length - (editEnd + CONTEXT_LINES), 0)
  return {
    aligned: true as const,
    extracted,
    alignment,
    replaces: replacesLines(alignment),
    before: bufferLines.slice(omittedBefore, editStart),
    oldLines: replacesLines(alignment) ? bufferLines.slice(editStart, editEnd) : [],
    after: bufferLines.slice(editEnd, editEnd + CONTEXT_LINES),
    omittedBefore,
    omittedAfter
  }
})
</script>

{#if preview.extracted}
  <div class="edit-preview mb-6 rounded-lg border border-green-500/30 bg-gray-900 overflow-hidden">
    <div class="px-4 py-2 bg-green-500/10 border-b border-green-500/30">
      <h3 class="text-sm font-semibold text-green-400">TLDR</h3>
      <p class="text-xs text-gray-400 mt-1">
        {#if preview.aligned}
          The suggested edit, aligned to the anchor line the model repeated
          {#if preview.omittedBefore > 0 || preview.omittedAfter > 0}
            <span class="text-gray-500"> • showing {CONTEXT_LINES} lines of context around the edit</span>
          {/if}
        {:else}
          <span class="text-yellow-400">No anchor matched the code shown, so the suggestion is not aligned</span>
        {/if}
      </p>
    </div>

    <div class="p-2 bg-gray-900 font-mono text-sm overflow-x-auto">
      {#if !preview.aligned}
        <div class="whitespace-pre-wrap text-green-300">{assistantResponse}</div>
      {:else}
        <div class="space-y-0.5 whitespace-pre-wrap">
          {#if preview.omittedBefore > 0}
            <div class="text-gray-500">... ({preview.omittedBefore} lines of context omitted above)</div>
          {/if}
          {#each preview.before as line}
            <div class="text-gray-500">  {line}</div>
          {/each}
          {#each preview.oldLines as line}
            <div class="bg-red-900/40 text-red-300">- {line}</div>
          {/each}
          {#each preview.alignment.insertionLines as line}
            <div class="bg-green-900/40 text-green-300 font-semibold">+ {line}</div>
          {/each}
          {#if preview.replaces && preview.alignment.insertionLines.length === 0}
            <div class="text-gray-500">... the suggestion deletes the lines above</div>
          {/if}
          {#each preview.after as line}
            <div class="text-gray-500">  {line}</div>
          {/each}
          {#if preview.omittedAfter > 0}
            <div class="text-gray-500">... ({preview.omittedAfter} lines of context omitted below)</div>
          {/if}
        </div>
      {/if}
    </div>
  </div>
{/if}
