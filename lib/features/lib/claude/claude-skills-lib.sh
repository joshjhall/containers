#!/bin/bash
# claude-skills-lib.sh - build-bound skills + CLAUDE_EXTRA_SKILLS/_AGENTS install
#
# Sourced by claude-setup (#1894); defines functions only. Callers provide the
# globals TEMPLATES_DIR, CLAUDE_DIR, REFRESH_MODE and ENABLED_FEATURES_FILE, the
# INCLUDE_* flags from enabled-features.conf, and the override/list helpers
# (_resolve_override_list_or_file, _file_json_to_csv, _is_in_list,
# _RESOLVED_FROM_FILE) from claude-plugin-lib.sh.
#
# The general-purpose skills/agents ship as the librarian plugins. What installs
# from the staged templates here are the BUILD-BOUND skills that intentionally
# stay in this repo (container-environment, cloud-infrastructure,
# docker-development) plus any user-additive CLAUDE_EXTRA_SKILLS /
# CLAUDE_EXTRA_AGENTS. Build-bound skills install ABSENT-ONLY so a user edit is
# never clobbered; --refresh (REFRESH_MODE=true) forces them to regenerate.
#
# install_buildbound_rules adds the build-bound Claude Code user rules
# (~/.claude/rules), currently the drumknott `dk leaked` rule (#2011).

# _buildbound_needs_install — true (0) when a build-bound artifact should be
# (re)written: the target dir is absent (first install) OR --refresh was passed.
# Otherwise returns 1 → keep the existing copy (no per-boot churn, no clobber).
_buildbound_needs_install() {
    local target_dir="$1"
    [ ! -d "$target_dir" ] && return 0
    [ "$REFRESH_MODE" = "true" ] && return 0
    return 1
}

