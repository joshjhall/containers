#!/bin/bash
# Claude Code CLI environment configuration

# Export ANTHROPIC_MODEL if set (e.g. claude-opus-4-6[1m], claude-sonnet-4-6)
# This sets the default model for the Claude Code CLI
if [ -n "${ANTHROPIC_MODEL:-}" ]; then
    export ANTHROPIC_MODEL
fi

# Secure ANTHROPIC_AUTH_TOKEN: capture to /dev/shm file, remove from env.
# Token is injected into only the claude CLI process via the wrapper below.
# ANTHROPIC_AUTH_TOKEN_FILE overrides the path (shared with claude-auth-refresh
# and claude-acp-launch, so writer and readers always agree).
if [ -n "${ANTHROPIC_AUTH_TOKEN:-}" ]; then
    printf '%s' "$ANTHROPIC_AUTH_TOKEN" >"${ANTHROPIC_AUTH_TOKEN_FILE:-/dev/shm/anthropic-auth-token}"
    chmod 600 "${ANTHROPIC_AUTH_TOKEN_FILE:-/dev/shm/anthropic-auth-token}"
    unset ANTHROPIC_AUTH_TOKEN
fi

# Wrapper: inject token from secure file into claude process only.
# claude-auth-refresh re-resolves OP_ANTHROPIC_AUTH_TOKEN_REF first, so a key
# rotated in the vault reaches each new claude process without a rebuild (#2011).
# It keeps the existing file on any failure and never prints the value.
claude() {
    local _old_xtrace
    _old_xtrace=$(set +o | command grep xtrace)
    set +x
    if command -v claude-auth-refresh >/dev/null 2>&1; then
        command claude-auth-refresh || true
    fi
    local _token
    _token=$(command cat "${ANTHROPIC_AUTH_TOKEN_FILE:-/dev/shm/anthropic-auth-token}" 2>/dev/null) || true
    eval "$_old_xtrace"
    if [ -n "$_token" ]; then
        ANTHROPIC_AUTH_TOKEN="$_token" command claude "$@"
    else
        command claude "$@"
    fi
}
