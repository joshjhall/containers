#!/bin/bash
# go-tools.txt pin updates for update-versions.sh
#
# Usage: sourced by update-versions/updaters.sh, which provides sed_inplace and
# the RC_* codes. Not standalone.

# bump_go_tool_pin - Rewrite one tool's version in golang-dev's tool table.
#
# Arguments:
#   $1 - Path to go-tools.txt (BINARY MODULE SUBDIR VERSION rows)
#   $2 - Binary name
#   $3 - New version, already passed by validate_version
#
# Returns:
#   0 when the row is rewritten, RC_NO_UPDATER_CASE when the table has no row
#   for the tool, RC_UPDATE_FAILED when the write fails.
bump_go_tool_pin() {
    local table="$1" tool="$2" latest="$3"

    if ! command grep -qE "^${tool} +[^ ]+ +[^ ]+ +[^ ]+\$" "$table"; then
        echo -e "${RED}    ERROR: No go-tools.txt row for: $tool${NC}" >&2
        return "$RC_NO_UPDATER_CASE"
    fi
    sed_inplace "s/^\(${tool}  *[^ ][^ ]*  *[^ ][^ ]*  *\)[^ ][^ ]*\$/\1$latest/" "$table" || return "$RC_UPDATE_FAILED"
}
