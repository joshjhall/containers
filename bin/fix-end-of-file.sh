#!/usr/bin/env bash
# Pre-commit hook: ensure text files end with exactly one newline.
# Strips any trailing blank lines, guarantees final '\n'. In-place fix.
# Exit 1 = changes made, exit 0 = clean.
#
# Runs on the macOS host as well as in the container, so coreutils are
# called through the `command` builtin (PATH lookup, alias-proof) rather
# than hardcoded /usr/bin paths: macOS ships rm/mv/cp in /bin only, and a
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
    # Give the temp file the original's mode (mktemp creates it 0600);
    # `cp -p` is portable where GNU `chmod --reference` is not, and the
    # redirect below truncates the file without resetting that mode.
    command cp -p "$f" "$tmpfile"
    # awk reads each record (line without trailing \n); END trims trailing
    # empty records then prints the rest — `print` adds one \n per line, so
    # the file ends with exactly one newline.
    command awk '{ line[NR]=$0; n=NR } END {
        while (n > 0 && line[n] == "") n--
        for (i = 1; i <= n; i++) print line[i]
    }' "$f" >"$tmpfile"

    if ! command cmp -s "$f" "$tmpfile"; then
        # Atomic rename: the original stays intact until the fixed copy
        # replaces it, and a symlink is replaced rather than written through.
        command mv "$tmpfile" "$f"
        echo "Fixed: $f"
        fixed=1
    else
        command rm -f "$tmpfile"
    fi
    tmpfile=""
done

exit "$fixed"
