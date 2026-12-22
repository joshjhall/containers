#!/usr/bin/env bash
# Unit tests: every tool *_VERSION read by dev-tools.sh / rust-dev.sh /
# golang-dev.sh is a Dockerfile ARG, so a consumer can pin it from compose build.args (#1798).
#
# The scripts read overrides as VAR="${VAR:-default}", but Docker drops a
# build arg the Dockerfile never declares — silently, with no error. Before
# #1798 a compose pin like `RUMDL_VERSION: "0.3.4"` did nothing and the image
# got the script default, so a containers bump moved every lint tool.
#
# The contract:
#   - each such var is declared `ARG VAR=` with an EMPTY default (`:-` treats
#     empty as unset, so the pinned default lives only in the script, where
#     auto-patch bumps it — a non-empty ARG default would be a second pin that
#     silently wins);
#   - the ARG is declared before the RUN step that executes the script (an
#     ARG declared after the RUN is not in its environment);
#   - an overridden version still goes through download verification.
#
# The checker runs against fixtures as well as the real tree, so each rule is
# shown to FAIL on the defect it exists for.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../framework.sh"

init_test_framework

test_suite "Dev-tool version build-arg forwarding (#1798)"

DOCKERFILE="$PROJECT_ROOT/Dockerfile"

# Vars a script reads that are deliberately NOT forwarded. Keep this short and
# give a reason for each entry.
#   SHELLCHECK_VERSION — consumed only by CI (ci.yml); the image installs the
#   distro shellcheck package, so a build arg would have nothing to pin.
NOT_FORWARDED="SHELLCHECK_VERSION"

# _script_version_vars <script> — every NAME in a `NAME="${NAME:-...}"` line.
_script_version_vars() {
    command grep -oE '^[[:space:]]*[A-Z0-9_]+_VERSION="\$\{[A-Z0-9_]+_VERSION:-' "$1" |
        command sed -E 's/^[[:space:]]*([A-Z0-9_]+)=.*/\1/' |
        command sort -u
}

# check_forwarded <script> <dockerfile> <run-marker>
# Prints one line per violation; prints nothing when the contract holds.
# <run-marker> is the script path the Dockerfile RUN step invokes.
check_forwarded() {
    local script="$1" dockerfile="$2" marker="$3"
    local run_line from_line var arg_line skip
    run_line="$(command grep -nF "$marker" "$dockerfile" | command head -n1 | command cut -d: -f1)"
    if [ -z "$run_line" ]; then
        echo "no RUN step invokes $marker"
        return 0
    fi
    # An ARG is scoped to the stage it is declared in: one from an earlier
    # stage (or the pre-FROM global scope) is not in the RUN's environment.
    from_line="$(command head -n "$run_line" "$dockerfile" | command grep -nE '^FROM ' |
        command tail -n1 | command cut -d: -f1)"
    from_line="${from_line:-0}"
    while IFS= read -r var; do
        [ -n "$var" ] || continue
        skip=false
        for s in $NOT_FORWARDED; do [ "$var" = "$s" ] && skip=true; done
        "$skip" && continue
        if command grep -qE "^ARG ${var}=.+" "$dockerfile"; then
            echo "$var: ARG has a non-empty default (must be empty; the script owns the default)"
            continue
        fi
        # The declaration that governs the RUN is the LAST one at or before it
        # (a later stage may legitimately redeclare an ARG).
        arg_line="$(command head -n "$run_line" "$dockerfile" | command grep -nE "^ARG ${var}=?\$" |
            command tail -n1 | command cut -d: -f1)"
        if [ -z "$arg_line" ]; then
            if command grep -qE "^ARG ${var}=?\$" "$dockerfile"; then
                echo "$var: ARG declared after the RUN step for $marker"
            else
                echo "$var: not declared as a Dockerfile ARG (a compose pin would be silently dropped)"
            fi
        elif [ "$arg_line" -lt "$from_line" ]; then
            echo "$var: ARG declared before the FROM of the stage that runs $marker (out of scope)"
        fi
    done < <(_script_version_vars "$script")
}

SCRATCH="$(mktemp -d)"
trap 'command rm -rf "$SCRATCH"' EXIT

# --- Real tree ---------------------------------------------------------------

test_dev_tools_vars_forwarded() {
    local out
    out="$(check_forwarded "$PROJECT_ROOT/lib/features/dev-tools.sh" "$DOCKERFILE" \
        "/tmp/build-scripts/features/dev-tools.sh")"
    assert_empty "$out" "dev-tools.sh *_VERSION vars must be forwarded: $out"
}

