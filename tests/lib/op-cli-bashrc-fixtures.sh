#!/usr/bin/env bash
# Shared sandbox fixtures for the lib/features/lib/bashrc/op-cli.sh suites
# (#1917): tests/unit/features/lib/bashrc/op-cli.sh (op gating),
# op-cli-writes.sh (secret writes) and op-cli-signals.sh (signal/trap cleanup,
# split #1983), all under tests/unit/features/lib/bashrc/.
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

# ----------------------------------------------------------------------------
# Write-run harness shared by op-cli-writes.sh and op-cli-signals.sh (#1917,
# split #1983). Callers also run _sandbox_bashrc first via _sandbox_and_stub.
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
