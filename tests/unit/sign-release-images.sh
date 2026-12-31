#!/usr/bin/env bash
# Unit tests for the signing step of the `Sign Images` job in ci.yml (#2086).
#
# A release tag points to an image index. Signing only the amd64 image inside it
# made the `cosign verify` command in the release notes fail for every release.
# A tag can't be pushed to try this out, so the shipped step runs here against
# fakes: a registry where each tag resolves to an index holding an amd64 image,
# and a cosign that, like the real one, finds only what was signed under the
# exact digest a reference resolves to.
#
# Run via: ./tests/run_unit_tests.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/framework.sh
source "$SCRIPT_DIR/../framework.sh"

init_test_framework

test_suite "Release images are verifiable by tag (#2086)"

# shellcheck source=tests/framework/helpers/required-checks.sh
source "$SCRIPT_DIR/../framework/helpers/required-checks.sh"

# Overridable so a mutation check can point the suite at a scratch copy.
CI_WORKFLOW="${CI_WORKFLOW:-$PROJECT_ROOT/.github/workflows/ci.yml}"
VERSION=v1.2.3
VARIANTS="minimal python-dev node-dev polyglot"

# _step JOB ID: the step's script, with the GitHub expressions filled in.
_step() {
    run_yq ".jobs[\"$1\"].steps[] | select(.id == \"$2\") | .run" "$CI_WORKFLOW" |
        /usr/bin/sed -e "s|\${{ steps.version.outputs.VERSION }}|$VERSION|g" \
            -e 's|\${{ github.repository }}|o/r|g'
}

_setup() {
    WORK="$TEST_TEMP_DIR/work"
    command rm -rf "$WORK"
    command mkdir -p "$WORK/stubs" "$WORK/bin" "$WORK/signed"
    command cp "$PROJECT_ROOT/bin/verify-image-signature.sh" "$PROJECT_ROOT/bin/attestable-sbom.sh" "$WORK/bin/"
    _step sign-images digests >"$WORK/sign.sh"
    _step release notes >"$WORK/notes.sh"

    command cat >"$WORK/stubs/docker" <<'STUB'
#!/usr/bin/env bash
[ -z "${FAKE_NO_IMAGE:-}" ] || { echo "ERROR: not found" >&2; exit 1; }
case "$*" in
    "buildx imagetools inspect ghcr.io/o/r:"*" --format {{.Manifest.Digest}}") printf 'sha256:index-%s' "${4##*:v1.2.3-}" ;;
    "manifest inspect ghcr.io/o/r:"*) printf '{"manifests":[{"digest":"sha256:amd64-%s","platform":{"architecture":"amd64"}}]}\n' "${3##*:v1.2.3-}" ;;
    *) exit 9 ;;
esac
STUB

    command cat >"$WORK/stubs/cosign" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$WORK/calls"
cmd="$1" type=signature recursive=false identity="" issuer=""
ref="${!#}"
shift
while [ $# -gt 1 ]; do
    case "$1" in
        --type) type="$2"; shift ;;
        --type=*) type="${1#*=}" ;;
        --recursive) recursive=true ;;
        --certificate-identity-regexp=*) identity="${1#*=}" ;;
        --certificate-oidc-issuer=*) issuer="${1#*=}" ;;
        --predicate) [ -s "$2" ] || exit 9; predicate="$2"; shift ;;
        --yes) ;;
        *) exit 9 ;;
    esac
    shift
done
case "$ref" in
    *@*) digest="${ref##*@}" ;;
    *) digest="sha256:index-${ref##*:v1.2.3-}" ;;
esac
case "$cmd" in
    sign | attest)
        [ "$type" != "${FAKE_ATTEST_FAIL:-}" ] || exit 1
        /usr/bin/cat ${predicate:+"$predicate"} </dev/null >"$WORK/signed/$digest.$type"
        [ "$recursive" = false ] || : >"$WORK/signed/${digest/index/amd64}.$type"
        ;;
    verify | verify-attestation)
        [ "$type" != "${FAKE_VERIFY_FAIL:-}" ] || { echo "Error: rejected" >&2; exit 1; }
        [[ "https://github.com/${FAKE_SIGNER_REPO:-o/r}/.github/workflows/ci.yml@refs/tags/v1.2.3" =~ $identity ]] || exit 1
        [ -n "$identity" ] && [ "$issuer" = https://token.actions.githubusercontent.com ] || exit 1
        [ -e "$WORK/signed/$digest.$type" ] || { echo "Error: no signatures found" >&2; exit 1; }
        ;;
    *) exit 9 ;;
