#!/usr/bin/env bash
# Unit tests for lib/features/golang-dev.sh
# Tests Go development tools installation

set -euo pipefail

# Source test framework
source "$(dirname "${BASH_SOURCE[0]}")/../../framework.sh"

# Initialize test framework
init_test_framework

# Test suite
test_suite "Golang Dev Feature Tests"

# Setup function - runs before each test
setup() {
    # Create temporary directory for testing
    local unique_id
    unique_id="$$-$(date +%s%N)"
    export TEST_TEMP_DIR="$TEST_SCRATCH_BASE/test-golang-dev-$unique_id"
    mkdir -p "$TEST_TEMP_DIR"

    # Mock environment
    export USERNAME="testuser"
    export USER_UID="1000"
    export USER_GID="1000"
    export HOME="/home/testuser"
    export GOPATH="/cache/go"

    # Create mock directories
    mkdir -p "$TEST_TEMP_DIR/cache/go/bin"
    mkdir -p "$TEST_TEMP_DIR/home/testuser/.config"
    mkdir -p "$TEST_TEMP_DIR/etc/bashrc.d"
}

# Teardown function - runs after each test
teardown() {
    # Clean up test directory
    if [ -n "${TEST_TEMP_DIR:-}" ]; then
        command rm -rf "$TEST_TEMP_DIR"
    fi

    # Unset test variables
    unset USERNAME USER_UID USER_GID HOME GOPATH 2>/dev/null || true
}

# Test: Go development tools
test_go_dev_tools() {
    local gobin="$TEST_TEMP_DIR/cache/go/bin"

    # List of Go dev tools
    local tools=("gopls" "delve" "golangci-lint" "goimports" "goreleaser" "air" "gomodifytags")

    # Create mock tools
    for tool in "${tools[@]}"; do
        touch "$gobin/$tool"
        chmod +x "$gobin/$tool"
    done

    # Check each tool
    for tool in "${tools[@]}"; do
        if [ -x "$gobin/$tool" ]; then
            assert_true true "$tool is installed"
        else
            assert_true false "$tool is not installed"
        fi
    done
}

# Test: Gopls configuration
test_gopls_config() {
    local gopls_config="$TEST_TEMP_DIR/home/testuser/.config/gopls/config.yaml"
    mkdir -p "$(dirname "$gopls_config")"

    # Create config
    command cat >"$gopls_config" <<'EOF'
formatting:
  gofumpt: true
ui:
  completion:
    usePlaceholders: true
  diagnostic:
    staticcheck: true
EOF

    assert_file_exists "$gopls_config"

    # Check configuration
    if command grep -q "gofumpt: true" "$gopls_config"; then
        assert_true true "gofumpt formatting enabled"
    else
        assert_true false "gofumpt formatting not enabled"
    fi
}

# Test: shipped golangci-lint config is v2 with no removed linters (#2040)
test_golangci_config() {
    local config="$PROJECT_ROOT/lib/features/lib/golang/golangci.yml"
    local linters formatters name

    assert_equals '"2"' "$(command sed -n 's/^version: //p' "$config")" \
        "config declares the v2 format"

    # The enable lists of the top-level linters: and formatters: sections
    linters="$(command awk '/^[a-z]/ {s=$1; e=0} /^  [a-z]/ {e=($1=="enable:")}
        s=="linters:" && e && $1=="-" {print $2}' "$config")"
    formatters="$(command awk '/^[a-z]/ {s=$1; e=0} /^  [a-z]/ {e=($1=="enable:")}
        s=="formatters:" && e && $1=="-" {print $2}' "$config")"

    for name in revive copyloopvar gosec errcheck; do
        assert_contains "$linters" "$name" "$name is enabled"
    done
    for name in golint scopelint gofmt; do
        assert_not_contains "$linters" "$name" "$name is not a v2 linter"
    done
    assert_equals "gofmt" "$formatters" "gofmt is enabled as a formatter"
    assert_not_contains "$(command cat "$config")" "linters-settings" "no v1 settings key"
}

