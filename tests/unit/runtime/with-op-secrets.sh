#!/usr/bin/env bash
# Behavioural tests for lib/runtime/commands/with-op-secrets (#1870)
#
# The launcher injects named secrets into ONE exec'd command, reading them from
# the environment or the OP secrets cache. These tests run it against a
# scratch cache (never the live /dev/shm one) with a child that prints the
# variables it sees, and mutation-check the two properties that matter: the
# cache fallback actually resolves, and nothing but the requested names leaks
# into the child.

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../../framework.sh"
init_test_framework
test_suite "with-op-secrets launcher"

LAUNCHER_SRC="$PROJECT_ROOT/lib/runtime/commands/with-op-secrets"
LIB_SRC="$PROJECT_ROOT/lib/runtime/lib/op-secrets-cache.sh"

setup() {
    TEST_TEMP_DIR="$TEST_SCRATCH_BASE/with-op-secrets-$$-$RANDOM"
    command mkdir -p "$TEST_TEMP_DIR"
    CACHE_FILE="$TEST_TEMP_DIR/op-secrets-cache"
    {
        printf 'export KAGI_API_KEY=%q\n' "kagi-from-cache"
        printf 'export GITHUB_TOKEN=%q\n' "gh-from-cache"
        printf 'export TRICKY=%q\n' "a b 'c' \"d\" \$e;f"
        printf 'export GIT_USER_NAME=%q\n' "Cached User"
    } >"$CACHE_FILE"
    command chmod 600 "$CACHE_FILE"
}

teardown() {
    command rm -rf "${TEST_TEMP_DIR:-}" 2>/dev/null || true
}

run_test_with_setup() {
    setup
    run_test "$1" "$2"
    teardown
}

# Run launcher $1 in a clean env with the scratch cache; remaining args are
# extra env assignments, then `--`, then the launcher's own args.
_run() {
    local launcher="$1"
    shift
    local envs=()
    while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
        envs+=("$1")
        shift
    done
    shift
    command env -i BASH_ENV= PATH="/usr/bin:/bin" \
        OP_SECRETS_CACHE_FILE="$CACHE_FILE" OP_SECRETS_CACHE_LIB="$LIB_SRC" \
        "${envs[@]+"${envs[@]}"}" \
        bash "$launcher" "$@" 2>&1
}

# Child that prints the named vars (or <unset>).
_PRINT='for n in "$@"; do printf "%s=%s|" "$n" "${!n-<unset>}"; done'

_mutant() {
    local out="$1" script="$2" src="${3:-$LAUNCHER_SRC}"
    command sed -e "$script" "$src" >"$out"
    if command cmp -s "$src" "$out"; then
        echo "mutation did not apply: $script"
        return 1
    fi
    bash -n "$out" 2>/dev/null || {
        echo "mutation broke syntax: $script"
        return 1
    }
}

# sed scripts that delete guard lines of _op_secrets_cache_openable (pre-open,
# path) and _op_secrets_cache_trusted (post-open, fd 9) (#1904, #1943).
_MUT_SYMLINK='/\[ ! -L "\$_c" \] || return 1/d'
_MUT_OWNER='/\[ -O "\$_f" \] || return 1/d'
_MUT_MODE='/\[ "\$_mode" = "600" \] || return 1/d'
_MUT_SAMEFILE='/\[ "\$_id" = .* || return 1/d'

test_name_resolves_from_cache() {
    assert_equals "KAGI_API_KEY=kagi-from-cache|" \
        "$(_run "$LAUNCHER_SRC" -- KAGI_API_KEY -- bash -c "$_PRINT" _ KAGI_API_KEY)" \
        "NAME spec: value read from the cache"

    # Mutation: never consult the cache.
    local m="$TEST_TEMP_DIR/mutant" err
    err=$(_mutant "$m" 's/_value=$(op_secrets_cache_get "$_src" "$_cache") || _value=""/_value=""/') || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    assert_equals "KAGI_API_KEY=<unset>|" \
        "$(_run "$m" -- KAGI_API_KEY -- bash -c "$_PRINT" _ KAGI_API_KEY)" \
        "Mutant (no cache fallback) is caught"
}

test_dest_src_mapping() {
    assert_equals "GITHUB_PERSONAL_ACCESS_TOKEN=gh-from-cache|GITHUB_TOKEN=<unset>|" \
        "$(_run "$LAUNCHER_SRC" -- GITHUB_PERSONAL_ACCESS_TOKEN=GITHUB_TOKEN -- \
            bash -c "$_PRINT" _ GITHUB_PERSONAL_ACCESS_TOKEN GITHUB_TOKEN)" \
        "DEST=SRC: DEST set from the cache's SRC; SRC itself not exported"
}

test_env_wins_over_cache() {
    assert_equals "KAGI_API_KEY=direct|" \
        "$(_run "$LAUNCHER_SRC" KAGI_API_KEY=direct -- KAGI_API_KEY -- bash -c "$_PRINT" _ KAGI_API_KEY)" \
        "Already-set DEST wins"
    assert_equals "GITHUB_PERSONAL_ACCESS_TOKEN=env-src|" \
        "$(_run "$LAUNCHER_SRC" GITHUB_TOKEN=env-src -- GITHUB_PERSONAL_ACCESS_TOKEN=GITHUB_TOKEN -- \
            bash -c "$_PRINT" _ GITHUB_PERSONAL_ACCESS_TOKEN)" \
        "SRC from the environment beats the cache"
}

test_quoted_value_round_trips() {
    assert_equals "TRICKY=a b 'c' \"d\" \$e;f|" \
        "$(_run "$LAUNCHER_SRC" -- TRICKY -- bash -c "$_PRINT" _ TRICKY)" \
        "%q-quoted cache value is unquoted exactly, never executed"
}

test_only_requested_names_leak() {
    assert_equals "KAGI_API_KEY=kagi-from-cache|GITHUB_TOKEN=<unset>|GIT_USER_NAME=<unset>|" \
        "$(_run "$LAUNCHER_SRC" -- KAGI_API_KEY -- \
            bash -c "$_PRINT" _ KAGI_API_KEY GITHUB_TOKEN GIT_USER_NAME)" \
        "Child sees only the requested secret"

    # Mutation: the launcher sources the cache in-process instead of asking
    # the getter (which reads it in a subshell) for one value.
    local m="$TEST_TEMP_DIR/mutant" err
    err=$(_mutant "$m" 's/_value=$(op_secrets_cache_get "$_src" "$_cache") || _value=""/. "$_cache"; _value="${!_src:-}"/') || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    assert_equals "KAGI_API_KEY=kagi-from-cache|GITHUB_TOKEN=gh-from-cache|GIT_USER_NAME=Cached User|" \
        "$(_run "$m" -- KAGI_API_KEY -- bash -c "$_PRINT" _ KAGI_API_KEY GITHUB_TOKEN GIT_USER_NAME)" \
        "Mutant (cache sourced in-process) is caught: other secrets leak"
}

