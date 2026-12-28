#!/usr/bin/env bash
# Behavioural tests for bin/lib/ci-gates.sh: the auto-patch MSRV guard and
# test-pr's `ALL` fallback (#1876), and the auto-patch hold marker (#792), which
# only syntax linters used to check.
#
# Every case records the predicate's exact return code. A plain true/false check
# would accept a grep error (2) or a missing function (127) as "false", which is
# the direction that lets an MSRV change ship.
#
# The case tables take the library path as an argument, so the mutation tests
# run the same cases against a broken scratch copy and require them to differ.

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../../../framework.sh"

init_test_framework

test_suite "Bin Lib ci-gates Tests"

LIB="$PROJECT_ROOT/bin/lib/ci-gates.sh"
AUTO_PATCH="$PROJECT_ROOT/.github/workflows/auto-patch.yml"
TEST_PR="$PROJECT_ROOT/.github/workflows/test-pr.yml"

# rc_of LABEL CMD... — print "LABEL=<return code>".
rc_of() {
    local label="$1" rc=0
    shift
    "$@" || rc=$?
    command printf '%s=%s\n' "$label" "$rc"
}

# An early MSRV line followed by ~270 KB, well past a 64 KiB pipe buffer: the
# shape where `producer | grep -q` takes SIGPIPE under pipefail (SC2337).
large_early_diff() {
    command printf '+rust-version = "1.99"\n'
    command awk 'BEGIN { for (i = 0; i < 10000; i++) print "+padding-line = \"" i "\"" }'
}

# msrv_table LIB — run the MSRV cases against LIB in a strict subshell.
msrv_table() (
    set -euo pipefail
    # shellcheck source=bin/lib/ci-gates.sh
    source "$1"
    rc_of added-rust-version msrv_changed $'@@ -12 +12 @@\n+rust-version = "1.99"'
    rc_of removed-msrv msrv_changed $'@@ -3 +2,0 @@\n-msrv = "1.99"'
    # rust-version appears, but only as an unchanged context line.
    rc_of other-keys-only msrv_changed $' rust-version = "1.99"\n-edition = "2021"\n+edition = "2024"'
    rc_of empty msrv_changed ""
    rc_of large-early-match msrv_changed "$(large_early_diff)"
)

MSRV_EXPECTED='added-rust-version=0
removed-msrv=0
other-keys-only=1
empty=1
large-early-match=0'

# all_table LIB — run the ALL cases against LIB in a strict subshell.
all_table() (
    set -euo pipefail
    # shellcheck source=bin/lib/ci-gates.sh
    source "$1"
    rc_of all-alone tier_is_all "ALL"
    rc_of all-among-others tier_is_all $'python\nALL\nnode'
    rc_of substring-lower tier_is_all "install-all"
    rc_of substring-upper tier_is_all $'python\ninstall-ALL'
    rc_of empty tier_is_all ""
)

ALL_EXPECTED='all-alone=0
all-among-others=0
substring-lower=1
substring-upper=1
empty=1'

# mutate SED_EXPR — print the path of a mutated scratch copy of LIB. Returns 1
# if the expression changed nothing, so a stale mutation cannot pass quietly.
mutate() {
    local copy="$TEST_TEMP_DIR/ci-gates.mutant.sh"
    command sed "$1" "$LIB" >"$copy"
    if command cmp -s "$LIB" "$copy"; then
        return 1
    fi
    command printf '%s\n' "$copy"
}

test_msrv_changed_cases() {
    assert_equals "$MSRV_EXPECTED" "$(msrv_table "$LIB")" "msrv_changed return codes"
}

test_tier_is_all_cases() {
    assert_equals "$ALL_EXPECTED" "$(all_table "$LIB")" "tier_is_all return codes"
}

# The lines as they are really written: a reformat (say `rust-version="1.99"`)
# would slip past the regex and disarm the guard.
test_msrv_matches_live_manifests() {
    local rust_line msrv_line
    rust_line=$(command grep -E '^[[:space:]]*rust-version[[:space:]]*=' "$PROJECT_ROOT/Cargo.toml" || true)
    msrv_line=$(command grep -E '^[[:space:]]*msrv[[:space:]]*=' "$PROJECT_ROOT/clippy.toml" || true)
    assert_not_empty "$rust_line" "Cargo.toml declares rust-version"
    assert_not_empty "$msrv_line" "clippy.toml declares msrv"
    # shellcheck source=bin/lib/ci-gates.sh
    source "$LIB"
    assert_equals "live=0" "$(rc_of live msrv_changed "+$rust_line")" "guard sees the live rust-version line"
    assert_equals "live=0" "$(rc_of live msrv_changed "+$msrv_line")" "guard sees the live msrv line"
}

