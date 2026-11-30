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

# Source file under test
SOURCE_FILE="$PROJECT_ROOT/lib/runtime/fuse-cleanup.sh"

setup() {
    local unique_id
    unique_id="$$-$(date +%s%N)"
    export TEST_TEMP_DIR="$TEST_SCRATCH_BASE/test-fuse-cleanup-$unique_id"
    command mkdir -p "$TEST_TEMP_DIR"
    # Every behavioral case gets a per-test lock by default (#1806). Without it
    # an invocation that forgets to pass FUSE_CLEANUP_LOCK falls through to the
    # host-wide /etc/container/lock/fuse-cleanup.lock, and any concurrent suite
    # run or live boot sweep holding that lock turns the sweep into a silent
    # exit-0 no-op — the "Fallback root is swept" flake under pre-push load.
    # Cases that exercise the lock itself still override this inline.
    export FUSE_CLEANUP_LOCK="$TEST_TEMP_DIR/sweep.lock"
}

teardown() {
    # Reap any background holder a case left behind (#1815). A case that
    # returns before its release_lock/release_open (e.g. a fail_test + return
    # added between hold and release) would otherwise orphan `sleep 30` for its
    # full lifetime. run_test calls teardown after any return, so this is the
    # one place that always runs. The release helpers clear these globals, so a
    # non-empty value here means the case never released.
    reap_holder "${LOCK_HOLDER_PID:-}"
    reap_holder "${HOLDER_PID:-}"
    LOCK_HOLDER_PID=""
    HOLDER_PID=""
    if [ -n "${TEST_TEMP_DIR:-}" ]; then
        command rm -rf "$TEST_TEMP_DIR"
    fi
    unset TEST_TEMP_DIR FUSE_CLEANUP_DISABLE FUSE_CLEANUP_ROOTS \
        FUSE_CLEANUP_FALLBACK_ROOT FUSE_CLEANUP_LOCK 2>/dev/null || true
}

# Kill a background holder and its children. The `sleep` inside each holder is
# a CHILD, so it goes first. hold_open's child inherits the held fd. hold_lock's
# does not (it passes -o), but it would still outlive the case. The parent is
# SIGSTOPped before its children are collected: flock takes the lock before
# forking its child, so a running parent could fork between `pkill -P` and
# `kill` and leave that late child orphaned. A stopped process cannot
# fork; TERM is then delivered on CONT. A no-op for an empty or dead PID.
# The suite cannot pin this ordering deterministically (its cases wait for the
# child first); a 200-iteration reap-right-after-fork probe leaked once with
# pkill-then-kill and never with STOP-first (#1815). Keep the order.
reap_holder() {
    local pid="${1:-}"
    [ -n "$pid" ] || return 0
    command kill -STOP "$pid" 2>/dev/null || true
    command pkill -P "$pid" 2>/dev/null || true
    command kill -TERM "$pid" 2>/dev/null || true
    command kill -CONT "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
}

run_test_with_setup() {
    local test_function="$1"
    local test_description="$2"
    setup
    run_test "$test_function" "$test_description"
    teardown
}

# Run the GC against a scratch root, echoing its stdout (the cleaned count).
#
# The lock is pointed at a per-test scratch path (#950). Two reasons: the real
# /etc/container/lock/fuse-cleanup.lock does not exist on a bare test host, and
# on a host where it DOES exist a live container sweep holding it would make
# every behavioral test below skip its walk and assert against 0.
run_cleanup() {
    local root="$1"
    FUSE_CLEANUP_ROOTS="$root" FUSE_CLEANUP_LOCK="$TEST_TEMP_DIR/sweep.lock" \
        bash "$SOURCE_FILE"
}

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

# Build a findmnt stub that reports no FUSE mounts, so the fallback path can be
# exercised for real. Needed because this project's own dev container mounts its
# workspace via bindfs — the genuine findmnt returns that live tree.
#
# The stub is injected via FUSE_CLEANUP_FINDMNT rather than by prepending to
# PATH: the container's BASH_ENV rc files re-export PATH, so a prepended stub
# dir is silently dropped before the script under test ever runs.
# Echoes the stub's path.
stub_findmnt() {
    local stub_dir="$TEST_TEMP_DIR/stub-bin"
    command mkdir -p "$stub_dir"
    command printf '%s\n' '#!/bin/bash' 'exit 0' >"$stub_dir/findmnt"
    command chmod +x "$stub_dir/findmnt"
    echo "$stub_dir/findmnt"
}

