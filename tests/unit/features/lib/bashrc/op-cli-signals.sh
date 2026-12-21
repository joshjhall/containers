#!/usr/bin/env bash
# Behavioural tests for the signal/trap cleanup of the secret-bearing writes in
# lib/features/lib/bashrc/op-cli.sh: INT/TERM mid-write and mid op read in the
# interactive resolution subshell (#1917), and the same windows plus
# git-identity resolution in the non-interactive disowned job (#1957, #1983).
# Each assertion is proven to discriminate against a mutated scratch copy.
# Split from op-cli-writes.sh (#1983); the write-run harness is shared via
# tests/lib/op-cli-bashrc-fixtures.sh and the sandbox is described in op-cli.sh.

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../../../../framework.sh"
init_test_framework
test_suite "op-cli bashrc signal cleanup (behavioural)"

# shellcheck source=tests/lib/op-cli-bashrc-fixtures.sh
source "$PROJECT_ROOT/tests/lib/op-cli-bashrc-fixtures.sh"

# Ctrl-C during shell init: the mv stub sends SIGINT to the resolution
# subshell (its parent) mid-write, then fails. The subshell's trap must remove
# the in-flight temp; the user's shell carries no trap at all.
test_signal_mid_write_leaves_no_temp() {
    _sandbox_and_stub || {
        assert_equals "" "sandbox failed" "sandbox"
        return
    }
    local sig
    for sig in INT TERM; do
        _reset_writes
        _stub_cmd mv 'gcp-creds.json' "kill -$sig \$PPID; kill -$sig \$\$; exit 1"
        assert_equals "fileref=absent exported=no cache=absent leftovers=0 fetchdirs=0" \
            "$(_run_writes "$BASHRC")" "SIG$sig mid-write: in-flight temp removed"
    done
    local traps
    traps=$(command env -i BASH_ENV= HOME="$TEST_TEMP_DIR" PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" \
        OP_WHOAMI_CACHE_DIR="$TEST_TEMP_DIR/whoami-cache" OP_SERVICE_ACCOUNT_TOKEN=sa-token \
        bash --norc --noprofile -i -c '. "$1"; trap -p INT TERM' _ "$BASHRC" </dev/null 2>/dev/null) || true
    assert_equals "" "$traps" "The user's interactive shell is left with no INT/TERM trap"

    local m="$TEST_TEMP_DIR/mutant.sh" err
    # Replace (not delete) the trap lines: an empty function body won't parse.
    err=$(_mutant "$m" "s/^    trap '_op_cleanup_inflight; exit 1[34][03]' \(INT\|TERM\)\$/    :/") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    _reset_writes
    _stub_cmd mv 'gcp-creds.json' "kill -INT \$PPID; kill -INT \$\$; exit 1"
    assert_equals "fileref=absent exported=no cache=absent leftovers=1 fetchdirs=1" \
        "$(_run_writes "$m")" "Mutant (no trap) is caught: the secret temp is stranded"
}

# The same window on the cache write, in the resolution subshell.
test_signal_mid_cache_write_leaves_no_temp() {
    _sandbox_and_stub || {
        assert_equals "" "sandbox failed" "sandbox"
        return
    }
    _reset_writes
    _stub_cmd mv 'op-secrets-cache' "kill -INT \$PPID; kill -INT \$\$; exit 1"
    assert_equals "fileref=regular-file exported=no cache=absent leftovers=0 fetchdirs=0" \
        "$(_run_writes "$BASHRC")" "SIGINT mid cache write: in-flight cache temp removed"

    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant "$m" '/^    \[ -n "${_cache_tmp:-}" \] && command rm -f "$_cache_tmp"$/d') || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    _reset_writes
    _stub_cmd mv 'op-secrets-cache' "kill -INT \$PPID; kill -INT \$\$; exit 1"
    assert_equals "fileref=regular-file exported=no cache=absent leftovers=1 fetchdirs=0" \
        "$(_run_writes "$m")" "Mutant (cache temp not cleaned) is caught: the cache temp is stranded"
}

