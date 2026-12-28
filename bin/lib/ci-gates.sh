#!/usr/bin/env bash
# Gates that decide CI behaviour, extracted from workflow YAML so they can be
# tested (#1876, #792). Behavioural suite: tests/unit/bin/lib/ci-gates.sh.
#
# CALLERS: source this file, and capture any command output passed in, OUTSIDE
# the `if` that calls the predicate. Inside a condition `set -e` is suspended,
# so a missing function (127) or a failed `git diff` would read as "false" and
# let the guard pass.
#
# Each predicate returns 0 for true and 1 for false, and prints nothing. The
# hold_* pair prints its result and returns 1 on bad input.

# msrv_changed <diff-text>
#
# True when a unified diff of Cargo.toml / clippy.toml adds or removes the MSRV
# (`rust-version = ` or `msrv = `). auto-patch.yml fails on it: moving the MSRV
# is a deliberate PR, never an auto-patch (#1111).
msrv_changed() {
    command grep -qE '^[-+](rust-version|msrv) = ' <<<"$1"
}

# tier_is_all <detector-output>
#
# True when tests/changed_features.sh emitted a line that is exactly `ALL`, i.e.
# a foundational file changed and test-pr.yml must build the fallback cluster.
tier_is_all() {
    command grep -Fxq "ALL" <<<"$1"
}

# Auto-patch hold flags (#792). The job that builds a patch branch and the job
# that opens its PR are separated by a workflow_run trigger, so $GITHUB_OUTPUT
# does not cross; the flags travel as one line of the commit message:
#
#     Auto-Patch-Holds: gpg_keys_changed,updates_skipped     (or: none)
#
# hold_marker writes that line and hold_outputs reads it. The line is always
# written, so a missing one is an error, never "nothing to hold". To add a flag,
# add it here and to both hold conditions in auto-patch.yml.
HOLD_MARKER_KEY="Auto-Patch-Holds"
HOLD_FLAGS=(gpg_keys_changed updates_skipped)

# hold_marker <flag>=<true|false>...
#
# Print the marker line. Every flag in HOLD_FLAGS must be given exactly once: an
# unset variable in the caller must stop the release, not drop its hold.
hold_marker() {
    local flag arg value held=""
    if [ "$#" -ne "${#HOLD_FLAGS[@]}" ]; then
        command echo "hold_marker: expected exactly one value for each of: ${HOLD_FLAGS[*]}" >&2
        return 1
    fi
    for flag in "${HOLD_FLAGS[@]}"; do
        value=""
        for arg in "$@"; do
            if [ "${arg%%=*}" = "$flag" ]; then value="${arg#*=}"; fi
        done
        case "$value" in
            true) held="${held:+$held,}$flag" ;;
            false) ;;
            *)
                command echo "hold_marker: $flag must be true or false, got '$value'" >&2
                return 1
                ;;
        esac
    done
    command printf '%s: %s\n' "$HOLD_MARKER_KEY" "${held:-none}"
}

# hold_outputs <commit-messages>
#
# Print <flag>=true|false for every flag in HOLD_FLAGS, ready for $GITHUB_OUTPUT.
# Prints nothing and returns 1 unless the text has exactly one marker line whose
# value is `none` or a comma-separated list of known flags. The text may hold
# several commits' messages: a fix pushed onto a patch branch has no marker.
hold_outputs() {
    local lines value rest item flag known out=""
    lines=$(command grep "^$HOLD_MARKER_KEY:" <<<"$1") || {
        command echo "hold_outputs: no $HOLD_MARKER_KEY line in the commit messages" >&2
        return 1
    }
    if [[ "$lines" == *$'\n'* ]]; then
        command echo "hold_outputs: more than one $HOLD_MARKER_KEY line in the commit messages" >&2
        return 1
    fi
    value="${lines#"$HOLD_MARKER_KEY: "}"
    if [ "$value" != "none" ]; then
        rest="$value,"
        while [ -n "$rest" ]; do
            item="${rest%%,*}"
            rest="${rest#*,}"
            known=false
            for flag in "${HOLD_FLAGS[@]}"; do
                if [ "$item" = "$flag" ]; then known=true; fi
            done
            if [ "$known" = "false" ]; then
                command echo "hold_outputs: unknown flag '$item' in: $lines" >&2
                return 1
            fi
        done
    fi
    for flag in "${HOLD_FLAGS[@]}"; do
        if [[ ",$value," == *",$flag,"* ]]; then
            out+="$flag=true"$'\n'
        else
            out+="$flag=false"$'\n'
        fi
    done
    command printf '%s' "$out"
}
