#!/usr/bin/env bash
# Behavioural tests for the secret-bearing writes in
# lib/features/lib/bashrc/op-cli.sh: the 0600 mktemp + `mv -fT` rename of the
# FILE_REF files and the secrets cache (#1903), and its failure diagnostics,
# planted-destination handling and signal cleanup (#1917). Each assertion is
# proven to discriminate against a mutated scratch copy. Split from op-cli.sh,
# which keeps the op-gating cases; the sandbox is described there.

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../../../../framework.sh"
init_test_framework
test_suite "op-cli bashrc secret writes (behavioural)"

# shellcheck source=tests/lib/op-cli-bashrc-fixtures.sh
source "$PROJECT_ROOT/tests/lib/op-cli-bashrc-fixtures.sh"

# #1903: run $1 in a clean interactive bash under `umask 022` with a no-op
# `chmod` first on PATH (so a post-hoc chmod cannot mask a wide creation mode),
# resolving one OP_*_REF and one OP_*_FILE_REF. Prints the resulting modes and
# the count of leftover temp files.
_case_modes_umask022() {
    _reset_run
    command rm -f "$TEST_TEMP_DIR/gcp-creds.json"
    printf '#!/bin/sh\nexit 0\n' >"$TEST_TEMP_DIR/bin/chmod"
    command chmod +x "$TEST_TEMP_DIR/bin/chmod"
    command env -i BASH_ENV= HOME="$TEST_TEMP_DIR" \
        PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" \
        OP_WHOAMI_CACHE_DIR="$TEST_TEMP_DIR/whoami-cache" \
        CONTAINER_CREDENTIAL_ENV_FILE="$TEST_TEMP_DIR/credential-env" \
        OP_SERVICE_ACCOUNT_TOKEN=sa-token \
        OP_GITHUB_TOKEN_REF="op://Dev/GitHub/token" \
        OP_GCP_CREDS_FILE_REF="op://Dev/GCP/creds.json" \
        bash --norc --noprofile -i -c 'umask 022; . "$1"' _ "$1" \
        </dev/null >/dev/null 2>&1 || true
    command rm -f "$TEST_TEMP_DIR/bin/chmod"
    local cache fileref left
    cache=$(command stat -c '%a' "$CACHE_FILE" 2>/dev/null || echo absent)
    fileref=$(command stat -c '%a' "$TEST_TEMP_DIR/gcp-creds.json" 2>/dev/null || echo absent)
    left=$(command find "$TEST_TEMP_DIR" -maxdepth 1 \( -name 'op-secrets-cache.*' \
        -o -name 'gcp-creds.json.*' \) | command wc -l | command tr -d ' ')
    printf 'cache=%s fileref=%s leftovers=%s' "$cache" "$fileref" "$left"
}

test_secret_files_0600_from_creation() {
    _sandbox_bashrc >/dev/null || {
        assert_equals "" "sandbox failed" "sandbox"
        return
    }
    _stub_op 0
    assert_equals "cache=600 fileref=600 leftovers=0" \
        "$(_case_modes_umask022 "$BASHRC")" \
        "umask 022 + no chmod: cache and FILE_REF file are created 0600"
    assert_file_contains "$TEST_TEMP_DIR/gcp-creds.json" \
        "secret:op://Dev/GCP/creds.json" "FILE_REF file holds the secret"

    # Mutation: the pre-#1903 predictable-name `>` writes (mode from umask).
    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant "$m" 's|mktemp "${_OP_SECRETS_CACHE}.XXXXXX" 2>/dev/null|printf %s "${_OP_SECRETS_CACHE}.tmp.$$"|; s|mktemp "${_file_path}.XXXXXX" 2>/dev/null|printf %s "${_file_path}.tmp.$$"|') ||
        {
            assert_equals "" "$err" "mutation applies"
            return
        }
    assert_equals "cache=644 fileref=644 leftovers=0" \
        "$(_case_modes_umask022 "$m")" \
        "Mutant (umask-mode temp write) is caught: files created 0644"
}

