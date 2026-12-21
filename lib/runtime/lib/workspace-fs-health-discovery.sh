#!/bin/bash
# workspace-fs-health-discovery.sh — repo discovery for 42-workspace-fs-health.sh
#
# SOURCE-ONLY. Sourced by lib/runtime/42-workspace-fs-health.sh, never executed
# directly and never sourced by anything else. Split out of that script in issue
# #1918 purely for size; the code moved verbatim.
#
# Decides WHICH roots get walked: the per-run dedup ledger (FS_HEALTH_SCANNED +
# fs_health_resolve/seen/mark_scanned), scan_root, the workspace-scope trust
# gate (entry_is_gitlink_of_parent, entry_git_dir_is_trusted), and
# discover_repos. The entry script's Run section dispatches into scan_root and
# discover_repos; the repo-tree and worktrees fragments call the ledger helpers.
#
# Reads these from the caller, all defined before the source line:
#   LOG_PREFIX, WORKSPACE_ROOT, FS_HEALTH_GIT          (FS_HEALTH_GIT: seam)
#   fs_health_git_dir_of, fs_health_physical_git_dir,
#   repair_repo_tree                  (repo-tree fragment)
#   repair_linked_worktrees           (worktrees fragment)
#                                              (called at run time, not load time)
#
# Defines the run-time state FS_HEALTH_SCANNED and FS_HEALTH_TRUSTED_GIT_DIR at
# load time, so it must be sourced exactly once, before the Run section.
#
# Runs inside the caller's process, so the caller's git-environment unset
# (#886/#894) covers every git call here too.
#
# shellcheck disable=SC2154  # globals are owned by the sourcing script

# ============================================================================
# Repo discovery
# ============================================================================

# Roots already covered this run, newline-delimited and resolved with `pwd -P`.
# Consulted by scan_root to make a second visit to the same directory a no-op.
FS_HEALTH_SCANNED=""

# Resolve a path the way the ledger stores it. Falls back to the literal path
# when it cannot be entered, which keeps an unreadable root comparable to itself.
fs_health_resolve() {
    (cd -- "$1" 2>/dev/null && pwd -P) || command printf '%s' "$1"
}

# True when this root has already been covered this run.
fs_health_seen() {
    case "
${FS_HEALTH_SCANNED}" in
        *"
$1
"*) return 0 ;;
    esac
    return 1
}

# Record a root as covered. Called by the two in-repo walks as well as by
# scan_root: a submodule or linked worktree repaired from the root that OWNS it
# must be marked, or depth-1 discovery would later emit that same directory as
# an independent project and scan it a second time — the walks run first, so
# marking there is what makes the ledger win.
fs_health_mark_scanned() {
    FS_HEALTH_SCANNED="${FS_HEALTH_SCANNED}$1
"
}

# Scan one repo root: detect its case-sensitivity, run both repairs across it
# and its submodules, then walk its linked worktrees.
#
# Args: $1 = repo root, $2 = display prefix for log lines ("" for a top-level
#       root; a submodule/worktree prefix is supplied by the walks themselves),
#       $3 = the git dir discovery's trust gate validated for this root. Empty
#       in single scope, where there is no gate and it is pinned here instead.
#
# Every repair below operates on that ONE git dir (issue #922) — see fs_git in
# the repo-tree fragment for the race this closes and the residual it accepts.
#
# SKIPS a root already covered earlier in this run. Depth-1 discovery and the
# two in-repo walks can legitimately name the same directory: when WORKSPACE_ROOT
# is itself a repo, an initialized submodule or a linked worktree sitting beside
# it at depth 1 has a `.git` FILE — exactly the shape discovery accepts — so it
# is reached once from the root that owns it (correctly labeled) and once again
# as if it were its own project.
#
# The duplicate is not merely noisy. The second pass reports the same path with
# NO label prefix, so `wt/AGENTS.md` and a bare `AGENTS.md` name one file while
# reading as two, and it re-probes case-sensitivity against a root the owning
# repo deliberately does not re-detect (see detect_case_state's per-repo rule and
# check_ignorecase's submodule note: a submodule shares its parent's mount, and
# core.ignorecase is not per-worktree at all).
#
# Resolved with `pwd -P` on both sides so a symlinked path component cannot make
# the same directory look like two — the same normalization, for the same
# reason, that repair_linked_worktrees applies to its own comparisons.
scan_root() {
    local root="$1" label_prefix="${2:-}" git_dir="${3:-}"
    local resolved

    resolved=$(fs_health_resolve "$root")
    fs_health_seen "$resolved" && return 0
    fs_health_mark_scanned "$resolved"

    if [ -z "$git_dir" ]; then
        git_dir=$(fs_health_git_dir_of "$root") || return 0
    fi

    detect_case_state "$root"
    repair_repo_tree "$root" "$label_prefix" 0 "$git_dir"
    repair_linked_worktrees "$root" "$label_prefix" "$git_dir"

    return 0
}

