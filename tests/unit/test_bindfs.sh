#!/usr/bin/env bash
# Unit tests for bindfs feature
#
# This test validates that:
# 1. Feature script exists and has correct structure
# 2. Installs bindfs and fuse3 packages
# 3. Configures fuse.conf with user_allow_other
# 4. Entrypoint contains bindfs overlay section
# 5. Dockerfile contains INCLUDE_BINDFS and INCLUDE_DEV_TOOLS trigger

set -euo pipefail

# Source test framework
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../framework.sh"

# Initialize test framework
init_test_framework

# Test suite
test_suite "Bindfs Feature Tests"

# Setup
FEATURE_FILE="$PROJECT_ROOT/lib/features/bindfs.sh"
ENTRYPOINT_FILE="$PROJECT_ROOT/lib/runtime/entrypoint.sh"
BINDFS_RUNTIME_FILE="$PROJECT_ROOT/lib/runtime/lib/setup-bindfs.sh"
DOCKERFILE="$PROJECT_ROOT/Dockerfile"

# Test: Feature script exists and is executable
test_feature_script_exists() {
    assert_file_exists "$FEATURE_FILE"
    assert_executable "$FEATURE_FILE"
}

# Test: Feature script sources correct headers
test_feature_script_headers() {
    assert_file_contains "$FEATURE_FILE" "feature-header-bootstrap.sh" "Sources feature-header-bootstrap.sh"
    assert_file_contains "$FEATURE_FILE" "apt-utils.sh" "Sources apt-utils.sh"
}

# Test: Feature script installs bindfs and fuse3 packages
test_installs_packages() {
    assert_file_contains "$FEATURE_FILE" "apt_install bindfs fuse3" "Installs bindfs and fuse3"
}

# Test: Feature script configures fuse.conf
test_configures_fuse_conf() {
    assert_file_contains "$FEATURE_FILE" "user_allow_other" "Configures user_allow_other in fuse.conf"
    assert_file_contains "$FEATURE_FILE" "/etc/fuse.conf" "References /etc/fuse.conf"
}

# Test: Feature script verifies bindfs installation
test_verifies_installation() {
    assert_file_contains "$FEATURE_FILE" "bindfs --version" "Verifies bindfs version"
    assert_file_contains "$FEATURE_FILE" "fusermount3" "Verifies fusermount3"
}

# Test: Feature script has log_feature_start/end
test_feature_logging() {
    assert_file_contains "$FEATURE_FILE" "log_feature_start" "Has log_feature_start"
    assert_file_contains "$FEATURE_FILE" "log_feature_end" "Has log_feature_end"
    assert_file_contains "$FEATURE_FILE" "log_feature_summary" "Has log_feature_summary"
}

# Test: Feature script creates fuse-cleanup-cron wrapper
test_creates_fuse_cleanup_cron_script() {
    # The cron wrapper is a thin caller: it supplies the cron environment and the
    # reporting voice. The sweep itself — findmnt discovery, the fuser
    # guard, the walk — lives in the shared lib/runtime/fuse-cleanup.sh, which
    # the boot pass also calls (issue #948). Those assertions moved to
    # tests/unit/runtime/fuse-cleanup.sh (and fuse-cleanup-locks.sh) with the code.
    assert_file_contains "$FEATURE_FILE" "/usr/local/bin/fuse-cleanup-cron" "Creates fuse-cleanup-cron wrapper script"
    assert_file_contains "$FEATURE_FILE" "/usr/local/bin/fuse-cleanup" "Delegates to the shared fuse-cleanup GC"
}

# Test: cron leg reports rather than going to a syslog nobody runs (issue #951)
#
# This assertion is INVERTED from what it was. It used to require
# `logger -t fuse-cleanup`, which encoded the defect: these images ship no
# syslog daemon, so logger discards the message and still exits 0. A leg whose
# only output vanishes is indistinguishable from one that never ran — the exact
# silent-failure class #951 closes.
test_cron_wrapper_does_not_use_logger() {
    assert_file_not_contains "$FEATURE_FILE" "logger -t fuse-cleanup" \
        "Cron wrapper does not route output to the absent syslog daemon (issue #951)"
    # Match the redirect ON the cron invocation, not the bare path — the path
    # also appears on the install line below, so a substring check would still
    # pass if the redirect were ever detached from the */10 entry.
    assert_file_contains "$FEATURE_FILE" "fuse-cleanup-cron >> /var/log/fuse-cleanup.log 2>&1" \
        "Cron output is redirected to a real log file (issue #951)"
}

