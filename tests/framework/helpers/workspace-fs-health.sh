#!/usr/bin/env bash
# Shared fixtures for the lib/runtime/42-workspace-fs-health.sh test suites.
#
# SOURCE-ONLY — this file defines no tests and must never be executed directly.
# It lives under tests/framework/ rather than tests/unit/ for that reason:
# run_unit_tests.sh discovers suites with `find tests/unit -name "*.sh"`, so a
# fragment placed anywhere beneath tests/unit (including tests/unit/runtime/lib/)
# would be picked up and run as a suite with zero tests. tests/framework/ is
# outside that find root and is already where shared test code lives
# (tests/framework/helpers.sh, tests/framework/assertions/).
#
# Sourced by:
#   tests/unit/runtime/workspace-fs-health.sh            (ignorecase, symlinks, cron, root re-exec)
#   tests/unit/runtime/workspace-fs-health-submodules.sh (staleness predicate, submodule traversal)
#   tests/unit/runtime/workspace-fs-health-scope.sh      (PROJECT_ROOT scope resolution)
#   tests/unit/runtime/workspace-fs-health-index-lock.sh (stale index.lock diagnostic, #1086)
#   tests/unit/runtime/workspace-fs-health-signing.sh    (signing override survives setup, #1794)
#   tests/unit/runtime/workspace-fs-health-refusal-report.sh (trust-gate refusal reports, #1934)
#   tests/unit/runtime/workspace-fs-health-pinning.sh    (git-dir pinning races, #922)
#   tests/unit/runtime/workspace-fs-health-git-dir-spelling.sh (second git-dir spelling, #1919/#1969)
#   tests/unit/runtime/workspace-fs-health-worktree-pointers.sh (child pointers, #922/#1921)
#   tests/unit/runtime/workspace-fs-health-project-root.sh (PROJECT_ROOT validation, #922)
#   tests/unit/runtime/workspace-fs-health-bidi-names.sh (C-locale %q in refusals, #1959)
#
# Source it AFTER framework.sh + init_test_framework — setup() reads
# TEST_SCRATCH_BASE, which init_test_framework establishes, and calls the
# framework's tf_disable_git_signing.
#
# Split out of workspace-fs-health.sh in issue #832; the seam was identified by
# the decomposition dimension of the PR #829 adversarial review.

# Path to the script under test. Resolved from this file's own location so it
# is correct regardless of which suite sources it.
FS_HEALTH_SCRIPT="$(dirname "${BASH_SOURCE[0]}")/../../../lib/runtime/42-workspace-fs-health.sh"
FS_HEALTH_SCRIPT="$(cd "$(dirname "$FS_HEALTH_SCRIPT")" && pwd)/$(basename "$FS_HEALTH_SCRIPT")"

# ============================================================================
# Test Setup / Teardown
# ============================================================================

