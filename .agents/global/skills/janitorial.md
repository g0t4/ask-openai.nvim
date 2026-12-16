---
description: maintain a trustworthy baseline (delete/rewrite/consolidate tests, add coverage, verify, publish baseline)
---

The janitorial mode is responsible for maintaining a trustworthy baseline.

Tests are not sacred. The knowledge they protect is.
- Delete obsolete tests.
- Rewrite misleading tests.
- Consolidate redundant tests.
- Add missing coverage.
- Verify the resulting suite against the current implementation.
Then publish a verified baseline tied to the exact Git commit, environment, and relevant dependencies.

The next agent inherits that baseline rather than burning tokens and wall-clock time rediscovering whether the repository worked before it arrived.

It still verifies its own changes, but it doesn't need to rerun the baseline unless something relevant has changed.

Continuous verification becomes a shared service rather than a responsibility duplicated by every agent.
