#!/usr/bin/env bash
# Unit tests for the pre-push network-test skip wiring (issue #615).
#
# Background: the lefthook pre-push hook runs tests/run_changed_tests.sh. When a
# foundational file (tests/framework.sh, tests/framework/*, Dockerfile) changes,
# that runner maps to ALL and execs the whole unit suite — which includes
# tests/unit/bin/check-versions.sh, a test that invokes the real
# bin/check-versions.sh and curls api.github.com once per tracked tool. Under
# concurrent golems those calls serialize and a git push stalls for minutes.
#
# The fix: run_changed_tests.sh exports SKIP_NETWORK_TESTS=1, and live-network
# tests skip via the network_tests_disabled helper. CI is unaffected because it
# invokes run_unit_tests.sh directly (the flag stays unset there). These tests
# lock that wiring in so a future edit can't silently restore the live calls to
# the push gate.

set -euo pipefail

# Source test framework
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../framework.sh"

init_test_framework

test_suite "Pre-push network-test skip wiring (#615)"

# RUNNER and the _load_* extractors, shared with the evidence sibling suite.
# shellcheck source=tests/lib/run-changed-tests-loaders.sh
source "$PROJECT_ROOT/tests/lib/run-changed-tests-loaders.sh"

# Byte-order collation for every `| command sort` pin below (#1992): the
# expected literals are C order ("-" before "."), which a UTF-8 locale such as
# en_US.UTF-8 reorders (keyring-swap.sh before keyring-swap-signals.sh).
export LC_ALL=C

FRAMEWORK="$PROJECT_ROOT/tests/framework.sh"
CHECK_VERSIONS_TEST="$PROJECT_ROOT/tests/unit/bin/check-versions.sh"
VERSION_RESOLUTION_TEST="$PROJECT_ROOT/tests/unit/base/version-resolution.sh"

# The runner is what the pre-push hook invokes; it must set the flag so the ALL
# path and per-file invocations both skip network tests.
test_runner_exports_flag() {
    if command grep -qE '^[[:space:]]*export SKIP_NETWORK_TESTS=' "$RUNNER"; then
        pass_test "run_changed_tests.sh exports SKIP_NETWORK_TESTS"
    else
        fail_test "run_changed_tests.sh must export SKIP_NETWORK_TESTS (pre-push gate)"
    fi
}

# The helper is the single consultation point; it must be defined and exported
# so subprocess test files inherit it.
test_framework_defines_helper() {
    assert_contains "$(/usr/bin/cat "$FRAMEWORK")" "network_tests_disabled()" \
        "framework.sh defines network_tests_disabled"
}

test_framework_exports_helper() {
    if command grep -qE '^export -f .*network_tests_disabled' "$FRAMEWORK"; then
        pass_test "framework.sh exports network_tests_disabled"
    else
        fail_test "framework.sh must export -f network_tests_disabled (subprocess inheritance)"
    fi
}

test_helper_keys_on_env() {
    assert_contains "$(/usr/bin/cat "$FRAMEWORK")" 'SKIP_NETWORK_TESTS:-' \
        "network_tests_disabled keys on the SKIP_NETWORK_TESTS env var"
}

# The named culprit: each live-script test must be guarded by name. Asserting on
# the specific function bodies (rather than a count threshold) means a newly
# added unguarded network test is caught, not masked by the existing guards.
test_check_versions_guards_live_tests() {
    local func=test_json_output_valid block
    # The guard must appear within ~6 lines of the function header.
    block=$(command grep -A6 "^${func}()" "$CHECK_VERSIONS_TEST" || true)
    if command grep -q "network_tests_disabled" <<<"$block"; then
        pass_test "check-versions.sh guards $func with network_tests_disabled"
    else
        fail_test "check-versions.sh must guard $func with network_tests_disabled"
    fi
}

# These two run offline against an empty scratch tree (#1269), so they carry no
# network guard. Pin that instead: the body must go through the scratch runner
# and must never invoke the live script, which would reach the network unguarded.
test_check_versions_offline_tests_stay_offline() {
    # Collect every violation and emit ONE verdict: a pass_test for a later
    # function would otherwise mask an earlier fail_test in run_test's accounting.
    local func body problems=""
    for func in test_missing_env_file test_json_output_format; do
        body=$(command awk -v f="^${func}\\\\(\\\\)" '$0 ~ f {p=1} p {print} p && /^}/ {exit}' "$CHECK_VERSIONS_TEST")
        if [ -z "$body" ]; then
            problems+=" check-versions.sh must define $func;"
        elif ! command grep -q "run_check_versions_scratch" <<<"$body"; then
            problems+=" $func must run through run_check_versions_scratch (offline);"
        # Any spelling of the script path ($PROJECT_ROOT/..., a variable, a
        # ../ detour) bypasses the scratch tree, so forbid the filename itself.
        elif command grep -q 'check-versions\.sh' <<<"$body"; then
            problems+=" $func must not invoke the live script unguarded;"
        fi
    done
    if [ -n "$problems" ]; then
        fail_test "${problems# }"
    else
        pass_test "offline check-versions tests run via run_check_versions_scratch"
    fi
}

# version-resolution.sh routes ~18 network tests through check_network; that
# helper must honor the flag too.
test_version_resolution_honors_flag() {
    assert_contains "$(/usr/bin/cat "$VERSION_RESOLUTION_TEST")" "network_tests_disabled" \
        "version-resolution.sh check_network honors the skip flag"
}

# Behavioral checks of the already-sourced helper. We toggle SKIP_NETWORK_TESTS
# in-process (save/restore) rather than spawning `bash -c "source ...; ..."` —
# inside `bash -c` BASH_SOURCE[0] is empty, so framework.sh's TESTS_DIR would
# resolve to the cwd and the helper would never load. One assertion per test so
# run_test's per-test PASS/FAIL accounting stays correct.
test_helper_enabled() {
    local saved="${SKIP_NETWORK_TESTS:-}"
    SKIP_NETWORK_TESTS=1
    if network_tests_disabled; then
        pass_test "network_tests_disabled true when SKIP_NETWORK_TESTS=1"
    else
        fail_test "network_tests_disabled should be true when SKIP_NETWORK_TESTS=1"
    fi
    SKIP_NETWORK_TESTS="$saved"
}

test_helper_dev_override() {
    local saved="${SKIP_NETWORK_TESTS:-}"
    SKIP_NETWORK_TESTS=0
    if network_tests_disabled; then
        fail_test "network_tests_disabled should be false when SKIP_NETWORK_TESTS=0"
    else
        pass_test "network_tests_disabled false when SKIP_NETWORK_TESTS=0"
    fi
    SKIP_NETWORK_TESTS="$saved"
}

# The unset case is the CI path (run_unit_tests.sh leaves the flag unset and
# must run the full network matrix). Guard against a regression that treats
# "unset" as "disabled".
test_helper_ci_path_unset() {
    local saved="${SKIP_NETWORK_TESTS:-}"
    unset SKIP_NETWORK_TESTS
    if network_tests_disabled; then
        fail_test "network_tests_disabled should be false when unset (CI path)"
    else
        pass_test "network_tests_disabled false when SKIP_NETWORK_TESTS unset (CI path)"
    fi
    [ -n "$saved" ] && export SKIP_NETWORK_TESTS="$saved"
    return 0
}

