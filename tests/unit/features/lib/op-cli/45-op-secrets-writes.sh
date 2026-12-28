#!/usr/bin/env bash
# Unit tests for the secret-bearing writes in
# lib/features/lib/op-cli/45-op-secrets.sh: the 0600 mktemp + `mv -fT` rename of
# the FILE_REF files and /dev/shm/op-secrets-cache (#1903), and its failure
# diagnostics, planted-destination handling and signal cleanup (#1917).
# Split from 45-op-secrets.sh, which keeps the error-path + persistent-cache cases.

set -euo pipefail

# Source test framework (4 levels up)
source "$(dirname "${BASH_SOURCE[0]}")/../../../../framework.sh"
init_test_framework
test_suite "45-op-secrets Secret Write Tests"

# shellcheck source=tests/lib/op-secrets-45-fixtures.sh
source "$PROJECT_ROOT/tests/lib/op-secrets-45-fixtures.sh"

# ============================================================================
# #1903: secret-bearing files are 0600 from creation
# ============================================================================

# Run $2 (a sandboxed copy of the script) under `umask $1` with a no-op
# `chmod` first on PATH: a file that is only narrowed to 0600 *after* creation
# keeps its wide creation mode, so a post-hoc chmod cannot mask the race.
# stderr lands in $TEST_STDERR and the exit status in $TEST_TEMP_DIR/rc.
_run_umask_no_chmod() {
    local rc=0 mask="$1" script="$2"
    printf '#!/bin/sh\nexit 0\n' >"$MOCK_BIN_DIR/chmod"
    command chmod +x "$MOCK_BIN_DIR/chmod"
    # The outer { } 2>/dev/null swallows bash's own "Terminated" job report
    # when a signal test's mutant dies by signal; the script's stderr still
    # goes to $TEST_STDERR.
    { env -i \
        PATH="${MOCK_BIN_DIR}:/usr/bin:/bin:/usr/local/bin" \
        HOME="${TEST_TEMP_DIR}" \
        OP_SERVICE_ACCOUNT_TOKEN="mock-token" \
        OP_GITHUB_TOKEN_REF="op://test/github/token" \
        OP_GCP_CREDS_FILE_REF="op://test/gcp/creds.json" \
        OP_SECRET_CACHE_DIR="${OP_SECRET_CACHE_DIR:-}" \
        OP_SECRET_CACHE_FALLBACK_DIR="${OP_SECRET_CACHE_FALLBACK_DIR:-}" \
        OP_SECRET_CACHE_TTL=0 \
        ENV_SECRETS_FILE="${ENV_SECRETS_FILE:-}" \
        OP_USABLE_LIB="$PROJECT_ROOT/lib/runtime/lib/op-usable.sh" \
        CONTAINER_CREDENTIAL_ENV_FILE="$TEST_TEMP_DIR/no-credential-env" \
        OP_USABLE_NEGATIVE_TTL=0 \
        bash -c 'umask "$1"; exec bash "$2"' _ "$mask" "$script" >/dev/null 2>"$TEST_STDERR"; } 2>/dev/null || rc=$?
    printf '%s' "$rc" >"$TEST_TEMP_DIR/rc"
    command rm -f "$MOCK_BIN_DIR/chmod"
}

_run_umask022_no_chmod() { _run_umask_no_chmod 022 "$1"; }

# Print "cache=<mode> fileref=<mode> leftovers=<n>" for the last run.
_mode_verdict() {
    local cache fileref left
    cache=$(command stat -c '%a' "$TEST_TEMP_DIR/op-secrets-cache" 2>/dev/null || echo absent)
    fileref=$(command stat -c '%a' "$TEST_TEMP_DIR/gcp-creds.json" 2>/dev/null || echo absent)
    left=$(command find "$TEST_TEMP_DIR" -maxdepth 1 \( -name 'op-secrets-cache.*' \
        -o -name 'gcp-creds.json.*' \) | command wc -l | command tr -d ' ')
    printf 'cache=%s fileref=%s leftovers=%s' "$cache" "$fileref" "$left"
}

# Write a mutant of $TEST_SCRIPT to $1 with sed args $2..; fail if it changed
# nothing (a stale anchor would pass vacuously) or no longer parses.
_mutant_45() {
    local out="$1"
    shift
    command sed "$@" "$TEST_SCRIPT" >"$out"
    if command cmp -s "$TEST_SCRIPT" "$out"; then
        echo "mutation did not apply: $*"
        return 1
    fi
    bash -n "$out" 2>/dev/null || {
        echo "mutation broke syntax: $*"
        return 1
    }
}