# Decide whether a discovered entry's git dir is one this run will follow.
#
# Args: $1 = the depth-1 entry. Returns 0 to accept, 1 to reject (and reports).
#
# THE PROBLEM (issue #916). Since #828 this script discovers what to repair
# instead of being told. A `.git` FILE is a `gitdir: <path>` pointer, and git
# resolves it without requiring the target to stay anywhere near the workspace —
# so before this gate, anyone able to create a directory under the shared
# /workspace could redirect the boot-and-hourly job's `git config` writes and
# `ln -sfn` rewrites at a repository elsewhere on the filesystem. #886 accepted a
# comparable reach for out-of-tree worktrees, but that rested on REGISTERING a
# worktree requiring git-level write access to the target's .git/worktrees;
# writing a directory name under a shared mount is a far weaker bar, so that
# acceptance does not carry over.
#
# WHY NOT THE OBVIOUS CHECK. "The git dir must live under the entry" is wrong and
# would break #882. Measured, on a workspace at ws/:
#
#   ws/plain            (ordinary repo)      -> ws/plain/.git
#   ws/wt               (worktree, owner in) -> ws/plain/.git/worktrees/wt
#   ws/outside-owner-wt (worktree, owner OUT)-> /elsewhere/.git/worktrees/outside-owner-wt
#   ws/evil             (planted .git file)  -> /elsewhere/.git
#
# A legitimate worktree's git dir resolves OUTSIDE itself by design, and the
# third row shows it can legitimately resolve outside the workspace entirely —
# `git worktree add` accepts any path. So neither entry-level nor workspace-level
# containment separates the third row from the fourth, and choosing either would
# silently stop repairing exactly the worktrees #882 exists to fix.
#
# WHAT ACTUALLY DISCRIMINATES: registration. Git records a linked worktree with a
# BACK-POINTER at <gitdir>/gitdir naming the entry it belongs to. A planted .git
# file has no such record — nothing on the other end agrees it exists. Measured:
#
#   real worktree: <gitdir>/gitdir contains ws/outside-owner-wt/.git
#   planted:       <gitdir>/gitdir absent
#
# `rev-parse --git-common-dir` was also considered and REJECTED: it returns the
# same value (/elsewhere/.git) for both rows, so it cannot tell them apart.
#
# So: accept the entry's own .git (an ordinary repo), or a git dir whose
# back-pointer resolves to this entry (a registered worktree, wherever its owner
# lives). Reject the rest.
#
# A SUBMODULE matches neither, and that is correct rather than an oversight: its
# git dir is <parent>/.git/modules/<name>, and `git submodule add` writes no
# back-pointer (that mechanism is worktree-only). It needs no acceptance here,
# because discovery is not how a submodule gets repaired — repair_repo_tree's
# gitlink walk reaches it from the parent that owns it, with the label prefix
# that makes its output readable.
#
# What it must NOT do is announce a refusal for one. A submodule sitting at
# depth 1 of a repo workspace root is seen by BOTH walks, and discover_repos
# runs as a process-substitution subshell that cannot see the FS_HEALTH_SCANNED
# ledger the other walk maintains — so it would print "not repairing" for a
# directory that IS being repaired a few lines later. Wrong, and alarming in an
# unattended log. entry_is_gitlink_of_parent detects that case and skips it
# silently.
# True when this entry is a gitlink (mode 160000) in its own parent's index —
# i.e. an initialized submodule of the directory it sits in.
#
# Such an entry is repaired by repair_repo_tree's gitlink walk from that parent,
# so discovery must skip it WITHOUT the "not repairing" refusal that would
# otherwise be printed for something that is, in fact, repaired.
#
# Args: $1 = the entry. Returns 0 when it is a gitlink of its parent.
entry_is_gitlink_of_parent() {
    local entry="$1"
    local parent="${entry%/*}" name="${entry##*/}"

    [ -n "$parent" ] && [ "$parent" != "$entry" ] || return 1
    [ -e "${parent}/.git" ] || return 1

    "$FS_HEALTH_GIT" -C "$parent" ls-files -s -- "$name" 2>/dev/null |
        /usr/bin/awk -F'\t' '$1 ~ /^160000 / { found = 1 } END { exit !found }'
}

