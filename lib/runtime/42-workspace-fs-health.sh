#!/bin/bash
# 42-workspace-fs-health.sh — Repair worktree damage caused by the host mount
#
# Runs on every container start. Two independent repairs, both idempotent,
# both non-destructive, neither ever fatal to startup:
#
#   1. git core.ignorecase alignment. Bind mounts from macOS/Windows hosts are
#      usually case-insensitive, but a repo cloned on a case-sensitive
#      filesystem carries core.ignorecase=false. Git then treats "Catalog.rs"
#      and "catalog.rs" — one inode, two cached dentry spellings — as two
#      files, so the uppercase spelling shows up as untracked. That is not
#      cosmetic: `git clean -fd` would "remove" the untracked spelling and
#      unlink the shared inode, destroying tracked source.
#
#   2. Stale symlink attributes. Long-lived symlinks on virtiofs can end up
#      cached with nlink=0/size=0 — impossible values for a live symlink. Git
#      compares the index's recorded size against st_size, so such a symlink
#      reports as permanently modified even though its target is byte-correct.
#      Rewriting the link in place with the same target restores sane metadata.
#
# Plus one DIAGNOSTIC that repairs nothing (issue #977): listing a symlink's xattrs
# returns ELOOP on the virtiofs lower, which kills `docker build` in BuildKit's
# context sender. The fix is the bindfs --xattr-none overlay and applies on
# restart; this only names the condition in the meantime. It is deliberately
# NOT part of repair 2 — see check_symlink_xattr for why conflating them would
# misclassify the condition and trigger a rewrite that cannot help.
#
# And a second DIAGNOSTIC (issue #1086): a git index.lock older than ten minutes,
# the residue of virtiofs misreporting the rename that commits an index write.
# Reported with the recovery steps, never deleted — see check_stale_index_lock.
#
# Both repairs run against the superproject AND every initialized submodule,
# recursively (issue #827). `git ls-files` stops at a 160000 gitlink, so a
# superproject-only pass never even enumerates a submodule's symlinks — they
# decay forever. A submodule's core.ignorecase is likewise its own config.
#
# They also run against every LINKED WORKTREE of the project (issue #882). A
# worktree under .worktrees/ is neither the superproject nor a submodule: it has
# its own working tree and its own index, and it is not a gitlink in the
# superproject's index, so neither of the two enumerations above reaches it.
# Every freshly created golem worktree therefore arrived with its tracked
# symlinks already reading as modified.
#
# WHICH REPOS get scanned is a separate question from what is repaired within
# one, and the answer is the whole WORKSPACE, not one project (issue #828).
#
# This script used to resolve a single PROJECT_ROOT from $PWD — the Dockerfile's
# WORKDIR ${WORKING_DIR} — and exit 0 when that path was not a repo. WORKING_DIR
# is a BUILD ARG; it has no obligation to name a repo at run time. In a
# multi-repo workspace it routinely does not: with three mounts under /workspace
# and WORKING_DIR=/workspace/librarian pointing at an empty directory, the boot
# run inspected nothing, the two genuinely-decayed repos beside it were never
# looked at — and because that bail-out ALSO removed the cron env snapshot, the
# hourly leg was disabled for the life of the container. Both legs dead, no
# output, exit 0.
#
# So there are two scopes:
#
#   single    — PROJECT_ROOT supplied in the environment. Exactly one repo, and
#               a non-repo there clears the snapshot. This is what the on-demand
#               `workspace-fs-health <path>` command uses.
#   workspace — the default. Every git repo at depth 1 under WORKSPACE_ROOT
#               (default /workspace), plus WORKSPACE_ROOT itself when it is a
#               repo. Discovery re-runs on every invocation, so a repo mounted
#               after boot is picked up by the next hourly pass.
#
# WORKSPACE_ROOT itself is included on purpose: a single repo mounted directly
# at /workspace with WORKING_DIR=/workspace would otherwise be skipped, which
# would be a regression against the old $PWD behavior rather than a fix.
#
# Skip everything with:   SKIP_CASE_CHECK=true
# Detect and report, but never write:  SKIP_CASE_FIX=true
#
# Repair 2 fixes a *time-driven* decay, so a boot-only run is not enough: a
# container left up long enough re-accumulates the bad attributes with nothing
# to re-trigger the repair (issue #794). The same script therefore also runs
# hourly from cron via /usr/local/bin/workspace-fs-health-cron, and on demand
# as /usr/local/bin/workspace-fs-health.
#
# Cron sees none of the container environment, so the BOOT run records what the
# cron leg cannot re-derive — the SCOPE (an explicit PROJECT_ROOT, or the
# WORKSPACE_ROOT to re-discover under) and SKIP_CASE_FIX — into an env snapshot.
# Its ABSENCE is what disables the cron leg, which is why the skip gate removes
# it rather than leaving a stale copy behind.
#
# The snapshot records the workspace ROOT, never the discovered repo list: the
# cron leg re-runs discovery on every pass, so a repo mounted after boot is
# repaired without waiting for a restart (issue #828).
#
# Only the boot run maintains that snapshot. The cron and on-demand legs pass
# FS_HEALTH_UPDATE_ENV=false, because both run with an environment that would
# poison it: an on-demand run's PROJECT_ROOT is whatever directory the user
# happened to be in, and a run against a named non-repo exits before it could
# record anything useful.

# ============================================================================
# Environment snapshot for the cron leg
# ============================================================================
# Under $HOME rather than /run: fix_run_permissions sits inside the
# ENTRYPOINT_STARTUP_ONLY guard, so /run is not reliably user-writable on an
# editor's later boots (see .claude/memory/zed-every-boot-startup-replay.md).

FS_HEALTH_ENV_FILE="${FS_HEALTH_ENV_FILE:-${HOME:-/tmp}/.cache/container/fs-health.env}"
FS_HEALTH_UPDATE_ENV="${FS_HEALTH_UPDATE_ENV:-true}"

remove_env_snapshot() {
    [ "$FS_HEALTH_UPDATE_ENV" = "true" ] || return 0
    /usr/bin/rm -f "$FS_HEALTH_ENV_FILE" 2>/dev/null || true
}

