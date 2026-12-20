#!/bin/bash
# op-secrets-cache.sh — Load the 1Password secrets cache WITHOUT exporting
# resolved secret values into the shell environment (#1870)
#
# Sourced (never executed) by the shell loaders (bashrc.d 66-op-secrets-cache
# and 70-1password) and by the `with-op-secrets` launcher. Installed to
# /opt/container-runtime/lib/op-secrets-cache.sh.
#
# Why: 45-op-secrets.sh writes `export NAME=<value>` lines for every resolved
# OP_<NAME>_REF to /dev/shm/op-secrets-cache. Sourcing that file into a shell
# exports every secret, and editor env probes (devcontainers CLI / Zed
# `userEnvProbe`, default loginInteractiveShell) capture the probed shell's env
# and replay each variable as `docker exec -e NAME=value` on the HOST, where
# any user running `ps` can read it. So shells get only the non-secret entries;
# consumers that need a secret get it at point of use (`with-op-secrets`).
#
# Functions:
#   op_secrets_cache_load [cache]   - export only the non-secret cache entries
#                                     (GIT_USER_NAME, GIT_USER_EMAIL and the
#                                     /dev/shm path of each OP_<NAME>_FILE_REF).
#                                     OP_SECRETS_EXPORT=true sources the whole
#                                     cache instead (legacy, unsafe under
#                                     editors that forward the env).
#   op_secrets_cache_get NAME [cache]
#                                   - print one cached value on stdout (no
#                                     export); returns 1 when absent/empty.
#
# Both read the cache only when _op_secrets_cache_trusted accepts it (a regular
# file, not a symlink, owned by the current user, mode 0600), and both disable
# xtrace while a secret may be in flight.

_OP_SECRETS_CACHE_DEFAULT="/dev/shm/op-secrets-cache"

# Succeed only for a cache that is safe to source (#1904). Sourcing EXECUTES the
# file, so a symlink (which could point anywhere the user owns) or a cache that
# others could have written (any mode but 0600) is refused. 45-op-secrets.sh
# creates the cache 0600 via mktemp, so a genuine cache always passes. One check
# per line keeps each independently mutation-testable.
_op_secrets_cache_trusted() {
    local _c="$1" _mode
    [ -f "$_c" ] || return 1
    [ ! -L "$_c" ] || return 1
    [ -O "$_c" ] || return 1
    # -L: judge the file's own mode, leaving symlinks to the ! -L check above.
    _mode=$(command stat -L -c %a -- "$_c" 2>/dev/null) || return 1
    [ "$_mode" = "600" ] || return 1
}

# Print the value of NAME from the cache. The cache is sourced inside a
# subshell, so nothing it exports reaches the caller's environment.
op_secrets_cache_get() {
    local _name="${1:-}" _cache="${2:-$_OP_SECRETS_CACHE_DEFAULT}"
    case "$_name" in
        '' | *[!A-Za-z0-9_]* | [0-9]*) return 2 ;;
    esac
    _op_secrets_cache_trusted "$_cache" || return 1
    (
        set +x
        # shellcheck source=/dev/null
        . "$_cache" 2>/dev/null
        [ -n "${!_name:-}" ] || exit 1
        printf '%s' "${!_name}"
    )
}

op_secrets_cache_load() {
    local _cache="${1:-$_OP_SECRETS_CACHE_DEFAULT}"
    _op_secrets_cache_trusted "$_cache" || return 0

    local _old_xtrace
    _old_xtrace=$(set +o | command grep xtrace)
    set +x

    if [ "${OP_SECRETS_EXPORT:-false}" = "true" ]; then
        # shellcheck source=/dev/null
        . "$_cache"
        eval "$_old_xtrace"
        return 0
    fi

    # Allowlist: git identity plus every FILE_REF target. A FILE_REF target's
    # cached value is a /dev/shm path, not the secret itself — but if a user
    # sets both OP_FOO_REF and OP_FOO_FILE_REF, the cache's FOO may hold the
    # string secret. So a FILE_REF-derived name is exported ONLY when its value
    # is a /dev/shm/ path; anything else is treated as a secret and withheld.
    local _names="GIT_USER_NAME GIT_USER_EMAIL" _file_names="" _ref_var _n _pair
    for _ref_var in $(compgen -v | command grep '^OP_.\+_FILE_REF$'); do
        _n="${_ref_var#OP_}"
        _n="${_n%_FILE_REF}"
        [ -n "$_n" ] && _file_names="$_file_names $_n"
    done

    while IFS= read -r -d '' _pair; do
        _n="${_pair%%=*}"
        [ -n "${!_n:-}" ] && continue # direct env always wins
        export "$_n=${_pair#*=}"
    done < <(
        # shellcheck source=/dev/null
        . "$_cache" 2>/dev/null
        for _n in $_names; do
            [ -n "${!_n:-}" ] && printf '%s=%s\0' "$_n" "${!_n}"
        done
        for _n in $_file_names; do
            case "${!_n:-}" in
                /dev/shm/*) printf '%s=%s\0' "$_n" "${!_n}" ;;
            esac
        done
    )

    eval "$_old_xtrace"
    return 0
}
