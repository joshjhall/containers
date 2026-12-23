#!/usr/bin/env bash
# Unit tests for tests/lib/runtime-lib-scan.sh, the installed-fragment
# reference scan that test_runtime_lib_installed runs in the image (#1095).
#
# The integration test only ever feeds the scan a healthy image, so it can show
# the scan accepting good input but never rejecting bad input (#1262). This
# suite runs the same script against a fixture tree (--root) and pins, by exact
# output, that each typo class is reported -- so an edit to its regexes or its
# resolution logic that quietly stops seeing one turns this suite red. One
# case also runs it via `bash -c`, the shape the integration test uses.

set -euo pipefail

# Source test framework
source "$(dirname "${BASH_SOURCE[0]}")/../../framework.sh"

# Initialize test framework
init_test_framework

# Test suite
test_suite "Runtime Lib Reference Scan Tests"

# Overridable so a mutated scratch copy can be checked against this suite.
SCAN_SCRIPT="${RUNTIME_LIB_SCAN_SCRIPT:-$CONTAINERS_DIR/tests/lib/runtime-lib-scan.sh}"

# Seed the fixture root with the installed lib dir holding one real fragment.
make_lib() {
    command mkdir -p "$TEST_TEMP_DIR/opt/container-runtime/lib" "$TEST_TEMP_DIR/usr/local/bin"
    command printf '# fragment\n' >"$TEST_TEMP_DIR/opt/container-runtime/lib/good.sh"
}

# Write stdin to a consumer at the given installed path under the fixture root.
consumer() {
    command mkdir -p "$(dirname "$TEST_TEMP_DIR$1")"
    command cat >"$TEST_TEMP_DIR$1"
}

# Run the scan over the fixture root, expecting the given consumer(s).
scan() {
    local args=(--root "$TEST_TEMP_DIR") want
    for want in "$@"; do
        args+=(--expect "$want")
    done
    bash "$SCAN_SCRIPT" "${args[@]}" 2>&1
}

# As scan(), but run the script's bytes via `bash -c` -- the integration
# test's shape -- with the first positional filling $0.
bash_c_scan() {
    local args=(--root "$TEST_TEMP_DIR") want
    for want in "$@"; do
        args+=(--expect "$want")
    done
    bash -c "$(<"$SCAN_SCRIPT")" runtime-lib-scan "${args[@]}" 2>&1
}

# Control: every resolvable shape at once yields the sentinel. Without it, the
# typo tests below could pass because the fixture itself is broken.
test_good_consumer_is_ok() {
    make_lib
    consumer /usr/local/bin/c <<'EOF'
[ -f /opt/container-runtime/lib/good.sh ] && source /opt/container-runtime/lib/good.sh
_RUNTIME_LIB="/opt/container-runtime/lib"
[ -f "$_RUNTIME_LIB/good.sh" ] && source "$_RUNTIME_LIB/good.sh"
EOF
    assert_equals "consumers-ok" "$(scan /usr/local/bin/c)" \
        "A consumer whose every reference resolves must pass"
}

test_typo_fragment_basename() {
    make_lib
    consumer /usr/local/bin/c <<'EOF'
[ -f /opt/container-runtime/lib/goood.sh ] && source /opt/container-runtime/lib/goood.sh
EOF
    assert_equals "missing: /usr/local/bin/c:/opt/container-runtime/lib/goood.sh unseen: errors: " \
        "$(scan /usr/local/bin/c)" \
        "A typo'd fragment basename must be reported"
}

test_typo_literal_directory() {
    make_lib
    consumer /usr/local/bin/c <<'EOF'
[ -f /opt/container-runtim/lib/good.sh ] && source /opt/container-runtim/lib/good.sh
EOF
    assert_equals "missing: /usr/local/bin/c:/opt/container-runtim/lib/good.sh unseen: errors: " \
        "$(scan /usr/local/bin/c)" \
        "A typo in a literal path's directory must be reported, not just the basename"
}

test_typo_var_assignment() {
    make_lib
    consumer /usr/local/bin/c <<'EOF'
_RUNTIME_LIB="/opt/container-runtim/lib"
[ -f "$_RUNTIME_LIB/good.sh" ] && source "$_RUNTIME_LIB/good.sh"
EOF
    assert_equals "missing: /usr/local/bin/c:\$_RUNTIME_LIB/good.sh@/opt/container-runtim/lib unseen: errors: " \
        "$(scan /usr/local/bin/c)" \
        "A \$VAR ref must resolve through its file's assignment, so a typo'd assignment is reported"
}

