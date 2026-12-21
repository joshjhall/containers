#!/usr/bin/env bash
# Unit tests for lib/runtime/42-workspace-fs-health.sh — a second spelling of a
# pinned git dir is still the same dir, and an unenterable one is never pinned
# (issue #1919).
#
# Split out of workspace-fs-health-pinning.sh (issue #1969): these tests share
# nothing with the pinning races there beyond the fixtures, which live in the
# shared helper.

set -euo pipefail

# Source test framework
source "$(dirname "${BASH_SOURCE[0]}")/../../framework.sh"

# Initialize test framework
init_test_framework

# Test suite
test_suite "Workspace FS Health Git-Dir Spelling Tests"

# Shared fixtures: FS_HEALTH_SCRIPT, setup/teardown, make_committed_repo,
# get_ignorecase_at, stale_stat_stub, run_fs_health_workspace,
# run_fs_health_stderr, unenterable_git_dir_stub, run_test_with_setup.
source "$(dirname "${BASH_SOURCE[0]}")/../../framework/helpers/workspace-fs-health.sh"

# ============================================================================
# A second spelling of the same git dir (issue #1919)
# ============================================================================

# Install a git stub whose `rev-parse --absolute-git-dir` answers with another
# spelling of the SAME directory (`<parent>/./<name>`); every other call is the
# real git.
#
# It stands in for a case- or Unicode-form-differing `gitdir:` pointer on an
# insensitive mount: git's realpath keeps the pointer's spelling while getcwd
# reports its own, so the two resolvers disagree about one directory. A real
# insensitive mount is not available to the suite, and on the ones measured
# (Docker Desktop VirtioFS) getcwd echoes the lookup spelling, so the shape has
# to be simulated to be proven.
respell_git_dir_stub() {
    local stub="$TEST_TEMP_DIR/respell-git"
    local real_git
    real_git=$(command -v git)

    command cat >"$stub" <<RESPELL_STUB_EOF
#!/bin/bash
for _arg in "\$@"; do
    if [ "\$_arg" = "--absolute-git-dir" ]; then
        _out=\$("$real_git" "\$@") || exit
        printf '%s/./%s\n' "\${_out%/*}" "\${_out##*/}"
        exit 0
    fi
done
exec "$real_git" "\$@"
RESPELL_STUB_EOF
    command chmod +x "$stub"
    export FS_HEALTH_GIT="$stub"
}

test_respelled_git_dir_still_written_in_single_scope() {
    # scan_root's pin and the submodule walk's pin both come from git. Compared
    # raw against the getcwd re-check, every start reported "changed during the
    # scan" and the write was skipped for the root and its submodule alike.
    local origin="$TEST_TEMP_DIR/sub-origin-respell"
    make_committed_repo "$origin"
    git -C "$PROJECT_ROOT" -c protocol.file.allow=always \
        submodule add -q "$origin" vendor >/dev/null 2>&1
    git -C "$PROJECT_ROOT" commit -qm "add submodule" >/dev/null 2>&1
    git -C "$PROJECT_ROOT/vendor" config --unset core.ignorecase 2>/dev/null || true

    respell_git_dir_stub
    # Prove the stub really disagrees with getcwd — otherwise the assertions
    # below would pass on the old code for the wrong reason.
    assert_equals "$PROJECT_ROOT/./.git" "$("$FS_HEALTH_GIT" -C "$PROJECT_ROOT" rev-parse --absolute-git-dir)" \
        "Fixture: the stub must answer with a second spelling"

    local output
    output=$(run_fs_health_stderr insensitive)

    assert_not_contains "$output" "changed during the scan" \
        "A second spelling of the pinned git dir is not a change"
    assert_equals "true" "$(get_ignorecase_at "$PROJECT_ROOT")" \
        "The root must be repaired when git spells its git dir differently"
    assert_equals "true" "$(get_ignorecase_at "$PROJECT_ROOT/vendor")" \
        "The submodule must be repaired when git spells its git dir differently"
}

test_respelled_git_dir_still_trusted_at_depth_1() {
    # The trust gate compared git's spelling against `<pwd -P>/.git`, so an
    # ordinary repo fell through to the deny branch and was never repaired.
    local ws="$TEST_TEMP_DIR/ws-respell"
    make_committed_repo "$ws/app"

    respell_git_dir_stub

    local output
    output=$(run_fs_health_workspace "$ws" insensitive)

    assert_not_contains "$output" "not repairing" \
        "An ordinary repo must not be refused over its git dir's spelling"
    assert_equals "true" "$(get_ignorecase_at "$ws/app")" \
        "An ordinary depth-1 repo must be repaired when git spells its git dir differently"
}

