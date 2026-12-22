#!/bin/bash
# Ruby Development Tools - Testing, debugging, and code quality tools
#
# Description:
#   Installs comprehensive Ruby development tools for testing, debugging,
#   code quality, and documentation. All tools are installed as gems.
#
# Features:
#   - Testing: rspec, minitest, test-unit, cucumber, capybara, simplecov
#   - Debugging: pry, pry-byebug, pry-rescue, pry-doc, byebug, better_errors, binding_of_caller
#   - Code Quality: rubocop, rubocop-rspec, rubocop-rails, rubocop-performance, reek, brakeman
#   - Documentation: yard, yard-junk, rdoc
#   - Utilities: bundler-audit, license_finder, solargraph (LSP), prettier_print
#   - Rails tools: rails, spring, spring-commands-rspec, guard, guard-rspec
#   - Performance: benchmark-ips, stackprof, memory_profiler
#
# Requirements:
#   - Ruby must be installed (via INCLUDE_RUBY=true)
#
set -euo pipefail

# Default SKIP_LSP_INSTALL if not passed from Dockerfile ARG
SKIP_LSP_INSTALL="${SKIP_LSP_INSTALL:-false}"

# Source standard feature header for user handling
source /tmp/build-scripts/base/feature-header.sh

# Source apt utilities for reliable package installation
source /tmp/build-scripts/base/apt-utils.sh

# Source path utilities for secure PATH management
source /tmp/build-scripts/base/path-utils.sh

# Start logging
log_feature_start "Ruby Development Tools"

# ============================================================================
# Prerequisites Check
# ============================================================================
require_feature_binary "/usr/local/bin/ruby" "INCLUDE_RUBY"
require_feature_binary "/usr/local/bin/gem" "INCLUDE_RUBY"

# ============================================================================
# System Dependencies
# ============================================================================
# Update package lists with retry logic
apt_update

log_message "Installing system dependencies for Ruby dev tools"
apt_install \
    libxml2-dev \
    libxslt1-dev \
    libcurl4-openssl-dev \
    libpq-dev \
    libmariadb-dev \
    libsqlite3-dev \
    nodejs # Some tools need a JS runtime

# ============================================================================
# Ruby Development Tools Installation
# ============================================================================
log_message "Installing Ruby development tools via gem..."

# Set gem paths
export GEM_HOME="/cache/ruby/gems"
export GEM_PATH="/cache/ruby/gems"
export PATH="${GEM_HOME}/bin:$PATH"

# Helper function to install gems as user
gem_install_as_user() {
    local gems="$*"
    su - "${USERNAME}" -c "export GEM_HOME='${GEM_HOME}' GEM_PATH='${GEM_PATH}' && /usr/local/bin/gem install ${gems}"
}

# Testing frameworks
log_command "Installing testing frameworks" \
    gem_install_as_user rspec minitest capybara simplecov test-unit cucumber

# Debugging tools
log_command "Installing debugging tools" \
    gem_install_as_user pry pry-byebug pry-rescue pry-doc byebug better_errors binding_of_caller

# Code quality and linting
log_command "Installing code quality tools" \
    gem_install_as_user rubocop rubocop-rspec rubocop-rails rubocop-performance reek brakeman

# Documentation tools
log_command "Installing documentation tools" \
    gem_install_as_user yard yard-junk rdoc

# Development utilities
if [ "${SKIP_LSP_INSTALL}" != "true" ]; then
    log_command "Installing development utilities" \
        gem_install_as_user bundler-audit license_finder solargraph prettier_print
else
    log_message "Skipping solargraph (SKIP_LSP_INSTALL=true)"
    log_command "Installing development utilities (without LSP)" \
        gem_install_as_user bundler-audit license_finder prettier_print
fi

# Rails and web development (optional but common)
log_command "Installing Rails development tools" \
    gem_install_as_user rails spring spring-commands-rspec guard guard-rspec

# Performance tools
log_command "Installing performance tools" \
    gem_install_as_user benchmark-ips stackprof memory_profiler

