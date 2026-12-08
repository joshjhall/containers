---
name: feedback-full-review-before-merge
description: "Never merge on a cap-stop over a narrow cycle or an ad-hoc review (incl. cross-repo PRs); run a full-scope review pass on the final tree first, even past REVIEW_MAX_CYCLES"
metadata:
  node_type: memory
  type: feedback
  originSessionId: 66e41fd1-0b53-402c-a820-bd6497155246
  modified: 2026-12-08T20:51:34.889Z
---

Before merging, the last clean review cycle must be a **full-scope** pass over
the exact tree being merged. A `C1-cap` stop with `capped_over=C3-narrow-zero`
(clean, but only the fix delta was reviewed) is not enough. Run another full
cycle even if that goes past `REVIEW_MAX_CYCLES`.

**Why:** On #1264 (PR #1300) the loop capped at cycle 5 on a clean narrow pass.
The operator asked for a 6th, full cycle. It found a real false positive
introduced by the cycle-4 fix (a `#.*` continuation arm matching a quoted `|
#`). That fix was reverted and cycle 7 (full) came back clean.

**A cap-stop never means "park for the operator's manual merge".** The fix is
one more full cycle, which the golem runs and then merges itself. A finding
that already existed on main and is filed as its own issue is out of scope for
the PR, not a blocker (user, 2026-11-16, on #1701 → #1698: "why do I need to
manually merge shit?").

**Cross-repo PRs too.** A golem that ships a PR in a sibling repo (e.g.
containers-db, to unblock its own issue) must run the same full ship-issue
review harness on that PR before merging — a one-off "independent code review"
subagent is not enough (user, 2026-11-30, after containers-db#659 merged on an
ad-hoc review; its full review was run retroactively).

**The reviewed diff must be the merge head's.** A clean full cycle only counts
if its diff artifact was generated *at the commit being merged*. On #1765
(PR #1827, 2026-11-30) the operator declined the merge because the scratch
`diff.txt` predated the head commit 0a366e59 (a test-only push), so "cycle 2
clean" had not reviewed the exact merge head. Before the final cycle:
`git diff $(git merge-base origin/main HEAD) HEAD` → persist as
`diff-<sha>.txt` + sha256, grep it for a symbol from the newest commit, pin
that exact range in the harness args, then request the merge.

**How to apply:** When convergence returns `rule=C1-cap` and `capped_over` is
`C3-narrow-zero` or `C8-novel`, do not auto-merge. Run one more full-diff cycle,
with no delta args and `maxCycles` raised to match. If a fix keeps generating
new blocking findings on a heuristic (for example the regex scanner in
[[grep-q-pipefail-sigpipe-needs-load]]), prefer reverting the latest arm and
deferring to a follow-up over adding more regex. Related:
[[degraded-review-gate-is-not-a-pass]],
[[empty-review-dimension-is-not-a-pass]].