# Test: the missing-GC branch is reported, not silent (issue #951)
test_cron_wrapper_reports_missing_gc() {
    assert_file_contains "$FEATURE_FILE" "missing or not executable - sweep skipped" \
        "Cron wrapper reports a missing shared GC (issue #951)"
    assert_file_not_contains "$FEATURE_FILE" "not cron's problem to report" \
        "The silent-skip rationale is gone (issue #951)"
    # MAILTO="" is why the redirect has to work: with mail suppressed, a failed
    # redirect leaves no trace at all.
    assert_file_contains "$FEATURE_FILE" 'MAILTO=""' \
        "Cron entry suppresses mail (issue #951)"
}

# Functional counterpart: extract the generated wrapper and RUN it with a
# nonexistent GC. The boot leg got functional coverage; this leg had only
# static greps, so nothing proved the emitted heredoc actually executes --
# a syntax error inside it would pass every assert_file_contains above.
test_cron_wrapper_missing_gc_executes() {
    local tmpdir wrapper output rc
    tmpdir=$(mktemp -d)
    wrapper="$tmpdir/fuse-cleanup-cron"

    # Pull the heredoc body out of the feature script, pointed at a GC that
    # does not exist.
    extract_cron_wrapper "$wrapper" /nonexistent/fuse-cleanup

    output=$(bash "$wrapper" 2>&1)
    rc=$?
    command rm -rf "$tmpdir"

    assert_equals "0" "$rc" \
        "Cron wrapper exits 0 when the GC is missing (issue #951)"
    assert_contains "$output" "missing or not executable" \
        "Cron wrapper actually prints the missing-GC report (issue #951)"
}

# ============================================================================
# Testing-seam neutralization in the cron leg (issue #953)
# ============================================================================
# Same boundary as the boot leg, reached by the other caller. The GC's walk is
# not depth-bounded, so FUSE_CLEANUP_ROOTS / FUSE_CLEANUP_FINDMNT /
# FUSE_CLEANUP_FALLBACK_ROOT each name the scope of a recursive `rm -f`; they
# are testing seams and the emitted wrapper unsets them.
#
# Extracts and RUNS the generated wrapper, like the #951 test above, and pins
# the value observed AT THE GC. Grepping the feature script for "unset" would
# pass against an unset placed BEFORE the /etc/container/cron-env source — where
# a value that file sets would survive it — which is the ordering bug most worth
# catching here.

# Write the generated cron wrapper to $1. With $2, the wrapper's pinned GC path
# is rewritten to $2 in that extracted copy — the suite's only way to inject a
# stub GC, since the wrapper no longer reads one from the environment (#968).
#
# The rewrite is verified rather than trusted: if the pinned line were ever
# renamed, a silent sed no-op would leave these tests running the REAL GC (or
# reporting it missing) while still passing for the wrong reason.
extract_cron_wrapper() {
    command sed -n "/^command cat >\/usr\/local\/bin\/fuse-cleanup-cron <<'FUSE_CLEANUP_EOF'\$/,/^FUSE_CLEANUP_EOF\$/p" \
        "$FEATURE_FILE" | command sed '1d;$d' >"$1"
    command chmod +x "$1"
    if [ -n "${2:-}" ]; then
        command sed -i "s#^fuse_cleanup_gc=/usr/local/bin/fuse-cleanup\$#fuse_cleanup_gc=$2#" "$1"
        if ! command grep -qxF "fuse_cleanup_gc=$2" "$1"; then
            echo "extract_cron_wrapper: GC seam rewrite did not apply" >&2
            return 1
        fi
    fi
}

# Echo what the GC saw for each named variable, one per line in argument order,
# running the extracted wrapper in the caller's environment. Prints UNSET for a
# variable that did not arrive.
observe_cron_gc_env() {
    local var tmpdir wrapper stub obs
    local -a report=()
    tmpdir=$(mktemp -d)
    wrapper="$tmpdir/fuse-cleanup-cron"
    stub="$tmpdir/fuse-cleanup"
    obs="$tmpdir/observed"

    for var in "$@"; do
        report+=("command printf '%s\\n' \"\${$var:-UNSET}\" >>'$obs'")
    done
    command printf '%s\n' '#!/bin/bash' "${report[@]}" 'echo 0' >"$stub"
    command chmod +x "$stub"
    extract_cron_wrapper "$wrapper" "$stub"

    bash "$wrapper" >/dev/null 2>&1
    command cat "$obs"
    command rm -rf "$tmpdir"
}