test_missing_everywhere_still_runs() {
    assert_equals "NOPE=<unset>|" \
        "$(_run "$LAUNCHER_SRC" -- NOPE -- bash -c "$_PRINT" _ NOPE)" \
        "Absent secret: command still runs, var unset"
    command rm -f "$CACHE_FILE"
    assert_equals "KAGI_API_KEY=<unset>|" \
        "$(_run "$LAUNCHER_SRC" -- KAGI_API_KEY -- bash -c "$_PRINT" _ KAGI_API_KEY)" \
        "No cache file: pass-through"
    assert_equals "KAGI_API_KEY=<unset>|" \
        "$(command env -i BASH_ENV= PATH="/usr/bin:/bin" OP_SECRETS_CACHE_FILE="$CACHE_FILE" \
            OP_SECRETS_CACHE_LIB="$TEST_TEMP_DIR/absent.sh" bash "$LAUNCHER_SRC" KAGI_API_KEY -- \
            bash -c "$_PRINT" _ KAGI_API_KEY 2>&1)" \
        "No loader library (op-cli not installed): pass-through"
}

# Assert foreign cache $1 (it sets ID=$2) is refused by the real library, still
# refused with only the mode check removed, and sourced once sed script $3 is
# applied. $3 must strip -O and whatever else would also reject $1, so the
# "sourced" result proves -O is what holds the line. Covers both readers: the
# launcher (op_secrets_cache_get) and op_secrets_cache_load.
_assert_foreign_refused() {
    local foreign="$1" want_id="$2" breaking="$3"
    local out
    out=$(CACHE_FILE="$foreign" _run "$LAUNCHER_SRC" -- ID -- bash -c "$_PRINT" _ ID)
    assert_equals "ID=<unset>|" "$(printf '%s' "$out" | command tail -n1)" \
        "Cache not owned by the user is never sourced"
    assert_contains "$out" "refusing $foreign: is owned by uid" \
        "The refusal names the owner check (#1941)"
    local ma="$TEST_TEMP_DIR/lib-no-mode.sh" mb="$TEST_TEMP_DIR/lib-no-owner.sh" err
    err=$(_mutant "$ma" "$_MUT_MODE" "$LIB_SRC") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    assert_equals "ID=<unset>|" \
        "$(CACHE_FILE="$foreign" LIB_SRC="$ma" _run "$LAUNCHER_SRC" -- ID -- bash -c "$_PRINT" _ ID | command tail -n1)" \
        "Mode check removed: -O alone still rejects the foreign cache"
    err=$(_mutant "$mb" "$breaking" "$LIB_SRC") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    assert_equals "ID=${want_id}|" \
        "$(CACHE_FILE="$foreign" LIB_SRC="$mb" _run "$LAUNCHER_SRC" -- ID -- bash -c "$_PRINT" _ ID)" \
        "Mutant (-O removed) is caught: foreign cache sourced"
    # The launcher only reaches op_secrets_cache_get; pin load too. ID is
    # not on load's allowlist, so probe it via OP_SECRETS_EXPORT=true (the
    # legacy path that sources the whole cache) to make sourcing visible.
    local probe="OP_SECRETS_EXPORT=true op_secrets_cache_load '$foreign'; printf '%s' \"\${ID-<unset>}\""
    assert_equals "<unset>[rc=0]" "$(_lib "$probe" | command tr -d '\n')" \
        "load: foreign-owned cache is never sourced"
    assert_equals "<unset>[rc=0]" "$(LIB_SRC="$ma" _lib "$probe" | command tr -d '\n')" \
        "load: mode check removed, -O alone still rejects the foreign cache"
    assert_equals "${want_id}[rc=0]" "$(LIB_SRC="$mb" _lib "$probe" | command tr -d '\n')" \
        "load: mutant (-O removed) is caught: foreign cache sourced"
}

# The fixture is a regular file passed directly as the cache, not via a
# symlink, so the ! -L check (#1904) cannot be what rejects it.
#
# Non-root: a root-owned /etc/os-release (it sets ID=...). It is 0644, so the
# mode check rejects it too; the breaking mutant drops both checks.
#
# Root (#1944): every file root owns passes -O, and os-release is root's own.
# Use a scratch cache chowned to uid 65534 at mode 0600: root can still read
# it, its mode and inode pass, so -O is the ONLY failing check, and dropping
# -O alone must make it sourced.
test_foreign_cache_ignored() {
    local foreign
    if [ "$(id -u)" = 0 ]; then
        foreign="$TEST_TEMP_DIR/foreign-cache"
        printf 'export ID=%q\n' "foreign-cache" >"$foreign"
        command chmod 600 "$foreign"
        if ! command chown 65534 "$foreign" 2>/dev/null ||
            [ "$(command stat -c %u -- "$foreign" 2>/dev/null)" != "65534" ]; then
            skip_test "running as root but cannot chown a scratch file to uid 65534: -O untested"
            return
        fi
        _assert_foreign_refused "$foreign" "foreign-cache" "$_MUT_OWNER"
        return
    fi
    foreign=$(command readlink -f /etc/os-release 2>/dev/null) || foreign=""
    if [ -n "$foreign" ] && [ -f "$foreign" ] && [ ! -L "$foreign" ] && [ ! -O "$foreign" ] &&
        command grep -q '^ID=' "$foreign" 2>/dev/null; then
        local host_id
        host_id=$(
            . "$foreign" 2>/dev/null
            printf '%s' "${ID:-}"
        )
        _assert_foreign_refused "$foreign" "$host_id" "$_MUT_OWNER;$_MUT_MODE"
    else
        skip_test "no regular foreign-owned sourceable os-release on this host"
    fi
}

test_usage_errors() {
    local out rc=0
    out=$(_run "$LAUNCHER_SRC" -- KAGI_API_KEY --) || rc=$?
    assert_equals "2" "$rc" "No command after -- → exit 2"
    assert_contains "$out" "Usage: with-op-secrets" "Usage printed"
    rc=0
    out=$(_run "$LAUNCHER_SRC" -- 'BAD-NAME' -- true) || rc=$?
    assert_equals "2" "$rc" "Invalid name → exit 2"
    assert_contains "$out" "invalid spec 'BAD-NAME'" "Invalid spec named"
    local spec
    for spec in 'FOO=' '=BAR' '1X'; do
        rc=0
        out=$(_run "$LAUNCHER_SRC" -- "$spec" -- true) || rc=$?
        assert_equals "2" "$rc" "Malformed spec '$spec' → exit 2"
        assert_contains "$out" "invalid spec '$spec'" "Malformed spec '$spec' named"
    done
    rc=0
    out=$(_run "$LAUNCHER_SRC" -- --help) || rc=$?
    assert_equals "2" "$rc" "--help → exit 2"
    assert_contains "$out" "Usage: with-op-secrets" "--help prints usage"
}

