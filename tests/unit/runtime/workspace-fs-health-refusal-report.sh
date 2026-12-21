#!/usr/bin/env bash
# Unit tests for lib/runtime/42-workspace-fs-health.sh — how the discovery
# trust gate REPORTS its refusals (issue #916).
#
# Split out of workspace-fs-health.sh (#1934); sibling-file shape follows
# workspace-fs-health-index-lock.sh. Covers the unopenable-git-dir report (git's
# relayed reason: fatal-line preference, printable-ASCII neutralizing, capping,
# scratch-file handling) and the %q-escaping that stops an attacker-chosen name
# or git-dir path from forging a log line. Which entries the gate refuses at all
# stays in workspace-fs-health.sh's "Discovery trust boundary" section.

set -euo pipefail

# Source test framework
source "$(dirname "${BASH_SOURCE[0]}")/../../framework.sh"

# Initialize test framework
init_test_framework

# Test suite
test_suite "Workspace FS Health Refusal Report Tests"

# Shared fixtures: FS_HEALTH_SCRIPT, setup/teardown, make_repo,
# plant_git_pointer, run_fs_health_workspace, get_ignorecase_at,
# seed_outside_repo, run_test_with_setup. Sourced after init_test_framework —
# setup() reads TEST_SCRATCH_BASE.
source "$(dirname "${BASH_SOURCE[0]}")/../../framework/helpers/workspace-fs-health.sh"

test_unopenable_git_dir_is_reported() {
    # A `.git` pointer at nothing — a worktree whose owning repo was deleted —
    # passes discovery's `-e .git` test but git will not open it. That used to
    # drop the entry from the scan silently (issue #923); it must be reported,
    # and must not stop the scan reaching the repos beside it.
    #
    # TWO orphans, both required in the report: find walks in readdir order,
    # which is filesystem-dependent, so the healthy repo may well be walked
    # first and its repair proves nothing about an abort. What does is the
    # pair — a scan that stopped at the first unopenable entry leaves the other
    # one unreported, whatever the order.
    local ws="$TEST_TEMP_DIR/ws-unopenable"
    plant_git_pointer "$ws/orphan" "$TEST_TEMP_DIR/no-such-gitdir"
    plant_git_pointer "$ws/zz-orphan" "$TEST_TEMP_DIR/no-such-gitdir"
    make_repo "$ws/healthy"

    # The gate is handed the RESOLVED entry, so that is what it names —
    # canonicalize here so a symlinked TEST_TEMP_DIR cannot fail the match.
    local ws_real
    ws_real=$(cd "$ws" && pwd -P)

    local output
    output=$(run_fs_health_workspace "$ws" insensitive)

    assert_contains "$output" "$ws_real/orphan: git cannot open its git dir" \
        "An entry whose .git git will not open should be reported, not dropped silently"
    assert_contains "$output" "$ws_real/zz-orphan: git cannot open its git dir" \
        "Every unopenable entry should be reported, wherever it falls in the walk"
    assert_contains "$output" "(git: fatal: " \
        "The report should carry git's own reason, not a guess at the cause"
    assert_equals "true" "$(get_ignorecase_at "$ws/healthy")" \
        "A broken sibling must not stop the scan repairing the healthy repo"
}

test_unopenable_git_dir_at_workspace_root_is_reported() {
    # The root goes through the same gate, so a dangling pointer AT the root is
    # reported too — and the depth-1 repos under it are still discovered.
    local ws="$TEST_TEMP_DIR/ws-root-unopenable"
    plant_git_pointer "$ws" "$TEST_TEMP_DIR/no-such-root-gitdir"
    make_repo "$ws/healthy"

    local ws_real
    ws_real=$(cd "$ws" && pwd -P)

    local output
    output=$(run_fs_health_workspace "$ws" insensitive)

    assert_contains "$output" "$ws_real: git cannot open its git dir" \
        "An unopenable .git at the workspace root should be reported"
    assert_equals "true" "$(get_ignorecase_at "$ws/healthy")" \
        "A broken root .git must not stop discovery of the repos under it"
}

# The script's own log prefix, read from its source rather than hard-coded, so
# a planted name forges a line indistinguishable from a real one and the
# forged-line checks below follow the prefix if it is ever renamed.
# test_log_prefix_matches_the_script_output pins that this read is not empty.
fs_health_log_prefix() {
    command sed -n 's/^LOG_PREFIX="\(.*\)"$/\1/p' "$FS_HEALTH_SCRIPT"
}

