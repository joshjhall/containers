//! Integration tests for `stibbons setup platform`, against a stub `gh`.
//!
//! The stub (a POSIX shell script first on `PATH`) logs every invocation,
//! answers `gh api -X GET <path>` from `<fixtures>/<path with non-alphanumerics
//! as _>.json` (404 when absent), answers `gh label list` from
//! `labels.json`, and accepts writes — or fails them with HTTP 403 when
//! `<fixtures>/fail_writes` exists. No network, no real host.

#![cfg(unix)]

use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::process::{Command, Output};

use serde_json::{Value, json};
use tempfile::TempDir;

const STUB: &str = r#"#!/bin/sh
printf '%s\n' "$*" >> "$STUB_LOG"
if [ -e "$STUB_FIX/unauth" ]; then
  echo 'To get started with GitHub CLI, please run:  gh auth login' >&2
  exit 4
fi
if [ "$1" = label ] && [ "$2" = list ]; then
  cat "$STUB_FIX/labels.json"
  exit 0
fi
if [ "$1" = label ]; then
  exit 0
fi
if [ "$1" = api ] && [ "$3" = GET ]; then
  key=$(printf '%s' "$4" | tr -c 'A-Za-z0-9' '_')
  if [ -e "$STUB_FIX/$key.json" ]; then
    cat "$STUB_FIX/$key.json"
    exit 0
  fi
  echo 'gh: Not Found (HTTP 404)' >&2
  exit 1
fi
if [ -e "$STUB_FIX/fail_writes" ]; then
  echo 'gh: Resource not accessible by personal access token (HTTP 403)' >&2
  exit 1
fi
cat > /dev/null
echo '{}'
"#;

struct Host {
    _tmp: TempDir,
    root: PathBuf,
    bin: PathBuf,
    fix: PathBuf,
    log: PathBuf,
}

impl Host {
    fn new() -> Self {
        let tmp = TempDir::new().unwrap();
        let root = tmp.path().join("repo");
        let bin = tmp.path().join("bin");
        let fix = tmp.path().join("fix");
        for d in [&root, &bin, &fix] {
            fs::create_dir_all(d).unwrap();
        }
        let gh = bin.join("gh");
        fs::write(&gh, STUB).unwrap();
        fs::set_permissions(&gh, fs::Permissions::from_mode(0o755)).unwrap();
        let log = tmp.path().join("log");
        fs::write(&log, "").unwrap();
        let host = Self { _tmp: tmp, root, bin, fix, log };
        host.fixture("labels", &json!([]));
        host
    }

    fn fixture(&self, path: &str, v: &Value) {
        let key: String =
            path.chars().map(|c| if c.is_ascii_alphanumeric() { c } else { '_' }).collect();
        fs::write(self.fix.join(format!("{key}.json")), v.to_string()).unwrap();
    }

    fn flag(&self, name: &str) {
        fs::write(self.fix.join(name), "").unwrap();
    }

    fn run(&self, args: &[&str]) -> Output {
        self.run_with_path(args, &format!("{}:/usr/bin:/bin", self.bin.display()))
    }

    fn run_with_path(&self, args: &[&str], path: &str) -> Output {
        let mut cmd = Command::new(env!("CARGO_BIN_EXE_stibbons"));
        cmd.current_dir(&self.root).args(args).env("PATH", path);
        cmd.env("STUB_FIX", &self.fix).env("STUB_LOG", &self.log).env_remove("BASH_ENV");
        for var in ["GIT_DIR", "GIT_INDEX_FILE", "GIT_WORK_TREE", "GIT_COMMON_DIR"] {
            cmd.env_remove(var);
        }
        cmd.output().unwrap()
    }

    fn git(&self, args: &[&str]) {
        let mut cmd = Command::new("git");
        cmd.args(args).current_dir(&self.root);
        for var in ["GIT_DIR", "GIT_INDEX_FILE", "GIT_WORK_TREE", "GIT_COMMON_DIR"] {
            cmd.env_remove(var);
        }
        assert!(cmd.status().unwrap().success(), "git {args:?}");
    }

    fn log(&self) -> String {
        fs::read_to_string(&self.log).unwrap()
    }

    fn writes(&self) -> Vec<String> {
        self.log()
            .lines()
            .filter(|l| {
                l.starts_with("label create")
                    || l.starts_with("label edit")
                    || (l.starts_with("api -X ") && !l.starts_with("api -X GET"))
            })
            .map(str::to_string)
            .collect()
    }
}

fn text(b: &[u8]) -> String {
    String::from_utf8_lossy(b).into_owned()
}

