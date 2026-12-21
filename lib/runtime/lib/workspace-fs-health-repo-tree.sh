#!/bin/bash
# workspace-fs-health-repo-tree.sh — per-repo-tree checks for 42-workspace-fs-health.sh
#
# SOURCE-ONLY. Sourced by lib/runtime/42-workspace-fs-health.sh, never executed
# directly and never sourced by anything else. Split out of that script in issue
# #1090 purely for size. Since #922 every check takes the root's PINNED git dir
# and calls git only through fs_git (below).
#
# Everything here acts on ONE repo root and then recurses into its submodules:
# the two repairs (core.ignorecase, stale symlink attributes), the two
# diagnostics (#977 symlink xattr ELOOP, #1086 stale index.lock), and the
# repair_repo_tree walk that runs them. Which roots get walked — workspace
# discovery and dedup (workspace-fs-health-discovery.sh), linked worktrees
# (workspace-fs-health-worktrees.sh) — lives in the sibling fragments.
#
# Reads these from the caller, all defined before the source line:
#   LOG_PREFIX, FIX_ENABLED, FS_CASE_STATE, FS_HEALTH_MAX_DEPTH
#   FS_HEALTH_GIT, FS_HEALTH_STAT, FS_HEALTH_XATTR_PROBE   (injection seams)
#   fs_health_resolve, fs_health_seen, fs_health_mark_scanned
#                                 (discovery fragment; called at run time, not load time)
#
# Defines fs_health_refuse (below), which the sibling fragments also call.
#
# Runs inside the caller's process, so the caller's git-environment unset
# (#886/#894) covers every git call here too.
#
# shellcheck disable=SC2154  # globals are owned by the sourcing script

# ============================================================================
# Refusal output (issue #1959)
# ============================================================================
#
# Print one report line to stderr with printf under the C locale. Every refusal
# names paths that came off the shared mount, which means whoever can write under
# the workspace chose them, and %q is what stops them forging log lines. Under a
# UTF-8 locale, though, bash's %q leaves non-ASCII characters raw. That includes
# U+202E RIGHT-TO-LEFT OVERRIDE, which visually reorders the line in a terminal.
# Under LC_ALL=C, %q escapes every non-ASCII byte as $'\NNN'. The format string
# is printed byte-for-byte either way, so its em dashes are unaffected.
# The setting is function-local: the caller's locale comes back on return.
#
# Report lines that are not refusals use it too whenever they name such a path:
# a repo root, a tracked symlink, or a symlink target (issue #1987).
#
# Args: printf format, then its arguments
fs_health_refuse() {
    local LC_ALL=C
    command printf "$@" >&2
}

# ============================================================================
# Pinned git access (issue #922)
# ============================================================================
#
# Every git call below goes through fs_git with a git dir that was resolved ONCE
# — by discovery's trust gate, by scan_root in single scope, or by the
# containment check a walk applies to a submodule or linked worktree — instead
# of `git -C "$root"`, which re-reads "$root/.git" on every call.
#
# THE RACE THIS CLOSES. #916's gate validated where an entry's `.git` pointed,
# then every repair re-derived it from the same PATH. Anyone able to write
# under the shared workspace could leave a legitimate `.git` in place for the
# gate and swap in a `gitdir: /victim/.git` pointer before the repair ran, and
# the unattended `git config` write landed in the victim. With the git dir
# pinned, the pointer file is never read again after it was judged.
#
# `rev-parse --absolute-git-dir` returns a REALPATH (measured: both a symlinked
# `.git` and a symlinked root resolve to the physical target), so the pinned
# value carries no symlink that could later be retargeted.
#
# --work-tree pins the other half: with --git-dir alone git would take the
# work tree from core.worktree in that git dir's config, a value the shared
# mount can also write. It is spelled `.`, not "$root": git resolves a relative
# --work-tree against the directory -C already moved into, so a relative root
# (a relative PROJECT_ROOT, and every submodule root beneath it) would name
# <root>/<root>. Measured: `config` and `ls-files` tolerate that, but
# `rev-parse --show-toplevel` answers the nonexistent path, and
# repair_linked_worktrees then skipped every linked worktree without a word.
# The pinned git dir needs no such care — it is always absolute.
#
# RESIDUAL, ACCEPTED. A path is all the git CLI can be given, so this cannot
# pin an inode: replacing the pinned git dir DIRECTORY itself (rename it, put a
# symlink in its place) between pinning and use is still a redirect. That is a
# narrower act than #922's pointer swap — it must replace a whole directory,
# not edit a one-line file — and check_ignorecase re-verifies the pin
# immediately before its write (fs_health_pin_still_holds), which shrinks the
# window to the gap between two adjacent process spawns. The work-tree side
# (`ln -sfn` in check_symlinks) is not pinned at all, and needs no pin: it
# rewrites a link with the target it already has, so redirecting it changes
# nothing a reader can observe.
#
# Routed through the FS_HEALTH_GIT seam (not bare `git`) so a test can
# simulate the swap deterministically — the race cannot be won on demand
# otherwise.
#
# Args: $1 = work tree root, $2 = pinned git dir, rest = git arguments
fs_git() {
    local root="$1" git_dir="$2"
    shift 2
    "$FS_HEALTH_GIT" -C "$root" --git-dir="$git_dir" --work-tree=. "$@"
}

