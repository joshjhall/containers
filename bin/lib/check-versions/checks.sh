#!/usr/bin/env bash
# Version check functions for individual tools
#
# Part of the version checking system (see bin/check-versions.sh).
# Contains per-tool check functions and factory functions for common patterns.
#
# Each check function fetches the latest version for a tool and calls
# set_latest() to record it.

# Progress helpers for quiet mode in JSON
progress_msg() {
    if [ "$OUTPUT_FORMAT" = "text" ]; then
        echo -n "$1"
    fi
}

progress_done() {
    if [ "$OUTPUT_FORMAT" = "text" ]; then
        echo " ✓"
    fi
}

# Check functions for each tool
check_python() {
    progress_msg "  Python..."
    local latest
    latest=$(fetch_url "https://endoflife.date/api/python.json" | jq -r '[.[] | select(.cycle | startswith("3."))] | .[0].latest // "null"' 2>/dev/null)
    set_latest "Python" "$latest"
    progress_done
}

check_nodejs() {
    progress_msg "  Node.js..."
    local current=""
    for i in "${!TOOLS[@]}"; do
        if [ "${TOOLS[$i]}" = "Node.js" ]; then
            current="${CURRENT_VERSIONS[$i]}"
            break
        fi
    done

    local latest=""
    # If version is just major (like "22"), get the latest LTS in that major version
    if [[ "$current" =~ ^[0-9]+$ ]]; then
        latest=$(fetch_url "https://nodejs.org/dist/index.json" | jq -r "[.[] | select(.version | startswith(\"v$current.\")) | select(.lts != false)] | .[0].version" 2>/dev/null | command sed 's/^v//')
        # If no LTS found for that major, get any version
        if [ -z "$latest" ] || [ "$latest" = "null" ]; then
            latest=$(fetch_url "https://nodejs.org/dist/index.json" | jq -r "[.[] | select(.version | startswith(\"v$current.\"))] | .[0].version" 2>/dev/null | command sed 's/^v//')
        fi
    else
        # Get latest LTS
        latest=$(fetch_url "https://nodejs.org/dist/index.json" | jq -r '[.[] | select(.lts != false)] | .[0].version' 2>/dev/null | command sed 's/^v//')
    fi

    set_latest "Node.js" "$latest"
    progress_done
}

check_rust() {
    progress_msg "  Rust..."
    # Try the Rust API endpoint
    local latest
    latest=$(fetch_url "https://api.github.com/repos/rust-lang/rust/releases" | jq -r '[.[] | select(.tag_name | test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))] | .[0].tag_name' 2>/dev/null)
    if [ -z "$latest" ]; then
        # Fallback to forge.rust-lang.org
        latest=$(fetch_url "https://forge.rust-lang.org/infra/channel-layout.html" | command grep -oE 'stable.*?[0-9]+\.[0-9]+\.[0-9]+' | command head -1 | command grep -oE '[0-9]+\.[0-9]+\.[0-9]+')
    fi
    set_latest "Rust" "$latest"
    progress_done
}

check_java() {
    progress_msg "  Java..."
    # Get the current major version
    local current_major=""
    for i in "${!TOOLS[@]}"; do
        if [ "${TOOLS[$i]}" = "Java" ]; then
            current_major="${CURRENT_VERSIONS[$i]}"
            break
        fi
    done

    # Use Adoptium API to get latest version for this major
    local latest
    latest=$(fetch_url "https://api.adoptium.net/v3/info/release_versions?release_type=ga&version=${current_major}" | jq -r '.versions[0].semver' 2>/dev/null | command sed 's/+.*//')

    # If that fails, try the release names endpoint
    if [ -z "$latest" ] || [ "$latest" = "null" ]; then
        latest=$(fetch_url "https://api.adoptium.net/v3/assets/latest/${current_major}/hotspot" | jq -r '.[0].release_name' 2>/dev/null | command sed 's/jdk-//' | command sed 's/+.*//')
    fi

    set_latest "Java" "$latest"
    progress_done
}