/// A repository whose merge settings drift, with no ruleset and no labels.
fn drifted() -> Host {
    let h = Host::new();
    h.fixture(
        "repos/{owner}/{repo}",
        &json!({"allow_squash_merge": true, "allow_merge_commit": true, "allow_rebase_merge": false,
                "squash_merge_commit_title": "PR_TITLE", "squash_merge_commit_message": "PR_BODY",
                "delete_branch_on_merge": true}),
    );
    h.fixture("repos/{owner}/{repo}/rulesets?per_page=100", &json!([]));
    h
}

/// The spec's label vocabulary, as `gh label list` JSON.
fn spec_labels() -> Value {
    let text = std::str::from_utf8(repo_baseline::platform::get("labels.yml").unwrap()).unwrap();
    let doc: Value = serde_saphyr::from_str(text).unwrap();
    doc["labels"].clone()
}

/// A repository that matches the spec, with a per-repo review count of 2.
fn matching() -> Host {
    let h = drifted();
    h.fixture(
        "repos/{owner}/{repo}",
        &json!({"allow_squash_merge": true, "allow_merge_commit": false, "allow_rebase_merge": false,
                "squash_merge_commit_title": "PR_TITLE", "squash_merge_commit_message": "PR_BODY",
                "delete_branch_on_merge": true}),
    );
    h.fixture(
        "repos/{owner}/{repo}/rulesets?per_page=100",
        &json!([{"id": 42, "name": "default-branch", "source_type": "Repository"}]),
    );
    h.fixture(
        "repos/{owner}/{repo}/rulesets/42",
        &json!({
            "id": 42, "name": "default-branch", "target": "branch", "enforcement": "active",
            "bypass_actors": [],
            "conditions": {"ref_name": {"include": ["~DEFAULT_BRANCH"], "exclude": []}},
            "rules": [
                {"type": "pull_request", "parameters": {
                    "required_approving_review_count": 2, "dismiss_stale_reviews_on_push": true,
                    "require_code_owner_review": false, "required_review_thread_resolution": true,
                    "require_last_push_approval": false, "allowed_merge_methods": ["squash"]}},
                {"type": "required_status_checks", "parameters": {
                    "strict_required_status_checks_policy": false, "do_not_enforce_on_create": false,
                    "required_status_checks": [{"context": "merge-gate", "integration_id": 15368}]}},
                {"type": "non_fast_forward"},
                {"type": "deletion"}
            ]
        }),
    );
    h.fixture("labels", &spec_labels());
    let wf = h.root.join(".github/workflows");
    fs::create_dir_all(&wf).unwrap();
    fs::write(wf.join("ci.yml"), "on: [push]\njobs:\n  merge-gate:\n    runs-on: x\n").unwrap();
    h
}

#[test]
fn dry_run_prints_the_diff_and_never_writes() {
    let h = drifted();
    let out = h.run(&["setup", "platform", "--ci", "github"]);
    assert_eq!(out.status.code(), Some(0), "stderr: {}", text(&out.stderr));
    let stdout = text(&out.stdout);
    assert!(stdout.contains("DRIFT     repository: allow_merge_commit: true -> false"), "{stdout}");
    assert!(stdout.contains("MISSING   ruleset default-branch"), "{stdout}");
    assert!(stdout.contains("MISSING   label type/bug"), "{stdout}");
    assert!(stdout.contains("Run with --apply"), "{stdout}");
    assert_eq!(h.writes(), Vec::<String>::new());
    // It did read the host (the stub was really consulted).
    assert!(h.log().contains("api -X GET repos/{owner}/{repo}\n"), "{}", h.log());
}

#[test]
fn missing_merge_gate_job_is_a_warning() {
    let h = drifted();
    let out = h.run(&["setup", "platform", "--ci", "github"]);
    let stderr = text(&out.stderr);
    assert!(stderr.contains("no CI job named `merge-gate`"), "{stderr}");
    assert!(stderr.contains("block every merge"), "{stderr}");
}

#[test]
fn check_exits_1_naming_each_drifted_setting() {
    let h = drifted();
    let out = h.run(&["setup", "platform", "check", "--ci", "github"]);
    assert_eq!(out.status.code(), Some(1), "stderr: {}", text(&out.stderr));
    let stdout = text(&out.stdout);
    assert!(stdout.contains("DRIFT     repository: allow_merge_commit"), "{stdout}");
    assert!(!stdout.contains("DRIFT     repository: allow_rebase_merge"), "{stdout}");
    assert!(stdout.contains("drifted setting(s)"), "{stdout}");
    assert_eq!(h.writes(), Vec::<String>::new());
}

