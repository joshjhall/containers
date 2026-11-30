#!/usr/bin/env bash
# Regression test for issue #1794: the shared workspace-fs-health fixtures must
# keep commit signing OFF after setup() clears the inherited git environment.
#
# setup()/teardown() unset the whole git config env family (#886/#894),
# GIT_CONFIG_PARAMETERS included — and that is where the framework's
# signing-off override lives (#1789). Without a re-apply, the suites' scratch
# commits sign again: in-process via the global config, and in every child bash
# because BASH_ENV re-exports the drumknott GIT_CONFIG_COUNT with
# commit.gpgsign=true.
#
# Each case runs in a CHILD shell under `env -i` with a hostile signing env:
#   - a global gitconfig (HOME) enabling ssh signing through a stub signer that
#     always exits 1 — survives setup()'s unset of GIT_CONFIG_GLOBAL;
#   - a BASH_ENV hook re-exporting the same via GIT_CONFIG_COUNT, mimicking
#     /etc/bashrc.d/90-drumknott.sh in every non-interactive bash.
# Control cases prove the hostile env really breaks a commit after setup()
# when the re-apply is missing, so the "unsigned" cases cannot pass vacuously.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../../framework.sh"
init_test_framework

test_suite "Workspace FS Health fixtures keep git signing off (#1794)"

FRAMEWORK_SH="$SCRIPT_DIR/../../framework.sh"
# Overridable so the guard can be mutation-checked by hand against a scratch
# copy of the helper without touching the tracked file.
FS_HEALTH_HELPER="${SIGNING_TEST_FS_HEALTH_HELPER:-$SCRIPT_DIR/../../framework/helpers/workspace-fs-health.sh}"

# The framework's own override constant (readonly, in scope after sourcing
# framework.sh) — not a hand copy, so the exact-match checks cannot drift.
NOSIGN="$TF_GIT_NOSIGN_PARAMS"

_prepare_hostile() {
    command mkdir -p "$TEST_TEMP_DIR/bin" "$TEST_TEMP_DIR/home"
    command printf '#!/bin/sh\necho "stub signer refused" >&2\nexit 1\n' \
        >"$TEST_TEMP_DIR/bin/failing-signer"
    command chmod +x "$TEST_TEMP_DIR/bin/failing-signer"
    command printf '[gpg]\n\tformat = ssh\n[gpg "ssh"]\n\tprogram = %s\n[user]\n\tsigningkey = %s\n[commit]\n\tgpgsign = true\n[tag]\n\tgpgsign = true\n' \
        "$TEST_TEMP_DIR/bin/failing-signer" "$TEST_TEMP_DIR/home/key" \
        >"$TEST_TEMP_DIR/home/.gitconfig"
    {
        command printf 'export GIT_CONFIG_COUNT=4\n'
        command printf 'export GIT_CONFIG_KEY_0=gpg.format GIT_CONFIG_VALUE_0=ssh\n'
        command printf 'export GIT_CONFIG_KEY_1=gpg.ssh.program GIT_CONFIG_VALUE_1=%q\n' \
            "$TEST_TEMP_DIR/bin/failing-signer"
        command printf 'export GIT_CONFIG_KEY_2=commit.gpgsign GIT_CONFIG_VALUE_2=true\n'
        command printf 'export GIT_CONFIG_KEY_3=tag.gpgsign GIT_CONFIG_VALUE_3=true\n'
    } >"$TEST_TEMP_DIR/bash_env"
}

