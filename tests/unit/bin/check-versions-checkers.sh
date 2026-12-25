#!/usr/bin/env bash
# Unit tests for the per-tool checker functions in bin/lib/check-versions/checks.sh
# Each test stubs fetch_url with a canned API response; no network access.
# Split from tests/unit/bin/check-versions.sh (#1024).

set -euo pipefail

# Source test framework
source "$(dirname "${BASH_SOURCE[0]}")/../../framework.sh"

# Initialize test framework
init_test_framework

# Test suite
test_suite "Bin Check Versions Checker Mock Tests"

# ============================================================================
# Test: Mock-based check function tests
# ============================================================================

# Helper to set up mock environment for check functions
setup_check_env() {
    # Source dependencies
    source "$PROJECT_ROOT/bin/lib/common.sh" 2>/dev/null || true
    source "$PROJECT_ROOT/bin/lib/version-utils.sh" 2>/dev/null || true

    # Initialize arrays
    TOOLS=()
    CURRENT_VERSIONS=()
    LATEST_VERSIONS=()
    VERSION_STATUS=()
    VERSION_FILES=()

    # Quiet output
    OUTPUT_FORMAT="json"
    export OUTPUT_FORMAT

    # Define helper functions from check-versions.sh that check functions depend on
    add_tool() {
        local tool="$1" current="$2" file="$3"
        TOOLS+=("$tool")
        CURRENT_VERSIONS+=("$current")
        LATEST_VERSIONS+=("")
        VERSION_STATUS+=("unchecked")
        VERSION_FILES+=("$file")
    }

    set_latest() {
        local tool="$1" version="$2"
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
}

test_check_python_mock() {
    setup_check_env

    add_tool "Python" "3.12.8" "Dockerfile"

    # Mock fetch_url
    fetch_url() {
        case "$1" in
            *"endoflife.date/api/python.json"*)
                echo '[{"cycle":"3.13","latest":"3.13.6"},{"cycle":"3.12","latest":"3.12.8"}]'
                ;;
        esac
    }

    # Source and run check function
    source "$PROJECT_ROOT/bin/lib/check-versions/checks.sh"
    check_python

    assert_equals "3.13.6" "${LATEST_VERSIONS[0]}" "Python latest version set correctly"
}

test_check_rust_mock() {
    setup_check_env

    add_tool "Rust" "1.84.0" "Dockerfile"

    fetch_url() {
        case "$1" in
            *"api.github.com/repos/rust-lang/rust/releases"*)
                echo '[{"tag_name":"1.85.0","prerelease":false},{"tag_name":"1.84.0","prerelease":false}]'
                ;;
        esac
    }

    source "$PROJECT_ROOT/bin/lib/check-versions/checks.sh"
    check_rust

    assert_equals "1.85.0" "${LATEST_VERSIONS[0]}" "Rust latest version extracted from releases"
}

test_check_github_release_mock() {
    setup_check_env

    add_tool "lazygit" "0.56.0" "dev-tools.sh"

    fetch_url() {
        echo '{"tag_name":"v0.57.0"}'
    }

    source "$PROJECT_ROOT/bin/lib/check-versions/checks.sh"
    check_github_release "lazygit" "jesseduffield/lazygit"

    assert_equals "0.57.0" "${LATEST_VERSIONS[0]}" "GitHub release version extracted correctly"
}

test_check_github_release_prerelease_mock() {
    setup_check_env

    add_tool "conform" "0.1.0-alpha.30" "dev-tools.sh"

    # /releases endpoint returns prereleases too, ordered newest first
    fetch_url() {
        echo '[{"tag_name":"v0.1.0-alpha.31","draft":false,"prerelease":true},{"tag_name":"v0.1.0-alpha.30","draft":false,"prerelease":true}]'
    }

    source "$PROJECT_ROOT/bin/lib/check-versions/checks.sh"
    check_github_release_prerelease "conform" "siderolabs/conform"

    assert_equals "0.1.0-alpha.31" "${LATEST_VERSIONS[0]}" "Prerelease GitHub tag extracted correctly"
}

test_check_github_release_prerelease_skips_drafts() {
    setup_check_env

    add_tool "conform" "0.1.0-alpha.30" "dev-tools.sh"

    fetch_url() {
        echo '[{"tag_name":"v0.1.0-alpha.32","draft":true,"prerelease":true},{"tag_name":"v0.1.0-alpha.31","draft":false,"prerelease":true}]'
    }

    source "$PROJECT_ROOT/bin/lib/check-versions/checks.sh"
    check_github_release_prerelease "conform" "siderolabs/conform"

    assert_equals "0.1.0-alpha.31" "${LATEST_VERSIONS[0]}" "Drafts skipped, latest non-draft prerelease used"
}

