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
# for the CLAUDE_DISABLED_PLUGINS deny-list that means failing open.
#
# Except when the list carries MCP headers (name=url|Header:Value). There a line
# break may be a wrapped header or a new entry, and guessing wrong sends one
# server's token to another or hands it to npx as a package name. So only the
# first line is used, as before #2008, with a warning that prints no values.
_lines_to_commas() {
    local s="$1"
    # A trailing newline alone is not a second line
    [[ "$s" == *$'\n'* ]] && s=$(_trim "$s")
    case "$s" in
        *$'\n'*'|'* | *'|'*$'\n'*)
            echo "  ⚠ A list with |Header:Value entries must be on one line, separated by commas — ignoring every line after the first" >&2
            command printf '%s' "${s%%$'\n'*}"
            ;;
        *) command printf '%s' "${s//$'\n'/,}" ;;
    esac
}

# Split a comma-separated list of names into clean entries, one per line: each
# is trimmed and loses one pair of wrapping quotes; empty entries are dropped.
# A newline separates entries too (see _lines_to_commas).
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

# Name of an MCP list entry that is safe to log. A header value split at a comma
# or newline arrives as an entry of its own and may be part of a token, so only
# text that looks like a name (quotes included, to show a quoting mistake) is
# printed: cut at the first `|`, `:` or whitespace, hidden if anything else is
# left in it, such as the `=` or `+` of base64.
# Usage: echo "unknown MCP '$(_loggable_name "$entry")'"
_loggable_name() {
    local name="$1"
    # name=url: the name is what precedes the `=`
    case "$name" in
        *=http://* | *=https://*) name="${name%%=*}" ;;
    esac
    name="${name%%[|:[:space:]]*}"
    case "$name" in
        *[!a-zA-Z0-9_./@\'\"-]*) command printf '(hidden)' ;;
        *) command printf '%s' "$name" ;;
    esac
}
