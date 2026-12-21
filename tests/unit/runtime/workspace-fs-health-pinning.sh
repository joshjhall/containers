#!/usr/bin/env bash
# Unit tests for lib/runtime/42-workspace-fs-health.sh — the validated git dir
# is pinned from the trust gate through every repair (issue #922).
#
# #916's gate judged where an entry's `.git` pointed, then every repair re-read
# that `.git` by path. These tests WIN that race on demand: a git stub routed
# through the FS_HEALTH_GIT seam swaps a pointer or an entry at a chosen git
# call, after the gate has already accepted it. A real attacker would have to
# time it; the stub makes the window deterministic so the pin can be proven.
#
# Its own file because workspace-fs-health.sh is over the file-length budget
# (the plan-lens sizing step for #922 flagged it). Depends only on the shared
# helper's fixtures. The child-pointer refusals (submodules, linked worktrees)
# live in workspace-fs-health-worktree-pointers.sh and the PROJECT_ROOT
# validation in workspace-fs-health-project-root.sh (#1955).

set -euo pipefail

# Source test framework
source "$(dirname "${BASH_SOURCE[0]}")/../../framework.sh"

# Initialize test framework
init_test_framework

# Test suite
test_suite "Workspace FS Health Git-Dir Pinning Tests"

# Shared fixtures: FS_HEALTH_SCRIPT, setup/teardown, make_repo,
# make_committed_repo, seed_victim, seed_two_worktrees, swap_git_stub,
# assert_swap_fired_on, get_ignorecase_at, stale_stat_stub,
# run_fs_health_workspace, run_fs_health_stderr, run_test_with_setup.
source "$(dirname "${BASH_SOURCE[0]}")/../../framework/helpers/workspace-fs-health.sh"

# ============================================================================
# The pointer swap #922 names: legitimate for the gate, redirecting for the write
# ============================================================================

test_pointer_swapped_after_gate_cannot_redirect_write() {
    # A registered worktree passes the gate on its back-pointer. The stub then
    # rewrites its `.git` into a pointer at the victim — after the gate, before
    # the first repair. Unpinned, the write followed the new pointer.
    local ws="$TEST_TEMP_DIR/ws-swap"
    local owner="$TEST_TEMP_DIR/owner"
    seed_victim
    make_committed_repo "$owner"
    command mkdir -p "$ws"
    git -C "$owner" worktree add -q "$ws/wt" -b swap-branch >/dev/null 2>&1

    local action="$TEST_TEMP_DIR/swap-action.sh"
    command printf 'printf "gitdir: %%s\\n" %q >%q\n' \
        "$VICTIM_REPO/.git" "$ws/wt/.git" >"$action"
    swap_git_stub config "$action"

    run_fs_health_workspace "$ws" insensitive >/dev/null

    # Prove the race was actually run — a stub that never fired would make the
    # victim assertion pass for the wrong reason — and that it landed on
    # check_ignorecase's pinned read, between the gate and the write.
    assert_swap_fired_on "config --get core.ignorecase" "the write"
    assert_equals "unset" "$(get_ignorecase_at "$VICTIM_REPO")" \
        "A pointer swapped after the gate must not redirect the write"
    assert_equals "true" "$(get_ignorecase_at "$owner")" \
        "The write must land in the git dir the gate validated"
}

test_pointer_swapped_in_single_scope_cannot_redirect_write() {
    # Single scope has no gate, but scan_root pins once on entry — so a swap
    # between that pin and the repair is equally ineffective.
    local owner="$TEST_TEMP_DIR/owner-single"
    local wt="$TEST_TEMP_DIR/wt-single"
    seed_victim
    make_committed_repo "$owner"
    git -C "$owner" worktree add -q "$wt" -b single-branch >/dev/null 2>&1

    local action="$TEST_TEMP_DIR/swap-action.sh"
    command printf 'printf "gitdir: %%s\\n" %q >%q\n' \
        "$VICTIM_REPO/.git" "$wt/.git" >"$action"
    swap_git_stub config "$action"

    PROJECT_ROOT="$wt" run_fs_health_stderr insensitive >/dev/null

    assert_swap_fired_on "config --get core.ignorecase" "the write"
    assert_equals "unset" "$(get_ignorecase_at "$VICTIM_REPO")" \
        "A single-scope pointer swap must not redirect the write"
    assert_equals "true" "$(get_ignorecase_at "$owner")" \
        "The single-scope write must land in the git dir pinned at entry"
}

