#!/bin/bash
# cran-checks.sh — fail-closed checks for the CRAN R install in r.sh (#1666)
#
# Pure text functions: they take tool output on stdin or as arguments and
# never run gpg/apt-cache/R themselves, so the unit tests in
# tests/unit/features/r.sh call THIS code with canned output — no Docker,
# no network (#1783).
#
# Usage:
#   source /tmp/build-scripts/features/lib/r/cran-checks.sh
#   fprs=$(gpg --show-keys --with-colons "$KEYRING" | r_primary_fingerprints)
#   r_keyring_holds_only "$EXPECTED_FPR" "$fprs" || exit 1
#   avail=$(apt-cache madison r-base-core | r_madison_versions)
#   r_version_published "$R_VERSION" "$avail" || exit 1
#   deb_version=$(r_cran_version_for "$R_VERSION" "$avail")
#   r_version_line_matches "$R_VERSION" "$(R --version | first line)" || exit 1

# r_primary_fingerprints — read `gpg --show-keys --with-colons` on stdin and
# print one primary-key fingerprint per line. Only an fpr record directly
# after a `pub` record counts: any other record (uid, sub, ...) clears the
# flag, so a subkey fingerprint is never read as a primary one.
r_primary_fingerprints() {
    command awk -F: '$1 == "pub" {want = 1; next} $1 == "fpr" && want {print $10} {want = 0}'
}

# r_keyring_holds_only EXPECTED FINGERPRINTS — succeed only when the
# newline-separated FINGERPRINTS list is exactly EXPECTED. apt trusts EVERY
# key in a signed-by keyring, so an extra key fails as surely as a missing
# or wrong one. An empty EXPECTED never matches.
r_keyring_holds_only() {
    [ -n "$1" ] && [ "$2" = "$1" ]
}

# r_madison_versions — read `apt-cache madison <pkg>` on stdin and print the
# version column of CRAN rows only, one per line, with spaces stripped. A row
# is CRAN's when the suite token of its source column (the word after the
# repository URL) is exactly `<codename>-cran<N>/`, so a `-cran40/` elsewhere,
# e.g. in a mirror's URL path, does not count;
# Debian main's own r-base-core (`trixie/main`) is dropped, so a version only
# Debian publishes is never "published" and never offered as an alternative
# (#1824). Lines without a source column (blank lines, "N: Unable to locate
# package" notices) are dropped too.
r_madison_versions() {
    command awk -F'|' 'NF >= 3 && split($3, src, " ") >= 2 && src[2] ~ /^[a-z]+-cran[0-9]+\/$/ {
        gsub(/ /, "", $2)
        print $2
    }'
}

# r_version_published VERSION AVAILABLE — succeed when the newline-separated
# AVAILABLE list holds a Debian version for exactly upstream VERSION, i.e.
# `VERSION-<debian revision>`. Dots are literal and the `-` anchors the end,
# so 4.5.3 does not match 4.5.30-1 or 4.5.3.1-1. A here-string, not a pipe:
# under the caller's pipefail, grep -q exiting early could SIGPIPE a printf
# and turn a published version into a spurious "not published".
r_version_published() {
    local pattern="^${1//./\\.}-"
    [ -n "$1" ] && command grep -q -- "$pattern" <<<"$2"
}

# r_cran_version_for VERSION AVAILABLE — print the full Debian version in the
# newline-separated AVAILABLE list (CRAN rows from r_madison_versions) for
# upstream VERSION, the highest by `sort -V` if CRAN has several revisions.
# r.sh installs this exact version: an `=VERSION-*` glob lets apt pick Debian
# main's build whenever both origins carry the same upstream version, since
# e.g. 4.5.0-3 sorts above 4.5.0-1~trixiecran.0 (#1824). Fails (prints
# nothing) when VERSION is empty or not in AVAILABLE. grep reads all its
# input and sort waits for EOF, so no stage can SIGPIPE an earlier one.
r_cran_version_for() {
    [ -n "$1" ] || return 1
    local pattern="^${1//./\\.}-" best
    best=$(command grep -- "$pattern" <<<"$2" | command sort -V | command tail -n 1) || true
    [ -n "$best" ] && printf '%s\n' "$best"
}

# r_version_line_matches VERSION LINE — succeed when LINE (the first line of
# `R --version`) reports exactly VERSION: "R version 4.5.3 (2026-...) ...".
# The trailing space keeps 4.5.3 from matching "R version 4.5.30 ".
r_version_line_matches() {
    [ -n "$1" ] || return 1
    case "$2" in
        "R version ${1} "*) return 0 ;;
        *) return 1 ;;
    esac
}
