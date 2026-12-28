//! End-to-end CLI tests for `luggage --language`, against the ruby and rubocop
//! entries in `testdata/fixtures-catalog` (see `cli.rs` for why that catalog).

use std::process::Output;

use tempfile::tempdir;

mod common;
use common::{assert_exit, run};

/// Resolve rubocop for debian/amd64 with `args` appended.
fn resolve_rubocop(args: &[&str]) -> Output {
    let mut all = vec!["resolve", "rubocop", "--os", "debian", "--os-version", "13"];
    all.extend(["--arch", "amd64"]);
    all.extend(args);
    run(&all)
}

#[test]
fn resolve_for_a_language_prints_the_pick_and_its_config_value() {
    let out = resolve_rubocop(&["--language", "ruby@2.6.10"]);
    assert_exit(&out, 0);
    let text = String::from_utf8(out.stdout).unwrap();
    assert!(text.starts_with("rubocop@1.50.2 "), "{text}");
    assert!(text.contains("\n  language: ruby@2.6.10\n"), "{text}");
    assert!(text.contains("\n  config: .rubocop.yml AllCops.TargetRubyVersion = 2.6\n"), "{text}");

    let out = resolve_rubocop(&["--language", "ruby@4.0.10", "--json"]);
    assert_exit(&out, 0);
    let json: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(json["version"], "1.93.0");
    assert_eq!(json["language"]["config"]["value"], "4.0");
}

#[test]
fn resolve_without_a_language_reports_none() {
    let out = resolve_rubocop(&["--json"]);
    assert_exit(&out, 0);
    let json: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(json["version"], "1.93.0");
    assert!(json.get("language").is_none(), "{json}");
}

#[test]
fn resolve_for_an_incompatible_or_malformed_language_exits_one() {
    for (language, needle) in [
        ("ruby@2.0.0", "compatible with ruby 2.0.0"),
        ("ruby", "<language>@<version>"),
        ("ruby@", "<language>@<version>"),
        ("ruby@3", "`<major>.<minor>`"),
        ("ruby@4-preview1", "`<major>.<minor>`"),
        ("@4.0.10", "<language>@<version>"),
    ] {
        let out = resolve_rubocop(&["--language", language]);
        assert_exit(&out, 1);
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert!(stderr.contains(needle), "{language}: {stderr}");
    }
}

/// `install` picks by language too, including through the `tool@version`
/// path, which copies the shared flags one by one.
#[test]
fn install_dry_run_picks_by_language() {
    let logs = tempdir().unwrap();
    let logs = logs.path().to_str().unwrap();
    let plan = |tool: &str| {
        let mut args = vec!["install", tool, "--language", "ruby@2.6.10", "--dry-run", "--force"];
        args.extend(["--os", "debian", "--arch", "amd64", "--log-dir", logs]);
        run(&args)
    };
    let out = plan("rubocop");
    assert_exit(&out, 0);
    let json: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(json["version"], "1.50.2");
    assert_eq!(json["system_packages"], serde_json::json!(["bash"]));

    let out = plan("rubocop@1.93.0");
    assert_exit(&out, 1);
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(stderr.contains("compatible with ruby 2.6.10"), "{stderr}");
}
