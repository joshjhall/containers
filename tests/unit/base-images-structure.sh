#!/usr/bin/env bash
# Unit tests for base-images structure invariants.
#
# Issue #422 mandates that every published base image carries the same
# hardening posture. These tests are the cheap, fast guardrail that catches
# obvious regressions before a Dockerfile lands — for example, a new tuple
# that forgets to invoke hardening.sh, or an existing tuple losing its
# `USER ${USERNAME}` directive.
#
# Tested invariants:
#   - The pilot tuple (debian/12/amd64) exists and is wired correctly
#   - Every tuple registered in the workflow matrix has a Dockerfile
#   - Every base-images Dockerfile ends with a USER directive
#   - Every distro hardening.sh exports the four-function interface
#   - base-images/VERSION is a clean semver
#
# Run via: ./tests/run_unit_tests.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/framework.sh
source "$SCRIPT_DIR/../framework.sh"

init_test_framework

test_suite "Base images structure tests"

BASE_IMAGES_DIR="$PROJECT_ROOT/base-images"
WORKFLOW_FILE="$PROJECT_ROOT/.github/workflows/build-base-images.yml"

# The supported platform set (docs/reference/supported-platforms.md). Each
# must exist as a Dockerfile; test_workflow_matrix_matches_dockerfiles then
# holds the build matrix and the on-disk Dockerfiles to exactly this set, so
# adding or retiring a tuple in one place without the others fails.
REQUIRED_TUPLES=(
    "debian/12/amd64"
    "debian/12/arm64"
    "debian/13/amd64"
    "debian/13/arm64"
    "ubuntu/24.04/amd64"
    "ubuntu/24.04/arm64"
    "ubuntu/26.04/amd64"
    "ubuntu/26.04/arm64"
    "alpine/3.22/amd64"
    "alpine/3.22/arm64"
    "alpine/3.23/amd64"
    "alpine/3.23/arm64"
    "alpine/3.24/amd64"
    "alpine/3.24/arm64"
    "rhel/9/amd64"
    "rhel/9/arm64"
    "rhel/10/amd64"
    "rhel/10/arm64"
)

# Per-distro hardening libraries that must exist with the standard interface.
REQUIRED_DISTROS=(
    "debian"
    "ubuntu"
    "alpine"
    "rhel"
)

