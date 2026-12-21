#!/usr/bin/env bash
# Unit tests for the "no setup/teardown wrapper around run_test" policy (#1998).
#
# The framework's run_test (tests/framework.sh) already calls setup before and
# teardown after every test. Suites used to wrap it in a local helper
# (`{ setup; run_test "$1" "$2"; teardown; }`, name in WRAPPER_NAME below),
# which ran setup TWICE per test: the second call overwrote TEST_TEMP_DIR and
# the first scratch dir (often holding stub binaries) was never removed — one
# orphaned dir per test per run under TEST_SCRATCH_BASE.
#
# This gate (1) forbids the wrapper name anywhere under tests/ and docs/,
# (2) forbids any renamed wrapper that calls setup immediately before
# run_test, and (3) proves behaviorally that a single run_test leaves the
# scratch base empty while the old wrapper shape leaks exactly one dir — so the
# check discriminates rather than passing vacuously.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../framework.sh"

init_test_framework

test_suite "run_test wrapper policy tests"

# Built from pieces so this file does not match its own scan.
WRAPPER_NAME="run_test_with""_setup"

# _scan_wrapper_name DIR... — print every line naming the banned wrapper.
# A missing directory or a grep error (exit >= 2) prints SCAN-ERROR instead of
# nothing, so a broken scan can never read as a clean one.
_scan_wrapper_name() {
    local dir rc=0
    for dir in "$@"; do
        [ -d "$dir" ] || {
            command printf 'SCAN-ERROR: missing dir %s\n' "$dir"
            return 0
        }
    done
    command grep -rnF --include='*.sh' --include='*.md' "$WRAPPER_NAME" "$@" || rc=$?
    [ "$rc" -le 1 ] || command printf 'SCAN-ERROR: grep exit %s\n' "$rc"
}