# Resolve a root's git dir once, physically. Echoes it; non-zero when git will
# not open the root (nothing to repair either way).
#
# Normalized through `pwd -P` (issue #1919) so the pin comes from the SAME
# resolver as every path it is later compared with — the containment shapes
# built from `pwd -P`-resolved roots, and fs_health_pin_still_holds. git's
# realpath keeps the spelling of whatever it was handed (a `gitdir:` pointer's
# text), and on a case- or normalization-insensitive mount that spelling can
# differ from getcwd's for the same directory; compared raw, a legitimate repo
# would read as "changed during the scan" on every start.
#
# Args: $1 = root
fs_health_git_dir_of() {
    local git_dir
    git_dir=$("$FS_HEALTH_GIT" -C "$1" rev-parse --absolute-git-dir 2>/dev/null) || return 1
    fs_health_physical_git_dir "$git_dir"
}

# The one place a git-reported git dir is made physical (issue #1919). Non-zero
# when it cannot be entered, which every caller already treats as "do not pin".
#
# Args: $1 = git dir as git reported it
fs_health_physical_git_dir() {
    (cd -- "$1" 2>/dev/null && pwd -P)
}

# The worktree a linked-worktree admin dir is registered to, read from its
# `gitdir` back-pointer and resolved physically (issue #1921). Echoes the
# worktree directory — the parent of the recorded `.git` — so it compares
# directly against a `pwd -P`-resolved worktree path.
#
# Physical resolution matters: the record is a path string fixed at
# registration time, so a worktree registered while the workspace was reached
# under another spelling (a symlink, a differently-named mount) would otherwise
# read as belonging to somewhere else. A relative value
# (`worktree.useRelativePaths`, git 2.48+) is relative to the admin dir.
#
# Args: $1 = admin dir. Non-zero when the back-pointer is missing, unreadable,
# does not name a `.git`, or names a directory that cannot be entered. git
# writes the record itself (LF-terminated, which $(...) strips), so any other
# byte — a stray CR included — is left in place and fails closed.
fs_health_worktree_back_pointer_of() {
    local admin="$1" recorded
    recorded=$(command cat "${admin}/gitdir" 2>/dev/null) || return 1
    [ "${recorded##*/}" = ".git" ] || return 1
    # Entering the admin dir first resolves a relative record against it; an
    # absolute one ignores the starting point.
    (cd -- "$admin" 2>/dev/null && cd -- "${recorded%/*}" 2>/dev/null && pwd -P)
}

