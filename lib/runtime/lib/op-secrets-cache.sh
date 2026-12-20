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
#   op_secrets_cache_check [cache]  - return 0 when the cache would be trusted,
#                                     1 when it is absent or refused.
#
# A cache that EXISTS but is refused gets one non-secret stderr line naming
# the failed check (#1941). get and check always report it. load reports it
# only in an interactive shell, because it runs in every BASH_ENV shell. A
# missing cache is always silent.
#
# Both open the cache ONCE on fd 9 and source /dev/fd/9, never the path, so
# the file that is checked is the file that is sourced (#1943). Before the open,
# _op_secrets_cache_openable refuses a non-regular file or a symlink. After it,
# _op_secrets_cache_trusted judges the open file (regular, owned by the current
# user, mode 0600, and the same inode the path names). Both disable xtrace while
# a secret may be in flight.

_OP_SECRETS_CACHE_DEFAULT="/dev/shm/op-secrets-cache"

# Pre-open path checks (#1904). Opening a FIFO would block shell startup, and
# opening a symlink follows it to wherever it points. One check per line keeps
# each independently mutation-testable. An unreadable cache (e.g. another
# user's 0600 file) gets past these; each caller refuses it with a silent
# probe open.
#
# Residual risk (#1943): a same-user swap of the path to a FIFO between these
# checks and the open can still block the open (a hang, never a bypass: the
# post-open checks reject a non-regular file). Same user or root only, since
# /dev/shm is sticky.
_op_secrets_cache_openable() {
    local _c="$1"
    [ -f "$_c" ] || return 1
    [ ! -L "$_c" ] || return 1
}

# Post-open checks on the file the caller opened on fd 9 (#1943). Sourcing
# EXECUTES the file, so it must be a regular file, owned by the current user, at
# mode 0600 (any other mode means others could have written it). 45-op-secrets.sh
# creates the cache 0600 via mktemp, so a genuine cache always passes. These
# checks judge the OPEN file, and the callers source /dev/fd/9, so a path swap
# after the check cannot change what is sourced. The final inode comparison
# proves fd 9 is the file the path names directly, not one reached through a
# symlink swapped in before the open.
_op_secrets_cache_trusted() {
    local _c="$1" _f="/dev/fd/9" _mode _id
    [ -f "$_f" ] || return 1
    [ -O "$_f" ] || return 1
    # -L: follow /dev/fd/9 to the open file and judge that file's own mode.
    _mode=$(command stat -L -c %a -- "$_f" 2>/dev/null) || return 1
    [ "$_mode" = "600" ] || return 1
    _id=$(command stat -L -c %d:%i -- "$_f" 2>/dev/null) || return 1
    [ "$_id" = "$(command stat -c %d:%i -- "$_c" 2>/dev/null)" ] || return 1
}

# Why a refused cache was refused, for the diagnostic only (#1941). This
# re-inspects the PATH after a check failed. It never gates trust: the checks
# above decide, and a race here can at worst mislabel the reason. Prints
# metadata only (type, uid, mode), never contents.
_op_secrets_cache_explain() {
    local _c="$1" _mode _uid
    if [ -L "$_c" ]; then
        printf 'is a symlink'
    elif [ ! -f "$_c" ]; then
        printf 'is not a regular file'
    elif [ ! -O "$_c" ]; then
        # Before -r: a foreign 0600 cache is also unreadable, and the owner is
        # the actionable part (a UID remap, or a root `docker exec`).
        _uid=$(command stat -c %u -- "$_c" 2>/dev/null) || _uid="?"
        printf 'is owned by uid %s, not %s' "$_uid" "${EUID:-?}"
    elif [ ! -r "$_c" ]; then
        printf 'is not readable'
    elif ! _mode=$(command stat -c %a -- "$_c" 2>/dev/null); then
        printf 'could not be stat-ed'
    elif [ "$_mode" != "600" ]; then
        printf 'has mode %s (want 600)' "$_mode"
    else
        printf 'changed while being read'
    fi
}

