#!/usr/bin/env bash
# Unit tests for lib/runtime/42-workspace-fs-health.sh — exported-but-empty
# PROJECT_ROOT scope resolution (issues #828, #917).
#
# Split out of tests/unit/runtime/workspace-fs-health.sh in issue #917, which
# was over the file-length budget before the #917 diagnostic tests landed. The
# section is self-contained: it depends only on fixtures in the shared helper
# (seed_workspace, get_ignorecase_at, run_fs_health_workspace). The
# sibling-file shape follows workspace-fs-health-xattr.sh.

set -euo pipefail

# Source test framework
source "$(dirname "${BASH_SOURCE[0]}")/../../framework.sh"

# Initialize test framework
init_test_framework

# Test suite
test_suite "Workspace FS Health PROJECT_ROOT Scope Tests"

# Shared fixtures: FS_HEALTH_SCRIPT, setup/teardown, seed_workspace,
# get_ignorecase_at, run_fs_health_workspace, run_test_with_setup.
# Sourced after init_test_framework — setup() reads TEST_SCRATCH_BASE.
source "$(dirname "${BASH_SOURCE[0]}")/../../framework/helpers/workspace-fs-health.sh"

# ============================================================================
# Exported-but-empty PROJECT_ROOT (issues #828, #917)
# ============================================================================
# The empty value pins single scope on the empty path, which is not a repo, so
# the run clears the cron snapshot and exits 0 — both repair legs off for the
# life of the container. That outcome is deliberate (#828); exiting SILENTLY
# was not (#917).

# Run the script with PROJECT_ROOT exported empty. Returns stderr.
# Args: $1 = workspace root
run_fs_health_empty_root() {
    (
        export PROJECT_ROOT=""
        export WORKSPACE_ROOT="$1"
        export FS_CASE_STATE=insensitive
        export FS_HEALTH_ENV_FILE
        { bash "$FS_HEALTH_SCRIPT" >/dev/null; } 2>&1
    )
}

test_exported_empty_project_root_stays_single_scope() {
    # The scope check reads ${PROJECT_ROOT+x} (SET, including empty) rather than
    # ${PROJECT_ROOT:-} (set AND non-empty), deliberately: an exported-but-empty
    # PROJECT_ROOT is a caller mistake, and pinning single scope on the empty
    # path surfaces it. Treating it as unset would instead silently scan the
    # whole workspace — writing to repos the caller never named.
    #
    # Without this test, "simplifying" +x back to :- would pass every other
    # test in the suite.
    seed_workspace

    # A snapshot left by an earlier boot. Without it the "cleared" assertion
    # below holds whether or not the empty-root branch removes anything.
    command mkdir -p "$(command dirname "$FS_HEALTH_ENV_FILE")"
    command echo "PROJECT_ROOT='/stale'" >"$FS_HEALTH_ENV_FILE"

    run_fs_health_empty_root "$WS_ROOT" >/dev/null

    assert_equals "unset" "$(get_ignorecase_at "$WS_ROOT/repo-a")" \
        "An exported-but-empty PROJECT_ROOT must not widen into a workspace scan"
    assert_equals "unset" "$(get_ignorecase_at "$WS_ROOT/repo-b")" \
        "No repo under the workspace should be touched on the empty-path branch"
    assert_file_not_exists "$FS_HEALTH_ENV_FILE" \
        "An empty PROJECT_ROOT should clear a stale snapshot (cron leg off)"
    unseed_workspace
}

test_exported_empty_project_root_is_reported() {
    # The exit above disables both legs, so it must not be indistinguishable
    # from a healthy run (issue #917) — the same reasoning as the #828 zero-repo
    # report. Pins both the variable name and the condition, so a generic
    # "nothing to inspect" line would not satisfy it.
    seed_workspace

    local output
    output=$(run_fs_health_empty_root "$WS_ROOT")

    assert_contains "$output" "PROJECT_ROOT is set but empty" \
        "An exported-but-empty PROJECT_ROOT is reported on stderr (issue #917)"
    assert_contains "$output" "$WS_ROOT" \
        "The report names the workspace root that unsetting would scan"
    unseed_workspace
}

test_exported_empty_project_root_exits_zero() {
    # Reporting must not turn an operator mistake into a failed container start.
    seed_workspace

    local rc=0
    run_fs_health_empty_root "$WS_ROOT" >/dev/null || rc=$?

    assert_equals "0" "$rc" \
        "An empty PROJECT_ROOT is reported, never fatal to startup"
    unseed_workspace
}

