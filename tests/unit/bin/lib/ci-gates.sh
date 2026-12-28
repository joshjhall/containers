#!/usr/bin/env bash
# Behavioural tests for bin/lib/ci-gates.sh (issue #1876): the auto-patch MSRV
# guard and test-pr's `ALL` fallback, which only syntax linters used to check.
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

run_test test_msrv_changed_cases "msrv_changed: true, false, empty and early-match cases"
run_test test_tier_is_all_cases "tier_is_all: exact line, substring and empty cases"
run_test test_msrv_matches_live_manifests "msrv_changed matches the live manifest lines"
run_test test_inverted_predicates_fail_the_tables "Inverting either predicate fails its table"
run_test test_substring_match_fails_the_table "Losing the whole-line match fails the ALL table"
run_test test_wiring_check_rejects_broken_steps "The wiring check rejects each kind of broken step"
run_test test_workflows_use_the_helpers "Both workflows call the helpers, with no inline copy"

generate_report