# The launcher execs the command, so its exit status must pass through, and
# running the launcher itself under `bash -x` must not trace a secret.
test_exit_status_and_xtrace() {
    local rc=0
    _run "$LAUNCHER_SRC" -- KAGI_API_KEY -- bash -c 'exit 7' >/dev/null || rc=$?
    assert_equals "7" "$rc" "Command exit status passes through"
    local trace
    trace=$(command env -i BASH_ENV= PATH="/usr/bin:/bin" \
        OP_SECRETS_CACHE_FILE="$CACHE_FILE" OP_SECRETS_CACHE_LIB="$LIB_SRC" \
        bash -x "$LAUNCHER_SRC" KAGI_API_KEY -- true 2>&1)
    assert_not_contains "$trace" "kagi-from-cache" "bash -x launcher: secret absent from trace"
    # Positive control: without the launcher's `set +x` the trace DOES carry it.
    local m="$TEST_TEMP_DIR/launcher-xtrace.sh" err
    err=$(_mutant "$m" '/^set +x$/d') || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    trace=$(command env -i BASH_ENV= PATH="/usr/bin:/bin" \
        OP_SECRETS_CACHE_FILE="$CACHE_FILE" OP_SECRETS_CACHE_LIB="$LIB_SRC" \
        bash -x "$m" KAGI_API_KEY -- true 2>&1)
    assert_contains "$trace" "kagi-from-cache" "Mutant (launcher keeps xtrace) is caught: secret traced"
}

# --- Library-level: op_secrets_cache_get / op_secrets_cache_load -------------

# Source the lib in a clean bash and run $1 (a snippet); stdout+rc printed.
_lib() {
    command env -i BASH_ENV= PATH="/usr/bin:/bin" CACHE="$CACHE_FILE" \
        bash -c '. "$1"; '"$1"'; printf "\n[rc=%s]" "$?"' _ "$LIB_SRC" 2>&1
}

test_cache_get_returns() {
    assert_equals "[rc=2]" "$(_lib 'op_secrets_cache_get 1x "$CACHE"' | command tail -n1)" "Leading-digit name rejected (2)"
    assert_equals "[rc=2]" "$(_lib 'op_secrets_cache_get a-b "$CACHE"' | command tail -n1)" "Non-identifier name rejected (2)"
    assert_equals "[rc=2]" "$(_lib 'op_secrets_cache_get "" "$CACHE"' | command tail -n1)" "Empty name rejected (2)"
    assert_equals "[rc=1]" "$(_lib 'op_secrets_cache_get NOPE "$CACHE"' | command tail -n1)" "Absent entry returns 1"
    printf 'export EMPTY_ONE=\n' >>"$CACHE_FILE"
    assert_equals "[rc=1]" "$(_lib 'op_secrets_cache_get EMPTY_ONE "$CACHE"' | command tail -n1)" "Empty value returns 1"
    assert_equals "[rc=1]" "$(_lib 'op_secrets_cache_get KAGI_API_KEY "$CACHE.missing"' | command tail -n1)" "Missing cache returns 1"
    assert_equals "a b 'c' \"d\" \$e;f
[rc=0]" "$(_lib 'op_secrets_cache_get TRICKY "$CACHE"')" "Quoted value printed verbatim, rc 0"
}

# Under `bash -x` no secret may reach the xtrace stream, and the caller's
# xtrace setting must survive the call.
test_xtrace_no_leak_and_restored() {
    local out
    out=$(_lib 'set -x; op_secrets_cache_load "$CACHE"; op_secrets_cache_get KAGI_API_KEY "$CACHE" >/dev/null; s=$-; set +x; case $s in *x*) echo XTRACE_RESTORED;; esac')
    assert_not_contains "$out" "kagi-from-cache" "Default load + get: secret absent from xtrace"
    assert_contains "$out" "XTRACE_RESTORED" "xtrace still on after load + get"
    out=$(_lib 'set -x; op_secrets_cache_load "$CACHE"; s=$-; set +x; case $s in *x*) echo XTRACE_RESTORED;; esac')
    assert_contains "$out" "XTRACE_RESTORED" "xtrace restored after load"
    out=$(_lib 'set -x; OP_SECRETS_EXPORT=true op_secrets_cache_load "$CACHE"; s=$-; set +x; case $s in *x*) echo XTRACE_RESTORED;; esac')
    assert_not_contains "$out" "kagi-from-cache" "Legacy export load: secret absent from xtrace"
    assert_contains "$out" "XTRACE_RESTORED" "xtrace restored after legacy load"
    # Positive control: a lib without its `set +x` guards traces the secret.
    local m="$TEST_TEMP_DIR/lib-xtrace.sh" err
    err=$(_mutant "$m" '/^ *set +x$/d' "$LIB_SRC") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    out=$(LIB_SRC="$m" _lib 'set -x; OP_SECRETS_EXPORT=true op_secrets_cache_load "$CACHE"; set +x')
    assert_contains "$out" "kagi-from-cache" "Mutant (lib keeps xtrace) is caught: secret traced"
}

# A symlinked cache is refused even when its target is the user's own 0600
# cache: sourcing follows the link, so the link could aim anywhere (#1904).
# Two layers refuse it: the pre-open ! -L check, and the post-open inode
# comparison (fd 9 is the link's target, lstat of the path is the link) (#1943).
test_cache_symlink_rejected() {
    local link="$TEST_TEMP_DIR/cache-link"
    command ln -s "$CACHE_FILE" "$link"
    assert_equals "[rc=1]" "$(_lib "op_secrets_cache_get KAGI_API_KEY '$link'" | command tail -n1)" \
        "get: symlinked cache returns 1"
    assert_equals "<unset>[rc=0]" \
        "$(_lib "op_secrets_cache_load '$link'; printf '%s' \"\${GIT_USER_NAME-<unset>}\"" | command tr -d '\n')" \
        "load: symlinked cache exports nothing"
    local ma="$TEST_TEMP_DIR/lib-no-symlink.sh" mb="$TEST_TEMP_DIR/lib-no-symlink-no-samefile.sh" err
    err=$(_mutant "$ma" "$_MUT_SYMLINK" "$LIB_SRC") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    assert_equals "[rc=1]" "$(LIB_SRC="$ma" _lib "op_secrets_cache_get KAGI_API_KEY '$link'" | command tail -n1)" \
        "! -L removed: the inode check alone still rejects the link (get)"
    assert_equals "<unset>[rc=0]" \
        "$(LIB_SRC="$ma" _lib "op_secrets_cache_load '$link'; printf '%s' \"\${GIT_USER_NAME-<unset>}\"" | command tr -d '\n')" \
        "! -L removed: the inode check alone still rejects the link (load)"
    err=$(_mutant "$mb" "$_MUT_SYMLINK;$_MUT_SAMEFILE" "$LIB_SRC") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    assert_equals "kagi-from-cache[rc=0]" \
        "$(LIB_SRC="$mb" _lib "op_secrets_cache_get KAGI_API_KEY '$link'" | command tr -d '\n')" \
        "Mutant (no symlink guard, no inode check) is caught: get reads through the link"
    assert_equals "Cached User[rc=0]" \
        "$(LIB_SRC="$mb" _lib "op_secrets_cache_load '$link'; printf '%s' \"\${GIT_USER_NAME-<unset>}\"" | command tr -d '\n')" \
        "Mutant (no symlink guard, no inode check) is caught: load reads through the link"
}

