#!/usr/bin/env bash
# Unit tests for lib/base/checksum-verification.sh
# Tests 4-tier checksum verification system for download integrity

set -euo pipefail

# Source test framework
source "$(dirname "${BASH_SOURCE[0]}")/../../framework.sh"

# Initialize test framework
init_test_framework

# Test suite
test_suite "Checksum Verification Tests"

# Source files under test
SOURCE_FILE="$PROJECT_ROOT/lib/base/checksum-verification.sh"
TIER4_SOURCE_FILE="$PROJECT_ROOT/lib/base/checksum-tier4.sh"
PINNED_SOURCE_FILE="$PROJECT_ROOT/lib/base/checksum-pinned.sh"
FETCH_SOURCE_FILE="$PROJECT_ROOT/lib/base/checksum-fetch.sh"

# Setup function - runs before each test
setup() {
    local unique_id
    unique_id="$$-$(date +%s%N)"
    export TEST_TEMP_DIR="$TEST_SCRATCH_BASE/test-checksum-verify-$unique_id"
    mkdir -p "$TEST_TEMP_DIR"
}

# Teardown function - runs after each test
teardown() {
    if [ -n "${TEST_TEMP_DIR:-}" ]; then
        command rm -rf "$TEST_TEMP_DIR"
    fi
    unset TEST_TEMP_DIR 2>/dev/null || true
}

# Helper: run a subshell that sources the file and outputs result on last line
# All log output is suppressed (sent to /dev/null)
_run_checksum_subshell() {
    # Runs the provided commands in a subshell, suppressing all log output
    # Usage: result=$(_run_checksum_subshell "commands...")
    /usr/bin/env -u BASH_ENV /bin/bash -c "
        # Provide fallback functions for dependencies not available in test
        log_message() { :; }
        log_error() { :; }
        log_info() { :; }
        log_warn() { :; }
        verify_signature() { return 1; }
        fetch_ruby_checksum() { return 1; }
        fetch_go_checksum() { return 1; }
        export -f log_message log_error log_info log_warn
        export -f verify_signature fetch_ruby_checksum fetch_go_checksum
        export CHECKSUMS_DB='${TEST_TEMP_DIR}/checksums.json'
        source '$TIER4_SOURCE_FILE' >/dev/null 2>&1
        source '$PINNED_SOURCE_FILE' >/dev/null 2>&1
        source '$FETCH_SOURCE_FILE' >/dev/null 2>&1
        source '$SOURCE_FILE' >/dev/null 2>&1
        $1
    " 2>/dev/null
}

# Helper: write a PATH-stub curl that serves $1 as the body of every request.
# A function mock can't intercept the source's `command curl`; a PATH stub can.
# With no fixture (or a missing one) the stub fails like an unreachable host.
_make_curl_stub() {
    local fixture="${1:-}"
    mkdir -p "$TEST_TEMP_DIR/bin"
    command cat >"$TEST_TEMP_DIR/bin/curl" <<STUB
#!/bin/bash
fixture='$fixture'
[ -n "\$fixture" ] && [ -f "\$fixture" ] || exit 22
out=""
while [ \$# -gt 0 ]; do
    case "\$1" in
        -o) out="\$2"; shift 2 ;;
        *) shift ;;
    esac
done
if [ -n "\$out" ]; then
    command cat "\$fixture" >"\$out" 2>/dev/null || exit 23
else
    command cat "\$fixture"
fi
STUB
    chmod +x "$TEST_TEMP_DIR/bin/curl"
}

# Helper: a SHASUMS256.txt shaped like nodejs.org's, with distinct x64 and
# arm64 entries plus a .tar.gz decoy for each.
#   $1 - x64 .tar.xz hash, $2 - arm64 .tar.xz hash
_write_node_shasums() {
    local zeros="0000000000000000000000000000000000000000000000000000000000000000"
    command cat >"$TEST_TEMP_DIR/SHASUMS256.txt" <<SUMS
${zeros}  node-v22.23.3-linux-arm64.tar.gz
$2  node-v22.23.3-linux-arm64.tar.xz
${zeros}  node-v22.23.3-linux-x64.tar.gz
$1  node-v22.23.3-linux-x64.tar.xz
SUMS
}

# ============================================================================
# Static Analysis Tests
# ============================================================================

test_strict_mode() {
    assert_file_contains "$SOURCE_FILE" "set -euo pipefail" "Script uses strict mode"
}

test_defines_verify_signature_tier() {
    assert_file_contains "$SOURCE_FILE" "verify_signature_tier()" \
        "Script defines verify_signature_tier function"
}

test_defines_lookup_pinned_checksum() {
    assert_file_contains "$PINNED_SOURCE_FILE" "lookup_pinned_checksum()" \
        "Script defines lookup_pinned_checksum function"
}

test_defines_verify_pinned_checksum() {
    assert_file_contains "$PINNED_SOURCE_FILE" "verify_pinned_checksum()" \
        "Script defines verify_pinned_checksum function"
}

test_defines_verify_published_checksum() {
    assert_file_contains "$SOURCE_FILE" "verify_published_checksum()" \
        "Script defines verify_published_checksum function"
}

test_defines_verify_calculated_checksum() {
    assert_file_contains "$TIER4_SOURCE_FILE" "verify_calculated_checksum()" \
        "Tier 4 module defines verify_calculated_checksum function"
}

test_defines_verify_download() {
    assert_file_contains "$SOURCE_FILE" "verify_download()" \
        "Script defines verify_download function"
}

# ============================================================================
# Functional Tests - lookup_pinned_checksum()
# ============================================================================

test_lookup_pinned_checksum_missing_db() {
    # When checksums.json does not exist, lookup should return 1
    local exit_code=0
    _run_checksum_subshell "
        export CHECKSUMS_DB='$TEST_TEMP_DIR/nonexistent-checksums.json'
        lookup_pinned_checksum 'language' 'python' '3.12.7'
    " || exit_code=$?

    assert_equals "1" "$exit_code" "lookup_pinned_checksum returns 1 when checksums.json missing"
}