test_inverted_predicates_fail_the_tables() {
    local mutant
    mutant=$(mutate '/^msrv_changed()/,/^}/s/command grep/! command grep/') || {
        fail_test "msrv_changed mutation did not apply"
        return
    }
    assert_equals 'added-rust-version=1
removed-msrv=1
other-keys-only=0
empty=0
large-early-match=1' "$(msrv_table "$mutant")" "inverting msrv_changed flips every case"

    mutant=$(mutate '/^tier_is_all()/,/^}/s/command grep/! command grep/') || {
        fail_test "tier_is_all mutation did not apply"
        return
    }
    assert_equals 'all-alone=1
all-among-others=1
substring-lower=0
substring-upper=0
empty=0' "$(all_table "$mutant")" "inverting tier_is_all flips every case"
}

# Dropping -x turns the whole-line match into a substring match.
test_substring_match_fails_the_table() {
    local mutant
    mutant=$(mutate 's/grep -Fxq/grep -Fq/') || {
        fail_test "-x mutation did not apply"
        return
    }
    assert_equals 'all-alone=0
all-among-others=0
substring-lower=1
substring-upper=0
empty=1' "$(all_table "$mutant")" "only the upper-case substring case catches a lost -x"
}

# run_block FILE LINE — print the `run: |` block of FILE that holds exactly LINE,
# indent stripped. Each block is its own shell, so only lines in the same block
# can feed the call.
run_block() {
    # ENVIRON, not -v: awk would expand the backslashes in LINE.
    WANT="$2" command awk '
        { sub(/^ +/, "") }
        $0 == "run: |" { if (found) exit; block = "" }
        { block = block $0 "\n" }
        $0 == ENVIRON["WANT"] { found = 1 }
        END { if (found) printf "%s", block }' "$1"
}

# line_no TEXT LINE [AFTER] — number of the first line of TEXT past line AFTER
# that is exactly LINE; empty when there is none.
line_no() {
    WANT="$2" AFTER="${3:-0}" command awk \
        'NR > ENVIRON["AFTER"] + 0 && $0 == ENVIRON["WANT"] { print NR; exit }' <<<"$1"
}

# assert_wired FILE INPUT CALL ACTION — one step of FILE sources the helper, sets
# the predicate's input with exactly INPUT, then opens an `if` with exactly CALL
# whose branch runs exactly ACTION. A lost INPUT hands the predicate empty text,
# which reads as "false"; a lost ACTION makes a "true" do nothing.
assert_wired() {
    local file="$1" input="$2" call="$3" action="$4"
    local name block source_line input_line call_line action_line branch_end
    name=$(command basename "$file")
    block=$(run_block "$file" "if $call; then")
    assert_not_empty "$block" "$name branches on $call"
    call_line=$(line_no "$block" "if $call; then")
    source_line=$(line_no "$block" 'source bin/lib/ci-gates.sh')
    input_line=$(line_no "$block" "$input")
    action_line=$(line_no "$block" "$action" "${call_line:-0}")
    # The true branch ends at the first else/elif/fi, not only at `fi`.
    branch_end=$(AFTER="${call_line:-0}" command awk \
        'NR > ENVIRON["AFTER"] + 0 && /^(else|elif .*|fi)$/ { print NR; exit }' <<<"$block")
    assert_not_empty "$source_line" "$name sources ci-gates.sh in the same step"
    assert_not_empty "$input_line" "$name sets the input in the same step with: $input"
    assert_not_empty "$action_line" "$name acts on a match with: $action"
    assert_less_than "${source_line:-0}" "${call_line:-0}" "$name sources the helper before the call"
    assert_less_than "${input_line:-0}" "${call_line:-0}" "$name sets the input before the call"
    assert_less_than "${action_line:-0}" "${branch_end:-0}" "$name acts inside the true branch"
}