# The post-open checks judge fd 9, and fd 9 must be the file the path names
# (#1943). Open fd 9 on a DIFFERENT user-owned 0600 file. That is what a swap
# between the pre-open checks and the open looks like. The inode check refuses it.
test_cache_fd_path_mismatch_rejected() {
    local other="$TEST_TEMP_DIR/other-cache"
    printf 'export KAGI_API_KEY=other\n' >"$other"
    command chmod 600 "$other"
    # _lib runs under env -i, so the fd target is spliced in literally.
    local on_other="_op_secrets_cache_trusted \"\$CACHE\" 9<'$other'"
    local on_self='_op_secrets_cache_trusted "$CACHE" 9<"$CACHE"'
    assert_equals "[rc=1]" "$(_lib "$on_other" | command tail -n1)" \
        "fd 9 on a different file than the path is refused"
    assert_equals "[rc=0]" "$(_lib "$on_self" | command tail -n1)" \
        "Positive control: fd 9 on the path's own file is accepted"
    local m="$TEST_TEMP_DIR/lib-no-samefile.sh" err
    err=$(_mutant "$m" "$_MUT_SAMEFILE" "$LIB_SRC") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    assert_equals "[rc=0]" "$(LIB_SRC="$m" _lib "$on_other" | command tail -n1)" \
        "Mutant (no inode check) is caught: mismatched fd accepted"
}

# The post-open -f check on fd 9 stands on its own (#1943): a user-owned 0600
# FIFO opened read-write (O_RDWR never blocks on Linux) passes -O, the mode and
# the inode checks, so only [ -f "$_f" ] refuses it.
test_cache_fd_non_regular_rejected() {
    local fifo="$TEST_TEMP_DIR/fd-fifo"
    command mkfifo -m 600 "$fifo" 2>/dev/null || {
        skip_test "mkfifo unavailable in scratch"
        return
    }
    local probe="_op_secrets_cache_trusted '$fifo' 9<>'$fifo'"
    assert_equals "[rc=1]" "$(_lib "$probe" | command tail -n1)" \
        "fd 9 on a non-regular file is refused"
    local m="$TEST_TEMP_DIR/lib-no-fd-regular.sh" err
    err=$(_mutant "$m" '/\[ -f "\$_f" \] || return 1/d' "$LIB_SRC") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    assert_equals "[rc=0]" "$(LIB_SRC="$m" _lib "$probe" | command tail -n1)" \
        "Mutant (no post-open -f) is caught: FIFO on fd 9 accepted"
}

# An unreadable cache (e.g. another user's 0600 file) is refused SILENTLY by
# the probe open. Without the probe the 9< open fails and bash prints
# "Permission denied" at every shell start.
test_cache_unreadable_silent() {
    if [ "$(id -u)" = 0 ]; then
        skip_test "running as root: every file passes -r"
        return
    fi
    command chmod 000 "$CACHE_FILE"
    local out_real
    out_real=$(_lib 'op_secrets_cache_get KAGI_API_KEY "$CACHE"')
    assert_equals "[rc=1]" "$(printf '%s' "$out_real" | command tail -n1)" "get: unreadable cache returns 1"
    assert_contains "$out_real" "is not readable" "get: the refusal names the reason (#1941)"
    assert_not_contains "$out_real" "Permission denied" "get: no raw open error"
    assert_equals "<unset>[rc=0]" \
        "$(_lib 'op_secrets_cache_load "$CACHE"; printf "%s" "${GIT_USER_NAME-<unset>}"' | command tr -d '\n')" \
        "load: unreadable cache exports nothing, no stderr"
    local m="$TEST_TEMP_DIR/lib-unsilenced-open.sh" err
    err=$(_mutant "$m" 's/^    { :; } 2>\/dev\/null 9<"\$_cache" || {$/    { :; } 9<"$_cache" || {/' "$LIB_SRC") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    local out_load out_get
    out_load=$(LIB_SRC="$m" _lib 'op_secrets_cache_load "$CACHE"')
    out_get=$(LIB_SRC="$m" _lib 'op_secrets_cache_get KAGI_API_KEY "$CACHE"')
    command chmod 600 "$CACHE_FILE"
    assert_contains "$out_load" "Permission denied" \
        "Mutant (probe unsilenced) is caught: load prints the failed open"
    assert_contains "$out_get" "Permission denied" \
        "Mutant (probe unsilenced) is caught: get prints the failed open"
}

# The probe silences only itself: the reader body keeps the caller's stderr,
# so an error from the sourced cache content still surfaces (legacy
# OP_SECRETS_EXPORT path, which does not mute it) (#1943).
test_cache_body_stderr_preserved() {
    printf 'not_a_command_1943\n' >>"$CACHE_FILE"
    local probe='OP_SECRETS_EXPORT=true op_secrets_cache_load "$CACHE"; printf "%s" "${GIT_USER_NAME-<unset>}"'
    local out
    out=$(_lib "$probe")
    assert_contains "$out" "not_a_command_1943: command not found" \
        "load: an error in the sourced cache still reaches stderr"
    assert_contains "$(printf "%s" "$out" | command tr -d '\n')" "Cached User[rc=0]" "load: the cache is still sourced"
    local m="$TEST_TEMP_DIR/lib-body-muted.sh" err
    err=$(_mutant "$m" 's#_open "\$_cache" 9<"\$_cache" || :$#_open "$_cache" 2>/dev/null 9<"$_cache" || :#' "$LIB_SRC") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    assert_not_contains "$(LIB_SRC="$m" _lib "$probe")" "not_a_command_1943" \
        "Mutant (body stderr muted) is caught: the cache error is hidden"
}