test_respelled_linked_worktree_trusted_at_depth_1() {
    # Issue #1952: the gate's linked-worktree branch reads `<git dir>/gitdir`
    # through the normalized pin. The owner repo sits OUTSIDE the workspace,
    # so the only way its shared config gets core.ignorecase is through the
    # depth-1 worktree being trusted and repaired.
    local ws="$TEST_TEMP_DIR/ws-respell-wt" owner="$TEST_TEMP_DIR/owner-respell-wt"
    make_committed_repo "$owner"
    command mkdir -p "$ws"
    git -C "$owner" worktree add -q "$ws/wt" -b wt-respell >/dev/null 2>&1
    assert_equals "$owner/.git/worktrees/wt" "$(git -C "$ws/wt" rev-parse --absolute-git-dir)" \
        "Fixture: the depth-1 entry must be a linked worktree of the outside owner"

    respell_git_dir_stub
    assert_equals "$owner/.git/worktrees/./wt" "$("$FS_HEALTH_GIT" -C "$ws/wt" rev-parse --absolute-git-dir)" \
        "Fixture: the stub must answer the worktree's git dir with a second spelling"

    local output
    output=$(run_fs_health_workspace "$ws" insensitive)

    assert_not_contains "$output" "not repairing" \
        "A linked worktree must not be refused over its git dir's spelling"
    assert_not_contains "$output" "changed during the scan" \
        "A second spelling of a linked worktree's pinned git dir is not a change"
    assert_equals "true" "$(get_ignorecase_at "$ws/wt")" \
        "A depth-1 linked worktree must be repaired when git spells its git dir differently"
}

test_respelled_linked_worktree_repaired_in_single_scope() {
    # Issue #1952: repair_linked_worktrees pins each worktree's git dir through
    # fs_health_git_dir_of and checks it against ${common_dir}/worktrees/*.
    #
    # A raw pin still matches that glob (`worktrees/./x`) and still reads the
    # back-pointer, so the spelling only bites at check_ignorecase's
    # pin re-check. Shared core.ignorecase never gets there — the root writes
    # it first and the worktree returns "already correct" — so the worktree
    # carries its OWN value (extensions.worktreeConfig) to force its pass
    # through the re-check. Without that, dropping the normalization at this
    # site went unnoticed (mutation-checked). The stale-symlink refresh then
    # proves the worktree's repairs ran at all.
    command ln -s f.txt "$PROJECT_ROOT/AGENTS.md"
    echo "content" >"$PROJECT_ROOT/f.txt"
    git -C "$PROJECT_ROOT" add -A >/dev/null 2>&1
    git -C "$PROJECT_ROOT" commit -qm "seed link" >/dev/null 2>&1
    git -C "$PROJECT_ROOT" worktree add -q "$PROJECT_ROOT/.worktrees/x" -b wt-respell >/dev/null 2>&1
    git -C "$PROJECT_ROOT" config extensions.worktreeConfig true
    git -C "$PROJECT_ROOT/.worktrees/x" config --worktree core.ignorecase false
    assert_equals "false" "$(get_ignorecase_at "$PROJECT_ROOT/.worktrees/x")" \
        "Fixture: the worktree must carry its own core.ignorecase"

    respell_git_dir_stub
    assert_equals "$PROJECT_ROOT/.git/worktrees/./x" \
        "$("$FS_HEALTH_GIT" -C "$PROJECT_ROOT/.worktrees/x" rev-parse --absolute-git-dir)" \
        "Fixture: the stub must answer the worktree's git dir with a second spelling"

    local output
    output=$(FS_HEALTH_STAT="$(stale_stat_stub AGENTS.md)" run_fs_health_stderr insensitive)

    assert_not_contains "$output" "not registered" \
        "A respelled worktree git dir is still registered under the common dir"
    assert_not_contains "$output" "not repairing" \
        "A linked worktree must not be refused over its git dir's spelling"
    assert_contains "$output" "$PROJECT_ROOT/.worktrees/x is on a case-insensitive mount" \
        "Fixture: the worktree's own ignorecase pass must reach the pin re-check"
    assert_not_contains "$output" "changed during the scan" \
        "A second spelling of a linked worktree's pinned git dir is not a change"
    assert_contains "$output" "refreshed .worktrees/x/AGENTS.md" \
        "The linked worktree must be repaired when git spells its git dir differently"
    assert_equals "true" "$(get_ignorecase_at "$PROJECT_ROOT")" \
        "The root must still be repaired"
}

test_unenterable_git_dir_is_refused_at_depth_1() {
    # The normalization added for #1919 must fail CLOSED: a git dir git names
    # but this run cannot enter is refused, never pinned raw and written.
    local ws="$TEST_TEMP_DIR/ws-unenterable"
    make_committed_repo "$ws/app"

    unenterable_git_dir_stub

    local output
    output=$(run_fs_health_workspace "$ws" insensitive)

    assert_contains "$output" "git dir cannot be entered" \
        "An unenterable git dir must be refused loudly"
    assert_equals "unset" "$(get_ignorecase_at "$ws/app")" \
        "An unenterable git dir must not be written through"
}

