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

# Octal permission bits, GNU or BSD stat.
mode_of() {
    command stat -c '%a' "$1" 2>/dev/null || command stat -f '%Lp' "$1"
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
    local d rc=0
    d=$(new_dir mode)
    printf '#!/bin/sh' >"$d/run.sh"
    command chmod 750 "$d/run.sh"
    bash "$HOOK" "$d/run.sh" >/dev/null 2>&1 || rc=$?
    assert_equals "1" "$rc" "the file must actually be fixed"
    assert_equals "$(printf '#!/bin/sh\nx')" "$(content_of "$d/run.sh")" \
        "the fix must land"
    assert_equals "750" "$(mode_of "$d/run.sh")" "fixing a file must keep its mode"
}

# A read-only original must not block the temp-file write: a clean one
# stays exit 0 (not the "fixed" 1), a dirty one is fixed and stays 0444.
# Root ignores permission bits, so these can't catch a chmod-before-write
# regression there; skip rather than pass for the wrong reason.
test_readonly_clean_file_passes() {
    if [ "$(command id -u)" = "0" ]; then
        skip_test "root ignores 0444; read-only behaviour is untestable"
        return 0
    fi
    local d rc=0 out
    d=$(new_dir roclean)
    printf 'a\n' >"$d/ro.txt"
    command chmod 444 "$d/ro.txt"
    out=$(bash "$HOOK" "$d/ro.txt" 2>&1) || rc=$?
    assert_equals "0" "$rc" "a clean read-only file must exit 0 (output: $out)"
    assert_equals "" "$out" "a clean read-only file must produce no output"
    assert_equals "0" "$(leftovers "$d")" "no .eof.* temp file may remain"
}

test_readonly_dirty_file_is_fixed() {
    if [ "$(command id -u)" = "0" ]; then
        skip_test "root ignores 0444; read-only behaviour is untestable"
        return 0
    fi
    local d rc=0 out
    d=$(new_dir rodirty)
    printf 'a' >"$d/ro.txt"
    command chmod 444 "$d/ro.txt"
    out=$(bash "$HOOK" "$d/ro.txt" 2>&1) || rc=$?
    assert_equals "1" "$rc" "a dirty read-only file must be fixed (output: $out)"
    assert_equals "$(printf 'a\nx')" "$(content_of "$d/ro.txt")" "the fix must land"
    assert_equals "444" "$(mode_of "$d/ro.txt")" "the read-only mode must survive"
    assert_equals "0" "$(leftovers "$d")" "no .eof.* temp file may remain"
}

# If the final rename fails, the original must be untouched, the failure
# must surface as exit 2 (never the "fixed" 1), and the EXIT trap
# must still remove the temp file. The failing `mv` is a PATH stub, which
# also proves the hook resolves coreutils through PATH rather than a
# hardcoded /usr/bin path (#1879). BASH_ENV is dropped because the
# container's /etc/bash_env rebuilds PATH and would hide the stub.
test_failed_rename_keeps_original() {
    local d stub rc=0 out
    d=$(new_dir failmv)
    stub=$(new_dir failmv-stub)
    printf '#!/bin/sh\nexit 1\n' >"$stub/mv"
    command chmod +x "$stub/mv"
    printf 'a' >"$d/keep.txt"
    out=$(command env -u BASH_ENV PATH="$stub:$PATH" bash "$HOOK" "$d/keep.txt" 2>&1) || rc=$?
    assert_equals "2" "$rc" "a failed rename (mv exit 1) must exit 2, not the \"fixed\" 1"
    assert_equals "ax" "$(content_of "$d/keep.txt")" \
        "a failed rename must leave the original untouched"
    assert_not_contains "$out" "Fixed:" "a failed rename must not report a fix"
    assert_equals "0" "$(leftovers "$d")" "temp file must be removed on failure"
}

# A symlink is replaced by the fixed file, never written through to its
# target (the target may live outside the repo).
test_symlink_target_untouched() {
    local d rc=0 kind=regular
    d=$(new_dir symlink)
    printf 'a' >"$d/target.txt"
    command chmod 640 "$d/target.txt"
    command ln -s target.txt "$d/link.txt"
    bash "$HOOK" "$d/link.txt" >/dev/null 2>&1 || rc=$?
    assert_equals "1" "$rc" "the link path must be reported as fixed"
    assert_equals "ax" "$(content_of "$d/target.txt")" \
        "the symlink target must not be modified"
    [ -L "$d/link.txt" ] && kind=symlink
    assert_equals "regular" "$kind" "the link must be replaced, not written through"
    assert_equals "$(printf 'a\nx')" "$(content_of "$d/link.txt")" \
        "the replacement must hold the fixed content"
    assert_equals "640" "$(mode_of "$d/link.txt")" \
        "the replacement must take the target's mode, not the link's 0777"
}

