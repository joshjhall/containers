#!/usr/bin/env bash
# Unit tests: with-op-secrets + the op-secrets-cache lib are wired into the image
#
# The behavioural tests (tests/unit/runtime/with-op-secrets.sh) run the
# launcher from the source tree, so they stay green even if the Dockerfile
# stops shipping it. Dropping the launcher's COPY or chmod silently breaks every
# MCP server wrapped by `with-op-secrets` in the built image; moving the cache
# lib away from /opt/container-runtime/lib makes every consumer's `[ -f ]` guard
# skip it, so shells export nothing (issue #1900).
#
# Static, like tests/unit/runtime/workspace-fs-health-cron-entry.sh: reads the
# Dockerfile rather than a built image, so it stays in the no-Docker unit tier.
# Every Dockerfile predicate takes the file to check as $1 so the mutation
# tests can run the SAME predicate against a mktemp scratch copy — the tracked
# Dockerfile is never modified.

set -euo pipefail

# Source test framework
source "$(dirname "${BASH_SOURCE[0]}")/../../framework.sh"

# Initialize test framework
init_test_framework

# Test suite
test_suite "with-op-secrets image wiring"

DOCKERFILE="$PROJECT_ROOT/Dockerfile"
LAUNCHER_DEST="/usr/local/bin/with-op-secrets"
CACHE_LIB_SRC="lib/runtime/lib/op-secrets-cache.sh"
CACHE_LIB_DEST="/opt/container-runtime/lib/op-secrets-cache.sh"

# Scratch dir for mutated Dockerfile copies (outside the repo mount).
SCRATCH=$(/usr/bin/mktemp -d)
trap '/usr/bin/rm -rf "$SCRATCH"' EXIT

# ============================================================================
# Predicates (each takes the Dockerfile path; 0 = wired, 1 = not)
# ============================================================================

# The launcher COPY line, exactly as the Dockerfile writes it.
LAUNCHER_COPY="COPY lib/runtime/commands/with-op-secrets $LAUNCHER_DEST"

# Exactly one COPY of the launcher, in the FINAL build stage (the shipped
# image; the Dockerfile is multi-stage — a COPY in a builder stage never
# reaches it).
has_launcher_copy() {
    WANT="$LAUNCHER_COPY" /usr/bin/awk '
        /^FROM / { stage++ }
        $0 == ENVIRON["WANT"] { n++; copy_stage = stage }
        END { exit !(n == 1 && copy_stage == stage) }' "$1"
}

# The launcher path is a word inside a `RUN chmod 755 ...` block (the opening
# line plus its backslash continuations) — scoped to the block, because the
# same path also appears on the COPY line — and that block is in the final
# stage, after the COPY (a chmod before the file exists fails the build or,
# worse, chmods nothing).
has_launcher_chmod() {
    WANT="$LAUNCHER_COPY" DEST="$LAUNCHER_DEST" /usr/bin/awk '
        /^FROM / { stage++ }
        $0 == ENVIRON["WANT"] && !copy { copy = NR }
        /^RUN chmod 755 / { inb = 1; start = NR }
        inb {
            for (i = 1; i <= NF; i++)
                if ($i == ENVIRON["DEST"] && !chmod) { chmod = start; chmod_stage = stage }
            if ($0 !~ /\\[[:space:]]*$/) inb = 0
        }
        END { exit !(copy && chmod && copy < chmod && chmod_stage == stage) }' "$1"
}

# lib/ lands at /tmp/build-scripts, and /tmp/build-scripts/runtime is copied
# to /opt/container-runtime — so lib/runtime/X ends up at /opt/container-runtime/X.
# Both steps must sit in the FINAL build stage (the shipped image; the
# Dockerfile is multi-stage) with the COPY before the cp, or the tree the cp
# reads is not the one the COPY wrote.
has_runtime_tree_copy() {
    /usr/bin/awk '
        /^FROM / { stage++ }
        $0 == "COPY lib /tmp/build-scripts" && !copy { copy = NR; copy_stage = stage }
        /^RUN cp -r \/tmp\/build-scripts\/runtime \/opt\/container-runtime( |$)/ && !cp {
            cp = NR; cp_stage = stage
        }
        END {
            exit !(copy && cp && copy < cp && copy_stage == stage && cp_stage == stage)
        }' "$1"
}

