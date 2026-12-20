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
    assert_equals "0" "$(leftovers "$d")" "no .eof.* temp file may remain"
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
    assert_equals "0" "$(leftovers "$d")" "no .eof.* temp file may remain"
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
    assert_contains "$out" "fix-end-of-file: $d/keep.txt: command failed: command mv" \
        "a failed rename must name the file and the failing command"
    assert_equals "0" "$(leftovers "$d")" "temp file must be removed on failure"
}

# A symlink is skipped: the link stays a link and its target (which may live
# outside the repo) is not written through (#1896).
test_symlink_skipped() {
    local d rc=0 out kind=regular
    d=$(new_dir symlink)
    printf 'a' >"$d/target.txt"
    command ln -s target.txt "$d/link.txt"
    out=$(bash "$HOOK" "$d/link.txt" 2>&1) || rc=$?
    assert_equals "0" "$rc" "a symlink must be skipped, exit 0 (output: $out)"
    assert_equals "" "$out" "a skipped symlink must produce no output"
    [ -L "$d/link.txt" ] && kind=symlink
    assert_equals "symlink" "$kind" "the link must stay a symlink"
    assert_equals "target.txt" "$(command readlink "$d/link.txt")" \
        "the link must still point at its target"
    assert_equals "ax" "$(content_of "$d/target.txt")" \
        "the symlink target must not be modified"
    assert_equals "0" "$(leftovers "$d")" "no .eof.* temp file may remain"
}

# Dangling links and links to directories take the same skip (#1896).
test_odd_symlinks_skipped() {
    local d rc=0 out kinds
    d=$(new_dir oddlinks)
    command mkdir "$d/dir"
    command ln -s missing.txt "$d/dangling.txt"
    command ln -s dir "$d/dirlink"
    out=$(bash "$HOOK" "$d/dangling.txt" "$d/dirlink" 2>&1) || rc=$?
    assert_equals "0" "$rc" "odd symlinks must be skipped, exit 0 (output: $out)"
    assert_equals "" "$out" "skipped symlinks must produce no output"
    kinds=""
    [ -L "$d/dangling.txt" ] && kinds="${kinds}dangling "
    [ -L "$d/dirlink" ] && kinds="${kinds}dirlink"
    assert_equals "dangling dirlink" "$kinds" "both links must stay symlinks"
}

# A missing path and a real directory are skipped on their own (the `! -f`
# arm, not the symlink one), and don't mask a dirty file in the same batch.
test_missing_path_and_directory_skipped() {
    local d rc=0 out
    d=$(new_dir missingdir)
    command mkdir "$d/sub"
    printf 'a' >"$d/dirty.txt"
    out=$(bash "$HOOK" "$d/nope.txt" "$d/sub" "$d/dirty.txt" 2>&1) || rc=$?
    assert_equals "1" "$rc" "the dirty file must still be fixed (output: $out)"
    assert_equals "Fixed: $d/dirty.txt" "$out" \
        "a missing path and a directory must be skipped silently"
    assert_equals "0" "$(leftovers "$d")" "no .eof.* temp file may remain"
}

# A file of only newlines is text, not binary: its trailing blank lines are
# stripped to an empty file, as pre-commit's end-of-file-fixer does (#1896).
test_newline_only_file_is_truncated() {
    local d rc=0 out
    d=$(new_dir nlonly)
    printf '\n\n\n' >"$d/blank.txt"
    out=$(bash "$HOOK" "$d/blank.txt" 2>&1) || rc=$?
    assert_equals "1" "$rc" "a newline-only file must be fixed (output: $out)"
    assert_equals "x" "$(content_of "$d/blank.txt")" "the file must be truncated to empty"
    assert_equals "0" "$(leftovers "$d")" "no .eof.* temp file may remain"
}

# A failed mktemp must be reported once, as one line naming the file. Under
# `set -E` an unguarded $(...) fired the ERR trap twice (#1896 review).
test_mktemp_failure_is_one_line() {
    local d stub rc=0 out
    d=$(new_dir mktemperr)
    stub=$(new_dir mktemperr-stub)
    printf '#!/bin/sh\nexit 1\n' >"$stub/mktemp"
    command chmod +x "$stub/mktemp"
    printf 'a' >"$d/keep.txt"
    out=$(command env -u BASH_ENV PATH="$stub:$PATH" bash "$HOOK" "$d/keep.txt" 2>&1) || rc=$?
    assert_equals "2" "$rc" "a mktemp failure must exit 2"
    assert_equals "fix-end-of-file: $d/keep.txt: cannot create temp file" "$out" \
        "a mktemp failure must be exactly one line naming the file"
    assert_equals "ax" "$(content_of "$d/keep.txt")" "the original must be untouched"
    assert_equals "0" "$(leftovers "$d")" "no .eof.* temp file may remain"
}