test_check_gitlab_release_mock() {
    setup_check_env

    add_tool "glab" "1.45.0" "dev-tools.sh"

    fetch_url() {
        echo '[{"tag_name":"v1.46.0"}]'
    }

    source "$PROJECT_ROOT/bin/lib/check-versions/checks.sh"
    check_gitlab_release "glab" "gitlab-org%2Fcli"

    assert_equals "1.46.0" "${LATEST_VERSIONS[0]}" "GitLab release version extracted correctly"
}

test_check_crates_io_mock() {
    setup_check_env

    add_tool "cargo-release" "0.25.0" "dev-tools.sh"

    fetch_url() {
        echo '{"crate":{"max_version":"0.25.15"}}'
    }

    source "$PROJECT_ROOT/bin/lib/check-versions/checks.sh"
    check_crates_io "cargo-release"

    assert_equals "0.25.15" "${LATEST_VERSIONS[0]}" "crates.io version extracted correctly"
}

test_check_npm_mock() {
    setup_check_env

    add_tool "corepack" "0.36.0" "node.sh"
    add_tool "renamed-tool" "1.0.0" "dev-tools.sh"

    # Answer per URL so a wrong package name in the request reads as an error
    # row instead of borrowing another package's document.
    fetch_url() {
        case "$1" in
            https://registry.npmjs.org/corepack) echo '{"dist-tags":{"latest":"0.37.0","next":"0.38.0-rc.1"}}' ;;
            https://registry.npmjs.org/real-package) echo '{"dist-tags":{"latest":"2.1.0"}}' ;;
            *) echo '{}' ;;
        esac
    }

    source "$PROJECT_ROOT/bin/lib/check-versions/checks.sh"
    check_npm "corepack"
    check_npm "renamed-tool" "real-package"

    assert_equals "0.37.0" "${LATEST_VERSIONS[0]}" "npm dist-tags.latest extracted (not another tag)"
    assert_equals "outdated" "${VERSION_STATUS[0]}" "older pin is reported outdated"
    assert_equals "2.1.0" "${LATEST_VERSIONS[1]}" "two-arg form queries the package name, not the tool name"
}

test_check_npm_missing_latest_is_error() {
    setup_check_env

    add_tool "corepack" "0.36.0" "node.sh"
    fetch_url() { echo '{"error":"Not found"}'; }

    source "$PROJECT_ROOT/bin/lib/check-versions/checks.sh"
    check_npm "corepack"

    assert_equals "error" "${VERSION_STATUS[0]}" "a registry document with no dist-tags.latest is an error, not current"
}

test_check_go_module_mock() {
    setup_check_env

    add_tool "ko" "0.19.1" "go-tools.txt"
    add_tool "benchstat" "0.0.0-20261209194708-331cfee220ce" "go-tools.txt"
    add_tool "upper" "1.0.0" "go-tools.txt"
    add_tool "missing" "1.0.0" "go-tools.txt"

    fetch_url() {
        case "$1" in
            https://proxy.golang.org/github.com/google/ko/@latest) echo '{"Version":"v0.19.2"}' ;;
            https://proxy.golang.org/golang.org/x/perf/@latest) echo '{"Version":"v0.0.0-20261209194708-331cfee220ce"}' ;;
            'https://proxy.golang.org/github.com/!burnt!sushi/toml/@latest') echo '{"Version":"v1.1.0"}' ;;
            *) echo '' ;;
        esac
    }

    source "$PROJECT_ROOT/bin/lib/check-versions/checks.sh"
    check_go_module "ko" "github.com/google/ko"
    check_go_module "benchstat" "golang.org/x/perf"
    check_go_module "upper" "github.com/BurntSushi/toml"
    check_go_module "missing" "example.com/missing"

    assert_equals "0.19.2" "${LATEST_VERSIONS[0]}" "the v prefix is stripped"
    assert_equals "outdated" "${VERSION_STATUS[0]}" "older pin is reported outdated"
    assert_equals "current" "${VERSION_STATUS[1]}" "a matching pseudo-version is current"
    assert_equals "1.1.0" "${LATEST_VERSIONS[2]}" "uppercase letters are escaped for the proxy"
    assert_equals "error" "${VERSION_STATUS[3]}" "a failed lookup is an error, not current"
}

