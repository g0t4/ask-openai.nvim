<script lang="ts">
  import type { Message } from '../lib/types'
  import { timingSummaries } from '../lib/timings-summary'
  let { messages }: { messages: Message[] } = $props()
  const summaries = $derived(timingSummaries(messages))

  // Same hues the python viewer tints its in/out column groups with
  const tintClass = (tint: string | null) =>
    tint === 'in' ? 'text-[#ffc7d4]' : tint === 'out' ? 'text-[#c7c9ff]' : tint === 'dim' ? 'text-gray-500' : ''
</script>

{#each summaries as summary}
  <section class="mt-8 space-y-4">
    <h2 class="text-lg font-semibold text-gray-200">{summary.name} assistant timings</h2>
    <div class="overflow-x-auto rounded-lg border border-gray-700">
      <table class="w-full text-xs text-right font-mono">
        <thead class="bg-gray-800 text-gray-300"><tr>
          {#each summary.headers as label, index}
            <th class="px-3 py-2 whitespace-normal" class:underline={label.endsWith('tokens') || label.endsWith('duration')}>
              <span class={tintClass(summary.tints[index])}>{label}</span>
            </th>
          {/each}
        </tr></thead>
        <tbody>
          {#each summary.rows as row}
            <tr class="border-t border-gray-700">
              {#each row as cell, index}
                <td class="px-3 py-2 whitespace-pre-line {tintClass(summary.tints[index])}">{cell}</td>
              {/each}
            </tr>
          {/each}
          {#if summary.totals.length}
            <tr class="border-t border-gray-700 font-semibold">
              {#each summary.totals as cell, index}
                <td class="px-3 py-2 {tintClass(summary.tints[index])}">{cell}</td>
              {/each}
            </tr>
          {/if}
        </tbody>
      </table>
    </div>
    <!-- Where the tokens went: output vs unique input, and the output split -->
    <div class="space-y-1 font-mono text-xs">
      {#each summary.splitLines as line, index}
        <p class={index === 0 ? 'text-gray-300' : 'text-gray-400'}>{line}</p>
      {/each}
    </div>
    <p class="text-xs text-gray-400">Durations are summed phase times, not elapsed agent wall time.</p>
  </section>
{/each}
