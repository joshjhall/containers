#!/usr/bin/env bash
# attestable-sbom.sh — make the copy of a CycloneDX SBOM that gets attested.
#
# The public Rekor instance rejects request bodies over 24 MiB (25165824 bytes),
# which it doesn't document. Measured on 2026-12-31 with invalid entries: that
# size got the normal 422, one byte more a 502. cosign retries a 502 as if it
# were temporary and doesn't show it, only "giving up after 4 attempt(s)"
# (sigstore/rekor#2808). cosign sends the SBOM as base64, so it grows by a third:
# polyglot's 21.7 MB SBOM became a 29.0 MB request and always failed (#2113).
#
# The copy leaves out the entries for single files, which are up to two thirds
# of an SBOM and which no dependency refers to. Every package stays. It also
# holds the SHA-256 of the full SBOM, so that file can be verified as well.
#
# Usage: attestable-sbom.sh FULL_SBOM OUTPUT
#
# Don't name OUTPUT sbom-*.json: the workflows publish those as the full SBOMs.
#
# Exit: 0 when OUTPUT was written, 1 when it can't be made or would be too large
#       to upload (then there is no OUTPUT), 2 on wrong usage.

set -euo pipefail

# 24 MiB, less a quarter for base64, less about 2% (some 500 KB of the request)
# for what cosign adds. For the v4.24.2 images that was 19 to 133 KB.
MAX_BYTES=18500000

if [ $# -ne 2 ]; then
    echo "Usage: $0 FULL_SBOM OUTPUT" >&2
    exit 2
fi
full="$1"
output="$2"

if [ "$full" -ef "$output" ]; then
    echo "Error: OUTPUT must not be the full SBOM" >&2
    exit 2
fi
# A copy from an earlier run must not pass for this one.
command rm -f "$output"
if [ ! -s "$full" ]; then
    echo "Error: $full is missing or empty" >&2
    exit 1
fi

sha="$(/usr/bin/sha256sum <"$full")"
sha="${sha%% *}"

# -e because jq otherwise succeeds without output when the file is only whitespace.
# shellcheck disable=SC2016 # $sha is a jq variable
if ! command jq -ce --arg sha "$sha" '
    del(.components[]? | select(.type == "file"))
    | .metadata.properties = (.metadata.properties // [])
        + [{name: "containers:full-sbom:sha256", value: $sha}]
' "$full" >"$output"; then
    command rm -f "$output"
    echo "Error: could not read $full as an SBOM" >&2
    exit 1
fi

size="$(/usr/bin/wc -c <"$output")"
if [ "$size" -gt "$MAX_BYTES" ]; then
    command rm -f "$output"
    echo "Error: $full is still $size bytes without its file entries;" \
        "over $MAX_BYTES, Rekor's 24 MiB request limit rejects it" >&2
    exit 1
fi
echo "Attestable copy of $full: $size bytes"