# An unreadable file is an error naming the file, not a silent "binary"
# skip (#1896). Root reads through 0000, so skip there.
test_unreadable_file_is_an_error() {
    if [ "$(command id -u)" = "0" ]; then
        skip_test "root ignores 0000; unreadable behaviour is untestable"
        return 0
    fi
    local d rc=0 out
    d=$(new_dir unread)
    printf 'a' >"$d/secret.txt"
    command chmod 000 "$d/secret.txt"
    out=$(bash "$HOOK" "$d/secret.txt" 2>&1) || rc=$?
    command chmod 600 "$d/secret.txt"
    assert_equals "2" "$rc" "an unreadable file must exit 2 (output: $out)"
    assert_equals "fix-end-of-file: $d/secret.txt: cannot read file" "$out" \
        "the error must name the unreadable file"
    assert_equals "ax" "$(content_of "$d/secret.txt")" "the file must be untouched"
    assert_equals "0" "$(leftovers "$d")" "no .eof.* temp file may remain"
}

# The root-proof variant: grep reporting a read error (status 2) must not
# be read as "binary" (status 1).
test_grep_read_error_is_an_error() {
    local d stub rc=0 out
    d=$(new_dir grepq)
    stub=$(new_dir grepq-stub)
    printf '#!/bin/sh\nexit 2\n' >"$stub/grep"
    command chmod +x "$stub/grep"
    printf 'a' >"$d/keep.txt"
    out=$(command env -u BASH_ENV PATH="$stub:$PATH" bash "$HOOK" "$d/keep.txt" 2>&1) || rc=$?
    assert_equals "2" "$rc" "a grep read error must exit 2, not skip (output: $out)"
    assert_equals "fix-end-of-file: $d/keep.txt: cannot read file (grep status 2)" "$out" \
        "the error must name the file"
    assert_equals "ax" "$(content_of "$d/keep.txt")" "the original must be untouched"
    assert_equals "0" "$(leftovers "$d")" "no .eof.* temp file may remain"
}

# Relative names that look like options (`-x.txt`) or awk assignments
# (`a=b.txt`) must be processed as files (#1896).
test_option_like_filenames() {
    local d rc=0 out
    d=$(new_dir dashname)
    printf 'a' >"$d/-x.txt"
    printf 'b' >"$d/a=b.txt"
    out=$(cd "$d" && bash "$HOOK" -x.txt a=b.txt 2>&1) || rc=$?
    assert_equals "1" "$rc" "option-like names must be fixed, exit 1 (output: $out)"
    assert_equals "$(printf 'Fixed: -x.txt\nFixed: a=b.txt')" "$out" \
        "both files must be reported under their given names"
    assert_equals "$(printf 'a\nx')" "$(content_of "$d/-x.txt")" "-x.txt must be fixed"
    assert_equals "$(printf 'b\nx')" "$(content_of "$d/a=b.txt")" "a=b.txt must be fixed"
    assert_equals "0" "$(leftovers "$d")" "no .eof.* temp file may remain"
}