# True while the pinned git dir is still the directory it was pinned as — no
# path component has since been replaced with a symlink. See the residual note
# above: this narrows the window before a write, it cannot close it.
#
# Both sides are `pwd -P` output: every pin is made physical when it is created
# (fs_health_physical_git_dir, issue #1919), so only a path that now resolves
# elsewhere differs — never a second spelling of the same directory.
#
# Args: $1 = pinned git dir
fs_health_pin_still_holds() {
    local now
    now=$(cd -- "$1" 2>/dev/null && pwd -P) || return 1
    [ "$now" = "$1" ]
}

# The owning repo's common dir — where a submodule's module dir or a linked
# worktree's admin dir must live for the walks to accept it. Physical, so it
# compares directly against a pinned git dir.
#
# Args: $1 = root, $2 = pinned git dir
fs_health_common_dir_of() {
    local common
    common=$(fs_git "$1" "$2" rev-parse --git-common-dir 2>/dev/null) || return 1
    # Relative output is relative to the root git was started in.
    (cd -- "$1" 2>/dev/null && cd -- "$common" 2>/dev/null && pwd -P)
}

# ============================================================================
# Repair 1: align git core.ignorecase with the actual filesystem
# ============================================================================

# Args: $1 = repo root (superproject or a submodule worktree),
#       $2 = its pinned git dir (see fs_git)
#
# The filesystem verdict is deliberately NOT re-detected per submodule: a
# submodule lives inside the superproject's worktree, so it is on the same
# mount by construction. Only the git config differs, and that is what this
# aligns — a submodule carries its own core.ignorecase, cloned from wherever it
# came from, and is equally wrong on a case-insensitive mount (#827).
check_ignorecase() {
    local root="$1" git_dir="$2"

    if [ "$FS_CASE_STATE" != "insensitive" ]; then
        return 0
    fi

    local current
    current=$(fs_git "$root" "$git_dir" config --get core.ignorecase 2>/dev/null) || true

    # Already correct — say nothing.
    if [ "$current" = "true" ]; then
        return 0
    fi

    local shown="${current:-unset}"
    # %q on the root here and below (issue #1987): in workspace scope it is a
    # discovered entry, so whoever can write under the workspace chose its name.
    fs_health_refuse '%s %q is on a case-insensitive mount\n' "$LOG_PREFIX" "$root"
    # The value is %q too: it comes from the repo's own config, which sits on
    # the same mount. Today git refuses a non-boolean core.ignorecase before
    # the scan gets here, so this is defense in depth, not a reachable leak.
    fs_health_refuse '%s git core.ignorecase is %q (incorrect for this mount)\n' "$LOG_PREFIX" "$shown"

    if [ "$FIX_ENABLED" != "true" ]; then
        command echo "$LOG_PREFIX SKIP_CASE_FIX=true — not changing it. To fix manually:" >&2
        fs_health_refuse '%s   git -C %q config core.ignorecase true\n' "$LOG_PREFIX" "$root"
        return 0
    fi

    # Last look at the pin before the one git-level WRITE this script makes
    # (issue #922). Refused loudly: a git dir that moved under a running scan
    # is exactly what an operator should hear about.
    if ! fs_health_pin_still_holds "$git_dir"; then
        fs_health_refuse '%s Warning: git dir %q changed during the scan — not writing core.ignorecase\n' "$LOG_PREFIX" "$git_dir"
        return 0
    fi

    if fs_git "$root" "$git_dir" config core.ignorecase true 2>/dev/null; then
        command echo "$LOG_PREFIX set core.ignorecase=true (opt out with SKIP_CASE_FIX=true)" >&2
    else
        command echo "$LOG_PREFIX Warning: could not write core.ignorecase (read-only .git?)" >&2
    fi
}

# ============================================================================
# Repair 2: refresh symlinks with stale filesystem attributes
# ============================================================================

