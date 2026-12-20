# shellcheck disable=SC2155
# ----------------------------------------------------------------------------
# 1Password CLI Configuration and Helpers
# ----------------------------------------------------------------------------

# Error protection for interactive shells
set +u # Don't error on unset variables
set +e # Don't exit on errors

# Cache and config directories
export OP_CACHE_DIR="/cache/1password"
export OP_CONFIG_DIR="/cache/1password/config"

# Biometric unlock (when available)
export OP_BIOMETRIC_UNLOCK_ENABLED=true

# ----------------------------------------------------------------------------
# Automatic Secret Loading from 1Password (OP_*_REF / OP_*_FILE_REF)
# ----------------------------------------------------------------------------
# Scans the environment for variables matching OP_<NAME>_REF and resolves
# <NAME> from 1Password into the secrets cache. Also handles OP_<NAME>_FILE_REF for file-based
# secrets (content written to /dev/shm, env var set to the file path).
# Requires an authenticated op: OP_SERVICE_ACCOUNT_TOKEN, Connect, or an
# external credential provider (#1711; see op-usable.sh).
#
# Convention:
#   OP_<NAME>_REF=op://vault/item/field       →  <NAME>=<secret_value> (cache only)
#   OP_<NAME>_FILE_REF=op://vault/item/file   →  writes to /dev/shm, exports <NAME>=<path>
#
# Examples:
#   OP_GITHUB_TOKEN_REF=op://Dev/GitHub-PAT/token   → GITHUB_TOKEN
#   OP_KAGI_API_KEY_REF=op://Dev/Kagi/api-key       → KAGI_API_KEY
#   OP_MY_SECRET_REF=op://Vault/Item/field           → MY_SECRET
#   OP_GOOGLE_APPLICATION_CREDENTIALS_FILE_REF=op://Dev/GCP/sa-key.json
#       → GOOGLE_APPLICATION_CREDENTIALS=/dev/shm/google-application-credentials.json
#
# - Direct env var always wins (if <NAME> is already set, OP ref is skipped)
# - Fails silently if OP is unavailable or unauthenticated
# - Resolved OP_*_REF secret VALUES are written to the 0600 cache but NOT
#   exported into the shell (#1870): editor env probes (Zed / devcontainers CLI
#   userEnvProbe) copy the shell's env onto host-visible `docker exec -e`
#   argv. Consumers read them at point of use (with-op-secrets). Set
#   OP_SECRETS_EXPORT=true to restore the legacy export.
# ----------------------------------------------------------------------------
_OP_SECRETS_CACHE="/dev/shm/op-secrets-cache"

# Shared op detection + pre-secrets hook hand-off (#1711). The hand-off carries
# an external credential provider's PATH/env into interactive shells too.
if [ -f /opt/container-runtime/lib/op-usable.sh ]; then
    . /opt/container-runtime/lib/op-usable.sh
    credential_env_load
fi

# Safe cache loader: exports only the non-secret entries (#1870).
if [ -f /opt/container-runtime/lib/op-secrets-cache.sh ]; then
    . /opt/container-runtime/lib/op-secrets-cache.sh
fi

# Load the cache into this shell without exporting secret values.
_op_load_cache() {
    if declare -f op_secrets_cache_load >/dev/null 2>&1; then
        op_secrets_cache_load "$_OP_SECRETS_CACHE"
    fi
}

# True when op can read secrets: service account token (fast path), Connect,
# or an externally authenticated op (bounded `op whoami`, see op-usable.sh).
_op_cli_ready() {
    command -v op >/dev/null 2>&1 || return 1
    [ -n "${OP_SERVICE_ACCOUNT_TOKEN:+set}" ] && return 0
    declare -f op_is_usable >/dev/null 2>&1 && op_is_usable
}