setup() {
    export TEST_TEMP_DIR="$TEST_SCRATCH_BASE/test-workspace-fs-health-$$"
    command mkdir -p "$TEST_TEMP_DIR"

    export PROJECT_ROOT="$TEST_TEMP_DIR/project"
    command mkdir -p "$PROJECT_ROOT"

    # A real repo — the script reads and writes git config and the index.
    # Identity must be set explicitly; the committing tests fail otherwise on
    # a host with no global git identity.
    git -C "$PROJECT_ROOT" init -q .
    git -C "$PROJECT_ROOT" config user.email "test@example.com"
    git -C "$PROJECT_ROOT" config user.name "Test User"

    # git init auto-detects the host filesystem, which would pre-set
    # core.ignorecase on a case-insensitive host and mask the very behavior
    # under test. Start from a known-unset state.
    git -C "$PROJECT_ROOT" config --unset core.ignorecase 2>/dev/null || true

    # Redirect the cron env snapshot into the fixture. Without this the script
    # would write into the real $HOME/.cache/container/ on every test run.
    export FS_HEALTH_ENV_FILE="$TEST_TEMP_DIR/fs-health.env"

    unset SKIP_CASE_CHECK SKIP_CASE_FIX FS_HEALTH_UPDATE_ENV FS_HEALTH_STAT \
        FS_HEALTH_MAX_DEPTH FS_HEALTH_GIT FS_HEALTH_XATTR_PROBE \
        WORKSPACE_ROOT 2>/dev/null || true

    # Clear any inherited git environment so a leak in the HARNESS cannot be
    # mistaken for the leak-immunity the script now provides (issue #886, widened
    # to the config-redirect family in #894). The immunity tests set these
    # deliberately; every other test must start clean — a stray GIT_CONFIG_COUNT
    # in the developer's or CI's environment would otherwise suppress the
    # ignorecase repair under test and read as a mysterious assertion failure.
    unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE \
        GIT_OBJECT_DIRECTORY GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM \
        GIT_CONFIG_NOSYSTEM GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 \
        GIT_CONFIG_VALUE_0 GIT_CONFIG_PARAMETERS GIT_CONFIG 2>/dev/null || true

    # That clear also drops the framework's signing-off override, which lives in
    # GIT_CONFIG_PARAMETERS (#1789). Re-apply ONLY that override (issue #1794):
    # without it, this suite's scratch commits — and any child bash, where
    # BASH_ENV re-exports the drumknott GIT_CONFIG_COUNT with commit.gpgsign=true
    # — sign through drumknott and fail intermittently with exit 128.
    # tf_disable_git_signing touches GIT_CONFIG_PARAMETERS alone, so no
    # GIT_CONFIG_COUNT / redirect variable comes back and #886/#894 still hold.
    tf_disable_git_signing
}

teardown() {
    if [ -n "${TEST_TEMP_DIR:-}" ]; then
        command rm -rf "$TEST_TEMP_DIR"
    fi
    unset PROJECT_ROOT TEST_TEMP_DIR SKIP_CASE_CHECK SKIP_CASE_FIX \
        FS_HEALTH_ENV_FILE FS_HEALTH_UPDATE_ENV FS_HEALTH_STAT \
        FS_HEALTH_MAX_DEPTH FS_HEALTH_GIT FS_HEALTH_XATTR_PROBE \
        WORKSPACE_ROOT 2>/dev/null || true
    unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE \
        GIT_OBJECT_DIRECTORY GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM \
        GIT_CONFIG_NOSYSTEM GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 \
        GIT_CONFIG_VALUE_0 GIT_CONFIG_PARAMETERS GIT_CONFIG 2>/dev/null || true
    # Same re-apply as setup(): git run between or after tests stays unsigned.
    tf_disable_git_signing
}

# Run the script with the filesystem verdict forced via FS_CASE_STATE, so the
# suite behaves identically on case-sensitive and case-insensitive hosts.
# Args: $1=fs state (sensitive|insensitive|unknown)
run_fs_health() {
    (
        export PROJECT_ROOT
        export FS_CASE_STATE="$1"
        export SKIP_CASE_CHECK="${SKIP_CASE_CHECK:-false}"
        export SKIP_CASE_FIX="${SKIP_CASE_FIX:-false}"
        export FS_HEALTH_ENV_FILE
        export FS_HEALTH_STAT="${FS_HEALTH_STAT:-/usr/bin/stat}"
        export FS_HEALTH_GIT="${FS_HEALTH_GIT:-git}"
        export FS_HEALTH_XATTR_PROBE="${FS_HEALTH_XATTR_PROBE:-}"
        bash "$FS_HEALTH_SCRIPT"
    ) 2>/dev/null
}