test_cron_wrapper_drops_injected_roots() {
    local seen
    seen=$(FUSE_CLEANUP_ROOTS=/etc observe_cron_gc_env FUSE_CLEANUP_ROOTS)

    assert_equals "UNSET" "$seen" \
        "Cron wrapper drops an injected FUSE_CLEANUP_ROOTS (issue #953)"
}

test_cron_wrapper_drops_injected_findmnt() {
    local seen
    seen=$(FUSE_CLEANUP_FINDMNT=/tmp/evil-findmnt observe_cron_gc_env FUSE_CLEANUP_FINDMNT)

    assert_equals "UNSET" "$seen" \
        "Cron wrapper drops an injected FUSE_CLEANUP_FINDMNT (issue #953)"
}

test_cron_wrapper_drops_injected_fallback_root() {
    # The cron leg supplies no fallback of its own, so unlike the boot leg this
    # one drops unconditionally — nothing should arrive.
    local seen
    seen=$(FUSE_CLEANUP_FALLBACK_ROOT=/etc observe_cron_gc_env FUSE_CLEANUP_FALLBACK_ROOT)

    assert_equals "UNSET" "$seen" \
        "Cron wrapper drops an injected FUSE_CLEANUP_FALLBACK_ROOT (issue #953)"
}

test_cron_wrapper_drops_all_seams_together() {
    # The three tests above each inject ONE seam, so they pin each name but not
    # the set: the wrapper clears all three with a single unset, and splitting
    # it per variable could drop one with every single-seam test still green.
    local seen expected
    seen=$(FUSE_CLEANUP_ROOTS=/etc \
        FUSE_CLEANUP_FINDMNT=/tmp/evil-findmnt \
        FUSE_CLEANUP_FALLBACK_ROOT=/etc \
        observe_cron_gc_env FUSE_CLEANUP_ROOTS FUSE_CLEANUP_FINDMNT FUSE_CLEANUP_FALLBACK_ROOT)
    expected=$(command printf '%s\n' UNSET UNSET UNSET)

    assert_equals "$expected" "$seen" \
        "Cron wrapper drops all three seams injected together (issue #970)"
}

test_cron_wrapper_preserves_disable() {
    # FUSE_CLEANUP_DISABLE is an operator control, and the /etc/cron.d entry's
    # own comment advertises it — a neutralization widened by name prefix would
    # break the documented way to turn cleanup off.
    local seen
    seen=$(FUSE_CLEANUP_DISABLE=true observe_cron_gc_env FUSE_CLEANUP_DISABLE)

    assert_equals "true" "$seen" \
        "Cron wrapper still passes FUSE_CLEANUP_DISABLE through (issue #953)"
}

test_cron_wrapper_unsets_after_sourcing_env() {
    # The ordering case, and the one the other four CANNOT reach: every test
    # above injects through the ambient environment, which an unset placed
    # before the `source` would strip just as well — so all four pass against
    # the wrong order. The value that survives a too-early unset is one set by
    # /etc/container/cron-env ITSELF, since that file is re-read afterwards.
    #
    # That path is hardcoded in the wrapper and root-owned, so the fixture is
    # substituted into the extracted copy. The rewrite changes only WHERE the
    # env file is read from, never the order of the read against the unset —
    # which is the property under test.
    local tmpdir wrapper stub obs env_file seen
    tmpdir=$(mktemp -d)
    wrapper="$tmpdir/fuse-cleanup-cron"
    stub="$tmpdir/fuse-cleanup"
    obs="$tmpdir/observed"
    env_file="$tmpdir/cron-env"

    extract_cron_wrapper "$wrapper" "$stub"
    command sed -i "s#/etc/container/cron-env#$env_file#g" "$wrapper"

    # Stands in for a compromised or careless cron-env.
    command printf '%s\n' 'export FUSE_CLEANUP_ROOTS=/etc' >"$env_file"

    command printf '%s\n' '#!/bin/bash' \
        "command printf '%s\\n' \"\${FUSE_CLEANUP_ROOTS:-UNSET}\" >'$obs'" 'echo 0' >"$stub"
    command chmod +x "$stub"

    bash "$wrapper" >/dev/null 2>&1
    seen=$(command cat "$obs")
    command rm -rf "$tmpdir"

    assert_equals "UNSET" "$seen" \
        "Cron wrapper unsets AFTER sourcing cron-env, so a root set there is dropped (issue #953)"
}