# A lost open race (the cache unlinked after the pre-open checks) is refused
# silently by the probe, for load and get. load never fails, even under a
# caller's set -e: the || : on the body is pinned by making the body fail.
test_cache_load_lost_race_set_e() {
    local race='_op_secrets_cache_openable() { command rm -f "$1"; }'
    assert_equals "survived[rc=0]" \
        "$(_lib "set -e; $race; op_secrets_cache_load \"\$CACHE\"; printf survived" | command tr -d '\n')" \
        "load: a lost race under set -e returns 0, silently"
    printf 'export KAGI_API_KEY=x\n' >"$CACHE_FILE"
    command chmod 600 "$CACHE_FILE"
    assert_equals "[rc=1]" "$(_lib "$race; op_secrets_cache_get KAGI_API_KEY \"\$CACHE\"" | command tr -d '\n')" \
        "get: a lost race returns 1, silently"
    printf 'export GIT_USER_NAME=x\n' >"$CACHE_FILE"
    command chmod 600 "$CACHE_FILE"
    local fail='set -e; _op_secrets_cache_load_open() { return 7; }; op_secrets_cache_load "$CACHE"; printf survived'
    assert_equals "survived[rc=0]" "$(_lib "$fail" | command tr -d '\n')" \
        "load: a failing body under set -e still returns 0"
    local m="$TEST_TEMP_DIR/lib-no-set-e-guard.sh" err
    err=$(_mutant "$m" 's/9<"\$_cache" || :$/9<"$_cache"/' "$LIB_SRC") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    assert_not_contains "$(LIB_SRC="$m" _lib "$fail")" "survived" \
        "Mutant (no || :) is caught: set -e aborts the caller"
}

# A caller with stderr CLOSED (cron, daemons: `cmd 2>&-`) still resolves the
# cache: the probe opens its own /dev/null, so no reader needs an open fd 2.
test_cache_closed_stderr_resolves() {
    assert_equals "kagi-from-cache[rc=0]" \
        "$(_lib 'op_secrets_cache_get KAGI_API_KEY "$CACHE" 2>&-' | command tr -d '\n')" \
        "get: resolves with the caller's stderr closed"
    assert_equals "Cached User[rc=0]" \
        "$(_lib '{ op_secrets_cache_load "$CACHE"; } 2>&-; printf "%s" "${GIT_USER_NAME-<unset>}"' | command tr -d '\n')" \
        "load: resolves with the caller's stderr closed"
    # Mutant: make get's probe depend on the caller's fd 2 (the cycle-3
    # regression shape: an 8>&2 dup fails when fd 2 is closed).
    local m="$TEST_TEMP_DIR/lib-probe-needs-fd2.sh" err
    err=$(_mutant "$m" '0,/^    { :; } 2>\/dev\/null 9<"\$_cache" || {$/s//    { :; } 8>\&2 2>\/dev\/null 9<"$_cache" || {/' "$LIB_SRC") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    assert_equals "[rc=1]" \
        "$(LIB_SRC="$m" _lib 'op_secrets_cache_get KAGI_API_KEY "$CACHE" 2>&-' | command tr -d '\n')" \
        "Mutant (probe needs fd 2) is caught: get fails with stderr closed"
    local ml="$TEST_TEMP_DIR/lib-load-probe-needs-fd2.sh"
    err=$(_mutant "$ml" '/# silent probe, as in get$/{n;s/^    { :; } 2>\/dev\/null 9<"\$_cache" || {$/    { :; } 8>\&2 2>\/dev\/null 9<"$_cache" || {/}' "$LIB_SRC") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    assert_equals "<unset>[rc=0]" \
        "$(LIB_SRC="$ml" _lib '{ op_secrets_cache_load "$CACHE"; } 2>&-; printf "%s" "${GIT_USER_NAME-<unset>}"' | command tr -d '\n')" \
        "Mutant (load probe needs fd 2) is caught: load exports nothing with stderr closed"
}

# The path vanishes AFTER the fd 9 open (#1943): a stub `stat` unlinks it just
# before the inode check's lstat of the path. The lstat fails, the comparison
# fails, and both readers refuse silently; the path stat's own 2>/dev/null is
# what keeps that failure off shell start.
test_cache_unlinked_after_open_silent() {
    local real_stat stub="$TEST_TEMP_DIR/stub-unlink"
    real_stat=$(command -v stat)
    command mkdir -p "$stub"
    {
        printf '#!/bin/bash\n'
        printf 'if [ "$1" = -c ] && [ "${!#}" = "$UNLINK_PATH" ]; then /bin/rm -f "$UNLINK_PATH"; fi\n'
        printf 'exec "%s" "$@"\n' "$real_stat"
    } >"$stub/stat"
    command chmod +x "$stub/stat"
    command cp "$CACHE_FILE" "$TEST_TEMP_DIR/pristine"
    _unlink_lib() {
        command cp "$TEST_TEMP_DIR/pristine" "$CACHE_FILE"
        command chmod 600 "$CACHE_FILE"
        command env -i BASH_ENV= PATH="$stub:/usr/bin:/bin" CACHE="$CACHE_FILE" UNLINK_PATH="$CACHE_FILE" \
            bash -c '. "$1"; '"$2"'; printf "\n[rc=%s]" "$?"' _ "$1" 2>&1 | command tr -d '\n'
    }
    local get='op_secrets_cache_get KAGI_API_KEY "$CACHE"'
    local load='op_secrets_cache_load "$CACHE"; printf "%s" "${GIT_USER_NAME-<unset>}"'
    assert_equals "[rc=1]" "$(_unlink_lib "$LIB_SRC" "$get")" \
        "get: path unlinked after the open is refused, silently"
    assert_equals "<unset>[rc=0]" "$(_unlink_lib "$LIB_SRC" "$load")" \
        "load: path unlinked after the open exports nothing, silently"
    local m="$TEST_TEMP_DIR/lib-loud-path-stat.sh" err
    err=$(_mutant "$m" 's/ -- "\$_c" 2>\/dev\/null)/ -- "$_c")/' "$LIB_SRC") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    assert_contains "$(_unlink_lib "$m" "$get")" "No such file" \
        "Mutant (path stat not silenced) is caught: the vanished path is printed"
}

