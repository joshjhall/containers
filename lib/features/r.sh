#!/bin/bash
# R Statistical Computing Environment - Version-specific Installation
#
# Description:
#   Installs a specific version of R statistical computing environment.
#   Uses R-project repositories to enable version selection.
#
# Features:
#   - Specific R version installation
#   - R base system and development tools
#   - Common build dependencies for R packages
#   - Helper functions for package management
#   - RStudio Server compatible environment
#
# Environment Variables:
#   - R_VERSION: Version to install (e.g., 4.5.1)
#
# Supported Versions:
#   - 4.5.x (latest stable)
#   - 4.4.x (previous stable)
#   - 4.3.x (LTS)
#
set -euo pipefail

# Source standard feature header for user handling
source /tmp/build-scripts/base/feature-header.sh

# Source apt utilities for reliable package installation
source /tmp/build-scripts/base/apt-utils.sh

# Source retry utilities for network operations
source /tmp/build-scripts/base/retry-utils.sh

# Source version validation utilities
source /tmp/build-scripts/base/version-validation.sh
source /tmp/build-scripts/base/cache-utils.sh

# Fail-closed keyring / pin / installed-version checks, unit-tested in
# tests/unit/features/r.sh without Docker (#1783)
source /tmp/build-scripts/features/lib/r/cran-checks.sh

# ============================================================================
# Version Configuration
# ============================================================================
R_VERSION="${R_VERSION:-4.5.3}"

# Validate R version format to prevent shell injection
validate_r_version "$R_VERSION" || {
    log_error "Build failed due to invalid R_VERSION"
    exit 1
}

# Extract major version for repository (R 4.x uses cran40)
R_VERSION_MAJOR=$(echo "${R_VERSION}" | command cut -d. -f1)
R_VERSION_SHORT="${R_VERSION_MAJOR}0"

# ============================================================================
# Posit Package Manager (PPM) binary repository
# ============================================================================
# CRAN ships R packages as source by default, so install.packages() compiles
# from source — the cold cost that blew the r-dev CI build budget (#531).
# PPM serves prebuilt binary packages for Debian 11/12/13 via its
# __linux__/<codename>/<snapshot> path; install.packages() untars them with no
# compile. Pin a dated snapshot for reproducibility. Both the build scripts and
# the runtime R config (Renviron.site + Rprofile.site) read R_PPM_REPO so user
# install.packages() also gets binaries. Override either var at build time.
# VERSION_CODENAME comes from /etc/os-release (sourced by feature-header.sh).
#
# NOTE: PPM Linux binaries are x86_64 only. On aarch64/arm64 PPM transparently
# serves source, so install.packages() still compiles — which is why r-dev's
# apt build-dependency set is kept as a safety net. The PR-tier CI cell that
# this targets is amd64 (debian:trixie x amd64, #408), so it gets binaries.
R_PPM_SNAPSHOT="${R_PPM_SNAPSHOT:-2026-06-02}"
R_PPM_REPO="${R_PPM_REPO:-https://packagemanager.posit.co/cran/__linux__/${VERSION_CODENAME}/${R_PPM_SNAPSHOT}}"

# Start logging
log_feature_start "R" "${R_VERSION}"

# ============================================================================
# Build Dependency Cleanup Strategy
# ============================================================================
# Determine if we should cleanup build dependencies after installation
# Only cleanup if neither dev-tools nor r-dev is enabled
CLEANUP_BUILD_DEPS="false"
if [ "${INCLUDE_DEV_TOOLS:-false}" != "true" ] && [ "${INCLUDE_R_DEV:-false}" != "true" ]; then
    CLEANUP_BUILD_DEPS="true"
    log_message "📦 Production build detected - build dependencies will be removed after installation"
fi

# ============================================================================
# R Installation from CRAN Repository
# ============================================================================
log_message "Setting up R repository..."

# Install dependencies for adding repositories
log_message "Installing repository dependencies..."

# Update package lists with retry logic
apt_update

# Install repository dependencies with retry logic
apt_install \
    gnupg \
    dirmngr \
    ca-certificates \
    wget

# Create gnupg directory
log_command "Creating gnupg directory" \
    mkdir -p /root/.gnupg
log_command "Setting gnupg permissions" \
    chmod 700 /root/.gnupg

# Add R CRAN repository key (using new keyring method)
log_message "Adding R repository key..."

