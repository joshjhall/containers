#!/usr/bin/env bash
# Unit tests for bin/workflow-scripts-dir.sh — resolution of the librarian
# `workflow` plugin's bundled scripts/ dir for the just-side golem recipes (#609).
#
# `just` runs outside Claude Code, where ${CLAUDE_PLUGIN_ROOT} is unset, so the
# thin-wrapper recipes resolve the bundled scripts through this helper. The
# resolution order (override > CLAUDE_PLUGIN_ROOT > /opt/librarian > newest
# installed cache > dev mount), the "must actually contain config.sh" validity
# rule, and the #667/#1020 trust rule (owned by root or the invoking user, never
# group/world-writable — for the dir AND every entry in it, #1026) are the
# contract these tests pin.

set -euo pipefail

# Hermetic: a pushing git hook can export GIT_* into this env (#599); irrelevant
# here, but cleared for parity with the sibling bin tests.
unset GIT_DIR GIT_INDEX_FILE GIT_WORK_TREE GIT_COMMON_DIR GIT_PREFIX

source "$(dirname "${BASH_SOURCE[0]}")/../../framework.sh"

init_test_framework

test_suite "workflow-scripts-dir.sh — bundled-scripts resolution"

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)/bin/workflow-scripts-dir.sh"

# The resolver prints the PHYSICAL path of what it accepts (#1907), so TEST_DIR
# is canonicalised up front: on macOS mktemp lands under /var -> /private/var,
# and an unresolved TEST_DIR would make every expected path differ.
setup() {
    TEST_DIR="$(mktemp -d)"
    TEST_DIR="$(cd -P -- "$TEST_DIR" && pwd -P)"
}

teardown() {
    if [ -n "${TEST_DIR:-}" ] && [ -d "$TEST_DIR" ]; then
        command rm -rf "$TEST_DIR"
    fi
}

# Make $1 look like a real bundled scripts dir (config.sh is the validity marker).
# chmod 0755/0644 explicitly so a group-writable CI umask can't leave the dir or
# config.sh group/world-writable and trip the #667/#1026 trust gate (which
# refuses such dirs, and dirs holding such entries).
make_scripts_dir() {
    command mkdir -p "$1"
    command chmod 0755 "$1"
    command touch "$1/config.sh"
    command chmod 0644 "$1/config.sh"
}

# Run the resolver with a clean, fully-controlled environment so a real
# CLAUDE_PLUGIN_ROOT / dev mount / HOME on the test machine never leaks in.
# Pass `VAR=value` assignments as args; HOME defaults to an empty TEST_DIR subdir
# so the installed-cache probe finds nothing, and WORKFLOW_DEV_MOUNT /
# WORKFLOW_OPT_LIBRARIAN are pointed at non-existent paths so neither a real
# /workspace/librarian checkout nor the baked /opt/librarian install on the test
# machine can match — unless a test opts in.
run_resolver() {
    env -i \
        PATH="$PATH" \
        HOME="$TEST_DIR/empty-home" \
        WORKFLOW_DEV_MOUNT="$TEST_DIR/no-dev-mount" \
        WORKFLOW_OPT_LIBRARIAN="$TEST_DIR/no-opt-librarian" \
        "$@" \
        bash "$SCRIPT"
}

# Assert the resolver's stderr names $1 as refused — proof the trust gate (not
# some unrelated rejection, e.g. a missing config.sh) is what turned it away.
assert_refusing() {
    local err
    err="$(run_resolver "WORKFLOW_SCRIPTS_DIR=$1" 2>&1 >/dev/null || true)"
    assert_contains "$err" "refusing $1" "stderr names the dir refused for its $2"
}

# ---------------------------------------------------------------------------
# 1. Explicit override wins and must be a valid scripts dir.
# ---------------------------------------------------------------------------
test_override_wins() {
    setup
    local d="$TEST_DIR/override"
    make_scripts_dir "$d"

    local got
    got="$(run_resolver "WORKFLOW_SCRIPTS_DIR=$d")"
    assert_equals "$d" "$got" "explicit WORKFLOW_SCRIPTS_DIR is returned verbatim"
    teardown
}

# ---------------------------------------------------------------------------
# 2. An override pointing at a dir WITHOUT config.sh is rejected (falls through);
#    with nothing else available, the resolver fails non-zero.
# ---------------------------------------------------------------------------
test_invalid_override_falls_through() {
    setup
    local d="$TEST_DIR/empty"
    command mkdir -p "$d" # no config.sh

    local rc=0
    run_resolver "WORKFLOW_SCRIPTS_DIR=$d" >/dev/null 2>&1 || rc=$?
    assert_not_equals "0" "$rc" "override without config.sh is not accepted"
    teardown
}

# ---------------------------------------------------------------------------
# 3. CLAUDE_PLUGIN_ROOT/scripts is used when no override is set.
# ---------------------------------------------------------------------------
test_plugin_root() {
    setup
    local root="$TEST_DIR/plugin"
    make_scripts_dir "$root/scripts"

    local got
    got="$(run_resolver "CLAUDE_PLUGIN_ROOT=$root")"
    assert_equals "$root/scripts" "$got" "CLAUDE_PLUGIN_ROOT/scripts is resolved"
    teardown
}

# ---------------------------------------------------------------------------
# 3b. CLAUDE_PLUGIN_ROOT whose scripts/ lacks config.sh is rejected and the
#     resolver falls through (mirrors the override fall-through, step 2 branch).
# ---------------------------------------------------------------------------
test_invalid_plugin_root_falls_through() {
    setup
    local root="$TEST_DIR/plugin"
    command mkdir -p "$root/scripts" # scripts/ exists but no config.sh

    local rc=0
    run_resolver "CLAUDE_PLUGIN_ROOT=$root" >/dev/null 2>&1 || rc=$?
    assert_not_equals "0" "$rc" "CLAUDE_PLUGIN_ROOT without config.sh is not accepted"
    teardown
}

