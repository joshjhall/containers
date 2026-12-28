#!/usr/bin/env bash
# Check every tracked file with the lefthook tools, without skips or rewrites.
#
# The shfmt, dprint, taplo, shellcheck, rumdl and typos hooks skip when their
# tool is missing (#2081), so a developer host does not need all six. CI does:
# a hook that skipped there would report nothing and look like a pass. This
# script is what CI runs before lefthook. It fails when:
#
#   - any of the six tools is missing, or
#   - a check-only run finds a problem. The pre-commit hooks for shfmt, dprint
#     and taplo rewrite files and exit 0, so on their own they never fail CI.
#
# For shellcheck only its presence is checked: its hook already fails on findings,
# and a full-repo run is too slow for every PR, which lints changed files only.
#
# Usage: bin/check-hook-tools.sh
#   CHECK_HOOK_TOOLS_ROOT  repo to check (default: the repo holding this script)
# Exit: 0 = clean, 1 = a check failed, 2 = could not check (e.g. missing tool).
set -euo pipefail

root="${CHECK_HOOK_TOOLS_ROOT:-$(cd "$(command dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
cd "$root"

missing=""
for tool in shfmt dprint taplo shellcheck rumdl typos; do
    command -v "$tool" >/dev/null 2>&1 || missing="$missing $tool"
done
if [ -n "$missing" ]; then
    printf 'ERROR: required lint tools not found:%s\n' "$missing" >&2
    exit 2
fi

work="$(command mktemp -d)"
trap 'command rm -rf "$work"' EXIT

# list <name> <pathspec>...
# Writes the matching tracked files to $work/<name>.files.
list() {
    local name="$1" file
    shift
    command git ls-files -z -- "$@" >"$work/$name.tracked"
    while IFS= read -r -d '' file; do
        # Read as an option, a name like `--help` could turn the check off.
        case "$file" in
            -*)
                printf 'ERROR: %s: refusing a file name that starts with "-": %s\n' "$name" "$file" >&2
                exit 2
                ;;
        esac
        # git still lists a file deleted but not staged; no tool can read it.
        if [ -e "$file" ]; then printf '%s\0' "$file"; fi
    done <"$work/$name.tracked" >"$work/$name.files"
    # An empty list would check nothing and pass (or make shfmt read stdin).
    if [ ! -s "$work/$name.files" ]; then
        printf 'ERROR: %s: no tracked files to check\n' "$name" >&2
        exit 2
    fi
}

# Tracked files only: CI checks sibling repos out inside the workspace. All
# lists come first, so a bad one stops the script before any check is running.
list shfmt '*.sh' ':!tests/results/'
list dprint '*.yml' '*.yaml' '*.json'
list taplo '*.toml'
list rumdl '*.md' ':!CHANGELOG.md' ':!tests/results/'
list typos ':/'

names=()
pids=()

# start <tool> <arg>... — runs the tool over its list, in the background.
start() {
    local name="$1" # also the command: "$@" below starts with it
    command xargs -0 "$@" <"$work/$name.files" >"$work/$name.log" 2>&1 &
    names+=("$name")
    pids+=("$!")
}

start shfmt -d -i 4 -ci
start dprint check
start taplo fmt --check
start rumdl check
# --force-exclude: apply _typos.toml's excludes to explicit paths too (#1410).
start typos --force-exclude

failed=0
for i in "${!pids[@]}"; do
    if wait "${pids[$i]}"; then
        printf 'ok      %s\n' "${names[$i]}"
    else
        printf 'FAILED  %s\n' "${names[$i]}"
        command cat "$work/${names[$i]}.log"
        failed=1
    fi
done
exit "$failed"