test_rust_dev_vars_forwarded() {
    local out
    out="$(check_forwarded "$PROJECT_ROOT/lib/features/rust-dev.sh" "$DOCKERFILE" \
        "/tmp/build-scripts/features/rust-dev.sh")"
    assert_empty "$out" "rust-dev.sh *_VERSION vars must be forwarded: $out"
}

test_golang_dev_vars_forwarded() {
    local out
    out="$(check_forwarded "$PROJECT_ROOT/lib/features/golang-dev.sh" "$DOCKERFILE" \
        "/tmp/build-scripts/features/golang-dev.sh")"
    assert_empty "$out" "golang-dev.sh *_VERSION vars must be forwarded: $out"
}

# Guards the extractor itself: if the regex ever stopped matching, the checks
# above would pass vacuously over an empty var list.
test_extractor_finds_known_vars() {
    local dev rust
    dev="$(_script_version_vars "$PROJECT_ROOT/lib/features/dev-tools.sh")"
    rust="$(_script_version_vars "$PROJECT_ROOT/lib/features/rust-dev.sh")"
    assert_contains "$dev" "RUMDL_VERSION" "extractor finds RUMDL_VERSION in dev-tools.sh"
    assert_contains "$dev" "DPRINT_VERSION" "extractor finds DPRINT_VERSION in dev-tools.sh"
    assert_contains "$rust" "CARGO_MACHETE_VERSION" "extractor finds CARGO_MACHETE_VERSION in rust-dev.sh"
    assert_contains "$(_script_version_vars "$PROJECT_ROOT/lib/features/golang-dev.sh")" \
        "GOLANGCI_LINT_VERSION" "extractor finds GOLANGCI_LINT_VERSION in golang-dev.sh"
    assert_greater_than "$(printf '%s\n' "$dev" | command wc -l)" 25 "dev-tools.sh has >25 version vars"
    assert_greater_than "$(printf '%s\n' "$rust" | command wc -l)" 15 "rust-dev.sh has >15 version vars"
}

# --- Fixtures: each rule fails on its defect ---------------------------------

_fixture() {
    # $1 = Dockerfile body; script declares FOO_VERSION and BAR_VERSION.
    printf '%s\n' 'FOO_VERSION="${FOO_VERSION:-1.0.0}"' 'BAR_VERSION="${BAR_VERSION:-2.0.0}"' \
        >"$SCRATCH/tool.sh"
    printf '%s\n' "$1" >"$SCRATCH/Dockerfile"
}

test_fixture_clean_passes() {
    _fixture "$(printf 'ARG FOO_VERSION=\nARG BAR_VERSION=\nRUN /x/tool.sh')"
    assert_empty "$(check_forwarded "$SCRATCH/tool.sh" "$SCRATCH/Dockerfile" /x/tool.sh)" \
        "fully forwarded fixture passes"
}

test_fixture_missing_arg_fails() {
    _fixture "$(printf 'ARG FOO_VERSION=\nRUN /x/tool.sh')"
    assert_contains "$(check_forwarded "$SCRATCH/tool.sh" "$SCRATCH/Dockerfile" /x/tool.sh)" \
        "BAR_VERSION: not declared" "a new unforwarded var is reported"
}

test_fixture_nonempty_default_fails() {
    _fixture "$(printf 'ARG FOO_VERSION=9.9.9\nARG BAR_VERSION=\nRUN /x/tool.sh')"
    assert_contains "$(check_forwarded "$SCRATCH/tool.sh" "$SCRATCH/Dockerfile" /x/tool.sh)" \
        "FOO_VERSION: ARG has a non-empty default" "a second (non-empty) default is reported"
}

test_fixture_arg_after_run_fails() {
    _fixture "$(printf 'ARG FOO_VERSION=\nRUN /x/tool.sh\nARG BAR_VERSION=')"
    assert_contains "$(check_forwarded "$SCRATCH/tool.sh" "$SCRATCH/Dockerfile" /x/tool.sh)" \
        "BAR_VERSION: ARG declared after the RUN step" "an ARG after the RUN is reported"
}

test_fixture_arg_in_earlier_stage_fails() {
    _fixture "$(printf 'FROM a AS one\nARG FOO_VERSION=\nARG BAR_VERSION=\nFROM b AS two\nARG FOO_VERSION=\nRUN /x/tool.sh')"
    assert_contains "$(check_forwarded "$SCRATCH/tool.sh" "$SCRATCH/Dockerfile" /x/tool.sh)" \
        "BAR_VERSION: ARG declared before the FROM" "an ARG from an earlier stage is reported"
    assert_not_contains "$(check_forwarded "$SCRATCH/tool.sh" "$SCRATCH/Dockerfile" /x/tool.sh)" \
        "FOO_VERSION" "an ARG redeclared in the RUN's own stage is accepted"
}

