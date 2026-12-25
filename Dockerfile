# syntax=docker/dockerfile:1
# Universal Container Build System
# Version: 4.23.4
# Supports multiple contexts: devcontainer, agents, CI/CD, production

# ============================================================================
# SECURITY WARNING: Never Pass Secrets as Build Arguments
# ============================================================================
# Build arguments are PERMANENTLY STORED in the image and visible in:
#   - Docker build logs (plain text output)
#   - Image history: docker history <image>
#   - Container inspection: docker inspect <container>
#   - Image layer metadata
#
# ❌ NEVER DO THIS:
#   docker build --build-arg API_KEY=secret123 ...
#   docker build --build-arg DATABASE_PASSWORD=pass123 ...
#
# ✅ USE THESE INSTEAD:
#   - Environment variables at runtime:
#       docker run -e API_KEY=secret123 ...
#   - Docker secrets (Swarm/Compose):
#       docker secret create api_key ./api_key.txt
#   - Mounted config files (read-only):
#       docker run -v ./secrets:/secrets:ro ...
#   - Secret management tools:
#       docker run -e OP_SERVICE_ACCOUNT_TOKEN=... ...
#
# For more information, see the Security Best Practices section in README.md
# ============================================================================

# Build arguments for base image selection
ARG BASE_IMAGE=debian:trixie-slim

# ============================================================================
# Luggage Builder — compile the install engine once, reuse in the base stage
# ============================================================================
# The base stage shells out to `luggage install <tool>@<version>` from feature
# scripts (see lib/features/rust.sh). Building luggage here keeps the rust
# toolchain out of the runtime image while still bundling a reproducible
# binary built from the in-tree workspace.
FROM rust:1.99-slim-trixie AS luggage-builder
# Network at build time (#1760, accepted): besides crates.io, this build clones
# https://github.com/joshjhall/containers-db. `repo-baseline` is a workspace git
# dependency used only by stibbons, but cargo resolves git sources for the whole
# workspace even under `-p luggage`. Cargo.lock pins it by SHA, so the fetch is
# reproducible; it does need GitHub reachable and containers-db public.
# Cargo's built-in libgit2 does the fetch, so the slim image needs no `git`.
# Keep .cargo/ out of this stage and do not set CARGO_NET_GIT_FETCH_WITH_CLI:
# .cargo/config.toml sets `git-fetch-with-cli = true`, which needs the `git`
# binary this image lacks. tests/unit/luggage-builder-network.sh pins this
# whole stage (FROM line included, comments ignored) to an approved snapshot,
# so any change fails until someone confirms it cannot bring .cargo/ in or set
# git-fetch-with-cli, then updates the snapshot. Watch the FROM image (an
# earlier stage is inherited whole) and --mount (no type= is a bind mount).
# If the git fetch itself becomes a problem, the escape hatches are building
# from a trimmed manifest that excludes stibbons, or `cargo vendor`-ing the git
# source.
# /usr/local/cargo/git is a cache mount (never a bind mount) so a layer-cache
# miss reuses the containers-db checkout instead of re-cloning it (#1787).
WORKDIR /workspace
COPY Cargo.toml Cargo.lock ./
COPY crates ./crates
RUN --mount=type=cache,target=/usr/local/cargo/registry \
    --mount=type=cache,target=/usr/local/cargo/git \
    --mount=type=cache,target=/workspace/target \
    cargo build --release -p luggage --bin luggage \
    && cp target/release/luggage /tmp/luggage

FROM ${BASE_IMAGE} AS base

# Path to the project root relative to the containers directory
# Default assumes containers is a submodule at project_root/containers
# Override with --build-arg PROJECT_PATH=. when testing containers standalone
ARG PROJECT_PATH=..

# Ensure consistent shell behavior
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
ENV DEBIAN_FRONTEND=noninteractive
ENV TZ=UTC

# Copy all library scripts into image for reliable access
# Since Dockerfile is always in containers/, lib is always ./lib
COPY lib /tmp/build-scripts

# Ship the workflow-scripts-dir.sh resolver into the build tree so the dev-tools
# feature can install it onto PATH. It resolves the librarian `workflow` plugin's
# bundled scripts dir (the same hardened logic the justfile golem recipes use),
# which the container's `golem attach <N>` shell shortcut relies on (#731). Lives
# in bin/, which is otherwise outside the dev-tools build context.
COPY bin/workflow-scripts-dir.sh /tmp/build-scripts/bin/workflow-scripts-dir.sh

