#!/usr/bin/env bash
# Pre-commit hook: ensure text files end with exactly one newline.
# Strips any trailing blank lines, guarantees final '\n'. In-place fix.
# Exit 1 = changes made, exit 0 = clean.
#
# Runs on the macOS host as well as in the container, so coreutils are
# called through the `command` builtin (PATH lookup, alias-proof) rather
# than hardcoded /usr/bin paths: macOS ships rm/mv/cat in /bin only, and a
# missing /usr/bin/rm used to fail every commit and strand the temp file
# (#1879).
set -euo pipefail

tmpfile=""
trap '[ -n "$tmpfile" ] && command rm -f "$tmpfile"' EXIT

fixed=0
for f in "$@"; do
    [ -f "$f" ] || continue
    [ -s "$f" ] || continue                         # skip empty
    command grep -Iq . "$f" 2>/dev/null || continue # skip binary

    tmpfile=$(command mktemp "${f}.eof.XXXXXX")
    # awk reads each record (line without trailing \n); END trims trailing
    # empty records then prints the rest — `print` adds one \n per line, so
    # the file ends with exactly one newline.
    command awk '{ line[NR]=$0; n=NR } END {
        while (n > 0 && line[n] == "") n--
        for (i = 1; i <= n; i++) print line[i]
    }' "$f" >"$tmpfile"

    if ! command cmp -s "$f" "$tmpfile"; then
        # Rewrite in place rather than mv: keeps the file's mode, owner and
        # inode without GNU-only `chmod --reference`.
        command cat "$tmpfile" >"$f"
        echo "Fixed: $f"
        fixed=1
    fi
    command rm -f "$tmpfile"
    tmpfile=""
done

exit "$fixed"