test_check_rubygems_mock() {
    setup_check_env

    add_tool "gitlab-triage" "1.51.0" "Gemfile"

    fetch_url() {
        echo '{"version":"1.52.0"}'
    }

    source "$PROJECT_ROOT/bin/lib/check-versions/checks.sh"
    check_rubygems "gitlab-triage"

    assert_equals "1.52.0" "${LATEST_VERSIONS[0]}" "RubyGems version extracted correctly"
}

test_check_rubygems_missing_gem() {
    # A 404 / unparsable body must surface as an ERROR, never as "no update
    # available" — a silent pass there would stall the pin at its current
    # version forever, which is the whole failure mode this tracking prevents.
    # check_rubygems emits the "null" sentinel, which set_latest() normalizes to
    # "error" and marks the tool's status accordingly.
    setup_check_env

    add_tool "gitlab-triage" "1.51.0" "Gemfile"

    fetch_url() {
        echo ''
    }

    source "$PROJECT_ROOT/bin/lib/check-versions/checks.sh"
    check_rubygems "gitlab-triage"

    assert_equals "error" "${LATEST_VERSIONS[0]}" "an unparsable response is recorded as an error"
    assert_equals "error" "${VERSION_STATUS[0]}" "the tool's status is error, not current"
}

test_check_maven_central_mock() {
    setup_check_env

    add_tool "jmh" "1.37" "java-dev.sh"

    fetch_url() {
        echo '{"response":{"docs":[{"latestVersion":"1.38"}]}}'
    }

    source "$PROJECT_ROOT/bin/lib/check-versions/checks.sh"
    check_maven_central "jmh" "org.openjdk.jmh" "jmh-core"

    assert_equals "1.38" "${LATEST_VERSIONS[0]}" "Maven Central version extracted correctly"
}

test_check_biome_new_format() {
    setup_check_env

    add_tool "biome" "1.9.0" "dev-tools.sh"

    fetch_url() {
        echo '[{"tag_name":"@biomejs/biome@1.9.4"},{"tag_name":"@biomejs/biome@1.9.3"}]'
    }

    source "$PROJECT_ROOT/bin/lib/check-versions/checks.sh"
    check_biome

    assert_equals "1.9.4" "${LATEST_VERSIONS[0]}" "Biome new tag format parsed correctly"
}

test_check_kubectl_mock() {
    setup_check_env

    add_tool "kubectl" "1.33" "Dockerfile"

    fetch_url() {
        echo '[{"tag_name":"v1.33.1","prerelease":false},{"tag_name":"v1.33.0","prerelease":false},{"tag_name":"v1.32.5","prerelease":false}]'
    }

    source "$PROJECT_ROOT/bin/lib/check-versions/checks.sh"
    check_kubectl

    assert_equals "1.33.1" "${LATEST_VERSIONS[0]}" "kubectl version extracted for major.minor"
}

# CRAN Debian directory listing for one codename, built from version args
_cran_listing() {
    local codename="$1" v
    shift
    for v in "$@"; do
        printf '<a href="r-base-core_%s-1~%scran.0_amd64.deb">r-base-core_%s-1~%scran.0_amd64.deb</a>\n' \
            "$v" "$codename" "$v" "$codename"
    done
    # Noise that must not be read as an r-base-core version
    printf '<a href="r-base-html_9.9.9-1~%scran.0_all.deb">x</a>\n' "$codename"
}

test_check_r_common_to_all_codenames() {
    setup_check_env

    add_tool "R" "4.5.3" "Dockerfile"

    # trixie publishes 4.6.0 but bookworm does not: 4.6.0 is NOT installable
    # on every supported codename, so latest must stay at 4.5.3.
    fetch_url() {
        case "$1" in
            */bookworm-cran40/) _cran_listing bookworm 4.5.2 4.5.3 ;;
            */trixie-cran40/) _cran_listing trixie 4.5.3 4.6.0 ;;
            *) return 1 ;;
        esac
    }

    source "$PROJECT_ROOT/bin/lib/check-versions/checks.sh"
    check_r

    assert_equals "4.5.3" "${LATEST_VERSIONS[0]}" "R latest is newest version published for every codename"
}

