#!/usr/bin/env bash
# Runs the template section of lib/features/ruby-dev.sh outside a build.
#
# Usage: source this file, then call the functions below. Needs PROJECT_ROOT.

# Print the Ruby version ruby.sh installs when RUBY_VERSION is unset.
default_ruby_version() {
    command sed -n 's/^RUBY_VERSION="${RUBY_VERSION:-\([0-9.]*\)}"$/\1/p' \
        "$PROJECT_ROOT/lib/features/ruby.sh"
}

# Render the templates as a build with the given Ruby installed would.
#
# Args:
#   $1: version the stub ruby reports; "fail" makes the stub exit 1
#   $2: existing directory to work in; templates land in $2/templates
#   $3: directory to use as lib/features (default: the checkout's)
#
# Returns: the section's exit status
render_ruby_dev_templates() {
    local version="$1" work_dir="$2" features_dir="${3:-$PROJECT_ROOT/lib/features}"

    if [ "$version" = "fail" ]; then
        printf '#!/bin/sh\nexit 1\n' >"$work_dir/ruby"
    else
        printf '#!/bin/sh\nprintf %%s "%s"\n' "$version" >"$work_dir/ruby"
    fi
    command chmod +x "$work_dir/ruby"

    {
        command cat <<'STUBS'
set -euo pipefail
log_message() { :; }
log_warning() { echo "WARNING: $*" >&2; }
log_error() { echo "ERROR: $*"; }
log_command() { shift; "$@"; }
STUBS
        # The feature's own code, with its absolute paths pointed at the
        # checkout and work_dir.
        command sed -n '/^# Create helpful development templates$/,/^# Container Startup Scripts$/p' \
            "$PROJECT_ROOT/lib/features/ruby-dev.sh" |
            command sed \
                -e "s|/tmp/build-scripts/features/|$features_dir/|g" \
                -e "s|/etc/ruby-dev-templates|$work_dir/templates|g" \
                -e "s|/usr/local/bin/ruby|$work_dir/ruby|g"
    } >"$work_dir/section.sh"

    env -u BASH_ENV bash "$work_dir/section.sh" >"$work_dir/output" 2>&1
}

# Print the TargetRubyVersion value from a rendered .rubocop.yml.
rubocop_target_version() {
    command sed -n 's/^  TargetRubyVersion: //p' "$1"
}