_op_load_secrets() {
    command -v op >/dev/null 2>&1 || return 0

    # Disable xtrace to prevent token exposure in logs
    local _old_xtrace
    _old_xtrace=$(set +o | command grep xtrace)
    set +x

    # Cache hit → source and return. Checked before the auth gate so a shell
    # never pays an `op whoami` probe when 45-op-secrets already resolved
    # everything; the cache only exists if an authenticated op wrote it.
    if [ -f "$_OP_SECRETS_CACHE" ] && [ -O "$_OP_SECRETS_CACHE" ]; then
        _op_load_cache
        eval "$_old_xtrace"
        return 0
    fi

    # Cache miss: only proceed when op can actually read.
    if ! _op_cli_ready; then
        eval "$_old_xtrace"
        return 0
    fi

    # Fetch all secrets in parallel (cache-miss path).
    # Each op read runs as a background job with results written to temp files.
    local _op_tmp_dir _ref_var _target_var _ref_value _result_file
    _op_tmp_dir=$(mktemp -d /dev/shm/op-fetch.XXXXXX)
    chmod 700 "$_op_tmp_dir"

    # Launch parallel fetches for OP_*_REF variables
    for _ref_var in $(compgen -v | command grep '^OP_.\+_REF$' | command grep -v '_FILE_REF$'); do
        _target_var="${_ref_var#OP_}"
        _target_var="${_target_var%_REF}"
        [ -z "$_target_var" ] && continue
        [ -n "${!_target_var:-}" ] && continue
        _ref_value="${!_ref_var:-}"
        [ -z "$_ref_value" ] && continue
        (op read "$_ref_value" 2>/dev/null >"${_op_tmp_dir}/ref_${_target_var}") &
    done

    # Launch parallel fetches for OP_*_FILE_REF variables
    for _ref_var in $(compgen -v | command grep '^OP_.\+_FILE_REF$'); do
        _target_var="${_ref_var#OP_}"
        _target_var="${_target_var%_FILE_REF}"
        [ -z "$_target_var" ] && continue
        [ -n "${!_target_var:-}" ] && continue
        _ref_value="${!_ref_var:-}"
        [ -z "$_ref_value" ] && continue
        (op read "$_ref_value" 2>/dev/null >"${_op_tmp_dir}/fileref_${_target_var}_${_ref_value##*/}") &
    done

    # Wait for all parallel fetches
    wait

    # Collect OP_*_REF results
    for _ref_var in $(compgen -v | command grep '^OP_.\+_REF$' | command grep -v '_FILE_REF$'); do
        _target_var="${_ref_var#OP_}"
        _target_var="${_target_var%_REF}"
        [ -z "$_target_var" ] && continue
        [ -n "${!_target_var:-}" ] && continue
        _result_file="${_op_tmp_dir}/ref_${_target_var}"
        if [ -s "$_result_file" ]; then
            export "${_target_var}=$(command cat "$_result_file")"
        fi
    done

    # Collect FILE_REF results → write to /dev/shm, export file path
    local _file_name _uri_field _file_ext _file_path _file_tmp
    for _ref_var in $(compgen -v | command grep '^OP_.\+_FILE_REF$'); do
        _target_var="${_ref_var#OP_}"
        _target_var="${_target_var%_FILE_REF}"
        [ -z "$_target_var" ] && continue
        [ -n "${!_target_var:-}" ] && continue
        _ref_value="${!_ref_var:-}"
        [ -z "$_ref_value" ] && continue
        _result_file="${_op_tmp_dir}/fileref_${_target_var}_${_ref_value##*/}"
        if [ -s "$_result_file" ]; then
            _file_name=$(echo "$_target_var" | command tr '[:upper:]_' '[:lower:]-')
            _uri_field="${_ref_value##*/}"
            case "$_uri_field" in
                *.*) _file_ext=".${_uri_field##*.}" ;;
                *) _file_ext="" ;;
            esac
            _file_path="/dev/shm/${_file_name}${_file_ext}"
            # 0600-from-creation via mktemp, then rename over the final path.
            # -T replaces a planted symlink (even to a directory) instead of
            # following it, and fails on a planted directory. Export only once
            # the path holds our content (#1903). -T is GNU coreutils;
            # lib/features/op-cli.sh fails the build without it. On failure
            # warn with the name and path only — never the value (#1917).
            _file_tmp=""
            if _file_tmp=$(mktemp "${_file_path}.XXXXXX" 2>/dev/null) &&
                command cat "$_result_file" >"$_file_tmp" &&
                mv -fT "$_file_tmp" "$_file_path"; then
                export "${_target_var}=${_file_path}"
            else
                [ -n "$_file_tmp" ] && command rm -f "$_file_tmp"
                printf 'op-secrets: could not write %s to %s; not exported\n' \
                    "$_target_var" "$_file_path" >&2
            fi
            _file_tmp=""
        fi
    done

    rm -rf "$_op_tmp_dir"

    # Restore xtrace state
    eval "$_old_xtrace"
}

