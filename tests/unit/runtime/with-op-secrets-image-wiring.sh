#!/usr/bin/env bash
# Unit tests: with-op-secrets + the op-secrets-cache lib are wired into the image
#
# The behavioural tests (tests/unit/runtime/with-op-secrets.sh) run the
# launcher from the source tree, so they stay green even if the Dockerfile
# stops shipping it. Dropping the launcher's COPY or chmod silently breaks every
# MCP server wrapped by `with-op-secrets` in the built image; moving the cache
# lib away from /opt/container-runtime/lib makes every consumer's `[ -f ]` guard
# skip it, so shells export nothing (issue #1900).
#
# Static, like tests/unit/runtime/workspace-fs-health-cron-entry.sh: reads the
# Dockerfile rather than a built image, so it stays in the no-Docker unit tier.
# Every Dockerfile predicate takes the file to check as $1 so the mutation
# tests can run the SAME predicate against a mktemp scratch copy — the tracked
# Dockerfile is never modified.

set -euo pipefail

# Source test framework
source "$(dirname "${BASH_SOURCE[0]}")/../../framework.sh"

# Initialize test framework
init_test_framework

# Test suite
test_suite "with-op-secrets image wiring"

DOCKERFILE="$PROJECT_ROOT/Dockerfile"
LAUNCHER_DEST="/usr/local/bin/with-op-secrets"
CACHE_LIB_SRC="lib/runtime/lib/op-secrets-cache.sh"
CACHE_LIB_DEST="/opt/container-runtime/lib/op-secrets-cache.sh"

# Scratch dir for mutated Dockerfile copies (outside the repo mount).
SCRATCH=$(/usr/bin/mktemp -d)
trap '/usr/bin/rm -rf "$SCRATCH"' EXIT

# ============================================================================
# Predicates (each takes the Dockerfile path; 0 = wired, 1 = not)
# ============================================================================

# Exactly one COPY of the launcher to its /usr/local/bin destination.
has_launcher_copy() {
    local n
    n=$(command grep -cxF "COPY lib/runtime/commands/with-op-secrets $LAUNCHER_DEST" "$1" || true)
    [ "$n" = "1" ]
}

# Print every `RUN chmod 755 ...` block: the opening line plus its backslash
# continuations, ending at the first line without a trailing `\`.
chmod_blocks() {
    /usr/bin/awk '/^RUN chmod 755 / { inb=1 }
                  inb { print; if ($0 !~ /\\[[:space:]]*$/) inb=0 }' "$1"
}

# The launcher path appears inside a chmod 755 block — scoped to the block,
# because the same path also appears on the COPY line.
has_launcher_chmod() {
    local blocks
    blocks=$(chmod_blocks "$1")
    command grep -qE "(^|[[:space:]])${LAUNCHER_DEST}([[:space:]]|$)" <<<"$blocks"
}

# lib/ lands at /tmp/build-scripts, and /tmp/build-scripts/runtime is copied
# to /opt/container-runtime — so lib/runtime/X ends up at /opt/container-runtime/X.
has_runtime_tree_copy() {
    command grep -qxF "COPY lib /tmp/build-scripts" "$1" &&
        command grep -qE '^RUN cp -r /tmp/build-scripts/runtime /opt/container-runtime( |$)' "$1"
}

# FILE has a line equal to LINE once leading indentation is stripped.
# Fixed-string + whole-line: assert_file_contains is an unanchored regex, so
# the `[` and `.` in these lines would match loosely or not at all.
has_line() {
    # One awk, no pipe: `sed | grep -q` dies of SIGPIPE (141) under pipefail
    # once grep matches early and stops reading.
    WANT="$2" /usr/bin/awk '{ sub(/^[[:space:]]+/, "") }
        $0 == ENVIRON["WANT"] { found=1; exit }
        END { exit !found }' "$1"
}

# Apply a mutation and assert it took. A no-op mutation (sed matched nothing)
# leaves no scratch file, and every predicate returns 1 on a missing file —
# which would read as "caught" without catching anything.
mutant_or_fail() {
    local rc=0
    MUTANT=$(mutate "$1" "$2") || rc=$?
    assert_equals "0" "$rc" "Mutation '$1' applied to a scratch copy"
    [ "$rc" = "0" ]
}

# Run a predicate and echo its exit status (safe under set -e).
rc_of() {
    local rc=0
    "$@" || rc=$?
    echo "$rc"
}

# Copy the Dockerfile to scratch, apply a sed mutation, and prove the copy
# actually changed — a sed that matched nothing must not pass as "caught".
mutate() {
    local name="$1" expr="$2" out="$SCRATCH/$1.Dockerfile"
    /usr/bin/cp "$DOCKERFILE" "$out"
    /usr/bin/sed -i -e "$expr" "$out"
    if /usr/bin/cmp -s "$DOCKERFILE" "$out"; then
        echo "mutation '$name' did not change the Dockerfile" >&2
        return 1
    fi
    echo "$out"
}

