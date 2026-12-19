#!/bin/bash
# cran-checks.sh — fail-closed checks for the CRAN R install in r.sh (#1666)
#
# Text functions: they take tool output on stdin or as arguments and never
# run gpg/apt-cache/R themselves, so the unit tests in
# tests/unit/features/r.sh call THIS code with canned output — no Docker,
# no network (#1783). The one tool they use is `dpkg --compare-versions`, so
# r_cran_version_for orders versions exactly as apt does (#1824).
#
# Usage:
#   source /tmp/build-scripts/features/lib/r/cran-checks.sh
#   fprs=$(gpg --show-keys --with-colons "$KEYRING" | r_primary_fingerprints)
#   r_keyring_holds_only "$EXPECTED_FPR" "$fprs" || exit 1
#   avail=$(apt-cache madison r-base-core | r_madison_versions "$SUITE" "$REPO_URL")
#   r_version_published "$R_VERSION" "$avail" || exit 1
#   deb_version=$(r_cran_version_for "$R_VERSION" "$avail")
#   dev=$(apt-cache madison r-base-dev | r_madison_versions "$SUITE" "$REPO_URL")
#   r_version_listed "$deb_version" "$dev" || exit 1
#   dpkg-query -W -f='${db:Status-Abbrev}|${Package}|${Version}\n' \
#       'r-base*' 'r-cran-*' r-recommended | r_packages_all_cran "$CODENAME" || exit 1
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

# r_madison_versions SUITE REPO_URL — read `apt-cache madison <pkg>` on stdin
# and print the version column of rows from exactly the configured CRAN
# source, one per line, with spaces stripped. madison's source column is
# "<repo-url> <suite> [arch] Packages"; a row counts only when its URL is
# REPO_URL and its suite is SUITE (e.g. `trixie-cran40/`). Debian main's own
# r-base-core, another codename's -cranN suite, and a third-party repo reusing
# CRAN's suite name are all dropped, so a version none but CRAN publishes for
# this codename is never "published" or offered as an alternative (#1824).
# Lines without a source column (blank lines, "N: Unable to locate package"
# notices) are dropped too. An empty SUITE or REPO_URL matches no row, so it
# prints nothing.
r_madison_versions() {
    command awk -F'|' -v suite="$1" -v url="$2" '
        NF >= 3 && split($3, src, " ") >= 2 && src[1] == url && src[2] == suite {
            gsub(/ /, "", $2)
            print $2
        }'
}

# r_version_published VERSION AVAILABLE — succeed when the newline-separated
# AVAILABLE list holds a Debian version for exactly upstream VERSION, i.e.
# `[epoch:]VERSION-<debian revision>`. Dots are literal and the `-` anchors
# the end, so 4.5.3 does not match 4.5.30-1, 4.5.3.1-1 or 1:14.5.3-1. A
# here-string, not a pipe: under the caller's pipefail, grep -q exiting early
# could SIGPIPE a printf and turn a published version into a spurious "not
# published".
r_version_published() {
    [ -n "$1" ] && command grep -qE -- "$(_r_upstream_pattern "$1")" <<<"$2"
}

# _r_upstream_pattern VERSION — the ERE both matchers share: an optional
# Debian epoch, then upstream VERSION with literal dots, then the `-` that
# starts the Debian revision.
_r_upstream_pattern() {
    printf '^([0-9]+:)?%s-' "${1//./\\.}"
}

# r_cran_version_for VERSION AVAILABLE — print the full Debian version in the
# newline-separated AVAILABLE list (rows from r_madison_versions) for upstream
# VERSION, the highest by `dpkg --compare-versions` — apt's own ordering, so
# epochs and letter/digit runs rank as apt ranks them (GNU `sort -V` puts
# 4.5.3-2 above 1:4.5.3-1). r.sh installs this exact version: an
# `=VERSION-*` glob lets apt pick Debian main's build whenever both origins
# carry the same upstream version, since e.g. 4.5.0-3 sorts above
# 4.5.0-1~trixiecran.0 (#1824). Fails (prints nothing) when VERSION is empty,
# not in AVAILABLE, or dpkg is unavailable to order the candidates.
r_cran_version_for() {
    [ -n "$1" ] || return 1
    command -v dpkg >/dev/null 2>&1 || return 1
    local v best=""
    while IFS= read -r v; do
        if [ -z "$best" ] || command dpkg --compare-versions "$v" gt "$best"; then
            best=$v
        fi
    done < <(command grep -E -- "$(_r_upstream_pattern "$1")" <<<"$2" || true)
    [ -n "$best" ] && printf '%s\n' "$best"
}