test_secret_files_0600_from_creation() {
    _prepare_mock_env
    _run_umask022_no_chmod "$TEST_SCRIPT"
    assert_equals "cache=600 fileref=600 leftovers=0" "$(_mode_verdict)" \
        "umask 022 + no chmod: cache and FILE_REF file are created 0600"
    assert_file_contains "$TEST_TEMP_DIR/gcp-creds.json" \
        "mock-value:op://test/gcp/creds.json" "FILE_REF file holds the secret"
    assert_file_contains "$TEST_TEMP_DIR/op-secrets-cache" \
        "GCP_CREDS=$TEST_TEMP_DIR/gcp-creds.json" "Cache records the FILE_REF path"

    # Mutation: the pre-#1903 predictable-name `>` write (mode from umask).
    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant_45 "$m" \
        -e 's|mktemp "${_cache_file}.XXXXXX" 2>/dev/null|printf %s "${_cache_file}.tmp.$$"|' \
        -e 's|mktemp "${_file_path}.XXXXXX" 2>/dev/null|printf %s "${_file_path}.tmp.$$"|') || {
            assert_equals "" "$err" "mutation applies"
            return
        }
    command rm -f "$TEST_TEMP_DIR/op-secrets-cache" "$TEST_TEMP_DIR/gcp-creds.json"
    _run_umask022_no_chmod "$m"
    assert_equals "cache=644 fileref=644 leftovers=0" "$(_mode_verdict)" \
        "Mutant (umask-mode temp write) is caught: files created 0644"
}

test_file_ref_planted_symlink_not_followed() {
    _prepare_mock_env
    local victim="$TEST_TEMP_DIR/victim"
    : >"$victim"
    command ln -s "$victim" "$TEST_TEMP_DIR/gcp-creds.json"
    _run_umask022_no_chmod "$TEST_SCRIPT"
    assert_equals "0" "$(command wc -c <"$victim" | command tr -d ' ')" \
        "Symlink target never receives the secret"
    if [ -f "$TEST_TEMP_DIR/gcp-creds.json" ] && [ ! -L "$TEST_TEMP_DIR/gcp-creds.json" ]; then
        pass_test "Planted symlink replaced by a regular file"
    else
        fail_test "FILE_REF path should be a regular file, not the planted symlink"
    fi

    # Mutation: write through the final path (the pre-#1903 `cat >"$_file_path"`).
    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant_45 "$m" \
        -e 's|mv -fT "$_file_tmp" "$_file_path"|command cat "$_file_tmp" >"$_file_path"|') || {
            assert_equals "" "$err" "mutation applies"
            return
        }
    command rm -f "$TEST_TEMP_DIR/gcp-creds.json"
    command ln -s "$victim" "$TEST_TEMP_DIR/gcp-creds.json"
    _run_umask022_no_chmod "$m"
    assert_file_contains "$victim" "mock-value:op://test/gcp/creds.json" \
        "Mutant (write through final path) is caught: secret lands in symlink target"
}

# A directory planted at the FILE_REF path: plain `mv -f` would move the secret
# INTO it and still report success, exporting a path that is a directory.
# Print "<path type> secret-inside=<n> exported=<yes|no>".
_planted_dir_verdict() {
    local inside exported=no
    inside=$(command find "$TEST_TEMP_DIR/gcp-creds.json" -type f | command wc -l | command tr -d ' ')
    command grep -q '^export GCP_CREDS=' "$TEST_TEMP_DIR/op-secrets-cache" 2>/dev/null && exported=yes
    printf '%s secret-inside=%s exported=%s' \
        "$(command stat -c '%F' "$TEST_TEMP_DIR/gcp-creds.json")" "$inside" "$exported"
}

test_file_ref_planted_directory_refused() {
    _prepare_mock_env
    command mkdir "$TEST_TEMP_DIR/gcp-creds.json"
    _run_umask022_no_chmod "$TEST_SCRIPT"
    assert_equals "directory secret-inside=0 exported=no" "$(_planted_dir_verdict)" \
        "Planted directory: rename refused, secret not moved into it, path not exported"
    assert_equals "600" "$(command stat -c '%a' "$TEST_TEMP_DIR/op-secrets-cache" 2>/dev/null)" \
        "Cache still written 0600 after the refused FILE_REF write"
    assert_equals "0" "$(command find "$TEST_TEMP_DIR" -maxdepth 1 -name 'gcp-creds.json.*' |
        command wc -l | command tr -d ' ')" "Refused FILE_REF write leaves no temp behind"

    # Mutation: drop -T (plain mv -f moves the temp into the directory).
    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant_45 "$m" -e 's|mv -fT "$_file_tmp"|mv -f "$_file_tmp"|') || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    command rm -rf "$TEST_TEMP_DIR/gcp-creds.json" "$TEST_TEMP_DIR/op-secrets-cache"
    command mkdir "$TEST_TEMP_DIR/gcp-creds.json"
    _run_umask022_no_chmod "$m"
    assert_equals "directory secret-inside=1 exported=yes" "$(_planted_dir_verdict)" \
        "Mutant (mv without -T) is caught: secret moved into the planted directory"
}