# _matrix_tuples — print `<distro>/<version>/<arch>` for every include entry
# in the build-base-images matrix, sorted. Plain awk rather than yq: a
# yq-gated check silently skips wherever yq is missing (see the memory note
# on skips rendering as passes), and the matrix is regular enough to parse.
_matrix_tuples() {
    /usr/bin/awk '
        /^[[:space:]]*- distro:/      { d = $3 }
        /^[[:space:]]*distro_version:/ { v = $2; gsub(/"/, "", v) }
        /^[[:space:]]*arch:/          { if (d != "" && v != "") print d "/" v "/" $2; d = ""; v = "" }
    ' "$WORKFLOW_FILE" | /usr/bin/sort -u
}

# _dockerfile_tuples — print `<distro>/<version>/<arch>` for every
# base-images/*/*/*/Dockerfile on disk, sorted.
_dockerfile_tuples() {
    local f
    for f in "$BASE_IMAGES_DIR"/*/*/*/Dockerfile; do
        [ -f "$f" ] || continue
        f="${f#"$BASE_IMAGES_DIR"/}"
        /usr/bin/echo "${f%/Dockerfile}"
    done | /usr/bin/sort -u
}

# Functions every <distro>/hardening.sh must define.
REQUIRED_HARDENING_FUNCTIONS=(
    "create_user"
    "restrict_shells"
    "harden_service_users"
    "configure_sudo"
)

test_base_images_dir_exists() {
    assert_true [ -d "$BASE_IMAGES_DIR" ] "base-images/ directory must exist"
}

test_readme_exists() {
    assert_true [ -f "$BASE_IMAGES_DIR/README.md" ] \
        "base-images/README.md spec must exist"
}

test_version_file_is_semver() {
    local version_file="$BASE_IMAGES_DIR/VERSION"
    assert_true [ -f "$version_file" ] \
        "base-images/VERSION must exist"
    local version
    version=$(/usr/bin/tr -d '[:space:]' <"$version_file")
    if [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        assert_true true "base-images/VERSION='$version' is a clean MAJOR.MINOR.PATCH"
    else
        assert_true false "base-images/VERSION='$version' is not MAJOR.MINOR.PATCH"
    fi
}

test_required_tuples_have_dockerfiles() {
    local missing=0 tuple
    for tuple in "${REQUIRED_TUPLES[@]}"; do
        local dockerfile="$BASE_IMAGES_DIR/$tuple/Dockerfile"
        if [ ! -f "$dockerfile" ]; then
            /usr/bin/echo "  missing: $dockerfile"
            missing=$((missing + 1))
        fi
    done
    if [ "$missing" -eq 0 ]; then
        assert_true true "all required tuples have Dockerfiles"
    else
        assert_true false "$missing required tuple(s) missing Dockerfile"
    fi
}

test_every_dockerfile_ends_with_user_directive() {
    local violations=0 dockerfile
    while IFS= read -r dockerfile; do
        # Allow the USER directive to be followed by any non-USER instructions
        # (WORKDIR, CMD, ENTRYPOINT, LABEL) — the invariant is that the image
        # ships running as a non-root user, not literally "USER on the last
        # line." Reject only Dockerfiles that have NO USER directive at all.
        if ! /usr/bin/grep -qE '^USER[[:space:]]' "$dockerfile"; then
            /usr/bin/echo "  no USER directive: $dockerfile"
            violations=$((violations + 1))
            continue
        fi
        # Reject `USER root` — final user must be non-root.
        local last_user
        last_user=$(/usr/bin/grep -E '^USER[[:space:]]' "$dockerfile" | /usr/bin/tail -n 1 | /usr/bin/awk '{print $2}')
        if [ "$last_user" = "root" ] || [ "$last_user" = "0" ]; then
            /usr/bin/echo "  final USER is root: $dockerfile"
            violations=$((violations + 1))
        fi
    done < <(/usr/bin/find "$BASE_IMAGES_DIR" -name Dockerfile -type f | /usr/bin/sort)

    if [ "$violations" -eq 0 ]; then
        assert_true true "every base-images Dockerfile ends as a non-root USER"
    else
        assert_true false "$violations Dockerfile(s) violate the non-root USER invariant"
    fi
}

test_every_dockerfile_invokes_hardening() {
    local violations=0 dockerfile
    while IFS= read -r dockerfile; do
        if ! /usr/bin/grep -q "hardening.sh" "$dockerfile"; then
            /usr/bin/echo "  no hardening.sh reference: $dockerfile"
            violations=$((violations + 1))
        fi
    done < <(/usr/bin/find "$BASE_IMAGES_DIR" -name Dockerfile -type f | /usr/bin/sort)

    if [ "$violations" -eq 0 ]; then
        assert_true true "every base-images Dockerfile invokes hardening.sh"
    else
        assert_true false "$violations Dockerfile(s) skip hardening.sh"
    fi
}

test_every_distro_has_hardening_lib() {
    local missing=0 distro
    for distro in "${REQUIRED_DISTROS[@]}"; do
        local lib="$BASE_IMAGES_DIR/$distro/hardening.sh"
        if [ ! -f "$lib" ]; then
            /usr/bin/echo "  missing: $lib"
            missing=$((missing + 1))
        elif [ ! -x "$lib" ]; then
            /usr/bin/echo "  not executable: $lib"
            missing=$((missing + 1))
        fi
    done
    if [ "$missing" -eq 0 ]; then
        assert_true true "every required distro has an executable hardening.sh"
    else
        assert_true false "$missing distro(s) missing hardening.sh"
    fi
}

test_hardening_libs_export_required_functions() {
    local violations=0 distro fn
    for distro in "${REQUIRED_DISTROS[@]}"; do
        local lib="$BASE_IMAGES_DIR/$distro/hardening.sh"
        [ -f "$lib" ] || continue
        for fn in "${REQUIRED_HARDENING_FUNCTIONS[@]}"; do
            # Function defined as `name() {` or `name () {`
            if ! /usr/bin/grep -qE "^${fn}[[:space:]]*\(\)[[:space:]]*\{" "$lib"; then
                /usr/bin/echo "  $lib: missing function ${fn}"
                violations=$((violations + 1))
            fi
        done
    done
    if [ "$violations" -eq 0 ]; then
        assert_true true "all distro hardening libraries export the required interface"
    else
        assert_true false "$violations function(s) missing from hardening libraries"
    fi
}

test_workflow_matrix_matches_dockerfiles() {
    # The build matrix, the Dockerfiles on disk, and REQUIRED_TUPLES must name
    # exactly the same set. A Dockerfile with no matrix entry is never built
    # (silently unsupported); a matrix entry with no Dockerfile breaks the
    # build; a retired tuple left on disk keeps getting claimed as supported.
    local matrix disk required
    matrix="$(_matrix_tuples)"
    disk="$(_dockerfile_tuples)"
    required="$(/usr/bin/printf '%s\n' "${REQUIRED_TUPLES[@]}" | /usr/bin/sort -u)"
    local n
    n="$(/usr/bin/printf '%s\n' "$matrix" | /usr/bin/grep -c . || true)"
    if [ "$n" -lt "${#REQUIRED_TUPLES[@]}" ]; then
        assert_true false "matrix parse found only $n tuple(s); the awk parser is broken, not the matrix"
        return
    fi
    assert_equals "$required" "$matrix" "build-base-images.yml matrix must equal REQUIRED_TUPLES"
    assert_equals "$required" "$disk" "base-images/*/*/*/Dockerfile set must equal REQUIRED_TUPLES"
}

test_evidence_dispatch_offers_every_tuple() {
    # evidence-run.yml's workflow_dispatch `tuple` choices are how a human
    # records evidence for one cell; a supported tuple missing from them can
    # only get evidence by an image rebuild.
    local evidence="$PROJECT_ROOT/.github/workflows/evidence-run.yml" want got
    want="$(/usr/bin/printf '%s\n' "${REQUIRED_TUPLES[@]}" | /usr/bin/tr '/' '-' | /usr/bin/sort -u)"
    got="$(/usr/bin/awk '/^      tuple:/{f=1} f&&/^      [a-z_]+:/&&!/tuple:/{f=0} f&&/^          - /{print $2}' "$evidence" | /usr/bin/sort -u)"
    assert_equals "$want" "$got" "evidence-run.yml dispatch tuple options must equal the supported set"
}

test_ubuntu_images_drop_stock_extras() {
    # ubuntu:24.04+ put a stock `ubuntu` user at UID 1000 (runner's slot), and
    # ubuntu:26.04 ships a loose /usr/bin/pebble whose Go toolchain fails the
    # Trivy HIGH gate. Each Ubuntu Dockerfile must remove what its release ships.
    local f missing=0
    for f in "$BASE_IMAGES_DIR"/ubuntu/*/*/Dockerfile; do
        [ -f "$f" ] || continue
        /usr/bin/grep -q 'userdel --remove ubuntu' "$f" || {
            /usr/bin/echo "  no stock-user removal: ${f#"$PROJECT_ROOT"/}"
            missing=$((missing + 1))
        }
        case "$f" in
            */ubuntu/26.04/*)
                /usr/bin/grep -qE '^RUN rm -f /usr/bin/pebble' "$f" || {
                    /usr/bin/echo "  no pebble removal: ${f#"$PROJECT_ROOT"/}"
                    missing=$((missing + 1))
                }
                ;;
        esac
    done
    assert_equals "0" "$missing" "Ubuntu Dockerfiles remove the stock user (and 26.04's pebble)"
}

test_workflow_file_exists() {
    assert_true [ -f "$WORKFLOW_FILE" ] \
        "build-base-images.yml workflow must exist"
}

test_workflow_references_pilot_tuple() {
    [ -f "$WORKFLOW_FILE" ] || {
        assert_true false "workflow file missing — cannot check pilot tuple reference"
        return
    }
    # The pilot tuple (debian-12-amd64) must appear in the matrix block.
    if /usr/bin/grep -q 'distro: debian' "$WORKFLOW_FILE" &&
        /usr/bin/grep -qE 'distro_version:[[:space:]]*"?12"?' "$WORKFLOW_FILE" &&
        /usr/bin/grep -q 'arch: amd64' "$WORKFLOW_FILE"; then
        assert_true true "workflow matrix references pilot tuple debian/12/amd64"
    else
        assert_true false "workflow matrix does not reference pilot tuple debian/12/amd64"
    fi
}

# Line number of the first `- name: <prefix>...` step in a workflow file, or
# empty when absent.
_step_line() {
    /usr/bin/awk -v want="      - name: $2" \
        'index($0, want) == 1 { print NR; exit }' "$1"
}

# Lines of the step starting at line $2, up to (not including) the next step.
_step_body() {
    /usr/bin/awk -v s="$2" \
        'NR > s && /^      - name:/ { exit } NR >= s { print }' "$1"
}

# ERE for a step `env:` value (10-space `VAR: ...${{ <expr> }}` line) whose
# expression is $1, itself an ERE. Anchoring to the env line means a comment
# that merely mentions the expression cannot satisfy a guard.
_env_ref() {
    /usr/bin/printf '^          [A-Z_][A-Z0-9_]*: .*\\$\\{\\{ %s \\}\\}$' "$1"
}

# #1670: on publish runs the floating tags (latest, vX*) must move only after
# the Trivy gate and signing pass. build-push may push the immutable sha tag
# alone; a later `imagetools create` step promotes the floating ones.
_check_floating_tags_gated() {
    local wf="$1" push_line trivy_line sign_line promote_line push_tags
    local tags_line target_line summary_line
    push_line="$(_step_line "$wf" 'Build & push (main / tag')"
    trivy_line="$(_step_line "$wf" 'Trivy scan')"
    sign_line="$(_step_line "$wf" 'Sign image and attest SBOM')"
    promote_line="$(_step_line "$wf" 'Promote floating tags')"
    tags_line="$(_step_line "$wf" 'Compute image tags')"
    target_line="$(_step_line "$wf" 'Compute Trivy target')"
    summary_line="$(_step_line "$wf" 'Write build summary')"
    # Every step read below must exist: _step_body with an empty start line
    # would compare `NR >= ""` and silently yield the wrong lines.
    [ -n "$push_line" ] && [ -n "$trivy_line" ] && [ -n "$sign_line" ] && [ -n "$promote_line" ] &&
        [ -n "$tags_line" ] && [ -n "$target_line" ] && [ -n "$summary_line" ] || {
            /usr/bin/echo "missing step (push=$push_line trivy=$trivy_line sign=$sign_line promote=$promote_line" \
                "tags=$tags_line target=$target_line summary=$summary_line)"
            return
        }
    # The `tags:` line inside the build-push step (before the next step).
    push_tags="$(/usr/bin/awk -v s="$push_line" \
        'NR > s && /^      - name:/ { exit } NR > s && /^          tags:/ { sub(/^ +tags: */, ""); print }' "$wf")"
    [ "$push_tags" = '${{ steps.tags.outputs.immutable }}' ] || {
        /usr/bin/echo "build-push tags must be only the immutable tag, got: $push_tags"
        return
    }
    [ "$push_line" -lt "$trivy_line" ] && [ "$trivy_line" -lt "$sign_line" ] &&
        [ "$sign_line" -lt "$promote_line" ] || {
            /usr/bin/echo "order must be push < trivy < sign < promote ($push_line $trivy_line $sign_line $promote_line)"
            return
        }
    local promote_body trivy_body sign_body
    promote_body="$(_step_body "$wf" "$promote_line")"
    trivy_body="$(_step_body "$wf" "$trivy_line")"
    sign_body="$(_step_body "$wf" "$sign_line")"
    /usr/bin/grep -q 'imagetools create' <<<"$promote_body" || {
        /usr/bin/echo "promote step does not use imagetools create"
        return
    }
    # Promotion must copy the scanned digest onto the floating tag set, and
    # only on publish runs (never PRs).
    /usr/bin/grep -qE "$(_env_ref 'steps\.build_push\.outputs\.digest')" <<<"$promote_body" || {
        /usr/bin/echo "promote source is not the build_push digest"
        return
    }
    /usr/bin/grep -qE "$(_env_ref 'steps\.tags\.outputs\.floating')" <<<"$promote_body" || {
        /usr/bin/echo "promote step does not read steps.tags.outputs.floating"
        return
    }
    /usr/bin/grep -qE "^        if: steps\.gate\.outputs\.publish == 'true'\$" <<<"$promote_body" || {
        /usr/bin/echo "promote step if: must be exactly the publish gate"
        return
    }
    # The gate rests on the implicit success() guard and a hard-failing scan:
    # Trivy must exit non-zero on findings, and neither Trivy nor signing may
    # swallow its own failure, or a vulnerable/unsigned digest gets promoted.
    /usr/bin/grep -qE '^          exit-code: "1"$' <<<"$trivy_body" || {
        /usr/bin/echo 'Trivy step must set exit-code: "1"'
        return
    }
    # A skipped step does not trip success(): Trivy must be unconditional,
    # and signing gated only on publish, or promotion could follow a skip.
    if /usr/bin/grep -qE '^        if:' <<<"$trivy_body"; then
        /usr/bin/echo "Trivy step must not have an if: (a skipped scan would still promote)"
        return
    fi
    /usr/bin/grep -qE "^        if: steps\.gate\.outputs\.publish == 'true'\$" <<<"$sign_body" || {
        /usr/bin/echo "sign step if: must be exactly the publish gate"
        return
    }
    # The pushed (immutable) tag must be the sha tag alone, and no floating
    # tag may name it: otherwise a floating tag would be pushed pre-scan.
    local tags_body
    tags_body="$(_step_body "$wf" "$tags_line")"
    /usr/bin/grep -qE '^ +echo "immutable=\$\{IMAGE\}:sha-\$\{SHORT_SHA\}"$' <<<"$tags_body" || {
        /usr/bin/echo "immutable output must be exactly \${IMAGE}:sha-\${SHORT_SHA}"
        return
    }
    local floating_list
    floating_list="$(/usr/bin/awk '/floating<<TAGS_EOF/{f=1; next} /TAGS_EOF/{f=0} f' <<<"$tags_body")"
    if [ -z "$floating_list" ] || /usr/bin/grep -qE 'sha-|immutable' <<<"$floating_list"; then
        /usr/bin/echo "floating tag list must be non-empty and exclude the sha tag"
        return
    fi
    if /usr/bin/grep -q 'continue-on-error' <<<"$trivy_body$sign_body"; then
        /usr/bin/echo "Trivy/sign steps must not set continue-on-error"
        return
    fi
    if /usr/bin/grep -qE '\|\| *true|(always|failure|cancelled)\(' <<<"$trivy_body$sign_body"; then
        /usr/bin/echo "Trivy/sign steps must not swallow failure (|| true, always/failure/cancelled)"
        return
    fi
    # Trivy must scan the pushed digest (via trivy_target), not a tag.
    local target_body
    target_body="$(_step_body "$wf" "$target_line")"
    /usr/bin/grep -qE '^          image-ref: \$\{\{ steps\.trivy_target\.outputs\.ref \}\}$' <<<"$trivy_body" || {
        /usr/bin/echo "Trivy image-ref must be steps.trivy_target.outputs.ref"
        return
    }
    /usr/bin/grep -qE "$(_env_ref 'steps\.build_push\.outputs\.digest')" <<<"$target_body" || {
        /usr/bin/echo "Trivy target must be built from the build_push digest"
        return
    }
    # The summary's promoted/withheld line is driven by the promote output.
    local summary_body
    summary_body="$(_step_body "$wf" "$summary_line")"
    /usr/bin/grep -qE '^ +echo "promoted=true" >> "\$GITHUB_OUTPUT"$' <<<"$promote_body" || {
        /usr/bin/echo "promote must write promoted=true to \$GITHUB_OUTPUT"
        return
    }
    /usr/bin/grep -qE "$(_env_ref 'steps\.promote\.outputs\.promoted')" <<<"$summary_body" || {
        /usr/bin/echo "summary must read steps.promote.outputs.promoted"
        return
    }
    /usr/bin/echo ok
}

test_publish_gates_floating_tags_behind_trivy() {
    assert_equals "ok" "$(_check_floating_tags_gated "$WORKFLOW_FILE")" \
        "floating tags are promoted only after Trivy + signing"
}

# Each mutation breaks the gate one way on a scratch copy; the checker must
# reject every one with its specific reason (proves the guards discriminate).
test_floating_tag_gate_rejects_mutations() {
    local copy="$TEST_TEMP_DIR/build-base-images.yml" failures=0 name want got
    _mutant() { /usr/bin/awk "$1" "$WORKFLOW_FILE" >"$copy"; }
    while IFS='|' read -r name want prog; do
        _mutant "$prog"
        got="$(_check_floating_tags_gated "$copy")"
        case "$got" in
            *"$want"*) ;;
            *)
                /usr/bin/echo "  mutation '$name' not caught (got: $got)"
                failures=$((failures + 1))
                ;;
        esac
    done <<'MUTANTS'