# The number of lines of output $1 that open with "<LOG_PREFIX> FORGED" — a log
# line forged by a newline in a planted name. Compared as a literal string, not
# a regex: the prefix carries brackets.
count_forged_lines() {
    local output="$1" forged line n=0
    forged="$(fs_health_log_prefix) FORGED"
    while IFS= read -r line; do
        if [[ "$line" == "$forged"* ]]; then
            n=$((n + 1))
        fi
    done <<<"$output"
    command echo "$n"
}

test_log_prefix_matches_the_script_output() {
    # The forged-line checks are only as good as the prefix they look for: an
    # empty or stale read would make every one of them pass vacuously.
    local prefix
    prefix=$(fs_health_log_prefix)
    assert_not_empty "$prefix" "LOG_PREFIX should be readable from the script source"

    local output
    output=$(run_fs_health_workspace "$TEST_TEMP_DIR/no-such-workspace" insensitive)
    assert_contains "$output" "$prefix workspace root" \
        "The prefix read from the source should be the one the script prints"
}

test_unopenable_git_dir_report_escapes_the_name() {
    # The name is chosen by whoever can write under the workspace. Printed raw,
    # an embedded newline would forge a log line of the attacker's choosing;
    # %q keeps the whole name on the refusal's own line.
    local ws="$TEST_TEMP_DIR/ws-unopenable-forge"
    local name
    name=$'orphan\n'"$(fs_health_log_prefix) FORGED"
    plant_git_pointer "$ws/$name" "$TEST_TEMP_DIR/no-such-gitdir"

    local ws_real
    ws_real=$(cd "$ws" && pwd -P)

    local output
    output=$(run_fs_health_workspace "$ws" insensitive)

    # The escaped name itself, not just the message: a refusal that dropped or
    # blanked the name would still say "git cannot open" — anonymously (#923).
    assert_contains "$output" "$(command printf '%q' "$ws_real/$name"): git cannot open its git dir" \
        "The unopenable entry should be reported under its %q-escaped name"
    assert_equals "0" "$(count_forged_lines "$output")" \
        "An embedded newline must not start a forged log line"
}

test_unopenable_git_dir_report_neutralizes_git_reason() {
    # git's reason is relayed into the log, and it can quote attacker-chosen
    # paths. Current git already replaces control characters in its own error
    # text (measured: an ESC in the entry name comes back as '?'), so a real
    # git cannot exercise this layer — a stub can. It fails the trust gate's
    # rev-parse with a raw ESC and a newline-forged second line on stderr, the
    # shape an older git or a wrapper could emit; everything else is real git.
    # It also numbers its calls: the reason must come from the run that FAILED
    # (call 1), not from a re-run that a racing writer could have changed.
    local ws="$TEST_TEMP_DIR/ws-unopenable-reason"
    local stub="$TEST_TEMP_DIR/reason-git-stub"
    local counter="$TEST_TEMP_DIR/reason-git-calls"
    local real_git
    real_git=$(command -v git)
    command cat >"$stub" <<REASON_STUB_EOF
#!/bin/bash
if [ "\$3" = "rev-parse" ] && [ "\$4" = "--absolute-git-dir" ]; then
    n=\$(( \$(command cat "$counter" 2>/dev/null || command echo 0) + 1 ))
    command echo "\$n" >"$counter"
    command printf 'fatal: bad \\033[31mred call %s\\n$(fs_health_log_prefix) FORGED\\n' "\$n" >&2
    exit 128
fi
exec "$real_git" "\$@"
REASON_STUB_EOF
    command chmod +x "$stub"
    make_repo "$ws/victim"

    local output
    output=$(FS_HEALTH_GIT="$stub" run_fs_health_workspace "$ws" insensitive)

    assert_contains "$output" "(git: fatal: bad ?[31mred call 1)" \
        "git's first line, from the failing run itself, should be relayed with control characters neutralized"
    assert_equals "0" "$(count_forged_lines "$output")" \
        "A second line of git's reason must not reach the log as a forged line"
    assert_equals "0" "$(command printf '%s' "$output" | command grep -c $'\e' || true)" \
        "No raw ESC byte from git's reason may reach the log"
}

