#!/bin/bash
# Git automation functions for release.sh
#
# Description:
#   Handles git commit, tag and push
#   during the automated release process.
#
# Expected variables from parent script:
#   AUTO_COMMIT, AUTO_TAG, AUTO_PUSH, AUTO_GITHUB_RELEASE
#   NEW_VERSION, NON_INTERACTIVE
#   RED, GREEN, BLUE, YELLOW, NC
#
# Usage:
#   source "${BIN_DIR}/lib/release/git-automation.sh"
#   perform_git_automation "$NEW_VERSION"

perform_git_automation() {
    local new_version="$1"

    # Check if we're in a git repository
    # -e, not -d: in a linked worktree .git is a file, not a directory.
    if [ ! -e .git ]; then
        echo -e "${YELLOW}Not a git repository - manual commit required${NC}"
        return 0
    fi

    # Check for uncommitted changes
    if ! git diff --quiet || ! git diff --cached --quiet; then
        echo -e "${YELLOW}Note: You have uncommitted changes${NC}"
        echo ""
    fi

    # Auto-commit if requested
    if [ "$AUTO_COMMIT" = "true" ]; then
        echo ""
        echo -e "${BLUE}Auto-committing changes...${NC}"
        git add -A
        git commit -m "chore(release): Release version $new_version"
        echo -e "${GREEN}✓${NC} Changes committed"
    fi

    # Reorder: push first, then tag (prevents tagging commits that fail validation)
    if [ "$AUTO_PUSH" = "true" ]; then
        echo ""
        echo -e "${BLUE}Pushing changes to remote...${NC}"

        # Get current branch
        local current_branch
        current_branch=$(git rev-parse --abbrev-ref HEAD)

        # Push branch first (this runs pre-push validation hook)
        if ! git push origin "$current_branch"; then
            echo -e "${RED}✗ Failed to push branch${NC}"
            echo "Pre-push validation failed. Fix the issues and try again."
            exit 1
        fi
        echo -e "${GREEN}✓${NC} Pushed branch: $current_branch"

        # Only create and push tag if branch push succeeded
        if [ "$AUTO_TAG" = "true" ]; then
            echo ""
            echo -e "${BLUE}Creating git tag v$new_version...${NC}"
            git tag -a "v$new_version" -m "Release version $new_version"
            echo -e "${GREEN}✓${NC} Tag created"

            if ! git push origin "v$new_version"; then
                echo -e "${RED}✗ Failed to push tag${NC}"
                exit 1
            fi
            echo -e "${GREEN}✓${NC} Pushed tag: v$new_version"
        fi
    else
        # Not auto-pushing - create tag locally if requested
        if [ "$AUTO_TAG" = "true" ]; then
            echo ""
            echo -e "${BLUE}Creating git tag v$new_version...${NC}"
            git tag -a "v$new_version" -m "Release version $new_version"
            echo -e "${GREEN}✓${NC} Tag created"
        fi
    fi

    # Never create the release here: published releases can't be changed, so one
    # made before CI finishes would stay empty and skip its tests (#2076).
    if [ "$AUTO_GITHUB_RELEASE" = "true" ]; then
        echo ""
        echo "CI publishes the GitHub release once the v$new_version tag's tests and builds pass."
    fi

    # Show next steps if not fully automated
    if [ "$AUTO_COMMIT" = "false" ] || [ "$AUTO_TAG" = "false" ] || [ "$AUTO_PUSH" = "false" ]; then
        echo ""
        echo "To complete the release, run:"
        if [ "$AUTO_COMMIT" = "false" ]; then
            echo -e "  ${BLUE}git add -A${NC}"
            echo -e "  ${BLUE}git commit -m \"chore(release): Release version $new_version\"${NC}"
        fi
        if [ "$AUTO_TAG" = "false" ]; then
            echo -e "  ${BLUE}git tag -a v$new_version -m \"Release version $new_version\"${NC}"
        fi
        if [ "$AUTO_PUSH" = "false" ]; then
            local current_branch
            current_branch=$(git rev-parse --abbrev-ref HEAD)
            echo -e "  ${BLUE}git push origin $current_branch${NC}"
            echo -e "  ${BLUE}git push origin v$new_version${NC}"
        fi
        if [ "$AUTO_GITHUB_RELEASE" = "false" ]; then
            echo ""
            echo "Or use automation flags:"
            echo -e "  ${BLUE}$0 --full-auto $*${NC}  # Fully automated release"
        fi
        echo ""
        echo "The tag push will trigger GitHub Actions to:"
        echo "  - Build all container variants"
        echo "  - Push images to ghcr.io/joshjhall/containers"
        echo "  - Publish the GitHub release"
    fi
}