floating-in-push|immutable tag|{sub(/tags: \$\{\{ steps\.tags\.outputs\.immutable \}\}/, "tags: ${{ steps.tags.outputs.floating }}")} 1
sha-in-floating|exclude the sha tag|/echo "floating<<TAGS_EOF"/{print; print "            echo \"${IMAGE}:sha-${SHORT_SHA}\""; next} 1
trivy-if|Trivy step must not have an if|/- name: Trivy scan/{print; print "        if: steps.gate.outputs.publish != '\''true'\''"; next} 1
trivy-exit0|exit-code|{sub(/exit-code: "1"/, "exit-code: \"0\"")} 1
trivy-coe|continue-on-error|/- name: Trivy scan/{print; print "        continue-on-error: true"; next} 1
sign-if-always|sign step if|/- name: Sign image and attest SBOM/{print; getline; print "        if: always()"; next} 1
promote-always|promote step if|/- name: Promote floating tags/{print; getline; print; getline; print "        if: always()"; next} 1
promote-src-tag|promote source is not the build_push digest|/- name: Promote floating tags/{p=1} p && /IMAGE_WITH_DIGEST:/{sub(/@\$\{\{ steps\.build_push\.outputs\.digest \}\}/, ":latest"); p=0} 1
promote-src-in-comment|promote source is not the build_push digest|/- name: Promote floating tags/{p=1} p && /IMAGE_WITH_DIGEST:/{print "          # was ${{ steps.build_push.outputs.digest }}"; sub(/@\$\{\{ steps\.build_push\.outputs\.digest \}\}/, ":latest"); p=0} 1
floating-renamed|does not read steps.tags.outputs.floating|{sub(/FLOATING_TAGS: \$\{\{ steps\.tags\.outputs\.floating \}\}/, "FLOATING_TAGS: ${{ steps.tags.outputs.floating_tags }}")} 1
immutable-altered|immutable output must be exactly|{sub(/echo "immutable=\$\{IMAGE\}:sha-\$\{SHORT_SHA\}"/, "echo \"immutable=${IMAGE}:latest\"")} 1
trivy-ref-tag|Trivy image-ref must be|{sub(/image-ref: \$\{\{ steps\.trivy_target\.outputs\.ref \}\}/, "image-ref: ${{ steps.pr_tag.outputs.tag }}")} 1
trivy-target-not-digest|Trivy target must be built from the build_push digest|/- name: Compute Trivy target/{t=1} t && /DIGEST:/{print "          # DIGEST was ${{ steps.build_push.outputs.digest }}"; sub(/steps\.build_push\.outputs\.digest/, "steps.pr_tag.outputs.tag"); t=0} 1
promoted-removed|promote must write promoted=true|!/echo "promoted=true"/
promoted-in-comment|promote must write promoted=true|{sub(/echo "promoted=true"/, "# echo \"promoted=true\"")} 1
summary-unread|summary must read steps.promote.outputs.promoted|{sub(/PROMOTED: \$\{\{ steps\.promote\.outputs\.promoted \}\}/, "PROMOTED: ${{ steps.promote.outputs.done }}")} 1
tags-step-renamed|tags= target=|{sub(/- name: Compute image tags/, "- name: Compute tags")} 1
target-step-renamed|target= summary=|{sub(/- name: Compute Trivy target/, "- name: Compute scan target")} 1
summary-step-renamed|summary=)|{sub(/- name: Write build summary/, "- name: Write summary")} 1
promote-before-trivy|order must be|/- name: Promote floating tags/{sub(/Promote floating tags/, "Promoted")} /- name: Build & push \(main/{print "      - name: Promote floating tags"; print "        run: docker buildx imagetools create"} 1
MUTANTS
    unset -f _mutant
    assert_equals "0" "$failures" "every gate mutation is rejected"
}

