#!/usr/bin/env bash
# Shared fixtures for the lib/runtime/fuse-cleanup.sh test suites.
#
# SOURCE-ONLY — this file defines no tests and must never be executed directly.
# It lives under tests/framework/ rather than tests/unit/ because
# run_unit_tests.sh discovers suites with `find tests/unit -name "*.sh"`, so a
# fragment anywhere beneath tests/unit would be run as a suite with zero tests.
#
# Sourced by:
#   tests/unit/runtime/fuse-cleanup.sh       (walk, roots, fallback, findmnt)
#   tests/unit/runtime/fuse-cleanup-locks.sh (overlap lock, held-open skip,
#                                             background holders and their reap)
#
# Source it AFTER framework.sh + init_test_framework — setup() reads
# TEST_SCRATCH_BASE, which init_test_framework establishes.
#
# Split out of fuse-cleanup.sh in issue #1832.

# Script under test.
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
    #
    # Each holder is reaped only if it is still the process hold_lock/hold_open
    # started (#1832). An unreleased holder exits on its own after 30s, and its
    # PID may then be reused by an unrelated process.
    #
    # No EXIT trap backs this up for a whole-shell abort (exit, SIGINT) (#1832,
    # declined). init_test_framework already owns the suite's one EXIT slot for
    # its scratch cleanup. Replacing that trap would leak the scratch tree, and
    # chaining it would mean re-evaluating `trap -p` output. An orphaned holder
    # is bounded by its own `sleep 30` anyway.
    reap_holder_if_same "${LOCK_HOLDER_PID:-}" "${LOCK_HOLDER_ID:-}"
    reap_holder_if_same "${HOLDER_PID:-}" "${HOLDER_ID:-}"
    LOCK_HOLDER_PID="" LOCK_HOLDER_ID=""
    HOLDER_PID="" HOLDER_ID=""
    if [ -n "${TEST_TEMP_DIR:-}" ]; then
        command rm -rf "$TEST_TEMP_DIR"
    fi
    unset TEST_TEMP_DIR FUSE_CLEANUP_DISABLE FUSE_CLEANUP_ROOTS \
        FUSE_CLEANUP_FALLBACK_ROOT FUSE_CLEANUP_LOCK 2>/dev/null || true
}

# Kill a background holder and its children. Each holder is exactly one level
# deep (#1832): hold_lock's flock forks `sleep` directly (no shell), and
# hold_open's bash execs its `sleep`, so `pkill -P` reaches every process.
# hold_open's sleep holds the fd. hold_lock's does not (it passes -o), but it
# would still outlive the case.
#
# The parent is SIGSTOPped before its children are collected: flock takes the
# lock before forking its child, so a running parent could fork between
# `pkill -P` and `kill` and leave that late child orphaned. A stopped process
# cannot fork; TERM is then delivered on CONT. A no-op for an empty or dead PID.
#
# The order is pinned only by this comment (#1832, declined as an in-suite
# test). A 200-iteration reap-right-after-fork probe leaked once with
# pkill-then-kill and never with STOP-first (#1815). At that rate a bounded loop
# would catch a regression only about 63% of the time, at several seconds per
# run. Keep the order.
reap_holder() {
    local pid="${1:-}"
    [ -n "$pid" ] || return 0
    command kill -STOP "$pid" 2>/dev/null || true
    command pkill -P "$pid" 2>/dev/null || true
    command kill -TERM "$pid" 2>/dev/null || true
    command kill -CONT "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
}

# reap_holder PID, but only while process_identity PID still equals ID, the
# identity recorded at hold time. An empty ID (the holder was already gone when
# it was recorded) reaps nothing. The check and the kill are not atomic, but a
# PID cannot be recycled in that window unless the holder exits within it.
reap_holder_if_same() {
    local pid="${1:-}" id="${2:-}"
    [ -n "$pid" ] && [ -n "$id" ] || return 0
    [ "$(process_identity "$pid")" = "$id" ] || return 0
    reap_holder "$pid"
}

# Identity of a running (non-zombie) process as "PID:STARTTIME", or nothing if
# PID is gone or a zombie (`kill -0` succeeds on a zombie). The start time
# (field 22 of /proc/PID/stat; fields count from after "(comm) ", so state is
# field 3) makes a recycled PID compare unequal. The start time survives exec,
# so a holder that later execs its `sleep` keeps the same identity. An entry
# that exists but cannot be read (hidepid, permissions) reports as live, so it
# can never fake a pass. Without /proc, falls back to kill -0 with an empty
# start time.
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

# The boot pass's path: no FUSE mounts, so the fallback root is swept — and
# swept to full depth, like everything else. Runs "$SOURCE_FILE" as resolved
# in the caller's scope, so the held-default-lock cases can point it at a
# rewritten copy. Records the verdict.
assert_fallback_root_swept() {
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