test_fallback_root_is_used() {
    # The boot pass's path: no FUSE mounts, so the fallback root is swept —
    # and swept to full depth, like everything else.
    local sweep_root="$TEST_TEMP_DIR/workspace"
    command mkdir -p "$sweep_root/deep/er/still"
    local nested="$sweep_root/deep/er/still/.fuse_hiddenFB01"
    : >"$nested"

    local stub
    stub=$(stub_findmnt)

    FUSE_CLEANUP_FINDMNT="$stub" FUSE_CLEANUP_FALLBACK_ROOT="$sweep_root" \
        bash "$SOURCE_FILE" >/dev/null

    assert_file_not_exists "$nested" \
        "Sweeps FUSE_CLEANUP_FALLBACK_ROOT when no FUSE mount is found"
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

# ============================================================================
# Overlap guard (issue #950)
# ============================================================================
# Behavioral, like everything else in this file: the property under test is
# "a second concurrent sweep does not walk", which no static assertion reaches.

# Is LOCK free right now? Non-blocking probe; exits 0 only if it took the lock.
#
# Every lock helper below execs flock's command directly and passes -o. Never
# use `flock -c` here (#1831). `-c` runs `$SHELL -c`. Under this project's
# BASH_ENV=/etc/bash_env, that bash sources /etc/bashrc.d/*.sh and forks about
# 46 helpers (command substitutions, dirname, stat, grep). All of them inherit
# the locked fd, and at least one comsub subshell is reaped only after the
# probe's flock parent has exited. So for about 1ms after a "successful" probe
# returns, an orphaned grandchild still holds the probe's own lock. The next
# lock attempt gets EAGAIN, and fuser finds nobody because the orphan is gone
# before it looks. That was the post-release sweep flake: 126/640 in a
# standalone repro, 0/640 with BASH_ENV unset, and 0/1280 with these helpers.
# It also explains why an extra probe at the end of release_lock made things
# worse (#1828): every probe created a fresh transient holder. `-o` closes the
# fd before the exec, so `true` never holds it either.
lock_is_free() {
    flock -n -o "$1" true 2>/dev/null
}

# Hold a lock out-of-process for longer than any sweep here can take, setting
# LOCK_HOLDER_PID. Pass that to release_lock.
#
# `flock -o <file> sleep 30` (no shell; see lock_is_free) means the `sleep`
# child does NOT inherit the locked fd. The lock lives exactly as long as the
# flock process, and reap_holder's `wait` observes that.
#
# The PID is returned in a GLOBAL, not echoed, on purpose. Under
# `holder=$(hold_lock ...)` the backgrounded holder inherits the command
# substitution's stdout pipe, so the substitution blocks until that fd closes —
# i.e. for the holder's full lifetime. The first version of this helper did
# exactly that: every "held lock" test silently waited out the 30s sleep and
# then swept an already-free lock, which reads as "the guard did not fire"
# rather than as a hang.
hold_lock() {
    local lock="$1"
    : >"$lock"
    flock -o "$lock" sleep 30 >/dev/null 2>&1 &
    local pid=$!
    # Wait for the lock to be genuinely held rather than sleeping a guessed
    # interval: a loaded runner can take longer than any fixed sleep, and the
    # race is silent (the sweep would "skip" a lock nobody holds and the test
    # would pass for the wrong reason).
    local waited=0
    while lock_is_free "$lock"; do
        sleep 0.1
        waited=$((waited + 1))
        [ "$waited" -gt 100 ] && break
    done
    LOCK_HOLDER_PID="$pid"
}

# Release a lock taken by hold_lock.
#
# reap_holder kills the `sleep` child and then the flock parent, and waits for
# the parent. The child no longer holds the fd (hold_lock passes -o), but it
# still has to go so it does not outlive the case. The lock is released when
# the parent exits, so by the time `wait` returns it is free. The poll below
# confirms that rather than assuming it.
release_lock() {
    local pid="$1" lock="$2"

    reap_holder "$pid"
    # Released: teardown must not re-kill this PID, which may since be reused.
    LOCK_HOLDER_PID=""

    local waited=0
    until lock_is_free "$lock"; do
        sleep 0.1
        waited=$((waited + 1))
        [ "$waited" -gt 100 ] && break
    done
    # Explicit status: a loop ending in `[ ... ] && break` returns that test's
    # false status, so a case ending in release_lock flaked as "returned 1
    # without recording a verdict" (#1815). Non-zero only when the wait ran out
    # AND one last probe still finds the lock held (it may have freed during
    # the final sleep).
    [ "$waited" -le 100 ] || lock_is_free "$lock"
}

test_skips_when_lock_is_held() {
    # THE regression test for #950. A held lock must make the sweep a no-op —
    # and it must be a no-op on the WALK, not merely on the exit code, so the
    # fixture file has to survive.
    if ! command -v flock >/dev/null 2>&1; then
        skip_test "flock not available on this host"
        return
    fi

    command mkdir -p "$TEST_TEMP_DIR/a/b/c"
    local victim="$TEST_TEMP_DIR/a/b/c/.fuse_hiddenLOCK"
    : >"$victim"

    local lock="$TEST_TEMP_DIR/held.lock"
    local holder
    hold_lock "$lock"
    holder="$LOCK_HOLDER_PID"

    local count rc=0
    count=$(FUSE_CLEANUP_ROOTS="$TEST_TEMP_DIR" FUSE_CLEANUP_LOCK="$lock" \
        bash "$SOURCE_FILE") || rc=$?

    release_lock "$holder" "$lock"

    assert_equals "0" "$rc" "Exits 0 when another sweep holds the lock"
    assert_equals "0" "$count" "Reports 0 when another sweep holds the lock"
    assert_file_exists "$victim" \
        "Skips the walk entirely while the lock is held (issue #950)"
}

test_sweeps_after_lock_released() {
    # The other half: the guard must not be sticky. Once the holder is gone the
    # very next invocation sweeps normally — this is what makes "skip" safe,
    # since the skipped work is picked up on the next tick.
    if ! command -v flock >/dev/null 2>&1; then
        skip_test "flock not available on this host"
        return
    fi

    command mkdir -p "$TEST_TEMP_DIR/a/b/c"
    local victim="$TEST_TEMP_DIR/a/b/c/.fuse_hiddenAFTER"
    : >"$victim"

    local lock="$TEST_TEMP_DIR/released.lock"
    local holder
    hold_lock "$lock"
    holder="$LOCK_HOLDER_PID"
    release_lock "$holder" "$lock"

    local count
    count=$(FUSE_CLEANUP_ROOTS="$TEST_TEMP_DIR" FUSE_CLEANUP_LOCK="$lock" \
        bash "$SOURCE_FILE")

    assert_equals "1" "$count" "Sweeps normally once the lock is released"
    assert_file_not_exists "$victim" \
        "Removes the file the locked-out run skipped"
}

test_symlinked_lock_path_still_sweeps() {
    # Pins the `[ -L "$lock_path" ]` defence-in-depth branch — and pins it with a
    # fixture that DISCRIMINATES. A symlink whose target is free proves nothing:
    # the sweep runs whether or not the branch exists, so that version of this
    # test passes against the mutant with the branch deleted (verified).
    #
    # The fixture therefore reproduces what the branch actually defends against:
    # someone plants a symlink as the lock path and holds its TARGET. Following
    # the link would take flock on a held file, the sweep would skip, and the
    # planted link becomes an off switch for the GC. Refusing to follow it means
    # the sweep proceeds unlocked, which is contended but never suppressed.
    if ! command -v flock >/dev/null 2>&1; then
        skip_test "flock not available on this host"
        return
    fi

    command mkdir -p "$TEST_TEMP_DIR/deep/deeper"
    local victim="$TEST_TEMP_DIR/deep/deeper/.fuse_hiddenSYMLINK"
    : >"$victim"

    local target="$TEST_TEMP_DIR/planted-target.lock"
    local link="$TEST_TEMP_DIR/planted.lock"
    command ln -s "$target" "$link"

    local holder
    hold_lock "$target"
    holder="$LOCK_HOLDER_PID"

    local count
    count=$(FUSE_CLEANUP_ROOTS="$TEST_TEMP_DIR" FUSE_CLEANUP_LOCK="$link" \
        bash "$SOURCE_FILE")

    release_lock "$holder" "$target"

    assert_equals "1" "$count" \
        "Sweeps unlocked when the lock path is a symlink to a HELD file"
    assert_file_not_exists "$victim" \
        "A planted symlink cannot suppress the walk (defence in depth)"
}

test_unopenable_lock_path_still_sweeps() {
    # Degrade-to-unlocked, not degrade-to-refusing. A bare host has no
    # /etc/container/lock, and refusing to sweep there would turn a cost concern
    # back into the stranded-file bug #948 fixed. Must also be SILENT — the
    # shell's own "No such file or directory" on the fd redirect would otherwise
    # leak into the cron leg's output.
    command mkdir -p "$TEST_TEMP_DIR/deep/deeper"
    local victim="$TEST_TEMP_DIR/deep/deeper/.fuse_hiddenNOLOCK"
    : >"$victim"

    local stderr_file="$TEST_TEMP_DIR/stderr.txt"
    local count
    count=$(FUSE_CLEANUP_ROOTS="$TEST_TEMP_DIR" \
        FUSE_CLEANUP_LOCK="$TEST_TEMP_DIR/no-such-dir/sweep.lock" \
        bash "$SOURCE_FILE" 2>"$stderr_file")

    assert_equals "1" "$count" \
        "Sweeps unlocked when the lock path cannot be opened"
    assert_file_not_exists "$victim" \
        "An unopenable lock path does not suppress the walk"
    assert_equals "" "$(command cat "$stderr_file")" \
        "An unopenable lock path is silent on stderr"
}

test_lock_is_non_blocking() {
    # Distinguishes -n from -w. A queueing lock would make this invocation wait
    # out the holder; a non-blocking one returns immediately. The holder sleeps
    # 30s and the assertion allows 5s, so the margin is not tight enough to
    # flake on a loaded runner while still failing a genuine `flock -w`.
    if ! command -v flock >/dev/null 2>&1; then
        skip_test "flock not available on this host"
        return
    fi

    local lock="$TEST_TEMP_DIR/blocking.lock"
    local holder
    hold_lock "$lock"
    holder="$LOCK_HOLDER_PID"

    local start elapsed
    start=$(date +%s)
    FUSE_CLEANUP_ROOTS="$TEST_TEMP_DIR" FUSE_CLEANUP_LOCK="$lock" \
        bash "$SOURCE_FILE" >/dev/null
    elapsed=$(($(date +%s) - start))

    release_lock "$holder" "$lock"

    if [ "$elapsed" -lt 5 ]; then
        pass_test "Lock is non-blocking — returns immediately (${elapsed}s)"
    else
        fail_test "Lock queued behind the holder (${elapsed}s) — expected -n"
    fi
}

# Suite isolation from the host-wide lock (issue #1806)
#
# The default lock is shared by every process on the host. A behavioral case
# that resolves to it contends with concurrent suite runs (parallel golem
# pre-push hooks) and with a real boot-time sweep, and loses silently: the
# skip branch exits 0 with nothing swept.

test_setup_uses_per_test_lock() {
    # Discriminates the setup() export: unset it and this sees an empty value,
    # leaving every case that omits FUSE_CLEANUP_LOCK on the shared default.
    assert_equals "$TEST_TEMP_DIR/sweep.lock" "${FUSE_CLEANUP_LOCK:-}" \
        "setup() exports a per-test FUSE_CLEANUP_LOCK under TEST_TEMP_DIR"
}

test_fallback_sweeps_while_default_lock_held() {
    # The observed failure, reproduced hermetically: run the fallback-root case
    # unchanged against a scratch copy of the script whose DEFAULT lock path is
    # rewritten to a lock this test holds. Any invocation that falls through to
    # the default hits the held lock, skips its walk, and fails exactly as the
    # pre-push flake did. The real host-wide lock is never touched, so parallel
    # suite runs and a live boot sweep cannot interfere with each other.
    if ! command -v flock >/dev/null 2>&1; then
        skip_test "flock not available on this host"
        return
    fi

    local held_default="$TEST_TEMP_DIR/held-default.lock"
    local script_copy="$TEST_TEMP_DIR/fuse-cleanup-copy.sh"
    # Pattern substitution, not sed: a sed replacement interpolating the path
    # is corrupted by `#`, `&` or `\` in TEST_SCRATCH_BASE (#1815). Both
    # operands are quoted, so they are literal — the quoted replacement also
    # opts out of bash 5.2's patsub_replacement, where a bare `&` means "the
    # match". $(<) drops trailing newlines; printf restores the final one.
    local default_lock="/etc/container/lock/fuse-cleanup.lock" source_text
    source_text=$(<"$SOURCE_FILE")
    command printf '%s\n' "${source_text//"$default_lock"/"$held_default"}" \
        >"$script_copy"
    if ! command grep -qF -- "$held_default" "$script_copy"; then
        fail_test "default lock path not found in $SOURCE_FILE — rewrite is a no-op"
        return
    fi

    local holder
    hold_lock "$held_default"
    holder="$LOCK_HOLDER_PID"

    # Prove the contention is real before trusting a pass: if the hold did not
    # take, this case would pass for the wrong reason.
    if lock_is_free "$held_default"; then
        release_lock "$holder" "$held_default"
        fail_test "could not hold $held_default — contention not reproduced"
        return
    fi

    # Dynamic scoping: the callee's "$SOURCE_FILE" resolves to the copy.
    local SOURCE_FILE="$script_copy"
    test_fallback_root_is_used

    release_lock "$holder" "$held_default"
}

# Identity of a running (non-zombie) process as "PID:STARTTIME", or nothing if
# PID is gone or a zombie (`kill -0` succeeds on a zombie). The start time
# (field 22 of /proc/PID/stat; fields count from after "(comm) ", so state is
# field 3) makes a recycled PID compare unequal. An entry that exists but cannot
# be read (hidepid, permissions) reports as live, so it can never fake a pass.
# Without /proc, falls back to kill -0 with an empty start time.
process_identity() {
    local pid="$1" stat
    if [ ! -d /proc/self ]; then
        command kill -0 "$pid" 2>/dev/null && command printf '%s:\n' "$pid"
        return 0
    fi
    # `read`, not $(<): under set -e a $(<) of a vanished /proc entry kills the
    # whole shell even inside `|| return`; a failed `read` redirection does not.
    if ! { read -r stat <"/proc/$pid/stat"; } 2>/dev/null; then
        [ -e "/proc/$pid" ] && command printf '%s:?\n' "$pid"
        return 0
    fi
    local -a fields
    read -r -a fields <<<"${stat##*) }"
    [ "${fields[0]}" = "Z" ] || command printf '%s:%s\n' "$pid" "${fields[19]}"
    return 0
}

# #1815: run teardown on a holder the case never released, and require the
# holder, every child captured from it (the fd-inheriting `sleep`) and any extra
# PIDs passed (fd holders found by the caller's handshake) to be gone.
# Args: holder PID, label, [extra PID...]. Records the verdict.
assert_teardown_reaps() {
    # An array, never a word-split string: the `PID:?` sentinel is a glob.
    local holder="$1" label="$2" pid id
    shift 2
    local -a ids=()
    for pid in "$holder" $(command pgrep -P "$holder" || true) "$@"; do
        id=$(process_identity "$pid")
        [ -n "$id" ] || continue
        # The holder can also be a reported fd holder; track each process once.
        [[ " ${ids[*]} " == *" $id "* ]] || ids+=("$id")
    done
    if [ "${#ids[@]}" -eq 0 ]; then
        LOCK_HOLDER_PID="" HOLDER_PID="" # already gone; nothing to re-kill
        fail_test "Setup: $label holder $holder not running — leak not reproduced"
        return 0
    fi

    teardown
    setup # restore per-case state; run_test's own teardown runs after this

    # Poll: a killed child is reparented and briefly lingers until reaped.
    local alive waited=0
    while :; do
        alive=""
        for id in "${ids[@]}"; do
            [ "$(process_identity "${id%%:*}")" = "$id" ] && alive="$alive ${id%%:*}"
        done
        [ -z "$alive" ] && break
        waited=$((waited + 1))
        [ "$waited" -gt 50 ] && break
        command sleep 0.1
    done

    # No reap on failure: these PIDs may since be recycled, and the holder's
    # own `sleep 30` bounds the leak anyway.
    if [ -n "$alive" ]; then
        fail_test "teardown left unreleased $label holder(s) alive:$alive"
    else
        pass_test "teardown reaps a $label holder the case never released"
    fi
}

test_fallback_sweeps_with_special_chars_in_path() {
    # #1815: the default-lock rewrite must treat the scratch path literally.
    # `&` (sed's / patsub's "the match"), `#` (the old sed delimiter) and `\`
    # all corrupted the old sed-interpolated copy. Re-run the held-default case
    # with TEST_TEMP_DIR — which it builds every path from — pointed at such a
    # directory; dynamic scoping carries it into the callee. teardown removes
    # the outer dir, so the nested one goes with it.
    local TEST_TEMP_DIR="$TEST_TEMP_DIR/a&b#c\\d"
    command mkdir -p "$TEST_TEMP_DIR"
    test_fallback_sweeps_while_default_lock_held
}

test_teardown_reaps_unreleased_lock_holder() {
    # A case returning between hold_lock and release_lock must not orphan the
    # flock holder. Without the reap in teardown it outlives the case by ~30s.
    if ! command -v flock >/dev/null 2>&1; then
        skip_test "flock not available on this host"
        return 0
    fi
    hold_lock "$TEST_TEMP_DIR/leaked.lock"
    # flock takes the lock BEFORE forking its `sleep` child, so hold_lock can
    # return first. Wait for the child: a snapshot without it would let a
    # teardown that kills only the parent — orphaning the sleep — pass.
    local waited=0
    until command pgrep -P "$LOCK_HOLDER_PID" >/dev/null 2>&1; do
        waited=$((waited + 1))
        if [ "$waited" -gt 50 ]; then
            reap_holder "$LOCK_HOLDER_PID"
            LOCK_HOLDER_PID=""
            fail_test "Setup: flock holder never forked its child"
            return 0
        fi
        command sleep 0.1
    done
    assert_teardown_reaps "$LOCK_HOLDER_PID" "hold_lock"
}

test_teardown_reaps_unreleased_open_holder() {
    # Same for hold_open/release_open, which teardown reaps via HOLDER_PID.
    if ! command -v fuser >/dev/null 2>&1; then
        skip_test "fuser not installed; hold_open cannot confirm its holder"
        return 0
    fi
    local file="$TEST_TEMP_DIR/leaked-open"
    : >"$file"
    if ! hold_open "$file"; then
        release_open "$HOLDER_PID"
        fail_test "Setup: fuser never saw the background holder of $file"
        return 0
    fi

    # Handshake: hold_open returns once fuser sees fd 3, which the holder bash
    # opens BEFORE it reaches `sleep`. Whether bash then execs the sleep (holder
    # PID becomes it) or forks it (a child inherits fd 3) varies, so wait until
    # a process named `sleep` itself holds the file, and snapshot those PIDs —
    # otherwise a teardown that kills only the parent could pass.
    local -a sleepers=()
    local waited=0
    while :; do
        sleep_fd_holders "$file" sleepers
        [ "${#sleepers[@]}" -gt 0 ] && break
        waited=$((waited + 1))
        if [ "$waited" -gt 50 ]; then
            release_open "$HOLDER_PID"
            fail_test "Setup: no \`sleep\` ever held $file — leak not reproduced"
            return 0
        fi
        command sleep 0.1
    done
    assert_teardown_reaps "$HOLDER_PID" "hold_open" "${sleepers[@]}"
}

# Fill array $2 with the PIDs fuser reports holding FILE whose command is
# `sleep`. fuser prints PIDs on stdout (access codes go to stderr).
sleep_fd_holders() {
    local file="$1" pid comm
    local -n _out="$2"
    _out=()
    for pid in $(command fuser "$file" 2>/dev/null || true); do
        { read -r comm <"/proc/$pid/comm"; } 2>/dev/null || continue
        [ "$comm" = "sleep" ] && _out+=("$pid")
    done
    return 0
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
# fuser held-open skip and findmnt-discovered roots (issue #976)
# ============================================================================
#
# test_checks_fuser above only pins the word "fuser" in the source; deleting the
# `&& continue` after it would leave that green while yanking files out from
# under live readers. These drive the branch for real.

# Hold FILE open from a background process, and return only once fuser actually
# sees the holder. Sets HOLDER_PID. Same readiness-poll shape as hold_lock: a
# fixed sleep would let a slow runner sweep the file before the fd is open.
# Returns 1 if fuser never sees the holder, so the caller can fail as a setup
# error rather than on a misleading count.
hold_open() {
    local file="$1"
    command bash -c 'exec 3<"$1"; command sleep 30' _ "$file" >/dev/null 2>&1 &
    HOLDER_PID=$!
    local waited=0
    until command fuser "$file" >/dev/null 2>&1; do
        command sleep 0.1
        waited=$((waited + 1))
        [ "$waited" -gt 100 ] && return 1
    done
    return 0
}

# The holder's `sleep` is a child that inherits fd 3, so kill it first (see
# reap_holder).
release_open() {
    reap_holder "$1"
    HOLDER_PID=""
}

test_skips_file_held_open() {
    if ! command -v fuser >/dev/null 2>&1; then
        skip_test "fuser not installed; the held-open skip cannot be exercised"
        return 0
    fi

    command mkdir -p "$TEST_TEMP_DIR/held" "$TEST_TEMP_DIR/free"
    local held="$TEST_TEMP_DIR/held/.fuse_hiddenHELD"
    local free="$TEST_TEMP_DIR/free/.fuse_hiddenFREE"
    : >"$held"
    : >"$free"

    if ! hold_open "$held"; then
        release_open "$HOLDER_PID"
        fail_test "Setup: fuser never saw the background holder of $held"
        return 0
    fi
    local count
    count=$(run_cleanup "$TEST_TEMP_DIR")
    release_open "$HOLDER_PID"

    # The free file is what makes this discriminate: a GC that removes nothing
    # also leaves the held file, but cannot report 1 or remove the free one.
    assert_equals "1" "$count" "Counts only the file nobody holds open"
    assert_file_exists "$held" "Leaves a .fuse_hidden file a live process holds open"
    assert_file_not_exists "$free" "Still removes the unheld file in the same sweep"
}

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

# Overlap guard (#950)
run_test_with_setup test_skips_when_lock_is_held "Skips the walk while the lock is held (#950)"
run_test_with_setup test_sweeps_after_lock_released "Sweeps once the lock is released"
run_test_with_setup test_symlinked_lock_path_still_sweeps "Symlinked lock path degrades to unlocked"
run_test_with_setup test_unopenable_lock_path_still_sweeps "Unopenable lock path degrades to unlocked"
run_test_with_setup test_lock_is_non_blocking "Lock is non-blocking, not queueing"
run_test_with_setup test_setup_uses_per_test_lock "Setup gives each case a per-test lock (#1806)"
run_test_with_setup test_fallback_sweeps_while_default_lock_held "Fallback sweep ignores a held default lock (#1806)"
run_test_with_setup test_fallback_sweeps_with_special_chars_in_path "Default-lock rewrite survives #, & and \\ in the path (#1815)"
run_test_with_setup test_teardown_reaps_unreleased_lock_holder "Teardown reaps an unreleased lock holder (#1815)"
run_test_with_setup test_teardown_reaps_unreleased_open_holder "Teardown reaps an unreleased open-file holder (#1815)"

# Held-open skip and findmnt discovery (#976)
run_test_with_setup test_skips_file_held_open "Skips a file a live process holds open (#976)"
run_test_with_setup test_sweeps_findmnt_discovered_root "Sweeps a findmnt-discovered root (#976)"

# Generate test report
generate_report
