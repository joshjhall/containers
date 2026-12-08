---
name: post-pr-review-artifact-is-pr-attempt
description: "Post-PR review results are written to pr-attempt<N>.json, not attempt<N>.json — glob both before holding a golem merge for \"no post-PR review\""
metadata:
  node_type: memory
  type: feedback
  originSessionId: 4b169ba1-136d-473b-b15c-e43b539107ff
  modified: 2026-11-30T10:05:00.000Z
---

When verifying a golem's merge gate from the orchestrator, the ship-issue
harness writes **pre-PR** cycles as `attempt<N>.json` but **post-PR** cycles as
`pr-attempt<N>.json` (both under
`~/.cache/librarian-review/golem-<N>/`, each with `"phase": "pre-pr"` or
`"pr-cycle"`). Globbing only `attempt*.json` makes a clean post-PR review
invisible.

**Why:** on 2026-10-25 the orchestrator held PR #1469's merge for "no post-PR
review found" when `pr-attempt1.json` (pr-cycle 1, clean, all dimensions
engaged, covering the exact head) already existed — a wasted round-trip. The
hold on PR #1462 the same day was legitimate (no pr-cycle file at all).

**How to apply:** check `ls -t ~/.cache/librarian-review/golem-N/*attempt*.json`
and read the newest file's `phase`/`cycle`/`blocking`/`unengaged_dimensions`;
confirm its mtime is after the PR head commit. Only hold the merge if no
`pr-cycle` artifact covers the head.

**Solo (non-golem) runs write these files by hand, so keep the naming:**
save post-PR cycles as `pr-attempt<N>.json` and pre-PR as `attempt<N>.json`.
When the PR loop starts, call `review-scratch.sh path`, **not `init`**.
`init` empties the dir and deletes the pre-PR records. On #1752 (PR #1810,
2026-11-30) that happened, and the PR body then cited a "pre-PR cycle 2, 0
findings" that had no artifact on disk. The operator declined the merge until
a full-scope cycle on the exact head was persisted and the body was corrected.
Cite only artifacts that exist, by filename and run id. Related: [[feedback-full-review-before-merge]],
[[empty-review-dimension-is-not-a-pass]].