# The braced ${VAR}/x.sh form goes through the brace-stripping steps, which the
# unbraced fixtures never reach.
test_typo_braced_var_assignment() {
    make_lib
    consumer /usr/local/bin/c <<'EOF'
_RUNTIME_LIB="/opt/container-runtim/lib"
[ -f "${_RUNTIME_LIB}/good.sh" ] && source "${_RUNTIME_LIB}/good.sh"
EOF
    assert_equals "missing: /usr/local/bin/c:\${_RUNTIME_LIB}/good.sh@/opt/container-runtim/lib unseen: errors: " \
        "$(scan /usr/local/bin/c)" \
        "A braced \${VAR} ref must resolve through its assignment too"
}

test_misspelled_use_site_var() {
    make_lib
    consumer /usr/local/bin/c <<'EOF'
_RUNTIME_LIB="/opt/container-runtime/lib"
[ -f "$_RUNTIME_LIBS/good.sh" ] && source "$_RUNTIME_LIBS/good.sh"
EOF
    assert_equals "missing: /usr/local/bin/c:\$_RUNTIME_LIBS/good.sh unseen: errors: " \
        "$(scan /usr/local/bin/c)" \
        "A use-site variable with no assignment in its file must be reported"
}

# healthcheck's shape: the variable is computed, so the scan falls back to every
# lib-dir literal in the file. One of the two is typo'd and must be caught.
test_typo_computed_var_literal() {
    make_lib
    consumer /usr/local/bin/c <<'EOF'
pick_lib() {
    if [ -d /workspace ]; then
        echo "/opt/container-runtime/lib"
    else
        echo "${C_RUNTIME_LIB:-/opt/container-runtim/lib}"
    fi
}
RUNTIME_LIB=$(pick_lib)
[ -f "$RUNTIME_LIB/good.sh" ] && source "$RUNTIME_LIB/good.sh"
EOF
    assert_equals "missing: /usr/local/bin/c:\$RUNTIME_LIB/good.sh@/opt/container-runtim/lib unseen: errors: " \
        "$(scan /usr/local/bin/c)" \
        "A computed variable's typo'd lib-dir literal must be reported"
}

# The unseen guard: an expected consumer the scan never matched means the regex
# went blind, which must not print the sentinel.
test_expected_consumer_unseen() {
    make_lib
    assert_equals "missing: unseen: /usr/local/bin/c errors: " \
        "$(scan /usr/local/bin/c)" \
        "An expected consumer that was not scanned must be reported"
}

# Consumers are read one per line, so a path with a space is one consumer --
# split on whitespace, its typo would surface as grep errors on two halves.
test_consumer_path_with_space() {
    make_lib
    consumer "/usr/local/bin/my tool" <<'EOF'
[ -f /opt/container-runtime/lib/goood.sh ] && source /opt/container-runtime/lib/goood.sh
EOF
    assert_equals "missing: /usr/local/bin/my tool:/opt/container-runtime/lib/goood.sh unseen: errors: " \
        "$(scan "/usr/local/bin/my tool")" \
        "A consumer path containing a space must be scanned as one file"
}

# A grep error must fail rather than silently shrink the scan. An unreadable
# consumer is the error a typo'd path cannot produce: grep -l skips it with a
# message on stderr, which must land in errors: and withhold the sentinel.
test_grep_error_is_reported() {
    if [ "$(id -u)" -eq 0 ]; then
        skip_test "root reads a mode-000 file, so no grep error can be induced"
        return 0
    fi
    make_lib
    consumer /usr/local/bin/c <<'EOF'
[ -f /opt/container-runtime/lib/good.sh ] && source /opt/container-runtime/lib/good.sh
EOF
    consumer /usr/local/bin/locked <<'EOF'
[ -f /opt/container-runtime/lib/good.sh ] && source /opt/container-runtime/lib/good.sh
EOF
    command chmod 000 "$TEST_TEMP_DIR/usr/local/bin/locked"
    local out
    # C locale so the pinned message is grep's untranslated wording.
    out=$(LC_ALL=C scan /usr/local/bin/c)
    command chmod 644 "$TEST_TEMP_DIR/usr/local/bin/locked"
    assert_equals "missing: unseen: errors: grep: $TEST_TEMP_DIR/usr/local/bin/locked: Permission denied" "$out" \
        "A grep error must be reported in errors:, not swallowed"
}

