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
# helper's fixtures.

set -euo pipefail

# Source test framework
source "$(dirname "${BASH_SOURCE[0]}")/../../framework.sh"

# Initialize test framework
init_test_framework

# Test suite
test_suite "Workspace FS Health Git-Dir Pinning Tests"

# Shared fixtures: FS_HEALTH_SCRIPT, setup/teardown, make_repo,
# get_ignorecase_at, plant_git_pointer, run_fs_health_workspace,
# run_fs_health_stderr, run_test_with_setup.
source "$(dirname "${BASH_SOURCE[0]}")/../../framework/helpers/workspace-fs-health.sh"

# ============================================================================
# Fixtures
# ============================================================================

# A committed repo at $1 — the shape every fixture below starts from.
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

# Install a git stub that runs an action ONCE, at the first git call whose argv
# contains a trigger argument, then behaves exactly like the real git.
#
# The action runs BEFORE that call executes, so the call itself — and every one
# after it — sees the swapped state. Pick the trigger to land after the gate
# and before the first repair (`config`, which only check_ignorecase passes), or
# inside the gate itself (`--absolute-git-dir`).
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
            : >"$marker"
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
    # victim assertion pass for the wrong reason.
    assert_file_exists "$SWAP_MARKER" "The swap must have fired mid-run"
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

    assert_file_exists "$SWAP_MARKER" "The swap must have fired mid-run"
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

    assert_file_exists "$SWAP_MARKER" "The swap must have fired before the write"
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

    assert_file_exists "$SWAP_MARKER" "The swap must have fired before the enumeration"
    assert_contains "$(command cat "$ws/wt/.git")" "gitdir: $VICTIM_REPO/.git" \
        "Fixture: the swap must actually have repointed the worktree at the victim"
    assert_not_contains "$output" "VICTIM.md" \
        "A pointer swapped before ls-files must not redirect the symlink refresh"
    assert_not_contains "$output" "vendor" \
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
    seed_victim
    command ln -s f.txt "$VICTIM_REPO/VICTIM.md"
    git -C "$VICTIM_REPO" add -A >/dev/null 2>&1
    git -C "$VICTIM_REPO" commit -qm "victim link" >/dev/null 2>&1
    git -C "$PROJECT_ROOT" init -q --separate-git-dir "$TEST_TEMP_DIR/sep-git-ls" >/dev/null 2>&1
    assert_equals "file" "$([ -f "$PROJECT_ROOT/.git" ] && echo file || echo other)" \
        "Fixture: the root's .git must be a pointer file"
    command ln -s f.txt "$PROJECT_ROOT/AGENTS.md"
    echo "content" >"$PROJECT_ROOT/f.txt"
    git -C "$PROJECT_ROOT" add -A >/dev/null 2>&1
    git -C "$PROJECT_ROOT" commit -qm "owner link" >/dev/null 2>&1
    command ln -s f.txt "$PROJECT_ROOT/VICTIM.md"

    local action="$TEST_TEMP_DIR/lsswap-single-action.sh"
    command printf 'printf "gitdir: %%s\\n" %q >%q\n' \
        "$VICTIM_REPO/.git" "$PROJECT_ROOT/.git" >"$action"
    swap_git_stub ls-files "$action"

    local output
    output=$(FS_HEALTH_STAT="$(stale_stat_stub 'AGENTS.md|VICTIM.md')" \
        run_fs_health_stderr sensitive)

    # The marker is written before the action runs and its exit status is
    # ignored, so it proves only that the swap was attempted. The pointer's
    # content proves it landed.
    assert_file_exists "$SWAP_MARKER" "The swap must have fired before the enumeration"
    assert_contains "$(command cat "$PROJECT_ROOT/.git")" "gitdir: $VICTIM_REPO/.git" \
        "Fixture: the swap must actually have repointed the root at the victim"
    assert_not_contains "$output" "VICTIM.md" \
        "A single-scope pointer swap must not redirect the enumeration"
    assert_contains "$output" "refreshed AGENTS.md" \
        "The single-scope enumeration must read the index pinned at entry"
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
    assert_file_exists "$SWAP_MARKER" "The swap must have fired before the worktree walk"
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
# Children of a validated root: submodules and linked worktrees
# ============================================================================
# Their `.git` pointers sit in the validated repo's work tree and were followed
# with no gate at all. Each is now pinned once and must stay inside the repo
# that owns it.