# ----------------------------------------------------------------------------
# Smart Git Identity Resolution
# ----------------------------------------------------------------------------
# If GIT_USER_NAME wasn't resolved by _op_load_secrets (e.g., the referenced
# item is a 1Password Identity with separate first/last name fields instead of
# a single "full name" field), try combining first name + last name.
# Falls back to "Devcontainer" if nothing resolves.
_op_resolve_git_identity() {
    # Skip entirely if both are already set (e.g. from cache) — checked first
    # so the common cached case never probes op.
    if [ -n "${GIT_USER_NAME:-}" ] && [ -n "${GIT_USER_EMAIL:-}" ]; then
        return 0
    fi
    _op_cli_ready || return 0

    local _old_xtrace
    _old_xtrace=$(set +o | command grep xtrace)
    set +x

    # Resolve GIT_USER_NAME: try custom "full name" field, then first+last
    if [ -z "${GIT_USER_NAME:-}" ] && [ -n "${OP_GIT_USER_NAME_REF:-}" ]; then
        local _base_path="${OP_GIT_USER_NAME_REF%/*}"
        local _git_tmp_dir _first _last
        _git_tmp_dir=$(mktemp -d /dev/shm/op-git.XXXXXX)
        chmod 700 "$_git_tmp_dir"
        (op read "${_base_path}/first name" 2>/dev/null >"${_git_tmp_dir}/first") &
        (op read "${_base_path}/last name" 2>/dev/null >"${_git_tmp_dir}/last") &
        wait
        _first="" _last=""
        [ -s "${_git_tmp_dir}/first" ] && _first=$(command cat "${_git_tmp_dir}/first")
        [ -s "${_git_tmp_dir}/last" ] && _last=$(command cat "${_git_tmp_dir}/last")
        rm -rf "$_git_tmp_dir"
        if [ -n "${_first}" ] || [ -n "${_last}" ]; then
            local _full_name="${_first}${_first:+ }${_last}"
            export GIT_USER_NAME="$_full_name"
        fi
    fi

    # Apply defaults so git operations never fail
    if [ -z "${GIT_USER_NAME:-}" ]; then
        export GIT_USER_NAME="Devcontainer"
    fi
    if [ -z "${GIT_USER_EMAIL:-}" ]; then
        export GIT_USER_EMAIL="devcontainer@localhost"
    fi

    eval "$_old_xtrace"
}

