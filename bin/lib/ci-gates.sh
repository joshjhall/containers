#!/usr/bin/env bash
# Predicates that decide CI behaviour, extracted from workflow YAML so they can
# be tested (#1876). Behavioural suite: tests/unit/bin/lib/ci-gates.sh.
#
# CALLERS: source this file, and capture any command output passed in, OUTSIDE
# the `if` that calls the predicate. Inside a condition `set -e` is suspended,
# so a missing function (127) or a failed `git diff` would read as "false" and
# let the guard pass.
#
# Each predicate returns 0 for true and 1 for false, and prints nothing.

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