test_file_ref_planted_symlink_not_followed() {
    _sandbox_bashrc >/dev/null || {
        assert_equals "" "sandbox failed" "sandbox"
        return
    }
    _stub_op 0
    local victim="$TEST_TEMP_DIR/victim" link="$TEST_TEMP_DIR/gcp-creds.json"
    _plant() {
        command rm -f "$link"
        : >"$victim"
        command ln -s "$victim" "$link"
        command env -i BASH_ENV= HOME="$TEST_TEMP_DIR" \
            PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" \
            OP_WHOAMI_CACHE_DIR="$TEST_TEMP_DIR/whoami-cache" \
            CONTAINER_CREDENTIAL_ENV_FILE="$TEST_TEMP_DIR/credential-env" \
            OP_SERVICE_ACCOUNT_TOKEN=sa-token \
            OP_GCP_CREDS_FILE_REF="op://Dev/GCP/creds.json" \
            bash --norc --noprofile -i -c '. "$1"' _ "$1" \
            </dev/null >/dev/null 2>&1 || true
        if [ -L "$link" ]; then echo link; else echo "regular:$(command wc -c <"$victim" | command tr -d ' ')"; fi
    }
    _reset_run
    assert_equals "regular:0" "$(_plant "$BASHRC")" \
        "Planted symlink replaced by a regular file; target never receives the secret"

    # Mutation: write through the final path (the pre-#1903 `cat >"$_file_path"`).
    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant "$m" 's|mv -fT "$_file_tmp" "$_file_path"|command cat "$_file_tmp" >"$_file_path"|') ||
        {
            assert_equals "" "$err" "mutation applies"
            return
        }
    _reset_run
    _plant "$m" >/dev/null
    assert_file_contains "$victim" "secret:op://Dev/GCP/creds.json" \
        "Mutant (write through final path) is caught: secret lands in symlink target"
}

# A directory planted at the FILE_REF path must make the write fail closed:
# nothing moved inside it, and the path never recorded in the cache.
test_file_ref_planted_directory_refused() {
    _sandbox_bashrc >/dev/null || {
        assert_equals "" "sandbox failed" "sandbox"
        return
    }
    _stub_op 0
    local dir="$TEST_TEMP_DIR/gcp-creds.json"
    _plant_dir() {
        _reset_run
        command rm -rf "$dir"
        command mkdir "$dir"
        command env -i BASH_ENV= HOME="$TEST_TEMP_DIR" \
            PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" \
            OP_WHOAMI_CACHE_DIR="$TEST_TEMP_DIR/whoami-cache" \
            CONTAINER_CREDENTIAL_ENV_FILE="$TEST_TEMP_DIR/credential-env" \
            OP_SERVICE_ACCOUNT_TOKEN=sa-token \
            OP_GCP_CREDS_FILE_REF="op://Dev/GCP/creds.json" \
            bash --norc --noprofile -i -c '. "$1"' _ "$1" \
            </dev/null >/dev/null 2>&1 || true
        local inside exported=no left
        inside=$(command find "$dir" -type f | command wc -l | command tr -d ' ')
        command grep -q '^export GCP_CREDS=' "$CACHE_FILE" 2>/dev/null && exported=yes
        left=$(command find "$TEST_TEMP_DIR" -maxdepth 1 -name 'gcp-creds.json.*' |
            command wc -l | command tr -d ' ')
        printf 'secret-inside=%s exported=%s leftovers=%s' "$inside" "$exported" "$left"
    }
    assert_equals "secret-inside=0 exported=no leftovers=0" "$(_plant_dir "$BASHRC")" \
        "Planted directory: rename refused, nothing moved inside, path not cached"

    # Mutation: drop -T (plain mv -f moves the temp into the directory).
    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant "$m" 's|mv -fT "$_file_tmp"|mv -f "$_file_tmp"|') ||
        {
            assert_equals "" "$err" "mutation applies"
            return
        }
    assert_equals "secret-inside=1 exported=yes leftovers=0" "$(_plant_dir "$m")" \
        "Mutant (mv without -T) is caught: secret moved into the planted directory"
}

# ----------------------------------------------------------------------------
# #1917: write-failure diagnostics, cache-destination plants, signal cleanup
# ----------------------------------------------------------------------------