#[test]
fn check_exits_0_on_a_matching_host_with_a_per_repo_override() {
    let h = matching();
    let out = h.run(&["setup", "platform", "check", "--ci", "github"]);
    let stdout = text(&out.stdout);
    assert_eq!(out.status.code(), Some(0), "stdout: {stdout}\nstderr: {}", text(&out.stderr));
    assert!(!stdout.contains("DRIFT") && !stdout.contains("MISSING"), "{stdout}");
    assert!(
        stdout.contains("PER-REPO  ruleset default-branch: rules.pull_request.required_approving_review_count = 2"),
        "{stdout}"
    );
    assert!(!text(&out.stderr).contains("merge-gate"), "{}", text(&out.stderr));
}

#[test]
fn apply_on_a_matching_host_writes_nothing() {
    let h = matching();
    let out = h.run(&["setup", "platform", "--ci", "github", "--apply"]);
    assert_eq!(out.status.code(), Some(0), "stderr: {}", text(&out.stderr));
    assert!(text(&out.stdout).contains("nothing to apply"));
    assert_eq!(h.writes(), Vec::<String>::new());
}

#[test]
fn apply_writes_settings_ruleset_and_labels() {
    let h = drifted();
    let out = h.run(&["setup", "platform", "--ci", "github", "--apply"]);
    assert_eq!(out.status.code(), Some(0), "stderr: {}", text(&out.stderr));
    let writes = h.writes();
    assert!(
        writes.iter().any(|w| w.starts_with("api -X PATCH repos/{owner}/{repo} ")),
        "{writes:?}"
    );
    assert!(
        writes.iter().any(|w| w.starts_with("api -X POST repos/{owner}/{repo}/rulesets ")),
        "{writes:?}"
    );
    assert!(
        writes.iter().any(|w| w.starts_with("label create") && w.ends_with("type/bug")),
        "{writes:?}"
    );
}

#[test]
fn a_403_on_write_explains_the_missing_permission() {
    let h = drifted();
    h.flag("fail_writes");
    let out = h.run(&["setup", "platform", "--ci", "github", "--apply"]);
    assert_eq!(out.status.code(), Some(1));
    let stderr = text(&out.stderr);
    assert!(stderr.contains("Administration: write"), "{stderr}");
    assert!(!stderr.contains("panicked"), "{stderr}");
}

#[test]
fn missing_gh_is_a_clear_error() {
    let h = drifted();
    let empty = h.root.join("empty-bin");
    fs::create_dir_all(&empty).unwrap();
    let out = h.run_with_path(&["setup", "platform", "--ci", "github"], empty.to_str().unwrap());
    assert_eq!(out.status.code(), Some(1));
    let stderr = text(&out.stderr);
    assert!(stderr.contains("`gh` not found on PATH"), "{stderr}");
    assert!(!stderr.contains("panicked"), "{stderr}");
}

#[test]
fn unauthenticated_gh_points_at_auth_status() {
    let h = drifted();
    h.flag("unauth");
    let out = h.run(&["setup", "platform", "--ci", "github"]);
    assert_eq!(out.status.code(), Some(1));
    let stderr = text(&out.stderr);
    assert!(stderr.contains("gh auth status"), "{stderr}");
    assert!(!stderr.contains("panicked"), "{stderr}");
}

#[test]
fn no_ci_and_no_remote_asks_for_ci() {
    let h = drifted();
    h.git(&["init", "-q"]);
    let out = h.run(&["setup", "platform"]);
    assert_eq!(out.status.code(), Some(1));
    assert!(text(&out.stderr).contains("pass --ci github|gitlab"), "{}", text(&out.stderr));
    assert_eq!(h.log(), "", "no host call without a host");
}

#[test]
fn ci_is_detected_from_the_origin_remote() {
    let h = drifted();
    h.git(&["init", "-q"]);
    h.git(&["remote", "add", "origin", "https://github.com/o/r.git"]);
    let out = h.run(&["setup", "platform"]);
    assert_eq!(out.status.code(), Some(0), "stderr: {}", text(&out.stderr));
    assert!(text(&out.stdout).starts_with("Platform: github"));
}

#[test]
fn apply_and_check_conflict() {
    let h = drifted();
    let out = h.run(&["setup", "platform", "--apply", "check"]);
    assert_eq!(out.status.code(), Some(2), "{}", text(&out.stderr));
    assert_eq!(h.log(), "");
}
