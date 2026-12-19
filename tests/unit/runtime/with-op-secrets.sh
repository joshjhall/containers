#!/usr/bin/env bash
# Behavioural tests for lib/runtime/commands/with-op-secrets (#1870)
#
# The launcher injects named secrets into ONE exec'd command, reading them from
# the environment or the OP secrets cache. These tests run it against a
# scratch cache (never the live /dev/shm one) with a child that prints the
# variables it sees, and mutation-check the two properties that matter: the
# cache fallback actually resolves, and nothing but the requested names leaks
# into the child.

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../../framework.sh"
init_test_framework
test_suite "with-op-secrets launcher"

LAUNCHER_SRC="$PROJECT_ROOT/lib/runtime/commands/with-op-secrets"
LIB_SRC="$PROJECT_ROOT/lib/runtime/lib/op-secrets-cache.sh"

setup() {
    TEST_TEMP_DIR="$TEST_SCRATCH_BASE/with-op-secrets-$$-$RANDOM"
    command mkdir -p "$TEST_TEMP_DIR"
    CACHE_FILE="$TEST_TEMP_DIR/op-secrets-cache"
    {
        printf 'export KAGI_API_KEY=%q\n' "kagi-from-cache"
        printf 'export GITHUB_TOKEN=%q\n' "gh-from-cache"
        printf 'export TRICKY=%q\n' "a b 'c' \"d\" \$e;f"
        printf 'export GIT_USER_NAME=%q\n' "Cached User"
    } >"$CACHE_FILE"
    command chmod 600 "$CACHE_FILE"
}

teardown() {
    command rm -rf "${TEST_TEMP_DIR:-}" 2>/dev/null || true
}

run_test_with_setup() {
    setup
    run_test "$1" "$2"
    teardown
}

# Run launcher $1 in a clean env with the scratch cache; remaining args are
# extra env assignments, then `--`, then the launcher's own args.
_run() {
    local launcher="$1"
    shift
    local envs=()
    while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
        envs+=("$1")
        shift
    done
    shift
    command env -i BASH_ENV= PATH="/usr/bin:/bin" \
        OP_SECRETS_CACHE_FILE="$CACHE_FILE" OP_SECRETS_CACHE_LIB="$LIB_SRC" \
        "${envs[@]+"${envs[@]}"}" \
        bash "$launcher" "$@" 2>&1
}

# Child that prints the named vars (or <unset>).
_PRINT='for n in "$@"; do printf "%s=%s|" "$n" "${!n-<unset>}"; done'

_mutant() {
    local out="$1" script="$2" src="${3:-$LAUNCHER_SRC}"
    command sed -e "$script" "$src" >"$out"
    if command cmp -s "$src" "$out"; then
        echo "mutation did not apply: $script"
        return 1
    fi
    bash -n "$out" 2>/dev/null || {
        echo "mutation broke syntax: $script"
        return 1
    }
}

test_name_resolves_from_cache() {
    assert_equals "KAGI_API_KEY=kagi-from-cache|" \
        "$(_run "$LAUNCHER_SRC" -- KAGI_API_KEY -- bash -c "$_PRINT" _ KAGI_API_KEY)" \
        "NAME spec: value read from the cache"

    # Mutation: never consult the cache.
    local m="$TEST_TEMP_DIR/mutant" err
    err=$(_mutant "$m" 's/_value=$(op_secrets_cache_get "$_src" "$_cache") || _value=""/_value=""/') || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    assert_equals "KAGI_API_KEY=<unset>|" \
        "$(_run "$m" -- KAGI_API_KEY -- bash -c "$_PRINT" _ KAGI_API_KEY)" \
        "Mutant (no cache fallback) is caught"
}

test_dest_src_mapping() {
    assert_equals "GITHUB_PERSONAL_ACCESS_TOKEN=gh-from-cache|GITHUB_TOKEN=<unset>|" \
        "$(_run "$LAUNCHER_SRC" -- GITHUB_PERSONAL_ACCESS_TOKEN=GITHUB_TOKEN -- \
            bash -c "$_PRINT" _ GITHUB_PERSONAL_ACCESS_TOKEN GITHUB_TOKEN)" \
        "DEST=SRC: DEST set from the cache's SRC; SRC itself not exported"
}

