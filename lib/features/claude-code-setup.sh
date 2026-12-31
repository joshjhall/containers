#!/bin/bash
# Claude Code Setup - CLI, plugins, and MCP server installation
#
# Description:
#   Installs Claude Code CLI, creates the claude-setup command for plugin
#   and MCP server configuration, and sets up first-startup scripts.
#
# Features:
#   - Claude Code CLI installation with checksum verification
#   - MCP servers: filesystem, GitHub, GitLab (requires Node.js)
#   - bash-language-server for shell script LSP
#   - claude-setup command for plugin and MCP configuration
#   - First-startup script for automatic configuration
#
# Dependencies:
#   - Must run AFTER dev-tools.sh (reads enabled-features.conf)
#   - Node.js required for MCP servers (optional)
#
# Build Arguments (read from enabled-features.conf):
#   - INCLUDE_PYTHON_DEV, INCLUDE_NODE_DEV, INCLUDE_RUST_DEV, INCLUDE_KOTLIN_DEV
#   - CLAUDE_EXTRA_PLUGINS (comma-separated list of additional plugins)
#
set -euo pipefail

# Source standard feature header for user handling
source /tmp/build-scripts/base/feature-header.sh

# Source retry utilities for network operations
source /tmp/build-scripts/base/retry-utils.sh

# Source download verification utilities for secure binary downloads
source /tmp/build-scripts/base/download-verify.sh

# Source checksum fetching utilities for dynamic checksum retrieval
source /tmp/build-scripts/base/checksum-fetch.sh

# Source Sigstore verification utilities (cosign verify-blob) for the librarian
# release-tarball signature check below.
source /tmp/build-scripts/base/sigstore-verify.sh

# Start logging
log_feature_start "Claude Code Setup"

# ============================================================================
# Install Claude Code CLI
# ============================================================================
log_message "Installing Claude Code CLI..."

# Claude Code release channel (stable or latest)
CLAUDE_CHANNEL="${CLAUDE_CHANNEL:-latest}"
case "$CLAUDE_CHANNEL" in
    latest | stable) ;;
    *)
        log_error "Invalid CLAUDE_CHANNEL: '$CLAUDE_CHANNEL' (must be 'latest' or 'stable')"
        exit 1
        ;;
esac
log_message "Using Claude Code channel: ${CLAUDE_CHANNEL}"

# Get the target user's home directory
TARGET_USER="${USERNAME:-developer}"
if [ "$TARGET_USER" = "root" ]; then
    USER_HOME="/root"
else
    USER_HOME="/home/$TARGET_USER"
fi

# Security Note: The Claude install script (https://claude.ai/install.sh) is a
# dynamic endpoint that changes with each release, so external checksum pinning
# is impractical. Security relies on:
# 1. TLS verification of the download from claude.ai
# 2. The installer's own internal verification:
#    a. Downloads manifest.json with expected SHA256 checksums
#    b. Downloads the binary
#    c. Verifies downloaded binary matches expected checksum using sha256sum
#    d. Fails installation if verification fails

# Download Claude Code installer via TLS (no external checksum available)
CLAUDE_INSTALLER_URL="https://claude.ai/install.sh"
BUILD_TEMP=$(create_secure_temp_dir)
log_message "Downloading Claude Code installer..."
if _curl_with_retry_wrapper -fsSL "$CLAUDE_INSTALLER_URL" -o "${BUILD_TEMP}/claude-install.sh"; then
    log_message "✓ Claude Code installer downloaded (verified via TLS + installer's internal binary checksum)"
else
    log_warning "Failed to download Claude Code installer"
    log_warning "Claude Code will not be available in this container"
fi

if [ -f "${BUILD_TEMP}/claude-install.sh" ]; then
    # Install Claude Code to the target user's home directory
    # Pass the channel (stable or latest) to the installer
    log_command "Installing Claude Code for user $TARGET_USER (channel: ${CLAUDE_CHANNEL})" \
        su -c "cd '$USER_HOME' && bash ${BUILD_TEMP}/claude-install.sh ${CLAUDE_CHANNEL}" "$TARGET_USER" || {
            log_warning "Claude Code installation failed"
            log_warning "Claude Code will not be available in this container"
        }

    # Create system-wide symlink if installation succeeded
    if [ -f "$USER_HOME/.local/bin/claude" ]; then
        log_command "Creating system-wide Claude symlink" \
            ln -sf "$USER_HOME/.local/bin/claude" /usr/local/bin/claude
    fi
