#!/bin/bash
# claude-trim-lib.sh - the one trim / unquote / list split shared by the claude
#                      libs and scripts (#2008)
#
# SOURCED, never executed; defines functions and nothing else. Sourced
# by claude-plugin-lib.sh and claude-mcp-lib.sh from their own directory (both
# are sourced standalone — claude-plugins-repair loads only the plugin lib, and
# the tests load each lib on its own), so neither can borrow the other's copy.
# claude-skills-lib.sh gets it through claude-plugin-lib.sh, which it already
# requires. Before #2008 the mcp lib carried a private duplicate (_mcp_trim).

# Trim leading and trailing whitespace from a value.
#
# Parameter expansion only, for two reasons. It forks no process — this runs
# once per list entry on every boot — and, unlike the `echo "$x" | xargs` idiom
# it replaces (#943), it does not INTERPRET the value: `xargs` processes quotes
# and backslashes, so a name containing either came back mangled rather than
# merely trimmed, and an apostrophe aborted with "unmatched single quote".
# Everything between the first and last non-space character is preserved
# byte-for-byte.
#
# Usage: name=$(_trim "$name")
_trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    command printf '%s' "$s"
}

# Strip one pair of matching outer quotes ('x' or "x") from a value. The old
# xargs trim did this as a side effect, and an env file passed through
# `docker run --env-file` keeps quotes literally, so `'github'` must still
# resolve. Only a matching pair at both ends is removed; inner quotes stay.
_unquote() {
    local s="$1"
    if [ "${#s}" -ge 2 ]; then
        case "$s" in
            \'*\') s="${s:1:${#s}-2}" ;;
            \"*\") s="${s:1:${#s}-2}" ;;
        esac
    fi
    command printf '%s' "$s"
}

# Strip one pair of quotes wrapping a whole list value, then trim. An env file
# usually quotes the full value (`CLAUDE_MCPS="github,codegraph"`), and
# `docker run --env-file` keeps those quotes, so they must go before the comma
# split or each half keeps a lone quote (#2010). When the same quote char also
# appears inside, the value is per-entry quoting (`'a','b'`), not one wrapped
# list, so it is left for the per-entry _unquote. A value with no wrapping
# pair is returned untouched.
_unquote_list() {
    local s inner
    s=$(_trim "$1")
    inner=$(_unquote "$s")
    if [ "$inner" != "$s" ] && [[ "$inner" != *"${s:0:1}"* ]]; then
        _trim "$inner"
    else
        command printf '%s' "$1"
    fi
}

# Turn the newlines of a multi-line list (a YAML block scalar, say) into commas:
# `read` stops at the first newline, so later lines would otherwise be lost, and
# for the CLAUDE_DISABLED_PLUGINS deny-list that means failing open. Once
# an MCP entry has a header (name=url|Header:Value) a line break continues it, and
# only a comma starts the next entry: a wrapped token must never become an entry
# of its own, which would be logged and handed to npx as a package name.
_lines_to_commas() {
    case "$1" in
        *$'\n'*)
            command printf '%s' "$1" | command sed -z \
                -e 's/[[:space:]]*\n[[:space:]]*|/|/g' \
                -e ':join' -e 's/\(|[^,\n]*\)\n[[:space:]]*/\1 /' -e 'tjoin' \
                -e 's/\n/,/g'
            ;;
        *) command printf '%s' "$1" ;;
    esac
}

# Split a comma-separated list of names into clean entries, one per line: each
# is trimmed and loses one pair of wrapping quotes; empty entries are dropped.
# A newline separates entries too.
#
# Usage: mapfile -t items < <(_split_list "$list")
_split_list() {
    local -a items
    local item
    IFS=',' read -ra items <<<"$(_lines_to_commas "$(_unquote_list "$1")")"
    for item in "${items[@]}"; do
        item=$(_trim "$(_unquote "$(_trim "$item")")")
        [ -z "$item" ] || command printf '%s\n' "$item"
    done
}