# ---------------------------------------------------------------------------
# 4. Installed marketplace cache: newest version dir wins (sort -V), and the
#    override / plugin-root both take precedence over it.
# ---------------------------------------------------------------------------
test_installed_cache_newest_wins() {
    setup
    local home="$TEST_DIR/home"
    local base="$home/.claude/plugins/cache/librarian/workflow"
    make_scripts_dir "$base/0.1.0/scripts"
    make_scripts_dir "$base/0.10.0/scripts" # newer; 0.10 > 0.2 only under -V
    make_scripts_dir "$base/0.2.0/scripts"

    # Pin WORKFLOW_DEV_MOUNT to a nonexistent path here too: this test bypasses
    # run_resolver's env -i, and a real /workspace/librarian dev mount would
    # otherwise satisfy the step-4 fallback if the cache probe failed (e.g. a
    # platform lacking `sort -V`), masking the assertion.
    local got
    got="$(env -i PATH="$PATH" WORKFLOW_OPT_LIBRARIAN="$TEST_DIR/no-opt-librarian" HOME="$home" WORKFLOW_DEV_MOUNT="$TEST_DIR/no-dev-mount" bash "$SCRIPT")"
    assert_equals "$base/0.10.0/scripts" "$got" \
        "newest installed version is selected"
    teardown
}

# ---------------------------------------------------------------------------
# 4b. Cache loop skips a version whose scripts/ lacks config.sh and falls
#     through to the next-highest valid version (the is_scripts_dir guard).
# ---------------------------------------------------------------------------
test_installed_cache_skips_invalid_version() {
    setup
    local home="$TEST_DIR/home2"
    local base="$home/.claude/plugins/cache/librarian/workflow"
    command mkdir -p "$base/0.10.0/scripts" # highest, but NO config.sh -> skip
    make_scripts_dir "$base/0.2.0/scripts"  # next-highest, valid

    local got
    got="$(env -i PATH="$PATH" WORKFLOW_OPT_LIBRARIAN="$TEST_DIR/no-opt-librarian" HOME="$home" WORKFLOW_DEV_MOUNT="$TEST_DIR/no-dev-mount" bash "$SCRIPT")"
    assert_equals "$base/0.2.0/scripts" "$got" \
        "a version dir without config.sh is skipped for the next valid one"
    teardown
}

# ---------------------------------------------------------------------------
# 4c. Dev-mount fallback (resolution step 4): a valid WORKFLOW_DEV_MOUNT is
#     accepted when no override / plugin-root / cache resolves. This is the
#     only path available when librarian is a compose dev mount, not installed.
# ---------------------------------------------------------------------------
test_dev_mount_fallback() {
    setup
    local d="$TEST_DIR/devmount"
    make_scripts_dir "$d"

    # Empty HOME so the cache probe finds nothing; no override, no plugin root.
    local got
    got="$(env -i PATH="$PATH" WORKFLOW_OPT_LIBRARIAN="$TEST_DIR/no-opt-librarian" HOME="$TEST_DIR/empty-home" WORKFLOW_DEV_MOUNT="$d" bash "$SCRIPT")"
    assert_equals "$d" "$got" "valid WORKFLOW_DEV_MOUNT is accepted as the last resort"
    teardown
}

# ---------------------------------------------------------------------------
# 4d. Trust gate (#667): a valid override that is group- OR world-writable is
#     refused and the resolver falls through. With nothing trusted left, it
#     fails non-zero — a distrusted dir must never be exec'd by the justfile.
# ---------------------------------------------------------------------------
test_group_writable_override_refused() {
    setup
    local d="$TEST_DIR/gw-override"
    make_scripts_dir "$d"
    command chmod 0775 "$d" # group-writable -> distrusted

    local rc=0
    run_resolver "WORKFLOW_SCRIPTS_DIR=$d" >/dev/null 2>&1 || rc=$?
    assert_not_equals "0" "$rc" "group-writable override is refused"

    local err
    err="$(run_resolver "WORKFLOW_SCRIPTS_DIR=$d" 2>&1 >/dev/null || true)"
    assert_contains "$err" "refusing" "stderr warns that the distrusted dir was skipped"
    teardown
}

test_world_writable_override_refused() {
    setup
    local d="$TEST_DIR/ww-override"
    make_scripts_dir "$d"
    command chmod 0707 "$d" # world-writable, not group -> still distrusted

    local rc=0
    run_resolver "WORKFLOW_SCRIPTS_DIR=$d" >/dev/null 2>&1 || rc=$?
    assert_not_equals "0" "$rc" "world-writable override is refused"
    teardown
}

# ---------------------------------------------------------------------------
# 4e. Trust gate falls THROUGH: a distrusted higher-priority source does not
#     hard-fail — a trusted lower-priority source still wins. Here a
#     world-writable CLAUDE_PLUGIN_ROOT/scripts is skipped in favour of a
#     trusted installed-cache dir.
# ---------------------------------------------------------------------------
test_distrusted_source_falls_through_to_trusted() {
    setup
    local home="$TEST_DIR/home-ft"
    local base="$home/.claude/plugins/cache/librarian/workflow"
    make_scripts_dir "$base/0.3.0/scripts" # trusted (0755)

    local root="$TEST_DIR/plugin-ft"
    make_scripts_dir "$root/scripts"
    command chmod 0777 "$root/scripts" # distrusted -> must be skipped

    local got
    got="$(env -i PATH="$PATH" WORKFLOW_OPT_LIBRARIAN="$TEST_DIR/no-opt-librarian" HOME="$home" \
        CLAUDE_PLUGIN_ROOT="$root" \
        WORKFLOW_DEV_MOUNT="$TEST_DIR/no-dev-mount" bash "$SCRIPT")"
    assert_equals "$base/0.3.0/scripts" "$got" \
        "distrusted plugin-root is skipped for the trusted installed cache"
    teardown
}

# ---------------------------------------------------------------------------
# 4f. Cache loop applies the trust gate: the newest version dir being
#     group/world-writable is skipped for the next-highest TRUSTED version
#     (parallels 4b's config.sh skip, but for the ownership/permission check).
# ---------------------------------------------------------------------------
test_installed_cache_skips_untrusted_version() {
    setup
    local home="$TEST_DIR/home-uc"
    local base="$home/.claude/plugins/cache/librarian/workflow"
    make_scripts_dir "$base/0.10.0/scripts"   # highest...
    command chmod 0777 "$base/0.10.0/scripts" # ...but world-writable -> skip
    make_scripts_dir "$base/0.2.0/scripts"    # next-highest, trusted

    local got
    got="$(env -i PATH="$PATH" WORKFLOW_OPT_LIBRARIAN="$TEST_DIR/no-opt-librarian" HOME="$home" WORKFLOW_DEV_MOUNT="$TEST_DIR/no-dev-mount" bash "$SCRIPT")"
    assert_equals "$base/0.2.0/scripts" "$got" \
        "an untrusted (writable) version dir is skipped for the next trusted one"
    teardown
}

