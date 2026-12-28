#!/usr/bin/env bash
# Unit tests for bin/check-hook-tools.sh (#2081): CI's no-skip run of the tools
# whose lefthook hooks skip when the tool is missing.
#
# The tools are stubs, so the suite needs none of them installed. PATH holds
# only the stubs plus the few commands the script itself uses.

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../../framework.sh"

SKIP_DOCKER_CHECK=true init_test_framework

test_suite "bin/check-hook-tools.sh"

SCRIPT="$PROJECT_ROOT/bin/check-hook-tools.sh"
CI_WORKFLOW="$PROJECT_ROOT/.github/workflows/ci.yml"
TOOLS="shfmt dprint taplo shellcheck rumdl typos"

# A repo with one file per tool, one untracked file, and a stub per tool that
# logs its arguments and fails when FAIL_TOOL names it.
make_fixture() {
    FIX="$TEST_TEMP_DIR/fixture"
    /usr/bin/rm -rf "$FIX"
    /usr/bin/mkdir -p "$FIX/repo/tests/results" "$FIX/bin" "$FIX/log"
    local t
    for t in $TOOLS; do
        /usr/bin/printf '#!%s\nprintf "%%s\\n" "$@" >>"%s/log/%s"\nif [ "${FAIL_TOOL:-}" = %s ]; then echo "%s says no"; exit 1; fi\n' \
            "$BASH" "$FIX" "$t" "$t" "$t" >"$FIX/bin/$t"
        /usr/bin/chmod +x "$FIX/bin/$t"
    done
    for t in git xargs mktemp rm cat dirname; do
        /usr/bin/ln -s "$(type -P "$t")" "$FIX/bin/$t"
    done
    clean_git init -q
    for t in a.sh a.yml a.yaml a.json a.toml a.md CHANGELOG.md tests/results/r.sh tests/results/r.md; do
        : >"$FIX/repo/$t"
    done
    clean_git add -A
    : >"$FIX/repo/untracked.sh"
}

# GIT_* leaks in from a pre-push hook and would point at the real repo.
clean_git() {
    /usr/bin/env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git -C "$FIX/repo" "$@"
}

# Sets RC and OUT. BASH_ENV is dropped because it rebuilds PATH.
run_script() {
    RC=0
    OUT=$(/usr/bin/env -u BASH_ENV -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE \
        PATH="$FIX/bin" CHECK_HOOK_TOOLS_ROOT="$FIX/repo" "$@" "$BASH" "$SCRIPT" 2>&1) || RC=$?
}

test_clean_run_passes() {
    make_fixture
    run_script
    assert_equals "0" "$RC" "all tools clean: exit 0 ($OUT)"
    local t
    for t in shfmt dprint taplo rumdl typos; do
        assert_contains "$OUT" "ok      $t" "$t ran"
    done
}

test_each_missing_tool_fails() {
    local t
    for t in $TOOLS; do
        make_fixture
        /usr/bin/rm "$FIX/bin/$t"
        run_script
        assert_equals "2" "$RC" "missing $t: exit 2"
        assert_contains "$OUT" "not found: $t" "the message names $t"
    done
}

test_each_finding_fails() {
    local t
    for t in shfmt dprint taplo rumdl typos; do
        make_fixture
        run_script FAIL_TOOL="$t"
        assert_equals "1" "$RC" "$t finding: exit 1"
        assert_contains "$OUT" "FAILED  $t" "$t is reported as failed"
        assert_contains "$OUT" "$t says no" "$t's output is shown"
    done
}

# The point of the script: forms that report, not the hooks' rewriting forms.
test_checks_never_write() {
    make_fixture
    run_script
    local args
    args=$(/usr/bin/cat "$FIX/log/shfmt")
    assert_contains "$args" "-d" "shfmt diffs"
    assert_not_contains "$args" "-w" "shfmt does not write"
    assert_equals "check" "$(/usr/bin/sed -n 1p "$FIX/log/dprint")" "dprint checks"
    assert_contains "$(/usr/bin/cat "$FIX/log/taplo")" "--check" "taplo checks"
    args=$(/usr/bin/cat "$FIX/log/rumdl")
    assert_equals "check" "$(/usr/bin/sed -n 1p "$FIX/log/rumdl")" "rumdl checks"
    assert_not_contains "$args" "--fix" "rumdl does not fix"
    args=$(/usr/bin/cat "$FIX/log/typos")
    assert_contains "$args" "--force-exclude" "typos applies _typos.toml's excludes (#1410)"
    assert_not_contains "$args" "-w" "typos does not write (-w, --write-changes)"
}