test_check_r_picks_newest_common() {
    setup_check_env

    add_tool "R" "4.5.3" "Dockerfile"

    # 4.10.0 vs 4.9.1 proves a version sort, not a lexical one
    fetch_url() {
        case "$1" in
            */bookworm-cran40/) _cran_listing bookworm 4.9.1 4.10.0 ;;
            */trixie-cran40/) _cran_listing trixie 4.9.1 4.10.0 ;;
            *) return 1 ;;
        esac
    }

    source "$PROJECT_ROOT/bin/lib/check-versions/checks.sh"
    check_r

    assert_equals "4.10.0" "${LATEST_VERSIONS[0]}" "R latest version-sorts the common set"
}

test_check_r_missing_listing_is_error() {
    setup_check_env

    add_tool "R" "4.5.3" "Dockerfile"

    # A codename listing that fails to fetch must not let the other codename
    # decide "latest" on its own.
    fetch_url() {
        case "$1" in
            */bookworm-cran40/) return 1 ;;
            */trixie-cran40/) _cran_listing trixie 4.6.0 ;;
            *) return 1 ;;
        esac
    }

    source "$PROJECT_ROOT/bin/lib/check-versions/checks.sh"
    check_r

    assert_equals "error" "${LATEST_VERSIONS[0]}" "R check errors when a codename listing is missing"
}

test_check_r_disjoint_codenames_is_error() {
    setup_check_env

    add_tool "R" "4.5.3" "Dockerfile"

    # Both listings fetch fine but share no version: nothing is installable
    # everywhere, so neither codename's newest may be reported.
    fetch_url() {
        case "$1" in
            */bookworm-cran40/) _cran_listing bookworm 4.5.2 ;;
            */trixie-cran40/) _cran_listing trixie 4.6.0 ;;
            *) return 1 ;;
        esac
    }

    source "$PROJECT_ROOT/bin/lib/check-versions/checks.sh"
    check_r

    assert_equals "error" "${LATEST_VERSIONS[0]}" "R check errors when codename version sets are disjoint"
}

test_check_r_noise_only_listing_is_error() {
    setup_check_env

    add_tool "R" "4.5.3" "Dockerfile"

    # bookworm's listing has only non-r-base-core packages (no args → noise line)
    fetch_url() {
        case "$1" in
            */bookworm-cran40/) _cran_listing bookworm ;;
            */trixie-cran40/) _cran_listing trixie 4.5.3 ;;
            *) return 1 ;;
        esac
    }

    source "$PROJECT_ROOT/bin/lib/check-versions/checks.sh"
    check_r

    assert_equals "error" "${LATEST_VERSIONS[0]}" "R check errors when a listing has no r-base-core versions"
}

# From 23.0, sdkmanager needs an x86_64-only binary, so newer releases are held
# back; previews and the "latest" alias are ignored.
test_check_android_cmdline_tools_mock() {
    setup_check_env

    add_tool "android-cmdline-tools" "15641748" "Dockerfile"

    fetch_url() {
        case "$1" in
            *"/android/repository/repository2-3.xml")
                command cat <<'XML'
  <remotePackage path="cmdline-tools;latest">
    <url>commandlinetools-linux-17093898_latest.zip</url>
  </remotePackage>
  <remotePackage path="cmdline-tools;23.0">
    <url>commandlinetools-linux-16111833_latest.zip</url>
  </remotePackage>
  <remotePackage path="cmdline-tools;22.0-alpha01">
    <url>commandlinetools-linux-15900000_latest.zip</url>
  </remotePackage>
  <remotePackage path="cmdline-tools;9.0">
    <url>commandlinetools-linux-9477386_latest.zip</url>
  </remotePackage>
  <remotePackage path="cmdline-tools;22.0">
    <url>commandlinetools-linux-15859902_latest.zip</url>
    <url>commandlinetools-mac_arm64-15859902_latest.zip</url>
  </remotePackage>
  <remotePackage path="cmdline-tools;21.0">
    <url>commandlinetools-linux-15641748_latest.zip</url>
  </remotePackage>
  <remotePackage path="platform-tools">
    <url>commandlinetools-linux-99999999_latest.zip</url>
  </remotePackage>
XML
                ;;
        esac
    }

    source "$PROJECT_ROOT/bin/lib/check-versions/checks.sh"
    check_android_cmdline_tools

    assert_equals "15859902" "${LATEST_VERSIONS[0]}" "newest stable cmdline-tools up to 22.x is picked"
    assert_equals "outdated" "${VERSION_STATUS[0]}" "older cmdline-tools pin is outdated"
}