# Run $1 in a fresh bash with the hostile env, after sourcing the framework,
# init_test_framework, sourcing the fs-health helper ($HELPER, overridable for
# the mutation case) and calling setup(). $2 (optional) replaces the helper.
#
# stdin is /dev/null: under `env -i` SHLVL is unset and bash skips BASH_ENV when
# stdin is a socket (see test_framework_git_signing.sh). The hook_not_applied
# guard makes a silently-skipped hook loud.
_run_after_setup() {
    local body="$1" helper="${2:-$FS_HEALTH_HELPER}" prelude
    prelude='[ "${GIT_CONFIG_COUNT:-}" = 4 ] || { /usr/bin/echo "hook_not_applied"; exit 0; }
        source "$FRAMEWORK_SH" >/dev/null 2>&1
        init_test_framework >/dev/null 2>&1
        source "$HELPER"
        setup
        /usr/bin/echo "post_setup_count=${GIT_CONFIG_COUNT:-unset}"
        /usr/bin/echo "post_setup_global=${GIT_CONFIG_GLOBAL:-unset}"
        /usr/bin/echo "post_setup_params=|${GIT_CONFIG_PARAMETERS:-}|"
        cd "$PROJECT_ROOT" || exit 9
    '
    /usr/bin/env -i \
        PATH="/usr/bin:/bin" \
        HOME="$TEST_TEMP_DIR/home" \
        TERM="dumb" \
        SKIP_DOCKER_CHECK=true \
        FRAMEWORK_SH="$FRAMEWORK_SH" \
        HELPER="$helper" \
        BASH_ENV="$TEST_TEMP_DIR/bash_env" \
        GIT_CONFIG_NOSYSTEM=1 \
        GIT_CONFIG_GLOBAL="$TEST_TEMP_DIR/elsewhere.gitconfig" \
        GIT_CONFIG_PARAMETERS="'user.name'='Inherited'" \
        /bin/bash -c "${prelude}${body}" </dev/null
}

# Commit in the cwd; report rc and whether HEAD carries a gpgsig header. On
# failure git's stderr is reported on one line as commit_err=|...| so a
# mutation case can prove the failure came from the stub SIGNER (git relays its
# "stub signer refused"), not from an unrelated breakage. After a successful
# commit, also make an annotated tag so the tag.gpgsign half of the override
# is exercised too.
COMMIT_BODY='
    /usr/bin/echo seed >file.txt
    /usr/bin/git add file.txt
    if err=$(/usr/bin/git commit -qm seed 2>&1 >/dev/null); then
        /usr/bin/echo "commit_rc=0"
    else
        /usr/bin/echo "commit_rc=fail"
        /usr/bin/echo "commit_err=|$(/usr/bin/printf "%s" "$err" | /usr/bin/tr "\n" " ")|"
        exit 0
    fi
    obj=$(/usr/bin/git cat-file commit HEAD) || exit 9
    if /usr/bin/grep -q "^gpgsig" <<<"$obj"; then
        /usr/bin/echo "gpgsig=present"
    else
        /usr/bin/echo "gpgsig=absent"
    fi
    if /usr/bin/git tag -a t1 -m t1 >/dev/null 2>&1; then
        /usr/bin/echo "tag_rc=0"
    else
        /usr/bin/echo "tag_rc=fail"
        exit 0
    fi
    tag=$(/usr/bin/git cat-file tag t1) || exit 9
    if /usr/bin/grep -q "BEGIN SSH SIGNATURE" <<<"$tag"; then
        /usr/bin/echo "tagsig=present"
    else
        /usr/bin/echo "tagsig=absent"
    fi
'

# Same commit, from a child bash — BASH_ENV re-exports GIT_CONFIG_COUNT there.
CHILD_COMMIT_BODY='
    /bin/bash -c '\''/usr/bin/echo "child_count=${GIT_CONFIG_COUNT:-unset}"'"$COMMIT_BODY"\'' </dev/null
'