# CRAN's Debian repo is signed by Johannes Ranke's key. CRAN no longer serves
# it as a file (marutter_pubkey.asc is 404), so fetch it by fingerprint from
# the Ubuntu keyserver over HTTPS, falling back to the HKP protocol, then
# verify the fingerprint of whatever landed in the keyring (#1666).
# Fingerprint in spaced groups (as docker.sh/aws.sh do); spaces stripped below.
R_CRAN_KEY_FINGERPRINT="95C0 FAF3 8DB3 CCAD 0C08  0A7B DC78 B2DD EABC 47B7"
R_CRAN_KEY_FINGERPRINT="${R_CRAN_KEY_FINGERPRINT// /}"
R_KEYRING="/usr/share/keyrings/r-project-archive-keyring.gpg"

log_message "Downloading R repository key ${R_CRAN_KEY_FINGERPRINT} from keyserver"
if retry_with_backoff bash -c "command wget -qO- 'https://keyserver.ubuntu.com/pks/lookup?op=get&search=0x${R_CRAN_KEY_FINGERPRINT}' | \
        command sed -n '/-----BEGIN/,/-----END/p' | \
        gpg --dearmor > '${R_KEYRING}' && test -s '${R_KEYRING}'"; then
    log_message "Key downloaded from keyserver (HTTPS)"
else
    log_warning "HTTPS key download failed, trying gpg --recv-keys..."
    # gpg --export emits binary keyring format already — no --dearmor
    log_command "Getting key from keyserver" \
        bash -c "gpg --keyserver keyserver.ubuntu.com --recv-keys '${R_CRAN_KEY_FINGERPRINT}' && \
        gpg --export '${R_CRAN_KEY_FINGERPRINT}' > '${R_KEYRING}'"
fi

# Verify the keyring holds exactly one primary key and that it is the expected
# one. apt trusts EVERY key in a signed-by keyring, so a response carrying
# extra keys must fail too, not just a missing/empty/wrong-key keyring.
# Primary-key fingerprints only: an fpr record directly after a `pub` record.
_r_key_fingerprints=$(gpg --show-keys --with-colons "${R_KEYRING}" 2>/dev/null |
    r_primary_fingerprints || true)
if ! r_keyring_holds_only "${R_CRAN_KEY_FINGERPRINT}" "$_r_key_fingerprints"; then
    log_error "R repository keyring must hold exactly key ${R_CRAN_KEY_FINGERPRINT}; found: ${_r_key_fingerprints:-<none>}"
    log_feature_end
    exit 1
fi

# Add R repository for Debian with signed-by option
# VERSION_CODENAME is available from /etc/os-release (sourced by feature-header.sh)
# The pin check below filters madison output to exactly this URL + suite, so
# both are defined once and used in both places (#1824).
R_CRAN_REPO_URL="https://cloud.r-project.org/bin/linux/debian"
R_CRAN_SUITE="${VERSION_CODENAME}-cran${R_VERSION_SHORT}/"
log_command "Adding R repository" \
    bash -c "echo 'deb [signed-by=/usr/share/keyrings/r-project-archive-keyring.gpg] ${R_CRAN_REPO_URL} ${R_CRAN_SUITE}' > /etc/apt/sources.list.d/r-cran.list"

# Prefer CRAN's builds of R and its r-cran-* packages over Debian main's.
# CRAN's repo publishes every r-recommended dependency, but Debian main carries
# several at the SAME upstream version with a plain `-1` revision, which sorts
# above CRAN's `-1~trixiecran.0` — so apt took r-cran-class, -mass, -nlme, ...
# from Debian main and the rest from CRAN (#1834). Priority 600 (> the default
# 500) makes CRAN's version the candidate whenever CRAN publishes the package.
# A matching package CRAN does not publish would still resolve from Debian
# main — and the origin guard after the install then fails the build, so a
# gap in CRAN's repo surfaces loudly rather than as a silent mix. The pin keys
# on the repo HOST (apt's `origin`), not the Release file's `Origin: CRAN`
# label, which any other configured repo could also claim.
R_CRAN_HOST="${R_CRAN_REPO_URL#https://}"
R_CRAN_HOST="${R_CRAN_HOST%%/*}"
log_command "Pinning R packages to the CRAN origin" \
    bash -c 'printf "Package: r-base* r-cran-* r-recommended\nPin: origin %s\nPin-Priority: 600\n" "$1" >/etc/apt/preferences.d/r-cran' \
    _ "${R_CRAN_HOST}"

# Update and install specific R version
# Update package lists with R repository
apt_update