# _scan_setup_then_run_test FILE... — print FILE:LINE for a wrapper under
# another name: a `setup; run_test ...` one-liner, or a `setup` line (optional
# trailing `;` or comment) whose next code line (blank and comment lines
# skipped) is `run_test`.
_scan_setup_then_run_test() {
    command awk '
        FNR == 1 { prev = "" }
        /(^|[{;[:space:]])setup[[:space:]]*;[[:space:]]*run_test[[:space:]]/ {
            print FILENAME ":" FNR
            prev = ""
            next
        }
        prev ~ /^[[:space:]]*setup[[:space:]]*;?[[:space:]]*(#.*)?$/ && /^[[:space:]]*run_test[[:space:]]/ {
            print FILENAME ":" FNR
        }
        /^[[:space:]]*(#.*)?$/ { next }
        { prev = $0 }
    ' "$@"
}

test_no_wrapper_name_in_repo() {
    local hits
    hits=$(_scan_wrapper_name "$PROJECT_ROOT/tests" "$PROJECT_ROOT/docs")
    assert_equals "" "$hits" \
        "No suite or doc may define or call $WRAPPER_NAME (run_test already brackets setup/teardown)"
}

test_no_renamed_wrapper_in_tests() {
    local files hits
    # This file is excluded: its mutant fixture and leak demo contain the
    # banned shape on purpose (the mutation test proves the scan still fires).
    files=$(command find "$PROJECT_ROOT/tests" -name '*.sh' -type f \
        ! -name "$(basename "${BASH_SOURCE[0]}")" | command sort)
    # shellcheck disable=SC2086  # word-split the file list intentionally
    hits=$(_scan_setup_then_run_test $files)
    assert_equals "" "$hits" \
        "No function may call setup immediately before run_test (double setup)"
}

test_scans_detect_reintroduced_wrapper() {
    local scratch
    scratch=$(mktemp -d "$TEST_SCRATCH_BASE/policy-mutant.XXXXXX")
    command cat >"$scratch/suite.sh" <<EOF
${WRAPPER_NAME}() {
    setup
    run_test "\$1" "\$2"
    teardown
}
${WRAPPER_NAME} test_x "x"
EOF
    # Renamed-wrapper variants the shape scan must also catch: a blank line and
    # a comment between setup and run_test, a one-line `setup; run_test`, and a
    # `setup;` or `setup  # comment` line directly above run_test.
    command cat >"$scratch/variants.sh" <<'EOF'
gapped() {
    setup

    # bracket the test
    run_test "$1" "$2"
    teardown
}
oneliner() { setup; run_test "$1" "$2"; teardown; }
semi() {
    setup;
    run_test "$1" "$2"
}
commented() {
    setup  # init scratch
    run_test "$1" "$2"
}
EOF
    # Near-misses the shape scan must NOT flag: a setup-prefixed name or a
    # setup call with arguments above run_test, a code line between setup and
    # run_test, and one-liners whose `setup` is only a name suffix/prefix.
    command cat >"$scratch/negatives.sh" <<'EOF'
named() {
    setup_env
    run_test "$1" "$2"
}
args() {
    setup foo
    run_test "$1" "$2"
}
interrupted() {
    setup
    echo hi
    run_test "$1" "$2"
}
prefixed_oneliner() { setup_env; run_test "$1" "$2"; }
suffixed_oneliner() { my_setup; run_test "$1" "$2"; }
EOF
    # A setup on the last line of one file and run_test on the first line of
    # the next are unrelated: scanned together in ONE awk call, the per-file
    # `FNR == 1` reset is the only thing keeping this pair clean.
    command printf 'prep() {\n    :\n}\nsetup\n' >"$scratch/ends-setup.sh"
    command printf 'run_test "$1" "$2"\n' >"$scratch/starts-run.sh"
    local name_hits renamed_hits variant_hits neg_hits fnr_hits
    name_hits=$(_scan_wrapper_name "$scratch" | command wc -l)
    renamed_hits=$(_scan_setup_then_run_test "$scratch/suite.sh")
    variant_hits=$(_scan_setup_then_run_test "$scratch/variants.sh")
    neg_hits=$(_scan_setup_then_run_test "$scratch/negatives.sh")
    fnr_hits=$(_scan_setup_then_run_test "$scratch/ends-setup.sh" "$scratch/starts-run.sh")
    command rm -rf "$scratch"

    assert_equals "2" "${name_hits// /}" "Name scan flags the definition and the call"
    assert_contains "$(_scan_wrapper_name "$scratch.does-not-exist")" \
        "SCAN-ERROR: missing dir" \
        "Name scan of a missing dir reports an error, never an empty (clean) result"

    # A grep that errors (exit 2) on an existing dir must also surface, not
    # read as clean: shadow grep on PATH (`command grep` resolves through it).
    local stub_dir grep_err
    stub_dir=$(mktemp -d "$TEST_SCRATCH_BASE/policy-grep-stub.XXXXXX")
    command printf '#!/bin/sh\nexit 2\n' >"$stub_dir/grep"
    command chmod +x "$stub_dir/grep"
    grep_err=$(PATH="$stub_dir:$PATH" _scan_wrapper_name "$stub_dir")
    command rm -rf "$stub_dir"
    assert_equals "SCAN-ERROR: grep exit 2" "$grep_err" \
        "Name scan reports a grep error (exit 2), never an empty (clean) result"
    assert_equals "$scratch/suite.sh:3" "$renamed_hits" \
        "Shape scan flags the setup→run_test pair at its run_test line"
    assert_equals "$scratch/variants.sh:5
$scratch/variants.sh:8
$scratch/variants.sh:11
$scratch/variants.sh:15" "$variant_hits" \
        "Shape scan flags gapped (blank/comment) and one-line setup→run_test wrappers"
    assert_equals "" "$neg_hits" \
        "Shape scan ignores setup_env/setup foo/my_setup and a code line between setup and run_test"
    assert_equals "" "$fnr_hits" \
        "Shape scan never pairs a setup ending one file with a run_test opening the next"
}

# _count_leftover_dirs MODE — run one passing test through run_test (MODE=plain)
# or through the old wrapper shape (MODE=wrapper) against a private scratch
# base whose setup mkdirs a per-test dir and whose teardown removes it; print
# how many dirs remain afterwards. Runs in a subshell so the redefined
# setup/teardown and the inner test's verdict never touch this suite.
_count_leftover_dirs() {
    local mode="$1" base
    base=$(mktemp -d "$TEST_SCRATCH_BASE/leak-$mode.XXXXXX")
    (
        setup() { TEST_TEMP_DIR=$(mktemp -d "$base/t.XXXXXX"); }
        teardown() { command rm -rf "${TEST_TEMP_DIR:-}"; }
        _inner_test() { return 0; }
        if [ "$mode" = wrapper ]; then
            setup
            run_test _inner_test "inner"
            teardown
        else
            run_test _inner_test "inner"
        fi
    ) >/dev/null 2>&1
    command find "$base" -mindepth 1 -maxdepth 1 -type d | command wc -l
    command rm -rf "$base"
}

test_run_test_leaves_no_orphan_dir() {
    local left
    left=$(_count_leftover_dirs plain)
    assert_equals "0" "${left// /}" "run_test alone leaves no scratch dir behind"
}

test_wrapper_shape_leaks_one_dir() {
    local left
    left=$(_count_leftover_dirs wrapper)
    assert_equals "1" "${left// /}" \
        "The old setup+run_test+teardown wrapper orphans exactly one dir (the leak this gate prevents)"
}

run_test test_no_wrapper_name_in_repo "Wrapper name absent from tests/ and docs/"
run_test test_no_renamed_wrapper_in_tests "No renamed setup→run_test wrapper in tests/"
run_test test_scans_detect_reintroduced_wrapper "Scans flag a reintroduced wrapper (mutation)"
run_test test_run_test_leaves_no_orphan_dir "run_test leaves the scratch base empty"
run_test test_wrapper_shape_leaks_one_dir "Old wrapper shape leaks one dir (discriminates)"

generate_report