# ============================================================================
# Tests: real Dockerfile
# ============================================================================
test_launcher_copied() {
    assert_equals "0" "$(rc_of has_launcher_copy "$DOCKERFILE")" \
        "Dockerfile COPYs with-op-secrets to $LAUNCHER_DEST exactly once"
}

test_launcher_chmodded() {
    assert_equals "0" "$(rc_of has_launcher_chmod "$DOCKERFILE")" \
        "Dockerfile chmod 755 block covers $LAUNCHER_DEST"
}

test_runtime_tree_copied() {
    assert_equals "0" "$(rc_of has_runtime_tree_copy "$DOCKERFILE")" \
        "lib/runtime is copied to /opt/container-runtime"
}

test_cache_lib_under_runtime_dir() {
    # Under the copy chain above, this source path is what lands at
    # $CACHE_LIB_DEST.
    assert_file_exists "$PROJECT_ROOT/$CACHE_LIB_SRC" \
        "op-secrets-cache.sh sits under lib/runtime/lib/"
    assert_equals "$CACHE_LIB_DEST" "/opt/container-runtime/${CACHE_LIB_SRC#lib/runtime/}" \
        "Source path maps to the consumers' install path"
}

test_consumers_point_at_installed_lib() {
    # The launcher's default lib path.
    local launcher="$PROJECT_ROOT/lib/runtime/commands/with-op-secrets"
    assert_equals "0" "$(rc_of has_line "$launcher" "_lib=\"\${OP_SECRETS_CACHE_LIB:-$CACHE_LIB_DEST}\"")" \
        "Launcher defaults OP_SECRETS_CACHE_LIB to $CACHE_LIB_DEST"

    # The bashrc loaders: a `[ -f ]` guard and a `.` of the same path.
    local loader
    for loader in op-secrets-cache.sh op-cli.sh; do
        loader="$PROJECT_ROOT/lib/features/lib/bashrc/$loader"
        assert_equals "0" "$(rc_of has_line "$loader" "if [ -f $CACHE_LIB_DEST ]; then")" \
            "$(basename "$loader") guards on $CACHE_LIB_DEST"
        assert_equals "0" "$(rc_of has_line "$loader" ". $CACHE_LIB_DEST")" \
            "$(basename "$loader") sources $CACHE_LIB_DEST"
    done
}

# ============================================================================
# Mutation tests: the predicates catch the regressions on scratch copies
# ============================================================================
test_mutant_no_copy_caught() {
    mutant_or_fail no-copy '\#^COPY lib/runtime/commands/with-op-secrets #d' || return 0
    local df="$MUTANT"
    assert_equals "1" "$(rc_of has_launcher_copy "$df")" \
        "Mutant (COPY line dropped) is caught"
}

test_mutant_no_chmod_caught() {
    # Drop only the chmod-block continuation line naming the launcher; the
    # COPY line stays, so a whole-file grep would wrongly still pass.
    mutant_or_fail no-chmod '\#^    /usr/local/bin/with-op-secrets \\$#d' || return 0
    local df="$MUTANT"
    assert_equals "0" "$(rc_of has_launcher_copy "$df")" \
        "Mutant (chmod dropped) still has the COPY line"
    assert_equals "1" "$(rc_of has_launcher_chmod "$df")" \
        "Mutant (chmod dropped) is caught despite the COPY line"
}

test_mutant_runtime_dir_moved_caught() {
    mutant_or_fail runtime-moved 's#^RUN cp -r /tmp/build-scripts/runtime /opt/container-runtime#RUN cp -r /tmp/build-scripts/runtime /opt/runtime-moved#' || return 0
    local df="$MUTANT"
    assert_equals "1" "$(rc_of has_runtime_tree_copy "$df")" \
        "Mutant (runtime tree copied elsewhere) is caught"
}

# Run tests
run_test test_launcher_copied "with-op-secrets COPY present"
run_test test_launcher_chmodded "with-op-secrets chmod 755 present"
run_test test_runtime_tree_copied "lib/runtime copied to /opt/container-runtime"
run_test test_cache_lib_under_runtime_dir "op-secrets-cache.sh under the copied runtime dir"
run_test test_consumers_point_at_installed_lib "Launcher + bashrc loaders use the installed lib path"
run_test test_mutant_no_copy_caught "Mutation: dropped COPY is caught"
run_test test_mutant_no_chmod_caught "Mutation: dropped chmod is caught"
run_test test_mutant_runtime_dir_moved_caught "Mutation: moved runtime dir is caught"

# Generate test report
generate_report
