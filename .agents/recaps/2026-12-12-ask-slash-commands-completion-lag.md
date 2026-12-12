# Recap: ask_slash_commands — completion lag + /resume_ two-step picker

## Goal

Two things, both about `AskAgent` command-line completion:

1. Diagnose and kill the lag the user felt when typing in the `AskAgent` command line
   ("it lags a lot when I type now"), suspected to be recap-name lookups running on
   every completion, with the user's own hypothesis that name lookups should be gated
   to leads that are part of a token.
2. Make `/resume_` discoverable: at a top-level `<TAB>` (e.g. `/` or `/r`) show the
   bare `/resume_` command as a hint, and only expand to the repo's recap names
   (`/resume_<name>`) once the user picks it and tabs again.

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

## Current state

- Both commits are in; working tree clean; nothing half-done.
- Test results: `prompt_parser_test` 148 pass, `recaps_test` 16 pass,
  `cmp_slash_commands_test` 6 pass, `files_test` 2 pass.
- Pre-existing failures unrelated to this work (confirmed by re-running against a
  `git stash`): `agents/messages/tx_test.lua` (3 fail), `agents/models/params_test.lua`
  (1 fail), `agents/fake_model_server_test.lua` (1 error). `make tests` as a whole is
  red for those reasons, not ours.

## Next steps

1. Live sanity check in a real nvim session: `/` `<TAB>` shows `/resume_`; accept it,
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
- User preferences honored here: named booleans over ambiguous inline expressions
  (`local should_list_recap_names = ...`), `snake_case`, EmmyLua annotations on the new
  helpers, commit with `--author="qwen<wes.mcclure+qwen@gmail.com>"`.
