#!/usr/bin/env bash
# Shared forge-token export / rc-snippet migration tests for setup-gh and
# setup-glab (#1711, #1721, #1749, #1750, #1752, #1893, #1928).
#
# SOURCE-ONLY — this file defines test functions but runs none, and must never
# be executed directly. It lives under tests/framework/ rather than tests/unit/
# because run_unit_tests.sh runs every *.sh beneath tests/unit as a suite (same
# reason as tests/framework/helpers/setup-git.sh).
#
# Sourced by:
#   tests/unit/runtime/setup-gh.sh
#   tests/unit/runtime/setup-glab.sh
# Each suite keeps its own explicit, ordered run_test_with_setup list.
#
# Split out of both suites in issue #1927 — the two copies differed only in
# provider data. That data is the contract below; define it BEFORE sourcing
# (after framework.sh + init_test_framework, since paths read PROJECT_ROOT).
#
# Contract variables:
#   FRC_CMD           forge CLI name (gh | glab); the script is setup-$FRC_CMD
#   FRC_TOKEN_VAR     token variable the bashrc snippet exports
#   FRC_SCRIPT        path to the setup script under test
#   FRC_STUB_TOKEN    stored token the stub CLI prints
#   FRC_HINT_CMD      the token command named in the point-of-use skip hint
#   FRC_ENV_UNSET     extra variable to unset for the run (GH_TOKEN | GITLAB_HOST)
#   FRC_LEGACY_MATCH  grep pattern present only while the pre-#1711 block is
#   FRC_V2_EDIT_SED   sed expression that hand-edits the v2 block's body
#   FRC_V2_EDIT_MARK  grep pattern proving FRC_V2_EDIT_SED took effect
# Contract functions:
#   _frc_install_stub        install the stub CLI (logs in on `auth login`)
#   _frc_write_stored_token  write the CLI's own stored-token config fixture
#   _frc_write_legacy_rc     write ~/.bashrc: before / pre-#1711 block / after
#   _frc_write_v2_rc         write ~/.bashrc: before / blank / v2 block / after

# Fail the whole suite loudly on a missing contract item — a typo here must not
# turn into assertions that quietly check an empty pattern.
_frc_missing=""
for _frc_v in FRC_CMD FRC_TOKEN_VAR FRC_SCRIPT FRC_STUB_TOKEN FRC_HINT_CMD \
    FRC_ENV_UNSET FRC_LEGACY_MATCH FRC_V2_EDIT_SED FRC_V2_EDIT_MARK; do
    [ -n "${!_frc_v:-}" ] || _frc_missing="$_frc_missing $_frc_v"
done
for _frc_v in _frc_install_stub _frc_write_stored_token _frc_write_legacy_rc _frc_write_v2_rc; do
    declare -F "$_frc_v" >/dev/null || _frc_missing="$_frc_missing $_frc_v()"
done
if [ -n "$_frc_missing" ]; then
    echo "forge-rc-migration.sh: contract not met, missing:$_frc_missing" >&2
    exit 1
fi
unset _frc_missing _frc_v

# Header stem shared by every generation of the bashrc block.
FRC_HDR="# setup-$FRC_CMD: $FRC_TOKEN_VAR"

# ---------------------------------------------------------------------------
# #1711: forge token export — the persisted bashrc snippet only copies the
# token into shells when the CLI holds its own stored token (or the operator
# forces it), so an external credential provider's token never lands in every
# env.
# ---------------------------------------------------------------------------

# Source the persisted ~/.bashrc in a clean shell and print the token var.
_shell_token() {
    command env -i BASH_ENV= HOME="$TEST_HOME" PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" "$@" \
        bash -c 'v=$1; set --; . "$HOME/.bashrc" >/dev/null 2>&1; printf "%s" "${!v:-<unset>}"' \
        _ "$FRC_TOKEN_VAR"
}

# Run the setup script against a stub CLI that is already logged in.
_run_setup_authed() {
    _frc_install_stub
    touch "$TEST_TEMP_DIR/$FRC_CMD.loggedin"
    command env -u BASH_ENV -u "$FRC_TOKEN_VAR" -u "$FRC_ENV_UNSET" \
        HOME="$TEST_HOME" PATH="$TEST_TEMP_DIR/bin:$PATH" \
        _ENV_SECRETS_LOADED=1 _OP_CACHE_LOADED=1 "$@" \
        bash "$FRC_SCRIPT" 2>&1
}

test_provider_auth_does_not_export_token() {
    local output
    output=$(_run_setup_authed) || true
    assert_contains "$output" "not exporting $FRC_TOKEN_VAR into shells" \
        "Provider-authenticated $FRC_CMD should log why the token is not exported"
    assert_contains "$output" "set FORGE_TOKEN_EXPORT=true to opt in, or pass it to one command: $FRC_TOKEN_VAR=\"\$($FRC_HINT_CMD)\" cmd" \
        "The skip names both the opt-in and the point-of-use alternative"
    assert_equals "<unset>" "$(_shell_token)" \
        "A shell must not get $FRC_TOKEN_VAR when $FRC_CMD has no stored token"
}