# lib/runtime/lib/op-secrets-cache.sh is not excluded from the build context by
# a .dockerignore pattern matching it or any ancestor dir. Conservative: bash
# glob `*` also crosses `/`, and `!` re-includes are ignored, so anything that
# might exclude the lib is reported. `**/` prefixes are stripped (match
# anywhere), as is a leading or trailing `/`.
lib_not_dockerignored() {
    local pat cand anywhere
    while IFS= read -r pat || [ -n "$pat" ]; do
        pat="${pat%$'\r'}"
        case "$pat" in '' | '#'* | '!'*) continue ;; esac
        pat="${pat#/}"
        anywhere=false
        while [[ "$pat" == '**/'* ]]; do
            pat="${pat#'**/'}"
            anywhere=true
        done
        pat="${pat%/}"
        for cand in lib lib/runtime lib/runtime/lib "$CACHE_LIB_SRC"; do
            # $pat is a glob on purpose; `**/X` also matches X under any dir.
            # shellcheck disable=SC2053
            if [[ "$cand" == $pat ]] ||
                { [ "$anywhere" = true ] && [[ "$cand" == */$pat ]]; }; then
                return 1
            fi
        done
    done <"$1"
    return 0
}

# FILE has a line equal to LINE once leading indentation is stripped.
# Fixed-string + whole-line: assert_file_contains is an unanchored regex, so
# the `[` and `.` in these lines would match loosely or not at all.
has_line() {
    # One awk, no pipe: `sed | grep -q` dies of SIGPIPE (141) under pipefail
    # once grep matches early and stops reading.
    WANT="$2" /usr/bin/awk '{ sub(/^[[:space:]]+/, "") }
        $0 == ENVIRON["WANT"] { found=1; exit }
        END { exit !found }' "$1"
}

# Apply a mutation and assert it took. A no-op mutation (sed matched nothing)
# leaves no scratch file, and every predicate returns 1 on a missing file —
# which would read as "caught" without catching anything.
mutant_or_fail() {
    local rc=0
    MUTANT=$(mutate "$@") || rc=$?
    assert_equals "0" "$rc" "Mutation '$1' applied to a scratch copy"
    [ "$rc" = "0" ]
}

# Run a predicate and echo its exit status (safe under set -e).
rc_of() {
    local rc=0
    "$@" || rc=$?
    echo "$rc"
}

# Copy SRC (default: the Dockerfile) to scratch, apply a sed mutation, and prove
# the copy actually changed — a sed that matched nothing must not pass as
# "caught".
mutate() {
    local name="$1" expr="$2" src="${3:-$DOCKERFILE}" out="$SCRATCH/$1.mutant"
    /usr/bin/cp "$src" "$out"
    /usr/bin/sed -i -e "$expr" "$out"
    if /usr/bin/cmp -s "$src" "$out"; then
        echo "mutation '$name' did not change $src" >&2
        return 1
    fi
    echo "$out"
}

# ============================================================================
# Tests: real Dockerfile
# ============================================================================
test_launcher_copied() {
    assert_equals "0" "$(rc_of has_launcher_copy "$DOCKERFILE")" \
        "Dockerfile COPYs with-op-secrets to $LAUNCHER_DEST exactly once"
}

test_launcher_chmodded() {
    assert_equals "0" "$(rc_of has_launcher_chmod "$DOCKERFILE")" \
        "Dockerfile chmod 755 block covers $LAUNCHER_DEST"
}

test_runtime_tree_copied() {
    assert_equals "0" "$(rc_of has_runtime_tree_copy "$DOCKERFILE")" \
        "lib/runtime is copied to /opt/container-runtime"
}

test_cache_lib_under_runtime_dir() {
    # Under the copy chain above, this source path is what lands at
    # $CACHE_LIB_DEST — provided the build context does not drop it.
    assert_file_exists "$PROJECT_ROOT/$CACHE_LIB_SRC" \
        "op-secrets-cache.sh sits under lib/runtime/lib/"
    assert_equals "0" "$(rc_of lib_not_dockerignored "$PROJECT_ROOT/.dockerignore")" \
        ".dockerignore does not exclude $CACHE_LIB_SRC"
}

# Every consumer line that hard-codes the installed lib path, as
# "repo-relative-file|exact line (indent-stripped)": the launcher's default,
# and each bashrc loader's `[ -f ]` guard and `.` of the same path. One table
# drives both the real assertions and their per-entry mutants below.
CONSUMER_CHECKS=(
    "lib/runtime/commands/with-op-secrets|_lib=\"\${OP_SECRETS_CACHE_LIB:-$CACHE_LIB_DEST}\""
    "lib/features/lib/bashrc/op-secrets-cache.sh|if [ -f $CACHE_LIB_DEST ]; then"
    "lib/features/lib/bashrc/op-secrets-cache.sh|. $CACHE_LIB_DEST"
    "lib/features/lib/bashrc/op-cli.sh|if [ -f $CACHE_LIB_DEST ]; then"
    "lib/features/lib/bashrc/op-cli.sh|. $CACHE_LIB_DEST"
)

