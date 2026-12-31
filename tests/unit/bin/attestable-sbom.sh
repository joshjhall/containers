#!/usr/bin/env bash
# Unit tests for bin/attestable-sbom.sh, which makes the copy of an SBOM that is
# small enough for Rekor (#2113).
#
# Run via: ./tests/run_unit_tests.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/framework.sh
source "$SCRIPT_DIR/../../framework.sh"

init_test_framework

test_suite "Attestable SBOM (#2113)"

# Overridable so a mutation check can point the suite at a scratch copy.
SCRIPT="${ATTESTABLE_SBOM:-$PROJECT_ROOT/bin/attestable-sbom.sh}"

_setup() {
    FULL="$TEST_TEMP_DIR/full.json"
    COPY="$TEST_TEMP_DIR/copy.json"
    command rm -f "$FULL" "$COPY"
}

_run() {
    RC=0
    OUT="$(/bin/bash "$SCRIPT" "$@" 2>&1)" || RC=$?
}

# _sbom_of_size N: a minimal SBOM whose copy is exactly N bytes.
_sbom_of_size() {
    local base
    printf '{"pad":""}' >"$FULL"
    _run "$FULL" "$COPY"
    base="$(/usr/bin/wc -c <"$COPY")"
    {
        printf '{"pad":"'
        /usr/bin/head -c "$(($1 - base))" /dev/zero | /usr/bin/tr '\0' a
        printf '"}'
    } >"$FULL"
    command rm -f "$COPY"
}

test_only_file_entries_are_dropped() {
    local sha before
    _setup
    command cat >"$FULL" <<'JSON'
{
  "bomFormat": "CycloneDX",
  "metadata": {"component": {"name": "img"}, "properties": [{"name": "kept", "value": "1"}]},
  "components": [
    {"type": "library", "name": "lib", "bom-ref": "a", "hashes": [{"alg": "SHA-1", "content": "x"}]},
    {"type": "file", "name": "/etc/one", "bom-ref": "f1"},
    {"type": "application", "name": "app", "bom-ref": "b"},
    {"type": "file", "name": "/etc/two", "bom-ref": "f2"},
    {"type": "operating-system", "name": "debian", "bom-ref": "c"}
  ],
  "dependencies": [{"ref": "a", "dependsOn": ["b"]}]
}
JSON
    before="$(/usr/bin/cat "$FULL")"
    sha="$(/usr/bin/sha256sum "$FULL" | /usr/bin/cut -d' ' -f1)"
    _run "$FULL" "$COPY"
    assert_equals 0 "$RC" "it succeeds ($OUT)"
    assert_equals "$before" "$(/usr/bin/cat "$FULL")" "the full SBOM is unchanged"
    assert_equals "lib app debian" "$(command jq -r '[.components[].name] | join(" ")' "$COPY")" \
        "everything but the files is kept, in order"
    assert_equals "$sha" \
        "$(command jq -r '.metadata.properties[] | select(.name == "containers:full-sbom:sha256").value' "$COPY")" \
        "the copy holds the full SBOM's SHA-256"
    assert_equals \
        "$(command jq -cS 'del(.components[] | select(.type == "file"))' "$FULL")" \
        "$(command jq -cS '.metadata.properties |= .[:-1]' "$COPY")" \
        "nothing else differs"
}

test_size_limit() {
    _setup
    _sbom_of_size 18500000
    _run "$FULL" "$COPY"
    assert_equals 0 "$RC" "a copy at the limit is accepted ($OUT)"
    assert_equals 18500000 "$(/usr/bin/wc -c <"$COPY")" "the copy has the size this test is about"
    # What cosign sends: base64, plus up to 133 KB as measured.
    local request
    request=$(($(/usr/bin/base64 -w0 "$COPY" | /usr/bin/wc -c) + 133000))
    assert_true "[ $request -le $((24 * 1024 * 1024)) ]" \
        "its request fits in Rekor's 24 MiB"

    _setup
    _sbom_of_size 18500001
    _run "$FULL" "$COPY"
    assert_equals 1 "$RC" "one byte more is refused"
    assert_contains "$OUT" "18500001 bytes" "the message has the size"
    assert_contains "$OUT" "24 MiB" "and the real limit"
    assert_file_not_exists "$COPY" "no copy is left to upload"
}

test_bad_input() {
    _setup
    printf '{"components": [' >"$FULL"
    _run "$FULL" "$COPY"
    assert_equals 1 "$RC" "a cut-off SBOM is refused"
    assert_contains "$OUT" "could not read" "and reported"
    assert_file_not_exists "$COPY" "no copy is left to upload"

    # The copy of an earlier run must not be left either.
    : >"$FULL"
    echo stale >"$COPY"
    _run "$FULL" "$COPY"
    assert_equals 1 "$RC" "an empty SBOM is refused"
    assert_file_not_exists "$COPY" "no copy is left for an empty SBOM"

    printf ' \n' >"$FULL"
    _run "$FULL" "$COPY"
    assert_equals 1 "$RC" "an SBOM of only whitespace is refused"
    assert_file_not_exists "$COPY" "no copy is made of only whitespace"

    echo stale >"$COPY"
    _run "$TEST_TEMP_DIR/none.json" "$COPY"
    assert_equals 1 "$RC" "a missing SBOM is refused"
    assert_file_not_exists "$COPY" "no copy is left for a missing SBOM"

    printf '{}' >"$FULL"
    _run "$FULL" "$FULL"
    assert_equals 2 "$RC" "the full SBOM can't be overwritten"
    assert_equals '{}' "$(/usr/bin/cat "$FULL")" "and is untouched"
    _run "$FULL"
    assert_equals 2 "$RC" "a missing argument is a usage error"
}

run_test test_only_file_entries_are_dropped "Only the file entries are dropped"
run_test test_size_limit "An SBOM too large for Rekor is refused"
run_test test_bad_input "Bad input is refused"

generate_report
