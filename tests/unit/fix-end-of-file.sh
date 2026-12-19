#!/usr/bin/env bash
# Unit tests for bin/fix-end-of-file.sh, the end-of-file-fixer pre-commit
# hook (issue #1879).
#
# Background: the hook hardcoded /usr/bin/rm and /usr/bin/mv. macOS keeps
# those in /bin only, so on a host-side commit every already-clean file hit
# exit 127 under `set -e`, blocking the commit and leaving <file>.eof.*
# temp files behind. These tests pin the behaviour on clean and dirty
# files, the temp-file cleanup, and the absence of hardcoded coreutils paths.

set -euo pipefail

# Source test framework
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../framework.sh"

init_test_framework

test_suite "fix-end-of-file hook (#1879)"

HOOK="${FIX_EOF_SCRIPT:-$PROJECT_ROOT/bin/fix-end-of-file.sh}"

# Fresh off-repo scratch dir per test (FUSE write-then-read, #821).
new_dir() {
    local d="$TEST_SCRATCH_BASE/fix-eof-$1"
    command rm -rf "$d"
    command mkdir -p "$d"
    printf '%s' "$d"
}

# File content with a sentinel appended, so $(...) keeps trailing newlines.
content_of() {
    command cat "$1"
    printf x
}

# Count leftover temp files the hook may have stranded.
leftovers() {
    command find "$1" -name '*.eof.*' | command wc -l | command tr -d ' '
}

test_clean_file_passes_untouched() {
    local d rc=0 out
    d=$(new_dir clean)
    printf 'a\nb\n' >"$d/clean.txt"
    out=$(bash "$HOOK" "$d/clean.txt" 2>&1) || rc=$?
    assert_equals "0" "$rc" "clean file must exit 0 (output: $out)"
    assert_equals "$(printf 'a\nb\nx')" "$(content_of "$d/clean.txt")" \
        "clean file content must be unchanged"
    assert_equals "" "$out" "clean file must produce no output"
    assert_equals "0" "$(leftovers "$d")" "no .eof.* temp file may remain"
}

test_missing_newline_is_fixed() {
    local d rc=0 out
    d=$(new_dir missing)
    printf 'a\nb' >"$d/nonl.txt"
    out=$(bash "$HOOK" "$d/nonl.txt" 2>&1) || rc=$?
    assert_equals "1" "$rc" "fixed file must exit 1 (output: $out)"
    assert_equals "$(printf 'a\nb\nx')" "$(content_of "$d/nonl.txt")" \
        "final newline must be added"
    assert_equals "Fixed: $d/nonl.txt" "$out" "hook must report the fixed file"
    assert_equals "0" "$(leftovers "$d")" "no .eof.* temp file may remain"
}

test_trailing_blank_lines_collapsed() {
    local d rc=0
    d=$(new_dir blanks)
    printf 'a\n\n\n' >"$d/blanks.txt"
    bash "$HOOK" "$d/blanks.txt" >/dev/null 2>&1 || rc=$?
    assert_equals "1" "$rc" "trailing blank lines must count as a fix"
    assert_equals "$(printf 'a\nx')" "$(content_of "$d/blanks.txt")" \
        "trailing blank lines must collapse to one newline"
}

# A clean file listed after a dirty one must not mask the dirty exit code,
# and empty/binary files are skipped.
test_mixed_batch() {
    local d rc=0
    d=$(new_dir mixed)
    printf 'x' >"$d/dirty.txt"
    printf 'y\n' >"$d/clean.txt"
    : >"$d/empty.txt"
    printf 'z\000\001' >"$d/bin.dat"
    bash "$HOOK" "$d/dirty.txt" "$d/clean.txt" "$d/empty.txt" "$d/bin.dat" \
        >/dev/null 2>&1 || rc=$?
    assert_equals "1" "$rc" "a batch with one dirty file must exit 1"
    assert_equals "0" "$(command wc -c <"$d/empty.txt" | command tr -d ' ')" \
        "empty file must stay empty"
    assert_equals "$(printf 'z\000\001' | command od -An -c)" \
        "$(command od -An -c <"$d/bin.dat")" "binary file must be untouched"
    assert_equals "0" "$(leftovers "$d")" "no .eof.* temp file may remain"
}

test_mode_preserved() {
    local d
    d=$(new_dir mode)
    printf '#!/bin/sh' >"$d/run.sh"
    command chmod 750 "$d/run.sh"
    bash "$HOOK" "$d/run.sh" >/dev/null 2>&1 || true
    assert_equals "750" "$(command stat -c '%a' "$d/run.sh")" \
        "fixing a file must keep its mode"
}

# If the rewrite fails mid-run, the EXIT trap must still remove the temp file.
test_failure_does_not_strand_temp_file() {
    local d rc=0
    if [ "$(command id -u)" = "0" ]; then
        skip_test "root ignores read-only file mode"
        return
    fi
    d=$(new_dir readonly)
    printf 'a' >"$d/ro.txt"
    command chmod 444 "$d/ro.txt"
    bash "$HOOK" "$d/ro.txt" >/dev/null 2>&1 || rc=$?
    assert_not_equals "0" "$rc" "an unwritable dirty file must fail the hook"
    assert_equals "0" "$(leftovers "$d")" "temp file must be removed on failure"
}

# The root cause: absolute coreutils paths that don't exist on macOS.
test_no_hardcoded_coreutils_paths() {
    local hits
    hits=$(command grep -nE '(^|[^[:alnum:]_])/(usr/)?bin/[a-z]+' "$HOOK" |
        command grep -vE '^[0-9]+:[[:space:]]*#' || true)
    assert_equals "" "$hits" \
        "hook must not hardcode /usr/bin or /bin paths — macOS lacks /usr/bin/rm (#1879)"
}

run_test test_clean_file_passes_untouched "clean file exits 0, unchanged, no temp file"
run_test test_missing_newline_is_fixed "missing final newline is added, exit 1"
run_test test_trailing_blank_lines_collapsed "trailing blank lines collapse"
run_test test_mixed_batch "mixed batch: dirty wins, empty/binary skipped"
run_test test_mode_preserved "file mode survives the fix"
run_test test_failure_does_not_strand_temp_file "failure removes the temp file"
run_test test_no_hardcoded_coreutils_paths "no hardcoded coreutils paths"

generate_report
