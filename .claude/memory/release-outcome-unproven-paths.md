---
name: release-outcome-unproven-paths
description: "Release retry and the Sign Images job had not run live as of 2026-12-27; check the next v* tag, and the CI App token's Actions: write"
type: project
metadata:
  node_type: memory
  type: project
  modified: 2026-12-27T20:30:00Z
---

PR #2089 (2026-12-27) added `release-outcome.yml` and split `Sign Images` out of
`Create Release`. Its announcement path worked live on v4.24.1. Two paths had
only unit tests behind them at that point:

- **The automatic retry after a runner shortage.** It re-runs the tag's CI with a
  token from the CI App (until 2026-12-30: `AUTO_PATCH_TOKEN`), which needs
  Actions: write. `AUTO_PATCH_TOKEN` never had it: run 52237661270 (2026-12-28)
  got a 403 on all 18 evidence dispatches, hidden by `continue-on-error`. The App
  has it, but no retry has run live yet.
- **`Sign Images` handing its files to `Create Release`.** v4.24.1 ran the old
  workflow from its own tag, so the first tag after it is the first real run.

**Why:** a tag runs the workflow files it contains, and `workflow_run` only uses
the copy on main, so neither path could be tried from a PR.

**How to apply:** after the next `v*` tag, check that the release has 21 assets
(12 stibbons files, 4 SBOMs, 4 provenance files, `image-digests.txt`). After the
next macOS shortage, check that a second run attempt started by itself. Delete
this memory once both have worked. macOS shortages can outlast the 10 attempts:
the one on 2026-12-23 lasted over 8 hours. Related:
[[ci-stays-on-github-hosted-runners]], [[zero-checks-is-not-green]].