# The macOS host has BSD stat, which rejects `-c`. A PATH stub that refuses
# `-c` and logs every other call forces the fallback branch, which the GNU
# container would otherwise never reach.
test_bsd_stat_fallback() {
    local d stub rc=0
    d=$(new_dir bsdstat)
    stub=$(new_dir bsdstat-stub)
    command cat >"$stub/stat" <<STUB
#!/bin/sh
for a in "\$@"; do
    [ "\$a" = "-c" ] && exit 1
    last=\$a
done
printf '%s\n' "\$*" >>"$stub/calls"
$(command -v stat) -L -c '%a' "\$last" 2>/dev/null ||
    exec $(command -v stat) -L -f '%Lp' "\$last"
STUB
    command chmod +x "$stub/stat"
    printf 'a' >"$d/bsd.txt"
    command chmod 640 "$d/bsd.txt"
    command env -u BASH_ENV PATH="$stub:$PATH" bash "$HOOK" "$d/bsd.txt" \
        >/dev/null 2>&1 || rc=$?
    assert_equals "1" "$rc" "the file must be fixed via the BSD branch"
    assert_equals "-L -f %Lp $d/bsd.txt" "$(command cat "$stub/calls" 2>/dev/null)" \
        "the hook must fall back to BSD \`stat -L -f\` exactly once"
    assert_equals "640" "$(mode_of "$d/bsd.txt")" "the BSD branch must keep the mode"
    assert_equals "0" "$(leftovers "$d")" "no .eof.* temp file may remain"
}

# If no stat form can read the mode, chmod gets an empty mode and fails.
# That must be exit 2 with the original untouched and no temp file left.
test_unreadable_mode_is_an_error() {
    local d stub rc=0 out
    d=$(new_dir nostat)
    stub=$(new_dir nostat-stub)
    printf '#!/bin/sh\nexit 1\n' >"$stub/stat"
    command chmod +x "$stub/stat"
    printf 'a' >"$d/keep.txt"
    out=$(command env -u BASH_ENV PATH="$stub:$PATH" bash "$HOOK" "$d/keep.txt" 2>&1) || rc=$?
    assert_equals "2" "$rc" "an unreadable mode must exit 2, not the \"fixed\" 1"
    assert_equals "ax" "$(content_of "$d/keep.txt")" "the original must be untouched"
    assert_not_contains "$out" "Fixed:" "a failed mode copy must not report a fix"
    assert_equals "0" "$(leftovers "$d")" "temp file must be removed on failure"
}

# A cmp error (status 2) is not "differs": the hook must exit 2 and leave
# the original alone rather than overwrite it and report a fix.
test_cmp_error_is_an_error() {
    local d stub rc=0 out
    d=$(new_dir cmperr)
    stub=$(new_dir cmperr-stub)
    printf '#!/bin/sh\nexit 2\n' >"$stub/cmp"
    command chmod +x "$stub/cmp"
    printf 'a' >"$d/keep.txt"
    out=$(command env -u BASH_ENV PATH="$stub:$PATH" bash "$HOOK" "$d/keep.txt" 2>&1) || rc=$?
    assert_equals "2" "$rc" "a cmp error must exit 2, not the \"fixed\" 1"
    assert_equals "ax" "$(content_of "$d/keep.txt")" "the original must be untouched"
    assert_not_contains "$out" "Fixed:" "a cmp error must not report a fix"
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
run_test test_readonly_clean_file_passes "read-only clean file exits 0"
run_test test_readonly_dirty_file_is_fixed "read-only dirty file is fixed, stays 0444"
run_test test_failed_rename_keeps_original "failed rename keeps original, removes temp file"
run_test test_symlink_target_untouched "symlink target is not written through"
run_test test_bsd_stat_fallback "BSD stat fallback keeps the mode"
run_test test_unreadable_mode_is_an_error "unreadable mode exits 2, keeps original"
run_test test_cmp_error_is_an_error "cmp error exits 2, keeps original"
run_test test_no_hardcoded_coreutils_paths "no hardcoded coreutils paths"

generate_report
