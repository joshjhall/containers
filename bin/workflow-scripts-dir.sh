#!/usr/bin/env bash
# workflow-scripts-dir.sh — resolve the librarian `workflow` plugin's bundled
# `scripts/` directory for the justfile's golem/worktree recipes (#609).
#
# The golem/worktree flow's canonical scripts (worktree-new.sh, worktree-rm.sh,
# golem-status.sh, golem-attach.sh, golem-watch.sh, …) live in the `workflow`
# plugin of the `librarian` marketplace, so they run on host / bare Linux /
# inside a devcontainer WITHOUT `just`. Skills invoke them via the
# `${CLAUDE_PLUGIN_ROOT}` env var that Claude Code injects at runtime.
#
# `just` recipes run OUTSIDE Claude Code, where `${CLAUDE_PLUGIN_ROOT}` is unset,
# so the thin-wrapper recipes need their own way to find that same directory.
# This helper is that just-side analogue: it prints the absolute PHYSICAL path
# (symlinks resolved — #1907) to the bundled `scripts/` dir on stdout (exit 0),
# or prints guidance to stderr and exits 1 when the plugin can't be located.
#
# Resolution order (first hit wins):
#   1. $WORKFLOW_SCRIPTS_DIR        explicit override (testing / unusual layouts)
#   2. $CLAUDE_PLUGIN_ROOT/scripts  when a recipe is run from within Claude Code
#   3. pinned container install     /opt/librarian/plugins/workflow/scripts
#                                   (the signed tarball baked at build — #608/#671;
#                                   root-owned, so the runtime user cannot modify it)
#   4. newest installed cache       ~/.claude/plugins/cache/librarian/workflow/*/scripts
#                                   (highest version dir wins; this is where the
#                                   pinned local-marketplace install lands — #608)
#   5. dev mount                    /workspace/librarian/plugins/workflow/scripts
#                                   (the temporary ../../librarian compose mount
#                                   used until librarian has its own devcontainer)
#
# A directory only counts as a hit when it actually contains the bundled scripts
# (config.sh is the source-of-truth sibling every script sources), so a stale
# empty dir never shadows a real one further down the list.
#
# Trust boundary (#667): the justfile `exec bash`es the scripts in the resolved
# dir, so a resolved dir is accepted only when it is TRUSTED — owned by root or
# the invoking user AND not group/world-writable. A root-owned tree (the
# build-baked /opt/librarian) is at least as trustworthy as a user-owned one,
# since the non-root user cannot modify it; any OTHER owner, or a group/world
# write bit, is refused (#1020). That closes the theme surfaced by
# #609's review: a cache "version" dir, an env-override, or a shared dev mount
# that an attacker can write into would otherwise be exec'd. A distrusted source
# does not hard-fail; it is skipped so a trusted source further down the list
# still wins (a trusted lower-priority dir beats an untrusted higher-priority
# one).
#
# The gate also covers what is INSIDE the dir (#1026): a 0755 dir holding a
# 0666 config.sh, a 0775 sibling script, or a symlink to a writable file is
# just as exec-able by another principal, so any entry beneath the candidate
# (up to 3 levels, symlinks judged by their target) that is foreign-owned or
# group/world-writable distrusts the whole dir, as does any entry deeper than
# the scan reaches. /opt/librarian is normalized with `chmod -R go-w` at build;
# the cache, $CLAUDE_PLUGIN_ROOT, the override, and the dev mount get no such
# normalization, hence the per-entry check.
#
# Judging a symlink by its target's owner/mode says nothing about the dirs that
# CONTAIN that target (#1045): a link to our own 0644 file in /tmp passes the
# mode check, yet anyone can delete and re-plant that file. So every symlink
# beneath the candidate must stay INSIDE it at every hop — its link text must be
# relative with no `..` — or the whole dir is distrusted. Real candidates are
# flat trees with no symlinks, so this costs nothing in practice.
#
# Every candidate is resolved ONCE to its physical path (`cd -P` + `pwd -P`),
# and that path is what every check judges AND what is printed (#1907). The
# original spelling may route through a symlinked ANCESTOR ($CLAUDE_PLUGIN_ROOT,
# a WORKFLOW_SCRIPTS_DIR component, the dev mount) that the checks never vet;
# if such a link sits somewhere another principal can write, they could
# repoint it after the gate passed and the justfile would exec a different
# tree. Printing the physical path means the exec'd tree is the vetted one,
# and all scans share one root. (Ancestor DIRS of the physical path are not
# vetted: real ones such as a 0775 ~/.claude under a per-user group would
# refuse legitimate installs.)
#
# Usage: workflow-scripts-dir.sh        # prints the dir, or fails with guidance
#        scripts="$(workflow-scripts-dir.sh)"
set -euo pipefail

