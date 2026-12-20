#!/usr/bin/env bash
# Root-gated ownership tests for tests/unit/bin/workflow-scripts-dir.sh (#1020),
# split out of that suite (#1913). Every test here shares one precondition —
# root or passwordless sudo, plus a `nobody` account — and one cleanup fence
# (guarded_privileged_rm).
#
# Sourced only — it lives outside tests/unit/ so the unit runner does not
# execute it as a suite. The parent sources tests/framework.sh first and owns
# setup/teardown/make_scripts_dir/run_resolver/assert_refusing and the ordered
# run_test list; the tests defined here are registered there.

# ---------------------------------------------------------------------------
# 4i. Ownership half of the trust rule (#1020). These need a fixture owned by
#     ANOTHER uid, which only root can create: they run as root or via
#     passwordless `sudo -n` (GitHub-hosted runners have it, so CI exercises
#     them) and otherwise SKIP visibly — never pass silently.
#
# Root-owned fixtures live under $TEST_SCRATCH_BASE (not the suite's mktemp
# TEST_DIR) so the privileged cleanup can be fenced to the framework's scratch
# tree: guarded_privileged_rm refuses any path that is empty, contains a `..`
# component, or does not sit strictly under $TEST_SCRATCH_BASE (#746).
# ---------------------------------------------------------------------------
as_root=()
have_root() {
    if [ "$(/usr/bin/id -u)" = "0" ]; then
        as_root=()
        return 0
    fi
    if command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
        as_root=(sudo -n)
        return 0
    fi
    return 1
}