# ============================================================================
# #1917: write-failure diagnostics, cache-destination plants, signal cleanup
# ============================================================================

# Put a stub for $1 first on PATH: when any argument contains $2 it runs the
# shell snippet $3; otherwise it execs the real binary, so unrelated uses
# (mktemp -d, REF collection's cat) keep working.
_stub_cmd() {
    local name="$1" pattern="$2" action="$3" real
    real=$(PATH=/usr/bin:/bin command -v "$name")
    {
        printf '#!/bin/bash\n'
        printf 'for a in "$@"; do case "$a" in *%s*) %s ;; esac; done\n' "$pattern" "$action"
        printf 'exec %s "$@"\n' "$real"
    } >"$MOCK_BIN_DIR/$name"
    command chmod +x "$MOCK_BIN_DIR/$name"
}

# Print "fileref=<type|absent> exported=<yes|no> cache=<mode|absent>
# leftovers=<n> fetchdirs=<n> rc=<n>" for the last run.
_write_verdict() {
    local fileref=absent exported=no cache left fetch
    [ -e "$TEST_TEMP_DIR/gcp-creds.json" ] &&
        fileref=$(command stat -c '%F' "$TEST_TEMP_DIR/gcp-creds.json" | command tr ' ' '-')
    command grep -q '^export GCP_CREDS=' "$TEST_TEMP_DIR/op-secrets-cache" 2>/dev/null && exported=yes
    cache=$(command stat -c '%a' "$TEST_TEMP_DIR/op-secrets-cache" 2>/dev/null || echo absent)
    left=$(command find "$TEST_TEMP_DIR" -maxdepth 1 \( -name 'op-secrets-cache.*' \
        -o -name 'gcp-creds.json.*' \) | command wc -l | command tr -d ' ')
    fetch=$(command find "$TEST_TEMP_DIR" -maxdepth 1 -name 'op-fetch.*' |
        command wc -l | command tr -d ' ')
    printf 'fileref=%s exported=%s cache=%s leftovers=%s fetchdirs=%s rc=%s' \
        "$fileref" "$exported" "$cache" "$left" "$fetch" "$(command cat "$TEST_TEMP_DIR/rc")"
}

_reset_45() {
    command rm -rf "$TEST_TEMP_DIR/gcp-creds.json" "$TEST_TEMP_DIR/op-secrets-cache" \
        "$TEST_TEMP_DIR"/gcp-creds.json.* "$TEST_TEMP_DIR"/op-secrets-cache.* \
        "$TEST_TEMP_DIR"/op-fetch.* "$MOCK_BIN_DIR/mktemp" "$MOCK_BIN_DIR/cat" "$MOCK_BIN_DIR/mv"
}

FILE_REF_WARNING_45() {
    printf 'op-secrets: could not write GCP_CREDS to %s/gcp-creds.json; not exported' "$TEST_TEMP_DIR"
}

# One FILE_REF write-failure step ($1 = mktemp|cat|mv, $2 = the argument
# fragment that makes the stub fail): the path is not exported, no temp is
# left, the run still completes (cache written, exit 0), and stderr names the
# var + path but never the secret value.
_assert_file_ref_failure() {
    local step="$1" pattern="$2" script="${3:-$TEST_SCRIPT}"
    _reset_45
    _stub_cmd "$step" "$pattern" 'exit 1'
    _run_umask022_no_chmod "$script"
    assert_equals "fileref=absent exported=no cache=600 leftovers=0 fetchdirs=0 rc=0" \
        "$(_write_verdict)" "$step failure: not exported, no temp left, cache still written, exit 0"
    assert_file_contains "$TEST_STDERR" "$(FILE_REF_WARNING_45)" \
        "$step failure: one-line warning names the var and path"
    assert_file_not_contains "$TEST_STDERR" "mock-value" \
        "$step failure: warning never carries the secret value"
}

test_file_ref_write_failures_warn_and_clean_up() {
    _prepare_mock_env
    _assert_file_ref_failure mktemp 'gcp-creds.json.XXXXXX'
    _assert_file_ref_failure cat 'fileref_GCP_CREDS'
    _assert_file_ref_failure mv 'gcp-creds.json'

    # Mutation: drop the warning — the failure goes silent again.
    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant_45 "$m" -e "s|printf 'op-secrets: could not write %s to %s; not exported\\\\n'|:|") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    _reset_45
    _stub_cmd mv 'gcp-creds.json' 'exit 1'
    _run_umask022_no_chmod "$m"
    assert_file_not_contains "$TEST_STDERR" "op-secrets: could not write GCP_CREDS" \
        "Mutant (no warning) is caught: the failure is silent"

    # Mutation: drop the temp cleanup — a cat that fails after the temp
    # exists strands a 0600 secret temp.
    err=$(_mutant_45 "$m" -e 's|^            \[ -n "${_file_tmp:-}" \] && command rm -f "$_file_tmp"$|            :|') || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    _reset_45
    _stub_cmd cat 'fileref_GCP_CREDS' 'exit 1'
    _run_umask022_no_chmod "$m"
    assert_equals "fileref=absent exported=no cache=600 leftovers=1 fetchdirs=0 rc=0" \
        "$(_write_verdict)" "Mutant (no temp cleanup) is caught: the secret temp is left behind"
}