# install_buildbound_skills — install the build-bound skills and the extra
# skills/agents from $TEMPLATES_DIR. The caller gates on the directory existing.
install_buildbound_skills() {
    local DEFAULT_SKILLS SKILL_RESULT SKILL_LIST_IS_OVERRIDE RESOLVED_FROM SKILL_LIST
    local EXTRA_SKILLS_FILE EXTRA_SKILLS EXTRA_SKILL_LIST skill_name skill_dir target_dir
    local HAS_CLOUD EXTRA_AGENTS_FILE EXTRA_AGENTS EXTRA_AGENT_LIST agent_name agent_dir
    echo "Installing build-bound skills..."
    echo ""

    # --- Resolve skill list ---
    # CLAUDE_SKILLS still gates the build-bound skills below (so CLAUDE_SKILLS=none
    # suppresses them and the docker/cloud conditionals still honor membership).
    # The general-purpose skills are now selected at PLUGIN level via
    # CLAUDE_LIBRARIAN_PLUGINS, not per-skill here.
    DEFAULT_SKILLS="container-environment,docker-development,cloud-infrastructure"
    # Use if-else to capture return code safely under set -e
    if SKILL_RESULT=$(_resolve_override_list_or_file "CLAUDE_SKILLS" "$DEFAULT_SKILLS"); then
        SKILL_LIST_IS_OVERRIDE=0
    else
        SKILL_LIST_IS_OVERRIDE=1
    fi
    RESOLVED_FROM=$(command cat "$_RESOLVED_FROM_FILE")
    if [ "$RESOLVED_FROM" = "file" ]; then
        SKILL_LIST=$(_file_json_to_csv "$SKILL_RESULT")
    else
        SKILL_LIST="$SKILL_RESULT"
    fi

    echo "Skills:"

    # Extra Skills (from CLAUDE_EXTRA_SKILLS - additive, supports _FILE)
    EXTRA_SKILLS_FILE="${CLAUDE_EXTRA_SKILLS_FILE:-${CLAUDE_EXTRA_SKILLS_FILE_DEFAULT:-}}"
    if [ -n "$EXTRA_SKILLS_FILE" ] && [ -f "$EXTRA_SKILLS_FILE" ] &&
        command jq -e 'type == "array"' "$EXTRA_SKILLS_FILE" >/dev/null 2>&1; then
        EXTRA_SKILLS=$(_file_json_to_csv "$(command cat "$EXTRA_SKILLS_FILE")")
    else
        EXTRA_SKILLS="${CLAUDE_EXTRA_SKILLS:-${CLAUDE_EXTRA_SKILLS_DEFAULT:-}}"
    fi
    if [ -n "$EXTRA_SKILLS" ]; then
        echo ""
        echo "Extra skills (CLAUDE_EXTRA_SKILLS):"
        IFS=',' read -ra EXTRA_SKILL_LIST <<<"$EXTRA_SKILLS"
        for skill_name in "${EXTRA_SKILL_LIST[@]}"; do
            skill_name=$(echo "$skill_name" | xargs)
            [ -z "$skill_name" ] && continue
            skill_dir="$TEMPLATES_DIR/skills/$skill_name"
            target_dir="$CLAUDE_DIR/skills/$skill_name"
            if [ -d "$target_dir" ]; then
                echo "    ✓ $skill_name (already installed)"
            elif [ -d "$skill_dir" ]; then
                mkdir -p "$target_dir"
                cp -R "$skill_dir"/* "$target_dir/"
                echo "    ✓ $skill_name installed"
            else
                echo "    ⚠ $skill_name not found in templates"
            fi
        done
    fi

    # --- Dynamic: container-environment skill (always installed) ---
    # Generated from enabled-features.conf; absent-only (--refresh regenerates).
    target_dir="$CLAUDE_DIR/skills/container-environment"
    if ! _buildbound_needs_install "$target_dir"; then
        echo "    ✓ container-environment (already installed)"
    else
        mkdir -p "$target_dir"
        # Generate dynamic content from enabled-features.conf
        {
            command cat <<'SKILL_HEADER'
---
description: "Container development environment details and available tools"
---
# Container Environment

This skill describes the development container environment, installed tools,
and container-specific patterns.

## Container Patterns
- Working directory: /workspace
- Non-root user (configurable via USERNAME build arg)
- tini as PID 1 for zombie process reaping
- First-startup scripts in /etc/container/first-startup/
- Startup scripts in /etc/container/startup/
- Build logs available via: check-build-logs.sh <feature-name>

## Cache Paths
All caches are under /cache/ for Docker volume persistence:
- pip: /cache/pip
- npm: /cache/npm
- cargo: /cache/cargo
- go: /cache/go
- bundle: /cache/bundle
- dev-tools: /cache/dev-tools

SKILL_HEADER
            echo "## Installed Languages & Tools"
            if [ -f "$ENABLED_FEATURES_FILE" ]; then
                [ "${INCLUDE_PYTHON_DEV:-false}" = "true" ] && echo "- Python (dev tools: yes)"
                [ "${INCLUDE_NODE_DEV:-false}" = "true" ] && echo "- Node.js (dev tools: yes)"
                [ "${INCLUDE_RUST_DEV:-false}" = "true" ] && echo "- Rust (dev tools: yes)"
                [ "${INCLUDE_RUBY_DEV:-false}" = "true" ] && echo "- Ruby (dev tools: yes)"
                [ "${INCLUDE_GOLANG_DEV:-false}" = "true" ] && echo "- Go (dev tools: yes)"
                [ "${INCLUDE_JAVA_DEV:-false}" = "true" ] && echo "- Java (dev tools: yes)"
                [ "${INCLUDE_KOTLIN_DEV:-false}" = "true" ] && echo "- Kotlin (dev tools: yes)"
                [ "${INCLUDE_ANDROID_DEV:-false}" = "true" ] && echo "- Android (dev tools: yes)"
                [ "${INCLUDE_DOCKER:-false}" = "true" ] && echo "- Docker CLI"
                [ "${INCLUDE_KUBERNETES:-false}" = "true" ] && echo "- Kubernetes (kubectl, helm, k9s)"
                [ "${INCLUDE_TERRAFORM:-false}" = "true" ] && echo "- Terraform"
                [ "${INCLUDE_AWS:-false}" = "true" ] && echo "- AWS CLI"
                [ "${INCLUDE_GCLOUD:-false}" = "true" ] && echo "- Google Cloud SDK"
                [ "${INCLUDE_CLOUDFLARE:-false}" = "true" ] && echo "- Cloudflare tools"
            fi
            echo ""
            echo "## Useful Commands"
            echo "- check-build-logs.sh <feature> - View build logs for a feature"
            echo "- check-installed-versions.sh - Show installed tool versions"
            echo "- test-dev-tools - Verify development tool installation"
        } >"$target_dir/SKILL.md"
        echo "    ✓ container-environment installed (dynamic)"
    fi

    # --- Conditional: docker-development skill ---
    # Requires INCLUDE_DOCKER=true AND (CLAUDE_SKILLS unset OR docker-development in list)
    if [ "${INCLUDE_DOCKER:-false}" = "true" ] &&
        { [ $SKILL_LIST_IS_OVERRIDE -ne 0 ] || _is_in_list "docker-development" "$SKILL_LIST"; }; then
        target_dir="$CLAUDE_DIR/skills/docker-development"
        if ! _buildbound_needs_install "$target_dir"; then
            echo "    ✓ docker-development (already installed)"
        else
            mkdir -p "$target_dir"
            cp -R "$TEMPLATES_DIR/skills/docker-development/"* "$target_dir/"
            echo "    ✓ docker-development installed"
        fi
    fi

    # --- Dynamic: cloud-infrastructure skill ---
    HAS_CLOUD=false
    [ "${INCLUDE_KUBERNETES:-false}" = "true" ] && HAS_CLOUD=true
    [ "${INCLUDE_TERRAFORM:-false}" = "true" ] && HAS_CLOUD=true
    [ "${INCLUDE_AWS:-false}" = "true" ] && HAS_CLOUD=true
    [ "${INCLUDE_GCLOUD:-false}" = "true" ] && HAS_CLOUD=true
    [ "${INCLUDE_CLOUDFLARE:-false}" = "true" ] && HAS_CLOUD=true

    # Requires cloud flags AND (CLAUDE_SKILLS unset OR cloud-infrastructure in list)
    if [ "$HAS_CLOUD" = "true" ] &&
        { [ $SKILL_LIST_IS_OVERRIDE -ne 0 ] || _is_in_list "cloud-infrastructure" "$SKILL_LIST"; }; then
        target_dir="$CLAUDE_DIR/skills/cloud-infrastructure"
        if ! _buildbound_needs_install "$target_dir"; then
            echo "    ✓ cloud-infrastructure (already installed)"
        else
            mkdir -p "$target_dir"
            {
                command cat <<'CLOUD_HEADER'
---
description: "Cloud infrastructure tools available in this container"
---
# Cloud Infrastructure

## Available Tools
CLOUD_HEADER
                [ "${INCLUDE_KUBERNETES:-false}" = "true" ] && echo "- Kubernetes: kubectl, helm, k9s, krew"
                [ "${INCLUDE_TERRAFORM:-false}" = "true" ] && echo "- Terraform: terraform, terragrunt, tflint, terraform-docs"
                [ "${INCLUDE_AWS:-false}" = "true" ] && echo "- AWS: aws CLI"
                [ "${INCLUDE_GCLOUD:-false}" = "true" ] && echo "- Google Cloud: gcloud, gsutil, bq"
                [ "${INCLUDE_CLOUDFLARE:-false}" = "true" ] && echo "- Cloudflare: wrangler"
                echo ""
                echo "## General Patterns"
                echo "- Use infrastructure-as-code (Terraform, CloudFormation, etc.)"
                echo "- Keep credentials in environment variables, never in code"
                echo "- Use least-privilege IAM roles and service accounts"
                echo "- Tag resources for cost tracking and ownership"
                echo "- Use separate environments (dev, staging, production)"
            } >"$target_dir/SKILL.md"
            echo "    ✓ cloud-infrastructure installed (dynamic)"
        fi
    fi

    # --- Agents ---
    # The general-purpose agents now ship as the librarian plugins (installed
    # below). Only user-additive CLAUDE_EXTRA_AGENTS install from the staged
    # templates here.
    echo ""
    echo "Agents:"

    # Extra Agents (from CLAUDE_EXTRA_AGENTS - additive, supports _FILE)
    EXTRA_AGENTS_FILE="${CLAUDE_EXTRA_AGENTS_FILE:-${CLAUDE_EXTRA_AGENTS_FILE_DEFAULT:-}}"
    if [ -n "$EXTRA_AGENTS_FILE" ] && [ -f "$EXTRA_AGENTS_FILE" ] &&
        command jq -e 'type == "array"' "$EXTRA_AGENTS_FILE" >/dev/null 2>&1; then
        EXTRA_AGENTS=$(_file_json_to_csv "$(command cat "$EXTRA_AGENTS_FILE")")
    else
        EXTRA_AGENTS="${CLAUDE_EXTRA_AGENTS:-${CLAUDE_EXTRA_AGENTS_DEFAULT:-}}"
    fi
    if [ -n "$EXTRA_AGENTS" ]; then
        echo ""
        echo "Extra agents (CLAUDE_EXTRA_AGENTS):"
        IFS=',' read -ra EXTRA_AGENT_LIST <<<"$EXTRA_AGENTS"
        for agent_name in "${EXTRA_AGENT_LIST[@]}"; do
            agent_name=$(echo "$agent_name" | xargs)
            [ -z "$agent_name" ] && continue
            agent_dir="$TEMPLATES_DIR/agents/$agent_name"
            target_dir="$CLAUDE_DIR/agents/$agent_name"
            if [ -d "$target_dir" ]; then
                echo "    ✓ $agent_name (already installed)"
            elif [ -d "$agent_dir" ]; then
                mkdir -p "$target_dir"
                cp -R "$agent_dir"/* "$target_dir/"
                echo "    ✓ $agent_name installed"
            else
                echo "    ⚠ $agent_name not found in templates"
            fi
        done
    fi

    echo ""

    install_buildbound_rules
}

# _drumknott_present — true (0) when this container runs under drumknott: the
# `dk` command is on PATH or the drumknott mount set DRUMKNOTT_IN_CONTAINER=1.
_drumknott_present() {
    [ "${DRUMKNOTT_IN_CONTAINER:-}" = "1" ] && return 0
    command -v dk >/dev/null 2>&1
}

# install_buildbound_rules — install the build-bound Claude Code user rules from
# $TEMPLATES_DIR/rules into $CLAUDE_DIR/rules (loaded in every project).
#
# drumknott-leaked-credentials.md (#2011) tells agents to report a credential
# that reached their context via `dk leaked`. It is only meaningful when dk is
# available, so it installs only under drumknott. Absent-only per file, like the
# build-bound skills: --refresh (REFRESH_MODE=true) rewrites it. Interim until
# the generated memory baseline context carries the rule.
install_buildbound_rules() {
    local rule_name="drumknott-leaked-credentials.md"
    local src="$TEMPLATES_DIR/rules/$rule_name"
    local target="$CLAUDE_DIR/rules/$rule_name"

    _drumknott_present || return 0
    [ -f "$src" ] || return 0

    echo "Rules:"
    if [ -f "$target" ] && [ "${REFRESH_MODE:-false}" != "true" ]; then
        echo "    ✓ $rule_name (already installed)"
    else
        mkdir -p "$CLAUDE_DIR/rules"
        cp "$src" "$target"
        echo "    ✓ $rule_name installed"
    fi
    echo ""
}