# Write cache only if it doesn't exist yet (cache miss path)
_op_write_cache() {
    _op_cli_ready || return 0
    # mktemp creates the temp 0600 with an unpredictable name (#1903): no
    # umask window, no guessable path in world-writable /dev/shm.
    # Any failure removes the temp, leaves an existing cache alone, and warns
    # with the path only (#1917).
    local _cache_tmp
    _cache_tmp=$(mktemp "${_OP_SECRETS_CACHE}.XXXXXX" 2>/dev/null) || {
        printf 'op-secrets: could not create a temp for %s; cache not written\n' \
            "$_OP_SECRETS_CACHE" >&2
        return 0
    }
    local _old_xtrace
    _old_xtrace=$(set +o | command grep xtrace)
    set +x
    {
        local _ref_var _target_var
        for _ref_var in $(compgen -v | command grep '^OP_.\+_REF$' | command grep -v '_FILE_REF$'); do
            _target_var="${_ref_var#OP_}"
            _target_var="${_target_var%_REF}"
            [ -z "$_target_var" ] && continue
            [ -z "${!_target_var:-}" ] && continue
            printf 'export %s=%q\n' "$_target_var" "${!_target_var}"
        done
        for _ref_var in $(compgen -v | command grep '^OP_.\+_FILE_REF$'); do
            _target_var="${_ref_var#OP_}"
            _target_var="${_target_var%_FILE_REF}"
            [ -z "$_target_var" ] && continue
            [ -z "${!_target_var:-}" ] && continue
            printf 'export %s=%q\n' "$_target_var" "${!_target_var}"
        done
        printf 'export GIT_USER_NAME=%q\n' "${GIT_USER_NAME:-}"
        printf 'export GIT_USER_EMAIL=%q\n' "${GIT_USER_EMAIL:-}"
    } >"$_cache_tmp" && mv -fT "$_cache_tmp" "$_OP_SECRETS_CACHE" || {
        command rm -f "$_cache_tmp"
        printf 'op-secrets: could not write %s; cache not written\n' \
            "$_OP_SECRETS_CACHE" >&2
    }
    _cache_tmp=""
    eval "$_old_xtrace"
}

# A signal between a secret temp's mktemp and its rename would otherwise
# strand a 0600 secret under a random name in /dev/shm (#1917). Installed only
# inside the resolution subshells below — never in the user's shell — so the
# handler may exit. The temp vars are the resolvers' locals, visible here by
# bash's dynamic scoping while the signal interrupts them.
# Installed first in the subshell, before any mktemp. A signal landing inside
# a mktemp substitution can fire before its variable is assigned; that strands
# at most an empty 0600 file or dir, since content is only written afterwards.
_op_trap_inflight() {
    trap '_op_cleanup_inflight; exit 130' INT
    trap '_op_cleanup_inflight; exit 143' TERM
}
# The `op read` jobs are stopped and reaped before their output dir is removed,
# so none can still be writing a secret into it. The handlers exit 130/143
# rather than re-raising: the user's shell then finishes its init (aliases,
# cache load) instead of aborting the rest of this file on a Ctrl-C.
_op_cleanup_inflight() {
    local _jobs
    _jobs=$(jobs -p)
    if [ -n "$_jobs" ]; then
        # shellcheck disable=SC2086 # one pid per word
        kill -TERM $_jobs 2>/dev/null
        wait 2>/dev/null
    fi
    [ -n "${_file_tmp:-}" ] && command rm -f "$_file_tmp"
    [ -n "${_cache_tmp:-}" ] && command rm -f "$_cache_tmp"
    [ -n "${_op_tmp_dir:-}" ] && command rm -rf "$_op_tmp_dir"
    [ -n "${_git_tmp_dir:-}" ] && command rm -rf "$_git_tmp_dir"
}

# ----------------------------------------------------------------------------
# Shell initialization: non-interactive vs interactive
# ----------------------------------------------------------------------------
if [[ $- != *i* ]]; then
    # Non-interactive (e.g. VS Code userEnvProbe): background the slow work
    # so the env probe completes fast while secrets resolve asynchronously
    (
        _op_trap_inflight
        _op_load_secrets
        _op_resolve_git_identity
        if [ ! -f "$_OP_SECRETS_CACHE" ]; then
            _op_write_cache
        fi
    ) &
    disown
    return 0
fi

