#!/usr/bin/env bash
# TV / TV_DEFAULT / TV_FILE are read by name inside the resolver.
# shellcheck disable=SC2034
#
# Unit tests for component override resolution (issue #1316)
#
# CLAUDE_PLUGINS, CLAUDE_MCPS, CLAUDE_SKILLS and CLAUDE_LIBRARIAN_PLUGINS all
# resolve through _resolve_override_list in claude-plugin-lib.sh: runtime var,
# then the build-time ${var}_DEFAULT that persist-feature-flags.sh bakes in,
# then the built-in defaults. `none` is the one spelling for "no defaults" at
# both build time and runtime; an empty value means unset everywhere.
#
# A value mixing `none` with entries is refused and resolution continues at the
# NEXT tier — not straight to the built-ins (#1331). So runtime `none,foo` over
# a build-time `none` yields the empty list: the build-time opt-out still holds.
# The exception is CLAUDE_DISABLED_PLUGINS, which keeps its other entries.
#
# The functions under test are EXTRACTED FROM PRODUCTION and eval'd, never
# mirrored by hand: a mirror keeps passing after the real resolver changes
# underneath it, which is how the pre-#1316 suite pinned the old semantics.
# Tests drive them with scratch TV / TV_DEFAULT variables, since the resolver
# reads both by name.

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../../../../framework.sh"

init_test_framework

test_suite "claude override resolution Tests"

PLUGIN_LIB="$PROJECT_ROOT/lib/features/lib/claude/claude-plugin-lib.sh"

# Extract a column-0 `name() {` … `}` function from a file (shfmt layout).
_extract_shell_function() {
    local file="$1" name="$2"
    command awk -v name="$name" '
        $0 == name "() {" { in_fn = 1 }
        in_fn { print }
        in_fn && $0 == "}" { exit }
    ' "$file"
}

# Load a production function or abort: a silent no-op would make every test
# below pass vacuously.
_load_production_function() {
    local name="$1" src
    src=$(_extract_shell_function "$PLUGIN_LIB" "$name")
    if [ -z "$src" ]; then
        echo "FATAL: could not extract $name() from $PLUGIN_LIB" >&2
        exit 1
    fi
    eval "$src"
}

# _trim lives in its own lib since #2008; source it whole (it defines only that).
# shellcheck source=/dev/null
source "$PROJECT_ROOT/lib/features/lib/claude/claude-trim-lib.sh"
_load_production_function "_classify_override_value"
_load_production_function "_resolve_override_list"
_load_production_function "_resolve_override_list_or_file"

_RESOLVED_FROM_FILE=$(command mktemp)
_STDERR_FILE=$(command mktemp)

DEFAULTS="d1,d2"

# Results of the last _resolve call.
OUT="" RC="" ERR=""

# Run the resolver against TV, capturing stdout, return code and stderr
# separately — callers capture stdout with $(), so a warning on stdout would
# corrupt the list.
_resolve() {
    local fn="${1:-_resolve_override_list}"
    if OUT=$("$fn" "TV" "$DEFAULTS" 2>"$_STDERR_FILE"); then
        RC=0
    else
        RC=$?
    fi
    ERR=$(command cat "$_STDERR_FILE")
}

setup() {
    unset TV TV_DEFAULT TV_FILE TV_FILE_DEFAULT 2>/dev/null || true
}

# --- Unset / ordinary lists (unchanged behavior) ---

test_unset_returns_defaults() {
    TV_DEFAULT="__UNSET__"
    _resolve
    assert_equals "d1,d2" "$OUT" "unset → built-in defaults"
    assert_equals "1" "$RC" "rc 1 when using defaults"
    assert_equals "" "$ERR" "no warning when nothing was set"
}

