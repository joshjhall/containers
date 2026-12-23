#!/usr/bin/env bash
# Unit tests for lib/base/checksum-fetch.sh
# Tests checksum fetching utilities for download verification

set -euo pipefail

# Source test framework
source "$(dirname "${BASH_SOURCE[0]}")/../../framework.sh"

# Initialize test framework
init_test_framework

# Test suite
test_suite "Checksum Fetch Tests"

# Source file under test
SOURCE_FILE="$PROJECT_ROOT/lib/base/checksum-fetch.sh"

# Sub-module files (for static analysis tests that check specific function locations)
GO_FILE="$PROJECT_ROOT/lib/base/checksum-fetch-go.sh"
RUBY_FILE="$PROJECT_ROOT/lib/base/checksum-fetch-ruby.sh"
MAVEN_FILE="$PROJECT_ROOT/lib/base/checksum-fetch-maven.sh"

# Setup function - runs before each test
setup() {
    local unique_id
    unique_id="$$-$(date +%s%N)"
    export TEST_TEMP_DIR="$TEST_SCRATCH_BASE/test-checksum-fetch-$unique_id"
    mkdir -p "$TEST_TEMP_DIR"
    mkdir -p "$TEST_TEMP_DIR/bin"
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
_run_fetch_subshell() {
    # Runs the provided commands in a subshell, suppressing all log output
    # Usage: result=$(_run_fetch_subshell "commands...")
    bash -c "
        # Provide fallback for retry-utils dependency
        retry_github_api() { \"\$@\"; }
        export -f retry_github_api
        source '$SOURCE_FILE' >/dev/null 2>&1
        $1
    " 2>/dev/null
}

# ============================================================================
# Static Analysis Tests
# ============================================================================

test_strict_mode() {
    assert_file_contains "$SOURCE_FILE" "set -euo pipefail" "Script uses strict mode"
}

test_defines_fetch_go_checksum() {
    assert_file_contains "$GO_FILE" "fetch_go_checksum()" \
        "Script defines fetch_go_checksum function"
}

test_defines_fetch_github_checksums_txt() {
    assert_file_contains "$SOURCE_FILE" "fetch_github_checksums_txt()" \
        "Script defines fetch_github_checksums_txt function"
}

test_defines_fetch_github_sha256_file() {
    assert_file_contains "$SOURCE_FILE" "fetch_github_sha256_file()" \
        "Script defines fetch_github_sha256_file function"
}

test_defines_fetch_github_sha512_file() {
    assert_file_contains "$SOURCE_FILE" "fetch_github_sha512_file()" \
        "Script defines fetch_github_sha512_file function"
}

test_defines_fetch_ruby_checksum() {
    assert_file_contains "$RUBY_FILE" "fetch_ruby_checksum()" \
        "Script defines fetch_ruby_checksum function"
}

test_defines_fetch_maven_sha256() {
    assert_file_contains "$MAVEN_FILE" "fetch_maven_sha256()" \
        "Script defines fetch_maven_sha256 function"
}

test_fetch_maven_sha1_removed() {
    assert_file_not_contains "$SOURCE_FILE" "fetch_maven_sha1()" \
        "fetch_maven_sha1 function has been removed (SHA-1 is broken)"
}

test_defines_validate_checksum_format() {
    assert_file_contains "$SOURCE_FILE" "validate_checksum_format()" \
        "Script defines validate_checksum_format function"
}

test_defines_is_partial_version() {
    assert_file_contains "$SOURCE_FILE" "_is_partial_version()" \
        "Script defines _is_partial_version function"
}

test_defines_calculate_checksum_sha256() {
    assert_file_contains "$SOURCE_FILE" "calculate_checksum_sha256()" \
        "Script defines calculate_checksum_sha256 function"
}

# ============================================================================
# Static Analysis - URL patterns
# ============================================================================

test_go_url_pattern() {
    assert_file_contains "$GO_FILE" "https://go.dev/dl/" \
        "Go checksum fetching uses go.dev URL"
}

test_ruby_url_pattern() {
    assert_file_contains "$RUBY_FILE" "https://www.ruby-lang.org" \
        "Ruby checksum fetching uses ruby-lang.org URL"
}

test_curl_timeout_configured() {
    assert_file_contains "$SOURCE_FILE" "connect-timeout" \
        "Curl calls include connection timeout"
}

test_curl_max_time_configured() {
    assert_file_contains "$SOURCE_FILE" "max-time" \
        "Curl calls include max-time timeout"
}

# ============================================================================
# Functional Tests - validate_checksum_format()
# ============================================================================

test_validate_checksum_format_sha256_valid() {
    local valid_sha256="a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2"

    local exit_code=0
    _run_fetch_subshell "validate_checksum_format '$valid_sha256' 'sha256'" || exit_code=$?

    assert_equals "0" "$exit_code" "validate_checksum_format accepts valid SHA256 (64 hex chars)"
}

test_validate_checksum_format_sha256_invalid_short() {
    local short_hash="a1b2c3d4e5f6"

    local exit_code=0
    _run_fetch_subshell "validate_checksum_format '$short_hash' 'sha256'" || exit_code=$?

    assert_equals "1" "$exit_code" "validate_checksum_format rejects short SHA256"
}

test_validate_checksum_format_sha256_invalid_chars() {
    # 64 chars but with invalid hex characters (g, h, z)
    local bad_hash="g1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2"

    local exit_code=0
    _run_fetch_subshell "validate_checksum_format '$bad_hash' 'sha256'" || exit_code=$?

    assert_equals "1" "$exit_code" "validate_checksum_format rejects non-hex characters in SHA256"
}

test_validate_checksum_format_sha512_valid() {
    local valid_sha512
    valid_sha512="a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2"
    valid_sha512="${valid_sha512}a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2"

    local exit_code=0
    _run_fetch_subshell "validate_checksum_format '$valid_sha512' 'sha512'" || exit_code=$?

    assert_equals "0" "$exit_code" "validate_checksum_format accepts valid SHA512 (128 hex chars)"
}

test_validate_checksum_format_sha512_invalid_short() {
    local short_sha512="a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2"

    local exit_code=0
    _run_fetch_subshell "validate_checksum_format '$short_sha512' 'sha512'" || exit_code=$?

    assert_equals "1" "$exit_code" "validate_checksum_format rejects 64-char string as SHA512"
}

test_validate_checksum_format_sha1_rejected() {
    local valid_sha1="a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2"

    local exit_code=0
    _run_fetch_subshell "validate_checksum_format '$valid_sha1' 'sha1'" || exit_code=$?

    assert_equals "1" "$exit_code" "validate_checksum_format rejects SHA1 type (no longer supported)"
}

test_validate_checksum_format_unknown_type() {
    local some_hash="a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2"

    local exit_code=0
    _run_fetch_subshell "validate_checksum_format '$some_hash' 'md5'" || exit_code=$?

    assert_equals "1" "$exit_code" "validate_checksum_format rejects unknown hash type"
}

test_validate_checksum_format_empty() {
    local exit_code=0
    _run_fetch_subshell "validate_checksum_format '' 'sha256'" || exit_code=$?

    assert_equals "1" "$exit_code" "validate_checksum_format rejects empty checksum"
}

# ============================================================================
# Functional Tests - _is_partial_version()
# ============================================================================

test_is_partial_version_xy() {
    local exit_code=0
    _run_fetch_subshell "_is_partial_version '1.23'" || exit_code=$?

    assert_equals "0" "$exit_code" "_is_partial_version returns 0 for '1.23' (partial)"
}

test_is_partial_version_xyz() {
    local exit_code=0
    _run_fetch_subshell "_is_partial_version '1.23.5'" || exit_code=$?

    assert_equals "1" "$exit_code" "_is_partial_version returns 1 for '1.23.5' (full)"
}

test_is_partial_version_major_only() {
    local exit_code=0
    _run_fetch_subshell "_is_partial_version '22'" || exit_code=$?

    assert_equals "1" "$exit_code" "_is_partial_version returns 1 for '22' (no dots)"
}

test_is_partial_version_many_dots() {
    local exit_code=0
    _run_fetch_subshell "_is_partial_version '1.2.3.4'" || exit_code=$?

    assert_equals "1" "$exit_code" "_is_partial_version returns 1 for '1.2.3.4' (too many dots)"
}

# ============================================================================
# Functional Tests - fetch_go_checksum() curl failure
# ============================================================================

test_fetch_go_checksum_curl_failure() {
    local exit_code=0
    local result
    result=$(bash -c "
        retry_github_api() { \"\$@\"; }
        export -f retry_github_api
        source '$SOURCE_FILE' >/dev/null 2>&1

        # Override AFTER sourcing so it takes effect
        _curl_with_timeout() { return 1; }

        fetch_go_checksum '1.23.5' 'amd64'
    " 2>/dev/null) || exit_code=$?

    assert_not_equals "0" "$exit_code" "fetch_go_checksum returns non-zero on curl failure"
    assert_empty "$result" "fetch_go_checksum returns empty output on curl failure"
}

test_fetch_ruby_checksum_curl_failure() {
    local exit_code=0
    local result
    result=$(bash -c "
        retry_github_api() { \"\$@\"; }
        export -f retry_github_api
        source '$SOURCE_FILE' >/dev/null 2>&1

        # Override AFTER sourcing so it takes effect
        _curl_with_timeout() { return 1; }

        fetch_ruby_checksum '3.4.1'
    " 2>/dev/null) || exit_code=$?

    assert_not_equals "0" "$exit_code" "fetch_ruby_checksum returns non-zero on curl failure"
    assert_empty "$result" "fetch_ruby_checksum returns empty output on curl failure"
}

# ============================================================================
# Functional Tests - fetch_go_checksum() HTML extraction
# ============================================================================

test_fetch_go_checksum_extracts_from_html() {
    local expected_hash="a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2"
    local result
    result=$(bash -c "
        retry_github_api() { \"\$@\"; }
        export -f retry_github_api
        source '$SOURCE_FILE' >/dev/null 2>&1

        # Override AFTER sourcing to return mock HTML
        _curl_with_timeout() {
            command cat <<'MOCK_HTML'
<tr class=\"\"><td><a href=\"/dl/go1.23.0.linux-amd64.tar.gz\">go1.23.0.linux-amd64.tar.gz</a></td>
<td>Archive</td>
<td>Linux</td>
<td>x86-64</td>
<td>65MB</td>
<td><tt>a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2</tt></td></tr>
MOCK_HTML
        }

        fetch_go_checksum '1.23.0' 'amd64'
    " 2>/dev/null)

    assert_equals "$expected_hash" "$result" "fetch_go_checksum extracts correct hash from HTML"
}

# ============================================================================
# Functional Tests - fetch_go_checksum() partial version multi-match
# ============================================================================

test_fetch_go_checksum_partial_version_selects_highest() {
    local expected_hash="cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
    local result
    local exit_code=0
    result=$(bash -c "
        retry_github_api() { \"\$@\"; }
        export -f retry_github_api
        source '$SOURCE_FILE' >/dev/null 2>&1

        # Override AFTER sourcing to return mock HTML with multiple versions
        _curl_with_timeout() {
            command cat <<'MOCK_HTML'
<tr class=\"\"><td><a href=\"/dl/go1.23.0.linux-amd64.tar.gz\">go1.23.0.linux-amd64.tar.gz</a></td>
<td>Archive</td><td>Linux</td><td>x86-64</td><td>65MB</td>
<td><tt>aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa</tt></td></tr>
<tr class=\"\"><td><a href=\"/dl/go1.23.2.linux-amd64.tar.gz\">go1.23.2.linux-amd64.tar.gz</a></td>
<td>Archive</td><td>Linux</td><td>x86-64</td><td>65MB</td>
<td><tt>bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb</tt></td></tr>
<tr class=\"\"><td><a href=\"/dl/go1.23.5.linux-amd64.tar.gz\">go1.23.5.linux-amd64.tar.gz</a></td>
<td>Archive</td><td>Linux</td><td>x86-64</td><td>65MB</td>
<td><tt>cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc</tt></td></tr>
MOCK_HTML
        }

        fetch_go_checksum '1.23' 'amd64'
    " 2>/dev/null) || exit_code=$?

    assert_equals "0" "$exit_code" "fetch_go_checksum partial version returns success"
    assert_equals "$expected_hash" "$result" "fetch_go_checksum partial version selects highest (1.23.5)"
}

test_fetch_go_checksum_partial_version_no_match() {
    local exit_code=0
    local result
    result=$(bash -c "
        retry_github_api() { \"\$@\"; }
        export -f retry_github_api
        source '$SOURCE_FILE' >/dev/null 2>&1

        # Override AFTER sourcing - HTML has only 1.22.x, not 1.99.x
        _curl_with_timeout() {
            command cat <<'MOCK_HTML'
<tr class=\"\"><td><a href=\"/dl/go1.22.0.linux-amd64.tar.gz\">go1.22.0.linux-amd64.tar.gz</a></td>
<td>Archive</td><td>Linux</td><td>x86-64</td><td>65MB</td>
<td><tt>aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa</tt></td></tr>
MOCK_HTML
        }

        fetch_go_checksum '1.99' 'amd64'
    " 2>/dev/null) || exit_code=$?

    assert_not_equals "0" "$exit_code" "fetch_go_checksum returns non-zero for unmatched partial version"
    assert_empty "$result" "fetch_go_checksum returns empty output for unmatched partial version"
}

test_fetch_ruby_checksum_extracts_from_html() {
    local expected_hash="b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b200"
    local result
    result=$(bash -c "
        retry_github_api() { \"\$@\"; }
        export -f retry_github_api
        source '$SOURCE_FILE' >/dev/null 2>&1

        # Override AFTER sourcing to return mock HTML
        _curl_with_timeout() {
            command cat <<'MOCK_HTML'
<li>
<a href=\"/en/news/2024/12/25/ruby-3-4-1-released/\">Ruby 3.4.1 Released</a>
>Ruby 3.4.1
sha256: b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b200
</li>
MOCK_HTML
        }

        fetch_ruby_checksum '3.4.1'
    " 2>/dev/null)

    assert_equals "$expected_hash" "$result" "fetch_ruby_checksum extracts correct hash from HTML"
}

# ============================================================================
# Functional Tests - fetch_github_checksums_txt()
# ============================================================================

HASH_A="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
HASH_B="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

# Helper: look up tool.tar.gz in a checksums file with the given content
#   $1 - checksums file content (printf format)
_lookup_tool_checksum() {
    # shellcheck disable=SC2059
    printf "$1" >"$TEST_TEMP_DIR/sums"
    _run_fetch_subshell "
        _curl_with_retry_wrapper() { command cat '$TEST_TEMP_DIR/sums'; }
        fetch_github_checksums_txt 'https://example.com/sums' 'tool.tar.gz'
    "
}

test_checksums_txt_exact_name() {
    local result
    result=$(_lookup_tool_checksum \
        "$HASH_B  tool.tar.gz.sbom.json\n$HASH_B  my-tool.tar.gz\n$HASH_A  tool.tar.gz\n") || true
    assert_equals "$HASH_A" "$result" "Longer names listed first are not matched"

    # "." in the asset name is literal
    result=$(_lookup_tool_checksum "$HASH_B  toolXtar.gz\n") || true
    assert_empty "$result" "The asset name is not treated as a pattern"
}

test_checksums_txt_line_formats() {
    local line result
    for line in "$HASH_A  tool.tar.gz" "$HASH_A tool.tar.gz" "$HASH_A *tool.tar.gz" \
        "$HASH_A  ./tool.tar.gz" "$HASH_A  tool.tar.gz\r" \
        "SHA256 (tool.tar.gz) = $HASH_A" "SHA256 (tool.tar.gz) = $HASH_A\r"; do
        result=$(_lookup_tool_checksum "$HASH_B  other.zip\n$line\n") || true
        assert_equals "$HASH_A" "$result" "Reads '$line'"
    done

    result=$(_lookup_tool_checksum "$HASH_A$HASH_B  tool.tar.gz\n") || true
    assert_equals "$HASH_A$HASH_B" "$result" "Reads a SHA512 hash"
}

test_checksums_txt_bsd_other_algorithms() {
    # SHA3-256 and BLAKE3 digests are 64 hex digits too
    local result
    result=$(_lookup_tool_checksum \
        "SHA3-256 (tool.tar.gz) = $HASH_B\nSHA256 (tool.tar.gz) = $HASH_A\nBLAKE3 (tool.tar.gz) = $HASH_B\n") || true
    assert_equals "$HASH_A" "$result" "Only the SHA256 line is used"
}

test_checksums_txt_match_before_long_rest() {
    # More than a pipe buffer after the match: stopping there would SIGPIPE the
    # download and fail the lookup under pipefail
    local result rc=0 rest
    rest="$(command awk -v h="$HASH_B" 'BEGIN {for (i = 0; i < 4000; i++) printf "%s  other-%d\\n", h, i}')"
    result=$(_lookup_tool_checksum "$HASH_A  tool.tar.gz\n$rest") || rc=$?
    assert_equals "0" "$rc" "A match at the top of a long file succeeds"
    assert_equals "$HASH_A" "$result" "Returns the matching hash"
}

test_checksums_txt_no_usable_hash() {
    local content result rc
    for content in "$HASH_A  other.tar.gz\n" "not-a-hash  tool.tar.gz\n" \
        "${HASH_A%a}  tool.tar.gz\n" "${HASH_A%a}g  tool.tar.gz\n" ""; do
        rc=0
        result=$(_lookup_tool_checksum "$content") || rc=$?
        assert_not_equals "0" "$rc" "Fails for '$content'"
        assert_empty "$result" "Prints nothing for '$content'"
    done
}

test_checksums_txt_fetch_failure() {
    local result rc=0
    result=$(_run_fetch_subshell "
        _curl_with_retry_wrapper() { return 22; }
        fetch_github_checksums_txt 'https://example.com/sums' 'tool.tar.gz'
    ") || rc=$?
    assert_not_equals "0" "$rc" "A failed fetch returns non-zero"
    assert_empty "$result" "A failed fetch prints nothing"
}

# ============================================================================
# Functional Tests - fetch_maven_sha256()
# ============================================================================

test_fetch_maven_sha256_curl_failure() {
    local exit_code=0
    local result
    result=$(bash -c "
        retry_github_api() { \"\$@\"; }
        export -f retry_github_api
        source '$SOURCE_FILE' >/dev/null 2>&1

        # Override AFTER sourcing so it takes effect
        _curl_with_timeout() { return 1; }

        fetch_maven_sha256 'https://repo.maven.apache.org/maven2/org/example/artifact-1.0.jar'
    " 2>/dev/null) || exit_code=$?

    assert_not_equals "0" "$exit_code" "fetch_maven_sha256 returns non-zero on curl failure"
    assert_empty "$result" "fetch_maven_sha256 returns empty output on curl failure"
}

test_fetch_maven_sha256_url_construction() {
    # Verify that the source constructs the URL by appending .sha256
    assert_file_contains "$MAVEN_FILE" '${base_url}.sha256' \
        "fetch_maven_sha256 appends .sha256 to artifact URL"
}

test_fetch_maven_sha256_validates_format() {
    local valid_sha256="a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2"
    local result
    result=$(bash -c "
        retry_github_api() { \"\$@\"; }
        export -f retry_github_api
        source '$SOURCE_FILE' >/dev/null 2>&1

        # Override to return a valid SHA256
        _curl_with_timeout() { echo '$valid_sha256'; }

        fetch_maven_sha256 'https://repo.maven.apache.org/maven2/org/example/artifact-1.0.jar'
    " 2>/dev/null)

    assert_equals "$valid_sha256" "$result" "fetch_maven_sha256 returns valid SHA256 hash"
}

test_fetch_maven_sha256_rejects_invalid() {
    local exit_code=0
    local result
    result=$(bash -c "
        retry_github_api() { \"\$@\"; }
        export -f retry_github_api
        source '$SOURCE_FILE' >/dev/null 2>&1

        # Override to return invalid (too short) content
        _curl_with_timeout() { echo 'not-a-valid-hash'; }

        fetch_maven_sha256 'https://repo.maven.apache.org/maven2/org/example/artifact-1.0.jar'
    " 2>/dev/null) || exit_code=$?

    assert_not_equals "0" "$exit_code" "fetch_maven_sha256 rejects invalid hash format"
}

# ============================================================================
# Static Analysis - Export checks
# ============================================================================

test_exports_fetch_go_checksum() {
    assert_file_contains "$GO_FILE" "protected_export.*fetch_go_checksum" \
        "fetch_go_checksum is exported"
}

test_exports_fetch_github_checksums_txt() {
    assert_file_contains "$SOURCE_FILE" "protected_export.*fetch_github_checksums_txt" \
        "fetch_github_checksums_txt is exported"
}

test_exports_fetch_github_sha256_file() {
    assert_file_contains "$SOURCE_FILE" "protected_export.*fetch_github_sha256_file" \
        "fetch_github_sha256_file is exported"
}

test_exports_fetch_github_sha512_file() {
    assert_file_contains "$SOURCE_FILE" "protected_export.*fetch_github_sha512_file" \
        "fetch_github_sha512_file is exported"
}

test_exports_fetch_ruby_checksum() {
    assert_file_contains "$RUBY_FILE" "protected_export.*fetch_ruby_checksum" \
        "fetch_ruby_checksum is exported"
}

test_exports_validate_checksum_format() {
    assert_file_contains "$SOURCE_FILE" "protected_export.*validate_checksum_format" \
        "validate_checksum_format is exported"
}

test_exports_fetch_maven_sha256() {
    assert_file_contains "$MAVEN_FILE" "protected_export.*fetch_maven_sha256" \
        "fetch_maven_sha256 is exported"
}

test_sha256_regex_64_hex() {
    # The source should validate SHA256 as exactly 64 hex characters
    assert_file_contains "$SOURCE_FILE" '\[a-fA-F0-9\]{64}' \
        "Source validates SHA256 as 64 hex characters"
}

test_sha512_regex_128_hex() {
    # The source should validate SHA512 as exactly 128 hex characters
    assert_file_contains "$SOURCE_FILE" '\[a-fA-F0-9\]{128}' \
        "Source validates SHA512 as 128 hex characters"
}

# ============================================================================
# Run all tests
# ============================================================================

# Static analysis - function definitions
run_test test_strict_mode "Script uses strict mode"
run_test test_defines_fetch_go_checksum "Defines fetch_go_checksum function"
run_test test_defines_fetch_github_checksums_txt "Defines fetch_github_checksums_txt function"
run_test test_defines_fetch_github_sha256_file "Defines fetch_github_sha256_file function"
run_test test_defines_fetch_github_sha512_file "Defines fetch_github_sha512_file function"
run_test test_defines_fetch_ruby_checksum "Defines fetch_ruby_checksum function"
run_test test_defines_fetch_maven_sha256 "Defines fetch_maven_sha256 function"
run_test test_fetch_maven_sha1_removed "fetch_maven_sha1 removed (SHA-1 broken)"
run_test test_defines_validate_checksum_format "Defines validate_checksum_format function"
run_test test_defines_is_partial_version "Defines _is_partial_version function"
run_test test_defines_calculate_checksum_sha256 "Defines calculate_checksum_sha256 function"

# Static analysis - URL patterns
run_test test_go_url_pattern "Go uses go.dev URL"
run_test test_ruby_url_pattern "Ruby uses ruby-lang.org URL"
run_test test_curl_timeout_configured "Curl includes connection timeout"
run_test test_curl_max_time_configured "Curl includes max-time timeout"

# validate_checksum_format
run_test test_validate_checksum_format_sha256_valid "SHA256 valid: 64 hex chars accepted"
run_test test_validate_checksum_format_sha256_invalid_short "SHA256 invalid: short string rejected"
run_test test_validate_checksum_format_sha256_invalid_chars "SHA256 invalid: non-hex chars rejected"
run_test test_validate_checksum_format_sha512_valid "SHA512 valid: 128 hex chars accepted"
run_test test_validate_checksum_format_sha512_invalid_short "SHA512 invalid: 64-char string rejected"
run_test test_validate_checksum_format_sha1_rejected "SHA1 type rejected (no longer supported)"
run_test test_validate_checksum_format_unknown_type "Unknown hash type rejected"
run_test test_validate_checksum_format_empty "Empty checksum rejected"

# _is_partial_version
run_test test_is_partial_version_xy "Partial version: X.Y is partial"
run_test test_is_partial_version_xyz "Full version: X.Y.Z is not partial"
run_test test_is_partial_version_major_only "Major only: no dots is not partial"
run_test test_is_partial_version_many_dots "Many dots: X.Y.Z.W is not partial"

# Curl failure tests (mocked, always run offline)
run_test test_fetch_go_checksum_curl_failure "Go checksum: curl failure returns error"
run_test test_fetch_ruby_checksum_curl_failure "Ruby checksum: curl failure returns error"

# Mock HTML extraction tests (mocked, always run offline)
run_test test_fetch_go_checksum_extracts_from_html "Go checksum: extracts hash from HTML"
run_test test_fetch_ruby_checksum_extracts_from_html "Ruby checksum: extracts hash from HTML"

# Maven functional tests
run_test test_fetch_maven_sha256_curl_failure "Maven SHA256: curl failure returns error"
run_test test_fetch_maven_sha256_url_construction "Maven SHA256: appends .sha256 to URL"
run_test test_fetch_maven_sha256_validates_format "Maven SHA256: validates 64-char hex format"
run_test test_fetch_maven_sha256_rejects_invalid "Maven SHA256: rejects invalid format"

# fetch_github_checksums_txt
run_test test_checksums_txt_exact_name "checksums file: exact asset name"
run_test test_checksums_txt_line_formats "checksums file: accepted line formats"
run_test test_checksums_txt_bsd_other_algorithms "checksums file: ignores other BSD algorithms"
run_test test_checksums_txt_match_before_long_rest "checksums file: match before a long rest"
run_test test_checksums_txt_no_usable_hash "checksums file: no usable hash"
run_test test_checksums_txt_fetch_failure "checksums file: fetch failure"

# Export checks
run_test test_exports_fetch_go_checksum "Exports fetch_go_checksum"
run_test test_exports_fetch_github_checksums_txt "Exports fetch_github_checksums_txt"
run_test test_exports_fetch_github_sha256_file "Exports fetch_github_sha256_file"
run_test test_exports_fetch_github_sha512_file "Exports fetch_github_sha512_file"
run_test test_exports_fetch_ruby_checksum "Exports fetch_ruby_checksum"
run_test test_exports_fetch_maven_sha256 "Exports fetch_maven_sha256"
run_test test_exports_validate_checksum_format "Exports validate_checksum_format"
run_test test_sha256_regex_64_hex "Source validates SHA256 as 64 hex chars"
run_test test_sha512_regex_128_hex "Source validates SHA512 as 128 hex chars"

# Generate test report
generate_report