test_lookup_pinned_checksum_valid_language() {
    # Create a valid checksums.json with a known checksum
    local expected_hash="a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2"
    command cat >"$TEST_TEMP_DIR/checksums.json" <<EOF
{
    "languages": {
        "python": {
            "versions": {
                "3.12.7": {
                    "sha256": "$expected_hash"
                }
            }
        }
    },
    "tools": {}
}
EOF

    local result
    result=$(_run_checksum_subshell "
        export CHECKSUMS_DB='$TEST_TEMP_DIR/checksums.json'
        lookup_pinned_checksum 'language' 'python' '3.12.7'
    ")

    assert_equals "$expected_hash" "$result" "lookup_pinned_checksum returns correct hash for known version"
}

test_lookup_pinned_checksum_valid_tool() {
    local expected_hash="f1e2d3c4b5a6f1e2d3c4b5a6f1e2d3c4b5a6f1e2d3c4b5a6f1e2d3c4b5a6f1e2"
    command cat >"$TEST_TEMP_DIR/checksums.json" <<EOF
{
    "languages": {},
    "tools": {
        "gh": {
            "versions": {
                "2.60.1": {
                    "sha256": "$expected_hash"
                }
            }
        }
    }
}
EOF

    local result
    result=$(_run_checksum_subshell "
        export CHECKSUMS_DB='$TEST_TEMP_DIR/checksums.json'
        lookup_pinned_checksum 'tool' 'gh' '2.60.1'
    ")

    assert_equals "$expected_hash" "$result" "lookup_pinned_checksum returns correct hash for tool"
}

test_lookup_pinned_checksum_unknown_version() {
    command cat >"$TEST_TEMP_DIR/checksums.json" <<EOF
{
    "languages": {
        "python": {
            "versions": {
                "3.12.7": {
                    "sha256": "abcdef1234567890abcdef1234567890abcdef1234567890abcdef1234567890"
                }
            }
        }
    },
    "tools": {}
}
EOF

    local exit_code=0
    _run_checksum_subshell "
        export CHECKSUMS_DB='$TEST_TEMP_DIR/checksums.json'
        lookup_pinned_checksum 'language' 'python' '3.11.0'
    " || exit_code=$?

    assert_equals "1" "$exit_code" "lookup_pinned_checksum returns 1 for unknown version"
}

test_lookup_pinned_checksum_skips_placeholder() {
    command cat >"$TEST_TEMP_DIR/checksums.json" <<EOF
{
    "languages": {
        "python": {
            "versions": {
                "3.12.7": {
                    "sha256": "placeholder_actual_checksum_needed"
                }
            }
        }
    },
    "tools": {}
}
EOF

    local exit_code=0
    _run_checksum_subshell "
        export CHECKSUMS_DB='$TEST_TEMP_DIR/checksums.json'
        lookup_pinned_checksum 'language' 'python' '3.12.7'
    " || exit_code=$?

    assert_equals "1" "$exit_code" "lookup_pinned_checksum rejects placeholder checksums"
}

test_lookup_pinned_checksum_arch_specific() {
    local expected_amd64="aaaa000000000000000000000000000000000000000000000000000000000001"
    local expected_arm64="bbbb000000000000000000000000000000000000000000000000000000000002"
    command cat >"$TEST_TEMP_DIR/checksums.json" <<EOF
{
    "languages": {},
    "tools": {
        "direnv": {
            "versions": {
                "2.37.1": {
                    "checksums": {
                        "amd64": { "sha256": "$expected_amd64" },
                        "arm64": { "sha256": "$expected_arm64" }
                    }
                }
            }
        }
    }
}
EOF

    local result_amd64
    result_amd64=$(_run_checksum_subshell "
        export CHECKSUMS_DB='$TEST_TEMP_DIR/checksums.json'
        lookup_pinned_checksum 'tool' 'direnv' '2.37.1' 'amd64'
    ")
    assert_equals "$expected_amd64" "$result_amd64" "lookup_pinned_checksum returns amd64 hash"

    local result_arm64
    result_arm64=$(_run_checksum_subshell "
        export CHECKSUMS_DB='$TEST_TEMP_DIR/checksums.json'
        lookup_pinned_checksum 'tool' 'direnv' '2.37.1' 'arm64'
    ")
    assert_equals "$expected_arm64" "$result_arm64" "lookup_pinned_checksum returns arm64 hash"
}

test_lookup_pinned_checksum_arch_fallback_to_noarch() {
    # When arch is specified but only a flat sha256 exists, fall back to it
    local expected_hash="cccc000000000000000000000000000000000000000000000000000000000003"
    command cat >"$TEST_TEMP_DIR/checksums.json" <<EOF
{
    "languages": {},
    "tools": {
        "entr": {
            "versions": {
                "5.8": {
                    "sha256": "$expected_hash"
                }
            }
        }
    }
}
EOF

    local result
    result=$(_run_checksum_subshell "
        export CHECKSUMS_DB='$TEST_TEMP_DIR/checksums.json'
        lookup_pinned_checksum 'tool' 'entr' '5.8' 'amd64'
    ")
    assert_equals "$expected_hash" "$result" "lookup_pinned_checksum falls back to arch-independent hash"
}

# ============================================================================
# Functional Tests - verify_calculated_checksum()
# ============================================================================

test_verify_calculated_checksum_returns_2() {
    # Create a test file to calculate checksum for
    echo "test file content" >"$TEST_TEMP_DIR/testfile.tgz"

    local exit_code=0
    _run_checksum_subshell "
        verify_calculated_checksum '$TEST_TEMP_DIR/testfile.tgz'
    " || exit_code=$?

    assert_equals "2" "$exit_code" "verify_calculated_checksum returns 2 (unverified/TOFU)"
}

test_verify_calculated_checksum_returns_2_for_binary_file() {
    # Create a binary-like file
    dd if=/dev/urandom of="$TEST_TEMP_DIR/binary.tgz" bs=1024 count=1 2>/dev/null

    local exit_code=0
    _run_checksum_subshell "
        verify_calculated_checksum '$TEST_TEMP_DIR/binary.tgz'
    " || exit_code=$?

    assert_equals "2" "$exit_code" "verify_calculated_checksum returns 2 for binary files"
}

test_verify_calculated_checksum_logs_only_the_hash() {
    local expected
    echo "test file content" >"$TEST_TEMP_DIR/testfile.tgz"
    expected=$(sha256sum "$TEST_TEMP_DIR/testfile.tgz" | command awk '{print $1}')

    _run_checksum_subshell "
        log_message() { echo \"\$*\" >>'$TEST_TEMP_DIR/messages.log'; }
        verify_calculated_checksum '$TEST_TEMP_DIR/testfile.tgz'
    " || true

    assert_file_contains "$TEST_TEMP_DIR/messages.log" "Calculated SHA256: $expected\$" \
        "the logged value is the hash without the file name"
}

test_verify_calculated_checksum_returns_1_without_a_hash() {
    # Feature scripts may not set pipefail, so the result can't depend on it.
    local pipefail exit_code
    echo "content" >"$TEST_TEMP_DIR/file.tgz"
    for pipefail in -o +o; do
        exit_code=0
        _run_checksum_subshell "
            set $pipefail pipefail
            verify_calculated_checksum '$TEST_TEMP_DIR/absent.tgz'
        " || exit_code=$?
        assert_equals "1" "$exit_code" "returns 1 for a nonexistent file (set $pipefail pipefail)"

        exit_code=0
        _run_checksum_subshell "
            set $pipefail pipefail
            sha256sum() { echo 'abc123  file.tgz'; return 1; }
            verify_calculated_checksum '$TEST_TEMP_DIR/file.tgz'
        " || exit_code=$?
        assert_equals "1" "$exit_code" "returns 1 when sha256sum fails (set $pipefail pipefail)"

        exit_code=0
        _run_checksum_subshell "
            set $pipefail pipefail
            sha256sum() { :; }
            verify_calculated_checksum '$TEST_TEMP_DIR/file.tgz'
        " || exit_code=$?
        assert_equals "1" "$exit_code" "returns 1 when the hash is empty (set $pipefail pipefail)"
    done
}

# ============================================================================
# Functional Tests - verify_pinned_checksum()
# ============================================================================

test_verify_pinned_checksum_match() {
    # Create a file and compute its real sha256sum, then populate checksums.json
    # with the matching hash — verify_pinned_checksum should return 0.
    echo "checksum match test content" >"$TEST_TEMP_DIR/match-test.tgz"
    local real_hash
    real_hash=$(sha256sum "$TEST_TEMP_DIR/match-test.tgz" | command awk '{print $1}')

    command cat >"$TEST_TEMP_DIR/checksums.json" <<EOJSON
{
    "languages": {
        "testlang": {
            "versions": {
                "1.0.0": {
                    "sha256": "$real_hash"
                }
            }
        }
    },
    "tools": {}
}
EOJSON

    local exit_code=0
    _run_checksum_subshell "
        export CHECKSUMS_DB='$TEST_TEMP_DIR/checksums.json'
        verify_pinned_checksum 'language' 'testlang' '1.0.0' '$TEST_TEMP_DIR/match-test.tgz'
    " || exit_code=$?

    assert_equals "0" "$exit_code" "verify_pinned_checksum returns 0 when checksum matches"
}

test_verify_pinned_checksum_mismatch() {
    # Create a file but populate checksums.json with a WRONG hash —
    # verify_pinned_checksum should return 2, distinct from 1 (no pin).
    echo "checksum mismatch test content" >"$TEST_TEMP_DIR/mismatch-test.tgz"
    local wrong_hash="0000000000000000000000000000000000000000000000000000000000000000"

    command cat >"$TEST_TEMP_DIR/checksums.json" <<EOJSON
{
    "languages": {
        "testlang": {
            "versions": {
                "2.0.0": {
                    "sha256": "$wrong_hash"
                }
            }
        }
    },
    "tools": {}
}
EOJSON

    local exit_code=0
    _run_checksum_subshell "
        export CHECKSUMS_DB='$TEST_TEMP_DIR/checksums.json'
        verify_pinned_checksum 'language' 'testlang' '2.0.0' '$TEST_TEMP_DIR/mismatch-test.tgz'
    " || exit_code=$?

    assert_equals "2" "$exit_code" "verify_pinned_checksum returns 2 when checksum does not match"
}

test_verify_pinned_checksum_no_pin() {
    echo "unpinned content" >"$TEST_TEMP_DIR/unpinned.tgz"
    echo '{"languages":{},"tools":{}}' >"$TEST_TEMP_DIR/checksums.json"

    local exit_code=0
    _run_checksum_subshell "
        export CHECKSUMS_DB='$TEST_TEMP_DIR/checksums.json'
        verify_pinned_checksum 'language' 'testlang' '2.0.0' '$TEST_TEMP_DIR/unpinned.tgz'
    " || exit_code=$?

    assert_equals "1" "$exit_code" "verify_pinned_checksum returns 1 when no checksum is pinned"
}

# Helper: run verify_download against a DB that pins version 1.0.0 of "pinned"
# (as both a language and a tool) to a hash the file does not have. Tier 3 is
# stubbed to leave a marker, so a fall-through is visible. Sourcing
# checksum-pinned.sh resets CHECKSUMS_DB, so it is set again afterwards.
#   $1 - category, $2 - version to verify
#   $3 - Tier 3 status: 0 (would pass), 1 (unavailable, so Tier 4 is next) or an
#     unexpected one
#   $4 - optional database content, replacing the default
#   TIER_OVERRIDE - optional shell code to run just before verification
#   VERIFY_FN - optional function to call instead of verify_download
# log_error output is written to errors.log.
_run_verify_download_with_bad_pin() {
    local wrong="0000000000000000000000000000000000000000000000000000000000000000"
    local pin="{\"pinned\":{\"versions\":{\"1.0.0\":{\"sha256\":\"$wrong\"}}}}"
    local db="{\"languages\":$pin,\"tools\":$pin}"
    command rm -f "$TEST_TEMP_DIR/tier3-called" "$TEST_TEMP_DIR/tofu-downloads.log"
    : >"$TEST_TEMP_DIR/errors.log"
    echo "tampered download" >"$TEST_TEMP_DIR/pinned.tgz"
    printf '%s' "${4-$db}" >"$TEST_TEMP_DIR/checksums.json"

    _run_checksum_subshell "
        export CHECKSUMS_DB='$TEST_TEMP_DIR/checksums.json'
        export REQUIRE_VERIFIED_DOWNLOADS=false
        export BUILD_LOG_DIR='$TEST_TEMP_DIR'
        verify_published_checksum() { touch '$TEST_TEMP_DIR/tier3-called'; return $3; }
        verify_tool_published_checksum() { touch '$TEST_TEMP_DIR/tier3-called'; return $3; }
        log_error() { echo \"\$*\" >>'$TEST_TEMP_DIR/errors.log'; }
        ${TIER_OVERRIDE:-}
        ${VERIFY_FN:-verify_download} '$1' 'pinned' '$2' '$TEST_TEMP_DIR/pinned.tgz'
    "
}

# Asserts Tier 2 rejects the download whether Tier 3 would pass it or would
# hand it on to Tier 4.
#   $1 - category, $2 - optional database content
_assert_tier2_hard_fails() {
    local category="$1" tier3_rc exit_code
    shift
    for tier3_rc in 0 1; do
        exit_code=0
        _run_verify_download_with_bad_pin "$category" "1.0.0" "$tier3_rc" "$@" || exit_code=$?

        assert_equals "1" "$exit_code" "$category hard-fails at Tier 2 (Tier 3 would return $tier3_rc)"
        assert_file_not_exists "$TEST_TEMP_DIR/tier3-called" \
            "$category never reaches Tier 3 (Tier 3 would return $tier3_rc)"
        assert_file_not_exists "$TEST_TEMP_DIR/tofu-downloads.log" \
            "$category never reaches Tier 4 TOFU (Tier 3 would return $tier3_rc)"
    done
}

test_language_tier2_mismatch_hard_fails() {
    _assert_tier2_hard_fails "language"
}

test_tool_tier2_mismatch_hard_fails() {
    _assert_tier2_hard_fails "tool"
}

test_unreadable_pin_database_hard_fails() {
    local db
    # Truncated, empty, whitespace only, wrong top level, wrong nested shape
    for db in '{"tools": {' '' ' ' '[]' '{"tools":{"pinned":{"versions":[]}}}'; do
        _assert_tier2_hard_fails "tool" "$db"
    done
}

test_pin_lookup_without_jq_hard_fails() {
    echo '{"languages":{},"tools":{}}' >"$TEST_TEMP_DIR/checksums.json"
    echo "content" >"$TEST_TEMP_DIR/file.tgz"

    local exit_code=0
    _run_checksum_subshell "
        export CHECKSUMS_DB='$TEST_TEMP_DIR/checksums.json'
        jq() { return 127; }
        verify_pinned_checksum 'tool' 'pinned' '1.0.0' '$TEST_TEMP_DIR/file.tgz'
    " || exit_code=$?

    assert_equals "2" "$exit_code" "verify_pinned_checksum returns 2 when jq can't run"
}

test_missing_pin_database_falls_through() {
    echo "content" >"$TEST_TEMP_DIR/file.tgz"

    local exit_code=0
    _run_checksum_subshell "
        export CHECKSUMS_DB='$TEST_TEMP_DIR/absent.json'
        verify_pinned_checksum 'tool' 'pinned' '1.0.0' '$TEST_TEMP_DIR/file.tgz'
    " || exit_code=$?

    assert_equals "1" "$exit_code" "verify_pinned_checksum returns 1 when there is no database"
}

test_unpinned_version_falls_through() {
    # A pin for 1.0.0 says nothing about 2.0.0.
    local category exit_code
    for category in language tool; do
        exit_code=0
        _run_verify_download_with_bad_pin "$category" "2.0.0" 0 || exit_code=$?
        assert_equals "0" "$exit_code" "$category without a pin is verified by Tier 3"
        assert_file_exists "$TEST_TEMP_DIR/tier3-called" "$category without a pin reaches Tier 3"

        exit_code=0
        _run_verify_download_with_bad_pin "$category" "2.0.0" 1 || exit_code=$?
        assert_equals "2" "$exit_code" "$category without a pin or Tier 3 falls through to TOFU (2)"
        assert_file_exists "$TEST_TEMP_DIR/tofu-downloads.log" "$category TOFU acceptance is logged"
    done
}

# The tests below verify 2.0.0, which has no pin, so an override that didn't
# take effect would fall through instead of failing for the wrong reason.

test_unexpected_tier2_status_hard_fails() {
    local category status override exit_code
    for category in language tool; do
        for status in 127 3; do
            override="unset -f verify_pinned_checksum" # a missing function is 127
            [ "$status" -eq 127 ] || override="verify_pinned_checksum() { return $status; }"

            exit_code=0
            TIER_OVERRIDE="$override" \
                _run_verify_download_with_bad_pin "$category" "2.0.0" 0 || exit_code=$?

            assert_equals "1" "$exit_code" "$category hard-fails on Tier 2 status $status"
            assert_file_contains "$TEST_TEMP_DIR/errors.log" "Tier 2 .*(status $status)" \
                "$category logs Tier 2 status $status"
            assert_file_not_exists "$TEST_TEMP_DIR/tier3-called" \
                "$category never reaches Tier 3 after Tier 2 status $status"
        done
    done
}

test_unexpected_tier3_status_hard_fails() {
    local category status stub_rc override exit_code
    for category in language tool; do
        for status in 127 3; do
            stub_rc="$status"
            override=""
            if [ "$status" -eq 127 ]; then # a missing function is 127
                stub_rc=1
                override="unset -f verify_published_checksum verify_tool_published_checksum"
            fi

            exit_code=0
            TIER_OVERRIDE="$override" \
                _run_verify_download_with_bad_pin "$category" "2.0.0" "$stub_rc" || exit_code=$?

            assert_equals "1" "$exit_code" "$category hard-fails on Tier 3 status $status"
            assert_file_contains "$TEST_TEMP_DIR/errors.log" "Tier 3 .*(status $status)" \
                "$category logs Tier 3 status $status"
            assert_file_not_exists "$TEST_TEMP_DIR/tofu-downloads.log" \
                "$category never reaches Tier 4 TOFU after Tier 3 status $status"
        done
    done
}

test_unexpected_tier4_status_hard_fails() {
    # 0 is unexpected too: Tier 4 can't verify anything, so it never passes.
    local category fn status override exit_code
    for category in language tool; do
        for fn in verify_download verify_download_or_fail; do
            for status in 127 3 0; do
                override="unset -f verify_calculated_checksum" # a missing function is 127
                [ "$status" -eq 127 ] || override="verify_calculated_checksum() { return $status; }"

                exit_code=0
                VERIFY_FN="$fn" TIER_OVERRIDE="$override" \
                    _run_verify_download_with_bad_pin "$category" "2.0.0" 1 || exit_code=$?

                assert_equals "1" "$exit_code" "$category $fn rejects Tier 4 status $status"
                assert_file_contains "$TEST_TEMP_DIR/errors.log" "Tier 4 .*(status $status)" \
                    "$category $fn logs Tier 4 status $status"
                assert_file_not_exists "$TEST_TEMP_DIR/tofu-downloads.log" \
                    "$category $fn records no TOFU acceptance after Tier 4 status $status"
            done
        done
    done
}

test_uncomputable_tier4_hash_hard_fails() {
    local category fn exit_code
    for category in language tool; do
        for fn in verify_download verify_download_or_fail; do
            exit_code=0
            VERIFY_FN="$fn" TIER_OVERRIDE="command rm -f '$TEST_TEMP_DIR/pinned.tgz'" \
                _run_verify_download_with_bad_pin "$category" "2.0.0" 1 || exit_code=$?

            assert_equals "1" "$exit_code" "$category $fn rejects a nonexistent file"
            assert_file_contains "$TEST_TEMP_DIR/errors.log" "Tier 4 .*(status 1)" \
                "$category $fn logs the Tier 4 failure"
            assert_file_not_exists "$TEST_TEMP_DIR/tofu-downloads.log" \
                "$category $fn records no TOFU acceptance for a nonexistent file"
        done
    done
}

test_verify_download_or_fail_accepts_tofu() {
    local category exit_code
    for category in language tool; do
        exit_code=0
        VERIFY_FN=verify_download_or_fail \
            _run_verify_download_with_bad_pin "$category" "2.0.0" 1 || exit_code=$?
        assert_equals "0" "$exit_code" "$category TOFU is still accepted by verify_download_or_fail"
        assert_file_exists "$TEST_TEMP_DIR/tofu-downloads.log" "$category TOFU acceptance is logged"
    done
}

# ============================================================================
# Static Analysis Tests - Tier Architecture
# ============================================================================

test_verify_download_skips_tier1_for_tools() {
    # In verify_download, tier 1 (signature) is only tried for "language" category
    assert_file_contains "$SOURCE_FILE" 'if \[ "$category" = "language" \]' \
        "verify_download only runs tier 1 for language category"
}

test_tier_fallback_order_tier1_before_tier2() {
    # Tier 1 should appear before Tier 2 in source order
    assert_file_contains "$SOURCE_FILE" "TIER 1.*Signature" \
        "Source contains Tier 1 signature verification section"
}

test_tier_fallback_order_tier2_before_tier3() {
    assert_file_contains "$PINNED_SOURCE_FILE" "TIER 2.*Pinned" \
        "Source contains Tier 2 pinned checksums section"
}

test_tier_fallback_order_tier3_before_tier4() {
    assert_file_contains "$SOURCE_FILE" "TIER 3.*Published" \
        "Source contains Tier 3 published checksums section"
}

test_tier_fallback_order_tier4_fallback() {
    assert_file_contains "$SOURCE_FILE" "TIER 4.*Fallback\|TIER 4.*Calculated" \
        "Source contains Tier 4 fallback section"
}

test_sha256_pattern_in_source() {
    assert_file_contains "$SOURCE_FILE" "sha256sum" \
        "Source uses sha256sum for checksum calculation"
}

test_checksum_format_64_hex_chars() {
    # The source should validate or use 64-character hex checksums (SHA256)
    assert_file_contains "$SOURCE_FILE" "sha256" \
        "Source references SHA256 checksum format"
}

test_exports_all_functions() {
    assert_file_contains "$SOURCE_FILE" "protected_export.*verify_download" \
        "verify_download is exported"
    assert_file_contains "$SOURCE_FILE" "protected_export.*verify_signature_tier" \
        "verify_signature_tier is exported"
    assert_file_contains "$PINNED_SOURCE_FILE" "protected_export.*verify_pinned_checksum" \
        "verify_pinned_checksum is exported (in checksum-pinned.sh)"
    assert_file_contains "$SOURCE_FILE" "protected_export.*verify_published_checksum" \
        "verify_published_checksum is exported"
    assert_file_contains "$TIER4_SOURCE_FILE" "protected_export.*verify_calculated_checksum" \
        "verify_calculated_checksum is exported (in checksum-tier4.sh)"
    assert_file_contains "$PINNED_SOURCE_FILE" "protected_export.*lookup_pinned_checksum" \
        "lookup_pinned_checksum is exported (in checksum-pinned.sh)"
}

test_verify_download_returns_2_for_tofu() {
    # verify_download returns 2 (not 0) when falling back to tier 4 TOFU
    # This lets callers distinguish verified (0), failed (1), and unverified (2)
    echo "test content for tofu" >"$TEST_TEMP_DIR/tofu-test.tgz"

    # Create empty checksums.json so tier 2 fails
    echo '{"languages":{},"tools":{}}' >"$TEST_TEMP_DIR/checksums.json"

    local exit_code=0
    _run_checksum_subshell "
        export CHECKSUMS_DB='$TEST_TEMP_DIR/checksums.json'
        verify_download 'language' 'unknown-lang' '0.0.0' '$TEST_TEMP_DIR/tofu-test.tgz'
    " || exit_code=$?

    assert_equals "2" "$exit_code" "verify_download returns 2 for Tier 4 TOFU fallback"
}

test_verify_download_calls_calculated_checksum_fallback() {
    # verify_download calls verify_calculated_checksum as final fallback
    assert_file_contains "$SOURCE_FILE" "verify_calculated_checksum" \
        "verify_download calls verify_calculated_checksum as final fallback"
}

test_require_verified_downloads_blocks_tofu() {
    # When REQUIRE_VERIFIED_DOWNLOADS=true, tier 4 returns 1 (hard fail)
    echo "test content for blocked tofu" >"$TEST_TEMP_DIR/blocked-tofu.tgz"

    # Create empty checksums.json so tier 2 fails
    echo '{"languages":{},"tools":{}}' >"$TEST_TEMP_DIR/checksums.json"

    local exit_code=0
    _run_checksum_subshell "
        export CHECKSUMS_DB='$TEST_TEMP_DIR/checksums.json'
        export REQUIRE_VERIFIED_DOWNLOADS=true
        verify_download 'language' 'unknown-lang' '0.0.0' '$TEST_TEMP_DIR/blocked-tofu.tgz'
    " || exit_code=$?

    assert_equals "1" "$exit_code" "REQUIRE_VERIFIED_DOWNLOADS=true blocks TOFU fallback with exit 1"
}

test_production_mode_blocks_tofu() {
    # When PRODUCTION_MODE=true (and REQUIRE_VERIFIED_DOWNLOADS unset), tier 4 returns 1
    echo "test content for prod tofu" >"$TEST_TEMP_DIR/prod-tofu.tgz"

    # Create empty checksums.json so tier 2 fails
    echo '{"languages":{},"tools":{}}' >"$TEST_TEMP_DIR/checksums.json"

    local exit_code=0
    _run_checksum_subshell "
        export CHECKSUMS_DB='$TEST_TEMP_DIR/checksums.json'
        unset REQUIRE_VERIFIED_DOWNLOADS
        export PRODUCTION_MODE=true
        verify_download 'language' 'unknown-lang' '0.0.0' '$TEST_TEMP_DIR/prod-tofu.tgz'
    " || exit_code=$?

    assert_equals "1" "$exit_code" "PRODUCTION_MODE=true blocks TOFU fallback via REQUIRE_VERIFIED_DOWNLOADS default"
}

test_source_contains_require_verified_downloads() {
    assert_file_contains "$SOURCE_FILE" "REQUIRE_VERIFIED_DOWNLOADS" \
        "Source references REQUIRE_VERIFIED_DOWNLOADS env var"
}

test_tier3_language_uses_published_checksum() {
    # Tier 3 for language category uses verify_published_checksum
    assert_file_contains "$SOURCE_FILE" 'verify_published_checksum' \
        "Source calls verify_published_checksum for languages"
    assert_file_contains "$SOURCE_FILE" '"$category" = "language"' \
        "Language tier 3 is gated by category = language check"
}

test_tier3_tool_uses_tool_fetcher() {
    # Tier 3 for tool category uses verify_tool_published_checksum
    assert_file_contains "$SOURCE_FILE" 'verify_tool_published_checksum' \
        "Source calls verify_tool_published_checksum for tools"
    assert_file_contains "$SOURCE_FILE" '"$category" = "tool"' \
        "Tool tier 3 is gated by category = tool check"
}

test_security_warning_in_tier4() {
    assert_file_contains "$TIER4_SOURCE_FILE" "SECURITY WARNING" \
        "Tier 4 includes a security warning about TOFU risk"
}

test_tofu_warning_in_tier4() {
    assert_file_contains "$SOURCE_FILE" "TOFU" \
        "Tier 4 warns about Trust On First Use"
}

# ============================================================================
# Functional Tests - Tool Tier 3 Fetcher Registry
# ============================================================================

test_defines_register_tool_checksum_fetcher() {
    assert_file_contains "$FETCH_SOURCE_FILE" "register_tool_checksum_fetcher()" \
        "Script defines register_tool_checksum_fetcher function"
}

test_defines_verify_tool_published_checksum() {
    assert_file_contains "$FETCH_SOURCE_FILE" "verify_tool_published_checksum()" \
        "Script defines verify_tool_published_checksum function"
}

test_exports_tool_tier3_functions() {
    assert_file_contains "$FETCH_SOURCE_FILE" "protected_export.*register_tool_checksum_fetcher" \
        "register_tool_checksum_fetcher is exported"
    assert_file_contains "$FETCH_SOURCE_FILE" "protected_export.*verify_tool_published_checksum" \
        "verify_tool_published_checksum is exported"
}

test_register_tool_fetcher_stores_correctly() {
    # Register a fetcher and verify it's stored in the associative array
    local exit_code=0
    local result
    result=$(_run_checksum_subshell "
        _my_fetcher() { echo 'abc123'; }
        register_tool_checksum_fetcher 'mytool' '_my_fetcher'
        echo \"\${_TOOL_CHECKSUM_FETCHERS[mytool]}\"
    ") || exit_code=$?

    assert_equals "0" "$exit_code" "register_tool_checksum_fetcher succeeds"
    assert_equals "_my_fetcher" "$result" "Fetcher function name is stored correctly"
}

test_verify_download_tool_tier3_passes() {
    # Register a fetcher that returns the correct checksum for the test file
    echo "tool tier 3 test content" >"$TEST_TEMP_DIR/tool-tier3.tgz"
    local real_hash
    real_hash=$(sha256sum "$TEST_TEMP_DIR/tool-tier3.tgz" | command awk '{print $1}')

    # Create empty checksums.json so tier 2 fails
    echo '{"languages":{},"tools":{}}' >"$TEST_TEMP_DIR/checksums.json"

    local exit_code=0
    _run_checksum_subshell "
        export CHECKSUMS_DB='$TEST_TEMP_DIR/checksums.json'
        _test_fetcher() { echo '$real_hash'; }
        register_tool_checksum_fetcher 'test-tool' '_test_fetcher'
        verify_download 'tool' 'test-tool' '1.0.0' '$TEST_TEMP_DIR/tool-tier3.tgz'
    " || exit_code=$?

    assert_equals "0" "$exit_code" "verify_download returns 0 when tool Tier 3 fetcher provides matching checksum"
}

test_verify_download_tool_tier3_mismatch() {
    # Register a fetcher that returns a WRONG checksum
    echo "tool tier 3 mismatch content" >"$TEST_TEMP_DIR/tool-mismatch.tgz"
    local wrong_hash="0000000000000000000000000000000000000000000000000000000000000000"

    # Create empty checksums.json so tier 2 fails
    echo '{"languages":{},"tools":{}}' >"$TEST_TEMP_DIR/checksums.json"

    local exit_code=0
    _run_checksum_subshell "
        export CHECKSUMS_DB='$TEST_TEMP_DIR/checksums.json'
        _bad_fetcher() { echo '$wrong_hash'; }
        register_tool_checksum_fetcher 'bad-tool' '_bad_fetcher'
        verify_download 'tool' 'bad-tool' '1.0.0' '$TEST_TEMP_DIR/tool-mismatch.tgz'
    " || exit_code=$?

    assert_equals "1" "$exit_code" "verify_download returns 1 when tool Tier 3 checksum doesn't match"
}

test_verify_download_tool_no_fetcher_falls_to_tier4() {
    # Tool with no registered fetcher should fall through to Tier 4 (TOFU)
    echo "tool no fetcher content" >"$TEST_TEMP_DIR/tool-nofetcher.tgz"

    # Create empty checksums.json so tier 2 fails
    echo '{"languages":{},"tools":{}}' >"$TEST_TEMP_DIR/checksums.json"

    local exit_code=0
    _run_checksum_subshell "
        export CHECKSUMS_DB='$TEST_TEMP_DIR/checksums.json'
        verify_download 'tool' 'no-fetcher-tool' '1.0.0' '$TEST_TEMP_DIR/tool-nofetcher.tgz'
    " || exit_code=$?

    assert_equals "2" "$exit_code" "verify_download returns 2 (TOFU) when no fetcher registered for tool"
}

test_tier2_takes_priority_over_tool_tier3() {
    # Tier 2 pinned checksum should be checked before Tier 3 fetcher
    echo "tier 2 priority test" >"$TEST_TEMP_DIR/tier2-priority.tgz"
    local real_hash
    real_hash=$(sha256sum "$TEST_TEMP_DIR/tier2-priority.tgz" | command awk '{print $1}')

    # Put the correct hash in checksums.json (Tier 2)
    command cat >"$TEST_TEMP_DIR/checksums.json" <<EOJSON
{
    "languages": {},
    "tools": {
        "priority-tool": {
            "versions": {
                "1.0.0": {
                    "sha256": "$real_hash"
                }
            }
        }
    }
}
EOJSON

    local exit_code=0
    _run_checksum_subshell "
        export CHECKSUMS_DB='$TEST_TEMP_DIR/checksums.json'
        # Register a fetcher that would FAIL if called (returns wrong hash)
        _should_not_be_called() { echo '0000000000000000000000000000000000000000000000000000000000000000'; }
        register_tool_checksum_fetcher 'priority-tool' '_should_not_be_called'
        verify_download 'tool' 'priority-tool' '1.0.0' '$TEST_TEMP_DIR/tier2-priority.tgz'
    " || exit_code=$?

    assert_equals "0" "$exit_code" "Tier 2 pinned checksum takes priority over Tier 3 fetcher"
}

test_require_verified_downloads_blocks_tool_tofu() {
    # REQUIRE_VERIFIED_DOWNLOADS=true should block tool TOFU just like language TOFU
    echo "tool tofu blocked content" >"$TEST_TEMP_DIR/tool-blocked.tgz"

    echo '{"languages":{},"tools":{}}' >"$TEST_TEMP_DIR/checksums.json"

    local exit_code=0
    _run_checksum_subshell "
        export CHECKSUMS_DB='$TEST_TEMP_DIR/checksums.json'
        export REQUIRE_VERIFIED_DOWNLOADS=true
        verify_download 'tool' 'blocked-tool' '1.0.0' '$TEST_TEMP_DIR/tool-blocked.tgz'
    " || exit_code=$?

    assert_equals "1" "$exit_code" "REQUIRE_VERIFIED_DOWNLOADS=true blocks tool TOFU with exit 1"
}

test_verify_tool_published_checksum_sha512() {
    # Test that SHA512 checksums (128 hex chars) work for tool Tier 3
    echo "sha512 tool test content" >"$TEST_TEMP_DIR/tool-sha512.tgz"
    local real_hash
    real_hash=$(sha512sum "$TEST_TEMP_DIR/tool-sha512.tgz" | command awk '{print $1}')

    echo '{"languages":{},"tools":{}}' >"$TEST_TEMP_DIR/checksums.json"

    local exit_code=0
    _run_checksum_subshell "
        export CHECKSUMS_DB='$TEST_TEMP_DIR/checksums.json'
        _sha512_fetcher() { echo '$real_hash'; }
        register_tool_checksum_fetcher 'sha512-tool' '_sha512_fetcher'
        verify_download 'tool' 'sha512-tool' '1.0.0' '$TEST_TEMP_DIR/tool-sha512.tgz'
    " || exit_code=$?

    assert_equals "0" "$exit_code" "Tool Tier 3 works with SHA512 checksums"
}

# ============================================================================
# Functional Tests - TOFU Tracking & Summary
# ============================================================================

test_defines_print_tofu_summary() {
    assert_file_contains "$TIER4_SOURCE_FILE" "print_tofu_summary()" \
        "Tier 4 module defines print_tofu_summary function"
}

test_exports_print_tofu_summary() {
    assert_file_contains "$TIER4_SOURCE_FILE" "protected_export.*print_tofu_summary" \
        "print_tofu_summary is exported (in checksum-tier4.sh)"
}

test_tofu_event_tracking_on_tier4() {
    # When verify_download falls to Tier 4, it should log to tofu-downloads.log
    echo "tofu tracking test content" >"$TEST_TEMP_DIR/track-tofu.tgz"
    echo '{"languages":{},"tools":{}}' >"$TEST_TEMP_DIR/checksums.json"

    local exit_code=0
    _run_checksum_subshell "
        export CHECKSUMS_DB='$TEST_TEMP_DIR/checksums.json'
        export BUILD_LOG_DIR='$TEST_TEMP_DIR'
        verify_download 'language' 'test-lang' '1.2.3' '$TEST_TEMP_DIR/track-tofu.tgz'
    " || exit_code=$?

    assert_equals "2" "$exit_code" "verify_download returns 2 for TOFU"

    local tofu_log="$TEST_TEMP_DIR/tofu-downloads.log"
    assert_file_exists "$tofu_log" "TOFU log file is created"
    assert_file_contains "$tofu_log" "test-lang 1.2.3" "TOFU log contains download entry"
}

test_tofu_event_not_tracked_when_blocked() {
    # When REQUIRE_VERIFIED_DOWNLOADS=true, TOFU is blocked and should NOT log
    echo "blocked tofu no-track content" >"$TEST_TEMP_DIR/blocked-track.tgz"
    echo '{"languages":{},"tools":{}}' >"$TEST_TEMP_DIR/checksums.json"

    local exit_code=0
    _run_checksum_subshell "
        export CHECKSUMS_DB='$TEST_TEMP_DIR/checksums.json'
        export BUILD_LOG_DIR='$TEST_TEMP_DIR'
        export REQUIRE_VERIFIED_DOWNLOADS=true
        verify_download 'language' 'blocked-lang' '2.0.0' '$TEST_TEMP_DIR/blocked-track.tgz'
    " || exit_code=$?

    assert_equals "1" "$exit_code" "TOFU blocked with exit 1"

    local tofu_log="$TEST_TEMP_DIR/tofu-downloads.log"
    if [ -f "$tofu_log" ]; then
        local match_count
        match_count=$(/usr/bin/grep -c "blocked-lang" "$tofu_log" 2>/dev/null || echo "0")
        assert_equals "0" "$match_count" "Blocked TOFU should not be logged"
    fi
}

test_print_tofu_summary_empty_log() {
    # When no TOFU events, summary should print nothing (returns 0 silently)
    local exit_code=0
    _run_checksum_subshell "
        export BUILD_LOG_DIR='$TEST_TEMP_DIR'
        print_tofu_summary
    " || exit_code=$?

    assert_equals "0" "$exit_code" "print_tofu_summary returns 0 with no TOFU events"
}

test_print_tofu_summary_with_events() {
    # Create a TOFU log with entries, summary should return 0
    mkdir -p "$TEST_TEMP_DIR"
    echo "test-tool 1.0.0" >"$TEST_TEMP_DIR/tofu-downloads.log"
    echo "other-tool 2.0.0" >>"$TEST_TEMP_DIR/tofu-downloads.log"

    local exit_code=0
    _run_checksum_subshell "
        export BUILD_LOG_DIR='$TEST_TEMP_DIR'
        print_tofu_summary
    " || exit_code=$?

    assert_equals "0" "$exit_code" "print_tofu_summary returns 0 with TOFU events"
}

test_source_contains_tofu_log_tracking() {
    assert_file_contains "$SOURCE_FILE" "tofu-downloads.log" \
        "Source references tofu-downloads.log for TOFU event tracking"
}

# ============================================================================
# Static Analysis Tests - Module Extraction
# ============================================================================

test_pinned_file_exists() {
    assert_file_exists "$PINNED_SOURCE_FILE" "checksum-pinned.sh exists"
}

test_fetch_file_has_tool_registry() {
    assert_file_contains "$FETCH_SOURCE_FILE" "_TOOL_CHECKSUM_FETCHERS" \
        "checksum-fetch.sh defines _TOOL_CHECKSUM_FETCHERS registry"
}

test_verification_sources_pinned() {
    assert_file_contains "$SOURCE_FILE" "checksum-pinned.sh" \
        "checksum-verification.sh sources checksum-pinned.sh"
}

# ============================================================================
# Language Tier 3 (nodejs) — arch selection and mismatch handling (#1255)
# ============================================================================

test_nodejs_tier3_arm64_selects_arm64_entry() {
    echo "node arm64 tarball" >"$TEST_TEMP_DIR/node.tar.xz"
    local actual wrong="1111111111111111111111111111111111111111111111111111111111111111"
    actual=$(sha256sum "$TEST_TEMP_DIR/node.tar.xz" | command awk '{print $1}')
    _write_node_shasums "$wrong" "$actual"
    _make_curl_stub "$TEST_TEMP_DIR/SHASUMS256.txt"
    echo '{"languages":{},"tools":{}}' >"$TEST_TEMP_DIR/checksums.json"

    local exit_code=0
    _run_checksum_subshell "
        export PATH='$TEST_TEMP_DIR/bin':\"\$PATH\"
        verify_download 'language' 'nodejs' '22.23.3' '$TEST_TEMP_DIR/node.tar.xz' 'arm64'
    " || exit_code=$?

    assert_equals "0" "$exit_code" "arm64 build verifies against the linux-arm64 SHASUMS entry"
}

test_nodejs_tier3_amd64_selects_x64_entry() {
    echo "node x64 tarball" >"$TEST_TEMP_DIR/node.tar.xz"
    local actual wrong="1111111111111111111111111111111111111111111111111111111111111111"
    actual=$(sha256sum "$TEST_TEMP_DIR/node.tar.xz" | command awk '{print $1}')
    _write_node_shasums "$actual" "$wrong"
    _make_curl_stub "$TEST_TEMP_DIR/SHASUMS256.txt"
    echo '{"languages":{},"tools":{}}' >"$TEST_TEMP_DIR/checksums.json"

    local exit_code=0
    _run_checksum_subshell "
        export PATH='$TEST_TEMP_DIR/bin':\"\$PATH\"
        verify_download 'language' 'nodejs' '22.23.3' '$TEST_TEMP_DIR/node.tar.xz' 'amd64'
    " || exit_code=$?

    assert_equals "0" "$exit_code" "amd64 build verifies against the linux-x64 SHASUMS entry"
}

test_language_tier3_mismatch_hard_fails() {
    # A fetched-but-wrong checksum must fail the build, not fall to TOFU —
    # even with TOFU explicitly allowed.
    echo "tampered node tarball" >"$TEST_TEMP_DIR/node.tar.xz"
    local wrong="1111111111111111111111111111111111111111111111111111111111111111"
    _write_node_shasums "$wrong" "$wrong"
    _make_curl_stub "$TEST_TEMP_DIR/SHASUMS256.txt"
    echo '{"languages":{},"tools":{}}' >"$TEST_TEMP_DIR/checksums.json"

    local exit_code=0
    _run_checksum_subshell "
        export PATH='$TEST_TEMP_DIR/bin':\"\$PATH\"
        export REQUIRE_VERIFIED_DOWNLOADS=false
        export BUILD_LOG_DIR='$TEST_TEMP_DIR'
        verify_download 'language' 'nodejs' '22.23.3' '$TEST_TEMP_DIR/node.tar.xz' 'arm64'
    " || exit_code=$?

    assert_equals "1" "$exit_code" "language Tier 3 mismatch returns 1 (hard fail)"
    assert_file_not_exists "$TEST_TEMP_DIR/tofu-downloads.log" \
        "mismatch never reaches Tier 4 TOFU"
}

test_language_tier3_unavailable_falls_to_tofu() {
    echo "node tarball, publisher unreachable" >"$TEST_TEMP_DIR/node.tar.xz"
    _make_curl_stub ""
    echo '{"languages":{},"tools":{}}' >"$TEST_TEMP_DIR/checksums.json"

    local exit_code=0
    _run_checksum_subshell "
        export PATH='$TEST_TEMP_DIR/bin':\"\$PATH\"
        export REQUIRE_VERIFIED_DOWNLOADS=false
        verify_download 'language' 'nodejs' '22.23.3' '$TEST_TEMP_DIR/node.tar.xz' 'arm64'
    " || exit_code=$?

    assert_equals "2" "$exit_code" "unavailable published checksum still falls through to TOFU (2)"
}

# ============================================================================
# Run all tests
# ============================================================================

# Static analysis
run_test test_strict_mode "Script uses strict mode"
run_test test_defines_verify_signature_tier "Defines verify_signature_tier function"
run_test test_defines_lookup_pinned_checksum "Defines lookup_pinned_checksum function"
run_test test_defines_verify_pinned_checksum "Defines verify_pinned_checksum function"
run_test test_defines_verify_published_checksum "Defines verify_published_checksum function"
run_test test_defines_verify_calculated_checksum "Defines verify_calculated_checksum function"
run_test test_defines_verify_download "Defines verify_download function"

# lookup_pinned_checksum
run_test test_lookup_pinned_checksum_missing_db "lookup_pinned_checksum returns 1 when DB missing"
run_test test_lookup_pinned_checksum_valid_language "lookup_pinned_checksum returns hash for known language version"
run_test test_lookup_pinned_checksum_valid_tool "lookup_pinned_checksum returns hash for known tool version"
run_test test_lookup_pinned_checksum_unknown_version "lookup_pinned_checksum returns 1 for unknown version"
run_test test_lookup_pinned_checksum_skips_placeholder "lookup_pinned_checksum rejects placeholder checksums"
run_test test_lookup_pinned_checksum_arch_specific "lookup_pinned_checksum returns arch-specific hash"
run_test test_lookup_pinned_checksum_arch_fallback_to_noarch "lookup_pinned_checksum falls back to arch-independent hash"

# verify_calculated_checksum
run_test test_verify_calculated_checksum_returns_2 "verify_calculated_checksum returns 2 (unverified/TOFU)"
run_test test_verify_calculated_checksum_returns_2_for_binary_file "verify_calculated_checksum returns 2 for binary files"
run_test test_verify_calculated_checksum_logs_only_the_hash "verify_calculated_checksum logs only the hash"
run_test test_verify_calculated_checksum_returns_1_without_a_hash "verify_calculated_checksum returns 1 when no hash can be computed"

# verify_pinned_checksum
run_test test_verify_pinned_checksum_match "verify_pinned_checksum returns 0 when checksum matches"
run_test test_verify_pinned_checksum_mismatch "verify_pinned_checksum returns 2 on checksum mismatch"
run_test test_verify_pinned_checksum_no_pin "verify_pinned_checksum returns 1 when no checksum is pinned"
run_test test_language_tier2_mismatch_hard_fails "Language Tier 2 mismatch hard-fails, never Tier 3 or TOFU"
run_test test_tool_tier2_mismatch_hard_fails "Tool Tier 2 mismatch hard-fails, never Tier 3 or TOFU"
run_test test_unreadable_pin_database_hard_fails "Unreadable pin database hard-fails, never Tier 3 or TOFU"
run_test test_pin_lookup_without_jq_hard_fails "Pin lookup hard-fails when jq can't run"
run_test test_missing_pin_database_falls_through "Missing pin database falls through"
run_test test_unpinned_version_falls_through "Unpinned version falls through to Tier 3, then Tier 4"
run_test test_unexpected_tier2_status_hard_fails "Unexpected Tier 2 status hard-fails, never Tier 3"
run_test test_unexpected_tier3_status_hard_fails "Unexpected Tier 3 status hard-fails, never TOFU"
run_test test_unexpected_tier4_status_hard_fails "Unexpected Tier 4 status hard-fails, also via verify_download_or_fail"
run_test test_uncomputable_tier4_hash_hard_fails "Tier 4 without a hash hard-fails, also via verify_download_or_fail"
run_test test_verify_download_or_fail_accepts_tofu "verify_download_or_fail still accepts TOFU"

# Tier architecture (static analysis)
run_test test_verify_download_skips_tier1_for_tools "verify_download skips tier 1 for tools"
run_test test_tier_fallback_order_tier1_before_tier2 "Tier 1 section present in source"
run_test test_tier_fallback_order_tier2_before_tier3 "Tier 2 section present in source"
run_test test_tier_fallback_order_tier3_before_tier4 "Tier 3 section present in source"
run_test test_tier_fallback_order_tier4_fallback "Tier 4 section present in source"
run_test test_sha256_pattern_in_source "Source uses sha256sum for checksums"
run_test test_checksum_format_64_hex_chars "Source references SHA256 format"
run_test test_exports_all_functions "All public functions are exported"
run_test test_verify_download_calls_calculated_checksum_fallback "verify_download falls back to tier 4"
run_test test_verify_download_returns_2_for_tofu "verify_download returns 2 for TOFU fallback"
run_test test_require_verified_downloads_blocks_tofu "REQUIRE_VERIFIED_DOWNLOADS blocks TOFU"
run_test test_production_mode_blocks_tofu "PRODUCTION_MODE blocks TOFU via default"
run_test test_source_contains_require_verified_downloads "Source contains REQUIRE_VERIFIED_DOWNLOADS"
run_test test_tier3_language_uses_published_checksum "Tier 3 for languages uses published checksum"
run_test test_tier3_tool_uses_tool_fetcher "Tier 3 for tools uses tool fetcher"
run_test test_security_warning_in_tier4 "Tier 4 includes security warning"
run_test test_tofu_warning_in_tier4 "Tier 4 warns about TOFU risk"

# Tool Tier 3 fetcher registry
run_test test_defines_register_tool_checksum_fetcher "Defines register_tool_checksum_fetcher function"
run_test test_defines_verify_tool_published_checksum "Defines verify_tool_published_checksum function"
run_test test_exports_tool_tier3_functions "Tool Tier 3 functions are exported"
run_test test_register_tool_fetcher_stores_correctly "register_tool_checksum_fetcher stores fetcher correctly"
run_test test_verify_download_tool_tier3_passes "verify_download tool with matching Tier 3 fetcher passes"
run_test test_verify_download_tool_tier3_mismatch "verify_download tool with mismatching Tier 3 returns 1"
run_test test_verify_download_tool_no_fetcher_falls_to_tier4 "verify_download tool without fetcher falls to Tier 4"
run_test test_tier2_takes_priority_over_tool_tier3 "Tier 2 pinned checksum takes priority over Tier 3 fetcher"
run_test test_require_verified_downloads_blocks_tool_tofu "REQUIRE_VERIFIED_DOWNLOADS blocks tool TOFU"
run_test test_verify_tool_published_checksum_sha512 "Tool Tier 3 works with SHA512 checksums"

# TOFU tracking & summary
run_test test_defines_print_tofu_summary "Defines print_tofu_summary function"
run_test test_exports_print_tofu_summary "print_tofu_summary is exported"
run_test test_tofu_event_tracking_on_tier4 "TOFU event is tracked in log on Tier 4 fallback"
run_test test_tofu_event_not_tracked_when_blocked "TOFU event is not tracked when blocked by policy"
run_test test_print_tofu_summary_empty_log "print_tofu_summary silent with no events"
run_test test_print_tofu_summary_with_events "print_tofu_summary works with events"
run_test test_source_contains_tofu_log_tracking "Source contains TOFU log tracking"

# Module extraction
run_test test_pinned_file_exists "checksum-pinned.sh exists"
run_test test_fetch_file_has_tool_registry "checksum-fetch.sh has tool registry"
run_test test_verification_sources_pinned "checksum-verification.sh sources checksum-pinned.sh"

# Language Tier 3 nodejs arch + mismatch (#1255)
run_test test_nodejs_tier3_arm64_selects_arm64_entry "nodejs Tier 3 on arm64 selects the arm64 entry"
run_test test_nodejs_tier3_amd64_selects_x64_entry "nodejs Tier 3 on amd64 selects the x64 entry"
run_test test_language_tier3_mismatch_hard_fails "Language Tier 3 mismatch hard-fails, never TOFU"
run_test test_language_tier3_unavailable_falls_to_tofu "Language Tier 3 unavailable falls through to TOFU"

# Generate test report
generate_report