test_submodule_pointer_out_of_repo_is_refused() {
    local origin="$TEST_TEMP_DIR/sub-origin"
    seed_victim
    make_committed_repo "$origin"
    git -C "$PROJECT_ROOT" -c protocol.file.allow=always \
        submodule add -q "$origin" vendor >/dev/null 2>&1
    git -C "$PROJECT_ROOT" commit -qm "add submodule" >/dev/null 2>&1
    # Guard the fixture: a failed add would leave no gitlink, and every
    # assertion below would pass with nothing walked.
    assert_contains "$(git -C "$PROJECT_ROOT" ls-files -s vendor)" "160000" \
        "Fixture: vendor must be a gitlink"

    plant_git_pointer "$PROJECT_ROOT/vendor" "$VICTIM_REPO/.git"

    local output
    output=$(run_fs_health_stderr insensitive)

    assert_equals "unset" "$(get_ignorecase_at "$VICTIM_REPO")" \
        "A submodule pointer out of its owning repo must not be followed"
    assert_contains "$output" "vendor: submodule git dir" \
        "The refused submodule must be reported"
    assert_equals "true" "$(get_ignorecase_at "$PROJECT_ROOT")" \
        "The superproject itself must still be repaired"
}

test_submodule_path_symlinked_to_other_repo_is_refused() {
    # The gitlink path itself replaced by a symlink to another repository. The
    # victim's own git dir is then <resolved sub>/.git — the never-absorbed
    # shape — so the containment check accepted it by construction.
    local origin="$TEST_TEMP_DIR/sub-origin-link"
    seed_victim
    make_committed_repo "$origin"
    git -C "$PROJECT_ROOT" -c protocol.file.allow=always \
        submodule add -q "$origin" vendor >/dev/null 2>&1
    git -C "$PROJECT_ROOT" commit -qm "add submodule" >/dev/null 2>&1
    assert_contains "$(git -C "$PROJECT_ROOT" ls-files -s vendor)" "160000" \
        "Fixture: vendor must be a gitlink"

    command rm -rf "$PROJECT_ROOT/vendor"
    command ln -s "$VICTIM_REPO" "$PROJECT_ROOT/vendor"

    local output
    output=$(run_fs_health_stderr insensitive)

    assert_equals "unset" "$(get_ignorecase_at "$VICTIM_REPO")" \
        "A gitlink path symlinked to another repo must not be followed"
    assert_contains "$output" "vendor: submodule path resolves to" \
        "The symlinked gitlink path must be refused loudly"
    assert_equals "true" "$(get_ignorecase_at "$PROJECT_ROOT")" \
        "The superproject itself must still be repaired"
}

test_submodule_path_with_symlinked_parent_is_refused() {
    # Issue #1922: the leaf is a real directory and only an INTERMEDIATE
    # component is a symlink. A leaf-only `[ -L ]` check would pass it; the
    # physical-path comparison must still refuse it.
    local origin="$TEST_TEMP_DIR/sub-origin-parent"
    VICTIM_REPO="$TEST_TEMP_DIR/elsewhere/vendor"
    make_committed_repo "$VICTIM_REPO"
    make_committed_repo "$origin"
    git -C "$PROJECT_ROOT" -c protocol.file.allow=always \
        submodule add -q "$origin" libs/vendor >/dev/null 2>&1
    git -C "$PROJECT_ROOT" commit -qm "add nested-path submodule" >/dev/null 2>&1
    assert_contains "$(git -C "$PROJECT_ROOT" ls-files -s libs/vendor)" "160000" \
        "Fixture: libs/vendor must be a gitlink"

    command rm -rf "$PROJECT_ROOT/libs"
    command ln -s "$TEST_TEMP_DIR/elsewhere" "$PROJECT_ROOT/libs"
    # Both halves of the shape: the leaf is a real directory (not a symlink,
    # and not missing), and it physically IS the victim, reached via `libs`.
    assert_equals "dir" "$([ -d "$PROJECT_ROOT/libs/vendor" ] &&
        [ ! -L "$PROJECT_ROOT/libs/vendor" ] && echo dir || echo other)" \
        "Fixture: the leaf itself must be a real directory, not a symlink"
    assert_equals "$(cd "$VICTIM_REPO" && pwd -P)" "$(cd "$PROJECT_ROOT/libs/vendor" && pwd -P)" \
        "Fixture: the gitlink path must resolve to the victim through its parent"

    local output
    output=$(run_fs_health_stderr insensitive)

    assert_equals "unset" "$(get_ignorecase_at "$VICTIM_REPO")" \
        "A gitlink reached through a symlinked parent must not be followed"
    assert_contains "$output" "libs/vendor: submodule path resolves to" \
        "The symlinked parent component must be refused loudly"
    assert_equals "true" "$(get_ignorecase_at "$PROJECT_ROOT")" \
        "The superproject itself must still be repaired"
}