# #1672: per-tuple Trivy ignore selection (PR #1671). The root .trivyignore
# always applies; base-images/<distro>/<version>/.trivyignore is appended only
# when it exists. The test executes the step's real `run:` block rather than a
# mirror of it, so it tracks the workflow without moving logic into a script.

# Print the `run: |` block of the "Compute Trivy ignore files" step with its
# 10-space indent stripped; empty when the step or block is absent.
_trivy_ignore_script() {
    local wf="$1" line
    line="$(_step_line "$wf" 'Compute Trivy ignore files')"
    [ -n "$line" ] || return 0
    _step_body "$wf" "$line" | /usr/bin/awk '
        in_run && /^          / { print substr($0, 11); next }
        in_run && NF > 0        { exit }
        /^        run: \|$/     { in_run = 1 }
    '
}

# Run the extracted step in scratch dir $2 for tuple rhel/9 and print the
# `files=` output line it wrote to GITHUB_OUTPUT.
_run_trivy_ignore_step() {
    local script="$1" dir="$2"
    : >"$dir/out"
    (cd "$dir" && DISTRO=rhel DISTRO_VERSION=9 GITHUB_OUTPUT="$dir/out" BASH_ENV='' \
        /bin/bash -e -c "$script") >/dev/null 2>&1 || /usr/bin/echo "step exited non-zero"
    /usr/bin/cat "$dir/out"
}