test_fixture_missing_run_fails() {
    _fixture "$(printf 'ARG FOO_VERSION=\nARG BAR_VERSION=')"
    assert_contains "$(check_forwarded "$SCRATCH/tool.sh" "$SCRATCH/Dockerfile" /x/tool.sh)" \
        "no RUN step invokes" "a renamed/removed RUN step is reported, not passed"
}

# --- Semantics: empty ARG -> script default, set ARG -> override -------------

test_empty_arg_keeps_script_default() {
    local line got
    line="$(command grep -E '^RUMDL_VERSION="\$\{RUMDL_VERSION:-' "$PROJECT_ROOT/lib/features/dev-tools.sh")"
    local default="${line#*:-}"
    default="${default%\}\"}"
    got="$(RUMDL_VERSION="" bash -c "$line"'; printf %s "$RUMDL_VERSION"')"
    assert_equals "$default" "$got" "empty RUMDL_VERSION falls back to the script default"
    got="$(RUMDL_VERSION="0.3.4" bash -c "$line"'; printf %s "$RUMDL_VERSION"')"
    assert_equals "0.3.4" "$got" "set RUMDL_VERSION overrides the script default"
}

# --- Verification: an override is not a bypass -------------------------------

# Drive the real install_github_release with an overridden version and stubbed
# I/O: verification must be called with the overridden version, and its
# failure (what Tier 4 returns under REQUIRE_VERIFIED_DOWNLOADS=true) must
# abort the install.
test_override_still_verified() {
    local out rc=0
    out="$(
        cd "$SCRATCH" || exit 99
        # The library refuses to load (return 1, before defining
        # install_github_release) unless feature-header's log_message exists, so
        # stub the logging API FIRST. Never `|| true` this source: a refused
        # load must fail the test loudly, not surface as "command not found".
        log_message() { :; }
        log_warning() { :; }
        log_error() { :; }
        log_command() {
            shift
            "$@"
        }
        # shellcheck source=/dev/null
        source "$PROJECT_ROOT/lib/features/lib/install-github-release.sh" >/dev/null 2>&1 ||
            {
                echo "install-github-release.sh refused to load"
                exit 98
            }
        declare -f install_github_release >/dev/null ||
            {
                echo "install_github_release not defined after source"
                exit 97
            }
        register_tool_checksum_fetcher() { :; }
        dpkg() { echo amd64; }
        create_secure_temp_dir() { command mktemp -d "$SCRATCH/dl.XXXX"; }
        # install_github_release calls `command curl`, which bypasses shell
        # functions, so stub curl on PATH: write an empty file to the -o target.
        command mkdir -p "$SCRATCH/bin"
        printf '%s\n' '#!/bin/sh' 'while [ $# -gt 0 ]; do [ "$1" = -o ] && : >"$2"; shift; done' \
            >"$SCRATCH/bin/curl"
        command chmod +x "$SCRATCH/bin/curl"
        PATH="$SCRATCH/bin:$PATH"
        verify_download_or_fail() {
            echo "verify:$1:$2:$3" >>"$SCRATCH/verify.log"
            return 1
        }
        install_github_release "rumdl" "0.3.4" "https://example.invalid/v0.3.4" \
            "rumdl-amd64.tar.gz" "rumdl-arm64.tar.gz" "sha256" "extract_flat:rumdl"
    )" || rc=$?
    assert_not_equals "0" "$rc" "install aborts when verification of an override fails ($out)"
    assert_file_contains "$SCRATCH/verify.log" "verify:tool:rumdl:0.3.4" \
        "verification ran against the overridden version"
}

run_test "test_dev_tools_vars_forwarded" "dev-tools.sh: every *_VERSION is an empty-default ARG before its RUN"
run_test "test_rust_dev_vars_forwarded" "rust-dev.sh: every *_VERSION is an empty-default ARG before its RUN"
run_test "test_golang_dev_vars_forwarded" "golang-dev.sh: every *_VERSION is an empty-default ARG before its RUN"
run_test "test_extractor_finds_known_vars" "extractor finds the known version vars (no vacuous pass)"
run_test "test_fixture_clean_passes" "fixture: fully forwarded passes"
run_test "test_fixture_missing_arg_fails" "fixture: missing ARG fails"
run_test "test_fixture_nonempty_default_fails" "fixture: non-empty ARG default fails"
run_test "test_fixture_arg_after_run_fails" "fixture: ARG after RUN fails"
run_test "test_fixture_arg_in_earlier_stage_fails" "fixture: ARG in an earlier stage fails"
run_test "test_fixture_missing_run_fails" "fixture: missing RUN step fails"
run_test "test_empty_arg_keeps_script_default" "empty ARG keeps the script default; set ARG overrides"
run_test "test_override_still_verified" "overridden version still goes through download verification"

generate_report