# Emulate the editor env probe (the devcontainers CLI's userEnvProbe default,
# `bash -lic env`, which reaches ~/.bashrc) in a clean env and classify its
# token var as none / stub / other. No login profile is read, and the wrapper
# rcfile re-pins PATH to the stub before sourcing the test ~/.bashrc: the
# image's /etc/profile and /etc/bash.bashrc rebuild PATH, which would run the
# container's real CLI and put a real token into the probe output. The value
# itself is never printed, so a failing assertion cannot echo a secret.
_probe_token() {
    local line probe_rc="$TEST_TEMP_DIR/probe.rc"
    printf 'PATH=%q\n. "$HOME/.bashrc"\n' "$TEST_TEMP_DIR/bin:/usr/bin:/bin" >"$probe_rc"
    line=$(command env -i BASH_ENV= HOME="$TEST_HOME" PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" "$@" \
        bash --noprofile --rcfile "$probe_rc" -ic env </dev/null 2>/dev/null |
        command grep "^$FRC_TOKEN_VAR=" || true)
    case "$line" in
        "") echo none ;;
        "$FRC_TOKEN_VAR=$FRC_STUB_TOKEN") echo stub ;;
        *) echo other ;;
    esac
}

# #1893: a CLI-stored token (the script's own login flow) is no longer copied
# into shells by default — the editor env probe would replay it as host argv.
test_stored_token_not_exported_by_default() {
    _run_setup_authed >/dev/null || true
    _frc_write_stored_token
    assert_equals "<unset>" "$(_shell_token)" \
        "A $FRC_CMD-stored token is not exported to shells by default"
    assert_equals "<unset>" "$(_shell_token FORGE_TOKEN_EXPORT=auto)" \
        "FORGE_TOKEN_EXPORT=auto does not export"
    assert_equals "<unset>" "$(_shell_token FORGE_TOKEN_EXPORT=false)" \
        "FORGE_TOKEN_EXPORT=false does not export"
    assert_equals "none" "$(_probe_token)" \
        "The editor env probe carries no $FRC_TOKEN_VAR"
    # Control: the same probe does see an opted-in export, so "none" above is
    # the snippet's decision, not a probe that never reads .bashrc.
    assert_equals "stub" "$(_probe_token FORGE_TOKEN_EXPORT=true)" \
        "Control: the probe sees the stub token when FORGE_TOKEN_EXPORT=true"
}

test_force_export_without_stored_token() {
    local output
    output=$(_run_setup_authed FORGE_TOKEN_EXPORT=true) || true
    assert_not_contains "$output" "not exporting $FRC_TOKEN_VAR" \
        "FORGE_TOKEN_EXPORT=true should not log the skip"
    assert_equals "$FRC_STUB_TOKEN" "$(_shell_token FORGE_TOKEN_EXPORT=true)" \
        "FORGE_TOKEN_EXPORT=true exports even without a stored token"
}

test_legacy_snippet_migrated() {
    _frc_write_legacy_rc
    _run_setup_authed >/dev/null || true
    assert_file_not_contains "$TEST_HOME/.bashrc" "$FRC_LEGACY_MATCH" \
        "The pre-#1711 unconditional export block should be removed"
    assert_file_contains "$TEST_HOME/.bashrc" "before" "Surrounding bashrc content is preserved (before)"
    assert_file_contains "$TEST_HOME/.bashrc" "after" "Surrounding bashrc content is preserved (after)"
    assert_file_contains "$TEST_HOME/.bashrc" "(v3" "The v3 block is present"
    assert_equals "1" "$(command grep -c "^$FRC_HDR" "$TEST_HOME/.bashrc")" \
        "Exactly one setup-$FRC_CMD block remains"
    _run_setup_authed >/dev/null || true
    assert_equals "1" "$(command grep -c "^$FRC_HDR" "$TEST_HOME/.bashrc")" \
        "Re-running is idempotent"
}

# #1893: re-running the setup script replaces a persisted v2 block with v3, so
# a persisted $HOME stops exporting a stored token into probe shells.
test_v2_snippet_migrated() {
    _frc_write_v2_rc
    _frc_write_stored_token
    _frc_install_stub
    touch "$TEST_TEMP_DIR/$FRC_CMD.loggedin"
    assert_equals "stub" "$(_probe_token)" \
        "Precondition: the v2 block exports a stored token into the probe by default"
    local output
    output=$(_run_setup_authed) || true
    assert_contains "$output" "removed v2 (#1711) token snippet" \
        "The v2 removal is reported"
    assert_file_not_contains "$TEST_HOME/.bashrc" "(v2, #1711" "The v2 block is removed"
    assert_file_contains "$TEST_HOME/.bashrc" "$FRC_HDR (v3" "The v3 block is appended"
    assert_equals "before|after" "$(command sed -n '1p;2p' "$TEST_HOME/.bashrc" | command paste -sd'|')" \
        "Surrounding content is kept and the blank line before the v2 block goes with it"
    assert_equals "1" "$(command grep -c "^$FRC_HDR" "$TEST_HOME/.bashrc")" \
        "Exactly one setup-$FRC_CMD block remains"
    assert_equals "<unset>" "$(_shell_token)" "A migrated \$HOME no longer exports the token"
    assert_equals "none" "$(_probe_token)" "The probe shell is token-free after migration"
    _run_setup_authed >/dev/null || true
    assert_equals "1" "$(command grep -c "^$FRC_HDR" "$TEST_HOME/.bashrc")" \
        "Re-running is idempotent"
}

