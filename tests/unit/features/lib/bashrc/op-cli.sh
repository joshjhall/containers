#!/usr/bin/env bash
# Behavioural tests for lib/features/lib/bashrc/op-cli.sh op gating (#1719)
#
# #1711 reordered the interactive-shell 1Password path: the secrets cache is
# checked BEFORE the auth gate (a cached shell never pays an `op whoami`), and
# the gate itself (_op_cli_ready) is token-fast-path-else-op_is_usable. These
# tests source the bashrc in a real interactive bash with a recording stub op
# and pin the observable outcome of each path, then prove each assertion
# discriminates by re-running it against a mutated scratch copy.
#
# Sandbox: the bashrc is copied to scratch with its two absolute paths
# rewritten — the cache (/dev/shm/op-secrets-cache → scratch) and op-usable.sh
# (/opt/container-runtime → this repo), plus the FILE_REF files and the
# op-fetch scratch dir (/dev/shm → scratch). The live /dev/shm cache is never
# read or written.

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../../../../framework.sh"
init_test_framework
test_suite "op-cli bashrc op gating (behavioural)"

# Shared sandbox (#1917): BASHRC_SRC & co., setup/teardown,
# run_test_with_setup, _sandbox_bashrc, _stub_op, _reset_run, _mutant.
# shellcheck source=tests/lib/op-cli-bashrc-fixtures.sh
source "$PROJECT_ROOT/tests/lib/op-cli-bashrc-fixtures.sh"

_seed_cache() {
    {
        printf 'export GITHUB_TOKEN=%q\n' "from-cache"
        printf 'export GIT_USER_NAME=%q\n' "Cached User"
        printf 'export GIT_USER_EMAIL=%q\n' "cached@example.com"
    } >"$CACHE_FILE"
    command chmod 600 "$CACHE_FILE"
}

# Source $1 (a bashrc copy) in a clean interactive bash and print a one-line
# verdict: whoami/read call counts, GITHUB_TOKEN as seen by the shell (always
# <unset> by default since #1870 — resolution is proven by cache=token), and
# whether the cache file exists and carries the token. -i forces the synchronous
# interactive path (the non-interactive path backgrounds the work and races).
# BASH_ENV is emptied: /etc/bash_env rebuilds PATH and would bypass the stub.
# Extra NAME=value args go into the child's environment.
_verdict() {
    local bashrc="$1" token whoami reads cache
    shift
    token=$(command env -i BASH_ENV= HOME="$TEST_TEMP_DIR" \
        PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" \
        OP_WHOAMI_CACHE_DIR="$TEST_TEMP_DIR/whoami-cache" \
        CONTAINER_CREDENTIAL_ENV_FILE="$TEST_TEMP_DIR/credential-env" \
        OP_GITHUB_TOKEN_REF="op://Dev/GitHub/token" \
        "$@" \
        bash --norc --noprofile -i -c '. "$1"; printf "%s" "${GITHUB_TOKEN-<unset>}"' \
        _ "$bashrc" </dev/null 2>/dev/null) || true
    whoami=$(command grep -c '^whoami' "$TEST_TEMP_DIR/op.calls" || true)
    reads=$(command grep -c '^read' "$TEST_TEMP_DIR/op.calls" || true)
    if [ -f "$CACHE_FILE" ]; then
        if command grep -q '^export GITHUB_TOKEN=' "$CACHE_FILE"; then
            cache=token
        else
            cache=no-token
        fi
    else
        cache=absent
    fi
    printf 'whoami=%s read=%s token=%s cache=%s' "$whoami" "$reads" "$token" "$cache"
}

# ----------------------------------------------------------------------------
# Case runners: seed state, run a bashrc, print the verdict.
# ----------------------------------------------------------------------------

_case_cache_hit() {
    _reset_run
    _seed_cache
    _verdict "$1"
}

_case_whoami_ok() {
    _reset_run
    _verdict "$1"
}

_case_whoami_fails() {
    _reset_run
    _verdict "$1"
}