# Stub $1 first on PATH: when any argument contains $2 run the snippet $3,
# otherwise exec the real binary (mktemp -d and REF collection still work).
_stub_cmd() {
    local name="$1" pattern="$2" action="$3" real
    real=$(PATH=/usr/bin:/bin command -v "$name")
    {
        printf '#!/bin/bash\n'
        printf 'for a in "$@"; do case "$a" in *%s*) %s ;; esac; done\n' "$pattern" "$action"
        printf 'exec %s "$@"\n' "$real"
    } >"$TEST_TEMP_DIR/bin/$name"
    command chmod +x "$TEST_TEMP_DIR/bin/$name"
}

# Source $1 in a clean interactive bash on the cache-miss path with one REF and
# one FILE_REF; stderr → $TEST_TEMP_DIR/stderr. Stubs are removed afterwards.
# Print "fileref=<type|absent> exported=<yes|no> cache=<mode|absent>
# leftovers=<n> fetchdirs=<n>".
_run_writes() {
    command env -i BASH_ENV= HOME="$TEST_TEMP_DIR" \
        PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" \
        OP_WHOAMI_CACHE_DIR="$TEST_TEMP_DIR/whoami-cache" \
        CONTAINER_CREDENTIAL_ENV_FILE="$TEST_TEMP_DIR/credential-env" \
        OP_SERVICE_ACCOUNT_TOKEN=sa-token \
        OP_GITHUB_TOKEN_REF="op://Dev/GitHub/token" \
        OP_GCP_CREDS_FILE_REF="op://Dev/GCP/creds.json" \
        bash --norc --noprofile -i -c '. "$1"' _ "$1" \
        </dev/null >/dev/null 2>"$TEST_TEMP_DIR/stderr" || true
    command rm -f "$TEST_TEMP_DIR/bin/mktemp" "$TEST_TEMP_DIR/bin/cat" "$TEST_TEMP_DIR/bin/mv"
    _writes_verdict
}

# The observable state after a run, shared by _run_writes and _run_bg_writes.
_writes_verdict() {
    local fileref=absent exported=no cache left fetch
    [ -e "$TEST_TEMP_DIR/gcp-creds.json" ] &&
        fileref=$(command stat -c '%F' "$TEST_TEMP_DIR/gcp-creds.json" | command tr ' ' '-')
    command grep -q '^export GCP_CREDS=' "$CACHE_FILE" 2>/dev/null && exported=yes
    cache=$(command stat -c '%a' "$CACHE_FILE" 2>/dev/null || echo absent)
    left=$(command find "$TEST_TEMP_DIR" -maxdepth 1 \( -name 'op-secrets-cache.*' \
        -o -name 'gcp-creds.json.*' \) | command wc -l | command tr -d ' ')
    fetch=$(command find "$TEST_TEMP_DIR" -maxdepth 1 -name 'op-fetch.*' |
        command wc -l | command tr -d ' ')
    printf 'fileref=%s exported=%s cache=%s leftovers=%s fetchdirs=%s' \
        "$fileref" "$exported" "$cache" "$left" "$fetch"
}

_reset_writes() {
    _reset_run
    command rm -rf "$TEST_TEMP_DIR/gcp-creds.json" "$TEST_TEMP_DIR"/gcp-creds.json.* \
        "$CACHE_FILE".* "$TEST_TEMP_DIR"/op-fetch.* "$TEST_TEMP_DIR/victim" \
        "$TEST_TEMP_DIR/stderr"
}

_sandbox_and_stub() {
    _sandbox_bashrc >/dev/null || return 1
    _stub_op 0
}