test_unopenable_git_dir_report_prefers_the_fatal_line() {
    # git can print `warning:` lines before the `fatal:` that explains the
    # failure; relaying the first line would name the warning as the reason.
    local ws="$TEST_TEMP_DIR/ws-unopenable-warning"
    local stub="$TEST_TEMP_DIR/warning-git-stub"
    local real_git
    real_git=$(command -v git)
    command cat >"$stub" <<WARNING_STUB_EOF
#!/bin/bash
if [ "\$3" = "rev-parse" ] && [ "\$4" = "--absolute-git-dir" ]; then
    command printf 'warning: unable to access config: Permission denied\\nfatal: the real reason\\n' >&2
    exit 128
fi
exec "$real_git" "\$@"
WARNING_STUB_EOF
    command chmod +x "$stub"
    make_repo "$ws/victim"

    local output
    output=$(FS_HEALTH_GIT="$stub" run_fs_health_workspace "$ws" insensitive)

    assert_contains "$output" "(git: fatal: the real reason)" \
        "The relayed reason should be git's fatal line, not a preceding warning"
}

# Write a git stub at $1 whose trust-gate rev-parse fails with the contents of
# file $2 as its stderr; every other call goes to real git.
make_reason_file_git_stub() {
    local stub="$1" reason_file="$2" real_git
    real_git=$(command -v git)
    command cat >"$stub" <<REASON_FILE_STUB_EOF
#!/bin/bash
if [ "\$3" = "rev-parse" ] && [ "\$4" = "--absolute-git-dir" ]; then
    command cat "$reason_file" >&2
    exit 128
fi
exec "$real_git" "\$@"
REASON_FILE_STUB_EOF
    command chmod +x "$stub"
}

# The reason relayed in the unopenable-git-dir refusal, from fs-health output $1.
relayed_git_reason() {
    command printf '%s\n' "$1" | command sed -n 's/^.*: git cannot open its git dir — not repairing (git: \(.*\))$/\1/p'
}

test_unopenable_git_dir_report_caps_git_reason() {
    # The reason quotes paths from the attacker-writable `gitdir:` pointer, so
    # a planted path must not flood the log line (issue #1932). The relayed
    # reason is the first 300 characters, marked as truncated.
    local ws="$TEST_TEMP_DIR/ws-unopenable-long"
    local stub="$TEST_TEMP_DIR/long-git-stub"
    local reason_file="$TEST_TEMP_DIR/long-reason"
    local head
    head="fatal: $(command printf 'A%.0s' $(command seq 293))"
    command printf '%sTAILMARK-BEYOND-THE-CAP\n' "$head" >"$reason_file"
    make_reason_file_git_stub "$stub" "$reason_file"
    make_repo "$ws/victim"

    local output
    output=$(FS_HEALTH_GIT="$stub" run_fs_health_workspace "$ws" insensitive)

    assert_equals "${head}…" "$(relayed_git_reason "$output")" \
        "An over-cap reason should be relayed as its first 300 characters plus a truncation mark"
    assert_not_contains "$output" "TAILMARK-BEYOND-THE-CAP" \
        "Nothing past the cap may reach the log"
}

test_unopenable_git_dir_report_keeps_at_cap_reason_whole() {
    # The boundary: a reason exactly at the cap is relayed whole and unmarked,
    # so the mark means something was actually dropped.
    local ws="$TEST_TEMP_DIR/ws-unopenable-atcap"
    local stub="$TEST_TEMP_DIR/atcap-git-stub"
    local reason_file="$TEST_TEMP_DIR/atcap-reason"
    local reason
    reason="fatal: $(command printf 'B%.0s' $(command seq 293))"
    command printf '%s\n' "$reason" >"$reason_file"
    make_reason_file_git_stub "$stub" "$reason_file"
    make_repo "$ws/victim"

    local output
    output=$(FS_HEALTH_GIT="$stub" run_fs_health_workspace "$ws" insensitive)

    assert_equals "$reason" "$(relayed_git_reason "$output")" \
        "A reason exactly at the cap should be relayed whole, with no truncation mark"
}