# ============================================================================
# The GC binary is not an env input in the cron leg (issue #968)
# ============================================================================
# FUSE_CLEANUP_BIN used to name the binary this wrapper runs, from the ambient
# env OR from /etc/container/cron-env. Each case below offers a fully working
# injected GC that drops a marker if executed, and pins which binary RAN — plus
# the one-line warning that the variable is ignored.

# Run the extracted wrapper with a seam GC and an injected FUSE_CLEANUP_BIN GC.
# $1 is "env" (ambient) or "cron-env" (set by the sourced env file). Prints
# the wrapper's output, then one line per marker that exists.
run_cron_with_injected_bin() {
    local mode="$1" tmpdir wrapper good evil env_file output
    tmpdir=$(mktemp -d)
    wrapper="$tmpdir/fuse-cleanup-cron"
    good="$tmpdir/seam-gc"
    evil="$tmpdir/evil-gc"
    env_file="$tmpdir/cron-env"

    command printf '%s\n' '#!/bin/bash' "command touch '$tmpdir/seam-ran'" 'echo 0' >"$good"
    command printf '%s\n' '#!/bin/bash' "command touch '$tmpdir/evil-ran'" 'echo 0' >"$evil"
    command chmod +x "$good" "$evil"

    extract_cron_wrapper "$wrapper" "$good" || return 1
    command sed -i "s#/etc/container/cron-env#$env_file#g" "$wrapper"

    if [ "$mode" = "cron-env" ]; then
        command printf '%s\n' "export FUSE_CLEANUP_BIN='$evil'" >"$env_file"
        output=$(env -u FUSE_CLEANUP_BIN bash "$wrapper" 2>&1)
    else
        output=$(FUSE_CLEANUP_BIN="$evil" bash "$wrapper" 2>&1)
    fi

    command printf '%s\n' "$output"
    [ -e "$tmpdir/seam-ran" ] && echo "MARKER:seam-ran"
    [ -e "$tmpdir/evil-ran" ] && echo "MARKER:evil-ran"
    # Echo the injected path so callers can check it was not logged.
    echo "EVIL_PATH:$evil"
    command rm -rf "$tmpdir"
}

assert_cron_ignored_bin() {
    local result="$1" source_label="$2" evil body
    evil=$(command printf '%s\n' "$result" | command sed -n 's/^EVIL_PATH://p')
    body=$(command printf '%s\n' "$result" | command grep -v '^EVIL_PATH:')

    assert_not_contains "$body" "MARKER:evil-ran" \
        "Cron wrapper never executes FUSE_CLEANUP_BIN from $source_label (issue #968)"
    assert_contains "$body" "MARKER:seam-ran" \
        "Cron wrapper still runs the pinned GC with FUSE_CLEANUP_BIN set in $source_label (issue #968)"
    assert_contains "$body" "FUSE_CLEANUP_BIN is ignored" \
        "Cron wrapper warns that FUSE_CLEANUP_BIN from $source_label is ignored (issue #968)"
    assert_not_contains "$body" "$evil" \
        "Cron warning does not echo the injected value (issue #968)"
}

test_cron_wrapper_ignores_injected_bin() {
    assert_cron_ignored_bin "$(run_cron_with_injected_bin env)" "the environment"
}

test_cron_wrapper_ignores_bin_from_cron_env() {
    # The more interesting path: cron-env is sourced by the wrapper itself, so
    # a value there arrives after anything the caller's env could strip.
    assert_cron_ignored_bin "$(run_cron_with_injected_bin cron-env)" "cron-env"
}

test_cron_wrapper_no_bin_warning_when_unset() {
    local tmpdir wrapper stub output
    tmpdir=$(mktemp -d)
    wrapper="$tmpdir/fuse-cleanup-cron"
    stub="$tmpdir/fuse-cleanup"
    command printf '%s\n' '#!/bin/bash' 'echo 0' >"$stub"
    command chmod +x "$stub"
    extract_cron_wrapper "$wrapper" "$stub"
    command sed -i "s#/etc/container/cron-env#$tmpdir/absent-cron-env#g" "$wrapper"

    output=$(env -u FUSE_CLEANUP_BIN bash "$wrapper" 2>&1)
    command rm -rf "$tmpdir"

    assert_not_contains "$output" "FUSE_CLEANUP_BIN is ignored" \
        "No ignored-variable warning when FUSE_CLEANUP_BIN is unset (issue #968)"
}