test_refusal_escapes_hostile_path() {
    # The refusals fire on exactly the hostile-mount path, so what they print
    # is attacker-chosen. A symlink target carrying a terminal escape must be
    # printed %q-escaped, never raw. (ls-files already C-quotes the gitlink
    # NAME, so the resolved TARGET is the field that can carry the raw byte.)
    local origin="$TEST_TEMP_DIR/sub-origin-esc"
    local hostile="$TEST_TEMP_DIR/vic"$'\e'"[31mtim"
    make_committed_repo "$origin"
    make_committed_repo "$hostile"
    git -C "$PROJECT_ROOT" -c protocol.file.allow=always \
        submodule add -q "$origin" vendor >/dev/null 2>&1
    git -C "$PROJECT_ROOT" commit -qm "add submodule" >/dev/null 2>&1
    assert_contains "$(git -C "$PROJECT_ROOT" ls-files -s vendor)" "160000" \
        "Fixture: vendor must be a gitlink"

    command rm -rf "$PROJECT_ROOT/vendor"
    command ln -s "$hostile" "$PROJECT_ROOT/vendor"

    local output
    output=$(run_fs_health_stderr insensitive)

    assert_contains "$output" "vendor: submodule path resolves to" \
        "Fixture: the hostile path must reach the refusal"
    assert_not_contains "$output" $'\e' \
        "A refusal must never print a raw ESC from a hostile path"
    assert_contains "$output" '\E[31mtim' \
        "The hostile byte must appear %q-escaped instead"
}

test_absorbed_submodule_still_repaired() {
    # The legitimate shape the containment check must keep accepting: an
    # absorbed submodule whose git dir is <common>/modules/<name>.
    local origin="$TEST_TEMP_DIR/sub-origin-ok"
    make_committed_repo "$origin"
    git -C "$PROJECT_ROOT" -c protocol.file.allow=always \
        submodule add -q "$origin" vendor >/dev/null 2>&1
    git -C "$PROJECT_ROOT" commit -qm "add submodule" >/dev/null 2>&1
    git -C "$PROJECT_ROOT/vendor" config --unset core.ignorecase 2>/dev/null || true

    local output
    output=$(run_fs_health_stderr insensitive)

    assert_not_contains "$output" "submodule git dir" \
        "A legitimate absorbed submodule must not be refused"
    assert_equals "true" "$(get_ignorecase_at "$PROJECT_ROOT/vendor")" \
        "A legitimate absorbed submodule must still be repaired"
}

test_submodule_initialized_in_linked_worktree_still_repaired() {
    # Issue #1922: a submodule initialized INSIDE a linked worktree keeps its
    # module dir under that worktree's own git dir — <common>/worktrees/<id>/
    # modules — not under <common>/modules. The containment check accepts it
    # through the per-root git dir arm; this is that arm's positive.
    local origin="$TEST_TEMP_DIR/sub-origin-wt"
    local wt="$PROJECT_ROOT/.worktrees/x"
    make_committed_repo "$origin"
    git -C "$PROJECT_ROOT" -c protocol.file.allow=always \
        submodule add -q "$origin" vendor >/dev/null 2>&1
    git -C "$PROJECT_ROOT" commit -qm "add submodule" >/dev/null 2>&1
    git -C "$PROJECT_ROOT" worktree add -q "$wt" -b wt-sub >/dev/null 2>&1
    git -C "$wt" -c protocol.file.allow=always \
        submodule update --init -q >/dev/null 2>&1
    assert_contains "$(git -C "$wt/vendor" rev-parse --absolute-git-dir 2>/dev/null)" \
        "/worktrees/x/modules/vendor" \
        "Fixture: the submodule's git dir must live under the worktree's admin dir"
    git -C "$wt/vendor" config --unset core.ignorecase 2>/dev/null || true

    local output
    output=$(run_fs_health_stderr insensitive)

    assert_not_contains "$output" "not repairing" \
        "A submodule initialized in a linked worktree must not be refused"
    assert_equals "true" "$(get_ignorecase_at "$wt/vendor")" \
        "A submodule initialized in a linked worktree must still be repaired"
}

