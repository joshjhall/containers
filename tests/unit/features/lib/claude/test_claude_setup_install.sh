#!/usr/bin/env bash
# Unit tests for claude-setup skill/agent/hook installation
#
# The general-purpose skills/agents now ship as the librarian plugins (installed
# from the local /opt/librarian marketplace). What claude-setup still installs
# from the staged templates are the BUILD-BOUND skills (docker-development) plus
# user-additive CLAUDE_EXTRA_SKILLS / CLAUDE_EXTRA_AGENTS, and the golem hook.
#
# These tests guard:
#   - the cp -r regression: a bare `cp` fails on a skill/agent with subdirs and
#     (under set -euo pipefail) aborts the whole script, so every template cp
#     must use -r.
#   - absent-only install semantics for the build-bound + extra artifacts
#     (install once, skip thereafter; --refresh forces a build-bound rewrite).
#   - the librarian local-marketplace install block exists and is offline.

set -euo pipefail

# Source test framework
source "$(dirname "${BASH_SOURCE[0]}")/../../../../framework.sh"

# Initialize test framework
init_test_framework

# Test suite
test_suite "claude-setup Template Installation Tests"

CLAUDE_SETUP="$PROJECT_ROOT/lib/features/lib/claude/claude-setup"
CLAUDE_PLUGIN_LIB="$PROJECT_ROOT/lib/features/lib/claude/claude-plugin-lib.sh"
# The build-bound/extra skills install logic moved here from claude-setup (#1894).
CLAUDE_SKILLS_LIB="$PROJECT_ROOT/lib/features/lib/claude/claude-skills-lib.sh"
# The one shared _trim (#2008), sourced by the plugin lib the skills lib needs.
CLAUDE_TRIM_LIB="$PROJECT_ROOT/lib/features/lib/claude/claude-trim-lib.sh"

# Setup: create a fake templates dir and HOME, then extract the installation
# section into a standalone script we can run without needing claude CLI.
setup() {
    local unique_id
    unique_id="$$-$(date +%s%N)"
    export TEST_TEMP_DIR="$TEST_SCRATCH_BASE/test-claude-setup-install-$unique_id"

    # Fake HOME so we don't touch the real ~/.claude
    export FAKE_HOME="$TEST_TEMP_DIR/home"
    mkdir -p "$FAKE_HOME/.claude"

    # Fake templates dir (mimics /etc/container/config/claude-templates)
    export FAKE_TEMPLATES="$TEST_TEMP_DIR/templates"
    mkdir -p "$FAKE_TEMPLATES/skills" "$FAKE_TEMPLATES/agents" "$FAKE_TEMPLATES/hooks"
}

teardown() {
    if [ -n "${TEST_TEMP_DIR:-}" ]; then
        command rm -rf "$TEST_TEMP_DIR"
    fi
    unset TEST_TEMP_DIR FAKE_HOME FAKE_TEMPLATES 2>/dev/null || true
}

# Helper: create a minimal skill template (flat — no subdirs)
_create_skill() {
    local name="$1"
    mkdir -p "$FAKE_TEMPLATES/skills/$name"
    command cat >"$FAKE_TEMPLATES/skills/$name/SKILL.md" <<EOF
---
description: "Test skill $name"
---
# $name
EOF
}

# Helper: create a skill with a subdirectory (the scenario that broke cp)
_create_skill_with_subdir() {
    local name="$1"
    local subdir="${2:-schemas}"
    mkdir -p "$FAKE_TEMPLATES/skills/$name/$subdir"
    command cat >"$FAKE_TEMPLATES/skills/$name/SKILL.md" <<EOF
---
description: "Test skill $name"
---
# $name
EOF
    echo '{}' >"$FAKE_TEMPLATES/skills/$name/$subdir/example.json"
}

# Helper: create a minimal agent template
_create_agent() {
    local name="$1"
    mkdir -p "$FAKE_TEMPLATES/agents/$name"
    command cat >"$FAKE_TEMPLATES/agents/$name/$name.md" <<EOF
---
name: $name
description: "Test agent $name"
---
# $name
EOF
}

# Helper: create a minimal hook script (flat file). The template staging step
# strips +x (chmod -R 644), so create it non-executable to mirror reality.
_create_hook() {
    local name="$1"
    command cat >"$FAKE_TEMPLATES/hooks/$name" <<EOF
#!/usr/bin/env bash
echo "hook $name"
EOF
    chmod 644 "$FAKE_TEMPLATES/hooks/$name"
}