# Write a scratch copy of the helper to $MUTANT_HELPER with the
# tf_disable_git_signing call(s) stubbed out, and assert (in the caller's shell,
# not a $(...) subshell) that the mutation really removed them. $1 selects
# which: "all" (default) strips both, "teardown" strips only the one inside
# teardown(). The tracked helper is never modified.
_make_mutant_helper() {
    local mode="${1:-all}"
    # Mirror the tests/framework/helpers/ depth so the helper's
    # ../../../lib/runtime resolution of FS_HEALTH_SCRIPT finds a directory.
    MUTANT_HELPER="$TEST_TEMP_DIR/mutant/tests/framework/helpers/workspace-fs-health.sh"
    command mkdir -p "$(command dirname "$MUTANT_HELPER")" "$TEST_TEMP_DIR/mutant/lib/runtime"
    local calls before
    before=$(command grep -cE '^ *tf_disable_git_signing$' "$FS_HEALTH_HELPER" || true)
    assert_equals "2" "$before" "tracked helper must call tf_disable_git_signing in setup and teardown"
    if [ "$mode" = teardown ]; then
        command sed '/^teardown() {$/,/^}$/ s/^\( *\)tf_disable_git_signing$/\1:/' \
            "$FS_HEALTH_HELPER" >"$MUTANT_HELPER"
        calls=$(command grep -cE '^ *tf_disable_git_signing$' "$MUTANT_HELPER" || true)
        assert_equals "1" "$calls" "teardown mutant must keep only setup()'s call"
    else
        command sed 's/^\( *\)tf_disable_git_signing$/\1:/' "$FS_HEALTH_HELPER" >"$MUTANT_HELPER"
        calls=$(command grep -cE '^ *tf_disable_git_signing$' "$MUTANT_HELPER" || true)
        assert_equals "0" "$calls" "mutant helper must contain no tf_disable_git_signing call"
    fi
}

test_setup_reapplies_only_the_override() {
    _prepare_hostile
    local out
    out=$(_run_after_setup ':')
    assert_not_contains "$out" "hook_not_applied" "the hostile BASH_ENV hook must have applied"
    # #886/#894 hermeticity: the inherited count and redirect stay cleared.
    assert_contains "$out" "post_setup_count=unset" "setup() must still clear GIT_CONFIG_COUNT"
    assert_contains "$out" "post_setup_global=unset" "setup() must still clear GIT_CONFIG_GLOBAL"
    # Exactly the override — the inherited user.name entry is gone, so this is
    # the re-apply, not a survivor of the unset.
    assert_contains "$out" "post_setup_params=|$NOSIGN|" \
        "setup() must leave exactly the signing-off override in GIT_CONFIG_PARAMETERS"
}

test_commit_after_setup_is_unsigned() {
    _prepare_hostile
    local out
    out=$(_run_after_setup "$COMMIT_BODY")
    assert_not_contains "$out" "hook_not_applied" "the hostile BASH_ENV hook must have applied"
    assert_contains "$out" "commit_rc=0" "scratch commit after setup() must succeed"
    assert_contains "$out" "gpgsig=absent" "scratch commit after setup() must be unsigned"
    assert_contains "$out" "tag_rc=0" "annotated tag must succeed"
    assert_contains "$out" "tagsig=absent" "annotated tag must be unsigned"
}

test_child_bash_commit_after_setup_is_unsigned() {
    _prepare_hostile
    local out
    out=$(_run_after_setup "$CHILD_COMMIT_BODY")
    assert_contains "$out" "post_setup_count=unset" "parent count must be cleared by setup()"
    assert_contains "$out" "child_count=4" \
        "control: BASH_ENV must re-export GIT_CONFIG_COUNT in the child bash"
    assert_contains "$out" "commit_rc=0" "child-bash commit after setup() must succeed"
    assert_contains "$out" "gpgsig=absent" "child-bash commit after setup() must be unsigned"
    assert_contains "$out" "tag_rc=0" "annotated tag must succeed"
    assert_contains "$out" "tagsig=absent" "annotated tag must be unsigned"
}

# Run teardown(), report the env it leaves, then commit in a fresh repo
# (teardown() removed the fixture repo) so the override is proven effective,
# not merely present as a string.
TEARDOWN_BODY='
    teardown
    /usr/bin/echo "post_teardown_count=${GIT_CONFIG_COUNT:-unset}"
    /usr/bin/echo "post_teardown_params=|${GIT_CONFIG_PARAMETERS:-}|"
    /usr/bin/git init -q "$HOME/after-teardown" && cd "$HOME/after-teardown" || exit 9
    /usr/bin/git config user.email t@example.com && /usr/bin/git config user.name T
