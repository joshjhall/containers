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
# Fail-closed CRAN checks — r.sh wiring (#1666, #1783)
# ============================================================================
# r.sh sources lib/features/lib/r/cran-checks.sh for its keyring, pin and
# installed-version guards. These tests check how r.sh wires and gates on that
# helper, running r.sh's own blocks against stubs; the helper's behaviour is
# tested in r-cran-checks.sh.

CHECKS_FILE="$PROJECT_ROOT/lib/features/lib/r/cran-checks.sh"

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
    assert_file_contains "$SOURCE_FILE" \
        '^    r_madison_versions "\${R_CRAN_SUITE}" "\${R_CRAN_REPO_URL}" || true)$' \
        "r.sh parses madison output through r_madison_versions, filtered to the configured source"
    assert_file_not_contains "$SOURCE_FILE" "awk -F:" \
        "r.sh has no inline gpg --with-colons awk parser"
    assert_file_not_contains "$SOURCE_FILE" "awk -F'|'" \
        "r.sh has no inline madison awk parser"
}

test_r_sh_cran_source_single_definition() {
    # The madison filter and the apt source must name the SAME url + suite —
    # a filter that drifts from the configured source drops every row (build
    # fails closed) or, worse, matches a source r.sh never configured (#1824)
    assert_file_contains "$SOURCE_FILE" \
        '^R_CRAN_REPO_URL="https://cloud\.r-project\.org/bin/linux/debian"$' \
        "r.sh defines the CRAN repository URL once"
    assert_file_contains "$SOURCE_FILE" \
        '^R_CRAN_SUITE="\${VERSION_CODENAME}-cran\${R_VERSION_SHORT}/"$' \
        "r.sh defines the CRAN suite once"
    assert_file_contains "$SOURCE_FILE" \
        'r-project-archive-keyring\.gpg\] \${R_CRAN_REPO_URL} \${R_CRAN_SUITE}'"'"' > /etc/apt/sources\.list\.d/r-cran\.list' \
        "r-cran.list is written from R_CRAN_REPO_URL and R_CRAN_SUITE"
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

# ============================================================================
# r-base-dev / r-recommended at r-base-core's exact version (#1835)
# ============================================================================
# r.sh installs all three at the version resolved from r-base-core's listing.
# A binNMU on r-base-core alone would leave the others without that version;
# r.sh checks each package's own CRAN listing first so the build error names it.

# Shared with r-cran-checks.sh, which tests r_version_listed against it
MADISON_DEV_TRIXIE=" r-base-dev | 4.5.3-1~trixiecran.0 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages
 r-base-dev | 4.5.2-1~trixiecran.0 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages
 r-base-dev |    4.5.0-3 | http://deb.debian.org/debian trixie/main amd64 Packages"

test_r_sh_checks_each_package_version() {
    # The loop must cover both packages installed at _r_cran_version, read each
    # one's OWN madison listing through the same source filter, and gate on
    # the resolved version
    assert_file_contains "$SOURCE_FILE" \
        '^for _r_pkg in r-base-dev r-recommended; do$' \
        "r.sh checks r-base-dev and r-recommended"
    assert_file_contains "$SOURCE_FILE" \
        '^    _r_pkg_available=\$(apt-cache madison "\${_r_pkg}" 2>/dev/null |$' \
        "r.sh reads each package's own madison listing"
    assert_file_contains "$SOURCE_FILE" \
        '^        r_madison_versions "\${R_CRAN_SUITE}" "\${R_CRAN_REPO_URL}" || true)$' \
        "r.sh filters each package listing to the configured CRAN source"
    # The point of #1835: the error names the package, the version it lacks,
    # and what CRAN does list for it — not apt_install's opaque failure
    assert_file_contains "$SOURCE_FILE" \
        '^        log_error "\${_r_pkg} is not published at r-base-core'"'"'s CRAN version \${_r_cran_version} in \${VERSION_CODENAME}-cran\${R_VERSION_SHORT}"$' \
        "r.sh's error names the package and the missing version"
    assert_file_contains "$SOURCE_FILE" \
        '^        log_error "Available \${_r_pkg} versions: \$(printf '"'"'%s'"'"' "\${_r_pkg_available:-<none>}" | command tr '"'"'\\n'"'"' '"'"' '"'"')"$' \
        "r.sh's error lists the versions CRAN publishes for that package"
    # Order matters: the check must sit between resolution and apt_install
    local verdict
    verdict=$(command awk '
        /^if ! _r_cran_version=\$\(r_cran_version_for / {r = NR}
        /^    if ! r_version_listed "\${_r_cran_version}" "\$_r_pkg_available"; then$/ {c = NR}
        /^    r-base-core="\${_r_cran_version}" \\$/ {i = NR}
        END {print ((r && c && i && r < c && c < i) ? "ok" : "bad:" r "/" c "/" i)}
    ' "$SOURCE_FILE")
    assert_equals "ok" "$verdict" \
        "r.sh runs the per-package check after resolving and before apt_install"
    # ...and the guard exits 1 before its fi
    verdict=$(command awk '
        /^    if ! r_version_listed / && /; then$/ {inblk = 1; next}
        inblk && /^[[:space:]]+exit 1$/ {found = 1}
        inblk && /^    fi$/ {inblk = 0; blocks++; if (found) ok++; found = 0}
        END {print ((blocks == 1 && ok == 1) ? "ok" : "bad:" blocks "/" ok)}
    ' "$SOURCE_FILE")
    assert_equals "ok" "$verdict" \
        "r.sh exits 1 when a package lacks r-base-core's version"
}

# _run_pkg_check <r-base-dev madison> <r-recommended madison> [stub exit] —
# run r.sh's own per-package loop (`for _r_pkg ...` through `done`) with
# _r_cran_version=4.5.3-1~trixiecran.0 against a stub `apt-cache madison`
# that prints the given listing per package and exits [stub exit] (default
# 0). Prints the logged errors, "END" for each log_feature_end call, then
# "rc=<n>".
_run_pkg_check() {
    local sandbox
    sandbox=$(command mktemp -d)
    printf '%s' "$1" >"$sandbox/r-base-dev"
    printf '%s' "$2" >"$sandbox/r-recommended"
    printf '%s' "${3:-0}" >"$sandbox/rc"
    command cat >"$sandbox/apt-cache" <<'STUB'
#!/bin/bash
[ "$1" = madison ] || exit 2
f="$(dirname "$0")/$2"
[ -f "$f" ] && printf '%s\n' "$(< "$f")"
exit "$(< "$(dirname "$0")/rc")"
STUB
    command chmod +x "$sandbox/apt-cache"
    command sed -n '/^for _r_pkg in /,/^done$/p' "$SOURCE_FILE" >"$sandbox/loop.sh"
    # PATH is set inside the child: BASH_ENV can rebuild an inherited PATH
    bash -c '
        set -euo pipefail
        PATH="$3:$PATH"
        source "$1"
        log_error() { printf "ERR: %s\n" "$*"; }
        log_feature_end() { printf "END\n"; }
        VERSION_CODENAME=trixie
        R_VERSION_SHORT=40
        R_CRAN_REPO_URL="https://cloud.r-project.org/bin/linux/debian"
        R_CRAN_SUITE="trixie-cran40/"
        _r_cran_version="4.5.3-1~trixiecran.0"
        source "$2"
        echo "rc=0"
    ' _ "$CHECKS_FILE" "$sandbox/loop.sh" "$sandbox" || echo "rc=$?"
    command rm -rf "$sandbox"
}

MADISON_REC_TRIXIE=" r-recommended | 4.5.3-1~trixiecran.0 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages"

test_r_sh_pkg_check_behaviour() {
    local out
    out=$(_run_pkg_check "$MADISON_DEV_TRIXIE" "$MADISON_REC_TRIXIE")
    assert_equals "rc=0" "$out" "the loop passes when both packages list r-base-core's version"

    # r-base-dev has only older builds: fail naming it, before r-recommended
    out=$(_run_pkg_check " r-base-dev | 4.5.2-1~trixiecran.0 | https://cloud.r-project.org/bin/linux/debian trixie-cran40/ Packages" \
        "$MADISON_REC_TRIXIE")
    assert_equals "ERR: r-base-dev is not published at r-base-core's CRAN version 4.5.3-1~trixiecran.0 in trixie-cran40
ERR: Available r-base-dev versions: 4.5.2-1~trixiecran.0
ERR: CRAN's r-base packages are out of step (e.g. a binNMU on r-base-core only); pin R_VERSION to a release where they match
END
rc=1" "$out" "a mismatched r-base-dev exits 1 and names it and its versions"

    # r-recommended is checked too, and an absent listing reads as <none>
    out=$(_run_pkg_check "$MADISON_DEV_TRIXIE" "")
    assert_equals "ERR: r-recommended is not published at r-base-core's CRAN version 4.5.3-1~trixiecran.0 in trixie-cran40
ERR: Available r-recommended versions: <none>
ERR: CRAN's r-base packages are out of step (e.g. a binNMU on r-base-core only); pin R_VERSION to a release where they match
END
rc=1" "$out" "a missing r-recommended exits 1 with <none> listed"

    # apt-cache itself failing must reach the clear error, not abort under
    # pipefail with no message
    out=$(_run_pkg_check "" "" 100)
    assert_equals "ERR: r-base-dev is not published at r-base-core's CRAN version 4.5.3-1~trixiecran.0 in trixie-cran40
ERR: Available r-base-dev versions: <none>
ERR: CRAN's r-base packages are out of step (e.g. a binNMU on r-base-core only); pin R_VERSION to a release where they match
END
rc=1" "$out" "a failing apt-cache still exits 1 through the logged error"
}

# ============================================================================
# CRAN origin for r-recommended's r-cran-* deps (#1834)
# ============================================================================
# Debian main carries several r-cran-* packages at the same upstream version
# with a plain `-1` revision, which sorts above CRAN's `-1~trixiecran.0`. r.sh
# pins the CRAN origin and asserts every installed R package is a CRAN build.

# Shared with r-cran-checks.sh, which tests r_packages_all_cran against it
DPKG_ALL_CRAN='ii |r-base-core|4.5.3-1~trixiecran.0
ii |r-base-dev|4.5.3-1~trixiecran.0
ii |r-recommended|4.5.3-1~trixiecran.0
ii |r-cran-boot|1.3-32-1~trixiecran.0
ii |r-cran-mass|7.3-65-1~trixiecran.0'

test_r_sh_pins_cran_origin() {
    # The host is passed as bash -c's $1, never interpolated into the script
    assert_file_contains "$SOURCE_FILE" \
        "^    bash -c 'printf \"Package: r-base\\* r-cran-\\* r-recommended\\\\nPin: origin %s\\\\nPin-Priority: 600\\\\n\" \"\\\$1\" >/etc/apt/preferences.d/r-cran' \\\\\$" \
        "r.sh pins r-base*, r-cran-* and r-recommended to the CRAN host at 600"
    assert_file_contains "$SOURCE_FILE" \
        '^    _ "\${R_CRAN_HOST}"$' \
        "the pinned host is R_CRAN_HOST, passed as an argument"
    # Run r.sh's own pin-writing command, redirected into a sandbox, and check
    # the stanza apt will actually read
    local sandbox pin
    sandbox=$(command mktemp -d)
    command sed -n '/^log_command "Pinning R packages to the CRAN origin"/,/^    _ "\${R_CRAN_HOST}"$/p' "$SOURCE_FILE" |
        command sed -e '1d' -e "s|/etc/apt/preferences.d/r-cran|$sandbox/r-cran|" >"$sandbox/pin.sh"
    # Never run the extracted command unless it is confined to the sandbox: if
    # r.sh's pin path changes, the rewrite above misses and it would write the
    # real /etc/apt/preferences.d
    if command grep -q '/etc/' "$sandbox/pin.sh" || ! command grep -qF "$sandbox/r-cran" "$sandbox/pin.sh"; then
        command rm -rf "$sandbox"
        assert_equals "confined" "escapes sandbox" "r.sh's pin command is redirected into the sandbox"
        return
    fi
    bash -c '
        R_CRAN_HOST=cloud.r-project.org
        source "$1"
    ' _ "$sandbox/pin.sh"
    pin=$(command cat "$sandbox/r-cran" 2>/dev/null || true)
    command rm -rf "$sandbox"
    assert_equals "Package: r-base* r-cran-* r-recommended
Pin: origin cloud.r-project.org
Pin-Priority: 600" "$pin" "r.sh's pin command writes the CRAN origin stanza"
    # The pinned host must be derived from the repo URL r.sh actually
    # configures: evaluate r.sh's own R_CRAN_REPO_URL and R_CRAN_HOST lines, so
    # a changed host or a dropped https:// scheme cannot pass against a copy
    local host
    host=$(bash -c '
        eval "$(command grep -E "^R_CRAN_(REPO_URL|HOST)=" "$1")"
        printf "%s|%s" "$R_CRAN_REPO_URL" "$R_CRAN_HOST"
    ' _ "$SOURCE_FILE")
    assert_equals "https://cloud.r-project.org/bin/linux/debian|cloud.r-project.org" "$host" \
        "R_CRAN_HOST is the bare hostname of r.sh's R_CRAN_REPO_URL"
    # The pin must exist before the apt_update that resolves the R install
    local order
    order=$(command awk '
        /preferences\.d\/r-cran/ && !pin {pin = NR}
        /^apt_update$/ && pin && !upd {upd = NR}
        /^    r-recommended="/ && !inst {inst = NR}
        END {print ((pin && upd && inst && pin < upd && upd < inst) ? "ok" : "bad:" pin "/" upd "/" inst)}
    ' "$SOURCE_FILE")
    assert_equals "ok" "$order" "the CRAN pin is written before apt_update and the R install"
}

test_r_sh_guards_cran_origin() {
    # The canned rows below are only realistic if r.sh queries exactly this
    # format and these packages — dropping 'r-cran-*' would silently stop
    # checking r-recommended's deps
    assert_file_contains "$SOURCE_FILE" \
        '^_r_pkg_status=\$(dpkg-query -W -f='"'"'\${db:Status-Abbrev}|\${Package}|\${Version}\\n'"'"' \\$' \
        "r.sh queries dpkg for status|package|version rows"
    assert_file_contains "$SOURCE_FILE" \
        '^    '"'"'r-base\*'"'"' '"'"'r-cran-\*'"'"' r-recommended 2>/dev/null) || true$' \
        "r.sh queries r-base*, r-cran-* and r-recommended"
    assert_file_contains "$SOURCE_FILE" \
        '^if ! _r_non_cran=\$(r_packages_all_cran "\${VERSION_CODENAME}" <<<"\$_r_pkg_status"); then$' \
        "r.sh checks installed R packages are CRAN builds"
    local verdict
    verdict=$(command awk '
        /^    r-recommended="/ {inst = NR}
        /^if ! _r_non_cran=/ {chk = NR}
        /^if ! _r_non_cran=\$\(r_packages_all_cran / {inblk = 1; next}
        inblk && /^[[:space:]]+exit 1$/ {found = 1}
        inblk && /^fi$/ {inblk = 0; blocks++; if (found) ok++; found = 0}
        END {print ((blocks == 1 && ok == 1 && inst && chk > inst) ? "ok" : "bad:" blocks "/" ok "/" inst "/" chk)}
    ' "$SOURCE_FILE")
    assert_equals "ok" "$verdict" \
        "r.sh exits 1 after the R install when a package is not a CRAN build"
}

# _run_guard <dpkg-query stdout> [stub exit] — run r.sh's own origin-guard
# block (the dpkg-query call through its closing `fi`) against a stub
# dpkg-query that prints the given rows and, when they are empty, the "no
# packages found" stderr dpkg-query gives. The stub exits with [stub exit]
# (default: 0 with rows, 1 without). Prints the logged errors then "rc=<n>".
_run_guard() {
    local sandbox
    sandbox=$(command mktemp -d)
    printf '%s' "$1" >"$sandbox/rows"
    printf '%s' "${2:-$([ -n "$1" ] && echo 0 || echo 1)}" >"$sandbox/rc"
    command cat >"$sandbox/dpkg-query" <<'STUB'
#!/bin/bash
rows=$(< "$(dirname "$0")/rows")
if [ -z "$rows" ]; then
    echo "dpkg-query: no packages found matching r-cran-*" >&2
else
    printf '%s\n' "$rows"
fi
exit "$(< "$(dirname "$0")/rc")"
STUB
    command chmod +x "$sandbox/dpkg-query"
    command sed -n '/^_r_pkg_status=\$(dpkg-query/,/^fi$/p' "$SOURCE_FILE" >"$sandbox/guard.sh"
    # PATH is set inside the child: BASH_ENV can rebuild an inherited PATH
    bash -c '
        set -euo pipefail
        PATH="$3:$PATH"
        source "$1"
        log_error() { printf "ERR: %s\n" "$*"; }
        log_feature_end() { :; }
        VERSION_CODENAME=trixie
        R_VERSION_SHORT=40
        source "$2"
        echo "rc=0"
    ' _ "$CHECKS_FILE" "$sandbox/guard.sh" "$sandbox" || echo "rc=$?"
    command rm -rf "$sandbox"
}

test_r_sh_guard_block_behaviour() {
    local out
    out=$(_run_guard "$DPKG_ALL_CRAN")
    assert_equals "rc=0" "$out" "the guard passes an all-CRAN install"

    # Real dpkg-query prints the rows it found AND exits 1 when any one
    # pattern matched nothing; the rows must still be checked, not discarded
    out=$(_run_guard "$DPKG_ALL_CRAN" 1)
    assert_equals "rc=0" "$out" "the guard passes all-CRAN rows despite a non-zero dpkg-query exit"

    out=$(_run_guard "$DPKG_ALL_CRAN
ii |r-cran-class|7.3-23-1")
    assert_equals "ERR: R packages not installed from CRAN (trixie-cran40): r-cran-class 7.3-23-1
rc=1" "$out" "the guard exits 1 naming the Debian main package"

    # A partial listing — every row a CRAN build, but no r-base-core row —
    # must fail even though dpkg-query's exit status is discarded (#1853)
    out=$(_run_guard "$(command grep -v '|r-base-core|' <<<"$DPKG_ALL_CRAN")" 1)
    assert_equals "ERR: R packages not installed from CRAN (trixie-cran40): r-base-core <not installed>
rc=1" "$out" "the guard exits 1 when the r-base-core row is missing"

    # Same for a listing that keeps r-base-core but lacks r-recommended (#1891)
    out=$(_run_guard "$(command grep -v '|r-recommended|' <<<"$DPKG_ALL_CRAN")" 1)
    assert_equals "ERR: R packages not installed from CRAN (trixie-cran40): r-recommended <not installed>
rc=1" "$out" "the guard exits 1 when the r-recommended row is missing"

    # The stderr line keeps a trailing space (tr turns its newline into one),
    # spelled as ${sp} so no source line ends in whitespace
    local sp=' '
    out=$(_run_guard "")
    assert_equals "ERR: R packages not installed from CRAN (trixie-cran40): <no installed R packages found>
ERR: dpkg-query: dpkg-query: no packages found matching r-cran-*${sp}
rc=1" "$out" "with no rows the guard exits 1 and logs dpkg-query's stderr"

    # Rows that matched but none installed: name them, not dpkg-query's stderr
    out=$(_run_guard 'un |r-base-core|' 0)
    assert_equals "ERR: R packages not installed from CRAN (trixie-cran40): <no installed R packages found>
ERR: dpkg-query matched only packages that are not installed: un |r-base-core|
rc=1" "$out" "with only not-installed rows the guard exits 1 and logs those rows"
}

# _run_cleanup <CLEANUP_BUILD_DEPS> — run r.sh's own production-cleanup block
# (`if [ "${CLEANUP_BUILD_DEPS}" = "true" ]` through its `fi`) with apt-get
# and apt-mark stubbed to print their argv, one call per line
_run_cleanup() {
    local sandbox
    sandbox=$(command mktemp -d)
    command sed -n '/^if \[ "\${CLEANUP_BUILD_DEPS}" = "true" \]; then$/,/^fi$/p' \
        "$SOURCE_FILE" >"$sandbox/cleanup.sh"
    bash -c '
        set -euo pipefail
        log_message() { :; }
        log_command() { shift; "$@"; }
        apt-get() { printf "apt-get %s\n" "$*"; }
        apt-mark() { printf "apt-mark %s\n" "$*"; }
        CLEANUP_BUILD_DEPS="$1"
        source "$2"
    ' _ "$1" "$sandbox/cleanup.sh"
    command rm -rf "$sandbox"
}

test_cleanup_purges_r_base_dev() {
    local out words
    out=$(_run_cleanup true)
    # One argv word per line of the purge call, so a match is a whole package
    # name, never a fragment of another
    words=$(command sed -n 's/^apt-get remove --purge -y //p' <<<"$out" | command tr ' ' '\n')
    assert_equals "yes" \
        "$(command grep -qx 'r-base-dev' <<<"$words" && echo yes || echo no)" \
        "production cleanup purges r-base-dev explicitly"
    assert_equals "yes" \
        "$(command grep -qx 'libcurl4-openssl-dev' <<<"$words" && echo yes || echo no)" \
        "production cleanup purges the -dev libs r-base-dev depends on"
    # Runtime libs survive the cascade only because they are marked manual
    # BEFORE the purge, and the orphan sweep runs AFTER it
    local order
    order=$(command awk '
        /^apt-mark manual / && / libcurl4 / && / libssl3$/ {m = NR}
        /^apt-get remove --purge -y / {p = NR}
        /^apt-get autoremove -y$/ {a = NR}
        END {print ((m && p && a && m < p && p < a) ? "ok" : "bad:" m "/" p "/" a)}
    ' <<<"$out")
    assert_equals "ok" "$order" \
        "runtime libs marked manual, then purge, then autoremove"
    assert_equals "" "$(_run_cleanup false)" \
        "dev builds (CLEANUP_BUILD_DEPS=false) purge nothing"
    # The comment must match the image: no claim that r-base-dev is kept
    assert_file_not_contains "$SOURCE_FILE" \
        '[Kk]eep.*r-base-dev\|r-base-dev.*\(kept\|retained\)' \
        "r.sh no longer claims r-base-dev is kept"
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
run_test test_cleanup_purges_r_base_dev "Production cleanup purges r-base-dev deliberately (#1836)"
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
run_test test_r_sh_cran_source_single_definition "r.sh defines the CRAN url + suite once for source and filter"
run_test test_r_sh_installs_exact_cran_version "r.sh installs the exact CRAN version, no glob"
run_test test_r_sh_checks_each_package_version "r.sh checks r-base-dev/r-recommended at the resolved version"
run_test test_r_sh_pkg_check_behaviour "r.sh per-package loop: pass / mismatch / missing / apt-cache failure"
run_test test_r_sh_pins_cran_origin "r.sh pins R packages to the CRAN origin before install"
run_test test_r_sh_guards_cran_origin "r.sh fails closed when an R package is not a CRAN build"
run_test test_r_sh_guard_block_behaviour "r.sh origin guard block: pass / offender / empty behaviour"

generate_report