# Install R with version pinning.
#
# Fail closed: if CRAN's Debian repo does not publish R_VERSION for this
# codename, abort with the versions it DOES publish. Only madison rows from
# the source configured above count — r_madison_versions drops Debian main's
# own r-base-core and any other origin (#1824).
# Never fall back to an unpinned r-base (CRAN latest or Debian's own build) —
# that silently ships a different R than the pin claims, which is how a 4.6.x
# pin produced R 4.5.3 images (#1666). bin/check-versions.sh derives R
# "latest" from these same {codename}-cran40 listings so auto-patch can't pin
# an unpublished version.
log_message "Installing R ${R_VERSION} from CRAN (${VERSION_CODENAME}-cran${R_VERSION_SHORT})..."

_r_available=$(apt-cache madison r-base-core 2>/dev/null |
    r_madison_versions "${R_CRAN_SUITE}" "${R_CRAN_REPO_URL}" || true)
if ! r_version_published "${R_VERSION}" "$_r_available"; then
    log_error "R_VERSION=${R_VERSION} is not published for ${VERSION_CODENAME} in ${VERSION_CODENAME}-cran${R_VERSION_SHORT}"
    log_error "Available r-base-core versions: $(printf '%s' "${_r_available:-<none>}" | command tr '\n' ' ')"
    log_error "Pin R_VERSION to an available version (see docs/reference/versions.md)"
    log_feature_end
    exit 1
fi

# Install CRAN's exact Debian version, not an R_VERSION-based glob: when
# Debian main also carries this upstream version, its revision (e.g. 4.5.0-3)
# sorts above CRAN's (4.5.0-1~trixiecran.0) and the glob would install Debian's
# build (#1824).
if ! _r_cran_version=$(r_cran_version_for "${R_VERSION}" "$_r_available"); then
    log_error "Could not resolve a CRAN package version for R_VERSION=${R_VERSION} from: $(printf '%s' "${_r_available:-<none>}" | command tr '\n' ' ')"
    log_feature_end
    exit 1
fi
log_message "Resolved R ${R_VERSION} to CRAN package version ${_r_cran_version}"

# r-base-dev and r-recommended are built from the same r-base source, so they
# normally share r-base-core's version string — but a binNMU (e.g. `+b1` on
# arch:any r-base-core only) would break that, and apt_install would then fail
# with an opaque "version not found". Check each package's own CRAN listing so
# a mismatch fails here and names the package (#1835). Never resolve them to
# separate versions: the three must come from one r-base build.
for _r_pkg in r-base-dev r-recommended; do
    _r_pkg_available=$(apt-cache madison "${_r_pkg}" 2>/dev/null |
        r_madison_versions "${R_CRAN_SUITE}" "${R_CRAN_REPO_URL}" || true)
    if ! r_version_listed "${_r_cran_version}" "$_r_pkg_available"; then
        log_error "${_r_pkg} is not published at r-base-core's CRAN version ${_r_cran_version} in ${VERSION_CODENAME}-cran${R_VERSION_SHORT}"
        log_error "Available ${_r_pkg} versions: $(printf '%s' "${_r_pkg_available:-<none>}" | command tr '\n' ' ')"
        log_error "CRAN's r-base packages are out of step (e.g. a binNMU on r-base-core only); pin R_VERSION to a release where they match"
        log_feature_end
        exit 1
    fi
done

apt_install \
    r-base-core="${_r_cran_version}" \
    r-base-dev="${_r_cran_version}" \
    r-recommended="${_r_cran_version}"

# Fail closed if any installed R package came from outside CRAN — e.g. the
# origin pin above stopped matching and r-recommended's r-cran-* deps fell back
# to Debian main's higher-sorting revisions (#1834).
# dpkg-query exits non-zero when any pattern matches nothing, so its status
# alone is not a verdict: the helper fails closed on empty output, and on a
# partial listing that lacks an installed r-base-core or r-recommended row
# (#1853, #1891). With no installed rows at all the log says why —
# dpkg-query's own stderr when it printed nothing, or the raw rows when every
# match was not-installed (un/rc).
_r_pkg_status=$(dpkg-query -W -f='${db:Status-Abbrev}|${Package}|${Version}\n' \
    'r-base*' 'r-cran-*' r-recommended 2>/dev/null) || true