# ---------------------------------------------------------------------------
# 4g. Dev-mount fallback is trust-gated too: a group/world-writable dev mount
#     (the shared multi-tenant case from finding #3) is refused.
# ---------------------------------------------------------------------------
test_untrusted_dev_mount_refused() {
    setup
    local d="$TEST_DIR/ww-devmount"
    make_scripts_dir "$d"
    command chmod 0775 "$d" # group-writable shared mount -> distrusted

    local rc=0
    env -i PATH="$PATH" WORKFLOW_OPT_LIBRARIAN="$TEST_DIR/no-opt-librarian" HOME="$TEST_DIR/empty-home" WORKFLOW_DEV_MOUNT="$d" \
        bash "$SCRIPT" >/dev/null 2>&1 || rc=$?
    assert_not_equals "0" "$rc" "group-writable dev mount is refused"
    teardown
}

# ---------------------------------------------------------------------------
# 4h. The pinned container install (/opt/librarian, #608) is a candidate that
#     ranks below CLAUDE_PLUGIN_ROOT and above the installed cache (#1020).
# ---------------------------------------------------------------------------
test_opt_librarian_resolves() {
    setup
    local opt="$TEST_DIR/opt-librarian/scripts"
    make_scripts_dir "$opt"

    local got
    got="$(run_resolver "WORKFLOW_OPT_LIBRARIAN=$opt")"
    assert_equals "$opt" "$got" "/opt/librarian candidate is resolved when nothing ranks above it"
    teardown
}

test_opt_librarian_ranks_between_plugin_root_and_cache() {
    setup
    local opt="$TEST_DIR/opt-librarian/scripts"
    make_scripts_dir "$opt"
    local home="$TEST_DIR/home-rank"
    make_scripts_dir "$home/.claude/plugins/cache/librarian/workflow/9.9.9/scripts"
    local root="$TEST_DIR/plugin-rank"
    make_scripts_dir "$root/scripts"

    local got
    got="$(run_resolver "HOME=$home" "WORKFLOW_OPT_LIBRARIAN=$opt")"
    assert_equals "$opt" "$got" "/opt/librarian beats the installed cache"

    got="$(run_resolver "HOME=$home" "WORKFLOW_OPT_LIBRARIAN=$opt" "CLAUDE_PLUGIN_ROOT=$root")"
    assert_equals "$root/scripts" "$got" "CLAUDE_PLUGIN_ROOT beats /opt/librarian"
    teardown
}

# A distrusted /opt/librarian (the exact pre-#1020 shape: a group-writable baked
# tree) is skipped, and a trusted installed cache further down still wins.
test_distrusted_opt_librarian_falls_through_to_cache() {
    setup
    local opt="$TEST_DIR/opt-librarian-gw/scripts"
    make_scripts_dir "$opt"
    command chmod 0775 "$opt" # group-writable -> distrusted
    local home="$TEST_DIR/home-optft"
    make_scripts_dir "$home/.claude/plugins/cache/librarian/workflow/1.0.0/scripts"

    local got err
    got="$(run_resolver "HOME=$home" "WORKFLOW_OPT_LIBRARIAN=$opt" 2>/dev/null)"
    assert_equals "$home/.claude/plugins/cache/librarian/workflow/1.0.0/scripts" "$got" \
        "a group-writable /opt/librarian is skipped for the trusted cache"
    err="$(run_resolver "HOME=$home" "WORKFLOW_OPT_LIBRARIAN=$opt" 2>&1 >/dev/null)"
    assert_contains "$err" "refusing $opt" "stderr names the refused /opt/librarian dir"
    teardown
}

# The shipped default candidate path must be where the build actually extracts
# librarian. Every other test overrides WORKFLOW_OPT_LIBRARIAN, so this one runs
# the resolver with it UNSET and reads the path it really probed, then ties it
# to LIBRARIAN_DIR as claude-code-setup.sh extracts it.
test_opt_librarian_default_matches_build_install() {
    setup
    local repo_root librarian_dir err
    repo_root="$(cd "$(dirname "$SCRIPT")/.." && pwd)"
    librarian_dir="$(command sed -n 's/^LIBRARIAN_DIR="\(.*\)"$/\1/p' \
        "$repo_root/lib/features/claude-code-setup.sh")"
    assert_not_empty "$librarian_dir" "claude-code-setup.sh defines LIBRARIAN_DIR"

    local out rc=0
    out="$(env -i PATH="$PATH" HOME="$TEST_DIR/empty-home" \
        WORKFLOW_DEV_MOUNT="$TEST_DIR/no-dev-mount" \
        WORKFLOW_SCRIPTS_DIR="$TEST_DIR/no-override" \
        bash "$SCRIPT" 2>"$TEST_DIR/stderr")" || rc=$?
    err="$(command cat "$TEST_DIR/stderr")"
    # Every other source is neutralized, so the default candidate is the only
    # thing that can resolve. Either branch exposes the path it probed: on a
    # machine where the real install is trusted (a fixed image) it is the
    # resolved stdout; elsewhere it is named in the "Looked in" guidance.
    if [ "$rc" -eq 0 ]; then
        # The resolver prints the PHYSICAL path (#1907); compare physically so
        # an image whose /opt is a symlink to another volume still matches.
        assert_equals "$(cd -P -- "$librarian_dir/plugins/workflow/scripts" && pwd -P)" "$out" \
            "the resolved default /opt/librarian candidate is the build's extracted scripts dir"
    else
        assert_contains "$err" "\$CLAUDE_PLUGIN_ROOT/scripts, $librarian_dir/plugins/workflow/scripts," \
            "the default /opt/librarian candidate is the build's extracted scripts dir"
    fi
    teardown
}