'"$COMMIT_BODY"

test_teardown_reapplies_the_override() {
    _prepare_hostile
    local out
    out=$(_run_after_setup "$TEARDOWN_BODY")
    assert_contains "$out" "post_teardown_count=unset" "teardown() must still clear GIT_CONFIG_COUNT"
    assert_contains "$out" "post_teardown_params=|$NOSIGN|" \
        "teardown() must leave the signing-off override in place"
    assert_contains "$out" "commit_rc=0" "commit after teardown() must succeed"
    assert_contains "$out" "gpgsig=absent" "commit after teardown() must be unsigned"
    assert_contains "$out" "tag_rc=0" "annotated tag must succeed"
    assert_contains "$out" "tagsig=absent" "annotated tag must be unsigned"
}

# In-suite mutation checks: with the re-apply removed from a scratch copy of
# the helper, both commit scenarios must FAIL against the stub signer. Proves
# the cases above discriminate on the re-apply itself.
test_mutation_in_process_commit_fails() {
    _prepare_hostile
    local out
    _make_mutant_helper
    out=$(_run_after_setup "$COMMIT_BODY" "$MUTANT_HELPER")
    assert_contains "$out" "post_setup_params=||" "mutant setup() must leave no override"
    assert_contains "$out" "commit_rc=fail" \
        "without the re-apply the failing signer must break the in-process commit"
    assert_contains "$out" "stub signer refused" \
        "the commit must fail because the stub SIGNER refused, not for an unrelated reason"
}

test_mutation_child_bash_commit_fails() {
    _prepare_hostile
    local out
    _make_mutant_helper
    out=$(_run_after_setup "$CHILD_COMMIT_BODY" "$MUTANT_HELPER")
    assert_contains "$out" "child_count=4" "control: BASH_ENV must re-export in the child"
    assert_contains "$out" "commit_rc=fail" \
        "without the re-apply the failing signer must break the child-bash commit"
    assert_contains "$out" "stub signer refused" \
        "the commit must fail because the stub SIGNER refused, not for an unrelated reason"
}

# Teardown's own mutation control: with only teardown()'s re-apply removed,
# setup() still applies the override but the post-teardown commit must fail on
# the stub signer. Proves the teardown case discriminates on its own call.
test_mutation_teardown_only_commit_fails() {
    _prepare_hostile
    local out
    _make_mutant_helper teardown
    out=$(_run_after_setup "$TEARDOWN_BODY" "$MUTANT_HELPER")
    assert_contains "$out" "post_setup_params=|$NOSIGN|" "control: mutant setup() must still apply the override"
    assert_contains "$out" "post_teardown_params=||" "mutant teardown() must leave no override"
    assert_contains "$out" "commit_rc=fail" \
        "without teardown()'s re-apply the failing signer must break the post-teardown commit"
    assert_contains "$out" "stub signer refused" \
        "the commit must fail because the stub SIGNER refused, not for an unrelated reason"
}

run_test test_setup_reapplies_only_the_override "setup() clears inherited git env but re-applies the signing override"
run_test test_commit_after_setup_is_unsigned "commit after setup() is unsigned under a hostile signing env"
run_test test_child_bash_commit_after_setup_is_unsigned "child-bash commit after setup() is unsigned despite BASH_ENV"
run_test test_teardown_reapplies_the_override "teardown() re-applies the signing override"
run_test test_mutation_in_process_commit_fails "mutation: helper without the re-apply breaks the in-process commit"
run_test test_mutation_child_bash_commit_fails "mutation: helper without the re-apply breaks the child-bash commit"
run_test test_mutation_teardown_only_commit_fails "mutation: teardown() without its re-apply breaks the post-teardown commit"

generate_report