# Classify a symlink's cached attributes.
#
# Args: $1 = absolute path to a symlink, $2 = its readlink target (non-empty)
# Prints the reason string and returns 0 when stale; returns 1 when healthy.
#
# Two independent arms, because the two observables decay for the same reason
# but are not known to decay together:
#
#   nlink=0    — impossible for a live symlink. A *broken* link (target does
#                not exist) still reports nlink=1, so this can never fire on
#                one, which is what makes it safe.
#
#   st_size=0  — what git actually keys on. It sizes a symlink from st_size
#                before reading the target, so a zero size makes git read zero
#                bytes and diff the link against the empty blob (issue #827
#                captured exactly that: ":120000 120000 681311eb 00000000 M").
#                A live symlink's st_size IS strlen(target), so size=0 paired
#                with a NON-EMPTY target is a self-contradiction — that pairing
#                is the whole guard, and it is why the caller resolves the
#                target before probing.
#
# #827 observed st_size=0 directly but relinked before sampling %h, so whether
# nlink had also decayed on those links is unconfirmed. Both arms are checked
# rather than assuming they move together: if they always do, the second arm
# costs one extra comparison; if they do not, it is the only thing that fires.
symlink_stale_reason() {
    local path="$1" target="$2"
    local nlink size

    # One stat for both values — the probe runs per tracked symlink per repo.
    read -r nlink size < <("$FS_HEALTH_STAT" -c '%h %s' "$path" 2>/dev/null) || return 1

    [ -n "$nlink" ] && [ -n "$size" ] || return 1

    if [ "$nlink" = "0" ]; then
        command printf '%s\n' "nlink=0"
        return 0
    fi

    if [ "$size" = "0" ] && [ -n "$target" ]; then
        # %q under the C locale (issue #1987): the target is the symlink's
        # content, which whoever wrote the link chose, and this reason string
        # is printed verbatim by the caller.
        LC_ALL=C command printf 'st_size=0, target %q\n' "$target"
        return 0
    fi

    return 1
}

# Args: $1 = repo root, $2 = display prefix for log lines ("" for the
#       superproject, "containers/" for a submodule) so a path is unambiguous
#       once several roots are in play, $3 = pinned git dir (see fs_git).
check_symlinks() {
    local root="$1" label_prefix="$2" git_dir="$3"
    local rel path target reason

    # Enumerate tracked symlinks straight from the index (mode 120000). Far
    # cheaper and more precise than walking the worktree, and it inherently
    # skips ignored/untracked links we have no business touching. `ls-files -s`
    # emits "<mode> <sha> <stage>\tpath", so the awk below splits on the tab to
    # keep paths containing spaces intact.
    #
    # This stops at a 160000 gitlink and does NOT descend into submodules —
    # that is the #827 bug. The caller supplies each submodule worktree as its
    # own root instead.
    while IFS= read -r rel; do
        [ -n "$rel" ] || continue
        path="${root}/${rel}"

        [ -L "$path" ] || continue

        # Resolve the target BEFORE the staleness probe: the st_size arm is only
        # meaningful against a non-empty target, and a link we cannot read is
        # one we must not rewrite.
        target=$(/usr/bin/readlink "$path" 2>/dev/null) || continue
        [ -n "$target" ] || continue

        reason=$(symlink_stale_reason "$path" "$target") || continue

        # %q for every name below (issue #1987): the tracked path, its root,
        # and the link target all came off the mount. `reason` is already
        # escaped by symlink_stale_reason, so it goes through %s.
        fs_health_refuse '%s %q: stale symlink attributes (%s)\n' \
            "$LOG_PREFIX" "${label_prefix}${rel}" "$reason"

        if [ "$FIX_ENABLED" != "true" ]; then
            command echo "$LOG_PREFIX SKIP_CASE_FIX=true — not repairing. To fix manually:" >&2
            fs_health_refuse '%s   ln -sfn %q %q\n' "$LOG_PREFIX" "$target" "$path"
            continue
        fi

        # -n is load-bearing: without it, relinking a symlink that points at a
        # directory would create the new link *inside* that directory.
        # The target is unchanged, so content and git blob identity are intact.
        if /usr/bin/ln -sfn "$target" "$path" 2>/dev/null; then
            fs_health_refuse '%s refreshed %q -> %q\n' "$LOG_PREFIX" "${label_prefix}${rel}" "$target"
        else
            fs_health_refuse '%s Warning: could not refresh %q (read-only mount?)\n' \
                "$LOG_PREFIX" "${label_prefix}${rel}"
        fi
    done < <(fs_git "$root" "$git_dir" ls-files -s 2>/dev/null |
        /usr/bin/awk -F'\t' '$1 ~ /^120000 / { print $2 }')

    return 0
}