# Quotes kept literally by `docker run --env-file`, and multi-line values, must
# classify as the install loops will split them (#2008, #2023).
test_classify_quoted_and_multiline() {
    assert_equals "none" "$(_classify_override_value '"none"')" "double-quoted none is the opt-out"
    assert_equals "none" "$(_classify_override_value " 'none' ")" "single-quoted, padded none too"
    assert_equals "mixed" "$(_classify_override_value '"a,none"')" "none inside a quoted list is mixed"
    assert_equals "mixed" "$(_classify_override_value "'a','none'")" "a per-entry quoted none is mixed"
    assert_equals "mixed" "$(_classify_override_value $'a\nnone')" "none on its own line is mixed"
    assert_equals "unset" "$(_classify_override_value '""')" "a quoted empty value is unset"
    assert_equals "list" "$(_classify_override_value $'"a,\nb"')" "an ordinary quoted list is a list"
    assert_equals "list" "$(_classify_override_value 'nonesuch')" "a name starting with none is a list"
}

# `none` is the only opt-out, so a value naming nothing is unset (#2026).
test_classify_no_entries_is_unset() {
    local val
    for val in ',' "'',''" ' , "" ,' $',\n,' '|'; do
        assert_equals "unset" "$(_classify_override_value "$val")" "[$val] has no entries"
    done
}

test_no_entries_installs_defaults_and_warns() {
    for TV in ',' "'',''"; do
        _resolve
        assert_equals "d1,d2" "$OUT" "[$TV] falls through to the defaults"
        assert_equals "1" "$RC" "rc 1: no override is active"
        assert_contains "$ERR" "TV is empty or has no entries" "[$TV] warns"
        assert_contains "$ERR" "TV=none" "the warning points at none"
    done
}

# A header is part of its MCP entry, so it is never read as a `none` entry, and
# neither is a line that _split_mcp_list drops (#2026).
test_mcps_variable_uses_mcp_splitter() {
    local val out
    for val in 'web=https://x.test/|none' $'web=https://x.test/|K:v\nnone'; do
        out=$(X_MCPS="$val" _resolve_override_list X_MCPS "$DEFAULTS" 2>&1)
        assert_equals "$val" "$out" "[$val] is an ordinary MCP list"
    done
}

test_mixed_warning_hides_header_value() {
    # With and without a `|` before the value
    for TV in 'web=https://x.test/|X-Key:s3cret,none' 'X-Key: s3cret,none' 's3cret==,none'; do
        _resolve
        assert_contains "$ERR" "TV=(hidden) mixes 'none'" "the variable is named for '$TV'"
        assert_not_contains "$ERR" "s3cret" "no part of '$TV' is printed"
    done
}

test_mixed_warning_shows_plain_names() {
    local val
    for val in 'x,none' '"a@b/c.d", none' " 'x' , none "; do
        TV="$val"
        _resolve
        assert_contains "$ERR" "TV=$val mixes 'none'" "[$val] is shown as written"
    done
}

# Classifying a value and then splitting it must warn once, not twice.
test_multiline_header_list_warns_once() {
    local val=$'web=https://x.test/|X-Key:v\nb' out err
    out=$(X_MCPS="$val" _resolve_override_list X_MCPS "$DEFAULTS" 2>&1)
    assert_equals "$val" "$out" "the list is resolved unchanged, without a warning"
    err=$(_split_mcp_list "$out" 2>&1 >/dev/null)
    assert_contains "$err" "must be on one line" "splitting it does"
}

test_runtime_list_overrides() {
    TV="x,y"
    TV_DEFAULT="p,q"
    _resolve
    assert_equals "x,y" "$OUT" "runtime list wins over build default"
    assert_equals "0" "$RC" "rc 0 for an explicit override"
}

test_buildtime_list_overrides() {
    TV_DEFAULT="p,q"
    _resolve
    assert_equals "p,q" "$OUT" "build default wins over built-ins"
    assert_equals "0" "$RC" "rc 0 for a build-time override"
}

# --- Empty means unset ---