# TERM to the resolution subshell while an `op read` job is still running: the
# cleanup must TERM and reap the job before removing op-fetch, and return
# promptly. The GitHub read waits for the slow GCP read to start, then signals
# its parent (the resolution subshell; bash execs op in the job). Print
# "fast=<yes|no> <_run_writes verdict>"; fast = done within 3s (op sleeps 8s).
test_term_reaps_running_op_jobs() {
    _sandbox_and_stub || {
        assert_equals "" "sandbox failed" "sandbox"
        return
    }
    command cat >"$TEST_TEMP_DIR/bin/op" <<STUB
#!/bin/bash
case "\$2" in
op://Dev/GCP/*)
    printf 'partial-secret'
    echo \$\$ >"$TEST_TEMP_DIR/op.pid"
    exec sleep 8 ;;
op://Dev/GitHub/*)
    for i in \$(seq 50); do [ -s "$TEST_TEMP_DIR/op.pid" ] && break; sleep 0.1; done
    kill -TERM \$PPID
    exit 1 ;;
esac
exit 0
STUB
    command chmod +x "$TEST_TEMP_DIR/bin/op"
    _timed_run() {
        local t0 t1 v fast=no
        _reset_writes
        command rm -f "$TEST_TEMP_DIR/op.pid"
        t0=$(command date +%s%N)
        v=$(_run_writes "$1")
        t1=$(command date +%s%N)
        [ $(((t1 - t0) / 1000000)) -lt 3000 ] && fast=yes
        printf 'fast=%s %s' "$fast" "$v"
    }
    assert_equals "fast=yes fileref=absent exported=no cache=absent leftovers=0 fetchdirs=0" \
        "$(_timed_run "$BASHRC")" "TERM mid op read: running job reaped promptly, op-fetch removed"

    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant "$m" '/^        kill -TERM $_jobs 2>\/dev\/null$/d') || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    assert_equals "fast=no fileref=absent exported=no cache=absent leftovers=0 fetchdirs=0" \
        "$(_timed_run "$m")" "Mutant (jobs not killed) is caught: cleanup blocks on the running op read"
}

# #1957: the non-interactive (VS Code userEnvProbe) path resolves in a
# disowned `( ... ) &` job. Source $1 in a non-interactive bash, record the
# job's PID and the parent's INT/TERM traps, then wait for the job
# (_wait_bg_job). The caller stops after a timeout so a job still running
# cannot leak into the next run's sandbox.
# Print "done=<yes|timeout|nopid> mvhit=<yes|no> traps=<none|set> " +
# _writes_verdict, so an all-zero verdict from a job that never ran or never
# reached the stubbed mv cannot pass for a clean one.
_run_bg_writes() {
    local traps=set mvhit=no finished
    command rm -f "$TEST_TEMP_DIR/bg.pid" "$TEST_TEMP_DIR/traps" "$TEST_TEMP_DIR/mv-hit"
    command env -i BASH_ENV= HOME="$TEST_TEMP_DIR" \
        PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" \
        OP_WHOAMI_CACHE_DIR="$TEST_TEMP_DIR/whoami-cache" \
        CONTAINER_CREDENTIAL_ENV_FILE="$TEST_TEMP_DIR/credential-env" \
        OP_SERVICE_ACCOUNT_TOKEN=sa-token \
        OP_GITHUB_TOKEN_REF="op://Dev/GitHub/token" \
        OP_GCP_CREDS_FILE_REF="op://Dev/GCP/creds.json" \
        bash --norc --noprofile -c '. "$1"; echo "$!" >"$2/bg.pid"; trap -p INT TERM >"$2/traps"' \
        _ "$1" "$TEST_TEMP_DIR" </dev/null >/dev/null 2>"$TEST_TEMP_DIR/stderr" || true
    finished=$(_wait_bg_job)
    command rm -f "$TEST_TEMP_DIR/bin/mv"
    [ -e "$TEST_TEMP_DIR/mv-hit" ] && mvhit=yes
    [ -f "$TEST_TEMP_DIR/traps" ] && [ ! -s "$TEST_TEMP_DIR/traps" ] && traps=none
    printf 'done=%s mvhit=%s traps=%s %s' "$finished" "$mvhit" "$traps" "$(_writes_verdict)"
}

# Wait for the disowned job whose PID the probe shell wrote to
# $TEST_TEMP_DIR/bg.pid. It is not the test's child, so poll /proc until it is
# gone or a zombie (5s cap). Print yes, timeout (still running — left alone, no
# blind kill of a possibly recycled PID) or nopid (the job never started).
_wait_bg_job() {
    local pid state
    pid=$(command cat "$TEST_TEMP_DIR/bg.pid" 2>/dev/null || true)
    [ -n "$pid" ] || {
        printf nopid
        return
    }
    for _ in $(command seq 50); do
        state=$(command awk '{print $3}' "/proc/$pid/stat" 2>/dev/null) || state=""
        if [ -z "$state" ] || [ "$state" = Z ]; then
            printf yes
            return
        fi
        command sleep 0.1
    done
    printf timeout
}

# The mv stub: mark that the signal path ran, then TERM the background job
# (its parent) and itself mid-write.
_stub_bg_mv() {
    _stub_cmd mv 'gcp-creds.json' \
        ": >\"$TEST_TEMP_DIR/mv-hit\"; kill -TERM \$PPID; kill -TERM \$\$; exit 1"
}