test_consumers_point_at_installed_lib() {
    local entry file want
    for entry in "${CONSUMER_CHECKS[@]}"; do
        file="${entry%%|*}" want="${entry#*|}"
        assert_equals "0" "$(rc_of has_line "$PROJECT_ROOT/$file" "$want")" \
            "$file has: $want"
    done
}

# ============================================================================
# Mutation tests: the predicates catch the regressions on scratch copies
# ============================================================================
test_mutant_no_copy_caught() {
    mutant_or_fail no-copy '\#^COPY lib/runtime/commands/with-op-secrets #d' || return 0
    local df="$MUTANT"
    assert_equals "1" "$(rc_of has_launcher_copy "$df")" \
        "Mutant (COPY line dropped) is caught"
}

test_mutant_duplicate_copy_caught() {
    # has_launcher_copy demands exactly one COPY; a duplicate must fail it.
    mutant_or_fail dup-copy '\#^COPY lib/runtime/commands/with-op-secrets #p' || return 0
    local df="$MUTANT"
    assert_equals "1" "$(rc_of has_launcher_copy "$df")" \
        "Mutant (COPY line duplicated) is caught"
}

test_mutant_copy_other_stage_caught() {
    # Launcher COPY moved into the first (builder) stage.
    mutant_or_fail copy-stage '\#^COPY lib/runtime/commands/with-op-secrets #d; 0,/^FROM /{/^FROM /a '"$LAUNCHER_COPY"'
}' || return 0
    local df="$MUTANT"
    assert_equals "1" "$(rc_of has_launcher_copy "$df")" \
        "Mutant (launcher COPY in another build stage) is caught"
}

test_mutant_copy_after_chmod_caught() {
    # Launcher COPY moved below its chmod: still once, still final stage, so
    # only the ordering check can catch it.
    mutant_or_fail copy-late '\#^COPY lib/runtime/commands/with-op-secrets #d; $a '"$LAUNCHER_COPY" || return 0
    local df="$MUTANT"
    assert_equals "0" "$(rc_of has_launcher_copy "$df")" \
        "Mutant (COPY after chmod) still has one final-stage COPY"
    assert_equals "1" "$(rc_of has_launcher_chmod "$df")" \
        "Mutant (COPY after chmod) is caught"
}

test_mutant_chmod_mode_caught() {
    # The launcher's chmod block loses its 755 mode (e.g. 644: not executable).
    # Anchored on the block's opening line, which lists _source-env-secrets
    # first; mutant_or_fail flags it if that line ever moves.
    mutant_or_fail chmod-mode 's#^RUN chmod 755 \(/usr/local/bin/_source-env-secrets\)#RUN chmod 644 \1#' || return 0
    local df="$MUTANT"
    assert_equals "1" "$(rc_of has_launcher_chmod "$df")" \
        "Mutant (launcher chmod block mode 644) is caught"
}

test_mutant_chmod_not_final_stage_caught() {
    # A stage appended after the chmod: it no longer runs in the shipped image.
    mutant_or_fail chmod-stage '$a FROM scratch AS later' || return 0
    local df="$MUTANT"
    assert_equals "1" "$(rc_of has_launcher_chmod "$df")" \
        "Mutant (launcher chmod not in the final stage) is caught"
}

test_mutant_no_chmod_caught() {
    # Drop only the chmod-block continuation line naming the launcher; the
    # COPY line stays, so a whole-file grep would wrongly still pass.
    mutant_or_fail no-chmod '\#^    /usr/local/bin/with-op-secrets \\$#d' || return 0
    local df="$MUTANT"
    assert_equals "0" "$(rc_of has_launcher_copy "$df")" \
        "Mutant (chmod dropped) still has the COPY line"
    assert_equals "1" "$(rc_of has_launcher_chmod "$df")" \
        "Mutant (chmod dropped) is caught despite the COPY line"
}

test_mutant_runtime_dir_moved_caught() {
    mutant_or_fail runtime-moved 's#^RUN cp -r /tmp/build-scripts/runtime /opt/container-runtime#RUN cp -r /tmp/build-scripts/runtime /opt/runtime-moved#' || return 0
    local df="$MUTANT"
    assert_equals "1" "$(rc_of has_runtime_tree_copy "$df")" \
        "Mutant (runtime tree copied elsewhere) is caught"
}

test_mutant_no_lib_copy_caught() {
    # The other half of has_runtime_tree_copy: lib/ never reaches
    # /tmp/build-scripts, so there is no runtime tree to copy.
    mutant_or_fail no-lib-copy '\#^COPY lib /tmp/build-scripts$#d' || return 0
    local df="$MUTANT"
    assert_equals "1" "$(rc_of has_runtime_tree_copy "$df")" \
        "Mutant (COPY lib dropped) is caught"
}