test_cache_mktemp_failure_warns() {
    _prepare_mock_env
    _reset_45
    _stub_cmd mktemp 'op-secrets-cache.XXXXXX' 'exit 1'
    _run_umask022_no_chmod "$TEST_SCRIPT"
    assert_equals "fileref=regular-file exported=no cache=absent leftovers=0 fetchdirs=0 rc=0" \
        "$(_write_verdict)" "Cache mktemp failure: no cache, no temp, exit 0"
    assert_file_contains "$TEST_STDERR" \
        "op-secrets: could not create a temp for $TEST_TEMP_DIR/op-secrets-cache; cache not written" \
        "Cache mktemp failure: warning names the cache path"

    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant_45 "$m" -e "s|printf 'op-secrets: could not create a temp for %s; cache not written\\\\n'|:|") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    _reset_45
    _stub_cmd mktemp 'op-secrets-cache.XXXXXX' 'exit 1'
    _run_umask022_no_chmod "$m"
    assert_file_not_contains "$TEST_STDERR" "op-secrets: could not create a temp" \
        "Mutant (no warning) is caught: the cache failure is silent"
}

test_cache_planted_symlink_not_followed() {
    _prepare_mock_env
    local victim="$TEST_TEMP_DIR/victim"
    _plant_cache_link() {
        _reset_45
        : >"$victim"
        command ln -s "$victim" "$TEST_TEMP_DIR/op-secrets-cache"
        _run_umask022_no_chmod "$1"
        if [ -L "$TEST_TEMP_DIR/op-secrets-cache" ]; then echo link; else
            printf 'cache=%s victim-bytes=%s' \
                "$(command stat -c '%F:%a' "$TEST_TEMP_DIR/op-secrets-cache")" \
                "$(command wc -c <"$victim" | command tr -d ' ')"
        fi
    }
    assert_equals "cache=regular file:600 victim-bytes=0" "$(_plant_cache_link "$TEST_SCRIPT")" \
        "Planted cache symlink replaced by a 0600 regular file; target untouched"

    # Mutation: write through the final cache path instead of renaming.
    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant_45 "$m" \
        -e 's|mv -fT "$_cache_tmp" "$_cache_file"|command cat "$_cache_tmp" >"$_cache_file"|') || {
            assert_equals "" "$err" "mutation applies"
            return
        }
    _plant_cache_link "$m" >/dev/null
    assert_file_contains "$victim" "export GITHUB_TOKEN=" \
        "Mutant (write through cache path) is caught: secrets land in the symlink target"
}

test_cache_planted_directory_refused() {
    _prepare_mock_env
    local dir="$TEST_TEMP_DIR/op-secrets-cache"
    _plant_cache_dir() {
        _reset_45
        command mkdir "$dir"
        _run_umask022_no_chmod "$1"
        printf 'inside=%s leftovers=%s rc=%s' \
            "$(command find "$dir" -type f | command wc -l | command tr -d ' ')" \
            "$(command find "$TEST_TEMP_DIR" -maxdepth 1 -name 'op-secrets-cache.*' |
                command wc -l | command tr -d ' ')" \
            "$(command cat "$TEST_TEMP_DIR/rc")"
    }
    assert_equals "inside=0 leftovers=0 rc=0" "$(_plant_cache_dir "$TEST_SCRIPT")" \
        "Planted cache directory: rename refused, nothing inside, no temp left"
    assert_file_contains "$TEST_STDERR" \
        "op-secrets: could not write $dir; cache not written" \
        "Planted cache directory: warning names the cache path"

    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant_45 "$m" -e 's|mv -fT "$_cache_tmp"|mv -f "$_cache_tmp"|') || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    assert_equals "inside=1 leftovers=0 rc=0" "$(_plant_cache_dir "$m")" \
        "Mutant (cache mv without -T) is caught: the cache is moved into the directory"
}