# wired_failures STEPS — run assert_wired over a scratch workflow holding STEPS and
# print the message of each failed assertion. The caller's $(...) is a subshell,
# so an expected failure never marks the test itself as failed.
wired_failures() {
    local file="$TEST_TEMP_DIR/wired.yml"
    command printf '%s\n' "$1" >"$file"
    { assert_wired "$file" 'IN=$(produce)' 'pred "$IN"' 'exit 1' || true; } 2>&1 |
        command sed -n 's/^ *Message: *//p'
}

# assert_wired guards the workflows, so each way it can be fooled needs a case.
test_wiring_check_rejects_broken_steps() {
    local src='source bin/lib/ci-gates.sh' in='IN=$(produce)' call='if pred "$IN"; then'
    local nl=$'\n'
    assert_empty "$(wired_failures "run: |$nl$src$nl$in$nl$call${nl}exit 1${nl}fi")" \
        "a correctly wired step passes"
    assert_equals "wired.yml sources ci-gates.sh in the same step" \
        "$(wired_failures "run: |$nl$in$nl$call${nl}exit 1${nl}fi")" "missing source is caught"
    assert_equals "wired.yml sets the input in the same step with: $in" \
        "$(wired_failures "run: |$nl$in${nl}run: |$nl$src$nl$call${nl}exit 1${nl}fi")" \
        "input set in an earlier step is caught"
    assert_equals "wired.yml sets the input before the call" \
        "$(wired_failures "run: |$nl$src$nl$call${nl}exit 1${nl}fi$nl$in")" "input set after the call is caught"
    assert_equals "wired.yml acts inside the true branch" \
        "$(wired_failures "run: |$nl$src$nl$in$nl$call${nl}true${nl}else${nl}exit 1${nl}fi")" \
        "action in the else branch is caught"
}

test_workflows_use_the_helpers() {
    # shellcheck disable=SC2016  # literal workflow text, not expansions
    assert_wired "$AUTO_PATCH" \
        'MSRV_DIFF=$(git diff -- Cargo.toml clippy.toml)' 'msrv_changed "$MSRV_DIFF"' 'exit 1'
    # shellcheck disable=SC2016
    assert_wired "$TEST_PR" \
        'OUT=$(printf '"'%s\\n'"' "${DIFF}" | ./tests/changed_features.sh --files=-)' \
        'tier_is_all "${OUT}"' 'echo "mode=full"'

    local inline
    inline=$(command grep -nE 'grep .*(rust-version\|msrv|"ALL")' "$AUTO_PATCH" "$TEST_PR" || true)
    assert_empty "$inline" "no inline copy of either predicate remains"
}

# round_trip LIB — write each flag combination with hold_marker, read it back
# from inside a commit message with hold_outputs, one line per combination.
round_trip() (
    set -euo pipefail
    # shellcheck source=bin/lib/ci-gates.sh
    source "$1"
    local gpg skips line out
    for gpg in false true; do
        for skips in false true; do
            line=$(hold_marker "gpg_keys_changed=$gpg" "updates_skipped=$skips" 2>/dev/null) || line="WRITE-FAILED"
            out=$(hold_outputs $'chore: x\n\nbody\n\n'"$line" 2>/dev/null) || out="READ-FAILED"
            command printf '%s | %s\n' "$line" "${out//$'\n'/ }"
        done
    done
)

ROUND_TRIP_EXPECTED='Auto-Patch-Holds: none | gpg_keys_changed=false updates_skipped=false
Auto-Patch-Holds: updates_skipped | gpg_keys_changed=false updates_skipped=true
Auto-Patch-Holds: gpg_keys_changed | gpg_keys_changed=true updates_skipped=false
Auto-Patch-Holds: gpg_keys_changed,updates_skipped | gpg_keys_changed=true updates_skipped=true'

test_hold_round_trip() {
    assert_equals "$ROUND_TRIP_EXPECTED" "$(round_trip "$LIB")" "every flag combination survives the round trip"
}

# rejected CMD... — print "<rc>|<stdout>|<stderr>" so a case pins the cause, not
# just that something failed.
rejected() {
    local rc=0 out
    out=$("$@" 2>"$TEST_TEMP_DIR/err") || rc=$?
    command printf '%s|%s|%s\n' "$rc" "$out" "$(<"$TEST_TEMP_DIR/err")"
}