#
# ON ACCEPT, sets FS_HEALTH_TRUSTED_GIT_DIR to the git dir it judged (issue
# #922). That value — not the entry's `.git`, re-read later — is what every
# repair then operates on, so the thing validated and the thing written are the
# same thing. A global rather than stdout because the refusals below already
# report on stderr and the callers test the return code.
FS_HEALTH_TRUSTED_GIT_DIR=""
entry_git_dir_is_trusted() {
    local entry="$1"
    local git_dir back_pointer entry_resolved back_resolved

    FS_HEALTH_TRUSTED_GIT_DIR=""

    # Resolve the entry BEFORE asking git where its git dir is, and run git
    # against that resolved path (issue #922). The other order — ask git, then
    # resolve the entry to compare — let the two disagree: swap the entry for a
    # symlink to a victim between them and both sides name the victim, so the
    # comparison matched and the gate ACCEPTED it. In this order a swap makes
    # git's realpath differ from the path resolved first, which rejects.
    entry_resolved=$(cd -- "$entry" 2>/dev/null && pwd -P) || return 1

    # Git refusing to open the entry is REPORTED, not skipped silently (issue
    # #923). discover_repos has already established a .git exists, so git
    # itself will not open it and there is nothing to repair either way — but a
    # silent skip made that entry vanish from the scan without trace: the same
    # invisible-non-repair #828 fixed.
    #
    # The report carries git's own reason rather than a guess. The likeliest
    # cause is a worktree whose owning repo was deleted (a `gitdir:` pointer at
    # nothing), but safe.directory's "dubious ownership" refusal on a bind mount
    # owned by another UID lands here too, with a healthy .git and a different
    # fix. ONE line — the first `fatal:` line, since git may print `warning:`
    # lines first (an unreadable HOME config, say), else the first line — with
    # control characters neutralized: the text quotes paths from the
    # attacker-writable pointer, so it must not be able to forge a log line or
    # emit a terminal escape.
    #
    # stderr goes to a scratch file so the reason comes from the SAME run that
    # failed: re-running git to ask why would let a racing writer change the
    # pointer in between and the log describe a state that was never refused.
    # If no scratch file can be made the refusal still happens; it just says
    # the reason was not captured rather than claiming git gave none.
    #
    # The file is opened on a descriptor and unlinked BEFORE git runs, so a
    # scan killed while git hangs (a stalled bind mount, a container stop
    # mid-boot) leaves nothing behind in $TMPDIR — no trap needed, which
    # matters because a trap here would clobber the caller's. It is read back
    # through /dev/fd/N, which on Linux reopens the unlinked file at offset 0.
    local rev_err="" rev_errf rev_errfd="" rev_rc=0
    if rev_errf=$(command mktemp 2>/dev/null); then
        # Braces keep the 2>/dev/null temporary: on a bare `exec` it would
        # silence the whole script's stderr from here on.
        { exec {rev_errfd}<>"$rev_errf"; } 2>/dev/null || rev_errfd=""
        command rm -f "$rev_errf"
    fi
    if [ -n "$rev_errfd" ]; then
        git_dir=$("$FS_HEALTH_GIT" -C "$entry_resolved" rev-parse --absolute-git-dir 2>&"$rev_errfd") || rev_rc=$?
        if [ "$rev_rc" -ne 0 ]; then
            # -a: under a UTF-8 locale a planted invalid byte makes grep call
            # the file binary and print no line, dropping the reason.
            rev_err=$(command grep -a -m 1 '^fatal:' "/dev/fd/$rev_errfd" 2>/dev/null) ||
                rev_err=$(command head -n 1 "/dev/fd/$rev_errfd" 2>/dev/null) || true
            rev_err="${rev_err:-no error output}"
        fi
        exec {rev_errfd}>&-
    else
        git_dir=$("$FS_HEALTH_GIT" -C "$entry_resolved" rev-parse --absolute-git-dir 2>/dev/null) || rev_rc=$?
        rev_err="reason not captured: no scratch file"
    fi
    if [ "$rev_rc" -ne 0 ]; then
        # Only printable ASCII survives, every other BYTE becomes '?' (issue
        # #1932). The text quotes paths from the attacker-writable pointer, and
        # a denylist always trails what a terminal will act on: [[:cntrl:]]
        # misses the bidi controls (U+202E RIGHT-TO-LEFT OVERRIDE visually
        # reorders the line), the invisible format characters, and the C1
        # controls — under C as UTF-8 pairs, under any locale as lone 8-bit
        # bytes (0x9B is CSI). LC_ALL=C makes the class byte-wise, so the
        # result is the same whatever locale the container started with; a
        # non-ASCII path character turns into one '?' per byte, which is fine
        # in a refusal line. `local` restores the caller's locale on return.
        local LC_ALL=C
        rev_err="${rev_err//[^[:print:]]/?}"
        # Capped after neutralizing, so the cut lands on plain ASCII: the
        # pointer is attacker-writable and a planted path must not flood the
        # log line. Under LC_ALL=C the cap counts bytes, the same everywhere.
        if [ "${#rev_err}" -gt 300 ]; then
            rev_err="${rev_err:0:300}…"
        fi
        # %q, like the symlink refusal in discover_repos: the name is chosen by
        # whoever can write under the workspace, so it must not forge log lines.
        # Under the LC_ALL=C above %q also escapes every non-ASCII byte; under
        # a UTF-8 locale it would print U+202E in the name raw.
        command printf '%s %q: git cannot open its git dir — not repairing (git: %s)\n' \
            "$LOG_PREFIX" "$entry" "$rev_err" >&2
        return 1
    fi

    # Make the pin physical ONCE, here, before anything compares or stores it
    # (issue #1919): entry_resolved is `pwd -P` output, and git's realpath
    # keeps whatever spelling the `.git` pointer was written in. Fails closed —
    # a git dir that cannot be entered is not one this run will write through —
    # and keeps #922's order: a swap landing after git ran resolves somewhere
    # other than <entry>/.git and is refused below exactly as before.
    if ! git_dir=$(fs_health_physical_git_dir "$git_dir"); then
        command printf '%s %q: git dir cannot be entered — not repairing\n' "$LOG_PREFIX" "$entry" >&2
        return 1
    fi

    # Ordinary repo: the git dir is the entry's own .git.
    if [ "$git_dir" = "${entry_resolved}/.git" ]; then
        FS_HEALTH_TRUSTED_GIT_DIR="$git_dir"
        return 0
    fi

    # Registered worktree: the git dir carries a back-pointer to this entry.
    # The recorded value is the entry's .git PATH (not the directory), so
    # compare against that.
    back_pointer="${git_dir}/gitdir"
    if [ -f "$back_pointer" ]; then
        back_resolved=$(command cat "$back_pointer" 2>/dev/null) || back_resolved=""
        # Trailing newline is part of the file; strip it before comparing.
        back_resolved="${back_resolved%$'\n'}"
        if [ "$back_resolved" = "${entry_resolved}/.git" ]; then
            FS_HEALTH_TRUSTED_GIT_DIR="$git_dir"
            return 0
        fi
        # A back-pointer naming a DIFFERENT entry is the clearest rejection
        # there is: this git dir is already spoken for by another worktree.
        # Every name here is %q-escaped: the entry, and the paths read out of
        # its pointer files, are chosen by whoever can write under the
        # workspace, and printed raw a newline in one would forge a log line.
        command printf '%s %q: git dir %q is registered to %q, not to this entry — not repairing\n' \
            "$LOG_PREFIX" "$entry" "$git_dir" "$back_resolved" >&2
        return 1
    fi

    # No back-pointer, and not the entry's own .git. DENY.
    #
    # An earlier revision accepted this case, reasoning that a git dir nothing
    # else claims is safe — the shape `git init --separate-git-dir=<elsewhere>`
    # produces, which writes no registration record. That reasoning was wrong,
    # and reopened the very hole this gate closes. Measured: planting
    # `gitdir: /victim/gitdirs/v.git` under the workspace made the unattended
    # scan write core.ignorecase into that victim repository — the identical
    # redirection, against a repo whose git dir simply is not named `.git`.
    #
    # The two cases are genuinely indistinguishable FROM THE GIT DIR SIDE, which
    # is what forces deny-by-default rather than a cleverer probe. Everything
    # tried, and why each fails:
    #
    #   <gitdir>/gitdir back-pointer  — absent for BOTH (it is a `git worktree
    #                                   add` mechanism; --separate-git-dir and
    #                                   submodule module dirs have none)
    #   rev-parse --show-toplevel     — reports the ENTRY for both, planted or not
    #   core.worktree in the git dir  — unset for both, measured on an empty repo
    #                                   AND on one converted after it had commits
    #   basename = '.git'             — the previous rule; misses every git dir
    #                                   named otherwise (v.git, .git/modules/<n>)
    #
    # Denying costs a --separate-git-dir repo its AUTOMATIC discovery, not its
    # repair: `workspace-fs-health <path>` and an explicit PROJECT_ROOT still
    # scan it in single scope, where the operator has named the target rather
    # than the filesystem offering it. That is the right trade for an unattended
    # job that writes: an unrecognized pointer is refused loudly and a human can
    # still act, whereas accepting it silently hands an attacker the write.
    # A submodule of this entry's own parent is repaired by the gitlink walk, so
    # skip it silently rather than announcing a refusal for something that IS
    # repaired. Checked HERE, last, rather than at the top of the function: the
    # two accept branches above are cheaper and far more common, and this probe
    # spawns a `git ls-files` per entry that reaches it.
    if entry_is_gitlink_of_parent "$entry"; then
        return 1
    fi

    command printf "%s %q: git dir %q is neither this entry's own .git nor a worktree registered to it — not repairing (scan it directly with 'workspace-fs-health %q' if this is intentional)\n" \
        "$LOG_PREFIX" "$entry" "$git_dir" "$entry" >&2
    return 1
}

