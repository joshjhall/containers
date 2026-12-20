#!/usr/bin/env bash
# @tier: weekly
# @ci: scheduled — r-dev variant parked from the merge tier (#508) (#1027)
# Test r-dev container build
#
# This test verifies the R development environment that includes:
# - R with development tools
# - Common R packages (tidyverse, etc.)
# - Development tools integration
# - Cache directory configuration

# Get the directory where this script is located
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source the test framework
source "$SCRIPT_DIR/../../framework.sh"

# Initialize the test framework
init_test_framework

# This suite builds and runs containers (#831).
require_docker

# For standalone testing, we build from containers directory
export BUILD_CONTEXT="$CONTAINERS_DIR"

# Define test suite
test_suite "R Development Container Build"

# Test: R dev environment builds successfully
test_r_dev_build() {
    # Use pre-built image if provided, otherwise build locally
    if [ -n "${IMAGE_TO_TEST:-}" ]; then
        local image="$IMAGE_TO_TEST"
    else
        local image="test-r-dev-$$"

        # Build with r-dev configuration
        assert_build_succeeds "Dockerfile" \
            --build-arg PROJECT_PATH=. \
            --build-arg PROJECT_NAME=test-r-dev \
            --build-arg INCLUDE_R_DEV=true \
            -t "$image"
    fi

    # Verify R is installed
    assert_executable_in_path "$image" "R"
    assert_executable_in_path "$image" "Rscript"
}

# Test: R version and basic functionality
test_r_version() {
    local image="${IMAGE_TO_TEST:-test-r-dev-$$}"

    # R can show version
    assert_command_in_container "$image" "R --version" "R version"

    # Rscript works
    assert_command_in_container "$image" "Rscript --version" "Rscript"
}

# Test: R can execute basic commands
test_r_execution() {
    local image="${IMAGE_TO_TEST:-test-r-dev-$$}"

    # Basic arithmetic
    assert_command_in_container "$image" "Rscript -e 'cat(2 + 2)'" "4"

    # String manipulation
    assert_command_in_container "$image" "Rscript -e 'cat(\"Hello from R\")'" "Hello from R"

    # Basic function definition and execution
    assert_command_in_container "$image" "Rscript -e 'f <- function(x) x * 2; cat(f(21))'" "42"
}

# Test: Base R packages work
test_r_base_packages() {
    local image="${IMAGE_TO_TEST:-test-r-dev-$$}"

    # Load and use base packages
    assert_command_in_container "$image" "Rscript -e 'library(stats); cat(\"ok\")'" "ok"
    assert_command_in_container "$image" "Rscript -e 'library(utils); cat(\"ok\")'" "ok"
    assert_command_in_container "$image" "Rscript -e 'library(graphics); cat(\"ok\")'" "ok"

    # Create a simple data frame
    assert_command_in_container "$image" "Rscript -e 'df <- data.frame(x=1:3, y=4:6); cat(nrow(df))'" "3"
}

# Test: Development packages are available
test_r_dev_packages() {
    local image="${IMAGE_TO_TEST:-test-r-dev-$$}"

    # devtools for development (includes remotes)
    assert_command_in_container "$image" "Rscript -e 'library(devtools); cat(\"ok\")'" "ok"

    # usethis for project setup
    assert_command_in_container "$image" "Rscript -e 'library(usethis); cat(\"ok\")'" "ok"

    # roxygen2 for documentation
    assert_command_in_container "$image" "Rscript -e 'library(roxygen2); cat(\"ok\")'" "ok"
}

# Test: Tidyverse packages work
test_r_tidyverse_packages() {
    local image="${IMAGE_TO_TEST:-test-r-dev-$$}"

    # tidyverse meta-package loads
    assert_command_in_container "$image" "Rscript -e 'library(tidyverse); cat(\"ok\")'" "ok"

    # dplyr for data manipulation
    assert_command_in_container "$image" "Rscript -e 'library(dplyr); cat(\"ok\")'" "ok"

    # Test dplyr pipe and filter functionality
    assert_command_in_container "$image" "Rscript -e 'library(dplyr); df <- data.frame(x=1:5); result <- df %>% filter(x > 3) %>% nrow(); cat(result)'" "2"

    # ggplot2 for visualization
    assert_command_in_container "$image" "Rscript -e 'library(ggplot2); cat(\"ok\")'" "ok"

    # data.table as tidyverse alternative
    assert_command_in_container "$image" "Rscript -e 'library(data.table); cat(\"ok\")'" "ok"

    # jsonlite for JSON
    assert_command_in_container "$image" "Rscript -e 'library(jsonlite); cat(\"ok\")'" "ok"
}

# Test: R can install packages
test_r_package_install() {
    local image="${IMAGE_TO_TEST:-test-r-dev-$$}"

    # Install a simple package using install.packages. No explicit repos= so it
    # exercises the configured default (Posit Package Manager binaries, set via
    # Renviron.site / Rprofile.site — #531). praise is a lightweight,
    # dependency-free package, good for testing.
    assert_command_in_container "$image" "Rscript -e 'install.packages(\"praise\", quiet=TRUE); library(praise); cat(\"ok\")'" "ok"
}

