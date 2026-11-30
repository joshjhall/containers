#!/usr/bin/env bash
# Unit tests for lib/features/r.sh
# Content-based tests that verify the source script structure

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../../framework.sh"
init_test_framework
test_suite "r Feature Tests"

# Path to script under test
SOURCE_FILE="$PROJECT_ROOT/lib/features/r.sh"

# ============================================================================
# Script Structure Tests
# ============================================================================

test_script_exists_and_executable() {
    assert_file_exists "$SOURCE_FILE"
    [ -x "$SOURCE_FILE" ] &&
        assert_true 0 "r.sh is executable" ||
        assert_true 1 "r.sh should be executable"
}

test_uses_strict_mode() {
    assert_file_contains "$SOURCE_FILE" "set -euo pipefail" \
        "r.sh uses strict mode"
}

test_sources_feature_header() {
    assert_file_contains "$SOURCE_FILE" "source.*feature-header.sh" \
        "r.sh sources feature-header.sh"
}

test_log_feature_start() {
    assert_file_contains "$SOURCE_FILE" 'log_feature_start "R"' \
        "r.sh logs feature start with correct name"
}

# ============================================================================
# Utility Sourcing Tests
# ============================================================================

test_sources_apt_utils() {
    assert_file_contains "$SOURCE_FILE" "source.*apt-utils.sh" \
        "r.sh sources apt-utils.sh"
}

test_sources_retry_utils() {
    assert_file_contains "$SOURCE_FILE" "source.*retry-utils.sh" \
        "r.sh sources retry-utils.sh"
}

test_sources_version_validation() {
    assert_file_contains "$SOURCE_FILE" "source.*version-validation.sh" \
        "r.sh sources version-validation.sh"
}

test_sources_cache_utils() {
    assert_file_contains "$SOURCE_FILE" "source.*cache-utils.sh" \
        "r.sh sources cache-utils.sh"
}

# ============================================================================
# Version & Repository Tests
# ============================================================================

test_version_validation() {
    assert_file_contains "$SOURCE_FILE" "validate_r_version" \
        "r.sh validates R version format"
}

test_cran_repository_setup() {
    assert_file_contains "$SOURCE_FILE" "cloud.r-project.org" \
        "r.sh configures CRAN repository"
}

test_apt_packages() {
    assert_file_contains "$SOURCE_FILE" "r-base" \
        "r.sh installs r-base package"
    assert_file_contains "$SOURCE_FILE" "r-base-dev" \
        "r.sh installs r-base-dev package"
}

# ============================================================================
# Configuration Tests
# ============================================================================

test_cache_directory() {
    assert_file_contains "$SOURCE_FILE" "/cache/r" \
        "r.sh configures /cache/r directory"
    assert_file_contains "$SOURCE_FILE" "R_LIBS_USER" \
        "r.sh sets R_LIBS_USER"
}

test_bashrc_config() {
    assert_file_contains "$SOURCE_FILE" "40-r.sh" \
        "r.sh creates 40-r.sh bashrc config"
}

test_renviron_site_configuration() {
    assert_file_contains "$SOURCE_FILE" "Renviron.site" \
        "r.sh creates Renviron.site configuration"
}

test_rprofile_site_configuration() {
    assert_file_contains "$SOURCE_FILE" "Rprofile.site" \
        "r.sh creates Rprofile.site configuration"
}

# ============================================================================
# Posit Package Manager (PPM) Binary Repo Tests (#531)
# ============================================================================

test_ppm_repo_configured() {
    assert_file_contains "$SOURCE_FILE" "packagemanager.posit.co" \
        "r.sh configures the Posit Package Manager binary repo"
    assert_file_contains "$SOURCE_FILE" "__linux__" \
        "r.sh uses the PPM __linux__ binary path"
}

test_ppm_snapshot_pinned() {
    assert_file_contains "$SOURCE_FILE" 'R_PPM_SNAPSHOT="${R_PPM_SNAPSHOT:-' \
        "r.sh pins the PPM snapshot with an overridable default"
}

test_ppm_repo_in_renviron() {
    assert_file_contains "$SOURCE_FILE" 'R_PPM_REPO=${R_PPM_REPO}' \
        "r.sh writes R_PPM_REPO into Renviron.site"
}

