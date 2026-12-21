#!/usr/bin/env bash
# Unit tests for lib/runtime/42-workspace-fs-health.sh: every refusal that
# %q-escapes an attacker-chosen name does so under the C locale (issue #1959).
#
# Under a UTF-8 locale, bash's %q prints non-ASCII characters raw, including
# U+202E RIGHT-TO-LEFT OVERRIDE. A directory or `gitdir:` path planted with one
# could then visually reorder a refusal line in the operator's terminal. Each
# test below plants a U+202E name for one refusal shape, runs the scan under
# LC_ALL=C.UTF-8, and checks three things:
#   - the refusal was reached;
#   - its line carries the C-locale escape \342\200\256;
#   - no raw U+202E byte sequence reached the log at all.
# Every test first proves that C.UTF-8 really applies. Without it, bash falls
# back to C, %q escapes anyway, and the test would pass without testing anything.
#
# Not covered by a dedicated test: discover_repos' SECOND symlink refusal (an
# entry swapped for a symlink between `[ -L ]` and `cd`). No seam sits between
# those two syscalls. It prints the same message through the same
# fs_health_refuse call as the depth-1 symlink test here.
#
# The unopenable-git-dir refusal's bidi test predates this suite and stays in
# workspace-fs-health-refusal-report.sh.

set -euo pipefail

# Source test framework
source "$(dirname "${BASH_SOURCE[0]}")/../../framework.sh"

# Initialize test framework
init_test_framework

# Test suite
test_suite "Workspace FS Health Bidi Name Escaping Tests"

# Shared fixtures: FS_HEALTH_SCRIPT, setup/teardown, make_repo,
# make_committed_repo, seed_outside_repo, seed_two_worktrees, plant_git_pointer,
# swap_git_stub, unenterable_git_dir_stub, assert_utf8_locale_applies,
# run_fs_health_workspace, run_fs_health_stderr, run_test_with_setup.
source "$(dirname "${BASH_SOURCE[0]}")/../../framework/helpers/workspace-fs-health.sh"

# U+202E RIGHT-TO-LEFT OVERRIDE, as raw UTF-8 bytes and as C-locale %q prints them.
RLO=$'\xe2\x80\xae'
RLO_ESCAPED='\342\200\256'

# Assert the refusal was reached, that its line escapes the planted U+202E,
# and that no raw U+202E appears anywhere in the output.
#
# Checks the escape on the refusal's OWN line, so an escape printed by some
# other line cannot satisfy it.
#
# Pass --line-only as $3 to check for a raw U+202E on the refusal line alone
# rather than the whole log (see test_git_dir_changed_warning_escapes_bidi).
#
# Args: $1 = scan output, $2 = fixed text identifying the refusal line,
#       $3 = optional --line-only
assert_refusal_escapes_bidi() {
    local output="$1" refusal="$2" scope="${3:-}" line
    line=$(command printf '%s\n' "$output" | LC_ALL=C command grep -F -- "$refusal" || true)
    assert_contains "$line" "$refusal" \
        "Fixture: the planted name must reach the '$refusal' refusal"
    assert_contains "$line" "$RLO_ESCAPED" \
        "The '$refusal' refusal must print the planted U+202E C-locale escaped"
    local checked="$output"
    [ "$scope" = "--line-only" ] && checked="$line"
    assert_equals "0" "$(command printf '%s' "$checked" | LC_ALL=C command grep -c "$RLO" || true)" \
        "No raw U+202E may reach the log from the '$refusal' refusal"
}

# ============================================================================
# Depth-1 discovery (workspace scope)
# ============================================================================

test_symlink_refusal_escapes_bidi() {
    assert_utf8_locale_applies
    local ws="$TEST_TEMP_DIR/ws-bidi-link"
    seed_outside_repo
    command mkdir -p "$ws"
    command ln -s "$OUTSIDE_REPO" "$ws/link${RLO}name"

    local output
    output=$(LC_ALL=C.UTF-8 run_fs_health_workspace "$ws" insensitive)

    assert_refusal_escapes_bidi "$output" "is a symlink — not following it"
}

test_neither_own_refusal_escapes_bidi() {
    assert_utf8_locale_applies
    local ws="$TEST_TEMP_DIR/ws-bidi-neither"
    seed_outside_repo
    plant_git_pointer "$ws/ptr${RLO}name" "$OUTSIDE_REPO/.git"

    local output
    output=$(LC_ALL=C.UTF-8 run_fs_health_workspace "$ws" insensitive)

    assert_refusal_escapes_bidi "$output" "is neither this entry's own .git"
}