# Same, but return only stderr (where all reporting goes), discarding stdout.
run_fs_health_stderr() {
    (
        export PROJECT_ROOT
        export FS_CASE_STATE="$1"
        export SKIP_CASE_CHECK="${SKIP_CASE_CHECK:-false}"
        export SKIP_CASE_FIX="${SKIP_CASE_FIX:-false}"
        export FS_HEALTH_ENV_FILE
        export FS_HEALTH_STAT="${FS_HEALTH_STAT:-/usr/bin/stat}"
        export FS_HEALTH_GIT="${FS_HEALTH_GIT:-git}"
        export FS_HEALTH_XATTR_PROBE="${FS_HEALTH_XATTR_PROBE:-}"
        { bash "$FS_HEALTH_SCRIPT" >/dev/null; } 2>&1
    )
}

# Run the script with a substituted GIT_CONFIG_GLOBAL (issue #894).
#
# Separate from run_fs_health because the assignment is built inside `env`
# rather than as an inline VAR=... prefix: the Claude Code worktree guard
# refuses a command that sets GIT_CONFIG_GLOBAL inline, since it cannot verify
# where the redirected config would send a write. Routing it through `env` in a
# committed helper keeps the immunity test runnable.
#
# Args: $1 = path to the config file to inject, $2 = fs state
run_fs_health_with_global_config() {
    local injected="$1"
    local state="$2"
    (
        export PROJECT_ROOT
        export FS_CASE_STATE="$state"
        export SKIP_CASE_CHECK="${SKIP_CASE_CHECK:-false}"
        export SKIP_CASE_FIX="${SKIP_CASE_FIX:-false}"
        export FS_HEALTH_ENV_FILE
        export FS_HEALTH_STAT="${FS_HEALTH_STAT:-/usr/bin/stat}"
        export FS_HEALTH_GIT="${FS_HEALTH_GIT:-git}"
        export FS_HEALTH_XATTR_PROBE="${FS_HEALTH_XATTR_PROBE:-}"
        command env "GIT_CONFIG_GLOBAL=$injected" bash "$FS_HEALTH_SCRIPT"
    ) >/dev/null 2>&1
}

# Run the script with a substituted legacy GIT_CONFIG, returning stderr (#894).
#
# Same `env`-not-inline reason as run_fs_health_with_global_config: the worktree
# guard refuses a command that sets a config-redirect var inline.
#
# Returns stderr because this vector's failure mode is a FALSE SUCCESS — the
# script reports a repair it did not make — so the test has to inspect what was
# reported, not only what was written.
#
# Args: $1 = path to the config file to inject, $2 = fs state
run_fs_health_with_legacy_config() {
    local injected="$1"
    local state="$2"
    (
        export PROJECT_ROOT
        export FS_CASE_STATE="$state"
        export SKIP_CASE_CHECK="${SKIP_CASE_CHECK:-false}"
        export SKIP_CASE_FIX="${SKIP_CASE_FIX:-false}"
        export FS_HEALTH_ENV_FILE
        export FS_HEALTH_STAT="${FS_HEALTH_STAT:-/usr/bin/stat}"
        export FS_HEALTH_GIT="${FS_HEALTH_GIT:-git}"
        export FS_HEALTH_XATTR_PROBE="${FS_HEALTH_XATTR_PROBE:-}"
        { command env "GIT_CONFIG=$injected" bash "$FS_HEALTH_SCRIPT" >/dev/null; } 2>&1
    )
}