# The fixture files a stub was given, sorted, on one line.
files_checked_by() {
    /usr/bin/grep -E '^[A-Za-z/]+\.[a-z]+$' "$FIX/log/$1" | LC_ALL=C /usr/bin/sort | /usr/bin/paste -sd' ' -
}

test_only_tracked_files_are_checked() {
    make_fixture
    run_script
    # Exact lists: a dropped pathspec would leave the rest passing.
    assert_equals "a.sh" "$(files_checked_by shfmt)" "shfmt skips untracked scripts and test results"
    assert_equals "a.json a.yaml a.yml" "$(files_checked_by dprint)" "dprint gets JSON and both YAML spellings"
    assert_equals "a.toml" "$(files_checked_by taplo)" "taplo gets TOML"
    assert_equals "a.md" "$(files_checked_by rumdl)" "rumdl skips the changelog and test results"
    assert_equals \
        "CHANGELOG.md a.json a.md a.sh a.toml a.yaml a.yml tests/results/r.md tests/results/r.sh" \
        "$(files_checked_by typos)" \
        "typos gets every tracked file"
}

test_unstaged_deletion_is_not_checked() {
    make_fixture
    /usr/bin/rm "$FIX/repo/a.md" "$FIX/repo/a.yml"
    : >"$FIX/repo/b c.md"
    clean_git add "b c.md"
    run_script
    assert_equals "0" "$RC" "a deleted file does not fail the run ($OUT)"
    assert_equals "a.json a.yaml" "$(files_checked_by dprint)" "dprint is not given the deleted file"
    assert_equals "check|b c.md" "$(/usr/bin/paste -sd'|' "$FIX/log/rumdl")" \
        "rumdl gets the other file, its space intact"
}

# The tool would read it as an option, e.g. print its help and exit 0.
test_option_like_file_name_is_refused() {
    make_fixture
    : >"$FIX/repo/--help"
    clean_git add -- --help
    run_script
    assert_equals "2" "$RC" "a tracked file named --help: exit 2"
    assert_contains "$OUT" 'starts with "-": --help' "the message names the file"
    assert_equals "" "$(/usr/bin/ls "$FIX/log")" "no check was started"
}

# Otherwise a wrong pathspec would check nothing and pass.
test_empty_file_list_fails() {
    make_fixture
    clean_git rm -q --cached a.toml
    run_script
    assert_equals "2" "$RC" "no TOML files to check: exit 2"
    assert_contains "$OUT" "taplo: no tracked files" "the message names the check"
    assert_equals "" "$(/usr/bin/ls "$FIX/log")" "no check was started"
}

test_ci_runs_it_before_lefthook() {
    if ! command -v yq >/dev/null 2>&1; then
        skip_test "yq not available"
        return 0
    fi
    local runs check hooks
    runs=$(yq -r '.jobs.test.steps[] | (.run // "-") | split("\n") | join(" ")' "$CI_WORKFLOW")
    check=$(/usr/bin/grep -nxF 'bin/check-hook-tools.sh' <<<"$runs" | /usr/bin/cut -d: -f1)
    hooks=$(/usr/bin/grep -nF 'lefthook run pre-commit' <<<"$runs" | /usr/bin/cut -d: -f1)
    assert_not_empty "$check" "the Run Tests job runs bin/check-hook-tools.sh"
    assert_not_empty "$hooks" "the Run Tests job runs lefthook"
    assert_true "[ ${check:-0} -lt ${hooks:-0} ]" "the no-skip check comes first"
    assert_equals "false false" \
        "$(yq -r '.jobs.test.steps[] | select(.run == "bin/check-hook-tools.sh") | (has("if") | tostring) + " " + (has("continue-on-error") | tostring)' "$CI_WORKFLOW")" \
        "the step is unconditional and can fail the job"
}

run_test test_clean_run_passes "a clean tree passes"
run_test test_each_missing_tool_fails "each missing tool fails the run"
run_test test_each_finding_fails "each tool's finding fails the run"
run_test test_checks_never_write "the tools run in check-only form"
run_test test_only_tracked_files_are_checked "only tracked files are checked"
run_test test_unstaged_deletion_is_not_checked "an unstaged deletion is not checked"
run_test test_option_like_file_name_is_refused "an option-like file name is refused"
run_test test_empty_file_list_fails "an empty file list is an error"
run_test test_ci_runs_it_before_lefthook "CI runs the check before lefthook"

generate_report