write_env_snapshot() {
    [ "$FS_HEALTH_UPDATE_ENV" = "true" ] || return 0

    local dir
    dir=$(command dirname "$FS_HEALTH_ENV_FILE")
    /usr/bin/mkdir -p "$dir" 2>/dev/null || return 0

    # Single-quote the values so a path containing spaces round-trips, and
    # escape any embedded single quote via the standard '\'' idiom. Without the
    # escape, a project path like /workspace/my's-project would terminate the
    # quoting early and turn the rest of the line into shell syntax rather than
    # data — the reader parses these values, so unescaped input there is a code
    # path, not just a wrong string.
    # PROJECT_ROOT is written EMPTY in workspace scope, and that empty value is
    # meaningful rather than missing: it is what tells the cron leg to
    # re-discover repos under WORKSPACE_ROOT instead of repairing one fixed
    # path. A snapshot from an older image carries only a non-empty
    # PROJECT_ROOT, which the reader still honors as single scope, so an
    # upgrade-in-place keeps working until the next boot rewrites it.
    local escaped_root="${SNAPSHOT_PROJECT_ROOT//\'/\'\\\'\'}"
    local escaped_workspace="${WORKSPACE_ROOT//\'/\'\\\'\'}"
    local escaped_skip="${SKIP_CASE_FIX:-false}"
    escaped_skip="${escaped_skip//\'/\'\\\'\'}"

    # Write to a temp file and rename into place. The hourly cron leg may read
    # this while a fast container restart is rewriting it; rename is atomic on
    # the same filesystem, so the reader sees either the old or the new file,
    # never a half-written one.
    local tmp="${FS_HEALTH_ENV_FILE}.tmp.$$"
    {
        command echo "PROJECT_ROOT='${escaped_root}'"
        command echo "WORKSPACE_ROOT='${escaped_workspace}'"
        command echo "SKIP_CASE_FIX='${escaped_skip}'"
    } >"$tmp" 2>/dev/null || {
        /usr/bin/rm -f "$tmp" 2>/dev/null || true
        return 0
    }
    /usr/bin/mv -f "$tmp" "$FS_HEALTH_ENV_FILE" 2>/dev/null || {
        /usr/bin/rm -f "$tmp" 2>/dev/null || true
        return 0
    }
}

# ============================================================================
# Skip gate
# ============================================================================

if [ "${SKIP_CASE_CHECK:-false}" = "true" ]; then
    # Drop any snapshot from a boot before the opt-out was set — otherwise the
    # cron leg would keep repairing for a user who explicitly opted out.
    remove_env_snapshot
    exit 0
fi

# ============================================================================
# Configuration
# ============================================================================

# Every path this script vets or persists is resolved with `cd "$x" && pwd -P`.
# An inherited CDPATH makes bash's `cd` search it for a bare relative name (and
# print the match to stdout), so the denylist, the snapshot and the scan could
# each resolve `project` to a different directory than the cwd-relative one the
# .git gate tested (issue #1920 review). Cleared once here so no call site can
# forget it.
unset CDPATH

# Scope resolution (issue #828).
#
# The DISTINCTION is whether PROJECT_ROOT was supplied, not what it contains —
# so an explicitly-named root that turns out not to be a repo still reports and
# clears the snapshot the way it always did, rather than silently widening to a
# workspace scan the caller did not ask for.
#
# `${PROJECT_ROOT+x}` (set, including empty) rather than `${PROJECT_ROOT:-}`:
# an exported-but-empty PROJECT_ROOT is a caller mistake, and treating it as
# "single scope on the empty path" surfaces that, where treating it as unset
# would quietly scan the whole workspace instead. The single-scope bail-out
# reports it on stderr (issue #917). 40-project-health-check.sh shares this
# set-vs-empty distinction, so one bad env value gets one outcome per boot.
if [ -n "${PROJECT_ROOT+x}" ]; then
    FS_HEALTH_SCOPE=single
else
    FS_HEALTH_SCOPE=workspace
    PROJECT_ROOT=""
fi

WORKSPACE_ROOT="${WORKSPACE_ROOT:-/workspace}"

# What the snapshot records for PROJECT_ROOT: the single root in single scope,
# empty in workspace scope (see write_env_snapshot).
SNAPSHOT_PROJECT_ROOT="$PROJECT_ROOT"

CASE_DETECT_SCRIPT="${CASE_DETECT_SCRIPT:-/usr/local/bin/detect-case-sensitivity.sh}"
LOG_PREFIX="[fs-health]"

