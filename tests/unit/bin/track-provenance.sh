#!/usr/bin/env bash
# Unit tests for bin/track-provenance.sh
# Tests argument parsing, help output, and script content

set -euo pipefail

# Source test framework
source "$(dirname "${BASH_SOURCE[0]}")/../../framework.sh"

# Initialize test framework
init_test_framework

# Test suite
test_suite "Track Provenance Tests"

# Path to script under test (overridable for mutation checks)
SCRIPT="${SCRIPT:-$(dirname "${BASH_SOURCE[0]}")/../../../bin/track-provenance.sh}"

# ============================================================================
# Test: Script exists and is executable
# ============================================================================
test_script_exists() {
    assert_file_exists "$SCRIPT" "track-provenance.sh should exist"

    if [ -x "$SCRIPT" ]; then
        pass_test "track-provenance.sh is executable"
    else
        fail_test "track-provenance.sh is not executable"
    fi
}

# ============================================================================
# Test: Script has valid syntax
# ============================================================================
test_syntax_valid() {
    if bash -n "$SCRIPT" 2>&1; then
        pass_test "Script has valid bash syntax"
    else
        fail_test "Script has syntax errors"
    fi
}

# ============================================================================
# Test: Help output
# ============================================================================
test_help_output() {
    local output
    output=$("$SCRIPT" --help 2>&1) || true

    assert_contains "$output" "Usage:" "Help should contain Usage:"
    assert_contains "$output" "--json" "Help should mention --json"
    assert_contains "$output" "--repo" "Help should mention --repo"
}

# ============================================================================
# Test: Missing image ref exits with error
# ============================================================================
test_missing_image_ref() {
    local output
    local exit_code=0
    output=$("$SCRIPT" 2>&1) || exit_code=$?

    assert_equals "$exit_code" "1" "Should exit 1 when no image ref provided"
    assert_contains "$output" "Image reference required" "Should report missing image ref"
}

# ============================================================================
# Test: Unknown option exits with error
# ============================================================================
test_unknown_option() {
    local output
    local exit_code=0
    output=$("$SCRIPT" --badopt 2>&1) || exit_code=$?

    assert_equals "$exit_code" "1" "Should exit 1 for unknown option"
    assert_contains "$output" "Unknown option" "Should report unknown option"
}

# ============================================================================
# Test: Script references expected tools
# ============================================================================
test_script_references_tools() {
    local script_content
    script_content=$(command cat "$SCRIPT")

    assert_contains "$script_content" "cosign" "Should reference cosign"
    assert_contains "$script_content" "crane" "Should reference crane"
    assert_contains "$script_content" "rekor-cli" "Should reference rekor-cli"
}

# ============================================================================
# Test: Script has expected provenance functions
# ============================================================================
test_provenance_functions() {
    local script_content
    script_content=$(command cat "$SCRIPT")

    assert_contains "$script_content" "get_digest" "Should have get_digest function"
    assert_contains "$script_content" "check_signature" "Should have check_signature function"
    assert_contains "$script_content" "get_provenance" "Should have get_provenance function"
}

# ============================================================================
# Test: Only signatures made by this repo count
# ============================================================================
# _signed_by SIGNER_REPO: check an o/a.b image that SIGNER_REPO signed. The fake
# cosign compares the signer with the identity pattern it is given. BASH_ENV is
# cleared because it would rebuild PATH.
_signed_by() {
    command mkdir -p "$TEST_TEMP_DIR/stubs"
    command cat >"$TEST_TEMP_DIR/stubs/cosign" <<'STUB'
#!/usr/bin/env bash
for a in "$@"; do
    case "$a" in --certificate-identity-regexp=?*) identity="${a#*=}" ;; esac
done
[[ "https://$SIGNER/.github/workflows/ci.yml@refs/tags/v1.2.3" =~ ${identity:?} ]]
STUB
    command chmod +x "$TEST_TEMP_DIR/stubs/cosign"
    OUT="$(/usr/bin/env BASH_ENV='' SIGNER="$1" PATH="$TEST_TEMP_DIR/stubs:$PATH" \
        /bin/bash "$SCRIPT" --json ghcr.io/o/a.b:v1.2.3-minimal 2>&1)" || true
}

test_signer_identity() {
    local signer
    _signed_by github.com/o/a.b
    assert_contains "$OUT" '"signature": "verified"' "This repo's signature is accepted"
    for signer in github.com/o/a.b-other github.com/o/aXb githubXcom/o/a.b; do
        _signed_by "$signer"
        assert_contains "$OUT" '"signature": "not verified"' "A signature by $signer is rejected"
    done
}

# Run tests
run_test test_script_exists "Script exists and is executable"
run_test test_syntax_valid "Script syntax is valid"
run_test test_help_output "Help output is correct"
run_test test_missing_image_ref "Missing image ref exits with error"
run_test test_unknown_option "Unknown option exits with error"
run_test test_script_references_tools "Script references expected tools"
run_test test_provenance_functions "Provenance functions present"
run_test test_signer_identity "Only signatures made by this repo count"

# Generate report
generate_report
