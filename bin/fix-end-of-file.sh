#!/usr/bin/env bash
# Pre-commit hook: ensure text files end with exactly one newline.
# Strips any trailing blank lines, guarantees final '\n'. In-place fix.
# Exit 0 = clean, 1 = changes made, 2 = error (see the exit contract below).
#
# Skipped: missing paths, empty files, binary files and symlinks. A symlink
# is left alone, link and target both: pre-commit's own end-of-file-fixer
# excludes symlinks too, and the target may live outside the repo.
#
# Runs on the macOS host as well as in the container, so coreutils are
# called through the `command` builtin (PATH lookup, alias-proof) rather
# than hardcoded /usr/bin paths: macOS ships rm/mv/chmod in /bin only, and a
# missing /usr/bin/rm used to fail every commit and strand the temp file
# (#1879).
#
# Exit contract (lefthook and auto-patch.yml): 0 = clean, 1 = fixed, 2 =
# error. Each file is processed in its own subshell, so an error in one
# file is reported (naming the file) and the rest of the batch still runs;
# the hook then exits 2. The parent deliberately runs without `set -e` or
# an ERR trap: either would fire on a subshell's "fixed" status 1.
set -uo pipefail

# Status 0 = clean or skipped, 1 = fixed, 2 = error (already reported).
fix_one() {
    # A failing command under `set -e` usually exits 1, which would read
    # as "fixed", so the ERR trap maps every internal failure to 2. This
    # works only because the caller runs the subshell as a plain command:
    # in an `||`/`if` context bash ignores `set -e`, even if set inside.
    set -Ee
    local f=$1 p cmp_rc=0 grep_rc=0 mode=""
    # Not local: the EXIT trap runs after fix_one returns, out of its scope.
    # The subshell keeps it from leaking to the parent.
    tmpfile=""
    die() {
        printf 'fix-end-of-file: %s: %s\n' "$f" "$*" >&2
        exit 2
    }
    trap 'die "command failed: $BASH_COMMAND"' ERR
    # Removes a half-made temp file on any exit, including the ERR path.
    trap 'if [ -n "$tmpfile" ]; then command rm -f "$tmpfile"; fi' EXIT

    # A relative path gets a ./ prefix so a name like `-x.txt` can't be
    # read as an option, nor `a=b.txt` as an awk variable assignment.
    case $f in
        /*) p=$f ;;
        *) p=./$f ;;
    esac

    if [ -L "$p" ] || [ ! -f "$p" ] || [ ! -s "$p" ]; then
        return 0 # symlink, missing/not a regular file, or empty
    fi
    [ -r "$p" ] || die "cannot read file"
    # grep: 0 = text, 1 = binary (no match under -I), >1 = read error.
    # The empty pattern matches every line of a text file, so a file of
    # only newlines counts as text (and is truncated) rather than binary.
    command grep -Iq '' "$p" || grep_rc=$?
    [ "$grep_rc" -le 1 ] || die "cannot read file (grep status $grep_rc)"
    [ "$grep_rc" -eq 0 ] || return 0 # binary

    # `|| die` keeps the substitution in an || context: under `set -E` the
    # ERR trap would otherwise fire inside it and again for the assignment.
    tmpfile=$(command mktemp "${p}.eof.XXXXXX") || die "cannot create temp file"
    # awk reads each record (line without trailing \n); END trims trailing
    # empty records then prints the rest — `print` adds one \n per line, so
    # the file ends with exactly one newline.
    command awk '{ line[NR]=$0; n=NR } END {
        while (n > 0 && line[n] == "") n--
        for (i = 1; i <= n; i++) print line[i]
    }' "$p" >"$tmpfile"

    # cmp: 0 = same, 1 = differ, >1 = error. Branch on the status rather
    # than `if !`, which would read an error as "differs" (and skip ERR).
    command cmp -s "$p" "$tmpfile" || cmp_rc=$?
    [ "$cmp_rc" -le 1 ] || die "cmp failed (status $cmp_rc)"
    if [ "$cmp_rc" -eq 0 ]; then
        return 0 # clean; the EXIT trap removes the temp file
    fi

    # mktemp creates the file 0600; give it the original's mode only now,
    # after the write, so a read-only original can't block it. GNU
    # `stat -c` first, BSD/macOS `stat -f` as the fallback (GNU-only
    # `chmod --reference` would silently no-op on the host). Both forms'
    # stderr is dropped and the result checked: on GNU, `-f` means
    # --file-system and prints a status block that must never reach chmod.
    mode=$(command stat -c '%a' "$p" 2>/dev/null) ||
        mode=$(command stat -f '%Lp' "$p" 2>/dev/null) || mode=""
    case $mode in
        '' | *[!0-7]*) die "cannot read file mode" ;;
    esac
    command chmod "$mode" "$tmpfile"
    # Atomic rename: the original stays intact until the fixed copy
    # replaces it.
    command mv "$tmpfile" "$p"
    tmpfile=""
    echo "Fixed: $f"
    exit 1 # fixed (fix_one always runs in a subshell)
}

fixed=0
failed=0
for f in "$@"; do
    (fix_one "$f")
    rc=$?
    case $rc in
        0) ;;
        1) fixed=1 ;;
        2) failed=1 ;; # fix_one already named the file
        *)
            printf 'fix-end-of-file: %s: error (status %s)\n' "$f" "$rc" >&2
            failed=1
            ;;
    esac
done

[ "$failed" -eq 0 ] || exit 2
exit "$fixed"