# Reject a workspace root that would turn one typo into a filesystem-wide sweep
# (issue #916).
#
# The value is taken verbatim from the environment and drives an UNATTENDED
# write scan — every boot and hourly from cron. `WORKSPACE_ROOT=/` would
# enumerate every top-level directory and repair any that looks like a repo.
#
# An EMPTY value needs no arm here: the `:-` above has already replaced it with
# /workspace. That is the right outcome (the documented default, not a sweep),
# and an `''` case arm would be a branch nothing can reach.
#
# Rejected by REPORTING and scanning nothing, rather than silently falling back
# to /workspace: a run that inspects a different tree than the operator asked
# for is the silent-wrong-target class this module already exists to fix (#828).
# The snapshot is deliberately NOT written on this path, so the hourly leg does
# not inherit a root the boot run refused.
FS_HEALTH_ROOT_REJECTED=false
case "$WORKSPACE_ROOT" in
    /*) ;;
    *)
        # A relative root resolves against whatever cwd the caller happened to
        # have — under cron that is the user's home. Refuse rather than guess.
        command echo "$LOG_PREFIX refusing to scan WORKSPACE_ROOT='${WORKSPACE_ROOT}' — it must be an absolute path" >&2
        FS_HEALTH_ROOT_REJECTED=true
        ;;
esac

# Compare the RESOLVED root against /, not the literal string. A string match on
# '/' alone is trivially bypassed by any path-equivalent spelling — `//` (POSIX
# collapses a leading double slash), `/.`, or a concatenation that produced
# `/workspace/..` — each of which `find` then walks as the real filesystem root,
# reproducing exactly the sweep this guard exists to prevent. Measured: `//`
# enumerated //sbin, //lib, //bin … before this check was added.
#
# A doubled slash is not only an adversarial input; it is what "${BASE}/${SUB}"
# produces when either half is already slashed, so this is reachable by ordinary
# misconfiguration.
#
# An unresolvable root is left to the existing "does not exist" report below
# rather than rejected here, so a simple typo keeps its clearer diagnostic.
#
# Shared by BOTH scopes (issue #922): #916 added this for WORKSPACE_ROOT only,
# so `PROJECT_ROOT=/` walked straight past it. Single scope applies the
# denylist, but NOT the absolute-path rule above — `workspace-fs-health .` is a
# supported on-demand call, and an operator at a terminal naming "." means the
# directory they are in, not a guess.
#
# Args: $1 = variable name (for the report), $2 = its value.
# Returns 1, after reporting, when the value names a root this script refuses.
fs_health_root_is_scannable() {
    local name="$1" value="$2" resolved candidate

    resolved=$(cd -- "$value" 2>/dev/null && pwd -P) || resolved=""
    # Collapse repeated leading slashes before comparing. `pwd -P` does NOT do
    # this for the two-slash case: POSIX explicitly permits an implementation to
    # treat a leading `//` as distinct, and this one does — measured, `cd // &&
    # pwd -P` prints `//`, so a bare `= "/"` comparison still let `//` through
    # and the sweep proceeded.
    while [ "$resolved" != "${resolved#//}" ]; do
        resolved="${resolved#/}"
    done

    # Refuse the filesystem root AND the well-known system trees, which #916
    # names in the same breath: "a typo naming `/` or `/home` turns into a wide
    # unattended write sweep". `/home` is the more likely typo of the two and the
    # worse outcome — one directory per user account, each a plausible repo
    # holder, all written to by a job nobody is watching.
    #
    # A DENYLIST, not an allowlist, is the right shape here. An allowlist (say,
    # "must be under /workspace") would refuse the legitimate operator who mounts
    # a workspace at /srv/code or /data — a real configuration this script has no
    # business vetoing. The denylist only has to name the handful of trees that
    # are never a workspace, and being wrong about one of those is a refusal an
    # operator sees and can override by choosing a different root, not a silent
    # write into somewhere they did not name.
    #
    # Matched on the RESOLVED path, so the same spelling tricks the root check
    # collapses (/home/, //home, /home/x/..) cannot walk past this either.
    # Test BOTH the resolved path and the literal one. Neither alone is enough,
    # and a sweep over the whole list is what showed it — a single spot check on
    # /home passed while six entries went unrefused:
    #
    #   /bin /sbin /lib   resolve to /usr/bin, /usr/sbin, /usr/lib on a
    #                     merged-/usr distro, so the RESOLVED path is not in the
    #                     list even though the literal one is
    #   /root /lib32 /lib64
    #                     are not `cd`-able as the container user, so resolution
    #                     yields "" and a resolved-only check skipped them
    #                     entirely — the arm that most needed to fire
    #
    # Matching the literal too closes both, and costs nothing: a path spelled
    # exactly as a system root is refused whether or not it can be resolved.
    for candidate in "$resolved" "${value%/}"; do
        [ -n "$candidate" ] || continue
        case "$candidate" in
            '/')
                command echo "$LOG_PREFIX refusing to scan ${name}='${value}' — it resolves to the filesystem root" >&2
                return 1
                ;;
            /home | /root | /etc | /usr | /var | /opt | /srv | /tmp | /boot | /dev | /proc | /sys | /run | /bin | /sbin | /lib | /lib32 | /lib64 | /mnt | /media | /usr/bin | /usr/sbin | /usr/lib | /usr/lib32 | /usr/lib64 | /usr/local)
                command echo "$LOG_PREFIX refusing to scan ${name}='${value}' — '${candidate}' is a system directory, not a workspace" >&2
                return 1
                ;;
        esac
    done

    return 0
}

if [ "$FS_HEALTH_ROOT_REJECTED" != "true" ] &&
    ! fs_health_root_is_scannable WORKSPACE_ROOT "$WORKSPACE_ROOT"; then
    FS_HEALTH_ROOT_REJECTED=true
fi

# Neutralize an inherited git environment before ANY git runs (issue #886).
#
# `git -C <dir>` does NOT win against these variables — git reads the
# environment first and `-C` only changes the working directory it starts from.
# So a caller that exported any of them redirects every probe below at a
# DIFFERENT repository, while the code still reads as if it were scoped to
# PROJECT_ROOT:
#
#   GIT_DIR / GIT_WORK_TREE  — repoint --git-dir and --show-toplevel, which can
#                              make repair_linked_worktrees' "am I the main
#                              worktree?" gate compare two paths that say
#                              nothing about PROJECT_ROOT. The gate is what
#                              keeps the walk loop-free, so a skewed answer
#                              either disables the #882 repair or enumerates
#                              some other repo's worktrees.
#   GIT_COMMON_DIR           — repoints the OTHER half of that same equality.
#   GIT_INDEX_FILE           — makes `ls-files` enumerate a foreign index, which
#                              is what check_symlinks and the submodule walk
#                              iterate. This one reaches past the worktree pass
#                              into the two original repairs.
#   GIT_OBJECT_DIRECTORY     — defense-in-depth ONLY, and deliberately untested.
#                              Measured against every probe this script makes
#                              (ls-files, rev-parse --git-dir/--show-toplevel,
#                              worktree list): a leak bends none of them, because
#                              they all read refs and the index, never object
#                              content. There is no observable behavior to
#                              regression-test, so unlike its four siblings it
#                              gets no immunity test — an absence to leave alone,
#                              not an oversight to fill.
#
# The CONFIG-REDIRECT family is cleared too (issue #894), for a different and
# more concrete reason than the identity vars above — and NOT the reason #886
# first gave for leaving them out.
#
#   GIT_CONFIG (the legacy singular form)
#   GIT_CONFIG_GLOBAL / GIT_CONFIG_SYSTEM
#   GIT_CONFIG_COUNT (+ its GIT_CONFIG_KEY_<n> / GIT_CONFIG_VALUE_<n> pairs)
#   GIT_CONFIG_PARAMETERS
#
# #886 argued these bought "no security boundary" — anyone able to set them
# could run git directly — and left them alone. That framing was wrong, because
# the risk here is not an attacker. It is a SILENT NO-OP, the same class #886
# exists to fix. Measured end-to-end against this script:
#
#   clean run     -> "set core.ignorecase=true", repo-local value written
#   GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.ignorecase GIT_CONFIG_VALUE_0=true
#                 -> repo-local value NEVER written, and NOTHING printed
#
# check_ignorecase reads core.ignorecase, sees the injected `true`, and takes its
# "already correct — say nothing" early return. An inherited value from anywhere
# — a wrapper, a CI job, a developer's shell — therefore disables the repair
# with no diagnostic. What that repair prevents is in this file's own header: on
# a case-insensitive mount, `git clean -fd` unlinks the shared inode and destroys
# tracked source. `-C` does not protect the read; git resolves config from the
# environment first.
#
# Clearing GIT_CONFIG_COUNT alone neutralizes the indexed pairs — git ignores
# GIT_CONFIG_KEY_<n>/VALUE_<n> without a count — so no unbounded enumeration of
# _<n> names is needed.
#
# GIT_CONFIG_PARAMETERS is the MOST LIKELY of these to be set by accident, and
# the most dangerous. Git populates it ITSELF: any `git -c key=value ...`
# exports it to every child process, so an ancestor `git -c` anywhere — a hook,
# an alias, a wrapper, a CI step — reaches this script without anyone having
# deliberately exported a GIT_* variable. Measured:
#
#   GIT_CONFIG_PARAMETERS="'core.ignorecase'='true'"  -> read returns 'true'
#   git -c core.ignorecase=true <alias running a child git> -> child reads 'true'
#
# And unlike the file-redirect vars, `-c` values sit at the TOP of git's config
# precedence — above the repo-local file. So this one suppresses the repair even
# on a repo whose local core.ignorecase is explicitly `false`, which is exactly
# the state check_ignorecase exists to correct. Caught by the #894 review, not
# by the original sweep.
#
# GIT_CONFIG (singular, legacy) is the WORST of the set, and the only one whose
# failure is not silent. It affects just the `git config` subcommand — which is
# exactly what check_ignorecase uses, twice, with no --file — and it diverts the
# WRITE as well as the read. Measured end-to-end against this script, on a repo
# whose local core.ignorecase is `false`:
#
#   [fs-health] git core.ignorecase is 'false' (incorrect for this mount)
#   [fs-health] set core.ignorecase=true          <- reported as repaired
#   repo-local core.ignorecase afterwards: false  <- but never written
#
# So this one produces a FALSE SUCCESS: the operator is told the repair landed,
# the log says so, and the setting that `git clean -fd` actually consults is
# untouched. Every other variable here can only make the repair vanish quietly;
# this one makes it lie. Caught in the second #894 review cycle.
#
# NOT cleared: GIT_CONFIG_NOSYSTEM, despite belonging to the same name family.
# It is an opt-OUT, not a redirect: git reads /etc/gitconfig by default, and
# NOSYSTEM is how a caller DISABLES that. Unsetting it would not restore a
# default — it would re-enable a config source someone deliberately turned off,
# which is the opposite of this block's purpose and could itself pull in a
# system-level core.ignorecase. (This image does ship an /etc/gitconfig; it sets
# pager/diff options and no core.ignorecase today, but that is a fact about
# today's image, not a guarantee.) Dropped from the list after review.
#
# Safe to clear: nothing in this repo (script, test, wrapper, CI job, Dockerfile)
# supplies git config through the environment, and a normal config read is
# unaffected by the unset. Both verified by repo-wide grep in #894.
#
# NOT cleared: GIT_CEILING_DIRECTORIES. Measured inert against all three
# rev-parse probes here (--git-dir, --git-common-dir, --show-toplevel are
# unchanged under it) because `-C` supplies an absolute starting point, so no
# discovery walk crosses the ceiling. Reviewers listed it alongside the config
# family; measurement says it does not belong. Recorded rather than silently
# omitted, the same treatment GIT_OBJECT_DIRECTORY gets above.
#
# THE RULE, for anyone extending this list: a variable belongs here when it
# demonstrably bends a probe THIS script makes — verified by measurement, not by
# category. That is the boundary #894 settled. Both #894 review cycles found a
# variable the previous sweep had missed (GIT_CONFIG_PARAMETERS, then the legacy
# GIT_CONFIG), and in each case reasoning by name family is what missed it —
# measure the specific variable against the specific probe instead.
#
# THE SPACE IS CLOSED, as of #894 — this list is complete, not a running tally.
# Rather than keep discovering these one review cycle at a time, every git
# environment variable documented as touching config resolution, repo discovery,
# the index, or pathspecs was swept against every call shape this script makes:
# `config --get`, `config <k> <v>` (the write), `rev-parse --git-dir`,
# `rev-parse --git-common-dir`, `rev-parse --show-toplevel`,
# `worktree list --porcelain`, and `ls-files -s`.
#
# These are the variables that move at least one probe. Every one is cleared by
# the unset below; the last column says which pass added it, so the table needs
# no summary count to be checked against — read the rows.
#
#   GIT_DIR                 --git-dir, --git-common-dir                   #886
#   GIT_COMMON_DIR          --git-common-dir                              #886
#   GIT_WORK_TREE           --show-toplevel, --git-dir, --git-common-dir  #886
#   GIT_INDEX_FILE          ls-files                                      #886
#   GIT_CONFIG              config read AND WRITE  (beats repo-local)     #894
#   GIT_CONFIG_PARAMETERS   config read            (beats repo-local)     #894
#   GIT_CONFIG_COUNT        config read            (beats repo-local)     #894
#   GIT_CONFIG_GLOBAL       config read            (fills a gap only)     #894
#   GIT_CONFIG_SYSTEM       config read            (fills a gap only)     #894
#
# Deliberately NO total is stated here. Three separate review cycles caught a
# summary count in this comment drifting from the rows beneath it — first "five
# movers" (which silently omitted the gap-filling ones), then a "5 by #886 / 3
# by #894" split that matched neither the table nor the unset. A count is a
# second copy of the data that no test checks and every edit can falsify; the
# per-row annotation cannot drift, because it IS the data.
#
# Note #886 cleared five variables but only four appear here: GIT_OBJECT_DIRECTORY
# is inert against every probe (see its entry above) and was cleared for
# completeness, so it is not a mover.
#
# Measured INERT against all six shapes, and listed by name so a future reader
# can see they were checked rather than overlooked: GIT_CONFIG_NOSYSTEM,
# GIT_OBJECT_DIRECTORY, GIT_CEILING_DIRECTORIES, GIT_DISCOVERY_ACROSS_FILESYSTEM,
# GIT_ATTR_NOSYSTEM, GIT_NAMESPACE, GIT_ALTERNATE_OBJECT_DIRECTORIES, and all
# four pathspec toggles (GIT_GLOB_PATHSPECS, GIT_NOGLOB_PATHSPECS,
# GIT_LITERAL_PATHSPECS, GIT_ICASE_PATHSPECS).
#
# TWO SWEEP ARTIFACTS worth recording, because both produced a wrong answer the
# first time and would mislead anyone repeating this:
#
#   - Point GIT_OBJECT_DIRECTORY at a NONEXISTENT directory and every probe
#     appears to move — but that is git failing outright ("fatal: not a git
#     repository"), not a bent probe. Against a real directory it bends nothing,
#     which is what #886 measured and why it has no immunity test.
#   - Sweep the config probes on a fixture that ALREADY has a repo-local
#     core.ignorecase and the gap-filling movers vanish, because local wins.
#     A single fixture state cannot see the whole space; probe both.
#
# PRECEDENCE matters as much as membership, and splits the config movers in two:
#
#   GIT_CONFIG / GIT_CONFIG_PARAMETERS / GIT_CONFIG_COUNT   beat the local value
#   GIT_CONFIG_GLOBAL / GIT_CONFIG_SYSTEM                   lose to it
#
# The first tier is the dangerous one: it masks an explicitly wrong
# core.ignorecase=false, precisely the state check_ignorecase exists to correct.
# The second can only suppress the repair on a repo with no local value yet.
# Both are worth clearing; only the first can hide a repo that is actively
# broken, and only GIT_CONFIG also diverts the WRITE.
#
# WHY ONLY THIS SCRIPT. As of #894 this is the only script under lib/runtime/
# that runs git against a repository, so the rule needs no cross-script rollout:
# 60-setup-git.sh delegates to the setup-git command, check-installed-versions.sh
# only runs `git --version`, and workspace-fs-health-cron.sh / -run.sh merely
# invoke this file. (lib/workspace-fs-health-repo-tree.sh is not an exception:
# it is SOURCED into this process below, so this unset already covers it.) If
# another runtime script starts shelling out to git — in
# particular anything that reads or writes config — this same neutralization
# belongs there too, and it should be hoisted into a shared helper rather than
# copied.
#
# Unset ONCE here rather than wrapping each call in `env -u`: git is invoked
# from several functions, so per-call wrapping is one chance to miss per call
# site and leaves every future git line inheriting the bug by default. (#886
# said "nine call sites"; the real number was eight, and it has since changed
# again — which is the argument for the unset, not against it, and the reason
# this no longer quotes a number.) This is safe precisely because the script is EXEC'd, never sourced —
# the Dockerfile installs it to /etc/container/startup/ and both
# workspace-fs-health-cron.sh and workspace-fs-health-run.sh invoke it by path —
# so nothing but this process sees the cleared environment.
#
# This repo has hit the leak class before: GIT_DIR leaking into the pre-push
# hook failed 6/9 temp-repo tests (.claude/memory/git-env-leak-breaks-worktree-tests.md).
unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
    GIT_CONFIG GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM GIT_CONFIG_COUNT \
    GIT_CONFIG_PARAMETERS

# Injection seam for EVERY git call this script makes (#886, widened in #922).
#
# SCOPE. It began as a seam for the four resolution probes in
# repair_linked_worktrees alone. Issue #922 routed every repair through fs_git
# (lib/workspace-fs-health-repo-tree.sh), which pins the validated git dir and
# calls git through this seam — so a test can now also make a git call SWAP a
# `.git` pointer mid-run, which is the only way to win the gate-to-write race
# on demand and prove the pin holds. Bare `git` survives only in log text.
#
# WHY THE PROBES NEEDED IT FIRST. They are guarded by `|| return 0` by design —
# this script must never be why a container fails to start — which makes their
# failure path invisible: exactly how the git-2.31 `--path-format=absolute`
# regression no-opped the whole #882 feature on Debian 11 (git 2.30.2) with no
# diagnostic — that distro is gone (#933), but the silent-failure shape it
# exposed is not. Substituting the binary is the only way to drive such a
# failure on demand.
#
# A PATH-shadowed stub does NOT work here: /etc/bash_env rebuilds PATH for
# non-interactive bash, so the stub is silently ignored inside this script's own
# bash invocation (.claude/memory/bash-env-breaks-path-stubs.md). Hence a seam,
# matching CASE_DETECT_SCRIPT / FS_HEALTH_STAT / FS_HEALTH_SU.
FS_HEALTH_GIT="${FS_HEALTH_GIT:-git}"

# Injection seam for the symlink staleness probe. Neither nlink=0 nor size=0 can
# be produced on demand — they are filesystem cache artifacts — so the only way
# to exercise the repair (rather than just its inaction) is to substitute the
# stat call. Matches the CASE_DETECT_SCRIPT / FS_HEALTH_SU seams already here.
FS_HEALTH_STAT="${FS_HEALTH_STAT:-/usr/bin/stat}"

# Injection seam for the symlink-xattr ELOOP probe (issue #977). Same reasoning
# as FS_HEALTH_STAT above, for the same reason: ELOOP on the xattr listing is a property
# of the host mount stack, so it cannot be produced on demand on a healthy
# filesystem — substituting the probe is the only way to drive the reporting
# path rather than just its silence.
#
# The probe is a COMMAND that takes one path and exits:
#   0 = xattr call answered normally (healthy — includes "no xattrs")
#   1 = the call failed with ELOOP (the #977 condition)
#   2 = could not determine (probe runtime missing, unexpected error)
#
# It must probe the xattr LISTING (llistxattr), which is what os.listxattr
# issues — not a named fetch. Measured on the affected mount, the two differ:
#
#   llistxattr(symlink)            -> ELOOP    (40)   <- the #977 condition
#   lgetxattr(symlink, "user.x")   -> ENODATA  (61)
#   lgetxattr(regular, "user.x")   -> ENODATA  (61)
#
# So a named fetch answers identically on a healthy file and an affected
# symlink, and would report every mount clean. The listing is the call that
# discriminates, and it is the one whose ELOOP surfaces in BuildKit's
# "too many levels of symbolic links" abort.
#
# python3 rather than getfattr: getfattr is NOT installed in these images
# (attr package absent), python3 always is. A PATH-shadowed stub cannot replace
# it — /etc/bash_env rebuilds PATH for every non-interactive bash, so the stub is
# silently ignored inside this script's own invocation
# (.claude/memory/bash-env-breaks-path-stubs.md). Hence a seam, not a stub.
FS_HEALTH_XATTR_PROBE="${FS_HEALTH_XATTR_PROBE:-}"

# Submodule recursion depth cap. Purely a containment backstop: a gitlink graph
# is acyclic in practice, but this script must never be the reason a container
# fails to start, and 8 is far past any real nesting.
#
# Validated numeric because it is compared with `-lt`: a non-integer would make
# `[` write "integer expression expected" to stderr at every level AND evaluate
# false, silently disabling submodule traversal entirely. Falling back to the
# default is strictly better than half-failing on a typo.
FS_HEALTH_MAX_DEPTH="${FS_HEALTH_MAX_DEPTH:-8}"
case "$FS_HEALTH_MAX_DEPTH" in
    '' | *[!0-9]*) FS_HEALTH_MAX_DEPTH=8 ;;
esac

# Report-only mode: detect and warn, but make no changes.
#
# Read by the sourced repo-tree fragment, which the pre-commit shellcheck (no
# -x) cannot follow — hence the SC2034 directives on both assignments.
# shellcheck disable=SC2034
FIX_ENABLED=true
# shellcheck disable=SC2034
if [ "${SKIP_CASE_FIX:-false}" = "true" ]; then
    FIX_ENABLED=false
fi

# ============================================================================
# git availability
# ============================================================================

# Nothing below can run without git, in either scope.
if ! command -v git >/dev/null 2>&1; then
    remove_env_snapshot
    exit 0
fi

# ============================================================================
# Filesystem case-sensitivity detection
# ============================================================================
# detect-case-sensitivity.sh exit codes: 0=case-sensitive, 1=case-insensitive,
# 2=error (missing path, not writable). An error is NOT evidence of either
# state, so it must not trigger a repair.
#
# Detected PER REPO rather than once for the whole run (issue #828). Under a
# workspace scan the roots are separate mounts by construction — that is what
# makes them separate entries under /workspace — and two mounts can genuinely
# differ in case-sensitivity. A single verdict sampled from whichever repo
# happened to be first would then be applied to the others as if it described
# them.
#
# FS_CASE_STATE remains an override so tests can force a verdict without a real
# case-insensitive filesystem: when it is already set in the environment,
# detection is skipped entirely and every root uses the forced value. Values:
# sensitive | insensitive | unknown.
FS_CASE_STATE_FORCED=false
if [ -n "${FS_CASE_STATE+x}" ]; then
    FS_CASE_STATE_FORCED=true
fi

# Args: $1 = repo root. Sets the global FS_CASE_STATE for that root.
detect_case_state() {
    local root="$1"

    [ "$FS_CASE_STATE_FORCED" = "true" ] && return 0

    FS_CASE_STATE=unknown
    if [ -x "$CASE_DETECT_SCRIPT" ] && [ -w "$root" ]; then
        QUIET=true "$CASE_DETECT_SCRIPT" "$root" >/dev/null 2>&1
        case "$?" in
            0) FS_CASE_STATE=sensitive ;;
            1) FS_CASE_STATE=insensitive ;;
            *) FS_CASE_STATE=unknown ;;
        esac
    fi

    return 0
}

# ============================================================================
# Per-repo-tree checks (sourced fragment, issue #1090)
# ============================================================================
# check_ignorecase, check_symlinks (+ symlink_stale_reason),
# check_symlink_xattr, check_stale_index_lock and the repair_repo_tree walk that
# runs them live in lib/runtime/lib/workspace-fs-health-repo-tree.sh. Sourced
# HERE, not at the top, so every global and FS_HEALTH_* seam it reads is already
# set.
#
# The path is chosen ONLY from fixed locations, never from the environment —
# the same rule #968 applied to an env-chosen exec path. This script runs as
# root from cron's re-exec chain and at every boot; an env-selected file to
# source would be an arbitrary-code seam for whoever controls the environment.
#
#   1. lib/ beside this script — the source tree, which is what the tests run.
#   2. /opt/container-runtime/lib — the installed copy. The Dockerfile copies
#      this script alone into /etc/container/startup/, so (1) does not exist
#      there; the runtime tree (lib/ included) is installed separately.
#
# A missing fragment reports and exits 0: this script must never be why a
# container fails to start. The env snapshot is left alone, so a broken image
# does not also silently disable the hourly leg once fixed.
_fs_health_repo_tree_lib="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)/lib/workspace-fs-health-repo-tree.sh"
if [ ! -f "$_fs_health_repo_tree_lib" ]; then
    _fs_health_repo_tree_lib="/opt/container-runtime/lib/workspace-fs-health-repo-tree.sh"
fi
if [ ! -f "$_fs_health_repo_tree_lib" ]; then
    command echo "$LOG_PREFIX Warning: workspace-fs-health-repo-tree.sh not found — skipping all repo checks" >&2
    exit 0
fi
# shellcheck source=lib/runtime/lib/workspace-fs-health-repo-tree.sh
source "$_fs_health_repo_tree_lib"
unset _fs_health_repo_tree_lib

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
    git_dir=$(cd "$project_root" 2>/dev/null && cd "$git_dir" 2>/dev/null && pwd -P) || return 0
    common_dir=$(cd "$project_root" 2>/dev/null && cd "$common_dir" 2>/dev/null && pwd -P) || return 0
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
    main_toplevel=$(cd "$main_toplevel" 2>/dev/null && pwd -P) || return 0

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
        wt=$(cd "$wt_listed" 2>/dev/null && pwd -P) || wt="$wt_listed"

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
                command printf '%s %q: worktree git dir %q is not registered under %q — not repairing\n' \
                    "$LOG_PREFIX" "${label%/}" "$wt_git_dir" "$common_dir" >&2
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
            command printf '%s %q: worktree git dir %q is registered to %q, not to this worktree — not repairing\n' \
                "$LOG_PREFIX" "${label%/}" "$wt_git_dir" "${wt_back:-<no back-pointer>}" >&2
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
            command echo "$LOG_PREFIX ${label%/} is outside the project root — repairing symlinks there (case verdict not applied)" >&2

            saved_state="$FS_CASE_STATE"
            FS_CASE_STATE=unknown
            repair_repo_tree "$wt" "$label" 0 "$wt_git_dir"
            FS_CASE_STATE="$saved_state"
        fi
    done < <(fs_git "$project_root" "$pinned_git_dir" worktree list --porcelain 2>/dev/null |
        /usr/bin/awk '/^worktree / { print substr($0, 10) }')

    return 0
}

# ============================================================================
# Repo discovery
# ============================================================================

# Roots already covered this run, newline-delimited and resolved with `pwd -P`.
# Consulted by scan_root to make a second visit to the same directory a no-op.
FS_HEALTH_SCANNED=""

# Resolve a path the way the ledger stores it. Falls back to the literal path
# when it cannot be entered, which keeps an unreadable root comparable to itself.
fs_health_resolve() {
    (cd "$1" 2>/dev/null && pwd -P) || command printf '%s' "$1"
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
    entry_resolved=$(cd "$entry" 2>/dev/null && pwd -P) || return 1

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
            rev_err=$(command grep -m 1 '^fatal:' "/dev/fd/$rev_errfd" 2>/dev/null) ||
                rev_err=$(command head -n 1 "/dev/fd/$rev_errfd" 2>/dev/null) || true
            rev_err="${rev_err:-no error output}"
        fi
        exec {rev_errfd}>&-
    else
        git_dir=$("$FS_HEALTH_GIT" -C "$entry_resolved" rev-parse --absolute-git-dir 2>/dev/null) || rev_rc=$?
        rev_err="reason not captured: no scratch file"
    fi
    if [ "$rev_rc" -ne 0 ]; then
        rev_err="${rev_err//[[:cntrl:]]/?}"
        # [[:cntrl:]] does not cover the Unicode bidi controls (issue #1932),
        # and a planted path holding U+202E RIGHT-TO-LEFT OVERRIDE would
        # visually reorder the rest of the line in a terminal. They are spelled
        # as their UTF-8 bytes, not $'\u…': that escape only encodes under a
        # UTF-8 locale, while a byte pattern matches under C and UTF-8 alike.
        # Bidi: U+061C, U+200E-U+200F, U+202A-U+202E, U+2066-U+2069. Invisible
        # or line-breaking format: U+200B-U+200D, U+2028-U+2029, U+2060, U+FEFF.
        local rev_fmt rev_i rev_hex
        local -a rev_fmts=($'\xd8\x9c'
            $'\xe2\x80\x8b' $'\xe2\x80\x8c' $'\xe2\x80\x8d' $'\xe2\x80\x8e' $'\xe2\x80\x8f'
            $'\xe2\x80\xa8' $'\xe2\x80\xa9'
            $'\xe2\x80\xaa' $'\xe2\x80\xab' $'\xe2\x80\xac' $'\xe2\x80\xad' $'\xe2\x80\xae'
            $'\xe2\x81\xa0' $'\xe2\x81\xa6' $'\xe2\x81\xa7' $'\xe2\x81\xa8' $'\xe2\x81\xa9'
            $'\xef\xbb\xbf')
        # The C1 controls U+0080-U+009F (CSI, OSC, NEL…) are [[:cntrl:]] only
        # under a UTF-8 locale; under C their UTF-8 pairs are two plain bytes.
        for ((rev_i = 0x80; rev_i <= 0x9f; rev_i++)); do
            command printf -v rev_hex '%x' "$rev_i"
            command printf -v rev_fmt '%b' "\\xc2\\x$rev_hex"
            rev_fmts+=("$rev_fmt")
        done
        for rev_fmt in "${rev_fmts[@]}"; do
            rev_err="${rev_err//"$rev_fmt"/?}"
        done
        # Capped AFTER neutralizing, so a cut can never split a control
        # character before it was replaced: the pointer is attacker-writable,
        # and a planted path must not flood the log line. The cap counts
        # characters under a UTF-8 locale and bytes under C; either bounds it.
        # Under C a cut can split an ordinary multibyte character, leaving an
        # invalid fragment before the mark — cosmetic, since every control in
        # the list is already a single '?' and a fragment cannot form one.
        if [ "${#rev_err}" -gt 300 ]; then
            rev_err="${rev_err:0:300}…"
        fi
        # %q, like the symlink refusal in discover_repos: the name is chosen by
        # whoever can write under the workspace, so it must not forge log lines.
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
    ws_resolved=$(cd "$WORKSPACE_ROOT" 2>/dev/null && pwd -P) || return 0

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
        entry_resolved=$(cd "$entry" 2>/dev/null && pwd -P) || continue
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

# ============================================================================
# Run
# ============================================================================

if [ "$FS_HEALTH_SCOPE" = "single" ]; then
    # A worktree's .git is a *file* pointing at the real git dir, not a
    # directory, so accept either shape.
    #
    # The bail-out clears the snapshot: there is nothing here for the cron leg
    # to repair, and a snapshot left from an earlier boot would point it at a
    # project that is no longer mounted. This is the ONE path that still does
    # so — a workspace-scope run that finds no repos writes the snapshot instead
    # (see below), because "no repos under the workspace right now" is not the
    # same claim as "the single root you named is gone".
    #
    # An exported-but-empty PROJECT_ROOT takes the same bail-out, but REPORTS
    # it rather than exiting silently (issue #917): clearing the snapshot turns
    # both legs off with no output — the shape #828 fixed, reached through an
    # unresolved compose interpolation instead of an empty WORKING_DIR. Checked
    # on its own, before the .git test, because "${PROJECT_ROOT}/.git" with an
    # empty root is /.git, which a repo mounted at / would satisfy.
    if [ -z "$PROJECT_ROOT" ]; then
        command echo "$LOG_PREFIX PROJECT_ROOT is set but empty — nothing to inspect (unset it to scan $WORKSPACE_ROOT)" >&2
        remove_env_snapshot
        exit 0
    fi
    # Same `/`-and-system-directory refusal the workspace scope gets (issue
    # #922) — checked BEFORE the .git test, so `PROJECT_ROOT=/` is reported
    # rather than silently exiting because / happens to have no .git today.
    # Clears the snapshot like the other single-scope bail-outs: the hourly leg
    # must not inherit a root this run refused.
    if ! fs_health_root_is_scannable PROJECT_ROOT "$PROJECT_ROOT"; then
        remove_env_snapshot
        exit 0
    fi
    if [ ! -e "${PROJECT_ROOT}/.git" ]; then
        remove_env_snapshot
        exit 0
    fi

    # Persist a RELATIVE root as the absolute directory it named (issue #1920).
    # This run resolved `.` against its own cwd, but the hourly cron leg starts
    # somewhere else (typically $HOME), so a literal `.` in the snapshot would
    # point it at a directory nobody named and the denylist never vetted — a
    # dotfiles repo at $HOME would pass and have core.ignorecase rewritten.
    # Resolved here, AFTER the denylist and .git gates, so only a root this run
    # validated is ever persisted. An absolute root is kept verbatim: it already
    # means the same thing from every cwd, and resolving it would freeze a
    # symlinked mount to whatever it pointed at during this boot.
    case "$PROJECT_ROOT" in
        /*) ;;
        *)
            # The .git test above already needed search permission on this
            # directory, so the cd only fails if the root vanished or changed
            # in between — a race no fixture can stage reliably, which is why
            # this branch has no test yet (tracked in #1948, along with `cd --`
            # for the remaining call sites). The scan could not enter the root
            # either. Bail out like the other single-scope gates, clearing the
            # snapshot rather than arming the hourly leg with the relative value.
            if ! SNAPSHOT_PROJECT_ROOT=$(cd -- "$PROJECT_ROOT" 2>/dev/null && pwd -P) ||
                [ -z "$SNAPSHOT_PROJECT_ROOT" ]; then
                command echo "$LOG_PREFIX cannot resolve PROJECT_ROOT='$PROJECT_ROOT' to an absolute path — nothing to inspect" >&2
                remove_env_snapshot
                exit 0
            fi
            ;;
    esac

    # No git dir passed: single scope has no discovery gate (the operator named
    # the root), so scan_root pins it itself.
    scan_root "$PROJECT_ROOT"
elif [ "$FS_HEALTH_ROOT_REJECTED" = "true" ]; then
    # The root was refused above and already reported. Scan nothing, and do NOT
    # write the snapshot — the hourly leg must not inherit a root this run
    # declined (issue #916). Still exit 0: a bad env var is an operator error to
    # surface, never a reason to fail container startup.
    :
else
    FS_HEALTH_REPO_COUNT=0
    while IFS= read -r -d '' fs_health_repo &&
        IFS= read -r -d '' fs_health_repo_root &&
        IFS= read -r -d '' fs_health_repo_git_dir; do
        [ -n "$fs_health_repo_root" ] && [ -n "$fs_health_repo_git_dir" ] || continue
        FS_HEALTH_REPO_COUNT=$((FS_HEALTH_REPO_COUNT + 1))

        # Label every line with the repo it came from (issue #828). The symlink
        # repair reports a path RELATIVE to its repo, which was unambiguous when
        # only one repo was ever scanned — but across a workspace the same
        # relative path usually exists in several repos at once (`AGENTS.md`,
        # `.codegraph`; the very files in the issue's own repro), so the bare
        # form names one file while reading as any of them.
        #
        # check_ignorecase already prints an absolute root, so this closes the
        # gap for the OTHER repair. The prefix carries a trailing slash because
        # it is interpolated as "${label_prefix}${rel}", and it composes with the
        # submodule/worktree prefixes appended beneath it —
        # "/workspace/app/.worktrees/issue-1/AGENTS.md".
        #
        # The repairs run in the RESOLVED root against the VALIDATED git dir
        # discovery handed over (issue #922); only the label keeps the path as
        # the operator's workspace spells it.
        scan_root "$fs_health_repo_root" "${fs_health_repo%/}/" "$fs_health_repo_git_dir"
    done < <(discover_repos)

    if [ "$FS_HEALTH_REPO_COUNT" -eq 0 ]; then
        # REPORT rather than exit silently (issue #828). "Nothing to inspect"
        # and "everything is healthy" were previously the same observable —
        # exit 0, no output — which is exactly how a container spent its entire
        # life repairing nothing without anyone noticing.
        if [ -d "$WORKSPACE_ROOT" ]; then
            command echo "$LOG_PREFIX no git repositories found under $WORKSPACE_ROOT — nothing to inspect" >&2
        else
            command echo "$LOG_PREFIX workspace root $WORKSPACE_ROOT does not exist — nothing to inspect" >&2
        fi
    fi
fi

# Record the resolved environment so the hourly cron leg can re-run this same
# script with the same scope and the same opt-out. Written last, so the snapshot
# only ever describes a run that actually completed.
#
# Written even when a workspace scan found ZERO repos, which is the point of the
# #828 fix: discovery re-runs on every invocation, so an empty workspace today
# must still leave the hourly leg armed for a repo mounted an hour from now.
# Removing the snapshot there is what made the old bail-out permanent.
#
# The ONE workspace-scope exception is a REFUSED root (issue #916): zero repos
# means "nothing here yet, check again in an hour", but a rejected root means
# "this value is not one we scan at all", and arming the hourly leg with it would
# re-refuse sixty times a day — or, worse, act on it if the guard ever loosened.
if [ "$FS_HEALTH_ROOT_REJECTED" != "true" ]; then
    write_env_snapshot
fi