_case_token_fast_path() {
    _reset_run
    _verdict "$1" OP_SERVICE_ACCOUNT_TOKEN=sa-token
}

# ----------------------------------------------------------------------------
# Tests
# ----------------------------------------------------------------------------

test_sandbox_rewrites_apply() {
    local msg
    msg=$(_sandbox_bashrc) || {
        assert_equals "" "$msg" "Sandboxed copy of op-cli.sh"
        return
    }
    assert_equals "" "$msg" "Both absolute paths rewritten to scratch/repo"
}

test_cache_hit_never_probes_op() {
    _sandbox_bashrc >/dev/null || {
        assert_equals "" "sandbox failed" "sandbox"
        return
    }
    _stub_op 0
    assert_equals "whoami=0 read=0 token=<unset> cache=token" \
        "$(_case_cache_hit "$BASHRC")" \
        "Cache hit: op never spawned, secret not exported (#1870)"

    # Mutation: gate before the cache check (the pre-#1711 order).
    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant "$m" '/if \[ -f "\$_OP_SECRETS_CACHE" \] && \[ -O/i\    _op_cli_ready || return 0') ||
        {
            assert_equals "" "$err" "mutation applies"
            return
        }
    assert_equals "whoami=1 read=0 token=<unset> cache=token" \
        "$(_case_cache_hit "$m")" \
        "Mutant (gate before cache check) is caught: whoami probed"
}

test_no_token_whoami_ok_resolves_and_caches() {
    _sandbox_bashrc >/dev/null || {
        assert_equals "" "sandbox failed" "sandbox"
        return
    }
    _stub_op 0
    assert_equals "whoami=1 read=1 token=<unset> cache=token" \
        "$(_case_whoami_ok "$BASHRC")" \
        "No token + whoami ok: OP_*_REF resolved into the cache only"
    # The cache holds secrets and is later trusted via -O: it must be private.
    assert_equals "600" "$(command stat -c '%a' "$CACHE_FILE" 2>/dev/null)" \
        "Cache written mode 600"

    # Mutation: gate ignores op_is_usable (token-only, the pre-#1711 gate).
    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant "$m" 's/&& op_is_usable$/\&\& false/') ||
        {
            assert_equals "" "$err" "mutation applies"
            return
        }
    assert_equals "whoami=0 read=0 token=<unset> cache=absent" \
        "$(_case_whoami_ok "$m")" \
        "Mutant (token-only gate) is caught: secret not resolved"
}

test_no_token_whoami_fails_reads_nothing() {
    _sandbox_bashrc >/dev/null || {
        assert_equals "" "sandbox failed" "sandbox"
        return
    }
    _stub_op 1
    local got
    got=$(_case_whoami_fails "$BASHRC")
    assert_equals "read=0 token=<unset> cache=absent" "${got#whoami=* }" \
        "No token + whoami fails: no op read, no secret, no cache"
    assert_not_equals "whoami=0" "${got%% *}" "The gate actually probed whoami"

    # Mutation: gate always passes.
    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant "$m" 's/&& op_is_usable$/|| true/') ||
        {
            assert_equals "" "$err" "mutation applies"
            return
        }
    got=$(_case_whoami_fails "$m")
    assert_equals "read=1 token=<unset> cache=token" "${got#whoami=* }" \
        "Mutant (gate always open) is caught: op read / cache write"
}

test_token_fast_path_skips_whoami() {
    _sandbox_bashrc >/dev/null || {
        assert_equals "" "sandbox failed" "sandbox"
        return
    }
    _stub_op 1
    assert_equals "whoami=0 read=1 token=<unset> cache=token" \
        "$(_case_token_fast_path "$BASHRC")" \
        "Service account token: secrets resolve without an op whoami"
}