# ============================================================================
# Create symlinks for Ruby dev tools
# ============================================================================
log_message "Creating symlinks for Ruby dev tools..."

# Common Ruby dev commands that should be in PATH
for cmd in rspec rubocop reek brakeman yard pry rails spring guard solargraph; do
    if [ -f "${GEM_HOME}/bin/${cmd}" ]; then
        create_symlink "${GEM_HOME}/bin/${cmd}" "/usr/local/bin/${cmd}" "${cmd} Ruby tool"
    fi
done

# ============================================================================
# Configure system-wide environment
# ============================================================================
echo "=== Configuring system-wide Ruby dev environment ==="

# Ensure /etc/bashrc.d exists
log_command "Creating bashrc.d directory" \
    mkdir -p /etc/bashrc.d

# Create Ruby dev tools configuration (content in lib/bashrc/ruby-dev.sh)
write_bashrc_content /etc/bashrc.d/45-ruby-dev.sh "Ruby development tools configuration" \
    </tmp/build-scripts/features/lib/bashrc/ruby-dev.sh

log_command "Setting Ruby dev bashrc script permissions" \
    chmod +x /etc/bashrc.d/45-ruby-dev.sh

# ============================================================================
# Create helpful development templates
# ============================================================================
echo "=== Creating Ruby development templates ==="

# Create directory for templates
log_command "Creating Ruby templates directory" \
    mkdir -p /etc/ruby-dev-templates

# Template loader function for build-time config generation
load_ruby_config_template() {
    local template_path="$1"
    local template_file="/tmp/build-scripts/features/templates/ruby/${template_path}"

    if [ ! -f "$template_file" ]; then
        log_error "Template not found: $template_file"
        return 1
    fi

    command cat "$template_file"
}

# Print the installed Ruby's MAJOR.MINOR (e.g., 4.0). Asks the binary rather than
# RUBY_VERSION: ruby.sh owns that default, and a copy here could drift from it.
ruby_target_version() {
    local full_version
    full_version=$(/usr/local/bin/ruby -e 'print RUBY_VERSION') || {
        log_error "Could not run ruby to determine its version" >&2
        return 1
    }

    if ! [[ "$full_version" =~ ^([0-9]+\.[0-9]+)\.[0-9]+$ ]]; then
        log_error "Unexpected Ruby version: '$full_version'" >&2
        return 1
    fi

    printf '%s\n' "${BASH_REMATCH[1]}"
}

# RSpec configuration from template
log_message "Creating .rspec from template"
load_ruby_config_template "config/rspec.tmpl" >/etc/ruby-dev-templates/.rspec ||
    log_warning "Template missing: rspec.tmpl"

# Rubocop configuration from template
# A failed version lookup aborts the build here (set -e).
RUBY_TARGET_VERSION=$(ruby_target_version)
log_message "Creating .rubocop.yml from template (Ruby ${RUBY_TARGET_VERSION})"
load_ruby_config_template "config/rubocop.yml.tmpl" |
    command sed "s/__RUBY_TARGET_VERSION__/${RUBY_TARGET_VERSION}/g" >/etc/ruby-dev-templates/.rubocop.yml ||
    log_warning "Template missing: rubocop.yml.tmpl"

# ============================================================================
# Container Startup Scripts
# ============================================================================
echo "=== Creating ruby-dev startup script ==="

log_command "Creating startup directory" \
    mkdir -p /etc/container/first-startup