# ============================================================================
# Runtime-script test mapping (issue #832)
# ============================================================================
# The lib/runtime arm of map_to_test used to match on the bare basename, so
# lib/runtime/42-workspace-fs-health.sh resolved to
# tests/unit/runtime/42-workspace-fs-health.sh — a path that has never existed.
# The arm emitted nothing and the runner treated that as "no tests needed", so a
# changed runtime script ran no tests at push time with no error to notice.
# Splitting a suite into siblings (#832) made a second failure mode reachable:
# emitting only the first glob match would silently narrow coverage.
#
# These call map_to_test directly rather than grepping the runner's source, so
# they assert what it RESOLVES, not how it is spelled.

test_runtime_mapping_strips_order_prefix() {
    local out
    if ! _load_map_to_test; then
        fail_test "could not extract map_to_test from $RUNNER"
        return 0
    fi

    out=$(map_to_test "lib/runtime/42-workspace-fs-health.sh")
    assert_contains "$out" "tests/unit/runtime/workspace-fs-health.sh" \
        "NN- prefixed runtime script must map to its unprefixed suite"
}

test_runtime_mapping_emits_all_siblings() {
    local out count
    if ! _load_map_to_test; then
        fail_test "could not extract map_to_test from $RUNNER"
        return 0
    fi

    out=$(map_to_test "lib/runtime/42-workspace-fs-health.sh")

    # Pin every known sibling by NAME, not a loose count. A bare `count > 1`
    # would stay green if the glob silently dropped one of them, which is
    # the same "coverage narrows and nobody notices" failure this arm exists to
    # prevent. Eleven suites cover this script today: the split pair (#832), the
    # pre-existing cron-entry suite, the worktree suite (#882), the xattr
    # ELOOP diagnostic suite (#980), the PROJECT_ROOT scope suite (#917), the
    # stale index.lock diagnostic suite (#1086), the fragment-loading
    # suite (#1090), the signing suite (#1794), the git-dir pinning suite
    # (#922), and the trust-gate refusal-report suite (#1934).
    assert_contains "$out" "workspace-fs-health.sh" \
        "the exact-match suite must be included"
    assert_contains "$out" "workspace-fs-health-submodules.sh" \
        "split sibling suite must be included, not just the first glob match"
    assert_contains "$out" "workspace-fs-health-cron-entry.sh" \
        "pre-existing cron-entry sibling must be included"
    assert_contains "$out" "workspace-fs-health-worktrees.sh" \
        "linked-worktree sibling suite must be included (#882)"
    assert_contains "$out" "workspace-fs-health-xattr.sh" \
        "xattr ELOOP diagnostic sibling suite must be included (#980)"
    assert_contains "$out" "workspace-fs-health-scope.sh" \
        "PROJECT_ROOT scope sibling suite must be included (#917)"
    assert_contains "$out" "workspace-fs-health-index-lock.sh" \
        "stale index.lock diagnostic sibling suite must be included (#1086)"
    assert_contains "$out" "workspace-fs-health-fragment.sh" \
        "fragment-loading sibling suite must be included (#1090)"
    assert_contains "$out" "workspace-fs-health-signing.sh" \
        "fixture signing-override sibling suite must be included (#1794)"
    assert_contains "$out" "workspace-fs-health-pinning.sh" \
        "git-dir pinning sibling suite must be included (#922)"
    assert_contains "$out" "workspace-fs-health-git-dir-spelling.sh" \
        "git-dir spelling sibling suite must be included (#1969)"
    assert_contains "$out" "workspace-fs-health-refusal-report.sh" \
        "trust-gate refusal-report sibling suite must be included (#1934)"
    assert_contains "$out" "workspace-fs-health-worktree-pointers.sh" \
        "child-pointer sibling suite must be included (#1955)"
    assert_contains "$out" "workspace-fs-health-project-root.sh" \
        "PROJECT_ROOT validation sibling suite must be included (#1955)"
    assert_contains "$out" "workspace-fs-health-bidi-names.sh" \
        "bidi-name escaping sibling suite must be included (#1959)"

    # Every emitted path must be a real file — a stale glob would otherwise
    # feed a nonexistent path to the runner.
    count=0
    while IFS= read -r path; do
        [ -n "$path" ] || continue
        count=$((count + 1))
        assert_file_exists "$path" "mapped test path must exist: $path"
    done <<<"$out"

    assert_equals "15" "$count" \
        "exactly the fifteen known workspace-fs-health suites must be mapped"
}

test_runtime_mapping_keeps_prefixed_suites() {
    local out
    if ! _load_map_to_test; then
        fail_test "could not extract map_to_test from $RUNNER"
        return 0
    fi

    # The test files are INCONSISTENT about keeping the NN- prefix, so both
    # spellings must resolve. These two keep theirs; workspace-fs-health drops
    # it. A stripped-only lookup silently breaks these.
    out=$(map_to_test "lib/runtime/05-cleanup-init-env.sh")
    assert_contains "$out" "tests/unit/runtime/05-cleanup-init-env.sh" \
        "a runtime suite that KEEPS its NN- prefix must still be found"

    out=$(map_to_test "lib/runtime/60-setup-git.sh")
    assert_contains "$out" "tests/unit/runtime/60-setup-git.sh" \
        "60-setup-git.sh must map to its OWN suite, not the stripped-name one"
}

test_commands_mapping_emits_siblings() {
    local out count
    if ! _load_map_to_test; then
        fail_test "could not extract map_to_test from $RUNNER"
        return 0
    fi

    # #1733 split the setup-git suite; the commands arm used to emit only the
    # exact <name>.sh, so the push gate silently skipped the sibling.
    out=$(map_to_test "lib/runtime/commands/setup-git")
    assert_contains "$out" "tests/unit/runtime/setup-git.sh" \
        "commands/setup-git must map to its exact-match suite"
    assert_contains "$out" "tests/unit/runtime/setup-git-identity.sh" \
        "commands/setup-git must also map to its split sibling (#1733)"

    count=0
    while IFS= read -r path; do
        [ -n "$path" ] || continue
        count=$((count + 1))
        assert_file_exists "$path" "mapped test path must exist: $path"
    done <<<"$out"
    assert_equals "2" "$count" \
        "exactly the two setup-git command suites must be mapped"
}