# Fail unless LC_ALL=C.UTF-8 really gives bash character semantics. On an image
# without that locale bash falls back to C with only a warning, and the
# "C.UTF-8" iteration of a locale loop would silently re-run the C case.
assert_utf8_locale_applies() {
    local utf8_len
    utf8_len=$(LC_ALL=C.UTF-8 bash -c 'x=$'"'"'\xc2\x9b'"'"'; command printf %s "${#x}"' 2>/dev/null)
    assert_equals "1" "$utf8_len" \
        "LC_ALL=C.UTF-8 must give character semantics, or the UTF-8 iteration tests nothing"
}

# N question marks — one per byte a neutralized control occupied.
question_marks() {
    local marks
    command printf -v marks '?%.0s' $(command seq "$1")
    command printf '%s' "$marks"
}

test_unopenable_git_dir_report_neutralizes_bidi_in_reason() {
    # Only printable ASCII may survive from git's reason (issue #1932):
    # [[:cntrl:]] misses the bidi controls (U+202E could visually reorder the
    # log line), the invisible format characters, and the C1 controls — as
    # UTF-8 pairs under C, and as lone 8-bit bytes (0x9B is CSI) under any
    # locale. Every byte of each must come back as '?', under C as well as
    # UTF-8: the runtime's locale is whatever the container started with.
    local ws="$TEST_TEMP_DIR/ws-unopenable-bidi"
    local stub="$TEST_TEMP_DIR/bidi-git-stub"
    local reason_file="$TEST_TEMP_DIR/bidi-reason"
    # All 32 C1 controls, U+0080-U+009F, as %b escapes of their UTF-8 pairs.
    local c1="" c1_i c1_hex
    for ((c1_i = 0x80; c1_i <= 0x9f; c1_i++)); do
        command printf -v c1_hex '%x' "$c1_i"
        c1+="\\xc2\\x$c1_hex"
    done
    # Groups: U+202E (the issue's case) | U+061C | U+200E-F | U+202A-D |
    # U+2066-9 | U+200B-D | U+2028-9 | U+2060 | U+FEFF | U+0080-U+009F |
    # lone 8-bit 0x80 0x85 0x9B 0x9F | U+00AD soft hyphen + U+E0001 tag.
    command printf 'fatal: a\xe2\x80\xaeb|\xd8\x9c|\xe2\x80\x8e\xe2\x80\x8f|\xe2\x80\xaa\xe2\x80\xab\xe2\x80\xac\xe2\x80\xad|\xe2\x81\xa6\xe2\x81\xa7\xe2\x81\xa8\xe2\x81\xa9|\xe2\x80\x8b\xe2\x80\x8c\xe2\x80\x8d|\xe2\x80\xa8\xe2\x80\xa9|\xe2\x81\xa0|\xef\xbb\xbf|%b|\x80\x85\x9b\x9f|\xc2\xad\xf3\xa0\x80\x81|end\n' "$c1" >"$reason_file"
    make_reason_file_git_stub "$stub" "$reason_file"
    make_repo "$ws/victim"

    local expected
    expected="fatal: a$(question_marks 3)b|$(question_marks 2)|$(question_marks 6)|$(question_marks 12)|$(question_marks 12)|$(question_marks 9)|$(question_marks 6)|$(question_marks 3)|$(question_marks 3)|$(question_marks 64)|$(question_marks 4)|$(question_marks 6)|end"

    assert_utf8_locale_applies
    local loc output reason
    for loc in C C.UTF-8; do
        output=$(LC_ALL="$loc" FS_HEALTH_GIT="$stub" run_fs_health_workspace "$ws" insensitive)
        reason=$(relayed_git_reason "$output")
        assert_equals "$expected" "$reason" \
            "Every non-printable-ASCII byte in git's reason should be relayed as '?' (LC_ALL=$loc)"
        assert_equals "0" "$(command printf '%s\n' "$reason" | LC_ALL=C command grep -c '[^ -~]' || true)" \
            "The relayed reason should be printable ASCII only (LC_ALL=$loc)"
    done
}