test_file_ref_write_failures_warn_and_clean_up() {
    _sandbox_and_stub || {
        assert_equals "" "sandbox failed" "sandbox"
        return
    }
    local step pattern warn
    warn="op-secrets: could not write GCP_CREDS to $TEST_TEMP_DIR/gcp-creds.json; not exported"
    for step in mktemp:gcp-creds.json.XXXXXX cat:fileref_GCP_CREDS mv:gcp-creds.json; do
        pattern="${step#*:}" step="${step%%:*}"
        _reset_writes
        _stub_cmd "$step" "$pattern" 'exit 1'
        assert_equals "fileref=absent exported=no cache=600 leftovers=0 fetchdirs=0" \
            "$(_run_writes "$BASHRC")" "$step failure: not cached, no temp left, cache still written"
        assert_file_contains "$TEST_TEMP_DIR/stderr" "$warn" \
            "$step failure: one-line warning names the var and path"
        assert_file_not_contains "$TEST_TEMP_DIR/stderr" "secret:op://" \
            "$step failure: warning never carries the secret value"
    done

    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant "$m" "s|printf 'op-secrets: could not write %s to %s; not exported\\\\n'|:|") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    _reset_writes
    _stub_cmd mv 'gcp-creds.json' 'exit 1'
    _run_writes "$m" >/dev/null
    assert_file_not_contains "$TEST_TEMP_DIR/stderr" "could not write GCP_CREDS" \
        "Mutant (no warning) is caught: the failure is silent"

    err=$(_mutant "$m" 's|^                \[ -n "$_file_tmp" \] && command rm -f "$_file_tmp"$|                :|') || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    _reset_writes
    _stub_cmd cat 'fileref_GCP_CREDS' 'exit 1'
    assert_equals "fileref=absent exported=no cache=600 leftovers=1 fetchdirs=0" \
        "$(_run_writes "$m")" "Mutant (no temp cleanup) is caught: the secret temp is left behind"
}

test_cache_mktemp_failure_warns() {
    _sandbox_and_stub || {
        assert_equals "" "sandbox failed" "sandbox"
        return
    }
    local warn="op-secrets: could not create a temp for $CACHE_FILE; cache not written"
    _reset_writes
    _stub_cmd mktemp 'op-secrets-cache.XXXXXX' 'exit 1'
    assert_equals "fileref=regular-file exported=no cache=absent leftovers=0 fetchdirs=0" \
        "$(_run_writes "$BASHRC")" "Cache mktemp failure: no cache, no temp"
    assert_file_contains "$TEST_TEMP_DIR/stderr" "$warn" \
        "Cache mktemp failure: warning names the cache path"

    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant "$m" "s|printf 'op-secrets: could not create a temp for %s; cache not written\\\\n'|:|") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    _reset_writes
    _stub_cmd mktemp 'op-secrets-cache.XXXXXX' 'exit 1'
    _run_writes "$m" >/dev/null
    assert_file_not_contains "$TEST_TEMP_DIR/stderr" "could not create a temp" \
        "Mutant (no warning) is caught: the cache failure is silent"
}

# A *dangling* symlink at the cache path: one to an existing file passes the
# bashrc's [ -f ] && [ -O ] hit check, so it never reaches the write. The
# dangling form is the live one — a write through it creates the target.
test_cache_planted_symlink_not_followed() {
    _sandbox_and_stub || {
        assert_equals "" "sandbox failed" "sandbox"
        return
    }
    local victim="$TEST_TEMP_DIR/victim"
    _plant_cache_link() {
        _reset_writes
        command ln -s "$victim" "$CACHE_FILE"
        _run_writes "$1" >/dev/null
        if [ -L "$CACHE_FILE" ]; then echo link; else
            printf 'cache=%s victim=%s' "$(command stat -c '%F:%a' "$CACHE_FILE")" \
                "$([ -e "$victim" ] && echo created || echo absent)"
        fi
    }
    assert_equals "cache=regular file:600 victim=absent" "$(_plant_cache_link "$BASHRC")" \
        "Planted cache symlink replaced by a 0600 regular file; target never created"

    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant "$m" 's|mv -fT "$_cache_tmp" "$_OP_SECRETS_CACHE"|command cat "$_cache_tmp" >"$_OP_SECRETS_CACHE"|') || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    _plant_cache_link "$m" >/dev/null
    assert_file_contains "$victim" "export GITHUB_TOKEN=" \
        "Mutant (write through cache path) is caught: secrets land in the symlink target"
}