test_commands_mapping_without_siblings_succeeds() {
    local out rc root
    if ! _load_map_to_test; then
        fail_test "could not extract map_to_test from $RUNNER"
        return 0
    fi

    # A command with NO split sibling leaves the glob unmatched. The arm must
    # still return 0: the runner calls `result=$(map_to_test ...)` under
    # set -e, so a leaked status 1 aborts the whole push gate (#1733 review).
    # Sandboxed so a future real foo-*.sh split cannot make the glob match and
    # quietly stop exercising the unmatched path.
    root=$(/usr/bin/mktemp -d)
    command mkdir -p "$root/tests/unit/runtime"
    : >"$root/tests/unit/runtime/foo.sh"

    rc=0
    out=$(PROJECT_ROOT="$root" TESTS_DIR="$root/tests" \
        map_to_test "lib/runtime/commands/foo") || rc=$?
    assert_equals "0" "$rc" "map_to_test must return 0 for a command with no siblings"
    assert_equals "$root/tests/unit/runtime/foo.sh" "$out" \
        "a command with no siblings maps to exactly its own suite"

    # Neither an exact suite nor a sibling (today: _source-env-secrets and
    # friends): both tests in the arm fail, and it must still return 0 empty.
    rc=0
    out=$(PROJECT_ROOT="$root" TESTS_DIR="$root/tests" \
        map_to_test "lib/runtime/commands/bar") || rc=$?
    assert_equals "0" "$rc" "map_to_test must return 0 for a command with no suite at all"
    assert_equals "" "$out" "a command with no suite at all maps to nothing"

    # Sibling only (a split that renamed the original away): the glob must
    # still run when the exact check misses, not be nested inside it.
    : >"$root/tests/unit/runtime/baz-split.sh"
    rc=0
    out=$(PROJECT_ROOT="$root" TESTS_DIR="$root/tests" \
        map_to_test "lib/runtime/commands/baz") || rc=$?
    assert_equals "0" "$rc" "map_to_test must return 0 for a sibling-only command"
    assert_equals "$root/tests/unit/runtime/baz-split.sh" "$out" \
        "a sibling-only command maps to exactly its sibling suite"

    /usr/bin/rm -rf "$root"
}

test_runtime_mapping_no_duplicate_paths() {
    local out uniq_count total_count
    if ! _load_map_to_test; then
        fail_test "could not extract map_to_test from $RUNNER"
        return 0
    fi

    # An unprefixed script makes the prefixed and stripped passes identical, so
    # without dedup every path would be emitted twice and run twice.
    out=$(map_to_test "lib/runtime/audit-logger.sh")
    total_count=$(command printf '%s\n' "$out" | command grep -c . || true)
    uniq_count=$(command printf '%s\n' "$out" | command grep . | command sort -u | command wc -l)

    assert_equals "$total_count" "$uniq_count" \
        "map_to_test must not emit the same test path twice"
}

test_runtime_mapping_unmatched_is_silent() {
    local out
    if ! _load_map_to_test; then
        fail_test "could not extract map_to_test from $RUNNER"
        return 0
    fi

    # A runtime script with no suite must emit nothing rather than a bogus path.
    out=$(map_to_test "lib/runtime/99-no-such-runtime-script.sh")
    assert_empty "$out" "an uncovered runtime script must map to no test path"
}

# A fragment sourced by 42-workspace-fs-health.sh (#1090) has no suite named
# after it, so the basename arm would map it to nothing. It must map to exactly
# the script's own suite set — the moved checks ARE that script's coverage.
test_runtime_lib_fragment_maps_to_script_suites() {
    local out expected
    if ! _load_map_to_test; then
        fail_test "could not extract map_to_test from $RUNNER"
        return 0
    fi

    local frag
    expected=$(map_to_test "lib/runtime/42-workspace-fs-health.sh" | command sort)
    for frag in repo-tree worktrees discovery; do
        out=$(map_to_test "lib/runtime/lib/workspace-fs-health-${frag}.sh" | command sort)
        assert_not_empty "$out" "fs-health fragment ${frag} must map to at least one suite"
        assert_equals "$expected" "$out" \
            "fs-health fragment ${frag} must map to exactly the script's suites (#1090, #1918)"
    done

    # Other runtime libs keep their basename mapping.
    out=$(map_to_test "lib/runtime/lib/setup-bindfs.sh")
    assert_not_contains "$out" "workspace-fs-health" \
        "an unrelated runtime lib must not pick up the fs-health suites"
}

# The op_secrets_cache_* hardening tests were split into a suite named after
# the library (#1953), and the with-op-secrets launcher suite also exercises
# the lib's -O owner guard through OP_SECRETS_CACHE_LIB (#1981). An edit to the
# lib must run both at push time. The expected set is spelled out literally,
# not derived from map_to_test, so a broken delegate cannot agree with itself.
test_op_secrets_cache_lib_maps_to_lib_and_launcher_suites() {
    local out expected
    if ! _load_map_to_test; then
        fail_test "could not extract map_to_test from $RUNNER"
        return 0
    fi

    out=$(map_to_test "lib/runtime/lib/op-secrets-cache.sh" | command sort)
    assert_contains "$out" "$TESTS_DIR/unit/runtime/op-secrets-cache.sh" \
        "op-secrets-cache.sh must map to its library suite (#1953)"
    assert_contains "$out" "$TESTS_DIR/unit/runtime/with-op-secrets.sh" \
        "op-secrets-cache.sh must map to the with-op-secrets launcher suite (#1981)"

    expected=$(printf '%s\n' \
        "$TESTS_DIR/unit/runtime/op-secrets-cache.sh" \
        "$TESTS_DIR/unit/runtime/with-op-secrets-image-wiring.sh" \
        "$TESTS_DIR/unit/runtime/with-op-secrets.sh" | command sort)
    assert_equals "$expected" "$out" \
        "op-secrets-cache.sh must map to exactly the library + launcher suites (#1981)"
}

