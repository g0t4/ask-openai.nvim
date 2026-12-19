---
description: Be explicit about base offsets (_base0/_base1) for Neovim rows/lines/cols where mixed-base APIs make confusion a real bug risk.
---

# Explicit offsets for Neovim positions

When working with Neovim positions — buffer rows/lines, columns, cursor
positions, match/extent ranges, mark positions, win/tab positions — name the
variables explicitly with the base as a suffix:

- `<thing>_base0` for 0-based (e.g. `cursor_line_base0`, `start_col_base0`)
- `<thing>_base1` for 1-based (e.g. `cursor_line_base1`, `token_base1`)

Combine with the axis when helpful: `_line_` / `_row_` vs `_col_`, and
qualify the source/scope like `anchor_buffer_line_base0`,
`current_turn_start_line_base0`.

## Why

Neovim's APIs mix bases constantly, and silent off-by-one bugs are the result:

- `vim.fn.getcurpos()` / `getpos()`: `(bufnum, lnum, col, off)` — **lnum is
  base1, col is base0** in the same tuple.
- `vim.api.nvim_win_get_cursor()`: returns `{line_base1, col_base0}`.
- `vim.api.nvim_buf_get_lines()` / `nvim_buf_set_text()`: line indexes are
  **base0**, and end positions are **exclusive** (unlike Lua's `string.sub`
  which is base1, inclusive).
- `string.find`/`string.sub` results are **base1, inclusive**; feed them back
  into buffer APIs and you must convert.
- LSP positions (`textDocument/...`) are **base0** line/character offsets,
  not `lnum`-style base1 lines.
- `vim.fn.byteidx()`/`vim.str_utfindex()` vs `strdisplaywidth` etc. differ in
  units and offsets.

When a local holds a converted value, the name should say so — that conversion
is exactly the spot an off-by-one hides.

## Not for general Lua

This applies to Neovim row/col/position values where the base is ambiguous or
mixed across APIs. Don't decorate ordinary Lua data with `_base1` just because
`ipairs`/`#`/`table` are 1-based by convention — e.g. loop counters, array
indices into plain tables, token counts — unless mixing with a Neovim API in
the same scope makes the base genuinely confusable (e.g. a base1 table index
that gets passed to a base0 buffer call).

## When writing comments

Also worth annotating exclusivity where relevant, e.g.
`-- 0indexed, END-EXCLUSIVE`, since base and inclusivity are separate axes that
trip us up independently.
