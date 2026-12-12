# Recap: ask_slash_commands — completion lag, /resume_ picker, and picker keys

## Goal

Two things, both about `AskAgent` command-line completion:

1. Diagnose and kill the lag the user felt when typing in the `AskAgent` command line
   ("it lags a lot when I type now"), suspected to be recap-name lookups running on
   every completion, with the user's own hypothesis that name lookups should be gated
   to leads that are part of a token.
2. Make `/resume_` discoverable: at a top-level `<TAB>` (e.g. `/` or `/r`) show the
   bare `/resume_` command as a hint, and only expand to the repo's recap names
   (`/resume_<name>`) once the user picks it and tabs again.
3. Make the menu actually drivable: the user could see the menu but had **no way to
   move through it or pick an item** in the `AskAgentInput` (blue) input box.

## Work completed

### Repro / measurement (headless bench, `-l` script)

Benchmark harness (throwaway, in `/tmp`, not committed): prepend
`~/repos/github/g0t4/devtools.nvim` and the repo to `rtp`, require modules directly,
time with `vim.uv.hrtime()`, `os.exit(0)` at the end.

Before:

```
files.get_repo_root()             329 ms/call
recaps.get_recaps_dir()           321 ms/call
recaps.list_recap_names()         315 ms/call
SlashCommandCompletion('/')       307 ms/call   <-- once per keystroke
```

After: `SlashCommandCompletion('/')` = **0.014 ms/call**.

### Root cause