check_r() {
    progress_msg "  R..."
    # lib/features/r.sh installs r-base-core from CRAN's Debian repo
    # ({codename}-cran40/) and fails closed when the pin isn't published there.
    # So "latest" must be the newest r-base-core version actually published for
    # EVERY supported codename — derived from the .deb filenames, not from the
    # upstream R release on sources.html, which runs ahead of the Debian
    # builds and minted uninstallable 4.6.x pins (#1666; same lesson as the
    # jdtls check below).
    local latest="" codename listing versions common=""
    local first=true
    for codename in bookworm trixie; do
        listing=$(fetch_url "https://cloud.r-project.org/bin/linux/debian/${codename}-cran40/" 8)
        versions=$(printf '%s\n' "$listing" |
            command grep -oE 'r-base-core_[0-9]+\.[0-9]+\.[0-9]+-' |
            command sed 's/^r-base-core_//;s/-$//' | command sort -u)
        if [ -z "$versions" ]; then
            common=""
            break
        fi
        if [ "$first" = true ]; then
            common="$versions"
            first=false
        else
            common=$(command comm -12 <(printf '%s\n' "$common") <(printf '%s\n' "$versions"))
        fi
    done

    if [ -n "$common" ]; then
        latest=$(printf '%s\n' "$common" | command sort -V | command tail -1)
    fi

    # Mark as error if any fetch failed or no version is common to all codenames
    if [ -z "$latest" ]; then
        latest="error"
    fi

    set_latest "R" "$latest"
    progress_done
}

check_jdtls() {
    progress_msg "  jdtls..."
    # Get the latest jdtls version from Eclipse downloads.
    #
    # Derive the version from the actual snapshot tarball filenames
    # (jdt-language-server-<version>-<timestamp>.tar.gz), NOT from arbitrary
    # version-shaped strings on the themed index page. The previous approach
    # scraped every \d+.\d+.\d+ off the milestones/ HTML and could mint pins
    # for versions that have no corresponding download — which is exactly how
    # a non-existent jdtls 1.58.0 broke the java-dev build. install-jdtls.sh
    # downloads from this same snapshots/ directory, so this keeps the
    # discovered "latest" in lockstep with what is actually installable.
    local latest
    latest=$(fetch_url "https://download.eclipse.org/jdtls/snapshots/" 10 | command grep -oE 'jdt-language-server-[0-9]+\.[0-9]+\.[0-9]+-' | command grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | command sort -V | command tail -1 2>/dev/null)
    if [ -z "$latest" ] || [ "$latest" = "null" ]; then
        set_latest "jdtls" "error"
    else
        set_latest "jdtls" "$latest"
    fi
    progress_done
}

check_android_cmdline_tools() {
    progress_msg "  android-cmdline-tools..."
    # Get the latest cmdline-tools version from the Android Studio download page
    # The version is embedded in the download filename
    local latest
    latest=$(fetch_url "https://developer.android.com/studio" 10 | command grep -oE 'commandlinetools-linux-[0-9]+_latest\.zip' | command head -1 | command grep -oE '[0-9]+' 2>/dev/null)
    if [ -z "$latest" ] || [ "$latest" = "null" ]; then
        # Fallback: mark as needing manual check
        set_latest "android-cmdline-tools" "error"
    else
        set_latest "android-cmdline-tools" "$latest"
    fi
    progress_done
}

check_android_ndk() {
    progress_msg "  android-ndk..."
    # Get the latest NDK version from the download page
    # NDK versions are like r27d, r29, etc. We need to map to the SDK manager format
    local ndk_release
    ndk_release=$(fetch_url "https://developer.android.com/ndk/downloads" 10 | command grep -oE 'android-ndk-r[0-9]+[a-z]?' | command sort -V | command tail -1 | command grep -oE 'r[0-9]+[a-z]?' 2>/dev/null)

    if [ -z "$ndk_release" ]; then
        set_latest "android-ndk" "error"
    else
        # Extract major version (e.g., r29 -> 29, r30 -> 30)
        local major_ver
        major_ver=$(echo "$ndk_release" | command grep -oE '[0-9]+')

        # Get the current version from what's pinned (format: "29.0.14206865")
        local current=""
        for i in "${!TOOLS[@]}"; do
            if [ "${TOOLS[$i]}" = "android-ndk" ]; then
                current="${CURRENT_VERSIONS[$i]}"
                break
            fi
        done
        local current_major
        current_major=$(echo "$current" | command cut -d. -f1)

        # If major versions match, consider it current
        if [ "$major_ver" = "$current_major" ]; then
            set_latest "android-ndk" "$current"
        else
            # Different major version available. Try to resolve the full SDK version
            # from the Android SDK repository XML.
            local full_version=""
            local repo_xml
            repo_xml=$(fetch_url "https://dl.google.com/android/repository/repository2-3.xml" 15)
            if [ -n "$repo_xml" ]; then
                # Extract the latest revision for this NDK major version
                # NDK packages are listed as ndk;MAJOR.MINOR.BUILD in the XML
                full_version=$(echo "$repo_xml" | command grep -oE "${major_ver}\.[0-9]+\.[0-9]+" | command sort -V | command tail -1 2>/dev/null)
            fi

            if [ -n "$full_version" ]; then
                set_latest "android-ndk" "$full_version"
            else
                # Fallback: report as MAJOR.0.0 (valid version format for updater)
                set_latest "android-ndk" "${major_ver}.0.0"
            fi
        fi
    fi
    progress_done
}

