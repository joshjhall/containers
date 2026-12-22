---
name: bash-env-breaks-path-stubs
description: This container sets BASH_ENV=/etc/bash_env which rebuilds PATH, re-exports drumknott's GIT_CONFIG_COUNT and defines log_message on every non-interactive bash; PATH-stub tests must clear BASH_ENV, git overrides must use GIT_CONFIG_PARAMETERS, feature-lib tests must stub logging (CI has none); `flock -c` leaks the lock to orphaned bash_env children
metadata:
  node_type: memory
  type: project
  originSessionId: 93eb7efa-ab86-4b09-a924-c7947d3845d6
  modified: 2026-11-26T17:42:45.323Z
---

In this dev container, `BASH_ENV=/etc/bash_env` is set, so **every
non-interactive `bash` invocation sources `/etc/bash_env`, which REBUILDS
`PATH`** (prepends `/opt/fzf/bin`, restores `/usr/bin/...`, etc.).

Consequence for tests: a test that puts a **stub binary on PATH** to intercept a
command (e.g. a fake `tmux` for the workflow plugin's `golem-gate-watch.sh
--once-panes`, or the jq-absent stub in
`tests/unit/claude/test_golem_notify.sh`) will find its stub
**silently dropped** — the script under test re-resolves the real binary because
`/etc/bash_env` rebuilt PATH at the script's own bash startup. The symptom is
maddening: `command -v tmux` from the parent shell points at the stub, but the
child script still hits the real one.

**Fix:** clear `BASH_ENV` for the stubbed invocation. Either
`/usr/bin/env BASH_ENV='' PATH="$stub:$PATH" <script>` (note: `env VAR=''`, NOT a
bare `BASH_ENV=` bash-assignment prefix — shellcheck SC1007 flags the latter), or
`/usr/bin/env -i BASH_ENV= PATH="$stub" <script>` when you also need a pristine
environment. Verified while writing `tests/unit/bin/golem-gate-watch.sh` (#618).

**Same trap for git config (#1789):** `/etc/bash_env` also runs
`/etc/bashrc.d/90-drumknott.sh`, which re-exports `GIT_CONFIG_COUNT=8`
(`commit.gpgsign=true` + the drumknott `gpg.ssh.program`) in every
non-interactive bash. So an override appended as `GIT_CONFIG_KEY_8=…` /
`GIT_CONFIG_COUNT=9` is silently dropped in any child bash (lefthook hooks, test
suites) and signing comes back on. Put git overrides in `GIT_CONFIG_PARAMETERS`
instead (drumknott doesn't touch it; git reads it after the COUNT entries) — that
is how `tests/framework.sh` disables test-commit signing. Corollary: when a test
"fails" with `drumknott: profile github-personal is locked on the host`, check
the holder (`/run/drumknott/github-personal/holder.log`, ping `token.sock`)
before believing it — drumknott prints that for ANY failed ping, not just a real
lock. Suites that `unset GIT_CONFIG_PARAMETERS` lose the override (#1794).
Related: [[golem-supervised-auto-mode]].

**It also leaks shell FUNCTIONS (#1798).** `/etc/bash_env` defines
`log_message` (and friends) in every non-interactive bash, so a unit test that
sources a feature library guarded by `declare -f log_message || return 1`
(e.g. `lib/features/lib/install-github-release.sh`) loads fine locally and is
refused on the CI runner. With a `source ... || true`, that surfaced in CI only
as `install_github_release: command not found`. **How to apply:** stub the
logging API *before* sourcing a feature lib, never `|| true` the source, and
reproduce CI with `env -i HOME="$HOME" PATH=/usr/local/bin:/usr/bin:/bin bash
--noprofile --norc <test>`.

**It also turns `flock -c` into a lock leak (#1831).** `flock FILE -c CMD` runs
`$SHELL -c`, which sources `/etc/bash_env` and forks about 46 helpers that all
inherit the locked fd. One comsub subshell exits about 1ms *after* flock does,
so a "successful" probe leaves its own lock held, and the next `flock -n` gets
EAGAIN. `fuser` and `/proc/locks` find nothing, because the orphan is gone
before they look. In a repro that was 126/640 failures, and 0 with BASH_ENV
unset. **How to apply:** in tests, never use `flock -c`. Exec the command
directly with `-o` (`flock -n -o "$lock" true`, `flock -o "$lock" sleep 30`).
When a lock shows as "held" with no holder, strace the probe
(`strace -f -tt -e trace=clone,exit_group`) and look for a child that exits
after its parent.

**Interactive/login probe shells leak REAL credentials (#1893).** Emulating an
editor env probe (`bash -lic env`) with `env -i BASH_ENV= PATH="$stub:..."` is
not enough: `-l` sources `/etc/profile` and `-i` sources `/etc/bash.bashrc`
(even with `--rcfile`), and both rebuild PATH. A rc snippet that runs
`gh auth token` then hits the container's **real** `gh`, and a real PAT lands in
the test output, which also showed up once in a session transcript and had to be
rotated. **How to apply:** run `bash --noprofile --rcfile <wrapper> -ic env`,
where the wrapper first re-pins `PATH=<stub dir>:/usr/bin:/bin` and only then
sources the test `~/.bashrc`. Never print the token in an assertion. Classify
it as `none`/`stub`/`other` and assert on the class (see `_probe_token` in
`tests/unit/runtime/setup-gh.sh`). Pipe ad-hoc test output through a
`gh[opsu]_|github_pat_|glpat-` redaction `sed` while debugging.