# An error on one file names that file, the rest of the batch is still
# fixed, and the batch exits 2 (#1896). The grep stub fails only bad.txt.
test_error_names_file_and_batch_continues() {
    local d stub rc=0 out
    d=$(new_dir batcherr)
    stub=$(new_dir batcherr-stub)
    command cat >"$stub/grep" <<STUB
#!/bin/sh
case "\$*" in *bad.txt*) exit 2 ;; esac
exec $(command -v grep) "\$@"
STUB
    command chmod +x "$stub/grep"
    printf 'a' >"$d/bad.txt"
    printf 'b' >"$d/good.txt"
    out=$(command env -u BASH_ENV PATH="$stub:$PATH" bash "$HOOK" "$d/bad.txt" "$d/good.txt" 2>&1) || rc=$?
    assert_equals "2" "$rc" "an error anywhere in the batch must exit 2 (output: $out)"
    assert_contains "$out" "fix-end-of-file: $d/bad.txt: cannot read file" \
        "the error must name the failing file"
    assert_contains "$out" "Fixed: $d/good.txt" "a later file must still be processed"
    assert_equals "$(printf 'b\nx')" "$(content_of "$d/good.txt")" \
        "the later file's fix must land"
    assert_equals "ax" "$(content_of "$d/bad.txt")" "the failing file must be untouched"
    assert_equals "0" "$(leftovers "$d")" "no .eof.* temp file may remain"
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
    assert_equals "-f %Lp $d/bsd.txt" "$(command cat "$stub/calls" 2>/dev/null)" \
        "the hook must fall back to BSD \`stat -f\` exactly once"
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
    assert_equals "fix-end-of-file: $d/keep.txt: cannot read file mode" "$out" \
        "a failed mode read must be one clear line naming the file (#1896)"
    assert_equals "0" "$(leftovers "$d")" "temp file must be removed on failure"
}

# stat exiting 0 with non-octal output (GNU `stat -f` prints a filesystem
# status block) must be rejected before it reaches chmod (#1896).
test_non_octal_mode_is_an_error() {
    local d stub rc=0 out
    d=$(new_dir badmode)
    stub=$(new_dir badmode-stub)
    printf '#!/bin/sh\nprintf "  File: x\\n    ID: 0 Namelen: 255\\n"\n' >"$stub/stat"
    command chmod +x "$stub/stat"
    printf 'a' >"$d/keep.txt"
    out=$(command env -u BASH_ENV PATH="$stub:$PATH" bash "$HOOK" "$d/keep.txt" 2>&1) || rc=$?
    assert_equals "2" "$rc" "a non-octal mode must exit 2"
    assert_equals "fix-end-of-file: $d/keep.txt: cannot read file mode" "$out" \
        "a non-octal mode must be one clear line, not chmod's error"
    assert_equals "ax" "$(content_of "$d/keep.txt")" "the original must be untouched"
    assert_equals "0" "$(leftovers "$d")" "temp file must be removed on failure"
}

# A per-file subshell killed outright (status 137, so no ERR trap and no
# die) must still fail the batch with a line naming the file. The awk stub
# SIGKILLs its parent, which is the hook's per-file subshell. No leftovers
# check: SIGKILL skips the EXIT trap, so the temp file is stranded by design.
test_killed_subshell_is_an_error() {
    local d stub rc=0 out
    d=$(new_dir killed)
    stub=$(new_dir killed-stub)
    printf '#!/bin/sh\nkill -9 "$PPID"\n' >"$stub/awk"
    command chmod +x "$stub/awk"
    printf 'a' >"$d/keep.txt"
    out=$(command env -u BASH_ENV PATH="$stub:$PATH" bash "$HOOK" "$d/keep.txt" 2>&1) || rc=$?
    assert_equals "2" "$rc" "a killed per-file subshell must exit 2"
    # bash adds its own "Killed" job notice first; the hook's line is last.
    assert_equals "fix-end-of-file: $d/keep.txt: error (status 137)" \
        "$(printf '%s\n' "$out" | command tail -n 1)" \
        "a killed per-file subshell must be reported naming the file"
    assert_equals "ax" "$(content_of "$d/keep.txt")" "the original must be untouched"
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
    assert_equals "fix-end-of-file: $d/keep.txt: cmp failed (status 2)" "$out" \
        "a cmp error must name the file"
    assert_equals "0" "$(leftovers "$d")" "temp file must be removed on failure"
}

# A name with spaces must reach every command as one argument.
test_filename_with_spaces() {
    local d rc=0 out
    d=$(new_dir spaces)
    printf 'a' >"$d/my file.txt"
    out=$(bash "$HOOK" "$d/my file.txt" 2>&1) || rc=$?
    assert_equals "1" "$rc" "a spaced name must be fixed, exit 1 (output: $out)"
    assert_equals "Fixed: $d/my file.txt" "$out" "the fix must report the full name"
    assert_equals "$(printf 'a\nx')" "$(content_of "$d/my file.txt")" "the fix must land"
    assert_equals "0" "$(leftovers "$d")" "no .eof.* temp file may remain"
}