# The _op_cli_ready token fast path is only observable when op-usable.sh is
# absent (an image without the runtime lib): op_is_usable has its own token
# fast path, so with it present, deleting the bashrc's is an equivalent mutant.
test_token_fast_path_without_op_usable() {
    _sandbox_bashrc >/dev/null || {
        assert_equals "" "sandbox failed" "sandbox"
        return
    }
    local nolib="$TEST_TEMP_DIR/op-cli-nolib.sh"
    command sed -e "s|$OP_USABLE_SRC|$TEST_TEMP_DIR/absent/op-usable.sh|g" \
        "$BASHRC" >"$nolib"
    BASHRC="$nolib"
    _stub_op 1
    assert_equals "whoami=0 read=1 token=<unset> cache=token" \
        "$(_case_token_fast_path "$BASHRC")" \
        "No op-usable.sh + token: secrets still resolve"
    _reset_run
    assert_equals "whoami=0 read=0 token=<unset> cache=absent" \
        "$(_verdict "$BASHRC")" \
        "No op-usable.sh + no token: gate closed, nothing read"

    # Mutation: drop the token fast path.
    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant "$m" '/\[ -n "\${OP_SERVICE_ACCOUNT_TOKEN:+set}" \] && return 0/d') ||
        {
            assert_equals "" "$err" "mutation applies"
            return
        }
    assert_equals "whoami=0 read=0 token=<unset> cache=absent" \
        "$(_case_token_fast_path "$m")" \
        "Mutant (no token fast path) is caught"
}

# The -O guard keeps a cache another user could have planted from being
# sourced as shell. A symlink to a root-owned file passes -f and fails -O, so
# the shell must fall through to the gate rather than source it. (It also must
# not overwrite it: the write is skipped while the path exists.)
test_foreign_cache_not_sourced() {
    if [ "$(id -u)" = 0 ]; then
        skip_test "running as root: every file passes -O"
        return
    fi
    _sandbox_bashrc >/dev/null || {
        assert_equals "" "sandbox failed" "sandbox"
        return
    }
    _stub_op 0
    local foreign=/etc/passwd
    _case_foreign() {
        _reset_run
        command ln -s "$foreign" "$CACHE_FILE"
        _verdict "$1"
    }
    assert_equals "whoami=1 read=1 token=<unset> cache=no-token" \
        "$(_case_foreign "$BASHRC")" \
        "Cache not owned by the user: ignored, secrets resolved via op"

    # Mutation: drop the ownership check.
    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant "$m" 's/ \&\& \[ -O "\$_OP_SECRETS_CACHE" \]//') ||
        {
            assert_equals "" "$err" "mutation applies"
            return
        }
    # Sourcing the foreign file short-circuits secret loading (read=0); the
    # later git-identity step still probes whoami since it set no identity.
    assert_equals "whoami=1 read=0 token=<unset> cache=no-token" \
        "$(_case_foreign "$m")" \
        "Mutant (no -O check) is caught: foreign cache sourced"
}

# #1870: the shell gets the cache's non-secret entries (git identity, FILE_REF
# paths) but never a resolved OP_*_REF value; OP_SECRETS_EXPORT=true is the
# documented legacy opt-in. Prints "token=<v> git=<v> file=<v>". Pass
# OP_GCP_KEY_FILE_REF only on cache-hit cases: a cache miss would resolve it
# into the live /dev/shm.
_shell_env() {
    local bashrc="$1"
    shift
    command env -i BASH_ENV= HOME="$TEST_TEMP_DIR" \
        PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" \
        OP_WHOAMI_CACHE_DIR="$TEST_TEMP_DIR/whoami-cache" \
        CONTAINER_CREDENTIAL_ENV_FILE="$TEST_TEMP_DIR/credential-env" \
        OP_GITHUB_TOKEN_REF="op://Dev/GitHub/token" \
        "$@" \
        bash --norc --noprofile -i -c '. "$1"; printf "token=%s git=%s file=%s" "${GITHUB_TOKEN-<unset>}" "${GIT_USER_NAME-<unset>}" "${GCP_KEY-<unset>}"' \
        _ "$bashrc" </dev/null 2>/dev/null || true
}

_seed_cache_with_file_ref() {
    _seed_cache
    printf 'export GCP_KEY=%q\n' "/dev/shm/gcp-key.json" >>"$CACHE_FILE"
}