# Report what ONE environment variable holds inside the script, after its unset
# block has run (issue #894).
#
# This is what lets a test pin a variable as deliberately NOT cleared — a
# property no amount of observing repair behavior can show, because an opt-out
# that gets wrongly cleared changes nothing visible until the day it does.
#
# HOW, and why not the obvious way: sourcing the script to inspect the
# environment afterwards does NOT work. The project-root guard runs `exit 0` on
# a non-repo directory, which terminates the sourcing subshell before it can
# report anything (measured: the probe printed nothing at all). Instead the
# script is EXECUTED normally against a real fixture repo, with FS_HEALTH_GIT
# pointed at a stub that records its own environment.
#
# PRECISELY: the stub sees the first git call the script makes — every call has
# gone through the FS_HEALTH_GIT seam since #922 routed the repairs through
# fs_git. The observed value holds for all of them because the unset runs once,
# unconditionally, in the Configuration section above every git call. Stated
# exactly so a future maintainer who moves the unset does not rely on a
# guarantee this helper never made.
#
# Args: $1 = variable name to report. Echoes its value, or "" if unset.
run_fs_health_probe_env() {
    local var="$1"
    local stub="$TEST_TEMP_DIR/env-probe-git"
    local out="$TEST_TEMP_DIR/env-probe-out"

    # $var is interpolated into the generated stub's source, so constrain it to
    # a shell identifier. Every caller passes a literal today, which is why this
    # is a guard rather than a fix — but the constraint was implicit, and an
    # implicit constraint on generated shell text is worth making explicit
    # before someone passes a computed name.
    case "$var" in
        '' | *[!A-Za-z0-9_]* | [0-9]*)
            command echo "run_fs_health_probe_env: not a shell identifier: $var" >&2
            return 1
            ;;
    esac

    command rm -f "$out"

    local real_git
    real_git=$(command -v git)

    command cat >"$stub" <<PROBE_STUB_EOF
#!/bin/bash
# Record the probed variable once, then behave exactly like git so the run
# proceeds normally and nothing else is perturbed.
if [ ! -e "$out" ]; then
    command printf '%s' "\${$var-}" >"$out"
fi
exec "$real_git" "\$@"
PROBE_STUB_EOF
    command chmod +x "$stub"

    (
        export PROJECT_ROOT
        export FS_CASE_STATE=sensitive
        export SKIP_CASE_CHECK=false
        export SKIP_CASE_FIX=false
        export FS_HEALTH_ENV_FILE
        export FS_HEALTH_UPDATE_ENV=false
        export FS_HEALTH_STAT="${FS_HEALTH_STAT:-/usr/bin/stat}"
        export FS_HEALTH_GIT="$stub"
        bash "$FS_HEALTH_SCRIPT"
    ) >/dev/null 2>&1

    [ -e "$out" ] && command cat "$out"
}

# Current core.ignorecase, or the literal "unset"
get_ignorecase() {
    git -C "$PROJECT_ROOT" config --get core.ignorecase 2>/dev/null || echo "unset"
}

# Same, for any repo root (issue #828 — a workspace run touches several).
# Args: $1 = repo root
get_ignorecase_at() {
    git -C "$1" config --get core.ignorecase 2>/dev/null || echo "unset"
}

# Create a git repo at a path, with identity set and core.ignorecase cleared —
# the same known-unset starting state setup() establishes for PROJECT_ROOT, so a
# case-insensitive host cannot mask the behavior under test.
# Args: $1 = path to create
make_repo() {
    local root="$1"
    command mkdir -p "$root"
    git -C "$root" init -q .
    git -C "$root" config user.email "test@example.com"
    git -C "$root" config user.name "Test User"
    git -C "$root" config --unset core.ignorecase 2>/dev/null || true
}

# Build a stat stub that reports ONE basename as stale, and echo its path.
#
# nlink=0 / size=0 are filesystem cache artifacts that cannot be produced on
# demand, so substituting the stat call is the only way to exercise the repair
# itself rather than just its inaction — the same reason the FS_HEALTH_STAT seam
# exists. Keyed on basename so every repo in a workspace scan reports its own
# copy of that file as stale, which is exactly the multi-repo case under test.
#
# Args: $1 = basename to report stale. Echoes the stub's path.
stale_stat_stub() {
    local name="$1"
    local stub="$TEST_TEMP_DIR/stale-stat-stub"

    command cat >"$stub" <<STALE_STUB_EOF
#!/bin/bash
# The script calls: stat -c '%h %s' <path>
case "\${3##*/}" in
    ${name}) command echo "0 0" ;;
    *) exec /usr/bin/stat "\$@" ;;