# Test: Cache directories are configured correctly
test_r_cache() {
    local image="${IMAGE_TO_TEST:-test-r-dev-$$}"

    # R library cache directory exists and is writable
    assert_command_in_container "$image" "test -w /cache/r/library && echo writable" "writable"

    # R cache directory exists and is writable
    assert_command_in_container "$image" "test -w /cache/r && echo writable" "writable"

    # R temporary directory exists and is writable
    assert_command_in_container "$image" "test -w /cache/r/tmp && echo writable" "writable"

    # Verify R_LIBS_USER is set correctly
    assert_command_in_container "$image" "Rscript -e 'cat(.libPaths()[1])'" "/cache/r/library"
}

# Test: R development tools work
test_r_dev_tools() {
    local image="${IMAGE_TO_TEST:-test-r-dev-$$}"

    # testthat for testing
    assert_command_in_container "$image" "Rscript -e 'library(testthat); cat(\"ok\")'" "ok"

    # lintr for linting
    assert_command_in_container "$image" "Rscript -e 'library(lintr); cat(\"ok\")'" "ok"

    # styler for formatting
    assert_command_in_container "$image" "Rscript -e 'library(styler); cat(\"ok\")'" "ok"
}

# Test: R language server is installed (for IDE support)
test_r_languageserver() {
    local image="${IMAGE_TO_TEST:-test-r-dev-$$}"

    # languageserver for IDE support
    assert_command_in_container "$image" "Rscript -e 'library(languageserver); cat(\"ok\")'" "ok"
}

# In-image check that every installed r-base* / r-cran-* / r-recommended
# package is a CRAN build: its version must END in CRAN's Debian revision
# suffix `~<codename>cran.<N>` (optionally a binNMU `+b<N>`), codename read
# from /etc/os-release. Debian main ships the same upstream versions with a
# plain `-1` revision that sorts higher, so without r.sh's apt origin pin they
# win (#1834). Deliberately independent of r_packages_all_cran (r.sh's
# in-build guard): this test exists to catch the pin AND that guard
# regressing together, and /tmp/build-scripts is not in the final image.
# Fails closed — installed r-base-core, r-recommended and at least one
# r-cran-* row are required, and success is the CRAN_OK sentinel, so an empty
# or partial listing cannot pass.
# shellcheck disable=SC2016  # expanded inside the container, not here
R_CRAN_ORIGIN_CHECK='
. /etc/os-release
codename="${VERSION_CODENAME:-}"
case "$codename" in "" | *[!a-z]*) echo "bad VERSION_CODENAME: [$codename]"; exit 1 ;; esac
rows=$(dpkg-query -W -f="\${db:Status-Abbrev}|\${Package}|\${Version}\n" \
    "r-base*" "r-cran-*" r-recommended 2>/dev/null) || true
printf "%s\n" "$rows" | command awk -F"|" -v suffix="~${codename}cran[.][0-9]+([+]b[0-9]+)?\$" "
    substr(\$1, 2, 1) !~ /^[nc ]?\$/ {
        seen++
        if (\$2 == \"r-base-core\") core = 1
        if (\$2 == \"r-recommended\") rec = 1
        if (\$2 ~ /^r-cran-/) cran++
        if (\$3 !~ suffix) { print \"NON_CRAN \" \$2 \" \" \$3; bad++ }
    }
    END {
        if (!core) print \"MISSING r-base-core\"
        if (!rec) print \"MISSING r-recommended\"
        if (!cran) print \"MISSING r-cran-*\"
        if (core && rec && cran && !bad) { print \"CRAN_OK \" seen \" packages\"; exit 0 }
        exit 1
    }"
'

# Test: R packages come from CRAN's apt repo, not Debian main (#1834, #1851)
test_r_cran_origin() {
    local image="${IMAGE_TO_TEST:-test-r-dev-$$}"

    # The apt origin pin r.sh writes is present and pins all three globs
    assert_file_in_image "$image" "/etc/apt/preferences.d/r-cran"
    assert_command_in_container "$image" \
        "command grep -x 'Package: r-base\* r-cran-\* r-recommended' /etc/apt/preferences.d/r-cran && command grep -x 'Pin-Priority: 600' /etc/apt/preferences.d/r-cran" \
        "Pin-Priority: 600" \
        "r-cran apt preferences should pin r-base*, r-cran-* and r-recommended at priority 600"

    # Every installed R package carries CRAN's revision suffix
    assert_command_in_container "$image" "$R_CRAN_ORIGIN_CHECK" "CRAN_OK" \
        "every installed r-base*/r-cran-*/r-recommended version should end in ~<codename>cran.<N>"
}

# Run all tests
run_test test_r_dev_build "R dev environment builds successfully"
run_test test_r_version "R version and basic functionality work"
run_test test_r_execution "R can execute basic commands"
run_test test_r_base_packages "Base R packages work correctly"
run_test test_r_dev_packages "Development packages are available"
run_test test_r_tidyverse_packages "Tidyverse and data manipulation packages work"
run_test test_r_package_install "R can install new packages"
run_test test_r_cache "R cache directories are configured correctly"
run_test test_r_dev_tools "R development tools work"
run_test test_r_languageserver "R language server is installed"
run_test test_r_cran_origin "R packages are CRAN builds and the origin pin is present"

# Generate test report
generate_report
