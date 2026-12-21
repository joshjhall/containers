#!/bin/bash
# workspace-fs-health-worktrees.sh — linked-worktree repair for 42-workspace-fs-health.sh
#
# SOURCE-ONLY. Sourced by lib/runtime/42-workspace-fs-health.sh, never executed
# directly and never sourced by anything else. Split out of that script in issue
# #1918 purely for size; the code moved verbatim.
#
# Holds repair_linked_worktrees, which scan_root (in the discovery fragment)
# calls once per repo root to hand every linked worktree of that root to
# repair_repo_tree.
#
# Reads these from the caller, all defined before the source line:
#   LOG_PREFIX, FS_CASE_STATE
#   fs_git, fs_health_git_dir_of, fs_health_worktree_back_pointer_of,
#   repair_repo_tree                  (repo-tree fragment)
#   fs_health_seen, fs_health_mark_scanned       (discovery fragment)
#                                              (called at run time, not load time)
#
# Runs inside the caller's process, so the caller's git-environment unset
# (#886/#894) covers every git call here too.
#
# shellcheck disable=SC2154  # globals are owned by the sourcing script

# ============================================================================
# Linked worktrees
# ============================================================================

# Repair every linked worktree of one repo root (issue #882).
#
# Args: $1 = repo root to enumerate worktrees from.
#
# Takes the root as an argument rather than reading a global (issue #828): under
# a workspace scan this is called once per discovered repo, so a global would
# make every call after the first enumerate the wrong repository's worktrees.
#
# A linked worktree is invisible to both enumerations above: it is not in the
# superproject's index at all (so `ls-files` never names it), and it is not a
# gitlink (so the submodule walk never descends into it). It does have its own
# working tree and its own index, which is exactly what makes it a repo root in
# its own right — and what makes every fresh golem worktree start out with its
# tracked symlinks reading as modified.
#
# Each worktree is handed to repair_repo_tree at depth 0, so it gets BOTH
# repairs and its own submodules walked, and both opt-outs keep working with no
# new branches: SKIP_CASE_CHECK exited long before this point, and SKIP_CASE_FIX
# is read inside the same shared FIX_ENABLED the other roots use.
repair_linked_worktrees() {
    local project_root="$1"
    local root_prefix="${2:-}"
    local pinned_git_dir="$3"
    local main_toplevel wt wt_listed wt_git_dir wt_back rel label saved_state

    # ONLY enumerate from the main worktree. `git worktree list` is repo-GLOBAL:
    # asked from inside a linked worktree it returns the whole set, including
    # the caller, so this function would repair its own root a second time and
    # sweep in every sibling. Gating on the primary checkout makes the walk
    # loop-free by construction — and keeps `workspace-fs-health <a-worktree>`
    # scoped to the worktree the user actually named.
    #
    # `--git-dir` != `--git-common-dir` is the repo-standard linked-worktree
    # idiom (the golem nesting guard uses the same comparison).
    #
    # Both sides are resolved with `cd ... && pwd -P` rather than
    # `rev-parse --path-format=absolute`, for two independent reasons:
    #
    #   1. PORTABILITY. --path-format arrived only in git 2.31, so any base
    #      shipping an older git (Debian 11 / Bullseye's 2.30.2 was the case
    #      that caught us, before it was dropped at EOL — #933) leaves the flag
    #      unrecognized: rev-parse errors, the `|| return 0` fires, and this
    #      whole function silently no-ops. It is designed to fail silent-and-safe,
    #      so that regression would surface as nothing at all: the #882 repair
    #      simply never running on one of the supported distros. `cd && pwd -P`
    #      has no such floor, so it stays correct as the matrix changes.
    #
    #   2. NORMALIZATION. --git-common-dir can come back relative, and `pwd -P`
    #      resolves symlinks on both sides — so a PROJECT_ROOT reached through a
    #      symlinked path component (exactly the environment this script exists
    #      for) cannot produce a false mismatch between the two forms.
    #
    # Every probe goes through fs_git with the PINNED git dir (issue #922): a
    # `.git` swapped after the gate would otherwise make `worktree list`
    # enumerate — and this walk then repair — another repository's worktrees.
    local git_dir common_dir
    git_dir=$(fs_git "$project_root" "$pinned_git_dir" rev-parse --git-dir 2>/dev/null) || return 0
    common_dir=$(fs_git "$project_root" "$pinned_git_dir" rev-parse --git-common-dir 2>/dev/null) || return 0

    # Relative outputs are relative to the repo root, so resolve from there.
    git_dir=$(cd -- "$project_root" 2>/dev/null && cd -- "$git_dir" 2>/dev/null && pwd -P) || return 0
    common_dir=$(cd -- "$project_root" 2>/dev/null && cd -- "$common_dir" 2>/dev/null && pwd -P) || return 0
    [ "$git_dir" = "$common_dir" ] || return 0

    # Resolve the main worktree's own path so its entry can be skipped below.
    # git lists it first, but keying off position would be fragile; comparing
    # paths is not.
    #
    # `pwd -P` for the same normalization reason as above: `--show-toplevel` and
    # the path recorded by `worktree list` need not be byte-identical when
    # PROJECT_ROOT sits behind a symlink. A false mismatch here is not fatal —
    # the main root would simply be walked a second time, mislabeled with an
    # absolute path — but it is a confusing duplicate diagnostic for the very
    # root the run already covered, so both sides are resolved the same way.
    main_toplevel=$(fs_git "$project_root" "$pinned_git_dir" rev-parse --show-toplevel 2>/dev/null) || return 0
    main_toplevel=$(cd -- "$main_toplevel" 2>/dev/null && pwd -P) || return 0

    # `worktree list --porcelain` emits stanzas whose first line is
    # "worktree <path>". Cut after the first space rather than splitting on
    # whitespace, so a path containing spaces survives intact.
    while IFS= read -r wt; do
        [ -n "$wt" ] || continue

        # Canonicalize the listed path too, so the skip below compares like with
        # like. A path that cannot be entered (deleted worktree) keeps its
        # original form and is dropped by the .git check just after.
        #
        # The original is saved FIRST because `wt=$(...) || wt="$wt"` does not
        # work: bash performs the assignment before evaluating `||`, so on
        # failure $wt is already the empty string and the fallback restores
        # nothing. That spelling happens to behave here — `[ -e "/.git" ]` is
        # false, so the entry is still dropped — but only by luck, and the bug
        # would bite anywhere the empty path resolved to something real.
        wt_listed="$wt"
        wt=$(cd -- "$wt_listed" 2>/dev/null && pwd -P) || wt="$wt_listed"

        [ "$wt" != "$main_toplevel" ] || continue

        # No .git means nothing to repair here: a worktree whose directory was
        # deleted but not pruned, or a bare entry. Same silent non-event the
        # submodule walk makes of an uninitialized gitlink.
        [ -e "${wt}/.git" ] || continue

        # Label lines by the worktree's path relative to the project root
        # (".worktrees/issue-882/"), so a finding is unambiguous once worktrees
        # and submodules are both in play. A worktree living outside the project
        # root has no useful relative form, so it keeps its absolute path.
        # An IN-tree worktree takes the owning repo's prefix so the line names
        # which repo it belongs to under a workspace scan (issue #828) — the
        # prefix is empty in single scope, which keeps the original
        # ".worktrees/issue-882/AGENTS.md" form. An OUT-of-tree worktree already
        # carries its own absolute path, so prefixing it would name two
        # unrelated roots on one line.
        rel="${wt#"$main_toplevel"/}"
        if [ "$rel" = "$wt" ]; then
            label="${wt}/"
        else
            label="${root_prefix}${rel}/"
        fi

        # Dedup is BIDIRECTIONAL (issue #828). $wt is already `pwd -P`-resolved
        # above, so it compares directly against the ledger.
        #
        # Claiming it stops depth-1 discovery from later emitting this same
        # directory as an independent top-level project. The seen-check stops
        # the REVERSE, and that direction is the one readdir decides: a worktree
        # that is a SIBLING of its owning repo under the workspace root —
        # `git worktree add /workspace/repo-wt` when the repo is
        # /workspace/repo — is a depth-1 entry in its own right, so discovery
        # can reach it BEFORE the repo that owns it. It was then repaired once
        # bare and once labeled, which is the duplicate-and-mislabel symptom the
        # ledger exists to prevent, arriving by the other route.
        fs_health_seen "$wt" && continue

        # Pin the worktree's git dir ONCE, and only if it is one of THIS repo's
        # worktree admin dirs (issue #922). The worktree's `.git` is a pointer
        # file in a directory this scan does not control; the registration that
        # `worktree list` reported lives in our common dir, so a git dir anywhere
        # else means the pointer no longer agrees with the registration.
        wt_git_dir=$(fs_health_git_dir_of "$wt") || continue
        case "$wt_git_dir" in
            "${common_dir}/worktrees/"*) ;;
            *)
                # %q: paths off the shared mount, printed on the hostile path.
                fs_health_refuse '%s %q: worktree git dir %q is not registered under %q — not repairing\n' \
                    "$LOG_PREFIX" "${label%/}" "$wt_git_dir" "$common_dir"
                continue
                ;;
        esac

        # Containment alone is not enough (issue #1921): a pointer retargeted at
        # a SIBLING's admin dir is inside our common dir too, and would run this
        # worktree's repairs against the sibling's index and HEAD. Require the
        # admin dir's back-pointer to name this worktree — the same check
        # entry_git_dir_is_trusted makes at depth 1.
        wt_back=$(fs_health_worktree_back_pointer_of "$wt_git_dir") || wt_back=""
        if [ "$wt_back" != "$wt" ]; then
            fs_health_refuse '%s %q: worktree git dir %q is registered to %q, not to this worktree — not repairing\n' \
                "$LOG_PREFIX" "${label%/}" "$wt_git_dir" "${wt_back:-<no back-pointer>}"
            continue
        fi

        # Claimed only AFTER the pin is accepted: a refused worktree is left for
        # depth-1 discovery to judge on its own, rather than blocking it.
        fs_health_mark_scanned "$wt"

        # A worktree INSIDE the project root is on the project's mount by
        # construction, exactly like a submodule, so the verdict detected once at
        # startup describes it and its core.ignorecase is aligned normally.
        #
        # A worktree OUTSIDE it carries no such guarantee: `git worktree add
        # /some/other/volume/wt` can put it on a filesystem whose
        # case-sensitivity differs. The startup verdict is then evidence about
        # somewhere else — and, crucially, core.ignorecase is NOT per-worktree:
        # every worktree shares the repository's single .git/config, so
        # "aligning" one from a foreign mount's verdict would silently rewrite
        # the setting for the superproject and every sibling. Re-detecting per
        # root does not help for the same reason — there is still only one value
        # to write, and letting the outsider win is strictly worse than leaving
        # the project's own mount in charge.
        #
        # So an out-of-tree worktree gets the SYMLINK repair — which is genuinely
        # per-worktree, and is the actual subject of #882 — with the case verdict
        # downgraded to `unknown`, the existing value that makes check_ignorecase
        # return without writing.
        #
        # Save/restore around the call rather than an assignment prefix: a prefix
        # on a shell FUNCTION has scoping that differs between bash modes, so
        # leaking the downgraded verdict into later roots is a real risk.
        if [ "$rel" != "$wt" ]; then
            repair_repo_tree "$wt" "$label" 0 "$wt_git_dir"
        else
            # ANNOUNCE the out-of-tree root before repairing it (issue #886).
            #
            # `git worktree add` accepts any path the caller can write to, and
            # this pass follows every registered entry — running `ln -sfn`
            # against it at every container start and hourly from cron. The
            # blast radius is bounded (the script runs as the container user,
            # and registering a worktree already requires equivalent write
            # access), so this is NOT a privilege-escalation path. What it is,
            # is an unattended repair whose reach silently extends outside the
            # project — worth one line an operator can notice or grep for.
            #
            # Rejected: an allowlist restricting repairs to PROJECT_ROOT. That
            # would silently stop repairing a legitimate
            # `git worktree add /other/volume/wt`, reintroducing the very #882
            # symptom this pass exists to fix, for the one user who most needs
            # it. The reach is intended; only its invisibility was the defect.
            #
            # Emitted unconditionally, not gated on FIX_ENABLED: under
            # SKIP_CASE_FIX the run is report-only, and "there is an out-of-tree
            # worktree here" is precisely the kind of thing a report should say.
            # `label` carries a TRAILING SLASH (it is built for prefixing a
            # relative path, as "${label_prefix}${rel}"), so it is trimmed here
            # rather than interpolated raw: "${wt}/is outside" reads as a path
            # component named "is" and breaks a grep for the worktree path.
            # %q (issue #1987): the worktree path came off the shared mount.
            fs_health_refuse '%s %q is outside the project root — repairing symlinks there (case verdict not applied)\n' \
                "$LOG_PREFIX" "${label%/}"

            saved_state="$FS_CASE_STATE"
            FS_CASE_STATE=unknown
            repair_repo_tree "$wt" "$label" 0 "$wt_git_dir"
            FS_CASE_STATE="$saved_state"
        fi
    done < <(fs_git "$project_root" "$pinned_git_dir" worktree list --porcelain 2>/dev/null |
        /usr/bin/awk '/^worktree / { print substr($0, 10) }')

    return 0
}
