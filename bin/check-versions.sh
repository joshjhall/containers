#!/usr/bin/env bash
# Comprehensive version checker for all pinned versions in the container build system
set -uo pipefail

# Get script directory and source shared utilities
BIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${BIN_DIR}/lib/common.sh"
source "${BIN_DIR}/lib/version-utils.sh"
source "${BIN_DIR}/lib/triage-gem.sh"

# common.sh and version-utils.sh each `set -euo pipefail` at source time, which
# silently re-enabled errexit here. This script is deliberately NOT errexit: a
# checker whose fetch fails (upstream down, rate-limited, page layout changed)
# must record that tool as `error` and let the sweep continue. Under -e, one
# empty pipeline — e.g. the Rust forge fallback's final grep — aborted the whole
# run with no output, so the weekly sweep produced nothing at all (#991).
set +e

# Set project root
PROJECT_ROOT="$(dirname "$BIN_DIR")"

# Parse command line arguments
OUTPUT_FORMAT="text"
USE_CACHE="true"
CACHE_DURATION=3600 # 1 hour in seconds

while [[ $# -gt 0 ]]; do
    case $1 in
        --json)
            OUTPUT_FORMAT="json"
            shift
            ;;
        --no-cache)
            USE_CACHE="false"
            shift
            ;;
        --cache-duration)
            CACHE_DURATION="$2"
            shift 2
            ;;
        --help)
            echo "Usage: $0 [OPTIONS]"
            echo "Options:"
            echo "  --json              Output results in JSON format"
            echo "  --no-cache          Don't use cached version data"
            echo "  --cache-duration N  Cache duration in seconds (default: 3600)"
            echo "  --help              Show this help message"
            exit 0
            ;;
        *)
            echo "Unknown option: $1"
            exit 1
            ;;
    esac
done

# Cache directory
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/container-version-checker"
mkdir -p "$CACHE_DIR"

# Helper function to extract version from a variable assignment
# Handles both plain assignments (VAR="1.2.3") and parameter expansion (VAR="${VAR:-1.2.3}")
extract_version_from_line() {
    local line="$1"
    local ver

    # Extract the value after the = sign, removing quotes
    ver=$(echo "$line" | command cut -d= -f2 | command tr -d '"')

    # If it's a parameter expansion like ${VAR:-default}, extract the default value
    if [[ "$ver" =~ \$\{[^:]*:-([^}]+)\} ]]; then
        ver="${BASH_REMATCH[1]}"
    fi

    echo "$ver"
}