# Rprofile.site is installed verbatim from lib/features/lib/r/Rprofile.site
RPROFILE_FILE="$PROJECT_ROOT/lib/features/lib/r/Rprofile.site"

test_rprofile_reads_ppm_repo() {
    assert_file_contains "$RPROFILE_FILE" "R_PPM_REPO" \
        "Rprofile.site reads R_PPM_REPO"
}

test_rprofile_sets_user_agent() {
    assert_file_contains "$RPROFILE_FILE" "HTTPUserAgent" \
        "Rprofile.site sets HTTPUserAgent so PPM serves binaries"
}

test_rprofile_cran_fallback() {
    assert_file_contains "$RPROFILE_FILE" "cloud.r-project.org" \
        "Rprofile.site falls back to CRAN when R_PPM_REPO is unset"
}

# ============================================================================
# Fail-closed CRAN checks (#1666, #1783)
# ============================================================================
# r.sh sources lib/features/lib/r/cran-checks.sh for its keyring, pin and
# installed-version guards. These tests call that shipped code with canned
# gpg / apt-cache / R output — no Docker, no network.

CHECKS_FILE="$PROJECT_ROOT/lib/features/lib/r/cran-checks.sh"

CRAN_FPR="95C0FAF38DB3CCAD0C080A7BDC78B2DDEABC47B7"
OTHER_FPR="0123456789ABCDEF0123456789ABCDEF01234567"
CRAN_SUB_FPR="AAAABBBBCCCCDDDDEEEEFFFF0000111122223333"

# One `gpg --show-keys --with-colons` key block: pub, its fpr, a uid, and a
# subkey whose fpr must NOT be read as a primary fingerprint.
_gpg_key_block() {
    printf 'pub:-:4096:1:%s:1445274240:::-:::scSC::::::23::0:\n' "${1: -16}"
    printf 'fpr:::::::::%s:\n' "$1"
    printf 'uid:-::::1445274240::0000000000000000000000000000000000000000::Test Key <test@example.org>::::::::::0:\n'
    printf 'sub:-:4096:1:%s:1445274240::::::e::::::23:\n' "${CRAN_SUB_FPR: -16}"
    printf 'fpr:::::::::%s:\n' "$CRAN_SUB_FPR"
}

# _keyring_verdict <colons-text> — "pass" or "fail" from the real helper
_keyring_verdict() {
    bash -c '
        source "$1"
        fprs=$(printf "%s" "$2" | r_primary_fingerprints)
        if r_keyring_holds_only "$3" "$fprs"; then echo pass; else echo fail; fi
    ' _ "$CHECKS_FILE" "$1" "$CRAN_FPR"
}

test_r_sh_sources_cran_checks() {
    assert_file_exists "$CHECKS_FILE"
    assert_file_contains "$SOURCE_FILE" \
        "source /tmp/build-scripts/features/lib/r/cran-checks.sh" \
        "r.sh sources the cran-checks helper"
    # Whole guard lines, so the OBSERVED value (second argument) is pinned
    # too — a constant or unassigned variable there would gate nothing
    assert_file_contains "$SOURCE_FILE" \
        '^if ! r_keyring_holds_only "\${R_CRAN_KEY_FINGERPRINT}" "\$_r_key_fingerprints"; then$' \
        "r.sh gates the keyring on r_keyring_holds_only over the parsed keyring"
    assert_file_contains "$SOURCE_FILE" \
        '^if ! r_version_published "\${R_VERSION}" "\$_r_available"; then$' \
        "r.sh gates the pin on r_version_published over the madison listing"
    assert_file_contains "$SOURCE_FILE" \
        '^if ! r_version_line_matches "\${R_VERSION}" "\$_r_version_line"; then$' \
        "r.sh gates the installed version on r_version_line_matches over R --version"
    # ...and each observed variable is assigned from its tool just before
    assert_file_contains "$SOURCE_FILE" \
        '^_r_key_fingerprints=\$(gpg --show-keys --with-colons "\${R_KEYRING}" 2>/dev/null |$' \
        "r.sh captures the keyring listing into _r_key_fingerprints"
    assert_file_contains "$SOURCE_FILE" \
        '^_r_available=\$(apt-cache madison r-base-core 2>/dev/null |$' \
        "r.sh captures the madison listing into _r_available"
    # The parsers too — otherwise an inline awk copy could drift while the
    # parser tests below keep passing against code the build no longer runs
    assert_file_contains "$SOURCE_FILE" '^    r_primary_fingerprints || true)$' \
        "r.sh parses the keyring through r_primary_fingerprints"
    assert_file_contains "$SOURCE_FILE" '^    r_madison_versions || true)$' \
        "r.sh parses madison output through r_madison_versions"
    assert_file_not_contains "$SOURCE_FILE" "awk -F:" \
        "r.sh has no inline gpg --with-colons awk parser"
    assert_file_not_contains "$SOURCE_FILE" "awk -F'|'" \
        "r.sh has no inline madison awk parser"
}