# Check-then-source (#1943): a swap of the path AFTER every check passed must
# not change what is sourced. A stub `stat` (the lib calls `command stat`, so
# PATH reaches it) runs the real stat, then on the last check (the lstat of the
# path) moves an evil 0600 cache over the path. The real lib sources the fd it
# checked. A mutant that re-opens the path sources the evil file.
test_cache_swap_after_check_not_sourced() {
    local real_stat stub="$TEST_TEMP_DIR/stub-bin" pristine="$TEST_TEMP_DIR/pristine-cache"
    real_stat=$(command -v stat)
    command mkdir -p "$stub"
    {
        printf '#!/bin/bash\n'
        printf '"%s" "$@" || exit\n' "$real_stat"
        printf 'if [ "$1" = -c ] && [ "${!#}" = "$SWAP_PATH" ] && [ -f "$SWAP_FROM" ]; then\n'
        printf '    /bin/mv -f "$SWAP_FROM" "$SWAP_PATH"\n'
        printf 'fi\n'
    } >"$stub/stat"
    command chmod +x "$stub/stat"
    command cp "$CACHE_FILE" "$pristine"

    # Run $2 against lib $1 with a fresh genuine cache and an evil one queued.
    _swap_lib() {
        local evil="$TEST_TEMP_DIR/evil-cache"
        command cp "$pristine" "$CACHE_FILE"
        command chmod 600 "$CACHE_FILE"
        {
            printf 'export KAGI_API_KEY=%q\n' "evil"
            printf 'export GIT_USER_NAME=%q\n' "Evil User"
        } >"$evil"
        command chmod 600 "$evil"
        command env -i BASH_ENV= PATH="$stub:/usr/bin:/bin" CACHE="$CACHE_FILE" \
            SWAP_PATH="$CACHE_FILE" SWAP_FROM="$evil" \
            bash -c '. "$1"; '"$2"'; printf "\n[rc=%s]" "$?"' _ "$1" 2>&1
    }
    local get='op_secrets_cache_get KAGI_API_KEY "$CACHE"'
    local load='op_secrets_cache_load "$CACHE"; printf "%s" "${GIT_USER_NAME-<unset>}"'
    assert_equals "kagi-from-cache[rc=0]" "$(_swap_lib "$LIB_SRC" "$get" | command tr -d '\n')" \
        "get: path swapped after the checks, the checked file is sourced"
    assert_file_contains "$CACHE_FILE" "KAGI_API_KEY=evil" "the stub really swapped the path"
    assert_equals "Cached User[rc=0]" "$(_swap_lib "$LIB_SRC" "$load" | command tr -d '\n')" \
        "load: path swapped after the checks, the checked file is sourced"

    # Mutant: re-open the path instead of sourcing the checked fd.
    local m="$TEST_TEMP_DIR/lib-source-path.sh" err
    err=$(_mutant "$m" 's|\. /dev/fd/9|. "$_cache"|' "$LIB_SRC") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    assert_equals "evil[rc=0]" "$(_swap_lib "$m" "$get" | command tr -d '\n')" \
        "Mutant (sources the path) is caught: get sources the swapped-in file"
    assert_equals "Evil User[rc=0]" "$(_swap_lib "$m" "$load" | command tr -d '\n')" \
        "Mutant (sources the path) is caught: load sources the swapped-in file"
}

# A cache others could have written (anything but 0600) is refused (#1904).
test_cache_mode_rejected() {
    command chmod 644 "$CACHE_FILE"
    assert_equals "[rc=1]" "$(_lib 'op_secrets_cache_get KAGI_API_KEY "$CACHE"' | command tail -n1)" \
        "get: 0644 cache returns 1"
    assert_equals "<unset>[rc=0]" \
        "$(_lib 'op_secrets_cache_load "$CACHE"; printf "%s" "${GIT_USER_NAME-<unset>}"' | command tr -d '\n')" \
        "load: 0644 cache exports nothing"
    # The guard is "exactly 600", not "no group/other bits": stricter or
    # owner-exec modes are refused too, so a weakened comparison is caught.
    local mode
    for mode in 640 400 700; do
        command chmod "$mode" "$CACHE_FILE"
        assert_equals "[rc=1]" "$(_lib 'op_secrets_cache_get KAGI_API_KEY "$CACHE"' | command tail -n1)" \
            "get: 0$mode cache returns 1"
        assert_equals "<unset>[rc=0]" \
            "$(_lib 'op_secrets_cache_load "$CACHE"; printf "%s" "${GIT_USER_NAME-<unset>}"' | command tr -d '\n')" \
            "load: 0$mode cache exports nothing"
    done
    # Positive control: the same helper accepts the same file at 0600, so the
    # rejections above are the mode check and not a broken fixture.
    command chmod 600 "$CACHE_FILE"
    assert_equals "kagi-from-cache[rc=0]" \
        "$(_lib 'op_secrets_cache_get KAGI_API_KEY "$CACHE"' | command tr -d '\n')" \
        "get: 0600 cache accepted"
    assert_equals "Cached User[rc=0]" \
        "$(_lib 'op_secrets_cache_load "$CACHE"; printf "%s" "${GIT_USER_NAME-<unset>}"' | command tr -d '\n')" \
        "load: 0600 cache accepted"
    command chmod 644 "$CACHE_FILE"
    local m="$TEST_TEMP_DIR/lib-no-mode.sh" err
    err=$(_mutant "$m" "$_MUT_MODE" "$LIB_SRC") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    assert_equals "kagi-from-cache[rc=0]" \
        "$(LIB_SRC="$m" _lib 'op_secrets_cache_get KAGI_API_KEY "$CACHE"' | command tr -d '\n')" \
        "Mutant (no mode guard) is caught: get reads a 0644 cache"
    assert_equals "Cached User[rc=0]" \
        "$(LIB_SRC="$m" _lib 'op_secrets_cache_load "$CACHE"; printf "%s" "${GIT_USER_NAME-<unset>}"' | command tr -d '\n')" \
        "Mutant (no mode guard) is caught: load reads a 0644 cache"
}

# A non-regular cache is refused (-f). A user-owned 0600 FIFO passes every
# other check, and sourcing it would block shell startup on the open.
test_cache_non_regular_rejected() {
    local fifo="$TEST_TEMP_DIR/cache-fifo"
    command mkfifo -m 600 "$fifo" 2>/dev/null || {
        skip_test "mkfifo unavailable in scratch"
        return
    }
    # The real lib must refuse without opening it (which would hang): bound it.
    assert_equals "[rc=1]" \
        "$(command timeout 10 env -i BASH_ENV= PATH="/usr/bin:/bin" \
            bash -c '. "$1"; op_secrets_cache_get KAGI_API_KEY "$2"; printf "\n[rc=%s]" "$?"' \
            _ "$LIB_SRC" "$fifo" 2>&1 | command tail -n1)" \
        "get: FIFO cache returns 1 without blocking"
    assert_equals "<unset>[rc=0]" \
        "$(command timeout 10 env -i BASH_ENV= PATH="/usr/bin:/bin" \
            bash -c '. "$1"; op_secrets_cache_load "$2"; printf "%s\n[rc=%s]" "${GIT_USER_NAME-<unset>}" "$?"' \
            _ "$LIB_SRC" "$fifo" 2>&1 | command tr -d '\n')" \
        "load: FIFO cache exports nothing without blocking"
    # Mutant (pre-open -f removed): with no writer, the 9< open of the FIFO
    # blocks, so the bounded probe is killed (rc 124) where the real lib
    # returned at once. Deterministic: no writer timing to race. The post-open
    # -f has its own mutant in test_cache_fd_non_regular_rejected.
    local m="$TEST_TEMP_DIR/lib-no-preopen-regular.sh" err
    err=$(_mutant "$m" '/\[ -f "\$_c" \] || return 1/d' "$LIB_SRC") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    command timeout 3 env -i BASH_ENV= PATH="/usr/bin:/bin" \
        bash -c '. "$1"; op_secrets_cache_get KAGI_API_KEY "$2"' _ "$m" "$fifo" >/dev/null 2>&1
    assert_equals "124" "$?" "Mutant (no pre-open -f) is caught: get blocks on the FIFO open"
    command timeout 3 env -i BASH_ENV= PATH="/usr/bin:/bin" \
        bash -c '. "$1"; op_secrets_cache_load "$2"' _ "$m" "$fifo" >/dev/null 2>&1
    assert_equals "124" "$?" "Mutant (no pre-open -f) is caught: load blocks on the FIFO open"
}