# 4i. Ownership half of the trust rule (#1020) — the root-gated fixtures, the
#     guarded_privileged_rm cleanup fence, and their tests live in a sourced
#     fragment (#1913). Their run_test lines stay in the ordered list below.
# shellcheck source=tests/lib/workflow-scripts-dir-ownership.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../lib/workflow-scripts-dir-ownership.sh"

# ---------------------------------------------------------------------------
# 4j. The trust gate covers entries INSIDE the dir (#1026): a trusted 0755 dir
#     holding a group/world-writable config.sh or sibling script is refused with
#     a visible warning — the justfile would exec that writable file.
# ---------------------------------------------------------------------------
test_writable_config_refused() {
    setup
    local d="$TEST_DIR/writable-config" mode rc err
    make_scripts_dir "$d"
    for mode in 0666 0664; do
        command chmod "$mode" "$d/config.sh"
        rc=0
        run_resolver "WORKFLOW_SCRIPTS_DIR=$d" >/dev/null 2>&1 || rc=$?
        assert_not_equals "0" "$rc" "0755 dir with a $mode config.sh is refused"
        err="$(run_resolver "WORKFLOW_SCRIPTS_DIR=$d" 2>&1 >/dev/null || true)"
        assert_contains "$err" "refusing $d" "stderr names the dir refused for its $mode config.sh"
    done
    teardown
}

test_writable_sibling_script_refused() {
    setup
    local d="$TEST_DIR/writable-sibling" rc=0 err
    make_scripts_dir "$d"
    command touch "$d/golem-status.sh"
    command chmod 0775 "$d/golem-status.sh" # group-writable exec'd sibling
    run_resolver "WORKFLOW_SCRIPTS_DIR=$d" >/dev/null 2>&1 || rc=$?
    assert_not_equals "0" "$rc" "0755 dir with a 0775 sibling script is refused"
    err="$(run_resolver "WORKFLOW_SCRIPTS_DIR=$d" 2>&1 >/dev/null || true)"
    assert_contains "$err" "refusing $d" "stderr names the dir refused for its writable sibling"
    teardown
}

# A symlink inode is always 0777 on Linux, so the gate must judge the TARGET.
# Since #1045 every allowed target is in-tree, so the writable file is also
# reached directly by the entry scan; the refused half pins the user-visible
# outcome (a link to a writable file never wins). The SAFE half is what
# discriminates `find -L`: without it the 0777 link inode itself would be
# refused, so dropping -L fails this test.
test_symlink_to_writable_target_refused() {
    setup
    local d="$TEST_DIR/symlinked" rc=0 err
    command mkdir -p "$d/lib"
    command chmod 0755 "$d" "$d/lib"
    command touch "$d/lib/real-config.sh"
    command chmod 0666 "$d/lib/real-config.sh"
    command ln -s lib/real-config.sh "$d/config.sh"
    run_resolver "WORKFLOW_SCRIPTS_DIR=$d" >/dev/null 2>&1 || rc=$?
    assert_not_equals "0" "$rc" "config.sh symlinked to a writable file is refused"
    err="$(run_resolver "WORKFLOW_SCRIPTS_DIR=$d" 2>&1 >/dev/null || true)"
    assert_contains "$err" "refusing $d" "stderr names the dir refused for its symlinked writable config.sh"

    # ...while the same link to a SAFE (0644, ours) target leaves the dir
    # trusted — judging the target must not mean refusing every symlink.
    command chmod 0644 "$d/lib/real-config.sh"
    local got
    got="$(run_resolver "WORKFLOW_SCRIPTS_DIR=$d")"
    assert_equals "$d" "$got" "config.sh symlinked to a safe in-tree file is still trusted"
    teardown
}