test_hold_outputs_fails_closed() {
    # shellcheck source=bin/lib/ci-gates.sh
    source "$LIB"
    local none='1||hold_outputs: no Auto-Patch-Holds line in the commit messages'
    assert_equals "$none" "$(rejected hold_outputs "")" "empty message"
    assert_equals "$none" \
        "$(rejected hold_outputs $'⚠️ GPG Key Changes Detected:\n⚠️ Some version updates were skipped')" \
        "warning prose is not a marker"
    assert_equals "$none" "$(rejected hold_outputs "see Auto-Patch-Holds: none")" "marker must start the line"
    assert_equals '1||hold_outputs: more than one Auto-Patch-Holds line in the commit messages' \
        "$(rejected hold_outputs $'Auto-Patch-Holds: none\nAuto-Patch-Holds: updates_skipped')" "two markers"
    local value
    for value in "" "bogus" "none,updates_skipped" "updates_skipped," "gpg_keys_changed updates_skipped"; do
        local bad="$value"
        case "$value" in
            none,*) bad="none" ;;
            *,) bad="" ;;
        esac
        assert_equals "1||hold_outputs: unknown flag '$bad' in: Auto-Patch-Holds: $value" \
            "$(rejected hold_outputs "Auto-Patch-Holds: $value")" "value '$value'"
    done
}

# A fix commit pushed onto the patch branch has no marker of its own.
test_hold_outputs_reads_several_commits() {
    # shellcheck source=bin/lib/ci-gates.sh
    source "$LIB"
    assert_equals '0|gpg_keys_changed=true
updates_skipped=false|' \
        "$(rejected hold_outputs $'fix: later commit\n\nchore: release\n\nAuto-Patch-Holds: gpg_keys_changed\n')" \
        "the marker is found below a later commit"
}

test_hold_marker_rejects_bad_flags() {
    # shellcheck source=bin/lib/ci-gates.sh
    source "$LIB"
    local count='1||hold_marker: expected exactly one value for each of: gpg_keys_changed updates_skipped'
    assert_equals "$count" "$(rejected hold_marker updates_skipped=true)" "missing flag"
    assert_equals "$count" \
        "$(rejected hold_marker gpg_keys_changed=true updates_skipped=true updates_skipped=false)" "extra flag"
    assert_equals "1||hold_marker: gpg_keys_changed must be true or false, got ''" \
        "$(rejected hold_marker gpg_keys_changed= updates_skipped=false)" "empty value (the #792 GPG bug)"
    assert_equals "1||hold_marker: updates_skipped must be true or false, got ''" \
        "$(rejected hold_marker gpg_keys_changed=true bogus=true)" "unknown flag"
    assert_equals "1||hold_marker: updates_skipped must be true or false, got ''" \
        "$(rejected hold_marker gpg_keys_changed=true gpg_keys_changed=true)" "repeated flag"
}

# Drift between writer and reader: rename the key or a flag on one side only.
test_hold_drift_fails_the_round_trip() {
    local mutant expr
    for expr in \
        '/^hold_marker()/,/^}/s/"\$HOLD_MARKER_KEY"/"Renamed-Holds"/' \
        '/^hold_marker()/,/^}/s/,}\$flag"/,}x_$flag"/'; do
        mutant=$(mutate "$expr") || {
            fail_test "drift mutation did not apply: $expr"
            return
        }
        assert_contains "$(round_trip "$mutant")" "READ-FAILED" "one-sided rename is caught: $expr"
    done
}

# step_text NAME — print the auto-patch.yml step called NAME, indent stripped.
step_text() {
    WANT="- name: $1" command awk '
        { sub(/^ +/, "") }
        /^- name: / { on = ($0 == ENVIRON["WANT"]) }
        on' "$AUTO_PATCH"
}

# step_order STEP LINE... — each LINE is in STEP exactly, in the given order.
step_order() {
    local step="$1" text at=0 line
    shift
    text=$(step_text "$step")
    for line in "$@"; do
        at=$(line_no "$text" "$line" "$at")
        assert_not_empty "$at" "'$step' has, in order: $line"
        at="${at:-999999}"
    done
}

# step_if and step_block read their pipe to the end. An early awk exit can kill
# step_text with SIGPIPE, which pipefail reports as a failure; whether it does
# depends on timing, so it failed only in CI (#792).