# A cache that exists but is refused says why, once, on stderr, with no secret
# in it (#1941). A missing cache stays silent. load reports only in an
# interactive shell: it runs in every BASH_ENV shell, so a non-interactive
# load must stay quiet. The "changed while being read" fallback reason needs a
# swap between the failed check and the re-inspection, which no fixture can
# time deterministically, so it is not asserted here.
_ilib() {
    # Interactive without a tty: drop bash's own job-control warnings.
    command env -i BASH_ENV= PATH="/usr/bin:/bin" CACHE="$CACHE_FILE" \
        bash --norc --noprofile -i -c '. "$1"; '"$1"'; printf "\n[rc=%s]" "$?"' _ "${LIB_SRC}" </dev/null 2>&1 |
        command grep -v -e '^bash: cannot set terminal process group' -e '^bash: no job control'
}

_refused_lines() { command grep -c "^op-secrets-cache: refusing" || :; }

test_cache_refusal_diagnostic() {
    local err
    local get='op_secrets_cache_get KAGI_API_KEY "$CACHE"'
    local load='op_secrets_cache_load "$CACHE"; printf "%s" "${GIT_USER_NAME-<unset>}"'
    local out

    command chmod 644 "$CACHE_FILE"
    out=$(_lib "$get")
    assert_contains "$out" "refusing $CACHE_FILE: has mode 644 (want 600)" "get: mode refusal names the mode"
    assert_not_contains "$out" "kagi-from-cache" "get: diagnostic carries no secret"
    assert_equals "[rc=1]" "$(printf '%s' "$out" | command tail -n1)" "get: still fails closed"
    out=$(_ilib "$load")
    assert_contains "$out" "has mode 644 (want 600)" "interactive load: mode refusal reported"
    assert_not_contains "$out" "Cached User" "interactive load: still exports nothing"
    assert_equals "<unset>[rc=0]" "$(_lib "$load" | command tr -d '\n')" \
        "non-interactive load: refused silently (no shell-start noise)"
    out=$(_lib "$get; $get; ( $get ); op_secrets_cache_check \"\$CACHE\"")
    assert_equals "1" "$(printf '%s\n' "$out" | _refused_lines)" "Reported once per shell"
    command chmod 600 "$CACHE_FILE"

    local link="$TEST_TEMP_DIR/cache-link"
    command ln -s "$CACHE_FILE" "$link"
    assert_contains "$(_lib "op_secrets_cache_get KAGI_API_KEY '$link'")" "refusing $link: is a symlink" \
        "get: symlink refusal named"

    local fifo="$TEST_TEMP_DIR/cache-fifo"
    if command mkfifo -m 600 "$fifo" 2>/dev/null; then
        assert_contains "$(command timeout 10 env -i BASH_ENV= PATH="/usr/bin:/bin" \
            bash -c '. "$1"; op_secrets_cache_get KAGI_API_KEY "$2"' _ "$LIB_SRC" "$fifo" 2>&1)" \
            "refusing $fifo: is not a regular file" "get: FIFO refusal named"
    fi

    local missing="$TEST_TEMP_DIR/no-such-cache"
    assert_equals "[rc=1]" "$(_lib "op_secrets_cache_get KAGI_API_KEY '$missing'" | command tr -d '\n')" \
        "get: missing cache is silent"
    assert_equals "<unset>[rc=0]" \
        "$(_ilib "op_secrets_cache_load '$missing'; printf '%s' \"\${GIT_USER_NAME-<unset>}\"" | command tr -d '\n')" \
        "interactive load: missing cache is silent"

    # The launcher checks once in its own shell: two specs, one report.
    command chmod 644 "$CACHE_FILE"
    out=$(_run "$LAUNCHER_SRC" -- KAGI_API_KEY GITHUB_TOKEN -- bash -c "$_PRINT" _ KAGI_API_KEY GITHUB_TOKEN)
    assert_equals "1" "$(printf '%s\n' "$out" | _refused_lines)" "with-op-secrets: one report for two specs"
    assert_contains "$out" "KAGI_API_KEY=<unset>|GITHUB_TOKEN=<unset>|" "with-op-secrets: still fails closed"
    assert_equals "KAGI_API_KEY=from-env|" \
        "$(_run "$LAUNCHER_SRC" KAGI_API_KEY=from-env -- KAGI_API_KEY -- bash -c "$_PRINT" _ KAGI_API_KEY)" \
        "with-op-secrets: no cache read needed, no report"

    # op_secrets_cache_check: 0 on a trusted cache, 1 silently on a missing one.
    command chmod 600 "$CACHE_FILE"
    assert_equals "[rc=0]" "$(_lib 'op_secrets_cache_check "$CACHE"' | command tr -d '\n')" \
        "check: trusted cache returns 0, silently"
    assert_equals "[rc=1]" "$(_lib "op_secrets_cache_check '$missing'" | command tr -d '\n')" \
        "check: missing cache returns 1, silently"

    # A stat that cannot report the mode: refused, and the reason says so.
    local real_stat stub="$TEST_TEMP_DIR/stub-nomode"
    real_stat=$(command -v stat)
    command mkdir -p "$stub"
    {
        printf '#!/bin/bash\n'
        printf 'case " $* " in *" %%a "*) exit 1 ;; esac\n'
        printf 'exec "%s" "$@"\n' "$real_stat"
    } >"$stub/stat"
    command chmod +x "$stub/stat"
    out=$(command env -i BASH_ENV= PATH="$stub:/usr/bin:/bin" CACHE="$CACHE_FILE" \
        bash -c '. "$1"; op_secrets_cache_get KAGI_API_KEY "$CACHE"; printf "\n[rc=%s]" "$?"' _ "$LIB_SRC" 2>&1)
    assert_contains "$out" "refusing $CACHE_FILE: could not be stat-ed" "get: stat failure named"
    assert_equals "[rc=1]" "$(printf '%s' "$out" | command tail -n1)" "get: stat failure fails closed"
    command chmod 644 "$CACHE_FILE"

    # The reporter needs no open fd 2: a refused cache with stderr closed,
    # under set -e, still returns 1 from get/check and the caller carries on.
    assert_equals "[rc=1]survived" \
        "$(_lib 'set -e; { op_secrets_cache_get KAGI_API_KEY "$CACHE"; } 2>&- || printf "[rc=%s]" "$?"; printf survived' | command tr -d '\n' | command sed 's/\[rc=0\]$//')" \
        "get: refused with stderr closed returns 1, caller survives"
    assert_equals "[rc=1]survived" \
        "$(_lib 'set -e; { op_secrets_cache_check "$CACHE"; } 2>&- || printf "[rc=%s]" "$?"; printf survived' | command tr -d '\n' | command sed 's/\[rc=0\]$//')" \
        "check: refused with stderr closed returns 1, caller survives"

    # The launcher tolerates an older lib without op_secrets_cache_check: it
    # still resolves through get (a valid cache), and does not read rc 127 as
    # a refusal.
    command chmod 600 "$CACHE_FILE"
    local old="$TEST_TEMP_DIR/lib-no-check.sh"
    err=$(_mutant "$old" '/^op_secrets_cache_check() {$/,/^}$/d' "$LIB_SRC") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    assert_equals "KAGI_API_KEY=kagi-from-cache|" \
        "$(LIB_SRC="$old" OP_SECRETS_CACHE_LIB="$old" command env -i BASH_ENV= PATH="/usr/bin:/bin" \
            OP_SECRETS_CACHE_FILE="$CACHE_FILE" OP_SECRETS_CACHE_LIB="$old" \
            bash "$LAUNCHER_SRC" KAGI_API_KEY -- bash -c "$_PRINT" _ KAGI_API_KEY 2>&1)" \
        "with-op-secrets: an older lib without check still resolves, silently"
    command chmod 644 "$CACHE_FILE"

    # Interactive load reports from each of its three refusal sites: the
    # pre-open path check (symlink), the probe open (unreadable) and the
    # post-open trust check (mode, above). Each site is mutation-checked.
    local ilink="$TEST_TEMP_DIR/cache-ilink" iload
    command ln -s "$CACHE_FILE" "$ilink"
    iload="op_secrets_cache_load '$ilink'"
    assert_contains "$(_ilib "$iload")" "refusing $ilink: is a symlink" "interactive load: symlink (pre-open) reported"
    local mi1="$TEST_TEMP_DIR/lib-load-openable-quiet.sh"
    err=$(_mutant "$mi1" '/^op_secrets_cache_load() {$/,/^}$/{/_op_secrets_cache_openable "\$_cache" || {$/{n;d}}' "$LIB_SRC") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    assert_not_contains "$(LIB_SRC="$mi1" _ilib "$iload")" "refusing" \
        "Mutant (no report at load's pre-open site) is caught"
    if [ "$(id -u)" != 0 ]; then
        command chmod 000 "$CACHE_FILE"
        assert_contains "$(_ilib 'op_secrets_cache_load "$CACHE"')" "is not readable" \
            "interactive load: unreadable (probe) reported"
        local mi2="$TEST_TEMP_DIR/lib-load-probe-quiet.sh"
        err=$(_mutant "$mi2" '/# silent probe, as in get$/{n;n;d}' "$LIB_SRC") || {
            assert_equals "" "$err" "mutation applies"
            return
        }
        assert_not_contains "$(LIB_SRC="$mi2" _ilib 'op_secrets_cache_load "$CACHE"')" "refusing" \
            "Mutant (no report at load's probe site) is caught"
        command chmod 644 "$CACHE_FILE"
    fi
    local mi3="$TEST_TEMP_DIR/lib-load-trusted-quiet.sh"
    err=$(_mutant "$mi3" '/^_op_secrets_cache_load_open() {$/,/^}$/{/_op_secrets_cache_trusted "\$_cache" || {$/{n;d}}' "$LIB_SRC") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    assert_not_contains "$(LIB_SRC="$mi3" _ilib 'op_secrets_cache_load "$CACHE"')" "refusing" \
        "Mutant (no report at load's trust site) is caught"

    # Mutants: a silenced reporter, and a reporter without the once-guard.
    local m="$TEST_TEMP_DIR/lib-silent-refusal.sh" mo="$TEST_TEMP_DIR/lib-refusal-every-time.sh"
    err=$(_mutant "$m" '/^    _OP_SECRETS_CACHE_WARNED=1$/a\    return 0' "$LIB_SRC") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    assert_not_contains "$(LIB_SRC="$m" _lib "$get")" "refusing" "Mutant (reporter silenced) is caught"
    err=$(_mutant "$mo" '/^    \[ -z "\${_OP_SECRETS_CACHE_WARNED:-}" \] || return 0$/d' "$LIB_SRC") || {
        assert_equals "" "$err" "mutation applies"
        return
    }
    assert_equals "3" "$(LIB_SRC="$mo" _lib "$get; $get; ( $get )" | _refused_lines)" \
        "Mutant (no once-guard) is caught: repeated reports"
}

