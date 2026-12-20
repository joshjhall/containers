#!/usr/bin/env bash
# Unit tests for the tests/lib/ fragment arms of tests/run_changed_tests.sh's
# map_to_test. A sourced fragment lives outside tests/unit/ so the unit runner
# does not execute it, which also puts it outside every glob arm: these pin
# that an edit to one still runs its consumer suite at push time.

set -euo pipefail

# Source test framework
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../framework.sh"

init_test_framework

test_suite "Changed-test mapping: tests/lib fragment arms"

# RUNNER and the _load_* extractors, shared with run-changed-tests.sh.
# shellcheck source=tests/lib/run-changed-tests-loaders.sh
source "$PROJECT_ROOT/tests/lib/run-changed-tests-loaders.sh"

# ============================================================================
# tests/lib/workflow-scripts-dir-ownership.sh → its parent suite (#1913)
# ============================================================================

test_workflow_scripts_dir_ownership_mapping() {
    local out
    if ! _load_map_changed_files; then
        fail_test "could not extract map_changed_files from $RUNNER"
        return 0
    fi

    out=$(command printf '%s\n' tests/lib/workflow-scripts-dir-ownership.sh | map_changed_files)
    assert_equals "$TESTS_DIR/unit/bin/workflow-scripts-dir.sh" "$out" \
        "tests/lib/workflow-scripts-dir-ownership.sh must collect the workflow-scripts-dir suite only"
}

# The parent must actually source the fragment the arm points at — otherwise
# the arm runs a suite that no longer exercises the edited file.
test_workflow_scripts_dir_sources_fragment() {
    local parent="$TESTS_DIR/unit/bin/workflow-scripts-dir.sh"
    if command grep -qE '^source .*/lib/workflow-scripts-dir-ownership\.sh"$' "$parent"; then
        pass_test "workflow-scripts-dir.sh sources the ownership fragment"
    else
        fail_test "workflow-scripts-dir.sh no longer sources tests/lib/workflow-scripts-dir-ownership.sh"
    fi
}

run_test test_workflow_scripts_dir_ownership_mapping "ownership fragment maps to the workflow-scripts-dir suite (#1913)"
run_test test_workflow_scripts_dir_sources_fragment "workflow-scripts-dir suite sources the ownership fragment (#1913)"

generate_report