# Run sandbox copy $1 on the background path and assert verdict $2 ($3 =
# message). Fails (so the caller stops) unless the job finished: a job left
# running could otherwise write into the following run's sandbox.
_assert_bg_case() {
    local v
    _reset_writes
    _stub_bg_mv
    v=$(_run_bg_writes "$1")
    assert_equals "$2" "$v" "$3"
    [[ "$v" == done=yes\ * ]]
}

# A TERM mid-write in the background job: no SIGINT case, since bash starts
# async lists with SIGINT ignored when job control is off. The job's own trap
# must remove the in-flight temp and op-fetch dir; the probe shell gets none.
test_bg_term_mid_write_leaves_no_temp() {
    _sandbox_and_stub || {
        assert_equals "" "sandbox failed" "sandbox"
        return
    }
    _assert_bg_case "$BASHRC" \
        "done=yes mvhit=yes traps=none fileref=absent exported=no cache=absent leftovers=0 fetchdirs=0" \
        "Background SIGTERM mid-write: temp removed, probe shell untrapped" || return 0

    # Mutation: the background job no longer installs the in-flight trap.
    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant "$m" 's/^        _op_trap_inflight$/        :/') || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    _assert_bg_case "$m" \
        "done=yes mvhit=yes traps=none fileref=absent exported=no cache=absent leftovers=1 fetchdirs=1" \
        "Mutant (no trap in the background job) is caught: temp stranded" || return 0

    # Mutation: the trap is installed in the probe shell itself, before the
    # background job is forked — the traps= capture must see it.
    err=$(_mutant "$m" '/^if \[\[ \$- != \*i\* \]\]; then$/a\    _op_trap_inflight') || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    _assert_bg_case "$m" \
        "done=yes mvhit=yes traps=set fileref=absent exported=no cache=absent leftovers=0 fetchdirs=0" \
        "Mutant (trap leaks into the probe shell) is caught: traps=set" || return 0
}

# #1957: INT/TERM to the resolution subshell while git-identity resolution is
# blocked on the `last name` read. The `full name` read (via _op_load_secrets)
# returns nothing, so GIT_USER_NAME stays unset and the first/last fallback
# runs; the `first name` read then signals its parent (bash execs op in the
# job). Print "inflight=<yes|no> fast=<yes|no> gitdirs=<n>"; inflight = the
# blocking `last name` read had started, fast = done within 3s (op sleeps 8s).
_run_git_identity_term() {
    local t0 t1 fast=no gitdirs inflight=no
    _reset_run
    command rm -rf "$TEST_TEMP_DIR"/op-git.* "$TEST_TEMP_DIR/op.pid"
    t0=$(command date +%s%N)
    command env -i BASH_ENV= HOME="$TEST_TEMP_DIR" \
        PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" \
        OP_WHOAMI_CACHE_DIR="$TEST_TEMP_DIR/whoami-cache" \
        CONTAINER_CREDENTIAL_ENV_FILE="$TEST_TEMP_DIR/credential-env" \
        OP_SERVICE_ACCOUNT_TOKEN=sa-token \
        OP_GIT_USER_NAME_REF="op://Dev/Identity/full name" \
        bash --norc --noprofile -i -c '. "$1"' _ "$1" \
        </dev/null >/dev/null 2>"$TEST_TEMP_DIR/stderr" || true
    t1=$(command date +%s%N)
    [ $(((t1 - t0) / 1000000)) -lt 3000 ] && fast=yes
    gitdirs=$(command find "$TEST_TEMP_DIR" -maxdepth 1 -name 'op-git.*' |
        command wc -l | command tr -d ' ')
    [ -s "$TEST_TEMP_DIR/op.pid" ] && inflight=yes
    printf 'inflight=%s fast=%s gitdirs=%s' "$inflight" "$fast" "$gitdirs"
}

# op stub for the git-identity case: `last name` blocks, `first name` waits
# for it (capped at 1.5s, well inside the 3s window) and sends SIG$1 to the
# resolution subshell — only once it is in flight, so a missed setup shows as
# inflight=no rather than a clean pass.
_stub_git_op() {
    command cat >"$TEST_TEMP_DIR/bin/op" <<STUB
#!/bin/bash
[ "\$1" = read ] || exit 0
case "\$2" in
*/last\ name)
    printf 'Last'
    echo \$\$ >"$TEST_TEMP_DIR/op.pid"
    exec sleep 8 ;;
*/first\ name)
    for i in \$(seq 15); do [ -s "$TEST_TEMP_DIR/op.pid" ] && break; sleep 0.1; done
    [ -s "$TEST_TEMP_DIR/op.pid" ] && kill -$1 \$PPID
    exit 1 ;;
esac
exit 1
STUB
    command chmod +x "$TEST_TEMP_DIR/bin/op"
}