test_r_sh_installs_exact_cran_version() {
    # An `=${R_VERSION}-*` glob lets apt pick Debian main's higher-sorting
    # revision of the same upstream version (#1824): every R package must be
    # pinned to the exact CRAN version resolved from the filtered listing
    assert_file_contains "$SOURCE_FILE" \
        '^if ! _r_cran_version=\$(r_cran_version_for "\${R_VERSION}" "\$_r_available"); then$' \
        "r.sh resolves the exact CRAN version from the filtered madison listing"
    # ...behind its own fail-closed guard, so a resolver that ever disagrees
    # with r_version_published logs and exits 1 instead of installing `pkg=`
    local verdict
    verdict=$(command awk '
        /^if ! _r_cran_version=\$\(r_cran_version_for / {inblk = 1; next}
        inblk && /^[[:space:]]+exit 1$/ {found = 1}
        inblk && /^fi$/ {inblk = 0; blocks++; if (found) ok++; found = 0}
        END {print ((blocks == 1 && ok == 1) ? "ok" : "bad:" blocks "/" ok)}
    ' "$SOURCE_FILE")
    assert_equals "ok" "$verdict" \
        "r.sh exits 1 when the exact CRAN version cannot be resolved"
    local pkg
    for pkg in r-base-core r-base-dev r-recommended; do
        assert_file_contains "$SOURCE_FILE" \
            '^    '"$pkg"'="\${_r_cran_version}"\( \\\)\{0,1\}$' \
            "r.sh installs ${pkg} at the exact CRAN version"
    done
    assert_file_not_contains "$SOURCE_FILE" '=\${R_VERSION}-\*' \
        "r.sh installs no R package through an =\${R_VERSION}-* glob"
    assert_file_not_contains "$SOURCE_FILE" '="\${R_VERSION}-\*"' \
        "r.sh installs no R package through a quoted =\${R_VERSION}-* glob"
}

test_r_sh_guards_exit_nonzero() {
    # Each helper-gated block in r.sh must be a negated `if ! r_*` whose body
    # reaches `exit 1` before its `fi` — an inverted guard or a dropped exit
    # would let a wrong key / unpublished pin / wrong R ship (#1783 review).
    local fn verdict
    for fn in r_keyring_holds_only r_version_published r_version_line_matches; do
        verdict=$(command awk -v fn="$fn" '
            $0 ~ "^if ! " fn " " && $0 ~ /; then$/ {inblk = 1; next}
            inblk && /^[[:space:]]+exit 1$/ {found = 1}
            inblk && /^fi$/ {inblk = 0; blocks++; if (found) ok++; found = 0}
            END {print ((blocks == 1 && ok == 1) ? "ok" : "bad:" blocks "/" ok)}
        ' "$SOURCE_FILE")
        assert_equals "ok" "$verdict" \
            "r.sh fails closed on ${fn}: one 'if ! ${fn} ...; then ... exit 1 ... fi' block"
    done
    # The R --version capture itself: a failing R must exit 1, not fall through
    verdict=$(command awk '
        /^_r_version_line=\$\(\/usr\/local\/bin\/R --version 2>&1\) \|\| \{$/ {inblk = 1; next}
        inblk && /^[[:space:]]+exit 1$/ {found = 1}
        inblk && /^\}$/ {inblk = 0; blocks++; if (found) ok++; found = 0}
        END {print ((blocks == 1 && ok == 1) ? "ok" : "bad:" blocks "/" ok)}
    ' "$SOURCE_FILE")
    assert_equals "ok" "$verdict" \
        "r.sh exits 1 when R --version itself fails"
}

test_r_sh_cran_key_fingerprint() {
    # The tests' CRAN_FPR must be the fingerprint r.sh actually pins
    local pinned
    pinned=$(command sed -n 's/^R_CRAN_KEY_FINGERPRINT="\([0-9A-F ]*\)"$/\1/p' "$SOURCE_FILE")
    assert_equals "$CRAN_FPR" "${pinned// /}" \
        "r.sh pins the CRAN key fingerprint the tests use"
}

test_keyring_correct_key_passes() {
    assert_equals "pass" "$(_keyring_verdict "$(_gpg_key_block "$CRAN_FPR")")" \
        "keyring holding only the CRAN key (plus its subkey) passes"
}

test_keyring_wrong_key_fails() {
    assert_equals "fail" "$(_keyring_verdict "$(_gpg_key_block "$OTHER_FPR")")" \
        "keyring holding a different key fails"
}

test_keyring_extra_key_fails() {
    local both
    both="$(_gpg_key_block "$CRAN_FPR")"$'\n'"$(_gpg_key_block "$OTHER_FPR")"
    assert_equals "fail" "$(_keyring_verdict "$both")" \
        "keyring holding the CRAN key plus an extra key fails"
    both="$(_gpg_key_block "$OTHER_FPR")"$'\n'"$(_gpg_key_block "$CRAN_FPR")"
    assert_equals "fail" "$(_keyring_verdict "$both")" \
        "keyring holding an extra key before the CRAN key fails"
}

test_keyring_duplicate_key_fails() {
    local twice
    twice="$(_gpg_key_block "$CRAN_FPR")"$'\n'"$(_gpg_key_block "$CRAN_FPR")"
    assert_equals "fail" "$(_keyring_verdict "$twice")" \
        "keyring listing the CRAN key twice is not 'exactly one key'"
}

test_keyring_empty_fails() {
    assert_equals "fail" "$(_keyring_verdict "")" \
        "empty keyring fails"
}

test_keyring_subkey_only_fails() {
    # The CRAN fingerprint appearing only as a SUBKEY is not the primary key
    local block
    block=$(printf 'pub:-:4096:1:%s:1:::-:::scSC:\nfpr:::::::::%s:\nsub:-:4096:1:%s:1::::::e:\nfpr:::::::::%s:\n' \
        "${OTHER_FPR: -16}" "$OTHER_FPR" "${CRAN_FPR: -16}" "$CRAN_FPR")
    assert_equals "fail" "$(_keyring_verdict "$block")" \
        "CRAN fingerprint as a subkey of another primary key fails"
}

test_keyring_fpr_not_directly_after_pub_fails() {
    # A pub with no fpr of its own must not adopt a later subkey's fpr
    local block
    block=$(printf 'pub:-:4096:1:%s:1:::-:::scSC:\nsub:-:4096:1:%s:1::::::e:\nfpr:::::::::%s:\n' \
        "${CRAN_FPR: -16}" "${CRAN_FPR: -16}" "$CRAN_FPR")
    assert_equals "fail" "$(_keyring_verdict "$block")" \
        "fpr after a sub (not directly after pub) is not a primary fingerprint"
}

test_empty_expected_never_matches() {
    # An unset fingerprint/version must not make an empty result "match"
    local got
    got=$(bash -c '
        source "$1"
        r_keyring_holds_only "" "" && echo keyring-matched
        r_version_published "" "-1" && echo pin-matched
        r_version_line_matches "" "R version  x" && echo line-matched
        echo done
    ' _ "$CHECKS_FILE")
    assert_equals "done" "$got" \
        "empty expected fingerprint/version never passes a guard"
}

# Canned `apt-cache madison r-base-core` output for trixie-cran40
MADISON_TRIXIE=" r-base-core | 4.5.3-1~trixiecran.0 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages
 r-base-core | 4.5.2-1~trixiecran.0 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages
 r-base-core |    4.5.0-3 | http://deb.debian.org/debian trixie/main amd64 Packages"

# _pin_verdict <version> <madison-text> — "pass" or "fail" from the real helper
_pin_verdict() {
    bash -c '
        source "$1"
        avail=$(printf "%s\n" "$3" | r_madison_versions)
        if r_version_published "$2" "$avail"; then echo pass; else echo fail; fi
    ' _ "$CHECKS_FILE" "$1" "$2"
}

test_madison_versions_parse() {
    # Blank and pipe-less notice lines must not leak through as empty versions
    local got
    got=$(bash -c 'source "$1"; printf "%s\n" "$2" | r_madison_versions' \
        _ "$CHECKS_FILE" $'N: Unable to locate package r-base-core\n\n'"$MADISON_TRIXIE")
    assert_equals $'4.5.3-1~trixiecran.0\n4.5.2-1~trixiecran.0' "$got" \
        "r_madison_versions extracts the space-stripped version column of CRAN rows only"
}

test_madison_versions_drops_non_cran_suites() {
    # Only a `<codename>-cran<N>/` SUITE token counts: not Debian main or
    # backports, not "cran" in a host name, not "-cran<N>/" in a mirror's URL
    # path, not "-cran" in the version column
    local listing got
    listing=" r-base-core | 4.4.1-1 | http://deb.debian.org/debian trixie-backports/main amd64 Packages
 r-base-core | 4.4.2-1 | https://cran.example.org/debian trixie/main amd64 Packages
 r-base-core | 4.4.3-1~x-cran40/ | http://deb.debian.org/debian trixie/main amd64 Packages
 r-base-core | 4.4.4-1 | http://mirror.example.org/debian-cran40/ trixie/main amd64 Packages
 r-base-core | 4.5.3-1~trixiecran.0 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages
 r-base-core | 4.5.3-1~bookwormcran.0 | https://cloud.r-project.org/bin/linux/debian bookworm-cran40/ Packages"
    got=$(bash -c 'source "$1"; printf "%s\n" "$2" | r_madison_versions' \
        _ "$CHECKS_FILE" "$listing")
    # bookworm too: the filter must not be tied to one supported codename
    assert_equals $'4.5.3-1~trixiecran.0\n4.5.3-1~bookwormcran.0' "$got" \
        "only the trixie-cran40 and bookworm-cran40 rows survive the origin filter"
}

test_pin_present_passes() {
    assert_equals "pass" "$(_pin_verdict 4.5.3 "$MADISON_TRIXIE")" \
        "4.5.3 is published as 4.5.3-1~trixiecran.0"
}

test_pin_absent_fails() {
    assert_equals "fail" "$(_pin_verdict 4.6.2 "$MADISON_TRIXIE")" \
        "4.6.2 is not published for trixie"
}

test_pin_near_miss_fails() {
    local near=" r-base-core | 4.5.30-1~trixiecran.0 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages
 r-base-core | 4.5.3.1-1 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages
 r-base-core | 4x5x3-1 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages
 r-base-core | 14.5.3-1 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages"
    assert_equals "fail" "$(_pin_verdict 4.5.3 "$near")" \
        "4.5.3 matches none of 4.5.30-1, 4.5.3.1-1, 4x5x3-1, 14.5.3-1"
}

test_pin_published_under_pipefail() {
    # r.sh runs the helper under `set -euo pipefail`; a large listing with the
    # match on the first line must still read as published (no SIGPIPE 141)
    local got
    got=$(bash -c '
        set -euo pipefail
        source "$1"
        avail=$(printf "4.5.3-1~trixiecran.0\n"; for ((i = 1; i <= 20000; i++)); do printf "9.9.%s-1\n" "$i"; done)
        if r_version_published 4.5.3 "$avail"; then echo pass; else echo fail; fi
    ' _ "$CHECKS_FILE")
    assert_equals "pass" "$got" \
        "published pin on the first of 20000 lines passes under pipefail"
}

test_pin_debian_main_only_fails() {
    # MADISON_TRIXIE lists 4.5.0-3 from trixie/main only — Debian's own build,
    # which the #1666 fail-closed policy forbids installing (#1824)
    assert_equals "fail" "$(_pin_verdict 4.5.0 "$MADISON_TRIXIE")" \
        "4.5.0 published only by Debian main fails the CRAN pin check"
}

# _cran_version <version> <madison-text> — the exact version r.sh would install,
# or "fail" when the helper fails
_cran_version() {
    bash -c '
        set -euo pipefail
        source "$1"
        avail=$(printf "%s\n" "$3" | r_madison_versions)
        r_cran_version_for "$2" "$avail" || echo fail
    ' _ "$CHECKS_FILE" "$1" "$2"
}

test_cran_version_prefers_cran_over_debian_main() {
    # Both origins carry upstream 4.5.0; Debian's 4.5.0-3 sorts higher, so an
    # `=4.5.0-*` glob would install it. The exact CRAN version must win.
    local both="$MADISON_TRIXIE
 r-base-core | 4.5.0-1~trixiecran.0 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages"
    assert_equals "4.5.0-1~trixiecran.0" "$(_cran_version 4.5.0 "$both")" \
        "4.5.0 resolves to CRAN's 4.5.0-1~trixiecran.0, not Debian's 4.5.0-3"
    assert_equals "4.5.3-1~trixiecran.0" "$(_cran_version 4.5.3 "$MADISON_TRIXIE")" \
        "4.5.3 resolves to 4.5.3-1~trixiecran.0"
}

test_cran_version_highest_revision() {
    # Neither order may decide the answer: madison lists highest first, so a
    # dropped `sort -V` would pick the first line in one order and the last in
    # the other. -10 vs -9 also defeats a plain lexical sort.
    local r9=" r-base-core | 4.5.3-9~trixiecran.0 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages"
    local r10=" r-base-core | 4.5.3-10~trixiecran.0 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages"
    local r30=" r-base-core | 4.5.30-1~trixiecran.0 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages"
    assert_equals "4.5.3-10~trixiecran.0" "$(_cran_version 4.5.3 "$r30"$'\n'"$r10"$'\n'"$r9")" \
        "highest revision 4.5.3-10 chosen from a highest-first listing; 4.5.30 never matches"
    assert_equals "4.5.3-10~trixiecran.0" "$(_cran_version 4.5.3 "$r9"$'\n'"$r10"$'\n'"$r30")" \
        "highest revision 4.5.3-10 chosen from a lowest-first listing"
}

test_cran_version_near_miss() {
    # Same anchor and literal-dot rules as r_version_published: 14.5.3-1 sorts
    # above 4.5.3-1, so a lost `^` anchor would install the wrong R
    local near=" r-base-core | 14.5.3-1~trixiecran.0 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages
 r-base-core | 4x5x3-1~trixiecran.0 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages
 r-base-core | 4.5.3.1-1~trixiecran.0 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages"
    assert_equals "fail" "$(_cran_version 4.5.3 "$near")" \
        "4.5.3 resolves to none of 14.5.3-1, 4x5x3-1, 4.5.3.1-1"
    assert_equals "4.5.3-1~trixiecran.0" "$(_cran_version 4.5.3 "$near
 r-base-core | 4.5.3-1~trixiecran.0 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages")" \
        "with near misses present, 4.5.3 resolves to exactly 4.5.3-1~trixiecran.0"
}

test_cran_version_absent_fails() {
    assert_equals "fail" "$(_cran_version 4.5.0 "$MADISON_TRIXIE")" \
        "Debian-main-only 4.5.0 resolves to no CRAN version"
    assert_equals "fail" "$(_cran_version 4.6.2 "$MADISON_TRIXIE")" \
        "unpublished 4.6.2 resolves to no CRAN version"
    assert_equals "fail" "$(_cran_version "" "$MADISON_TRIXIE")" \
        "empty version resolves to no CRAN version"
}

test_pin_empty_madison_fails() {
    assert_equals "fail" "$(_pin_verdict 4.5.3 "")" \
        "nothing published (empty madison) fails"
}

# _version_line_verdict <version> <line>
_version_line_verdict() {
    bash -c '
        source "$1"
        if r_version_line_matches "$2" "$3"; then echo pass; else echo fail; fi
    ' _ "$CHECKS_FILE" "$1" "$2"
}

test_installed_version_line() {
    assert_equals "pass" \
        "$(_version_line_verdict 4.5.3 'R version 4.5.3 (2026-03-11) -- "Reassured Reassurer"')" \
        "R --version reporting 4.5.3 matches the 4.5.3 pin"
    assert_equals "fail" \
        "$(_version_line_verdict 4.6.2 'R version 4.5.3 (2026-03-11) -- "Reassured Reassurer"')" \
        "R 4.5.3 does not satisfy a 4.6.2 pin"
    assert_equals "fail" \
        "$(_version_line_verdict 4.5.3 'R version 4.5.30 (2027-01-01) -- "Future"')" \
        "R 4.5.30 does not satisfy a 4.5.3 pin"
    assert_equals "fail" "$(_version_line_verdict 4.5.3 '')" \
        "empty R --version output fails"
}

run_test test_script_exists_and_executable "Script exists and is executable"
run_test test_uses_strict_mode "Uses set -euo pipefail"
run_test test_sources_feature_header "Sources feature-header.sh"
run_test test_log_feature_start "Logs feature start with correct name"
run_test test_sources_apt_utils "Sources apt-utils.sh"
run_test test_sources_retry_utils "Sources retry-utils.sh"
run_test test_sources_version_validation "Sources version-validation.sh"
run_test test_sources_cache_utils "Sources cache-utils.sh"
run_test test_version_validation "Version validation (validate_r_version)"
run_test test_cran_repository_setup "CRAN repository setup"
run_test test_apt_packages "APT packages (r-base, r-base-dev)"
run_test test_cache_directory "Cache directory (/cache/r, R_LIBS_USER)"
run_test test_bashrc_config "Bashrc config (40-r.sh)"
run_test test_renviron_site_configuration "Renviron.site configuration"
run_test test_rprofile_site_configuration "Rprofile.site configuration"
run_test test_ppm_repo_configured "PPM binary repo configured"
run_test test_ppm_snapshot_pinned "PPM snapshot pinned (overridable)"
run_test test_ppm_repo_in_renviron "R_PPM_REPO written into Renviron.site"
run_test test_rprofile_reads_ppm_repo "Rprofile.site reads R_PPM_REPO"
run_test test_rprofile_sets_user_agent "Rprofile.site sets HTTPUserAgent"
run_test test_rprofile_cran_fallback "Rprofile.site CRAN fallback"

run_test test_r_sh_sources_cran_checks "r.sh sources and calls the cran-checks helper"
run_test test_r_sh_guards_exit_nonzero "r.sh guard blocks exit 1 on a failed check"
run_test test_r_sh_installs_exact_cran_version "r.sh installs the exact CRAN version, no glob"
run_test test_r_sh_cran_key_fingerprint "Test fixture fingerprint matches r.sh pin"
run_test test_keyring_correct_key_passes "Keyring: exactly the CRAN key passes"
run_test test_keyring_wrong_key_fails "Keyring: wrong key fails"
run_test test_keyring_extra_key_fails "Keyring: CRAN key plus extra key fails"
run_test test_keyring_duplicate_key_fails "Keyring: CRAN key listed twice fails"
run_test test_keyring_empty_fails "Keyring: empty keyring fails"
run_test test_keyring_subkey_only_fails "Keyring: CRAN fingerprint as subkey only fails"
run_test test_keyring_fpr_not_directly_after_pub_fails "Keyring: fpr not directly after pub is ignored"
run_test test_empty_expected_never_matches "Empty expected value never passes a guard"
run_test test_madison_versions_parse "Madison: version column parse"
run_test test_madison_versions_drops_non_cran_suites "Madison: non-CRAN suites dropped"
run_test test_pin_present_passes "Pin: 4.5.3 published passes"
run_test test_pin_absent_fails "Pin: 4.6.2 unpublished fails"
run_test test_pin_near_miss_fails "Pin: near-miss versions do not match 4.5.3"
run_test test_pin_published_under_pipefail "Pin: published version passes under pipefail"
run_test test_pin_empty_madison_fails "Pin: empty madison fails"
run_test test_pin_debian_main_only_fails "Pin: Debian-main-only 4.5.0 fails"
run_test test_cran_version_prefers_cran_over_debian_main "CRAN version: CRAN wins over Debian main"
run_test test_cran_version_highest_revision "CRAN version: highest revision chosen"
run_test test_cran_version_near_miss "CRAN version: near-miss versions do not match 4.5.3"
run_test test_cran_version_absent_fails "CRAN version: absent version fails"
run_test test_installed_version_line "Installed R --version line matches pin"

generate_report
