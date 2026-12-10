Given prefill for most of my models is now 10-30K ... reading is vastly cheaper than guessing with reasoning tokens, or final content tokens, so what if we tell the model this... to just check if there's any doubt?

## Add this to sytem prompt?

> ## Don't guess
>
> On my setup, you can read a few thousand lines of code faster than you can reason through a guess. If you're unsure about
> something the repo can answer, just look! Follow every reference that could change the answer until you can show what actually
> happens and why.

Do this for any model I use that regularly gets say 10K prefill (short context at least) or bigger?

## Qwen4 observations

- Qwen4 seems to have a good grasp of what its context is and the harness it operates inside of...
- Qwen4 respectfully ran up token counts for me when asked but did so in a productive fashion (to really dive into the details of the codebase) and balanced what it read (biggest files) but then delegated medium sized files to subagents so the context didn't erupt... interesting approach
- That said, Qwen4 has a tendency to double check (especially on a follow up question, that's a good behavior to re-inforce) so this would serve to re-inforce qwen4's tendency

## EVAL FIRST

- find a way to eval this, don't blindly add (show benefit first)?