test_git_dir_replaced_before_write_is_not_written() {
    # The ACCEPTED residual, narrowed: a path cannot pin an inode, so replacing
    # the pinned git dir DIRECTORY with a symlink still redirects anything that
    # follows the path. check_ignorecase re-verifies the pin immediately before
    # its write; the swap lands on the read just ahead of it (`--get`).
    local ws="$TEST_TEMP_DIR/ws-dirswap"
    seed_victim
    make_committed_repo "$ws/app"

    local action="$TEST_TEMP_DIR/dirswap-action.sh"
    command printf 'mv %q %q && ln -s %q %q\n' \
        "$ws/app/.git" "$ws/app/.git-moved" "$VICTIM_REPO/.git" "$ws/app/.git" >"$action"
    swap_git_stub --get "$action"

    local output
    output=$(run_fs_health_workspace "$ws" insensitive)

    assert_swap_fired_on "config --get core.ignorecase" "the write"
    assert_equals "unset" "$(get_ignorecase_at "$VICTIM_REPO")" \
        "A git dir replaced before the write must not be written through"
    assert_contains "$output" "changed during the scan" \
        "The moved git dir must be reported, not silently skipped"
}

# ============================================================================
# Swaps on the enumeration paths, not just the write (issue #1922)
# ============================================================================
# Every swap above triggers on `config`, `--get` or `--absolute-git-dir`, so
# only the ignorecase write and the gate are proven pinned. The symlink refresh
# and the gitlink walk enumerate through `ls-files`, and the linked-worktree
# walk through `worktree list`; a swap on those proves the pin holds there too.