# The integration test passes no --expect, so the default consumer list is the
# one that guards the real image; every other test here replaces it.
test_default_expect_list() {
    make_lib
    assert_equals "missing: unseen: /usr/local/bin/entrypoint /usr/local/bin/workspace-fs-health-cron /usr/local/bin/healthcheck /etc/container/startup/42-workspace-fs-health.sh errors: " \
        "$(bash "$SCAN_SCRIPT" --root "$TEST_TEMP_DIR" 2>&1)" \
        "With no --expect, all four installed consumers must be required"
}

# A trailing flag with no value must fail fast, not hang the suite. The timeout
# turns a regression into a failure rather than a stuck run. The unknown-
# argument arm also exits 2, so the exact message pins that the guard is the
# branch that fired, not just that something exited 2.
test_valueless_flag_fails() {
    local flag rc err
    for flag in --root --expect; do
        rc=0
        err=$(command timeout 10 bash "$SCAN_SCRIPT" "$flag" 2>&1 >/dev/null) || rc=$?
        assert_equals "2" "$rc" "A trailing $flag with no value must exit 2 (124 = hung)"
        assert_equals "runtime-lib-scan: $flag needs a value" "$err" \
            "A trailing $flag must be rejected by the valueless-flag guard"
    done
}

# The integration test runs the script's bytes via `bash -c`, not as a file,
# so $0 and BASH_SOURCE differ from every other test here. Run that shape
# (with --root, so the fixture rather than this host's tree is scanned) and
# pin both a pass and an exact report.
test_bash_c_invocation() {
    make_lib
    consumer /usr/local/bin/c <<'EOF'
[ -f /opt/container-runtime/lib/good.sh ] && source /opt/container-runtime/lib/good.sh
EOF
    assert_equals "consumers-ok" "$(bash_c_scan /usr/local/bin/c)" \
        "Under bash -c, a resolvable consumer must pass"
    consumer /usr/local/bin/c <<'EOF'
[ -f /opt/container-runtime/lib/goood.sh ] && source /opt/container-runtime/lib/goood.sh
EOF
    assert_equals "missing: /usr/local/bin/c:/opt/container-runtime/lib/goood.sh unseen: errors: " \
        "$(bash_c_scan /usr/local/bin/c)" \
        "Under bash -c, a typo'd fragment must be reported"
}

# Write a consumer in 42-workspace-fs-health.sh's shape (#1973): the lib dir is
# picked from candidates in a loop, and fragments are sourced through it.
#   $1 installed candidate dir   $2 sourced fragment name
candidate_consumer() {
    consumer /usr/local/bin/c <<EOF
_x_lib_dir=""
_x_candidates=()
_x_candidates+=("\$_x_script_dir/lib")
_x_candidates+=("$1")
for _x_candidate in "\${_x_candidates[@]}"; do
    [ -f "\$_x_candidate/\$_x_fragment" ] && _x_lib_dir="\$_x_candidate"
done
source "\$_x_lib_dir/$2"
EOF
}

test_good_candidate_dir_is_ok() {
    make_lib
    candidate_consumer /opt/container-runtime/lib good.sh
    assert_equals "consumers-ok" "$(scan /usr/local/bin/c)" \
        "A consumer that picks its lib dir from candidates must be seen and resolve"
}

test_typo_candidate_fragment() {
    make_lib
    candidate_consumer /opt/container-runtime/lib absent.sh
    assert_equals "missing: /usr/local/bin/c:\$_x_lib_dir/absent.sh@/opt/container-runtime/lib unseen: errors: " \
        "$(scan /usr/local/bin/c)" \
        "A typo'd fragment behind a candidate-picked lib dir must be reported"
}

# The second typo no longer looks like a lib-dir literal at all, so there is no
# directory left to try: the ref must be reported bare, not skipped.
test_typo_candidate_directory() {
    make_lib
    candidate_consumer /opt/container-runtim/lib good.sh
    assert_equals "missing: /usr/local/bin/c:\$_x_lib_dir/good.sh@/opt/container-runtim/lib unseen: errors: " \
        "$(scan /usr/local/bin/c)" \
        "A typo'd candidate lib dir must be reported"
    candidate_consumer /opt/container-runtime/lbi good.sh
    assert_equals "missing: /usr/local/bin/c:\$_x_lib_dir/good.sh unseen: errors: " \
        "$(scan /usr/local/bin/c)" \
        "A candidate that no longer looks like a lib dir must be reported"
}

