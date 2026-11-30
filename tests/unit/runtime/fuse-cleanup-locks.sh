#!/usr/bin/env bash
# Unit tests for lib/runtime/fuse-cleanup.sh — overlap lock and held-open skip
#
# The cases here need a live background process: a flock holder (issues #950,
# #1806) or a process holding a file open (#976). They also pin the reap of
# those holders when a case never releases them (#1815). Split out of
# fuse-cleanup.sh in #1832. Walk, root and findmnt cases stay there; setup,
# teardown and the holder reap are shared via
# tests/framework/helpers/fuse-cleanup.sh.

set -euo pipefail

# Source test framework
source "$(dirname "${BASH_SOURCE[0]}")/../../framework.sh"

# Initialize test framework
init_test_framework

# Test suite
test_suite "FUSE Hidden File Cleanup Lock and Holder Tests"

# Shared fixtures: SOURCE_FILE, setup/teardown, reap_holder,
# reap_holder_if_same, process_identity, run_test_with_setup, run_cleanup,
# stub_findmnt, assert_fallback_root_swept. Sourced after init_test_framework —
# setup() reads TEST_SCRATCH_BASE.
source "$(dirname "${BASH_SOURCE[0]}")/../../framework/helpers/fuse-cleanup.sh"

# ============================================================================
# Overlap guard (issue #950)
# ============================================================================
# Behavioral, like everything else in these suites: the property under test is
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
# LOCK_HOLDER_PID. Pass that to release_lock. Also records LOCK_HOLDER_ID, the
# holder's process_identity, so teardown never reaps a recycled PID (#1832).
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
    LOCK_HOLDER_ID=$(process_identity "$pid")
}

# Release a lock taken by hold_lock.
#
# reap_holder kills the `sleep` child and then the flock parent, and waits for
# the parent. The child no longer holds the fd (hold_lock passes -o), but it
# still has to go so it does not outlive the case. The lock is released when
# the parent exits, so by the time `wait` returns it is free. The poll below
# confirms that rather than assuming it, for up to RELEASE_LOCK_POLLS x 0.1s
# (default 100, i.e. 10s). Returns non-zero if the lock is still held then.
release_lock() {
    local pid="$1" lock="$2" polls="${RELEASE_LOCK_POLLS:-100}"

    reap_holder "$pid"
    # Released: teardown must not re-kill this PID, which may since be reused.
    LOCK_HOLDER_PID="" LOCK_HOLDER_ID=""

    local waited=0
    until lock_is_free "$lock"; do
        sleep 0.1
        waited=$((waited + 1))
        [ "$waited" -gt "$polls" ] && break
    done
    # Explicit status: a loop ending in `[ ... ] && break` returns that test's
    # false status, so a case ending in release_lock flaked as "returned 1
    # without recording a verdict" (#1815). Non-zero only when the wait ran out
    # AND one last probe still finds the lock held (it may have freed during
    # the final sleep).
    [ "$waited" -le "$polls" ] || lock_is_free "$lock"
}

test_release_lock_reports_timeout() {
    # #1832: pins release_lock's status, which a case relies on to tell a stuck
    # holder from a released one. The lock is held by this shell on an fd, not
    # by a background holder, so it stays held for exactly as long as the case
    # says. release_lock is handed an empty PID, which reap_holder skips, so
    # only the poll runs and it must run out. A 3-poll bound keeps this at
    # about 0.3s instead of the default 10s.
    if ! command -v flock >/dev/null 2>&1; then
        skip_test "flock not available on this host"
        return 0
    fi
    local lock="$TEST_TEMP_DIR/stuck.lock" fd
    exec {fd}>"$lock"
    if ! flock -n "$fd" || lock_is_free "$lock"; then
        exec {fd}>&-
        fail_test "Setup: could not hold $lock — timeout not reproduced"
        return 0
    fi

    local RELEASE_LOCK_POLLS=3 rc_held=0 rc_free=0
    release_lock "" "$lock" || rc_held=$?

    # The other half: once the lock frees, the same call returns 0.
    exec {fd}>&-
    release_lock "" "$lock" || rc_free=$?

    assert_not_equals "0" "$rc_held" \
        "release_lock returns non-zero when the lock is still held at the bound"
    assert_equals "0" "$rc_free" \
        "release_lock returns 0 when the lock is free"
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
    assert_fallback_root_swept

    release_lock "$holder" "$held_default"
}