# ============================================================================
# Symlink xattr ELOOP diagnostic (issue #977)
# ============================================================================
#
# DIAGNOSES ONLY — REPAIRS NOTHING. That is the whole design, not a shortcoming.
#
# On the virtiofs lower backing /workspace, llistxattr(2) returns ELOOP (40) for
# any symlink. BuildKit's context sender calls it on every path it walks, so
# `docker build` from the repo root dies before a single build step:
#
#   error from sender: failed to xattr .codegraph:
#     too many levels of symbolic links
#
# The real fix is --xattr-none on the bindfs overlay (lib/runtime/lib/
# setup-bindfs.sh), which makes bindfs answer with EOPNOTSUPP instead of
# relaying the ELOOP. But that is applied at ENTRYPOINT, so it only takes effect
# after a container RESTART and only on an image built after the fix. This probe
# exists for the gap: on a pre-fix image, or before the restart, it converts a
# cryptic BuildKit error into a named condition with the workaround attached.
#
# WHY THIS IS NOT PART OF check_symlinks(). It is a different failure class from
# the #827/#882 stale-attribute decay, and conflating them would do harm rather
# than nothing. That decay keys on nlink=0 / st_size=0 and is repaired by
# relinking. These symlinks report perfectly healthy metadata (nlink=1, size=9),
# and relinking provably does NOT help: a symlink created seconds ago inside the
# repo fails identically, because the condition belongs to the mount, not to the
# link. Folding this into symlink_stale_reason() would therefore misclassify it
# AND trigger a rewrite that cannot fix it.
#
# Args: $1 = repo root, $2 = display prefix for log lines,
#       $3 = pinned git dir (see fs_git).
check_symlink_xattr() {
    local root="$1" label_prefix="$2" git_dir="$3"
    local rel candidate qroot rc=0

    # Probing ONE symlink is enough — the condition belongs to the mount, not to
    # any individual link, so probing every one would buy the same answer at a
    # syscall apiece. But it must be one that is actually a live symlink ON DISK:
    # the index and the working tree can disagree, and the entry that happens to
    # sort first is not guaranteed to be the live one. This repo's own documented
    # workaround for #977 REMOVES the tracked symlinks to get a build through, so
    # "in the index, absent from disk" is a state we actively tell people to
    # create. Keying the bail on the first entry alone would go silent there
    # while the remaining links still trip the condition — a false negative on an
    # affected repo, which is worse than no diagnostic at all.
    #
    # So: walk the tracked symlinks and stop at the first LIVE one. Costs one
    # lstat per dead entry, and in the healthy case still stops at entry 1.
    while IFS= read -r candidate; do
        [ -n "$candidate" ] || continue
        if [ -L "${root}/${candidate}" ]; then
            rel="$candidate"
            break
        fi
    done < <(fs_git "$root" "$git_dir" ls-files -s 2>/dev/null |
        /usr/bin/awk -F'\t' '$1 ~ /^120000 / { print $2 }')

    # No tracked symlink is live on disk — nothing this condition could affect.
    [ -n "$rel" ] || return 0

    if [ -n "$FS_HEALTH_XATTR_PROBE" ]; then
        "$FS_HEALTH_XATTR_PROBE" "${root}/${rel}" >/dev/null 2>&1 || rc=$?
    else
        command -v python3 >/dev/null 2>&1 || return 0
        python3 -c 'import os,sys
try:
    os.listxattr(sys.argv[1], follow_symlinks=False)
except OSError as e:
    sys.exit(1 if e.errno == 40 else 2)
except Exception:
    sys.exit(2)' "${root}/${rel}" >/dev/null 2>&1 || rc=$?
    fi

    # Healthy (0) and indeterminate (2) are both SILENT. This script is quiet
    # when it has nothing to say, and a probe that cannot run is not evidence of
    # the condition — reporting on 2 would cry wolf wherever python3 is absent.
    [ "$rc" = "1" ] || return 0

    # %q on the tracked path and the root (issue #1987): both came off the mount.
    fs_health_refuse '%s %q: symlink xattr returns ELOOP — docker builds from this root will fail (issue #977)\n' \
        "$LOG_PREFIX" "${label_prefix}${rel}"
    command echo "$LOG_PREFIX   BuildKit aborts with: error from sender: failed to xattr ... too many levels of symbolic links" >&2
    command echo "$LOG_PREFIX   Fixed by the bindfs --xattr-none overlay, which applies on container RESTART." >&2
    # The null separator is emitted as `printf "%s%c", $2, 0` and NOT as the
    # obvious `printf "%s\0", $2`: mawk (the default awk in these images)
    # silently DROPS a literal \0 from the format string, so that spelling
    # concatenates every path into one unsplittable argument and `xargs -0 rm`
    # then removes nothing at all — quietly, for every path, not just the ones
    # with spaces. `%c` with a 0 argument emits a real NUL on both mawk and
    # gawk. Verified by test_xattr_report_workaround_survives_a_path_with_spaces,
    # which RUNS this emitted line rather than pattern-matching it.
    # The remedy keeps echo with a pre-quoted root rather than going through
    # fs_health_refuse: its awk program is full of printf directives (%s%c)
    # that would collide with the format string.
    qroot=$(LC_ALL=C command printf '%q' "$root")
    command echo "$LOG_PREFIX   Until then, build with the tracked symlinks temporarily removed:" >&2
    command echo "$LOG_PREFIX     git -C $qroot ls-files -s | command awk -F'\\t' '\$1 ~ /^120000 / { printf \"%s%c\", \$2, 0 }' | xargs -0 rm -f" >&2
    command echo "$LOG_PREFIX     <run the build>, then: git -C $qroot checkout -- ." >&2

    return 0
}