# Helper: build a standalone installer script mirroring the parts of claude-setup
# that copy from the staged templates: the CLAUDE_EXTRA_SKILLS / CLAUDE_EXTRA_AGENTS
# additive loops (absent-only), the build-bound docker-development copy, and the
# hooks loop. This extracts the cp logic without needing the claude CLI, auth, or
# the librarian / official plugin install.
_build_installer() {
    command cat >"$TEST_TEMP_DIR/installer.sh" <<'INSTALLER'
#!/bin/bash
set -euo pipefail

TEMPLATES_DIR="$1"
CLAUDE_DIR="$2"
# Mirror claude-setup's --refresh flag: pass "--refresh" as $3 to force a
# build-bound rewrite.
REFRESH_MODE=false
[ "${3:-}" = "--refresh" ] && REFRESH_MODE=true

# Treat every skill/agent passed in env as an additive extra (mirrors the
# CLAUDE_EXTRA_* loops). Defaults exercise the docker-development build-bound copy.
EXTRA_SKILLS="${EXTRA_SKILLS:-}"
EXTRA_AGENTS="${EXTRA_AGENTS:-}"

# _buildbound_needs_install — the REAL production gate, sourced from
# claude-skills-lib.sh (#1894): (re)write when the target is absent or --refresh
# was passed; else keep the copy.
# shellcheck source=/dev/null
source "$CLAUDE_SKILLS_LIB"
# _split_list, as the production loops use it (claude-trim-lib.sh, #2008).
# shellcheck source=/dev/null
source "$CLAUDE_TRIM_LIB"

# --- Extra Skills (additive, absent-only) ---
if [ -n "$EXTRA_SKILLS" ]; then
    mapfile -t EXTRA_SKILL_LIST < <(_split_list "$EXTRA_SKILLS")
    for skill_name in "${EXTRA_SKILL_LIST[@]}"; do
        skill_dir="$TEMPLATES_DIR/skills/$skill_name"
        target_dir="$CLAUDE_DIR/skills/$skill_name"
        if [ -d "$target_dir" ]; then
            echo "SKIP skill:$skill_name"
        elif [ -d "$skill_dir" ]; then
            mkdir -p "$target_dir"
            cp -R "$skill_dir"/* "$target_dir/"
            echo "INSTALLED skill:$skill_name"
        else
            echo "MISSING skill:$skill_name"
        fi
    done
fi

# --- Build-bound: docker-development (absent-only copy from template) ---
if [ -d "$TEMPLATES_DIR/skills/docker-development" ]; then
    target_dir="$CLAUDE_DIR/skills/docker-development"
    if ! _buildbound_needs_install "$target_dir"; then
        echo "SKIP skill:docker-development"
    else
        mkdir -p "$target_dir"
        cp -R "$TEMPLATES_DIR/skills/docker-development/"* "$target_dir/"
        echo "INSTALLED skill:docker-development"
    fi
fi

# --- Extra Agents (additive, absent-only) ---
if [ -n "$EXTRA_AGENTS" ]; then
    mapfile -t EXTRA_AGENT_LIST < <(_split_list "$EXTRA_AGENTS")
    for agent_name in "${EXTRA_AGENT_LIST[@]}"; do
        agent_dir="$TEMPLATES_DIR/agents/$agent_name"
        target_dir="$CLAUDE_DIR/agents/$agent_name"
        if [ -d "$target_dir" ]; then
            echo "SKIP agent:$agent_name"
        elif [ -d "$agent_dir" ]; then
            mkdir -p "$target_dir"
            cp -R "$agent_dir"/* "$target_dir/"
            echo "INSTALLED agent:$agent_name"
        else
            echo "MISSING agent:$agent_name"
        fi
    done
fi

# --- Hooks ---
if [ -d "$TEMPLATES_DIR/hooks" ]; then
    mkdir -p "$CLAUDE_DIR/hooks"
    for hook_file in "$TEMPLATES_DIR/hooks"/*; do
        [ -f "$hook_file" ] || continue
        hook_name=$(basename "$hook_file")
        target_file="$CLAUDE_DIR/hooks/$hook_name"
        if [ -f "$target_file" ]; then
            echo "SKIP $hook_name"
        else
            cp "$hook_file" "$target_file"
            chmod 755 "$target_file"
            echo "INSTALLED hook:$hook_name"
        fi
    done
fi
INSTALLER
    chmod +x "$TEST_TEMP_DIR/installer.sh"
    export CLAUDE_SKILLS_LIB CLAUDE_TRIM_LIB
}

# ============================================================================
# Static Analysis: verify claude-setup uses cp -R (POSIX recursive; shellcheck SC2336 flags -r)
# ============================================================================

test_cp_uses_recursive_flag() {
    # Every cp that copies from a template dir variable into a target dir must use -R.
    # Match: cp "$skill_dir"/* or cp "$agent_dir"/* or cp "$TEMPLATES_DIR/skills/...
    local bare_cp_lines
    bare_cp_lines=$(command grep -nE 'cp "\$(skill_dir|agent_dir|TEMPLATES_DIR)' "$CLAUDE_SETUP" "$CLAUDE_SKILLS_LIB" | command grep -v 'cp -R' || true)

    assert_empty "$bare_cp_lines" \
        "All cp commands for template dirs should use -R flag"
}

test_skill_cp_is_recursive() {
    # The CLAUDE_EXTRA_SKILLS additive loop copies a skill dir.
    assert_file_contains "$CLAUDE_SKILLS_LIB" 'cp -R "$skill_dir"' \
        "Skill installation uses cp -R"
}

test_agent_cp_is_recursive() {
    # The CLAUDE_EXTRA_AGENTS additive loop copies an agent dir.
    assert_file_contains "$CLAUDE_SKILLS_LIB" 'cp -R "$agent_dir"' \
        "Agent installation uses cp -R"
}

test_production_has_buildbound_gate() {
    # Production must define the gate and use it for a build-bound install, and
    # claude-setup must still call the installer and set the --refresh flag.
    assert_file_contains "$CLAUDE_SKILLS_LIB" '_buildbound_needs_install()' \
        "claude-skills-lib defines _buildbound_needs_install"
    assert_file_contains "$CLAUDE_SKILLS_LIB" 'if ! _buildbound_needs_install "$target_dir"' \
        "claude-skills-lib gates a build-bound install on _buildbound_needs_install"
    assert_file_contains "$CLAUDE_SETUP" '--refresh) REFRESH_MODE=true' \
        "claude-setup maps --refresh to REFRESH_MODE"
    if command grep -qE '^[[:space:]]+install_buildbound_skills$' "$CLAUDE_SETUP"; then
        pass_test "claude-setup calls install_buildbound_skills"
    else
        fail_test "claude-setup never calls install_buildbound_skills"
    fi
}

test_no_stamp_machinery() {
    # The #574 content-stamp re-sync was removed in favor of the librarian
    # version pin. None of its machinery should remain.
    local hits
    hits=$(command grep -nE '_bundled_needs_sync|STAGED_STAMP|INSTALLED_STAMP|\.template-stamp' "$CLAUDE_SETUP" "$CLAUDE_SKILLS_LIB" || true)
    assert_empty "$hits" \
        "claude-setup should no longer reference the #574 stamp machinery"
}

test_librarian_offline_install_present() {
    # The librarian plugins install from the local /opt/librarian marketplace,
    # offline and without auth — outside the auth-gated official plugin block.
    #
    # The implementation moved to claude-plugin-lib.sh in #777 so that
    # `claude-plugins-repair` re-runs the SAME code on demand. Assert the
    # library owns the mechanism and that claude-setup still invokes it —
    # asserting only one half would let the boot path silently stop calling it.
    assert_file_contains "$CLAUDE_PLUGIN_LIB" '/opt/librarian' \
        "the plugin library installs from the local /opt/librarian marketplace"
    assert_file_contains "$CLAUDE_PLUGIN_LIB" 'claude plugin marketplace add "$LIBRARIAN_DIR"' \
        "the plugin library registers the local librarian marketplace"
    assert_file_contains "$CLAUDE_PLUGIN_LIB" 'CLAUDE_LIBRARIAN_PLUGINS' \
        "the plugin library honors the CLAUDE_LIBRARIAN_PLUGINS override"
    # #944: the boot call must be librarian_boot_plugins (install + verify), not
    # a bare librarian_install_plugins. The install alone returns an exit code
    # that proves nothing about component discovery, which is how the #777
    # false-✓ stayed reachable at boot. Behavioral coverage of the verification
    # itself lives in test_claude_setup_librarian_boot.sh; this pin only catches
    # claude-setup silently dropping back to the install-only call.
    assert_file_contains "$CLAUDE_SETUP" 'librarian_boot_plugins' \
        "claude-setup runs the install+verify librarian boot path on every boot"
    local bare_install
    bare_install=$(command grep -nE '^\s*librarian_install_plugins' "$CLAUDE_SETUP" || true)
    assert_empty "$bare_install" \
        "claude-setup does not call librarian_install_plugins without verifying (#944)"
}

# ============================================================================
# Functional: extra skills and agents install correctly (cp -r path)
# ============================================================================

test_flat_skills_install() {
    _create_skill "alpha"
    _create_skill "beta"
    _build_installer

    local output
    output=$(EXTRA_SKILLS="alpha,beta" bash "$TEST_TEMP_DIR/installer.sh" "$FAKE_TEMPLATES" "$FAKE_HOME/.claude")

    assert_contains "$output" "INSTALLED skill:alpha" "alpha skill installed"
    assert_contains "$output" "INSTALLED skill:beta" "beta skill installed"
    assert_file_exists "$FAKE_HOME/.claude/skills/alpha/SKILL.md"
    assert_file_exists "$FAKE_HOME/.claude/skills/beta/SKILL.md"
}

test_agents_install() {
    _create_agent "my-reviewer"
    _create_agent "my-debugger"
    _build_installer

    local output
    output=$(EXTRA_AGENTS="my-reviewer,my-debugger" bash "$TEST_TEMP_DIR/installer.sh" "$FAKE_TEMPLATES" "$FAKE_HOME/.claude")

    assert_contains "$output" "INSTALLED agent:my-reviewer" "my-reviewer installed"
    assert_contains "$output" "INSTALLED agent:my-debugger" "my-debugger installed"
    assert_file_exists "$FAKE_HOME/.claude/agents/my-reviewer/my-reviewer.md"
    assert_file_exists "$FAKE_HOME/.claude/agents/my-debugger/my-debugger.md"
}

# ============================================================================
# Functional: skills with subdirectories (regression test for cp -r bug)
# ============================================================================

test_skill_with_subdir_installs() {
    # The exact scenario that broke: a skill with a schemas/ subdir.
    # Without cp -r, this fails and (under set -e) kills the script.
    _create_skill_with_subdir "my-flow" "schemas"
    _build_installer

    local output exit_code=0
    output=$(EXTRA_SKILLS="my-flow" bash "$TEST_TEMP_DIR/installer.sh" "$FAKE_TEMPLATES" "$FAKE_HOME/.claude") || exit_code=$?

    assert_equals "0" "$exit_code" \
        "Installer should not fail on skills with subdirectories"
    assert_contains "$output" "INSTALLED skill:my-flow" \
        "my-flow skill should be installed"
    assert_file_exists "$FAKE_HOME/.claude/skills/my-flow/SKILL.md" \
        "SKILL.md should be copied"
    assert_dir_exists "$FAKE_HOME/.claude/skills/my-flow/schemas" \
        "schemas/ subdirectory should be copied recursively"
    assert_file_exists "$FAKE_HOME/.claude/skills/my-flow/schemas/example.json" \
        "Files inside subdirectory should be copied"
}

test_subdir_skill_does_not_block_agents() {
    # The original bug: a skill subdir caused cp to fail, aborting before agents
    _create_skill_with_subdir "my-flow" "schemas"
    _create_skill "plain"
    _create_agent "my-reviewer"
    _create_agent "my-writer"
    _build_installer

    local output exit_code=0
    output=$(EXTRA_SKILLS="my-flow,plain" EXTRA_AGENTS="my-reviewer,my-writer" \
        bash "$TEST_TEMP_DIR/installer.sh" "$FAKE_TEMPLATES" "$FAKE_HOME/.claude") || exit_code=$?

    assert_equals "0" "$exit_code" \
        "Installer should complete successfully"
    assert_contains "$output" "INSTALLED skill:plain" \
        "Skills after subdir skill should install"
    assert_contains "$output" "INSTALLED agent:my-reviewer" \
        "Agents should install even when skills have subdirectories"
    assert_contains "$output" "INSTALLED agent:my-writer" \
        "All agents should install"
}

# ============================================================================
# Functional: idempotent (already-installed items are skipped, absent-only)
# ============================================================================

test_already_installed_skills_skipped() {
    _create_skill "alpha"
    _build_installer

    EXTRA_SKILLS="alpha" bash "$TEST_TEMP_DIR/installer.sh" "$FAKE_TEMPLATES" "$FAKE_HOME/.claude" >/dev/null

    local output
    output=$(EXTRA_SKILLS="alpha" bash "$TEST_TEMP_DIR/installer.sh" "$FAKE_TEMPLATES" "$FAKE_HOME/.claude")

    assert_contains "$output" "SKIP skill:alpha" \
        "Already-installed skill should be skipped"
    assert_not_contains "$output" "INSTALLED skill:alpha" \
        "Should not re-install existing skill"
}

test_already_installed_agents_skipped() {
    _create_agent "my-debugger"
    _build_installer

    EXTRA_AGENTS="my-debugger" bash "$TEST_TEMP_DIR/installer.sh" "$FAKE_TEMPLATES" "$FAKE_HOME/.claude" >/dev/null

    local output
    output=$(EXTRA_AGENTS="my-debugger" bash "$TEST_TEMP_DIR/installer.sh" "$FAKE_TEMPLATES" "$FAKE_HOME/.claude")

    assert_contains "$output" "SKIP agent:my-debugger" \
        "Already-installed agent should be skipped"
    assert_not_contains "$output" "INSTALLED agent:my-debugger" \
        "Should not re-install existing agent"
}

# ============================================================================
# Functional: build-bound docker-development (absent-only, --refresh rewrites)
# ============================================================================

test_buildbound_docker_installs_then_skips() {
    _create_skill "docker-development"
    _build_installer

    local first
    first=$(bash "$TEST_TEMP_DIR/installer.sh" "$FAKE_TEMPLATES" "$FAKE_HOME/.claude")
    assert_contains "$first" "INSTALLED skill:docker-development" "docker-development installs first run"
    assert_file_exists "$FAKE_HOME/.claude/skills/docker-development/SKILL.md"

    local second
    second=$(bash "$TEST_TEMP_DIR/installer.sh" "$FAKE_TEMPLATES" "$FAKE_HOME/.claude")
    assert_contains "$second" "SKIP skill:docker-development" "second run skips (absent-only)"
}

test_buildbound_refresh_rewrites() {
    _create_skill "docker-development"
    _build_installer
    bash "$TEST_TEMP_DIR/installer.sh" "$FAKE_TEMPLATES" "$FAKE_HOME/.claude" >/dev/null

    local out
    out=$(bash "$TEST_TEMP_DIR/installer.sh" "$FAKE_TEMPLATES" "$FAKE_HOME/.claude" --refresh)
    assert_contains "$out" "INSTALLED skill:docker-development" \
        "--refresh rewrites the build-bound skill despite it already existing"
}

# The real install_buildbound_skills (#1894), driven end to end with the real
# plugin-library helpers: extras install, docker-development is gated on
# INCLUDE_DOCKER, container-environment is generated, and a second run keeps
# every existing copy (absent-only).
# $1/$2 override CLAUDE_EXTRA_SKILLS / CLAUDE_EXTRA_AGENTS; $3 swaps in a
# different skills lib (a mutant copy).
_run_real_installer() {
    env -u BASH_ENV HOME="$FAKE_HOME" PATH=/usr/bin:/bin \
        TEMPLATES_DIR="$FAKE_TEMPLATES" CLAUDE_DIR="$FAKE_HOME/.claude" \
        PLUGIN_LIB="$CLAUDE_PLUGIN_LIB" SKILLS_LIB="${3:-$CLAUDE_SKILLS_LIB}" \
        INCLUDE_DOCKER=true CLAUDE_EXTRA_SKILLS="${1-alpha}" CLAUDE_EXTRA_AGENTS="${2-reviewer}" \
        bash -c 'set -euo pipefail
            REFRESH_MODE=false ENABLED_FEATURES_FILE=/nonexistent
            . "$PLUGIN_LIB"; . "$SKILLS_LIB"
            install_buildbound_skills
            echo INSTALLER_DONE' 2>&1
}

test_real_install_buildbound_skills() {
    _create_skill "alpha"
    _create_skill "docker-development"
    _create_agent "reviewer"

    local first second
    first=$(_run_real_installer)
    assert_contains "$first" "INSTALLER_DONE" "install_buildbound_skills survives set -e"
    assert_contains "$first" "✓ alpha installed" "extra skill installed"
    assert_contains "$first" "✓ reviewer installed" "extra agent installed"
    assert_contains "$first" "✓ docker-development installed" "docker-development installed under INCLUDE_DOCKER"
    assert_file_exists "$FAKE_HOME/.claude/skills/container-environment/SKILL.md"
    assert_file_exists "$FAKE_HOME/.claude/skills/docker-development/SKILL.md"
    assert_file_exists "$FAKE_HOME/.claude/agents/reviewer/reviewer.md"

    second=$(_run_real_installer)
    assert_contains "$second" "✓ container-environment (already installed)" "second run keeps container-environment"
    assert_contains "$second" "✓ docker-development (already installed)" "second run keeps docker-development"
    assert_contains "$second" "✓ alpha (already installed)" "second run keeps the extra skill"
}

# Extra skill/agent names are trimmed, never interpreted (#2008). The old
# `echo "$x" | xargs` trim stripped double quotes and backslashes (so the named
# template was "not found") and aborted the whole run on an apostrophe with
# "unmatched single quote". The names below are padded so the trim still has
# work to do, and each must install under its exact bytes.
_quoted_names_skills=" it's ,  say\"hi\"  , a\\b "
_quoted_names_agents="  o'brien ,  back\\slash  "

_create_quoted_templates() {
    # _run_real_installer sets INCLUDE_DOCKER=true, which copies this template.
    _create_skill "docker-development"
    _create_skill "it's"
    _create_skill 'say"hi"'
    _create_skill 'a\b'
    _create_agent "o'brien"
    _create_agent 'back\slash'
}

test_real_install_quoted_names_survive_trim() {
    _create_quoted_templates

    local out
    out=$(_run_real_installer "$_quoted_names_skills" "$_quoted_names_agents")
    assert_contains "$out" "INSTALLER_DONE" "an apostrophe in a name does not abort the run"
    assert_contains "$out" "✓ it's installed" "skill with an apostrophe installs"
    assert_contains "$out" '✓ say"hi" installed' "skill with double quotes installs"
    assert_contains "$out" '✓ a\b installed' "skill with a backslash installs"
    assert_contains "$out" "✓ o'brien installed" "agent with an apostrophe installs"
    assert_contains "$out" '✓ back\slash installed' "agent with a backslash installs"
    assert_file_exists "$FAKE_HOME/.claude/skills/it's/SKILL.md"
    assert_file_exists "$FAKE_HOME/.claude/skills/say\"hi\"/SKILL.md"
    assert_file_exists "$FAKE_HOME/.claude/skills/a\\b/SKILL.md"
    assert_file_exists "$FAKE_HOME/.claude/agents/o'brien/o'brien.md"
    assert_file_exists "$FAKE_HOME/.claude/agents/back\\slash/back\\slash.md"
}

# The assertions above discriminate: put the old xargs trim back (on a scratch
# copy of the lib) and the same run must not install the quoted names.
test_real_install_quoted_names_xargs_mutant_fails() {
    _create_quoted_templates

    local mutant="$TEST_TEMP_DIR/claude-skills-lib.mutant.sh"
    command sed -e 's/^\( *\)for \(skill_name\|agent_name\) in .*; do$/&\n\1    \2=$(echo "$\2" | xargs)/' \
        "$CLAUDE_SKILLS_LIB" >"$mutant"
    if command cmp -s "$CLAUDE_SKILLS_LIB" "$mutant"; then
        fail_test "xargs mutation did not apply to claude-skills-lib.sh"
        return
    fi

    local out
    # Without an apostrophe the run survives, so the quote/backslash damage
    # is visible on its own; the apostrophe run then proves the abort.
    out=$(_run_real_installer ' say"hi" , a\b ' "  back\\slash  " "$mutant")
    # Pin that the mutant run got through both loops, so the not-contains
    # lines below prove mangling, not an earlier abort.
    assert_contains "$out" "INSTALLER_DONE" "xargs mutant run without an apostrophe completes"
    assert_contains "$out" "⚠ sayhi not found in templates" "xargs mutant strips the double quotes"
    assert_not_contains "$out" '✓ say"hi" installed' "xargs mutant mangles double quotes"
    assert_not_contains "$out" '✓ a\b installed' "xargs mutant mangles a backslash"
    assert_not_contains "$out" '✓ back\slash installed' "xargs mutant mangles an agent backslash"
    out=$(_run_real_installer "$_quoted_names_skills" "" "$mutant")
    assert_not_contains "$out" "INSTALLER_DONE" "xargs mutant aborts on an apostrophe"
    assert_contains "$out" "unmatched single quote" "the abort is xargs rejecting the apostrophe"
}

# Wrapping quotes kept literally by `docker run --env-file` still come off, per
# entry and around the whole list, as the xargs trim used to do for an entry.
test_real_install_wrapped_quotes_stripped() {
    _create_skill "docker-development"
    _create_skill "alpha"
    _create_skill "beta"
    _create_agent "reviewer"
    _create_agent "writer"

    local out
    out=$(_run_real_installer "'alpha' , \"beta\"" '"reviewer, writer"')
    assert_contains "$out" "INSTALLER_DONE" "run completes"
    assert_file_exists "$FAKE_HOME/.claude/skills/alpha/SKILL.md"
    assert_file_exists "$FAKE_HOME/.claude/skills/beta/SKILL.md"
    assert_file_exists "$FAKE_HOME/.claude/agents/reviewer/reviewer.md"
    assert_file_exists "$FAKE_HOME/.claude/agents/writer/writer.md"
    assert_not_contains "$out" "not found in templates" "no entry kept its quotes"
}

test_split_list() {
    # shellcheck source=/dev/null
    source "$CLAUDE_TRIM_LIB"
    assert_equals $'a\nb' "$(_split_list ' a , ,b, ')" "trims and drops empty entries"
    assert_equals $'a\nb' "$(_split_list "'a', \"b\"")" "strips quotes around each entry"
    assert_equals $'a\nb' "$(_split_list '" a,b "')" "strips quotes around the whole list"
    assert_equals $'it\'s\nsay"hi"\na\\b' "$(_split_list "it's, say\"hi\" ,a\\b")" \
        "inner quotes, an apostrophe and a backslash survive"
    assert_equals "" "$(_split_list '')" "an empty list yields nothing"
    assert_equals $'a\nb\nc' "$(_split_list $'a,\n  b\nc\n')" "entries after a newline are kept"
    assert_equals $'a\nb' "$(_split_list $'"a,\nb"\n')" "a quoted multi-line list is unwrapped"
    assert_equals $'a\nb\nc' "$(_split_list $'a|\n|b|c' 2>&1)" "a stray | separates names, without a warning"
}

# In an MCP list `|` belongs to its entry, and headers limit it to one line.
test_split_mcp_list() {
    # shellcheck source=/dev/null
    source "$CLAUDE_TRIM_LIB"
    assert_equals $'a\nw=https://x.test/|K: v' "$(_split_mcp_list "'a', w=https://x.test/|K: v")" \
        "a header stays in its entry"
    assert_equals $'a\nb' "$(_split_mcp_list $'"a\nb"')" "without headers a newline separates entries"
    assert_equals 'w=https://x.test/|K: v' "$(_split_mcp_list $'w=https://x.test/|K: v\nb' 2>/dev/null)" \
        "with headers only the first line is used"
}

# Print the production loop over array $2 in file $1, from its mapfile line to
# its `done` — the code that ships, not a mirror of it.
_extract_loop() {
    command awk -v start="mapfile -t $2 " '
        index($0, start) { on = 1 }
        on { print }
        on && /^ *done$/ { exit }' "$1"
}

# Run one extracted loop with its handler stubbed to print each name it gets.
# $1 file, $2 array name, $3 list variable, $4 list value
_run_loop() {
    local loop
    loop=$(_extract_loop "$1" "$2")
    env -u BASH_ENV PATH=/usr/bin:/bin TRIM_LIB="$CLAUDE_TRIM_LIB" LOOP="$loop" \
        "$3=$4" bash -c 'set -euo pipefail
            . "$TRIM_LIB"
            install_plugin() { echo "GOT[$1]"; }
            _install_default_mcp() { echo "GOT[$1]${SHOW_SEEN:+ seen=$2}"; }
            mcp_registry_is_registered() { echo "GOT[$1]"; [ "$1" = "${REGISTERED:-}" ]; }
            mcp_registry_get_package_type() { echo npm; }
            mcp_registry_get_npm_package() { echo "pkg-$1"; }
            log_command() { echo "RUN[${*:2}]"; }
            log_message() { [ -z "${SHOW_LOG:-}" ] || echo "LOG[$1]"; }
            log_warning() { log_message "$1"; }
            eval "$LOOP"
            echo LOOP_DONE' 2>&1
}

# claude-setup runs these loops against hardcoded /etc and /opt paths and the
# build loop only runs during an image build, so each is run extracted (#2008).
test_list_loops_parse_entries() {
    local build="$PROJECT_ROOT/lib/features/claude-code-setup.sh"
    local spec file array var out
    for spec in \
        "$CLAUDE_SETUP CORE_PLUGINS PLUGIN_LIST" \
        "$CLAUDE_SETUP EXTRA_PLUGINS EXTRA_PLUGINS_TO_INSTALL" \
        "$CLAUDE_SETUP DEFAULT_MCP_ITEMS MCP_LIST" \
        "$build EXTRA_MCP_LIST EXTRA_MCPS_TO_INSTALL"; do
        read -r file array var <<<"$spec"
        out=$(_run_loop "$file" "$array" "$var" " 'one' , \"two\",, o'x ")
        assert_equals $'GOT[one]\nGOT[two]\nGOT[o\'x]\nLOOP_DONE' "$out" \
            "$array: padded, quoted and apostrophe entries"
        out=$(_run_loop "$file" "$array" "$var" '"one, two"')
        assert_equals $'GOT[one]\nGOT[two]\nLOOP_DONE' "$out" "$array: whole list quoted"
    done
}

# An HTTP entry can carry a token; the build log gets its name only. The whole
# log is compared, so a loop that stops early fails too (#2026).
test_build_loop_log_hides_headers() {
    local out frag list='web=https://x.test/|Authorization: Bearer s3cret'
    local want_web="LOG[Unknown MCP server 'web' - will be resolved at runtime via npx]"
    local want="$want_web"
    # s3cret and s3cret/plain have the shape of a package name (#2025)
    for frag in 's3cret' 's3cret/plain' 'X-Key:s3cret' 'Bearer s3cret' '|X-Key:s3cret' 's3cret==' \
        'ab+s3cret' 's3cret"' '-s3cret' '_s3cret' 's3cret|X-Other: v'; do
        list+=",$frag"
        want+=$'\n'"LOG[Ignoring an MCP entry that follows one with headers and may be part of a header value (not shown)]"
    done
    list+=",s3cret==https://y.test"
    want+=$'\n'"LOG[Unknown MCP server '(hidden)' - will be resolved at runtime via npx]"
    out=$(SHOW_LOG=1 _run_loop "$PROJECT_ROOT/lib/features/claude-code-setup.sh" EXTRA_MCP_LIST \
        EXTRA_MCPS_TO_INSTALL "$list" | command grep '^LOG')
    assert_equals "$want" "$out" "web is named and no fragment is logged"

    # Without headers before it, a package is still named
    out=$(SHOW_LOG=1 _run_loop "$PROJECT_ROOT/lib/features/claude-code-setup.sh" EXTRA_MCP_LIST \
        EXTRA_MCPS_TO_INSTALL "some-pkg,web=https://x.test/|K: v" | command grep '^LOG')
    assert_contains "$out" "Unknown MCP server 'some-pkg'" "a package before the headers is named"

    # A registered name after headers is still installed, not taken for a tail
    out=$(SHOW_LOG=1 REGISTERED=known _run_loop "$PROJECT_ROOT/lib/features/claude-code-setup.sh" EXTRA_MCP_LIST \
        EXTRA_MCPS_TO_INSTALL "web=https://x.test/|K: v,known" | command grep -E '^(LOG|RUN)')
    assert_equals "$want_web"$'\nRUN[npm install -g --silent pkg-known]' "$out" "a registered name after the headers is installed"
}

# claude-setup passes entries on one at a time, so its loop must say when an
# earlier one had headers (#2025).
test_default_mcp_loop_tracks_headers() {
    local out
    out=$(SHOW_SEEN=1 _run_loop "$CLAUDE_SETUP" DEFAULT_MCP_ITEMS MCP_LIST 'a,w=https://x.test/|K:b,c,d')
    assert_equals $'GOT[a] seen=false\nGOT[w=https://x.test/|K:b] seen=false\nGOT[c] seen=true\nGOT[d] seen=true\nLOOP_DONE' \
        "$out" "every entry after the headers is flagged, none before"
}

# The production MCP loops must use the MCP splitter: the name splitter would
# cut a header off its entry and treat it as a server of its own (#2026).
test_mcp_loops_keep_headers() {
    local entry='web=https://x.test/|X-Key: v' out
    out=$(_run_loop "$CLAUDE_SETUP" DEFAULT_MCP_ITEMS MCP_LIST "a,$entry")
    assert_equals "GOT[a]"$'\n'"GOT[$entry]"$'\n'"LOOP_DONE" "$out" "claude-setup loop"
    out=$(_run_loop "$PROJECT_ROOT/lib/features/claude-code-setup.sh" EXTRA_MCP_LIST \
        EXTRA_MCPS_TO_INSTALL "a,$entry")
    assert_equals "GOT[a]"$'\n'"GOT[$entry]"$'\n'"LOOP_DONE" "$out" "build loop"
}

# The build loop needs the lib sourced before it; the extracted loop above has
# it supplied by the test, so pin the source line separately.
test_build_loop_sources_trim_lib() {
    local before
    before=$(command sed '/mapfile -t EXTRA_MCP_LIST /,$d' "$PROJECT_ROOT/lib/features/claude-code-setup.sh")
    assert_contains "$before" "        source /tmp/build-scripts/features/lib/claude/claude-trim-lib.sh" \
        "claude-code-setup.sh sources claude-trim-lib.sh before the extra-MCP loop"
}

# No `xargs` trim may come back into any claude script, and no lib may grow its
# own private trim again: the one _trim lives in claude-trim-lib.sh (#2008).
test_single_trim_implementation() {
    local lib_dir="$PROJECT_ROOT/lib/features/lib/claude"
    local hits
    # Code only: a `#` before the pipe means it is prose about the old idiom.
    hits=$(command grep -nE '^[^#]*\|[[:space:]]*(command[[:space:]]+|[^[:space:]]*/)?xargs' "$lib_dir"/* \
        "$PROJECT_ROOT/lib/features/claude-code-setup.sh" || true)
    assert_equals "" "$hits" "no claude script trims through xargs"
    local defs
    defs=$(command grep -lE '^_[a-z_]*trim[[:space:]]*\(\)' "$lib_dir"/* || true)
    assert_equals "$lib_dir/claude-trim-lib.sh" "$defs" \
        "only claude-trim-lib.sh defines a trim function"
}

# The libs fail loud without claude-trim-lib.sh beside them, so the image must
# install it next to them; no unit test that sources the source tree would
# notice a dropped install line (#2008).
test_installer_ships_trim_lib() {
    local setup="$PROJECT_ROOT/lib/features/claude-code-setup.sh" lines
    lines=$(command grep -A1 -E '^install -m 644 .*/claude-trim-lib\.sh \\$' "$setup" || true)
    assert_contains "$lines" "/usr/local/lib/claude/claude-trim-lib.sh" \
        "claude-code-setup.sh installs claude-trim-lib.sh into /usr/local/lib/claude"
}