# Alone, with no dirty file to set the status, a missing path and a
# directory are skipped: exit 0, no output.
test_missing_path_and_directory_alone_exit_0() {
    local d rc=0 out
    d=$(new_dir skiponly)
    command mkdir "$d/sub"
    out=$(bash "$HOOK" "$d/nope.txt" "$d/sub" 2>&1) || rc=$?
    assert_equals "0" "$rc" "skipped paths alone must exit 0 (output: $out)"
    assert_equals "" "$out" "skipped paths must produce no output"
}

# Error wins over fixed whatever the order: a dirty file followed by a
# failing one must exit 2, not the "fixed" 1. The grep stub fails bad.txt.
test_fixed_then_error_exits_2() {
    local d stub rc=0 out
    d=$(new_dir fixthenerr)
    stub=$(new_dir fixthenerr-stub)
    command cat >"$stub/grep" <<STUB
#!/bin/sh
case "\$*" in *bad.txt*) exit 2 ;; esac
exec $(command -v grep) "\$@"
STUB
    command chmod +x "$stub/grep"
    printf 'a' >"$d/dirty.txt"
    printf 'b' >"$d/bad.txt"
    out=$(command env -u BASH_ENV PATH="$stub:$PATH" bash "$HOOK" "$d/dirty.txt" "$d/bad.txt" 2>&1) || rc=$?
    assert_equals "2" "$rc" "fixed-then-error must exit 2, not 1 (output: $out)"
    assert_equals "$(printf 'Fixed: %s\nfix-end-of-file: %s: cannot read file (grep status 2)' "$d/dirty.txt" "$d/bad.txt")" \
        "$out" "both the fix and the error must be reported, in order"
    assert_equals "$(printf 'a\nx')" "$(content_of "$d/dirty.txt")" "the dirty file's fix must land"
    assert_equals "bx" "$(content_of "$d/bad.txt")" "the failing file must be untouched"
    assert_equals "0" "$(leftovers "$d")" "no .eof.* temp file may remain"
}

# awk fails after mktemp has created the temp file: exit 2 naming the file,
# original untouched, and the EXIT trap must remove the half-made temp file.
test_awk_failure_is_an_error() {
    local d stub rc=0 out first want
    d=$(new_dir awkerr)
    stub=$(new_dir awkerr-stub)
    printf '#!/bin/sh\nexit 1\n' >"$stub/awk"
    command chmod +x "$stub/awk"
    printf 'a' >"$d/keep.txt"
    out=$(command env -u BASH_ENV PATH="$stub:$PATH" bash "$HOOK" "$d/keep.txt" 2>&1) || rc=$?
    assert_equals "2" "$rc" "an awk failure must exit 2, not the \"fixed\" 1 (output: $out)"
    # $BASH_COMMAND carries the whole multi-line awk program; pin only the
    # stable prefix of line one, so editing the program can't break the test.
    want="fix-end-of-file: $d/keep.txt: command failed: command awk "
    first=$(printf '%s\n' "$out" | command head -n 1)
    assert_equals "$want" "${first:0:${#want}}" \
        "the error must name the file and the failing command"
    assert_not_contains "$out" "Fixed:" "an awk failure must not report a fix"
    assert_equals "ax" "$(content_of "$d/keep.txt")" "the original must be untouched"
    assert_equals "0" "$(leftovers "$d")" "the temp file must be removed on failure"
}

# An empty file is skipped before any work, so a logging grep stub must see
# only the non-empty file. Logging mktemp would not discriminate: without
# the `-s` skip, `grep -Iq ''` finds no line in an empty file and takes the
# binary skip before mktemp. Nor can test_mixed_batch, since the output is
# empty either way.
test_empty_file_skipped_before_grep() {
    local d stub rc=0
    d=$(new_dir emptyskip)
    stub=$(new_dir emptyskip-stub)
    command cat >"$stub/grep" <<STUB
#!/bin/sh
printf '%s\n' "\$*" >>"$stub/calls"
exec $(command -v grep) "\$@"
STUB
    command chmod +x "$stub/grep"
    : >"$d/empty.txt"
    printf 'a\n' >"$d/clean.txt"
    command env -u BASH_ENV PATH="$stub:$PATH" bash "$HOOK" "$d/empty.txt" "$d/clean.txt" \
        >/dev/null 2>&1 || rc=$?
    assert_equals "0" "$rc" "an empty and a clean file must exit 0"
    assert_equals "-Iq  $d/clean.txt" "$(command cat "$stub/calls" 2>/dev/null)" \
        "grep must run for the clean file only, never the empty one"
    assert_equals "0" "$(leftovers "$d")" "no .eof.* temp file may remain"
}