# ============================================================================
# Diagnostic: stale index.lock left by a misreported rename (issue #1086)
# ============================================================================

# A lock older than this is not a live git operation. Index writes hold the
# lock for milliseconds; even a large rebase or `git add` of a big tree is done
# well inside ten minutes.
FS_HEALTH_INDEX_LOCK_STALE_SECS=600

# On Docker Desktop virtiofs, rename(2) is occasionally misreported: `mv
# index.lock index` returns an error although `index` already holds the new
# content, and `index.lock` then REAPPEARS and persists with those same bytes.
# Git's next exclusive create of the lock fails, and every later write dies with
# "Unable to create '.git/index.lock': File exists".
#
# Measured in-container with a probe that mirrors git's index write (exclusive
# create, write, rename over index), anomalies per 10,000 cycles:
#
#   raw virtiofs (bindfs unmounted in a private mount ns)         6, 10
#   bindfs overlay, current options                               18
#   bindfs + entry_timeout=0,attr_timeout=0,negative_timeout=0    22
#
# So the defect lives in the virtiofs layer, NOT in bindfs: disabling the FUSE
# caches does not help, and neither does BINDFS_SKIP_PATHS — the raw mount
# underneath fails the same way. Nothing in this image can make the rename
# reliable, which is why this is a DIAGNOSTIC and not a repair.
#
# It deliberately does not delete the lock. A lock can belong to a git process
# in another container sharing the mount, which no process check here can see,
# and the index next to a phantom lock may itself be damaged (#1086 once
# observed an emptied index staging every tracked file as a deletion) — removing
# the lock silently would let the next commit record that damage.
#
# Age, not pgrep, decides "stale": the hourly cron leg cannot attribute a git
# process to one repo, and the mtime answers the question on both legs.
#
# Args: $1 = repo root, $2 = its pinned git dir. No display prefix: the lock
#       path is reported absolute.
check_stale_index_lock() {
    local root="$1" git_dir="$2"
    local lock quoted qroot mtime now age

    # The pinned git dir, not "$root/.git": in a linked worktree or submodule
    # .git is a FILE, and the lock lives in the git dir it points at.
    [ -n "$git_dir" ] || return 0
    lock="${git_dir}/index.lock"
    [ -e "$lock" ] || return 0

    mtime=$("$FS_HEALTH_STAT" -c '%Y' "$lock" 2>/dev/null) || return 0
    case "$mtime" in
        '' | *[!0-9]*) return 0 ;;
    esac
    now=$(/usr/bin/date +%s)
    age=$((now - mtime))
    # A future mtime (host/VM clock skew) gives a negative age and reads as
    # fresh. That errs toward silence, which is the safe side for advice that
    # ends in an rm.
    [ "$age" -ge "$FS_HEALTH_INDEX_LOCK_STALE_SECS" ] || return 0

    # %q everywhere the path is printed: the pasteable commands survive spaces
    # and quotes, and control characters in a crafted submodule path reach the
    # terminal escaped rather than raw.
    # LC_ALL=C for the same reason as fs_health_refuse: under a UTF-8 locale
    # %q would leave bidi controls in the path raw (issue #1959).
    quoted=$(LC_ALL=C command printf '%q' "$lock")
    qroot=$(LC_ALL=C command printf '%q' "$root")

    command echo "$LOG_PREFIX stale git index lock (${age}s old): $quoted (issue #1086)" >&2
    command echo "$LOG_PREFIX   Git writes will fail with \"Unable to create '$quoted': File exists\"." >&2
    command echo "$LOG_PREFIX   Likely cause: the virtiofs host mount misreported a rename (Docker Desktop on macOS)." >&2
    command echo "$LOG_PREFIX   If no git command is running against this repo, remove it:" >&2
    command echo "$LOG_PREFIX     rm -f -- $quoted" >&2
    command echo "$LOG_PREFIX   Then check 'git -C $qroot status' BEFORE committing. If every tracked file shows" >&2
    command echo "$LOG_PREFIX   as a staged deletion, the index was emptied: rebuild it with 'git -C $qroot reset'" >&2
    command echo "$LOG_PREFIX   (keeps the working tree) — committing it would delete the whole tree." >&2

    return 0
}

