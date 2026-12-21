#!/usr/bin/env bash
# Shared sandbox fixtures for the lib/features/lib/bashrc/op-cli.sh suites
# (#1917): tests/unit/features/lib/bashrc/op-cli.sh (op gating) and
# tests/unit/features/lib/bashrc/op-cli-writes.sh (secret writes).
# Sourced only — it lives outside tests/unit/ so the unit runner does not
# execute it as a suite. Callers source tests/framework.sh first (PROJECT_ROOT,
# TEST_SCRATCH_BASE, run_test).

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
        -e "s|/dev/shm/op-fetch\.|$TEST_TEMP_DIR/op-fetch.|g" \
        -e "s|/dev/shm/op-git\.|$TEST_TEMP_DIR/op-git.|g" \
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
    if ! command grep -qF "$TEST_TEMP_DIR/op-fetch." "$BASHRC"; then
        echo "sandbox: op-fetch dir rewrite did not apply"
        return 1
    fi
    if ! command grep -qF "$TEST_TEMP_DIR/op-git." "$BASHRC"; then
        echo "sandbox: op-git dir rewrite did not apply"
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