test_registered_to_refusal_escapes_bidi() {
    # An impostor entry whose pointer names a real worktree's admin dir. That
    # admin dir's back-pointer names the real worktree, not the impostor.
    assert_utf8_locale_applies
    local ws="$TEST_TEMP_DIR/ws-bidi-registered"
    make_committed_repo "$ws/repo"
    git -C "$ws/repo" worktree add -q "$ws/real-wt" -b bidi-reg >/dev/null 2>&1
    local wt_gitdir
    wt_gitdir=$(git -C "$ws/real-wt" rev-parse --absolute-git-dir 2>/dev/null)
    plant_git_pointer "$ws/impostor${RLO}name" "$wt_gitdir"

    local output
    output=$(LC_ALL=C.UTF-8 run_fs_health_workspace "$ws" sensitive)

    assert_refusal_escapes_bidi "$output" "not to this entry — not repairing"
}

test_unenterable_git_dir_refusal_escapes_bidi() {
    assert_utf8_locale_applies
    local ws="$TEST_TEMP_DIR/ws-bidi-unenterable"
    make_committed_repo "$ws/app${RLO}name"
    unenterable_git_dir_stub

    local output
    output=$(LC_ALL=C.UTF-8 run_fs_health_workspace "$ws" insensitive)

    assert_refusal_escapes_bidi "$output" "git dir cannot be entered"
}

# ============================================================================
# Children of a validated root: linked worktrees and submodules (single scope)
# ============================================================================

test_worktree_unregistered_refusal_escapes_bidi() {
    # The worktree's pointer names a repo outside the common dir; that git dir's
    # path carries the U+202E.
    assert_utf8_locale_applies
    local victim="$TEST_TEMP_DIR/vic${RLO}tim"
    make_committed_repo "$victim"
    seed_two_worktrees
    plant_git_pointer "$PROJECT_ROOT/.worktrees/x" "$victim/.git"

    local output
    output=$(LC_ALL=C.UTF-8 run_fs_health_stderr sensitive)

    assert_refusal_escapes_bidi "$output" "is not registered under"
}

test_worktree_back_pointer_refusal_escapes_bidi() {
    # x's pointer names y's admin dir, whose back-pointer is rewritten to a
    # U+202E-named directory: x must be refused and that name printed.
    assert_utf8_locale_applies
    seed_two_worktrees
    local admin_y hostile
    admin_y=$(git -C "$PROJECT_ROOT/.worktrees/y" rev-parse --absolute-git-dir)
    hostile="$TEST_TEMP_DIR/evil${RLO}name"
    command mkdir -p "$hostile"
    plant_git_pointer "$PROJECT_ROOT/.worktrees/x" "$admin_y"
    command printf '%s\n' "$hostile/.git" >"$admin_y/gitdir"

    local output
    output=$(LC_ALL=C.UTF-8 run_fs_health_stderr sensitive)

    assert_refusal_escapes_bidi "$output" "not to this worktree — not repairing"
}

# Commit a gitlink `vendor` in PROJECT_ROOT, cloned from a fresh origin repo.
add_vendor_submodule() {
    local origin="$TEST_TEMP_DIR/sub-origin-bidi"
    make_committed_repo "$origin"
    git -C "$PROJECT_ROOT" -c protocol.file.allow=always \
        submodule add -q "$origin" vendor >/dev/null 2>&1
    git -C "$PROJECT_ROOT" commit -qm "add submodule" >/dev/null 2>&1
    assert_contains "$(git -C "$PROJECT_ROOT" ls-files -s vendor)" "160000" \
        "Fixture: vendor must be a gitlink"
}

test_submodule_path_refusal_escapes_bidi() {
    assert_utf8_locale_applies
    local hostile="$TEST_TEMP_DIR/sub${RLO}target"
    make_committed_repo "$hostile"
    add_vendor_submodule
    command rm -rf "$PROJECT_ROOT/vendor"
    command ln -s "$hostile" "$PROJECT_ROOT/vendor"

    local output
    output=$(LC_ALL=C.UTF-8 run_fs_health_stderr insensitive)

    assert_refusal_escapes_bidi "$output" "submodule path resolves to"
}

test_submodule_git_dir_refusal_escapes_bidi() {
    assert_utf8_locale_applies
    local victim="$TEST_TEMP_DIR/vic${RLO}tim"
    make_committed_repo "$victim"
    add_vendor_submodule
    plant_git_pointer "$PROJECT_ROOT/vendor" "$victim/.git"

    local output
    output=$(LC_ALL=C.UTF-8 run_fs_health_stderr insensitive)

    assert_refusal_escapes_bidi "$output" "is outside the repo that owns it"
}

# ============================================================================
# Per-repo diagnostics
# ============================================================================

