#!/usr/bin/env bash
# Unit tests for lib/features/lib/r/cran-checks.sh
# Calls the shipped helper functions r.sh sources for its keyring, pin,
# per-package version, installed-version and CRAN-origin guards, with canned
# gpg / apt-cache / dpkg-query / R output — no Docker, no network. How r.sh
# wires and gates on these helpers is tested in r.sh.

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../../framework.sh"
init_test_framework
test_suite "r cran-checks Helper Tests"

# Helper under test, and the feature script whose pinned key the fixtures match
CHECKS_FILE="$PROJECT_ROOT/lib/features/lib/r/cran-checks.sh"
SOURCE_FILE="$PROJECT_ROOT/lib/features/r.sh"

# ============================================================================
# Keyring (#1666)
# ============================================================================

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

# The source r.sh configures for trixie; the helpers filter madison to it
CRAN_URL="https://cloud.r-project.org/bin/linux/debian"
TRIXIE_SUITE="trixie-cran40/"

# Canned `apt-cache madison r-base-core` output for trixie-cran40
MADISON_TRIXIE=" r-base-core | 4.5.3-1~trixiecran.0 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages
 r-base-core | 4.5.2-1~trixiecran.0 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages
 r-base-core |    4.5.0-3 | http://deb.debian.org/debian trixie/main amd64 Packages"

# _pin_verdict <version> <madison-text> — "pass" or "fail" from the real helper
_pin_verdict() {
    bash -c '
        source "$1"
        avail=$(printf "%s\n" "$3" | r_madison_versions "$4" "$5")
        if r_version_published "$2" "$avail"; then echo pass; else echo fail; fi
    ' _ "$CHECKS_FILE" "$1" "$2" "$TRIXIE_SUITE" "$CRAN_URL"
}

# _madison <suite> <url> <madison-text> — r_madison_versions output
_madison() {
    bash -c 'source "$1"; printf "%s\n" "$4" | r_madison_versions "$2" "$3"' \
        _ "$CHECKS_FILE" "$1" "$2" "$3"
}

test_madison_versions_parse() {
    # Blank and pipe-less notice lines must not leak through as empty versions
    local got
    got=$(_madison "$TRIXIE_SUITE" "$CRAN_URL" \
        $'N: Unable to locate package r-base-core\n\n'"$MADISON_TRIXIE")
    assert_equals $'4.5.3-1~trixiecran.0\n4.5.2-1~trixiecran.0' "$got" \
        "r_madison_versions extracts the space-stripped version column of CRAN rows only"
}

test_madison_versions_only_configured_source() {
    # Only the configured URL + suite counts: not Debian main or backports, not
    # another codename's CRAN suite, not a third-party repo reusing CRAN's suite
    # name, not "-cran<N>/" in a mirror's URL path, not "-cran" in the version
    local listing
    listing=" r-base-core | 4.4.1-1 | http://deb.debian.org/debian trixie-backports/main amd64 Packages
 r-base-core | 4.4.2-1 | https://cran.example.org/debian trixie/main amd64 Packages
 r-base-core | 4.4.3-1~x-cran40/ | http://deb.debian.org/debian trixie/main amd64 Packages
 r-base-core | 4.4.4-1 | http://mirror.example.org/debian-cran40/ trixie/main amd64 Packages
 r-base-core | 4.4.5-1~trixiecran.0 | https://r.example.org/bin/linux/debian trixie-cran40/ Packages
 r-base-core | 4.5.3-1~trixiecran.0 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages
 r-base-core | 4.5.3-1~bookwormcran.0 | https://cloud.r-project.org/bin/linux/debian bookworm-cran40/ Packages
 r-base-core | 4.4.6-1~trixiecran.0 | https://cloud.r-project.org/bin/linux/debian trixie-cran35/ Packages"
    assert_equals "4.5.3-1~trixiecran.0" "$(_madison "$TRIXIE_SUITE" "$CRAN_URL" "$listing")" \
        "trixie: only the cloud.r-project.org trixie-cran40 row survives"
    # bookworm too: the same helper serves both supported codenames
    assert_equals "4.5.3-1~bookwormcran.0" "$(_madison "bookworm-cran40/" "$CRAN_URL" "$listing")" \
        "bookworm: only the cloud.r-project.org bookworm-cran40 row survives"
}