test_unset_project_root_emits_no_empty_diagnostic() {
    # The diagnostic keys on SET-but-empty. Unset is the default workspace scope
    # and must not trip it — otherwise every ordinary boot would print it.
    seed_workspace

    local output
    output=$(run_fs_health_workspace "$WS_ROOT" sensitive)

    assert_not_contains "$output" "set but empty" \
        "An unset PROJECT_ROOT is the workspace default, not the empty case"
    unseed_workspace
}

test_named_non_repo_emits_no_empty_diagnostic() {
    # A NON-empty PROJECT_ROOT that is not a repo takes the same bail-out, but
    # is not the empty case; the message must not misname it.
    local output
    output=$(
        export PROJECT_ROOT="$TEST_TEMP_DIR/not-a-repo"
        export FS_CASE_STATE=sensitive
        export FS_HEALTH_ENV_FILE
        command mkdir -p "$PROJECT_ROOT"
        { bash "$FS_HEALTH_SCRIPT" >/dev/null; } 2>&1
    )

    assert_not_contains "$output" "set but empty" \
        "A named non-repo root is not reported as an empty PROJECT_ROOT"
}

# ============================================================================
# Relative PROJECT_ROOT in the cron snapshot (issue #1920)
# ============================================================================
# The boot run resolves `.` against its own cwd; the hourly cron leg starts from
# a different one. The snapshot must therefore carry the absolute directory the
# operator named, never the literal relative value.

# Run the script from $1 with PROJECT_ROOT=$2 (relative). Returns stderr.
run_fs_health_relative_root() {
    (
        cd "$1" || exit 1
        export PROJECT_ROOT="$2"
        export FS_CASE_STATE=sensitive
        export FS_HEALTH_ENV_FILE
        { bash "$FS_HEALTH_SCRIPT" >/dev/null; } 2>&1
    )
}

# Read PROJECT_ROOT back out of the snapshot the way the cron leg does: by
# sourcing it in a clean subshell, so the assertion sees the unescaped value.
snapshot_project_root() {
    (
        unset PROJECT_ROOT
        # shellcheck disable=SC1090
        . "$FS_HEALTH_ENV_FILE"
        command printf '%s' "${PROJECT_ROOT-<unset>}"
    )
}

test_relative_project_root_is_persisted_absolute() {
    run_fs_health_relative_root "$PROJECT_ROOT" "." >/dev/null

    assert_file_exists "$FS_HEALTH_ENV_FILE" \
        "A relative root that passed every gate still arms the cron leg"
    local expected
    expected=$(cd "$PROJECT_ROOT" && pwd -P)
    assert_equals "$expected" "$(snapshot_project_root)" \
        "The snapshot must hold the resolved absolute root, not '.' (issue #1920)"
}

test_relative_subdir_project_root_is_persisted_absolute() {
    # A multi-component relative path, resolved from the PARENT of the repo —
    # pins that resolution is against the run's cwd, not a basename guess.
    run_fs_health_relative_root "$TEST_TEMP_DIR" "./project" >/dev/null

    local expected
    expected=$(cd "$PROJECT_ROOT" && pwd -P)
    assert_equals "$expected" "$(snapshot_project_root)" \
        "A relative ./project root is persisted as its absolute path"
}

test_relative_root_under_symlinked_cwd_is_persisted_physical() {
    # Both fixtures above are plain directories, so `pwd` and `pwd -P` agree
    # there. Enter through a symlink so the two differ: the persisted value must
    # be the physical path, which is what the denylist also compared.
    local link="$TEST_TEMP_DIR/cwd-link"
    command ln -s "$PROJECT_ROOT" "$link"
    run_fs_health_relative_root "$link" "." >/dev/null

    local expected
    expected=$(cd "$PROJECT_ROOT" && pwd -P)
    assert_equals "$expected" "$(snapshot_project_root)" \
        "A relative root reached through a symlinked cwd is persisted physically"
}

test_relative_root_ignores_inherited_cdpath() {
    # With CDPATH set, bash's `cd project` searches CDPATH and prints the match,
    # so resolution could land on a decoy instead of the cwd-relative repo the
    # .git gate tested — or capture a two-line value.
    make_repo "$TEST_TEMP_DIR/decoy/project"
    (
        cd "$TEST_TEMP_DIR" || exit 1
        export CDPATH="$TEST_TEMP_DIR/decoy"
        export PROJECT_ROOT="project"
        export FS_CASE_STATE=sensitive
        export FS_HEALTH_ENV_FILE
        bash "$FS_HEALTH_SCRIPT" >/dev/null 2>&1
    )

    local expected
    expected=$(cd "$PROJECT_ROOT" && pwd -P)
    assert_equals "$expected" "$(snapshot_project_root)" \
        "An inherited CDPATH must not redirect the persisted root to a decoy"
}