test_submodule_pointed_at_sibling_worktree_module_is_refused() {
    # The boundary of that arm: it accepts THIS worktree's own
    # <common>/worktrees/<id>/modules, not any worktree's. x's submodule
    # pointer retargeted at y's module dir is inside the common dir, so only
    # the per-root narrowing refuses it (cf. #1921 for the worktree pointer).
    local origin="$TEST_TEMP_DIR/sub-origin-xy"
    make_committed_repo "$origin"
    # A tracked link in the submodule: a refusal that only LOGGED and then
    # repaired x anyway would write through y's module dir — invisible to an
    # ignorecase check on y — but would refresh x's own copy of this link.
    command ln -s f.txt "$origin/AGENTS.md"
    git -C "$origin" add -A >/dev/null 2>&1
    git -C "$origin" commit -qm "origin link" >/dev/null 2>&1
    git -C "$PROJECT_ROOT" -c protocol.file.allow=always \
        submodule add -q "$origin" vendor >/dev/null 2>&1
    git -C "$PROJECT_ROOT" commit -qm "add submodule" >/dev/null 2>&1
    local id
    for id in x y; do
        git -C "$PROJECT_ROOT" worktree add -q "$PROJECT_ROOT/.worktrees/$id" -b "wt-sub-$id" >/dev/null 2>&1
        git -C "$PROJECT_ROOT/.worktrees/$id" -c protocol.file.allow=always \
            submodule update --init -q >/dev/null 2>&1
    done
    local module_y
    module_y=$(git -C "$PROJECT_ROOT/.worktrees/y/vendor" rev-parse --absolute-git-dir 2>/dev/null)
    assert_contains "$module_y" "/worktrees/y/modules/vendor" \
        "Fixture: y's submodule git dir must live under y's admin dir"
    plant_git_pointer "$PROJECT_ROOT/.worktrees/x/vendor" "$module_y"
    git -C "$PROJECT_ROOT/.worktrees/y/vendor" config --unset core.ignorecase 2>/dev/null || true
    assert_file_exists "$PROJECT_ROOT/.worktrees/x/vendor/AGENTS.md" \
        "Fixture: x's submodule must carry the tracked link"

    local output
    output=$(FS_HEALTH_STAT="$(stale_stat_stub AGENTS.md)" run_fs_health_stderr insensitive)

    assert_not_contains "$output" "refreshed .worktrees/x/vendor/AGENTS.md" \
        "A refused submodule must not be repaired through the sibling's module dir"
    assert_contains "$output" "refreshed .worktrees/y/vendor/AGENTS.md" \
        "The sibling's own submodule must be repaired through its own walk"

    assert_contains "$output" ".worktrees/x/vendor: submodule git dir" \
        "A submodule pointed at a sibling worktree's module dir must be refused"
    assert_contains "$output" "/worktrees/y/modules/vendor is outside the repo that owns it" \
        "The refusal must name the sibling's module dir it was pointed at"
    assert_not_contains "$output" ".worktrees/y/vendor: submodule git dir" \
        "The sibling's own submodule must not be refused"
    assert_equals "true" "$(get_ignorecase_at "$PROJECT_ROOT/.worktrees/y/vendor")" \
        "The sibling's own submodule must still be repaired"
}