test_runtime_empty_is_unset_and_warns() {
    TV=""
    TV_DEFAULT="__UNSET__"
    _resolve
    assert_equals "d1,d2" "$OUT" "runtime \"\" falls through to built-ins"
    assert_equals "1" "$RC" "rc 1: no override is active"
    assert_contains "$ERR" "TV is empty" "warning names the variable"
    assert_contains "$ERR" "TV=none" "warning points at the none spelling"
}

test_runtime_empty_falls_through_to_build_default() {
    TV=""
    TV_DEFAULT="p,q"
    _resolve
    assert_equals "p,q" "$OUT" "runtime \"\" falls through to the build default"
    assert_equals "0" "$RC" "rc 0: the build-time override is active"
}

test_runtime_whitespace_is_unset() {
    TV="   "
    TV_DEFAULT="__UNSET__"
    _resolve
    assert_equals "d1,d2" "$OUT" "whitespace-only runtime value is unset"
    assert_contains "$ERR" "TV=none" "whitespace-only value warns like empty"
}

test_buildtime_empty_is_unset() {
    TV_DEFAULT=""
    _resolve
    assert_equals "d1,d2" "$OUT" "empty build default falls through to built-ins"
    assert_equals "1" "$RC" "rc 1: no override is active"
}

# --- none opts out ---

test_runtime_none_is_empty_list() {
    TV="none"
    TV_DEFAULT="p,q"
    _resolve
    assert_equals "" "$OUT" "runtime none → empty list, even over a build list"
    assert_equals "0" "$RC" "rc 0: explicit override active"
    assert_equals "" "$ERR" "none is a clean spelling — no warning"
}

test_runtime_none_trims_whitespace() {
    TV="  none  "
    TV_DEFAULT="__UNSET__"
    _resolve
    assert_equals "" "$OUT" "surrounding whitespace is trimmed"
    assert_equals "0" "$RC" "rc 0"
}

test_none_is_case_sensitive() {
    TV="None"
    TV_DEFAULT="__UNSET__"
    _resolve
    assert_equals "None" "$OUT" "None is an ordinary entry, not the opt-out"
    assert_equals "0" "$RC" "rc 0: treated as a list"
}

test_buildtime_none_is_empty_list() {
    TV_DEFAULT="none"
    _resolve
    assert_equals "" "$OUT" "build-time none → empty list"
    assert_equals "0" "$RC" "rc 0: build-time override active"
}

test_runtime_list_overrides_buildtime_none() {
    TV="x"
    TV_DEFAULT="none"
    _resolve
    assert_equals "x" "$OUT" "runtime list still beats a build-time none"
}

# --- none mixed with other entries refuses, never half-applies ---

test_runtime_mixed_none_falls_back_to_defaults() {
    TV="none,foo"
    TV_DEFAULT="__UNSET__"
    _resolve
    assert_equals "d1,d2" "$OUT" "mixed none → built-in defaults, not 'foo'"
    assert_equals "1" "$RC" "rc 1"
    assert_contains "$ERR" "TV=none,foo" "warning names the variable and value"
}

test_runtime_mixed_none_falls_back_to_build_default() {
    TV=" foo , none "
    TV_DEFAULT="p,q"
    _resolve
    assert_equals "p,q" "$OUT" "mixed none (any order, spaced) → next tier"
    assert_contains "$ERR" "mixes 'none'" "warning explains the refusal"
}

test_buildtime_mixed_none_falls_back_to_defaults() {
    TV_DEFAULT="none,x"
    _resolve
    assert_equals "d1,d2" "$OUT" "mixed build-time none → built-ins"
    assert_contains "$ERR" "TV_DEFAULT=none,x" "warning names the _DEFAULT var"
}

# The fallback is to the NEXT tier, so a mixed runtime value over a build-time
# `none` lands on that `none` — never on the built-ins (#1331).
test_runtime_mixed_none_over_buildtime_none_is_empty() {
    TV="none,foo"
    TV_DEFAULT="none"
    _resolve
    assert_equals "" "$OUT" "mixed runtime none → build-time none → empty list"
    assert_equals "0" "$RC" "rc 0: the build-time opt-out is active"
    assert_contains "$ERR" "TV=none,foo" "the refused runtime value still warns"
}