# r_version_listed VERSION AVAILABLE — succeed when the newline-separated
# AVAILABLE list (rows from r_madison_versions) holds exactly the full Debian
# VERSION as a whole line. r.sh installs r-base-dev and r-recommended at
# r-base-core's resolved version; they are built from the same r-base source,
# but a binNMU (`+b1` on arch:any r-base-core, not on arch:all r-base-dev)
# would leave one of them without that exact version, and apt_install would
# fail with an opaque error. Checking each package's own listing first makes
# that mismatch name the package (#1835). Fixed-string, whole-line match:
# 4.5.3-1~trixiecran.0 does not match 4.5.3-1~trixiecran.0+b1. Empty VERSION
# fails. A here-string, not a pipe, for the same pipefail reason as
# r_version_published.
r_version_listed() {
    [ -n "$1" ] && command grep -qxF -- "$1" <<<"$2"
}

# r_packages_all_cran CODENAME — read `dpkg-query -W -f='${db:Status-Abbrev}|
# ${Package}|${Version}\n'` on stdin and succeed only when every row whose
# package files are on disk carries CRAN's Debian revision suffix
# `~<CODENAME>cran.<N>`, e.g. 1.3-32-1~trixiecran.0. The suffix must END the
# version, optionally followed only by a binNMU `+b<N>`
# (1.3-32-1~trixiecran.0+b1): CRAN publishes no other form, so trailing text
# such as `~trixiecran.0+local1` (a local rebuild) or the marker appearing
# mid-version fails closed (#1854). That is any row whose second
# status letter (the actual state) is not `n` (not-installed) or `c`
# (config-files only) — so held (`hi`) and half-installed or unconfigured
# (`iH`, `iU`, `iF`) rows are checked, not skipped. Each offending row is
# printed as "<pkg> <version>".
# Debian main carries the same upstream versions of r-recommended's r-cran-*
# deps with a plain `-1` revision, which sorts above CRAN's `-1~trixiecran.0`,
# so without r.sh's apt origin pin they resolve from Debian main (#1834).
# Fails closed: no installed rows at all (dpkg-query failed or matched
# nothing) and an empty CODENAME, or one that is not plain lowercase letters,
# all fail, printing nothing. Installed `r-base-core` and `r-recommended`
# rows are also required. r.sh discards dpkg-query's exit status,
# because dpkg-query exits 1 whenever any one pattern matches nothing, so a
# partial listing of only CRAN rows would otherwise pass without the core
# package — or r-recommended, which pulls in the r-cran-* deps #1834 is
# about — ever being checked. When other installed rows are present but one
# of those rows is not, "<pkg> <not installed>" is printed for each missing
# one (#1853, #1891).
r_packages_all_cran() {
    [ -n "$1" ] || return 1
    # CODENAME is spliced into an awk regex: anything but plain lowercase
    # letters (every Debian codename) could widen the match, so fail closed.
    case "$1" in *[!a-z]*) return 1 ;; esac
    command awk -F'|' -v suffix="~${1}cran[.][0-9]+([+]b[0-9]+)?$" '
        substr($1, 2, 1) !~ /^[nc ]?$/ {
            seen++
            if ($2 == "r-base-core") core = 1
            if ($2 == "r-recommended") rec = 1
            if ($3 !~ suffix) {print $2 " " $3; bad++}
        }
        END {
            if (seen > 0 && !core) print "r-base-core <not installed>"
            if (seen > 0 && !rec) print "r-recommended <not installed>"
            exit (seen > 0 && core && rec && bad == 0) ? 0 : 1
        }'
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