test_mutant_lib_copy_after_cp_caught() {
    # COPY lib moved below the cp: the cp would read an absent tree.
    mutant_or_fail lib-copy-late '\#^COPY lib /tmp/build-scripts$#d; $a COPY lib /tmp/build-scripts' || return 0
    local df="$MUTANT"
    assert_equals "1" "$(rc_of has_runtime_tree_copy "$df")" \
        "Mutant (COPY lib after the cp) is caught"
}

test_mutant_lib_copy_other_stage_caught() {
    # COPY lib moved into the first (builder) stage: the final image never
    # sees /tmp/build-scripts, though the line is still above the cp.
    mutant_or_fail lib-copy-stage '\#^COPY lib /tmp/build-scripts$#d; 0,/^FROM /{/^FROM /a COPY lib /tmp/build-scripts
}' || return 0
    local df="$MUTANT"
    assert_equals "1" "$(rc_of has_runtime_tree_copy "$df")" \
        "Mutant (COPY lib in another build stage) is caught"
}

test_mutant_lib_dockerignored_caught() {
    # Each pattern shape that would drop the lib from the build context.
    local pat df
    for pat in 'lib/runtime/lib/' '**/op-secrets-cache.sh' '/lib/runtime'; do
        mutant_or_fail dockerignored "\$a $pat" "$PROJECT_ROOT/.dockerignore" || return 0
        df="$MUTANT"
        assert_equals "1" "$(rc_of lib_not_dockerignored "$df")" \
            "Mutant (.dockerignore gains '$pat') is caught"
    done
}

test_mutant_consumer_path_caught() {
    # Per CONSUMER_CHECKS entry: move the path on exactly that line of a
    # scratch copy, and has_line must reject it. The awk exits non-zero when
    # no line matched, so a stale table entry cannot pass as "caught".
    local entry file want out i=0
    for entry in "${CONSUMER_CHECKS[@]}"; do
        file="${entry%%|*}" want="${entry#*|}" out="$SCRATCH/consumer-$i"
        i=$((i + 1))
        local rc=0
        WANT="$want" DEST="$CACHE_LIB_DEST" /usr/bin/awk '
            { t = $0; sub(/^[[:space:]]+/, "", t) }
            t == ENVIRON["WANT"] {
                d = ENVIRON["DEST"]; k = index($0, d)
                $0 = substr($0, 1, k - 1) "/opt/elsewhere/lib/op-secrets-cache.sh" substr($0, k + length(d))
                n++
            }
            { print }
            END { exit (n == 0) }' "$PROJECT_ROOT/$file" >"$out" || rc=$?
        assert_equals "0" "$rc" "Mutation applied to $file: $want"
        [ "$rc" = "0" ] || continue
        assert_equals "1" "$(rc_of has_line "$out" "$want")" \
            "Mutant ($file path drifted) is caught: $want"
    done
}

# Run tests
run_test test_launcher_copied "with-op-secrets COPY present"
run_test test_launcher_chmodded "with-op-secrets chmod 755 present"
run_test test_runtime_tree_copied "lib/runtime copied to /opt/container-runtime"
run_test test_cache_lib_under_runtime_dir "op-secrets-cache.sh under the copied runtime dir"
run_test test_consumers_point_at_installed_lib "Launcher + bashrc loaders use the installed lib path"
run_test test_mutant_no_copy_caught "Mutation: dropped COPY is caught"
run_test test_mutant_duplicate_copy_caught "Mutation: duplicated COPY is caught"
run_test test_mutant_copy_other_stage_caught "Mutation: launcher COPY in another stage is caught"
run_test test_mutant_copy_after_chmod_caught "Mutation: launcher COPY after its chmod is caught"
run_test test_mutant_chmod_mode_caught "Mutation: launcher chmod mode changed is caught"
run_test test_mutant_chmod_not_final_stage_caught "Mutation: launcher chmod outside final stage is caught"
run_test test_mutant_no_chmod_caught "Mutation: dropped chmod is caught"
run_test test_mutant_runtime_dir_moved_caught "Mutation: moved runtime dir is caught"
run_test test_mutant_no_lib_copy_caught "Mutation: dropped COPY lib is caught"
run_test test_mutant_lib_copy_after_cp_caught "Mutation: COPY lib after the cp is caught"
run_test test_mutant_lib_copy_other_stage_caught "Mutation: COPY lib in another stage is caught"
run_test test_mutant_lib_dockerignored_caught "Mutation: .dockerignore exclusion is caught"
run_test test_mutant_consumer_path_caught "Mutation: drifted consumer paths are caught"

# Generate test report
generate_report