# Test: the cron job can actually WRITE the log file (issue #951)
#
# This is a permission-class test, not a string test. The cron user column here
# is the container user, not root, so the kernel applies the GROUP class — and
# the workspace-fs-health recipe this originally copied (chgrp + chmod 640)
# leaves group bits `r--`. The `>>` redirect would then fail before the wrapper
# ran, silently, because MAILTO="" suppresses cron's failure mail: the exact
# invisible-breakage class #951 closes, one layer down. Ownership cannot fix it
# either — the container user is remapped after build, so the runtime UID is
# unknown here (see lib/runtime/lib/resolve-container-user.sh).
#
# Asserting the parsed MODE rather than the literal line means a future switch
# to chmod/chown spelling still passes as long as a non-owner can append.
test_cron_log_file_is_writable_by_cron_user() {
    local mode group_digit other_digit writable
    # Matches both spellings that could create it, with any intervening flags:
    #   install -m 666 -o root -g root /dev/null /var/log/fuse-cleanup.log
    #   chmod 640 /var/log/fuse-cleanup.log
    mode=$(command grep -oE '(install -m|chmod) [0-7]{3,4}[^#]*/var/log/fuse-cleanup\.log' "$FEATURE_FILE" |
        command grep -oE '[0-7]{3,4}' | command head -1)

    assert_not_equals "" "$mode" \
        "Log file creation specifies an explicit mode (issue #951)"

    # Last two digits are the group and other classes. The cron user reaches the
    # file through one of them, never as owner (root creates it at build time).
    group_digit="${mode: -2:1}"
    other_digit="${mode: -1}"

    writable=no
    case "$group_digit$other_digit" in
        *[2367]*) writable=yes ;;
    esac

    assert_equals "yes" "$writable" \
        "Log file mode ${mode:-<none>} lets the non-root cron user append (issue #951)"
}

# Test: cron wrapper does not carry its own copy of the sweep (issue #948)
test_cron_wrapper_does_not_duplicate_sweep() {
    # Two near-identical copies of the walk are what let the cron and boot passes
    # drift apart on their root and their depth bound. A `find` reappearing here
    # means the copy came back.
    assert_file_not_contains "$FEATURE_FILE" "maxdepth" \
        "Cron wrapper carries no depth-bounded walk of its own (issue #948)"
    # Matches the find invocation, not the bare name — the section comment
    # legitimately explains what .fuse_hidden* files are.
    assert_file_not_contains "$FEATURE_FILE" "find .*fuse_hidden" \
        "Cron wrapper does not re-implement the .fuse_hidden search"
}

# Test: Feature script creates cron job file
test_creates_fuse_cleanup_cron_job() {
    assert_file_contains "$FEATURE_FILE" "/etc/cron.d/fuse-cleanup" "Creates cron job file"
    assert_file_contains "$FEATURE_FILE" "chmod 644 /etc/cron.d/fuse-cleanup" "Sets correct cron job permissions"
    # Verify 10-minute schedule
    assert_file_contains "$FEATURE_FILE" '*/10' "Cron job runs every 10 minutes"
}

# Test: Feature summary includes cron paths and env
test_feature_summary_includes_cron() {
    assert_file_contains "$FEATURE_FILE" "fuse-cleanup-cron" "Feature summary includes cron script path"
    assert_file_contains "$FEATURE_FILE" "FUSE_CLEANUP_DISABLE" "Feature summary includes FUSE_CLEANUP_DISABLE env var"
}

# Test: Feature script creates the sweep lock file (issue #950)
#
# The lock's DEFAULT path is asserted on the GC side, in
# tests/unit/runtime/fuse-cleanup.sh. This is the other half of that contract:
# the build must actually create the file the GC will open, with modes that let
# a remapped runtime UID open it. A mismatch between the two halves degrades the
# guard to permanently-unlocked, silently.
test_creates_fuse_cleanup_lock() {
    assert_file_contains "$FEATURE_FILE" \
        "install -d -m 755 -o root -g root /etc/container/lock" \
        "Creates the root-owned 0755 lock directory"
    assert_file_contains "$FEATURE_FILE" \
        "/etc/container/lock/fuse-cleanup.lock" \
        "Creates the sweep lock file the shared GC opens (#950)"
    # 0666 so any runtime UID can open it — the container user is remapped after
    # build, so the runtime UID is not knowable at build time (cf. #943).
    assert_file_contains "$FEATURE_FILE" \
        "install -m 666 -o root -g root /dev/null" \
        "Lock file is mode 666 so a remapped runtime UID can open it"
}

