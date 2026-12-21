#!/usr/bin/env bash
# Shared fixtures for the lib/runtime/commands/with-op-secrets and
# lib/runtime/lib/op-secrets-cache.sh test suites (#1870, #1953).
#
# SOURCE-ONLY — this file defines no tests and must never be executed directly.
# It lives under tests/framework/ rather than tests/unit/ because
# run_unit_tests.sh discovers suites with `find tests/unit -name "*.sh"`: a
# fragment anywhere beneath tests/unit would run as a suite with zero tests.
#
# Sourced by:
#   tests/unit/runtime/with-op-secrets.sh  (launcher: resolve, mapping, usage)
#   tests/unit/runtime/op-secrets-cache.sh (library: op_secrets_cache_* hardening)
#
# Source it AFTER framework.sh + init_test_framework — it reads PROJECT_ROOT,
# and setup() reads TEST_SCRATCH_BASE, both established by the framework.
#
# Split out of with-op-secrets.sh in issue #1953; the seam was identified by
# the decomposition dimension of the PR #1949 adversarial review.

# shellcheck disable=SC2034  # LAUNCHER_SRC/_PRINT/_MUT_* are read by the sourcing suites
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

# sed scripts that delete guard lines of _op_secrets_cache_openable (pre-open,
# path) and _op_secrets_cache_trusted (post-open, fd 9) (#1904, #1943).
_MUT_SYMLINK='/\[ ! -L "\$_c" \] || return 1/d'
_MUT_OWNER='/\[ -O "\$_f" \] || return 1/d'
_MUT_MODE='/\[ "\$_mode" = "600" \] || return 1/d'
_MUT_SAMEFILE='/\[ "\$_id" = .* || return 1/d'

# Source the lib in a clean bash and run $1 (a snippet); stdout+rc printed.
_lib() {
    command env -i BASH_ENV= PATH="/usr/bin:/bin" CACHE="$CACHE_FILE" \
        bash -c '. "$1"; '"$1"'; printf "\n[rc=%s]" "$?"' _ "$LIB_SRC" 2>&1
}