test_pointer_swapped_before_ls_files_cannot_redirect_enumeration() {
    # Both `ls-files` readers are covered: the symlink refresh and the gitlink
    # walk. The victim tracks a symlink VICTIM.md and a gitlink `vendor` that
    # the owner does not, and the worktree carries an UNTRACKED copy of each
    # (a symlink, and a nested repo holding a stale AGENTS.md) — each reader
    # only acts on a path that exists on disk. Only an enumeration of the
    # victim's index names them, so their repair is the redirect made visible.
    local ws="$TEST_TEMP_DIR/ws-lsswap"
    local owner="$TEST_TEMP_DIR/owner-ls"
    local origin="$TEST_TEMP_DIR/sub-origin-ls"
    seed_victim
    make_committed_repo "$origin"
    command ln -s f.txt "$VICTIM_REPO/VICTIM.md"
    git -C "$VICTIM_REPO" -c protocol.file.allow=always \
        submodule add -q "$origin" vendor >/dev/null 2>&1
    git -C "$VICTIM_REPO" add -A >/dev/null 2>&1
    git -C "$VICTIM_REPO" commit -qm "victim link + gitlink" >/dev/null 2>&1
    assert_contains "$(git -C "$VICTIM_REPO" ls-files -s vendor)" "160000" \
        "Fixture: the victim's vendor must be a gitlink"
    # The owner tracks a gitlink of its own (`lib`, carrying a stale link), so
    # the walk has a legitimate positive: its absence would mean the walk did
    # not run, which the `vendor` assertion alone cannot tell apart.
    local owned="$TEST_TEMP_DIR/sub-owned-ls"
    make_committed_repo "$owned"
    command ln -s f.txt "$owned/AGENTS.md"
    git -C "$owned" add -A >/dev/null 2>&1
    git -C "$owned" commit -qm "owned link" >/dev/null 2>&1
    make_committed_repo "$owner"
    command ln -s f.txt "$owner/AGENTS.md"
    git -C "$owner" -c protocol.file.allow=always \
        submodule add -q "$owned" lib >/dev/null 2>&1
    git -C "$owner" add -A >/dev/null 2>&1
    git -C "$owner" commit -qm "owner link + gitlink" >/dev/null 2>&1
    command mkdir -p "$ws"
    git -C "$owner" worktree add -q "$ws/wt" -b ls-branch >/dev/null 2>&1
    git -C "$ws/wt" -c protocol.file.allow=always \
        submodule update --init -q >/dev/null 2>&1
    assert_file_exists "$ws/wt/lib/AGENTS.md" \
        "Fixture: the owner's submodule must be initialized in the worktree"
    command ln -s f.txt "$ws/wt/VICTIM.md"
    make_committed_repo "$ws/wt/vendor"
    command ln -s f.txt "$ws/wt/vendor/AGENTS.md"
    git -C "$ws/wt/vendor" add -A >/dev/null 2>&1
    git -C "$ws/wt/vendor" commit -qm "nested link" >/dev/null 2>&1

    local action="$TEST_TEMP_DIR/lsswap-action.sh"
    command printf 'printf "gitdir: %%s\\n" %q >%q\n' \
        "$VICTIM_REPO/.git" "$ws/wt/.git" >"$action"
    swap_git_stub ls-files "$action"

    local output
    output=$(FS_HEALTH_STAT="$(stale_stat_stub 'AGENTS.md|VICTIM.md')" \
        run_fs_health_workspace "$ws" sensitive)

    # A pinned, pathspec-free `ls-files -s` — not entry_is_gitlink_of_parent's
    # unpinned `ls-files -s -- <name>`, which runs before the gate.
    assert_swap_fired_on "ls-files -s" "the enumeration"
    assert_contains "$(command cat "$ws/wt/.git")" "gitdir: $VICTIM_REPO/.git" \
        "Fixture: the swap must actually have repointed the worktree at the victim"
    assert_not_contains "$output" "$ws/wt/VICTIM.md" \
        "A pointer swapped before ls-files must not redirect the symlink refresh"
    assert_not_contains "$output" "wt/vendor/AGENTS.md" \
        "A pointer swapped before ls-files must not redirect the gitlink walk"
    assert_contains "$output" "refreshed $ws/wt/AGENTS.md" \
        "The symlink refresh must read the index the gate validated"
    assert_contains "$output" "refreshed $ws/wt/lib/AGENTS.md" \
        "The gitlink walk must still run against the index the gate validated"
}