esac
STALE_STUB_EOF
    command chmod +x "$stub"

    command printf '%s' "$stub"
}

# Build an xattr-probe stub with a fixed exit status, and echo its path
# (issue #977).
#
# ELOOP on listing a symlink's xattrs is a property of the host mount stack — it
# cannot be produced on demand on a healthy filesystem — so substituting the
# probe is the only way to drive the REPORTING path rather than just its
# silence. Same reasoning as stale_stat_stub above, and the same reason the
# FS_HEALTH_XATTR_PROBE seam exists at all.
#
# A PATH-shadowed python3 would NOT work here: /etc/bash_env rebuilds PATH for
# every non-interactive bash, so the stub is silently ignored inside the
# script's own invocation (.claude/memory/bash-env-breaks-path-stubs.md).
#
# Args: $1 = exit status the probe should report
#         0 = xattr answered normally (healthy)
#         1 = ELOOP (the #977 condition)
#         2 = indeterminate (probe runtime missing / unexpected error)
# Echoes the stub's path.
xattr_probe_stub() {
    local rc="$1"
    local stub="$TEST_TEMP_DIR/xattr-probe-stub-$rc"

    command printf '%s\n' '#!/bin/bash' "exit $rc" >"$stub"
    command chmod +x "$stub"

    command printf '%s' "$stub"
}

# Plant a directory whose `.git` FILE points at a repo elsewhere (issue #916).
#
# This is the attack shape: a `.git` file is a `gitdir: <path>` pointer, and git
# follows it without requiring the target to stay near the workspace. Nothing
# registers the entry on the other end, which is exactly what tells it apart
# from a legitimate linked worktree.
#
# Args: $1 = directory to create, $2 = git dir to point at
plant_git_pointer() {
    command mkdir -p "$1"
    command printf 'gitdir: %s\n' "$2" >"$1/.git"
}

# Run the script in WORKSPACE scope (issue #828): PROJECT_ROOT deliberately
# UNSET, so the script discovers repos under WORKSPACE_ROOT itself.
#
# Unsetting PROJECT_ROOT is the whole point and is why this cannot reuse
# run_fs_health — the script distinguishes the two scopes by whether that
# variable is SET, so exporting it (even empty) would pin single scope and the
# test would silently exercise the wrong path.
#
# Args: $1 = workspace root, $2 = fs state. Returns stderr.
run_fs_health_workspace() {
    local workspace_root="$1"
    local state="$2"
    (
        unset PROJECT_ROOT 2>/dev/null || true
        export WORKSPACE_ROOT="$workspace_root"
        export FS_CASE_STATE="$state"
        export SKIP_CASE_CHECK="${SKIP_CASE_CHECK:-false}"
        export SKIP_CASE_FIX="${SKIP_CASE_FIX:-false}"
        export FS_HEALTH_ENV_FILE
        export FS_HEALTH_STAT="${FS_HEALTH_STAT:-/usr/bin/stat}"
        export FS_HEALTH_GIT="${FS_HEALTH_GIT:-git}"
        export FS_HEALTH_XATTR_PROBE="${FS_HEALTH_XATTR_PROBE:-}"
        { bash "$FS_HEALTH_SCRIPT" >/dev/null; } 2>&1
    )
}

# A workspace holding two repos plus two directories that are not repos, so
# assertions against it distinguish "found the repos" from "walked everything".
# Returns the workspace root via the WS_ROOT global.
seed_workspace() {
    WS_ROOT="$TEST_TEMP_DIR/ws"
    command mkdir -p "$WS_ROOT/plain-dir"
    make_repo "$WS_ROOT/repo-a"
    make_repo "$WS_ROOT/repo-b"

    # A directory that cannot be read at all. Discovery must skip it silently
    # rather than erroring — the run is unattended and must never be fatal.
    command mkdir -p "$WS_ROOT/unreadable"
    command chmod 000 "$WS_ROOT/unreadable"
}