`recaps.list_recap_names()` is deliberately uncached (fine — it's a `readdir`), but it
calls `files.get_repo_root()`, which shells out to `git rev-parse --show-toplevel`
via `vim.fn.systemlist` on EVERY call. Neovim runs the `customlist` completion
function on every keystroke, so each typed character spawned a blocking git
subprocess. Skills were already cached (`skills.cached_skill_slash_commands`), so
recaps-via-repo-root was the whole cost.

### `lua/ask-openai/helpers/files.lua`

- Added module-local `cached_repo_root_by_cwd` (`table<string, string|false>`);
  `false` caches "this cwd is not / has no git repo root".
- Added `M._cache_repo_root(cwd, repo_root)`, which also installs a one-shot
  `DirChanged` autocmd (`M._is_repo_root_cache_autocmd_set`) that clears the cache —
  so `:cd` and a `git init` after the first miss both invalidate correctly.
- `M.get_repo_root()` now reads/writes that cache on all four return paths
  (error, empty output, non-directory, success).
- Added `M.clear_repo_root_cache()`.
- Benefit extends beyond completion: skills loading, `rag/client/init.lua`, and
  `agents/frontend.lua` all call `get_repo_root()` too.

### `lua/ask-openai/frontends/context/prompt_parser.lua`

- Added `lists_recap_names_for_lead(lead)`: true only when the lead starts with the
  full `recaps.RESUME_PREFIX` (`/resume_`). The recap directory scan is gated on it.
- The bare `/resume_` hint is offered whenever the hint itself matches the lead
  filter (`recaps.RESUME_PREFIX:find('^' .. escaped)`) — which naturally covers the
  empty lead (reminder), `/`, `/r`, `/res`, `/resume`, and drops out again for
  `/resume_alpha`.
- Doc comment now describes the two-step picker explicitly.

Resulting matrix (verified against this repo's real recaps):

| lead | resume entries offered |
|---|---|
| `""`, `/`, `/r`, `/res`, `/resume` | `/resume_` hint only |
| `/resume_` | hint + every `/resume_<name>` |
| `/resume_a` | matching names only (hint filtered out) |

Side effect worth knowing: typing just `/` no longer drags all seven recap names into
the top-level menu — less clutter, and the scan stays off the early keystrokes.

### Tests

- `lua/ask-openai/helpers/files_test.lua` (NEW): monkeypatches `vim.fn.systemlist` /
  `vim.fn.getcwd` / `vim.fn.isdirectory`; asserts one shell-out for repeated calls at
  the same cwd and a re-shell-out after the cwd changes.
- `lua/ask-openai/frontends/context/prompt_parser_test.lua`: stubs
  `recaps.list_recap_names` with a call counter; tests "only scans recap names once
  the lead includes all of `/resume_`" (scan for `/resume_`, `/resume_alpha`; no scan
  for `""`, `/`, `/r`, `/re`, `/res`, `/resume`, `to`, `/to`, `/tools`), "offers the
  bare `/resume_` hint at the top level", "drops the bare hint once the lead is past
  `/resume_`", "offers repo recaps as `/resume_` commands".
- `lua/ask-openai/frontends/recaps_test.lua`: the "offers every repo recap" test now
  asserts membership (`vim.tbl_contains`) instead of `assert.are.same` because the
  list also carries the hint plus skills/static commands; added "top level completion
  offers the `/resume_` hint but not the recap names".

### Commits (author `qwen<wes.mcclure+qwen@gmail.com>`)

- `a0116168b` fix(completion): stop lagging command line — cache repo root, gate recap lookup
- `6984468f8` feat(completion): offer bare /resume_ hint at top level, names on 2nd tab

### Completion menu keys in AskAgentInput (second half of the session)

**Diagnosis — the menu was inert, not mis-routed.**

- Completion in `AskAgentInput` is nvim-cmp via
  `lua/ask-openai/frontends/context/cmp_slash_commands.lua`; its `BufWinEnter`/
  `BufEnter` autocmd called `cmp.setup.buffer({ sources = ... })` — **no `mapping`**.
- The installed cmp ships **no default insert-mode keys**:
  `~/.local/share/nvim/lazy/nvim-cmp/lua/cmp/config/default.lua:31` is `mapping = {}`
  (version `v0.0.2-37-gfe29aba`). With no `mapping` in the buffer config, `<Tab>`,
  `<C-n>`, `<C-y>`, `<CR>`, `<C-e>` never reached cmp.
- cmp resolves keys by registering **global** insert-mode listeners
  (`cmp/utils/keymap.lua` `keymap.listen`, bufnr -1) that consult the *current
  buffer's* config at press time (`cmp/core.lua` `core.on_keymap` / `core.prepare`),
  so buffer-scoped config is the right lever and other buffers keep their fallback.
- `<CR>` could never be cmp's confirm key here regardless: it is buffer-mapped to
  submit in `lua/ask-openai/agents/frontend.lua:1220`, and buffer-local maps win.

**Key sources of truth consulted** (user's dotfiles, `~/repos/github/g0t4/dotfiles/.config/nvim`):

- `lua/plugins/completions.lua`: `use_cmp_completions = false`, native LSP insert
  completion on, and the `else` branch calls `cmp.setup({ enabled = ... })` allowing
  cmp only for cmdline + `AskAgentInput` — again with no `mapping`.
- `lua/plugins/completions/nvim_cmp/cmdline.lua`: `<Tab>`/`<S-Tab>` navigate,
  `<C-D>`/`<C-U>` jump half a screen, edit keys close + refilter; `<Up>/<Down>`
  explicitly rejected ("steal my ability to move up/down in command history").
- `lua/plugins/completions/nvim_native/keymaps.lua`: native LSP completion uses
  `<CR>` to accept, `<S-CR>` to dismiss; `<C-n>/<C-p>` left to nvim.
- cmp's own `mapping.preset.insert` provides `<Down>/<Up>`, `<C-n>/<C-p>`, `<C-y>`,
  `<C-e>` — notably **no `<CR>` and no `<Tab>`**, so `preset.insert` alone would not
  have fixed this buffer anyway.

**Changes**

`lua/ask-openai/frontends/context/cmp_slash_commands.lua`:
- `half_screen_count()` local helper.
- `M.completion_mappings(cmp)` returns the buffer's insert-mode mapping table:
  `<Tab>`/`<S-Tab>` select next/prev, `<C-n>`/`<C-p>` select (or `fallback()` when the
  menu is closed), `<C-y>` confirm (`select = true`), `<C-e>` abort, `<C-D>`/`<C-U>`
  jump `half_screen_count()`, `<C-b>`/`<C-f>` scroll docs, `<C-Space>` trigger.
  Deliberately unmapped: `<CR>` (submit), `<Up>/<Down>` (cursor movement in a
  multi-line prompt), `<C-d>/<C-u>` (delete-word / delete-to-line-start).
- `M.is_completion_menu_visible()`, `M.accept_selected_completion()`,
  `M.dismiss_completion_menu()` — cmp-optional wrappers (`pcall(require, "cmp")`)
  returning `handled: boolean`, for the buffer's menu-aware keys.
- The `BufWinEnter`/`BufEnter` autocmd now passes `mapping = M.completion_mappings(cmp_mod)`
  alongside `sources`.

`lua/ask-openai/agents/frontend.lua`:
- New top-level `require("ask-openai.frontends.context.cmp_slash_commands")`.
- `<C-c>` (insert+normal, ~line 1254) is now menu-aware: dismiss the menu first, and
  only abort the agent on the next press — an interrupted pick no longer kills a
  running agent. As a side effect `<C-c>` reverts the preview text `<Tab>` inserted,
  i.e. it puts the line back to "before I hit tab" (cmp's `abort()` semantics).
- **`<CR>` stays "submit", even with the menu open.** It was briefly made
  menu-aware (accept the selection) and then reverted after the user tried it: the
  selection is ALREADY in the line after `<Tab>` (cmp `preselect = Item` +
  `SelectBehavior.Select` inserts the word as a preview), so accepting on `<CR>`
  bought nothing while stealing `<CR>` from "send my message". `M.
  accept_selected_completion()` was removed with it.

**Why "just type a space" appears to select** (user observation, mechanism
confirmed in cmp's source): `<Tab>` uses `select_next_item()` with the default
`SelectBehavior.Select`, which inserts the candidate into the buffer immediately;
typing a space then just closes the menu (the space itself lands in the line). It is
NOT cmp's commit-character confirmation — our items declare no `commitCharacters`
(`cmp/entry.lua:404` returns `{}` when unset), so space is not special. Consequence:
a picked command is followed by a trailing space, which is harmless for slash
commands.

**Verified**

- Live check in a real (headless) session with the user's config: after `doautocmd
  BufWinEnter` on a buffer named `AskAgentInput`, `require("cmp.config").get()` shows
  sources `ask_openai_slash_commands` and mapping keys
  `<C-B> <C-D> <C-E> <C-F> <C-N> <C-P> <C-Space> <C-U> <C-Y> <S-Tab> <Tab>` (cmp
  normalizes `<C-b>`→`<C-B>` etc.). Buffer-local insert maps are empty, as expected —
  cmp drives keys through its global listeners.
- `cmp_slash_commands_test.lua`: 11 pass, including three new mapping tests (Tab/S-Tab
  present; accept/dismiss/jumps/scroll present; `<CR>`, `<Up>`, `<Down>`, `<C-d>`,
  `<C-u>` absent) and two menu-helper tests.
- `reopen_after_close_test.lua` and `user_input_window_test.lua` still pass.

**Test-environment gotcha found the hard way:** nvim-cmp is **not requireable under
`PlenaryBustedFile`** (lazy.nvim only puts it on the path for the real session), so
`require("cmp")` at describe-body scope blew up the whole file. The mapping tests use
a `fake_cmp()` stub instead, and the "cmp missing" case is simulated with
`package.loaded["cmp"] = false` (not `nil`, which just drops the cache and lets the
loader retry — and poisons the module for later tests in the same session).

## Current state

- Both commits are in; working tree clean; nothing half-done.
- Test results: `prompt_parser_test` 148 pass, `recaps_test` 16 pass,
  `cmp_slash_commands_test` 6 pass, `files_test` 2 pass.
- Pre-existing failures unrelated to this work (confirmed by re-running against a
  `git stash`): `agents/messages/tx_test.lua` (3 fail), `agents/models/params_test.lua`
  (1 fail), `agents/fake_model_server_test.lua` (1 error). `make tests` as a whole is
  red for those reasons, not ours.

## Next steps

1. ~~trailing space after a space-selected command~~ — **DECIDED: leave it.** The
   trailing space is harmless here because the only consumer is the model, and no
   agent is confused by "/tools ". Do not "fix" it with commit characters or an
   explicit confirm-on-space (and never with `<CR>`).
2. ~~decide whether `<C-y>` is worth keeping~~ — **DECIDED: keep it, it is the
   preferred pathway.** User's own words: "`<C-y>` is my pathway to select without a
   space". `<C-y>` = `cmp.mapping.confirm({ select = true })`, so it accepts the
   selected item with no trailing space in the line.
3. Optional: make `<S-CR>` menu-aware too (today it feeds a literal `<CR>` with flag
   `"n"`, so it inserts a newline even with the menu open — arguably fine, but
   inconsistent with `<CR>` now being menu-aware).
4. Optional: `/` alone should pop the hint list without needing a following keystroke
   (currently completion only fires on TextChanged after a slash). Cheap now that the
   recap scan is gated.
5. Live sanity check of the original complaint: `/` `<TAB>` shows `/resume_`; accept it,
   `<TAB>` again shows the recap names; typing feels instant.
2. Decide whether the empty-lead hint is desirable in every context — it also appears
   while typing plain prompt text with no slash. User said "good by me" for now, so
   this is a "if it gets noisy" follow-up, not a task.
3. Optional: give `recaps.list_recap_names()` an mtime-based cache so the
   `/resume_<TAB>` path stops touching the disk on every keystroke *after* the prefix.
   Only worth it if the scan still shows up as lag (repo-root caching already removed
   the dominant cost).
4. Optional: `files.get_repo_root()` is still the one place that spawns git; if any
   other hot path shows up, consider caching `git rev-parse` more broadly or reading
   `.git` directly.

## Gotchas

- **`vim.fn.systemlist` is a blocking subprocess.** Anything on a per-keystroke path
  (completion, `TextChangedI`) must not call `get_repo_root()` uncached.
- `recaps.list_recap_names()` is intentionally NOT cached — created/renamed recap
  files should show up immediately in completion. Keep that property; cache the repo
  root instead (that's what actually cost time).
- `files.get_repo_root` returns `repo_root, nil`; the cache stores `false` for the
  negative case and returns `nil`, so callers' `if not repo_root` checks are unchanged.
- Tests monkeypatch `files.get_repo_root` (see `recaps_test.lua`), which bypasses the
  cache entirely — that's fine and still works.
- `luac -p` is the syntax gate (per user preference); run it before busted.
- Bench harnesses need `~/repos/github/g0t4/devtools.nvim` on the runtimepath for
  `devtools.logs.logger`, plus `os.exit(0)` or headless `nvim -l` hangs until timeout.
- cmp is NOT requireable inside `PlenaryBustedFile`; never `require("cmp")` in a test
  file. Use a stub (`fake_cmp()`) or `package.loaded["cmp"] = false`.
- `<S-CR>` uses `vim.api.nvim_feedkeys(..., "n", ...)`, i.e. **not remapped**, so it
  bypasses the menu-aware `<CR>` on purpose and still inserts a newline.
- cmp's key listeners are global; buffer config decides behavior per buffer, and
  unmatched keys fall through to their normal insert-mode meaning.
- **`<Tab>` inserts the candidate immediately** (Select behavior + `preselect = Item`),
  it does not merely highlight — that is why "type a space to select" works and why
  `<C-c>` (abort) visually rewinds the line.
- Do NOT re-offer `<CR>` as the accept key in `AskAgentInput`: the user rejected it
  (it competes with "submit the message").
- User preferences honored here: named booleans over ambiguous inline expressions
  (`local should_list_recap_names = ...`), `snake_case`, EmmyLua annotations on the new
  helpers, commit with `--author="qwen<wes.mcclure+qwen@gmail.com>"`.
