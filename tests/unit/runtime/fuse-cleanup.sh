#!/usr/bin/env bash
# Unit tests for lib/runtime/fuse-cleanup.sh
#
# The shared .fuse_hidden* garbage collector (issue #948). These tests are
# deliberately BEHAVIORAL rather than assert_file_contains static analysis: the
# bug being regressed was a `-maxdepth 3` bound, and no static assertion can
# catch a depth that is too shallow. The fixture in test_removes_nested_file is
# the load-bearing one — per the issue, a top-level fixture PASSES against the
# broken code, so only a file four components deep actually fails without the
# fix.
#
# The script is driven through FUSE_CLEANUP_ROOTS so the tests need no real FUSE
# mount. That override takes precedence over findmnt discovery ON PURPOSE and
# the tests depend on it: this project's own dev container mounts its workspace
# via bindfs, so a test that relied on "findmnt finds nothing" would instead
# hand the script the live source tree to sweep.

set -euo pipefail

# Source test framework
source "$(dirname "${BASH_SOURCE[0]}")/../../framework.sh"

# Initialize test framework
init_test_framework

# Test suite
test_suite "FUSE Hidden File Cleanup Tests"

# Shared fixtures: SOURCE_FILE, setup/teardown, run_test_with_setup,
# run_cleanup, stub_findmnt, assert_fallback_root_swept. Sourced after
# init_test_framework — setup() reads TEST_SCRATCH_BASE. The overlap lock, the
# held-open skip and the background-holder reap live in fuse-cleanup-locks.sh.
source "$(dirname "${BASH_SOURCE[0]}")/../../framework/helpers/fuse-cleanup.sh"

# ============================================================================
# Static Analysis Tests
# ============================================================================

test_script_exists() {
    assert_file_exists "$SOURCE_FILE" "fuse-cleanup.sh exists"
}

test_syntax_valid() {
    if bash -n "$SOURCE_FILE" 2>&1; then
        pass_test "Script has valid bash syntax"
    else
        fail_test "Script has syntax errors"
    fi
}

test_no_maxdepth_bound() {
    # The entire point of #948: a depth bound is a guess about someone else's
    # directory layout. If one is ever reintroduced, this fails loudly next to
    # the behavioral tests that would also fail.
    #
    # Matches the find flag, not the bare word — the header comment explains the
    # bug being regressed and necessarily names -maxdepth.
    if command grep -qE '^[^#]*-maxdepth' "$SOURCE_FILE"; then
        fail_test "Walk is depth-bounded — -maxdepth reintroduced (issue #948)"
    else
        pass_test "Walk is not depth-bounded (issue #948)"
    fi
}

test_uses_findmnt_for_roots() {
    assert_file_contains "$SOURCE_FILE" "findmnt" \
        "Discovers roots via findmnt so both callers agree on the root"
}

test_checks_fuser() {
    assert_file_contains "$SOURCE_FILE" "fuser" \
        "Checks fuser before removing a hidden file"
}

test_honors_disable_gate() {
    assert_file_contains "$SOURCE_FILE" "FUSE_CLEANUP_DISABLE" \
        "Honors FUSE_CLEANUP_DISABLE"
}

# ============================================================================
# Behavioral Tests
# ============================================================================

test_removes_nested_file() {
    # THE regression test for #948. Four components below the root — the depth
    # at which plugins/<plugin>/scripts/.fuse_hiddenXXXX sits, and the depth the
    # old `-maxdepth 3` could not reach.
    command mkdir -p "$TEST_TEMP_DIR/a/b/c/d"
    local nested="$TEST_TEMP_DIR/a/b/c/d/.fuse_hiddenDEAD"
    : >"$nested"

    run_cleanup "$TEST_TEMP_DIR" >/dev/null

    assert_file_not_exists "$nested" \
        "Removes .fuse_hidden file nested 4 levels deep (issue #948)"
}

test_removes_deeply_nested_file() {
    # Well past any plausible depth bound — proves the walk is unbounded rather
    # than merely bounded at a larger number.
    command mkdir -p "$TEST_TEMP_DIR/l1/l2/l3/l4/l5/l6/l7/l8"
    local deep="$TEST_TEMP_DIR/l1/l2/l3/l4/l5/l6/l7/l8/.fuse_hiddenFEED"
    : >"$deep"

    run_cleanup "$TEST_TEMP_DIR" >/dev/null

    assert_file_not_exists "$deep" \
        "Removes .fuse_hidden file nested 8 levels deep"
}

test_removes_top_level_file() {
    # The flat case worked before the fix; make sure it still does.
    local flat="$TEST_TEMP_DIR/.fuse_hiddenBEEF"
    : >"$flat"

    run_cleanup "$TEST_TEMP_DIR" >/dev/null

    assert_file_not_exists "$flat" \
        "Removes top-level .fuse_hidden file (no regression on flat repos)"
}