# Test: golangci-lint is a pinned release whose failure aborts the build (#2040)
test_golangci_install_pinned() {
    local script="$PROJECT_ROOT/lib/features/golang-dev.sh"
    local pin call

    pin="$(command sed -nE 's/^GOLANGCI_LINT_VERSION="\$\{GOLANGCI_LINT_VERSION:-([^}]*)\}"$/\1/p' "$script")"
    assert_matches "$pin" '^2\.[0-9]+\.[0-9]+$' "pinned to an exact v2 release"

    # The install call, joined across its line continuations
    call="$(command awk '/^install_github_release "golangci-lint"/ {on=1}
        on {print} on && !/\\$/ {exit}' "$script")"
    assert_contains "$call" 'extract:golangci-lint' "installed from the release tarball"
    assert_not_contains "$call" "||" "an install failure is not swallowed"
    assert_not_contains "$(command cat "$script")" "golangci-lint@" "no go install of golangci-lint"

    assert_equals "2" "$(command jq --arg v "$pin" \
        '[.tools["golangci-lint"].versions[$v].checksums[]?.sha256 | select(test("^[0-9a-f]{64}$"))] | length' \
        "$PROJECT_ROOT/lib/checksums.json")" "both architectures have a pinned checksum"
}

# Test: an unpinned override is checked against the release's checksums file,
# using the real install call and verification code (#2053)
test_golangci_unpinned_override() {
    local call asset="golangci-lint-2.99.0-linux-amd64.tar.gz" sums good bad hash rc out
    call="$(command awk '/^install_github_release "golangci-lint"/ {on=1}
        on {print} on && !/\\$/ {exit}' "$PROJECT_ROOT/lib/features/golang-dev.sh")"
    sums="$TEST_TEMP_DIR/sums"
    echo "release tarball" >"$TEST_TEMP_DIR/asset"
    good="$(command sha256sum "$TEST_TEMP_DIR/asset" | command awk '{print $1}')"
    bad="$(printf '%064d' 0)"

    for hash in "$good" "$bad"; do
        printf '%s  %s.sbom.json\n%s  %s\n' "$(printf '%064d' 1)" "$asset" "$hash" "$asset" >"$sums"
        rc=0
        out="$(env -u BASH_ENV REQUIRE_VERIFIED_DOWNLOADS=false BUILD_LOG_DIR="$TEST_TEMP_DIR" \
            CHECKSUMS_DB="$PROJECT_ROOT/lib/checksums.json" \
            GOLANGCI_LINT_VERSION=2.99.0 WORK="$TEST_TEMP_DIR/work" bash -c "
            set -euo pipefail
            log_message() { echo \"\$*\"; }
            log_error() { echo \"ERROR \$*\"; }
            log_warning() { echo \"\$*\"; }
            log_command() { echo \"RUN \$1\"; }
            create_secure_temp_dir() { mkdir -p \"\$WORK\"; echo \"\$WORK\"; }
            dpkg() { echo amd64; }
            command() {
                case \"\$1\" in
                    curl) command cp '$TEST_TEMP_DIR/asset' golangci-lint-download ;;
                    find) echo ./golangci-lint ;;
                    *) builtin command \"\$@\" ;;
                esac
            }
            for lib in tier4 pinned fetch verification; do
                source \"$PROJECT_ROOT/lib/base/checksum-\$lib.sh\"
            done
            source '$PROJECT_ROOT/lib/features/lib/install-github-release.sh'
            _curl_with_retry_wrapper() {
                case \"\${*: -1}\" in
                    */v2.99.0/golangci-lint-2.99.0-checksums.txt) builtin command cat '$sums' ;;
                    *) return 22 ;;
                esac
            }
            $call" 2>&1)" || rc=$?
        if [ "$hash" = "$good" ]; then
            assert_equals "0" "$rc" "matching published checksum installs"
            assert_contains "$out" "TIER 3 VERIFICATION PASSED" "verified at Tier 3"
            assert_contains "$out" "RUN Installing golangci-lint binary" "binary installed"
        else
            assert_not_equals "0" "$rc" "mismatched published checksum fails the build"
            assert_contains "$out" "Checksum mismatch" "reports the mismatch"
            assert_not_contains "$out" "RUN " "nothing is extracted or installed"
        fi
        assert_not_contains "$out" "TIER 4" "no trust-on-first-use fallback"
    done
}