# A candidate is valid only if it holds the bundled scripts. config.sh is sourced
# by every other script, so its presence is the cheapest reliable marker.
is_scripts_dir() {
    [ -n "${1:-}" ] && [ -f "$1/config.sh" ]
}

# A candidate is trusted only if it is owned by root or the invoking user and is
# not group- or world-writable — otherwise another principal could plant/replace the
# scripts the justfile is about to exec. `find -user`/`find -perm -MODE` are used
# deliberately: the resolver runs on macOS BSD + Alpine busybox too, where
# `stat`'s formatting flags differ (`-c` GNU vs `-f` BSD), while these `find`
# primitives are common to GNU/BSD/busybox. `-perm -0020`/`-perm -0002` match
# when the group-/other-write bit is set; a match means "writable" ⇒ distrusted.
# The same rule is then applied to every entry beneath the dir (#1026).

# Does every symlink beneath $1 stay inside $1's tree at EVERY hop? (#1045)
# Checking only where a chain finally lands is not enough: a link that passes
# through an out-of-tree hop (`x -> /tmp/hop -> back/in/tree`) or directory
# (`x -> /tmp/evil/../real.sh`) and returns lands in-tree, yet whoever can
# write that hop can repoint it. So each link's own TEXT must be relative and
# carry no `..` component. Every link in the tree is held to the same rule, so
# by induction no chain can leave the tree — no path resolution needed, and no
# `readlink -f`/`realpath` (absent on older macOS / not universal). Stricter
# than strictly necessary (an in-tree `sub/x -> ../y` is refused too) and
# deliberately so: real candidates are flat trees with no symlinks at all.
#
# Without -L, `find -type l` lists the links themselves; the depth-4 probe in
# is_trusted_dir already refuses any physical tree deeper than 3, so depth 3
# reaches every link. It scans the PHYSICAL root: find does not descend a
# symlinked starting point without -L/-H, which would list nothing and fail
# OPEN. find's status is checked so an unreadable subdir fails closed.
#
# The link list is newline-delimited, so ANY entry whose name contains a newline
# refuses the dir outright, before the list is read: a split name could hide a
# link (and `$(...)` strips a TRAILING newline, so `n<NL>` listed last would read
# as a sibling `n` and go unexamined). `-name` with a literal newline is plain
# fnmatch, common to GNU/BSD/busybox find.
#
# Two guards below are defense in depth that NO fixture can reach on its own
# (#1906), so no test pins them; removing either leaves the suite green. Keep
# them anyway — each only fires if the tree changes mid-scan (a TOCTOU race):
#   - the `|| return 1` on the `-type l` scan: the newline-name scan just above
#     walks the identical physical tree at the identical depth, so any dir the
#     link scan cannot read fails that scan first (as does is_trusted_dir's
#     earlier `find -L` scan). Only a dir made unreadable between the two scans
#     reaches it.
#   - the per-line `"$root"/*` and `-L` checks: find prefixes every path it
#     prints with its starting point, `-type l` prints only links, and the
#     newline guard keeps each line one whole path. Only a link replaced between
#     the scan and the loop reaches them.
symlinks_contained() {
    local dir="$1" root links link target nl=$'\n'
    # CDPATH= : an inherited CDPATH would redirect a relative $dir (and make cd
    # echo the new dir, corrupting $root) — a false refusal of a trusted dir.
    root="$(CDPATH='' cd -P -- "$dir" 2>/dev/null && pwd -P)" || return 1
    links="$(/usr/bin/find "$root" -mindepth 1 -maxdepth 3 -name "*${nl}*" -print 2>/dev/null)" || return 1
    [ -z "$links" ] || return 1
    # `|| return 1`: unreachable defense in depth, see above (#1906).
    links="$(/usr/bin/find "$root" -mindepth 1 -maxdepth 3 -type l -print 2>/dev/null)" || return 1
    [ -n "$links" ] || return 0
    while IFS= read -r link; do
        # Rooted + `-L`: unreachable defense in depth, see above (#1906).
        case "$link" in "$root"/*) ;; *) return 1 ;; esac
        [ -L "$link" ] || return 1
        target="$(command readlink -- "$link")" || return 1
        # A bare `..` always names an ancestor, so the `find -L` scan already
        # refuses it as a loop; its arm here is defense in depth.
        case "$target" in
            "" | /* | .. | ../* | */.. | */../*) return 1 ;;
        esac
    done <<<"$links"
}

is_trusted_dir() {
    local dir="${1:-}" owner hits
    [ -n "$dir" ] && [ -d "$dir" ] || return 1
    owner="$(/usr/bin/id -un)"
    # Owned by root or by us? (`-user 0` takes the numeric uid, so it holds even
    # where root's account name differs.)
    [ -n "$(/usr/bin/find "$dir" -maxdepth 0 \( -user 0 -o -user "$owner" \) 2>/dev/null)" ] || return 1
    # Group- or world-writable? (any match ⇒ not trusted)
    [ -z "$(/usr/bin/find "$dir" -maxdepth 0 \( -perm -0020 -o -perm -0002 \) 2>/dev/null)" ] || return 1
    # Any entry beneath it foreign-owned or group/world-writable? (#1026) `-L`
    # judges a symlink by its target — a Linux symlink inode is always 0777, and
    # the target is what gets exec'd. A dangling link is reported as the link
    # itself, matches -perm -0002, and is refused: fails closed. Depth 3 covers
    # the (flat, today) scripts tree while keeping a large dev mount cheap.
    # find's exit status is checked, not just its output: an unreadable subdir
    # makes find skip what it cannot see and exit non-zero, and treating that
    # empty output as "clean" would fail OPEN on exactly the unexamined entries.
    # (No `| head` here — it would mask that status.)
    hits="$(/usr/bin/find -L "$dir" -mindepth 1 -maxdepth 3 \
        \( ! \( -user 0 -o -user "$owner" \) -o -perm -0020 -o -perm -0002 \) \
        -print 2>/dev/null)" || return 1
    [ -z "$hits" ] || return 1
    # ...and nothing beyond that depth, so an entry the scan never examined can
    # never be trusted by default: a deeper tree fails closed, not open.
    hits="$(/usr/bin/find -L "$dir" -mindepth 4 -maxdepth 4 -print 2>/dev/null)" || return 1
    [ -z "$hits" ] || return 1
    # ...and no symlink escapes the tree, whose target's parent dirs the checks
    # above never vetted (#1045).
    symlinks_contained "$dir"
}

# Resolve $1 to its physical path (no symlink in any component) on stdout,
# followed by a sentinel `x` so the caller's `$(...)` cannot strip a trailing
# newline that is really part of the path. `cd -P` + `pwd -P` rather than
# `readlink -f`/`realpath`, which are absent on older macOS and not universal on
# busybox. CDPATH= : an inherited CDPATH would redirect a relative $1 and make
# cd echo the new dir, corrupting the result.
physical_dir() {
    CDPATH='' cd -P -- "$1" 2>/dev/null && pwd -P && /usr/bin/printf x
}

# Accept a candidate only when it both holds the bundled scripts AND is trusted.
# Every check runs on the candidate's PHYSICAL path, which is left in
# $accepted_dir for the caller to print (#1907). On a valid-but-distrusted dir,
# warn once and return non-zero so the caller falls through to the next
# resolution source.
accepted_dir=""
accept() {
    local dir="${1:-}" phys shown nl=$'\n'
    accepted_dir=""
    [ -n "$dir" ] || return 1
    phys="$(physical_dir "$dir")" || return 1
    phys="${phys%"${nl}x"}"
    is_scripts_dir "$phys" || return 1
    # A newline anywhere in the physical path would be mangled by the caller's
    # `$(...)` (a trailing one is stripped outright), so the exec'd path would
    # differ from the vetted one: refuse it, naming the real reason (`%q` keeps
    # the path on one stderr line; the bash builtin, since BSD/busybox printf(1)
    # lack %q).
    case "$phys" in *"$nl"*)
        builtin printf 'workflow-scripts-dir: refusing %q — its physical path contains a newline, which the caller cannot receive intact; skipping (#1907).\n' "$phys" >&2
        return 1
        ;;
    esac
    # %q the spelling too: it comes from the environment and may hold a newline
    # (only the PHYSICAL path was refused for one above), which would otherwise
    # forge extra stderr lines.
    shown="$(builtin printf '%q' "$dir")"
    [ "$phys" = "$dir" ] || shown="$shown (physically $(builtin printf '%q' "$phys"))"
    if ! is_trusted_dir "$phys"; then
        command echo "workflow-scripts-dir: refusing $shown — not owned by root or $(/usr/bin/id -un), or it (or an entry in it) is foreign-owned or group/world-writable, or it nests deeper than 3 levels, or it holds a symlink that is absolute or climbs out via ..; skipping (#667/#1026/#1045/#1907)." >&2
        return 1
    fi
    accepted_dir="$phys"
    return 0
}

# 1. Explicit override.
if [ -n "${WORKFLOW_SCRIPTS_DIR:-}" ] && accept "$WORKFLOW_SCRIPTS_DIR"; then
    /usr/bin/printf '%s\n' "$accepted_dir"
    exit 0
fi

# 2. Inside Claude Code: the plugin root is injected.
if [ -n "${CLAUDE_PLUGIN_ROOT:-}" ] && accept "$CLAUDE_PLUGIN_ROOT/scripts"; then
    /usr/bin/printf '%s\n' "$accepted_dir"
    exit 0
fi

# 3. Pinned container install (#608). Path overridable via WORKFLOW_OPT_LIBRARIAN
#    (mainly so tests can keep the real /opt/librarian out of a hermetic run).
opt_librarian="${WORKFLOW_OPT_LIBRARIAN:-/opt/librarian/plugins/workflow/scripts}"
if accept "$opt_librarian"; then
    /usr/bin/printf '%s\n' "$accepted_dir"
    exit 0
fi

# 4. Newest installed marketplace cache. Versions are sortable dirs (e.g.
#    0.1.0); pick the highest so an upgraded install wins. `sort -V` is the
#    natural fit but is a GNU coreutils extension absent from macOS BSD sort and
#    busybox (Alpine) — and this resolver's whole point is to run on a host Mac
#    and bare Linux. Probe once for `-V` and fall back to a field-based numeric
#    sort on the dotted components, which busybox/BSD/GNU all support. (Detect
#    the capability up front rather than `sort -Vr || sort ...` in the pipe: the
#    first sort would drain stdin before the fallback could re-read it.)
cache_base="${HOME:-/home/$(/usr/bin/id -un)}/.claude/plugins/cache/librarian/workflow"
if [ -d "$cache_base" ]; then
    if /usr/bin/printf '1\n' | /usr/bin/sort -V >/dev/null 2>&1; then
        version_sort=(/usr/bin/sort -Vr)
    else
        version_sort=(/usr/bin/sort "-t." "-k1,1rn" "-k2,2rn" "-k3,3rn")
    fi
    while IFS= read -r ver; do
        [ -z "$ver" ] && continue
        if accept "$cache_base/$ver/scripts"; then
            /usr/bin/printf '%s\n' "$accepted_dir"
            exit 0
        fi
    done < <(/usr/bin/ls -1 "$cache_base" 2>/dev/null | "${version_sort[@]}")
fi

# 5. Temporary dev mount (until librarian ships its own devcontainer — #607).
#    Path overridable via WORKFLOW_DEV_MOUNT (mainly so tests can point the
#    last-resort probe at a controlled location); defaults to the compose mount.
dev_mount="${WORKFLOW_DEV_MOUNT:-/workspace/librarian/plugins/workflow/scripts}"
if accept "$dev_mount"; then
    /usr/bin/printf '%s\n' "$accepted_dir"
    exit 0
fi

command echo "workflow-scripts-dir: could not locate a trusted librarian 'workflow' plugin scripts dir." >&2
command echo "  Looked in: \$WORKFLOW_SCRIPTS_DIR, \$CLAUDE_PLUGIN_ROOT/scripts, $opt_librarian," >&2
command echo "  $cache_base/*/scripts, and $dev_mount." >&2
command echo "  A candidate must contain config.sh AND be owned by root or $(/usr/bin/id -un) and not group/world-writable — the dir and every entry in it, nested at most 3 levels deep, with every symlink relative and free of .. (#667/#1026/#1045)." >&2
command echo "  Install the librarian marketplace (see docs/claude-code/) or set WORKFLOW_SCRIPTS_DIR." >&2
exit 1