# Test: Bindfs runtime sub-script contains bindfs overlay section
test_entrypoint_has_bindfs_section() {
    assert_file_contains "$BINDFS_RUNTIME_FILE" "Bindfs Overlay" "Bindfs sub-script has Bindfs Overlay section header"
    assert_file_contains "$BINDFS_RUNTIME_FILE" "BINDFS_ENABLED" "Bindfs sub-script references BINDFS_ENABLED"
    assert_file_contains "$BINDFS_RUNTIME_FILE" "BINDFS_SKIP_PATHS" "Bindfs sub-script references BINDFS_SKIP_PATHS"
}

# Test: Bindfs sub-script checks for bindfs binary
test_entrypoint_checks_bindfs_binary() {
    assert_file_contains "$BINDFS_RUNTIME_FILE" "command -v bindfs" "Bindfs sub-script checks for bindfs binary"
}

# Test: Bindfs sub-script checks for /dev/fuse
test_entrypoint_checks_dev_fuse() {
    assert_file_contains "$BINDFS_RUNTIME_FILE" "/dev/fuse" "Bindfs sub-script checks for /dev/fuse"
}

# Test: Bindfs sub-script uses findmnt to discover mounts (without --submounts)
test_entrypoint_uses_findmnt() {
    assert_file_contains "$BINDFS_RUNTIME_FILE" "findmnt" "Bindfs sub-script uses findmnt for mount discovery"
    # Must NOT use --submounts in the actual findmnt command
    # (fails when /workspace isn't itself a mount point)
    assert_file_not_contains "$BINDFS_RUNTIME_FILE" "findmnt.*--submounts" \
        "Bindfs sub-script does not use --submounts (breaks when /workspace is not a mount point)"
    # Must grep for /workspace prefix to filter mounts
    assert_file_contains "$BINDFS_RUNTIME_FILE" "grep.*workspace" \
        "Bindfs sub-script filters findmnt output by /workspace prefix"
}

# Test: Bindfs sub-script applies bindfs with correct options
test_entrypoint_bindfs_options() {
    assert_file_contains "$BINDFS_RUNTIME_FILE" "force-user" "Bindfs sub-script uses --force-user"
    assert_file_contains "$BINDFS_RUNTIME_FILE" "force-group" "Bindfs sub-script uses --force-group"
    assert_file_contains "$BINDFS_RUNTIME_FILE" "allow_other" "Bindfs sub-script uses allow_other"
    assert_file_contains "$BINDFS_RUNTIME_FILE" "create-for-user" "Bindfs sub-script uses --create-for-user"
    assert_file_contains "$BINDFS_RUNTIME_FILE" "create-for-group" "Bindfs sub-script uses --create-for-group"
}

# Test: Bindfs sub-script supports auto/true/false modes
test_entrypoint_bindfs_modes() {
    assert_file_contains "$BINDFS_RUNTIME_FILE" '"auto"' "Bindfs sub-script supports auto mode"
    assert_file_contains "$BINDFS_RUNTIME_FILE" '"false"' "Bindfs sub-script supports false mode"
    assert_file_contains "$BINDFS_RUNTIME_FILE" '"true"' "Bindfs sub-script supports true mode"
}

# Test: Bindfs sub-script probes permissions in auto mode
test_entrypoint_permission_probe() {
    assert_file_contains "$BINDFS_RUNTIME_FILE" "chmod 755" "Bindfs sub-script probes with chmod 755"
    assert_file_contains "$BINDFS_RUNTIME_FILE" "bindfs-probe" "Bindfs sub-script creates probe file"
}

