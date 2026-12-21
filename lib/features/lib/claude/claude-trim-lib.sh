#!/bin/bash
# claude-trim-lib.sh - the one whitespace trim shared by the claude libs (#2008)
#
# SOURCED, never executed; defines a single function and nothing else. Sourced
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