test_dash_leading_relative_root_is_persisted_absolute() {
    # A bare `-repo` is a legal relative directory name, but without `cd --`
    # bash parses it as an option and the resolution fails (the run then bails
    # out and clears the snapshot). Pins the `--` on the snapshot resolver.
    make_repo "$TEST_TEMP_DIR/-repo"
    run_fs_health_relative_root "$TEST_TEMP_DIR" "-repo" >/dev/null

    local expected
    expected=$(cd -- "$TEST_TEMP_DIR/-repo" && pwd -P)
    assert_equals "$expected" "$(snapshot_project_root)" \
        "A dash-leading relative root is resolved, not parsed as a cd option"
}

test_relative_root_resolving_to_system_dir_is_refused() {
    # The issue's threat model from the other side: a relative root is vetted
    # by the denylist against the directory it names FROM THIS cwd. `.` run
    # from a system tree must be refused and must clear a stale snapshot, never
    # rewrite it. The existing denylist tests only pass absolute values.
    local dir output
    for dir in /home /; do
        command mkdir -p "$(command dirname "$FS_HEALTH_ENV_FILE")"
        command echo "PROJECT_ROOT='/stale'" >"$FS_HEALTH_ENV_FILE"

        output=$(run_fs_health_relative_root "$dir" ".")

        assert_contains "$output" "refusing to scan PROJECT_ROOT='.'" \
            "A relative root naming $dir is refused by the denylist"
        assert_file_not_exists "$FS_HEALTH_ENV_FILE" \
            "Refusing a relative root naming $dir clears the stale snapshot"
    done
}

test_absolute_project_root_is_persisted_verbatim() {
    # Absolute roots are NOT pwd -P'd: a symlinked mount must keep following
    # its link on the hourly leg. Route the root through a symlink so a
    # resolve-everything regression changes the stored value.
    local link="$TEST_TEMP_DIR/project-link"
    command ln -s "$PROJECT_ROOT" "$link"
    (
        export PROJECT_ROOT="$link"
        export FS_CASE_STATE=sensitive
        export FS_HEALTH_ENV_FILE
        bash "$FS_HEALTH_SCRIPT" >/dev/null 2>&1
    )

    assert_equals "$link" "$(snapshot_project_root)" \
        "An absolute PROJECT_ROOT is persisted exactly as the operator spelled it"
}

test_unresolvable_relative_root_bails_out_and_clears_snapshot() {
    # The bail-out after the .git gate (issue #1948). The gate and `cd` need
    # the same search permission, so on a real filesystem the branch is reached
    # only by a race. Drive it deterministically with an exported `cd` function
    # that refuses this one root: an exported function reaches the script's own
    # bash, where a PATH stub would not (/etc/bash_env rebuilds PATH —
    # .claude/memory/bash-env-breaks-path-stubs.md), and functions shadow the
    # builtin. The denylist resolver then sees "" and falls back to the literal
    # `.`, which it allows, and `[ -e ./.git ]` never calls cd — so the snapshot
    # resolution is the first thing the refusal stops.
    command mkdir -p "$(command dirname "$FS_HEALTH_ENV_FILE")"
    command echo "PROJECT_ROOT='/stale'" >"$FS_HEALTH_ENV_FILE"

    local output rc=0
    output=$(
        cd "$PROJECT_ROOT" || exit 1
        cd() {
            if [ "${!#}" = "." ]; then
                return 1
            fi
            builtin cd "$@"
        }
        export -f cd
        export PROJECT_ROOT="."
        # insensitive, so a scan that wrongly ran past the bail-out would write
        # core.ignorecase=true and fail the last assertion below — under
        # sensitive the ignorecase check returns early and that assertion
        # could never fire.
        export FS_CASE_STATE=insensitive
        export FS_HEALTH_ENV_FILE
        { bash "$FS_HEALTH_SCRIPT" >/dev/null; } 2>&1
    ) || rc=$?

    assert_equals "0" "$rc" \
        "An unresolvable relative root must not fail container startup"
    assert_contains "$output" "cannot resolve PROJECT_ROOT='.' to an absolute path" \
        "The bail-out names the root it could not resolve"
    assert_file_not_exists "$FS_HEALTH_ENV_FILE" \
        "The bail-out clears a stale snapshot instead of arming the cron leg (#1920)"
    assert_equals "unset" "$(get_ignorecase)" \
        "Nothing is scanned or repaired after the bail-out"
}

