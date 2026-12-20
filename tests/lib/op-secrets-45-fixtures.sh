#!/usr/bin/env bash
# Shared sandbox fixtures for the 45-op-secrets.sh suites (#1917):
# tests/unit/features/lib/op-cli/45-op-secrets.sh and
# tests/unit/features/lib/op-cli/45-op-secrets-writes.sh.
# Sourced only — it lives outside tests/unit/ so the unit runner does not
# execute it as a suite. Callers source tests/framework.sh first (PROJECT_ROOT).

# Path to script under test
SOURCE_FILE="$PROJECT_ROOT/lib/features/lib/op-cli/45-op-secrets.sh"

# ============================================================================
# Custom setup/teardown: preserves the framework's TEST_TEMP_DIR convention
# but also restores env and PATH modified by the behavioural tests.
# ============================================================================

setup() {
    TEST_TEMP_DIR=$(mktemp -d -t "container-test-XXXXXX")
    export TEST_TEMP_DIR
}

teardown() {
    # Restore env any behavioural test may have set
    unset OP_GITHUB_TOKEN_REF OP_GIT_USER_NAME_REF OP_SERVICE_ACCOUNT_TOKEN \
        OP_SECRET_CACHE_DIR OP_SECRET_CACHE_FALLBACK_DIR OP_SECRET_CACHE_TTL \
        OP_SECRET_CACHE_MAX_CONCURRENT OP_READ_MAX_ATTEMPTS OP_READ_RETRY_DELAY \
        ENV_SECRETS_FILE MOCK_BIN_DIR MOCK_COUNTER TEST_CACHE_DIR \
        TEST_FALLBACK_DIR TEST_SCRIPT TEST_EMPTY_ENV TEST_STDERR
    if [ -n "${_ORIG_PATH+x}" ]; then
        PATH="$_ORIG_PATH"
        unset _ORIG_PATH
    fi
    if [ -n "${_ORIG_HOME+x}" ]; then
        HOME="$_ORIG_HOME"
        unset _ORIG_HOME
    fi
    # Clean up the /dev/shm test dirs (teardown of TEST_TEMP_DIR doesn't reach them)
    if [ -n "${_TEST_SHM_DIRS:-}" ]; then
        local _d
        for _d in $_TEST_SHM_DIRS; do
            [ -d "$_d" ] && command rm -rf "$_d"
        done
        unset _TEST_SHM_DIRS
    fi
    if [ -n "${TEST_TEMP_DIR:-}" ] && [ -d "$TEST_TEMP_DIR" ]; then
        command rm -rf "$TEST_TEMP_DIR"
    fi
    unset TEST_TEMP_DIR
}