test_env_wins_over_cache() {
    assert_equals "KAGI_API_KEY=direct|" \
        "$(_run "$LAUNCHER_SRC" KAGI_API_KEY=direct -- KAGI_API_KEY -- bash -c "$_PRINT" _ KAGI_API_KEY)" \
        "Already-set DEST wins"
    assert_equals "GITHUB_PERSONAL_ACCESS_TOKEN=env-src|" \
        "$(_run "$LAUNCHER_SRC" GITHUB_TOKEN=env-src -- GITHUB_PERSONAL_ACCESS_TOKEN=GITHUB_TOKEN -- \
            bash -c "$_PRINT" _ GITHUB_PERSONAL_ACCESS_TOKEN)" \
        "SRC from the environment beats the cache"
}

test_quoted_value_round_trips() {
    assert_equals "TRICKY=a b 'c' \"d\" \$e;f|" \
        "$(_run "$LAUNCHER_SRC" -- TRICKY -- bash -c "$_PRINT" _ TRICKY)" \
        "%q-quoted cache value is unquoted exactly, never executed"
}

test_only_requested_names_leak() {
    assert_equals "KAGI_API_KEY=kagi-from-cache|GITHUB_TOKEN=<unset>|GIT_USER_NAME=<unset>|" \
        "$(_run "$LAUNCHER_SRC" -- KAGI_API_KEY -- \
            bash -c "$_PRINT" _ KAGI_API_KEY GITHUB_TOKEN GIT_USER_NAME)" \
        "Child sees only the requested secret"

    # Mutation: the launcher sources the cache in-process instead of asking
    # the getter (which reads it in a subshell) for one value.
    local m="$TEST_TEMP_DIR/mutant" err
    err=$(_mutant "$m" 's/_value=$(op_secrets_cache_get "$_src" "$_cache") || _value=""/. "$_cache"; _value="${!_src:-}"/') || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    assert_equals "KAGI_API_KEY=kagi-from-cache|GITHUB_TOKEN=gh-from-cache|GIT_USER_NAME=Cached User|" \
        "$(_run "$m" -- KAGI_API_KEY -- bash -c "$_PRINT" _ KAGI_API_KEY GITHUB_TOKEN GIT_USER_NAME)" \
        "Mutant (cache sourced in-process) is caught: other secrets leak"
}

test_missing_everywhere_still_runs() {
    assert_equals "NOPE=<unset>|" \
        "$(_run "$LAUNCHER_SRC" -- NOPE -- bash -c "$_PRINT" _ NOPE)" \
        "Absent secret: command still runs, var unset"
    command rm -f "$CACHE_FILE"
    assert_equals "KAGI_API_KEY=<unset>|" \
        "$(_run "$LAUNCHER_SRC" -- KAGI_API_KEY -- bash -c "$_PRINT" _ KAGI_API_KEY)" \
        "No cache file: pass-through"
    assert_equals "KAGI_API_KEY=<unset>|" \
        "$(command env -i BASH_ENV= PATH="/usr/bin:/bin" OP_SECRETS_CACHE_FILE="$CACHE_FILE" \
            OP_SECRETS_CACHE_LIB="$TEST_TEMP_DIR/absent.sh" bash "$LAUNCHER_SRC" KAGI_API_KEY -- \
            bash -c "$_PRINT" _ KAGI_API_KEY 2>&1)" \
        "No loader library (op-cli not installed): pass-through"
}

