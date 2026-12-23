#!/usr/bin/env bash
# @tier: weekly
# @ci: scheduled — builds its own golang-dev image; golang-dev is over the PR-tier budget (#1006) and its merge-tier variant is parked (#508)
# Test the golang-dev build: pinned golangci-lint v2 and its shipped config
# (#2040), and every go-tools.txt tool at its pinned version (#2041)
#
# `config verify` alone is not enough: it exits 0 on unknown linter names such
# as golint, which only `run` rejects. So this suite also runs the linter, on a
# clean module and on one with known problems.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../../framework.sh"

init_test_framework

# This suite builds and runs containers (#831).
require_docker

export BUILD_CONTEXT="$CONTAINERS_DIR"

test_suite "Go development tools"

IMAGE="${IMAGE_TO_TEST:-test-golang-dev-$$}"
CONFIG="/etc/go-dev-templates/.golangci.yml"
LINT_PIN="$(command grep -E '^GOLANGCI_LINT_VERSION="\$\{GOLANGCI_LINT_VERSION:-' \
    "$CONTAINERS_DIR/lib/features/golang-dev.sh" | command sed -E 's/.*:-([^}]*)\}.*/\1/')"

# Creates a module in a temp dir, using the shipped config. The caller appends
# main.go and the lint command.
MODULE_SETUP="set -e; cd \"\$(mktemp -d)\"; go mod init example.com/sample 2>/dev/null; cp $CONFIG ."

test_build() {
    assert_not_empty "$LINT_PIN" "parsed the golangci-lint pin" || return 1
    [ -n "${IMAGE_TO_TEST:-}" ] && return 0
    assert_build_succeeds "Dockerfile" \
        --build-arg PROJECT_PATH=. \
        --build-arg PROJECT_NAME=test-golang-dev \
        --build-arg INCLUDE_GOLANG_DEV=true \
        -t "$IMAGE"
}

test_pinned_version() {
    assert_command_in_container "$IMAGE" "golangci-lint version" \
        "has version $LINT_PIN built" "golangci-lint is the pinned $LINT_PIN"
    # A login shell puts GOPATH/bin first; no second copy may win there.
    assert_command_in_container "$IMAGE" "bash -lc 'command -v golangci-lint'" \
        "/usr/local/bin/golangci-lint" "login shells resolve the pinned binary"
}

test_go_tools_installed() {
    local table="$CONTAINERS_DIR/lib/features/lib/golang/go-tools.txt"
    local expected
    expected="$(command awk 'NF && $1 !~ /^#/ {print "pin:", $1, $2, "v" $4}' "$table")"
    assert_not_empty "$expected" "parsed the Go tools table" || return 1

    # Each binary's embedded build info, in the same shape as $expected. The
    # prefix separates these lines from the entrypoint's startup output.
    assert_command_in_container "$IMAGE" "for tool in $(command awk '{printf "%s ", $2}' <<<"$expected"); do
    test -x /usr/local/bin/\$tool || { echo \"pin: \$tool MISSING\"; continue; }
    go version -m /usr/local/bin/\$tool | command awk -v t=\$tool '\$1 == \"mod\" {print \"pin:\", t, \$2, \$3}'
done" "" "read the build info of every tool" || return 1
    assert_equals "$expected" "$(command grep '^pin: ' <<<"$TEST_OUTPUT")" "every tool is in the image at its pinned version"
}

test_config_verify() {
    assert_command_in_container "$IMAGE" "golangci-lint config verify -c $CONFIG" "" \
        "shipped config passes config verify"
}

test_run_clean_module() {
    assert_command_in_container "$IMAGE" "$MODULE_SETUP
command cat >main.go <<'GO'
// Package main is a sample.
package main

import \"fmt\"

func main() {
	fmt.Println(\"ok\")
}
GO
golangci-lint run ./... 2>&1" "0 issues." "clean module lints clean" || return 1
    # Removed linters abort the run; deprecated ones only print a warning.
    assert_not_contains "$TEST_OUTPUT" "deprecated" "no enabled linter is deprecated"
    assert_not_contains "$TEST_OUTPUT" "level=warning" "the config produces no warnings"
}

test_run_flags_problems() {
    # Register for cleanup in the LAST test, before any assertion: teardown runs
    # after every test and removes TEST_IMAGES.
    [ -n "${IMAGE_TO_TEST:-}" ] || TEST_IMAGES+=("$IMAGE")
    assert_command_in_container "$IMAGE" "$MODULE_SETUP
command cat >main.go <<'GO'
// Package main is a sample.
package main

import \"fmt\"

func main() {
	for _, v := range []int{1, 2} {
		v := v
		fmt.Println(v)
	}
	my_var := 1
	if my_var > 0 { fmt.Println(my_var) }
}
GO
rc=0; golangci-lint run ./... 2>&1 || rc=\$?; echo \"lint-exit=\$rc\"" \
        "lint-exit=1" "problems are reported as issues, not a config error" || return 1
    # golint -> revive, scopelint -> copyloopvar, and gofmt as a formatter.
    assert_contains "$TEST_OUTPUT" "(revive)" "revive runs"
    assert_contains "$TEST_OUTPUT" "(copyloopvar)" "copyloopvar runs"
    assert_contains "$TEST_OUTPUT" "(gofmt)" "gofmt runs"
}

run_test test_build "golang-dev image builds"
run_test test_pinned_version "golangci-lint is the pinned version"
run_test test_go_tools_installed "Every pinned Go tool is in the image"
run_test test_config_verify "Shipped config passes config verify"
run_test test_run_clean_module "Shipped config runs on a clean module"
run_test test_run_flags_problems "Shipped config flags known problems"

generate_report
