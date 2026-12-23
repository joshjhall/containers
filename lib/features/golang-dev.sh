#!/bin/bash
# Go Development Tools - Advanced development utilities for Go
#
# Description:
#   Installs additional development tools for Go programming, including
#   code analysis, testing, benchmarking, and documentation tools. These
#   complement the base Go installation with productivity-enhancing utilities.
#
# Tools Installed:
#   Core Development Tools:
#     - gopls: Official Go language server
#     - dlv: Delve debugger
#     - golangci-lint: Meta linter
#     - goimports: Import formatter
#     - gomodifytags: Modify struct field tags
#     - impl: Generate method stubs for interfaces
#     - goplay: Go playground client
#   Additional Analysis Tools:
#     - staticcheck: Advanced static analysis
#     - gocyclo: Cyclomatic complexity analyzer
#     - ineffassign: Detects ineffectual assignments
#     - revive: Fast, extensible linter
#     - errcheck: Checks for unchecked errors
#     - gosec: Security checker
#     - go-critic: Opinionated code critic
#     - gocognit: Cognitive complexity analyzer
#     - goconst: Find repeated strings
#     - godot: Check comment periods
#     - gomodifytags: Modify struct field tags (already in base)
#     - gotests: Generate tests from functions
#     - gomock: Mocking framework
#     - go-callvis: Visualize call graph
#     - goda: Go dependency analysis
#     - govulncheck: Check for known vulnerabilities
#     - benchstat: Compare benchmark results
#     - pprof: CPU and memory profiler (built-in)
#     - stress: Stress test runner
#     - richgo: Rich test output
#     - goreleaser: Release automation
#     - ko: Container image builder
#     - air: Live reload for Go apps
#     - swag: Swagger documentation generator
#     - mockgen: Generate mocks for interfaces
#     - wire: Dependency injection
#   Documentation:
#     - godoc: Go documentation server
#   Protocol Buffers:
#     - protoc-gen-go: Protocol buffer compiler plugin for Go
#     - protoc-gen-go-grpc: gRPC plugin for Protocol buffers
#
# Requirements:
#   - Go must be installed (via INCLUDE_GOLANG=true)
#
# Versions:
#   - golangci-lint: GOLANGCI_LINT_VERSION below
#   - everything else: lib/golang/go-tools.txt
#
set -euo pipefail

# Default SKIP_LSP_INSTALL if not passed from Dockerfile ARG
SKIP_LSP_INSTALL="${SKIP_LSP_INSTALL:-false}"

# Source standard feature header for user handling
source /tmp/build-scripts/base/feature-header.sh

# Source apt utilities for reliable package installation
source /tmp/build-scripts/base/apt-utils.sh

# Source path utilities for secure PATH management
source /tmp/build-scripts/base/path-utils.sh

# Source GitHub release installer (golangci-lint; includes checksum verification)
source /tmp/build-scripts/features/lib/install-github-release.sh

# Source the pinned `go install` loop and the retry helper it uses
source /tmp/build-scripts/base/retry-utils.sh
source /tmp/build-scripts/features/lib/golang/install-go-tools.sh

# ============================================================================
# Version Configuration
# ============================================================================
GOLANGCI_LINT_VERSION="${GOLANGCI_LINT_VERSION:-2.16.0}"

# The shipped .golangci.yml is in v2 format, which no other major can load.
case "$GOLANGCI_LINT_VERSION" in
    2.*) ;;
    *)
        log_error "GOLANGCI_LINT_VERSION must be a 2.x release (got '${GOLANGCI_LINT_VERSION}')"
        exit 1
        ;;
esac

# Start logging
log_feature_start "Golang Development Tools"

# ============================================================================
# Prerequisites Check
# ============================================================================
require_feature_binary "/usr/local/bin/go" "INCLUDE_GOLANG"

# ============================================================================
# System Dependencies
# ============================================================================
log_message "Installing system dependencies for Go dev tools..."

# Update package lists with retry logic
apt_update

# Install system dependencies with retry logic
# build-essential provides gcc, g++, make needed for CGO compilation
# binutils-gold provides gold linker (ld.gold) required by Go for external linking on ARM64
#   Note: Gold linker is deprecated as of GNU Binutils 2.44 (Feb 2025), but:
#   - Go 1.24 still requires it for external linking on ARM64 (see Go issue #22040)
#   - Debian's official golang-go package installs binutils-gold as a dependency
#   - Still maintained in Debian's security updates
#   - Will be updated when Go officially removes the gold requirement
# graphviz needed for go-callvis
# protobuf-compiler needed for protobuf tools
apt_install \
    build-essential \
    binutils-gold \
    graphviz \
    protobuf-compiler

# ============================================================================
# Go Development Tools Installation
# ============================================================================
log_message "Installing Go development tools via go install..."

# Set up Go environment
export GOPATH="/cache/go"
export GOCACHE="/cache/go-build"
export GOMODCACHE="/cache/go-mod"
export PATH="/usr/local/go/bin:$PATH"
export PATH="${GOPATH}/bin:$PATH"