test_foreign_cache_ignored() {
    if [ "$(id -u)" = 0 ]; then
        skip_test "running as root: every file passes -O"
        return
    fi
    # /etc/os-release is root-owned AND shell-sourceable (it sets ID=...), so
    # without the -O guard the launcher WOULD inject ID — the assertion
    # discriminates (mutation-checked against a copy without `[ -O ]`).
    if [ ! -O /etc/os-release ] && command grep -q '^ID=' /etc/os-release 2>/dev/null; then
        command rm -f "$CACHE_FILE"
        command ln -s /etc/os-release "$CACHE_FILE"
        assert_equals "ID=<unset>|" \
            "$(_run "$LAUNCHER_SRC" -- ID -- bash -c "$_PRINT" _ ID)" \
            "Cache not owned by the user is never sourced"
        local m="$TEST_TEMP_DIR/lib-no-owner.sh" err
        err=$(_mutant "$m" 's/ \&\& \[ -O "\$_cache" \]//' "$LIB_SRC") || {
            assert_equals "" "$err" "mutation applies"
            return
        }
        local host_id
        host_id=$(
            . /etc/os-release 2>/dev/null
            printf '%s' "${ID:-}"
        )
        assert_equals "ID=${host_id}|" \
            "$(LIB_SRC="$m" _run "$LAUNCHER_SRC" -- ID -- bash -c "$_PRINT" _ ID)" \
            "Mutant (no -O guard) is caught: foreign cache sourced"
    else
        skip_test "no foreign-owned sourceable /etc/os-release on this host"
    fi
}

test_usage_errors() {
    local out rc=0
    out=$(_run "$LAUNCHER_SRC" -- KAGI_API_KEY --) || rc=$?
    assert_equals "2" "$rc" "No command after -- → exit 2"
    assert_contains "$out" "Usage: with-op-secrets" "Usage printed"
    rc=0
    out=$(_run "$LAUNCHER_SRC" -- 'BAD-NAME' -- true) || rc=$?
    assert_equals "2" "$rc" "Invalid name → exit 2"
    assert_contains "$out" "invalid spec 'BAD-NAME'" "Invalid spec named"
    local spec
    for spec in 'FOO=' '=BAR' '1X'; do
        rc=0
        out=$(_run "$LAUNCHER_SRC" -- "$spec" -- true) || rc=$?
        assert_equals "2" "$rc" "Malformed spec '$spec' → exit 2"
        assert_contains "$out" "invalid spec '$spec'" "Malformed spec '$spec' named"
    done
    rc=0
    out=$(_run "$LAUNCHER_SRC" -- --help) || rc=$?
    assert_equals "2" "$rc" "--help → exit 2"
    assert_contains "$out" "Usage: with-op-secrets" "--help prints usage"
}

# The launcher execs the command, so its exit status must pass through, and
# running the launcher itself under `bash -x` must not trace a secret.
test_exit_status_and_xtrace() {
    local rc=0
    _run "$LAUNCHER_SRC" -- KAGI_API_KEY -- bash -c 'exit 7' >/dev/null || rc=$?
    assert_equals "7" "$rc" "Command exit status passes through"
    local trace
    trace=$(command env -i BASH_ENV= PATH="/usr/bin:/bin" \
        OP_SECRETS_CACHE_FILE="$CACHE_FILE" OP_SECRETS_CACHE_LIB="$LIB_SRC" \
        bash -x "$LAUNCHER_SRC" KAGI_API_KEY -- true 2>&1)
    assert_not_contains "$trace" "kagi-from-cache" "bash -x launcher: secret absent from trace"
    # Positive control: without the launcher's `set +x` the trace DOES carry it.
    local m="$TEST_TEMP_DIR/launcher-xtrace.sh" err
    err=$(_mutant "$m" '/^set +x$/d') || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    trace=$(command env -i BASH_ENV= PATH="/usr/bin:/bin" \
        OP_SECRETS_CACHE_FILE="$CACHE_FILE" OP_SECRETS_CACHE_LIB="$LIB_SRC" \
        bash -x "$m" KAGI_API_KEY -- true 2>&1)
    assert_contains "$trace" "kagi-from-cache" "Mutant (launcher keeps xtrace) is caught: secret traced"
}

# --- Library-level: op_secrets_cache_get / op_secrets_cache_load -------------

# Source the lib in a clean bash and run $1 (a snippet); stdout+rc printed.
_lib() {
    command env -i BASH_ENV= PATH="/usr/bin:/bin" CACHE="$CACHE_FILE" \
        bash -c '. "$1"; '"$1"'; printf "\n[rc=%s]" "$?"' _ "$LIB_SRC" 2>&1
}