# A signal delivered while the FILE_REF temp is in flight ($1 = TERM|INT):
# the mv stub signals the script, then fails. The trap must remove the temp
# and the op-fetch dir (both hold the secret) and exit 128+signo.
test_signal_mid_write_leaves_no_temp() {
    _prepare_mock_env
    local sig rc
    for sig in TERM INT; do
        [ "$sig" = TERM ] && rc=143 || rc=130
        _reset_45
        _stub_cmd mv 'gcp-creds.json' "kill -$sig \$PPID; kill -$sig \$\$; exit 1"
        _run_umask022_no_chmod "$TEST_SCRIPT"
        assert_equals "fileref=absent exported=no cache=absent leftovers=0 fetchdirs=0 rc=$rc" \
            "$(_write_verdict)" "SIG$sig mid-write: in-flight temp and fetch dir removed"
    done

    # Mutation: no trap — the default disposition kills the script with the
    # secret temp and the fetch dir still in /dev/shm.
    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant_45 "$m" -e "/^trap '_op_cleanup_inflight; exit 1[34][03]' \(INT\|TERM\)\$/d") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    _reset_45
    _stub_cmd mv 'gcp-creds.json' "kill -TERM \$PPID; kill -TERM \$\$; exit 1"
    _run_umask022_no_chmod "$m"
    assert_equals "fileref=absent exported=no cache=absent leftovers=1 fetchdirs=1 rc=143" \
        "$(_write_verdict)" "Mutant (no trap) is caught: the secret temp is stranded"
}

# The same window on the cache write: the TERM lands while the cache temp is
# in flight (the FILE_REF write already succeeded). The trap must remove it.
test_signal_mid_cache_write_leaves_no_temp() {
    _prepare_mock_env
    _reset_45
    _stub_cmd mv 'op-secrets-cache' "kill -TERM \$PPID; kill -TERM \$\$; exit 1"
    _run_umask022_no_chmod "$TEST_SCRIPT"
    assert_equals "fileref=regular-file exported=no cache=absent leftovers=0 fetchdirs=0 rc=143" \
        "$(_write_verdict)" "SIGTERM mid cache write: in-flight cache temp removed"

    # Mutation: the cleanup forgets the cache temp.
    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant_45 "$m" -e '/^    \[ -n "${_cache_tmp:-}" \] && command rm -f "$_cache_tmp"$/d') || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    _reset_45
    _stub_cmd mv 'op-secrets-cache' "kill -TERM \$PPID; kill -TERM \$\$; exit 1"
    _run_umask022_no_chmod "$m"
    assert_equals "fileref=regular-file exported=no cache=absent leftovers=1 fetchdirs=0 rc=143" \
        "$(_write_verdict)" "Mutant (cache temp not cleaned) is caught: the cache temp is stranded"
}

# A TERM to the whole process group (a container stop) while a background fetch
# job is mid `op read`: the job owns a secret-bearing cache temp (tmp.* in the
# cache dir) and an op-stderr temp, and bash resets the parent's traps in it.
# The job's own trap must remove both, and the parent must reap it before
# removing op-fetch. Run under setsid so the group signal stays in the sandbox.
_run_group_term() {
    local rc=0 cachetmps stderrtmps fetch
    {
        setsid -w env -i \
            PATH="${MOCK_BIN_DIR}:/usr/bin:/bin:/usr/local/bin" \
            HOME="${TEST_TEMP_DIR}" \
            OP_SERVICE_ACCOUNT_TOKEN="mock-token" \
            OP_GITHUB_TOKEN_REF="op://test/github/token" \
            OP_SECRET_CACHE_DIR="${OP_SECRET_CACHE_DIR}" \
            OP_SECRET_CACHE_FALLBACK_DIR="${OP_SECRET_CACHE_FALLBACK_DIR}" \
            OP_SECRET_CACHE_TTL=1800 \
            OP_READ_MAX_ATTEMPTS=1 \
            ENV_SECRETS_FILE="${ENV_SECRETS_FILE}" \
            OP_USABLE_LIB="$PROJECT_ROOT/lib/runtime/lib/op-usable.sh" \
            CONTAINER_CREDENTIAL_ENV_FILE="$TEST_TEMP_DIR/no-credential-env" \
            OP_USABLE_NEGATIVE_TTL=0 \
            bash "$1" >/dev/null 2>"$TEST_STDERR"
    } 2>/dev/null || rc=$?
    cachetmps=$(command find "$OP_SECRET_CACHE_DIR" -maxdepth 1 -name 'tmp.*' |
        command wc -l | command tr -d ' ')
    stderrtmps=$(command find "$TEST_TEMP_DIR" -maxdepth 1 -name 'op-stderr.*' |
        command wc -l | command tr -d ' ')
    fetch=$(command find "$TEST_TEMP_DIR" -maxdepth 1 -name 'op-fetch.*' |
        command wc -l | command tr -d ' ')
    printf 'cachetmps=%s stderrtmps=%s fetchdirs=%s rc=%s' "$cachetmps" "$stderrtmps" "$fetch" "$rc"
}