# Install into the image, not GOPATH/bin: /cache is usually a persistent volume,
# which would hide or lose the binaries this build installs.
export GOBIN="/usr/local/bin"
# Some tools need a newer Go than an overridden GO_VERSION. With "auto", go
# downloads the toolchain such a tool asks for instead of failing.
export GOTOOLCHAIN="auto"

# golangci-lint comes from its release tarball (Tier 2 pinned checksum in
# lib/checksums.json; an unpinned override is checked against the release's own
# checksums file), and a failure aborts the build: the shipped .golangci.yml
# only loads in v2, so the binary and config move together.
install_github_release "golangci-lint" "${GOLANGCI_LINT_VERSION}" \
    "https://github.com/golangci/golangci-lint/releases/download/v${GOLANGCI_LINT_VERSION}" \
    "golangci-lint-${GOLANGCI_LINT_VERSION}-linux-amd64.tar.gz" \
    "golangci-lint-${GOLANGCI_LINT_VERSION}-linux-arm64.tar.gz" \
    "checksums_txt:golangci-lint-${GOLANGCI_LINT_VERSION}-checksums.txt" \
    "extract:golangci-lint"

# Every other tool is pinned in go-tools.txt. A failed install aborts the build.
install_go_tools /tmp/build-scripts/features/lib/golang/go-tools.txt

# ============================================================================
# Shell Aliases and Functions
# ============================================================================
log_message "Setting up Go development helpers..."

# Ensure /etc/bashrc.d exists
log_command "Creating bashrc.d directory" \
    mkdir -p /etc/bashrc.d

# Add golang-dev aliases and helpers (content in lib/bashrc/golang-dev.sh)
write_bashrc_content /etc/bashrc.d/55-golang-dev.sh "Go development tools configuration" \
    </tmp/build-scripts/features/lib/bashrc/golang-dev.sh

log_command "Setting golang-dev bashrc script permissions" \
    chmod +x /etc/bashrc.d/55-golang-dev.sh

# ============================================================================
# Container Startup Scripts
# ============================================================================
log_message "Creating golang-dev startup script..."

log_command "Creating container startup directory" \
    mkdir -p /etc/container/first-startup

command cp /tmp/build-scripts/features/lib/golang/35-golang-dev-setup.sh \
    /etc/container/first-startup/35-golang-dev-setup.sh

log_command "Setting golang-dev startup script permissions" \
    chmod +x /etc/container/first-startup/35-golang-dev-setup.sh

# ============================================================================
# Create default configurations
# ============================================================================
log_message "Creating default Go development configurations..."

# Create directory for templates
log_command "Creating go-dev-templates directory" \
    mkdir -p /etc/go-dev-templates

# Default .golangci.yml
command cp /tmp/build-scripts/features/lib/golang/golangci.yml \
    /etc/go-dev-templates/.golangci.yml

# Default .air.toml
command cp /tmp/build-scripts/features/lib/golang/air.toml \
    /etc/go-dev-templates/.air.toml

# ============================================================================
# Verification Script
# ============================================================================
log_message "Creating golang-dev verification script..."

command cp /tmp/build-scripts/features/lib/golang/test-golang-dev.sh \
    /usr/local/bin/test-golang-dev

log_command "Setting test-golang-dev script permissions" \
    chmod +x /usr/local/bin/test-golang-dev

# ============================================================================
# Final Verification
# ============================================================================
log_message "Verifying key Go development tools..."

if [ "${SKIP_LSP_INSTALL}" != "true" ]; then
    log_command "Checking gopls version" \
        /usr/local/bin/gopls version
fi

log_command "Checking golangci-lint version" \
    /usr/local/bin/golangci-lint version

log_command "Checking staticcheck version" \
    /usr/local/bin/staticcheck -version

log_command "Checking air version" \
    /usr/local/bin/air -v

# Export directory paths for feature summary (also defined in parent golang.sh)
export GOPATH="/cache/go"
export GOCACHE="/cache/go-build"
export GOMODCACHE="/cache/go-mod"

# Log feature summary
log_feature_summary \
    --feature "Go Development Tools" \
    --tools "gopls,dlv,golangci-lint,goimports,gomodifytags,impl,staticcheck,gosec,revive,errcheck,gotests,mockgen,richgo,air,goreleaser,ko,swag,wire,govulncheck" \
    --paths "${GOPATH},${GOCACHE},${GOMODCACHE}" \
    --env "GOPATH,GOCACHE,GOMODCACHE,GOROOT" \
    --commands "gopls,dlv,golangci-lint,goimports,staticcheck,gosec,gotests,mockgen,air,goreleaser,ko,go-lint-all,go-security-check,go-test-coverage,go-live" \
    --next-steps "Run 'test-golang-dev' to check installed tools. Use go-lint-all for comprehensive linting, go-live for hot reload."

# End logging
log_feature_end

log_feature_instructions "test-golang-dev" "golang-development-tools"