test_unopenable_git_dir_report_caps_after_neutralizing() {
    # A control straddling the cap: capping BEFORE neutralizing would cut
    # U+202E's three bytes apart, and the fragment would then be neutralized
    # together with the mark's own bytes. Neutralized first, its first '?'
    # lands exactly at byte 300 and the mark follows intact.
    local ws="$TEST_TEMP_DIR/ws-unopenable-straddle"
    local stub="$TEST_TEMP_DIR/straddle-git-stub"
    local reason_file="$TEST_TEMP_DIR/straddle-reason"
    local head
    head="fatal: $(command printf 'C%.0s' $(command seq 292))"
    command printf '%s\xe2\x80\xaeTAIL\n' "$head" >"$reason_file"
    make_reason_file_git_stub "$stub" "$reason_file"
    make_repo "$ws/victim"

    assert_utf8_locale_applies
    local loc output
    for loc in C C.UTF-8; do
        output=$(LC_ALL="$loc" FS_HEALTH_GIT="$stub" run_fs_health_workspace "$ws" insensitive)
        assert_equals "${head}?…" "$(relayed_git_reason "$output")" \
            "A control straddling the cap should be neutralized, then the reason cut at 300 bytes (LC_ALL=$loc)"
    done
}

test_unopenable_git_dir_report_escapes_bidi_in_the_name() {
    # The entry name is printed with %q on the same line, and under a UTF-8
    # locale bash's %q leaves U+202E raw — a planted directory name would then
    # reorder the line the reason neutralization just protected (issue #1932).
    local ws="$TEST_TEMP_DIR/ws-unopenable-bidi-name"
    plant_git_pointer "$ws/dir"$'\xe2\x80\xae'"name" "$TEST_TEMP_DIR/no-such-gitdir"

    assert_utf8_locale_applies
    local output
    output=$(LC_ALL=C.UTF-8 run_fs_health_workspace "$ws" insensitive)

    assert_contains "$output" "dir\\342\\200\\256name': git cannot open its git dir" \
        "The planted name should be reported with its bidi bytes escaped"
    assert_equals "0" "$(command printf '%s' "$output" | LC_ALL=C command grep -c $'\xe2\x80\xae' || true)" \
        "No raw U+202E from the planted name may reach the log"
}

test_unopenable_git_dir_report_without_scratch_file() {
    # With no scratch file for git's stderr the refusal must still happen, and
    # must say the reason was not captured rather than that git gave none.
    local ws="$TEST_TEMP_DIR/ws-unopenable-notmp"
    plant_git_pointer "$ws/orphan" "$TEST_TEMP_DIR/no-such-gitdir"

    local output
    output=$(TMPDIR="$TEST_TEMP_DIR/no-such-tmpdir" run_fs_health_workspace "$ws" insensitive)

    assert_contains "$output" "orphan: git cannot open its git dir" \
        "The refusal should still be reported when no scratch file can be made"
    assert_contains "$output" "(git: reason not captured: no scratch file)" \
        "A missing scratch file should be named, not passed off as git saying nothing"
}

test_unopenable_git_dir_report_falls_back_to_the_first_line() {
    # With no `fatal:` line at all, the reason is git's FIRST line — not
    # nothing, and not the "no error output" default reserved for silence.
    local ws="$TEST_TEMP_DIR/ws-unopenable-nofatal"
    local stub="$TEST_TEMP_DIR/nofatal-git-stub"
    local reason_file="$TEST_TEMP_DIR/nofatal-reason"
    command printf 'error: x\nerror: second line\n' >"$reason_file"
    make_reason_file_git_stub "$stub" "$reason_file"
    make_repo "$ws/victim"

    local output
    output=$(FS_HEALTH_GIT="$stub" run_fs_health_workspace "$ws" insensitive)

    assert_contains "$output" "victim: git cannot open its git dir — not repairing (git: error: x)" \
        "Without a fatal: line the relayed reason should be git's first line"
}

test_unopenable_git_dir_report_names_empty_stderr() {
    # git failing with nothing on stderr is reported as exactly that, rather
    # than as an empty "(git: )" that reads like a dropped reason.
    local ws="$TEST_TEMP_DIR/ws-unopenable-silent"
    local stub="$TEST_TEMP_DIR/silent-git-stub"
    local reason_file="$TEST_TEMP_DIR/silent-reason"
    : >"$reason_file"
    make_reason_file_git_stub "$stub" "$reason_file"
    make_repo "$ws/victim"

    local output
    output=$(FS_HEALTH_GIT="$stub" run_fs_health_workspace "$ws" insensitive)

    assert_contains "$output" "victim: git cannot open its git dir — not repairing (git: no error output)" \
        "A git that fails silently should be reported as giving no error output"
}