test_cache_planted_directory_refused() {
    _sandbox_and_stub || {
        assert_equals "" "sandbox failed" "sandbox"
        return
    }
    _plant_cache_dir() {
        _reset_writes
        command rm -rf "$CACHE_FILE"
        command mkdir "$CACHE_FILE"
        _run_writes "$1" >/dev/null
        printf 'inside=%s leftovers=%s' \
            "$(command find "$CACHE_FILE" -type f | command wc -l | command tr -d ' ')" \
            "$(command find "$TEST_TEMP_DIR" -maxdepth 1 -name 'op-secrets-cache.*' |
                command wc -l | command tr -d ' ')"
    }
    assert_equals "inside=0 leftovers=0" "$(_plant_cache_dir "$BASHRC")" \
        "Planted cache directory: rename refused, nothing inside, no temp left"
    assert_file_contains "$TEST_TEMP_DIR/stderr" \
        "op-secrets: could not write $CACHE_FILE; cache not written" \
        "Planted cache directory: warning names the cache path"

    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant "$m" 's|mv -fT "$_cache_tmp"|mv -f "$_cache_tmp"|') || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    assert_equals "inside=1 leftovers=0" "$(_plant_cache_dir "$m")" \
        "Mutant (cache mv without -T) is caught: the cache is moved into the directory"
}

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
# job's PID and the parent's INT/TERM traps, then wait for the job — it is not
# the test's child, so poll /proc until it is gone or a zombie (5s cap). A
# job still running at the cap is left alone (no blind kill of a PID that may
# be recycled); the caller stops after a timeout so it cannot leak into the
# next run's sandbox.
# Print "done=<yes|timeout|nopid> mvhit=<yes|no> traps=<none|set> " +
# _writes_verdict, so an all-zero verdict from a job that never ran or never
# reached the stubbed mv cannot pass for a clean one.
_run_bg_writes() {
    local pid state traps=set finished=nopid mvhit=no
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
    pid=$(command cat "$TEST_TEMP_DIR/bg.pid" 2>/dev/null || true)
    if [ -n "$pid" ]; then
        finished="timeout"
        for _ in $(command seq 50); do
            state=$(command awk '{print $3}' "/proc/$pid/stat" 2>/dev/null) || state=""
            if [ -z "$state" ] || [ "$state" = Z ]; then
                finished="yes"
                break
            fi
            command sleep 0.1
        done
    fi
    command rm -f "$TEST_TEMP_DIR/bin/mv"
    [ -e "$TEST_TEMP_DIR/mv-hit" ] && mvhit=yes
    [ -f "$TEST_TEMP_DIR/traps" ] && [ ! -s "$TEST_TEMP_DIR/traps" ] && traps=none
    printf 'done=%s mvhit=%s traps=%s %s' "$finished" "$mvhit" "$traps" "$(_writes_verdict)"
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

run_test_with_setup test_secret_files_0600_from_creation "Cache + FILE_REF files 0600 from creation under umask 022 (#1903, mutation-checked)"
run_test_with_setup test_file_ref_planted_symlink_not_followed "FILE_REF write never follows a planted symlink (#1903, mutation-checked)"
run_test_with_setup test_file_ref_planted_directory_refused "FILE_REF write refuses a planted directory (#1903, mutation-checked)"
run_test_with_setup test_file_ref_write_failures_warn_and_clean_up "FILE_REF mktemp/cat/mv failure warns, caches nothing, leaves no temp (#1917, mutation-checked)"
run_test_with_setup test_cache_mktemp_failure_warns "Cache mktemp failure warns (#1917, mutation-checked)"
run_test_with_setup test_cache_planted_symlink_not_followed "Cache write never follows a planted symlink (#1917, mutation-checked)"
run_test_with_setup test_cache_planted_directory_refused "Cache write refuses a planted directory and warns (#1917, mutation-checked)"
run_test_with_setup test_signal_mid_write_leaves_no_temp "INT/TERM mid-write removes the in-flight secret temp (#1917, mutation-checked)"
run_test_with_setup test_signal_mid_cache_write_leaves_no_temp "INT mid cache write removes the in-flight cache temp (#1917, mutation-checked)"
run_test_with_setup test_term_reaps_running_op_jobs "TERM mid op read reaps the running job promptly (#1917, mutation-checked)"
run_test_with_setup test_bg_term_mid_write_leaves_no_temp "Non-interactive background TERM mid-write leaves no temp, no parent trap (#1957, mutation-checked)"
run_test_with_setup test_git_identity_term_removes_op_git_dir "INT/TERM mid git-identity resolution removes the op-git dir (#1957, mutation-checked)"

generate_report