# #1893: only the exact v2 block is removed — a hand-edited one is the
# operator's and is left in place (v3 is still appended alongside it).
test_v2_snippet_hand_edited_kept() {
    _frc_write_v2_rc
    command sed -i "$FRC_V2_EDIT_SED" "$TEST_HOME/.bashrc"
    assert_file_contains "$TEST_HOME/.bashrc" "$FRC_V2_EDIT_MARK" \
        "Precondition: the v2 block is hand-edited"
    local output
    output=$(_run_setup_authed) || true
    assert_not_contains "$output" "removed v2 (#1711) token snippet" \
        "A hand-edited v2 block is not reported removed"
    assert_file_contains "$TEST_HOME/.bashrc" "(v2, #1711" "The hand-edited v2 block is left in place"
    assert_file_contains "$TEST_HOME/.bashrc" "$FRC_HDR (v3" "The v3 block is still appended"
    # The kept block still exports, so the operator must be told.
    assert_contains "$output" "WARN: $TEST_HOME/.bashrc still has an older token block ('$FRC_HDR (v2" \
        "A surviving hand-edited v2 block is warned about"
    _frc_write_stored_token
    assert_equals "stub" "$(_probe_token)" \
        "The kept block still exports into the probe — which is why the warning exists"
}

# #1893: a clean migration warns about nothing; a $HOME carrying both the
# pre-#1711 and v2 blocks loses both in one run.
test_legacy_and_v2_snippets_both_migrated() {
    _frc_write_legacy_rc
    command mv "$TEST_HOME/.bashrc" "$TEST_TEMP_DIR/legacy.rc"
    _frc_write_v2_rc
    command mv "$TEST_HOME/.bashrc" "$TEST_TEMP_DIR/v2.rc"
    command cat "$TEST_TEMP_DIR/legacy.rc" "$TEST_TEMP_DIR/v2.rc" >"$TEST_HOME/.bashrc"
    local output
    output=$(_run_setup_authed) || true
    assert_contains "$output" "removed pre-#1711 token snippet" "The pre-#1711 block is removed"
    assert_contains "$output" "removed v2 (#1711) token snippet" "The v2 block is removed"
    assert_not_contains "$output" "still has an older token block" \
        "An exact migration warns about nothing"
    assert_equals "1" "$(command grep -c "^$FRC_HDR" "$TEST_HOME/.bashrc")" \
        "Only the v3 block remains"
}

# #1893: the script-level decision no longer reads the CLI's config — with a
# stored token present, default and auto both take the skip path.
test_stored_token_takes_skip_path() {
    _frc_write_v2_rc
    _frc_write_stored_token
    local output
    output=$(_run_setup_authed) || true
    assert_contains "$output" "not exporting $FRC_TOKEN_VAR into shells" \
        "Default skips the export even with a stored token"
    assert_not_contains "$output" "still has an older token block" \
        "An exact v2 migration warns about nothing"
    output=$(_run_setup_authed FORGE_TOKEN_EXPORT=auto) || true
    assert_contains "$output" "not exporting $FRC_TOKEN_VAR into shells" \
        "FORGE_TOKEN_EXPORT=auto skips the export even with a stored token"
}

# ---------------------------------------------------------------------------
# #1721 / #1749 / #1752: the migration goes through the shared rc-snippet
# helper, and degrades safely when that helper is absent, old or overridden.
# ---------------------------------------------------------------------------

# Install a cat stub that fails only when reading the helper's .bashrc.XXXXXX
# temp file, so the setup script's own heredoc append still works.
_install_failing_copy_back_cat() {
    command mkdir -p "$TEST_TEMP_DIR/catstub"
    command cat >"$TEST_TEMP_DIR/catstub/cat" <<'STUB'
#!/bin/sh
case "$1" in *.bashrc.??????) exit 1 ;; esac
exec /bin/cat "$@"
STUB
    command chmod +x "$TEST_TEMP_DIR/catstub/cat"
}

# Install a cat stub whose FIRST copy-back of a .bashrc.XXXXXX temp file
# writes the full content but still exits 1 (a write error after the data
# landed); later copy-backs succeed. Unlike plain truncation, the rc then
# still holds every remaining block, so a follow-on removal would really run.
_install_first_copy_back_fails_after_write_cat() {
    command mkdir -p "$TEST_TEMP_DIR/catstub"
    command cat >"$TEST_TEMP_DIR/catstub/cat" <<STUB
#!/bin/sh
marker="$TEST_TEMP_DIR/copy-back.failed"
STUB
    command cat >>"$TEST_TEMP_DIR/catstub/cat" <<'STUB'
case "$1" in
    *.bashrc.??????)
        if [ ! -e "$marker" ]; then
            : >"$marker"
            /bin/cat "$@"
            exit 1
        fi ;;
