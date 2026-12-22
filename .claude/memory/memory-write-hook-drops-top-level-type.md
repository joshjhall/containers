---
name: memory-write-hook-drops-top-level-type
description: "A memory written with the Write tool loses its top-level type key, and the OKF bundle gate only scans tracked files"
type: feedback
metadata:
  node_type: memory
  type: feedback
  modified: 2026-12-22T07:00:00.000Z
---

Writing a new `.claude/memory/*.md` with the Write tool triggers a hook that
rewrites the frontmatter: it moves `type` under `metadata:` and drops the
top-level `type` key. The OKF scanner
(`check-okf-conformance/patterns.sh`) requires `type` at the top level (§4.1),
so the file is reported as `okf-missing-type` and `okf-missing-type` rises past
`tests/unit/okf-memory-bundle.baseline`.

Running `tests/unit/okf-memory-bundle.sh` before `git add` does not catch it,
because `run_scan` scans **tracked** files only (`git ls-files`). The failure
first appears in the pre-push `unit-tests` hook, after the commit exists.

**Why:** a new memory passed the gate locally, was committed, and then the push
was rejected (PR #2037).

**How to apply:**

- Write new memory files with a shell heredoc, or re-check the frontmatter
  right after a Write: `name`, `description`, `type` must all be top-level.
- `git add` the new file before running `tests/unit/okf-memory-bundle.sh`.
- To find the offender, run the scanner on a list file:
  `MEMORY_BUNDLE_ROOT=$PWD/.claude/memory bash <patterns.sh> <list>`.

Related: [[command-prefix-fixer-rewrites-strings]].
