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

# Shared setup/teardown, _run, _lib, _mutant and the _MUT_* guard mutations.
# shellcheck source=tests/framework/helpers/op-secrets-cache.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../framework/helpers/op-secrets-cache.sh"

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

# Assert foreign cache $1 (it sets ID=$2) is refused by the real library, still
# refused with only the mode check removed, and sourced once sed script $3 is
# applied. $3 must strip -O and whatever else would also reject $1, so the
# "sourced" result proves -O is what holds the line. Covers both readers: the
# launcher (op_secrets_cache_get) and op_secrets_cache_load.
_assert_foreign_refused() {
    local foreign="$1" want_id="$2" breaking="$3"
    local out
    out=$(CACHE_FILE="$foreign" _run "$LAUNCHER_SRC" -- ID -- bash -c "$_PRINT" _ ID)
    assert_equals "ID=<unset>|" "$(printf '%s' "$out" | command tail -n1)" \
        "Cache not owned by the user is never sourced"
    assert_contains "$out" "refusing $foreign: is owned by uid" \
        "The refusal names the owner check (#1941)"
    local ma="$TEST_TEMP_DIR/lib-no-mode.sh" mb="$TEST_TEMP_DIR/lib-no-owner.sh" err
    err=$(_mutant "$ma" "$_MUT_MODE" "$LIB_SRC") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    assert_equals "ID=<unset>|" \
        "$(CACHE_FILE="$foreign" LIB_SRC="$ma" _run "$LAUNCHER_SRC" -- ID -- bash -c "$_PRINT" _ ID | command tail -n1)" \
        "Mode check removed: -O alone still rejects the foreign cache"
    err=$(_mutant "$mb" "$breaking" "$LIB_SRC") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    assert_equals "ID=${want_id}|" \
        "$(CACHE_FILE="$foreign" LIB_SRC="$mb" _run "$LAUNCHER_SRC" -- ID -- bash -c "$_PRINT" _ ID)" \
        "Mutant (-O removed) is caught: foreign cache sourced"
    # The launcher only reaches op_secrets_cache_get; pin load too. ID is
    # not on load's allowlist, so probe it via OP_SECRETS_EXPORT=true (the
    # legacy path that sources the whole cache) to make sourcing visible.
    local probe="OP_SECRETS_EXPORT=true op_secrets_cache_load '$foreign'; printf '%s' \"\${ID-<unset>}\""
    assert_equals "<unset>[rc=0]" "$(_lib "$probe" | command tr -d '\n')" \
        "load: foreign-owned cache is never sourced"
    assert_equals "<unset>[rc=0]" "$(LIB_SRC="$ma" _lib "$probe" | command tr -d '\n')" \
        "load: mode check removed, -O alone still rejects the foreign cache"
    assert_equals "${want_id}[rc=0]" "$(LIB_SRC="$mb" _lib "$probe" | command tr -d '\n')" \
        "load: mutant (-O removed) is caught: foreign cache sourced"
}

# The fixture is a regular file passed directly as the cache, not via a
# symlink, so the ! -L check (#1904) cannot be what rejects it.
#
# Non-root: a root-owned /etc/os-release (it sets ID=...). It is 0644, so the
# mode check rejects it too; the breaking mutant drops both checks.
#
# Root (#1944): every file root owns passes -O, and os-release is root's own.
# Use a scratch cache chowned to uid 65534 at mode 0600: root can still read
# it, its mode and inode pass, so -O is the ONLY failing check, and dropping
# -O alone must make it sourced.
test_foreign_cache_ignored() {
    local foreign
    if [ "$(id -u)" = 0 ]; then
        foreign="$TEST_TEMP_DIR/foreign-cache"
        printf 'export ID=%q\n' "foreign-cache" >"$foreign"
        command chmod 600 "$foreign"
        if ! command chown 65534 "$foreign" 2>/dev/null ||
            [ "$(command stat -c %u -- "$foreign" 2>/dev/null)" != "65534" ]; then
            skip_test "running as root but cannot chown a scratch file to uid 65534: -O untested"
            return
        fi
        _assert_foreign_refused "$foreign" "foreign-cache" "$_MUT_OWNER"
        return
    fi
    foreign=$(command readlink -f /etc/os-release 2>/dev/null) || foreign=""
    if [ -n "$foreign" ] && [ -f "$foreign" ] && [ ! -L "$foreign" ] && [ ! -O "$foreign" ] &&
        command grep -q '^ID=' "$foreign" 2>/dev/null; then
        local host_id
        host_id=$(
            . "$foreign" 2>/dev/null
            printf '%s' "${ID:-}"
        )
        _assert_foreign_refused "$foreign" "$host_id" "$_MUT_OWNER;$_MUT_MODE"
    else
        skip_test "no regular foreign-owned sourceable os-release on this host"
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

run_test_with_setup test_name_resolves_from_cache "NAME resolves from the cache (mutation-checked)"
run_test_with_setup test_dest_src_mapping "DEST=SRC maps the cache entry"
run_test_with_setup test_env_wins_over_cache "Environment beats the cache"
run_test_with_setup test_quoted_value_round_trips "Quoted values round-trip"
run_test_with_setup test_only_requested_names_leak "Only requested names reach the child (mutation-checked)"
run_test_with_setup test_missing_everywhere_still_runs "Missing secret / cache / lib → pass-through"
run_test_with_setup test_foreign_cache_ignored "Foreign-owned cache ignored (-O mutation-checked)"
run_test_with_setup test_usage_errors "Usage errors exit 2"
run_test_with_setup test_exit_status_and_xtrace "Exit status passthrough; no secret under bash -x (mutation-checked)"

generate_report