esac
exec /bin/cat "$@"
STUB
    command chmod +x "$TEST_TEMP_DIR/catstub/cat"
}

# #1929: a copy-back failure on the pre-#1711 block stops the migration — the
# v2 removal must not run against the partly written rc, or the kept copy the
# operator restores would still hold the v2 export block.
test_copy_back_failure_skips_v2_removal() {
    _frc_write_legacy_rc
    command mv "$TEST_HOME/.bashrc" "$TEST_TEMP_DIR/legacy.rc"
    _frc_write_v2_rc
    command mv "$TEST_HOME/.bashrc" "$TEST_TEMP_DIR/v2.rc"
    command cat "$TEST_TEMP_DIR/legacy.rc" "$TEST_TEMP_DIR/v2.rc" >"$TEST_HOME/.bashrc"
    _install_first_copy_back_fails_after_write_cat
    local rc=0 output kept
    output=$(_run_setup_authed PATH="$TEST_TEMP_DIR/catstub:$TEST_TEMP_DIR/bin:$PATH" \
        TEST_MODE=1 RC_SNIPPET_LIB="$PROJECT_ROOT/lib/runtime/lib/rc-snippet.sh") || rc=$?
    assert_equals "0" "$rc" "setup-$FRC_CMD still exits 0 when the first copy-back fails"
    assert_file_exists "$TEST_TEMP_DIR/copy-back.failed" "The failing copy-back actually fired"
    assert_equals "1" "$(printf '%s\n' "$output" | command grep -c "could not rewrite")" \
        "Exactly one copy-back failure is reported"
    assert_not_contains "$output" "removed v2 (#1711) token snippet" \
        "The v2 removal is skipped after the copy-back failure"
    assert_contains "$output" "[setup-$FRC_CMD] WARN: skipped the v2 (#1711) token snippet removal; re-run setup-$FRC_CMD after restoring $TEST_HOME/.bashrc" \
        "The skipped v2 removal is warned about with a re-run hint"
    kept=$(printf '%s\n' "$output" | command sed -n "s/.*saved at \(.*\.bashrc\.[^ ]*\) — restore.*/\1/p")
    assert_file_exists "$kept" "The warning names a kept file that exists"
    assert_file_contains "$kept" "^$FRC_HDR (v2" "The kept copy still holds the v2 block"
    assert_file_not_contains "$kept" "$FRC_LEGACY_MATCH" "The kept copy has the pre-#1711 block removed"
}

# #1721: an older image without the shared helper must not fail the setup
# script — the legacy block is simply left in place and v3 still appended.
test_legacy_snippet_helper_absent_is_noop() {
    _frc_write_legacy_rc
    local rc=0 output
    output=$(_run_setup_authed TEST_MODE=1 RC_SNIPPET_LIB="$TEST_TEMP_DIR/missing-rc-snippet.sh") || rc=$?
    assert_equals "0" "$rc" "setup-$FRC_CMD succeeds when the rc-snippet helper is absent"
    assert_not_contains "$output" "removed pre-#1711" "Nothing is reported removed without the helper"
    assert_file_contains "$TEST_HOME/.bashrc" "$FRC_LEGACY_MATCH" \
        "Without the helper the legacy block is left untouched"
    assert_file_contains "$TEST_HOME/.bashrc" "$FRC_HDR (v3" \
        "The v3 block is still appended without the helper"
    # #1893: the surviving (still-exporting) pre-#1711 block is warned about.
    assert_contains "$output" "WARN: $TEST_HOME/.bashrc still has an older token block ('$FRC_HDR' —" \
        "The surviving pre-#1711 block is warned about"
}

# #1721: RC_SNIPPET_LIB is honoured — proves the migration really goes through
# the shared helper, not a leftover inline copy.
test_legacy_snippet_uses_shared_helper() {
    _frc_write_legacy_rc
    local rc=0 output
    output=$(_run_setup_authed TEST_MODE=1 RC_SNIPPET_LIB="$PROJECT_ROOT/lib/runtime/lib/rc-snippet.sh") || rc=$?
    assert_equals "0" "$rc" "setup exits 0 when the shared helper removes the block"
    assert_contains "$output" "removed pre-#1711 token snippet" \
        "The shared helper reports the removal through setup-$FRC_CMD's logger"
    assert_file_not_contains "$TEST_HOME/.bashrc" "$FRC_LEGACY_MATCH" \
        "The shared helper removes the legacy block"
}

