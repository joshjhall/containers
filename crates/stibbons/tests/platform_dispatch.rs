//! Host dispatch in `run_platform_live`: `--ci github` must drive both the
//! REST API and the label backend through `gh`, and `--ci gitlab` through
//! `glab`, never a mix.
//!
//! One logging stub is installed as both `gh` and `glab` on `PATH`, so a
//! miswired backend still runs (against the other host's CLI) and only the
//! log tells the two apart. The stub answers `label list` and the list reads
//! with nothing, the repository/project read with a bare default branch, and
//! anything else with the host's 404 — enough for a dry run.

#![cfg(unix)]

mod common;

use std::fs;
use std::os::unix::fs::PermissionsExt;

use tempfile::TempDir;

const STUB: &str = r#"#!/bin/sh
prog=${0##*/}
printf '%s %s\n' "$prog" "$*" >> "$STUB_LOG"
if [ "$1" = label ] && [ "$2" = list ]; then
  echo '[]'
  exit 0
fi
case "$4" in
  'repos/{owner}/{repo}'|'projects/:id') echo '{"default_branch": "main"}'; exit 0 ;;
  *rulesets\?per_page=100|*approval_rules) echo '[]'; exit 0 ;;
esac
if [ "$prog" = gh ]; then echo 'gh: Not Found (HTTP 404)' >&2; else echo 'glab: 404 Not Found' >&2; fi
exit 1
"#;

/// Runs a dry-run `setup platform --ci <ci>` against the stub; returns the log.
fn dry_run_log(ci: &str) -> String {
    let tmp = TempDir::new().unwrap();
    let root = tmp.path().join("repo");
    let bin = tmp.path().join("bin");
    fs::create_dir_all(&root).unwrap();
    fs::create_dir_all(&bin).unwrap();
    for name in ["gh", "glab"] {
        let stub = bin.join(name);
        fs::write(&stub, STUB).unwrap();
        fs::set_permissions(&stub, fs::Permissions::from_mode(0o755)).unwrap();
    }
    let log = tmp.path().join("log");
    fs::write(&log, "").unwrap();

    let out = common::hermetic_stibbons(&root)
        .args(["setup", "platform", "--ci", ci])
        .env("PATH", format!("{}:/usr/bin:/bin", bin.display()))
        .env("STUB_LOG", &log)
        .env_remove("BASH_ENV")
        .output()
        .unwrap();
    assert_eq!(
        out.status.code(),
        Some(0),
        "--ci {ci}\nstdout: {}\nstderr: {}",
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );
    fs::read_to_string(&log).unwrap()
}

fn assert_dispatched_to(ci: &str, prog: &str) {
    let log = dry_run_log(ci);
    let calls: Vec<&str> = log.lines().collect();
    assert!(
        calls.iter().any(|c| c.starts_with(&format!("{prog} label list"))),
        "--ci {ci}: the label backend must be `{prog}`:\n{log}"
    );
    assert!(
        calls.iter().any(|c| c.starts_with(&format!("{prog} api "))),
        "--ci {ci}: the API must be `{prog} api`:\n{log}"
    );
    let foreign: Vec<&&str> =
        calls.iter().filter(|c| !c.starts_with(&format!("{prog} "))).collect();
    assert!(foreign.is_empty(), "--ci {ci}: only `{prog}` may run, got {foreign:?}");
}

#[test]
fn github_dispatches_api_and_labels_to_gh() {
    assert_dispatched_to("github", "gh");
}

#[test]
fn gitlab_dispatches_api_and_labels_to_glab() {
    assert_dispatched_to("gitlab", "glab");
}