test_git_identity_term_removes_op_git_dir() {
    local serr sig
    # Keep _sandbox_bashrc's reason (e.g. which rewrite did not apply).
    serr=$(_sandbox_bashrc) || {
        assert_equals "" "$serr" "sandbox"
        return
    }
    for sig in INT TERM; do
        _stub_git_op "$sig"
        assert_equals "inflight=yes fast=yes gitdirs=0" "$(_run_git_identity_term "$BASHRC")" \
            "SIG$sig mid git-identity read: op-git dir removed promptly"
    done

    # Mutation: the cleanup no longer removes the git-identity temp dir.
    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant "$m" '/^    \[ -n "${_git_tmp_dir:-}" \] && command rm -rf "$_git_tmp_dir"$/d') || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    for sig in INT TERM; do
        _stub_git_op "$sig"
        assert_equals "inflight=yes fast=yes gitdirs=1" "$(_run_git_identity_term "$m")" \
            "Mutant (op-git dir not cleaned) is caught on SIG$sig: the dir is stranded"
    done
}

# #1983: the same git-identity window in the non-interactive disowned job,
# which also calls _op_resolve_git_identity. Source $1 in a non-interactive
# bash, wait for the job (_wait_bg_job), and print
# "done=<yes|timeout|nopid> inflight=<yes|no> gitdirs=<n>" — done/inflight
# guard against a job that never ran or never reached the blocking read.
_run_bg_git_identity_term() {
    local finished gitdirs inflight=no
    _reset_run
    command rm -rf "$TEST_TEMP_DIR"/op-git.* "$TEST_TEMP_DIR/op.pid" "$TEST_TEMP_DIR/bg.pid"
    command env -i BASH_ENV= HOME="$TEST_TEMP_DIR" \
        PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" \
        OP_WHOAMI_CACHE_DIR="$TEST_TEMP_DIR/whoami-cache" \
        CONTAINER_CREDENTIAL_ENV_FILE="$TEST_TEMP_DIR/credential-env" \
        OP_SERVICE_ACCOUNT_TOKEN=sa-token \
        OP_GIT_USER_NAME_REF="op://Dev/Identity/full name" \
        bash --norc --noprofile -c '. "$1"; echo "$!" >"$2/bg.pid"' \
        _ "$1" "$TEST_TEMP_DIR" </dev/null >/dev/null 2>"$TEST_TEMP_DIR/stderr" || true
    finished=$(_wait_bg_job)
    gitdirs=$(command find "$TEST_TEMP_DIR" -maxdepth 1 -name 'op-git.*' |
        command wc -l | command tr -d ' ')
    [ -s "$TEST_TEMP_DIR/op.pid" ] && inflight=yes
    printf 'done=%s inflight=%s gitdirs=%s' "$finished" "$inflight" "$gitdirs"
}

# TERM only: bash starts async lists with SIGINT ignored when job control is
# off, so a SIGINT case could never reach the job's trap. `first name`
# signals $PPID, which here is the disowned job itself.
test_bg_git_identity_term_removes_op_git_dir() {
    local serr v
    serr=$(_sandbox_bashrc) || {
        assert_equals "" "$serr" "sandbox"
        return
    }
    _stub_git_op TERM
    v=$(_run_bg_git_identity_term "$BASHRC")
    assert_equals "done=yes inflight=yes gitdirs=0" "$v" \
        "Background SIGTERM mid git-identity read: op-git dir removed"
    [[ "$v" == done=yes\ * ]] || return 0

    # Mutation: the background job no longer installs the in-flight trap.
    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant "$m" 's/^        _op_trap_inflight$/        :/') || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    _stub_git_op TERM
    assert_equals "done=yes inflight=yes gitdirs=1" "$(_run_bg_git_identity_term "$m")" \
        "Mutant (no trap in the background job) is caught: the op-git dir is stranded"
}

run_test_with_setup test_signal_mid_write_leaves_no_temp "INT/TERM mid-write removes the in-flight secret temp (#1917, mutation-checked)"
run_test_with_setup test_signal_mid_cache_write_leaves_no_temp "INT mid cache write removes the in-flight cache temp (#1917, mutation-checked)"
run_test_with_setup test_term_reaps_running_op_jobs "TERM mid op read reaps the running job promptly (#1917, mutation-checked)"
run_test_with_setup test_bg_term_mid_write_leaves_no_temp "Non-interactive background TERM mid-write leaves no temp, no parent trap (#1957, mutation-checked)"
run_test_with_setup test_git_identity_term_removes_op_git_dir "INT/TERM mid git-identity resolution removes the op-git dir (#1957, mutation-checked)"
run_test_with_setup test_bg_git_identity_term_removes_op_git_dir "Non-interactive background TERM mid git-identity resolution removes the op-git dir (#1983, mutation-checked)"

generate_report