test_runtime_spaced_mixed_none_falls_back_to_defaults() {
    TV=" none , plugin-a "
    TV_DEFAULT="__UNSET__"
    _resolve
    assert_equals "d1,d2" "$OUT" "spaced mixed none → built-in defaults"
    assert_equals "1" "$RC" "rc 1"
    assert_contains "$ERR" "mixes 'none'" "spaced mixed value warns"
}

# --- none beside only empty items is still none ---

test_runtime_none_trailing_comma_is_none() {
    TV="none,"
    TV_DEFAULT="p,q"
    _resolve
    assert_equals "" "$OUT" "none, → empty list, not the build default"
    assert_equals "0" "$RC" "rc 0: explicit override active"
    assert_equals "" "$ERR" "empty items are not 'other entries' — no warning"
}

test_runtime_none_leading_comma_is_none() {
    TV=" , none"
    TV_DEFAULT="p,q"
    _resolve
    assert_equals "" "$OUT" ", none → empty list"
    assert_equals "0" "$RC" "rc 0"
    assert_equals "" "$ERR" "no warning"
}

# --- stdout carries only the list ---

test_warnings_never_reach_stdout() {
    TV=""
    TV_DEFAULT="__UNSET__"
    _resolve
    assert_not_contains "$OUT" "⚠" "warning text stays off stdout"
}

# --- _FILE path inherits the semantics ---

test_file_empty_array_means_no_defaults() {
    local tmpfile
    tmpfile=$(command mktemp)
    echo '[]' >"$tmpfile"
    TV_FILE="$tmpfile"
    TV_DEFAULT="__UNSET__"
    _resolve _resolve_override_list_or_file
    assert_equals "[]" "$OUT" "a [] file resolves to an empty array"
    assert_equals "0" "$RC" "rc 0: file override active"
    assert_equals "file" "$(command cat "$_RESOLVED_FROM_FILE")" "resolved from file"
    command rm -f "$tmpfile"
}

test_file_path_falls_through_to_none() {
    TV="none"
    TV_DEFAULT="__UNSET__"
    _resolve _resolve_override_list_or_file
    assert_equals "" "$OUT" "no file → env none → empty list"
    assert_equals "0" "$RC" "rc 0"
    assert_equals "env" "$(command cat "$_RESOLVED_FROM_FILE")" "resolved from env"
}

test_file_path_falls_through_on_empty() {
    TV=""
    TV_DEFAULT="__UNSET__"
    _resolve _resolve_override_list_or_file
    assert_equals "d1,d2" "$OUT" "no file → env \"\" → built-in defaults"
    assert_equals "default" "$(command cat "$_RESOLVED_FROM_FILE")" "resolved from defaults"
}

# The deny-list is the exception to refusing a mixed value: dropping it would let
# every plugin it names run (#2008). Sourced whole, so the kill-switch is tested
# through _plugin_is_denied as the install loops call it.
# Usage: _denied VAR=value... → prints denied/allowed for workflow, dev-core, x
_denied() {
    command env -i BASH_ENV= PATH="$PATH" "$@" bash -c '. "$1" || exit 1
        for p in workflow dev-core x; do
            _plugin_is_denied "$p" && printf "denied " || printf "allowed "
        done
        command rm -f "$_RESOLVED_FROM_FILE"' _ "$PLUGIN_LIB" 2>"$_STDERR_FILE"
}

