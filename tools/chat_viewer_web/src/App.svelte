<!-- Gippity took dibs -->
<script lang="ts">
  import type { Message, ResponseStats } from './lib/types'
  import { parseTraceText } from './lib/trace-parse'
  import { isEditPredictionPrompt } from './lib/edit-alignment'
  import { scrollToHash, setupHashListener } from './lib/hash-nav'
  import { getTimestampInfo } from './lib/timestamp-utils'
  import { extractContent } from './lib/types'
  import MessageView from './components/MessageView.svelte'
  import FileBrowser from './components/FileBrowser.svelte'
  import GitHubBrowser from './components/GitHubBrowser.svelte'
  import LocalBrowser from './components/LocalBrowser.svelte'
  import FimPreview from './components/FimPreview.svelte'
  import EditPredictionPreview from './components/EditPredictionPreview.svelte'
  import RewritePreview from './components/RewritePreview.svelte'
  import ModelInfo from './components/ModelInfo.svelte'
  import TimingsSummary from './components/TimingsSummary.svelte'
  import { formatResponseStats } from './lib/response-stats'
  import 'highlight.js/styles/github-dark.css'

  let messages: Message[] = $state([])
  let modelInfo: { model?: string; isAvailable: boolean; responseStats?: ResponseStats | null } = $state({
    model: undefined,
    isAvailable: false,
    responseStats: null
  })
  let loading = $state(true)
  let error = $state<string | null>(null)
  let traceUrl = $state<string | null>(null)
  let isDirectory = $state(false)
  let githubPath = $state<string | null>(null) // e.g., "g0t4/datasets/master/path/to/file"
  let localPath = $state<string | null>(null) // e.g., "semantic_grep_auto_context/fims"

  // Decoded URL for display
  const displayUrl = $derived(
    localPath
      ? `local → ${localPath || '(root)'}`
      : githubPath
        ? `github.com/${githubPath.split('/').slice(0, 2).join('/')} → ${githubPath.split('/').slice(3).join('/')}`
        : traceUrl
          ? decodeURIComponent(traceUrl)
          : null
  )

  // Derive title from trace URL
  const pageTitle = $derived.by(() => {
    if (!traceUrl) return 'Chat Viewer'
    if (isDirectory) return 'File Browser'
    const url = traceUrl.toLowerCase()
    if (url.includes('rewrite')) return ':AskRewrite'
    if (url.includes('tools')) return ':AskAgent /tools'
    if (url.includes('question')) return ':AskAgent'
    if (url.includes('agents')) return ':AskAgent'
    if (url.includes('fim')) return ':AskPredict'
    if (url.includes('predictions')) return ':AskPredict' // ':AskEditPredict' // TODO move this to a new handler for Edit Predictions that shows a diff final preview
    if (url.includes('shell')) return ':AskShell'
    return 'Chat Viewer'
  })

  // Extract timestamp info from filename
  const traceTimestampInfo = $derived.by(() => {
    if (isDirectory) return null

    // Try to get filename from localPath or githubPath
    let filename = ''
    if (localPath) {
      filename = localPath.split('/').pop() || ''
    } else if (githubPath) {
      filename = githubPath.split('/').pop() || ''
    } else if (traceUrl) {
      // Try to extract from URL
      filename = traceUrl.split('/').pop()?.split('?')[0] || ''
    }

    if (!filename) return null
    return getTimestampInfo(filename)
  })

  // Detect if this is a FIM trace and extract data for preview
  //   Edit Predictions replaced FIM: its prompts are handled by editData instead
  const isEditPrediction = $derived.by(
    () => pageTitle === ':AskPredict' && messages.some(msg => msg.role === 'user' && isEditPredictionPrompt(extractContent(msg)))
  )

  const fimData = $derived.by(() => {
    if (pageTitle !== ':AskPredict' || isEditPrediction || messages.length === 0) return null

    // Find the last user message (actual prompt, not RAG context)
    const lastUserMessage = messages.findLast(msg => msg.role === 'user')
    if (!lastUserMessage) return null

    // Check if it contains the FIM prompt
    const content = typeof lastUserMessage.content === 'string' ? lastUserMessage.content : ''
    // qwen native FIM uses <|fim_middle|>, deepseek native FIM uses ｜fim▁hole｜>,
    // chat-style FIM (gptoss harmony / deepseek v4 flash) uses <|CURSOR_IS_HERE|>
    const isFimPrompt =
      content.includes('<|fim_middle|>') ||
      content.includes('\uff5cfim\u2581hole\uff5c>') ||
      content.includes('<|CURSOR_IS_HERE|>')
    if (!isFimPrompt) return null

    // Find the assistant's response
    const assistantMessage = messages.find(msg => msg.role === 'assistant')
    if (!assistantMessage) return null

    // Extract the non-thinking content from assistant response
    let assistantContent = ''
    if (typeof assistantMessage.content === 'string') {
      assistantContent = assistantMessage.content
    } else if (Array.isArray(assistantMessage.content)) {
      // Filter out thinking blocks
      assistantContent = assistantMessage.content
        .filter((block: any) => block.type === 'text')
        .map((block: any) => block.text)
        .join('')
    }

    return {
      userMessage: content,
      // No trim: the completion splices in verbatim, so its leading and
      // trailing whitespace is part of the code (trimming mangles indented
      // completions the same way it broke the edit-prediction anchor)
      assistantResponse: assistantContent
    }
  })

  // Edit Predictions: the completion is an anchored edit of the code shown, so the
  // preview aligns it (see lib/edit-alignment) rather than splicing it at the marker
  const editPrediction = $derived.by(() => {
    if (!isEditPrediction) return null
    const userMessage = messages.findLast(msg => msg.role === 'user' && isEditPredictionPrompt(extractContent(msg)))
    if (!userMessage) return null
    const assistantMessage = messages.find(msg => msg.role === 'assistant')
    if (!assistantMessage) return null
    return {
      userMessage: extractContent(userMessage),
      // No trim: the anchor line's leading indentation is significant, and
      // trimming it can make the anchor match a different line (or nothing)
      assistantResponse: extractContent(assistantMessage)
    }
  })

  // Detect if this is an AskRewrite trace and extract data for preview
  const rewriteData = $derived.by(() => {
    if (pageTitle !== ':AskRewrite' || messages.length === 0) return null

    // Find the last user message
    const lastUserMessage = messages.findLast(msg => msg.role === 'user')
    if (!lastUserMessage) return null

    const userContent = typeof lastUserMessage.content === 'string' ? lastUserMessage.content : ''

    // Find the assistant's response
    const assistantMessage = messages.find(msg => msg.role === 'assistant')
    if (!assistantMessage) return null

    // Extract the non-thinking content from assistant response
    let assistantContent = ''
    if (typeof assistantMessage.content === 'string') {
      assistantContent = assistantMessage.content
    } else if (Array.isArray(assistantMessage.content)) {
      // Filter out thinking blocks
      assistantContent = assistantMessage.content
        .filter((block: any) => block.type === 'text')
        .map((block: any) => block.text)
        .join('')
    }

    return {
      userMessage: userContent,
      assistantResponse: assistantContent
    }
  })

  
