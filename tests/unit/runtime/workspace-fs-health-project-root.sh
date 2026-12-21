#!/usr/bin/env bash
# Unit tests for lib/runtime/42-workspace-fs-health.sh — PROJECT_ROOT gets the
# same root validation as WORKSPACE_ROOT (issue #922), and a relative
# PROJECT_ROOT is still scanned and still repairs its linked worktrees.
#
# Split out of workspace-fs-health-pinning.sh (issue #1955); independent of the
# pinning races there.

set -euo pipefail

# Source test framework
source "$(dirname "${BASH_SOURCE[0]}")/../../framework.sh"

# Initialize test framework
init_test_framework

# Test suite
test_suite "Workspace FS Health PROJECT_ROOT Validation Tests"

# Shared fixtures: FS_HEALTH_SCRIPT, FS_HEALTH_ENV_FILE, setup/teardown,
# get_ignorecase_at, stale_stat_stub, run_fs_health_stderr, run_test_with_setup.
source "$(dirname "${BASH_SOURCE[0]}")/../../framework/helpers/workspace-fs-health.sh"

# ============================================================================
# Root validation parity: PROJECT_ROOT gets the WORKSPACE_ROOT denylist
# ============================================================================

# Run in single scope on a given PROJECT_ROOT. Returns stderr, then the exit
# code on a final line of its own.
# Args: $1 = PROJECT_ROOT value
run_single_root() {
    local rc=0 out
    out=$(PROJECT_ROOT="$1" run_fs_health_stderr sensitive) || rc=$?
    command printf '%s\nrc=%s\n' "$out" "$rc"
}

test_project_root_slash_is_refused() {
    local output
    output=$(run_single_root /)
    assert_contains "$output" "refusing to scan PROJECT_ROOT='/'" \
        "PROJECT_ROOT=/ must be refused like WORKSPACE_ROOT=/"
    assert_contains "$output" "rc=0" "A refused root must never fail startup"
}

test_project_root_system_dir_is_refused() {
    local output
    output=$(run_single_root /home/)
    assert_contains "$output" "'/home' is a system directory" \
        "A system directory as PROJECT_ROOT must be refused"
}

test_project_root_refusal_clears_snapshot() {
    command echo "PROJECT_ROOT='/old'" >"$FS_HEALTH_ENV_FILE"
    run_single_root / >/dev/null
    assert_file_not_exists "$FS_HEALTH_ENV_FILE" \
        "The hourly leg must not inherit a root this run refused"
}

test_project_root_relative_still_scanned() {
    # Deliberately NOT given the workspace scope's absolute-path rule:
    # `workspace-fs-health .` is a supported on-demand call.
    (cd "$PROJECT_ROOT" && PROJECT_ROOT=. run_fs_health_stderr insensitive) >/dev/null
    assert_equals "true" "$(get_ignorecase_at "$PROJECT_ROOT")" \
        "A relative PROJECT_ROOT must still be repaired in single scope"
}

test_project_root_relative_repairs_worktree() {
    # A relative PROJECT_ROOT reaches fs_git as a relative root. --work-tree is
    # resolved AFTER -C, so spelling it as the root named <root>/<root>:
    # `rev-parse --show-toplevel` then answered a directory that does not exist,
    # repair_linked_worktrees' `cd` into it failed, and the walk returned
    # without a word — every linked worktree went unrepaired. '.' hides this
    # ('.' doubled is still '.'), so the root here is a bare relative NAME.
    #
    # Asserted through a worktree-only stale symlink: core.ignorecase lives in
    # the shared config, and `ls-files` tolerates the doubled work tree, so
    # neither discriminates (both mutation-checked).
    command ln -s f.txt "$PROJECT_ROOT/AGENTS.md"
    echo "content" >"$PROJECT_ROOT/f.txt"
    git -C "$PROJECT_ROOT" add -A >/dev/null 2>&1
    git -C "$PROJECT_ROOT" commit -qm "seed link" >/dev/null 2>&1
    git -C "$PROJECT_ROOT" worktree add -q "$PROJECT_ROOT/.worktrees/x" -b wt-rel >/dev/null 2>&1
    assert_file_exists "$PROJECT_ROOT/.worktrees/x/AGENTS.md" \
        "Fixture: the linked worktree must carry the tracked symlink"

    local output
    output=$(cd "${PROJECT_ROOT%/*}" &&
        FS_HEALTH_STAT="$(stale_stat_stub AGENTS.md)" PROJECT_ROOT="${PROJECT_ROOT##*/}" \
            run_fs_health_stderr sensitive)
    assert_contains "$output" "refreshed .worktrees/x/AGENTS.md" \
        "A linked worktree under a relative PROJECT_ROOT must still be repaired"
}

# ============================================================================
# Run all tests
# ============================================================================

run_test_with_setup test_project_root_slash_is_refused "PROJECT_ROOT=/ is refused"
run_test_with_setup test_project_root_system_dir_is_refused "PROJECT_ROOT system directory is refused"
run_test_with_setup test_project_root_refusal_clears_snapshot "PROJECT_ROOT refusal clears the snapshot"
run_test_with_setup test_project_root_relative_still_scanned "Relative PROJECT_ROOT still scanned"
run_test_with_setup test_project_root_relative_repairs_worktree "Relative PROJECT_ROOT still repairs its linked worktrees"

# Generate test report
generate_report