# #1721: when the in-place copy-back fails (rc truncated, cat errors), the
# setup script still exits 0 and warns with the kept full copy and a restore
# command. BASH_ENV is unset by the runner.
test_legacy_snippet_copy_back_failure_warns() {
    _frc_write_legacy_rc
    _install_failing_copy_back_cat
    local rc=0 output kept
    output=$(_run_setup_authed PATH="$TEST_TEMP_DIR/catstub:$TEST_TEMP_DIR/bin:$PATH" \
        TEST_MODE=1 RC_SNIPPET_LIB="$PROJECT_ROOT/lib/runtime/lib/rc-snippet.sh") || rc=$?
    assert_equals "0" "$rc" "setup-$FRC_CMD still exits 0 when the copy-back fails"
    assert_contains "$output" "could not rewrite" "setup-$FRC_CMD warns about the failed rewrite"
    kept=$(printf '%s\n' "$output" | command sed -n "s/.*saved at \(.*\.bashrc\.[^ ]*\) — restore.*/\1/p")
    assert_file_exists "$kept" "The warning names a kept file that exists"
    assert_contains "$output" "cp '$kept'" "The warning includes a restore command for the kept file"
    assert_file_contains "$kept" "^before$" "The kept copy holds the surrounding content"
    assert_file_contains "$kept" "^after$" "The kept copy holds the trailing content"
}

# #1749: outside TEST_MODE, RC_SNIPPET_LIB is ignored — the helper is sourced
# in a process holding the forge token, so an env-named file must never load.
# The hostile file drops a marker and no-ops rc_remove_block; the legacy block
# being removed proves the real sibling helper ran instead (a silent no-op
# would also leave no marker, so the marker check alone cannot discriminate).
test_legacy_snippet_override_ignored_without_test_mode() {
    _frc_write_legacy_rc
    command cat >"$TEST_TEMP_DIR/hostile-rc-snippet.sh" <<HOSTILE
: >"$TEST_TEMP_DIR/hostile.sourced"
rc_remove_block() { return 1; }
HOSTILE
    local rc=0 output
    output=$(_run_setup_authed TEST_MODE= RC_SNIPPET_LIB="$TEST_TEMP_DIR/hostile-rc-snippet.sh") || rc=$?
    assert_equals "0" "$rc" "setup-$FRC_CMD succeeds with RC_SNIPPET_LIB set outside TEST_MODE"
    assert_file_not_exists "$TEST_TEMP_DIR/hostile.sourced" \
        "RC_SNIPPET_LIB is not sourced without TEST_MODE=1"
    assert_contains "$output" "removed pre-#1711 token snippet" \
        "The sibling rc-snippet helper is used instead of the override"
    assert_file_not_contains "$TEST_HOME/.bashrc" "$FRC_LEGACY_MATCH" \
        "The legacy block is removed by the real helper"
}

# #1752: an older helper that predates rc_remove_block_report must degrade to
# a no-op. The stub defines only rc_remove_block, and drops a marker if it is
# called: the guard must return before anything touches the rc file.
test_legacy_snippet_older_helper_without_report_is_noop() {
    _frc_write_legacy_rc
    command cat >"$TEST_TEMP_DIR/old-rc-snippet.sh" <<OLD
: >"$TEST_TEMP_DIR/old.sourced"
rc_remove_block() { : >"$TEST_TEMP_DIR/old.called"; return 0; }
OLD
    local rc=0 output
    output=$(_run_setup_authed TEST_MODE=1 RC_SNIPPET_LIB="$TEST_TEMP_DIR/old-rc-snippet.sh") || rc=$?
    assert_equals "0" "$rc" "setup-$FRC_CMD succeeds with a helper lacking rc_remove_block_report"
    assert_file_exists "$TEST_TEMP_DIR/old.sourced" "The older helper was the one sourced"
    assert_file_not_exists "$TEST_TEMP_DIR/old.called" "The guard returns before rc_remove_block runs"
    assert_not_contains "$output" "command not found" "The missing report function is never invoked"
    assert_not_contains "$output" "removed pre-#1711" "Nothing is reported removed"
    assert_file_contains "$TEST_HOME/.bashrc" "^before$" "The rc file keeps its surrounding content"
}

# #1752: the setup script passes its loggers to rc_remove_block_report in the
# right order. Asserts the exact prefixes: a swapped _info/_warn would still
# print "removed ..." / "could not rewrite ...", just under the wrong prefix.
test_legacy_snippet_report_uses_matching_loggers() {
    local lib="$PROJECT_ROOT/lib/runtime/lib/rc-snippet.sh" output
    _frc_write_legacy_rc
    output=$(_run_setup_authed TEST_MODE=1 RC_SNIPPET_LIB="$lib") || true
    assert_contains "$output" "[setup-$FRC_CMD] removed pre-#1711 token snippet from" \
        "A removal is logged through _info (plain prefix)"
    assert_not_contains "$output" "WARN: removed pre-#1711" "A removal is never logged as a warning"

    _frc_write_legacy_rc
    _install_failing_copy_back_cat
    output=$(_run_setup_authed PATH="$TEST_TEMP_DIR/catstub:$TEST_TEMP_DIR/bin:$PATH" \
        TEST_MODE=1 RC_SNIPPET_LIB="$lib") || true
    assert_contains "$output" "[setup-$FRC_CMD] WARN: could not rewrite" \
        "A failed copy-back is logged through _warn (WARN: prefix)"
}

