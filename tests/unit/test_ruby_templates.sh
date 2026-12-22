#!/usr/bin/env bash
# Unit tests for Ruby template system
#
# This test validates that:
# 1. All Ruby template files exist and are valid
# 2. The load_ruby_config_template function works correctly
# 3. Template content is properly loaded

set -euo pipefail

# Source test framework
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../framework.sh"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/../framework/helpers/ruby-dev-templates.sh"

# Initialize test framework
init_test_framework

# Test suite
test_suite "Ruby Template System Tests"

# Setup
TEMPLATE_DIR="$PROJECT_ROOT/lib/features/templates/ruby"
RUBY_DEV_SH="$PROJECT_ROOT/lib/features/ruby-dev.sh"

# Test: Template files exist
test_template_files_exist() {
    assert_file_exists "$TEMPLATE_DIR/config/rspec.tmpl"
    assert_file_exists "$TEMPLATE_DIR/config/rubocop.yml.tmpl"
}

# Test: RSpec template content
test_rspec_template_content() {
    assert_file_contains "$TEMPLATE_DIR/config/rspec.tmpl" "--require spec_helper" "RSpec has spec_helper"
    assert_file_contains "$TEMPLATE_DIR/config/rspec.tmpl" "--format documentation" "RSpec has documentation format"
}

# Test: Rubocop template content
test_rubocop_template_content() {
    assert_file_contains "$TEMPLATE_DIR/config/rubocop.yml.tmpl" "AllCops:" "Rubocop has AllCops"
    assert_file_contains "$TEMPLATE_DIR/config/rubocop.yml.tmpl" "TargetRubyVersion" "Rubocop has target version"
}

# Test: load_ruby_config_template function exists
test_load_function_exists() {
    assert_file_exists "$RUBY_DEV_SH"
    assert_file_contains "$RUBY_DEV_SH" "load_ruby_config_template()" "load_ruby_config_template function is defined"
    assert_file_contains "$RUBY_DEV_SH" "templates/ruby/" "Function references Ruby templates directory"
}

# Test: Config templates use loader
test_config_templates_use_loader() {
    assert_file_contains "$RUBY_DEV_SH" "load_ruby_config_template.*rspec.tmpl" "Uses RSpec template"
    assert_file_contains "$RUBY_DEV_SH" "load_ruby_config_template.*rubocop.yml.tmpl" "Uses Rubocop template"
}

# Test: RSpec config template loading
test_rspec_config_loading() {
    local tff_temp_dir
    tff_temp_dir=$(mktemp -d)

    if cp "$TEMPLATE_DIR/config/rspec.tmpl" "$tff_temp_dir/.rspec"; then
        if command grep -q -- "--require spec_helper" "$tff_temp_dir/.rspec" && command grep -q -- "--color" "$tff_temp_dir/.rspec"; then
            assert_true true "RSpec config template loads correctly"
        else
            assert_true false "RSpec config template content invalid"
        fi
    else
        assert_true false "RSpec config template loading failed"
    fi

    command rm -rf "$tff_temp_dir"
}

# Test: Rubocop target follows the installed Ruby
test_rubocop_target_rendering() {
    local work_dir version config default_version
    default_version=$(default_ruby_version)
    assert_not_empty "$default_version" "Found the default version in ruby.sh"

    for version in "$default_version" 3.4.7; do
        work_dir=$(mktemp -d)
        config="$work_dir/templates/.rubocop.yml"
        if render_ruby_dev_templates "$version" "$work_dir"; then
            assert_equals "${version%.*}" "$(rubocop_target_version "$config")" \
                "Ruby $version renders its MAJOR.MINOR"
            assert_file_contains "$config" "Metrics/MethodLength" "Ruby $version renders the whole template"
            assert_file_not_contains "$config" "__" "Ruby $version leaves no placeholder"
        else
            fail_test "Rendering failed for Ruby $version: $(command cat "$work_dir/output")"
        fi
        command rm -rf "$work_dir"
    done
}

# Test: an unusable Ruby version stops the build before a config is written
test_rubocop_target_rejects_bad_version() {
    local work_dir version rc
    for version in "" "4" "abc" "fail"; do
        work_dir=$(mktemp -d)
        rc=0
        render_ruby_dev_templates "$version" "$work_dir" || rc=$?
        assert_equals "1" "$rc" "Ruby version '$version' aborts"
        assert_file_contains "$work_dir/output" "ERROR: " "Ruby version '$version' reports an error"
        assert_file_not_exists "$work_dir/templates/.rubocop.yml" "Ruby version '$version' writes no config"
        command rm -rf "$work_dir"
    done
}

# Test: a missing template warns, and does not abort the build
test_missing_rubocop_template_warns() {
    local work_dir rc=0
    work_dir=$(mktemp -d)
    render_ruby_dev_templates 4.0.10 "$work_dir" "$work_dir/no-features" || rc=$?
    assert_equals "0" "$rc" "A missing template does not abort"
    assert_file_contains "$work_dir/output" "WARNING: Template missing: rubocop.yml.tmpl" \
        "A missing Rubocop template is reported"
    command rm -rf "$work_dir"
}

# Test: bin/ executables are linted, except Bundler's generated bin/bundle
test_rubocop_lints_bin() {
    local bin_excludes
    bin_excludes=$(command grep -E '^ +- .*bin/' "$TEMPLATE_DIR/config/rubocop.yml.tmpl" | command tr -d ' ')
    assert_equals "-'bin/bundle'" "$bin_excludes" "Only bin/bundle is excluded from bin/"
}

# Run all tests
run_test test_template_files_exist "Template files exist"
run_test test_rspec_template_content "RSpec template has correct content"
run_test test_rubocop_template_content "Rubocop template has correct content"
run_test test_load_function_exists "load_ruby_config_template function exists"
run_test test_config_templates_use_loader "Config templates use loader"
run_test test_rspec_config_loading "RSpec config template loads correctly"
run_test test_rubocop_target_rendering "Rubocop target follows the installed Ruby"
run_test test_rubocop_target_rejects_bad_version "Unusable Ruby version aborts rendering"
run_test test_missing_rubocop_template_warns "Missing Rubocop template warns"
run_test test_rubocop_lints_bin "Rubocop lints bin/ executables"

# Generate test report
generate_report