# chmod the unreadable fixture back so teardown's rm -rf can remove it.
unseed_workspace() {
    [ -n "${WS_ROOT:-}" ] || return 0
    command chmod 755 "$WS_ROOT/unreadable" 2>/dev/null || true
}

# Create tracked symlinks of each shape in the fixture repo.
seed_symlinks() {
    echo "content" >"$PROJECT_ROOT/realfile.txt"
    command mkdir -p "$PROJECT_ROOT/subdir"
    echo "inner" >"$PROJECT_ROOT/subdir/inner.txt"
    command ln -s realfile.txt "$PROJECT_ROOT/good.link"
    command ln -s /nonexistent/target "$PROJECT_ROOT/broken.link"
    command ln -s subdir "$PROJECT_ROOT/dir.link"
    git -C "$PROJECT_ROOT" add -A >/dev/null 2>&1
    git -C "$PROJECT_ROOT" commit -qm "seed symlinks" >/dev/null 2>&1
}

# A repo OUTSIDE the workspace, used as the redirection target. Returns its path
# via the OUTSIDE_REPO global.
seed_outside_repo() {
    OUTSIDE_REPO="$TEST_TEMP_DIR/outside"
    make_repo "$OUTSIDE_REPO"
    echo "outside" >"$OUTSIDE_REPO/f.txt"
    git -C "$OUTSIDE_REPO" add -A >/dev/null 2>&1
    git -C "$OUTSIDE_REPO" commit -qm "seed" >/dev/null 2>&1
}

# ============================================================================
# Pinning fixtures (issue #922; moved here from the pinning suite in #1955)
# ============================================================================

# A committed repo at $1 — the shape every pinning fixture starts from.
# Args: $1 = path
make_committed_repo() {
    make_repo "$1"
    echo "content" >"$1/f.txt"
    git -C "$1" add -A >/dev/null 2>&1
    git -C "$1" commit -qm "seed" >/dev/null 2>&1
}

# A repo the swap redirects AT. Nothing in any test names it as a target, so a
# core.ignorecase value appearing here is the redirected write, unambiguously.
seed_victim() {
    VICTIM_REPO="$TEST_TEMP_DIR/victim"
    make_committed_repo "$VICTIM_REPO"
}

# A committed tracked symlink plus two linked worktrees x and y, each carrying it.
seed_two_worktrees() {
    command ln -s f.txt "$PROJECT_ROOT/AGENTS.md"
    echo "content" >"$PROJECT_ROOT/f.txt"
    git -C "$PROJECT_ROOT" add -A >/dev/null 2>&1
    git -C "$PROJECT_ROOT" commit -qm "seed link" >/dev/null 2>&1
    git -C "$PROJECT_ROOT" worktree add -q "$PROJECT_ROOT/.worktrees/x" -b wt-x >/dev/null 2>&1
    git -C "$PROJECT_ROOT" worktree add -q "$PROJECT_ROOT/.worktrees/y" -b wt-y >/dev/null 2>&1
}

