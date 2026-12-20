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
# (/opt/container-runtime → this repo). The live /dev/shm cache is never read
# or written. Only OP_*_REF is exercised: OP_*_FILE_REF writes to /dev/shm.

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../../../../framework.sh"
init_test_framework
test_suite "op-cli bashrc op gating (behavioural)"

BASHRC_SRC="$PROJECT_ROOT/lib/features/lib/bashrc/op-cli.sh"
OP_USABLE_SRC="$PROJECT_ROOT/lib/runtime/lib/op-usable.sh"
OP_SECRETS_LIB_SRC="$PROJECT_ROOT/lib/runtime/lib/op-secrets-cache.sh"

setup() {
    TEST_TEMP_DIR="$TEST_SCRATCH_BASE/op-cli-bashrc-$$-$RANDOM"
    command mkdir -p "$TEST_TEMP_DIR/bin" "$TEST_TEMP_DIR/whoami-cache"
    CACHE_FILE="$TEST_TEMP_DIR/op-secrets-cache"
    BASHRC="$TEST_TEMP_DIR/op-cli.sh"
    : >"$TEST_TEMP_DIR/op.calls"
}

teardown() {
    command rm -rf "${TEST_TEMP_DIR:-}" 2>/dev/null || true
}

run_test_with_setup() {
    setup
    run_test "$1" "$2"
    teardown
}

# Copy the bashrc to scratch with its absolute paths sandboxed. Fails (and
# prints why) if either rewrite matched nothing — a renamed line must not
# silently fall through to the live /dev/shm cache.
_sandbox_bashrc() {
    command sed \
        -e "s|^_OP_SECRETS_CACHE=\"/dev/shm/op-secrets-cache\"\$|_OP_SECRETS_CACHE=\"$CACHE_FILE\"|" \
        -e "s|/opt/container-runtime/lib/op-usable.sh|$OP_USABLE_SRC|g" \
        -e "s|/opt/container-runtime/lib/op-secrets-cache.sh|$OP_SECRETS_LIB_SRC|g" \
        -e "s|/dev/shm/\${_file_name}|$TEST_TEMP_DIR/\${_file_name}|g" \
        "$BASHRC_SRC" >"$BASHRC"
    if ! command grep -qF "_OP_SECRETS_CACHE=\"$CACHE_FILE\"" "$BASHRC"; then
        echo "sandbox: cache-path rewrite matched nothing"
        return 1
    fi
    if command grep -qF "/opt/container-runtime" "$BASHRC" ||
        ! command grep -qF ". $OP_USABLE_SRC" "$BASHRC"; then
        echo "sandbox: op-usable.sh rewrite did not apply"
        return 1
    fi
    if ! command grep -qF ". $OP_SECRETS_LIB_SRC" "$BASHRC"; then
        echo "sandbox: op-secrets-cache.sh rewrite did not apply"
        return 1
    fi
    if ! command grep -qF "$TEST_TEMP_DIR/\${_file_name}" "$BASHRC"; then
        echo "sandbox: FILE_REF path rewrite did not apply"
        return 1
    fi
    if command grep -qF "/dev/shm/op-secrets-cache" "$BASHRC"; then
        echo "sandbox: live cache path still referenced"
        return 1
    fi
}

# Stub op: records every call; `whoami` exits $1; `read <ref>` prints secret:<ref>.
_stub_op() {
    {
        printf '#!/bin/bash\n'
        printf 'echo "$*" >>"%s/op.calls"\n' "$TEST_TEMP_DIR"
        printf '[ "$1" = whoami ] && exit %s\n' "$1"
        printf '[ "$1" = read ] && { printf "secret:%%s" "$2"; exit 0; }\n'
        printf 'exit 0\n'
    } >"$TEST_TEMP_DIR/bin/op"
    command chmod +x "$TEST_TEMP_DIR/bin/op"
}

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

# Reset per-run observable state so the same case can re-run on a mutant.
_reset_run() {
    : >"$TEST_TEMP_DIR/op.calls"
    command rm -rf "$CACHE_FILE" "$TEST_TEMP_DIR/whoami-cache"
    command mkdir -p "$TEST_TEMP_DIR/whoami-cache"
}

# Write a mutated copy of the sandboxed bashrc ($2 = sed script) to $1 and
# fail if the mutation changed nothing (a stale anchor would make the
# mutation check pass vacuously).
_mutant() {
    local out="$1" script="$2"
    command sed -e "$script" "$BASHRC" >"$out"
    if command cmp -s "$BASHRC" "$out"; then
        echo "mutation did not apply: $script"
        return 1
    fi
    # A mutant that no longer parses would "differ" for the wrong reason.
    if ! bash -n "$out" 2>/dev/null; then
        echo "mutation broke syntax: $script"
        return 1
    fi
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

run_test_with_setup test_sandbox_rewrites_apply "Sandbox rewrites the cache + op-usable.sh paths"
run_test_with_setup test_cache_hit_never_probes_op "Cache hit → op whoami never called (mutation-checked)"
run_test_with_setup test_no_token_whoami_ok_resolves_and_caches "No token + whoami ok → secrets resolve, cache written (mutation-checked)"
run_test_with_setup test_no_token_whoami_fails_reads_nothing "No token + whoami fails → no op read, no cache (mutation-checked)"
run_test_with_setup test_token_fast_path_skips_whoami "Token fast path → no whoami"
run_test_with_setup test_token_fast_path_without_op_usable "No op-usable.sh: token fast path still opens the gate (mutation-checked)"
run_test_with_setup test_foreign_cache_not_sourced "Cache not owned by the user → not sourced (mutation-checked)"
run_test_with_setup test_cache_hit_exports_only_non_secrets "Cache hit → only non-secret entries exported (#1870, mutation-checked)"
run_test_with_setup test_cache_miss_resolves_without_exporting "Cache miss → secrets resolved into cache, not the shell (#1870, mutation-checked)"
run_test_with_setup test_secret_files_0600_from_creation "Cache + FILE_REF files 0600 from creation under umask 022 (#1903, mutation-checked)"
run_test_with_setup test_file_ref_planted_symlink_not_followed "FILE_REF write never follows a planted symlink (#1903, mutation-checked)"
run_test_with_setup test_file_ref_planted_directory_refused "FILE_REF write refuses a planted directory (#1903, mutation-checked)"

generate_report