# step_if NAME — print the step's multi-line `if:` condition on one line.
step_if() {
    step_text "$1" | command awk '
        $0 == "if: |" && !ended { on = 1; next }
        on && /^[a-z-]+:/ { on = 0; ended = 1 }
        on { printf "%s%s", sep, $0; sep = " " }'
}

BUILD_STEP="Create auto-patch branch and apply updates"

# step_block STEP FIRST END — print STEP from the line starting with FIRST up to
# the line starting with END, so its real text can be run. Prints nothing and
# returns 1 unless both are found: past END the build step bumps the release and
# publishes it, so a reworded marker must never let that text out.
step_block() {
    step_text "$1" | FIRST="$2" END="$3" command awk '
        !ended && index($0, ENVIRON["FIRST"]) == 1 { on = 1 }
        on && index($0, ENVIRON["END"]) == 1 { on = 0; ended = 1 }
        on { block = block $0 "\n" }
        END { if (!ended) exit 1; printf "%s", block }'
}

# scratch_git ARG... — git in the scratch directory, isolated from the caller's
# repository (hooks export GIT_DIR) and configuration.
scratch_git() (
    # shellcheck disable=SC2046  # a list of plain variable names
    unset $(command git rev-parse --local-env-vars)
    export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
    cd "$SCRATCH" && command git -c user.name=t -c user.email=t@example.com "$@"
)

# new_scratch_repo — replace the scratch directory with an empty repository.
new_scratch_repo() {
    SCRATCH="$TEST_TEMP_DIR/extracted"
    command rm -rf "$SCRATCH"
    command mkdir -p "$SCRATCH"
    scratch_git init -q -b main .
}

