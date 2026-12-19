#!/usr/bin/env bash
# Pre-commit hook: ensure text files end with exactly one newline.
# Strips any trailing blank lines, guarantees final '\n'. In-place fix.
# Exit 1 = changes made, exit 0 = clean.
#
# Runs on the macOS host as well as in the container, so coreutils are
# called through the `command` builtin (PATH lookup, alias-proof) rather
# than hardcoded /usr/bin paths: macOS ships rm/mv/chmod in /bin only, and a
# missing /usr/bin/rm used to fail every commit and strand the temp file
# (#1879).
set -euo pipefail

# Exit contract (lefthook and auto-patch.yml): 0 = clean, 1 = fixed, any
# other status = error. A failing command under `set -e` usually exits 1,
# which would read as "fixed", so map every internal failure to 2. The
# EXIT trap still runs afterwards and removes a half-made temp file.
tmpfile=""
trap 'exit 2' ERR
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

    # cmp: 0 = same, 1 = differ, >1 = error. Branch on the status rather
    # than `if !`, which would read an error as "differs" (and skip ERR).
    cmp_rc=0
    command cmp -s "$f" "$tmpfile" || cmp_rc=$?
    [ "$cmp_rc" -le 1 ] || exit 2
    if [ "$cmp_rc" -eq 1 ]; then
        # mktemp creates the file 0600; give it the original's mode only
        # now, after the write, so a read-only original can't block it.
        # GNU `stat -c` first, BSD/macOS `stat -f` as the fallback (GNU-only
        # `chmod --reference` would silently no-op on the host). `-L` reads
        # a symlink's target, not the link's own 0777.
        command chmod "$(command stat -L -c '%a' "$f" 2>/dev/null ||
            command stat -L -f '%Lp' "$f")" "$tmpfile"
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
