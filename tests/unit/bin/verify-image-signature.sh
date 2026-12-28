#!/usr/bin/env bash
# Unit tests for bin/verify-image-signature.sh
# Tests argument parsing, help output, and script content

set -euo pipefail

# Source test framework
source "$(dirname "${BASH_SOURCE[0]}")/../../framework.sh"

# Initialize test framework
init_test_framework

# Test suite
test_suite "Verify Image Signature Tests"

# Path to script under test (overridable for mutation checks)
SCRIPT="${SCRIPT:-$(dirname "${BASH_SOURCE[0]}")/../../../bin/verify-image-signature.sh}"

# ============================================================================
# Test: Script exists and is executable
# ============================================================================
test_script_exists() {
    assert_file_exists "$SCRIPT" "verify-image-signature.sh should exist"

    if [ -x "$SCRIPT" ]; then
        pass_test "verify-image-signature.sh is executable"
    else
        fail_test "verify-image-signature.sh is not executable"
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
    assert_contains "$output" "--signature-only" "Help should mention --signature-only"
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
    assert_contains "$script_content" "check_prerequisites" "Should have check_prerequisites function"
}

# ============================================================================
# Test: Script has pass/fail tracking
# ============================================================================
test_pass_fail_tracking() {
    local script_content
    script_content=$(command cat "$SCRIPT")

    assert_contains "$script_content" "PASS_COUNT" "Should track PASS_COUNT"
    assert_contains "$script_content" "FAIL_COUNT" "Should track FAIL_COUNT"
}

# ============================================================================
# Test: Results against a fake cosign
# ============================================================================
# _verify FAILING_TYPE ARGS...: run with a cosign that rejects that --type (or
# "signature"). BASH_ENV is cleared because it would rebuild PATH.
_verify() {
    local failing="$1"
    shift
    command mkdir -p "$TEST_TEMP_DIR/stubs"
    command cat >"$TEST_TEMP_DIR/stubs/cosign" <<'STUB'
#!/usr/bin/env bash
type=signature
for a in "$@"; do case "$a" in --type=*) type="${a#*=}" ;; esac; done
echo "payload of $type"
[ "$type" != "$FAILING" ] || { echo "Error: no signatures found" >&2; exit 1; }
STUB
    command chmod +x "$TEST_TEMP_DIR/stubs/cosign"
    RC=0
    OUT="$(/usr/bin/env BASH_ENV='' FAILING="$failing" PATH="$TEST_TEMP_DIR/stubs:$PATH" \
        /bin/bash "$SCRIPT" "$@" 2>&1)" || RC=$?
}

test_verification_results() {
    local image=ghcr.io/o/r:v1.2.3-minimal
    _verify none "$image"
    assert_equals 0 "$RC" "All checks passing exits 0"
    assert_contains "$OUT" "3 passed, 0 failed" "All three checks run by default"
    assert_not_contains "$OUT" "payload" "The payload is hidden by default"

    _verify cyclonedx "$image"
    assert_equals 1 "$RC" "One failing check exits 1"
    assert_contains "$OUT" "2 passed, 1 failed" "Only that check fails"
    assert_contains "$OUT" "Error: no signatures found" "cosign's error is shown without --verbose"
    assert_not_contains "$OUT" "payload" "The payload stays hidden on failure"

    _verify cyclonedx --signature-only "$image"
    assert_equals 0 "$RC" "--signature-only ignores the SBOM"

    # Each flag used to switch the other checks off, so together they ran
    # nothing and exited 0.
    _verify cyclonedx --signature-only --provenance-only "$image"
    assert_equals 0 "$RC" "Combined flags leave out the SBOM"
    assert_contains "$OUT" "2 passed, 0 failed" "and run both checks that were asked for"
    _verify slsaprovenance --signature-only --provenance-only "$image"
    assert_equals 1 "$RC" "Combined flags still report a failure"
    _verify cyclonedx --signature-only --all "$image"
    assert_equals 1 "$RC" "--all brings every check back"

    _verify signature --verbose --signature-only "$image"
    assert_equals 1 "$RC" "--verbose still reports the failure"
    assert_contains "$OUT" "payload of signature" "--verbose shows cosign's output"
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
        /bin/bash "$SCRIPT" --signature-only ghcr.io/o/a.b:v1.2.3-minimal 2>&1)" || true
}

test_signer_identity() {
    local signer
    _signed_by github.com/o/a.b
    assert_contains "$OUT" '[PASS] Cosign signature' "This repo's signature is accepted"
    for signer in github.com/o/a.b-other github.com/o/aXb githubXcom/o/a.b; do
        _signed_by "$signer"
        assert_contains "$OUT" '[FAIL] Cosign signature' "A signature by $signer is rejected"
    done
}

# Run tests
run_test test_script_exists "Script exists and is executable"
run_test test_syntax_valid "Script syntax is valid"
run_test test_help_output "Help output is correct"
run_test test_missing_image_ref "Missing image ref exits with error"
run_test test_unknown_option "Unknown option exits with error"
run_test test_script_references_tools "Script references expected tools"
run_test test_pass_fail_tracking "Pass/fail tracking present"
run_test test_verification_results "Verification results and errors are reported"
run_test test_signer_identity "Only signatures made by this repo count"

# Generate report
generate_report