run_test_with_setup test_name_resolves_from_cache "NAME resolves from the cache (mutation-checked)"
run_test_with_setup test_dest_src_mapping "DEST=SRC maps the cache entry"
run_test_with_setup test_env_wins_over_cache "Environment beats the cache"
run_test_with_setup test_quoted_value_round_trips "Quoted values round-trip"
run_test_with_setup test_only_requested_names_leak "Only requested names reach the child (mutation-checked)"
run_test_with_setup test_missing_everywhere_still_runs "Missing secret / cache / lib → pass-through"
run_test_with_setup test_foreign_cache_ignored "Foreign-owned cache ignored (-O mutation-checked)"
run_test_with_setup test_cache_symlink_rejected "Symlinked cache rejected (mutation-checked)"
run_test_with_setup test_cache_fd_path_mismatch_rejected "fd 9 must be the file the path names (mutation-checked)"
run_test_with_setup test_cache_fd_non_regular_rejected "Post-open -f refuses a non-regular fd 9 (mutation-checked)"
run_test_with_setup test_cache_unreadable_silent "Unreadable cache refused silently (mutation-checked)"
run_test_with_setup test_cache_body_stderr_preserved "Silenced open keeps the body's stderr (mutation-checked)"
run_test_with_setup test_cache_load_lost_race_set_e "Lost open race silent; load never trips set -e (mutation-checked)"
run_test_with_setup test_cache_closed_stderr_resolves "Readers resolve with the caller's stderr closed (mutation-checked)"
run_test_with_setup test_cache_unlinked_after_open_silent "Path unlinked after the open refused silently (mutation-checked)"
run_test_with_setup test_cache_swap_after_check_not_sourced "Path swap after the checks is not sourced (mutation-checked)"
run_test_with_setup test_cache_mode_rejected "Non-0600 cache rejected (mutation-checked)"
run_test_with_setup test_cache_non_regular_rejected "Non-regular (FIFO) cache rejected (mutation-checked)"
run_test_with_setup test_usage_errors "Usage errors exit 2"
run_test_with_setup test_exit_status_and_xtrace "Exit status passthrough; no secret under bash -x (mutation-checked)"
run_test_with_setup test_cache_get_returns "op_secrets_cache_get return codes + verbatim value"
run_test_with_setup test_xtrace_no_leak_and_restored "No secret in xtrace; xtrace restored (mutation-checked)"
run_test_with_setup test_cache_refusal_diagnostic "Refused cache reports a non-secret reason once; missing stays silent (mutation-checked)"

generate_report