test_unenterable_git_dir_is_not_pinned_in_single_scope() {
    # fs_health_git_dir_of is scan_root's pin. An unenterable answer must leave
    # the root unpinned and unwritten — and the run must still exit 0, since
    # this script must never be why a container fails to start.
    unenterable_git_dir_stub

    local output rc=0
    output=$(run_fs_health_stderr insensitive) || rc=$?

    assert_equals "0" "$rc" "An unenterable git dir must not fail the run"
    # The write itself would fail through a missing dir anyway, so "unset" alone
    # passes for the wrong reason. What a raw pin DOES leave is the repairs
    # running against it — the case check announces the root. No pin, no repair.
    assert_not_contains "$output" "is on a case-insensitive mount" \
        "An unenterable git dir must not be pinned and handed to the repairs"
    assert_equals "unset" "$(get_ignorecase_at "$PROJECT_ROOT")" \
        "An unenterable git dir must not be written through"
}

# Like unenterable_git_dir_stub, but ONLY for a `-C` path ending in /$1: the
# root still gets its real git dir, so a submodule-only failure can be told
# apart from a root-only one.
# Args: $1 = basename of the -C path to fail
unenterable_sub_git_dir_stub() {
    local stub="$TEST_TEMP_DIR/unenterable-sub-git" real_git
    real_git=$(command -v git)
    command cat >"$stub" <<UNENTERABLE_SUB_STUB_EOF
#!/bin/bash
_c="" _prev="" _hit=""
for _arg in "\$@"; do
    [ "\$_prev" = "-C" ] && _c="\$_arg"
    [ "\$_arg" = "--absolute-git-dir" ] && _hit=1
    _prev="\$_arg"
done
if [ -n "\$_hit" ] && [ "\${_c##*/}" = "$1" ]; then
    printf '%s\n' "$TEST_TEMP_DIR/no-such-dir/.git"
    exit 0
fi
exec "$real_git" "\$@"
UNENTERABLE_SUB_STUB_EOF
    command chmod +x "$stub"
    export FS_HEALTH_GIT="$stub"
}

test_unenterable_submodule_git_dir_is_skipped_root_still_repaired() {
    # The submodule walk's pin (fs_health_git_dir_of) must fail closed on its
    # own: an unenterable submodule git dir is skipped, the root is not. A raw
    # pin would reach the containment check and be announced as "outside the
    # repo that owns it" — the absence of that line is what proves the pin
    # itself refused it, rather than the write merely failing through a
    # missing directory.
    local origin="$TEST_TEMP_DIR/sub-origin-unenterable"
    make_committed_repo "$origin"
    git -C "$PROJECT_ROOT" -c protocol.file.allow=always \
        submodule add -q "$origin" vendor >/dev/null 2>&1
    git -C "$PROJECT_ROOT" commit -qm "add submodule" >/dev/null 2>&1
    git -C "$PROJECT_ROOT/vendor" config --unset core.ignorecase 2>/dev/null || true

    unenterable_sub_git_dir_stub vendor
    assert_equals "$PROJECT_ROOT/.git" "$("$FS_HEALTH_GIT" -C "$PROJECT_ROOT" rev-parse --absolute-git-dir)" \
        "Fixture: the stub must leave the root's git dir alone"
    assert_equals "$TEST_TEMP_DIR/no-such-dir/.git" \
        "$("$FS_HEALTH_GIT" -C "$PROJECT_ROOT/vendor" rev-parse --absolute-git-dir)" \
        "Fixture: the stub must fail only the submodule's git dir"

    local output rc=0
    output=$(run_fs_health_stderr insensitive) || rc=$?

    assert_equals "0" "$rc" "An unenterable submodule git dir must not fail the run"
    assert_not_contains "$output" "outside the repo that owns it" \
        "An unenterable submodule git dir must not be pinned raw and judged"
    assert_equals "true" "$(get_ignorecase_at "$PROJECT_ROOT")" \
        "The root must still be repaired when only its submodule cannot be entered"
    assert_equals "unset" "$(get_ignorecase_at "$PROJECT_ROOT/vendor")" \
        "An unenterable submodule git dir must not be written through"
}

# ============================================================================
# Run all tests
# ============================================================================

run_test_with_setup test_respelled_git_dir_still_written_in_single_scope "Second spelling of a pinned git dir is still written (single scope)"
run_test_with_setup test_respelled_git_dir_still_trusted_at_depth_1 "Second spelling of a depth-1 git dir is still trusted"
run_test_with_setup test_unenterable_git_dir_is_refused_at_depth_1 "Unenterable depth-1 git dir is refused"
run_test_with_setup test_unenterable_git_dir_is_not_pinned_in_single_scope "Unenterable single-scope git dir is not pinned"
run_test_with_setup test_respelled_linked_worktree_trusted_at_depth_1 "Second spelling of a depth-1 linked worktree's git dir is still trusted"
run_test_with_setup test_respelled_linked_worktree_repaired_in_single_scope "Second spelling of a linked worktree's git dir is still repaired (single scope)"
run_test_with_setup test_unenterable_submodule_git_dir_is_skipped_root_still_repaired "Unenterable submodule git dir is skipped, root still repaired"

# Generate test report
generate_report