test_madison_versions_empty_source_drops_all() {
    # No configured suite or URL must mean nothing is published, never "any"
    assert_equals "" "$(_madison "" "$CRAN_URL" "$MADISON_TRIXIE")" \
        "empty suite filters out every row"
    assert_equals "" "$(_madison "$TRIXIE_SUITE" "" "$MADISON_TRIXIE")" \
        "empty repository URL filters out every row"
}

test_pin_epoch_published() {
    # An epoch does not change the upstream version: 1:4.5.3-1 IS 4.5.3
    local epoch=" r-base-core | 1:4.5.3-1~trixiecran.0 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages"
    local epoch_near=" r-base-core | 1:14.5.3-1~trixiecran.0 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages"
    assert_equals "pass" "$(_pin_verdict 4.5.3 "$epoch")" \
        "1:4.5.3-1~trixiecran.0 publishes 4.5.3"
    assert_equals "fail" "$(_pin_verdict 4.5.3 "$epoch_near")" \
        "1:14.5.3-1~trixiecran.0 does not publish 4.5.3"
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
        avail=$(printf "%s\n" "$3" | r_madison_versions "$4" "$5")
        r_cran_version_for "$2" "$avail" || echo fail
    ' _ "$CHECKS_FILE" "$1" "$2" "$TRIXIE_SUITE" "$CRAN_URL"
}

# _require_dpkg — return 0 when dpkg is on PATH. Otherwise record a verdict
# and return 1 so the caller can `|| return 0`: SKIP on a dev host without dpkg
# (e.g. macOS), but FAIL under CI, where a skip would silently drop the
# dpkg-ordering guard these tests exist for (#1840).
_require_dpkg() {
    command -v dpkg >/dev/null 2>&1 && return 0
    if [ "${CI:-}" = "true" ]; then
        fail_test "dpkg not available under CI: the dpkg-ordering tests cannot run"
    else
        skip_test "dpkg not available"
    fi
    return 1
}

test_require_dpkg_verdicts() {
    # The guard itself, with dpkg hidden behind an empty PATH. Each case runs
    # in a subshell so its skip/fail verdict never reaches this test's counters.
    local empty out
    empty=$(command mktemp -d)
    out=$(
        PATH="$empty" CI=true TEST_STATUS=""
        _require_dpkg >/dev/null
        printf 'rc=%s status=%s' "$?" "$TEST_STATUS"
    )
    assert_equals "rc=1 status=failed" "$out" "no dpkg under CI=true: FAIL, not a silent skip"
    out=$(
        PATH="$empty" CI="" TEST_STATUS=""
        _require_dpkg >/dev/null
        printf 'rc=%s status=%s' "$?" "$TEST_STATUS"
    )
    assert_equals "rc=1 status=skipped" "$out" "no dpkg outside CI: SKIP"
    command rm -rf "$empty"
    if command -v dpkg >/dev/null 2>&1; then
        out=$(
            CI=true TEST_STATUS=""
            _require_dpkg >/dev/null
            printf 'rc=%s status=%s' "$?" "$TEST_STATUS"
        )
        assert_equals "rc=0 status=" "$out" "dpkg present: no verdict recorded, test proceeds"
    fi
}