# #1045: a symlink judged only by its target's owner/mode leaves the target's
# PARENT dirs unvetted. Our own 0644 file inside a world-writable dir passes the
# mode check, yet any principal can delete and re-plant it — so a link that
# leaves the candidate at ANY hop is refused, whatever its target's mode.
test_symlink_escaping_dir_refused() {
    setup
    local d="$TEST_DIR/escaping" shared="$TEST_DIR/shared-tmp" rc
    make_scripts_dir "$d"
    command mkdir -p "$shared"
    command chmod 1777 "$shared"
    command touch "$shared/golem-status.sh"
    command chmod 0644 "$shared/golem-status.sh"
    command ln -s "$shared/golem-status.sh" "$d/golem-status.sh"
    rc=0
    run_resolver "WORKFLOW_SCRIPTS_DIR=$d" >/dev/null 2>&1 || rc=$?
    assert_not_equals "0" "$rc" "a link to a 0644 file in a world-writable dir is refused"
    assert_refusing "$d" "link into a world-writable dir"

    # Containment, not mode: an out-of-tree target in a SAFE dir is refused too,
    # and so is a relative link that climbs out via `..`.
    command chmod 0755 "$shared"
    rc=0
    run_resolver "WORKFLOW_SCRIPTS_DIR=$d" >/dev/null 2>&1 || rc=$?
    assert_not_equals "0" "$rc" "a link to a file outside the dir is refused even in a 0755 dir"
    assert_refusing "$d" "out-of-tree absolute link"

    command rm -f "$d/golem-status.sh"
    command ln -s ../shared-tmp/golem-status.sh "$d/golem-status.sh"
    rc=0
    run_resolver "WORKFLOW_SCRIPTS_DIR=$d" >/dev/null 2>&1 || rc=$?
    assert_not_equals "0" "$rc" "a relative link climbing out via .. is refused"
    assert_refusing "$d" "out-of-tree relative link"

    # A link to an out-of-tree DIRECTORY is refused as well.
    command rm -f "$d/golem-status.sh"
    command ln -s "$shared" "$d/lib"
    rc=0
    run_resolver "WORKFLOW_SCRIPTS_DIR=$d" >/dev/null 2>&1 || rc=$?
    assert_not_equals "0" "$rc" "a link to an out-of-tree directory is refused"
    assert_refusing "$d" "out-of-tree directory link"

    # Containment is checked at EVERY hop, not just where the chain lands: a
    # chain that leaves through a swappable link in a world-writable dir and
    # comes back in-tree is refused...
    command rm -f "$d/lib"
    command chmod 0777 "$shared"
    command touch "$d/real.sh"
    command chmod 0644 "$d/real.sh"
    command ln -s "$d/real.sh" "$shared/hop"
    command ln -s "$shared/hop" "$d/golem-status.sh"
    rc=0
    run_resolver "WORKFLOW_SCRIPTS_DIR=$d" >/dev/null 2>&1 || rc=$?
    assert_not_equals "0" "$rc" "a chain through an out-of-tree hop that lands in-tree is refused"
    assert_refusing "$d" "chain through an out-of-tree hop"

    # ...as is a target that detours through an out-of-tree dir link and `..`s
    # back in (repointing that dir link changes where `..` lands)...
    command rm -f "$d/golem-status.sh"
    command mkdir -p "$d/sub"
    command chmod 0755 "$d/sub"
    command ln -s "$d/sub" "$shared/evil"
    command ln -s "$shared/evil/../real.sh" "$d/golem-status.sh"
    rc=0
    run_resolver "WORKFLOW_SCRIPTS_DIR=$d" >/dev/null 2>&1 || rc=$?
    assert_not_equals "0" "$rc" "a target detouring out through a dir link and back via .. is refused"
    assert_refusing "$d" "out-and-back .. detour"

    # ...and an in-tree `..` link, deliberately: the rule is lexical (relative,
    # no `..`) so that it holds hop by hop without resolving anything.
    command rm -f "$d/golem-status.sh"
    command ln -s ../real.sh "$d/sub/up.sh"
    rc=0
    run_resolver "WORKFLOW_SCRIPTS_DIR=$d" >/dev/null 2>&1 || rc=$?
    assert_not_equals "0" "$rc" "an in-tree link spelled with .. is refused"
    assert_refusing "$d" "in-tree .. link"

    # A RELATIVE link whose `..` is not leading is refused too — each `..` arm
    # of the lexical rule is pinned on its own: inner (`sub/../../x`, a real
    # escape) and trailing (`sub/deeper/..`, in-tree and loop-free, so nothing
    # but the trailing-`..` arm can refuse it).
    command rm -f "$d/sub/up.sh"
    command mkdir -p "$d/sub/deeper"
    command chmod 0755 "$d/sub/deeper"
    command ln -s sub/../../shared-tmp/golem-status.sh "$d/golem-status.sh"
    rc=0
    run_resolver "WORKFLOW_SCRIPTS_DIR=$d" >/dev/null 2>&1 || rc=$?
    assert_not_equals "0" "$rc" "a relative link escaping via an inner .. is refused"
    assert_refusing "$d" "inner .. escape"
    command rm -f "$d/golem-status.sh"
    command ln -s sub/deeper/.. "$d/up"
    rc=0
    run_resolver "WORKFLOW_SCRIPTS_DIR=$d" >/dev/null 2>&1 || rc=$?
    assert_not_equals "0" "$rc" "a link whose text ends in .. is refused"
    assert_refusing "$d" "trailing .. link"
    command rm -f "$d/up"

    # The scan reaches the deepest level examined (3): an escaping link there is
    # refused too.
    command ln -s "$shared/hop" "$d/sub/deeper/escape.sh"
    rc=0
    run_resolver "WORKFLOW_SCRIPTS_DIR=$d" >/dev/null 2>&1 || rc=$?
    assert_not_equals "0" "$rc" "an escaping link at depth 3 is refused"
    assert_refusing "$d" "escaping link at depth 3"

    # A link loop fails closed rather than hanging or passing. Both links pass
    # the lexical rule (relative, no `..`), and symlinks_contained never
    # resolves a link so it cannot spin — the refusal comes from the `find -L`
    # entry scan erroring on the loop.
    command rm -rf "$d/sub"
    command ln -s loop-b.sh "$d/loop-a.sh"
    command ln -s loop-a.sh "$d/loop-b.sh"
    rc=0
    run_resolver "WORKFLOW_SCRIPTS_DIR=$d" >/dev/null 2>&1 || rc=$?
    assert_not_equals "0" "$rc" "a symlink loop fails closed"
    assert_refusing "$d" "symlink loop"

    # Guard against over-refusal: with the escaping links gone, the same dir —
    # holding a chained in-tree link (a -> b -> real file) — is trusted.
    command rm -f "$d/loop-a.sh" "$d/loop-b.sh"
    command ln -s real.sh "$d/b.sh"
    command ln -s ./b.sh "$d/a.sh"
    local got
    got="$(run_resolver "WORKFLOW_SCRIPTS_DIR=$d")"
    assert_equals "$d" "$got" "a dir holding only in-tree (chained) links is trusted"
    teardown
}

# An inherited CDPATH must not redirect the containment check's `cd`: with a
# relative candidate and a CDPATH entry holding a same-named dir, a bare `cd`
# would land elsewhere and echo it, corrupting the root and refusing a trusted
# dir. (run_resolver's `env -i` would hide this, so CDPATH is passed in.)
test_cdpath_does_not_redirect_containment() {
    setup
    local work="$TEST_DIR/work" got
    make_scripts_dir "$work/rel"
    command touch "$work/rel/real.sh"
    command chmod 0644 "$work/rel/real.sh"
    command ln -s real.sh "$work/rel/link.sh"
    command mkdir -p "$TEST_DIR/cdpath/rel"
    got="$(cd "$work" && run_resolver "CDPATH=$TEST_DIR/cdpath" "WORKFLOW_SCRIPTS_DIR=rel")"
    assert_equals "$work/rel" "$got" "a relative candidate is judged in place despite an inherited CDPATH (and printed physically)"
    teardown
}