# ---------------------------------------------------------------------------
# #1750: the default (production) helper lookup — sibling, then /opt — with
# RC_SNIPPET_LIB unset and TEST_MODE off. The dev/CI image ships a real
# /opt/container-runtime/lib/rc-snippet.sh, which would mask a broken sibling
# path, so each test runs a scratch copy of the setup script whose helper is a
# marker wrapper around the real one: the marker proves WHICH branch loaded
# it, the removed legacy block proves the real helper ran.
# ---------------------------------------------------------------------------
_RC_OPT_LITERAL="/opt/container-runtime/lib/rc-snippet.sh"

# Write a helper at $1 that drops marker $2 then sources the real helper.
_write_marker_helper() {
    command mkdir -p "$(command dirname "$1")"
    command cat >"$1" <<WRAP
: >"$2"
. "$PROJECT_ROOT/lib/runtime/lib/rc-snippet.sh"
WRAP
}

# Run the setup script from path $1 with the override path fully disabled.
_run_setup_copy() {
    _frc_install_stub
    touch "$TEST_TEMP_DIR/$FRC_CMD.loggedin"
    command env -u BASH_ENV -u "$FRC_TOKEN_VAR" -u "$FRC_ENV_UNSET" -u RC_SNIPPET_LIB -u TEST_MODE \
        HOME="$TEST_HOME" PATH="$TEST_TEMP_DIR/bin:$PATH" \
        _ENV_SECRETS_LOADED=1 _OP_CACHE_LOADED=1 \
        bash "$1" 2>&1
}

test_legacy_snippet_sibling_lookup() {
    assert_file_exists "$(command dirname "$FRC_SCRIPT")/../lib/rc-snippet.sh" \
        "The source tree keeps rc-snippet.sh at commands/../lib (the sibling path)"
    command mkdir -p "$TEST_TEMP_DIR/rt/commands"
    command cp "$FRC_SCRIPT" "$TEST_TEMP_DIR/rt/commands/setup-$FRC_CMD"
    _write_marker_helper "$TEST_TEMP_DIR/rt/lib/rc-snippet.sh" "$TEST_TEMP_DIR/sibling.sourced"
    _frc_write_legacy_rc
    local rc=0 output
    output=$(_run_setup_copy "$TEST_TEMP_DIR/rt/commands/setup-$FRC_CMD") || rc=$?
    assert_equals "0" "$rc" "setup-$FRC_CMD exits 0 via the sibling helper"
    assert_file_exists "$TEST_TEMP_DIR/sibling.sourced" \
        "The sibling commands/../lib/rc-snippet.sh is the helper that loads"
    assert_contains "$output" "removed pre-#1711 token snippet" \
        "The sibling helper reports the removal"
    assert_file_not_contains "$TEST_HOME/.bashrc" "$FRC_LEGACY_MATCH" \
        "The sibling helper removes the legacy block"
    assert_file_contains "$TEST_HOME/.bashrc" "^before$" "Content before the block is preserved"
    assert_file_contains "$TEST_HOME/.bashrc" "^after$" "Content after the block is preserved"
}

test_legacy_snippet_opt_fallback() {
    # Must not contain the /opt literal itself, or the zero-count check can't see the rewrite.
    local fake_opt="$TEST_TEMP_DIR/fake-install-root/lib/rc-snippet.sh"
    local copy="$TEST_TEMP_DIR/rt/commands/setup-$FRC_CMD"
    assert_equals "1" "$(command grep -cF "$_RC_OPT_LITERAL" "$FRC_SCRIPT")" \
        "setup-$FRC_CMD names the installed helper path exactly once"
    command mkdir -p "$TEST_TEMP_DIR/rt/commands"
    command sed "s#$_RC_OPT_LITERAL#$fake_opt#" "$FRC_SCRIPT" >"$copy"
    assert_equals "0" "$(command grep -cF "$_RC_OPT_LITERAL" "$copy")" \
        "The scratch copy's /opt path is redirected to the fake install root"

    # Control: no sibling lib/ and no fake /opt helper — nothing reachable.
    _frc_write_legacy_rc
    local rc=0 output
    output=$(_run_setup_copy "$copy") || rc=$?
    assert_equals "0" "$rc" "The scratch copy exits 0 with no helper reachable"
    assert_not_contains "$output" "removed pre-#1711" "Control: nothing removed without a helper"
    assert_file_contains "$TEST_HOME/.bashrc" "$FRC_LEGACY_MATCH" \
        "Control: the legacy block survives when no helper is reachable"

    _write_marker_helper "$fake_opt" "$TEST_TEMP_DIR/opt.sourced"
    _frc_write_legacy_rc
    rc=0
    output=$(_run_setup_copy "$copy") || rc=$?
    assert_equals "0" "$rc" "setup-$FRC_CMD exits 0 via the /opt fallback"
    assert_file_exists "$TEST_TEMP_DIR/opt.sourced" \
        "The installed-path fallback is the helper that loads"
    assert_contains "$output" "removed pre-#1711 token snippet" \
        "The /opt fallback helper reports the removal"
    assert_file_not_contains "$TEST_HOME/.bashrc" "$FRC_LEGACY_MATCH" \
        "The /opt fallback helper removes the legacy block"
}