fi

# ============================================================================
# Fetch + verify the librarian plugin marketplace release tarball
# ============================================================================
# The general-purpose skills/agents live in the joshjhall/librarian plugin
# marketplace (epic #607). We install it at a PINNED release tag into a durable
# image path (/opt/librarian) and register+install it offline from a *local*
# (on-disk) marketplace at runtime (see claude-setup). A directory-sourced
# marketplace needs no network and no auth, so the headless container stays
# reproducible and offline.
#
# The tree lives at /opt (image-resident, never clobbered by a ~/.claude home
# volume mount); the actual `plugin install` happens in claude-setup so a fresh
# home volume self-heals on every boot — mirroring the old skill/agent re-sync.
#
# SUPPLY-CHAIN INTEGRITY (#671): rather than `git clone` a *mutable, unsigned*
# tag and trust whatever it resolves to, we download the signed release tarball
# and verify it with cosign before it ever touches the image. As of librarian
# v0.4.0 (joshjhall/librarian#130) every release publishes:
#   - librarian-<ver>.tar.gz              — a deterministic `git archive` of the
#                                           tree (the bytes covered by the sig)
#   - librarian-<ver>.tar.gz.sigstore.json — cosign keyless (Sigstore) bundle
# Verification is fail-closed: a missing/tampered/unsigned artifact ABORTS the
# build (exit 1), exactly like the old load-bearing clone. Because signing is
# additive from v0.4.0, LIBRARIAN_REF must now be a *signed release tag*
# (v0.4.0+) — a bare branch or a pre-v0.4.0 tag has no bundle and fails closed.
#
# LIBRARIAN_REF is the version contract (registered in bin/check-versions.sh for
# auto-patch). The signer identity/issuer are the pinned trust anchor from the
# librarian verification contract (README § "Verifying a release"); both are
# overridable so a fork or a test build can point at a different signer.
LIBRARIAN_REF="${LIBRARIAN_REF:-v0.25.0}"
LIBRARIAN_REPO_URL="${LIBRARIAN_REPO_URL:-https://github.com/joshjhall/librarian}"
LIBRARIAN_DIR="/opt/librarian"
# Keyless-signing trust anchor: the exact GitHub Actions workflow identity that
# signed the release, and the GitHub OIDC issuer. --certificate-identity pins
# the workflow at the release tag; deriving it from the repo URL keeps a fork
# override self-consistent.
LIBRARIAN_SIGNER_IDENTITY="${LIBRARIAN_SIGNER_IDENTITY:-${LIBRARIAN_REPO_URL}/.github/workflows/release.yml@refs/tags/${LIBRARIAN_REF}}"
LIBRARIAN_SIGNER_ISSUER="${LIBRARIAN_SIGNER_ISSUER:-https://token.actions.githubusercontent.com}"

librarian_ver="${LIBRARIAN_REF#v}"
librarian_tarball="librarian-${librarian_ver}.tar.gz"
librarian_bundle="${librarian_tarball}.sigstore.json"
librarian_dl_base="${LIBRARIAN_REPO_URL}/releases/download/${LIBRARIAN_REF}"
librarian_tmp="$(mktemp -d)"
log_message "Fetching librarian marketplace ${librarian_tarball} @ ${LIBRARIAN_REF} for signature verification..."

# Download the signed tarball and its Sigstore bundle. A download failure is
# load-bearing (no `|| true`): without both artifacts we cannot verify.
if ! retry_command "Downloading ${librarian_tarball}" \
    curl -fsSL -o "${librarian_tmp}/${librarian_tarball}" \
    "${librarian_dl_base}/${librarian_tarball}" ||
    ! retry_command "Downloading ${librarian_bundle}" \
        curl -fsSL -o "${librarian_tmp}/${librarian_bundle}" \
        "${librarian_dl_base}/${librarian_bundle}"; then
    log_error "Failed to download librarian release artifacts for ref '${LIBRARIAN_REF}'"
    log_error "LIBRARIAN_REF must be a signed librarian release tag (v0.4.0+) with a"
    log_error "librarian-<ver>.tar.gz + .sigstore.json published at ${librarian_dl_base}"
    rm -rf "$librarian_tmp"
    exit 1
fi