# Echo `ok`, or the first reason the step's selection logic is wrong.
_check_trivy_ignore_selection() {
    local wf="$1" script a b got
    script="$(_trivy_ignore_script "$wf")"
    [ -n "$script" ] || {
        /usr/bin/echo "step missing"
        return 0
    }

    a="$TEST_TEMP_DIR/trivy-no-tuple"
    /usr/bin/rm -rf "$a" && /usr/bin/mkdir -p "$a"
    got="$(_run_trivy_ignore_step "$script" "$a")"
    [ "$got" = "files=.trivyignore" ] || {
        /usr/bin/echo "no-tuple branch: got '$got'"
        return 0
    }

    # Decoys: a sibling version and a swapped distro/version path. A step that
    # picks the wrong tuple's file lands on one of them.
    b="$TEST_TEMP_DIR/trivy-tuple"
    /usr/bin/rm -rf "$b"
    /usr/bin/mkdir -p "$b/base-images/rhel/9" "$b/base-images/rhel/10" "$b/base-images/9/rhel"
    : >"$b/base-images/rhel/9/.trivyignore"
    : >"$b/base-images/rhel/10/.trivyignore"
    : >"$b/base-images/9/rhel/.trivyignore"
    got="$(_run_trivy_ignore_step "$script" "$b")"
    [ "$got" = "files=.trivyignore,base-images/rhel/9/.trivyignore" ] || {
        /usr/bin/echo "tuple branch: got '$got'"
        return 0
    }
    /usr/bin/echo ok
}