test_every_cd_in_fs_health_ends_options() {
    # Static guard for the `cd --` hardening (issue #1948). Most resolve sites
    # take absolute paths from git or from "$WORKSPACE_ROOT/<name>", so no
    # fixture can feed them a dash-leading value and a dropped `--` there would
    # pass every behavioral test. Every sourced fragment is included because
    # the same relative PROJECT_ROOT flows into their resolvers (#1918 moved
    # scan_root and discover_repos into the discovery fragment).
    #
    # Every `cd -- ` is deleted from each non-comment line, and any `cd` token
    # still left is a failure. Matching "cd not followed by a dash" instead
    # would let an option-led `cd -P "$x"` through, which still parses a
    # dash-leading operand as an option. Deleting first also catches a
    # line-continued `cd \` and a second bare cd on a line that has one `cd --`.
    #
    # The fragments are GLOBBED, not listed, so a fragment split out later is
    # scanned without anyone remembering to add it here; the count floor keeps
    # an empty or shrunken match from passing on unscanned code.
    local lib_dir f bare fragments
    lib_dir="$(command dirname "$FS_HEALTH_SCRIPT")"
    fragments=("$lib_dir"/lib/workspace-fs-health-*.sh)
    if [ "${#fragments[@]}" -lt 3 ] || [ ! -f "${fragments[0]}" ]; then
        fail_test "expected >= 3 fs-health fragments under $lib_dir/lib, found: ${fragments[*]}"
        return
    fi
    for f in "$FS_HEALTH_SCRIPT" "${fragments[@]}"; do
        assert_file_exists "$f" "fs-health source to scan for bare cd: $f"
        bare=$(/usr/bin/grep -nvE '^[[:space:]]*#' "$f" |
            /usr/bin/sed -E 's/(^|[^[:alnum:]_-])cd[[:space:]]+--([[:space:]]|$)/\1\2/g' |
            /usr/bin/grep -E '(^|[^[:alnum:]_-])cd([[:space:]]|$)' || true)
        assert_equals "" "$bare" \
            "Every cd in ${f##*/} must end option parsing with -- (issue #1948)"
    done
}

# ============================================================================
# Run all tests
# ============================================================================

run_test_with_setup test_exported_empty_project_root_stays_single_scope "Exported-but-empty PROJECT_ROOT stays single-scope"
run_test_with_setup test_exported_empty_project_root_is_reported "Exported-but-empty PROJECT_ROOT is reported (#917)"
run_test_with_setup test_exported_empty_project_root_exits_zero "Exported-but-empty PROJECT_ROOT still exits 0 (#917)"
run_test_with_setup test_unset_project_root_emits_no_empty_diagnostic "Unset PROJECT_ROOT does not trip the empty diagnostic (#917)"
run_test_with_setup test_named_non_repo_emits_no_empty_diagnostic "Named non-repo root does not trip the empty diagnostic (#917)"

run_test_with_setup test_relative_project_root_is_persisted_absolute "Relative PROJECT_ROOT='.' is persisted absolute (#1920)"
run_test_with_setup test_relative_subdir_project_root_is_persisted_absolute "Relative PROJECT_ROOT='./project' is persisted absolute (#1920)"
run_test_with_setup test_relative_root_under_symlinked_cwd_is_persisted_physical "Relative root under a symlinked cwd is persisted physical (#1920)"
run_test_with_setup test_relative_root_ignores_inherited_cdpath "Relative root ignores an inherited CDPATH (#1920)"
run_test_with_setup test_dash_leading_relative_root_is_persisted_absolute "Dash-leading relative root is persisted absolute (#1920)"
run_test_with_setup test_relative_root_resolving_to_system_dir_is_refused "Relative root resolving to a system dir is refused (#1920)"
run_test_with_setup test_absolute_project_root_is_persisted_verbatim "Absolute PROJECT_ROOT is persisted verbatim (#1920)"
run_test_with_setup test_unresolvable_relative_root_bails_out_and_clears_snapshot "Unresolvable relative root bails out and clears the snapshot (#1948)"
run_test_with_setup test_every_cd_in_fs_health_ends_options "Every cd in fs-health ends option parsing with -- (#1948)"

# Generate test report
generate_report