# Fail closed on signature verification: a tampered or unsigned artifact aborts
# the build. verify_sigstore_signature runs `cosign verify-blob --bundle ...`
# with the pinned identity+issuer and returns non-zero unless cosign prints
# "Verified OK".
if ! verify_sigstore_signature \
    "${librarian_tmp}/${librarian_tarball}" \
    "${librarian_tmp}/${librarian_bundle}" \
    "$LIBRARIAN_SIGNER_IDENTITY" \
    "$LIBRARIAN_SIGNER_ISSUER"; then
    log_error "librarian signature verification FAILED for ref '${LIBRARIAN_REF}'"
    log_error "Expected signer identity: ${LIBRARIAN_SIGNER_IDENTITY}"
    log_error "Expected OIDC issuer:     ${LIBRARIAN_SIGNER_ISSUER}"
    log_error "Refusing to install an unverified marketplace (supply-chain, #671)."
    rm -rf "$librarian_tmp"
    exit 1
fi

# Verified: extract the signed tree into the durable image path. The tarball is
# prefixed with librarian-<ver>/, so strip that leading component.
rm -rf "$LIBRARIAN_DIR"
mkdir -p "$LIBRARIAN_DIR"
if ! tar -xzf "${librarian_tmp}/${librarian_tarball}" \
    -C "$LIBRARIAN_DIR" --strip-components=1; then
    log_error "Failed to extract verified librarian tarball for ref '${LIBRARIAN_REF}'"
    rm -rf "$librarian_tmp" "$LIBRARIAN_DIR"
    exit 1
fi
# World-readable so the runtime user can register + install from it, and NOT
# group/world-writable: root's `tar -x` keeps the archive's own modes (775/664),
# and bin/workflow-scripts-dir.sh's #667 trust gate refuses a writable scripts
# dir. The plugin cache install copies these modes, so it inherits 755/644 (#1020).
chmod -R a+rX,go-w "$LIBRARIAN_DIR"
# Prune every symlink whose resolved target leaves the tree (#973). claude-setup
# used to grant $LIBRARIAN_DIR via permissions.additionalDirectories, which lets
# Claude EDIT there without a prompt; #1035 revokes that grant, but a user can
# re-add it by hand, so "the runtime user cannot write under it" must still
# hold — and a link out of the tree defeats root ownership + go-w above. The
# upstream repo commits `.codegraph -> /cache/codegraph` (its `.codegraph/`
# gitignore entry misses a symlink), which put a writable volume under the grant.
# Upstream fix: joshjhall/librarian#1105. Keep this prune regardless — older
# pinned LIBRARIAN_REF tarballs still carry the link.
# Allow-in-tree, not a deny-list: in-repo links (AGENTS.md -> CLAUDE.md) stay,
# and `realpath -m` resolves dangling links so they are judged the same way.
# Runs as root: refuse an empty or relative LIBRARIAN_DIR rather than let find
# walk the wrong tree, and `rm -f --` removes the link itself, never its target.
# BEGIN librarian-symlink-prune
case "${LIBRARIAN_DIR:-}" in
    /?*) ;;
    *)
        log_error "librarian symlink prune: LIBRARIAN_DIR must be absolute, got '${LIBRARIAN_DIR:-}'"
        exit 1
        ;;
esac
librarian_root="$(realpath "$LIBRARIAN_DIR")"
# Collect first so a find failure fails the build instead of pruning partially.
librarian_links="$(mktemp)"
if ! find "$librarian_root" -type l -print0 >"$librarian_links"; then
    log_error "librarian symlink prune: find failed under ${librarian_root}"
    rm -f "$librarian_links"
    exit 1