test_cache_hit_exports_only_non_secrets() {
    _sandbox_bashrc >/dev/null || {
        assert_equals "" "sandbox failed" "sandbox"
        return
    }
    _stub_op 0
    _reset_run
    _seed_cache_with_file_ref
    assert_equals "token=<unset> git=Cached User file=/dev/shm/gcp-key.json" \
        "$(_shell_env "$BASHRC" OP_GCP_KEY_FILE_REF=op://Dev/GCP/sa.json)" \
        "Cache hit: git identity + FILE_REF path exported, secret value not"

    _reset_run
    _seed_cache_with_file_ref
    assert_equals "token=from-cache git=Cached User file=/dev/shm/gcp-key.json" \
        "$(_shell_env "$BASHRC" OP_GCP_KEY_FILE_REF=op://Dev/GCP/sa.json OP_SECRETS_EXPORT=true)" \
        "OP_SECRETS_EXPORT=true: legacy export of the resolved secret"

    # Mutation: the shell sources the whole cache again (the pre-#1870 leak).
    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant "$m" 's|^        op_secrets_cache_load "\$_OP_SECRETS_CACHE"$|        . "$_OP_SECRETS_CACHE"|') ||
        {
            assert_equals "" "$err" "mutation applies"
            return
        }
    _reset_run
    _seed_cache_with_file_ref
    assert_equals "token=from-cache git=Cached User file=/dev/shm/gcp-key.json" \
        "$(_shell_env "$m" OP_GCP_KEY_FILE_REF=op://Dev/GCP/sa.json)" \
        "Mutant (source whole cache) is caught: secret exported"
}

test_cache_miss_resolves_without_exporting() {
    _sandbox_bashrc >/dev/null || {
        assert_equals "" "sandbox failed" "sandbox"
        return
    }
    _stub_op 0
    _reset_run
    assert_equals "token=<unset> git=Devcontainer file=<unset>" \
        "$(_shell_env "$BASHRC" OP_SERVICE_ACCOUNT_TOKEN=sa-token)" \
        "Cache miss: resolved in a subshell, only git default reaches the shell"
    assert_equals "1" "$(command grep -c '^export GITHUB_TOKEN=' "$CACHE_FILE" 2>/dev/null || true)" \
        "Cache miss: secret still lands in the 0600 cache for point-of-use readers"

    # Mutation: resolve in the current shell instead of a subshell.
    local m="$TEST_TEMP_DIR/mutant.sh" err
    err=$(_mutant "$m" '/^(\s*$/,/^)$/{s/^(\s*$/{/;s/^)$/}/}') ||
        {
            assert_equals "" "$err" "mutation applies"
            return
        }
    _reset_run
    assert_equals "token=secret:op://Dev/GitHub/token" \
        "$(_shell_env "$m" OP_SERVICE_ACCOUNT_TOKEN=sa-token | command cut -d' ' -f1)" \
        "Mutant (no subshell) is caught: secret exported into the shell"
}

run_test_with_setup test_sandbox_rewrites_apply "Sandbox rewrites the cache + op-usable.sh paths"
run_test_with_setup test_cache_hit_never_probes_op "Cache hit → op whoami never called (mutation-checked)"
run_test_with_setup test_no_token_whoami_ok_resolves_and_caches "No token + whoami ok → secrets resolve, cache written (mutation-checked)"
run_test_with_setup test_no_token_whoami_fails_reads_nothing "No token + whoami fails → no op read, no cache (mutation-checked)"
run_test_with_setup test_token_fast_path_skips_whoami "Token fast path → no whoami"
run_test_with_setup test_token_fast_path_without_op_usable "No op-usable.sh: token fast path still opens the gate (mutation-checked)"
run_test_with_setup test_foreign_cache_not_sourced "Cache not owned by the user → not sourced (mutation-checked)"
run_test_with_setup test_cache_hit_exports_only_non_secrets "Cache hit → only non-secret entries exported (#1870, mutation-checked)"
run_test_with_setup test_cache_miss_resolves_without_exporting "Cache miss → secrets resolved into cache, not the shell (#1870, mutation-checked)"

generate_report