test_worktree_pointer_out_of_repo_is_refused() {
    # The victim tracks the same symlink the worktree carries, so a refusal
    # that only logged — and then repaired anyway — would refresh it against
    # the victim's index. Asserting that refresh is absent proves the refusal
    # actually skips the worktree's own repairs.
    seed_victim
    command ln -s f.txt "$VICTIM_REPO/AGENTS.md"
    git -C "$VICTIM_REPO" add -A >/dev/null 2>&1
    git -C "$VICTIM_REPO" commit -qm "victim link" >/dev/null 2>&1
    command ln -s f.txt "$PROJECT_ROOT/AGENTS.md"
    echo "base" >"$PROJECT_ROOT/f.txt"
    git -C "$PROJECT_ROOT" add -A >/dev/null 2>&1
    git -C "$PROJECT_ROOT" commit -qm "base" >/dev/null 2>&1
    git -C "$PROJECT_ROOT" worktree add -q "$PROJECT_ROOT/.worktrees/x" -b wt-x >/dev/null 2>&1

    # Registration still names the worktree; its pointer now names the victim.
    plant_git_pointer "$PROJECT_ROOT/.worktrees/x" "$VICTIM_REPO/.git"

    local output
    output=$(FS_HEALTH_STAT="$(stale_stat_stub AGENTS.md)" run_fs_health_stderr insensitive)

    assert_equals "unset" "$(get_ignorecase_at "$VICTIM_REPO")" \
        "A worktree pointer out of its owning repo must not be followed"
    assert_contains "$output" "worktree git dir" \
        "The refused worktree must be reported"
    assert_not_contains "$output" "refreshed .worktrees/x/AGENTS.md" \
        "A refused worktree's own symlink refresh must be skipped"
    assert_contains "$output" "refreshed AGENTS.md" \
        "Fixture: the stale stub must reach the repair at all"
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

test_worktree_pointer_cross_pointed_is_refused() {
    # Issue #1921: x's pointer names y's admin dir — INSIDE this repo's common
    # dir, so the #922 containment check alone accepts it. The back-pointer in
    # that admin dir names y, not x, so x must be refused while y is repaired.
    seed_two_worktrees
    local admin_y
    admin_y=$(git -C "$PROJECT_ROOT/.worktrees/y" rev-parse --absolute-git-dir)
    plant_git_pointer "$PROJECT_ROOT/.worktrees/x" "$admin_y"

    local output
    output=$(FS_HEALTH_STAT="$(stale_stat_stub AGENTS.md)" run_fs_health_stderr sensitive)

    assert_contains "$output" ".worktrees/x: worktree git dir" \
        "The cross-pointed worktree must be refused by name"
    assert_contains "$output" "not to this worktree — not repairing" \
        "The refusal must be the back-pointer refusal, not containment"
    assert_not_contains "$output" "refreshed .worktrees/x/AGENTS.md" \
        "A cross-pointed worktree must not be repaired"
    assert_contains "$output" "refreshed .worktrees/y/AGENTS.md" \
        "The worktree that owns the admin dir must still be repaired"
}

test_worktree_back_pointer_via_symlinked_path_still_repaired() {
    # A back-pointer recorded under another spelling of the same directory — a
    # registration made where the workspace was reached through a symlink or a
    # differently-named mount — differs textually from the physical path the
    # scan compares, and must still be accepted. `worktree add` canonicalizes
    # the path it records, so the spelling is planted directly.
    command ln -s f.txt "$PROJECT_ROOT/AGENTS.md"
    echo "content" >"$PROJECT_ROOT/f.txt"
    git -C "$PROJECT_ROOT" add -A >/dev/null 2>&1
    git -C "$PROJECT_ROOT" commit -qm "seed link" >/dev/null 2>&1
    git -C "$PROJECT_ROOT" worktree add -q "$PROJECT_ROOT/.worktrees/x" -b wt-alias >/dev/null 2>&1
    command ln -s "$PROJECT_ROOT/.worktrees" "$TEST_TEMP_DIR/wt-alias"
    local admin_x
    admin_x=$(git -C "$PROJECT_ROOT/.worktrees/x" rev-parse --absolute-git-dir)
    command printf '%s\n' "$TEST_TEMP_DIR/wt-alias/x/.git" >"$admin_x/gitdir"

    local output
    output=$(FS_HEALTH_STAT="$(stale_stat_stub AGENTS.md)" run_fs_health_stderr sensitive)

    assert_not_contains "$output" "not repairing" \
        "A back-pointer spelled through a symlink must not be refused"
    assert_contains "$output" "refreshed .worktrees/x/AGENTS.md" \
        "A worktree whose back-pointer is spelled through a symlink must still be repaired"
}

test_worktree_missing_back_pointer_is_refused() {
    # x's pointer names an ORPHANED admin dir — y's, with its gitdir record
    # removed. `worktree list` derives each path from that record, so y drops
    # out of the listing, but x is still listed (from its own admin dir) and
    # its pointer passes containment. A record that is absent cannot vouch for
    # anyone: fail closed, naming the placeholder rather than an empty string.
    seed_two_worktrees
    local admin_y
    admin_y=$(git -C "$PROJECT_ROOT/.worktrees/y" rev-parse --absolute-git-dir)
    plant_git_pointer "$PROJECT_ROOT/.worktrees/x" "$admin_y"
    command rm -f "$admin_y/gitdir"

    local output
    output=$(FS_HEALTH_STAT="$(stale_stat_stub AGENTS.md)" run_fs_health_stderr sensitive)

    assert_contains "$output" "registered to \<no\ back-pointer\>" \
        "A pointer at an admin dir with no back-pointer must be refused with the placeholder"
    assert_not_contains "$output" "refreshed .worktrees/x/AGENTS.md" \
        "A worktree pinned to an orphaned admin dir must not be repaired"
}

test_worktree_back_pointer_not_naming_dot_git_is_refused() {
    # A record must name a `.git`; anything else is not a worktree registration.
    seed_two_worktrees
    local admin_y
    admin_y=$(git -C "$PROJECT_ROOT/.worktrees/y" rev-parse --absolute-git-dir)
    plant_git_pointer "$PROJECT_ROOT/.worktrees/x" "$admin_y"
    command printf '%s\n' "$PROJECT_ROOT/.worktrees/x/notgit" >"$admin_y/gitdir"

    local output
    output=$(FS_HEALTH_STAT="$(stale_stat_stub AGENTS.md)" run_fs_health_stderr sensitive)

    assert_contains "$output" "registered to \<no\ back-pointer\>" \
        "A back-pointer not naming a .git must be refused with the placeholder"
    assert_not_contains "$output" "refreshed .worktrees/x/AGENTS.md" \
        "A worktree pinned through a non-.git record must not be repaired"
}

test_worktree_back_pointer_to_missing_dir_is_refused() {
    # A record naming a directory that does not exist cannot be resolved, so
    # it cannot match the worktree: fail closed with the placeholder.
    seed_two_worktrees
    local admin_y
    admin_y=$(git -C "$PROJECT_ROOT/.worktrees/y" rev-parse --absolute-git-dir)
    plant_git_pointer "$PROJECT_ROOT/.worktrees/x" "$admin_y"
    command printf '%s\n' "$TEST_TEMP_DIR/does-not-exist/.git" >"$admin_y/gitdir"

    local output
    output=$(FS_HEALTH_STAT="$(stale_stat_stub AGENTS.md)" run_fs_health_stderr sensitive)

    assert_contains "$output" "registered to \<no\ back-pointer\>" \
        "A back-pointer naming a missing directory must be refused with the placeholder"
    assert_not_contains "$output" "refreshed .worktrees/x/AGENTS.md" \
        "A worktree pinned through an unresolvable record must not be repaired"
}

test_worktree_back_pointer_refusal_escapes_hostile_path() {
    # The resolved back-pointer is printed in the refusal, and its directory
    # name is chosen by whoever can write under the workspace: an ESC in it
    # must reach the log escaped, never raw.
    seed_two_worktrees
    local admin_y hostile
    admin_y=$(git -C "$PROJECT_ROOT/.worktrees/y" rev-parse --absolute-git-dir)
    hostile="$TEST_TEMP_DIR/evil"$'\e'"[31mred"
    command mkdir -p "$hostile"
    plant_git_pointer "$PROJECT_ROOT/.worktrees/x" "$admin_y"
    command printf '%s\n' "$hostile/.git" >"$admin_y/gitdir"

    local output
    output=$(FS_HEALTH_STAT="$(stale_stat_stub AGENTS.md)" run_fs_health_stderr sensitive)

    assert_contains "$output" "not to this worktree — not repairing" \
        "Fixture: the hostile back-pointer must reach the refusal"
    assert_not_contains "$output" $'\e' \
        "A hostile back-pointer must not reach the log as a raw escape"
    assert_contains "$output" '\E[31mred' \
        "The hostile name must be printed in its escaped form"
}

test_worktree_relative_back_pointer_still_repaired() {
    # worktree.useRelativePaths (git 2.48+) records the path relative to the
    # admin dir (<common>/worktrees/x). Planted directly so the test does not
    # depend on the installed git's version.
    seed_two_worktrees
    local admin_x
    admin_x=$(git -C "$PROJECT_ROOT/.worktrees/x" rev-parse --absolute-git-dir)
    command printf '%s\n' "../../../.worktrees/x/.git" >"$admin_x/gitdir"

    local output
    output=$(FS_HEALTH_STAT="$(stale_stat_stub AGENTS.md)" run_fs_health_stderr sensitive)

    assert_not_contains "$output" "not repairing" \
        "A relative back-pointer naming this worktree must not be refused"
    assert_contains "$output" "refreshed .worktrees/x/AGENTS.md" \
        "A worktree with a relative back-pointer must still be repaired"
}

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
run_test_with_setup test_submodule_pointer_out_of_repo_is_refused "Submodule pointer out of its owning repo is refused"
run_test_with_setup test_submodule_path_symlinked_to_other_repo_is_refused "Gitlink path symlinked to another repo is refused"
run_test_with_setup test_submodule_path_with_symlinked_parent_is_refused "Gitlink path with a symlinked parent component is refused"
run_test_with_setup test_refusal_escapes_hostile_path "Refusal prints a hostile path escaped"
run_test_with_setup test_absorbed_submodule_still_repaired "Legitimate absorbed submodule still repaired"
run_test_with_setup test_submodule_initialized_in_linked_worktree_still_repaired "Submodule initialized in a linked worktree still repaired"
run_test_with_setup test_submodule_pointed_at_sibling_worktree_module_is_refused "Submodule pointed at a sibling worktree's module dir is refused"
run_test_with_setup test_worktree_pointer_out_of_repo_is_refused "Worktree pointer out of its owning repo is refused"
run_test_with_setup test_worktree_pointer_cross_pointed_is_refused "Worktree pointer at a sibling's admin dir is refused"
run_test_with_setup test_worktree_back_pointer_via_symlinked_path_still_repaired "Back-pointer spelled through a symlink is still accepted"
run_test_with_setup test_worktree_missing_back_pointer_is_refused "Worktree whose admin dir has no back-pointer is refused"
run_test_with_setup test_worktree_back_pointer_not_naming_dot_git_is_refused "Back-pointer not naming a .git is refused"
run_test_with_setup test_worktree_back_pointer_to_missing_dir_is_refused "Back-pointer naming a missing directory is refused"
run_test_with_setup test_worktree_back_pointer_refusal_escapes_hostile_path "Back-pointer refusal prints a hostile path escaped"
run_test_with_setup test_worktree_relative_back_pointer_still_repaired "Relative back-pointer is still accepted"
run_test_with_setup test_project_root_slash_is_refused "PROJECT_ROOT=/ is refused"
run_test_with_setup test_project_root_system_dir_is_refused "PROJECT_ROOT system directory is refused"
run_test_with_setup test_project_root_refusal_clears_snapshot "PROJECT_ROOT refusal clears the snapshot"
run_test_with_setup test_project_root_relative_still_scanned "Relative PROJECT_ROOT still scanned"
run_test_with_setup test_project_root_relative_repairs_worktree "Relative PROJECT_ROOT still repairs its linked worktrees"
run_test_with_setup test_respelled_git_dir_still_written_in_single_scope "Second spelling of a pinned git dir is still written (single scope)"
run_test_with_setup test_respelled_git_dir_still_trusted_at_depth_1 "Second spelling of a depth-1 git dir is still trusted"
run_test_with_setup test_unenterable_git_dir_is_refused_at_depth_1 "Unenterable depth-1 git dir is refused"
run_test_with_setup test_unenterable_git_dir_is_not_pinned_in_single_scope "Unenterable single-scope git dir is not pinned"
run_test_with_setup test_respelled_linked_worktree_trusted_at_depth_1 "Second spelling of a depth-1 linked worktree's git dir is still trusted"
run_test_with_setup test_respelled_linked_worktree_repaired_in_single_scope "Second spelling of a linked worktree's git dir is still repaired (single scope)"
run_test_with_setup test_unenterable_submodule_git_dir_is_skipped_root_still_repaired "Unenterable submodule git dir is skipped, root still repaired"

# Generate test report
generate_report
