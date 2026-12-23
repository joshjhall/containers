#!/bin/bash
# Version updater functions for update-versions.sh
#
# Description:
#   Contains the update_version() function that handles updating version
#   strings across different file types (Dockerfile, shell scripts, CI files).
#
# Usage:
#   source "${BIN_DIR}/lib/update-versions/updaters.sh"
#   update_version "Python" "3.12.7" "3.12.8" "Dockerfile"

# update_version() return codes. Callers branch on these to tell a genuinely
# malformed upstream version apart from a tool that simply has no case in the
# dispatch below — two very different problems that used to share exit 1 and so
# got reported under one (misleading) "invalid versions" label. See issue #781.
RC_INVALID_VERSION=1 # $latest failed validate_version()
RC_NO_UPDATER_CASE=3 # no case for this tool/file — add one in this file
RC_UPDATE_FAILED=4   # a case matched but the rewrite itself failed
# The pin line is not in the shape the case's sed expects, so it was refused
# before any write. Held like RC_INVALID_VERSION (exit 2), but reported on its
# own line: the upstream version is fine and the fix is to the pin (#1063).
# shellcheck disable=SC2034  # Returned by gitleaks-pins.sh, read by update-versions.sh
RC_PIN_UNREWRITABLE=5

# Dry-run write suppression is centralized in the three helpers below
# (sed_inplace, pin_action, update_luggage_catalog) rather than in the ~70 arms
# of update_version()'s dispatch. That placement is what lets a dry run walk the
# whole dispatch — reaching the `*)` fallbacks and reporting RC_NO_UPDATER_CASE —
# while writing nothing. update_version() used to `return` before the dispatch,
# so a dry run could never observe a missing case (issue #783).
#
# Each guard uses ${DRY_RUN:-false}: the unit tests source this module and call
# pin_action directly without setting DRY_RUN, and the callers run under `set -u`.

# Portable in-place sed across GNU sed (Linux) and BSD sed (macOS).
# Usage: sed_inplace 'EXPRESSION' file [file ...]
sed_inplace() {
    local expr="$1" rc=0
    shift
    if [ "${DRY_RUN:-false}" = true ]; then
        return 0
    fi
    # Report a failed write as RC_UPDATE_FAILED, not the cleanup's status (a
    # trailing rm always masked it) nor sed's raw code (1 would collide with
    # RC_INVALID_VERSION). Every write in update_version is guarded with
    # `|| return "$RC_UPDATE_FAILED"`, so a failure in any write of a
    # multi-write arm is reported, not just the arm's last one (#1063).
    command sed -i.bak "$expr" "$@" || rc=$RC_UPDATE_FAILED
    command rm -f "${@/%/.bak}"
    return "$rc"
}

# resolve_action_sha - Resolve a GitHub Actions release tag to its commit SHA.
#
# Arguments:
#   $1 - owner/repo, e.g. "aquasecurity/trivy-action"
#   $2 - version (with or without leading `v`), e.g. "0.37.0"
#
# Outputs:
#   The 40-hex commit SHA the tag points at, or nothing on failure.
#   Returns 0 only when a valid 40-hex SHA was resolved.
#
# Description:
#   Third-party actions must be SHA-pinned (docs/security/action-pinning.md).
#   When bumping such an action we must translate the new tag into the commit
#   SHA it references so the pin stays a SHA rather than regressing to a
#   mutable tag. Tries the `v`-prefixed tag first (the modern convention),
#   then the bare tag as a fallback. GITHUB_TOKEN is used when present to
#   avoid the low unauthenticated rate limit.
resolve_action_sha() {
    local repo="$1"
    local version="$2"
    local bare="${version#v}"

    local auth=()
    if [ -n "${GITHUB_TOKEN:-}" ]; then
        auth=(-H "Authorization: token ${GITHUB_TOKEN}")
    fi

    local tag sha
    for tag in "v${bare}" "${bare}"; do
        sha=$(command curl -sf --connect-timeout 5 --max-time 15 "${auth[@]}" \
            "https://api.github.com/repos/${repo}/commits/${tag}" 2>/dev/null |
            jq -r '.sha // empty' 2>/dev/null)
        if [[ "$sha" =~ ^[0-9a-f]{40}$ ]]; then
            printf '%s\n' "$sha"
            return 0
        fi
    done
    return 1
}

# pin_action - Rewrite every `uses: <repo>@<ref>` for one action to a fresh
# SHA pin with a `# v<version>` comment, resolving the tag→SHA first.
#
# Arguments:
#   $1 - workflow file path
#   $2 - owner/repo, e.g. "aquasecurity/trivy-action"
#   $3 - new version (with or without leading `v`)
#
# Returns:
#   0 on success (file rewritten), 1 if the SHA could not be resolved (in
#   which case the file is left untouched — a stale-but-valid SHA pin is far
#   safer than a corrupted ref or a mutable tag) or the rewrite failed.
pin_action() {
    local workflow_path="$1"
    local repo="$2"
    local version="${3#v}"

    # Short-circuit ahead of resolve_action_sha so a dry run needs no network
    # and cannot report a spurious RC_UPDATE_FAILED for an unreachable API.
    if [ "${DRY_RUN:-false}" = true ]; then
        return 0
    fi

    local sha
    if ! sha=$(resolve_action_sha "$repo" "$version"); then
        echo -e "${RED}    ERROR: could not resolve ${repo}@v${version} to a commit SHA — leaving pin unchanged${NC}" >&2
        return 1
    fi

    # Replace the whole ref (SHA + any trailing comment) in one shot. The
    # `[^[:space:]]*` eats the old SHA/tag and the explicit rewrite re-adds the
    # `# v<version>` comment the pinning policy (and action-pinning.sh) requires.
    sed_inplace \
        "s|uses: ${repo}@[^[:space:]]*\([[:space:]]*#.*\)\{0,1\}|uses: ${repo}@${sha} # v${version}|g" \
        "$workflow_path" || return 1
    echo -e "${BLUE}    Pinned ${repo} → ${sha} # v${version}${NC}"
}

