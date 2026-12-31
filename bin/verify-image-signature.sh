#!/bin/bash
# Verify Container Image Signatures and Attestations
#
# Verifies Cosign signatures, SLSA provenance attestations, and SBOM
# attestations for container images built by this project's CI pipeline.
#
# Prerequisites:
#   - cosign (https://github.com/sigstore/cosign)
#
# Exit codes:
#   0 - All verifications passed
#   1 - Verification failed or missing tools
#
# Usage:
#   ./verify-image-signature.sh <image-ref>
#   ./verify-image-signature.sh ghcr.io/org/repo:tag
#   ./verify-image-signature.sh --all ghcr.io/org/repo:v1.0.0
#   ./verify-image-signature.sh --signature-only ghcr.io/org/repo:tag

set -euo pipefail

# Default configuration
GITHUB_REPO="${VERIFY_GITHUB_REPO:-}"
OIDC_ISSUER="https://token.actions.githubusercontent.com"
ONLY="" # The checks picked with --*-only flags; empty means all of them
VERBOSE=false

# Parse arguments
while [[ $# -gt 0 ]]; do
    case "$1" in
        --signature-only)
            ONLY+=" signature "
            shift
            ;;
        --provenance-only)
            ONLY+=" provenance "
            shift
            ;;
        --sbom-only)
            ONLY+=" sbom "
            shift
            ;;
        --all)
            ONLY=""
            shift
            ;;
        --repo)
            GITHUB_REPO="$2"
            shift 2
            ;;
        --verbose | -v)
            VERBOSE=true
            shift
            ;;
        --help | -h)
            echo "Usage: $0 [OPTIONS] <image-ref>"
            echo ""
            echo "Verify container image signatures and attestations."
            echo ""
            echo "Options:"
            echo "  --all               Verify signature, provenance, and SBOM (default)"
            echo "  --signature-only    Verify Cosign signature only"
            echo "  --provenance-only   Verify SLSA provenance attestation only"
            echo "  --sbom-only         Verify SBOM attestation only"
            echo "  --repo OWNER/REPO   GitHub repository (auto-detected from image ref)"
            echo "  --verbose, -v       Show detailed output"
            echo "  --help, -h          Show this help"
            echo ""
            echo "The --*-only options can be combined to run several checks."
            echo ""
            echo "The attested SBOM lists packages, not single files. To verify a downloaded"
            echo "sbom-<variant>.json with it, see docs/security/image-signing.md."
            echo ""
            echo "Examples:"
            echo "  $0 ghcr.io/myorg/containers:v1.0.0-minimal"
            echo "  $0 --signature-only ghcr.io/myorg/containers:latest"
            echo "  $0 --repo myorg/containers ghcr.io/myorg/containers:v1.0.0-minimal"
            echo ""
            echo "Environment:"
            echo "  VERIFY_GITHUB_REPO  Default GitHub repository (OWNER/REPO)"
            exit 0
            ;;
        -*)
            echo "Error: Unknown option: $1" >&2
            echo "Run '$0 --help' for usage." >&2
            exit 1
            ;;
        *)
            IMAGE_REF="$1"
            shift
            ;;
    esac
done

if [ -z "${IMAGE_REF:-}" ]; then
    echo "Error: Image reference required." >&2
    echo "Usage: $0 [OPTIONS] <image-ref>" >&2
    exit 1
fi

# Auto-detect GitHub repo from ghcr.io image reference
if [ -z "$GITHUB_REPO" ]; then
    if [[ "$IMAGE_REF" =~ ^ghcr\.io/([^:@]+) ]]; then
        GITHUB_REPO="${BASH_REMATCH[1]}"
    else
        echo "Error: Cannot auto-detect GitHub repo from image ref." >&2
        echo "Use --repo OWNER/REPO to specify." >&2
        exit 1
    fi
fi

# The closing slash matters: without it, OWNER/REPO-other would match as well.
CERTIFICATE_IDENTITY="^https://github\\.com/${GITHUB_REPO//./\\.}/"

# wants CHECK: whether to run it.
wants() {
    [ -z "$ONLY" ] || [[ "$ONLY" == *" $1 "* ]]
}

# Check prerequisites
check_prerequisites() {
    if ! command -v cosign >/dev/null 2>&1; then
        echo "Error: cosign is not installed." >&2
        echo "Install: https://docs.sigstore.dev/cosign/system_config/installation/" >&2
        exit 1
    fi
}

log() {
    if [ "$VERBOSE" = "true" ]; then
        echo "$@"
    fi
}

PASS_COUNT=0
FAIL_COUNT=0

# run_check LABEL COSIGN_ARGS...: run cosign on the image and count the result.
# cosign's own output is shown with --verbose; its error is always shown.
run_check() {
    local label="$1" err="" rc=0
    shift
    set -- "$@" \
        --certificate-identity-regexp="${CERTIFICATE_IDENTITY}" \
        --certificate-oidc-issuer="${OIDC_ISSUER}" \
        "${IMAGE_REF}"

    if [ "$VERBOSE" = "true" ]; then
        cosign "$@" 2>&1 || rc=$?
    else
        err=$(cosign "$@" 2>&1 >/dev/null) || rc=$?
    fi

    if [ "$rc" -eq 0 ]; then
        echo "[PASS] ${label} verified"
        PASS_COUNT=$((PASS_COUNT + 1))
    else
        [ -z "$err" ] || /usr/bin/printf '%s\n' "$err" >&2
        echo "[FAIL] ${label} verification failed" >&2
        FAIL_COUNT=$((FAIL_COUNT + 1))
    fi
}

verify_signature() {
    echo "Verifying Cosign signature..."
    log "  Certificate identity: ${CERTIFICATE_IDENTITY}"
    log "  OIDC issuer: ${OIDC_ISSUER}"
    run_check "Cosign signature" verify
}

verify_provenance() {
    echo "Verifying SLSA provenance attestation..."
    run_check "SLSA provenance attestation" verify-attestation --type=slsaprovenance
}

verify_sbom() {
    echo "Verifying SBOM attestation..."
    run_check "SBOM attestation (CycloneDX)" verify-attestation --type=cyclonedx
}

# Main
check_prerequisites

echo "Verifying image: ${IMAGE_REF}"
echo "GitHub repository: ${GITHUB_REPO}"
echo ""

if wants signature; then
    verify_signature
    echo ""
fi

if wants provenance; then
    verify_provenance
    echo ""
fi

if wants sbom; then
    verify_sbom
    echo ""
fi

# Summary
echo "---"
echo "Results: ${PASS_COUNT} passed, ${FAIL_COUNT} failed"

if [ "$FAIL_COUNT" -gt 0 ]; then
    exit 1
fi

exit 0