# Test: a version override from another major fails the build (#2040)
test_golangci_major_guard() {
    local guard version rc
    guard="$(command awk '/^case "\$GOLANGCI_LINT_VERSION" in/ {on=1}
        on {print} on && /^esac/ {exit}' "$PROJECT_ROOT/lib/features/golang-dev.sh")"
    assert_not_empty "$guard" "found the version guard"

    for version in 2.16.0 1.64.8 3.0.0 latest; do
        rc=0
        GOLANGCI_LINT_VERSION="$version" bash -c "log_error() { :; }
$guard" || rc=$?
        if [ "$version" = "2.16.0" ]; then
            assert_equals "0" "$rc" "$version is accepted"
        else
            assert_equals "1" "$rc" "$version is rejected"
        fi
    done
}

# Test: startup warns about a golangci-lint in GOPATH/bin hiding the pinned one
test_golangci_shadow_warning() {
    local script="$PROJECT_ROOT/lib/features/lib/golang/35-golang-dev-setup.sh"
    local gopath="$TEST_TEMP_DIR/gopath" stubs="$TEST_TEMP_DIR/stubs" out
    mkdir -p "$gopath/bin" "$stubs"
    printf '#!/bin/sh\n' >"$stubs/go"
    chmod +x "$stubs/go"

    # env -u BASH_ENV: it would rebuild PATH and drop the go stub
    out="$(env -u BASH_ENV PATH="$stubs:$PATH" GOPATH="$gopath" \
        WORKING_DIR="$TEST_TEMP_DIR" bash "$script")"
    assert_contains "$out" "Go Development Tools" "startup script ran"
    assert_not_contains "$out" "WARNING" "no warning without a stale binary"

    : >"$gopath/bin/golangci-lint"
    out="$(env -u BASH_ENV PATH="$stubs:$PATH" GOPATH="$gopath" \
        WORKING_DIR="$TEST_TEMP_DIR" bash "$script")"
    assert_contains "$out" "WARNING: $gopath/bin/golangci-lint" "warns about the stale binary"
    assert_file_exists "$gopath/bin/golangci-lint" "the binary is left in place"
}

# Test: Delve debugger
test_delve_debugger() {
    local dlv_bin="$TEST_TEMP_DIR/cache/go/bin/dlv"

    # Create mock delve
    touch "$dlv_bin"
    chmod +x "$dlv_bin"

    assert_file_exists "$dlv_bin"

    # Check executable
    if [ -x "$dlv_bin" ]; then
        assert_true true "Delve debugger is executable"
    else
        assert_true false "Delve debugger is not executable"
    fi
}

# Test: Air configuration
test_air_config() {
    local air_config="$TEST_TEMP_DIR/.air.toml"

    # Create config
    command cat >"$air_config" <<'EOF'
root = "."
tmp_dir = "tmp"

[build]
cmd = "go build -o ./tmp/main ."
bin = "tmp/main"
include_ext = ["go", "tpl", "tmpl", "html"]
EOF

    assert_file_exists "$air_config"

    # Check configuration
    if command grep -q 'include_ext = \["go"' "$air_config"; then
        assert_true true "Air watches Go files"
    else
        assert_true false "Air doesn't watch Go files"
    fi
}

# Test: Go workspace
test_go_workspace() {
    local workspace_file="$TEST_TEMP_DIR/go.work"

    # Create workspace file
    command cat >"$workspace_file" <<'EOF'
go 1.21

use (
    ./service-a
    ./service-b
    ./shared
)
EOF

    assert_file_exists "$workspace_file"

    # Check workspace
    if command grep -q "use (" "$workspace_file"; then
        assert_true true "Go workspace configured"
    else
        assert_true false "Go workspace not configured"
    fi
}