test_deny_list_ignores_stray_none() {
    local val out
    for val in 'workflow,none' 'workflow, "none"' 'none,workflow' "'workflow','none'" \
        '"workflow,none"' $'workflow\nnone'; do
        out=$(_denied CLAUDE_DISABLED_PLUGINS="$val")
        assert_equals "denied allowed allowed " "$out" "[$val] still denies workflow, and only it"
        assert_contains "$(command cat "$_STDERR_FILE")" "'none' ignored, the others stay disabled" \
            "[$val] warns about the stray none"
    done
    out=$(_denied CLAUDE_DISABLED_PLUGINS='workflow,none,dev-core')
    assert_equals "denied denied allowed " "$out" "every named plugin is denied"
    out=$(_denied CLAUDE_DISABLED_PLUGINS_DEFAULT='workflow,none')
    assert_equals "denied allowed allowed " "$out" "the build-time default behaves the same"
    out=$(_denied CLAUDE_DISABLED_PLUGINS='"none"' CLAUDE_DISABLED_PLUGINS_DEFAULT='workflow')
    assert_equals "allowed allowed allowed " "$out" "none on its own still denies nothing"
    assert_equals "" "$(command cat "$_STDERR_FILE")" "and does not warn"
}

run_test test_deny_list_ignores_stray_none "deny-list: a stray none does not drop the other entries (#2008)"
run_test test_mixed_warning_hides_header_value "mixed: the warning does not print header values (#2008)"
run_test test_mixed_warning_shows_plain_names "mixed: the warning shows a plain list as written"
run_test test_multiline_header_list_warns_once "multi-line header list: only the split warns"
run_test test_classify_quoted_and_multiline "classify: quoted and multi-line none (#2008, #2023)"
run_test test_classify_no_entries_is_unset "classify: a value with no entries is unset (#2026)"
run_test test_no_entries_installs_defaults_and_warns "no entries: defaults plus a warning (#2026)"
run_test test_mcps_variable_uses_mcp_splitter "*_MCPS: classified with the MCP splitter (#2026)"
run_test test_unset_returns_defaults "Resolve: unset returns defaults"
run_test test_runtime_list_overrides "Resolve: runtime list overrides"
run_test test_buildtime_list_overrides "Resolve: build-time list overrides"
run_test test_runtime_empty_is_unset_and_warns "Resolve: runtime empty is unset + warns"
run_test test_runtime_empty_falls_through_to_build_default "Resolve: runtime empty → build default"
run_test test_runtime_whitespace_is_unset "Resolve: whitespace-only runtime is unset"
run_test test_buildtime_empty_is_unset "Resolve: build-time empty is unset"
run_test test_runtime_none_is_empty_list "Resolve: runtime none → empty"
run_test test_runtime_none_trims_whitespace "Resolve: spaced none → empty"
run_test test_none_is_case_sensitive "Resolve: None is case-sensitive"
run_test test_buildtime_none_is_empty_list "Resolve: build-time none → empty"
run_test test_runtime_list_overrides_buildtime_none "Resolve: runtime list beats build none"
run_test test_runtime_mixed_none_falls_back_to_defaults "Resolve: mixed none → defaults"
run_test test_runtime_mixed_none_falls_back_to_build_default "Resolve: mixed none → build default"
run_test test_buildtime_mixed_none_falls_back_to_defaults "Resolve: mixed build none → defaults"
run_test test_runtime_mixed_none_over_buildtime_none_is_empty "Resolve: mixed none → build none → empty"
run_test test_runtime_spaced_mixed_none_falls_back_to_defaults "Resolve: spaced mixed none → defaults"
run_test test_runtime_none_trailing_comma_is_none "Resolve: none, is none"
run_test test_runtime_none_leading_comma_is_none "Resolve: , none is none"
run_test test_warnings_never_reach_stdout "Resolve: warnings stay on stderr"
run_test test_file_empty_array_means_no_defaults "File: [] means no defaults"
run_test test_file_path_falls_through_to_none "File: falls through to none"
run_test test_file_path_falls_through_on_empty "File: falls through on empty"

command rm -f "$_RESOLVED_FROM_FILE" "$_STDERR_FILE"

# Generate test report. Deliberately the LAST command: a suite's exit status is
# its final command's.
generate_report