_reset_group_term() {
    command rm -rf "$OP_SECRET_CACHE_DIR"/tmp.* "$TEST_TEMP_DIR"/op-stderr.* "$TEST_TEMP_DIR"/op-fetch.*
}

test_group_term_cleans_fetch_job_temps() {
    _prepare_mock_env
    # op prints part of the secret, then signals its whole process group.
    command cat >"$MOCK_BIN_DIR/op" <<'STUB'
#!/bin/bash
if [ "$1" = read ]; then
    printf 'partial-secret'
    read -r _ _ _ _ pgid _ </proc/$$/stat
    kill -TERM -- "-$pgid"
    sleep 5
fi
exit 1
STUB
    command chmod +x "$MOCK_BIN_DIR/op"
    _reset_group_term
    assert_equals "cachetmps=0 stderrtmps=0 fetchdirs=0 rc=143" "$(_run_group_term "$TEST_SCRIPT")" \
        "Group TERM mid op read: the job's cache + stderr temps and op-fetch are all removed"

    # Mutation: the fetch job installs no trap — default TERM strands its temps.
    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant_45 "$m" -e "/^    trap '_op_fetch_cleanup; exit 1[34][03]' \(INT\|TERM\)\$/d") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    _reset_group_term
    assert_equals "cachetmps=1 stderrtmps=1 fetchdirs=0 rc=143" "$(_run_group_term "$m")" \
        "Mutant (no fetch-job trap) is caught: the partial secret temp is stranded"
}

# A TERM to the script's PID only (tini forwards to its direct child, not the
# group) while a fetch job is blocked in a slow `op read`. The job must not sit
# out the read: its trap has to fire at once, kill op, and let the parent's
# reaping `wait` return. Print "fast=<yes|no> rc=<n> cachetmps=<n>
# stderrtmps=<n> fetchdirs=<n>"; fast = exited within 3s of the TERM (op sleeps 8s).
_run_pid_term() {
    local pid rc=0 t0 t1 fast=no
    command rm -f "$TEST_TEMP_DIR/op.pid"
    env -i \
        PATH="${MOCK_BIN_DIR}:/usr/bin:/bin:/usr/local/bin" \
        HOME="${TEST_TEMP_DIR}" \
        OP_SERVICE_ACCOUNT_TOKEN="mock-token" \
        OP_GITHUB_TOKEN_REF="op://test/github/token" \
        OP_SECRET_CACHE_DIR="${OP_SECRET_CACHE_DIR}" \
        OP_SECRET_CACHE_FALLBACK_DIR="${OP_SECRET_CACHE_FALLBACK_DIR}" \
        OP_SECRET_CACHE_TTL=1800 \
        OP_READ_MAX_ATTEMPTS="${_PT_ATTEMPTS:-1}" \
        OP_READ_RETRY_DELAY="${_PT_DELAY:-1}" \
        ENV_SECRETS_FILE="${ENV_SECRETS_FILE}" \
        OP_USABLE_LIB="$PROJECT_ROOT/lib/runtime/lib/op-usable.sh" \
        CONTAINER_CREDENTIAL_ENV_FILE="$TEST_TEMP_DIR/no-credential-env" \
        OP_USABLE_NEGATIVE_TTL=0 \
        bash "$1" >/dev/null 2>"$TEST_STDERR" &
    pid=$!
    for _ in $(command seq 50); do
        [ -s "$TEST_TEMP_DIR/op.pid" ] && break
        command sleep 0.1
    done
    command sleep "${_PT_SETTLE:-0}"
    t0=$(command date +%s%N)
    kill -TERM "$pid"
    wait "$pid" || rc=$?
    t1=$(command date +%s%N)
    [ $(((t1 - t0) / 1000000)) -lt 3000 ] && fast=yes
    printf 'fast=%s rc=%s cachetmps=%s stderrtmps=%s fetchdirs=%s' "$fast" "$rc" \
        "$(command find "$OP_SECRET_CACHE_DIR" -maxdepth 1 -name 'tmp.*' | command wc -l | command tr -d ' ')" \
        "$(command find "$TEST_TEMP_DIR" -maxdepth 1 -name 'op-stderr.*' | command wc -l | command tr -d ' ')" \
        "$(command find "$TEST_TEMP_DIR" -maxdepth 1 -name 'op-fetch.*' | command wc -l | command tr -d ' ')"
}