test_trust_gate_closes_its_scratch_descriptor_per_entry() {
    # Each trust-gate call opens a descriptor on its scratch file. If it is not
    # closed per entry, every scanned repo leaks one, and git — which inherits
    # the descriptors — sees the count climb. A stub records the count it
    # inherits on every trust-gate rev-parse; across several repos it must not
    # grow. Every repo here is healthy, so each call takes the same path.
    local ws="$TEST_TEMP_DIR/ws-fd-leak"
    local stub="$TEST_TEMP_DIR/fdcount-git-stub"
    local counts="$TEST_TEMP_DIR/fdcount-log"
    local real_git
    real_git=$(command -v git)
    command cat >"$stub" <<FDCOUNT_STUB_EOF
#!/bin/bash
if [ "\$3" = "rev-parse" ] && [ "\$4" = "--absolute-git-dir" ]; then
    command ls /proc/\$\$/fd | command wc -l >>"$counts"
fi
exec "$real_git" "\$@"
FDCOUNT_STUB_EOF
    command chmod +x "$stub"
    local i
    for i in 1 2 3 4 5; do
        make_repo "$ws/repo$i"
    done

    FS_HEALTH_GIT="$stub" run_fs_health_workspace "$ws" insensitive >/dev/null

    assert_equals "5" "$(command wc -l <"$counts" | command tr -d ' ')" \
        "The stub should have seen one trust-gate rev-parse per repo"
    assert_equals "1" "$(command sort -u "$counts" | command wc -l | command tr -d ' ')" \
        "The descriptor count git inherits must not grow from one repo to the next"
}

test_unopenable_git_dir_report_when_scratch_file_cannot_be_opened() {
    # The other half of "no scratch file": mktemp succeeds but the descriptor
    # cannot be opened on it. bash allocates {var} descriptors from 10 up, so a
    # descriptor limit of 10 fails exactly that exec while mktemp, rm and git
    # (all under it) still run. The refusal must still happen with the
    # not-captured reason, and the scratch file must not be left in TMPDIR.
    # Both no-scratch branches print the same reason, so the TMPDIR check is
    # what tells them apart: removing the unlink after a failed exec fails this
    # test (mutation-checked), which a mktemp failure could never do.
    local ws="$TEST_TEMP_DIR/ws-unopenable-noexec"
    local tmp="$TEST_TEMP_DIR/noexec-tmpdir"
    command mkdir -p "$tmp"
    plant_git_pointer "$ws/orphan" "$TEST_TEMP_DIR/no-such-gitdir"

    local output
    output=$(ulimit -n 10 && TMPDIR="$tmp" run_fs_health_workspace "$ws" insensitive)

    assert_contains "$output" "orphan: git cannot open its git dir — not repairing (git: reason not captured: no scratch file)" \
        "A scratch file that cannot be opened should be named, not passed off as git saying nothing"
    assert_equals "" "$(command ls -A "$tmp")" \
        "A scratch file that could not be opened must still be removed"
}

test_killed_scan_leaves_no_scratch_file() {
    # The scan can be killed while git runs (a stalled bind mount, a container
    # stopped mid-boot). The scratch file holding git's stderr must already be
    # gone from $TMPDIR by then, or every such kill leaves one behind.
    local ws="$TEST_TEMP_DIR/ws-unopenable-kill"
    local tmp="$TEST_TEMP_DIR/kill-tmpdir"
    local started="$TEST_TEMP_DIR/kill-git-started"
    local stub="$TEST_TEMP_DIR/hanging-git-stub"
    local real_git
    real_git=$(command -v git)
    command mkdir -p "$tmp"
    command cat >"$stub" <<HANG_STUB_EOF
#!/bin/bash
if [ "\$3" = "rev-parse" ] && [ "\$4" = "--absolute-git-dir" ]; then
    command printf '%s\n' "\$\$" >"$started"
    exec /usr/bin/sleep 30
fi
exec "$real_git" "\$@"
HANG_STUB_EOF
    command chmod +x "$stub"
    make_repo "$ws/victim"

    (
        unset PROJECT_ROOT 2>/dev/null || true
        export WORKSPACE_ROOT="$ws" FS_CASE_STATE=insensitive TMPDIR="$tmp"
        export SKIP_CASE_CHECK=false SKIP_CASE_FIX=false FS_HEALTH_ENV_FILE
        export FS_HEALTH_STAT=/usr/bin/stat FS_HEALTH_GIT="$stub" FS_HEALTH_XATTR_PROBE=""
        exec bash "$FS_HEALTH_SCRIPT" >/dev/null 2>&1
    ) &
    local scan_pid=$!

    local _
    for _ in $(command seq 1 100); do
        [ -s "$started" ] && break
        /usr/bin/sleep 0.1
    done
    assert_file_exists "$started" "The stub git should be running when the scan is killed"

    local left_while_running
    left_while_running=$(command ls -A "$tmp")
    kill -TERM "$scan_pid" 2>/dev/null || true
    wait "$scan_pid" 2>/dev/null || true
    kill -TERM "$(command cat "$started" 2>/dev/null)" 2>/dev/null || true

    assert_equals "" "$left_while_running" \
        "No scratch file may exist in TMPDIR while git runs"
    assert_equals "" "$(command ls -A "$tmp")" \
        "Killing the scan mid-git must leave no scratch file behind"
}