# ============================================================================
# Repo traversal: superproject + every initialized submodule, recursively
# ============================================================================

# Run both repairs against one root, then recurse into its submodules.
#
# Args: $1 = repo root, $2 = display prefix for log lines, $3 = current depth,
#       $4 = the root's pinned git dir (see fs_git)
#
# Written as a manual gitlink walk rather than `git submodule foreach
# --recursive` on purpose: foreach spawns a shell per submodule, and both its
# failure semantics and its noise on uninitialized entries would need extra
# containment to satisfy "never fatal to startup, silent when healthy". This
# reuses the same `ls-files -s` idiom the symlink repair already relies on and
# keeps every failure path a local `continue`.
repair_repo_tree() {
    local root="$1" label_prefix="$2" depth="$3" git_dir="$4"
    local rel sub_root sub_resolved sub_git_dir common_dir root_resolved

    check_ignorecase "$root" "$git_dir"
    check_symlinks "$root" "$label_prefix" "$git_dir"
    check_symlink_xattr "$root" "$label_prefix" "$git_dir"
    check_stale_index_lock "$root" "$git_dir"

    # Containment backstop, not an expected condition.
    [ "$depth" -lt "$FS_HEALTH_MAX_DEPTH" ] || return 0

    # Where this repo keeps its submodules' git dirs. Resolved once per root, and
    # from the PINNED git dir, so the containment check below measures against
    # the repo that was validated rather than whatever "$root/.git" says now.
    common_dir=$(fs_health_common_dir_of "$root" "$git_dir") || common_dir=""

    # The physical root, for the symlinked-gitlink refusal below.
    root_resolved=$(fs_health_resolve "$root")

    while IFS= read -r rel; do
        [ -n "$rel" ] || continue
        sub_root="${root}/${rel}"

        # The gitlink is in the index whether or not the submodule was ever
        # initialized. An uninitialized (or empty) one has no .git, and this
        # single check is what makes it a silent non-event — no warning, no
        # error, nothing to fix. A submodule worktree's .git is a *file*
        # pointing into the superproject's .git/modules, so test -e, not -d.
        [ -e "${sub_root}/.git" ] || continue

        # Dedup is BIDIRECTIONAL (issue #828). Claiming the path stops depth-1
        # discovery from later emitting it as an independent top-level project;
        # the seen-check stops the reverse, where discovery got there first and
        # this walk would repair it a second time. Which of the two runs first
        # is decided by readdir order, so only checking one direction leaves the
        # duplicate to chance.
        sub_resolved=$(fs_health_resolve "$sub_root")

        # The gitlink path must BE where the index says it is (issue #922) —
        # the depth-1 symlink refusal, applied to the walk. A gitlink path
        # replaced with a symlink to another repository resolves INTO that
        # repository, and its own `.git` then matches the `<sub>/.git` shape
        # below by construction, so the containment check alone would accept
        # it and hand it the write. Any symlinked component of the path makes
        # the physical path differ from <root>/<rel>, which refuses it.
        #
        # Byte-for-byte on purpose (issue #1919). On Docker Desktop's VirtioFS
        # getcwd returns the spelling the lookup used — case and Unicode form
        # alike — so both sides carry the index's spelling of <rel> and agree.
        # An inode (-ef) or case-folded match would also accept `sub` -> `SUB`
        # on a case-sensitive mount, the redirect this check exists to refuse.
        if [ "$sub_resolved" != "${root_resolved}/${rel}" ]; then
            # %q throughout: every path here came off the shared mount, and
            # these refusals fire exactly when that mount is hostile — a crafted
            # name must not reach the operator's terminal raw (cf.
            # check_stale_index_lock).
            fs_health_refuse '%s %q: submodule path resolves to %q, not inside the repo that owns it — not repairing\n' \
                "$LOG_PREFIX" "${label_prefix}${rel}" "$sub_resolved"
            continue
        fi

        fs_health_seen "$sub_resolved" && continue

        # Pin the submodule's git dir ONCE, and only if it belongs to this repo
        # (issue #922). A submodule's `.git` is a `gitdir:` pointer sitting in
        # the superproject's work tree — the same file-plant #916 gated at depth
        # 1, reached here with no gate at all before. Its git dir is legitimately
        # one of these shapes:
        #
        #   <sub>/.git                    an old-style, never-absorbed submodule
        #   <git dir>/modules/<name>      absorbed; nested ones stack modules/
        #   <common>/modules/<name>       the same, seen from a linked worktree
        #                                 whose submodule was absorbed by the
        #                                 main checkout
        #
        # (A submodule initialized INSIDE a linked worktree keeps its module dir
        # under that worktree's own git dir — <common>/worktrees/<id>/modules —
        # which is why the per-root git dir is accepted, not only the common one.)
        #
        # Anything else is a pointer out of the repo that owns the gitlink, and
        # following it would hand the write to whatever it names.
        sub_git_dir=$(fs_health_git_dir_of "$sub_root") || continue
        case "$sub_git_dir" in
            "${sub_resolved}/.git") ;;
            "${git_dir}/modules/"*) ;;
            "${common_dir:-/nonexistent}/modules/"*) ;;
            *)
                fs_health_refuse '%s %q: submodule git dir %q is outside the repo that owns it — not repairing\n' \
                    "$LOG_PREFIX" "${label_prefix}${rel}" "$sub_git_dir"
                continue
                ;;
        esac

        # Claimed only AFTER the pin is accepted, so a refusal here does not
        # also stop depth-1 discovery from judging the same directory itself.
        fs_health_mark_scanned "$sub_resolved"

        # The RESOLVED path, as depth-1 hands scan_root, so nothing after the
        # check above re-dereferences the gitlink path.
        repair_repo_tree "$sub_resolved" "${label_prefix}${rel}/" "$((depth + 1))" "$sub_git_dir"
    done < <(fs_git "$root" "$git_dir" ls-files -s 2>/dev/null |
        /usr/bin/awk -F'\t' '$1 ~ /^160000 / { print $2 }')

    return 0
}