# ---------------------------------------------------------------------------
# #1928: the leftover warning matches edited headers, not just exact ones —
# an edited header defeats the exact removal, so the warning is all that's left.
# ---------------------------------------------------------------------------
test_legacy_header_trailing_space_warned() {
    _frc_write_legacy_rc
    command sed -i "s/^$FRC_HDR\$/&   /" "$TEST_HOME/.bashrc"
    assert_equals "1" "$(command grep -c "^$FRC_HDR   \$" "$TEST_HOME/.bashrc")" \
        "Precondition: the pre-#1711 header has trailing whitespace"
    local output
    output=$(_run_setup_authed) || true
    assert_not_contains "$output" "removed pre-#1711 token snippet" \
        "A header-edited pre-#1711 block is not reported removed"
    assert_contains "$output" "WARN: $TEST_HOME/.bashrc still has an older token block ('$FRC_HDR' —" \
        "A trailing-whitespace pre-#1711 header is warned about, quoted trimmed"
}

test_v2_header_appended_comment_warned() {
    _frc_write_v2_rc
    # BEL and ESC inside the appended comment: neither is whitespace, so only
    # the control-char strip (not the trim) can keep them out of the quote.
    command sed -i "s/^\\($FRC_HDR (v2.*\\)\$/  \\1 # ke\\x1bep\\x07/" "$TEST_HOME/.bashrc"
    assert_equals "1" "$(command grep -c "^  $FRC_HDR (v2.* # ke"$'\e'"ep"$'\a'"\$" "$TEST_HOME/.bashrc")" \
        "Precondition: the v2 header is indented, with a comment carrying real ESC and BEL bytes"
    local output
    output=$(_run_setup_authed) || true
    assert_not_contains "$output" "removed v2 (#1711) token snippet" \
        "A header-edited v2 block is not reported removed"
    assert_contains "$output" "still has an older token block ('$FRC_HDR (v2, #1711; FORGE_TOKEN_EXPORT=true|false|auto) # keep' —" \
        "An indented, commented v2 header is warned about, trimmed and control-char free"
    assert_not_contains "$output" $'\a' "A BEL from the rc never reaches the warning"
    assert_not_contains "$output" $'\e' "An ESC from the rc never reaches the warning"
}

# #1928: a CRLF-terminated rc (edited on Windows). The trailing \r is also
# [[:space:]], so the trim alone would drop it; the CR mid-line can only be
# removed by the control-char strip, so that one is what discriminates.
test_crlf_header_warned() {
    command printf 'before\r\n%s (v2,\r edited)\r\nafter\r\n' "$FRC_HDR" >"$TEST_HOME/.bashrc"
    assert_equals "1" "$(command grep -c "^$FRC_HDR (v2,"$'\r'" edited)"$'\r'"\$" "$TEST_HOME/.bashrc")" \
        "Precondition: the leftover header has a CR mid-line and is CRLF-terminated"
    local output
    output=$(_run_setup_authed) || true
    assert_contains "$output" "still has an older token block ('$FRC_HDR (v2, edited)' —" \
        "A CRLF-terminated header is warned about, quoted with every CR stripped"
    assert_not_contains "$output" $'\r' "A carriage return from the rc never reaches the warning"
}

# #1928: each leftover header gets its own warning.
test_two_leftover_headers_both_warned() {
    command printf 'before\n%s # old\nmiddle\n%s (v2, edited)\nafter\n' "$FRC_HDR" "$FRC_HDR" \
        >"$TEST_HOME/.bashrc"
    local output
    output=$(_run_setup_authed) || true
    assert_contains "$output" "older token block ('$FRC_HDR # old' —" \
        "The edited pre-#1711 header is warned about"
    assert_contains "$output" "older token block ('$FRC_HDR (v2, edited)' —" \
        "The edited v2 header is warned about"
    assert_equals "2" "$(command grep -c "still has an older token block" <<<"$output")" \
        "Two leftover headers produce exactly two warnings"
}

# #1928: the loose match must not fire on the v3 block, even edited. A real
# leftover header rides along so the run provably reaches the scan: exactly
# one warning, for that header, means the v3 line was seen and skipped.
test_edited_v3_header_not_warned() {
    command printf 'before\n  %s (v3, edited)\n%s # old\n' "$FRC_HDR" "$FRC_HDR" >"$TEST_HOME/.bashrc"
    local output
    output=$(_run_setup_authed) || true
    assert_contains "$output" "older token block ('$FRC_HDR # old' —" \
        "Precondition: the scan ran and warned about the real leftover header"
    assert_equals "1" "$(command grep -c "still has an older token block" <<<"$output")" \
        "Only the leftover header is warned about, not the edited v3 header"
    assert_not_contains "$output" "older token block ('$FRC_HDR (v3" \
        "An indented, edited v3 header is not quoted in a warning"
    assert_equals "1" "$(command grep -c "$FRC_HDR (v3" "$TEST_HOME/.bashrc")" \
        "No duplicate v3 block is appended beside an edited v3 header"
    command printf 'before\n' >"$TEST_HOME/.bashrc"
    _run_setup_authed >/dev/null || true
    assert_file_contains "$TEST_HOME/.bashrc" "$FRC_HDR (v3" "Precondition: the v3 block was appended"
    output=$(_run_setup_authed) || true
    assert_not_contains "$output" "still has an older token block" \
        "A rerun over the current v3 block warns about nothing"
}

# #1928: a lookalike stem that is not word-bounded is not a header. A real
# leftover header rides along so the run provably reaches the scan: exactly
# one warning, for that header, means the lookalike was seen and skipped.
test_lookalike_stem_not_warned() {
    command printf 'before\n%sS_NOTE\n%s # old\n' "$FRC_HDR" "$FRC_HDR" >"$TEST_HOME/.bashrc"
    local output
    output=$(_run_setup_authed) || true
    assert_contains "$output" "older token block ('$FRC_HDR # old' —" \
        "Precondition: the scan ran and warned about the real leftover header"
    assert_equals "1" "$(command grep -c "still has an older token block" <<<"$output")" \
        "Only the leftover header is warned about, not the lookalike"
    assert_not_contains "$output" "older token block ('${FRC_HDR}S_NOTE" \
        "A ${FRC_TOKEN_VAR}S lookalike is not quoted in a warning"
}

# #1928: an over-long edited header is quoted capped at 120 chars, and a v3
# lookalike with more digits ("(v30)") is not mistaken for the v3 block.
test_long_and_v30_headers_warned() {
    local long
    long="$FRC_HDR # $(command printf 'x%.0s' {1..200})"
    command printf 'before\n%s\n%s (v30)\n' "$long" "$FRC_HDR" >"$TEST_HOME/.bashrc"
    local output
    output=$(_run_setup_authed) || true
    assert_contains "$output" "older token block ('${long:0:117}...' —" \
        "An over-long header is quoted truncated to 117 chars plus an ellipsis"
    assert_not_contains "$output" "${long:0:118}" \
        "No more than 117 chars of the over-long header reach the warning"
    assert_contains "$output" "older token block ('$FRC_HDR (v30)' —" \
        "A (v30) header is not treated as the v3 block"
    # The append check shares the warning's v3 predicate: a (v30) header must
    # not suppress the real block, or the rc would carry no v3 block at all.
    assert_file_contains "$TEST_HOME/.bashrc" "$FRC_HDR (v3, #1893" \
        "The real v3 block is still appended beside a (v30) header"
}

# #1928: the cap boundary — exactly 120 chars is quoted whole, 121 truncates.
test_header_cap_boundary() {
    local at over pad
    pad=$(command printf 'x%.0s' {1..200})
    at="$FRC_HDR # $pad"
    at="${at:0:120}"
    over="${at}y"
    command printf 'before\n%s\n' "$at" >"$TEST_HOME/.bashrc"
    local output
    output=$(_run_setup_authed) || true
    assert_contains "$output" "older token block ('${at}' —" \
        "A 120-char header is quoted whole, with no ellipsis"
    command printf 'before\n%s\n' "$over" >"$TEST_HOME/.bashrc"
    output=$(_run_setup_authed) || true
    assert_contains "$output" "older token block ('${over:0:117}...' —" \
        "A 121-char header is truncated to 117 chars plus an ellipsis"
}

# #1928: punctuation right after the stem still marks a header (the stem ends
# at a non-identifier char), and a bare "(v3" header is the v3 block — not
# warned about, and no duplicate v3 block appended.
test_punctuated_and_bare_v3_headers() {
    command printf 'before\n%s(v2, edited)\n%s:\n' "$FRC_HDR" "$FRC_HDR" >"$TEST_HOME/.bashrc"
    local output
    output=$(_run_setup_authed) || true
    assert_contains "$output" "older token block ('$FRC_HDR(v2, edited)' —" \
        "A header with no space before its suffix is warned about"
    assert_contains "$output" "older token block ('$FRC_HDR:' —" \
        "A header with punctuation right after the stem is warned about"
    command printf 'before\n%s (v3\n' "$FRC_HDR" >"$TEST_HOME/.bashrc"
    output=$(_run_setup_authed) || true
    assert_not_contains "$output" "still has an older token block" \
        "A header ending at (v3 is the current block, not a leftover"
    assert_equals "1" "$(command grep -c "$FRC_HDR" "$TEST_HOME/.bashrc")" \
        "No duplicate v3 block is appended beside a bare (v3 header"
    command printf 'before\n%s(v3, unspaced)\n' "$FRC_HDR" >"$TEST_HOME/.bashrc"
    output=$(_run_setup_authed) || true
    assert_not_contains "$output" "still has an older token block" \
        "An unspaced (v3 header is the current block, not a leftover"
    assert_equals "1" "$(command grep -c "$FRC_HDR" "$TEST_HOME/.bashrc")" \
        "No duplicate v3 block is appended beside an unspaced (v3 header"
}
