---
name: unset-git-config-drops-signing
description: "Unsetting GIT_CONFIG_* to run containers-db scanner tests also drops commit signing and identity; never commit in that same shell call"
type: feedback
---

The session's `GIT_CONFIG_*` variables carry the commit identity and SSH
signing. containers-db scanner tests refuse to run while they are set, so they
get unset for the test run. A `git commit` later in the same Bash call is then
unsigned and authored by "Devcontainer" at localhost.

**Why:** On containers-db PR #701 (2026-12-22) two of six commits went out this
way. `main` requires signatures, so GitHub showed the green PR as `BLOCKED`, and
fixing it took a force-push that needed the user's OK.

**How to apply:** Wrap the unset in a subshell around the tests only, and commit
in a separate call. Before pushing, check that every commit's author is right.
`mergeStateStatus: BLOCKED` with green checks: look at
`gh api repos/{owner}/{repo}/pulls/{n}/commits` for `verification.verified`.
Related: [[bash-env-breaks-path-stubs]], [[git-env-leak-breaks-worktree-tests]].