test_prunes_git_directory() {
    # .git is pruned for cost, not correctness — but a prune that accidentally
    # swept it would be a nasty surprise, so pin the behavior.
    command mkdir -p "$TEST_TEMP_DIR/.git/objects"
    local in_git="$TEST_TEMP_DIR/.git/objects/.fuse_hiddenGIT1"
    : >"$in_git"

    run_cleanup "$TEST_TEMP_DIR" >/dev/null

    assert_file_exists "$in_git" \
        "Does not descend into .git (pruned)"
}

test_prunes_node_modules() {
    command mkdir -p "$TEST_TEMP_DIR/node_modules/pkg"
    local in_nm="$TEST_TEMP_DIR/node_modules/pkg/.fuse_hiddenNM01"
    : >"$in_nm"

    run_cleanup "$TEST_TEMP_DIR" >/dev/null

    assert_file_exists "$in_nm" \
        "Does not descend into node_modules (pruned)"
}

test_leaves_unrelated_files() {
    command mkdir -p "$TEST_TEMP_DIR/src/deep"
    local keep="$TEST_TEMP_DIR/src/deep/regular.txt"
    : >"$keep"

    run_cleanup "$TEST_TEMP_DIR" >/dev/null

    assert_file_exists "$keep" \
        "Leaves non-.fuse_hidden files untouched"
}

test_reports_cleaned_count() {
    command mkdir -p "$TEST_TEMP_DIR/x/y/z"
    : >"$TEST_TEMP_DIR/.fuse_hidden0001"
    : >"$TEST_TEMP_DIR/x/.fuse_hidden0002"
    : >"$TEST_TEMP_DIR/x/y/z/.fuse_hidden0003"

    local count
    count=$(run_cleanup "$TEST_TEMP_DIR")

    assert_equals "3" "$count" \
        "Reports the number of files removed on stdout"
}

test_reports_zero_when_clean() {
    command mkdir -p "$TEST_TEMP_DIR/empty"

    local count
    count=$(run_cleanup "$TEST_TEMP_DIR")

    assert_equals "0" "$count" \
        "Reports 0 when there is nothing to clean"
}

test_disable_gate_removes_nothing() {
    local flat="$TEST_TEMP_DIR/.fuse_hiddenSKIP"
    : >"$flat"

    local rc=0
    FUSE_CLEANUP_DISABLE=true FUSE_CLEANUP_ROOTS="$TEST_TEMP_DIR" \
        bash "$SOURCE_FILE" >/dev/null || rc=$?

    assert_equals "0" "$rc" "Exits 0 when disabled"
    assert_file_exists "$flat" \
        "FUSE_CLEANUP_DISABLE=true removes nothing"
}

test_fallback_root_is_used() {
    # Body shared with the held-default-lock cases in fuse-cleanup-locks.sh.
    assert_fallback_root_swept
}

test_missing_root_exits_clean() {
    # A fallback root that does not exist must not error.
    local stub
    stub=$(stub_findmnt)

    local rc=0
    FUSE_CLEANUP_FINDMNT="$stub" FUSE_CLEANUP_FALLBACK_ROOT="$TEST_TEMP_DIR/does-not-exist" \
        bash "$SOURCE_FILE" >/dev/null || rc=$?

    assert_equals "0" "$rc" "Exits 0 when the fallback root does not exist"
}

test_no_root_configured_exits_clean() {
    local stub
    stub=$(stub_findmnt)

    local rc=0
    local out
    out=$(FUSE_CLEANUP_FINDMNT="$stub" bash "$SOURCE_FILE" 2>/dev/null) || rc=$?

    assert_equals "0" "$rc" "Exits 0 with no root configured"
    assert_equals "0" "$out" "Reports 0 with no root to sweep"
}

test_idempotent() {
    command mkdir -p "$TEST_TEMP_DIR/a/b/c/d"
    : >"$TEST_TEMP_DIR/a/b/c/d/.fuse_hiddenTWICE"

    run_cleanup "$TEST_TEMP_DIR" >/dev/null

    local second
    second=$(run_cleanup "$TEST_TEMP_DIR")

    assert_equals "0" "$second" \
        "Second run is a clean no-op (idempotent)"
}

# ============================================================================
# Multi-root sweep and the -type f restriction (issue #952)
# ============================================================================

