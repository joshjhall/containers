#!/usr/bin/env bash
# Changed-File Test Runner
# Maps changed files to their corresponding unit tests and runs only those.
# Designed for pre-push hooks: fast feedback without running the full suite.
# Does NOT write a report file (avoids "files modified by hook" failures).

set -euo pipefail

# Pre-push must stay fast and offline-safe: skip network-bound version checks
# here (they still run in CI via run_unit_tests.sh directly). Without this, a
# foundational-file edit maps to ALL and runs the live api.github.com version
# checks, which serialize across concurrent golems and stall pushes. See #615.
# Overridable (SKIP_NETWORK_TESTS=0) for a developer who wants the full check.
export SKIP_NETWORK_TESTS="${SKIP_NETWORK_TESTS:-1}"

# Get script directory
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$TESTS_DIR")"

# Colors for output
# shellcheck source=lib/shared/colors.sh
source "$PROJECT_ROOT/lib/shared/colors.sh"

# ---------------------------------------------------------------------------
# Determine changed files
# ---------------------------------------------------------------------------
get_changed_files() {
    local remote="origin"

    local remote_head
    remote_head=$(git rev-parse --verify "${remote}/HEAD" 2>/dev/null ||
        git rev-parse --verify "${remote}/main" 2>/dev/null ||
        git rev-parse --verify "${remote}/master" 2>/dev/null || true)

    if [ -n "$remote_head" ]; then
        git diff --name-only "$remote_head"...HEAD 2>/dev/null || true
    else
        # Fallback: diff against HEAD~1 (at least catch the latest commit)
        git diff --name-only HEAD~1 HEAD 2>/dev/null || true
    fi

    # Also include any uncommitted staged/unstaged changes
    git diff --name-only HEAD 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# Map a changed file to its corresponding unit test file(s)
# ---------------------------------------------------------------------------
map_to_test() {
    local file="$1"

    case "$file" in
        # Foundational files — signal to run ALL tests
        tests/framework.sh | tests/framework/* | Dockerfile)
            echo "ALL"
            return
            ;;

        # This runner itself → its dedicated regression suite. Without this
        # arm a future edit to run_changed_tests.sh would not trigger the
        # SKIP_NETWORK_TESTS wiring guard at push time (issue #615). The
        # mapping pins are split across run-changed-tests-*.sh siblings
        # (#1480), so emit those too, globbed like lefthook.yml below.
        tests/run_changed_tests.sh)
            local test_path="${TESTS_DIR}/unit/run-changed-tests.sh" match
            if [ -f "$test_path" ]; then
                echo "$test_path"
            fi
            for match in "${TESTS_DIR}"/unit/run-changed-tests-*.sh; do
                if [ -f "$match" ]; then
                    echo "$match"
                fi
            done
            return
            ;;

        # The loaders both runner suites source to extract map_to_test (#1480).
        # Outside tests/unit/, so like the fixtures below it needs its own arm;
        # its consumers are exactly the runner's suites.
        tests/lib/run-changed-tests-loaders.sh)
            map_to_test "tests/run_changed_tests.sh"
            return
            ;;

        # lefthook.yml → every tests/unit/lefthook-*.sh policy suite (#1075).
        # Globbed rather than listed, so a new lefthook policy suite runs at
        # push time without another edit here.
        lefthook.yml)
            local match
            for match in "${TESTS_DIR}"/unit/lefthook-*.sh; do
                if [ -f "$match" ]; then
                    echo "$match"
                fi
            done
            return
            ;;

        # The memory bundle → its OKF gate (#1528). Concepts and indexes live
        # outside tests/unit/ and lib/, so without this arm a memory edit runs
        # nothing at push time and an orphaned or dangling memory reaches CI.
        .claude/memory/*.md)
            local test_path="${TESTS_DIR}/unit/okf-memory-bundle.sh"
            if [ -f "$test_path" ]; then
                echo "$test_path"
            fi
            return
            ;;

        # evidence-run.yml → every tests/unit/evidence-run-*.sh suite (#1467).
        # The workflow is pinned by more than one suite (ingest shape, trigger
        # paths), none named after it, so without this arm a workflow edit runs
        # neither at push time. Globbed like lefthook.yml above.
        .github/workflows/evidence-run.yml)
            local match
            for match in "${TESTS_DIR}"/unit/evidence-run-*.sh; do
                if [ -f "$match" ]; then
                    echo "$match"
                fi
            done
            return
            ;;

        # The runtime-lib reference scan the minimal integration test runs in
        # the image → its fixture suite (#1262). It lives outside tests/unit/,
        # so without this arm an edit to it runs nothing at push time.
        tests/lib/runtime-lib-scan.sh)
            local test_path="${TESTS_DIR}/unit/runtime/runtime-lib-scan.sh"
            if [ -f "$test_path" ]; then
                echo "$test_path"
            fi
            return
            ;;

        # The evidence-matrix suites' shared fixtures (#1381) → both suites
        # that source them. Like the scan above, they live outside tests/unit/
        # so the unit runner does not execute them as a suite. Delegating also
        # brings in the matrix lib's trigger-paths suite (#1473): an extra
        # fast suite, never a dropped one.
        tests/lib/evidence-matrix-fixtures.sh)
            map_to_test "bin/lib/evidence-matrix.sh"
            return
            ;;

        # The evidence-sources suites' shared gh stub and fixtures (#1482) →
        # every suite that sources them. Delegating to the lib collects its
        # evidence-sources-*.sh siblings and trigger-paths, as above.
        tests/lib/evidence-sources-fixtures.sh)
            map_to_test "bin/lib/evidence-sources.sh"
            return
            ;;

        # The gpg keyring suites' shared fixtures (#1456) → every suite that
        # sources them. keyring-swap*.sh is globbed so a split-out sibling
        # suite runs at push time without another edit here.
        tests/lib/gpg-keyring-fixtures.sh)
            local match
            for match in "${TESTS_DIR}/unit/bin/update-gpg-keys.sh" \
                "${TESTS_DIR}/unit/gpg-keyrings-readable.sh" \
                "${TESTS_DIR}"/unit/bin/lib/keyring-swap*.sh; do
                if [ -f "$match" ]; then
                    echo "$match"
                fi
            done
            return
            ;;

        # The bashrc op-cli suites' shared fixtures and write-run harness
        # (#1983, #1990) → every suite that sources them. Delegating to the
        # lib collects the whole tests/unit/features/lib/bashrc/ mirror, so a
        # split-out sibling runs without another edit here; the extra suites
        # it brings are fast, never a dropped one.
        tests/lib/op-cli-bashrc-fixtures.sh)
            map_to_test "lib/features/lib/bashrc/op-cli.sh"
            return
            ;;

        # The claude-mcp-lib suites' shared harness (#2030) → every suite that
        # sources it, by glob so another split-out sibling runs without an edit.
        tests/lib/claude-mcp-lib-fixtures.sh)
            local match
            for match in "${TESTS_DIR}/unit/features/lib/claude"/test_claude_mcp_*.sh; do
                if [ -f "$match" ]; then
                    echo "$match"
                fi
            done
            return
            ;;

        # The workflow-scripts-dir suite's root-gated ownership fragment
        # (#1913) → the one suite that sources it. Outside tests/unit/ like the
        # fixtures above, so without this arm an edit to it runs nothing.
        tests/lib/workflow-scripts-dir-ownership.sh)
            local test_path="${TESTS_DIR}/unit/bin/workflow-scripts-dir.sh"
            if [ -f "$test_path" ]; then
                echo "$test_path"
            fi
            return
            ;;

        # Test files themselves — run directly
        tests/unit/*.sh)
            if [ -f "${PROJECT_ROOT}/${file}" ]; then
                echo "${PROJECT_ROOT}/${file}"
            fi
            return
            ;;

        # lib/base/foo.sh → tests/unit/base/foo.sh
        lib/base/*.sh)
            local base
            base=$(basename "$file")
            local test_path="${TESTS_DIR}/unit/base/${base}"
            if [ -f "$test_path" ]; then
                echo "$test_path"
            fi
            return
            ;;

        # lib/features/lib/<subdir>/* → tests/unit/features/*<subdir>*.sh
        # Sub-files are helpers for a parent feature; match via the subdirectory name.
        # e.g. lib/features/lib/claude/claude-setup → tests/unit/features/claude-code-setup.sh
        # PLUS every suite under the mirrored tests/unit/features/lib/<subdir>/
        # (#1331): those are split out of the parent suite and were never
        # selected, so a changed resolver ran none of its own tests at push time.
        lib/features/lib/*)
            # Extract the subdirectory name (e.g. "claude" from lib/features/lib/claude/foo)
            local subdir match
            subdir=$(echo "$file" | command sed 's|lib/features/lib/\([^/]*\)/.*|\1|')
            # Mirrored suites. A top-level lib/features/lib/foo.sh has no subdir
            # (the sed leaves the path unchanged): map it to its same-named
            # mirror only, never a subdir glob.
            if [ "$subdir" != "$file" ]; then
                for match in "${TESTS_DIR}"/unit/features/lib/"${subdir}"/*.sh; do
                    [ -f "$match" ] && echo "$match"
                done
            elif [ -f "${TESTS_DIR}/unit/features/lib/$(basename "$file")" ]; then
                echo "${TESTS_DIR}/unit/features/lib/$(basename "$file")"
            fi
            # First try exact basename match
            local base
            base=$(basename "$file")
            base="${base%.*}.sh"
            local test_path="${TESTS_DIR}/unit/features/${base}"
            if [ -f "$test_path" ]; then
                echo "$test_path"
                return
            fi
            # Fall back to glob matching on the subdirectory name
            for match in "${TESTS_DIR}"/unit/features/*"${subdir}"*.sh; do
                if [ -f "$match" ]; then
                    echo "$match"
                    return
                fi
            done
            return
            ;;

        # lib/features/foo.sh → tests/unit/features/foo.sh
        lib/features/*.sh)
            local base
            base=$(basename "$file")
            local test_path="${TESTS_DIR}/unit/features/${base}"
            if [ -f "$test_path" ]; then
                echo "$test_path"
            fi
            return
            ;;

        # lib/runtime/secrets/foo.sh → tests/unit/runtime/secrets/foo.sh
        lib/runtime/secrets/*.sh)
            local base
            base=$(basename "$file")
            local test_path="${TESTS_DIR}/unit/runtime/secrets/${base}"
            if [ -f "$test_path" ]; then
                echo "$test_path"
            fi
            return
            ;;

        # lib/runtime/commands/foo → tests/unit/runtime/foo.sh (no ext on source)
        # plus every split sibling tests/unit/runtime/foo-*.sh (#1733: the
        # setup-git #1533 cases moved to setup-git-identity.sh; emitting only
        # the exact match would silently drop them from the push gate).
        # The glob is a dash-prefix match, so a command named like a prefix
        # of another (a future `setup` vs setup-gh.sh) would also pull in
        # those suites. That over-match only runs EXTRA suites, never fewer,
        # the same trade the lib/runtime/*.sh arm below accepts.
        lib/runtime/commands/*)
            local base match
            base=$(basename "$file")
            local test_path="${TESTS_DIR}/unit/runtime/${base}.sh"
            if [ -f "$test_path" ]; then
                echo "$test_path"
            fi
            # if/fi, not `[ -f ] && echo`: an unmatched glob would leave the
            # loop (and the bare return) at status 1, aborting the set -e
            # caller's `result=$(map_to_test ...)` for every command with no
            # split sibling.
            for match in "${TESTS_DIR}"/unit/runtime/"${base}"-*.sh; do
                if [ -f "$match" ]; then
                    echo "$match"
                fi
            done
            return 0
            ;;

        # lib/runtime/lib/workspace-fs-health-*.sh → every fs-health suite.
        # These are fragments SOURCED by 42-workspace-fs-health.sh (#1090), with
        # no suite of their own: their coverage is the script's coverage, so map
        # as if the script itself changed. Without this arm they fall into the
        # basename arm below, find no workspace-fs-health-repo-tree*.sh suite,
        # and an edit to the moved checks runs no tests at push time. Must sit
        # ABOVE that arm — `*` in a case pattern also matches `/`.
        lib/runtime/lib/workspace-fs-health-*.sh)
            map_to_test "lib/runtime/42-workspace-fs-health.sh"
            return
            ;;

        # lib/runtime/lib/op-secrets-cache.sh → its own library suite PLUS the
        # with-op-secrets launcher suites (#1981). The launcher suite loads the
        # lib through OP_SECRETS_CACHE_LIB and mutation-checks its -O owner
        # guard (test_foreign_cache_ignored), so the basename arm below — which
        # finds only op-secrets-cache.sh — would skip that coverage at push
        # time. Delegating to the commands arm picks up every with-op-secrets-*
        # split sibling too. Must sit ABOVE the lib/runtime/*.sh arm.
        lib/runtime/lib/op-secrets-cache.sh)
            local lib_suite="${TESTS_DIR}/unit/runtime/op-secrets-cache.sh"
            # if/fi, not `[ -f ] && echo`: see the commands arm's set -e note.
            if [ -f "$lib_suite" ]; then
                command echo "$lib_suite"
            fi
            map_to_test "lib/runtime/commands/with-op-secrets"
            return 0
            ;;

        # lib/runtime/foo.sh → tests/unit/runtime/foo*.sh (all sibling suites)
        #
        # Three things beyond a plain basename match, all load-bearing (#832):
        #
        # 1. TRY BOTH THE PREFIXED AND UNPREFIXED NAME. Runtime scripts carry a
        #    boot-order prefix, and the test files are INCONSISTENT about
        #    keeping it: tests/unit/runtime/05-cleanup-init-env.sh and
        #    60-setup-git.sh keep theirs, while workspace-fs-health.sh drops it.
        #    Matching only the prefixed name missed the third; matching only the
        #    stripped name misses the first two — and worse, "60-setup-git.sh"
        #    stripped to "setup-git.sh" resolves to a REAL but UNRELATED suite
        #    (the one for lib/runtime/commands/setup-git), so a wrong-suite match
        #    looks like success. Both spellings are therefore tried.
        #
        # 2. EMIT EVERY SIBLING, NOT THE FIRST. One runtime script can be
        #    covered by several suites split along a seam (workspace-fs-health.sh,
        #    -submodules.sh, -cron-entry.sh). Returning after the first would
        #    make coverage depend on glob order, so a split silently narrows what
        #    runs. Same glob-fanout shape as the lib/features/lib arm above,
        #    minus the early return.
        #
        # 3. FAIL VISIBLY-EMPTY, NOT SILENTLY-WRONG. The original arm built one
        #    path that never existed and emitted nothing; "no match" and "no
        #    tests needed" are indistinguishable to the caller, so a changed
        #    runtime script ran no tests at push time with no error to notice.
        #    That is the whole bug class this arm now guards against, which is
        #    why it is covered by tests in tests/unit/run-changed-tests.sh.
        #
        # Unlike the bin arm, this fanout deliberately has NO longest-stem
        # ownership guard (#1031). The guard would drop
        # workspace-fs-health-cron-entry.sh from 42-workspace-fs-health.sh,
        # because lib/runtime/workspace-fs-health-cron.sh is a longer matching
        # stem — yet that suite is fs-health coverage the #832 pin expects. The
        # over-match only ever runs EXTRA suites, never skips one, so it is
        # accepted here.
        lib/runtime/*.sh)
            local base stripped candidate match
            base=$(basename "$file")
            stripped="${base#[0-9][0-9]-}"

            # Deduplicate: when the name carries no NN- prefix, $base and
            # $stripped are identical and the two passes would emit twice.
            local emitted=""
            for candidate in "$base" "$stripped"; do
                local exact="${TESTS_DIR}/unit/runtime/${candidate}"
                if [ -f "$exact" ] && [[ "$emitted" != *"|$exact|"* ]]; then
                    command echo "$exact"
                    emitted="${emitted}|$exact|"
                fi

                # Sibling suites: <stem>-<concern>.sh alongside the exact match.
                for match in "${TESTS_DIR}"/unit/runtime/"${candidate%.sh}"-*.sh; do
                    if [ -f "$match" ] && [[ "$emitted" != *"|$match|"* ]]; then
                        command echo "$match"
                        emitted="${emitted}|$match|"
                    fi
                done
            done
            return
            ;;

        # bin/foo.sh → tests/unit/bin/foo.sh plus its foo-*.sh sibling suites.
        # Same reasoning as the lib/runtime arm's point 2: a suite split along a
        # seam (check-versions.sh / check-versions-checkers.sh, #1024) must not
        # silently drop the moved half from the push-time run. Two guards keep
        # the fanout from collecting suites that belong to another script (#1031):
        #
        # 1. MAP BY PATH UNDER bin/, NOT BASENAME. A case `*` also matches `/`,
        #    so bin/lib/x.sh lands here; its suite lives at tests/unit/bin/lib/x.sh,
        #    and a basename lookup would either miss it or hit an unrelated
        #    top-level suite of the same name.
        #
        # 2. LONGEST STEM OWNS THE SUITE. A sibling <stem>-<rest>.sh is skipped
        #    when some longer stem between it and ours (<stem>-<rest> trimmed at
        #    each `-` from the right) is a real bin script — that script owns
        #    the suite. So a future bin/check.sh does not collect check-versions*.sh,
        #    while check-versions-checkers.sh stays with bin/check-versions.sh
        #    because no bin/check-versions-checkers.sh exists.
        #
        # The scripts evidence-run.yml runs or sources (its bin/ `paths:`
        # filters) also map to the trigger-paths suite (#1473). An edit that
        # adds a `source` of an uncovered helper is a trigger-paths gap, which
        # that suite derives from these very files; their own suites cannot see
        # it, so without this only full CI would.
        bin/*.sh)
            local rel own match mstem candidate owned
            case "$file" in
                bin/lib/evidence-*.sh | bin/ingest-evidence*.sh)
                    if [ -f "${TESTS_DIR}/unit/evidence-run-trigger-paths.sh" ]; then
                        echo "${TESTS_DIR}/unit/evidence-run-trigger-paths.sh"
                    fi
                    ;;
            esac
            rel="${file#bin/}"
            own="${rel%.sh}"
            local test_path="${TESTS_DIR}/unit/bin/${rel}"
            if [ -f "$test_path" ]; then
                echo "$test_path"
            fi
            for match in "${TESTS_DIR}"/unit/bin/"${own}"-*.sh; do
                [ -f "$match" ] || continue
                mstem="${match#"${TESTS_DIR}"/unit/bin/}"
                mstem="${mstem%.sh}"
                owned=false
                candidate="$mstem"
                while [ ${#candidate} -gt ${#own} ]; do
                    if [ -f "${PROJECT_ROOT}/bin/${candidate}.sh" ]; then
                        owned=true
                        break
                    fi
                    candidate="${candidate%-*}"
                done
                [ "$owned" = true ] || echo "$match"
            done
            return
            ;;

        # .devcontainer/foo.sh → tests/unit/.devcontainer/foo.sh (#1067).
        # Map by path under .devcontainer/, not basename: a case `*` also
        # matches `/`, so nested scripts must not fold onto a root suite.
        .devcontainer/*.sh)
            local test_path="${TESTS_DIR}/unit/${file}"
            if [ -f "$test_path" ]; then
                echo "$test_path"
            fi
            return
            ;;

        # cmd/igor/ was removed in v5 — skip Go tests
        cmd/igor/*.go)
            return
            ;;
    esac

    # No mapping found — no tests to run for this file
}

# map_changed_files - read changed paths on stdin, print one mapped test path
# per line (or a single "ALL" and stop). The main block dedupes the result.
#
# map_to_test emits one path PER LINE — several when a suite is split into
# siblings (#832, #1024). Each line must stay its own entry: the old loop
# trimmed the result with `| xargs`, which joined a multi-path result into one
# space-separated string that is not a file, so the -f check dropped it and a
# split suite ran NOTHING at push time. Kept as a function so
# tests/unit/run-changed-tests.sh can drive this loop, not just map_to_test.
map_changed_files() {
    local file result path
    while IFS= read -r file; do
        [ -z "$file" ] && continue
        result=$(map_to_test "$file")
        while IFS= read -r path; do
            # Trim surrounding whitespace; skip empty lines
            path="${path#"${path%%[![:space:]]*}"}"
            path="${path%"${path##*[![:space:]]}"}"
            [ -z "$path" ] && continue
            command echo "$path"
            [ "$path" = "ALL" ] && return 0
        done <<<"$result"
    done
}

# collect_test_files - read mapped test paths (map_changed_files output) on
# stdin and set the globals the main block acts on:
#   RUN_ALL       true when an "ALL" line was seen (remaining input ignored)
#   RUN_GO_TESTS  true when the GO_TEST sentinel was seen (never a TEST_FILES entry)
#   TEST_FILES    deduplicated, existing test files, sorted
# Overlapping changed files (bin/check-versions.sh plus its own suite) map to
# the same path; the associative array collapses them to one run. Kept as a
# function so tests/unit/run-changed-tests.sh can pin this step (#1031). Feed it
# with `< <(...)`, not a pipe — a pipeline subshell would discard the globals.
collect_test_files() {
    local path tf
    local -A seen=()
    RUN_ALL=false
    RUN_GO_TESTS=false
    TEST_FILES=()

    while IFS= read -r path; do
        if [ "$path" = "ALL" ]; then
            RUN_ALL=true
            return 0
        fi
        seen["$path"]=1
    done

    if [[ -v "seen[GO_TEST]" ]]; then
        RUN_GO_TESTS=true
        unset 'seen[GO_TEST]'
    fi

    for tf in "${!seen[@]}"; do
        # Skip empty keys (defensive - should not happen)
        [ -z "$tf" ] && continue
        [ ! -f "$tf" ] && continue
        TEST_FILES+=("$tf")
    done

    # Sort for deterministic order (guard against empty array producing a blank line)
    if [ ${#TEST_FILES[@]} -gt 0 ]; then
        mapfile -t TEST_FILES < <(printf '%s\n' "${TEST_FILES[@]}" | command sort)
    fi
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
echo -e "${BLUE}=== Changed-File Unit Test Runner ===${NC}"
echo "Project Root: $PROJECT_ROOT"
echo ""

# Collect changed files
CHANGED_FILES=$(get_changed_files)

if [ -z "$CHANGED_FILES" ]; then
    echo -e "${GREEN}No changed files detected — nothing to test.${NC}"
    exit 0
fi

echo -e "${BLUE}Changed files:${NC}"
echo "$CHANGED_FILES" | command sort -u | while IFS= read -r f; do
    echo "  $f"
done
echo ""

# Map changed files to test files
collect_test_files < <(echo "$CHANGED_FILES" | command sort -u | map_changed_files)

# If foundational file changed, fall back to full suite
if [ "$RUN_ALL" = true ]; then
    echo -e "${YELLOW}Foundational file changed — running full unit test suite.${NC}"
    echo ""
    exec "$TESTS_DIR/run_unit_tests.sh"
fi

if [ ${#TEST_FILES[@]} -eq 0 ] && [ "$RUN_GO_TESTS" = false ]; then
    echo -e "${GREEN}No unit tests match the changed files — nothing to run.${NC}"
    exit 0
fi

if [ ${#TEST_FILES[@]} -gt 0 ]; then
    echo -e "${BLUE}Tests to run (${#TEST_FILES[@]}):${NC}"
    for tf in "${TEST_FILES[@]}"; do
        echo "  - $(basename "$tf")"
    done
fi
if [ "$RUN_GO_TESTS" = true ]; then
    echo -e "${BLUE}Go tests: cmd/igor${NC}"
fi
echo ""

# ---------------------------------------------------------------------------
# Run matched tests (same execution logic as run_unit_tests.sh)
# ---------------------------------------------------------------------------
TOTAL_TESTS=0
TOTAL_PASSED=0
TOTAL_FAILED=0
TOTAL_SKIPPED=0
FAILED_SUITES=()

for test_file in "${TEST_FILES[@]}"; do
    test_name=$(basename "$test_file" .sh)
    echo -e "${BLUE}Running $test_name...${NC}"

    chmod +x "$test_file"

    if output=$("$test_file" 2>&1); then
        suite_passed=$(echo "$output" | command grep -o "Passed:[[:space:]]*[0-9]*" | command grep -o "[0-9]*" || echo "0")
        suite_failed=$(echo "$output" | command grep -o "Failed:[[:space:]]*[0-9]*" | command grep -o "[0-9]*" || echo "0")
        suite_skipped=$(echo "$output" | command grep -o "Skipped:[[:space:]]*[0-9]*" | command grep -o "[0-9]*" || echo "0")
        suite_total=$((suite_passed + suite_failed + suite_skipped))

        TOTAL_TESTS=$((TOTAL_TESTS + suite_total))
        TOTAL_PASSED=$((TOTAL_PASSED + suite_passed))
        TOTAL_FAILED=$((TOTAL_FAILED + suite_failed))
        TOTAL_SKIPPED=$((TOTAL_SKIPPED + suite_skipped))

        if [ "$suite_failed" -eq 0 ]; then
            echo -e "  ${GREEN}✓ PASS${NC} ($suite_passed passed, $suite_skipped skipped)"
        else
            echo -e "  ${RED}✗ FAIL${NC} ($suite_passed passed, $suite_failed failed, $suite_skipped skipped)"
            FAILED_SUITES+=("$test_name")
        fi
    else
        suite_rc=$?
        # A suite can exit non-zero while its own report says 0 failed: the
        # framework's generate_report is the last command under `set -e`, so an
        # I/O error emitting the report becomes the suite's status. Say so
        # explicitly instead of "failed to run" — that wording sent a previous
        # investigation looking for a broken test that did not exist.
        if echo "$output" | command grep -qE "^  Failed:[[:space:]]+0$"; then
            echo -e "  ${RED}✗ ERROR${NC} (exit $suite_rc, but the suite reported 0 failed —"
            echo "    infrastructure error, not a test failure; see tests/framework.sh generate_report)"
        else
            echo -e "  ${RED}✗ ERROR${NC} (Test suite failed to run, exit $suite_rc)"
        fi
        echo "  Output: $output"
        FAILED_SUITES+=("$test_name")
        TOTAL_FAILED=$((TOTAL_FAILED + 1))
    fi
    echo ""
done

# ---------------------------------------------------------------------------
# Run Go tests if igor files changed (skip if cmd/igor/ no longer exists)
# ---------------------------------------------------------------------------
if [ "$RUN_GO_TESTS" = true ] && [ -d "${PROJECT_ROOT}/cmd/igor" ]; then
    echo -e "${BLUE}Running Go tests (cmd/igor)...${NC}"
    if (cd "${PROJECT_ROOT}/cmd/igor" && command go test ./... 2>&1); then
        echo -e "  ${GREEN}✓ PASS${NC} (go test)"
        TOTAL_TESTS=$((TOTAL_TESTS + 1))
        TOTAL_PASSED=$((TOTAL_PASSED + 1))
    else
        echo -e "  ${RED}✗ FAIL${NC} (go test)"
        FAILED_SUITES+=("go-test-igor")
        TOTAL_TESTS=$((TOTAL_TESTS + 1))
        TOTAL_FAILED=$((TOTAL_FAILED + 1))
    fi
    echo ""
fi

# ---------------------------------------------------------------------------
# Summary (no report file written)
# ---------------------------------------------------------------------------
echo -e "${BLUE}=== Changed-File Test Summary ===${NC}"
echo "Test Results:"
echo "  Total Tests: $TOTAL_TESTS"
echo -e "  Passed: ${GREEN}$TOTAL_PASSED${NC}"
if [ "$TOTAL_FAILED" -gt 0 ]; then
    echo -e "  Failed: ${RED}$TOTAL_FAILED${NC}"
else
    echo -e "  Failed: $TOTAL_FAILED"
fi
echo -e "  Skipped: ${YELLOW}$TOTAL_SKIPPED${NC}"

if [ "$TOTAL_TESTS" -gt 0 ]; then
    PASS_RATE=$(((TOTAL_PASSED * 100) / TOTAL_TESTS))
    echo "  Pass Rate: $PASS_RATE%"
fi
echo ""

if [ ${#FAILED_SUITES[@]} -gt 0 ]; then
    echo -e "${RED}Failed Test Suites:${NC}"
    for suite in "${FAILED_SUITES[@]}"; do
        echo "  - $suite"
    done
    echo ""
fi

if [ "$TOTAL_FAILED" -gt 0 ]; then
    echo -e "${RED}Some tests failed. Check individual test outputs for details.${NC}"
    exit 1
else
    echo -e "${GREEN}All changed-file tests passed!${NC}"
    exit 0
fi