# The bin arm fans out to <stem>-*.sh siblings for the same reason the runtime
# arm does: check-versions.sh was split (#1024), and a changed
# bin/check-versions.sh must still run the moved checker-mock suite at push time.
test_bin_mapping_emits_all_siblings() {
    local out
    if ! _load_map_to_test; then
        fail_test "could not extract map_to_test from $RUNNER"
        return 0
    fi

    # The exact set, not a count: a count of 2 passes if a sibling is swapped
    # for some other existing suite or duplicated in place of one.
    out=$(map_to_test "bin/check-versions.sh" | command sort)
    assert_equals "$TESTS_DIR/unit/bin/check-versions-checkers.sh
$TESTS_DIR/unit/bin/check-versions.sh" "$out" \
        "exactly the exact-match suite and its split sibling must be mapped (#1024)"

    out=$(map_to_test "bin/enforce-command-prefix.sh" | command sort)
    assert_equals "$TESTS_DIR/unit/bin/enforce-command-prefix-write.sh
$TESTS_DIR/unit/bin/enforce-command-prefix.sh" "$out" \
        "the rewrite-rule suite and its write-path sibling must both be mapped (#1490)"

    out=$(map_to_test "bin/lib/keyring-swap.sh" | command sort)
    assert_equals "$TESTS_DIR/unit/bin/lib/keyring-swap-signals.sh
$TESTS_DIR/unit/bin/lib/keyring-swap.sh" "$out" \
        "the swap suite and its INT/TERM-trap sibling must both be mapped (#1493)"

    out=$(map_to_test "bin/update-versions.sh" | command sort)
    assert_equals "$TESTS_DIR/unit/bin/update-versions-luggage-catalog.sh
$TESTS_DIR/unit/bin/update-versions.sh" "$out" \
        "the updater suite and its luggage catalog-failure sibling must both be mapped (#1512)"
}

# The runner's own collection loop, not just map_to_test. #832's sibling fanout
# was pinned only at the map_to_test level, while the loop that consumed it
# joined a multi-path result with `| xargs` into one non-file key that the -f
# filter then dropped — so a split suite ran NOTHING at push time, and no test
# noticed. Drive the loop with a changed bin script and a changed runtime
# script and require every emitted line to be one real suite.
test_collection_keeps_each_sibling_suite() {
    local out
    if ! _load_map_changed_files; then
        fail_test "could not extract map_changed_files from $RUNNER"
        return 0
    fi

    # The exact sorted set, each on its own line: a joined line (the xargs bug),
    # a dropped sibling, a duplicate, or a substituted suite all change it.
    out=$(command printf '%s\n' bin/check-versions.sh \
        lib/runtime/42-workspace-fs-health.sh | map_changed_files | command sort)
    assert_equals "$TESTS_DIR/unit/bin/check-versions-checkers.sh
$TESTS_DIR/unit/bin/check-versions.sh
$TESTS_DIR/unit/runtime/workspace-fs-health-bidi-names.sh
$TESTS_DIR/unit/runtime/workspace-fs-health-cron-entry.sh
$TESTS_DIR/unit/runtime/workspace-fs-health-fragment.sh
$TESTS_DIR/unit/runtime/workspace-fs-health-git-dir-spelling.sh
$TESTS_DIR/unit/runtime/workspace-fs-health-index-lock.sh
$TESTS_DIR/unit/runtime/workspace-fs-health-pinning.sh
$TESTS_DIR/unit/runtime/workspace-fs-health-project-root.sh
$TESTS_DIR/unit/runtime/workspace-fs-health-refusal-report.sh
$TESTS_DIR/unit/runtime/workspace-fs-health-scope.sh
$TESTS_DIR/unit/runtime/workspace-fs-health-signing.sh
$TESTS_DIR/unit/runtime/workspace-fs-health-submodules.sh
$TESTS_DIR/unit/runtime/workspace-fs-health-worktree-pointers.sh
$TESTS_DIR/unit/runtime/workspace-fs-health-worktrees.sh
$TESTS_DIR/unit/runtime/workspace-fs-health-xattr.sh
$TESTS_DIR/unit/runtime/workspace-fs-health.sh" "$out" \
        "every sibling suite of both changed scripts, each once, must be collected"
}

# A bin script with no suite must collect nothing — neither a bogus exact path
# nor a stray glob match (an unmatched `<stem>-*.sh` glob stays literal, so the
# -f guard in the bin arm is what keeps it out).
test_bin_unmatched_collects_nothing() {
    local out
    if ! _load_map_changed_files; then
        fail_test "could not extract map_changed_files from $RUNNER"
        return 0
    fi

    out=$(map_to_test "bin/no-such-tool-1024.sh")
    assert_empty "$out" "an uncovered bin script must map to no test path"

    out=$(command printf '%s\n' bin/no-such-tool-1024.sh | map_changed_files)
    assert_empty "$out" "an uncovered bin script must collect no test path"
}

test_collection_stops_at_all() {
    local out
    if ! _load_map_changed_files; then
        fail_test "could not extract map_changed_files from $RUNNER"
        return 0
    fi

    # Foundational file FIRST, a mappable one after: collection must stop at
    # ALL. With ALL last, removing the early return would still leave ALL as
    # the final line and the test would prove nothing.
    out=$(command printf '%s\n' tests/framework.sh bin/check-versions.sh | map_changed_files)
    assert_equals "ALL" "$out" \
        "a foundational file must end the collection with ALL and nothing after"
}

# ============================================================================
# bin sibling ownership + nested paths, and the main-block collection (#1031)
# ============================================================================

# Build a throwaway tree: bin/check.sh and bin/check-versions.sh, with
# check.sh's own split suite (check-foo.sh, no bin/check-foo.sh) beside
# check-versions' two suites. Prints the root.
_make_bin_fixture() {
    local root
    root=$(/usr/bin/mktemp -d)
    /usr/bin/mkdir -p "$root/bin" "$root/tests/unit/bin"
    /usr/bin/touch "$root/bin/check.sh" "$root/bin/check-versions.sh" \
        "$root/tests/unit/bin/check.sh" \
        "$root/tests/unit/bin/check-foo.sh" \
        "$root/tests/unit/bin/check-versions.sh" \
        "$root/tests/unit/bin/check-versions-checkers.sh"
    command echo "$root"
}

# A stem that is a prefix of another bin script's stem must not collect that
# script's suites: check-versions.sh and check-versions-checkers.sh belong to
# bin/check-versions.sh, the longer matching stem.
test_bin_sibling_skips_longer_owned_suite() {
    local root out
    if ! _load_map_to_test; then
        fail_test "could not extract map_to_test from $RUNNER"
        return 0
    fi
    root=$(_make_bin_fixture)

    out=$(PROJECT_ROOT="$root" TESTS_DIR="$root/tests" map_to_test "bin/check.sh" | command sort)
    assert_equals "$root/tests/unit/bin/check-foo.sh
$root/tests/unit/bin/check.sh" "$out" \
        "bin/check.sh must keep its own split suite and skip check-versions*"

    out=$(PROJECT_ROOT="$root" TESTS_DIR="$root/tests" map_to_test "bin/check-versions.sh" | command sort)
    assert_equals "$root/tests/unit/bin/check-versions-checkers.sh
$root/tests/unit/bin/check-versions.sh" "$out" \
        "bin/check-versions.sh must still own both of its suites"

    /usr/bin/rm -rf "$root"
}

# Ownership must be decided by the LONGEST stem, checked at every `-` boundary,
# not just the first trim: with bin/check-versions-checkers.sh present, the
# check-versions-checkers-x.sh suite belongs to it, and the
# check-versions-checkers.sh suite becomes its exact match rather than a
# sibling of bin/check-versions.sh.
test_bin_sibling_owner_is_longest_stem() {
    local root out
    if ! _load_map_to_test; then
        fail_test "could not extract map_to_test from $RUNNER"
        return 0
    fi
    root=$(_make_bin_fixture)
    /usr/bin/touch "$root/bin/check-versions-checkers.sh" \
        "$root/tests/unit/bin/check-versions-checkers-x.sh"

    out=$(PROJECT_ROOT="$root" TESTS_DIR="$root/tests" map_to_test "bin/check-versions.sh")
    assert_equals "$root/tests/unit/bin/check-versions.sh" "$out" \
        "bin/check-versions.sh must yield both deeper suites to bin/check-versions-checkers.sh"

    out=$(PROJECT_ROOT="$root" TESTS_DIR="$root/tests" map_to_test "bin/check.sh" | command sort)
    assert_equals "$root/tests/unit/bin/check-foo.sh
$root/tests/unit/bin/check.sh" "$out" \
        "bin/check.sh must skip a suite owned two stems deeper"

    out=$(PROJECT_ROOT="$root" TESTS_DIR="$root/tests" map_to_test "bin/check-versions-checkers.sh" | command sort)
    assert_equals "$root/tests/unit/bin/check-versions-checkers-x.sh
$root/tests/unit/bin/check-versions-checkers.sh" "$out" \
        "the longest stem must collect its own exact suite and sibling"

    /usr/bin/rm -rf "$root"
}

# A case `*` matches `/`, so bin/lib/x.sh reaches the bin arm. It must map by
# its path under bin/, not its basename (which would look in tests/unit/bin/).
test_bin_nested_maps_by_relative_path() {
    local out
    if ! _load_map_to_test; then
        fail_test "could not extract map_to_test from $RUNNER"
        return 0
    fi

    out=$(map_to_test "bin/lib/common.sh")
    assert_equals "$TESTS_DIR/unit/bin/lib/common.sh" "$out" \
        "bin/lib/common.sh must map to tests/unit/bin/lib/common.sh only"

    # #1386: the merge lib had no suite at its conventional path, so an edit to
    # it alone selected nothing at push time.
    out=$(map_to_test "bin/lib/evidence-merge.sh" | command sort)
    assert_equals "$TESTS_DIR/unit/bin/lib/evidence-merge.sh
$TESTS_DIR/unit/evidence-run-trigger-paths.sh" "$out" \
        "bin/lib/evidence-merge.sh must map to its own suite and trigger-paths"

    # #1381: the matrix lib's suite was split along the single-tool /
    # every-tool seam, then its published-evidence failures moved out (#1464).
    # The exact set: a dropped sibling narrows push-time
    # coverage silently.
    out=$(map_to_test "bin/lib/evidence-matrix.sh" | command sort)
    assert_equals "$TESTS_DIR/unit/bin/lib/evidence-matrix-all.sh
$TESTS_DIR/unit/bin/lib/evidence-matrix-published.sh
$TESTS_DIR/unit/bin/lib/evidence-matrix.sh
$TESTS_DIR/unit/evidence-run-trigger-paths.sh" "$out" \
        "bin/lib/evidence-matrix.sh must map to all three of its split suites and trigger-paths"
}

# The split suites' shared fixtures sit outside tests/unit/ (so the unit runner
# does not execute them), which puts them outside every glob arm: without a
# dedicated arm, an edit to them alone runs no suite at push time (#1381).
test_evidence_matrix_fixtures_map_to_every_suite() {
    local out
    if ! _load_map_to_test; then
        fail_test "could not extract map_to_test from $RUNNER"
        return 0
    fi

    # The arm delegates to the matrix lib, so it also carries that lib's
    # trigger-paths suite (#1473).
    out=$(map_to_test "tests/lib/evidence-matrix-fixtures.sh" | command sort)
    assert_equals "$TESTS_DIR/unit/bin/lib/evidence-matrix-all.sh
$TESTS_DIR/unit/bin/lib/evidence-matrix-published.sh
$TESTS_DIR/unit/bin/lib/evidence-matrix.sh
$TESTS_DIR/unit/evidence-run-trigger-paths.sh" "$out" \
        "the shared fixtures must map to the three suites that source them plus trigger-paths"
}

test_gpg_keyring_fixtures_map_to_every_sourcing_suite() {
    local out
    if ! _load_map_to_test; then
        fail_test "could not extract map_to_test from $RUNNER"
        return 0
    fi

    out=$(map_to_test "tests/lib/gpg-keyring-fixtures.sh" | command sort)
    assert_equals "$TESTS_DIR/unit/bin/lib/keyring-swap-signals.sh
$TESTS_DIR/unit/bin/lib/keyring-swap.sh
$TESTS_DIR/unit/bin/update-gpg-keys.sh
$TESTS_DIR/unit/gpg-keyrings-readable.sh" "$out" \
        "the gpg fixtures must map to the four suites that source them"
}

# The arm globs keyring-swap*.sh so the signal-test sibling split out of
# keyring-swap.sh (#1493) runs at push time; a literal keyring-swap.sh would
# still pass the test above, so pin the glob against a scratch tree.
test_gpg_keyring_fixtures_mapping_follows_glob() {
    local root out
    if ! _load_map_to_test; then
        fail_test "could not extract map_to_test from $RUNNER"
        return 0
    fi
    root=$(/usr/bin/mktemp -d)
    /usr/bin/mkdir -p "$root/tests/unit/bin/lib"
    /usr/bin/touch "$root/tests/unit/bin/lib/keyring-swap.sh" \
        "$root/tests/unit/bin/lib/keyring-swap-signals.sh" \
        "$root/tests/unit/bin/lib/other.sh"

    out=$(PROJECT_ROOT="$root" TESTS_DIR="$root/tests" map_to_test "tests/lib/gpg-keyring-fixtures.sh" | command sort)
    assert_equals "$root/tests/unit/bin/lib/keyring-swap-signals.sh
$root/tests/unit/bin/lib/keyring-swap.sh" "$out" \
        "the gpg fixtures must map to every keyring-swap*.sh suite present, and only those"

    /usr/bin/rm -rf "$root"
}

# The bashrc op-cli fixtures sit outside tests/unit/ like the ones above, so
# without a dedicated arm an edit to them alone ran no suite at push time
# (#1990). Pin the exact set: the three suites that source them, plus the
# delegated lib's mirror sibling and parent suite.
test_op_cli_bashrc_fixtures_map_to_every_sourcing_suite() {
    local out
    if ! _load_map_to_test; then
        fail_test "could not extract map_to_test from $RUNNER"
        return 0
    fi

    # LC_ALL=C: the literal below is byte order ("-" before "."); a UTF-8
    # collation would sort op-cli.sh first and fail a correct mapping.
    out=$(map_to_test "tests/lib/op-cli-bashrc-fixtures.sh" | LC_ALL=C command sort)
    assert_equals "$TESTS_DIR/unit/features/lib/bashrc/op-cli-signals.sh
$TESTS_DIR/unit/features/lib/bashrc/op-cli-writes.sh
$TESTS_DIR/unit/features/lib/bashrc/op-cli.sh
$TESTS_DIR/unit/features/lib/bashrc/op-secrets-cache.sh
$TESTS_DIR/unit/features/op-cli.sh" "$out" \
        "the op-cli bashrc fixtures must map to the three suites that source them plus the lib's other suites"
}

# The claude-mcp-lib harness sits outside tests/unit/ too (#2030). Compare with
# the suites that really source it, so a new one the glob misses fails here.
test_claude_mcp_lib_fixtures_map_to_every_sourcing_suite() {
    local out sourcing
    if ! _load_map_to_test; then
        fail_test "could not extract map_to_test from $RUNNER"
        return 0
    fi

    sourcing=$(command grep -rlE '^source .*/claude-mcp-lib-fixtures\.sh"' "$TESTS_DIR/unit" | LC_ALL=C command sort)
    assert_contains "$sourcing" "test_claude_mcp_lib.sh" "the scan finds the sourcing suites"
    out=$(map_to_test "tests/lib/claude-mcp-lib-fixtures.sh" | LC_ALL=C command sort)
    assert_equals "$sourcing" "$out" \
        "the claude-mcp-lib fixtures must map to exactly the suites that source them"
}

# A changed script plus its own changed suite map to the same path twice; the
# runner must run each suite once.
test_collect_dedupes_overlapping_inputs() {
    if ! _load_collect_test_files; then
        fail_test "could not extract collect_test_files from $RUNNER"
        return 0
    fi

    collect_test_files < <(command printf '%s\n' bin/check-versions.sh \
        tests/unit/bin/check-versions.sh | map_changed_files)
    assert_equals "$TESTS_DIR/unit/bin/check-versions-checkers.sh
$TESTS_DIR/unit/bin/check-versions.sh" "$(command printf '%s\n' "${TEST_FILES[@]}")" \
        "overlapping changed files must collect one entry per suite"
}

# Fed directly, with a real suite AFTER the ALL line: map_changed_files already
# stops at ALL, so going through it would hide a collect_test_files that keeps
# reading past ALL.
test_collect_sets_run_all() {
    if ! _load_collect_test_files; then
        fail_test "could not extract collect_test_files from $RUNNER"
        return 0
    fi

    collect_test_files < <(command printf '%s\n' ALL "$TESTS_DIR/unit/bin/check-versions.sh")
    assert_equals "true" "$RUN_ALL" "an ALL line must set RUN_ALL"
    assert_equals "0" "${#TEST_FILES[@]}" "input after ALL must not be collected"
}

# GO_TEST is a sentinel, not a path: it must flip RUN_GO_TESTS and never reach
# TEST_FILES. Fed directly — no current map_to_test arm emits it. Run from a
# directory holding a file literally named GO_TEST, so the -f filter cannot
# mask a missing unset of the sentinel.
test_collect_go_test_sentinel() {
    local scratch
    if ! _load_collect_test_files; then
        fail_test "could not extract collect_test_files from $RUNNER"
        return 0
    fi
    scratch=$(/usr/bin/mktemp -d)
    /usr/bin/touch "$scratch/GO_TEST"

    pushd "$scratch" >/dev/null || return 1
    collect_test_files < <(command printf '%s\n' GO_TEST "$TESTS_DIR/unit/bin/check-versions.sh")
    popd >/dev/null || return 1
    /usr/bin/rm -rf "$scratch"

    assert_equals "true" "$RUN_GO_TESTS" "the GO_TEST sentinel must set RUN_GO_TESTS"
    assert_equals "$TESTS_DIR/unit/bin/check-versions.sh" "$(command printf '%s\n' "${TEST_FILES[@]}")" \
        "the GO_TEST sentinel must not become a TEST_FILES entry"
    assert_equals "false" "$RUN_ALL" "RUN_ALL must stay false without an ALL line"
}

# ============================================================================
# lefthook.yml → lefthook policy suites (#1075)
# ============================================================================
# lefthook.yml had no arm, so editing only it ran none of the lefthook policy
# suites at push time — they ran only in full CI.

test_lefthook_mapping_emits_policy_suites() {
    local out
    if ! _load_map_changed_files; then
        fail_test "could not extract map_changed_files from $RUNNER"
        return 0
    fi

    # The exact set, by name: a dropped or substituted suite changes it.
    out=$(map_to_test "lefthook.yml" | command sort)
    assert_equals "$TESTS_DIR/unit/lefthook-cargo-hint.sh
$TESTS_DIR/unit/lefthook-optional-tools.sh
$TESTS_DIR/unit/lefthook-sequential-fixers.sh" "$out" \
        "lefthook.yml must map to every lefthook policy suite"

    # Through the collection loop too, so each suite stays its own line.
    out=$(command printf '%s\n' lefthook.yml | map_changed_files | command sort)
    assert_equals "$TESTS_DIR/unit/lefthook-cargo-hint.sh
$TESTS_DIR/unit/lefthook-optional-tools.sh
$TESTS_DIR/unit/lefthook-sequential-fixers.sh" "$out" \
        "lefthook.yml must collect each lefthook policy suite as its own path"
}

# .claude/memory/*.md → the OKF memory-bundle gate (#1528). The bundle lives
# outside tests/unit/ and lib/, so without its arm a memory edit ran nothing at
# push time and an orphaned or dangling memory first failed in CI.
test_memory_bundle_mapping() {
    local out
    out=$(map_to_test ".claude/memory/some-lesson.md")
    assert_equals "$TESTS_DIR/unit/okf-memory-bundle.sh" "$out" \
        "a memory concept maps to the bundle gate"
    out=$(map_to_test ".claude/memory/MEMORY.md")
    assert_equals "$TESTS_DIR/unit/okf-memory-bundle.sh" "$out" \
        "the root index maps to the bundle gate"
    # A case `*` crosses `/`, so per-session scratch under tmp/ maps too. That
    # is intended and harmless: tmp/ is gitignored and the gate scans tracked
    # files only, so the extra run costs a scan and can never fail on scratch.
    out=$(map_to_test ".claude/memory/tmp/scratch.md")
    assert_equals "$TESTS_DIR/unit/okf-memory-bundle.sh" "$out" \
        "a tmp/ scratch note maps to the gate (harmless: it scans tracked files only)"
    # Scoped to the bundle: a same-named file elsewhere must not match.
    out=$(map_to_test "docs/MEMORY.md")
    assert_not_contains "$out" "okf-memory-bundle.sh" \
        "a MEMORY.md outside .claude/memory/ does not map to the gate"
}

# The arm globs tests/unit/lefthook-*.sh, so a new policy suite is picked up
# and an unrelated suite is not. With none present, the unmatched glob stays
# literal and the -f guard must keep it out.
test_lefthook_mapping_follows_glob() {
    local root out
    if ! _load_map_to_test; then
        fail_test "could not extract map_to_test from $RUNNER"
        return 0
    fi
    root=$(/usr/bin/mktemp -d)
    /usr/bin/mkdir -p "$root/tests/unit"

    out=$(PROJECT_ROOT="$root" TESTS_DIR="$root/tests" map_to_test "lefthook.yml")
    assert_empty "$out" "no lefthook suites must map to no test path"

    /usr/bin/touch "$root/tests/unit/lefthook-a.sh" "$root/tests/unit/lefthook-b.sh" \
        "$root/tests/unit/other.sh"
    out=$(PROJECT_ROOT="$root" TESTS_DIR="$root/tests" map_to_test "lefthook.yml" | command sort)
    assert_equals "$root/tests/unit/lefthook-a.sh
$root/tests/unit/lefthook-b.sh" "$out" \
        "lefthook.yml must map to exactly the lefthook-*.sh suites present"

    /usr/bin/rm -rf "$root"
}

# ============================================================================
# .devcontainer/*.sh → tests/unit/.devcontainer/ (#1067)
# ============================================================================
# #1059 moved the devcontainer scripts from .devcontainer/bin/ to the
# .devcontainer/ root; the old arm only routed bin/, so editing them ran no
# suite at push time.

test_devcontainer_mapping_root_scripts() {
    local out
    if ! _load_map_changed_files; then
        fail_test "could not extract map_changed_files from $RUNNER"
        return 0
    fi

    out=$(map_to_test ".devcontainer/post-create.sh")
    assert_equals "$TESTS_DIR/unit/.devcontainer/post-create.sh" "$out" \
        ".devcontainer/post-create.sh must map to its suite only"

    out=$(map_to_test ".devcontainer/post-start.sh")
    assert_equals "$TESTS_DIR/unit/.devcontainer/post-start.sh" "$out" \
        ".devcontainer/post-start.sh must map to its suite only"

    out=$(command printf '%s\n' .devcontainer/post-create.sh .devcontainer/post-start.sh |
        map_changed_files | command sort)
    assert_equals "$TESTS_DIR/unit/.devcontainer/post-create.sh
$TESTS_DIR/unit/.devcontainer/post-start.sh" "$out" \
        "devcontainer scripts must collect each suite as its own path"
}

test_devcontainer_mapping_unmatched_is_silent() {
    local out
    if ! _load_map_to_test; then
        fail_test "could not extract map_to_test from $RUNNER"
        return 0
    fi

    out=$(map_to_test ".devcontainer/no-such-script-1067.sh")
    assert_empty "$out" "an uncovered devcontainer script must map to no test path"
}

# The stale arm mapped .devcontainer/bin/x.sh by basename. With only a root
# suite present, a nested script must not fold onto it; with its own nested
# suite present, it must map there and nowhere else.
test_devcontainer_mapping_nested_by_path() {
    local root out
    if ! _load_map_to_test; then
        fail_test "could not extract map_to_test from $RUNNER"
        return 0
    fi
    root=$(/usr/bin/mktemp -d)
    /usr/bin/mkdir -p "$root/tests/unit/.devcontainer"
    /usr/bin/touch "$root/tests/unit/.devcontainer/x.sh"

    out=$(PROJECT_ROOT="$root" TESTS_DIR="$root/tests" map_to_test ".devcontainer/bin/x.sh")
    assert_empty "$out" ".devcontainer/bin/x.sh must not map to the root x.sh suite"

    out=$(PROJECT_ROOT="$root" TESTS_DIR="$root/tests" map_to_test ".devcontainer/x.sh")
    assert_equals "$root/tests/unit/.devcontainer/x.sh" "$out" \
        ".devcontainer/x.sh must map to its root suite"

    /usr/bin/mkdir -p "$root/tests/unit/.devcontainer/bin"
    /usr/bin/touch "$root/tests/unit/.devcontainer/bin/x.sh"
    out=$(PROJECT_ROOT="$root" TESTS_DIR="$root/tests" map_to_test ".devcontainer/bin/x.sh")
    assert_equals "$root/tests/unit/.devcontainer/bin/x.sh" "$out" \
        ".devcontainer/bin/x.sh must map to its own nested suite only"

    /usr/bin/rm -rf "$root"
}

# ============================================================================
# tests/lib/runtime-lib-scan.sh → its fixture suite (#1262)
# ============================================================================
# The scan sits outside tests/unit/, so with no arm an edit to it would run
# none of the suite that pins its typo classes at push time.

test_runtime_lib_scan_mapping() {
    local out
    if ! _load_map_changed_files; then
        fail_test "could not extract map_changed_files from $RUNNER"
        return 0
    fi

    out=$(command printf '%s\n' tests/lib/runtime-lib-scan.sh | map_changed_files)
    assert_equals "$TESTS_DIR/unit/runtime/runtime-lib-scan.sh" "$out" \
        "tests/lib/runtime-lib-scan.sh must collect its fixture suite only"
}

run_test test_runner_exports_flag "Pre-push runner exports SKIP_NETWORK_TESTS"
run_test test_framework_defines_helper "framework.sh defines network_tests_disabled"
run_test test_framework_exports_helper "framework.sh exports network_tests_disabled"
run_test test_helper_keys_on_env "Helper keys on SKIP_NETWORK_TESTS env var"
run_test test_check_versions_guards_live_tests "check-versions.sh guards live-script tests"
run_test test_check_versions_offline_tests_stay_offline "check-versions.sh offline tests never hit the live script"
run_test test_version_resolution_honors_flag "version-resolution.sh honors skip flag"
run_test test_helper_enabled "network_tests_disabled true when flag=1"
run_test test_helper_dev_override "network_tests_disabled false when flag=0"
run_test test_helper_ci_path_unset "network_tests_disabled false when flag unset (CI)"
run_test test_runtime_mapping_strips_order_prefix "runtime mapping strips the NN- order prefix (#832)"
run_test test_runtime_mapping_emits_all_siblings "runtime mapping emits every sibling suite (#832)"
run_test test_runtime_mapping_unmatched_is_silent "uncovered runtime script maps to no test path (#832)"
run_test test_runtime_mapping_keeps_prefixed_suites "runtime mapping finds suites that keep the NN- prefix (#832)"
run_test test_runtime_mapping_no_duplicate_paths "runtime mapping emits no duplicate test paths (#832)"
run_test test_commands_mapping_emits_siblings "commands mapping emits split sibling suites (#1733)"
run_test test_commands_mapping_without_siblings_succeeds "commands mapping returns 0 when no sibling exists (#1733)"
run_test test_runtime_lib_fragment_maps_to_script_suites "fs-health fragment maps to the script's suites (#1090)"
run_test test_op_secrets_cache_lib_maps_to_lib_and_launcher_suites "op-secrets-cache lib maps to lib + launcher suites (#1953, #1981)"
run_test test_bin_mapping_emits_all_siblings "bin mapping emits every sibling suite (#1024)"
run_test test_collection_keeps_each_sibling_suite "runner collection keeps each sibling suite as its own path (#1024)"
run_test test_collection_stops_at_all "runner collection ends with ALL for a foundational file"
run_test test_bin_unmatched_collects_nothing "uncovered bin script maps to and collects no test path (#1024)"
run_test test_bin_sibling_skips_longer_owned_suite "bin sibling fanout skips suites a longer bin stem owns (#1031)"
run_test test_bin_sibling_owner_is_longest_stem "bin sibling ownership goes to the longest bin stem (#1031)"
run_test test_bin_nested_maps_by_relative_path "nested bin/** script maps by its path under bin/ (#1031)"
run_test test_evidence_matrix_fixtures_map_to_every_suite "evidence-matrix shared fixtures map to every split suite (#1381, #1464)"
run_test test_gpg_keyring_fixtures_map_to_every_sourcing_suite "gpg keyring shared fixtures map to every suite that sources them (#1456)"
run_test test_gpg_keyring_fixtures_mapping_follows_glob "gpg keyring shared fixtures follow the keyring-swap*.sh glob (#1456)"
run_test test_op_cli_bashrc_fixtures_map_to_every_sourcing_suite "op-cli bashrc shared fixtures map to every suite that sources them (#1990)"
run_test test_claude_mcp_lib_fixtures_map_to_every_sourcing_suite "claude-mcp-lib shared fixtures map to every suite that sources them (#2030)"
run_test test_collect_dedupes_overlapping_inputs "runner main block runs each overlapping suite once (#1031)"
run_test test_collect_sets_run_all "runner main block sets RUN_ALL and stops at ALL (#1031)"
run_test test_collect_go_test_sentinel "runner main block handles the GO_TEST sentinel (#1031)"
run_test test_lefthook_mapping_emits_policy_suites "lefthook.yml maps to every lefthook policy suite (#1075)"
# ============================================================================
# lib/features/lib/<subdir>/ sibling suites (issue #1331)
# ============================================================================
# The arm returned the first tests/unit/features/*<subdir>*.sh match, so the
# suites split out under tests/unit/features/lib/<subdir>/ never ran at push
# time for a change to the very file they test.

test_feature_lib_mapping_emits_mirrored_suites() {
    local out
    if ! _load_map_to_test; then
        fail_test "could not extract map_to_test from $RUNNER"
        return 0
    fi

    # The exact sorted set, by name: a dropped or substituted suite changes it.
    out=$(map_to_test "lib/features/lib/claude/claude-plugin-lib.sh" | command sort)
    assert_equals "$TESTS_DIR/unit/features/claude-code-setup.sh
$TESTS_DIR/unit/features/lib/claude/startup-scripts.sh
$TESTS_DIR/unit/features/lib/claude/test_auth_token_file_readers.sh
$TESTS_DIR/unit/features/lib/claude/test_claude_auth_consumers.sh
$TESTS_DIR/unit/features/lib/claude/test_claude_auth_refresh.sh
$TESTS_DIR/unit/features/lib/claude/test_claude_buildbound_rules.sh
$TESTS_DIR/unit/features/lib/claude/test_claude_mcp_autodetect.sh
$TESTS_DIR/unit/features/lib/claude/test_claude_mcp_lib.sh
$TESTS_DIR/unit/features/lib/claude/test_claude_mcp_list_splitting.sh
$TESTS_DIR/unit/features/lib/claude/test_claude_op_gate.sh
$TESTS_DIR/unit/features/lib/claude/test_claude_override_resolution.sh
$TESTS_DIR/unit/features/lib/claude/test_claude_plugins_repair.sh
$TESTS_DIR/unit/features/lib/claude/test_claude_setup_install.sh
$TESTS_DIR/unit/features/lib/claude/test_claude_setup_librarian_boot.sh
$TESTS_DIR/unit/features/lib/claude/test_claude_trim_lib.sh
$TESTS_DIR/unit/features/lib/claude/test_mcp_secret_migration.sh" "$out" \
        "a claude lib file must map to the parent suite and every mirrored suite"
}

test_feature_lib_mapping_mirrors_a_second_subdir() {
    local out
    if ! _load_map_to_test; then
        fail_test "could not extract map_to_test from $RUNNER"
        return 0
    fi

    # The mirror glob keys on the subdir, not on `claude`: op-cli's mirrored
    # suites must ride along with its existing first-match suite.
    out=$(map_to_test "lib/features/lib/op-cli/50-1password-setup.sh" | command sort)
    assert_equals "$TESTS_DIR/unit/features/lib/op-cli/45-op-secrets-writes.sh
$TESTS_DIR/unit/features/lib/op-cli/45-op-secrets.sh
$TESTS_DIR/unit/features/op-cli.sh" "$out" \
        "an op-cli lib file must map to every mirrored op-cli suite"
}

test_feature_lib_toplevel_file_has_no_mirror_glob() {
    local out
    if ! _load_map_to_test; then
        fail_test "could not extract map_to_test from $RUNNER"
        return 0
    fi

    # No subdir: map to the same-named mirror only, never a subdir's suites.
    out=$(map_to_test "lib/features/lib/install-github-release.sh")
    assert_equals "$TESTS_DIR/unit/features/lib/install-github-release.sh" "$out" \
        "a top-level lib file maps to exactly its same-named mirrored suite"
}

# ============================================================================
# The runner and its suites → every run-changed-tests*.sh suite (#1480)
# ============================================================================
# The runner's pins are split across run-changed-tests.sh and its
# run-changed-tests-*.sh siblings, which share tests/lib's loaders. An edit to
# the runner or the loaders must run every suite; an edit to one suite runs it.

test_runner_mapping_emits_all_suites() {
    local out f want
    if ! _load_map_changed_files; then
        fail_test "could not extract map_changed_files from $RUNNER"
        return 0
    fi
    want="$TESTS_DIR/unit/run-changed-tests-evidence.sh
$TESTS_DIR/unit/run-changed-tests-test-libs.sh
$TESTS_DIR/unit/run-changed-tests.sh"

    for f in tests/run_changed_tests.sh tests/lib/run-changed-tests-loaders.sh; do
        out=$(command printf '%s\n' "$f" | map_changed_files | command sort)
        assert_equals "$want" "$out" "$f must collect exactly every runner suite"
    done

    for f in run-changed-tests.sh run-changed-tests-evidence.sh run-changed-tests-test-libs.sh; do
        out=$(command printf '%s\n' "tests/unit/$f" | map_changed_files)
        assert_equals "$TESTS_DIR/unit/$f" "$out" "tests/unit/$f must collect only itself"
    done
}

# The runner arm globs run-changed-tests-*.sh: a new sibling is picked up, a
# lookalike is not, and with none present the -f guard keeps the literal
# unmatched glob out.
test_runner_mapping_follows_glob() {
    local root out
    if ! _load_map_to_test; then
        fail_test "could not extract map_to_test from $RUNNER"
        return 0
    fi
    root=$(/usr/bin/mktemp -d)
    /usr/bin/mkdir -p "$root/tests/unit"

    out=$(PROJECT_ROOT="$root" TESTS_DIR="$root/tests" map_to_test "tests/run_changed_tests.sh")
    assert_empty "$out" "no runner suites must map to no test path"

    /usr/bin/touch "$root/tests/unit/run-changed-tests.sh" "$root/tests/unit/run-changed-tests-a.sh" \
        "$root/tests/unit/run-changed-x.sh"
    out=$(PROJECT_ROOT="$root" TESTS_DIR="$root/tests" map_to_test "tests/run_changed_tests.sh" | command sort)
    assert_equals "$root/tests/unit/run-changed-tests-a.sh
$root/tests/unit/run-changed-tests.sh" "$out" \
        "the runner must map to exactly its suite and the run-changed-tests-*.sh siblings present"

    /usr/bin/rm -rf "$root"
}

run_test test_feature_lib_mapping_emits_mirrored_suites "feature lib file maps to its mirrored lib/<subdir> suites (#1331)"
run_test test_feature_lib_mapping_mirrors_a_second_subdir "feature lib mirror glob works for a second subdir (op-cli) (#1331)"
run_test test_feature_lib_toplevel_file_has_no_mirror_glob "top-level feature lib file maps to its same-named mirror only (#1331)"
run_test test_lefthook_mapping_follows_glob "lefthook.yml mapping follows the lefthook-*.sh glob (#1075)"
run_test test_memory_bundle_mapping "memory bundle edits map to the OKF bundle gate (#1528)"
run_test test_devcontainer_mapping_root_scripts "devcontainer root scripts map to their suites (#1067)"
run_test test_devcontainer_mapping_unmatched_is_silent "uncovered devcontainer script maps to no test path (#1067)"
run_test test_devcontainer_mapping_nested_by_path "nested devcontainer script maps by path, not basename (#1067)"
run_test test_runtime_lib_scan_mapping "runtime-lib scan maps to its fixture suite (#1262)"
run_test test_runner_mapping_emits_all_suites "runner and loaders map to every runner suite (#1480)"
run_test test_runner_mapping_follows_glob "runner mapping follows the run-changed-tests-*.sh glob (#1480)"

# Generate test report
generate_report