test_sweeps_every_root() {
    # FUSE_CLEANUP_ROOTS is newline-separated and the script loops over every
    # entry, but every test above passes exactly one root — so the loop body was
    # covered and the LOOP was not. The cron leg routinely sweeps several FUSE
    # mounts (this dev container has two), which makes the multi-root path the
    # production one.
    #
    # The count assertion is what discriminates: an implementation that swept
    # only the first root still removes a file and still prints a number, so
    # asserting "the first file is gone" passes against it. Asserting 2 does not.
    #
    # The list also carries a nonexistent root and a trailing blank line, so the
    # `[ -z "$root" ]` and `[ -d "$root" ]` continues are driven in the same
    # pass — they must SKIP the entry, not abort the remaining roots.
    command mkdir -p "$TEST_TEMP_DIR/mount-a/deep" "$TEST_TEMP_DIR/mount-b/deeper/still"
    local in_a="$TEST_TEMP_DIR/mount-a/deep/.fuse_hiddenAAAA"
    local in_b="$TEST_TEMP_DIR/mount-b/deeper/still/.fuse_hiddenBBBB"
    : >"$in_a"
    : >"$in_b"

    local count
    count=$(run_cleanup "$TEST_TEMP_DIR/mount-a
$TEST_TEMP_DIR/does-not-exist
$TEST_TEMP_DIR/mount-b
")

    assert_file_not_exists "$in_a" "Sweeps the first root"
    assert_file_not_exists "$in_b" \
        "Sweeps a LATER root too — the loop does not stop after the first"
    assert_equals "2" "$count" \
        "Counts removals across every root (issue #952)"
}

test_skips_hidden_named_symlink() {
    # Pins `-type f`, and pins it with a fixture that DISCRIMINATES.
    #
    # The obvious fixture — a DIRECTORY named .fuse_hiddenXXXX — proves nothing:
    # `rm -f` refuses a directory whether or not the walk printed it, so the
    # directory survives and the count stays 0 against the mutant with -type f
    # deleted. A symlink is the case that genuinely differs. find uses lstat by
    # default, so -type f excludes it; without -type f it is printed and `rm -f`
    # SUCCEEDS on it, removing the link and incrementing the count.
    #
    # Excluding it is also correct intent, not just a test artifact: FUSE only
    # ever renames regular files to .fuse_hiddenXXXX, so a symlink wearing that
    # name is something else's and not the GC's to delete.
    local link="$TEST_TEMP_DIR/.fuse_hiddenLINK"
    command ln -s "$TEST_TEMP_DIR/no-such-target" "$link"

    local count
    count=$(run_cleanup "$TEST_TEMP_DIR")

    if [ -L "$link" ]; then
        pass_test "Leaves a symlink named .fuse_hidden* alone (-type f, issue #952)"
    else
        fail_test "Removed a symlink named .fuse_hidden* — -type f missing from the walk"
    fi
    assert_equals "0" "$count" \
        "Does not count a symlink named .fuse_hidden* as cleaned"
}

test_descends_hidden_named_directory() {
    # The other half of -type f: a DIRECTORY named .fuse_hiddenXXXX is not itself
    # a removal target. On its own that assertion is vacuous (see the symlink
    # test above), so the load-bearing half here is the inner file — the walk
    # must DESCEND into such a directory rather than treat the name as a prune.
    # A real .fuse_hidden* file stranded underneath one would otherwise be
    # invisible to the GC forever.
    command mkdir -p "$TEST_TEMP_DIR/.fuse_hiddenDIR"
    local inner="$TEST_TEMP_DIR/.fuse_hiddenDIR/.fuse_hiddenINNER"
    : >"$inner"

    local count
    count=$(run_cleanup "$TEST_TEMP_DIR")

    assert_dir_exists "$TEST_TEMP_DIR/.fuse_hiddenDIR" \
        "Leaves a directory named .fuse_hidden* in place"
    assert_file_not_exists "$inner" \
        "Descends INTO a .fuse_hidden* directory — the name is not a prune"
    assert_equals "1" "$count" \
        "Counts only the file, not the directory that held it"
}

test_default_lock_path_is_documented_one() {
    # The default path is load-bearing: both callers rely on it being the SAME
    # file, and lib/features/bindfs.sh creates exactly this path at build time.
    assert_file_contains "$SOURCE_FILE" \
        'FUSE_CLEANUP_LOCK:-/etc/container/lock/fuse-cleanup.lock' \
        "Defaults to the documented /etc/container/lock/fuse-cleanup.lock"
}

test_lock_not_in_tmp() {
    # /tmp is world-writable, so a lock there can be pre-planted and held by any
    # local process — the reasoning already settled for claude-setup.lock (#943).
    if command grep -qE '^[^#]*FUSE_CLEANUP_LOCK.*/tmp/' "$SOURCE_FILE"; then
        fail_test "Lock path is under world-writable /tmp (cf. #943)"
    else
        pass_test "Lock path is not under /tmp"
    fi
}

test_handles_spaces_in_path() {
    # The walk is -print0/read -d '' end to end; a path with a space must
    # survive it.
    command mkdir -p "$TEST_TEMP_DIR/dir with space/nested"
    local spaced="$TEST_TEMP_DIR/dir with space/nested/.fuse_hiddenSPACE"
    : >"$spaced"

    run_cleanup "$TEST_TEMP_DIR" >/dev/null

    assert_file_not_exists "$spaced" \
        "Removes a .fuse_hidden file under a path containing spaces"
}

# ============================================================================
# findmnt-discovered roots (issue #976)
# ============================================================================
#
# The held-open half of #976 (test_skips_file_held_open, which drives the
# fuser branch for real) needs a background holder, so it lives in
# fuse-cleanup-locks.sh.

# A findmnt stub that reports ROOT as the one FUSE mount. Echoes the stub path.
stub_findmnt_reporting() {
    local root="$1"
    local stub_dir="$TEST_TEMP_DIR/stub-bin"
    command mkdir -p "$stub_dir"
    command printf '%s\n' '#!/bin/bash' "printf '%s\\n' $(printf '%q' "$root")" \
        >"$stub_dir/findmnt"
    command chmod +x "$stub_dir/findmnt"
    echo "$stub_dir/findmnt"
}

test_sweeps_findmnt_discovered_root() {
    # The production path: no ROOTS override, roots come from findmnt. Every
    # other behavioral test bypasses discovery via FUSE_CLEANUP_ROOTS, and
    # stub_findmnt only ever reports no mounts, so a discovery bug would pass.
    local mount="$TEST_TEMP_DIR/mount"
    local fallback="$TEST_TEMP_DIR/fallback"
    command mkdir -p "$mount/a/b/c" "$fallback"
    local discovered="$mount/a/b/c/.fuse_hiddenDISC"
    local fallback_file="$fallback/.fuse_hiddenFALLBACK"
    : >"$discovered"
    : >"$fallback_file"

    local stub
    stub=$(stub_findmnt_reporting "$mount")

    local count
    count=$(FUSE_CLEANUP_FINDMNT="$stub" FUSE_CLEANUP_FALLBACK_ROOT="$fallback" \
        FUSE_CLEANUP_LOCK="$TEST_TEMP_DIR/sweep.lock" bash "$SOURCE_FILE")

    assert_equals "1" "$count" "Reports the file found under the discovered root"
    assert_file_not_exists "$discovered" "Sweeps a root discovered via findmnt"
    # Discovery outranks the fallback: with a live mount found, the fallback
    # root is not swept.
    assert_file_exists "$fallback_file" \
        "Does not sweep the fallback root when findmnt reports a mount"
}

# ============================================================================
# Run all tests
# ============================================================================

# Static analysis
run_test test_script_exists "Script exists"
run_test test_syntax_valid "Script has valid bash syntax"
run_test test_no_maxdepth_bound "Walk is not depth-bounded"
run_test test_uses_findmnt_for_roots "Discovers roots via findmnt"
run_test test_checks_fuser "Checks fuser before removal"
run_test test_honors_disable_gate "Honors FUSE_CLEANUP_DISABLE"
run_test test_default_lock_path_is_documented_one "Default lock path is the documented one"
run_test test_lock_not_in_tmp "Lock path is not under /tmp"

# Behavioral tests
run_test_with_setup test_removes_nested_file "Removes file nested 4 deep (#948)"
run_test_with_setup test_removes_deeply_nested_file "Removes file nested 8 deep"
run_test_with_setup test_removes_top_level_file "Removes top-level file"
run_test_with_setup test_prunes_git_directory "Prunes .git"
run_test_with_setup test_prunes_node_modules "Prunes node_modules"
run_test_with_setup test_leaves_unrelated_files "Leaves unrelated files"
run_test_with_setup test_reports_cleaned_count "Reports cleaned count"
run_test_with_setup test_reports_zero_when_clean "Reports 0 when clean"
run_test_with_setup test_disable_gate_removes_nothing "Disable gate removes nothing"
run_test_with_setup test_fallback_root_is_used "Fallback root is swept"
run_test_with_setup test_missing_root_exits_clean "Missing root exits clean"
run_test_with_setup test_no_root_configured_exits_clean "No root configured exits clean"
run_test_with_setup test_idempotent "Idempotent"
run_test_with_setup test_handles_spaces_in_path "Handles spaces in paths"

# Multi-root sweep and -type f (#952)
run_test_with_setup test_sweeps_every_root "Sweeps every root in FUSE_CLEANUP_ROOTS (#952)"
run_test_with_setup test_skips_hidden_named_symlink "Skips a .fuse_hidden* symlink (-type f)"
run_test_with_setup test_descends_hidden_named_directory "Descends into a .fuse_hidden* directory"

# findmnt discovery (#976)
run_test_with_setup test_sweeps_findmnt_discovered_root "Sweeps a findmnt-discovered root (#976)"

# Generate test report
generate_report
