#!/usr/bin/env bash
# @tier: weekly
# @ci: scheduled — builds its own dev-tools image with a tool-version build arg, so no published image can stand in (#1798)
# Test that a dev-tool *_VERSION build arg pins that tool in the image (#1798)
#
# A consumer pins a tool from compose `build.args` (e.g. RUMDL_VERSION). Before
# #1798 the Dockerfile never declared those ARGs, so Docker dropped the pin
# silently and the image got the script default. This suite builds a dev-tools
# image with RUMDL_VERSION overridden and asserts:
#   - rumdl reports the overridden version (the pin reached the script), and
#   - dprint, NOT overridden, still reports the script default (an empty ARG
#     falls through to `${VAR:-default}`).
# tests/unit/dev-tool-version-args.sh covers the structural contract for every
# variable; this suite proves the mechanism end to end for one.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../../framework.sh"

init_test_framework

# This suite builds and runs containers (#831).
require_docker

export BUILD_CONTEXT="$CONTAINERS_DIR"

test_suite "Dev-tool version build-arg override"

IMAGE="test-devtool-version-override-$$"
# Older than the script default (0.3.9), so a dropped arg can't pass.
RUMDL_PIN="0.3.4"
DPRINT_DEFAULT="$(command grep -E '^DPRINT_VERSION="\$\{DPRINT_VERSION:-' \
    "$CONTAINERS_DIR/lib/features/dev-tools.sh" | command sed -E 's/.*:-([^}]*)\}.*/\1/')"
RUMDL_DEFAULT="$(command grep -E '^RUMDL_VERSION="\$\{RUMDL_VERSION:-' \
    "$CONTAINERS_DIR/lib/features/dev-tools.sh" | command sed -E 's/.*:-([^}]*)\}.*/\1/')"

test_pin_differs_from_default() {
    assert_not_empty "$RUMDL_DEFAULT" "parsed the rumdl script default"
    assert_not_equals "$RUMDL_DEFAULT" "$RUMDL_PIN" \
        "the pin must differ from the default, or the override test proves nothing"
}

test_build_with_override() {
    assert_build_succeeds "Dockerfile" \
        --build-arg PROJECT_PATH=. \
        --build-arg PROJECT_NAME=test-devtool-pin \
        --build-arg INCLUDE_DEV_TOOLS=true \
        --build-arg SKIP_LSP_INSTALL=true \
        --build-arg RUMDL_VERSION="$RUMDL_PIN" \
        -t "$IMAGE"
}

test_overridden_tool_is_pinned() {
    # Anchor the match at end of line: "0.3.4" must not match "0.3.45".
    assert_command_in_container "$IMAGE" \
        "rumdl --version | command grep -E '(^| |v)${RUMDL_PIN//./\\.}\$'" "" \
        "rumdl reports the overridden version $RUMDL_PIN"
}

test_unset_tool_keeps_default() {
    # Register for cleanup only in the LAST test, and FIRST thing in it:
    # teardown runs after every test and removes TEST_IMAGES, so registering at
    # build time would delete the image before the assertions could run, and
    # registering after an assertion would leak the image when it fails.
    TEST_IMAGES+=("$IMAGE")
    assert_not_empty "$DPRINT_DEFAULT" "parsed the dprint script default"
    assert_command_in_container "$IMAGE" \
        "dprint --version | command grep -E '(^| |v)${DPRINT_DEFAULT//./\\.}\$'" "" \
        "dprint (no override) reports the script default $DPRINT_DEFAULT"
}

run_test test_pin_differs_from_default "Pin differs from the script default"
run_test test_build_with_override "Image builds with RUMDL_VERSION=$RUMDL_PIN"
run_test test_overridden_tool_is_pinned "Overridden tool reports the pinned version"
run_test test_unset_tool_keeps_default "Non-overridden tool keeps the script default"

generate_report