# Line numbers of non-comment lines in $1 that hardcode a tool path:
# /bin, /sbin, /usr/bin, /usr/sbin, /usr/local/{s,}bin or /opt/homebrew.
hardcoded_paths() {
    command grep -nE '(^|[^[:alnum:]_])(/(usr/(local/)?)?s?bin/[a-z]+|/opt/homebrew/)' "$1" |
        command grep -vE '^[0-9]+:[[:space:]]*#' | command cut -d: -f1 |
        command tr '\n' ' ' || true
}

# The root cause: absolute coreutils paths that don't exist on macOS.
test_no_hardcoded_coreutils_paths() {
    assert_equals "" "$(hardcoded_paths "$HOOK")" \
        "hook must not hardcode tool paths — macOS lacks /usr/bin/rm (#1879)"
}

# The scan must catch every prefix it claims to: one hardcoded call per
# prefix, each flagged, while comments and \`command\` calls are not.
test_hardcoded_path_scan_catches_all_prefixes() {
    local d
    d=$(new_dir regex)
    printf '%s\n' '#!/usr/bin/env bash' '# /usr/bin/rm in a comment is fine' \
        '/bin/rm -f x' '/sbin/ip a' '/usr/bin/mv a b' '/usr/sbin/chown a b' \
        '/usr/local/bin/gawk 1' '/usr/local/sbin/foo' 'x=$(/opt/homebrew/bin/gstat x)' \
        'command rm -f x' >"$d/hook.sh"
    assert_equals "3 4 5 6 7 8 9 " "$(hardcoded_paths "$d/hook.sh")" \
        "lines 3-9 (one per prefix) must be flagged, and only those"
}

run_test test_clean_file_passes_untouched "clean file exits 0, unchanged, no temp file"
run_test test_missing_newline_is_fixed "missing final newline is added, exit 1"
run_test test_trailing_blank_lines_collapsed "trailing blank lines collapse"
run_test test_mixed_batch "mixed batch: dirty wins, empty/binary skipped"
run_test test_mode_preserved "file mode survives the fix"
run_test test_readonly_clean_file_passes "read-only clean file exits 0"
run_test test_readonly_dirty_file_is_fixed "read-only dirty file is fixed, stays 0444"
run_test test_failed_rename_keeps_original "failed rename keeps original, removes temp file"
run_test test_symlink_skipped "symlink is skipped, link and target untouched"
run_test test_odd_symlinks_skipped "dangling and directory symlinks are skipped"
run_test test_missing_path_and_directory_skipped "missing path and real directory are skipped"
run_test test_newline_only_file_is_truncated "newline-only file is text, truncated to empty"
run_test test_mktemp_failure_is_one_line "mktemp failure is one error line"
run_test test_unreadable_file_is_an_error "unreadable file exits 2, names the file"
run_test test_grep_read_error_is_an_error "grep read error exits 2, not a binary skip"
run_test test_option_like_filenames "-x.txt and a=b.txt are processed as files"
run_test test_error_names_file_and_batch_continues "error names file, batch continues, exit 2"
run_test test_bsd_stat_fallback "BSD stat fallback keeps the mode"
run_test test_unreadable_mode_is_an_error "unreadable mode exits 2, keeps original"
run_test test_non_octal_mode_is_an_error "non-octal stat output exits 2 with one line"
run_test test_killed_subshell_is_an_error "killed per-file subshell exits 2, names the file"
run_test test_cmp_error_is_an_error "cmp error exits 2, keeps original"
run_test test_filename_with_spaces "filename with spaces is fixed"
run_test test_missing_path_and_directory_alone_exit_0 "missing path and directory alone exit 0"
run_test test_fixed_then_error_exits_2 "dirty file then failing file exits 2"
run_test test_awk_failure_is_an_error "awk failure exits 2, removes temp file"
run_test test_empty_file_skipped_before_grep "empty file is skipped before grep"
run_test test_no_hardcoded_coreutils_paths "no hardcoded coreutils paths"
run_test test_hardcoded_path_scan_catches_all_prefixes "hardcoded-path scan catches every prefix"

generate_report