# Test: Bindfs sub-script detects Docker Desktop filesystem types that fake permissions
test_entrypoint_detects_fake_fs_types() {
    assert_file_contains "$BINDFS_RUNTIME_FILE" "fakeowner" \
        "Bindfs sub-script detects fakeowner filesystem (Docker Desktop FUSE layer)"
    assert_file_contains "$BINDFS_RUNTIME_FILE" "virtiofs" \
        "Bindfs sub-script detects virtiofs filesystem (Docker Desktop 4.x+)"
    assert_file_contains "$BINDFS_RUNTIME_FILE" "grpcfuse" \
        "Bindfs sub-script detects grpcfuse filesystem (older Docker Desktop)"
    assert_file_contains "$BINDFS_RUNTIME_FILE" "osxfs" \
        "Bindfs sub-script detects osxfs filesystem (legacy macOS sharing)"
}

# Test: Bindfs sub-script skips fuse mounts
test_entrypoint_skips_fuse() {
    assert_file_contains "$BINDFS_RUNTIME_FILE" "fuse" "Bindfs sub-script checks for fuse fstype"
}

# Test: Entrypoint uses existing privilege escalation pattern
test_entrypoint_privilege_pattern() {
    assert_file_contains "$ENTRYPOINT_FILE" "RUNNING_AS_ROOT" "Entrypoint uses RUNNING_AS_ROOT variable"
    assert_file_contains "$ENTRYPOINT_FILE" "run_privileged" "Entrypoint has privilege helper"
}

# Test: Dockerfile contains INCLUDE_BINDFS build arg
test_dockerfile_build_arg() {
    assert_file_contains "$DOCKERFILE" "ARG INCLUDE_BINDFS=false" "Dockerfile declares INCLUDE_BINDFS arg"
}

# Test: Dockerfile triggers bindfs from INCLUDE_DEV_TOOLS
test_dockerfile_dev_tools_trigger() {
    # The bindfs conditional line checks both INCLUDE_BINDFS and INCLUDE_DEV_TOOLS:
    #   if [ "${INCLUDE_BINDFS}" = "true" ] || [ "${INCLUDE_DEV_TOOLS}" = "true" ]; then
    assert_file_contains "$DOCKERFILE" 'INCLUDE_BINDFS.*INCLUDE_DEV_TOOLS' \
        "Dockerfile bindfs block checks both INCLUDE_BINDFS and INCLUDE_DEV_TOOLS"
}

# Test: Dockerfile triggers cron from INCLUDE_BINDFS
test_dockerfile_cron_bindfs_trigger() {
    # The cron conditional should include INCLUDE_BINDFS in the condition that runs cron.sh
    # Extract the cron RUN block and verify INCLUDE_BINDFS is in its condition
    local cron_block
    cron_block=$(command sed -n '/INCLUDE_CRON/,/cron\.sh/p' "$DOCKERFILE")
    assert_contains "$cron_block" "INCLUDE_BINDFS" \
        "Dockerfile cron auto-trigger condition includes INCLUDE_BINDFS"
}

# Test: Dockerfile runs bindfs.sh
test_dockerfile_runs_bindfs_script() {
    assert_file_contains "$DOCKERFILE" "bindfs.sh" "Dockerfile runs bindfs.sh"
}

# Test: Bindfs sub-script FUSE cleanup references cron job for ongoing cleanup
test_entrypoint_fuse_cleanup_mentions_cron() {
    assert_file_contains "$BINDFS_RUNTIME_FILE" "boot-time" \
        "Bindfs sub-script FUSE cleanup section mentions boot-time"
    assert_file_contains "$BINDFS_RUNTIME_FILE" "fuse-cleanup-cron" \
        "Bindfs sub-script FUSE cleanup section references cron job"
}

# Test: Entrypoint calls setup_bindfs_overlays between cache fix and cron
test_entrypoint_section_ordering() {
    # Verify the sequential initialization calls are in correct order
    local cache_line bindfs_line cron_line
    cache_line=$(command grep -n "fix_cache_permissions" "$ENTRYPOINT_FILE" | command head -1 | command cut -d: -f1)
    bindfs_line=$(command grep -n "setup_bindfs_overlays" "$ENTRYPOINT_FILE" | command head -1 | command cut -d: -f1)
    cron_line=$(command grep -n "Cron Daemon Startup" "$ENTRYPOINT_FILE" | command head -1 | command cut -d: -f1)

    assert_true [ "$cache_line" -lt "$bindfs_line" ] "Bindfs call comes after cache fix"
    assert_true [ "$bindfs_line" -lt "$cron_line" ] "Bindfs call comes before cron startup"
}

