#!/usr/bin/env bash
# Behavioural tests for lib/features/lib/bashrc/op-secrets-cache.sh (#1870)
#
# The 66-op-secrets-cache loader runs in EVERY bash (~/.bashrc and
# BASH_ENV=/etc/bash_env). Editor env probes (Zed / devcontainers CLI
# userEnvProbe) run such a shell, dump its env, and replay each variable as
# `docker exec -e NAME=value` on the host. These tests emulate that probe — a
# clean interactive login bash and a BASH_ENV bash, each printing `env` — against
# a scratch cache, and assert no resolved OP_*_REF value appears while the
# non-secret entries (git identity, FILE_REF paths) still do.
#
# Sandbox: the loader is copied to scratch with its two absolute paths
# rewritten (the live /dev/shm cache → scratch, /opt/container-runtime → repo).

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../../../../framework.sh"
init_test_framework
test_suite "op-secrets-cache bashrc loader (#1870)"

LOADER_SRC="$PROJECT_ROOT/lib/features/lib/bashrc/op-secrets-cache.sh"
LIB_SRC="$PROJECT_ROOT/lib/runtime/lib/op-secrets-cache.sh"

setup() {
    TEST_TEMP_DIR="$TEST_SCRATCH_BASE/op-secrets-cache-$$-$RANDOM"
    command mkdir -p "$TEST_TEMP_DIR"
    CACHE_FILE="$TEST_TEMP_DIR/op-secrets-cache"
    LOADER="$TEST_TEMP_DIR/66-op-secrets-cache.sh"
    {
        printf 'export KAGI_API_KEY=%q\n' "kagi-secret-value"
        printf 'export GCP_CREDS=%q\n' "/dev/shm/gcp-creds.json"
        printf 'export GIT_USER_NAME=%q\n' "Cached User"
        printf 'export GIT_USER_EMAIL=%q\n' "cached@example.com"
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

# Copy $1 (default: the real loader) to $2 with paths sandboxed.
_sandbox() {
    local src="${1:-$LOADER_SRC}" out="${2:-$LOADER}"
    command sed \
        -e "s|/dev/shm/op-secrets-cache|$CACHE_FILE|g" \
        -e "s|/opt/container-runtime/lib/op-secrets-cache.sh|$LIB_SRC|g" \
        "$src" >"$out"
    if command grep -qE '/dev/shm/op-secrets-cache|/opt/container-runtime' "$out"; then
        echo "sandbox: live path still referenced"
        return 1
    fi
}

# Emulated editor probe. $1 = loader; $2 = "login" (bash -l -i, the
# devcontainers default loginInteractiveShell) or "bash_env" (non-interactive
# BASH_ENV route); remaining args = extra env. Prints the env dump.
_probe() {
    local loader="$1" mode="$2"
    shift 2
    local common=(HOME="$TEST_TEMP_DIR" PATH="/usr/bin:/bin"
        OP_KAGI_API_KEY_REF="op://Dev/Kagi/api-key"
        OP_GCP_CREDS_FILE_REF="op://Dev/GCP/creds.json")
    if [ "$mode" = login ]; then
        command env -i BASH_ENV= "${common[@]}" "$@" \
            bash --norc --noprofile -l -i -c '. "$1"; command env' _ "$loader" </dev/null 2>/dev/null
    else
        command env -i BASH_ENV="$loader" "${common[@]}" "$@" \
            bash -c 'command env' </dev/null 2>/dev/null
    fi
}

# Summarise a probe dump by NAME only (never echo a value into the report,
# mirroring the issue's host-side check).
_names() {
    local dump="$1" out="" n
    for n in KAGI_API_KEY GCP_CREDS GIT_USER_NAME; do
        if command grep -q "^${n}=" <<<"$dump"; then
            out="$out $n"
        fi
    done
    printf '%s' "${out# }"
}

test_sandbox_applies() {
    assert_equals "" "$(_sandbox)" "Loader sandboxed"
}

test_probe_shells_carry_no_secret() {
    _sandbox >/dev/null || {
        assert_equals "" "sandbox failed" "sandbox"
        return
    }
    local mode dump
    for mode in login bash_env; do
        dump=$(_probe "$LOADER" "$mode")
        assert_equals "GCP_CREDS GIT_USER_NAME" "$(_names "$dump")" \
            "$mode probe: identity + FILE_REF path exported, KAGI_API_KEY absent"
        assert_not_contains "$dump" "kagi-secret-value" \
            "$mode probe: secret value nowhere in the env dump"
    done

    # Mutation: the pre-#1870 loader sourced the whole cache.
    local m="$TEST_TEMP_DIR/mutant.sh" mm="$TEST_TEMP_DIR/mutant-src.sh"
    command sed -e 's|^    op_secrets_cache_load "/dev/shm/op-secrets-cache"$|    . "/dev/shm/op-secrets-cache"|' \
        "$LOADER_SRC" >"$mm"
    if command cmp -s "$LOADER_SRC" "$mm"; then
        assert_equals "" "mutation did not apply" "mutation applies"
        return
    fi
    _sandbox "$mm" "$m" >/dev/null
    dump=$(_probe "$m" login)
    assert_equals "KAGI_API_KEY GCP_CREDS GIT_USER_NAME" "$(_names "$dump")" \
        "Mutant (source whole cache) is caught: KAGI_API_KEY in the probe env"
}

test_opt_in_legacy_export() {
    _sandbox >/dev/null || {
        assert_equals "" "sandbox failed" "sandbox"
        return
    }
    assert_equals "KAGI_API_KEY GCP_CREDS GIT_USER_NAME" \
        "$(_names "$(_probe "$LOADER" login OP_SECRETS_EXPORT=true)")" \
        "OP_SECRETS_EXPORT=true exports every cached entry (documented opt-in)"
}

test_direct_env_wins() {
    _sandbox >/dev/null || {
        assert_equals "" "sandbox failed" "sandbox"
        return
    }
    assert_contains "$(_probe "$LOADER" login GIT_USER_NAME=Direct)" "GIT_USER_NAME=Direct" \
        "An already-set non-secret entry is not overwritten by the cache"
}

test_foreign_cache_ignored() {
    if [ "$(id -u)" = 0 ]; then
        skip_test "running as root: every file passes -O"
        return
    fi
    _sandbox >/dev/null || {
        assert_equals "" "sandbox failed" "sandbox"
        return
    }
    command rm -f "$CACHE_FILE"
    command ln -s /etc/passwd "$CACHE_FILE"
    assert_equals "" "$(_names "$(_probe "$LOADER" login)")" \
        "Cache not owned by the user exports nothing"
}

# A user who sets BOTH OP_KAGI_API_KEY_REF and OP_KAGI_API_KEY_FILE_REF can
# leave the string secret in the cache under a FILE_REF-derived name. Only a
# /dev/shm/ path may be exported for such a name — never the secret.
test_ref_file_ref_collision_not_promoted() {
    _sandbox >/dev/null || {
        assert_equals "" "sandbox failed" "sandbox"
        return
    }
    local dump
    dump=$(_probe "$LOADER" login OP_KAGI_API_KEY_FILE_REF="op://Dev/Kagi/file")
    assert_equals "GCP_CREDS GIT_USER_NAME" "$(_names "$dump")" \
        "Colliding REF + FILE_REF name: string secret withheld, real path still exported"
    assert_not_contains "$dump" "kagi-secret-value" "Colliding name: secret value nowhere in env"

    # Mutation: drop the /dev/shm/ value guard on FILE_REF names.
    local lib_m="$TEST_TEMP_DIR/lib-mutant.sh" ld_m="$TEST_TEMP_DIR/loader-mutant.sh"
    command sed -e 's|^                /dev/shm/\*) printf|                *) printf|' "$LIB_SRC" >"$lib_m"
    if command cmp -s "$LIB_SRC" "$lib_m"; then
        assert_equals "" "mutation did not apply" "mutation applies"
        return
    fi
    command sed -e "s|/dev/shm/op-secrets-cache|$CACHE_FILE|g" \
        -e "s|/opt/container-runtime/lib/op-secrets-cache.sh|$lib_m|g" "$LOADER_SRC" >"$ld_m"
    dump=$(_probe "$ld_m" login OP_KAGI_API_KEY_FILE_REF="op://Dev/Kagi/file")
    assert_equals "KAGI_API_KEY GCP_CREDS GIT_USER_NAME" "$(_names "$dump")" \
        "Mutant (no /dev/shm guard) is caught: colliding secret promoted"
}

run_test_with_setup test_sandbox_applies "Sandbox rewrites live paths"
run_test_with_setup test_probe_shells_carry_no_secret "Emulated editor probe carries no secret (mutation-checked)"
run_test_with_setup test_opt_in_legacy_export "OP_SECRETS_EXPORT=true restores legacy export"
run_test_with_setup test_direct_env_wins "Direct env wins over the cache"
run_test_with_setup test_foreign_cache_ignored "Foreign-owned cache ignored"
run_test_with_setup test_ref_file_ref_collision_not_promoted "REF/FILE_REF name collision never promotes the secret (mutation-checked)"

generate_report