test_cran_version_prefers_cran_over_debian_main() {
    _require_dpkg || return 0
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
    _require_dpkg || return 0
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
    _require_dpkg || return 0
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

test_cran_version_dpkg_ordering() {
    _require_dpkg || return 0
    # apt ranks with dpkg rules, and so must the helper. These are pairs where
    # GNU `sort -V` disagrees with dpkg: an epoch outranks any epoch-less
    # revision, and a letter outranks a digit after `~trixiecran.`
    local row=" r-base-core | %s | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages"
    local epoch plain letter digit
    # shellcheck disable=SC2059
    {
        epoch=$(printf "$row" "1:4.5.3-1~trixiecran.0")
        plain=$(printf "$row" "4.5.3-2~trixiecran.0")
        letter=$(printf "$row" "4.5.3-1~trixiecran.a")
        digit=$(printf "$row" "4.5.3-1~trixiecran.0")
    }
    assert_equals "1:4.5.3-1~trixiecran.0" "$(_cran_version 4.5.3 "$plain"$'\n'"$epoch")" \
        "epoch 1:4.5.3-1 outranks 4.5.3-2 (sort -V picks 4.5.3-2)"
    assert_equals "1:4.5.3-1~trixiecran.0" "$(_cran_version 4.5.3 "$epoch"$'\n'"$plain")" \
        "epoch wins in either listing order"
    assert_equals "4.5.3-1~trixiecran.a" "$(_cran_version 4.5.3 "$digit"$'\n'"$letter")" \
        "~trixiecran.a outranks ~trixiecran.0 (sort -V picks .0)"
    assert_equals "4.5.3-1~trixiecran.a" "$(_cran_version 4.5.3 "$letter"$'\n'"$digit")" \
        "letter revision wins in either listing order"
}

test_cran_version_without_dpkg_fails() {
    # No dpkg means no apt-faithful ordering: fail closed rather than guess
    local bin got
    bin=$(command mktemp -d)
    command ln -s "$(command -v grep)" "$bin/grep"
    # BASH_ENV unset: an /etc/bash_env would rebuild PATH and re-find dpkg
    got=$(BASH_ENV='' PATH="$bin" /bin/bash -c '
        source "$1"
        r_cran_version_for 4.5.3 "4.5.3-1~trixiecran.0" || echo fail
    ' _ "$CHECKS_FILE")
    command rm -rf "$bin"
    assert_equals "fail" "$got" \
        "r_cran_version_for fails closed when dpkg is not on PATH"
}

test_cran_version_absent_fails() {
    # Without dpkg r_cran_version_for fails closed, so "fail" would pass
    # for the wrong reason
    _require_dpkg || return 0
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

# ============================================================================
# r-base-dev / r-recommended at r-base-core's exact version (#1835)
# ============================================================================
# r.sh installs all three at the version resolved from r-base-core's listing.
# A binNMU on r-base-core alone would leave the others without that version;
# r.sh checks each package's own CRAN listing first so the build error names it.

# _listed_verdict <deb-version> <madison-text> — "pass" or "fail" from the
# real helpers, the listing filtered exactly as r.sh filters it
_listed_verdict() {
    bash -c '
        set -euo pipefail
        source "$1"
        avail=$(printf "%s\n" "$3" | r_madison_versions "$4" "$5")
        if r_version_listed "$2" "$avail"; then echo pass; else echo fail; fi
    ' _ "$CHECKS_FILE" "$1" "$2" "$TRIXIE_SUITE" "$CRAN_URL"
}

# Shared with r.sh, whose per-package loop tests also read it
MADISON_DEV_TRIXIE=" r-base-dev | 4.5.3-1~trixiecran.0 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages
 r-base-dev | 4.5.2-1~trixiecran.0 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages
 r-base-dev |    4.5.0-3 | http://deb.debian.org/debian trixie/main amd64 Packages"

test_version_listed_matching_passes() {
    assert_equals "pass" "$(_listed_verdict 4.5.3-1~trixiecran.0 "$MADISON_DEV_TRIXIE")" \
        "r-base-dev listing holds r-base-core's 4.5.3-1~trixiecran.0"
}

test_version_listed_binnmu_mismatch_fails() {
    _require_dpkg || return 0
    # The #1835 scenario end to end: r-base-core carries a +b1 binNMU that
    # r_cran_version_for picks; arch:all r-base-dev has only the plain build
    local core resolved
    core="$MADISON_TRIXIE
 r-base-core | 4.5.3-1~trixiecran.0+b1 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages"
    resolved=$(_cran_version 4.5.3 "$core")
    assert_equals "4.5.3-1~trixiecran.0+b1" "$resolved" \
        "r-base-core resolves to its binNMU 4.5.3-1~trixiecran.0+b1"
    assert_equals "fail" "$(_listed_verdict "$resolved" "$MADISON_DEV_TRIXIE")" \
        "r-base-dev without the +b1 build fails the per-package check"
    # ...and the reverse: a binNMU on the other package only is no match either
    assert_equals "fail" "$(_listed_verdict 4.5.3-1~trixiecran.0 \
        " r-recommended | 4.5.3-1~trixiecran.0+b1 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages")" \
        "r-recommended carrying only +b1 does not list the plain version"
}

test_version_listed_whole_line_only() {
    # Fixed-string, whole-line: no prefix, suffix or regex-dot matches
    local near=" r-base-dev | 4.5.3-1~trixiecran.01 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages
 r-base-dev | 14.5.3-1~trixiecran.0 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages
 r-base-dev | 4x5x3-1~trixiecran.0 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages"
    assert_equals "fail" "$(_listed_verdict 4.5.3-1~trixiecran.0 "$near")" \
        "4.5.3-1~trixiecran.0 matches none of ~trixiecran.01, 14.5.3-1, 4x5x3-1"
}

test_version_listed_other_origin_fails() {
    # Only the configured CRAN source counts — Debian main's 4.5.0-3 is not
    # a CRAN r-base-dev at that version
    assert_equals "fail" "$(_listed_verdict 4.5.0-3 "$MADISON_DEV_TRIXIE")" \
        "a version listed only by Debian main fails"
    assert_equals "fail" "$(_listed_verdict 4.5.3-1~trixiecran.0 \
        " r-base-dev | 4.5.3-1~trixiecran.0 | https://cloud.r-project.org/bin/linux/debian bookworm-cran40/ Packages")" \
        "the same version under another codename's suite fails"
}

test_version_listed_empty_fails() {
    assert_equals "fail" "$(_listed_verdict 4.5.3-1~trixiecran.0 "")" \
        "empty package listing fails"
    assert_equals "fail" "$(_listed_verdict "" "$MADISON_DEV_TRIXIE")" \
        "empty resolved version fails"
    # An empty VERSION against a listing with a blank line must not match it
    local got
    got=$(bash -c 'source "$1"; r_version_listed "" $'"'"'a\n\nb'"'"' && echo pass || echo fail' _ "$CHECKS_FILE")
    assert_equals "fail" "$got" "empty version never matches a blank line"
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

# ============================================================================
# CRAN origin for r-recommended's r-cran-* deps (#1834)
# ============================================================================
# Debian main carries several r-cran-* packages at the same upstream version
# with a plain `-1` revision, which sorts above CRAN's `-1~trixiecran.0`. r.sh
# pins the CRAN origin and asserts every installed R package is a CRAN build.

# _all_cran <codename> <dpkg-query rows> — "pass", or "fail" then ":" and the
# offenders the helper printed. _all_cran_verdict keeps only pass/fail.
_all_cran() {
    bash -c '
        source "$1"
        if out=$(printf "%s" "$3" | r_packages_all_cran "$2"); then
            echo pass
        else
            echo "fail${out:+:$out}"
        fi
    ' _ "$CHECKS_FILE" "$1" "$2"
}

_all_cran_verdict() {
    local out
    out=$(_all_cran "$1" "$2")
    printf '%s' "${out%%:*}"
}

# Shared with r.sh, whose origin-guard block tests also read it
DPKG_ALL_CRAN='ii |r-base-core|4.5.3-1~trixiecran.0
ii |r-base-dev|4.5.3-1~trixiecran.0
ii |r-recommended|4.5.3-1~trixiecran.0
ii |r-cran-boot|1.3-32-1~trixiecran.0
ii |r-cran-mass|7.3-65-1~trixiecran.0'

test_all_cran_passes() {
    assert_equals "pass" "$(_all_cran trixie "$DPKG_ALL_CRAN")" \
        "all-CRAN trixie packages pass"
}

test_all_cran_debian_main_row_fails() {
    local mixed="$DPKG_ALL_CRAN
ii |r-cran-class|7.3-23-1
ii |r-cran-nlme|3.1.168-1"
    assert_equals "fail:r-cran-class 7.3-23-1
r-cran-nlme 3.1.168-1" "$(_all_cran trixie "$mixed")" \
        "Debian main r-cran-* builds fail and are named"
}

test_all_cran_wrong_codename_fails() {
    assert_equals "fail" "$(_all_cran_verdict bookworm "$DPKG_ALL_CRAN")" \
        "trixie CRAN builds do not satisfy a bookworm check"
    assert_equals "pass" \
        "$(_all_cran bookworm 'ii |r-base-core|4.5.3-1~bookwormcran.0
ii |r-recommended|4.5.3-1~bookwormcran.0
ii |r-cran-mass|7.3-65-1~bookwormcran.0')" \
        "bookworm CRAN builds pass a bookworm check"
}

test_all_cran_ignores_not_installed() {
    # dpkg-query -W also lists packages dpkg merely knows of (e.g. `un`, `rc`)
    local rows="$DPKG_ALL_CRAN
un |r-base-html|
rc |r-cran-class|7.3-23-1"
    assert_equals "pass" "$(_all_cran trixie "$rows")" \
        "rows that are not installed (un/rc) are ignored"
}

test_all_cran_checks_held_and_half_installed() {
    # Only the actual-state letter decides whether a row is checked: a held
    # (`hi`) or half-installed / unconfigured (`iH`, `iU`, `iF`) Debian main
    # build is on disk and must fail, not be skipped
    local state
    for state in 'hi' 'iH' 'iU' 'iF'; do
        assert_equals "fail:r-cran-class 7.3-23-1" \
            "$(_all_cran trixie "$DPKG_ALL_CRAN
${state} |r-cran-class|7.3-23-1")" \
            "a ${state} Debian main row fails"
    done
    assert_equals "pass" \
        "$(_all_cran trixie 'ii |r-base-core|4.5.3-1~trixiecran.0
ii |r-recommended|4.5.3-1~trixiecran.0
hi |r-cran-mass|7.3-65-1~trixiecran.0')" \
        "a held CRAN build passes"
}

test_all_cran_empty_fails() {
    assert_equals "fail" "$(_all_cran trixie '')" \
        "no installed R packages fails closed"
    assert_equals "fail" "$(_all_cran trixie 'un |r-base-core|')" \
        "only not-installed rows fails closed"
    # The full output, not just the verdict: an early return prints nothing,
    # while a dropped guard would run awk with suffix "~cran." and list rows
    assert_equals "fail" "$(_all_cran '' "$DPKG_ALL_CRAN")" \
        "empty codename fails closed before checking any row"
    assert_equals "fail" "$(_all_cran '' 'ii |r-cran-x|1.0-1~cran.0')" \
        "empty codename never passes a row that contains ~cran."
}

test_all_cran_suffix_not_substring_of_upstream() {
    # The suffix must include the `~`: a Debian main revision that merely
    # mentions the codename is not a CRAN build
    assert_equals "fail:r-cran-mass 7.3-65-1+trixiecran.0" \
        "$(_all_cran trixie 'ii |r-base-core|4.5.3-1~trixiecran.0
ii |r-recommended|4.5.3-1~trixiecran.0
ii |r-cran-mass|7.3-65-1+trixiecran.0')" \
        "a revision without CRAN's ~<codename>cran. suffix fails"
}

test_all_cran_suffix_must_end_version() {
    # ~<codename>cran.<N> must end the version, optionally followed by a
    # binNMU +b<N>; any other trailing text is not a CRAN-published form (#1854)
    local core='ii |r-base-core|4.5.3-1~trixiecran.0
ii |r-recommended|4.5.3-1~trixiecran.0'
    assert_equals "fail:r-cran-mass 7.3-65-1~trixiecran.0+local1" \
        "$(_all_cran trixie "$core
ii |r-cran-mass|7.3-65-1~trixiecran.0+local1")" \
        "trailing text after ~trixiecran.N fails"
    assert_equals "pass" \
        "$(_all_cran trixie "$core
ii |r-cran-mass|7.3-65-1~trixiecran.0+b1")" \
        "a binNMU +bN after ~trixiecran.N passes"
    assert_equals "pass" \
        "$(_all_cran trixie "$core
ii |r-cran-mass|7.3-65-1~trixiecran.12")" \
        "a multi-digit CRAN build number passes"
    assert_equals "fail:r-cran-mass 7.3~trixiecran.0-1" \
        "$(_all_cran trixie "$core
ii |r-cran-mass|7.3~trixiecran.0-1")" \
        "the marker mid-version, not ending it, fails"
    assert_equals "fail:r-cran-mass 7.3-65-1~trixiecran." \
        "$(_all_cran trixie "$core
ii |r-cran-mass|7.3-65-1~trixiecran.")" \
        "the marker without a build number fails"
    assert_equals "fail:r-cran-mass 7.3-65-1~trixiecran.0+b" \
        "$(_all_cran trixie "$core
ii |r-cran-mass|7.3-65-1~trixiecran.0+b")" \
        "a binNMU marker without a number fails"
    assert_equals "fail:r-cran-mass 7.3-65-1~trixiecran.0+b1+b2" \
        "$(_all_cran trixie "$core
ii |r-cran-mass|7.3-65-1~trixiecran.0+b1+b2")" \
        "stacked binNMU suffixes fail"
    assert_equals "fail" \
        "$(_all_cran 'tri.ie' "ii |r-base-core|4.5.3-1~trixiecran.0")" \
        "a codename with regex metacharacters fails closed"
    assert_equals "fail" \
        "$(_all_cran 'trixie|bookworm' "ii |r-base-core|4.5.3-1~trixiecran.0")" \
        "a codename with regex alternation fails closed"
    assert_equals "fail" \
        "$(_all_cran 'Trixie' "ii |r-base-core|4.5.3-1~Trixiecran.0")" \
        "a codename with uppercase letters fails closed"
}

test_all_cran_requires_r_base_core() {
    # r.sh discards dpkg-query's exit status, so a partial listing whose rows
    # are all CRAN builds must still fail when r-base-core is not among the
    # installed rows (#1853)
    local no_core
    no_core=$(command grep -v '|r-base-core|' <<<"$DPKG_ALL_CRAN")
    assert_equals "fail:r-base-core <not installed>" \
        "$(_all_cran trixie "$no_core")" \
        "all-CRAN rows without r-base-core fail and name it"
    assert_equals "fail:r-base-core <not installed>" \
        "$(_all_cran trixie "$no_core
rc |r-base-core|4.5.3-1~trixiecran.0")" \
        "a config-files-only r-base-core row does not count as installed"
    assert_equals "fail:r-base-core 4.5.3-1" \
        "$(_all_cran trixie "$no_core
ii |r-base-core|4.5.3-1")" \
        "a Debian main r-base-core row is named as a non-CRAN build"
    assert_equals "fail:r-base-core <not installed>" \
        "$(_all_cran trixie "$no_core
ii |r-base-core-dbg|4.5.3-1~trixiecran.0")" \
        "a package whose name merely starts with r-base-core does not count"
}

test_all_cran_requires_r_recommended() {
    # r-recommended pulls in the r-cran-* deps #1834 is about: a partial
    # listing that keeps a CRAN r-base-core row but drops r-recommended (and
    # so every r-cran-* row it would have brought) must still fail (#1891)
    local no_rec
    no_rec=$(command grep -v '|r-recommended|' <<<"$DPKG_ALL_CRAN")
    assert_equals "fail:r-recommended <not installed>" \
        "$(_all_cran trixie "$no_rec")" \
        "all-CRAN rows without r-recommended fail and name it"
    assert_equals "fail:r-recommended <not installed>" \
        "$(_all_cran trixie 'ii |r-base-core|4.5.3-1~trixiecran.0
ii |r-base-dev|4.5.3-1~trixiecran.0')" \
        "a CRAN r-base-core with no r-recommended or r-cran-* rows fails"
    assert_equals "fail:r-recommended <not installed>" \
        "$(_all_cran trixie "$no_rec
rc |r-recommended|4.5.3-1~trixiecran.0")" \
        "a config-files-only r-recommended row does not count as installed"
    assert_equals "fail:r-recommended 4.5.3-1" \
        "$(_all_cran trixie "$no_rec
ii |r-recommended|4.5.3-1")" \
        "a Debian main r-recommended row is named as a non-CRAN build"
    assert_equals "fail:r-recommended <not installed>" \
        "$(_all_cran trixie "$no_rec
ii |r-recommended-extra|4.5.3-1~trixiecran.0")" \
        "a package whose name merely starts with r-recommended does not count"
    assert_equals "fail:r-base-core <not installed>
r-recommended <not installed>" \
        "$(_all_cran trixie 'ii |r-cran-mass|7.3-65-1~trixiecran.0')" \
        "with both rows missing, both are named, r-base-core first"
}

# ============================================================================
# Run tests
# ============================================================================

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
run_test test_madison_versions_only_configured_source "Madison: only the configured CRAN source counts"
run_test test_madison_versions_empty_source_drops_all "Madison: empty suite/url publishes nothing"
run_test test_pin_present_passes "Pin: 4.5.3 published passes"
run_test test_pin_absent_fails "Pin: 4.6.2 unpublished fails"
run_test test_pin_near_miss_fails "Pin: near-miss versions do not match 4.5.3"
run_test test_pin_published_under_pipefail "Pin: published version passes under pipefail"
run_test test_pin_empty_madison_fails "Pin: empty madison fails"
run_test test_pin_debian_main_only_fails "Pin: Debian-main-only 4.5.0 fails"
run_test test_pin_epoch_published "Pin: epoch versions match on upstream version"
run_test test_require_dpkg_verdicts "CRAN version: dpkg guard skips locally, fails under CI"
run_test test_cran_version_prefers_cran_over_debian_main "CRAN version: CRAN wins over Debian main"
run_test test_cran_version_highest_revision "CRAN version: highest revision chosen"
run_test test_cran_version_near_miss "CRAN version: near-miss versions do not match 4.5.3"
run_test test_cran_version_dpkg_ordering "CRAN version: dpkg ordering, not sort -V"
run_test test_cran_version_without_dpkg_fails "CRAN version: fails closed without dpkg"
run_test test_cran_version_absent_fails "CRAN version: absent version fails"
run_test test_version_listed_matching_passes "Per-package version: matching listing passes"
run_test test_version_listed_binnmu_mismatch_fails "Per-package version: binNMU mismatch fails"
run_test test_version_listed_whole_line_only "Per-package version: whole-line exact match only"
run_test test_version_listed_other_origin_fails "Per-package version: non-CRAN-source rows do not count"
run_test test_version_listed_empty_fails "Per-package version: empty listing / version fails"
run_test test_installed_version_line "Installed R --version line matches pin"
run_test test_all_cran_passes "CRAN origin: all-CRAN packages pass"
run_test test_all_cran_debian_main_row_fails "CRAN origin: Debian main rows fail and are named"
run_test test_all_cran_wrong_codename_fails "CRAN origin: codename must match"
run_test test_all_cran_ignores_not_installed "CRAN origin: not-installed rows ignored"
run_test test_all_cran_checks_held_and_half_installed "CRAN origin: held / half-installed rows are checked"
run_test test_all_cran_empty_fails "CRAN origin: empty input / codename fails closed"
run_test test_all_cran_requires_r_base_core "CRAN origin: missing r-base-core row fails"
run_test test_all_cran_requires_r_recommended "CRAN origin: missing r-recommended row fails"
run_test test_all_cran_suffix_not_substring_of_upstream "CRAN origin: suffix requires the tilde"
run_test test_all_cran_suffix_must_end_version "CRAN origin: suffix must end the version (binNMU allowed)"

generate_report