# Load .env file if it exists
if [ -f "$PROJECT_ROOT/.env" ]; then
    set -a
    while IFS='=' read -r key value; do
        [[ "$key" =~ ^#.*$ ]] && continue
        [[ -z "$key" ]] && continue
        value="${value%\"}"
        value="${value#\"}"
        export "$key=$value"
    done <"$PROJECT_ROOT/.env"
    set +a
fi

# GitHub token for API calls
GITHUB_TOKEN="${GITHUB_TOKEN:-}"
if [ -n "$GITHUB_TOKEN" ] && [ "$OUTPUT_FORMAT" = "text" ]; then
    echo -e "${GREEN}Using GitHub token for API calls${NC}"
elif [ -z "$GITHUB_TOKEN" ] && [ "$OUTPUT_FORMAT" = "text" ]; then
    echo -e "${YELLOW}Warning: No GITHUB_TOKEN set. API rate limits may apply.${NC}"
fi

# Cache helper functions
get_cache_file() {
    local url="$1"
    echo "$CACHE_DIR/$(echo "$url" | sha256sum | command cut -d' ' -f1)"
}

is_cache_valid() {
    local cache_file="$1"
    if [ ! -f "$cache_file" ] || [ "$USE_CACHE" = "false" ]; then
        return 1
    fi

    local file_age=$(($(date +%s) - $(stat -c %Y "$cache_file" 2>/dev/null || stat -f %m "$cache_file" 2>/dev/null || echo 0)))
    if [ "$file_age" -lt "$CACHE_DURATION" ]; then
        return 0
    fi
    return 1
}

# Helper function for API calls with timeout and caching
fetch_url() {
    local url="$1"
    local timeout="${2:-10}"
    local cache_file
    cache_file=$(get_cache_file "$url")

    # Check cache first
    if is_cache_valid "$cache_file"; then
        command cat "$cache_file"
        return 0
    fi

    # Fetch fresh data
    # Use both --connect-timeout and --max-time to prevent hanging.
    # A descriptive User-Agent is mandatory for crates.io — it 403s any request
    # without one, which previously made every crates.io tool check silently
    # error out (and the weekly auto-patch skip those bumps). GitHub and the
    # other endpoints accept it too, so it's set unconditionally.
    # -L follows redirects: GitHub returns 301 for renamed repos (e.g.
    # pinterest/ktlint → ktlint/ktlint), and without following it the release
    # lookup silently returns empty.
    local ua="containers-version-check (https://github.com/joshjhall/containers)"
    local response
    if [ -n "$GITHUB_TOKEN" ] && [[ "$url" == *"api.github.com"* ]]; then
        response=$(command curl -sfL --connect-timeout 5 --max-time "$timeout" -A "$ua" -H "Authorization: token $GITHUB_TOKEN" "$url" 2>/dev/null || echo "")
    else
        response=$(command curl -sfL --connect-timeout 5 --max-time "$timeout" -A "$ua" "$url" 2>/dev/null || echo "")
    fi

    # Cache the response if not empty
    if [ -n "$response" ] && [ "$USE_CACHE" = "true" ]; then
        echo "$response" >"$cache_file"
    fi

    # Callers pipe this into early-exiting consumers (`head -1`, and `jq`, which
    # aborts on a non-JSON error page). Those close the pipe as soon as they
    # have what they need, while this write is still going. When SIGPIPE is
    # ignored — as it is under some CI runners, which start jobs with the
    # disposition inherited — the kernel returns EPIPE instead of killing the
    # writer, and bash prints `echo: write error: Broken pipe` to stderr.
    #
    # That warning is not cosmetic here: `--json` callers capture this script
    # with `2>&1`, so the line lands INSIDE the JSON document and makes it
    # unparsable. The failure then surfaces as "malformed JSON" pointing at the
    # generator, rather than at a truncated pipe read (see #929).
    #
    # Suppressing just this write keeps the diagnostic value elsewhere: a real
    # write failure to the cache file above is still reported, and a genuinely
    # malformed payload still fails jq in the caller.
    echo "$response" 2>/dev/null || true
}

# Version storage. TOOLS is initialized because main() reads ${#TOOLS[@]}
# under `set -u`: a bare declare leaves it unset, so a tree with zero pins
# died with "TOOLS: unbound variable" instead of reporting no pins (#1269).
declare -a TOOLS=()
declare -a CURRENT_VERSIONS
declare -a LATEST_VERSIONS
declare -a VERSION_STATUS
declare -a VERSION_FILES

# Add a tool/version pair
add_tool() {
    local tool="$1"
    local current="$2"
    local file="$3"
    TOOLS+=("$tool")
    CURRENT_VERSIONS+=("$current")
    LATEST_VERSIONS+=("")
    VERSION_STATUS+=("unchecked")
    VERSION_FILES+=("$file")
}

# Note: version_matches() is now in bin/lib/version-utils.sh

# Set latest version for a tool
set_latest() {
    local tool="$1"
    local version="$2"

    # Validate version is not empty, null, or error-like
    if [ -z "$version" ] || [ "$version" = "null" ] || [ "$version" = "undefined" ]; then
        version="error"
    fi

    for i in "${!TOOLS[@]}"; do
        if [ "${TOOLS[i]}" = "$tool" ]; then
            LATEST_VERSIONS[i]="$version"
            if version_matches "${CURRENT_VERSIONS[i]}" "$version"; then
                VERSION_STATUS[i]="current"
            elif [ "$version" = "error" ]; then
                VERSION_STATUS[i]="error"
            else
                VERSION_STATUS[i]="outdated"
            fi
            break
        fi
    done
}

# Extract version from a Dockerfile ARG and add as a tool
_add_dockerfile_version() {
    local arg_name="$1" tool_name="$2"
    local ver
    ver=$(command grep "^ARG ${arg_name}=" "$PROJECT_ROOT/Dockerfile" 2>/dev/null | command cut -d= -f2 | command tr -d '"') || true
    [ -n "$ver" ] && add_tool "$tool_name" "$ver" "Dockerfile" || true
}

# Extract version from a feature script variable and add as a tool
_add_feature_version() {
    local var_name="$1" tool_name="$2" file="$3"
    local source_label="${4:-$file}"
    local full_path="$PROJECT_ROOT/lib/features/$file"
    [ -f "$full_path" ] || return 0
    local ver
    # Match both top-level and indented assignments (e.g., inside if blocks)
    ver=$(extract_version_from_line "$(command grep "${var_name}=" "$full_path" 2>/dev/null | command head -1)") || true
    [ -n "$ver" ] && add_tool "$tool_name" "$ver" "$source_label" || true
}

# Rows of the golang-dev tool table: BINARY MODULE SUBDIR VERSION
_go_tools_rows() {
    local table="$PROJECT_ROOT/lib/features/lib/golang/go-tools.txt"
    [ -f "$table" ] || return 0
    command awk 'NF && $1 !~ /^#/' "$table"
}

# Extract all versions from files
extract_all_versions() {
    if [ "$OUTPUT_FORMAT" = "text" ]; then
        echo -e "${BLUE}Scanning for version pins...${NC}"
    fi

    # Languages from Dockerfile
    _add_dockerfile_version PYTHON_VERSION "Python"
    _add_dockerfile_version NODE_VERSION "Node.js"
    _add_dockerfile_version GO_VERSION "Go"
    _add_dockerfile_version RUST_VERSION "Rust"
    _add_dockerfile_version RUBY_VERSION "Ruby"
    _add_dockerfile_version JAVA_VERSION "Java"
    _add_dockerfile_version R_VERSION "R"
    _add_dockerfile_version KOTLIN_VERSION "Kotlin"
    _add_dockerfile_version ANDROID_CMDLINE_TOOLS_VERSION "android-cmdline-tools"
    _add_dockerfile_version ANDROID_NDK_VERSION "android-ndk"

    # Kubernetes tools from Dockerfile
    _add_dockerfile_version KUBECTL_VERSION "kubectl"
    _add_dockerfile_version K9S_VERSION "k9s"
    _add_dockerfile_version KREW_VERSION "krew"

    # Helm: skip "latest" sentinel
    local ver
    ver=$(command grep "^ARG HELM_VERSION=" "$PROJECT_ROOT/Dockerfile" 2>/dev/null | command cut -d= -f2 | command tr -d '"') || true
    [ -n "$ver" ] && [ "$ver" != "latest" ] && add_tool "Helm" "$ver" "Dockerfile" || true

    # Terraform tools from Dockerfile
    _add_dockerfile_version TERRAGRUNT_VERSION "Terragrunt"
    _add_dockerfile_version TFDOCS_VERSION "terraform-docs"
    _add_dockerfile_version TFLINT_VERSION "tflint"

    # Trivy is installed via APT (no pinned version to track)

    _add_dockerfile_version PIXI_VERSION "pixi"

    # Mise (polyglot runtime version manager) from Dockerfile
    _add_dockerfile_version MISE_VERSION "Mise"

    # Python tools (use non-anchored grep for POETRY_VERSION/UV_VERSION).
    # These pins live in lib/features/lib/python/install-tools.sh, NOT in
    # python.sh: the installs were extracted into that helper, and because the
    # lookup below is a `grep` guarded by `-f`, pointing it at the old path
    # matched nothing and silently dropped Poetry from the report entirely
    # (a missing tool looks identical to a passing one). Keep this path in
    # lockstep with wherever the pins actually live.
    _PY_TOOLS_FILE="lib/features/lib/python/install-tools.sh"
    if [ -f "$PROJECT_ROOT/$_PY_TOOLS_FILE" ]; then
        ver=$(extract_version_from_line "$(command grep "POETRY_VERSION=" "$PROJECT_ROOT/$_PY_TOOLS_FILE" 2>/dev/null | command head -1)") || true
        [ -n "$ver" ] && add_tool "Poetry" "$ver" "lib/python/install-tools.sh" || true

        ver=$(extract_version_from_line "$(command grep "UV_VERSION=" "$PROJECT_ROOT/$_PY_TOOLS_FILE" 2>/dev/null | command head -1)") || true
        [ -n "$ver" ] && add_tool "uv-python" "$ver" "lib/python/install-tools.sh" || true
    fi

    # Dev tools from dev-tools.sh
    _add_feature_version LAZYGIT_VERSION "lazygit" "dev-tools.sh"
    _add_feature_version DIRENV_VERSION "direnv" "dev-tools.sh"
    _add_feature_version ACT_VERSION "act" "dev-tools.sh"
    _add_feature_version DELTA_VERSION "delta" "dev-tools.sh"
    _add_feature_version GLAB_VERSION "glab" "dev-tools.sh"
    _add_feature_version MKCERT_VERSION "mkcert" "dev-tools.sh"
    _add_feature_version DUF_VERSION "duf" "dev-tools.sh"
    _add_feature_version ENTR_VERSION "entr" "dev-tools.sh"
    _add_feature_version BIOME_VERSION "biome" "dev-tools.sh"
    _add_feature_version TAPLO_VERSION "taplo" "dev-tools.sh"
    _add_feature_version JUST_VERSION "just" "dev-tools.sh"
    _add_feature_version UV_VERSION "uv" "dev-tools.sh"
    _add_feature_version LEFTHOOK_VERSION "lefthook" "dev-tools.sh"
    _add_feature_version GITLEAKS_VERSION "gitleaks" "dev-tools.sh"
    _add_feature_version RUMDL_VERSION "rumdl" "dev-tools.sh"
    _add_feature_version DPRINT_VERSION "dprint" "dev-tools.sh"
    _add_feature_version OSV_SCANNER_VERSION "osv-scanner" "dev-tools.sh"
    _add_feature_version YQ_VERSION "yq" "dev-tools.sh"
    _add_feature_version SD_VERSION "sd" "dev-tools.sh"
    _add_feature_version DUA_VERSION "dua" "dev-tools.sh"
    _add_feature_version HYPERFINE_VERSION "hyperfine" "dev-tools.sh"
    _add_feature_version VALE_VERSION "vale" "dev-tools.sh"
    _add_feature_version TYPOS_VERSION "typos" "dev-tools.sh"
    _add_feature_version SHFMT_VERSION "shfmt" "dev-tools.sh"
    _add_feature_version CONFORM_VERSION "conform" "dev-tools.sh"
    _add_feature_version HADOLINT_VERSION "hadolint" "dev-tools.sh"
    _add_feature_version ACTIONLINT_VERSION "actionlint" "dev-tools.sh"
    _add_feature_version SHELLCHECK_VERSION "shellcheck" "dev-tools.sh"
    _add_feature_version CODEGRAPH_VERSION "codegraph" "dev-tools.sh"
    # agnix is an npm-global install (not a GitHub release); checked against the
    # npm registry below. Pinned to stay in lockstep with librarian (#769).
    _add_feature_version AGNIX_VERSION "agnix" "dev-tools.sh"
    _add_feature_version JSONC_PARSER_VERSION "jsonc-parser" "dev-tools.sh"
    # corepack is npm-installed by node.sh only on Node 25+, whose tarballs no
    # longer bundle it (#983); checked against the npm registry below.
    _add_feature_version COREPACK_VERSION "corepack" "node.sh"

    # gitlab-triage: the pin lives in .gitlab/triage/Gemfile (not a feature
    # script), so it needs its own extraction rather than _add_feature_version.
    # Deliberately pinned — the scheduled triage job's labeling behaviour must
    # not change under us — but tracked here so the weekly sweep surfaces drift
    # instead of leaving it to manual maintenance (#764).
    if [ -f "$PROJECT_ROOT/.gitlab/triage/Gemfile" ]; then
        ver=$(triage_gemfile_version "$PROJECT_ROOT/.gitlab/triage/Gemfile")
        [ -n "$ver" ] && add_tool "gitlab-triage" "$ver" "Gemfile" || true
    fi

    # Cargo tools from rust.sh (pinned cargo install targets)
    _add_feature_version CARGO_WATCH_VERSION "cargo-watch" "rust.sh"
    _add_feature_version MDBOOK_VERSION "mdbook" "rust.sh"
    _add_feature_version MDBOOK_MERMAID_VERSION "mdbook-mermaid" "rust.sh"
    _add_feature_version MDBOOK_TOC_VERSION "mdbook-toc" "rust.sh"
    _add_feature_version MDBOOK_ADMONISH_VERSION "mdbook-admonish" "rust.sh"

    # Cargo tools from rust-dev.sh (pinned cargo binstall targets)
    # cargo-binstall is the prebuilt-binary installer used to fetch the tools
    # below; its checksum is pinned in lib/checksums.json (keep in sync on bump).
    _add_feature_version CARGO_BINSTALL_VERSION "cargo-binstall" "rust-dev.sh"
    _add_feature_version TREE_SITTER_CLI_VERSION "tree-sitter-cli" "rust-dev.sh"
    _add_feature_version CARGO_EXPAND_VERSION "cargo-expand" "rust-dev.sh"
    _add_feature_version CARGO_MODULES_VERSION "cargo-modules" "rust-dev.sh"
    _add_feature_version CARGO_OUTDATED_VERSION "cargo-outdated" "rust-dev.sh"
    _add_feature_version CARGO_SWEEP_VERSION "cargo-sweep" "rust-dev.sh"
    _add_feature_version CARGO_AUDIT_VERSION "cargo-audit" "rust-dev.sh"
    _add_feature_version CARGO_DENY_VERSION "cargo-deny" "rust-dev.sh"
    _add_feature_version CARGO_GEIGER_VERSION "cargo-geiger" "rust-dev.sh"
    _add_feature_version CARGO_MACHETE_VERSION "cargo-machete" "rust-dev.sh"
    _add_feature_version NEXTEST_VERSION "cargo-nextest" "rust-dev.sh"
    _add_feature_version LLVM_COV_VERSION "cargo-llvm-cov" "rust-dev.sh"
    _add_feature_version BACON_VERSION "bacon" "rust-dev.sh"
    _add_feature_version TOKEI_VERSION "tokei" "rust-dev.sh"
    _add_feature_version HYPERFINE_CARGO_VERSION "hyperfine-cargo" "rust-dev.sh"
    _add_feature_version JUST_CARGO_VERSION "just-cargo" "rust-dev.sh"
    _add_feature_version SCCACHE_VERSION "sccache" "rust-dev.sh"
    _add_feature_version CARGO_RELEASE_VERSION "cargo-release" "rust-dev.sh"
    _add_feature_version TAPLO_CLI_VERSION "taplo-cli" "rust-dev.sh"
    _add_feature_version MOLD_VERSION "mold" "rust-dev.sh"

    # Docker tools from docker.sh
    _add_feature_version DIVE_VERSION "dive" "docker.sh"
    _add_feature_version LAZYDOCKER_VERSION "lazydocker" "docker.sh"

    # Go dev tools from golang-dev.sh
    _add_feature_version GOLANGCI_LINT_VERSION "golangci-lint" "golang-dev.sh"
    local go_tool go_version
    while read -r go_tool _ _ go_version; do
        add_tool "$go_tool" "$go_version" "go-tools.txt"
    done < <(_go_tools_rows)

    # Kotlin dev tools from kotlin-dev.sh
    _add_feature_version KTLINT_VERSION "ktlint" "kotlin-dev.sh"
    _add_feature_version DETEKT_VERSION "detekt" "kotlin-dev.sh"
    _add_feature_version KLS_VERSION "kotlin-language-server" "kotlin-dev.sh"

    # jdtls from install-jdtls.sh (nested path, use inline)
    if [ -f "$PROJECT_ROOT/lib/features/lib/install-jdtls.sh" ]; then
        ver=$(extract_version_from_line "$(command grep "^JDTLS_VERSION=" "$PROJECT_ROOT/lib/features/lib/install-jdtls.sh" 2>/dev/null)") || true
        [ -n "$ver" ] && add_tool "jdtls" "$ver" "lib/install-jdtls.sh" || true
    fi

    # Java dev tools from java-dev.sh
    _add_feature_version SPRING_VERSION "spring-boot-cli" "java-dev.sh"
    _add_feature_version JBANG_VERSION "jbang" "java-dev.sh"
    _add_feature_version MVND_VERSION "mvnd" "java-dev.sh"
    _add_feature_version GJF_VERSION "google-java-format" "java-dev.sh"
    _add_feature_version JMH_VERSION "jmh" "java-dev.sh"

    # Base system tools from setup.sh (different base path, use inline)
    if [ -f "$PROJECT_ROOT/lib/base/setup.sh" ]; then
        ver=$(extract_version_from_line "$(command grep "^ZOXIDE_VERSION=" "$PROJECT_ROOT/lib/base/setup.sh" 2>/dev/null)") || true
        [ -n "$ver" ] && add_tool "zoxide" "$ver" "setup.sh" || true

        ver=$(extract_version_from_line "$(command grep "^COSIGN_VERSION=" "$PROJECT_ROOT/lib/base/setup.sh" 2>/dev/null)") || true
        [ -n "$ver" ] && add_tool "cosign" "$ver" "setup.sh" || true
    fi

    # Librarian plugin marketplace pin from Dockerfile (ARG LIBRARIAN_REF).
    # Strip the leading `v` so the stored value matches the normalized form
    # check_github_release returns; the updater re-adds the `v` on writeback
    # (the ref is used directly as a git tag, so the prefix is load-bearing there).
    # A plain _add_dockerfile_version would NOT strip the `v` and would always
    # report "outdated", so use a bespoke extraction like trivy-action below.
    ver=$(command grep "^ARG LIBRARIAN_REF=" "$PROJECT_ROOT/Dockerfile" 2>/dev/null | command cut -d= -f2 | command tr -d '"' | command sed 's/^v//') || true
    [ -n "$ver" ] && add_tool "librarian" "$ver" "Dockerfile" || true

    # Static ccache the evidence workflow fetches for source-build cells
    # (#1611). Only the version is compared; the updater recomputes both
    # per-arch digests from the release tarballs on writeback.
    ver=$(command grep -E '^ +CCACHE_VERSION: ' "$PROJECT_ROOT/.github/workflows/evidence-run.yml" 2>/dev/null | command head -1 | command sed -E 's/.*CCACHE_VERSION: *//; s/[[:space:]]+$//') || true
    [ -n "$ver" ] && add_tool "ccache" "$ver" "evidence-run.yml" || true

    # GitHub Actions from workflows
    if [ -f "$PROJECT_ROOT/.github/workflows/ci.yml" ]; then
        # trivy-action is SHA-pinned (docs/security/action-pinning.md), so the
        # comparable version lives in the trailing `# vX.Y.Z` comment, NOT in
        # the `@`-ref. extract_action_version reads the comment for a SHA pin
        # and strips a leading `v`, matching the normalized form
        # check_github_release returns. The updater re-resolves the SHA and
        # rewrites both the ref and the comment on writeback.
        local action_ref
        action_ref=$(command grep "uses: aquasecurity/trivy-action@" "$PROJECT_ROOT/.github/workflows/ci.yml" 2>/dev/null | command head -1 | command sed 's/.*trivy-action@//') || true
        ver=$(extract_action_version "$action_ref") || true
        [ -n "$ver" ] && [ "$ver" != "master" ] && add_tool "trivy-action" "$ver" "ci.yml" || true
    fi
}

# Source check functions and output formatting
source "${BIN_DIR}/lib/check-versions/checks.sh"
source "${BIN_DIR}/lib/check-versions/output.sh"

# Main execution
main() {
    extract_all_versions

    if [ ${#TOOLS[@]} -eq 0 ]; then
        if [ "$OUTPUT_FORMAT" = "json" ]; then
            echo '{"timestamp":"'"$(date -Iseconds)"'","tools":[],"summary":{"total":0},"exit_code":0}'
        else
            echo -e "${YELLOW}No version pins found${NC}"
        fi
        exit 0
    fi

    if [ "$OUTPUT_FORMAT" = "text" ]; then
        echo -e "${BLUE}Checking for latest versions...${NC}"
    fi

    # Check each tool
    for i in "${!TOOLS[@]}"; do
        local tool="${TOOLS[$i]}"
        if [ "${VERSION_FILES[$i]}" = "go-tools.txt" ]; then
            check_go_module "$tool" "$(_go_tools_rows | command awk -v t="$tool" '$1 == t {print $2}')"
            continue
        fi
        case "$tool" in
            Python) check_python ;;
            Node.js) check_nodejs ;;
            Go)
                progress_msg "  Go..."
                # `sed -n 1p` (not `head -1`) drains the pipe instead of
                # exiting on the first line, so fetch_url's write always
                # completes. See the EPIPE note on fetch_url (#929).
                set_latest "Go" "$(fetch_url "https://go.dev/VERSION?m=text" | command sed -n '1{s/^go//;p;}')"
                progress_done
                ;;
            Rust) check_rust ;;
            Ruby)
                progress_msg "  Ruby..."
                set_latest "Ruby" "$(fetch_url "https://api.github.com/repos/ruby/ruby/releases/latest" | jq -r '.tag_name' 2>/dev/null | command sed 's/^v//' | command sed 's/_/./g')"
                progress_done
                ;;
            Java) check_java ;;
            R) check_r ;;
            Kotlin) check_github_release "Kotlin" "JetBrains/kotlin" ;;
            ktlint) check_github_release "ktlint" "ktlint/ktlint" ;;
            detekt) check_github_release "detekt" "detekt/detekt" ;;
            kotlin-language-server) check_github_release "kotlin-language-server" "fwcd/kotlin-language-server" ;;
            jdtls) check_jdtls ;;
            android-cmdline-tools) check_android_cmdline_tools ;;
            android-ndk) check_android_ndk ;;
            kubectl) check_kubectl ;;
            k9s) check_github_release "k9s" "derailed/k9s" ;;
            krew) check_github_release "krew" "kubernetes-sigs/krew" ;;
            Helm) check_github_release "Helm" "helm/helm" ;;
            Terragrunt) check_github_release "Terragrunt" "gruntwork-io/terragrunt" ;;
            terraform-docs) check_github_release "terraform-docs" "terraform-docs/terraform-docs" ;;
            tflint) check_github_release "tflint" "terraform-linters/tflint" ;;
            Trivy) ;; # Trivy is installed via APT (no GitHub release to check)
            pixi) check_github_release "pixi" "prefix-dev/pixi" ;;
            Poetry) check_github_release "Poetry" "python-poetry/poetry" ;;
            uv) check_github_release "uv" "astral-sh/uv" ;;
            uv-python) check_github_release "uv-python" "astral-sh/uv" ;;
            lazygit) check_github_release "lazygit" "jesseduffield/lazygit" ;;
            lazydocker) check_github_release "lazydocker" "jesseduffield/lazydocker" ;;
            direnv) check_github_release "direnv" "direnv/direnv" ;;
            act) check_github_release "act" "nektos/act" ;;
            delta) check_github_release "delta" "dandavison/delta" ;;
            dive) check_github_release "dive" "wagoodman/dive" ;;
            mkcert) check_github_release "mkcert" "FiloSottile/mkcert" ;;
            Mise) check_github_release "Mise" "jdx/mise" ;;
            glab) check_gitlab_release "glab" "gitlab-org%2Fcli" ;;
            spring-boot-cli) check_github_release_major_track "spring-boot-cli" "spring-projects/spring-boot" ;;
            jbang) check_github_release "jbang" "jbangdev/jbang" ;;
            mvnd) check_github_release "mvnd" "apache/maven-mvnd" ;;
            google-java-format) check_github_release "google-java-format" "google/google-java-format" ;;
            jmh) check_maven_central "jmh" "org.openjdk.jmh" "jmh-core" ;;
            duf) check_github_release "duf" "muesli/duf" ;;
            entr) check_entr ;;
            biome) check_biome ;;
            taplo) check_github_release "taplo" "tamasfe/taplo" ;;
            just) check_github_release "just" "casey/just" ;;
            lefthook) check_github_release "lefthook" "evilmartians/lefthook" ;;
            gitleaks) check_github_release "gitleaks" "gitleaks/gitleaks" ;;
            rumdl) check_github_release "rumdl" "rvben/rumdl" ;;
            dprint) check_github_release "dprint" "dprint/dprint" ;;
            jsonc-parser) check_github_release "jsonc-parser" "microsoft/node-jsonc-parser" ;;
            osv-scanner) check_github_release "osv-scanner" "google/osv-scanner" ;;
            yq) check_github_release "yq" "mikefarah/yq" ;;
            sd) check_github_release "sd" "chmln/sd" ;;
            # dua-cli publishes the CLI on the v2.x track and the dua-core
            # *library* under dua-core-vN tags. /releases/latest returns the
            # library tag ("dua-core-v4.0.0"), which is not a version string
            # and made update-versions skip the tool. Track the CLI major.
            dua) check_github_release_major_track "dua" "Byron/dua-cli" ;;
            hyperfine) check_github_release "hyperfine" "sharkdp/hyperfine" ;;
            vale) check_github_release "vale" "vale-cli/vale" ;;
            typos) check_github_release "typos" "crate-ci/typos" ;;
            shfmt) check_github_release "shfmt" "mvdan/sh" ;;
            conform) check_github_release_prerelease "conform" "siderolabs/conform" ;;
            hadolint) check_github_release "hadolint" "hadolint/hadolint" ;;
            actionlint) check_github_release "actionlint" "rhysd/actionlint" ;;
            shellcheck) check_github_release "shellcheck" "koalaman/shellcheck" ;;
            codegraph) check_github_release "codegraph" "colbymchenry/codegraph" ;;
            cargo-release) check_crates_io "cargo-release" ;;
            cargo-watch) check_crates_io "cargo-watch" ;;
            mdbook) check_crates_io "mdbook" ;;
            mdbook-mermaid) check_crates_io "mdbook-mermaid" ;;
            mdbook-toc) check_crates_io "mdbook-toc" ;;
            mdbook-admonish) check_crates_io "mdbook-admonish" ;;
            tree-sitter-cli) check_crates_io "tree-sitter-cli" ;;
            cargo-expand) check_crates_io "cargo-expand" ;;
            cargo-modules) check_crates_io "cargo-modules" ;;
            cargo-outdated) check_crates_io "cargo-outdated" ;;
            cargo-sweep) check_crates_io "cargo-sweep" ;;
            cargo-audit) check_crates_io "cargo-audit" ;;
            cargo-deny) check_crates_io "cargo-deny" ;;
            cargo-geiger) check_crates_io "cargo-geiger" ;;
            cargo-machete) check_crates_io "cargo-machete" ;;
            cargo-nextest) check_crates_io "cargo-nextest" ;;
            cargo-llvm-cov) check_crates_io "cargo-llvm-cov" ;;
            bacon) check_crates_io "bacon" ;;
            tokei) check_crates_io "tokei" ;;
            hyperfine-cargo) check_crates_io "hyperfine-cargo" "hyperfine" ;;
            just-cargo) check_crates_io "just-cargo" "just" ;;
            sccache) check_crates_io "sccache" ;;
            taplo-cli) check_crates_io "taplo-cli" ;;
            mold) check_github_release "mold" "rui314/mold" ;;
            golangci-lint) check_github_release "golangci-lint" "golangci/golangci-lint" ;;
            cargo-binstall) check_github_release "cargo-binstall" "cargo-bins/cargo-binstall" ;;
            zoxide) check_github_release "zoxide" "ajeetdsouza/zoxide" ;;
            cosign) check_github_release "cosign" "sigstore/cosign" ;;
            trivy-action) check_github_release "trivy-action" "aquasecurity/trivy-action" ;;
            ccache) check_github_release "ccache" "ccache/ccache" ;;
            librarian) check_github_release "librarian" "joshjhall/librarian" ;;
            agnix) check_npm "agnix" ;;
            corepack) check_npm "corepack" ;;
            gitlab-triage) check_rubygems "gitlab-triage" ;;
            *) [ "$OUTPUT_FORMAT" = "text" ] && echo "  Skipping $tool (no checker)" ;;
        esac
    done

    print_results
}

main "$@"