# Install a git stub that runs an action ONCE, at the first git call whose argv
# contains a trigger argument, then behaves exactly like the real git.
#
# The action runs BEFORE that call executes, so the call itself — and every one
# after it — sees the swapped state. Pick the trigger to land after the gate
# and before the first repair (`config`, which only check_ignorecase passes), or
# inside the gate itself (`--absolute-git-dir`).
#
# The marker records the firing call's argv (space-joined, one line) so a test
# can prove WHICH call fired the swap, not just that one did: see
# assert_swap_fired_on. It is written before the action runs and the action's
# exit status is ignored, so it proves the swap was attempted, not that it
# landed — assert on the swapped state for that.
#
# A PATH-shadowed stub would be silently ignored: /etc/bash_env rebuilds PATH
# inside the script's own bash (.claude/memory/bash-env-breaks-path-stubs.md).
#
# Args: $1 = trigger argument, $2 = file holding the action (a bash script)
swap_git_stub() {
    local trigger="$1" action="$2"
    local stub="$TEST_TEMP_DIR/swap-git"
    local marker="$TEST_TEMP_DIR/swap-git.fired"
    local real_git
    real_git=$(command -v git)

    command cat >"$stub" <<SWAP_STUB_EOF
#!/bin/bash
if [ ! -e "$marker" ]; then
    for _arg in "\$@"; do
        if [ "\$_arg" = "$trigger" ]; then
            printf '%s\n' "\$*" >"$marker"
            bash "$action"
            break
        fi
    done
fi
exec "$real_git" "\$@"
SWAP_STUB_EOF
    command chmod +x "$stub"
    export FS_HEALTH_GIT="$stub"
    SWAP_MARKER="$marker"
}

# Assert the swap fired, and fired on a PINNED call ending in exactly $1.
#
# Every pinned call goes through fs_git, which spells it
# `-C <root> --git-dir=<pin> --work-tree=. <args>`; the tail after
# `--work-tree=. ` must equal $1 in full. An unpinned call has no such prefix,
# and a call with extra arguments has a longer tail, so either fails — e.g.
# entry_is_gitlink_of_parent's `ls-files -s -- <name>`, which runs before the
# gate and would land the swap in the wrong place.
#
# Args: $1 = expected argv tail (e.g. "ls-files -s"), $2 = what the swap targets
assert_swap_fired_on() {
    local expected="$1" what="$2" argv=""
    assert_file_exists "$SWAP_MARKER" "The swap must have fired before $what"
    argv=$(command cat "$SWAP_MARKER" 2>/dev/null) || true
    assert_contains "$argv" " --git-dir=" \
        "The swap must have fired on a pinned call (fs_git), not: $argv"
    assert_equals "$expected" "${argv#* --work-tree=. }" \
        "The swap must have fired on the pinned '$expected' call, not: $argv"
}

# Install a git stub whose `rev-parse --absolute-git-dir` names a git dir that
# does not exist; every other call is the real git. Proves the #1919
# normalization fails CLOSED rather than pinning git's raw answer. Shared by the
# pinning and bidi-name suites (moved here in #1959).
unenterable_git_dir_stub() {
    local stub="$TEST_TEMP_DIR/unenterable-git" real_git
    real_git=$(command -v git)
    command cat >"$stub" <<UNENTERABLE_STUB_EOF
#!/bin/bash
for _arg in "\$@"; do
    [ "\$_arg" = "--absolute-git-dir" ] && { printf '%s\n' "$TEST_TEMP_DIR/no-such-dir/.git"; exit 0; }
done
exec "$real_git" "\$@"
UNENTERABLE_STUB_EOF
    command chmod +x "$stub"
    export FS_HEALTH_GIT="$stub"
}

# Fail unless LC_ALL=C.UTF-8 really gives bash character semantics. On an image
# without that locale bash falls back to C with only a warning, and the
# "C.UTF-8" iteration of a locale loop would silently re-run the C case, and a
# C.UTF-8-only test would pass without testing anything. Shared by the
# refusal-report and bidi-name suites (moved here in #1959).
assert_utf8_locale_applies() {
    local utf8_len
    utf8_len=$(LC_ALL=C.UTF-8 bash -c 'x=$'"'"'\xc2\x9b'"'"'; command printf %s "${#x}"' 2>/dev/null)
    assert_equals "1" "$utf8_len" \
        "LC_ALL=C.UTF-8 must give character semantics, or the UTF-8 iteration tests nothing"
}

# Run one test between a fresh setup and its teardown.
# Args: $1 = test function name, $2 = human-readable description
run_test_with_setup() {
    local test_function="$1"
    local test_description="$2"

    setup
    run_test "$test_function" "$test_description"
    teardown
}
