---
name: cross-repo-harness-review
description: How to run the ship-issue review harness on another repo's PR (e.g. containers-db) from a containers worktree, and how to prove the inline diff reached reviewers intact
type: project
metadata:
  type: project
---

The ship-issue `workflow.js` harness can only be staged under the session cwd, so a review of a
sibling-repo PR (containers-db) runs from a containers worktree. Recipe used on containers-db#659
(2026-11-30):

- Check out the reviewed commit in a detached worktree of the OTHER repo
  (`git -C /workspace/containers-db worktree add --detach .worktrees/review-<PR> <sha>`); never the
  main checkout. Remove it afterwards.
- Run `pre-review-gates.sh`, `review-route.sh` and `review-scratch.sh` from that checkout; stage the
  harness from the containers worktree.
- Reviewers would otherwise read the cwd repo: put the checkout path + exact diff range in
  `issue.title` and at the top of `conventionsDigest`, plus the issue's acceptance criteria
  (an `issue.number` lookup would hit the wrong repo).
- `diff` must be byte-faithful and is hand-typed into the Workflow args. Verify it after dispatch:
  each reviewer transcript (`subagents/workflows/<run>/agent-*.jsonl`, first line) embeds the diff
  as a JSON string literal starting `"diff --git` — `json.JSONDecoder().raw_decode` it and compare
  to `git diff`. A transcription slip happened once; TaskStop and re-dispatch.
- Expect several full cycles: `C8-novel` keeps `continue` while each cycle surfaces new low
  deferrables; it stopped at cycle 4 on `C5-refuted-only`.

**Why:** the operator requires the full harness on cross-repo PRs too ([[feedback-full-review-before-merge]]).
**How to apply:** follow the recipe above; file deferrables in the other repo, not this one.