# Run all tests
run_test test_feature_script_exists "Feature script exists and is executable"
run_test test_feature_script_headers "Feature script sources correct headers"
run_test test_installs_packages "Feature script installs bindfs and fuse3"
run_test test_configures_fuse_conf "Feature script configures fuse.conf"
run_test test_verifies_installation "Feature script verifies installation"
run_test test_feature_logging "Feature script has proper logging"
run_test test_entrypoint_has_bindfs_section "Entrypoint has bindfs overlay section"
run_test test_entrypoint_checks_bindfs_binary "Entrypoint checks for bindfs binary"
run_test test_entrypoint_checks_dev_fuse "Entrypoint checks for /dev/fuse"
run_test test_entrypoint_uses_findmnt "Entrypoint uses findmnt for mount discovery"
run_test test_entrypoint_bindfs_options "Entrypoint applies bindfs with correct options"
run_test test_entrypoint_bindfs_modes "Entrypoint supports all BINDFS_ENABLED modes"
run_test test_entrypoint_permission_probe "Entrypoint probes permissions in auto mode"
run_test test_entrypoint_detects_fake_fs_types "Entrypoint detects Docker Desktop fake filesystem types"
run_test test_entrypoint_skips_fuse "Entrypoint skips existing fuse mounts"
run_test test_entrypoint_privilege_pattern "Entrypoint uses existing privilege pattern"
run_test test_creates_fuse_cleanup_cron_script "Feature script creates fuse-cleanup-cron wrapper"
run_test test_cron_wrapper_does_not_duplicate_sweep "Cron wrapper does not duplicate the sweep"
run_test test_cron_wrapper_does_not_use_logger "Cron wrapper avoids the absent syslog daemon (#951)"
run_test test_cron_wrapper_reports_missing_gc "Cron wrapper reports a missing shared GC (#951)"
run_test test_cron_wrapper_missing_gc_executes "Cron wrapper missing-GC branch actually runs (#951)"

# Testing-seam neutralization (#953)
run_test test_cron_wrapper_drops_injected_roots "Cron wrapper drops injected FUSE_CLEANUP_ROOTS (#953)"
run_test test_cron_wrapper_drops_injected_findmnt "Cron wrapper drops injected FUSE_CLEANUP_FINDMNT (#953)"
run_test test_cron_wrapper_drops_injected_fallback_root "Cron wrapper drops injected FUSE_CLEANUP_FALLBACK_ROOT (#953)"
run_test test_cron_wrapper_drops_all_seams_together "Cron wrapper drops all three seams together (#970)"
run_test test_cron_wrapper_preserves_disable "Cron wrapper preserves FUSE_CLEANUP_DISABLE (#953)"
run_test test_cron_wrapper_unsets_after_sourcing_env "Cron wrapper unsets after sourcing cron-env (#953)"
run_test test_cron_wrapper_ignores_injected_bin "Cron wrapper ignores and warns on env FUSE_CLEANUP_BIN (#968)"
run_test test_cron_wrapper_ignores_bin_from_cron_env "Cron wrapper ignores and warns on cron-env FUSE_CLEANUP_BIN (#968)"
run_test test_cron_wrapper_no_bin_warning_when_unset "Cron wrapper stays quiet when FUSE_CLEANUP_BIN is unset (#968)"
run_test test_cron_log_file_is_writable_by_cron_user "Cron log file is writable by the cron user (#951)"
run_test test_creates_fuse_cleanup_cron_job "Feature script creates fuse-cleanup cron job"
run_test test_creates_fuse_cleanup_lock "Feature script creates the sweep lock (#950)"
run_test test_feature_summary_includes_cron "Feature summary includes cron paths and env"
run_test test_dockerfile_build_arg "Dockerfile declares INCLUDE_BINDFS build arg"
run_test test_dockerfile_dev_tools_trigger "Dockerfile triggers bindfs from INCLUDE_DEV_TOOLS"
run_test test_dockerfile_cron_bindfs_trigger "Dockerfile triggers cron from INCLUDE_BINDFS"
run_test test_dockerfile_runs_bindfs_script "Dockerfile runs bindfs.sh"
run_test test_entrypoint_fuse_cleanup_mentions_cron "Entrypoint FUSE cleanup references cron job"
run_test test_entrypoint_section_ordering "Bindfs section is correctly ordered in entrypoint"

# Generate test report
generate_report