test_typo_uppercase_lib_dir_fragment() {
    make_lib
    consumer /usr/local/bin/c <<'EOF'
LIB_DIR="/opt/container-runtime/lib"
source "${LIB_DIR}/absent.sh"
EOF
    assert_equals "missing: /usr/local/bin/c:\${LIB_DIR}/absent.sh@/opt/container-runtime/lib unseen: errors: " \
        "$(scan /usr/local/bin/c)" \
        "A typo'd fragment behind \${LIB_DIR} must be reported"
}

# Lay out the real runtime tree and the four expected consumers under the
# fixture root, at the paths the Dockerfile installs them to.
install_source_tree() {
    local root="$TEST_TEMP_DIR" runtime="$CONTAINERS_DIR/lib/runtime"
    command mkdir -p "$root/opt" "$root/usr/local/bin" "$root/etc/container/startup"
    command cp -r "$runtime" "$root/opt/container-runtime"
    command cp -r "$CONTAINERS_DIR/lib/shared" "$root/opt/container-runtime/shared"
    command cp "$runtime/entrypoint.sh" "$root/usr/local/bin/entrypoint"
    command cp "$runtime/workspace-fs-health-cron.sh" "$root/usr/local/bin/workspace-fs-health-cron"
    command cp "$CONTAINERS_DIR/bin/healthcheck.sh" "$root/usr/local/bin/healthcheck"
    command cp "$runtime/42-workspace-fs-health.sh" "$root/etc/container/startup/"
}

# The integration test runs only after merge, so a consumer refactored into a
# shape the scan cannot see turned main red (#2059). This runs the same scan,
# with its default --expect list, over the source tree before merge.
test_source_tree_consumers_ok() {
    install_source_tree
    assert_equals "consumers-ok" "$(bash "$SCAN_SCRIPT" --root "$TEST_TEMP_DIR" 2>&1)" \
        "Every real consumer must be recognized, and its references must resolve"
}

# Being seen is not enough: each fs-health fragment must itself be resolved.
# Both the startup copy and the runtime-tree copy of the script are scanned.
test_source_tree_fs_health_fragments_resolved() {
    install_source_tree
    local lib="$TEST_TEMP_DIR/opt/container-runtime/lib" name ref
    for name in repo-tree worktrees discovery; do
        name="workspace-fs-health-$name.sh"
        ref="42-workspace-fs-health.sh:\$_fs_health_lib_dir/$name@/opt/container-runtime/lib"
        command mv "$lib/$name" "$TEST_TEMP_DIR/$name"
        assert_equals "missing: /etc/container/startup/$ref /opt/container-runtime/$ref unseen: errors: " \
            "$(bash "$SCAN_SCRIPT" --root "$TEST_TEMP_DIR" 2>&1)" \
            "A missing $name must be reported against its consumer"
        command mv "$TEST_TEMP_DIR/$name" "$lib/$name"
    done
}

# Run tests
run_test test_good_consumer_is_ok "Resolvable consumer yields consumers-ok"
run_test test_typo_fragment_basename "Typo'd fragment basename is reported"
run_test test_typo_literal_directory "Typo'd literal directory is reported"
run_test test_typo_var_assignment "Typo'd \$_RUNTIME_LIB assignment is reported"
run_test test_typo_braced_var_assignment "Typo'd assignment behind a braced \${VAR} ref is reported"
run_test test_misspelled_use_site_var "Misspelled use-site variable is reported"
run_test test_typo_computed_var_literal "Typo'd computed-variable literal is reported"
run_test test_expected_consumer_unseen "Unscanned expected consumer is reported"
run_test test_consumer_path_with_space "Consumer path with a space is one file"
run_test test_grep_error_is_reported "Grep error lands in errors:"
run_test test_default_expect_list "Default --expect list requires the four installed consumers"
run_test test_valueless_flag_fails "Valueless trailing flag exits 2 instead of hanging"
run_test test_bash_c_invocation "Scan behaves the same when run via bash -c"
run_test test_good_candidate_dir_is_ok "Candidate-picked lib dir is seen and resolves"
run_test test_typo_candidate_fragment "Typo'd fragment behind a candidate-picked lib dir is reported"
run_test test_typo_candidate_directory "Typo'd candidate lib dir is reported"
run_test test_typo_uppercase_lib_dir_fragment "Typo'd fragment behind \${LIB_DIR} is reported"
run_test test_source_tree_consumers_ok "Real consumers in the source tree are all recognized"
run_test test_source_tree_fs_health_fragments_resolved "Each real fs-health fragment is resolved"

# Generate test report
generate_report