guarded_privileged_rm() {
    local path="${1:-}"
    if [ -z "$path" ] || [ -z "${TEST_SCRATCH_BASE:-}" ]; then
        command echo "guarded_privileged_rm: refusing empty path or unset TEST_SCRATCH_BASE" >&2
        return 1
    fi
    case "/$path/" in
        */../*)
            command echo "guarded_privileged_rm: refusing path with '..': $path" >&2
            return 1
            ;;
    esac
    case "$path" in
        "$TEST_SCRATCH_BASE"/?*) ;;
        *)
            command echo "guarded_privileged_rm: refusing $path — not under $TEST_SCRATCH_BASE" >&2
            return 1
            ;;
    esac
    "${as_root[@]}" /usr/bin/rm -rf -- "$path"
}

# Print `uid:gid` of the `nobody` account — a non-root user distinct from the
# invoking one — or return 1 when there is none (callers then skip).
foreign_owner() {
    /usr/bin/id nobody >/dev/null 2>&1 || return 1
    [ "$(/usr/bin/id -u nobody)" != "$(/usr/bin/id -u)" ] || return 1
    command printf '%s:%s\n' "$(/usr/bin/id -u nobody)" "$(/usr/bin/id -g nobody)"
}

# Create a scripts dir under the scratch base owned by $1 with mode $2; prints
# the fixture root (the thing to hand to guarded_privileged_rm).
make_owned_scripts_dir() {
    local owner="$1" mode="$2" fixture
    command mkdir -p "$TEST_SCRATCH_BASE"
    fixture="$(command mktemp -d "$TEST_SCRATCH_BASE/wsd-owned.XXXXXX")"
    command chmod 0755 "$fixture"
    make_scripts_dir "$fixture/scripts"
    "${as_root[@]}" /usr/bin/chown -R "$owner" "$fixture/scripts"
    "${as_root[@]}" /usr/bin/chmod "$mode" "$fixture/scripts"
    command printf '%s\n' "$fixture"
}

test_root_owned_dir_accepted() {
    setup
    # Run as root, the fixture's owner IS the invoking user, so it would be
    # accepted by the owned-by-us clause and never exercise `-user 0`.
    if [ "$(/usr/bin/id -u)" = "0" ]; then
        skip_test "running as root: the root-owner clause is indistinguishable from owned-by-us; needs a non-root user with passwordless sudo"
        teardown
        return 0
    fi
    if ! have_root; then
        skip_test "needs passwordless sudo to create a root-owned fixture"
        teardown
        return 0
    fi
    local fixture got
    fixture="$(make_owned_scripts_dir 0:0 0755)"
    got="$(run_resolver "WORKFLOW_SCRIPTS_DIR=$fixture/scripts")"
    assert_equals "$fixture/scripts" "$got" "a root-owned 0755 scripts dir is trusted"
    guarded_privileged_rm "$fixture"
    teardown
}

test_root_owned_writable_refused() {
    setup
    if ! have_root; then
        skip_test "needs a root runner or passwordless sudo to create a root-owned fixture"
        teardown
        return 0
    fi
    local mode fixture rc err
    # Group-write (0775) and world-write-only (0757): the write half of the rule
    # holds for a root owner on each bit independently.
    for mode in 0775 0757; do
        rc=0
        fixture="$(make_owned_scripts_dir 0:0 "$mode")"
        run_resolver "WORKFLOW_SCRIPTS_DIR=$fixture/scripts" >/dev/null 2>&1 || rc=$?
        assert_not_equals "0" "$rc" "a root-owned $mode dir is still refused"
        err="$(run_resolver "WORKFLOW_SCRIPTS_DIR=$fixture/scripts" 2>&1 >/dev/null || true)"
        assert_contains "$err" "refusing $fixture/scripts" "stderr names the refused root-owned $mode dir"
        guarded_privileged_rm "$fixture"
    done
    teardown
}

test_other_user_owned_dir_refused() {
    setup
    if ! have_root; then
        skip_test "needs a root runner or passwordless sudo to create another user's fixture"
        teardown
        return 0
    fi
    local other
    if ! other="$(foreign_owner)"; then
        skip_test "no 'nobody' account distinct from the invoking user"
        teardown
        return 0
    fi
    local fixture rc=0 err
    fixture="$(make_owned_scripts_dir "$other" 0755)"
    run_resolver "WORKFLOW_SCRIPTS_DIR=$fixture/scripts" >/dev/null 2>&1 || rc=$?
    assert_not_equals "0" "$rc" "a 0755 dir owned by another non-root user is refused"
    err="$(run_resolver "WORKFLOW_SCRIPTS_DIR=$fixture/scripts" 2>&1 >/dev/null || true)"
    assert_contains "$err" "refusing $fixture/scripts" "stderr names the refused other-user dir"
    guarded_privileged_rm "$fixture"
    teardown
}

# Ownership half of the per-entry rule (#1026): a 0644 (not writable) entry
# owned by another non-root user inside our own 0755 dir is refused — that user
# can rewrite the file the justfile is about to exec.
test_other_user_owned_entry_refused() {
    setup
    if ! have_root; then
        skip_test "needs a root runner or passwordless sudo to create another user's entry"
        teardown
        return 0
    fi
    local other
    if ! other="$(foreign_owner)"; then
        skip_test "no 'nobody' account distinct from the invoking user"
        teardown
        return 0
    fi
    local fixture rc=0 err
    command mkdir -p "$TEST_SCRATCH_BASE"
    fixture="$(command mktemp -d "$TEST_SCRATCH_BASE/wsd-entry.XXXXXX")"
    command chmod 0755 "$fixture"
    make_scripts_dir "$fixture/scripts"
    "${as_root[@]}" /usr/bin/chown "$other" "$fixture/scripts/config.sh"
    run_resolver "WORKFLOW_SCRIPTS_DIR=$fixture/scripts" >/dev/null 2>&1 || rc=$?
    assert_not_equals "0" "$rc" "a 0644 entry owned by another non-root user is refused"
    err="$(run_resolver "WORKFLOW_SCRIPTS_DIR=$fixture/scripts" 2>&1 >/dev/null || true)"
    assert_contains "$err" "refusing $fixture/scripts" "stderr names the dir refused for its foreign-owned entry"
    guarded_privileged_rm "$fixture"
    teardown
}

# The owner rule reaches every entry the `find -L` scan does, not just a depth-1
# file (#1049): a foreign-owned nested file, subdirectory, and in-tree symlink
# target are each refused. Every entry stays 0644/0755, so only ownership can
# refuse, and each fixture is first proven trusted so the chown is the sole
# cause.
#
# The symlink case is NOT independent of the nested-file one, and cannot be
# made so: no foreign-owned target can be reachable only through a link. An
# out-of-tree target is refused by the escape check (#1045) whoever owns it,
# an in-tree one within depth 3 is scanned directly, and a deeper one trips the
# depth probe. So it pins only that following an in-tree link never launders a
# foreign-owned target into trust; it does not prove `-L` is in effect.
test_other_user_owned_nested_entries_refused() {
    setup
    if ! have_root; then
        skip_test "needs a root runner or passwordless sudo to create another user's entries"
        teardown
        return 0
    fi
    local other
    if ! other="$(foreign_owner)"; then
        skip_test "no 'nobody' account distinct from the invoking user"
        teardown
        return 0
    fi
    local kind fixture d chown_target got rc err
    for kind in "nested file" "subdirectory" "symlink target"; do
        command mkdir -p "$TEST_SCRATCH_BASE"
        fixture="$(command mktemp -d "$TEST_SCRATCH_BASE/wsd-nested.XXXXXX")"
        command chmod 0755 "$fixture"
        d="$fixture/scripts"
        make_scripts_dir "$d"
        command mkdir -p "$d/lib/inner"
        command chmod 0755 "$d/lib" "$d/lib/inner"
        command touch "$d/lib/helper.sh"
        command chmod 0644 "$d/lib/helper.sh"
        # Every chowned entry sits at depth 2, so a rule that only checked
        # owners at depth 1 would let all three through.
        case "$kind" in
            "nested file") chown_target="$d/lib/helper.sh" ;;
            "subdirectory") chown_target="$d/lib/inner" ;;
            "symlink target")
                # The link is ours; only what it resolves to is foreign-owned.
                command ln -s lib/helper.sh "$d/helper-link.sh"
                chown_target="$d/lib/helper.sh"
                ;;
        esac
        got="$(run_resolver "WORKFLOW_SCRIPTS_DIR=$d")"
        assert_equals "$d" "$got" "the $kind fixture is trusted before the chown"
        # No -R and no -h: the chown touches exactly one entry, never a link.
        "${as_root[@]}" /usr/bin/chown "$other" "$chown_target"
        rc=0
        run_resolver "WORKFLOW_SCRIPTS_DIR=$d" >/dev/null 2>&1 || rc=$?
        assert_not_equals "0" "$rc" "a foreign-owned $kind is refused"
        err="$(run_resolver "WORKFLOW_SCRIPTS_DIR=$d" 2>&1 >/dev/null || true)"
        assert_contains "$err" "refusing $d" "stderr names the dir refused for its foreign-owned $kind"
        guarded_privileged_rm "$fixture"
    done
    teardown
}

# The cleanup fence itself: it must refuse anything outside the scratch tree
# BEFORE invoking rm, so it is exercised with no privilege at all.
test_guarded_privileged_rm_refuses_outside_scratch() {
    setup
    local victim="$TEST_DIR/outside-scratch"
    command mkdir -p "$victim"
    local rc
    for bad in "" "$victim" "$TEST_SCRATCH_BASE" "$TEST_SCRATCH_BASE/../x" "/"; do
        rc=0
        (
            as_root=()
            guarded_privileged_rm "$bad"
        ) 2>/dev/null || rc=$?
        assert_not_equals "0" "$rc" "guarded_privileged_rm refuses '${bad}'"
    done
    if [ -d "$victim" ]; then
        pass_test "out-of-scratch directory survived the refused removal"
    else
        fail_test "guarded_privileged_rm deleted a directory outside the scratch base"
    fi
    teardown
}