test_trivy_ignore_selection_both_branches() {
    assert_equals "ok" "$(_check_trivy_ignore_selection "$WORKFLOW_FILE")" \
        "Trivy ignore step selects root alone, or root + this tuple's file"
}

# Each mutation breaks the selection one way on a scratch copy of the workflow;
# the checker must reject every one with its specific reason.
test_trivy_ignore_selection_rejects_mutations() {
    local copy="$TEST_TEMP_DIR/build-base-images.yml" failures=0 name want prog got
    while IFS='|' read -r name want prog; do
        /usr/bin/awk "$prog" "$WORKFLOW_FILE" >"$copy"
        if /usr/bin/cmp -s "$copy" "$WORKFLOW_FILE"; then
            /usr/bin/echo "  mutation '$name' did not change the workflow (stale pattern)"
            failures=$((failures + 1))
            continue
        fi
        got="$(_check_trivy_ignore_selection "$copy")"
        case "$got" in
            *"$want"*) ;;
            *)
                /usr/bin/echo "  mutation '$name' not caught (got: $got)"
                failures=$((failures + 1))
                ;;
        esac
    done <<'MUTANTS'
drop-root|no-tuple branch|{sub(/FILES="\.trivyignore"/, "FILES=\"\"")} 1
always-append|no-tuple branch|{sub(/if \[ -f "\$\{TUPLE_IGNORE\}" \]/, "if true")} 1
never-append|tuple branch|{sub(/if \[ -f "\$\{TUPLE_IGNORE\}" \]/, "if false")} 1
wrong-tuple|tuple branch|{sub(/\$\{DISTRO\}\/\$\{DISTRO_VERSION\}/, "${DISTRO_VERSION}/${DISTRO}")} 1
rename-step|step missing|{sub(/- name: Compute Trivy ignore files/, "- name: Compute ignores")} 1
MUTANTS
    assert_equals "0" "$failures" "every Trivy ignore selection mutation is rejected"
}