test_git_dir_changed_warning_escapes_bidi() {
    # The pinned git dir is replaced just before the ignorecase write. The
    # warning names that git dir, which carries the U+202E through the entry.
    assert_utf8_locale_applies
    local ws="$TEST_TEMP_DIR/ws-bidi-dirswap" app
    app="$ws/app${RLO}name"
    make_committed_repo "$app"
    seed_outside_repo

    local action="$TEST_TEMP_DIR/bidi-dirswap-action.sh"
    LC_ALL=C command printf 'mv %q %q && ln -s %q %q\n' \
        "$app/.git" "$app/.git-moved" "$OUTSIDE_REPO/.git" "$app/.git" >"$action"
    swap_git_stub --get "$action"

    local output
    output=$(LC_ALL=C.UTF-8 run_fs_health_workspace "$ws" insensitive)

    # --line-only: the "<root> is on a case-insensitive mount" line ahead of
    # this warning still echoes the root raw. That is a separate, unescaped
    # class of output, tracked in #1987.
    assert_refusal_escapes_bidi "$output" "changed during the scan" --line-only
}

test_stale_index_lock_report_escapes_bidi() {
    # The lock path and the pasteable commands are %q-quoted. A root with a
    # U+202E in its name must not reach the terminal raw through them.
    assert_utf8_locale_applies
    local PROJECT_ROOT="$TEST_TEMP_DIR/proj${RLO}name"
    make_committed_repo "$PROJECT_ROOT"
    echo "phantom" >"$PROJECT_ROOT/.git/index.lock"
    command touch -d '1 hour ago' "$PROJECT_ROOT/.git/index.lock"

    local output
    output=$(LC_ALL=C.UTF-8 run_fs_health_stderr sensitive)

    assert_refusal_escapes_bidi "$output" "stale git index lock"
    assert_refusal_escapes_bidi "$output" "Unable to create"
    assert_refusal_escapes_bidi "$output" "rm -f -- "
    assert_refusal_escapes_bidi "$output" "Then check 'git -C "
}

# ============================================================================
# The helper itself
# ============================================================================

test_refuse_restores_the_callers_locale() {
    # fs_health_refuse switches to the C locale only for its own printf. If it
    # leaked, every refusal test above would still pass, but the rest of the
    # scan would quietly run under C. Proven by character semantics, not just
    # the variable: under C.UTF-8 the two-byte U+009B is ONE character.
    assert_utf8_locale_applies
    local fragment after
    fragment="$(dirname "$FS_HEALTH_SCRIPT")/lib/workspace-fs-health-repo-tree.sh"
    after=$(LC_ALL=C.UTF-8 bash -c '
        source "$1"
        fs_health_refuse "%q\n" "$2" 2>/dev/null
        x=$'"'"'\xc2\x9b'"'"'
        command printf "%s|%s" "$LC_ALL" "${#x}"
    ' _ "$fragment" "$RLO")
    assert_equals "C.UTF-8|1" "$after" \
        "The caller's UTF-8 locale must be back in force after fs_health_refuse returns"

    # The usual production shape: LC_ALL unset, the locale coming from LANG.
    # Unwinding the local must UNSET LC_ALL again, not leave it as C or empty.
    after=$(command env -u LC_ALL LANG=C.UTF-8 bash -c '
        source "$1"
        fs_health_refuse "%q\n" "$2" 2>/dev/null
        x=$'"'"'\xc2\x9b'"'"'
        command printf "%s|%s" "${LC_ALL-unset}" "${#x}"
    ' _ "$fragment" "$RLO")
    assert_equals "unset|1" "$after" \
        "With LC_ALL unset, fs_health_refuse must leave it unset and the LANG locale in force"
}

# ============================================================================
# Run all tests
# ============================================================================

run_test_with_setup test_symlink_refusal_escapes_bidi "The symlink refusal escapes bidi in the name"
run_test_with_setup test_neither_own_refusal_escapes_bidi "The neither-own refusal escapes bidi in the name"
run_test_with_setup test_registered_to_refusal_escapes_bidi "The registered-to refusal escapes bidi in the name"
run_test_with_setup test_unenterable_git_dir_refusal_escapes_bidi "The unenterable-git-dir refusal escapes bidi in the name"
run_test_with_setup test_worktree_unregistered_refusal_escapes_bidi "The worktree containment refusal escapes bidi"
run_test_with_setup test_worktree_back_pointer_refusal_escapes_bidi "The worktree back-pointer refusal escapes bidi"
run_test_with_setup test_submodule_path_refusal_escapes_bidi "The submodule path refusal escapes bidi"
run_test_with_setup test_submodule_git_dir_refusal_escapes_bidi "The submodule git-dir refusal escapes bidi"
run_test_with_setup test_git_dir_changed_warning_escapes_bidi "The changed-git-dir warning escapes bidi"
run_test_with_setup test_stale_index_lock_report_escapes_bidi "The stale index.lock report escapes bidi"
run_test_with_setup test_refuse_restores_the_callers_locale "fs_health_refuse restores the caller's locale"

# Generate test report
generate_report