# Test: Makefile for Go
test_go_makefile() {
    local makefile="$TEST_TEMP_DIR/Makefile"

    # Create Makefile
    command cat >"$makefile" <<'EOF'
.PHONY: lint test build

lint:
	golangci-lint run

test:
	go test -v -race ./...

build:
	go build -o bin/app .
EOF

    assert_file_exists "$makefile"

    # Check targets
    if command grep -q "golangci-lint run" "$makefile"; then
        assert_true true "Lint target uses golangci-lint"
    else
        assert_true false "Lint target doesn't use golangci-lint"
    fi
}

# Test: Go dev aliases
test_go_dev_aliases() {
    local bashrc_file="$TEST_TEMP_DIR/etc/bashrc.d/25-golang-dev.sh"

    # Create aliases
    command cat >"$bashrc_file" <<'EOF'
alias glt='golangci-lint run'
alias dlv='dlv debug'
alias gops='gopls'
alias gfmt='goimports -w'
alias gair='air'
EOF

    # Check aliases
    if command grep -q "alias glt='golangci-lint run'" "$bashrc_file"; then
        assert_true true "golangci-lint alias defined"
    else
        assert_true false "golangci-lint alias not defined"
    fi
}

# Test: Protocol buffers support
test_protobuf_support() {
    local gobin="$TEST_TEMP_DIR/cache/go/bin"

    # Create protoc-gen-go tools
    touch "$gobin/protoc-gen-go"
    touch "$gobin/protoc-gen-go-grpc"
    chmod +x "$gobin/protoc-gen-go" "$gobin/protoc-gen-go-grpc"

    # Check protobuf tools
    if [ -x "$gobin/protoc-gen-go" ]; then
        assert_true true "protoc-gen-go installed"
    else
        assert_true false "protoc-gen-go not installed"
    fi
}

# Test: Verification script
test_golang_dev_verification() {
    local test_script="$TEST_TEMP_DIR/test-golang-dev.sh"

    # Create verification script
    command cat >"$test_script" <<'EOF'
#!/bin/bash
echo "Go dev tools:"
for tool in gopls delve golangci-lint goimports air; do
    command -v $tool &>/dev/null && echo "  - $tool: installed" || echo "  - $tool: not found"
done
EOF
    chmod +x "$test_script"

    assert_file_exists "$test_script"

    # Check script is executable
    if [ -x "$test_script" ]; then
        assert_true true "Verification script is executable"
    else
        assert_true false "Verification script is not executable"
    fi
}

# ============================================================================
# Test: Extracted heredoc files exist
# ============================================================================

test_golang_startup_script_exists() {
    local script_file="$PROJECT_ROOT/lib/features/lib/golang/35-golang-dev-setup.sh"
    assert_file_exists "$script_file" "35-golang-dev-setup.sh should exist as external file"
}

test_golang_air_config_exists() {
    local config_file="$PROJECT_ROOT/lib/features/lib/golang/air.toml"
    assert_file_exists "$config_file" "air.toml template should exist"

    local content
    content=$(command cat "$config_file")
    assert_contains "$content" "[build]" "air.toml should contain build section"
}

test_golang_verification_script_exists() {
    local script_file="$PROJECT_ROOT/lib/features/lib/golang/test-golang-dev.sh"
    assert_file_exists "$script_file" "test-golang-dev.sh should exist as external file"

    local content
    content=$(command cat "$script_file")
    assert_contains "$content" "Go Development Tools Status" "Verification script should have status header"
}