# Echo `ok`, or the first per-distro waiver line under $1 (a base-images dir)
# that is not `CVE-<n>-<n> exp:YYYY-MM-DD`. A waiver without exp: never
# expires, defeating the time-box. Zero waiver files is ok: they are meant to be
# deleted once the upstream fix ships.
_check_waivers_have_exp() {
    local dir="$1" f bad
    for f in "$dir"/*/*/.trivyignore; do
        [ -f "$f" ] || continue
        bad="$(/usr/bin/grep -nvE '^[[:space:]]*(#.*)?$' "$f" |
            /usr/bin/grep -vE '^[0-9]+:CVE-[0-9]+-[0-9]+ exp:[0-9]{4}-[0-9]{2}-[0-9]{2}$' |
            /usr/bin/head -n 1 || true)"
        if [ -n "$bad" ]; then
            /usr/bin/echo "${f#"$dir"/}:${bad%%:*}: '${bad#*:}' lacks exp:"
            return 0
        fi
    done
    /usr/bin/echo ok
}

test_per_distro_waivers_have_exp() {
    assert_equals "ok" "$(_check_waivers_have_exp "$BASE_IMAGES_DIR")" \
        "every per-distro .trivyignore waiver carries exp:YYYY-MM-DD"
}

# The format check must accept a valid fixture (not vacuous) and reject each
# malformed waiver line. Uses its own fixture, so it never depends on rhel/9.
test_waiver_exp_check_rejects_mutations() {
    local root="$TEST_TEMP_DIR/waivers" f failures=0 name line got
    f="$root/x/1/.trivyignore"
    /usr/bin/mkdir -p "$root/x/1"
    _write_waivers() {
        /usr/bin/printf '%s\n' '# header comment' '' '  # indented comment' \
            'CVE-2026-1 exp:2026-12-15' "$@" >"$f"
    }

    _write_waivers 'CVE-2026-107364 exp:2027-01-31'
    got="$(_check_waivers_have_exp "$root")"
    [ "$got" = "ok" ] || {
        /usr/bin/echo "  valid fixture rejected (got: $got)"
        failures=$((failures + 1))
    }

    while IFS='|' read -r name line; do
        _write_waivers "$line"
        got="$(_check_waivers_have_exp "$root")"
        case "$got" in
            *"lacks exp:"*) ;;
            *)
                /usr/bin/echo "  mutation '$name' not caught (got: $got)"
                failures=$((failures + 1))
                ;;
        esac
    done <<'MUTANTS'
no-exp|CVE-2026-107364
bad-date|CVE-2026-107364 exp:2026-1-15
trailing-comment|CVE-2026-107364 exp:2026-12-15  # why
no-date|CVE-2026-107364 exp:
not-a-cve|GHSA-xxxx-yyyy-zzzz exp:2026-12-15
MUTANTS
    unset -f _write_waivers
    assert_equals "0" "$failures" "waiver exp: check accepts valid lines and rejects each mutation"
}