test_trust_gate_refusals_escape_planted_names() {
    # The sibling refusals print names an attacker chooses too: the depth-1
    # symlink, and the entry plus the git dir its planted pointer names. None
    # may let an embedded newline start a forged log line.
    local ws="$TEST_TEMP_DIR/ws-refusal-forge"
    local prefix link_name ptr_name
    prefix=$(fs_health_log_prefix)
    link_name=$'link\n'"$prefix FORGED-LINK"
    ptr_name=$'evil\n'"$prefix FORGED-PTR"
    seed_outside_repo
    command mkdir -p "$ws"
    command ln -s "$OUTSIDE_REPO" "$ws/$link_name"
    plant_git_pointer "$ws/$ptr_name" "$OUTSIDE_REPO/.git"

    # Discovery walks the resolved root, and the gate is handed the resolved
    # entry, so both refusals name paths under it.
    local ws_real
    ws_real=$(cd "$ws" && pwd -P)

    local output
    output=$(run_fs_health_workspace "$ws" insensitive)

    assert_contains "$output" "$(command printf '%q' "$ws_real/$link_name") is a symlink" \
        "The planted symlink should be refused under its %q-escaped name"
    assert_contains "$output" "$(command printf '%q' "$ws_real/$ptr_name"): git dir " \
        "The planted pointer's refusal should carry its %q-escaped name"
    assert_contains "$output" "is neither this entry's own .git" \
        "The planted pointer should reach the neither-own-nor-registered refusal"
    assert_equals "0" "$(count_forged_lines "$output")" \
        "No refusal may let an embedded newline start a forged log line"
}

test_trust_gate_refusal_escapes_planted_git_dir_path() {
    # The pointer's TARGET is attacker-chosen too, not just the entry name: a
    # git dir whose own path carries a newline must not forge a log line
    # through the "%q" git-dir slot of the refusal.
    local ws="$TEST_TEMP_DIR/ws-gitdir-forge"
    local victim
    victim="$TEST_TEMP_DIR/"$'victim\n'"$(fs_health_log_prefix) FORGED-GITDIR"
    make_repo "$victim"
    command mkdir -p "$ws"
    plant_git_pointer "$ws/evil" "$victim/.git"

    local output
    output=$(run_fs_health_workspace "$ws" insensitive)

    # The git-dir slot itself, escaped: a refusal that dropped or blanked it
    # would still say "is neither" and still forge nothing.
    local victim_real
    victim_real=$(cd "$victim" && pwd -P)
    assert_contains "$output" "git dir $(command printf '%q' "$victim_real/.git") is neither this entry's own .git" \
        "The pointer at the newline-named git dir should reach the refusal, naming that git dir %q-escaped"
    assert_equals "0" "$(count_forged_lines "$output")" \
        "A newline in the planted git-dir path must not forge a log line"
}