test_pointer_swapped_before_ls_files_in_single_scope_cannot_redirect() {
    # Single scope pins in scan_root rather than taking the gate's answer, so
    # it is a separate source of the pin. --separate-git-dir makes the root's
    # `.git` a pointer the swap can redirect while the pinned dir stays put.
    #
    # Both `ls-files` readers are covered, mirroring the workspace variant: the
    # victim tracks a symlink VICTIM.md and a gitlink `vendor` the owner does
    # not, and the root carries an UNTRACKED copy of each (a symlink, and a
    # nested repo holding a stale AGENTS.md). The owner tracks a gitlink `lib`
    # of its own, so the walk has a legitimate positive: without it, a walk
    # that never ran would pass the `vendor` negative too.
    local origin="$TEST_TEMP_DIR/sub-origin-ls-single"
    local owned="$TEST_TEMP_DIR/sub-owned-ls-single"
    seed_victim
    make_committed_repo "$origin"
    command ln -s f.txt "$VICTIM_REPO/VICTIM.md"
    git -C "$VICTIM_REPO" -c protocol.file.allow=always \
        submodule add -q "$origin" vendor >/dev/null 2>&1
    git -C "$VICTIM_REPO" add -A >/dev/null 2>&1
    git -C "$VICTIM_REPO" commit -qm "victim link + gitlink" >/dev/null 2>&1
    assert_contains "$(git -C "$VICTIM_REPO" ls-files -s vendor)" "160000" \
        "Fixture: the victim's vendor must be a gitlink"

    make_committed_repo "$owned"
    command ln -s f.txt "$owned/AGENTS.md"
    git -C "$owned" add -A >/dev/null 2>&1
    git -C "$owned" commit -qm "owned link" >/dev/null 2>&1
    git -C "$PROJECT_ROOT" init -q --separate-git-dir "$TEST_TEMP_DIR/sep-git-ls" >/dev/null 2>&1
    assert_equals "file" "$([ -f "$PROJECT_ROOT/.git" ] && echo file || echo other)" \
        "Fixture: the root's .git must be a pointer file"
    command ln -s f.txt "$PROJECT_ROOT/AGENTS.md"
    echo "content" >"$PROJECT_ROOT/f.txt"
    git -C "$PROJECT_ROOT" -c protocol.file.allow=always \
        submodule add -q "$owned" lib >/dev/null 2>&1
    git -C "$PROJECT_ROOT" add -A >/dev/null 2>&1
    git -C "$PROJECT_ROOT" commit -qm "owner link + gitlink" >/dev/null 2>&1
    assert_file_exists "$PROJECT_ROOT/lib/AGENTS.md" \
        "Fixture: the owner's submodule must be checked out in the root"

    command ln -s f.txt "$PROJECT_ROOT/VICTIM.md"
    make_committed_repo "$PROJECT_ROOT/vendor"
    command ln -s f.txt "$PROJECT_ROOT/vendor/AGENTS.md"
    git -C "$PROJECT_ROOT/vendor" add -A >/dev/null 2>&1
    git -C "$PROJECT_ROOT/vendor" commit -qm "nested link" >/dev/null 2>&1

    local action="$TEST_TEMP_DIR/lsswap-single-action.sh"
    command printf 'printf "gitdir: %%s\\n" %q >%q\n' \
        "$VICTIM_REPO/.git" "$PROJECT_ROOT/.git" >"$action"
    swap_git_stub ls-files "$action"

    local output
    output=$(FS_HEALTH_STAT="$(stale_stat_stub 'AGENTS.md|VICTIM.md')" \
        run_fs_health_stderr sensitive)

    # The marker proves which call the swap was attempted on; the pointer's
    # content proves it landed.
    assert_swap_fired_on "ls-files -s" "the enumeration"
    assert_contains "$(command cat "$PROJECT_ROOT/.git")" "gitdir: $VICTIM_REPO/.git" \
        "Fixture: the swap must actually have repointed the root at the victim"
    assert_not_contains "$output" "refreshed VICTIM.md" \
        "A single-scope pointer swap must not redirect the symlink refresh"
    assert_not_contains "$output" "vendor/AGENTS.md" \
        "A single-scope pointer swap must not redirect the gitlink walk"
    assert_contains "$output" "refreshed AGENTS.md" \
        "The single-scope symlink refresh must read the index pinned at entry"
    assert_contains "$output" "refreshed lib/AGENTS.md" \
        "The single-scope gitlink walk must still run against the index pinned at entry"
}

test_pointer_swapped_before_worktree_list_cannot_redirect_walk() {
    # The main checkout's `.git` is normally a directory, which cannot be
    # repointed without moving the pinned dir itself. --separate-git-dir makes
    # it a pointer, so the swap can redirect it while the pin stays valid.
    # Unpinned, `worktree list` then enumerates the VICTIM's worktrees: the
    # owner's own linked worktree drops out and is never repaired.
    seed_victim
    git -C "$PROJECT_ROOT" init -q --separate-git-dir "$TEST_TEMP_DIR/sep-git" >/dev/null 2>&1
    assert_equals "file" "$([ -f "$PROJECT_ROOT/.git" ] && echo file || echo other)" \
        "Fixture: the main checkout's .git must be a pointer file"
    seed_two_worktrees

    local action="$TEST_TEMP_DIR/wtswap-action.sh"
    command printf 'printf "gitdir: %%s\\n" %q >%q\n' \
        "$VICTIM_REPO/.git" "$PROJECT_ROOT/.git" >"$action"
    swap_git_stub worktree "$action"

    local output
    output=$(FS_HEALTH_STAT="$(stale_stat_stub AGENTS.md)" run_fs_health_stderr sensitive)

    # Positives only: a redirected walk lists the victim's lone main checkout,
    # which is skipped silently, so "no refusal" would prove nothing. What a
    # redirect DOES do is drop both of the owner's worktrees from the walk.
    assert_swap_fired_on "worktree list --porcelain" "the worktree walk"
    assert_contains "$(command cat "$PROJECT_ROOT/.git")" "gitdir: $VICTIM_REPO/.git" \
        "Fixture: the swap must actually have repointed the main checkout at the victim"
    assert_contains "$output" "refreshed .worktrees/x/AGENTS.md" \
        "The walk must enumerate the worktrees of the repo that was pinned"
    assert_contains "$output" "refreshed .worktrees/y/AGENTS.md" \
        "Every worktree of the pinned repo must be walked, not just the first"
}