# Base system setup - always needed
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    chmod 755 /tmp/build-scripts/base/*.sh && \
    /tmp/build-scripts/base/setup.sh && \
    /tmp/build-scripts/base/setup-bashrc.d.sh

# User setup arguments
ARG USERNAME=developer
ARG USER_UID=1000
ARG USER_GID=$USER_UID
# Sudo policy (three-valued): `scoped` = command-scoped NOPASSWD allowlist
# (recommended for dev), `true` = legacy full NOPASSWD:ALL, `false` = password
# required (default). See lib/base/sudoers.sh and user.sh.
ARG ENABLE_PASSWORDLESS_SUDO=false

# Shell hardening options
# RESTRICT_SHELLS: Limit /etc/shells to bash only (default: true)
# PRODUCTION_MODE: Enable production hardening - nologin for service users (default: false)
ARG RESTRICT_SHELLS=true
ARG PRODUCTION_MODE=false

# Download verification policy
# When true, Tier 4 TOFU (Trust On First Use) checksum fallback is blocked,
# enforcing at least Tier 2 pinned checksums for all downloads.
# Defaults to the value of PRODUCTION_MODE when not explicitly set.
ARG REQUIRE_VERIFIED_DOWNLOADS=
ENV REQUIRE_VERIFIED_DOWNLOADS=${REQUIRE_VERIFIED_DOWNLOADS}

# Build output verbosity
# Values: ERROR (0), WARN (1), INFO (2), DEBUG (3)
# Default: INFO for normal builds, use ERROR for quieter builds
ARG LOG_LEVEL=INFO
ENV LOG_LEVEL=${LOG_LEVEL}

# JSON logging for production environments
# Set to true for structured logging suitable for log aggregation
# Recommended for production: --build-arg ENABLE_JSON_LOGGING=true
ARG ENABLE_JSON_LOGGING=false
ENV ENABLE_JSON_LOGGING=${ENABLE_JSON_LOGGING}

# Audit logging for compliance and security monitoring
# Set to true for security event logging with retention support
# Recommended for: SOC 2, HIPAA, PCI DSS, GDPR, FedRAMP compliance
ARG ENABLE_AUDIT_LOGGING=false
ENV ENABLE_AUDIT_LOGGING=${ENABLE_AUDIT_LOGGING}

# Working directory and project name
ARG PROJECT_NAME=project
ARG WORKING_DIR=/workspace/${PROJECT_NAME}
# Persist WORKING_DIR into the runtime environment. It is consumed by every-boot
# startup scripts (e.g. the codegraph index bootstrap) that need the project
# root but run long after the build ARG scope is gone. Without this, WORKING_DIR
# is unset at runtime and those scripts fall back to $PWD.
ENV WORKING_DIR=${WORKING_DIR}

# Create user - MUST happen before any feature installations that use su
# IMPORTANT: If the base image already uses the requested UID/GID, user.sh will
# automatically find and use alternative values. However, cache mounts in subsequent
# RUN commands still use the original ${USER_UID}/${USER_GID} values from build args.
# This is a Docker limitation - mount options are evaluated at parse time, not runtime.
#
# Cache Strategy: We use /cache/* paths for all feature caches to be username-agnostic.
# This allows the same cache paths to work regardless of the USERNAME build arg.
#
# Impact: If UID conflicts occur, cache directories may have incorrect ownership,
# potentially causing permission errors during builds. The actual builds will still
# work (scripts use the correct UID/GID), but caching may be ineffective.
#
# Workaround: If you encounter cache permission errors, either:
# 1. Use a different USER_UID/USER_GID that doesn't conflict
# 2. Remove the cache mounts for affected features
# 3. Clear the Docker build cache and rebuild
RUN /tmp/build-scripts/base/user.sh ${USERNAME} ${USER_UID} ${USER_GID} ${PROJECT_NAME} ${WORKING_DIR} ${ENABLE_PASSWORDLESS_SUDO}

# Make all feature scripts executable
RUN chmod 755 /tmp/build-scripts/features/*.sh /tmp/build-scripts/base/*.sh

# Apply shell hardening
# Must happen after user creation but before feature installations
RUN RESTRICT_SHELLS=${RESTRICT_SHELLS} \
    PRODUCTION_MODE=${PRODUCTION_MODE} \
    /tmp/build-scripts/base/shell-hardening.sh

# ============================================================================
# Luggage install engine + catalog snapshot
# ============================================================================
# Feature scripts (starting with lib/features/rust.sh, issue #407) delegate
# toolchain installation to `luggage install <tool>@<version>`. The catalog
# is vendored from crates/luggage/testdata/catalog so builds stay
# reproducible from Cargo.lock with no build-time network fetch; a pinned
# containers-db checkout will replace this once that workflow lands.
COPY --from=luggage-builder /tmp/luggage /usr/local/bin/luggage
COPY crates/luggage/testdata/catalog /opt/containers-db
ENV CONTAINERS_DB=/opt/containers-db
RUN mkdir -p /var/log/luggage && chmod 755 /var/log/luggage

# ============================================================================
# LANGUAGE INSTALLATIONS - Grouped with their development tools
# ============================================================================

# Python + Python development tools

# ============================================================================
# LANGUAGES (Production Runtime)
# ============================================================================
# NOTE: Language base runtimes install and may clean up build dependencies
#       in production builds. Dev tools are installed LAST to prevent removal.
# ============================================================================

ARG INCLUDE_PYTHON=false
ARG INCLUDE_PYTHON_DEV=false
ARG PYTHON_VERSION=3.15.3

# Handle optional Python project files only if Python is being installed
# Copy to temp location first since we're running as root and user doesn't exist yet
# The files will be properly placed with correct ownership later
RUN --mount=type=bind,source=.,target=/build_context \
    if [ "${INCLUDE_PYTHON}" = "true" ] || [ "${INCLUDE_PYTHON_DEV}" = "true" ]; then \
    mkdir -p /tmp/python-project-files; \
    if [ -f "/build_context/pyproject.toml" ]; then \
    cp /build_context/pyproject.toml /tmp/python-project-files/; \
    fi; \
    if [ -f "/build_context/poetry.lock" ]; then \
    cp /build_context/poetry.lock /tmp/python-project-files/; \
    fi; \
    if [ -f "/build_context/requirements.txt" ]; then \
    cp /build_context/requirements.txt /tmp/python-project-files/; \
    fi; \
    fi
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_PYTHON}" = "true" ] || [ "${INCLUDE_PYTHON_DEV}" = "true" ]; then \
    PYTHON_VERSION=${PYTHON_VERSION} /tmp/build-scripts/features/python.sh; \
    fi
# Node.js + Node.js development tools
# Note: Installed early as it's a common dependency for other tools
# Also installed for INCLUDE_PYTHON_DEV unless SKIP_LSP_INSTALL=true: pyright
# needs a Node runtime and otherwise downloads an unverified one at runtime.
ARG INCLUDE_NODE=false
ARG INCLUDE_NODE_DEV=false
ARG NODE_VERSION=22
# Skip LSP server installation (for headless agent containers). Declared here,
# before its first use, so the Node condition and every *_dev step see it.
ARG SKIP_LSP_INSTALL=false
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_NODE}" = "true" ] || [ "${INCLUDE_NODE_DEV}" = "true" ] || \
       { [ "${INCLUDE_PYTHON_DEV}" = "true" ] && [ "${SKIP_LSP_INSTALL}" != "true" ]; }; then \
    NODE_VERSION=${NODE_VERSION} /tmp/build-scripts/features/node.sh; \
    fi
# Rust + Rust development tools
ARG INCLUDE_RUST=false
ARG INCLUDE_RUST_DEV=false
ARG RUST_VERSION=1.101.0
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_RUST}" = "true" ] || [ "${INCLUDE_RUST_DEV}" = "true" ]; then \
    RUST_VERSION=${RUST_VERSION} /tmp/build-scripts/features/rust.sh; \
    fi
# Ruby + Ruby development tools
ARG INCLUDE_RUBY=false
ARG INCLUDE_RUBY_DEV=false
ARG RUBY_VERSION=4.0.10
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_RUBY}" = "true" ] || [ "${INCLUDE_RUBY_DEV}" = "true" ]; then \
    RUBY_VERSION=${RUBY_VERSION} /tmp/build-scripts/features/ruby.sh; \
    fi
# R Statistical Computing
ARG INCLUDE_R=false
ARG INCLUDE_R_DEV=false
ARG R_VERSION=4.5.3
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_R}" = "true" ] || [ "${INCLUDE_R_DEV}" = "true" ]; then \
    R_VERSION=${R_VERSION} /tmp/build-scripts/features/r.sh; \
    fi
# Go + Go development tools
ARG INCLUDE_GOLANG=false
ARG INCLUDE_GOLANG_DEV=false
ARG GO_VERSION=1.27.5
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_GOLANG}" = "true" ] || [ "${INCLUDE_GOLANG_DEV}" = "true" ]; then \
    GO_VERSION=${GO_VERSION} /tmp/build-scripts/features/golang.sh; \
    fi
# Mojo
ARG INCLUDE_MOJO=false
ARG INCLUDE_MOJO_DEV=false
ARG MOJO_VERSION=25.4
ARG PIXI_VERSION=0.87.0
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_MOJO}" = "true" ] || [ "${INCLUDE_MOJO_DEV}" = "true" ]; then \
    MOJO_VERSION=${MOJO_VERSION} PIXI_VERSION=${PIXI_VERSION} /tmp/build-scripts/features/mojo.sh; \
    fi
# Java
# Note: Java is auto-triggered when Kotlin or Android features are enabled
ARG INCLUDE_JAVA=false
ARG INCLUDE_JAVA_DEV=false
ARG JAVA_VERSION=21
ARG INCLUDE_KOTLIN=false
ARG INCLUDE_KOTLIN_DEV=false
ARG INCLUDE_ANDROID=false
ARG INCLUDE_ANDROID_DEV=false
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_JAVA}" = "true" ] || [ "${INCLUDE_JAVA_DEV}" = "true" ] || \
       [ "${INCLUDE_KOTLIN}" = "true" ] || [ "${INCLUDE_KOTLIN_DEV}" = "true" ] || \
       [ "${INCLUDE_ANDROID}" = "true" ] || [ "${INCLUDE_ANDROID_DEV}" = "true" ]; then \
    JAVA_VERSION=${JAVA_VERSION} /tmp/build-scripts/features/java.sh; \
    fi

# Kotlin (Java auto-triggered above)
ARG KOTLIN_VERSION=2.5.0
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_KOTLIN}" = "true" ] || [ "${INCLUDE_KOTLIN_DEV}" = "true" ]; then \
    KOTLIN_VERSION=${KOTLIN_VERSION} /tmp/build-scripts/features/kotlin.sh; \
    fi

# Android SDK (Java auto-triggered above)
ARG ANDROID_CMDLINE_TOOLS_VERSION=15859902
ARG ANDROID_API_LEVELS=34,35
ARG ANDROID_NDK_VERSION=30.0.16248370
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_ANDROID}" = "true" ] || [ "${INCLUDE_ANDROID_DEV}" = "true" ]; then \
    ANDROID_CMDLINE_TOOLS_VERSION=${ANDROID_CMDLINE_TOOLS_VERSION} \
    ANDROID_API_LEVELS=${ANDROID_API_LEVELS} \
    ANDROID_NDK_VERSION=${ANDROID_NDK_VERSION} \
    /tmp/build-scripts/features/android.sh; \
    fi

# ============================================================================
# SUPPORT TOOLS
# ============================================================================

# Docker CLI and tools
ARG INCLUDE_DOCKER=false
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_DOCKER}" = "true" ]; then \
    /tmp/build-scripts/features/docker.sh; \
    fi
# 1Password CLI
ARG INCLUDE_OP=false
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_OP}" = "true" ]; then \
    /tmp/build-scripts/features/op-cli.sh; \
    fi
# Mise polyglot runtime version manager
ARG INCLUDE_MISE=false
ARG MISE_VERSION=2026.12.18
RUN if [ "${INCLUDE_MISE}" = "true" ]; then \
    MISE_VERSION=${MISE_VERSION} /tmp/build-scripts/features/mise.sh; \
    fi
# ============================================================================
# AI/ML TOOLS
# ============================================================================

# AI/ML TOOLS
# ============================================================================

# Ollama
# Note: Ollama models can be very large (GB+), so cache mount is optional
# Consider using a volume mount for /cache/ollama in production
ARG INCLUDE_OLLAMA=false
RUN if [ "${INCLUDE_OLLAMA}" = "true" ]; then \
    /tmp/build-scripts/features/ollama.sh; \
    fi
# ============================================================================
# DATABASE TOOLS
# ============================================================================

ARG INCLUDE_POSTGRES_CLIENT=false
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_POSTGRES_CLIENT}" = "true" ]; then \
    /tmp/build-scripts/features/postgres-client.sh; \
    fi
ARG INCLUDE_REDIS_CLIENT=false
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_REDIS_CLIENT}" = "true" ]; then \
    /tmp/build-scripts/features/redis-client.sh; \
    fi
ARG INCLUDE_SQLITE_CLIENT=false
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_SQLITE_CLIENT}" = "true" ]; then \
    /tmp/build-scripts/features/sqlite-client.sh; \
    fi
# ============================================================================
# CLOUD AND INFRASTRUCTURE TOOLS
# ============================================================================

# Kubernetes tools
ARG INCLUDE_KUBERNETES=false
ARG KUBECTL_VERSION=1.37.4
ARG K9S_VERSION=0.60.0
ARG KREW_VERSION=0.5.0
ARG HELM_VERSION=4.3.3
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_KUBERNETES}" = "true" ]; then \
    KUBECTL_VERSION=${KUBECTL_VERSION} K9S_VERSION=${K9S_VERSION} KREW_VERSION=${KREW_VERSION} HELM_VERSION=${HELM_VERSION} \
    /tmp/build-scripts/features/kubernetes.sh; \
    fi
# AWS CLI
ARG INCLUDE_AWS=false
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_AWS}" = "true" ]; then \
    /tmp/build-scripts/features/aws.sh; \
    fi
# Terraform
ARG INCLUDE_TERRAFORM=false
ARG TERRAGRUNT_VERSION=1.2.4
ARG TFDOCS_VERSION=0.25.1
ARG TFLINT_VERSION=0.66.0
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_TERRAFORM}" = "true" ]; then \
    TERRAGRUNT_VERSION=${TERRAGRUNT_VERSION} TFDOCS_VERSION=${TFDOCS_VERSION} TFLINT_VERSION=${TFLINT_VERSION} \
    /tmp/build-scripts/features/terraform.sh; \
    fi
# Google Cloud SDK
ARG INCLUDE_GCLOUD=false
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_GCLOUD}" = "true" ]; then \
    /tmp/build-scripts/features/gcloud.sh; \
    fi
# Cloudflare tools
ARG INCLUDE_CLOUDFLARE=false
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_CLOUDFLARE}" = "true" ]; then \
    /tmp/build-scripts/features/cloudflare.sh; \
    fi

# ============================================================================
# LANGUAGE DEVELOPMENT TOOLS
# ============================================================================
# NOTE: Installed after production layers to ensure build dependencies
#       are not cleaned up when INCLUDE_DEV_TOOLS or INCLUDE_*_DEV is set.
# ============================================================================

RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_PYTHON_DEV}" = "true" ]; then \
    SKIP_LSP_INSTALL=${SKIP_LSP_INSTALL} /tmp/build-scripts/features/python-dev.sh; \
    fi
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_NODE_DEV}" = "true" ]; then \
    SKIP_LSP_INSTALL=${SKIP_LSP_INSTALL} /tmp/build-scripts/features/node-dev.sh; \
    fi
# rust-dev tool version overrides (#1798). EMPTY defaults on purpose: the script's
# ${VAR:-default} treats empty as unset, so the pinned default lives only in
# lib/features/rust-dev.sh (where auto-patch bumps it). Set one via --build-arg / compose
# build.args to pin a tool; declared ARGs reach the RUN env automatically.
# Overrides still pass download verification. Guarded by
# tests/unit/dev-tool-version-args.sh.
ARG CARGO_BINSTALL_VERSION=
ARG TREE_SITTER_CLI_VERSION=
ARG CARGO_WATCH_VERSION=
ARG CARGO_EXPAND_VERSION=
ARG CARGO_MODULES_VERSION=
ARG CARGO_OUTDATED_VERSION=
ARG CARGO_SWEEP_VERSION=
ARG CARGO_AUDIT_VERSION=
ARG CARGO_DENY_VERSION=
ARG CARGO_GEIGER_VERSION=
ARG CARGO_MACHETE_VERSION=
ARG NEXTEST_VERSION=
ARG LLVM_COV_VERSION=
ARG BACON_VERSION=
ARG TOKEI_VERSION=
ARG HYPERFINE_CARGO_VERSION=
ARG JUST_CARGO_VERSION=
ARG SCCACHE_VERSION=
ARG MDBOOK_VERSION=
ARG CARGO_RELEASE_VERSION=
ARG TAPLO_CLI_VERSION=
ARG MOLD_VERSION=
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_RUST_DEV}" = "true" ]; then \
    /tmp/build-scripts/features/rust-dev.sh; \
    fi
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_RUBY_DEV}" = "true" ]; then \
    SKIP_LSP_INSTALL=${SKIP_LSP_INSTALL} /tmp/build-scripts/features/ruby-dev.sh; \
    fi
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_R_DEV}" = "true" ]; then \
    /tmp/build-scripts/features/r-dev.sh; \
    fi
# golang-dev version override: same empty-default contract as rust-dev above (#1798).
ARG GOLANGCI_LINT_VERSION=
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_GOLANG_DEV}" = "true" ]; then \
    SKIP_LSP_INSTALL=${SKIP_LSP_INSTALL} /tmp/build-scripts/features/golang-dev.sh; \
    fi
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_MOJO_DEV}" = "true" ]; then \
    ARCH=$(dpkg --print-architecture); \
    if [ "$ARCH" = "amd64" ]; then \
    /tmp/build-scripts/features/mojo-dev.sh; \
    else \
    echo "Warning: Skipping Mojo dev tools - only supported on x86_64/amd64 (current: $ARCH)"; \
    fi; \
    fi
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_JAVA_DEV}" = "true" ]; then \
    /tmp/build-scripts/features/java-dev.sh; \
    fi
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_KOTLIN_DEV}" = "true" ]; then \
    SKIP_LSP_INSTALL=${SKIP_LSP_INSTALL} /tmp/build-scripts/features/kotlin-dev.sh; \
    fi
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_ANDROID_DEV}" = "true" ]; then \
    SKIP_LSP_INSTALL=${SKIP_LSP_INSTALL} ANDROID_API_LEVELS=${ANDROID_API_LEVELS} /tmp/build-scripts/features/android-dev.sh; \
    fi

# ============================================================================
# GENERAL DEVELOPMENT TOOLS (MUST BE LAST!)
# ============================================================================
# NOTE: General dev-tools installs build-essential and related packages.
#       This MUST come after all language installations to prevent build
#       dependencies from being cleaned up by production language builds.
# ============================================================================

# General development tools
ARG INCLUDE_DEV_TOOLS=false
# Extra Claude Code plugins to install (comma-separated, e.g., "stripe,posthog,vercel")
ARG CLAUDE_EXTRA_PLUGINS=""
# Extra MCP servers to install (comma-separated, e.g., "brave-search,memory,fetch")
ARG CLAUDE_EXTRA_MCPS=""
# Extra skills to install (comma-separated, additive, e.g., "my-skill")
ARG CLAUDE_EXTRA_SKILLS=""
# Extra agents to install (comma-separated, additive, e.g., "my-agent")
ARG CLAUDE_EXTRA_AGENTS=""
# Claude Code release channel: latest (default) or stable
ARG CLAUDE_CHANNEL=latest
# Librarian plugin marketplace pin (version contract; tracked by check-versions).
# Must be a *signed release tag* (v0.4.0+): the build fetches the signed release
# tarball and verifies it with cosign before install (fail-closed, #671).
ARG LIBRARIAN_REF=v0.24.0
# Librarian plugins to install from the local marketplace (comma-separated).
# When unset, all defaults install. Set to empty "" to install none.
ARG CLAUDE_LIBRARIAN_PLUGINS
# Component override lists — define the FULL set of components to install
# When unset (default), all defaults are installed. Set to empty "" to install none.
ARG CLAUDE_PLUGINS
ARG CLAUDE_MCPS
ARG CLAUDE_SKILLS
# Host-event forwarding feature (opt-in, build-time). When true, the
# claude-host-event.sh forwarder is staged and wired into settings.json at
# runtime, reporting Claude agent state to a host monitor's local HTTP bridge
# (tune the target with NOTCHBAR_AGENTS_HOST/PORT). Default images stay clean;
# build with =true for images that run under a host monitor. Rebuild to toggle.
ARG INCLUDE_HOST_EVENTS=false
# dev-tools tool version overrides (#1798). EMPTY defaults on purpose: the script's
# ${VAR:-default} treats empty as unset, so the pinned default lives only in
# lib/features/dev-tools.sh (where auto-patch bumps it). Set one via --build-arg / compose
# build.args to pin a tool; declared ARGs reach the RUN env automatically.
# Overrides still pass download verification. Guarded by
# tests/unit/dev-tool-version-args.sh.
# SHELLCHECK_VERSION is CI-only (not installed in the image), so not forwarded.
ARG DUF_VERSION=
ARG DIRENV_VERSION=
ARG ENTR_VERSION=
ARG MKCERT_VERSION=
ARG GLAB_VERSION=
ARG LAZYGIT_VERSION=
ARG DELTA_VERSION=
ARG ACT_VERSION=
ARG GITCLIFF_VERSION=
ARG BIOME_VERSION=
ARG TAPLO_VERSION=
ARG JUST_VERSION=
ARG EZA_VERSION=
ARG UV_VERSION=
ARG LEFTHOOK_VERSION=
ARG GITLEAKS_VERSION=
ARG RUMDL_VERSION=
ARG DPRINT_VERSION=
ARG OSV_SCANNER_VERSION=
ARG YQ_VERSION=
ARG SD_VERSION=
ARG DUA_VERSION=
ARG HYPERFINE_VERSION=
ARG VALE_VERSION=
ARG TYPOS_VERSION=
ARG SHFMT_VERSION=
ARG CONFORM_VERSION=
ARG HADOLINT_VERSION=
ARG ACTIONLINT_VERSION=
ARG CODEGRAPH_VERSION=
ARG AGNIX_VERSION=
ARG JSONC_PARSER_VERSION=
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_DEV_TOOLS}" = "true" ]; then \
    INCLUDE_PYTHON_DEV=${INCLUDE_PYTHON_DEV} \
    INCLUDE_NODE_DEV=${INCLUDE_NODE_DEV} \
    INCLUDE_RUST_DEV=${INCLUDE_RUST_DEV} \
    INCLUDE_RUBY_DEV=${INCLUDE_RUBY_DEV} \
    INCLUDE_GOLANG_DEV=${INCLUDE_GOLANG_DEV} \
    INCLUDE_JAVA_DEV=${INCLUDE_JAVA_DEV} \
    INCLUDE_KOTLIN_DEV=${INCLUDE_KOTLIN_DEV} \
    INCLUDE_ANDROID_DEV=${INCLUDE_ANDROID_DEV} \
    CLAUDE_EXTRA_PLUGINS=${CLAUDE_EXTRA_PLUGINS} \
    CLAUDE_EXTRA_MCPS=${CLAUDE_EXTRA_MCPS} \
    CLAUDE_EXTRA_SKILLS=${CLAUDE_EXTRA_SKILLS} \
    CLAUDE_EXTRA_AGENTS=${CLAUDE_EXTRA_AGENTS} \
    CLAUDE_PLUGINS="${CLAUDE_PLUGINS}" \
    CLAUDE_MCPS="${CLAUDE_MCPS}" \
    CLAUDE_SKILLS="${CLAUDE_SKILLS}" \
    CLAUDE_LIBRARIAN_PLUGINS="${CLAUDE_LIBRARIAN_PLUGINS}" \
    INCLUDE_DOCKER=${INCLUDE_DOCKER} \
    INCLUDE_KUBERNETES=${INCLUDE_KUBERNETES} \
    INCLUDE_TERRAFORM=${INCLUDE_TERRAFORM} \
    INCLUDE_AWS=${INCLUDE_AWS} \
    INCLUDE_GCLOUD=${INCLUDE_GCLOUD} \
    INCLUDE_CLOUDFLARE=${INCLUDE_CLOUDFLARE} \
    SKIP_LSP_INSTALL=${SKIP_LSP_INSTALL} \
    /tmp/build-scripts/features/dev-tools.sh; \
    fi

# Cron daemon for scheduled tasks
# Automatically installed when INCLUDE_RUST_DEV, INCLUDE_DEV_TOOLS, or INCLUDE_BINDFS is enabled
# INCLUDE_BINDFS is declared HERE, not with the bindfs RUN below: an ARG expands
# empty before its declaration, so declaring it after this RUN silently dropped
# cron from bindfs-only images and left /etc/cron.d/fuse-cleanup with no daemon
# (#976). Guarded by tests/unit/features/cron.sh.
ARG INCLUDE_CRON=false
ARG INCLUDE_BINDFS=false
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_CRON}" = "true" ] || [ "${INCLUDE_RUST_DEV}" = "true" ] || \
       [ "${INCLUDE_DEV_TOOLS}" = "true" ] || [ "${INCLUDE_BINDFS}" = "true" ]; then \
    /tmp/build-scripts/features/cron.sh; \
    fi

# Bindfs FUSE overlay for host bind mount permission fixes
# Automatically installed when INCLUDE_DEV_TOOLS is enabled
# Fixes macOS VirtioFS permission issues; requires --cap-add SYS_ADMIN --device /dev/fuse at runtime
# (ARG INCLUDE_BINDFS is declared above the cron RUN, which also reads it.)
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_BINDFS}" = "true" ] || [ "${INCLUDE_DEV_TOOLS}" = "true" ]; then \
    /tmp/build-scripts/features/bindfs.sh; \
    fi

# Claude Code setup (CLI, plugins, MCP servers)
# Runs after dev-tools.sh to use the enabled-features.conf it creates
RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    if [ "${INCLUDE_DEV_TOOLS}" = "true" ]; then \
    INCLUDE_PYTHON_DEV=${INCLUDE_PYTHON_DEV} \
    INCLUDE_NODE_DEV=${INCLUDE_NODE_DEV} \
    INCLUDE_RUST_DEV=${INCLUDE_RUST_DEV} \
    INCLUDE_KOTLIN_DEV=${INCLUDE_KOTLIN_DEV} \
    CLAUDE_EXTRA_PLUGINS=${CLAUDE_EXTRA_PLUGINS} \
    CLAUDE_EXTRA_MCPS=${CLAUDE_EXTRA_MCPS} \
    CLAUDE_EXTRA_SKILLS=${CLAUDE_EXTRA_SKILLS} \
    CLAUDE_EXTRA_AGENTS=${CLAUDE_EXTRA_AGENTS} \
    CLAUDE_PLUGINS="${CLAUDE_PLUGINS}" \
    CLAUDE_MCPS="${CLAUDE_MCPS}" \
    CLAUDE_SKILLS="${CLAUDE_SKILLS}" \
    CLAUDE_LIBRARIAN_PLUGINS="${CLAUDE_LIBRARIAN_PLUGINS}" \
    LIBRARIAN_REF=${LIBRARIAN_REF} \
    CLAUDE_CHANNEL=${CLAUDE_CHANNEL} \
    SKIP_LSP_INSTALL=${SKIP_LSP_INSTALL} \
    INCLUDE_HOST_EVENTS=${INCLUDE_HOST_EVENTS} \
    /tmp/build-scripts/features/claude-code-setup.sh; \
    fi

# Keyboard bindings (readline/inputrc configuration for terminal shortcuts)
# KEYBINDING_PROFILE options: iterm (default), xterm, minimal
ARG INCLUDE_KEYBINDINGS=false
ARG KEYBINDING_PROFILE=iterm
RUN if [ "${INCLUDE_KEYBINDINGS}" = "true" ]; then \
    KEYBINDING_PROFILE=${KEYBINDING_PROFILE} /tmp/build-scripts/features/keybindings.sh; \
    fi

# Set up startup script system
RUN /tmp/build-scripts/base/setup-startup.sh

# Set up comprehensive PATH configuration
RUN /tmp/build-scripts/base/setup-paths.sh

# Copy entrypoint script
COPY lib/runtime/entrypoint.sh /usr/local/bin/entrypoint
RUN chmod 755 /usr/local/bin/entrypoint

# Copy healthcheck script
COPY bin/healthcheck.sh /usr/local/bin/healthcheck
RUN chmod 755 /usr/local/bin/healthcheck

# Copy shell completion test utility
COPY bin/test-completions.sh /usr/local/bin/test-completions
RUN chmod 755 /usr/local/bin/test-completions

# Copy case-sensitivity detection utility
COPY bin/detect-case-sensitivity.sh /usr/local/bin/detect-case-sensitivity.sh
RUN chmod 755 /usr/local/bin/detect-case-sensitivity.sh

# Copy setup commands and sourceable helpers
COPY lib/runtime/commands/_source-env-secrets /usr/local/bin/_source-env-secrets
COPY lib/runtime/commands/_wait-for-op-cache /usr/local/bin/_wait-for-op-cache
COPY lib/runtime/commands/_git-email-placeholder /usr/local/bin/_git-email-placeholder
COPY lib/runtime/commands/setup-git /usr/local/bin/setup-git
COPY lib/runtime/commands/setup-gh /usr/local/bin/setup-gh
COPY lib/runtime/commands/setup-glab /usr/local/bin/setup-glab
COPY lib/runtime/commands/recover-entrypoint /usr/local/bin/recover-entrypoint
COPY lib/runtime/commands/fix-docker-socket /usr/local/bin/fix-docker-socket
COPY lib/runtime/commands/unwedge-worktree /usr/local/bin/unwedge-worktree
COPY lib/runtime/commands/artifact-dir /usr/local/bin/artifact-dir
COPY lib/runtime/commands/with-op-secrets /usr/local/bin/with-op-secrets
# Fixed-purpose privileged chown wrappers for command-scoped sudo (issue #675).
# Installed to /usr/local/sbin — they hardcode their /cache and /run targets, so
# the scoped sudoers grant can allow them without granting a bare `chown`.
COPY lib/runtime/commands/reconcile-cache-owner /usr/local/sbin/reconcile-cache-owner
COPY lib/runtime/commands/reconcile-run-owner /usr/local/sbin/reconcile-run-owner
RUN chmod 755 /usr/local/bin/_source-env-secrets /usr/local/bin/_wait-for-op-cache \
    /usr/local/bin/_git-email-placeholder \
    /usr/local/bin/setup-git /usr/local/bin/setup-gh /usr/local/bin/setup-glab \
    /usr/local/bin/recover-entrypoint /usr/local/bin/fix-docker-socket \
    /usr/local/bin/unwedge-worktree /usr/local/bin/artifact-dir \
    /usr/local/bin/with-op-secrets \
    /usr/local/sbin/reconcile-cache-owner /usr/local/sbin/reconcile-run-owner

# Print TOFU download summary (if any Tier 4 fallbacks occurred during build)
RUN /bin/bash -c 'source /tmp/build-scripts/base/logging.sh && \
    source /tmp/build-scripts/base/checksum-verification.sh && \
    print_tofu_summary' 2>&1 || true

# Clean up build scripts but keep runtime scripts and shared utilities
RUN cp -r /tmp/build-scripts/runtime /opt/container-runtime && \
    cp -r /tmp/build-scripts/shared /opt/container-runtime/shared && \
    chmod -R +rx /opt/container-runtime && \
    rm -rf /tmp/build-scripts

# Install check-build-logs script if it exists
RUN if [ -f /opt/container-runtime/check-build-logs.sh ]; then \
    cp /opt/container-runtime/check-build-logs.sh /usr/local/bin/check-build-logs.sh && \
    chmod 755 /usr/local/bin/check-build-logs.sh; \
    fi

# Put check-installed-versions on PATH. A symlink, not a copy: the script
# resolves lib/version-api.sh relative to its real location (#1411).
RUN if [ -f /opt/container-runtime/check-installed-versions.sh ]; then \
    ln -sf /opt/container-runtime/check-installed-versions.sh /usr/local/bin/check-installed-versions.sh; \
    fi

# Install project health check startup script
RUN if [ -f /opt/container-runtime/40-project-health-check.sh ]; then \
    cp /opt/container-runtime/40-project-health-check.sh /etc/container/startup/40-project-health-check.sh && \
    chmod 755 /etc/container/startup/40-project-health-check.sh; \
    fi

# Install workspace filesystem health startup script (core.ignorecase alignment
# on case-insensitive host mounts + stale symlink attribute repair). Only the
# script is copied here; it sources its fragments (workspace-fs-health-
# {repo-tree,worktrees,discovery}.sh, #1090/#1918) from the fixed directory
# /opt/container-runtime/lib, which the runtime-tree copy above already
# installs. The cron and on-demand legs exec this same installed script, so
# they need nothing extra.
RUN if [ -f /opt/container-runtime/42-workspace-fs-health.sh ]; then \
    cp /opt/container-runtime/42-workspace-fs-health.sh /etc/container/startup/42-workspace-fs-health.sh && \
    chmod 755 /etc/container/startup/42-workspace-fs-health.sh; \
    fi

# The stale-symlink decay the script above repairs is time-driven, not
# boot-driven — a long-lived container drifts back into the broken state with
# nothing left to re-trigger the repair (issue #794). So the same script also
# gets an hourly cron leg and an on-demand command.
RUN if [ -f /opt/container-runtime/workspace-fs-health-cron.sh ]; then \
    cp /opt/container-runtime/workspace-fs-health-cron.sh /usr/local/bin/workspace-fs-health-cron && \
    chmod 755 /usr/local/bin/workspace-fs-health-cron; \
    fi; \
    if [ -f /opt/container-runtime/workspace-fs-health-run.sh ]; then \
    cp /opt/container-runtime/workspace-fs-health-run.sh /usr/local/bin/workspace-fs-health && \
    chmod 755 /usr/local/bin/workspace-fs-health; \
    fi

# Shared .fuse_hidden* garbage collector (issue #948). Both the boot pass
# (lib/runtime/lib/setup-bindfs.sh) and the 10-minute cron pass installed by
# lib/features/bindfs.sh delegate to this one script; they used to carry two
# copies of the walk that had drifted on their root and their depth bound.
# Installed unconditionally rather than gated on INCLUDE_BINDFS, and that is a
# decision, not an oversight (issue #954). The boot pass is not gated either:
# entrypoint.sh sources lib/runtime/lib/setup-bindfs.sh behind a bare [ -f ]
# check on a runtime lib this file copies unconditionally, so the GC is CALLED on
# every image. Its missing-binary branch reports rather than skips, by design
# (#951, because a silent skip is indistinguishable from a clean run) — so
# gating this install would trade ~10 KB for a permanent "FUSE cleanup skipped"
# warning at boot on every non-bindfs container.
# Enforced by test_no_bindfs_without_flag in tests/integration/builds/test_bindfs.sh,
# which asserts the GC is present AND runs in a build with no bindfs.
RUN if [ -f /opt/container-runtime/fuse-cleanup.sh ]; then \
    cp /opt/container-runtime/fuse-cleanup.sh /usr/local/bin/fuse-cleanup && \
    chmod 755 /usr/local/bin/fuse-cleanup; \
    fi

# Hourly cron entry for that repair. Only written when the cron feature is
# installed; without it the boot run and the on-demand command still work.
# Minute 17 rather than 0 to stay off the top-of-hour pile-up with other jobs.
# The wrapper is a silent no-op whenever the boot run left no env snapshot
# (SKIP_CASE_CHECK=true, or no repo mounted), so this costs nothing when idle.
#
# The user column is deliberately `root`, NOT ${USERNAME} — do not "fix" it
# back. This file is written at build time, but the runtime user is not knowable
# then: editors remap it (Zed adopts the host UID, VS Code keeps 1000). A baked
# ${USERNAME} that no longer matches fails SILENTLY — the build-time user still
# exists, so cron runs the job as it, HOME points at the wrong home, the env
# snapshot is not found, and the job exits 0 doing nothing. The wrapper instead
# resolves the container user hourly and drops to it itself (issue #800).
RUN if command -v cron > /dev/null 2>&1; then \
    mkdir -p /etc/cron.d && \
    printf '%s\n' \
    '# Workspace filesystem health - repair stale symlink attributes (issue #794)' \
    '# Re-runs the boot-time repair hourly, because the virtiofs attribute decay' \
    '# it fixes is a function of uptime. Silent and idempotent when healthy.' \
    '# Disable with SKIP_CASE_CHECK=true (the boot run then removes the env' \
    '# snapshot this job requires, so it becomes a no-op).' \
    '#' \
    '# Runs as root and drops to the container user resolved at RUN time; a' \
    '# build-time username here would silently never run (issue #800).' \
    '# Output is appended to /var/log/workspace-fs-health.log, group-owned by' \
    '# the container user so a plain `tail` works without sudo. NOT piped to' \
    '# logger: these images ship no syslog daemon, so there is no /dev/log to' \
    '# receive it and logger would discard the message and still exit 0 - the' \
    '# same silent-failure class this entry exists to fix. A plain redirect' \
    '# also keeps cron seeing the job own exit status rather than a pipeline.' \
    '' \
    'SHELL=/bin/bash' \
    'PATH=/usr/local/bin:/usr/bin:/bin' \
    'MAILTO=""' \
    '' \
    '17 * * * * root /usr/local/bin/workspace-fs-health-cron >> /var/log/workspace-fs-health.log 2>&1' \
    > /etc/cron.d/workspace-fs-health && \
    chmod 644 /etc/cron.d/workspace-fs-health && \
    touch /var/log/workspace-fs-health.log && \
    chgrp "${USERNAME}" /var/log/workspace-fs-health.log && \
    chmod 640 /var/log/workspace-fs-health.log; \
    fi

# Install init-env cleanup startup script
RUN if [ -f /opt/container-runtime/05-cleanup-init-env.sh ]; then \
    cp /opt/container-runtime/05-cleanup-init-env.sh /etc/container/startup/05-cleanup-init-env.sh && \
    chmod 755 /etc/container/startup/05-cleanup-init-env.sh; \
    fi

# Install every-boot Docker socket reconcile startup script (issue #674)
RUN if [ -f /opt/container-runtime/10-fix-docker-socket.sh ]; then \
    cp /opt/container-runtime/10-fix-docker-socket.sh /etc/container/startup/10-fix-docker-socket.sh && \
    chmod 755 /etc/container/startup/10-fix-docker-socket.sh; \
    fi

# Install secret loading startup script
RUN if [ -f /opt/container-runtime/secrets/50-load-secrets.sh ]; then \
    cp /opt/container-runtime/secrets/50-load-secrets.sh /etc/container/startup/50-load-secrets.sh && \
    chmod 755 /etc/container/startup/50-load-secrets.sh; \
    fi

# Install every-boot git identity startup script (issue #785).
# Ordered after 45-op-secrets.sh so OP_*_REF values are resolved before
# setup-git reads GIT_USER_NAME / GIT_USER_EMAIL — postStartCommand races the
# entrypoint under Zed and cannot guarantee that ordering.
RUN if [ -f /opt/container-runtime/60-setup-git.sh ]; then \
    cp /opt/container-runtime/60-setup-git.sh /etc/container/startup/60-setup-git.sh && \
    chmod 755 /etc/container/startup/60-setup-git.sh; \
    fi

# Install the pre-secrets credential-provider hook runner (issue #1711).
# Numbered 30 so it runs before 35-claude-auth-watcher, 45-op-secrets and
# 60-setup-git; a no-op unless a project configures a hook.
RUN if [ -f /opt/container-runtime/30-credential-setup.sh ]; then \
    cp /opt/container-runtime/30-credential-setup.sh /etc/container/startup/30-credential-setup.sh && \
    chmod 755 /etc/container/startup/30-credential-setup.sh; \
    fi

# Create audit log directory with secure permissions (when audit logging enabled)
# Directory is writable by root only, logs have restricted read access
RUN mkdir -p /var/log/audit && \
    chmod 750 /var/log/audit

# Switch to user
USER ${USERNAME}
WORKDIR ${WORKING_DIR}

# Set up environment
# Note: Many paths are set dynamically by feature scripts based on /cache availability
# The scripts will configure the correct paths in ~/.bashrc.d files

# Core PATH for all users (feature scripts add their specific paths)
# This ensures basic functionality even in non-interactive shells
ENV PATH="/home/${USERNAME}/.local/bin:/usr/local/bin:/usr/bin:/bin:${PATH}"

# Java environment variables (consistent across installations)
ENV JAVA_HOME="/usr/lib/jvm/default-java"

# Kotlin environment variables (for version pinning and tooling)
ENV KOTLIN_VERSION=${KOTLIN_VERSION}
ENV KOTLIN_HOME="/opt/kotlin"

# Android SDK environment variables (for version pinning and tooling)
ENV ANDROID_HOME="/opt/android-sdk"
ENV ANDROID_SDK_ROOT="/opt/android-sdk"
ENV ANDROID_CMDLINE_TOOLS_VERSION=${ANDROID_CMDLINE_TOOLS_VERSION}
ENV ANDROID_API_LEVELS=${ANDROID_API_LEVELS}
ENV ANDROID_NDK_VERSION=${ANDROID_NDK_VERSION}

# Python environment variables (for tools that don't read shell config)
ENV POETRY_VIRTUALENVS_IN_PROJECT=true
ENV POETRY_NO_INTERACTION=1

# Google Cloud SDK environment variables
ENV CLOUDSDK_PYTHON="/usr/bin/python3"

# R environment variables (consistent across installations)
ENV R_LIBS_SITE="/usr/local/lib/R/site-library"

# Terminal settings (for better tool output)
ENV TERM=xterm-256color
ENV COLORTERM=truecolor

# Ensure non-interactive shells get proper environment
ENV BASH_ENV=/etc/bash_env

# Note on dynamic paths:
# The following are set by feature scripts based on /cache availability:
# - CARGO_HOME, RUSTUP_HOME (Rust)
# - GOPATH, GOCACHE (Go)
# - PIP_CACHE_DIR, POETRY_CACHE_DIR (Python)
# - npm_config_cache, YARN_CACHE_FOLDER, PNPM_STORE_DIR (Node.js)
# - TF_PLUGIN_CACHE_DIR (Terraform)
# - OLLAMA_MODELS (Ollama)
# - Ruby gem/bundle paths
# These are configured in shell initialization files and will be available
# in interactive sessions. For non-interactive use, explicitly set these
# environment variables or source the shell configuration.

# Set entrypoint with tini as init system
# Tini ensures proper zombie process reaping and signal forwarding
# This is critical for long-running containers where child processes may become orphaned
# (e.g., pre-commit hooks spawning git subprocesses)
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/entrypoint"]

# Default command
CMD ["/bin/bash"]

# Health check
# Runs every 30 seconds, allows 3 retries before marking unhealthy
# Uses quick mode to minimize overhead
HEALTHCHECK --interval=30s --timeout=10s --retries=3 --start-period=60s \
    CMD ["/usr/local/bin/healthcheck", "--quick"]