async function loadTrace(url: string) {
    loading = true
    error = null
    modelInfo = { isAvailable: false, responseStats: null }
    try {
      const res = await fetch(url)
      if (!res.ok) throw new Error(`Failed to fetch: ${res.status}`)

      // Format is detected from the content: JSONL records (current traces) or a
      // single JSON document (agent / shell / raw-completion traces).
      const parsed = parseTraceText(await res.text())
      messages = parsed.messages

      const hasTraceWideStats = formatResponseStats(parsed.responseStats).length > 0
      if (parsed.model || hasTraceWideStats) {
        modelInfo = {
          model: parsed.model,
          isAvailable: true,
          responseStats: hasTraceWideStats ? parsed.responseStats : null
        }
      }
    } catch (e) {
      error = e instanceof Error ? e.message : 'Unknown error'
    } finally {
      loading = false
    }
  }

  // Detect if URL is a directory based on path heuristics
  function isDirectoryUrl(url: string): boolean {
    // Ends with / = directory
    if (url.endsWith('/')) return true

    // Extract the last path segment (works with both URLs and plain paths)
    let lastSegment = ''
    try {
      // Try parsing as URL first
      const urlObj = new URL(url)
      lastSegment = urlObj.pathname.split('/').filter(Boolean).pop() || ''
    } catch {
      // Not a URL, treat as plain path
      lastSegment = url.split('/').filter(Boolean).pop() || ''
    }

    // No extension = directory (e.g., "2026-01-19_002")
    // Has extension = file (e.g., ".json", ".txt", etc.)
    if (!lastSegment.includes('.')) return true

    return false
  }

  // Load from URL param on mount
  $effect(() => {
    const params = new URLSearchParams(window.location.search)

    // Extract all params upfront
    const githubParam = params.get('github')
    const localParam = params.get('local')
    const urlParam = params.get('url')

    // github=owner/repo/branch/path (production)
    if (githubParam) {
      githubPath = githubParam
      localPath = null
      const parts = githubParam.split('/')
      if (parts.length < 3) {
        error = 'Invalid github parameter format. Expected: owner/repo/branch/path'
        loading = false
        return
      }

      const [owner, repo, branch] = parts
      const path = parts.slice(3).join('/')

      isDirectory = isDirectoryUrl(path)

      if (isDirectory) {
        loading = false
      } else {
        traceUrl = `https://cdn.jsdelivr.net/gh/${owner}/${repo}@${branch}/${path}`
        loadTrace(traceUrl)
      }
      return
    }

    // Dev-only local= parameter
    if (localParam && import.meta.env.MODE === 'development') {
      localPath = localParam
      githubPath = null

      isDirectory = isDirectoryUrl(localParam)

      if (isDirectory) {
        loading = false
      } else {
        traceUrl = `/api/local/file?path=${encodeURIComponent(localParam)}`
        loadTrace(traceUrl)
      }
      return
    }

    // Legacy url= parameter (files only, no directory browsing)
    if (urlParam) {
      traceUrl = urlParam
      githubPath = null
      localPath = null
      isDirectory = false
      loadTrace(urlParam)
      return
    }

    // No valid parameter found
    loading = false
    error =
      import.meta.env.MODE === 'development'
        ? 'Provide a ?github=, ?url=, or ?local= parameter.'
        : 'Provide a ?github= or ?url= parameter.'
  })

  // Scroll to hash after content loads
  $effect(() => {
    if (!loading && messages.length > 0) {
      // Delay to ensure DOM is rendered
      setTimeout(scrollToHash, 100)
    }
  })

  // Listen for hash changes
  $effect(() => {
    return setupHashListener()
  })

  // Update document title when pageTitle changes
  $effect(() => {
    document.title = pageTitle
  })