esac
STUB

    command cat >"$WORK/stubs/syft" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$WORK/syft-calls"
for a in "$@"; do
    case "$a" in cyclonedx-json=*)
        printf '{"components":[{"type":"library","name":"lib"},{"type":"file","name":"/f"}],"pad":"%s"}\n' \
            "$(/usr/bin/head -c "${FAKE_SBOM_PAD:-0}" /dev/zero | /usr/bin/tr '\0' a)" >"${a#*=}" ;;
    esac
done
STUB
    # The step waits minutes between retries.
    printf '#!/usr/bin/env bash\n' >"$WORK/stubs/sleep"
    command chmod +x "$WORK"/stubs/*
}

# _run SCRIPT [VAR=value...]: run it as GitHub does (bash -e). BASH_ENV is
# cleared because /etc/bash_env would rebuild PATH and drop the fakes.
_run() {
    local script="$1"
    shift
    RC=0
    OUT="$(cd "$WORK" && /usr/bin/env BASH_ENV='' PATH="$WORK/stubs:$PATH" WORK="$WORK" \
        REGISTRY=ghcr.io IMAGE_NAME=o/r GH_REPO=o/r GH_REF=refs/tags/$VERSION GH_SHA=abc \
        GH_ACTOR=me GH_RUN_ID=1 GH_RUN_ATTEMPT=1 "$@" /bin/bash -e "$script" 2>&1)" || RC=$?
}

test_every_variant_verifies_by_tag() {
    require_yq || return 0
    local variant refs
    _setup
    _run sign.sh
    assert_equals 0 "$RC" "the step succeeds ($OUT)"
    refs="$(/usr/bin/grep -E '^verify' "$WORK/calls")" || refs=""
    assert_not_contains "$refs" "@" "the job verifies by tag, never by digest"
    for variant in $VARIANTS; do
        assert_equals 3 "$(/usr/bin/grep -c -- ":$VERSION-$variant\$" <<<"$refs")" \
            "$variant: signature, provenance and SBOM are verified"
        assert_file_exists "$WORK/signed/sha256:amd64-$variant.signature" "$variant: the amd64 image is signed as well"
        assert_contains "$(/usr/bin/cat "$WORK/syft-calls")" \
            "--platform linux/amd64 ghcr.io/o/r:$VERSION-$variant@sha256:index-$variant " \
            "$variant: the SBOM is made from the amd64 image of that index"
        assert_equals "Digest: sha256:index-$variant" \
            "$(/usr/bin/grep -A2 "^## $variant\$" "$WORK/image-digests.txt" | /usr/bin/tail -1)" \
            "$variant: the listed digest is the one the tag resolves to"
    done
    # A variant that is built but not signed would be published unverified.
    assert_equals "$VARIANTS" \
        "$(run_yq '[.jobs.build.strategy.matrix.variant[].name] | join(" ")' "$CI_WORKFLOW")" \
        "these are all the variants that are built"
}

test_release_notes_command_works() {
    require_yq || return 0
    _setup
    _run sign.sh
    _run notes.sh
    assert_equals 0 "$RC" "the notes are generated ($OUT)"
    # The notes' code block, exactly as a user would paste it.
    /usr/bin/sed -n '/^cosign verify/,/^```/p' "$WORK/release-notes.md" |
        /usr/bin/grep -v '^```' >"$WORK/documented.sh" || true
    assert_contains "$(/usr/bin/cat "$WORK/documented.sh")" "ghcr.io/o/r:$VERSION-python-dev" "the notes have a verify command"
    _run documented.sh
    assert_equals 0 "$RC" "it succeeds on the signed image ($OUT)"
    _run documented.sh FAKE_SIGNER_REPO=o/r-other
    assert_not_equals 0 "$RC" "it rejects a signature made by another repo"
}

test_failures_stop_the_release() {
    require_yq || return 0
    local type
    _setup
    _run sign.sh FAKE_NO_IMAGE=1
    assert_not_equals 0 "$RC" "a failed digest lookup fails the step"
    assert_file_not_exists "$WORK/calls" "and nothing is signed"
    for type in signature slsaprovenance cyclonedx; do
        _setup
        _run sign.sh FAKE_VERIFY_FAIL="$type"
        assert_not_equals 0 "$RC" "a $type that doesn't verify fails the step"
        assert_contains "$OUT" "Error: rejected" "$type: the log shows cosign's reason"
    done
}

test_other_signers_are_rejected() {
    require_yq || return 0
    _setup
    _run sign.sh FAKE_SIGNER_REPO=o/r-other
    assert_not_equals 0 "$RC" "a signature made by a repo whose name starts the same fails the step"
    assert_contains "$OUT" "Cosign signature verification failed" "because it doesn't verify"
}

test_missing_sbom_attestation_is_tolerated() {
    require_yq || return 0
    _setup
    _run sign.sh FAKE_ATTEST_FAIL=cyclonedx
    assert_equals 0 "$RC" "a failed SBOM attestation alone doesn't stop the release"
    assert_contains "$(/usr/bin/cat "$WORK/image-digests.txt")" "provenance only" "but it is recorded"
    assert_contains "$(/usr/bin/cat "$WORK/image-digests.txt")" "--signature-only --provenance-only" "with the checks that do pass"
    # 5 attempts for each of the 4 variants, and no wait after the last one.
    assert_equals 16 "$(/usr/bin/grep -c 'Waiting' <<<"$OUT")" "it only waits between attempts"
    assert_equals 8 "$(/usr/bin/grep -cE '^verify' "$WORK/calls")" "signature and provenance are still verified"
}

# Rekor rejects polyglot's full SBOM, so a smaller copy is attested (#2113).
test_attested_sbom_vouches_for_the_asset() {
    require_yq || return 0
    local variant attested
    _setup
    _run sign.sh
    assert_equals 0 "$RC" "the step succeeds ($OUT)"
    for variant in $VARIANTS; do
        attested="$WORK/signed/sha256:index-$variant.cyclonedx"
        assert_equals lib "$(command jq -r '[.components[].name] | join(" ")' "$attested")" \
            "$variant: the attested SBOM lists the packages, not the files"
        assert_equals "lib /f" "$(command jq -r '[.components[].name] | join(" ")' "$WORK/sbom-$variant.json")" \
            "$variant: the release asset is complete"
        assert_equals "$(/usr/bin/sha256sum "$WORK/sbom-$variant.json" | /usr/bin/cut -d' ' -f1)" \
            "$(command jq -r '.metadata.properties[] | select(.name == "containers:full-sbom:sha256").value' "$attested")" \
            "$variant: the attested SBOM holds the asset's SHA-256"
    done
    # The release publishes sbom-*.json, and the copies aren't assets.
    assert_equals 4 "$(cd "$WORK" && /usr/bin/find . -maxdepth 1 -name 'sbom-*.json' | /usr/bin/wc -l)" \
        "only the full SBOMs match the asset pattern"
}

test_too_large_sbom_is_not_retried() {
    require_yq || return 0
    _setup
    _run sign.sh FAKE_SBOM_PAD=18500000
    assert_equals 0 "$RC" "an SBOM too large for Rekor doesn't stop the release"
    assert_equals 0 "$(/usr/bin/grep -c -- '--type cyclonedx' "$WORK/calls")" "it isn't uploaded"
    assert_not_contains "$OUT" "Waiting" "nor retried"
    assert_contains "$OUT" "24 MiB request limit" "the log has the real cause"
    assert_equals 4 "$(/usr/bin/grep -c 'provenance only' "$WORK/image-digests.txt")" "it is recorded for each image"
    assert_equals 8 "$(/usr/bin/grep -cE '^verify' "$WORK/calls")" "signature and provenance are still verified"
}

run_test test_every_variant_verifies_by_tag "Every variant verifies by tag"
run_test test_release_notes_command_works "The command in the release notes works"
run_test test_failures_stop_the_release "Failures stop the release"
run_test test_other_signers_are_rejected "Signatures from other repos are rejected"
run_test test_missing_sbom_attestation_is_tolerated "A missing SBOM attestation is tolerated"
run_test test_attested_sbom_vouches_for_the_asset "The attested SBOM vouches for the release asset"
run_test test_too_large_sbom_is_not_retried "An SBOM too large for Rekor is not retried"

generate_report