test_pid_term_interrupts_slow_op_read() {
    _prepare_mock_env
    command cat >"$MOCK_BIN_DIR/op" <<STUB
#!/bin/bash
if [ "\$1" = read ]; then
    printf 'partial-secret'
    echo \$\$ >"$TEST_TEMP_DIR/op.pid"
    exec sleep 8
fi
exit 1
STUB
    command chmod +x "$MOCK_BIN_DIR/op"
    _reset_group_term
    assert_equals "fast=yes rc=143 cachetmps=0 stderrtmps=0 fetchdirs=0" \
        "$(_run_pid_term "$TEST_SCRIPT")" \
        "TERM to the script PID mid slow op read: prompt exit, op stopped, temps removed"

    # Mutation: `op read` back in the foreground — the job's trap waits out the read.
    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant_45 "$m" -e 's|^        op read "$ref" 2>"$stderr_file" &$|        op read "$ref" 2>"$stderr_file"|') || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    _reset_group_term
    assert_equals "fast=no rc=143 cachetmps=0 stderrtmps=0 fetchdirs=0" \
        "$(_run_pid_term "$m")" \
        "Mutant (foreground op read) is caught: cleanup blocks until op finishes"
}

# The rate-limit backoff sleep is interruptible too: op fails with a throttle
# signature, the job enters an 8s backoff, and a TERM to the script PID during
# it must still exit promptly with no op-stderr or cache temp left.
test_pid_term_interrupts_backoff_sleep() {
    _prepare_mock_env
    command cat >"$MOCK_BIN_DIR/op" <<STUB
#!/bin/bash
if [ "\$1" = read ]; then
    echo '429 Too Many Requests: rate limit' >&2
    echo \$\$ >"$TEST_TEMP_DIR/op.pid"
    exit 1
fi
exit 1
STUB
    command chmod +x "$MOCK_BIN_DIR/op"
    local _PT_ATTEMPTS=2 _PT_DELAY=8 _PT_SETTLE=0.5
    _reset_group_term
    assert_equals "fast=yes rc=143 cachetmps=0 stderrtmps=0 fetchdirs=0" \
        "$(_run_pid_term "$TEST_SCRIPT")" \
        "TERM to the script PID mid backoff sleep: prompt exit, temps removed"

    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant_45 "$m" -e 's|^                command sleep "$delay" 2>/dev/null &$|                command sleep "$delay" 2>/dev/null|') || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    _reset_group_term
    assert_equals "fast=no rc=143 cachetmps=0 stderrtmps=0 fetchdirs=0" \
        "$(_run_pid_term "$m")" \
        "Mutant (foreground backoff sleep) is caught: cleanup waits out the backoff"
}

# #1957: with no stderr tmpfile, _op_read_with_backoff takes its single-attempt
# branch — also a backgrounded `op read` + `wait`, so a TERM to the script PID
# must still exit promptly. mktemp fails both the op-stderr path and the
# no-argument fallback; other mktemp calls (fetch dir, cache tmp) still work.
# The foreground mutant changes the timing only if that branch really ran.
# stderrtmps=0 holds by construction here, so refused=yes (the stub marks
# that it refused the op-stderr template) is what proves the setup applied.
_run_single_attempt_term() {
    local v refused=no
    command rm -f "$TEST_TEMP_DIR/mktemp-refused"
    v=$(_run_pid_term "$1")
    [ -e "$TEST_TEMP_DIR/mktemp-refused" ] && refused=yes
    printf 'refused=%s %s' "$refused" "$v"
}

test_pid_term_interrupts_single_attempt_read() {
    _prepare_mock_env
    command cat >"$MOCK_BIN_DIR/op" <<STUB
#!/bin/bash
if [ "\$1" = read ]; then
    printf 'partial-secret'
    echo \$\$ >"$TEST_TEMP_DIR/op.pid"
    exec sleep 8
fi
exit 1
STUB
    command chmod +x "$MOCK_BIN_DIR/op"
    command cat >"$MOCK_BIN_DIR/mktemp" <<STUB
#!/bin/bash
[ "\$#" -eq 0 ] && exit 1
for a in "\$@"; do case "\$a" in *op-stderr*) : >"$TEST_TEMP_DIR/mktemp-refused"; exit 1 ;; esac; done
exec /usr/bin/mktemp "\$@"
STUB
    command chmod +x "$MOCK_BIN_DIR/mktemp"
    _reset_group_term
    assert_equals "refused=yes fast=yes rc=143 cachetmps=0 stderrtmps=0 fetchdirs=0" \
        "$(_run_single_attempt_term "$TEST_SCRIPT")" \
        "TERM to the script PID mid single-attempt op read: prompt exit, temps removed"

    # Mutation: the single-attempt `op read` back in the foreground.
    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant_45 "$m" -e 's|^        op read "$ref" 2>/dev/null &$|        op read "$ref" 2>/dev/null|') || {
        command rm -f "$MOCK_BIN_DIR/mktemp"
        assert_equals "" "$err" "mutation applies"
        return
    }
    _reset_group_term
    assert_equals "refused=yes fast=no rc=143 cachetmps=0 stderrtmps=0 fetchdirs=0" \
        "$(_run_single_attempt_term "$m")" \
        "Mutant (foreground single-attempt op read) is caught: cleanup blocks until op finishes"
    command rm -f "$MOCK_BIN_DIR/mktemp"
}