check_github_release() {
    local tool="$1"
    local repo="$2"
    progress_msg "  $tool..."
    local latest
    latest=$(fetch_url "https://api.github.com/repos/$repo/releases/latest" | jq -r '.tag_name // "null"' 2>/dev/null | command sed 's/^v//')
    set_latest "$tool" "$latest"
    progress_done
}

# Like check_github_release but includes pre-release tags. Use for tools whose
# only published releases are marked prerelease (e.g. conform's alphas), where
# /releases/latest returns 404.
check_github_release_prerelease() {
    local tool="$1"
    local repo="$2"
    progress_msg "  $tool..."
    local latest
    latest=$(fetch_url "https://api.github.com/repos/$repo/releases?per_page=10" |
        jq -r '[.[] | select(.draft == false)] | .[0].tag_name // "null"' 2>/dev/null |
        command sed 's/^v//')
    set_latest "$tool" "$latest"
    progress_done
}

# Like check_github_release but stays on the same major version track.
# Prevents downgrades when a repo has multiple active release tracks
# (e.g., spring-boot 3.x and 4.x both receive releases).
check_github_release_major_track() {
    local tool="$1"
    local repo="$2"
    progress_msg "  $tool..."

    # Get the current major version
    local current=""
    for i in "${!TOOLS[@]}"; do
        if [ "${TOOLS[$i]}" = "$tool" ]; then
            current="${CURRENT_VERSIONS[$i]}"
            break
        fi
    done

    local current_major=""
    if [[ "$current" =~ ^([0-9]+)\. ]]; then
        current_major="${BASH_REMATCH[1]}"
    fi

    local latest=""
    if [ -n "$current_major" ]; then
        # Fetch releases list and find latest on the same major track
        latest=$(fetch_url "https://api.github.com/repos/$repo/releases" |
            jq -r "[.[] | select(.prerelease == false) | select(.tag_name | test(\"^v?${current_major}\\\\.\"))] | .[0].tag_name // \"null\"" 2>/dev/null |
            command sed 's/^v//')
    fi

    # Fallback to latest release if major track lookup failed
    if [ -z "$latest" ] || [ "$latest" = "null" ]; then
        latest=$(fetch_url "https://api.github.com/repos/$repo/releases/latest" | jq -r '.tag_name // "null"' 2>/dev/null | command sed 's/^v//')
    fi

    set_latest "$tool" "$latest"
    progress_done
}

check_gitlab_release() {
    local tool="$1"
    local project_id="$2"
    progress_msg "  $tool..."
    local latest
    latest=$(fetch_url "https://gitlab.com/api/v4/projects/$project_id/releases" | jq -r '.[0].tag_name // "null"' 2>/dev/null | command sed 's/^v//')
    set_latest "$tool" "$latest"
    progress_done
}

check_entr() {
    progress_msg "  entr..."
    # entr uses a simple versioning on their website
    # We'll check the latest version from the downloads page
    local latest
    latest=$(fetch_url "https://eradman.com/entrproject/" | command grep -oE 'entr-[0-9]+\.[0-9]+\.tar\.gz' | command head -1 | command sed 's/entr-//;s/\.tar\.gz//')

    set_latest "entr" "$latest"
    progress_done
}