# Prepare a sandboxed env for behavioural tests. Writes a mock `op` binary to
# $MOCK_BIN_DIR and a /dev/shm-patched copy of the script under test to
# $TEST_SCRIPT, so running the script never pollutes the host's /dev/shm
# cache file. Each mock `op` invocation appends one line to $MOCK_COUNTER.
#
# Cache dirs are placed on /dev/shm (guaranteed tmpfs) so the script's
# tmpfs-required check passes and the primary cache path is exercised.
# Fallback dir is also explicitly overridden so tests don't collide on the
# default /dev/shm/op-secrets-persistent location.
_prepare_mock_env() {
    local suffix="$$-$RANDOM"
    export TEST_CACHE_DIR="/dev/shm/op-test-cache-${suffix}"
    export TEST_FALLBACK_DIR="/dev/shm/op-test-fallback-${suffix}"
    export MOCK_BIN_DIR="$TEST_TEMP_DIR/bin"
    export MOCK_COUNTER="$TEST_TEMP_DIR/op-calls"
    export TEST_SCRIPT="$TEST_TEMP_DIR/45-op-secrets.sh"
    export TEST_EMPTY_ENV="$TEST_TEMP_DIR/empty.env.secrets"
    export TEST_STDERR="$TEST_TEMP_DIR/stderr"
    mkdir -p "$TEST_CACHE_DIR" "$MOCK_BIN_DIR"
    : >"$MOCK_COUNTER"
    : >"$TEST_EMPTY_ENV"
    # Register /dev/shm dirs for teardown cleanup
    export _TEST_SHM_DIRS="$TEST_CACHE_DIR $TEST_FALLBACK_DIR /dev/shm/op-secrets-persistent"

    # Mock op records each invocation then emits a deterministic value.
    # Note the unquoted heredoc: ${MOCK_COUNTER} expands now; \$* / \$1 / \$2
    # stay literal for evaluation inside the mock.
    command cat >"$MOCK_BIN_DIR/op" <<EOF
#!/bin/bash
echo "\$*" >> "${MOCK_COUNTER}"
if [ "\$1" = "read" ]; then
    printf 'mock-value:%s' "\$2"
    exit 0
fi
exit 1
EOF
    chmod +x "$MOCK_BIN_DIR/op"

    # Patched copy of the script: redirect all /dev/shm writes into TEST_TEMP_DIR
    # so host state (notably /dev/shm/op-secrets-cache) is never overwritten.
    command sed \
        -e "s|/dev/shm/op-fetch|${TEST_TEMP_DIR}/op-fetch|g" \
        -e "s|/dev/shm/op-stderr|${TEST_TEMP_DIR}/op-stderr|g" \
        -e "s|/dev/shm/op-secrets-cache|${TEST_TEMP_DIR}/op-secrets-cache|g" \
        -e "s|/dev/shm/\${_file_name}|${TEST_TEMP_DIR}/\${_file_name}|g" \
        "$SOURCE_FILE" >"$TEST_SCRIPT"
    chmod +x "$TEST_SCRIPT"

    export _ORIG_PATH="$PATH"
    export _ORIG_HOME="$HOME"
    PATH="$MOCK_BIN_DIR:$PATH"
    HOME="$TEST_TEMP_DIR"
    export OP_SERVICE_ACCOUNT_TOKEN="mock-token"
    export OP_SECRET_CACHE_DIR="$TEST_CACHE_DIR"
    export OP_SECRET_CACHE_FALLBACK_DIR="$TEST_FALLBACK_DIR"
    export ENV_SECRETS_FILE="$TEST_EMPTY_ENV"
}

# Run the script under test in a sandboxed env. We use `env -i` with an
# explicit whitelist so the script doesn't inherit the real container's
# OP_*_REF vars, GITHUB_TOKEN, etc. — otherwise the script's
# "target already set → skip" branch makes the mock `op` unreachable.
_run_script_isolated() {
    env -i \
        PATH="${MOCK_BIN_DIR}:/usr/bin:/bin:/usr/local/bin" \
        HOME="${TEST_TEMP_DIR}" \
        OP_SERVICE_ACCOUNT_TOKEN="${OP_SERVICE_ACCOUNT_TOKEN:-}" \
        OP_GITHUB_TOKEN_REF="${OP_GITHUB_TOKEN_REF:-}" \
        OP_GIT_USER_NAME_REF="${OP_GIT_USER_NAME_REF:-}" \
        OP_SECRET_CACHE_DIR="${OP_SECRET_CACHE_DIR:-}" \
        OP_SECRET_CACHE_FALLBACK_DIR="${OP_SECRET_CACHE_FALLBACK_DIR:-}" \
        OP_SECRET_CACHE_TTL="${OP_SECRET_CACHE_TTL:-}" \
        OP_SECRET_CACHE_MAX_CONCURRENT="${OP_SECRET_CACHE_MAX_CONCURRENT:-}" \
        OP_READ_MAX_ATTEMPTS="${OP_READ_MAX_ATTEMPTS:-}" \
        OP_READ_RETRY_DELAY="${OP_READ_RETRY_DELAY:-}" \
        ENV_SECRETS_FILE="${ENV_SECRETS_FILE:-}" \
        OP_USABLE_LIB="$PROJECT_ROOT/lib/runtime/lib/op-usable.sh" \
        CONTAINER_CREDENTIAL_ENV_FILE="${CONTAINER_CREDENTIAL_ENV_FILE:-$TEST_TEMP_DIR/no-credential-env}" \
        OP_USABLE_NEGATIVE_TTL=0 \
        bash "$TEST_SCRIPT"
}

# Count mock op invocations (one line per call).
_mock_call_count() {
    command wc -l <"$MOCK_COUNTER" 2>/dev/null | command tr -d ' '
}

# sha256 hex of a string (matches the script's key derivation).
_ref_hash() {
    printf '%s' "$1" | sha256sum | command awk '{print $1}'
}