test_check_android_cmdline_tools_missing_is_error() {
    setup_check_env

    add_tool "android-cmdline-tools" "15859902" "Dockerfile"

    fetch_url() {
        echo '<remotePackage path="cmdline-tools;23.0"><url>commandlinetools-linux-16111833_latest.zip</url></remotePackage>'
    }

    source "$PROJECT_ROOT/bin/lib/check-versions/checks.sh"
    check_android_cmdline_tools

    assert_equals "error" "${LATEST_VERSIONS[0]}" "cmdline-tools check errors when no usable release is listed"
}

# A beta must not be picked, whether it is in the beta channel or listed as stable.
test_check_android_ndk_skips_betas() {
    setup_check_env

    add_tool "android-ndk" "29.0.14206865" "Dockerfile"

    fetch_url() {
        command cat <<'XML'
  <remotePackage path="ndk;31.0.16996043">
    <channelRef ref="channel-1"/>
    <url>android-ndk-r31-beta1-linux-x86_64.zip</url>
  </remotePackage>
  <remotePackage path="ndk;32.0.18000000">
    <channelRef ref="channel-1"/>
    <url>android-ndk-r32-linux-x86_64.zip</url>
  </remotePackage>
  <remotePackage path="ndk;30.0.17000000">
    <channelRef ref="channel-0"/>
    <url>android-ndk-r30b-beta2-linux.zip</url>
  </remotePackage>
  <remotePackage path="ndk;30.0.16248370">
    <channelRef ref="channel-0"/>
    <url>android-ndk-r30-darwin.zip</url>
    <url>android-ndk-r30-linux.zip</url>
  </remotePackage>
  <remotePackage path="ndk;29.0.14206865">
    <channelRef ref="channel-0"/>
    <url>android-ndk-r29-linux.zip</url>
  </remotePackage>
XML
    }

    source "$PROJECT_ROOT/bin/lib/check-versions/checks.sh"
    check_android_ndk

    assert_equals "30.0.16248370" "${LATEST_VERSIONS[0]}" "newest finished stable NDK is picked"
}

test_check_android_ndk_missing_is_error() {
    setup_check_env

    add_tool "android-ndk" "30.0.16248370" "Dockerfile"
    fetch_url() { :; }

    source "$PROJECT_ROOT/bin/lib/check-versions/checks.sh"
    check_android_ndk

    assert_equals "error" "${LATEST_VERSIONS[0]}" "NDK check errors on an empty index"
}

run_test test_check_python_mock "check_python with mock API response"
run_test test_check_rust_mock "check_rust with mock API response"
run_test test_check_github_release_mock "check_github_release with mock API response"
run_test test_check_github_release_prerelease_mock "check_github_release_prerelease picks newest tag including prereleases"
run_test test_check_github_release_prerelease_skips_drafts "check_github_release_prerelease skips draft releases"
run_test test_check_gitlab_release_mock "check_gitlab_release with mock API response"
run_test test_check_crates_io_mock "check_crates_io with mock API response"
run_test test_check_npm_mock "check_npm with mock API response"
run_test test_check_npm_missing_latest_is_error "check_npm with no dist-tags.latest reports error"
run_test test_check_go_module_mock "check_go_module reads the module proxy"
run_test test_check_rubygems_mock "check_rubygems with mock API response"
run_test test_check_rubygems_missing_gem "check_rubygems falls back to null on an empty response"
run_test test_check_maven_central_mock "check_maven_central with mock API response"
run_test test_check_biome_new_format "check_biome parses new tag format"
run_test test_check_kubectl_mock "check_kubectl with mock API response"
run_test test_check_r_common_to_all_codenames "check_r ignores versions not published for every codename"
run_test test_check_r_picks_newest_common "check_r version-sorts the common set"
run_test test_check_r_missing_listing_is_error "check_r reports error when a codename listing is missing"
run_test test_check_r_disjoint_codenames_is_error "check_r reports error when no version is common to every codename"
run_test test_check_r_noise_only_listing_is_error "check_r reports error when a listing has no r-base-core entries"
run_test test_check_android_cmdline_tools_mock "check_android_cmdline_tools holds at the last arm64-capable release"
run_test test_check_android_cmdline_tools_missing_is_error "check_android_cmdline_tools errors without a usable release"
run_test test_check_android_ndk_skips_betas "check_android_ndk picks the newest finished stable release"
run_test test_check_android_ndk_missing_is_error "check_android_ndk errors on an empty index"

# Generate test report
generate_report