</script>

<main class="max-w-7xl mx-auto p-4">
  <header class="mb-6">
    <div class="flex items-baseline gap-3">
      <h1 class="text-2xl font-bold text-gray-100">{pageTitle}</h1>
      {#if traceTimestampInfo}
        <span class="text-sm text-gray-500">
          {traceTimestampInfo.dateTime} <span class={traceTimestampInfo.colorClass}>({traceTimestampInfo.age})</span>
        </span>
      {/if}
    </div>
    {#if displayUrl}
      <p class="text-sm text-gray-500 truncate mt-1">{displayUrl}</p>
    {/if}
  </header>

  {#if loading}
    <div class="text-gray-400">Loading...</div>
  {:else if error}
    <div class="text-red-400 bg-red-900/20 p-4 rounded">{error}</div>
  {:else if isDirectory && localPath}
    <LocalBrowser localPath={localPath} />
  {:else if isDirectory && githubPath}
    <GitHubBrowser githubPath={githubPath} />
  {:else if isDirectory && traceUrl}
    <FileBrowser url={traceUrl} />
  {:else}
    {#if modelInfo.isAvailable}
      <ModelInfo model={modelInfo.model}
        responseStats={messages.some(msg => msg.role === 'assistant' && formatResponseStats(msg).length) ? null : modelInfo.responseStats} />
    {/if}

    {#if editPrediction}
      <EditPredictionPreview userMessage={editPrediction.userMessage} assistantResponse={editPrediction.assistantResponse} />
    {:else if fimData}
      <FimPreview userMessage={fimData.userMessage} assistantResponse={fimData.assistantResponse} />
    {/if}

    {#if rewriteData}
      <RewritePreview userMessage={rewriteData.userMessage} assistantResponse={rewriteData.assistantResponse} />
    {/if}

    <div class="space-y-4">
      {#each messages as msg, idx}
        <MessageView message={msg} index={idx + 1} />
      {/each}
    </div>
    <TimingsSummary {messages} />

  {/if}
</main>