# ============================================================================
# Symlink check vs. dereference
# ============================================================================

test_entry_swapped_for_symlink_inside_gate_is_refused() {
    # The entry is a real directory when discovery's `[ -L ]` looks, and a
    # symlink to the victim by the time the gate asks git. The old gate asked
    # git first and resolved the entry second, so BOTH named the victim, the
    # comparison matched, and the victim was accepted and repaired.
    local ws="$TEST_TEMP_DIR/ws-symswap"
    seed_victim
    make_committed_repo "$ws/app"

    local action="$TEST_TEMP_DIR/symswap-action.sh"
    command printf 'mv %q %q && ln -s %q %q\n' \
        "$ws/app" "$TEST_TEMP_DIR/app-moved" "$VICTIM_REPO" "$ws/app" >"$action"
    swap_git_stub --absolute-git-dir "$action"

    local output
    output=$(run_fs_health_workspace "$ws" insensitive)

    assert_file_exists "$SWAP_MARKER" "The swap must have fired inside the gate"
    assert_equals "unset" "$(get_ignorecase_at "$VICTIM_REPO")" \
        "An entry swapped for a symlink mid-gate must not be repaired"
    assert_contains "$output" "not repairing" \
        "The disagreement must be refused loudly, not followed"
}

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

# Install a git stub whose `rev-parse --absolute-git-dir` names a git dir that
# does not exist; every other call is the real git. Proves the #1919
# normalization fails CLOSED rather than pinning git's raw answer.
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

run_test_with_setup test_pointer_swapped_after_gate_cannot_redirect_write "Pointer swapped after the gate cannot redirect the write"
run_test_with_setup test_pointer_swapped_in_single_scope_cannot_redirect_write "Single-scope pointer swap cannot redirect the write"
run_test_with_setup test_git_dir_replaced_before_write_is_not_written "Git dir replaced before the write is not written through"
run_test_with_setup test_pointer_swapped_before_ls_files_cannot_redirect_enumeration "Pointer swapped before ls-files cannot redirect the enumeration"
run_test_with_setup test_pointer_swapped_before_ls_files_in_single_scope_cannot_redirect "Single-scope pointer swap before ls-files cannot redirect the enumeration"
run_test_with_setup test_pointer_swapped_before_worktree_list_cannot_redirect_walk "Pointer swapped before worktree list cannot redirect the walk"
run_test_with_setup test_entry_swapped_for_symlink_inside_gate_is_refused "Entry swapped for a symlink inside the gate is refused"
run_test_with_setup test_respelled_git_dir_still_written_in_single_scope "Second spelling of a pinned git dir is still written (single scope)"
run_test_with_setup test_respelled_git_dir_still_trusted_at_depth_1 "Second spelling of a depth-1 git dir is still trusted"
run_test_with_setup test_unenterable_git_dir_is_refused_at_depth_1 "Unenterable depth-1 git dir is refused"
run_test_with_setup test_unenterable_git_dir_is_not_pinned_in_single_scope "Unenterable single-scope git dir is not pinned"
run_test_with_setup test_respelled_linked_worktree_trusted_at_depth_1 "Second spelling of a depth-1 linked worktree's git dir is still trusted"
run_test_with_setup test_respelled_linked_worktree_repaired_in_single_scope "Second spelling of a linked worktree's git dir is still repaired (single scope)"
run_test_with_setup test_unenterable_submodule_git_dir_is_skipped_root_still_repaired "Unenterable submodule git dir is skipped, root still repaired"

# Generate test report
generate_report