# ----------------------------------------------------------------------------
# Interactive shell: load secrets synchronously, define aliases & helpers
# ----------------------------------------------------------------------------
# Resolution runs in a subshell so resolved values never land in this shell's
# environment; only the cache's non-secret entries are loaded afterwards (#1870).
(
    _op_trap_inflight
    _op_load_secrets
    _op_resolve_git_identity
    if [ ! -f "$_OP_SECRETS_CACHE" ]; then
        _op_write_cache
    fi
)
_op_load_cache

# ----------------------------------------------------------------------------
# 1Password Aliases
# ----------------------------------------------------------------------------
# Common shortcuts
alias ops='op signin'
alias opl='op vault list'
alias opg='op item get'
alias opi='op inject'

# ----------------------------------------------------------------------------
# op-env - Load environment variables from 1Password
#
# ⚠️  SECURITY WARNING:
#   This function uses eval which can expose secrets in:
#   - Command history (if histappend is enabled)
#   - Process listings (ps aux shows full command)
#   - Debug logs (if set -x is enabled)
#
#   Consider using op-env-safe() instead for better security.
#
# Usage:
#   eval $(op-env <vault>/<item>)
#
# Example:
#   eval $(op-env Development/API-Keys)
# ----------------------------------------------------------------------------
op-env() {
    if [ -z "$1" ]; then
        echo "Usage: op-env <vault>/<item>" >&2
        return 1
    fi

    op item get "$1" --format json | jq -r '.fields[] | select(.purpose == "NOTES" or .type == "CONCEALED") | "export " + .label + "=" + (.value | @sh)'
}

# ----------------------------------------------------------------------------
# op-env-safe - Load environment variables from 1Password (RECOMMENDED)
#
# Safer alternative to op-env that exports variables directly without eval.
# Prevents credential exposure in command history and process listings.
#
# Usage:
#   op-env-safe <vault>/<item>
#
# Example:
#   op-env-safe Development/API-Keys
#   echo \$API_KEY  # Variable is now available
# ----------------------------------------------------------------------------
op-env-safe() {
    # Disable command echoing to prevent exposure in logs
    local old_x_state=$(set +o | command grep xtrace)
    set +x

    if [ -z "$1" ]; then
        echo "Usage: op-env-safe <vault>/<item>" >&2
        eval "$old_x_state"
        return 1
    fi

    local item="$1"
    local json_output

    # Fetch secrets from 1Password
    if ! json_output=$(op item get "$item" --format json 2>/dev/null); then
        echo "Failed to fetch secrets from 1Password: $item" >&2
        eval "$old_x_state"
        return 1
    fi

    # Parse and export variables safely using tab-separated output from jq
    local _found=false
    while IFS=$'\t' read -r _label _value; do
        [ -z "$_label" ] && continue
        export "$_label=$_value"
        _found=true
    done < <(echo "$json_output" | jq -r '.fields[] | select(.purpose == "NOTES" or .type == "CONCEALED") | [.label, .value] | @tsv' 2>/dev/null)

    if [ "$_found" = "false" ]; then
        echo "No environment variables found in 1Password item: $item" >&2
        eval "$old_x_state"
        return 1
    fi

    # Re-enable command echoing if it was on
    eval "$old_x_state"
}

# ----------------------------------------------------------------------------
# op-exec - Execute command with secrets from 1Password
#
# Uses op-env-safe internally to avoid credential exposure.
#
# Usage:
#   op-exec <vault>/<item> <command> [args...]
#
# Example:
#   op-exec Development/API-Keys npm run deploy
# ----------------------------------------------------------------------------
op-exec() {
    if [ -z "$1" ] || [ -z "$2" ]; then
        echo "Usage: op-exec <vault>/<item> <command> [args...]" >&2
        return 1
    fi

    local item="$1"
    shift

    # Use op-env-safe to load secrets securely
    op-env-safe "$item" || return 1
    "$@"
}

# Note: We leave set +u and set +e in place for interactive shells
# to prevent errors with undefined variables or failed commands