# #1815: run teardown on a holder the case never released, and require the
# holder, every child captured from it (the fd-inheriting `sleep`) and any extra
# PIDs passed (fd holders found by the caller's handshake) to be gone.
# Args: holder PID, label, [extra PID...]. Records the verdict.
#
# `pgrep -P` sees direct children only. That is complete because each holder is
# one level deep by construction (#1832; see reap_holder in the shared helpers).
# A holder that grew a grandchild would need a recursive walk here.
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
        # Already gone; nothing to re-kill.
        LOCK_HOLDER_PID="" LOCK_HOLDER_ID="" HOLDER_PID="" HOLDER_ID=""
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

# Start `sleep 30` in the background and return once it has exec'd, setting
# SLEEPER_PID. Until the exec, the `&` child is a fork of this shell and still
# carries the framework's EXIT trap. A TERM in that window runs the trap, which
# `rm -rf`s the whole scratch base. The lock path then vanishes mid-case and
# flock silently re-creates it as a fresh, free file (#1832). hold_lock and
# hold_open are safe: they return only once flock or the holder bash is
# running, which is past the exec. Returns 1 if the exec is never seen; the
# caller must then not signal SLEEPER_PID. Without /proc, waits a fixed 0.5s.
spawn_sleeper() {
    command sleep 30 >/dev/null 2>&1 &
    SLEEPER_PID=$!
    if [ ! -d /proc/self ]; then
        command sleep 0.5
        return 0
    fi
    local comm waited=0
    until { read -r comm <"/proc/$SLEEPER_PID/comm"; } 2>/dev/null &&
        [ "$comm" = "sleep" ]; do
        waited=$((waited + 1))
        [ "$waited" -gt 50 ] && return 1
        command sleep 0.1
    done
    return 0
}

test_process_identity_reports_dead_as_gone() {
    # process_identity is what keeps a dead holder from faking a pass in
    # assert_teardown_reaps and from being reaped in teardown, so its
    # "nothing" answers need pinning, not just its live one (#1832). A zombie
    # is the case `kill -0` gets wrong. Fixture: a bash that backgrounds a
    # short child and then execs a sleep that never waits, so the child stays
    # a zombie for that sleep's lifetime. The child outlives the exec: one
    # that exits first is reaped by the still-running bash and never zombies.
    # BASH_ENV is cleared so the fixture bash does not first source the
    # container rc files, which under parallel load can outlast the wait.
    if [ ! -d /proc/self ]; then
        skip_test "no /proc; process_identity uses its kill -0 fallback"
        return 0
    fi
    BASH_ENV="" command bash -c 'command sleep 1 & exec sleep 30' \
        >/dev/null 2>&1 &
    local parent=$! zombie="" state="" waited=0
    while [ "$state" != "Z" ]; do
        waited=$((waited + 1))
        if [ "$waited" -gt 150 ]; then
            reap_holder "$parent"
            fail_test "Setup: no zombie child of $parent appeared"
            return 0
        fi
        command sleep 0.1
        zombie=$(command pgrep -P "$parent" || true)
        [ -n "$zombie" ] || continue
        state=$(command ps -o stat= -p "$zombie" 2>/dev/null || true)
        state="${state:0:1}"
    done
    local zombie_id live_id
    zombie_id=$(process_identity "$zombie")
    live_id=$(process_identity "$parent")
    reap_holder "$parent" # exec'd sleep; reaping it releases the zombie too

    # The live parent is the control: same helper, same moment, non-empty.
    assert_not_equals "" "$live_id" "process_identity reports a live process"
    assert_equals "" "$zombie_id" "process_identity reports a zombie as gone"

    # A PID above pid_max can never exist.
    local pid_max
    { read -r pid_max </proc/sys/kernel/pid_max; } 2>/dev/null || pid_max=4194304
    assert_equals "" "$(process_identity "$((pid_max + 1))")" \
        "process_identity reports a nonexistent PID as gone"
}