# #2113: Rekor limits the size, so a copy without file entries is attested.
# _run_sign_step [VAR=VALUE...]: run the step with stubs in $SIGN_DIR; sets RC, OUT.
_run_sign_step() {
    local work="$TEST_TEMP_DIR/sign"
    SIGN_DIR="$work" RC=0
    command rm -rf "$work"
    command mkdir -p "$work/stubs" "$work/bin"
    command cp "$PROJECT_ROOT/bin/attestable-sbom.sh" "$work/bin/"
    # The step's `run: |` block: what follows it, up to the next step.
    /usr/bin/awk '
        /^      - name: / { on = ($0 ~ /Sign image and attest SBOM$/); body = 0; next }
        on && /^        run: \|$/ { body = 1; next }
        on && body { sub(/^          /, ""); print }
    ' "$WORKFLOW_FILE" >"$work/step.sh"
    command cat >"$work/stubs/syft" <<'STUB'
#!/usr/bin/env bash
printf '{"components":[{"type":"library","name":"lib"},{"type":"file","name":"/f"}],"pad":"%s"}\n' \
    "$(/usr/bin/head -c "${FAKE_SBOM_PAD:-0}" /dev/zero | /usr/bin/tr '\0' a)" >"${!##*=}"
STUB
    command cat >"$work/stubs/cosign" <<'STUB'
#!/usr/bin/env bash
[ "$1" = attest ] || exit 0
echo x >>attest-calls
[ -z "${FAKE_ATTEST_FAIL:-}" ] || exit 1
while [ "$1" != --predicate ]; do shift; done
/usr/bin/cat "$2" >attested
STUB
    # The step waits minutes between retries.
    printf '#!/bin/sh\n' >"$work/stubs/sleep"
    command chmod +x "$work"/stubs/*
    # BASH_ENV is cleared because /etc/bash_env would drop the stubs from PATH.
    OUT="$(cd "$work" && /usr/bin/env BASH_ENV='' PATH="$work/stubs:$PATH" PLATFORM=linux/arm64 \
        IMAGE_NAME=base IMAGE_WITH_DIGEST=r/base@sha256:1 "$@" /bin/bash -e step.sh 2>&1)" || RC=$?
}

test_base_image_attests_the_small_sbom() {
    _run_sign_step
    assert_equals 0 "$RC" "the signing step succeeds ($OUT)"
    assert_contains "$OUT" "SBOM attested" "and attests the SBOM"
    assert_equals lib "$(command jq -r '[.components[].name] | join(" ")' "$SIGN_DIR/attested")" \
        "the attested SBOM has no file entries"
    assert_equals "lib /f" "$(command jq -r '[.components[].name] | join(" ")' "$SIGN_DIR/sbom-base.json")" \
        "the uploaded SBOM is complete"
}

test_base_image_survives_a_failed_sbom_attestation() {
    _run_sign_step FAKE_SBOM_PAD=18500000
    assert_equals 0 "$RC" "an SBOM too large for Rekor doesn't stop the job"
    assert_contains "$OUT" "::warning::SBOM attestation failed for base" "it is reported"
    assert_contains "$OUT" "24 MiB request limit" "with the real cause"
    assert_file_not_exists "$SIGN_DIR/attest-calls" "and never uploaded"

    _run_sign_step FAKE_ATTEST_FAIL=1
    assert_equals 0 "$RC" "a failing upload doesn't stop the job"
    assert_contains "$OUT" "::warning::SBOM attestation failed for base" "it is reported"
    assert_equals 5 "$(/usr/bin/wc -l <"$SIGN_DIR/attest-calls")" "after all retries"
}

run_test test_base_images_dir_exists "base-images directory exists"
run_test test_readme_exists "base-images/README.md spec exists"
run_test test_version_file_is_semver "base-images/VERSION is clean semver"
run_test test_required_tuples_have_dockerfiles "all required tuples have Dockerfiles"
run_test test_every_dockerfile_ends_with_user_directive "every Dockerfile ends as non-root USER"
run_test test_every_dockerfile_invokes_hardening "every Dockerfile invokes hardening.sh"
run_test test_every_distro_has_hardening_lib "every required distro has hardening.sh"
run_test test_hardening_libs_export_required_functions "hardening libraries export required interface"
run_test test_workflow_file_exists "build-base-images.yml workflow exists"
run_test test_workflow_matrix_matches_dockerfiles "workflow matrix, Dockerfiles, and REQUIRED_TUPLES agree"
run_test test_evidence_dispatch_offers_every_tuple "evidence dispatch offers every supported tuple"
run_test test_ubuntu_images_drop_stock_extras "Ubuntu images drop the stock user and 26.04's pebble"
run_test test_workflow_references_pilot_tuple "workflow matrix references pilot tuple"
run_test test_publish_gates_floating_tags_behind_trivy "floating tags promoted only after Trivy gate"
run_test test_floating_tag_gate_rejects_mutations "floating-tag gate check rejects each mutation"
run_test test_trivy_ignore_selection_both_branches "Trivy ignore step covers no-tuple and tuple branches"
run_test test_trivy_ignore_selection_rejects_mutations "Trivy ignore selection check rejects each mutation"
run_test test_base_image_attests_the_small_sbom "base images attest the SBOM without file entries"
run_test test_base_image_survives_a_failed_sbom_attestation "base images publish without an SBOM attestation if it fails"
run_test test_per_distro_waivers_have_exp "per-distro Trivy waivers all carry exp:"
run_test test_waiver_exp_check_rejects_mutations "waiver exp: check rejects each malformed line"

generate_report
