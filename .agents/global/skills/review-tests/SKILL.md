---
name: review-tests
description: Use for periodic test-suite maintenance to investigate existing failures, update or prune stale tests, and flag cases that need a decision.
---

Run the repository’s documented default suite, or the suite the user selected, before editing. Record the selection, runner exit status, and every failing test ID, including parameterized cases and collection errors. Save the full output if it is noisy. A pipeline ending in `tail` can hide both failures and the runner’s exit status.

For each failure, identify the behavior the test protects. Use callers, documented behavior, and relevant Git history to decide what still matters.

- Fix the implementation when the test exposes a regression and repairs are in scope. For a review-only request, report the regression.
- Update a stale expectation when there is evidence the intended behavior changed.
- Prune a test when its behavior was retired or another test covers the same regression. Identify the evidence for retirement or name the surviving test.
- Flag unclear expectations, intermittent failures, and missing prerequisites with the test ID, reproduction command, and decision or evidence needed.

Include passing tests in the review. Ask what concrete bug each assertion under review would catch. For a doubtful assertion, try a small reversible change that introduces that bug and check whether the test fails.

After edits, repeat the original selection under the same conditions. Compare failure IDs and check which tests were collected, skipped, or removed. Equal failure counts can hide a new regression replacing an old failure. Report what the next agent can run and any failures it should expect.