test_cache_get_returns() {
    assert_equals "[rc=2]" "$(_lib 'op_secrets_cache_get 1x "$CACHE"' | command tail -n1)" "Leading-digit name rejected (2)"
    assert_equals "[rc=2]" "$(_lib 'op_secrets_cache_get a-b "$CACHE"' | command tail -n1)" "Non-identifier name rejected (2)"
    assert_equals "[rc=2]" "$(_lib 'op_secrets_cache_get "" "$CACHE"' | command tail -n1)" "Empty name rejected (2)"
    assert_equals "[rc=1]" "$(_lib 'op_secrets_cache_get NOPE "$CACHE"' | command tail -n1)" "Absent entry returns 1"
    printf 'export EMPTY_ONE=\n' >>"$CACHE_FILE"
    assert_equals "[rc=1]" "$(_lib 'op_secrets_cache_get EMPTY_ONE "$CACHE"' | command tail -n1)" "Empty value returns 1"
    assert_equals "[rc=1]" "$(_lib 'op_secrets_cache_get KAGI_API_KEY "$CACHE.missing"' | command tail -n1)" "Missing cache returns 1"
    assert_equals "a b 'c' \"d\" \$e;f
[rc=0]" "$(_lib 'op_secrets_cache_get TRICKY "$CACHE"')" "Quoted value printed verbatim, rc 0"
}

# Under `bash -x` no secret may reach the xtrace stream, and the caller's
# xtrace setting must survive the call.
test_xtrace_no_leak_and_restored() {
    local out
    out=$(_lib 'set -x; op_secrets_cache_load "$CACHE"; op_secrets_cache_get KAGI_API_KEY "$CACHE" >/dev/null; s=$-; set +x; case $s in *x*) echo XTRACE_RESTORED;; esac')
    assert_not_contains "$out" "kagi-from-cache" "Default load + get: secret absent from xtrace"
    assert_contains "$out" "XTRACE_RESTORED" "xtrace still on after load + get"
    out=$(_lib 'set -x; op_secrets_cache_load "$CACHE"; s=$-; set +x; case $s in *x*) echo XTRACE_RESTORED;; esac')
    assert_contains "$out" "XTRACE_RESTORED" "xtrace restored after load"
    out=$(_lib 'set -x; OP_SECRETS_EXPORT=true op_secrets_cache_load "$CACHE"; s=$-; set +x; case $s in *x*) echo XTRACE_RESTORED;; esac')
    assert_not_contains "$out" "kagi-from-cache" "Legacy export load: secret absent from xtrace"
    assert_contains "$out" "XTRACE_RESTORED" "xtrace restored after legacy load"
    # Positive control: a lib without its `set +x` guards traces the secret.
    local m="$TEST_TEMP_DIR/lib-xtrace.sh" err
    err=$(_mutant "$m" '/^ *set +x$/d' "$LIB_SRC") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    out=$(LIB_SRC="$m" _lib 'set -x; OP_SECRETS_EXPORT=true op_secrets_cache_load "$CACHE"; set +x')
    assert_contains "$out" "kagi-from-cache" "Mutant (lib keeps xtrace) is caught: secret traced"
}

run_test_with_setup test_name_resolves_from_cache "NAME resolves from the cache (mutation-checked)"
run_test_with_setup test_dest_src_mapping "DEST=SRC maps the cache entry"
run_test_with_setup test_env_wins_over_cache "Environment beats the cache"
run_test_with_setup test_quoted_value_round_trips "Quoted values round-trip"
run_test_with_setup test_only_requested_names_leak "Only requested names reach the child (mutation-checked)"
run_test_with_setup test_missing_everywhere_still_runs "Missing secret / cache / lib → pass-through"
run_test_with_setup test_foreign_cache_ignored "Foreign-owned cache ignored"
run_test_with_setup test_usage_errors "Usage errors exit 2"
run_test_with_setup test_exit_status_and_xtrace "Exit status passthrough; no secret under bash -x (mutation-checked)"
run_test_with_setup test_cache_get_returns "op_secrets_cache_get return codes + verbatim value"
run_test_with_setup test_xtrace_no_leak_and_restored "No secret in xtrace; xtrace restored (mutation-checked)"

generate_report
