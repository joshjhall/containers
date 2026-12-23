#!/bin/bash
# Installs the pinned Go tools listed in go-tools.txt.
#
# Sourced by golang-dev.sh, which provides log_command, log_message, log_error
# and retry_with_backoff, and exports GOBIN.

# install_go_tools - `go install` every row of a tool table at its pinned version
#
# Arguments:
#   $1 - Table of BINARY MODULE SUBDIR VERSION rows (see go-tools.txt)
#   $2 - go binary (default: /usr/local/bin/go)
#
# Returns:
#   0 when every tool is installed, 1 at the first bad row or failed install.
#   gopls is skipped, with a log line, when SKIP_LSP_INSTALL=true.
install_go_tools() {
    local table="$1" go_bin="${2:-/usr/local/bin/go}"
    local binary module subdir version extra package
    local rows=0

    # The table is on fd 3 so that an install can't read rows from stdin. The
    # second test keeps a last row that has no newline.
    while read -r binary module subdir version extra <&3 || [ -n "$binary" ]; do
        case "$binary" in
            "" | "#"*) continue ;;
        esac
        if [ -z "$version" ] || [ -n "$extra" ]; then
            log_error "Malformed row for '${binary}' in ${table}"
            return 1
        fi
        rows=$((rows + 1))

        if [ "$binary" = "gopls" ] && [ "${SKIP_LSP_INSTALL:-false}" = "true" ]; then
            log_message "Skipping gopls (SKIP_LSP_INSTALL=true)"
            continue
        fi

        package="$module"
        [ "$subdir" = "." ] || package="${module}/${subdir}"
        # Retries cover module proxy errors. A compile error is retried too: go's
        # exit code doesn't tell them apart, and the build still fails.
        if ! log_command "Installing ${binary} ${version}" \
            retry_with_backoff "$go_bin" install "${package}@v${version}"; then
            log_error "Failed to install ${binary} (${package}@v${version})"
            return 1
        fi
    done 3<"$table"

    if [ "$rows" -eq 0 ]; then
        log_error "No Go tools listed in ${table}"
        return 1
    fi
}