test_registered_to_refusal_escapes_planted_name() {
    # The "registered to" refusal prints the entry AND the back-pointer path
    # read from a pointer file; both are attacker-chosen. Same fixture as
    # test_git_dir_registered_to_another_entry_is_refused (workspace-fs-health.sh),
    # with an impostor whose name carries a newline: the refusal
    # must be reached and must not let that newline start a forged log line.
    local ws="$TEST_TEMP_DIR/ws-misregistered-forge"
    make_repo "$ws/repo"
    command echo "x" >"$ws/repo/f.txt"
    git -C "$ws/repo" add -A >/dev/null 2>&1
    git -C "$ws/repo" commit -qm "seed" >/dev/null 2>&1
    git -C "$ws/repo" worktree add -q "$ws/real-wt" -b mis-forge-branch >/dev/null 2>&1

    local wt_gitdir
    wt_gitdir=$(git -C "$ws/real-wt" rev-parse --absolute-git-dir 2>/dev/null)
    local name
    name=$'impostor\n'"$(fs_health_log_prefix) FORGED-REG"
    plant_git_pointer "$ws/$name" "$wt_gitdir"

    local ws_real
    ws_real=$(cd "$ws" && pwd -P)

    local output
    output=$(run_fs_health_workspace "$ws" sensitive)

    # Every slot of the refusal, escaped: the entry, the git dir it points at,
    # and the entry that git dir is actually registered to.
    local wt_gitdir_real
    wt_gitdir_real=$(cd "$wt_gitdir" && pwd -P)
    assert_contains "$output" "$(command printf '%q' "$ws_real/$name"): git dir $(command printf '%q' "$wt_gitdir_real") is registered to $(command printf '%q' "$ws_real/real-wt/.git"), not to this entry" \
        "The registered-to refusal should name the impostor, its git dir and the real owner, all %q-escaped"
    assert_equals "0" "$(count_forged_lines "$output")" \
        "The registered-to refusal must not let an embedded newline forge a log line"
}

# ============================================================================
# Run all tests
# ============================================================================

run_test_with_setup test_log_prefix_matches_the_script_output "The derived log prefix is the one the script prints"
run_test_with_setup test_unopenable_git_dir_is_reported "A .git git cannot open is reported, not dropped"
run_test_with_setup test_unopenable_git_dir_at_workspace_root_is_reported "An unopenable .git at the workspace root is reported"
run_test_with_setup test_unopenable_git_dir_report_escapes_the_name "The unopenable-git-dir report escapes the name"
run_test_with_setup test_unopenable_git_dir_report_neutralizes_git_reason "The unopenable report neutralizes git's reason"
run_test_with_setup test_unopenable_git_dir_report_prefers_the_fatal_line "The unopenable report prefers git's fatal line"
run_test_with_setup test_unopenable_git_dir_report_caps_git_reason "The unopenable report caps git's reason"
run_test_with_setup test_unopenable_git_dir_report_keeps_at_cap_reason_whole "The unopenable report keeps an at-cap reason whole"
run_test_with_setup test_unopenable_git_dir_report_neutralizes_bidi_in_reason "The unopenable report relays only printable ASCII"
run_test_with_setup test_unopenable_git_dir_report_caps_after_neutralizing "The unopenable report caps after neutralizing"
run_test_with_setup test_unopenable_git_dir_report_escapes_bidi_in_the_name "The unopenable report escapes bidi in the name"
run_test_with_setup test_unopenable_git_dir_report_without_scratch_file "The unopenable report names a missing scratch file"
run_test_with_setup test_unopenable_git_dir_report_falls_back_to_the_first_line "Without a fatal: line the report relays git's first line"
run_test_with_setup test_unopenable_git_dir_report_names_empty_stderr "The unopenable report names silent git stderr"
run_test_with_setup test_trust_gate_closes_its_scratch_descriptor_per_entry "The trust gate leaks no descriptor per repo"
run_test_with_setup test_unopenable_git_dir_report_when_scratch_file_cannot_be_opened "The unopenable report names an unopenable scratch file"
run_test_with_setup test_killed_scan_leaves_no_scratch_file "Killing the scan mid-git leaves no scratch file"
run_test_with_setup test_trust_gate_refusals_escape_planted_names "Trust-gate refusals escape planted names"
run_test_with_setup test_trust_gate_refusal_escapes_planted_git_dir_path "A refusal escapes a planted git-dir path"
run_test_with_setup test_registered_to_refusal_escapes_planted_name "The registered-to refusal escapes a planted name"

# Generate test report
generate_report