test_teardown_spares_recycled_holder_pid() {
    # #1832: an unreleased holder exits on its own after 30s, and its PID may
    # then belong to an unrelated process. Fake that: point LOCK_HOLDER_PID at
    # a live bystander whose recorded identity no longer matches. teardown must
    # leave it alone. Without the identity check it is killed.
    local bystander id
    if ! spawn_sleeper; then
        # Not reaped: it may still be a fork of this shell (see spawn_sleeper).
        fail_test "Setup: bystander $SLEEPER_PID never exec'd sleep"
        return 0
    fi
    bystander="$SLEEPER_PID"
    id=$(process_identity "$bystander")
    if [ -z "$id" ]; then
        fail_test "Setup: bystander $bystander not running"
        return 0
    fi

    # shellcheck disable=SC2034 # read by teardown (tests/framework/helpers)
    LOCK_HOLDER_PID="$bystander" LOCK_HOLDER_ID="$bystander:recycled"
    teardown
    setup # restore per-case state; run_test's own teardown runs after this

    local after
    after=$(process_identity "$bystander")
    command kill "$bystander" 2>/dev/null || true
    wait "$bystander" 2>/dev/null || true
    assert_equals "$id" "$after" \
        "teardown does not signal a holder PID whose identity changed"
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
    # opens BEFORE it execs `sleep`. Wait until a process named `sleep` itself
    # holds the file, and snapshot those PIDs. hold_open's explicit exec makes
    # that the holder PID itself, but the snapshot does not assume it: a holder
    # that forked its sleep instead would still be caught leaking the child.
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

# ============================================================================
# fuser held-open skip (issue #976)
# ============================================================================
#
# test_checks_fuser in fuse-cleanup.sh only pins the word "fuser" in the
# source; deleting the `&& continue` after it would leave that green while
# yanking files out from under live readers. test_skips_file_held_open drives
# the branch for real.

# Hold FILE open from a background process, and return only once fuser actually
# sees the holder. Sets HOLDER_PID. Same readiness-poll shape as hold_lock: a
# fixed sleep would let a slow runner sweep the file before the fd is open.
# Returns 1 if fuser never sees the holder, so the caller can fail as a setup
# error rather than on a misleading count. Also records HOLDER_ID, the holder's
# process_identity, so teardown never reaps a recycled PID (#1832).
#
# The holder execs its `sleep` explicitly (#1832) rather than relying on bash
# exec-optimizing the last command, which `command sleep` does not guarantee.
# HOLDER_PID therefore IS the fd-holding sleep, with no child to orphan. `exec`
# looks the name up on PATH and skips aliases and functions, so the bare name is
# safe here.
hold_open() {
    local file="$1"
    command bash -c 'exec 3<"$1"; exec sleep 30' _ "$file" >/dev/null 2>&1 &
    HOLDER_PID=$!
    HOLDER_ID=$(process_identity "$HOLDER_PID")
    local waited=0
    until command fuser "$file" >/dev/null 2>&1; do
        command sleep 0.1
        waited=$((waited + 1))
        [ "$waited" -gt 100 ] && return 1
    done
    return 0
}

# Reap a hold_open holder (see reap_holder) and clear its globals.
release_open() {
    reap_holder "$1"
    # shellcheck disable=SC2034 # read by teardown (tests/framework/helpers)
    HOLDER_PID="" HOLDER_ID=""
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

# ============================================================================
# Run all tests
# ============================================================================

# Overlap guard (#950)
run_test_with_setup test_skips_when_lock_is_held "Skips the walk while the lock is held (#950)"
run_test_with_setup test_sweeps_after_lock_released "Sweeps once the lock is released"
run_test_with_setup test_symlinked_lock_path_still_sweeps "Symlinked lock path degrades to unlocked"
run_test_with_setup test_unopenable_lock_path_still_sweeps "Unopenable lock path degrades to unlocked"
run_test_with_setup test_lock_is_non_blocking "Lock is non-blocking, not queueing"
run_test_with_setup test_setup_uses_per_test_lock "Setup gives each case a per-test lock (#1806)"
run_test_with_setup test_fallback_sweeps_while_default_lock_held "Fallback sweep ignores a held default lock (#1806)"
run_test_with_setup test_fallback_sweeps_with_special_chars_in_path "Default-lock rewrite survives #, & and \\ in the path (#1815)"
run_test_with_setup test_release_lock_reports_timeout "release_lock returns non-zero on timeout (#1832)"
run_test_with_setup test_process_identity_reports_dead_as_gone "process_identity reports zombie and missing PIDs as gone (#1832)"
run_test_with_setup test_teardown_spares_recycled_holder_pid "Teardown spares a recycled holder PID (#1832)"
run_test_with_setup test_teardown_reaps_unreleased_lock_holder "Teardown reaps an unreleased lock holder (#1815)"
run_test_with_setup test_teardown_reaps_unreleased_open_holder "Teardown reaps an unreleased open-file holder (#1815)"

# Held-open skip and findmnt discovery (#976)
run_test_with_setup test_skips_file_held_open "Skips a file a live process holds open (#976)"

# Generate test report
generate_report