if ! _r_non_cran=$(r_packages_all_cran "${VERSION_CODENAME}" <<<"$_r_pkg_status"); then
    log_error "R packages not installed from CRAN (${VERSION_CODENAME}-cran${R_VERSION_SHORT}): $(printf '%s' "${_r_non_cran:-<no installed R packages found>}" | command tr '\n' ' ')"
    if [ -z "$_r_pkg_status" ]; then
        log_error "dpkg-query: $(dpkg-query -W 'r-base*' 'r-cran-*' r-recommended 2>&1 >/dev/null | command tr '\n' ' ' || true)"
    elif [ -z "$_r_non_cran" ]; then
        log_error "dpkg-query matched only packages that are not installed: $(printf '%s' "$_r_pkg_status" | command tr '\n' ' ')"
    fi
    log_feature_end
    exit 1
fi
log_message "All installed R packages are CRAN builds"

# ============================================================================
# Build Dependencies
# ============================================================================
log_message "Installing build dependencies for R packages"

# Install libraries commonly needed for R package compilation
log_message "Installing R package build dependencies..."
apt_install \
    libcurl4-openssl-dev \
    libssl-dev \
    libxml2-dev \
    libfontconfig1-dev \
    libharfbuzz-dev \
    libfribidi-dev \
    libfreetype6-dev \
    libpng-dev \
    libtiff5-dev \
    libjpeg-dev \
    libcairo2-dev

# ============================================================================
# Cache and Path Configuration
# ============================================================================
log_message "Configuring R cache and paths"

# ALWAYS use /cache paths for consistency with other languages
# This will either use cache mount (faster rebuilds) or be created in the image
export R_HOME="/usr/lib/R" # System R installation
export R_LIBS_USER="/cache/r/library"
export R_CACHE_DIR="/cache/r"

# Create cache directories with correct ownership
log_message "Creating R cache directories..."
# Use shared utility for atomic directory creation with correct ownership
# Important: Create parent /cache/r directory first to ensure correct ownership
create_cache_directories "${R_CACHE_DIR}" "${R_LIBS_USER}" "${R_CACHE_DIR}/tmp"

log_message "R library path: ${R_LIBS_USER}"
log_message "R cache directory: ${R_CACHE_DIR}"

# ============================================================================
# Clean Up Build Dependencies (Production Builds Only)
# ============================================================================
if [ "${CLEANUP_BUILD_DEPS}" = "true" ]; then
    log_message "Removing build dependencies (production build)..."

    # Mark runtime libraries as manually installed to prevent autoremove from removing them
    log_command "Marking runtime libraries as manually installed" \
        apt-mark manual \
        libcurl4 \
        libxml2 \
        libfontconfig1 \
        libharfbuzz0b \
        libfribidi0 \
        libfreetype6 \
        libpng16-16 \
        libtiff6 \
        libjpeg62-turbo \
        libcairo2 \
        libssl3 2>/dev/null || true

    # Remove build dependencies for R package compilation, r-base-dev included:
    # it Depends on these -dev libs, so purging them would cascade it away
    # anyway — list it so the purge is deliberate (#1836). Production images
    # install R packages as PPM binaries, which need no compiler; builds that
    # compile from source (INCLUDE_R_DEV / INCLUDE_DEV_TOOLS) skip this block.
    # We keep ca-certificates, wget, gnupg, and dirmngr for runtime operations
    log_command "Removing R package build dependencies" \
        apt-get remove --purge -y \
        r-base-dev \
        libcurl4-openssl-dev \
        libssl-dev \
        libxml2-dev \
        libfontconfig1-dev \
        libharfbuzz-dev \
        libfribidi-dev \
        libfreetype6-dev \
        libpng-dev \
        libtiff5-dev \
        libjpeg-dev \
        libcairo2-dev || true # Don't fail if some packages aren't installed

    # Now safe to remove orphaned dependencies (runtime libs are marked manual)
    log_command "Removing orphaned dependencies" \
        apt-get autoremove -y

    log_command "Cleaning apt cache" \
        apt-get clean

    log_message "✓ Build dependencies removed successfully"
fi

# ============================================================================
# Create symlinks for R binaries
# ============================================================================
log_message "Creating R symlinks..."

# Find R installation directory
R_BIN_DIR="/usr/bin"

# Create /usr/local/bin symlinks for consistency with other languages
for cmd in R Rscript; do
    if [ -f "${R_BIN_DIR}/${cmd}" ]; then
        create_symlink "${R_BIN_DIR}/${cmd}" "/usr/local/bin/${cmd}" "${cmd} command"
    fi
done

# ============================================================================
# System-wide Environment Configuration
# ============================================================================
log_message "Configuring system-wide R environment..."

# Ensure /etc/bashrc.d exists
log_command "Creating bashrc.d directory" \
    mkdir -p /etc/bashrc.d

