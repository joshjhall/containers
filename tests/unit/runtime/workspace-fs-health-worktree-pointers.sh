#!/usr/bin/env bash
# Unit tests for lib/runtime/42-workspace-fs-health.sh — the `.git` pointers of
# a validated root's CHILDREN (submodules and linked worktrees) are pinned and
# must stay inside the repo that owns them (issues #922, #1921, #1922).
#
# Split out of workspace-fs-health-pinning.sh (issue #1955): this group shares
# nothing with the pinning races there beyond the fixtures, which live in the
# shared helper.

set -euo pipefail

# Source test framework
source "$(dirname "${BASH_SOURCE[0]}")/../../framework.sh"

# Initialize test framework
init_test_framework

# Test suite
test_suite "Workspace FS Health Worktree and Submodule Pointer Tests"

# Shared fixtures: FS_HEALTH_SCRIPT, setup/teardown, make_committed_repo,
# seed_victim, seed_two_worktrees, get_ignorecase_at, plant_git_pointer,
# stale_stat_stub, run_fs_health_stderr, run_test_with_setup.
source "$(dirname "${BASH_SOURCE[0]}")/../../framework/helpers/workspace-fs-health.sh"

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
# Run all tests
# ============================================================================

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

# Generate test report
generate_report