test_golang_no_large_heredocs() {
    local feature_script="$PROJECT_ROOT/lib/features/golang-dev.sh"
    local in_heredoc=false
    local heredoc_lines=0
    local max_heredoc=0

    while IFS= read -r line; do
        if [[ "$line" =~ ^[^#]*\<\<[[:space:]]*\'?EOF\'?$ ]] || [[ "$line" =~ ^[^#]*\<\<[[:space:]]*\'?HEREDOC\'?$ ]]; then
            in_heredoc=true
            heredoc_lines=0
        elif [[ "$in_heredoc" == true ]] && [[ "$line" =~ ^EOF$ ]] || [[ "$line" =~ ^HEREDOC$ ]]; then
            in_heredoc=false
            if [[ $heredoc_lines -gt $max_heredoc ]]; then
                max_heredoc=$heredoc_lines
            fi
        elif [[ "$in_heredoc" == true ]]; then
            heredoc_lines=$((heredoc_lines + 1))
        fi
    done <"$feature_script"

    if [[ $max_heredoc -le 10 ]]; then
        pass_test "No heredocs over 10 lines (max: $max_heredoc)"
    else
        fail_test "Found heredoc with $max_heredoc lines (max allowed: 10)"
    fi
}

# Rows of the go install table: BINARY MODULE SUBDIR VERSION
GO_TOOLS_TABLE="$PROJECT_ROOT/lib/features/lib/golang/go-tools.txt"
go_tools_rows() {
    command awk 'NF && $1 !~ /^#/' "$GO_TOOLS_TABLE"
}

# Test: every row pins an exact version (#2041)
test_go_tools_table_pins() {
    local bad dupes
    assert_greater_than "$(go_tools_rows | command wc -l)" 25 "the table lists the Go tools"

    bad="$(go_tools_rows | command grep -vE \
        '^[a-z0-9-]+ +[a-z0-9.-]+\.[a-z]+/[A-Za-z0-9._/-]+ +(\.|[a-z][a-z0-9/-]*) +[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$' || true)"
    assert_empty "$bad" "every row is well formed with an exact version: $bad"

    dupes="$(go_tools_rows | command awk '{print $1}' | command sort | command uniq -d)"
    assert_empty "$dupes" "each tool is listed once: $dupes"
}

# Test: golang-dev.sh installs only through the table, and swallows nothing
test_go_tools_no_unpinned_install() {
    local script="$PROJECT_ROOT/lib/features/golang-dev.sh" code
    code="$(command grep -vE '^[[:space:]]*#' "$script")"

    assert_not_contains "$code" "@latest" "no @latest install"
    assert_not_contains "$code" "/go install" "no go install outside the table"
    assert_equals "install_go_tools /tmp/build-scripts/features/lib/golang/go-tools.txt" \
        "$(command grep '^ *install_go_tools' <<<"$code")" "the table install can abort the build"
    assert_contains "$code" 'export GOBIN="/usr/local/bin"' "tools go into the image, not /cache"
    assert_contains "$code" 'export GOTOOLCHAIN="auto"' "an older GO_VERSION can fetch a newer toolchain"
}

# Runs install_go_tools on table $1 with a stub go that logs its arguments to
# $TEST_TEMP_DIR/calls and fails for packages containing $FAIL_ON: always, or
# only the first time when $FAIL_ONCE is a path to use as a marker. The stub also
# reads stdin, which must not consume table rows.
run_install_go_tools() {
    : >"$TEST_TEMP_DIR/calls"
    command cat >"$TEST_TEMP_DIR/go" <<'EOF'
#!/bin/bash
command cat >/dev/null
echo "$*" >>"$CALLS"
[ -n "${FAIL_ON:-}" ] && [[ "$*" == *"$FAIL_ON"* ]] || exit 0
[ -n "${FAIL_ONCE:-}" ] && [ -e "$FAIL_ONCE" ] && exit 0
[ -z "${FAIL_ONCE:-}" ] || : >"$FAIL_ONCE"
exit 1
EOF
    chmod +x "$TEST_TEMP_DIR/go"
    CALLS="$TEST_TEMP_DIR/calls" RETRY_MAX_ATTEMPTS="${ATTEMPTS:-1}" RETRY_INITIAL_DELAY=0 env -u BASH_ENV bash -c '
        set -euo pipefail
        log_message() { echo "$*"; }
        log_error() { echo "ERROR: $*"; }
        log_command() { shift; "$@"; }
        source "$1/lib/base/retry-utils.sh"
        source "$1/lib/features/lib/golang/install-go-tools.sh"
        install_go_tools "$2" "$3"
        echo "install finished"
    ' _ "$PROJECT_ROOT" "$1" "$TEST_TEMP_DIR/go" 2>&1 </dev/null
}

# Test: the real table is installed row for row at its pins
test_go_tools_install_requests_pins() {
    local out expected
    out="$(run_install_go_tools "$GO_TOOLS_TABLE")" || true
    assert_contains "$out" "install finished" "every install succeeded"

    expected="$(go_tools_rows | command awk '{print "install " $2 ($3 == "." ? "" : "/" $3) "@v" $4}')"
    assert_equals "$expected" "$(command cat "$TEST_TEMP_DIR/calls")" "one pinned install per row"
    assert_contains "$expected" "install github.com/go-delve/delve/cmd/dlv@v" "subdirectory packages are joined"
    assert_contains "$expected" "install github.com/google/ko@v" "module-root packages have no suffix"
}

# Test: a failed install stops the build and names the tool
test_go_tools_install_failure_aborts() {
    local out rc=0
    out="$(FAIL_ON=staticcheck run_install_go_tools "$GO_TOOLS_TABLE")" || rc=$?
    assert_equals "1" "$rc" "a failed install fails the script"
    assert_contains "$out" "ERROR: Failed to install staticcheck" "the error names the tool"
    assert_not_contains "$out" "install finished" "nothing runs after the failure"
}

# Test: an install that fails once is retried
test_go_tools_install_retries() {
    local out
    out="$(ATTEMPTS=2 FAIL_ON=staticcheck FAIL_ONCE="$TEST_TEMP_DIR/failed" \
        run_install_go_tools "$GO_TOOLS_TABLE")" || true
    assert_contains "$out" "install finished" "a second attempt succeeds"
    assert_equals "2" "$(command grep -c 'cmd/staticcheck@' "$TEST_TEMP_DIR/calls")" "staticcheck was tried twice"
}

# Test: SKIP_LSP_INSTALL skips gopls, logs it, and installs the rest
test_go_tools_install_skips_gopls() {
    local out calls
    out="$(SKIP_LSP_INSTALL=true run_install_go_tools "$GO_TOOLS_TABLE")" || true
    calls="$(command cat "$TEST_TEMP_DIR/calls")"
    assert_contains "$out" "Skipping gopls (SKIP_LSP_INSTALL=true)" "the skip is logged"
    assert_not_contains "$calls" "gopls" "gopls is not installed"
    assert_equals "$(($(go_tools_rows | command wc -l) - 1))" \
        "$(command wc -l <"$TEST_TEMP_DIR/calls")" "every other tool is installed"
}

# Runs golang-dev.sh's final version checks, echoing each command. The one that
# contains $FAIL_ON fails.
run_final_checks() {
    local block
    block="$(command sed -n '/^log_message "Verifying key/,/^# Export directory/p' \
        "$PROJECT_ROOT/lib/features/golang-dev.sh")"
    env -u BASH_ENV bash -c "set -euo pipefail
log_message() { :; }
log_warning() { :; }
log_command() { shift; echo \"\$*\"; [ -z \"\${FAIL_ON:-}\" ] || [[ \"\$*\" != *\"\$FAIL_ON\"* ]]; }
$block
echo \"checks finished\""
}

# Test: a tool that can't run fails the build
test_final_checks_abort_on_failure() {
    local tool out rc
    for tool in gopls golangci-lint staticcheck air; do
        rc=0
        out="$(FAIL_ON="/$tool " SKIP_LSP_INSTALL=false run_final_checks)" || rc=$?
        assert_equals "1" "$rc" "a broken $tool fails the build"
        assert_contains "$out" "/usr/local/bin/$tool " "$tool was checked"
        assert_not_contains "$out" "checks finished" "nothing runs after a broken $tool"
    done
}

# Test: the final checks run gopls only when it was installed
test_final_checks_skip_gopls() {
    local skip out
    for skip in false true; do
        out="$(SKIP_LSP_INSTALL="$skip" run_final_checks)"
        assert_contains "$out" "checks finished" "the checks pass (skip=$skip)"
        assert_contains "$out" "/usr/local/bin/staticcheck -version" "staticcheck is checked (skip=$skip)"
        if [ "$skip" = "true" ]; then
            assert_not_contains "$out" "gopls" "a skipped gopls is not checked"
        else
            assert_contains "$out" "/usr/local/bin/gopls version" "an installed gopls is checked"
        fi
    done
}

# Test: a last row without a newline is still installed
test_go_tools_install_keeps_unterminated_row() {
    printf 'impl example.com/impl . 1.0.0\nko example.com/ko . 2.0.0' >"$TEST_TEMP_DIR/table"
    run_install_go_tools "$TEST_TEMP_DIR/table" >/dev/null || true
    assert_equals "install example.com/impl@v1.0.0
install example.com/ko@v2.0.0" "$(command cat "$TEST_TEMP_DIR/calls")" "both rows are installed"
}

# Test: a bad or empty table is an error, not a smaller image
test_go_tools_install_rejects_bad_table() {
    local table="$TEST_TEMP_DIR/table" row rc out
    for row in "ko github.com/google/ko 0.19.2" "ko github.com/google/ko . 0.19.2 extra" "# only a comment"; do
        printf '%s\n' "$row" >"$table"
        rc=0
        out="$(run_install_go_tools "$table")" || rc=$?
        assert_equals "1" "$rc" "rejected: $row"
        assert_contains "$out" "ERROR: " "an error is logged for: $row"
        assert_empty "$(command cat "$TEST_TEMP_DIR/calls")" "nothing is installed for: $row"
    done
}

# Test: test-golang-dev checks exactly the tools the image installs
test_go_tools_match_verification_script() {
    local checked installed
    checked="$(command sed -nE 's/^for tool in (.*); do$/\1/p' \
        "$PROJECT_ROOT/lib/features/lib/golang/test-golang-dev.sh" | command tr ' ' '\n' | command sort)"
    installed="$({
        go_tools_rows | command awk '{print $1}'
        echo golangci-lint
    } | command sort)"
    assert_equals "$installed" "$checked" "test-golang-dev lists every installed tool"
}

# Run all tests
run_test test_go_dev_tools "Go development tools"
run_test test_gopls_config "Gopls configuration"
run_test test_golangci_config "Golangci-lint configuration"
run_test test_golangci_install_pinned "Golangci-lint pinned install"
run_test test_golangci_unpinned_override "Golangci-lint unpinned override"
run_test test_golangci_major_guard "Golangci-lint major version guard"
run_test test_golangci_shadow_warning "Golangci-lint shadow warning"
run_test test_go_tools_table_pins "Go tools table pins exact versions"
run_test test_go_tools_no_unpinned_install "No unpinned or swallowed go install"
run_test test_go_tools_install_requests_pins "Go tools install at their pins"
run_test test_go_tools_install_failure_aborts "A failed Go tool install aborts"
run_test test_go_tools_install_retries "A failed Go tool install is retried"
run_test test_go_tools_install_skips_gopls "SKIP_LSP_INSTALL skips only gopls"
run_test test_final_checks_abort_on_failure "A broken tool fails the final checks"
run_test test_go_tools_install_keeps_unterminated_row "A last row without a newline is installed"
run_test test_final_checks_skip_gopls "Final checks skip gopls with SKIP_LSP_INSTALL"
run_test test_go_tools_install_rejects_bad_table "A bad Go tools table is rejected"
run_test test_go_tools_match_verification_script "test-golang-dev lists every installed tool"
run_test test_delve_debugger "Delve debugger"
run_test test_air_config "Air configuration"
run_test test_go_workspace "Go workspace"
run_test test_go_makefile "Makefile for Go"
run_test test_go_dev_aliases "Go dev aliases"
run_test test_protobuf_support "Protocol buffers support"
run_test test_golang_dev_verification "Golang dev verification"
run_test test_golang_startup_script_exists "Golang startup script extracted"
run_test test_golang_air_config_exists "Golang air config extracted"
run_test test_golang_verification_script_exists "Golang verification script extracted"
run_test test_golang_no_large_heredocs "No large heredocs in golang-dev.sh"

# Generate test report
generate_report