# ============================================================================
# Functional: hooks install (executable bit restored, idempotent)
# ============================================================================

# These tests exercise the generic hooks-install loop mechanics. They use a
# SYNTHETIC fixture hook name (my-custom-hook.sh), NOT golem-notify.sh: the real
# golem-notify hook moved to the librarian workflow plugin in #611 and no longer
# stages under templates/claude/hooks. The loop remains for build-bound or
# CLAUDE_EXTRA hooks, so the mechanics still matter — the generic name keeps the
# fixture from being mistaken for a real staged artifact.
test_hooks_install_executable() {
    # The template staging strips +x; the install loop must restore it so the
    # Claude Code runtime can exec the hook.
    _create_hook "my-custom-hook.sh"
    _build_installer

    local output
    output=$(bash "$TEST_TEMP_DIR/installer.sh" "$FAKE_TEMPLATES" "$FAKE_HOME/.claude")

    assert_contains "$output" "INSTALLED hook:my-custom-hook.sh" "hook installed"
    assert_file_exists "$FAKE_HOME/.claude/hooks/my-custom-hook.sh" "hook file copied"
    assert_true "[ -x '$FAKE_HOME/.claude/hooks/my-custom-hook.sh' ]" \
        "installed hook should be executable (+x restored)"
}

test_already_installed_hooks_skipped() {
    _create_hook "my-custom-hook.sh"
    _build_installer

    bash "$TEST_TEMP_DIR/installer.sh" "$FAKE_TEMPLATES" "$FAKE_HOME/.claude" >/dev/null

    local output
    output=$(bash "$TEST_TEMP_DIR/installer.sh" "$FAKE_TEMPLATES" "$FAKE_HOME/.claude")

    assert_contains "$output" "SKIP my-custom-hook.sh" \
        "Already-installed hook should be skipped"
    assert_not_contains "$output" "INSTALLED hook:my-custom-hook.sh" \
        "Should not re-install existing hook"
}

