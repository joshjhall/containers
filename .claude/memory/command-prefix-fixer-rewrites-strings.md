---
name: command-prefix-fixer-rewrites-strings
description: "bin/enforce-command-prefix.sh adds the command prefix inside quoted strings too; never run it on extensionless setup-* scripts"
type: feedback
metadata:
  node_type: memory
  type: feedback
  modified: 2026-12-22T06:38:43.433Z
  originSessionId: 203e16d6-56ef-475f-969a-04641ea0d218
---

`bin/enforce-command-prefix.sh` (the lefthook `enforce-command-prefix` fixer,
`stage_fixed: true`) is a line-level awk rewrite with no shell parsing. It adds
`command` before `ls|cat|grep|sed|awk|head|tail|find|sort|wc|tr|cut|tee`
wherever one follows a blank, `|`, `&&`, `||`, `;` or `$(`, **including inside
quoted strings**. A test's expected-output literal such as `"a | tr -d x"`
silently becomes `"a | command tr -d x"`, and the assertion then compares
against text the code never produces.

The hook glob is `{lib,bin,tests}/**/*.sh`, so the extensionless runtime
commands (`lib/runtime/commands/setup-gh`, `setup-glab`, …) are never fixed
automatically. Do not run the script on them by hand: they embed
`_LEGACY_SNIPPET`, a verbatim copy of an old rc block that must match
byte-for-byte to be detected and removed, and the fixer breaks that match.

**Why:** both failures look like unrelated test breakage after a commit, because
the hook rewrote staged text the author never touched.

**How to apply:**

- Mark an expected-output line that must keep a bare command name with the
  inline suppression marker `# enforce-command-prefix: off`.
- After a commit, check `git show --stat` for files the hook re-staged.
- Never pass extensionless `setup-*` scripts to the fixer.

Related: [[bash-env-breaks-path-stubs]], [[assertions-must-discriminate]].
