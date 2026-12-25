# Python tests

Put new Python tests beside the module they cover and name them `<module>_test.py`.
Name test functions `test_<behavior>`. Use `<topic>_experiment.py` for exploratory scripts.
Use pytest's normal discovery for the default suite.

`experiments/` contains archived manual experiments. Skip this directory when discovering or running the full Python or Lua test suite. Run an experiment only when explicitly requested.

Put Lua tests next to their modules as `<module>_test.lua`. Run them with `just test-lua` (wraps `make tests`).
Run live integration cases explicitly with `just test-live`.
Use `<module>_test.ts` for TypeScript tests. Run web viewer tests with `just test-web` or `npm test` from `tools/chat_viewer_web`.
Use `just test-python` for the default Python suite and `just test-rag` for
local RAG checks. The justfile in `lua/ask-openai/rag` uses the plugin
environment for client tests and the Linux GPU environment for serving.

# Model output whitespace is syntax

Never `.trim()` (or strip) model completions/prompts before aligning, splicing, or diffing them. In the
Edit Predictions / FIM pipelines, leading whitespace *is* the code: anchor matching is exact-line, and a
trimmed completion loses its anchor's indent and silently aligns to the wrong line (or looks like a no-op
edit). Trailing whitespace splices into the hole verbatim too. If trimming seems needed for display, do it
at the render edge, never on the data the alignment consumes. (See the 1796695530 trace bug: web viewer
reported a real edit as "identical to the code shown" after `.trim()` broke the anchor.)

# Never push

Never run `git push` (or any command that publishes commits). Pushing is the user's own
checklist gate — they review first, then push. Committing locally is fine; pushing is not.
See `sensitive_review.md` for the public-repo review policy.

# Project commands

Run `just --list` in the project you're working on. Prefer an existing recipe
when it fits and inspect it with `just --show NAME`. When you find a useful
repeatable workflow, consider adding a short documented recipe to the nearest
justfile. Keep live or state-changing work explicit.