# run_extracted BLOCK PRELUDE REPORT — run PRELUDE, BLOCK (output dropped), then
# REPORT in a strict shell inside the scratch directory, with the same git
# isolation. Prints "stopped=<rc>" if BLOCK fails.
# shellcheck disable=SC2016  # expanded by the inner shell
run_extracted() {
    SCRATCH="$TEST_TEMP_DIR/extracted"
    command mkdir -p "$SCRATCH"
    (cd "$SCRATCH" && LIB="$LIB" GITHUB_ENV=/dev/null GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
        bash --noprofile --norc -e -c '
            unset $(git rev-parse --local-env-vars)
            eval "$2"; eval "$1" >/dev/null 2>&1; eval "$3"' _ "$1" "$2" "$3") ||
        command printf 'stopped=%s\n' "$?"
}

test_step_block_needs_both_markers() {
    local rc=0 out
    assert_not_empty "$(step_block "$BUILD_STEP" 'KEY_DIFF=' '# Bump patch version')" "both markers found"
    out=$(step_block "$BUILD_STEP" 'KEY_DIFF=' '# No such marker') || rc=$?
    assert_equals "1|" "$rc|$out" "a missing end marker prints nothing"
    rc=0
    out=$(step_block "$BUILD_STEP" 'NO_SUCH_LINE=' '# Bump patch version') || rc=$?
    assert_equals "1|" "$rc|$out" "a missing first line prints nothing"
}

# with_long_step CMD... — run CMD with a step_text that prints its lines, then 1 MB
# more: far past any pipe buffer, so a reader that exits early always fails it.
# The second FIRST/END pair and `if:` must be ignored. Prints "<rc>|<output>".
with_long_step() (
    set -o pipefail
    step_text() {
        command printf '%s\n' 'if: |' 'cond &&' 'other' 'env:' 'FIRST' 'body' 'END' 'if: |' 'late' 'env:' 'FIRST' 'late' 'END'
        command awk 'BEGIN { for (i = 0; i < 100000; i++) print "padding" i }'
    }
    local rc=0 out
    out=$("$@") || rc=$?
    command printf '%s|%s\n' "$rc" "$out"
)

test_step_readers_drain_their_input() {
    assert_equals $'0|FIRST\nbody' "$(with_long_step step_block any FIRST END)" "step_block reads the whole step"
    assert_equals "0|cond && other" "$(with_long_step step_if any)" "step_if reads the whole step"
    assert_equals "1|" "$(with_long_step step_block any FIRST MISSING)" "a missing end marker still prints nothing"
}

# gpg_detection EDIT [REPORT] — commit a key tree to a scratch repository, run EDIT in it,
# then run the real GPG detection block. Run REPORT after it; by default, print the
# flag it leaves for hold_marker and the first changed path it reports.
# shellcheck disable=SC2016  # expanded by the inner shell
gpg_detection() {
    local block keys
    block=$(step_block "$BUILD_STEP" 'KEY_DIFF=' '# Bump patch version') || return 1
    new_scratch_repo
    keys="$SCRATCH/lib/gpg-keys/x"
    command mkdir -p "$keys" "$SCRATCH/lib/other"
    command printf 'key data\n' | command tee "$keys/key.asc" "$keys/metadata.json" "$SCRATCH/lib/other/key.asc" >/dev/null
    command printf 'key\0data' | command tee "$keys/key.kbx" "$keys/key.gpg" >/dev/null
    scratch_git add .
    scratch_git commit -qm base
    (cd "$keys" && eval "$1")
    run_extracted "$block" ':' \
        "${2:-command printf '%s|%s\n' \"\$GPG_KEYS_CHANGED\" \"\$(command awk 'NR == 1 { print \$1 }' <<<\"\$GPG_CHANGES\")\"}"
}

test_gpg_detection_sets_the_flag() {
    local ext
    assert_equals "false|" "$(gpg_detection ':')" "nothing changed"
    assert_equals "false|" "$(gpg_detection 'command echo new >metadata.json')" "only metadata changed"
    assert_equals "false|" "$(gpg_detection 'command echo new >../../other/key.asc')" "a key outside lib/gpg-keys changed"
    assert_equals "false|" "$(gpg_detection 'command echo "key   data " >key.asc')" "only the amount of space changed"
    for ext in asc kbx gpg; do
        assert_equals "true|lib/gpg-keys/x/key.$ext" "$(gpg_detection "command printf 'new\0key' >key.$ext")" \
            "a .$ext key file changed"
    done
    assert_equals "true|lib/gpg-keys/x/key.asc" "$(gpg_detection 'command rm key.asc')" "a deleted key file is reported"
    # shellcheck disable=SC2016  # expanded by the inner shell
    assert_contains "$(gpg_detection 'command rm key.asc' 'command printf "%s\n" "$GPG_DETAIL"')" \
        "--- a/lib/gpg-keys/x/key.asc" "the alert detail names a deleted key file"
    assert_equals "stopped=128" "$(gpg_detection 'command echo broken >../../../.git/index')" "a failed diff stops the step"
    # Nothing outside the block above may reassign it before hold_marker reads it.
    assert_equals "2" "$(command grep -cE '^ *GPG_KEYS_CHANGED=' "$AUTO_PATCH")" "the flag is assigned only there"
}

# Key files are downloaded, so their text must reach the alert as data. As an
# Actions expression it would be pasted into the script and run.
# shellcheck disable=SC2016  # literal workflow text and a literal payload
test_gpg_alert_does_not_run_key_text() {
    local block payload='fingerprint $(command touch INJECTED) `command touch INJECTED` "'
    block=$(step_block "Send CRITICAL notification for GPG key changes" 'NOTIFICATION_MSG=' '# Send CRITICAL priority')
    assert_not_empty "$block" "the alert message block is found"
    assert_not_contains "$block" '${{ env.' "the message pastes in no env expression"
    step_order "Send CRITICAL notification for GPG key changes" 'env:' 'PATCH_BRANCH: ${{ env.PATCH_BRANCH }}' \
        'NEW_VERSION: ${{ env.new_version }}' 'GPG_CHANGES: ${{ env.GPG_CHANGES }}' \
        'GPG_DETAIL: ${{ env.GPG_DETAIL }}' 'run: |'
    # What Actions does to the script before bash sees it.
    block=${block//'${{ env.GPG_DETAIL }}'/$payload}
    block=$(command sed -E 's/\$\{\{[^}]*\}\}/X/g' <<<"$block")
    command rm -rf "$TEST_TEMP_DIR/extracted"
    assert_contains "$(GPG_DETAIL="$payload" GPG_CHANGES="stub changes" PATCH_BRANCH=b NEW_VERSION=9.9.9 \
        run_extracted "$block" ':' 'command printf "%s\n" "$NOTIFICATION_MSG"')" "$payload" "key text is shown as written"
    assert_file_not_exists "$TEST_TEMP_DIR/extracted/INJECTED" "key text is never run"
}

# hold_reading MESSAGE... — commit each MESSAGE to a scratch branch on top of an
# older release already on origin/main, then run the real block that reads the
# holds; print what it writes to GITHUB_OUTPUT.
# shellcheck disable=SC2016  # expanded by the inner shell
hold_reading() {
    local block msg
    block=$(step_block "Get patch branch info" 'BRANCH_MSGS=' '# The compatibility-matrix update') || return 1
    new_scratch_repo
    scratch_git commit -q --allow-empty -m $'chore: old release\n\nAuto-Patch-Holds: updates_skipped'
    scratch_git update-ref refs/remotes/origin/main HEAD
    for msg in "$@"; do
        scratch_git commit -q --allow-empty -m "$msg"
    done
    GITHUB_OUTPUT=out run_extracted "$block" 'source "$LIB"' 'command cat out'
}

test_hold_reading_covers_the_branch() {
    local release=$'chore: release\n\nAuto-Patch-Holds: gpg_keys_changed'
    local want=$'gpg_keys_changed=true\nupdates_skipped=false'
    assert_equals "$want" "$(hold_reading "$release")" "the release commit's flags, not an older release's"
    assert_equals "$want" "$(hold_reading "$release" "fix: later commit")" "a later fix commit keeps the hold"
    assert_equals "stopped=1" "$(hold_reading "fix: no marker")" "a branch without a marker stops the step"
}

# skip_detection UPDATER_RC UNCHECKED — run the real updater block with a stub
# updater that exits UPDATER_RC; print the flag it leaves for hold_marker.
# shellcheck disable=SC2016  # expanded by the inner shell
skip_detection() {
    local block bin="$TEST_TEMP_DIR/extracted/bin"
    block=$(step_block "$BUILD_STEP" 'UPDATE_SKIPS=false' '# The Rust updater moves only') || return 1
    command mkdir -p "$bin"
    command printf '#!/usr/bin/env bash\nexit %s\n' "$1" >"$bin/update-versions.sh"
    command chmod +x "$bin/update-versions.sh"
    UNCHECKED_TOOLS="$2" run_extracted "$block" ':' 'command printf "%s\n" "$UPDATE_SKIPS"'
}

test_skip_detection_sets_the_flag() {
    assert_equals "false" "$(skip_detection 0 "")" "every update applied"
    assert_equals "true" "$(skip_detection 2 "")" "the updater skipped a tool"
    assert_equals "true" "$(skip_detection 0 "newtool")" "a tool has no checker case"
    assert_equals "stopped=3" "$(skip_detection 3 "")" "a failed rewrite stops the step"
    assert_equals "1" "$(command grep -cE '^ *UPDATE_SKIPS=false' "$AUTO_PATCH")" "the flag is never reset"
}

# commit_message GPG SKIPS — run the real commit-message block with those flags and
# print the message. The one Actions expression in it is replaced: bash cannot.
# shellcheck disable=SC2016  # expanded by the inner shell
commit_message() {
    local block
    block=$(step_block "$BUILD_STEP" 'cat > /tmp/commit-message.txt' '# Commit through the GitHub API') || return 1
    block=$(command sed -E 's|/tmp/commit-message.txt|commit-message.txt|; s/\$\{\{ steps[^}]*\}\}/UPDATES/' <<<"$block")
    GPG_KEYS_CHANGED="$1" UPDATE_SKIPS="$2" GPG_CHANGES="stub key diff" NEW_VERSION=9.9.9 \
        run_extracted "$block" 'source "$LIB"' 'command cat commit-message.txt'
}

test_commit_message_carries_warnings_and_flags() {
    # shellcheck source=bin/lib/ci-gates.sh
    source "$LIB"
    local gpg skips msg
    # The file named in the skip warning stands for it, so its prose stays free.
    local skip_text="bin/lib/update-versions/updaters.sh"
    for gpg in true false; do
        for skips in true false; do
            msg=$(commit_message "$gpg" "$skips")
            assert_equals "gpg_keys_changed=$gpg"$'\n'"updates_skipped=$skips" "$(hold_outputs "$msg")" \
                "flags read back for gpg=$gpg skips=$skips"
            if [ "$gpg" = "true" ]; then
                assert_contains "$msg" "stub key diff" "GPG warning shown for skips=$skips"
            else
                assert_not_contains "$msg" "stub key diff" "no GPG warning for skips=$skips"
            fi
            if [ "$skips" = "true" ]; then
                assert_contains "$msg" "$skip_text" "skip warning shown for gpg=$gpg"
            else
                assert_not_contains "$msg" "$skip_text" "no skip warning for gpg=$gpg"
            fi
        done
    done
}

# shellcheck disable=SC2016  # literal workflow text, not expansions
test_hold_flags_are_wired() {
    # shellcheck source=bin/lib/ci-gates.sh
    source "$LIB"
    step_order "$BUILD_STEP" 'source bin/lib/ci-gates.sh' 'GPG_KEYS_CHANGED=false' 'GPG_KEYS_CHANGED=true' \
        'cat > /tmp/commit-message.txt << EOF' \
        'hold_marker "gpg_keys_changed=$GPG_KEYS_CHANGED" "updates_skipped=$UPDATE_SKIPS" >> /tmp/commit-message.txt' \
        '"$GITHUB_REPOSITORY" "$BRANCH_NAME" . /tmp/commit-message.txt'
    # The helper is loaded before the checkout, so the branch cannot supply it.
    step_order "Get patch branch info" 'source bin/lib/ci-gates.sh' 'git checkout "$BRANCH_NAME"' \
        'BRANCH_MSGS=$(git log origin/main..HEAD --pretty=%B)' \
        'hold_outputs "$BRANCH_MSGS" >> "$GITHUB_OUTPUT"'
    assert_equals "1" "$(step_text "Get patch branch info" | command grep -c '^source ')" \
        "the helper is not loaded again after the checkout"

    # env.X is expanded before the step runs, so a value the step itself wrote
    # to $GITHUB_ENV always reads back empty.
    assert_not_contains "$(step_text "$BUILD_STEP")" '${{ env.' "the build step reads no env expression"

    # Built from HOLD_FLAGS and compared whole, operators included: any flag
    # holds, and only all of them false merges.
    local out="steps.branch_info.outputs" any="" all="" flag
    for flag in "${HOLD_FLAGS[@]}"; do
        any+="${any:+ || }$out.$flag == 'true'"
        all+=" && $out.$flag == 'false'"
    done
    assert_equals "$out.branch_exists == 'true' && ($any)" \
        "$(step_if "Add hold label for changes requiring review")" "any flag adds the hold label"
    assert_equals "$out.branch_exists == 'true'$all" \
        "$(step_if "Enable auto-merge (nothing held for review)")" "every flag must be false to merge"

    assert_empty "$(command grep -nE 'grep .*COMMIT_MSG' "$AUTO_PATCH" || true)" "no grep of the commit message remains"
}

run_test test_msrv_changed_cases "msrv_changed: true, false, empty and early-match cases"
run_test test_tier_is_all_cases "tier_is_all: exact line, substring and empty cases"
run_test test_msrv_matches_live_manifests "msrv_changed matches the live manifest lines"
run_test test_inverted_predicates_fail_the_tables "Inverting either predicate fails its table"
run_test test_substring_match_fails_the_table "Losing the whole-line match fails the ALL table"
run_test test_wiring_check_rejects_broken_steps "The wiring check rejects each kind of broken step"
run_test test_workflows_use_the_helpers "Both workflows call the helpers, with no inline copy"
run_test test_hold_round_trip "Hold flags survive the marker round trip"
run_test test_hold_outputs_fails_closed "hold_outputs rejects a missing or malformed marker"
run_test test_hold_outputs_reads_several_commits "hold_outputs finds the marker among several commits"
run_test test_hold_marker_rejects_bad_flags "hold_marker rejects missing, empty and unknown flags"
run_test test_hold_drift_fails_the_round_trip "A one-sided rename fails the round trip"
run_test test_step_readers_drain_their_input "The step readers never cut off the writer"
run_test test_step_block_needs_both_markers "Extracted workflow text never runs past its end marker"
run_test test_gpg_detection_sets_the_flag "The build step sets the GPG flag from the changed key files"
run_test test_gpg_alert_does_not_run_key_text "Downloaded key text is never run by the alert step"
run_test test_hold_reading_covers_the_branch "The auto-merge job reads the holds of the whole patch branch"
run_test test_skip_detection_sets_the_flag "The build step sets the skip flag from the updater result"
run_test test_commit_message_carries_warnings_and_flags "The real commit message carries the warnings and the flags"
run_test test_hold_flags_are_wired "auto-patch.yml writes, reads and acts on every hold flag"

generate_report