check_biome() {
    progress_msg "  biome..."
    # Biome changed tag format from cli/vX.Y.Z to @biomejs/biome@X.Y.Z
    local latest
    latest=$(fetch_url "https://api.github.com/repos/biomejs/biome/releases" | jq -r '[.[] | select(.tag_name | startswith("@biomejs/biome@"))] | .[0].tag_name // "null"' 2>/dev/null | command sed 's|^@biomejs/biome@||')
    # Fallback to old format if new format not found
    if [ -z "$latest" ] || [ "$latest" = "null" ]; then
        latest=$(fetch_url "https://api.github.com/repos/biomejs/biome/releases" | jq -r '[.[] | select(.tag_name | startswith("cli/v"))] | .[0].tag_name // "null"' 2>/dev/null | command sed 's|^cli/v||')
    fi
    set_latest "biome" "$latest"
    progress_done
}

check_crates_io() {
    local tool="$1"
    local crate="${2:-$tool}"
    progress_msg "  $tool..."
    local latest
    latest=$(fetch_url "https://crates.io/api/v1/crates/$crate" | jq -r '.crate.max_version // "null"' 2>/dev/null)
    set_latest "$tool" "$latest"
    progress_done
}

check_rubygems() {
    local tool="$1"
    local gem="${2:-$tool}"
    progress_msg "  $tool..."
    # RubyGems exposes the newest published release for a gem at
    # /api/v1/versions/<gem>/latest.json as {"version":"X.Y.Z"}.
    local latest
    latest=$(fetch_url "https://rubygems.org/api/v1/versions/$gem/latest.json" |
        jq -r '.version // "null"' 2>/dev/null)
    set_latest "$tool" "$latest"
    progress_done
}

check_npm() {
    local tool="$1"
    local package="${2:-$tool}"
    progress_msg "  $tool..."
    # The npm registry exposes the latest published version under
    # dist-tags.latest for the package document.
    local latest
    latest=$(fetch_url "https://registry.npmjs.org/$package" |
        jq -r '.["dist-tags"].latest // "null"' 2>/dev/null)
    set_latest "$tool" "$latest"
    progress_done
}

# Latest version of a Go module, from the module proxy.
check_go_module() {
    local tool="$1"
    local module="$2"
    progress_msg "  $tool..."
    # The proxy protocol writes an uppercase letter as "!" plus its lowercase.
    local escaped latest
    escaped=$(command sed -E 's/([A-Z])/!\1/g' <<<"$module" | command tr '[:upper:]' '[:lower:]')
    latest=$(fetch_url "https://proxy.golang.org/$escaped/@latest" |
        jq -r '.Version // "null"' 2>/dev/null | command sed 's/^v//')
    set_latest "$tool" "$latest"
    progress_done
}

check_maven_central() {
    local tool="$1"
    local group_id="$2"
    local artifact_id="$3"
    progress_msg "  $tool..."
    # Check Maven Central for latest version
    local latest
    latest=$(fetch_url "https://search.maven.org/solrsearch/select?q=g:${group_id}+AND+a:${artifact_id}&rows=1&wt=json" |
        jq -r '.response.docs[0].latestVersion // "unknown"' 2>/dev/null)

    if [ -n "$latest" ] && [ "$latest" != "unknown" ] && [ "$latest" != "null" ]; then
        set_latest "$tool" "$latest"
    else
        set_latest "$tool" "error"
    fi
    progress_done
}

check_kubectl() {
    progress_msg "  kubectl..."
    local current=""
    for i in "${!TOOLS[@]}"; do
        if [ "${TOOLS[$i]}" = "kubectl" ]; then
            current="${CURRENT_VERSIONS[$i]}"
            break
        fi
    done

    local latest=""
    # Extract major.minor from current version (handles both 1.33 and 1.33.0 formats)
    local major_minor=""
    if [[ "$current" =~ ^([0-9]+\.[0-9]+) ]]; then
        major_minor="${BASH_REMATCH[1]}"
        # Get latest patch version for this major.minor from GitHub releases
        latest=$(fetch_url "https://api.github.com/repos/kubernetes/kubernetes/releases" | jq -r "[.[] | select(.tag_name | startswith(\"v$major_minor.\")) | select(.prerelease == false)] | .[0].tag_name" 2>/dev/null | command sed 's/^v//')
    fi

    # If no specific version found, get the latest stable release (not stable.txt which lags behind)
    if [ -z "$latest" ] || [ "$latest" = "null" ]; then
        latest=$(fetch_url "https://api.github.com/repos/kubernetes/kubernetes/releases" | jq -r '[.[] | select(.prerelease == false)] | .[0].tag_name' 2>/dev/null | command sed 's/^v//')
    fi

    set_latest "kubectl" "$latest"
    progress_done
}