# Report a refused cache once per shell on stderr (#1941). Silent when the path
# is gone (no cache, or unlinked mid-read), and after the first report. The
# flag is a plain shell variable: subshells inherit it, but a report made
# INSIDE one (e.g. `v=$(op_secrets_cache_get ...)`) does not reach the parent,
# so a caller that reads several names that way should run
# op_secrets_cache_check once in its own shell first, as with-op-secrets
# does. Never fails, even with fd 2 closed.
_op_secrets_cache_refused() {
    local _c="$1"
    [ -e "$_c" ] || [ -L "$_c" ] || return 0
    [ -z "${_OP_SECRETS_CACHE_WARNED:-}" ] || return 0
    _OP_SECRETS_CACHE_WARNED=1
    printf 'op-secrets-cache: refusing %s: %s; cached secrets are unavailable (see docs/claude-code/secrets-and-setup.md, Troubleshooting)\n' \
        "$_c" "$(_op_secrets_cache_explain "$_c")" >&2 2>/dev/null || :
    return 0
}

# load runs in every shell, so it reports only when a human is looking.
_op_secrets_cache_load_refused() {
    case "$-" in
        *i*) _op_secrets_cache_refused "$1" ;;
    esac
    return 0
}

op_secrets_cache_check() {
    local _cache="${1:-$_OP_SECRETS_CACHE_DEFAULT}"
    if _op_secrets_cache_openable "$_cache" &&
        { { :; } 2>/dev/null 9<"$_cache"; } &&
        _op_secrets_cache_trusted "$_cache" 9<"$_cache"; then
        return 0
    fi
    _op_secrets_cache_refused "$_cache"
    return 1
}

# Print the value of NAME from the cache. The cache is sourced inside a
# subshell, so nothing it exports reaches the caller's environment.
op_secrets_cache_get() {
    local _name="${1:-}" _cache="${2:-$_OP_SECRETS_CACHE_DEFAULT}"
    case "$_name" in
        '' | *[!A-Za-z0-9_]* | [0-9]*) return 2 ;;
    esac
    _op_secrets_cache_openable "$_cache" || {
        _op_secrets_cache_refused "$_cache"
        return 1
    }
    # Silent probe: an unreadable cache, or one unlinked after the pre-open
    # checks, would fail the 9< open below with an error printed at shell
    # start. 2>/dev/null precedes 9< so the probe's failure is silent, and it
    # needs no open fd 2 from the caller. The probe guards against noise only;
    # the trust checks judge the real fd 9.
    { :; } 2>/dev/null 9<"$_cache" || {
        _op_secrets_cache_refused "$_cache"
        return 1
    }
    _op_secrets_cache_get_open "$_name" "$_cache" 9<"$_cache"
}

# op_secrets_cache_get with the cache already open on fd 9.
_op_secrets_cache_get_open() {
    local _name="$1" _cache="$2"
    _op_secrets_cache_trusted "$_cache" || {
        _op_secrets_cache_refused "$_cache"
        return 1
    }
    (
        set +x
        # shellcheck source=/dev/null
        . /dev/fd/9 2>/dev/null
        [ -n "${!_name:-}" ] || exit 1
        printf '%s' "${!_name}"
    )
}

op_secrets_cache_load() {
    local _cache="${1:-$_OP_SECRETS_CACHE_DEFAULT}"
    _op_secrets_cache_openable "$_cache" || {
        _op_secrets_cache_load_refused "$_cache"
        return 0
    }
    # silent probe, as in get
    { :; } 2>/dev/null 9<"$_cache" || {
        _op_secrets_cache_load_refused "$_cache"
        return 0
    }
    # load never fails: || : keeps a lost open race from tripping a caller's
    # set -e, and (deliberately) also turns off errexit inside the body,
    # including the legacy OP_SECRETS_EXPORT source of the cache.
    _op_secrets_cache_load_open "$_cache" 9<"$_cache" || :
    return 0
}

# op_secrets_cache_load with the cache already open on fd 9. A function, not a
# subshell, so its exports reach the caller's shell.
_op_secrets_cache_load_open() {
    local _cache="$1"
    _op_secrets_cache_trusted "$_cache" || {
        _op_secrets_cache_load_refused "$_cache"
        return 0
    }

    local _old_xtrace
    _old_xtrace=$(set +o | command grep xtrace)
    set +x

    if [ "${OP_SECRETS_EXPORT:-false}" = "true" ]; then
        # shellcheck source=/dev/null
        . /dev/fd/9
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
        . /dev/fd/9 2>/dev/null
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