# A newline in an entry name refuses the dir outright: the link list is
# newline-delimited, and `$(...)` strips a TRAILING newline, so an escaping
# `n<NL>` listed after a valid sibling `n` would otherwise read as `n` and go
# unexamined (order-dependent — so the name is refused, not the split detected).
test_newline_in_entry_name_refused() {
    setup
    local d="$TEST_DIR/newline" rc=0 nl=$'\n'
    make_scripts_dir "$d"
    command touch "$d/real.sh"
    command chmod 0644 "$d/real.sh"
    # The escaping target must EXIST: a dangling link is already refused by the
    # pre-existing `find -L` scan, which would make this pass for the wrong reason.
    command touch "$TEST_DIR/outside.sh"
    command chmod 0644 "$TEST_DIR/outside.sh"
    command ln -s real.sh "$d/n"
    command ln -s "$TEST_DIR/outside.sh" "$d/n${nl}"
    run_resolver "WORKFLOW_SCRIPTS_DIR=$d" >/dev/null 2>&1 || rc=$?
    assert_not_equals "0" "$rc" "a link whose name ends in a newline refuses the dir"
    assert_refusing "$d" "newline-named link"

    # The link case above is order-dependent without the name guard (it only
    # fails open when listed last), so pin the guard deterministically: a plain
    # FILE with a newline in its name is invisible to `-type l` and safe by
    # mode, so nothing but the name guard refuses it.
    command rm -f "$d/n" "$d/n${nl}"
    command touch "$d/notes${nl}"
    command chmod 0644 "$d/notes${nl}"
    rc=0
    run_resolver "WORKFLOW_SCRIPTS_DIR=$d" >/dev/null 2>&1 || rc=$?
    assert_not_equals "0" "$rc" "any entry whose name holds a newline refuses the dir"
    assert_refusing "$d" "newline in an entry name"
    teardown
}

# A candidate reached through a symlink is resolved to its PHYSICAL path before
# any check (#1907): find does not descend a symlinked starting point without
# -L/-H, so scanning the unresolved path would list no links and fail open.
# Both spellings (bare link, trailing slash) are judged — and printed — as the
# physical dir, so the escaping link inside must be what refuses them.
test_symlinked_candidate_escaping_link_refused() {
    setup
    local real="$TEST_DIR/real-cand" link="$TEST_DIR/link-cand" rc got cand
    make_scripts_dir "$real"
    command ln -s "$real" "$link"
    command touch "$real/real.sh"
    command chmod 0644 "$real/real.sh"
    command ln -s real.sh "$real/ok.sh"
    for cand in "$link" "$link/"; do
        got="$(run_resolver "WORKFLOW_SCRIPTS_DIR=$cand")"
        assert_equals "$real" "$got" "a symlinked candidate ($cand) holding only in-tree links is trusted and printed physically"
    done

    command ln -s "$TEST_DIR/outside.sh" "$real/golem-status.sh"
    command touch "$TEST_DIR/outside.sh"
    command chmod 0644 "$TEST_DIR/outside.sh"
    for cand in "$link" "$link/"; do
        rc=0
        run_resolver "WORKFLOW_SCRIPTS_DIR=$cand" >/dev/null 2>&1 || rc=$?
        assert_not_equals "0" "$rc" "a symlinked candidate ($cand) holding an escaping link is refused"
        assert_refusing "$cand" "escaping link behind a symlinked candidate"
    done
    teardown
}

# #1907: a symlinked ANCESTOR of the candidate is never vetted, so the resolver
# must print the PHYSICAL path it vetted, not the spelling through the link. A
# link in a world-writable dir can be repointed by anyone after the gate passes;
# with the physical path printed, that repoint cannot change what gets exec'd.
# Every resolution source goes through the same accept(), so each is driven
# through the symlinked ancestor here.
test_symlinked_ancestor_resolves_to_physical_path() {
    setup
    local shared="$TEST_DIR/shared" real="$TEST_DIR/real-root" evil="$TEST_DIR/evil-root" got err
    local via="$TEST_DIR/shared/plugin/scripts" cache="$TEST_DIR/home/.claude/plugins/cache/librarian/workflow"
    command mkdir -p "$shared" "$cache"
    command chmod 0777 "$shared"
    make_scripts_dir "$real/plugin/scripts"
    command ln -s "$real/plugin" "$shared/plugin"
    command ln -s "$shared/plugin" "$cache/1.0.0"

    got="$(run_resolver "WORKFLOW_SCRIPTS_DIR=$via")"
    assert_equals "$real/plugin/scripts" "$got" "override through a symlinked ancestor prints the physical path"
    got="$(run_resolver "CLAUDE_PLUGIN_ROOT=$shared/plugin")"
    assert_equals "$real/plugin/scripts" "$got" "CLAUDE_PLUGIN_ROOT through a symlinked ancestor prints the physical path"
    got="$(run_resolver "WORKFLOW_OPT_LIBRARIAN=$via")"
    assert_equals "$real/plugin/scripts" "$got" "opt-librarian through a symlinked ancestor prints the physical path"
    got="$(run_resolver "HOME=$TEST_DIR/home")"
    assert_equals "$real/plugin/scripts" "$got" "a cache version through a symlinked ancestor prints the physical path"
    got="$(run_resolver "WORKFLOW_DEV_MOUNT=$via")"
    assert_equals "$real/plugin/scripts" "$got" "dev mount through a symlinked ancestor prints the physical path"
    assert_not_contains "$got" "$shared" "the printed path does not route through the repointable link"

    # After the gate, an attacker repoints the shared link at their own tree.
    # The repoint must really take effect on the link spelling (else the next
    # assertion proves nothing), while the printed path, which names no link,
    # keeps naming the vetted tree.
    make_scripts_dir "$evil/plugin/scripts"
    command ln -sfn "$evil/plugin" "$shared/plugin"
    assert_equals "$evil/plugin/scripts" "$(cd -P -- "$via" && pwd -P)" "the repoint redirects the link spelling to the attacker's tree"
    assert_equals "$real/plugin/scripts" "$(cd -P -- "$got" && pwd -P)" "the printed path still names the vetted tree after the repoint"
    # A fresh resolution judges (and prints) the tree the link now names.
    got="$(run_resolver "WORKFLOW_SCRIPTS_DIR=$via")"
    assert_equals "$evil/plugin/scripts" "$got" "a fresh resolution judges the repointed tree, not a stale one"

    # A refusal of a symlinked spelling names both the spelling and the
    # physical dir actually judged, so the operator can see where it looked.
    command chmod 0666 "$evil/plugin/scripts/config.sh"
    err="$(run_resolver "WORKFLOW_SCRIPTS_DIR=$via" 2>&1 >/dev/null || true)"
    assert_contains "$err" "refusing $via (physically $evil/plugin/scripts)" "stderr names the physical dir judged for a symlinked candidate"
    teardown
}