command cat >/etc/container/first-startup/20-ruby-dev-setup.sh <<'EOF'
#!/bin/bash
# Ruby development tools configuration
if command -v ruby &> /dev/null; then
    echo "=== Ruby Development Tools ==="

    # Check for Ruby project indicators
    if [ -f ${WORKING_DIR}/Gemfile ] || [ -f ${WORKING_DIR}/*.gemspec ] || [ -f ${WORKING_DIR}/Rakefile ]; then
        echo "Ruby project detected!"

        # Copy templates if files don't exist
        if [ ! -f ${WORKING_DIR}/.rspec ] && command -v rspec &> /dev/null; then
            command cp /etc/ruby-dev-templates/.rspec ${WORKING_DIR}/
            echo "Created .rspec configuration"
        fi

        if [ ! -f ${WORKING_DIR}/.rubocop.yml ] && command -v rubocop &> /dev/null; then
            command cp /etc/ruby-dev-templates/.rubocop.yml ${WORKING_DIR}/
            echo "Created .rubocop.yml configuration"
        fi

        # Run bundle audit if Gemfile.lock exists
        if [ -f ${WORKING_DIR}/Gemfile.lock ] && command -v bundle-audit &> /dev/null; then
            echo "Running security audit..."
            bundle-audit check --update || echo "Security audit completed with warnings"
        fi
    fi

    # Show available tools
    echo ""
    echo "Ruby dev tools available:"
    echo "  Testing: rspec, minitest, cucumber"
    echo "  Debugging: pry, byebug"
    echo "  Linting: rubocop, reek, brakeman"
    echo "  Documentation: yard, rdoc"
    echo "  Rails: rails, spring"
    echo ""
    echo "Common commands:"
    echo "  be        - bundle exec"
    echo "  ber       - bundle exec rspec"
    echo "  beru      - bundle exec rubocop"
    echo "  rubocop-fix - Auto-fix rubocop issues"
fi
EOF

log_command "Setting startup script permissions" \
    chmod +x /etc/container/first-startup/20-ruby-dev-setup.sh

# ============================================================================
# Final verification
# ============================================================================
log_message "Verifying Ruby development tools installation..."

# Check key tools
log_command "Checking rspec version" \
    /usr/local/bin/rspec --version 2>/dev/null || log_warning "rspec installation failed"

log_command "Checking rubocop version" \
    /usr/local/bin/rubocop --version 2>/dev/null || log_warning "rubocop installation failed"

log_command "Checking pry version" \
    /usr/local/bin/pry --version 2>/dev/null || log_warning "pry installation failed"

log_command "Checking yard version" \
    /usr/local/bin/yard --version 2>/dev/null || log_warning "yard installation failed"

# ============================================================================
# Final ownership fix
# ============================================================================
log_message "Ensuring correct ownership of Ruby directories..."
log_command "Final ownership fix for Ruby cache directories" \
    chown -R "${USER_UID}":"${USER_GID}" "${GEM_HOME}" "${BUNDLE_PATH:-/cache/ruby/bundle}" || true

# ============================================================================
# Verification script
# ============================================================================
# Installs the `test-ruby-dev` command the summary below tells users to run (#1001).
# SKIP_LSP_INSTALL is a build arg the runtime never sees, so bake the LSP
# decision into the installed copy.
if [ "${SKIP_LSP_INSTALL}" = "true" ]; then
    TEST_RUBY_DEV_CHECK_LSP=false
else
    TEST_RUBY_DEV_CHECK_LSP=true
fi
install_feature_test_script /tmp/build-scripts/features/lib/ruby/test-ruby-dev.sh \
    test-ruby-dev "${TEST_RUBY_DEV_CHECK_LSP}"

# Log feature summary
# Export directory paths for feature summary (also defined in parent ruby.sh)
export GEM_HOME="/cache/ruby/gems"

log_feature_summary \
    --feature "Ruby Development Tools" \
    --tools "rubocop,pry,yard,reek,brakeman,solargraph,bundler-audit" \
    --paths "${GEM_HOME},${BUNDLE_PATH:-/cache/ruby/bundle}" \
    --env "GEM_HOME,BUNDLE_PATH" \
    --commands "rubocop,pry,yard,reek,brakeman,solargraph,bundle-audit,ruby-lint-all,ruby-security-check" \
    --next-steps "Run 'test-ruby-dev' to check installed tools. Use 'rubocop' for linting, 'pry' for debugging, 'yard doc' for documentation, 'brakeman' for Rails security."

# End logging
log_feature_end

log_feature_instructions "test-ruby-dev" "ruby-development-tools"