# bump_gitleaks_pin lives in its own module to keep this file under the
# file-size ceiling (tests/unit/file-size-ceiling.sh).
# shellcheck source=bin/lib/update-versions/gitleaks-pins.sh
source "$(dirname "${BASH_SOURCE[0]}")/gitleaks-pins.sh"
# shellcheck source=bin/lib/update-versions/go-tools-pins.sh
source "$(dirname "${BASH_SOURCE[0]}")/go-tools-pins.sh"
# bump_ccache_pin (evidence-run.yml static ccache, #1611) lives in ccache-pin.sh.
# shellcheck source=bin/lib/update-versions/ccache-pin.sh
source "$(dirname "${BASH_SOURCE[0]}")/ccache-pin.sh"
# update_luggage_catalog (vendored luggage catalog) lives in catalog.sh.
# shellcheck source=bin/lib/update-versions/catalog.sh
source "$(dirname "${BASH_SOURCE[0]}")/catalog.sh"

# Function to update a version in a file
update_version() {
    local tool="$1"
    local current="$2"
    local latest="$3"
    local file="$4"

    # Validate the new version before updating
    if ! validate_version "$latest"; then
        echo -e "${RED}  ERROR: Invalid version format for $tool: '$latest'${NC}"
        echo -e "${YELLOW}  Skipping update for $tool${NC}"
        return "$RC_INVALID_VERSION"
    fi

    # Also check that we're not downgrading (basic check)
    if [ "$current" = "$latest" ]; then
        echo -e "${YELLOW}  Skipping $tool: already at version $current${NC}"
        return 0
    fi

    echo -e "${BLUE}  Updating $tool: $current → $latest in $file${NC}"

    if [ "${DRY_RUN:-false}" = true ]; then
        echo "    [DRY RUN] Would update $file"
    fi

    # Update based on file type. A dry run walks this dispatch too — writes are
    # suppressed inside sed_inplace/pin_action/update_luggage_catalog — so that
    # it reaches the `*)` fallbacks and reports a missing updater case instead of
    # returning a false all-clear (issue #783).
    #
    # Guard EVERY write with `|| return "$RC_UPDATE_FAILED"`, not just an arm's
    # last: an unguarded earlier write that fails is otherwise masked by a later
    # one that succeeds, leaving a half-updated tree reported as success (#1063).
    # tests/unit/bin/lib/update-versions/updaters.sh enforces this.
    case "$file" in
        Dockerfile)
            # Update ARG lines in Dockerfile
            case "$tool" in
                Python)
                    sed_inplace "s/^ARG PYTHON_VERSION=.*/ARG PYTHON_VERSION=$latest/" "$PROJECT_ROOT/Dockerfile" || return "$RC_UPDATE_FAILED"
                    # Also update the fallback default in python.sh
                    sed_inplace "s/PYTHON_VERSION=\"\${PYTHON_VERSION:-[^}]*}\"/PYTHON_VERSION=\"\${PYTHON_VERSION:-$latest}\"/" "$PROJECT_ROOT/lib/features/python.sh" || return "$RC_UPDATE_FAILED"
                    ;;
                Node.js)
                    sed_inplace "s/^ARG NODE_VERSION=.*/ARG NODE_VERSION=$latest/" "$PROJECT_ROOT/Dockerfile" || return "$RC_UPDATE_FAILED"
                    # Also update the fallback default in node.sh
                    sed_inplace "s/NODE_VERSION=\"\${NODE_VERSION:-[^}]*}\"/NODE_VERSION=\"\${NODE_VERSION:-$latest}\"/" "$PROJECT_ROOT/lib/features/node.sh" || return "$RC_UPDATE_FAILED"
                    # Node installs via luggage (#812) — keep the vendored
                    # catalog in lockstep with the pin, as for go and rust.
                    # check-versions resolves the major pin to an exact
                    # release, which is what add-version needs.
                    update_luggage_catalog "node" "$latest" || return "$RC_UPDATE_FAILED"
                    ;;
                Go)
                    sed_inplace "s/^ARG GO_VERSION=.*/ARG GO_VERSION=$latest/" "$PROJECT_ROOT/Dockerfile" || return "$RC_UPDATE_FAILED"
                    # Also update the fallback default in golang.sh
                    sed_inplace "s/GO_VERSION=\"\${GO_VERSION:-[^}]*}\"/GO_VERSION=\"\${GO_VERSION:-$latest}\"/" "$PROJECT_ROOT/lib/features/golang.sh" || return "$RC_UPDATE_FAILED"
                    # Go installs via luggage (#811) — keep the vendored
                    # catalog in lockstep with the pin, as for rust.
                    update_luggage_catalog "go" "$latest" || return "$RC_UPDATE_FAILED"
                    ;;
                Rust)
                    sed_inplace "s/^ARG RUST_VERSION=.*/ARG RUST_VERSION=$latest/" "$PROJECT_ROOT/Dockerfile" || return "$RC_UPDATE_FAILED"
                    # Also update the fallback default in rust.sh
                    sed_inplace "s/RUST_VERSION=\"\${RUST_VERSION:-[^}]*}\"/RUST_VERSION=\"\${RUST_VERSION:-$latest}\"/" "$PROJECT_ROOT/lib/features/rust.sh" || return "$RC_UPDATE_FAILED"
                    # Rust installs via luggage — keep the vendored catalog in
                    # lockstep with the pin (issue #506). Future luggage-managed
                    # tools add the same one-liner to their case.
                    update_luggage_catalog "rust" "$latest" || return "$RC_UPDATE_FAILED"
                    # The devcontainer pins the same full X.Y.Z toolchain. It is
                    # asserted against the Dockerfile ARG by
                    # tests/unit/rust-version-sync.sh, so leaving it out made every
                    # Rust bump fail that suite until fixed by hand.
                    sed_inplace "s/RUST_VERSION: \"[0-9][^\"]*\"/RUST_VERSION: \"$latest\"/" "$PROJECT_ROOT/.devcontainer/docker-compose.yml" || return "$RC_UPDATE_FAILED"
                    # Deliberately NOT touched: Cargo.toml rust-version,
                    # clippy.toml msrv, CI `toolchain:` pins, and the
                    # luggage-builder `rust:X.Y` image. Those are the toolchain
                    # we BUILD stibbons/luggage with, frozen at the MSRV and
                    # moved only by a deliberate PR (#1111). This case moves
                    # only the Rust a container installs by default.
                    ;;
                Ruby)
                    sed_inplace "s/^ARG RUBY_VERSION=.*/ARG RUBY_VERSION=$latest/" "$PROJECT_ROOT/Dockerfile" || return "$RC_UPDATE_FAILED"
                    # Also update the fallback default in ruby.sh
                    sed_inplace "s/RUBY_VERSION=\"\${RUBY_VERSION:-[^}]*}\"/RUBY_VERSION=\"\${RUBY_VERSION:-$latest}\"/" "$PROJECT_ROOT/lib/features/ruby.sh" || return "$RC_UPDATE_FAILED"
                    ;;
                Java)
                    sed_inplace "s/^ARG JAVA_VERSION=.*/ARG JAVA_VERSION=$latest/" "$PROJECT_ROOT/Dockerfile" || return "$RC_UPDATE_FAILED"
                    # Also update the fallback default in java.sh
                    sed_inplace "s/JAVA_VERSION=\"\${JAVA_VERSION:-[^}]*}\"/JAVA_VERSION=\"\${JAVA_VERSION:-$latest}\"/" "$PROJECT_ROOT/lib/features/java.sh" || return "$RC_UPDATE_FAILED"
                    ;;
                R)
                    sed_inplace "s/^ARG R_VERSION=.*/ARG R_VERSION=$latest/" "$PROJECT_ROOT/Dockerfile" || return "$RC_UPDATE_FAILED"
                    # Also update the fallback default in r.sh
                    sed_inplace "s/R_VERSION=\"\${R_VERSION:-[^}]*}\"/R_VERSION=\"\${R_VERSION:-$latest}\"/" "$PROJECT_ROOT/lib/features/r.sh" || return "$RC_UPDATE_FAILED"
                    ;;
                Kotlin)
                    sed_inplace "s/^ARG KOTLIN_VERSION=.*/ARG KOTLIN_VERSION=$latest/" "$PROJECT_ROOT/Dockerfile" || return "$RC_UPDATE_FAILED"
                    # Also update the fallback default in kotlin.sh
                    sed_inplace "s/KOTLIN_VERSION=\"\${KOTLIN_VERSION:-[^}]*}\"/KOTLIN_VERSION=\"\${KOTLIN_VERSION:-$latest}\"/" "$PROJECT_ROOT/lib/features/kotlin.sh" || return "$RC_UPDATE_FAILED"
                    ;;
                android-cmdline-tools)
                    sed_inplace "s/^ARG ANDROID_CMDLINE_TOOLS_VERSION=.*/ARG ANDROID_CMDLINE_TOOLS_VERSION=$latest/" "$PROJECT_ROOT/Dockerfile" || return "$RC_UPDATE_FAILED"
                    # Also update the fallback default in android.sh
                    sed_inplace "s/ANDROID_CMDLINE_TOOLS_VERSION=\"\${ANDROID_CMDLINE_TOOLS_VERSION:-[^}]*}\"/ANDROID_CMDLINE_TOOLS_VERSION=\"\${ANDROID_CMDLINE_TOOLS_VERSION:-$latest}\"/" "$PROJECT_ROOT/lib/features/android.sh" || return "$RC_UPDATE_FAILED"
                    ;;
                android-ndk)
                    sed_inplace "s/^ARG ANDROID_NDK_VERSION=.*/ARG ANDROID_NDK_VERSION=$latest/" "$PROJECT_ROOT/Dockerfile" || return "$RC_UPDATE_FAILED"
                    # Also update the fallback default in android.sh
                    sed_inplace "s/ANDROID_NDK_VERSION=\"\${ANDROID_NDK_VERSION:-[^}]*}\"/ANDROID_NDK_VERSION=\"\${ANDROID_NDK_VERSION:-$latest}\"/" "$PROJECT_ROOT/lib/features/android.sh" || return "$RC_UPDATE_FAILED"
                    ;;
                kubectl)
                    sed_inplace "s/^ARG KUBECTL_VERSION=.*/ARG KUBECTL_VERSION=$latest/" "$PROJECT_ROOT/Dockerfile" || return "$RC_UPDATE_FAILED"
                    # Also update the fallback default in kubernetes.sh
                    sed_inplace "s/KUBECTL_VERSION=\"\${KUBECTL_VERSION:-[^}]*}\"/KUBECTL_VERSION=\"\${KUBECTL_VERSION:-$latest}\"/" "$PROJECT_ROOT/lib/features/kubernetes.sh" || return "$RC_UPDATE_FAILED"
                    ;;
                k9s)
                    sed_inplace "s/^ARG K9S_VERSION=.*/ARG K9S_VERSION=$latest/" "$PROJECT_ROOT/Dockerfile" || return "$RC_UPDATE_FAILED"
                    # Also update the fallback default in kubernetes.sh
                    sed_inplace "s/K9S_VERSION=\"\${K9S_VERSION:-[^}]*}\"/K9S_VERSION=\"\${K9S_VERSION:-$latest}\"/" "$PROJECT_ROOT/lib/features/kubernetes.sh" || return "$RC_UPDATE_FAILED"
                    ;;
                krew)
                    sed_inplace "s/^ARG KREW_VERSION=.*/ARG KREW_VERSION=$latest/" "$PROJECT_ROOT/Dockerfile" || return "$RC_UPDATE_FAILED"
                    # Also update the fallback default in kubernetes.sh
                    sed_inplace "s/KREW_VERSION=\"\${KREW_VERSION:-[^}]*}\"/KREW_VERSION=\"\${KREW_VERSION:-$latest}\"/" "$PROJECT_ROOT/lib/features/kubernetes.sh" || return "$RC_UPDATE_FAILED"
                    ;;
                Helm)
                    sed_inplace "s/^ARG HELM_VERSION=.*/ARG HELM_VERSION=$latest/" "$PROJECT_ROOT/Dockerfile" || return "$RC_UPDATE_FAILED"
                    # Also update the fallback default in kubernetes.sh
                    sed_inplace "s/HELM_VERSION=\"\${HELM_VERSION:-[^}]*}\"/HELM_VERSION=\"\${HELM_VERSION:-$latest}\"/" "$PROJECT_ROOT/lib/features/kubernetes.sh" || return "$RC_UPDATE_FAILED"
                    ;;
                Terragrunt)
                    sed_inplace "s/^ARG TERRAGRUNT_VERSION=.*/ARG TERRAGRUNT_VERSION=$latest/" "$PROJECT_ROOT/Dockerfile" || return "$RC_UPDATE_FAILED"
                    # Also update the fallback default in terraform.sh
                    sed_inplace "s/TERRAGRUNT_VERSION=\"\${TERRAGRUNT_VERSION:-[^}]*}\"/TERRAGRUNT_VERSION=\"\${TERRAGRUNT_VERSION:-$latest}\"/" "$PROJECT_ROOT/lib/features/terraform.sh" || return "$RC_UPDATE_FAILED"
                    ;;
                terraform-docs)
                    sed_inplace "s/^ARG TFDOCS_VERSION=.*/ARG TFDOCS_VERSION=$latest/" "$PROJECT_ROOT/Dockerfile" || return "$RC_UPDATE_FAILED"
                    # Also update the fallback default in terraform.sh
                    sed_inplace "s/TFDOCS_VERSION=\"\${TFDOCS_VERSION:-[^}]*}\"/TFDOCS_VERSION=\"\${TFDOCS_VERSION:-$latest}\"/" "$PROJECT_ROOT/lib/features/terraform.sh" || return "$RC_UPDATE_FAILED"
                    ;;
                tflint)
                    sed_inplace "s/^ARG TFLINT_VERSION=.*/ARG TFLINT_VERSION=$latest/" "$PROJECT_ROOT/Dockerfile" || return "$RC_UPDATE_FAILED"
                    # Also update the fallback default in terraform.sh
                    sed_inplace "s/TFLINT_VERSION=\"\${TFLINT_VERSION:-[^}]*}\"/TFLINT_VERSION=\"\${TFLINT_VERSION:-$latest}\"/" "$PROJECT_ROOT/lib/features/terraform.sh" || return "$RC_UPDATE_FAILED"
                    ;;
                pixi)
                    sed_inplace "s/^ARG PIXI_VERSION=.*/ARG PIXI_VERSION=$latest/" "$PROJECT_ROOT/Dockerfile" || return "$RC_UPDATE_FAILED"
                    # Also update the fallback default in mojo.sh
                    sed_inplace "s/PIXI_VERSION=\"\${PIXI_VERSION:-[^}]*}\"/PIXI_VERSION=\"\${PIXI_VERSION:-$latest}\"/" "$PROJECT_ROOT/lib/features/mojo.sh" || return "$RC_UPDATE_FAILED"
                    ;;
                Mise)
                    sed_inplace "s/^ARG MISE_VERSION=.*/ARG MISE_VERSION=$latest/" "$PROJECT_ROOT/Dockerfile" || return "$RC_UPDATE_FAILED"
                    # Also update the fallback default in mise.sh
                    sed_inplace "s/MISE_VERSION=\"\${MISE_VERSION:-[^}]*}\"/MISE_VERSION=\"\${MISE_VERSION:-$latest}\"/" "$PROJECT_ROOT/lib/features/mise.sh" || return "$RC_UPDATE_FAILED"
                    ;;
                librarian)
                    # LIBRARIAN_REF is stored stripped of `v` for comparison but is
                    # used directly as a git tag, so re-add the `v` on writeback.
                    sed_inplace "s/^ARG LIBRARIAN_REF=.*/ARG LIBRARIAN_REF=v$latest/" "$PROJECT_ROOT/Dockerfile" || return "$RC_UPDATE_FAILED"
                    # Also update the fallback default in claude-code-setup.sh so it
                    # stays in sync with the ARG (enforced by version-drift.sh).
                    sed_inplace "s/LIBRARIAN_REF=\"\${LIBRARIAN_REF:-[^}]*}\"/LIBRARIAN_REF=\"\${LIBRARIAN_REF:-v$latest}\"/" "$PROJECT_ROOT/lib/features/claude-code-setup.sh" || return "$RC_UPDATE_FAILED"
                    ;;
                *)
                    echo -e "${RED}    ERROR: Unknown Dockerfile tool: $tool — add a case in updaters.sh${NC}" >&2
                    return "$RC_NO_UPDATER_CASE"
                    ;;
            esac
            ;;
        setup.sh)
            # Update version strings in base setup script
            # Preserve ${VAR:-default} pattern if present
            local script_path="$PROJECT_ROOT/lib/base/$file"
            case "$tool" in
                zoxide)
                    sed_inplace "s/ZOXIDE_VERSION=\"\${ZOXIDE_VERSION:-[^}]*}\"/ZOXIDE_VERSION=\"\${ZOXIDE_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^ZOXIDE_VERSION=\"[0-9][^\"]*\"/ZOXIDE_VERSION=\"\${ZOXIDE_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                cosign)
                    sed_inplace "s/COSIGN_VERSION=\"\${COSIGN_VERSION:-[^}]*}\"/COSIGN_VERSION=\"\${COSIGN_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^COSIGN_VERSION=\"[0-9][^\"]*\"/COSIGN_VERSION=\"\${COSIGN_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                *)
                    echo -e "${RED}    ERROR: Unknown base setup tool: $tool — add a case in updaters.sh${NC}" >&2
                    return "$RC_NO_UPDATER_CASE"
                    ;;
            esac
            ;;
        *.sh)
            # Update version strings in feature shell scripts
            # Preserve ${VAR:-default} pattern if present
            local script_path="$PROJECT_ROOT/lib/features/$file"
            case "$tool" in
                lazygit)
                    sed_inplace "s/LAZYGIT_VERSION=\"\${LAZYGIT_VERSION:-[^}]*}\"/LAZYGIT_VERSION=\"\${LAZYGIT_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^LAZYGIT_VERSION=\"[0-9][^\"]*\"/LAZYGIT_VERSION=\"\${LAZYGIT_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                direnv)
                    sed_inplace "s/DIRENV_VERSION=\"\${DIRENV_VERSION:-[^}]*}\"/DIRENV_VERSION=\"\${DIRENV_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^DIRENV_VERSION=\"[0-9][^\"]*\"/DIRENV_VERSION=\"\${DIRENV_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                act)
                    sed_inplace "s/ACT_VERSION=\"\${ACT_VERSION:-[^}]*}\"/ACT_VERSION=\"\${ACT_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^ACT_VERSION=\"[0-9][^\"]*\"/ACT_VERSION=\"\${ACT_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                delta)
                    sed_inplace "s/DELTA_VERSION=\"\${DELTA_VERSION:-[^}]*}\"/DELTA_VERSION=\"\${DELTA_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^DELTA_VERSION=\"[0-9][^\"]*\"/DELTA_VERSION=\"\${DELTA_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                glab)
                    sed_inplace "s/GLAB_VERSION=\"\${GLAB_VERSION:-[^}]*}\"/GLAB_VERSION=\"\${GLAB_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^GLAB_VERSION=\"[0-9][^\"]*\"/GLAB_VERSION=\"\${GLAB_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                just)
                    sed_inplace "s/JUST_VERSION=\"\${JUST_VERSION:-[^}]*}\"/JUST_VERSION=\"\${JUST_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^JUST_VERSION=\"[0-9][^\"]*\"/JUST_VERSION=\"\${JUST_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                rumdl)
                    sed_inplace "s/RUMDL_VERSION=\"\${RUMDL_VERSION:-[^}]*}\"/RUMDL_VERSION=\"\${RUMDL_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^RUMDL_VERSION=\"[0-9][^\"]*\"/RUMDL_VERSION=\"\${RUMDL_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                conform)
                    sed_inplace "s/CONFORM_VERSION=\"\${CONFORM_VERSION:-[^}]*}\"/CONFORM_VERSION=\"\${CONFORM_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^CONFORM_VERSION=\"[0-9][^\"]*\"/CONFORM_VERSION=\"\${CONFORM_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                hadolint)
                    sed_inplace "s/HADOLINT_VERSION=\"\${HADOLINT_VERSION:-[^}]*}\"/HADOLINT_VERSION=\"\${HADOLINT_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^HADOLINT_VERSION=\"[0-9][^\"]*\"/HADOLINT_VERSION=\"\${HADOLINT_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                actionlint)
                    sed_inplace "s/ACTIONLINT_VERSION=\"\${ACTIONLINT_VERSION:-[^}]*}\"/ACTIONLINT_VERSION=\"\${ACTIONLINT_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^ACTIONLINT_VERSION=\"[0-9][^\"]*\"/ACTIONLINT_VERSION=\"\${ACTIONLINT_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                shellcheck)
                    sed_inplace "s/SHELLCHECK_VERSION=\"\${SHELLCHECK_VERSION:-[^}]*}\"/SHELLCHECK_VERSION=\"\${SHELLCHECK_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^SHELLCHECK_VERSION=\"[0-9][^\"]*\"/SHELLCHECK_VERSION=\"\${SHELLCHECK_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                shfmt)
                    sed_inplace "s/SHFMT_VERSION=\"\${SHFMT_VERSION:-[^}]*}\"/SHFMT_VERSION=\"\${SHFMT_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^SHFMT_VERSION=\"[0-9][^\"]*\"/SHFMT_VERSION=\"\${SHFMT_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                # Distinct from the `hyperfine-cargo` case below, which bumps
                # HYPERFINE_CARGO_VERSION in rust-dev.sh. Neither pattern can
                # match the other: the ${VAR:-…} form carries the full literal
                # variable name, and the bare form is ^-anchored. They also
                # receive different $script_path values (the registry's `file`
                # field routes them). Asserted by tests/unit/version-updater-parity.sh.
                hyperfine)
                    sed_inplace "s/HYPERFINE_VERSION=\"\${HYPERFINE_VERSION:-[^}]*}\"/HYPERFINE_VERSION=\"\${HYPERFINE_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^HYPERFINE_VERSION=\"[0-9][^\"]*\"/HYPERFINE_VERSION=\"\${HYPERFINE_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                jsonc-parser)
                    sed_inplace "s/JSONC_PARSER_VERSION=\"\${JSONC_PARSER_VERSION:-[^}]*}\"/JSONC_PARSER_VERSION=\"\${JSONC_PARSER_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^JSONC_PARSER_VERSION=\"[0-9][^\"]*\"/JSONC_PARSER_VERSION=\"\${JSONC_PARSER_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                sd)
                    sed_inplace "s/SD_VERSION=\"\${SD_VERSION:-[^}]*}\"/SD_VERSION=\"\${SD_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^SD_VERSION=\"[0-9][^\"]*\"/SD_VERSION=\"\${SD_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                mkcert)
                    sed_inplace "s/MKCERT_VERSION=\"\${MKCERT_VERSION:-[^}]*}\"/MKCERT_VERSION=\"\${MKCERT_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^MKCERT_VERSION=\"[0-9][^\"]*\"/MKCERT_VERSION=\"\${MKCERT_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                dive)
                    sed_inplace "s/DIVE_VERSION=\"\${DIVE_VERSION:-[^}]*}\"/DIVE_VERSION=\"\${DIVE_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^DIVE_VERSION=\"[0-9][^\"]*\"/DIVE_VERSION=\"\${DIVE_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                lazydocker)
                    sed_inplace "s/LAZYDOCKER_VERSION=\"\${LAZYDOCKER_VERSION:-[^}]*}\"/LAZYDOCKER_VERSION=\"\${LAZYDOCKER_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^LAZYDOCKER_VERSION=\"[0-9][^\"]*\"/LAZYDOCKER_VERSION=\"\${LAZYDOCKER_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                spring-boot-cli)
                    sed_inplace "s/SPRING_VERSION=\"\${SPRING_VERSION:-[^}]*}\"/SPRING_VERSION=\"\${SPRING_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^SPRING_VERSION=\"[0-9][^\"]*\"/SPRING_VERSION=\"\${SPRING_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                jbang)
                    sed_inplace "s/JBANG_VERSION=\"\${JBANG_VERSION:-[^}]*}\"/JBANG_VERSION=\"\${JBANG_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^JBANG_VERSION=\"[0-9][^\"]*\"/JBANG_VERSION=\"\${JBANG_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                mvnd)
                    sed_inplace "s/MVND_VERSION=\"\${MVND_VERSION:-[^}]*}\"/MVND_VERSION=\"\${MVND_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    # mvnd version may be indented (inside if block), so don't anchor to ^
                    sed_inplace "s/MVND_VERSION=\"[0-9][^\"]*\"/MVND_VERSION=\"$latest\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                google-java-format)
                    sed_inplace "s/GJF_VERSION=\"\${GJF_VERSION:-[^}]*}\"/GJF_VERSION=\"\${GJF_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^GJF_VERSION=\"[0-9][^\"]*\"/GJF_VERSION=\"\${GJF_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                jmh)
                    sed_inplace "s/JMH_VERSION=\"\${JMH_VERSION:-[^}]*}\"/JMH_VERSION=\"\${JMH_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^JMH_VERSION=\"[0-9][^\"]*\"/JMH_VERSION=\"\${JMH_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                duf)
                    sed_inplace "s/DUF_VERSION=\"\${DUF_VERSION:-[^}]*}\"/DUF_VERSION=\"\${DUF_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^DUF_VERSION=\"[0-9][^\"]*\"/DUF_VERSION=\"\${DUF_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                dua)
                    sed_inplace "s/DUA_VERSION=\"\${DUA_VERSION:-[^}]*}\"/DUA_VERSION=\"\${DUA_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^DUA_VERSION=\"[0-9][^\"]*\"/DUA_VERSION=\"\${DUA_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                entr)
                    sed_inplace "s/ENTR_VERSION=\"\${ENTR_VERSION:-[^}]*}\"/ENTR_VERSION=\"\${ENTR_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^ENTR_VERSION=\"[0-9][^\"]*\"/ENTR_VERSION=\"\${ENTR_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                biome)
                    sed_inplace "s/BIOME_VERSION=\"\${BIOME_VERSION:-[^}]*}\"/BIOME_VERSION=\"\${BIOME_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^BIOME_VERSION=\"[0-9][^\"]*\"/BIOME_VERSION=\"\${BIOME_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                taplo)
                    sed_inplace "s/TAPLO_VERSION=\"\${TAPLO_VERSION:-[^}]*}\"/TAPLO_VERSION=\"\${TAPLO_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^TAPLO_VERSION=\"[0-9][^\"]*\"/TAPLO_VERSION=\"\${TAPLO_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                lefthook)
                    sed_inplace "s/LEFTHOOK_VERSION=\"\${LEFTHOOK_VERSION:-[^}]*}\"/LEFTHOOK_VERSION=\"\${LEFTHOOK_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^LEFTHOOK_VERSION=\"[0-9][^\"]*\"/LEFTHOOK_VERSION=\"\${LEFTHOOK_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                gitleaks)
                    bump_gitleaks_pin "$script_path" "$latest" || return
                    ;;
                dprint)
                    sed_inplace "s/DPRINT_VERSION=\"\${DPRINT_VERSION:-[^}]*}\"/DPRINT_VERSION=\"\${DPRINT_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^DPRINT_VERSION=\"[0-9][^\"]*\"/DPRINT_VERSION=\"\${DPRINT_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                osv-scanner)
                    sed_inplace "s/OSV_SCANNER_VERSION=\"\${OSV_SCANNER_VERSION:-[^}]*}\"/OSV_SCANNER_VERSION=\"\${OSV_SCANNER_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^OSV_SCANNER_VERSION=\"[0-9][^\"]*\"/OSV_SCANNER_VERSION=\"\${OSV_SCANNER_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                yq)
                    sed_inplace "s/YQ_VERSION=\"\${YQ_VERSION:-[^}]*}\"/YQ_VERSION=\"\${YQ_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^YQ_VERSION=\"[0-9][^\"]*\"/YQ_VERSION=\"\${YQ_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                Poetry)
                    sed_inplace "s/POETRY_VERSION=\"\${POETRY_VERSION:-[^}]*}\"/POETRY_VERSION=\"\${POETRY_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^POETRY_VERSION=\"[0-9][^\"]*\"/POETRY_VERSION=\"\${POETRY_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                # Two independent uv pins exist: dev-tools.sh (tool "uv") and
                # lib/python/install-tools.sh (tool "uv-python"). The sed is
                # identical; only $script_path differs, so each entry rewrites
                # just its own file. Kept as two separate labels rather than an
                # `uv|uv-python)` alternation because tests/unit/version-updater-parity.sh
                # extracts case labels with a regex that allows no spaces around
                # the `|` — a spaced alternation reads as zero cases and makes
                # the parity guard report both tools as unhandled.
                uv)
                    sed_inplace "s/UV_VERSION=\"\${UV_VERSION:-[^}]*}\"/UV_VERSION=\"\${UV_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^UV_VERSION=\"[0-9][^\"]*\"/UV_VERSION=\"\${UV_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                uv-python)
                    sed_inplace "s/UV_VERSION=\"\${UV_VERSION:-[^}]*}\"/UV_VERSION=\"\${UV_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^UV_VERSION=\"[0-9][^\"]*\"/UV_VERSION=\"\${UV_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                ktlint)
                    sed_inplace "s/KTLINT_VERSION=\"\${KTLINT_VERSION:-[^}]*}\"/KTLINT_VERSION=\"\${KTLINT_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^KTLINT_VERSION=\"[0-9][^\"]*\"/KTLINT_VERSION=\"\${KTLINT_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                detekt)
                    sed_inplace "s/DETEKT_VERSION=\"\${DETEKT_VERSION:-[^}]*}\"/DETEKT_VERSION=\"\${DETEKT_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^DETEKT_VERSION=\"[0-9][^\"]*\"/DETEKT_VERSION=\"\${DETEKT_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                kotlin-language-server)
                    sed_inplace "s/KLS_VERSION=\"\${KLS_VERSION:-[^}]*}\"/KLS_VERSION=\"\${KLS_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^KLS_VERSION=\"[0-9][^\"]*\"/KLS_VERSION=\"\${KLS_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                jdtls)
                    sed_inplace "s/JDTLS_VERSION=\"\${JDTLS_VERSION:-[^}]*}\"/JDTLS_VERSION=\"\${JDTLS_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^JDTLS_VERSION=\"[0-9][^\"]*\"/JDTLS_VERSION=\"\${JDTLS_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                # Cargo tools pinned in rust.sh and rust-dev.sh. cargo-watch,
                # mdbook and cargo-binstall are defined in both files and must
                # be kept in sync (tests/unit/cargo-install-policy.sh).
                cargo-binstall)
                    # Prebuilt installer for the other cargo tools; its musl
                    # tarball checksums are refreshed by update-checksums.sh (#991).
                    sed_inplace "s/CARGO_BINSTALL_VERSION=\"\${CARGO_BINSTALL_VERSION:-[^}]*}\"/CARGO_BINSTALL_VERSION=\"\${CARGO_BINSTALL_VERSION:-$latest}\"/" "$PROJECT_ROOT/lib/features/rust.sh" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/CARGO_BINSTALL_VERSION=\"\${CARGO_BINSTALL_VERSION:-[^}]*}\"/CARGO_BINSTALL_VERSION=\"\${CARGO_BINSTALL_VERSION:-$latest}\"/" "$PROJECT_ROOT/lib/features/rust-dev.sh" || return "$RC_UPDATE_FAILED"
                    ;;
                cargo-watch)
                    sed_inplace "s/CARGO_WATCH_VERSION=\"\${CARGO_WATCH_VERSION:-[^}]*}\"/CARGO_WATCH_VERSION=\"\${CARGO_WATCH_VERSION:-$latest}\"/" "$PROJECT_ROOT/lib/features/rust.sh" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/CARGO_WATCH_VERSION=\"\${CARGO_WATCH_VERSION:-[^}]*}\"/CARGO_WATCH_VERSION=\"\${CARGO_WATCH_VERSION:-$latest}\"/" "$PROJECT_ROOT/lib/features/rust-dev.sh" || return "$RC_UPDATE_FAILED"
                    ;;
                mdbook)
                    sed_inplace "s/MDBOOK_VERSION=\"\${MDBOOK_VERSION:-[^}]*}\"/MDBOOK_VERSION=\"\${MDBOOK_VERSION:-$latest}\"/" "$PROJECT_ROOT/lib/features/rust.sh" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/MDBOOK_VERSION=\"\${MDBOOK_VERSION:-[^}]*}\"/MDBOOK_VERSION=\"\${MDBOOK_VERSION:-$latest}\"/" "$PROJECT_ROOT/lib/features/rust-dev.sh" || return "$RC_UPDATE_FAILED"
                    ;;
                mdbook-mermaid)
                    sed_inplace "s/MDBOOK_MERMAID_VERSION=\"\${MDBOOK_MERMAID_VERSION:-[^}]*}\"/MDBOOK_MERMAID_VERSION=\"\${MDBOOK_MERMAID_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                mdbook-toc)
                    sed_inplace "s/MDBOOK_TOC_VERSION=\"\${MDBOOK_TOC_VERSION:-[^}]*}\"/MDBOOK_TOC_VERSION=\"\${MDBOOK_TOC_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                mdbook-admonish)
                    sed_inplace "s/MDBOOK_ADMONISH_VERSION=\"\${MDBOOK_ADMONISH_VERSION:-[^}]*}\"/MDBOOK_ADMONISH_VERSION=\"\${MDBOOK_ADMONISH_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                tree-sitter-cli)
                    sed_inplace "s/TREE_SITTER_CLI_VERSION=\"\${TREE_SITTER_CLI_VERSION:-[^}]*}\"/TREE_SITTER_CLI_VERSION=\"\${TREE_SITTER_CLI_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                cargo-expand)
                    sed_inplace "s/CARGO_EXPAND_VERSION=\"\${CARGO_EXPAND_VERSION:-[^}]*}\"/CARGO_EXPAND_VERSION=\"\${CARGO_EXPAND_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                cargo-modules)
                    sed_inplace "s/CARGO_MODULES_VERSION=\"\${CARGO_MODULES_VERSION:-[^}]*}\"/CARGO_MODULES_VERSION=\"\${CARGO_MODULES_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                cargo-outdated)
                    sed_inplace "s/CARGO_OUTDATED_VERSION=\"\${CARGO_OUTDATED_VERSION:-[^}]*}\"/CARGO_OUTDATED_VERSION=\"\${CARGO_OUTDATED_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                cargo-sweep)
                    sed_inplace "s/CARGO_SWEEP_VERSION=\"\${CARGO_SWEEP_VERSION:-[^}]*}\"/CARGO_SWEEP_VERSION=\"\${CARGO_SWEEP_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                cargo-audit)
                    sed_inplace "s/CARGO_AUDIT_VERSION=\"\${CARGO_AUDIT_VERSION:-[^}]*}\"/CARGO_AUDIT_VERSION=\"\${CARGO_AUDIT_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                cargo-deny)
                    sed_inplace "s/CARGO_DENY_VERSION=\"\${CARGO_DENY_VERSION:-[^}]*}\"/CARGO_DENY_VERSION=\"\${CARGO_DENY_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                cargo-geiger)
                    sed_inplace "s/CARGO_GEIGER_VERSION=\"\${CARGO_GEIGER_VERSION:-[^}]*}\"/CARGO_GEIGER_VERSION=\"\${CARGO_GEIGER_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                cargo-machete)
                    sed_inplace "s/CARGO_MACHETE_VERSION=\"\${CARGO_MACHETE_VERSION:-[^}]*}\"/CARGO_MACHETE_VERSION=\"\${CARGO_MACHETE_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                cargo-nextest)
                    sed_inplace "s/NEXTEST_VERSION=\"\${NEXTEST_VERSION:-[^}]*}\"/NEXTEST_VERSION=\"\${NEXTEST_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                cargo-llvm-cov)
                    sed_inplace "s/LLVM_COV_VERSION=\"\${LLVM_COV_VERSION:-[^}]*}\"/LLVM_COV_VERSION=\"\${LLVM_COV_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                bacon)
                    sed_inplace "s/BACON_VERSION=\"\${BACON_VERSION:-[^}]*}\"/BACON_VERSION=\"\${BACON_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                tokei)
                    sed_inplace "s/TOKEI_VERSION=\"\${TOKEI_VERSION:-[^}]*}\"/TOKEI_VERSION=\"\${TOKEI_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                hyperfine-cargo)
                    sed_inplace "s/HYPERFINE_CARGO_VERSION=\"\${HYPERFINE_CARGO_VERSION:-[^}]*}\"/HYPERFINE_CARGO_VERSION=\"\${HYPERFINE_CARGO_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                just-cargo)
                    sed_inplace "s/JUST_CARGO_VERSION=\"\${JUST_CARGO_VERSION:-[^}]*}\"/JUST_CARGO_VERSION=\"\${JUST_CARGO_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                mold)
                    sed_inplace "s/MOLD_VERSION=\"\${MOLD_VERSION:-[^}]*}\"/MOLD_VERSION=\"\${MOLD_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                golangci-lint)
                    sed_inplace "s/GOLANGCI_LINT_VERSION=\"\${GOLANGCI_LINT_VERSION:-[^}]*}\"/GOLANGCI_LINT_VERSION=\"\${GOLANGCI_LINT_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                sccache)
                    sed_inplace "s/SCCACHE_VERSION=\"\${SCCACHE_VERSION:-[^}]*}\"/SCCACHE_VERSION=\"\${SCCACHE_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                cargo-release)
                    sed_inplace "s/CARGO_RELEASE_VERSION=\"\${CARGO_RELEASE_VERSION:-[^}]*}\"/CARGO_RELEASE_VERSION=\"\${CARGO_RELEASE_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                taplo-cli)
                    sed_inplace "s/TAPLO_CLI_VERSION=\"\${TAPLO_CLI_VERSION:-[^}]*}\"/TAPLO_CLI_VERSION=\"\${TAPLO_CLI_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                vale)
                    sed_inplace "s/VALE_VERSION=\"\${VALE_VERSION:-[^}]*}\"/VALE_VERSION=\"\${VALE_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^VALE_VERSION=\"[0-9][^\"]*\"/VALE_VERSION=\"\${VALE_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                typos)
                    sed_inplace "s/TYPOS_VERSION=\"\${TYPOS_VERSION:-[^}]*}\"/TYPOS_VERSION=\"\${TYPOS_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^TYPOS_VERSION=\"[0-9][^\"]*\"/TYPOS_VERSION=\"\${TYPOS_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                codegraph)
                    sed_inplace "s/CODEGRAPH_VERSION=\"\${CODEGRAPH_VERSION:-[^}]*}\"/CODEGRAPH_VERSION=\"\${CODEGRAPH_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^CODEGRAPH_VERSION=\"[0-9][^\"]*\"/CODEGRAPH_VERSION=\"\${CODEGRAPH_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                agnix)
                    sed_inplace "s/AGNIX_VERSION=\"\${AGNIX_VERSION:-[^}]*}\"/AGNIX_VERSION=\"\${AGNIX_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    sed_inplace "s/^AGNIX_VERSION=\"[0-9][^\"]*\"/AGNIX_VERSION=\"\${AGNIX_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                corepack)
                    sed_inplace "s/COREPACK_VERSION=\"\${COREPACK_VERSION:-[^}]*}\"/COREPACK_VERSION=\"\${COREPACK_VERSION:-$latest}\"/" "$script_path" || return "$RC_UPDATE_FAILED"
                    ;;
                Trivy)
                    ;; # Trivy is installed via APT (no version to update in script)
                *)
                    echo -e "${RED}    ERROR: Unknown shell script tool: $tool — add a case in updaters.sh${NC}" >&2
                    return "$RC_NO_UPDATER_CASE"
                    ;;
            esac
            ;;
        go-tools.txt)
            # golang-dev's `go install` pins, one table row per tool.
            bump_go_tool_pin "$PROJECT_ROOT/lib/features/lib/golang/$file" "$tool" "$latest" || return
            ;;
        ci.yml)
            # Update GitHub Actions versions
            local workflow_path="$PROJECT_ROOT/.github/workflows/$file"
            case "$tool" in
                trivy-action)
                    # trivy-action is a third-party action and MUST stay
                    # SHA-pinned (docs/security/action-pinning.md). Resolve the
                    # new tag to its commit SHA and rewrite `@<sha> # v<latest>`;
                    # a plain `@v$latest` tag rewrite would regress the pin and,
                    # against an already-SHA-pinned ref, corrupt it outright
                    # (e.g. `@v0.37.0ed142fd…`). If resolution fails we leave the
                    # existing pin in place rather than write an unsafe ref.
                    pin_action "$workflow_path" "aquasecurity/trivy-action" "$latest" || return "$RC_UPDATE_FAILED"
                    ;;
                *)
                    echo -e "${RED}    ERROR: Unknown ci.yml tool: $tool — add a case in updaters.sh${NC}" >&2
                    return "$RC_NO_UPDATER_CASE"
                    ;;
            esac
            ;;
        evidence-run.yml)
            # The static ccache the evidence workflow mounts into source-build
            # cells (#1594). Version and both per-arch digests move together.
            case "$tool" in
                ccache)
                    bump_ccache_pin "$PROJECT_ROOT/.github/workflows/$file" "$latest" || return
                    ;;
                *)
                    echo -e "${RED}    ERROR: Unknown evidence-run.yml tool: $tool — add a case in updaters.sh${NC}" >&2
                    return "$RC_NO_UPDATER_CASE"
                    ;;
            esac
            ;;
        Gemfile)
            # .gitlab/triage/Gemfile — the scheduled gitlab-triage job's pin.
            local gemfile_path="$PROJECT_ROOT/.gitlab/triage/Gemfile"
            case "$tool" in
                gitlab-triage)
                    # Rewrite the Gemfile pin only. The companion Gemfile.lock
                    # needs a real Ruby resolver — a hand-edited lock would
                    # checksum-verify against invented data — so it is
                    # regenerated by bin/regen-triage-lock.sh, which runs
                    # bundler in the triage job's own image. The auto-patch
                    # workflow calls it right after this updater, and reverts
                    # the bump into the skipped-updates hold gate if it fails
                    # (issue #986). A local run without the workflow must run it
                    # by hand; tests/unit/gitlab-templates.sh catches the drift
                    # at commit time if that is forgotten.
                    sed_inplace "s/^gem \"gitlab-triage\", \"[^\"]*\"/gem \"gitlab-triage\", \"$latest\"/" "$gemfile_path" || return "$RC_UPDATE_FAILED"
                    # The CI include's cache key is derived from the Gemfile pin
                    # at job runtime, so there is no second copy of the version
                    # to keep in step here — deliberately, since an updater that
                    # bumped one of two sources would fail the sync assertion in
                    # tests/unit/gitlab-templates.sh on every auto-patch run.
                    echo -e "${YELLOW}    NOTE: regenerate .gitlab/triage/Gemfile.lock with bin/regen-triage-lock.sh${NC}" >&2
                    ;;
                *)
                    echo -e "${RED}    ERROR: Unknown Gemfile tool: $tool — add a case in updaters.sh${NC}" >&2
                    return "$RC_NO_UPDATER_CASE"
                    ;;
            esac
            ;;
        *)
            echo -e "${RED}    ERROR: Unknown file type: $file (tool: $tool) — add a case in updaters.sh${NC}" >&2
            return "$RC_NO_UPDATER_CASE"
            ;;
    esac
}