fi
# Resolve every link before deleting any. Deleting while walking made the
# result depend on find's order: once an escaping link (.codegraph) was gone,
# a link chained through it (chain -> .codegraph) resolved to the missing
# in-tree path and survived.
librarian_escaping=()
while IFS= read -r -d '' link; do
    resolved="$(realpath -m -- "$link")" || resolved=""
    if [ -z "$resolved" ]; then
        log_error "librarian symlink prune: cannot resolve ${link}"
        rm -f "$librarian_links"
        exit 1
    fi
    case "$resolved" in
        "$librarian_root"/*) ;;
        *) librarian_escaping+=("$link") ;;
    esac
done <"$librarian_links"
rm -f "$librarian_links"
for link in "${librarian_escaping[@]}"; do
    rm -f -- "$link"
    log_message "pruned librarian symlink escaping the tree: ${link}"
done
# END librarian-symlink-prune
rm -rf "$librarian_tmp"
log_message "✓ librarian verified + installed to ${LIBRARIAN_DIR} @ ${LIBRARIAN_REF}"

# ============================================================================
# Configure Claude Code Settings (memory, permissions)
# ============================================================================
# - Persist auto memory to the project directory so it survives container
#   rebuilds (the default ~/.claude/projects/<hash>/memory/ is ephemeral)
# - Pre-allow Read access to skills, agents, and memory paths so users aren't
#   constantly prompted for permission in the container
log_message "Configuring Claude Code settings..."

CLAUDE_SETTINGS_DIR="$USER_HOME/.claude"
CLAUDE_SETTINGS_FILE="$CLAUDE_SETTINGS_DIR/settings.json"
AUTO_MEMORY_DIR="${WORKING_DIR}/.claude/memory"

# Permission entries to auto-allow reading skills, agents, and memory files.
# Covers both user-level (~/.claude/) and project-level (.claude/) paths.
#
# The three Bash(tmux ...) rules pre-authorize the tmux session-management shape
# the librarian *workflow* plugin's golem dispatch uses (`tmux new-session -d -s
# golem-N ... "claude --permission-mode auto ..."`). The Claude Code auto-mode
# classifier otherwise DENIES that launch as [Create Unsafe Agents], so without
# these a freshly built image's first `/orchestrate dispatch` hits an opaque hard
# wall until the operator hand-edits settings. A plugin's bundled settings.json
# can't carry permissions.allow (only agent/subagentStatusLine keys are honored)
# and the workflow plugin never writes host settings silently, so the image is
# the right place to seed them. Unconditional is fine — this whole file only runs
# under INCLUDE_DEV_TOOLS (the same gate the workflow plugin installs under), and
# the rules only ever match tmux session management. (#682)
#
# Read(/opt/librarian/**) is the librarian install tree — where the workflow
# plugin's ship-issue/workflow.js review harness actually lives in the container.
# It replaces a stale Read(//workspace/librarian/**) that pointed at a librarian
# *checkout* path: real on a host dev's machine, absent here, so it matched
# nothing and the grant went unnoticed (#967).
#
# It is a LITERAL, not "$LIBRARIAN_DIR" — this array is extracted as literal JSON
# by _extract_default_permissions in tests/unit/features/claude-code-setup.sh, so
# an interpolation would be read unexpanded. LIBRARIAN_DIR is itself a fixed
# literal by design (claude-plugin-lib.sh), and a unit test asserts the two agree
# so they cannot drift silently.
#
# This rule is now the only standing read access to the tree: claude-setup's
# #967 permissions.additionalDirectories grant is revoked (#1035), because
# librarian v0.15.0's harness-stage.sh copies Workflow harnesses under the
# session's cwd instead of needing the tree granted.
DEFAULT_PERMISSIONS='[
  "Read(~/.claude/skills/**)",
  "Read(~/.claude/agents/**)",
  "Read(~/.claude/memory/**)",
  "Read(.claude/skills/**)",
  "Read(.claude/agents/**)",
  "Read(.claude/memory/**)",
  "Read(/opt/librarian/**)",
  "Bash(tmux new-session:*)",
  "Bash(tmux ls:*)",
  "Bash(tmux kill-session:*)"
]'

# Default connect timeout (ms) for the Claude Code API client. The built-in
# default is 60s, which can trip on long requests once the context window grows
# well past ~200-300k tokens (the 1M-token ceiling allows for these). 600000 =
# 10 minutes — long enough for those calls while still failing a truly stuck
# connection. Override at runtime via the CLAUDE_CODE_CONNECT_TIMEOUT_MS env var.
DEFAULT_CONNECT_TIMEOUT_MS="600000"

# The orchestrate golem Notification hook (the "BLOCKED — needs a human" feed
# signal) is no longer wired here. It ships as part of the librarian *workflow*
# plugin, which carries its own hooks/hooks.json — Claude Code auto-wires the
# Notification event to `${CLAUDE_PLUGIN_ROOT}/hooks/golem-notify.sh` when that
# plugin is installed (offline, on every boot; see claude-setup). The old
# build-bound copy under templates/claude/hooks was removed in #611, so wiring a
# bare ~/.claude/hooks/golem-notify.sh path here would only dangle.

mkdir -p "$CLAUDE_SETTINGS_DIR"

if [ -f "$CLAUDE_SETTINGS_FILE" ]; then
    # Merge into existing settings.json (preserves existing permissions via
    # unique; keeps any pre-existing connect timeout rather than clobbering it)
    /usr/bin/jq --arg dir "$AUTO_MEMORY_DIR" --argjson perms "$DEFAULT_PERMISSIONS" \
        --arg timeout "$DEFAULT_CONNECT_TIMEOUT_MS" '
        .autoMemoryDirectory = $dir
        | .permissions.allow = ((.permissions.allow // []) + $perms | unique)
        | .env.CLAUDE_CODE_CONNECT_TIMEOUT_MS = (.env.CLAUDE_CODE_CONNECT_TIMEOUT_MS // $timeout)
    ' "$CLAUDE_SETTINGS_FILE" >"${CLAUDE_SETTINGS_FILE}.tmp" &&
        mv "${CLAUDE_SETTINGS_FILE}.tmp" "$CLAUDE_SETTINGS_FILE"
    log_message "Merged settings into existing settings.json"
else
    # Create new settings.json with autoMemoryDirectory, default permissions,
    # and the connect-timeout env default
    /usr/bin/jq -n --arg dir "$AUTO_MEMORY_DIR" --argjson perms "$DEFAULT_PERMISSIONS" \
        --arg timeout "$DEFAULT_CONNECT_TIMEOUT_MS" \
        '{autoMemoryDirectory: $dir, permissions: {allow: $perms}, env: {CLAUDE_CODE_CONNECT_TIMEOUT_MS: $timeout}}' \
        >"$CLAUDE_SETTINGS_FILE"
    log_message "Created settings.json with autoMemoryDirectory, default permissions, and connect timeout"
fi

chown -R "$TARGET_USER:$TARGET_USER" "$CLAUDE_SETTINGS_DIR"
log_message "Auto memory directory set to $AUTO_MEMORY_DIR"
log_message "Default read permissions configured for skills, agents, and memory paths"

# ============================================================================
# MCP Servers and Bash LSP
# ============================================================================
# MCP servers require Node.js - install if available
if command -v node &>/dev/null && command -v npm &>/dev/null; then
    log_message "Installing MCP servers and bash-language-server..."

    export NPM_CONFIG_PREFIX="/usr/local"

    log_command "Installing @modelcontextprotocol/server-filesystem" \
        npm install -g --silent @modelcontextprotocol/server-filesystem || {
            log_warning "Failed to install filesystem MCP server"
        }

    log_command "Installing bash-language-server" \
        npm install -g --silent bash-language-server || {
            log_warning "Failed to install bash-language-server"
        }

    # Verify bash-language-server installation
    if command -v bash-language-server &>/dev/null; then
        log_message "bash-language-server installed successfully"
    else
        log_warning "bash-language-server installation could not be verified"
    fi

    # Install extra MCP server packages from CLAUDE_EXTRA_MCPS
    EXTRA_MCPS_TO_INSTALL="${CLAUDE_EXTRA_MCPS:-}"
    if [ -n "$EXTRA_MCPS_TO_INSTALL" ]; then
        log_message "Installing extra MCP server packages..."
        source /tmp/build-scripts/features/lib/claude/mcp-registry.sh
        # _split_mcp_list: the same list parsing claude-setup does at runtime (#2008)
        source /tmp/build-scripts/features/lib/claude/claude-trim-lib.sh

        mapfile -t EXTRA_MCP_LIST < <(_split_mcp_list "$EXTRA_MCPS_TO_INSTALL")
        mcp_headers_seen=false
        for mcp_name in "${EXTRA_MCP_LIST[@]}"; do
            if ! mcp_registry_is_registered "$mcp_name"; then
                if _maybe_header_tail "$mcp_name" "$mcp_headers_seen"; then
                    # claude-setup refuses it at runtime too (#2025)
                    log_warning "Ignoring an MCP entry that follows one with headers and may be part of a header value (not shown)"
                    continue
                fi
                if [[ "$mcp_name" == *"|"* ]]; then mcp_headers_seen=true; fi
                # Name only: an HTTP entry (name=url|Header:Value) can hold a token
                log_message "Unknown MCP server '$(_loggable_name "$mcp_name")' - will be resolved at runtime via npx"
                continue
            fi

            pkg_type=$(mcp_registry_get_package_type "$mcp_name" 2>/dev/null || echo "npm")
            if [ "$pkg_type" = "npm" ]; then
                npm_package=$(mcp_registry_get_npm_package "$mcp_name")
                log_command "Installing $npm_package" \
                    npm install -g --silent "$npm_package" || {
                        log_warning "Failed to install $npm_package"
                    }
            elif [ "$pkg_type" = "uvx" ]; then
                # uvx-type packages need uv installed (provides uvx command)
                if ! command -v uvx &>/dev/null; then
                    if command -v pip &>/dev/null; then
                        log_command "Installing uv (provides uvx for $mcp_name)" \
                            pip install --quiet uv || {
                                log_warning "Failed to install uv - $mcp_name may not work at runtime"
                            }
                    elif command -v pip3 &>/dev/null; then
                        log_command "Installing uv (provides uvx for $mcp_name)" \
                            pip3 install --quiet uv || {
                                log_warning "Failed to install uv - $mcp_name may not work at runtime"
                            }
                    else
                        log_warning "pip not available - cannot install uv for $mcp_name"
                        log_warning "Add INCLUDE_PYTHON=true to enable uvx-based MCP servers"
                    fi
                fi
            fi
        done
    fi

    # Copy MCP registry to runtime config for use by claude-setup
    mkdir -p /etc/container/config
    log_command "Copying MCP registry to runtime config" \
        cp /tmp/build-scripts/features/lib/claude/mcp-registry.sh /etc/container/config/mcp-registry.sh
    log_command "Setting MCP registry permissions" \
        chmod 644 /etc/container/config/mcp-registry.sh

    log_message "MCP servers installed successfully"
else
    log_message "Node.js not available - skipping MCP servers and bash-language-server"
    log_message "To enable MCP servers, add INCLUDE_NODE=true or INCLUDE_NODE_DEV=true"
fi

# ============================================================================
# Stage Build-Bound Skill Templates for Runtime Installation
# ============================================================================
# The general-purpose skills/agents/hooks now ship via the librarian plugin
# marketplace (cloned above; installed at runtime by claude-setup) — they were
# removed from lib/features/templates/claude in #611. What still stages here are
# the BUILD-BOUND skills that intentionally stay in this repo: the
# docker-development skill template (container-environment and cloud-infrastructure
# are generated dynamically at runtime, not from templates).
#
# The #574 content-stamp re-sync machinery is removed — librarian plugins carry
# their own version contract (LIBRARIAN_REF), so the bespoke stamp is obsolete.
#
# NOTE: the staged tree is read by claude-setup (build-bound skills, CLAUDE_EXTRA_*
# additive installs).
log_message "Staging build-bound skill templates for runtime installation..."

if [ -d /tmp/build-scripts/features/templates/claude ]; then
    mkdir -p /etc/container/config/claude-templates
    cp -R /tmp/build-scripts/features/templates/claude/* /etc/container/config/claude-templates/
    chmod -R 644 /etc/container/config/claude-templates/
    command find /etc/container/config/claude-templates -type d -exec chmod 755 {} \;
    log_message "Build-bound skill templates staged"

    # The host-event forwarder hook (claude-host-event.sh) is opt-in: keep the
    # staged copy only when INCLUDE_HOST_EVENTS=true, so default images ship no
    # host-reporting hook at all. When true, claude-setup installs it and wires it
    # into settings.json every boot (gated on the flag persisted to
    # enabled-features.conf). Removing the staged file — rather than gating the
    # copy — keeps the staging cp -R simple and still makes the arg meaningful.
    if [ "${INCLUDE_HOST_EVENTS:-false}" != "true" ]; then
        command rm -f /etc/container/config/claude-templates/hooks/claude-host-event.sh
        command rmdir /etc/container/config/claude-templates/hooks 2>/dev/null || true
    else
        log_message "Host-event forwarder hook staged (INCLUDE_HOST_EVENTS=true)"
    fi
else
    log_warning "No skill templates found at /tmp/build-scripts/features/templates/claude"
fi

# ============================================================================
# Container Startup Scripts
# ============================================================================
log_message "Creating startup scripts..."

# Create startup directory if it doesn't exist
log_command "Creating container startup directory" \
    mkdir -p /etc/container/first-startup

# ============================================================================
# Create claude-setup Command
# ============================================================================
# This command can be run manually by users after running 'claude' to install
# plugins and configure MCP servers. It's also called automatically at startup
# if Claude is authenticated.
log_message "Creating claude-setup command..."
install -m 755 /tmp/build-scripts/features/lib/claude/claude-setup \
    /usr/local/bin/claude-setup

# ============================================================================
# Install the Shared Plugin Library + On-Demand Repair Command
# ============================================================================
# claude-plugin-lib.sh holds the plugin primitives and the offline librarian
# install path. It is SOURCED by both claude-setup (every boot) and
# claude-plugins-repair (on demand), so the two paths cannot drift (#777).
# Mode 644: it is sourced, never executed.
log_message "Installing shared plugin library..."
install -d -m 755 /usr/local/lib/claude
install -m 644 /tmp/build-scripts/features/lib/claude/claude-plugin-lib.sh \
    /usr/local/lib/claude/claude-plugin-lib.sh
# The one shared trim/list parser (#2008). The plugin and MCP libs each source it from
# their own directory, so it must sit beside them.
install -m 644 /tmp/build-scripts/features/lib/claude/claude-trim-lib.sh \
    /usr/local/lib/claude/claude-trim-lib.sh
# claude-setup's MCP and build-bound-skills sections, split out in #1894. Sourced
# only by claude-setup; installed beside the plugin library it already loads.
install -m 644 /tmp/build-scripts/features/lib/claude/claude-mcp-lib.sh \
    /usr/local/lib/claude/claude-mcp-lib.sh
install -m 644 /tmp/build-scripts/features/lib/claude/claude-skills-lib.sh \
    /usr/local/lib/claude/claude-skills-lib.sh

# A Claude Code self-update mid-session can silently de-register the librarian
# marketplace and uninstall its plugins. claude-setup already repairs that, but
# only at container start; this is the on-demand trigger for the same code.
log_message "Creating claude-plugins-repair command..."
install -m 755 /tmp/build-scripts/features/lib/claude/claude-plugins-repair \
    /usr/local/bin/claude-plugins-repair

# The lock directory both entry points serialize on (CLAUDE_SETUP_LOCK).
#
# ROOT-OWNED and 0755 on purpose (#943): the container user must be able to
# open the lock FILE for writing, but must NOT be able to create or replace
# entries in the directory. That is what makes the /tmp symlink-plant this
# replaces impossible rather than merely detectable — an unprivileged user
# cannot swap the lock path for a symlink to somewhere else.
#
# The file is pre-created because the directory is not writable by the
# container user, so an absent file could not be created at runtime.
#
# Mode 666, root-owned, and NOT chowned to the container user — deliberately
# (#943). Editors remap the runtime user's UID *after* the image is built (Zed
# adopts the host UID, VS Code keeps the image-native one; see
# lib/runtime/lib/fix-run-permissions.sh), so any build-time owner is wrong for
# some runtime. A 644 file chowned to the build-time UID would be UNOPENABLE by
# a remapped user, and `exec 200>` would fail — silently degrading setup to
# unlocked and restoring the very race #784 closed, in a supported environment.
#
# World-writable is safe HERE, and only because of the root-owned parent: an
# unprivileged user cannot create, replace, or unlink an entry in a 0755
# root-owned directory, so the path cannot be swapped for a symlink. The file
# itself carries no content and is never read — only flock'd — so write access
# to it grants nothing. This is what lets the lock be UID-agnostic by
# construction rather than by runtime reconciliation.
#
# The accepted tradeoff: 0666 lets any local UID open the file for writing and
# hold the flock, stalling both entry points for the full 600s timeout. That is
# a broadening, not a new capability — `flock(2)` needs no write access, so a
# read-only open under the old 0644 already sufficed to take the lock. Denying
# it would mean knowing the runtime UID at build time, which is precisely what
# is not knowable here. In a single-user dev container the tradeoff is not
# close; revisit it if these images ever host mutually untrusting local users.
log_message "Creating setup lock directory..."
install -d -m 755 -o root -g root /etc/container/lock
install -m 666 -o root -g root /dev/null \
    /etc/container/lock/claude-setup.lock

# ============================================================================
# Create First-Startup Script (calls claude-setup)
# ============================================================================
log_message "Creating first-startup script..."
install -m 755 /tmp/build-scripts/features/lib/claude/30-first-startup.sh \
    /etc/container/first-startup/30-claude-code-setup.sh

# ============================================================================
# Auto-Setup Watcher (Detects authentication and runs claude-setup)
# ============================================================================
log_message "Creating authentication watcher scripts..."
install -m 755 /tmp/build-scripts/features/lib/claude/claude-auth-watcher \
    /usr/local/bin/claude-auth-watcher

# Create startup directory if it doesn't exist
log_command "Creating container startup directory" \
    mkdir -p /etc/container/startup

# Install startup script that spawns the watcher in the background
install -m 755 /tmp/build-scripts/features/lib/claude/35-auth-watcher-startup.sh \
    /etc/container/startup/35-claude-auth-watcher.sh

# Install bashrc hook as fallback detection mechanism
install -m 755 /tmp/build-scripts/features/lib/claude/90-claude-auth-check.sh \
    /etc/bashrc.d/90-claude-auth-check.sh

# ============================================================================
# Install Claude Environment Configuration
# ============================================================================
log_message "Installing Claude environment configuration..."
mkdir -p /etc/bashrc.d
install -m 755 /tmp/build-scripts/features/lib/claude/95-claude-env.sh \
    /etc/bashrc.d/95-claude-env.sh

# ============================================================================
# Install ACP Agent Launch Wrapper
# ============================================================================
# Provider-neutral wrapper that re-injects the container's Anthropic creds into
# an editor-launched Claude Code ACP agent (e.g. Zed's AI panel), which bypasses
# the interactive `claude` bash wrapper and so never sees the stripped token.
# Reuses the /dev/shm token file written by 95-claude-env.sh. The Zed first-
# startup hook (dev-tools feature) points an agent_servers entry at this script.
log_message "Installing ACP agent launch wrapper..."
install -m 755 /tmp/build-scripts/features/lib/claude/claude-acp-launch \
    /usr/local/bin/claude-acp-launch

# Per-start token refresh (#2011): the claude() wrapper and claude-acp-launch
# call this to re-resolve OP_ANTHROPIC_AUTH_TOKEN_REF so a rotated key reaches
# each new Claude process without a rebuild.
log_message "Installing Claude auth token refresh helper..."
install -m 755 /tmp/build-scripts/features/lib/claude/claude-auth-refresh \
    /usr/local/bin/claude-auth-refresh

# Install inotify-tools for efficient file watching (if apt available)
if command -v apt-get &>/dev/null; then
    log_message "Installing inotify-tools for efficient authentication detection..."
    apt-get update -qq && apt-get install -y -qq inotify-tools 2>/dev/null ||
        log_warning "Could not install inotify-tools (watcher will use polling)"
fi

# ============================================================================
# Feature Summary
# ============================================================================
log_feature_summary \
    --feature "Claude Code Setup" \
    --tools "claude,claude-setup,claude-plugins-repair,claude-auth-watcher,bash-language-server" \
    --paths "/usr/local/bin/claude,/usr/local/bin/claude-setup,/usr/local/bin/claude-plugins-repair,/usr/local/lib/claude/claude-plugin-lib.sh,/usr/local/lib/claude/claude-trim-lib.sh,/usr/local/lib/claude/claude-mcp-lib.sh,/usr/local/lib/claude/claude-skills-lib.sh,/usr/local/bin/claude-auth-watcher,/opt/librarian,/etc/container/first-startup/30-claude-code-setup.sh,/etc/container/startup/35-claude-auth-watcher.sh,/etc/container/lock/claude-setup.lock,~/.claude/settings.json" \
    --env "ENABLE_LSP_TOOL,ANTHROPIC_AUTH_TOKEN,ANTHROPIC_MODEL,CLAUDE_CHANNEL,CLAUDE_EXTRA_PLUGINS,CLAUDE_EXTRA_MCPS,CLAUDE_EXTRA_SKILLS,CLAUDE_EXTRA_AGENTS,CLAUDE_AUTO_DETECT_MCPS,CLAUDE_MCP_AUTO_AUTH,CLAUDE_AUTH_WATCHER_TIMEOUT,CLAUDE_PLUGINS,CLAUDE_MCPS,CLAUDE_SKILLS,LIBRARIAN_REF,CLAUDE_LIBRARIAN_PLUGINS" \
    --commands "claude,claude-setup,claude-plugins-repair,claude-auth-watcher" \
    --next-steps "Run 'claude' to authenticate. Setup runs automatically after auth (via watcher). Manual: 'claude-setup'."

# End logging
log_feature_end

log_feature_instructions "claude" "claude-code-setup"
