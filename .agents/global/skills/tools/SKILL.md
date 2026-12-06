---
name: tools
description: Build or maintain Wes's custom command-line tools, especially Python CLIs in the dotfiles wes_package project, their Xonsh completions, and their help examples.
---

## Python tools

- The shared Python project is `$WES_DOTFILES/tools/wes_package`. If `WES_DOTFILES` is unset, look for a sibling `dotfiles` checkout. Read its `pyproject.toml` and `README.md` before deciding where a change belongs.
- Follow existing entry points in `[project.scripts]`. Use a small `main(argv=None)` for command-line parsing and stream handling. Keep reusable logic importable under `wes/` so other tools can call it directly. Look there for existing syntax and terminal rendering before adding another implementation.
- The editable global install is `uv tool install --editable .` from `tools/wes_package`. Source changes are live in an editable install. If you add or change a console script, verify the installed command and refresh the install as needed.
- For Xonsh completion, follow `tools/wes_diff/xompletions/__init__.py` inside the package. Give each command one completion registration, reuse its argument parser for flags, and look up changing values in process. For abbreviation changes, verify the expansion and cursor position when relevant.
- Follow the owning repo's test instructions. Colocate Python tests as `<module>_test.py` and check the public CLI or library entry point for the behavior you changed.

## Help that explains why the tool exists

Keep `--examples` populated as a concise catalog of why to reach for the tool. Group examples by what Wes is trying to do. For each major workflow, choose a representative, copyable command. Give distinct integrations their own group when the distinction helps Wes find a feature again.

Update the examples when a feature changes how the tool is used. Include the same examples in `--help` when the tool has both entry points. Use `wes-diff --examples` as a working reference for grouping workflows, showing the command, and explaining the result.

For tools using `wes.syntax`, reuse `wes.syntax.cli_help.render_shell_examples` for Xonsh code fences, inline commands, and trailing shell comments. Keep prose plain and preserve copyable text in redirected output. Check the actual help output when you change the examples.