# Emit every git repo to scan, one per line, for a workspace-scope run.
#
# The workspace root itself comes first when it is a repo, then each depth-1
# subdirectory that is one. Depth 1 deliberately, not a recursive walk:
# /workspace is where mounts are attached, and descending further would
# rediscover this repo's own submodules and linked worktrees as if they were
# separate projects — repair_repo_tree and repair_linked_worktrees already reach
# both, from the root that owns them and with the labeling that makes their
# output readable.
#
# A worktree's .git is a FILE pointing at the real git dir, so -e, not -d.
# Entries that are not repos, and directories that cannot be read, are simply
# not emitted — a workspace legitimately holds non-repo directories, and neither
# is an error.
#
# What IS an error, and is reported rather than skipped silently, is an entry
# that looks like a repo but whose git dir this run will not follow — see
# entry_git_dir_is_trusted (issue #916).
#
# OUTPUT (issue #922): NUL-delimited triples, `<label>\0<root>\0<git dir>\0`.
#   label    the entry as found under WORKSPACE_ROOT — what log lines print
#   root     its physical path, resolved ONCE — what the repairs run in
#   git dir  the one the trust gate validated — what every git call pins
# Handing the validated values forward is the point: the consumer never
# re-derives either from the entry path, so nothing between the gate and the
# write can change what the write targets.
discover_repos() {
    local entry name ws_resolved entry_resolved

    [ -d "$WORKSPACE_ROOT" ] || return 0
    ws_resolved=$(cd -- "$WORKSPACE_ROOT" 2>/dev/null && pwd -P) || return 0

    # The root gets the SAME trust gate as a depth-1 entry (issue #916). It is
    # the identical shape — a `.git` that may be a pointer — and exempting it
    # would leave the fix half-applied against the very threat model it names:
    # a workspace on a shared mount is exactly where an untrusted `.git` can be
    # planted, root included.
    #
    # No symlink check here, deliberately: WORKSPACE_ROOT is the operator's own
    # input, so a symlinked workspace root is a configuration they chose, not a
    # link discovered inside a directory this scan was pointed at.
    if [ -e "${ws_resolved}/.git" ] && entry_git_dir_is_trusted "$ws_resolved"; then
        command printf '%s\0%s\0%s\0' "$WORKSPACE_ROOT" "$ws_resolved" "$FS_HEALTH_TRUSTED_GIT_DIR"
    fi

    # `find -mindepth 1 -maxdepth 1` rather than a `for entry in "$ROOT"/*`
    # glob: the glob yields the unexpanded pattern itself when the directory is
    # empty, and silently skips a dotted mount. -print0 keeps paths containing
    # spaces or newlines intact.
    #
    # -H follows WORKSPACE_ROOT itself when it is a symlink, and NOTHING below
    # it (issue #923). Without it find does not descend into a symlinked start
    # point at all, so a symlinked root — supported, per the note above — had
    # its own repo scanned and every depth-1 repo under it silently dropped.
    # Depth-1 symlinks are still not followed: -H is command-line-only, and the
    # [ -L ] check below refuses them regardless.
    while IFS= read -r -d '' entry; do
        # Skip a depth-1 SYMLINK before anything dereferences it (issue #916).
        # `[ -d ]` and `[ -e ]` both follow symlinks, so without this a link
        # planted under the workspace — by another process sharing the mount, or
        # by an extracted archive — is followed and its target repaired.
        #
        # Checked separately from the git-dir gate below even though that gate
        # would usually catch the same entry, because the two failures deserve
        # different diagnostics: a symlink is a shape this scan does not follow,
        # not a repo whose pointer is suspect.
        if [ -L "$entry" ]; then
            command printf '%s %q is a symlink — not following it\n' "$LOG_PREFIX" "$entry" >&2
            continue
        fi

        # ONE dereference decides, and everything after uses its result (issue
        # #922). `[ -L ]` above and a later `[ -d ]` are separate syscalls, so
        # an entry swapped for a symlink between them passed the first as a
        # directory and was followed by the second. Resolving once and requiring
        # the result to be exactly <workspace>/<name> refuses that swap no matter
        # when it lands — a symlink resolves somewhere else — and the RESOLVED
        # path is what the gate, the .git test and the repairs all use.
        #
        # Kept byte-for-byte on case-insensitive mounts too (issue #1919): on
        # Docker Desktop's VirtioFS getcwd echoes the spelling the lookup used,
        # which here is find's own readdir name, so a real directory matches.
        name="${entry##*/}"
        entry_resolved=$(cd -- "$entry" 2>/dev/null && pwd -P) || continue
        if [ "$entry_resolved" != "${ws_resolved}/${name}" ]; then
            command printf '%s %q is a symlink — not following it\n' "$LOG_PREFIX" "$entry" >&2
            continue
        fi

        [ -e "${entry_resolved}/.git" ] || continue

        entry_git_dir_is_trusted "$entry_resolved" || continue

        command printf '%s\0%s\0%s\0' "$entry" "$entry_resolved" "$FS_HEALTH_TRUSTED_GIT_DIR"
    done < <(/usr/bin/find -H "$WORKSPACE_ROOT" -mindepth 1 -maxdepth 1 -print0 2>/dev/null)

    return 0
}