# #1907: the printed path is consumed through `$(...)`, which would mangle a
# newline in it (and strip a trailing one outright), so a candidate whose
# physical path holds a newline is refused. The trailing-newline case has a
# trusted same-named sibling WITHOUT the newline: were the newline lost while
# resolving (no sentinel), the resolver would silently judge and print that
# different dir instead of refusing the candidate it was given.
test_newline_in_candidate_path_refused() {
    setup
    local nl=$'\n' rc=0 mid tail err
    mid="$TEST_DIR/a${nl}b/scripts"
    make_scripts_dir "$mid"
    err="$(run_resolver "WORKFLOW_SCRIPTS_DIR=$mid" 2>&1 >/dev/null)" || rc=$?
    assert_not_equals "0" "$rc" "a candidate whose path holds a newline is refused"
    # The refusal names the real reason, on one line (the path is %q-quoted).
    assert_contains "$err" "physical path contains a newline" "stderr names the newline as the reason for refusal"
    # Only the refusal line (the first; %q keeps it whole) — the generic
    # not-found guidance after it legitimately mentions ownership/mode.
    assert_not_contains "${err%%"${nl}"*}" "group/world-writable" "the newline refusal does not cite an unrelated ownership/mode reason"

    tail="$TEST_DIR/t/scripts${nl}"
    make_scripts_dir "$tail"
    make_scripts_dir "$TEST_DIR/t/scripts"
    rc=0
    err="$(run_resolver "WORKFLOW_SCRIPTS_DIR=$tail" 2>&1 >/dev/null)" || rc=$?
    assert_not_equals "0" "$rc" "a candidate whose path ENDS in a newline is refused, not swapped for its sibling"
    assert_contains "$err" "physical path contains a newline" "the trailing-newline candidate is refused for its newline"
    teardown
}

# #1907: a candidate that cannot be resolved physically (`cd -P` fails, here on
# a non-searchable ancestor) is skipped and resolution falls through to the
# next source, rather than being judged or printed by its unresolved spelling.
test_unresolvable_candidate_falls_through() {
    setup
    local locked="$TEST_DIR/locked" dev="$TEST_DIR/dev/scripts" got
    make_scripts_dir "$locked/inner/scripts"
    make_scripts_dir "$dev"
    command chmod 0000 "$locked"
    # Root bypasses the search bit, so the ancestor would not block cd -P.
    if (cd -P -- "$locked/inner/scripts") 2>/dev/null; then
        command chmod 0755 "$locked"
        skip_test "cd -P is not blocked by a mode-0000 ancestor here (running as root?)"
        teardown
        return
    fi
    got="$(run_resolver "WORKFLOW_SCRIPTS_DIR=$locked/inner/scripts" "WORKFLOW_DEV_MOUNT=$dev")"
    command chmod 0755 "$locked"
    assert_equals "$dev" "$got" "an unresolvable candidate is skipped in favour of the next trusted source"
    teardown
}

# A dangling link can't be judged by its target, so `find -L` reports the link
# inode itself (0777) and the dir is refused: the gate fails closed. The link is
# relative so the #1045 containment rule passes it — only the -L scan refuses.
test_dangling_symlink_refused() {
    setup
    local d="$TEST_DIR/dangling" rc=0
    make_scripts_dir "$d"
    command ln -s does-not-exist "$d/golem-status.sh"
    run_resolver "WORKFLOW_SCRIPTS_DIR=$d" >/dev/null 2>&1 || rc=$?
    assert_not_equals "0" "$rc" "a dangling symlink inside the dir fails closed"
    assert_refusing "$d" "dangling symlink"
    teardown
}

# The entry scan is recursive, not depth-1 only: a writable file inside a
# subdirectory (depth 2) or a group-writable subdirectory refuses the dir.
test_nested_writable_entry_refused() {
    setup
    local d="$TEST_DIR/nested" rc
    make_scripts_dir "$d"
    command mkdir -p "$d/lib"
    command chmod 0755 "$d/lib"
    command touch "$d/lib/helper.sh"
    command chmod 0666 "$d/lib/helper.sh"
    rc=0
    run_resolver "WORKFLOW_SCRIPTS_DIR=$d" >/dev/null 2>&1 || rc=$?
    assert_not_equals "0" "$rc" "a 0666 file in a subdirectory is refused"
    assert_refusing "$d" "0666 nested file"

    command chmod 0644 "$d/lib/helper.sh"
    command chmod 0775 "$d/lib"
    rc=0
    run_resolver "WORKFLOW_SCRIPTS_DIR=$d" >/dev/null 2>&1 || rc=$?
    assert_not_equals "0" "$rc" "a group-writable subdirectory is refused"
    assert_refusing "$d" "group-writable subdirectory"
    teardown
}

# The scan depth is pinned: a writable file at depth 3 (the deepest level
# examined) is refused, and ANY entry at depth 4 refuses the dir even when it is
# safe — the scan never examined it, so it cannot be vouched for.
test_scan_depth_boundary() {
    setup
    local d="$TEST_DIR/deep" rc
    make_scripts_dir "$d"
    command mkdir -p "$d/a/b"
    command chmod 0755 "$d/a" "$d/a/b"
    command touch "$d/a/b/at-depth-3.sh"
    command chmod 0666 "$d/a/b/at-depth-3.sh"
    rc=0
    run_resolver "WORKFLOW_SCRIPTS_DIR=$d" >/dev/null 2>&1 || rc=$?
    assert_not_equals "0" "$rc" "a 0666 file at depth 3 is refused"
    assert_refusing "$d" "0666 file at depth 3"

    command chmod 0644 "$d/a/b/at-depth-3.sh"
    local got
    got="$(run_resolver "WORKFLOW_SCRIPTS_DIR=$d")"
    assert_equals "$d" "$got" "a safe tree exactly 3 levels deep is trusted"

    command mkdir -p "$d/a/b/c"
    command chmod 0755 "$d/a/b/c"
    command touch "$d/a/b/c/at-depth-4.sh"
    command chmod 0644 "$d/a/b/c/at-depth-4.sh"
    rc=0
    run_resolver "WORKFLOW_SCRIPTS_DIR=$d" >/dev/null 2>&1 || rc=$?
    assert_not_equals "0" "$rc" "an entry beyond the scan depth fails closed"
    assert_refusing "$d" "entry beyond the scan depth"
    teardown
}