# ============================================================================
# #1942: the real writer's cache passes the reader's trust guard
# ============================================================================

# Print "get=<value|REFUSED> load=<GIT_USER_NAME|unset> warn=<yes|no>" for the
# real reader lib judging cache $1. env -i keeps BASH_ENV
# and the caller's GIT_USER_NAME out, so load's export is the only source.
_reader_verdict() {
    local cache="$1" lib="$PROJECT_ROOT/lib/runtime/lib/op-secrets-cache.sh"
    env -i PATH="/usr/bin:/bin" bash -c '
        . "$1"
        v=$(op_secrets_cache_get GITHUB_TOKEN "$2" 2>"$3") || v=REFUSED
        op_secrets_cache_load "$2"
        w=no
        command grep -q "refusing" "$3" 2>/dev/null && w=yes
        printf "get=%s load=%s warn=%s" "$v" "${GIT_USER_NAME:-unset}" "$w"
    ' _ "$lib" "$cache" "$TEST_TEMP_DIR/reader-stderr"
}

test_writer_output_passes_reader_trust_guard() {
    _prepare_mock_env
    local cache="$TEST_TEMP_DIR/op-secrets-cache" mask
    local ok="get=mock-value:op://test/github/token load=Devcontainer warn=no"
    for mask in 077 022; do
        command rm -f "$cache"
        _run_umask_no_chmod "$mask" "$TEST_SCRIPT"
        assert_equals "$ok" "$(_reader_verdict "$cache")" \
            "umask $mask: real writer output is accepted by op_secrets_cache_get and _load"
    done

    # Mutation: the cache temp created with a predictable name by `>` (mode
    # from umask) instead of mktemp's 0600. Under 077 it is still 0600 and
    # accepted; under 022 it is 0644 and the reader must refuse it.
    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant_45 "$m" \
        -e 's|mktemp "${_cache_file}.XXXXXX" 2>/dev/null|printf %s "${_cache_file}.tmp.$$"|') || {
            assert_equals "" "$err" "mutation applies"
            return
        }
    command rm -f "$cache"
    _run_umask_no_chmod 077 "$m"
    assert_equals "$ok" "$(_reader_verdict "$cache")" \
        "Mutant under umask 077 still writes 0600: accepted (022 is the discriminating run)"
    command rm -f "$cache"
    _run_umask_no_chmod 022 "$m"
    assert_equals "get=REFUSED load=unset warn=yes" "$(_reader_verdict "$cache")" \
        "Mutant (umask-mode cache temp) is caught: reader refuses the 0644 cache"
}

run_test test_secret_files_0600_from_creation "#1903: cache + FILE_REF files 0600 from creation under umask 022 (mutation-checked)"
run_test test_file_ref_planted_symlink_not_followed "#1903: FILE_REF write never follows a planted symlink (mutation-checked)"
run_test test_file_ref_planted_directory_refused "#1903: FILE_REF write refuses a planted directory (mutation-checked)"
run_test test_file_ref_write_failures_warn_and_clean_up "#1917: FILE_REF mktemp/cat/mv failure warns, exports nothing, leaves no temp (mutation-checked)"
run_test test_cache_mktemp_failure_warns "#1917: cache mktemp failure warns and exits 0 (mutation-checked)"
run_test test_cache_planted_symlink_not_followed "#1917: cache write never follows a planted symlink (mutation-checked)"
run_test test_cache_planted_directory_refused "#1917: cache write refuses a planted directory and warns (mutation-checked)"
run_test test_signal_mid_write_leaves_no_temp "#1917: INT/TERM mid-write removes the in-flight secret temp (mutation-checked)"
run_test test_signal_mid_cache_write_leaves_no_temp "#1917: TERM mid cache write removes the in-flight cache temp (mutation-checked)"
run_test test_group_term_cleans_fetch_job_temps "#1917: group TERM mid op read removes the fetch job's secret temps (mutation-checked)"
run_test test_pid_term_interrupts_slow_op_read "#1917: TERM to the script PID interrupts a slow op read promptly (mutation-checked)"
run_test test_pid_term_interrupts_backoff_sleep "#1917: TERM to the script PID interrupts the backoff sleep promptly (mutation-checked)"
run_test test_pid_term_interrupts_single_attempt_read "#1957: TERM to the script PID interrupts the single-attempt op read promptly (mutation-checked)"
run_test test_writer_output_passes_reader_trust_guard "#1942: real writer output passes the reader trust guard under umask 077/022 (mutation-checked)"

generate_report