# ============================================================================
# Run all tests
# ============================================================================

# Static analysis
run_test test_cp_uses_recursive_flag "claude-setup: all template cp commands use -R"
run_test test_skill_cp_is_recursive "claude-setup: skill cp uses -R flag"
run_test test_agent_cp_is_recursive "claude-setup: agent cp uses -R flag"
run_test test_production_has_buildbound_gate "claude-setup: production uses _buildbound_needs_install gate"
run_test test_no_stamp_machinery "claude-setup: #574 stamp machinery removed"
run_test test_librarian_offline_install_present "claude-setup: librarian offline marketplace install present"

# Functional — basic installation
run_test test_flat_skills_install "install: flat extra skills copy correctly"
run_test test_agents_install "install: extra agents copy correctly"

# Functional — subdirectory regression
run_test test_skill_with_subdir_installs "install: skill with subdirectory copies recursively"
run_test test_subdir_skill_does_not_block_agents "install: subdir skill does not block agent installation"

# Functional — idempotency
run_test test_already_installed_skills_skipped "install: already-installed skills are skipped"
run_test test_already_installed_agents_skipped "install: already-installed agents are skipped"

# Functional — build-bound docker-development (absent-only)
run_test test_buildbound_docker_installs_then_skips "build-bound: docker-development installs then skips"
run_test test_buildbound_refresh_rewrites "build-bound: --refresh rewrites docker-development"
run_test test_real_install_buildbound_skills "build-bound: real install_buildbound_skills installs then keeps"
run_test test_real_install_quoted_names_survive_trim "extras: quoted/backslashed names install verbatim (#2008)"
run_test test_real_install_quoted_names_xargs_mutant_fails "extras: an xargs trim mutant fails the quoted-name run"
run_test test_real_install_wrapped_quotes_stripped "extras: env-file wrapping quotes come off (#2008)"
run_test test_split_list "trim: _split_list entry parsing"
run_test test_default_mcp_loop_tracks_headers "claude-setup: MCP loop flags entries after headers (#2025)"
run_test test_split_mcp_list "trim: _split_mcp_list keeps headers, first line only (#2026)"
run_test test_list_loops_parse_entries "loops: plugin/MCP loops parse padded and quoted lists (#2008)"
run_test test_build_loop_log_hides_headers "loops: build log omits MCP header values (#2008)"
run_test test_mcp_loops_keep_headers "loops: MCP loops keep headers in their entry (#2026)"
run_test test_build_loop_sources_trim_lib "loops: build loop sources the trim lib first"
run_test test_single_trim_implementation "trim: one shared _trim, no xargs trims in any claude script"
run_test test_installer_ships_trim_lib "trim: claude-code-setup.sh installs claude-trim-lib.sh"

# Functional — hooks
run_test test_hooks_install_executable "install: hooks install with executable bit restored"
run_test test_already_installed_hooks_skipped "install: already-installed hooks are skipped"

# Generate test report
generate_report
