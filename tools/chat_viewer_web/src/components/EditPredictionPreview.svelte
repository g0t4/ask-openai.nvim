<script lang="ts">
import { CONTEXT_LINES, buildEditPatch, extractCursorCodeBlock, findEditPrediction } from '../lib/edit-alignment'
import SideBySideDiff from './SideBySideDiff.svelte'

interface Props {
  userMessage: string
  assistantResponse: string
}

let { userMessage, assistantResponse }: Props = $props()

// A unified patch of the code shown before → after the suggested edit, shaped
// like what wes-diff consumes; null means no anchor matched, '' means the
// suggestion changes nothing.
const patch = $derived(buildEditPatch(userMessage, assistantResponse))
const aligned = $derived(
  findEditPrediction(userMessage, assistantResponse) !== null && extractCursorCodeBlock(userMessage) !== null
)
</script>

{#if extractCursorCodeBlock(userMessage)}
  <div class="edit-preview mb-6 rounded-lg border border-green-500/30 bg-gray-900 overflow-hidden">
    <div class="px-4 py-2 bg-green-500/10 border-b border-green-500/30">
      <h3 class="text-sm font-semibold text-green-400">TLDR</h3>
      <p class="text-xs text-gray-400 mt-1">
        {#if aligned}
          The suggested edit, aligned to the anchor line the model repeated,
          shown like <code class="text-gray-300">wes-diff -y</code>
          {#if patch && patch !== ''}
            <span class="text-gray-500"> • showing {CONTEXT_LINES} lines of context around the edit</span>
          {/if}
        {:else}
          <span class="text-yellow-400">No anchor matched the code shown, so the suggestion is not aligned</span>
        {/if}
      </p>
    </div>

    <div class="p-2 bg-gray-900">
      {#if !aligned}
        <div class="whitespace-pre-wrap font-mono text-sm text-green-300">{assistantResponse}</div>
      {:else if patch === ''}
        <div class="text-sm text-gray-500">The suggestion is identical to the code shown.</div>
      {:else if patch !== null}
        <SideBySideDiff {patch} />
      {/if}
    </div>
  </div>
{/if}