# Create system-wide R configuration (content in lib/bashrc/r-env.sh)
write_bashrc_content /etc/bashrc.d/40-r.sh "R environment configuration" \
    </tmp/build-scripts/features/lib/bashrc/r-env.sh

log_command "Setting R bashrc script permissions" \
    chmod +x /etc/bashrc.d/40-r.sh

# ============================================================================
# Shell Aliases and Functions
# ============================================================================
log_message "Setting up R aliases and helpers..."

# R aliases and helpers (content in lib/bashrc/r-aliases.sh)
write_bashrc_content /etc/bashrc.d/40-r.sh "R aliases and helpers" \
    </tmp/build-scripts/features/lib/bashrc/r-aliases.sh

# ============================================================================
# Global R Configuration
# ============================================================================
log_message "Creating global R configuration"

# Create system-wide Rprofile
log_command "Creating R config directory" \
    mkdir -p /etc/R
install -m 644 /tmp/build-scripts/features/lib/r/Rprofile.site \
    /etc/R/Rprofile.site

# Create system-wide Renviron
# R_PPM_REPO is read by Rprofile.site (and the r-dev install scripts) to serve
# prebuilt binary packages from Posit Package Manager instead of compiling from
# source. Unquoted heredoc so ${R_PPM_REPO} interpolates.
command cat >/etc/R/Renviron.site <<EOF
# System-wide R environment variables
R_LIBS_USER=/cache/r/library
R_LIBS_SITE=/cache/r/library
R_MAX_NUM_DLLS=150
R_INSTALL_STAGED=FALSE
TMPDIR=/cache/r/tmp
R_PPM_REPO=${R_PPM_REPO}
EOF

# ============================================================================
# Container Startup Scripts
# ============================================================================
log_message "Creating R startup script"

# Create startup directory if it doesn't exist
log_command "Creating container startup directory" \
    mkdir -p /etc/container/first-startup

install -m 755 /tmp/build-scripts/features/lib/r/10-r-setup.sh \
    /etc/container/first-startup/10-r-setup.sh

# ============================================================================
# Verification Script
# ============================================================================
log_message "Creating R verification script..."

install -m 755 /tmp/build-scripts/features/lib/r/test-r.sh \
    /usr/local/bin/test-r

# ============================================================================
# Final Verification
# ============================================================================
log_message "Verifying R installation..."

# Capture the full output rather than piping into `head -n 1`: under pipefail
# head's early exit SIGPIPEs R and fired a spurious "symlink not found" (#1666).
# Assert the installed version matches the pin — the build must not ship a
# different R than R_VERSION claims.
_r_version_line=$(/usr/local/bin/R --version 2>&1) || {
    log_error "/usr/local/bin/R --version failed"
    log_feature_end
    exit 1
}
_r_version_line=${_r_version_line%%$'\n'*}
log_message "Installed: ${_r_version_line}"
if ! r_version_line_matches "${R_VERSION}" "$_r_version_line"; then
    log_error "Installed R does not match R_VERSION=${R_VERSION}: ${_r_version_line}"
    log_feature_end
    exit 1
fi

log_command "Checking Rscript version" \
    /usr/local/bin/Rscript --version

# ============================================================================
# Final ownership fix
# ============================================================================
log_message "Ensuring correct ownership of R directories..."
log_command "Final ownership fix for R cache directories" \
    chown -R "${USER_UID}":"${USER_GID}" "${R_CACHE_DIR}" || true

# Log feature summary
# Export directory paths for feature summary (also defined in bashrc for runtime)
export R_CACHE_DIR="/cache/r"
export R_LIBS_SITE="/cache/r/library"
export R_LIBS_USER="/cache/r/library"
export R_PPM_REPO

log_feature_summary \
    --feature "R" \
    --version "${R_VERSION}" \
    --tools "R,Rscript" \
    --paths "${R_LIBS_USER},${R_LIBS_SITE},${R_CACHE_DIR}" \
    --env "R_LIBS_USER,R_LIBS_SITE,R_CACHE_DIR,R_VERSION,R_PPM_REPO" \
    --commands "R,Rscript,r-version,r-install-packages,r-update-packages,r-clean-cache" \
    --next-steps "Run 'test-r' to verify installation. Use 'R' for interactive console, 'Rscript' for scripts. Install packages with 'r-install-packages <pkg1> <pkg2>'."

# End logging
log_feature_end

log_feature_instructions "test-r" "r"