# A find error fails CLOSED: a 0000 subdir hides a 0666 file from the scan, and
# find exits non-zero — that unexamined entry must not be trusted by default.
# (Root reads through 0000, so the fixture cannot hide anything there.)
test_unreadable_subdir_refused() {
    setup
    if [ "$(/usr/bin/id -u)" = "0" ]; then
        skip_test "running as root: a 0000 subdir is still readable, nothing is hidden"
        teardown
        return 0
    fi
    local d="$TEST_DIR/unreadable" rc=0
    make_scripts_dir "$d"
    command mkdir -p "$d/sub"
    command touch "$d/sub/hidden.sh"
    command chmod 0666 "$d/sub/hidden.sh"
    command chmod 0000 "$d/sub"
    run_resolver "WORKFLOW_SCRIPTS_DIR=$d" >/dev/null 2>&1 || rc=$?
    assert_not_equals "0" "$rc" "a subdir the scan cannot read fails closed"
    assert_refusing "$d" "unreadable subdirectory"
    command chmod 0755 "$d/sub" # let teardown's rm -rf descend

    # The depth-4 probe fails closed on its own: a 0000 dir AT depth 3 is listed
    # (and clean) for the depth-1..3 scan, which never reads it — only the
    # depth-4 probe must descend into it, so only its error status can refuse.
    local deep="$TEST_DIR/unreadable-deep"
    make_scripts_dir "$deep"
    command mkdir -p "$deep/a/b/locked"
    command chmod 0755 "$deep/a" "$deep/a/b"
    command touch "$deep/a/b/locked/hidden.sh"
    command chmod 0000 "$deep/a/b/locked"
    rc=0
    run_resolver "WORKFLOW_SCRIPTS_DIR=$deep" >/dev/null 2>&1 || rc=$?
    assert_not_equals "0" "$rc" "an unreadable dir at the scan boundary fails closed"
    assert_refusing "$deep" "unreadable dir at the scan boundary"
    command chmod 0755 "$deep/a/b/locked"
    teardown
}

# Writable entry ⇒ fall through, not hard-fail: a plugin root whose config.sh is
# world-writable is skipped and a trusted installed-cache dir still wins.
test_writable_entry_falls_through_to_trusted() {
    setup
    local home="$TEST_DIR/home-we"
    local base="$home/.claude/plugins/cache/librarian/workflow"
    make_scripts_dir "$base/0.4.0/scripts" # trusted

    local root="$TEST_DIR/plugin-we"
    make_scripts_dir "$root/scripts"
    command chmod 0666 "$root/scripts/config.sh" # dir is 0755, entry is not

    local got
    got="$(env -i PATH="$PATH" WORKFLOW_OPT_LIBRARIAN="$TEST_DIR/no-opt-librarian" HOME="$home" \
        CLAUDE_PLUGIN_ROOT="$root" \
        WORKFLOW_DEV_MOUNT="$TEST_DIR/no-dev-mount" bash "$SCRIPT")"
    assert_equals "$base/0.4.0/scripts" "$got" \
        "plugin-root with a writable config.sh is skipped for the trusted cache"
    teardown
}

# Guard against over-refusal: safe entries (0644 config, 0755 scripts, a 0755
# subdir with a 0644 file) leave a trusted dir trusted.
test_trusted_dir_with_safe_entries_accepted() {
    setup
    local d="$TEST_DIR/safe-entries" got
    make_scripts_dir "$d"
    command touch "$d/golem-status.sh"
    command chmod 0755 "$d/golem-status.sh"
    command mkdir -p "$d/lib"
    command chmod 0755 "$d/lib"
    command touch "$d/lib/helper.sh"
    command chmod 0644 "$d/lib/helper.sh"
    got="$(run_resolver "WORKFLOW_SCRIPTS_DIR=$d")"
    assert_equals "$d" "$got" "a 0755 dir with only safe entries is still trusted"
    teardown
}

# ---------------------------------------------------------------------------
# 5. Nothing resolvable: exit non-zero, print nothing on stdout, guidance on
#    stderr.
# ---------------------------------------------------------------------------
test_not_found() {
    setup
    local out rc=0
    out="$(run_resolver 2>/dev/null)" || rc=$?
    assert_not_equals "0" "$rc" "resolver exits non-zero when nothing is found"
    assert_equals "" "$out" "resolver prints nothing on stdout when not found"

    local err
    err="$(run_resolver 2>&1 >/dev/null || true)"
    assert_contains "$err" "could not locate" "stderr carries guidance on failure"
    teardown
}

run_test test_override_wins
run_test test_invalid_override_falls_through
run_test test_plugin_root
run_test test_invalid_plugin_root_falls_through
run_test test_installed_cache_newest_wins
run_test test_installed_cache_skips_invalid_version
run_test test_dev_mount_fallback
run_test test_group_writable_override_refused
run_test test_world_writable_override_refused
run_test test_distrusted_source_falls_through_to_trusted
run_test test_installed_cache_skips_untrusted_version
run_test test_untrusted_dev_mount_refused
run_test test_writable_config_refused
run_test test_writable_sibling_script_refused
run_test test_symlink_to_writable_target_refused
run_test test_symlink_escaping_dir_refused
run_test test_cdpath_does_not_redirect_containment
run_test test_newline_in_entry_name_refused
run_test test_symlinked_candidate_escaping_link_refused
run_test test_symlinked_ancestor_resolves_to_physical_path
run_test test_newline_in_candidate_path_refused
run_test test_unresolvable_candidate_falls_through
run_test test_dangling_symlink_refused
run_test test_nested_writable_entry_refused
run_test test_scan_depth_boundary
run_test test_unreadable_subdir_refused
run_test test_writable_entry_falls_through_to_trusted
run_test test_trusted_dir_with_safe_entries_accepted
run_test test_opt_librarian_resolves
run_test test_opt_librarian_ranks_between_plugin_root_and_cache
run_test test_distrusted_opt_librarian_falls_through_to_cache
run_test test_opt_librarian_default_matches_build_install
run_test test_root_owned_dir_accepted
run_test test_root_owned_writable_refused
run_test test_other_user_owned_dir_refused
run_test test_other_user_owned_entry_refused
run_test test_other_user_owned_nested_entries_refused
run_test test_guarded_privileged_rm_refuses_outside_scratch
run_test test_not_found

generate_report
