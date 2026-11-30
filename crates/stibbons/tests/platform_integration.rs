//! Integration tests for `stibbons setup platform`, against a stub `gh`/`glab`.
//!
//! The stub (one POSIX shell script installed as both `gh` and `glab`, first on
//! `PATH`) logs every invocation, answers `api -X GET <path>` from
//! `<fixtures>/<path with non-alphanumerics as _>.json` (404 when absent, 403
//! when `<fixtures>/forbid_<key>` exists), answers `label list` from
//! `labels.json`, and accepts writes — or fails them with HTTP 403 when
//! `<fixtures>/fail_writes` exists. No network, no real host.

#![cfg(unix)]

mod common;

use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::process::Output;

use serde_json::{Value, json};
use tempfile::TempDir;

const STUB: &str = r#"#!/bin/sh
prog=${0##*/}
printf '%s %s\n' "$prog" "$*" >> "$STUB_LOG"
if [ -e "$STUB_FIX/unauth" ]; then
  if [ "$prog" = gh ]; then
    echo 'To get started with GitHub CLI, please run:  gh auth login' >&2
  else
    echo 'glab: 401 Unauthorized' >&2
  fi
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
  if [ -e "$STUB_FIX/forbid_$key" ]; then
    echo "$prog: 403 Forbidden (HTTP 403)" >&2
    exit 1
  fi
  if [ -e "$STUB_FIX/$key.json" ]; then
    cat "$STUB_FIX/$key.json"
    exit 0
  fi
  if [ "$prog" = gh ]; then echo 'gh: Not Found (HTTP 404)' >&2; else echo 'glab: 404 Not Found' >&2; fi
  exit 1
fi
if [ -e "$STUB_FIX/fail_writes" ]; then
  echo 'gh: Resource not accessible by personal access token (HTTP 403)' >&2
  exit 1
fi
cat >> "$STUB_LOG.bodies"
echo >> "$STUB_LOG.bodies"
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
        for name in ["gh", "glab"] {
            let stub = bin.join(name);
            fs::write(&stub, STUB).unwrap();
            fs::set_permissions(&stub, fs::Permissions::from_mode(0o755)).unwrap();
        }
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

    fn key(path: &str) -> String {
        path.chars().map(|c| if c.is_ascii_alphanumeric() { c } else { '_' }).collect()
    }

    fn forbid(&self, path: &str) {
        self.flag(&format!("forbid_{}", Self::key(path)));
    }

    fn flag(&self, name: &str) {
        fs::write(self.fix.join(name), "").unwrap();
    }

    fn run(&self, args: &[&str]) -> Output {
        self.run_with_path(args, &format!("{}:/usr/bin:/bin", self.bin.display()))
    }

    fn run_with_path(&self, args: &[&str], path: &str) -> Output {
        common::hermetic_stibbons(&self.root)
            .args(args)
            .env("PATH", path)
            .env("STUB_FIX", &self.fix)
            .env("STUB_LOG", &self.log)
            .env_remove("BASH_ENV")
            .output()
            .unwrap()
    }

    fn git(&self, args: &[&str]) {
        common::git(&self.root, args);
    }

    fn log(&self) -> String {
        fs::read_to_string(&self.log).unwrap()
    }

    fn writes(&self) -> Vec<String> {
        self.log()
            .lines()
            .filter(|l| {
                let l = l.split_once(' ').map_or("", |(_, rest)| rest);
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
    assert!(h.log().contains("gh api -X GET repos/{owner}/{repo}\n"), "{}", h.log());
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
    assert!(text(&out.stdout).contains("Host matches the spec. Nothing to apply."));
    assert_eq!(h.writes(), Vec::<String>::new());
}

#[test]
fn apply_writes_settings_ruleset_and_labels() {
    let h = drifted();
    let out = h.run(&["setup", "platform", "--ci", "github", "--apply"]);
    assert_eq!(out.status.code(), Some(0), "stderr: {}", text(&out.stderr));
    let writes = h.writes();
    assert!(
        writes.iter().any(|w| w.starts_with("gh api -X PATCH repos/{owner}/{repo} ")),
        "{writes:?}"
    );
    assert!(
        writes.iter().any(|w| w.starts_with("gh api -X POST repos/{owner}/{repo}/rulesets ")),
        "{writes:?}"
    );
    assert!(
        writes.iter().any(|w| w.starts_with("gh label create") && w.ends_with("type/bug")),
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

// --- GitLab ---------------------------------------------------------------

/// A GitLab project whose settings drift, nothing protected, no approval rule.
fn gitlab_drifted() -> Host {
    let h = Host::new();
    h.fixture(
        "projects/:id",
        &json!({"default_branch": "main", "merge_method": "ff", "squash_option": "default_off",
                "remove_source_branch_after_merge": true,
                "only_allow_merge_if_pipeline_succeeds": false,
                "allow_merge_on_skipped_pipeline": false,
                "only_allow_merge_if_all_discussions_are_resolved": true}),
    );
    h.fixture("projects/:id/approval_rules", &json!([]));
    h
}

/// A GitLab project that matches the spec (with a per-repo `ff` merge method).
fn gitlab_matching() -> Host {
    let h = gitlab_drifted();
    h.fixture(
        "projects/:id",
        &json!({"default_branch": "main", "merge_method": "ff", "squash_option": "default_on",
                "remove_source_branch_after_merge": true,
                "only_allow_merge_if_pipeline_succeeds": true,
                "allow_merge_on_skipped_pipeline": false,
                "only_allow_merge_if_all_discussions_are_resolved": true}),
    );
    h.fixture(
        "projects/:id/protected_branches/main",
        &json!({"name": "main", "allow_force_push": false,
                "push_access_levels": [{"access_level": 0, "user_id": null, "group_id": null}],
                "merge_access_levels": [{"access_level": 40, "user_id": null, "group_id": null}]}),
    );
    h.fixture(
        "projects/:id/approval_rules",
        &json!([{"id": 3, "name": "default", "approvals_required": 1}]),
    );
    h.fixture("labels", &spec_labels());
    h
}

#[test]
fn gitlab_dry_run_prints_the_diff_and_never_writes() {
    let h = gitlab_drifted();
    let out = h.run(&["setup", "platform", "--ci", "gitlab"]);
    assert_eq!(out.status.code(), Some(0), "stderr: {}", text(&out.stderr));
    let stdout = text(&out.stdout);
    assert!(stdout.starts_with("Platform: gitlab"), "{stdout}");
    assert!(
        stdout.contains("DRIFT     project: only_allow_merge_if_pipeline_succeeds: false -> true"),
        "{stdout}"
    );
    assert!(stdout.contains("PER-REPO  project: merge_method = ff"), "{stdout}");
    assert!(stdout.contains("MISSING   protected branch main"), "{stdout}");
    assert!(stdout.contains("MISSING   approval rule default"), "{stdout}");
    assert_eq!(h.writes(), Vec::<String>::new());
    assert!(h.log().contains("glab api -X GET projects/:id\n"), "{}", h.log());
    // GitHub has the merge-gate guard; GitLab must not raise it.
    assert!(!text(&out.stderr).contains("merge-gate"), "{}", text(&out.stderr));
}

#[test]
fn gitlab_check_exits_1_on_drift_and_0_on_a_match() {
    let out = gitlab_drifted().run(&["setup", "platform", "check", "--ci", "gitlab"]);
    assert_eq!(out.status.code(), Some(1), "stderr: {}", text(&out.stderr));
    assert!(
        text(&out.stdout).contains("DRIFT     project: squash_option: default_off -> default_on")
    );

    let h = gitlab_matching();
    let out = h.run(&["setup", "platform", "check", "--ci", "gitlab"]);
    let stdout = text(&out.stdout);
    assert_eq!(out.status.code(), Some(0), "stdout: {stdout}\nstderr: {}", text(&out.stderr));
    assert!(stdout.contains("PER-REPO  approval rule default: approvals_required = 1"), "{stdout}");
    assert!(stdout.contains("Host matches the spec."), "{stdout}");
}

#[test]
fn gitlab_apply_writes_project_branch_rule_and_labels_then_is_a_noop() {
    let h = gitlab_drifted();
    let out = h.run(&["setup", "platform", "--ci", "gitlab", "--apply"]);
    assert_eq!(out.status.code(), Some(0), "stderr: {}", text(&out.stderr));
    let writes = h.writes();
    for want in [
        "glab api -X PUT projects/:id ",
        "glab api -X POST projects/:id/protected_branches ",
        "glab api -X POST projects/:id/approval_rules ",
    ] {
        assert!(writes.iter().any(|w| w.starts_with(want)), "{want} not in {writes:?}");
    }
    // The drifted keys are written; the per-repo merge method never is.
    let bodies = fs::read_to_string(h.log.with_extension("bodies")).unwrap();
    assert!(bodies.contains(r#""only_allow_merge_if_pipeline_succeeds":true"#), "{bodies}");
    assert!(!bodies.contains("merge_method"), "{bodies}");
    assert!(writes.iter().any(|w| w.starts_with("glab label create")), "{writes:?}");

    let h = gitlab_matching();
    let out = h.run(&["setup", "platform", "--ci", "gitlab", "--apply"]);
    assert_eq!(out.status.code(), Some(0), "stderr: {}", text(&out.stderr));
    assert!(text(&out.stdout).contains("Host matches the spec. Nothing to apply."));
    assert_eq!(h.writes(), Vec::<String>::new());
}

#[test]
fn gitlab_unreadable_approval_rules_fail_check_unless_allowed() {
    let h = gitlab_matching();
    h.forbid("projects/:id/approval_rules");
    let out = h.run(&["setup", "platform", "check", "--ci", "gitlab"]);
    let stdout = text(&out.stdout);
    assert_eq!(out.status.code(), Some(1), "{stdout}");
    assert!(stdout.contains("UNVERIFIED approval rule default: HTTP 403"), "{stdout}");
    assert!(!stdout.contains("Host matches the spec."), "{stdout}");

    let out = h.run(&["setup", "platform", "check", "--ci", "gitlab", "--allow-unverified"]);
    assert_eq!(out.status.code(), Some(0), "{}", text(&out.stdout));
}

#[test]
fn missing_glab_is_a_clear_error() {
    let h = gitlab_drifted();
    let empty = h.root.join("empty-bin");
    fs::create_dir_all(&empty).unwrap();
    let out = h.run_with_path(&["setup", "platform", "--ci", "gitlab"], empty.to_str().unwrap());
    assert_eq!(out.status.code(), Some(1));
    let stderr = text(&out.stderr);
    assert!(stderr.contains("`glab` not found on PATH"), "{stderr}");
    assert!(!stderr.contains("panicked"), "{stderr}");
}

#[test]
fn unauthenticated_glab_points_at_auth_status() {
    let h = gitlab_drifted();
    h.flag("unauth");
    let out = h.run(&["setup", "platform", "--ci", "gitlab"]);
    assert_eq!(out.status.code(), Some(1));
    let stderr = text(&out.stderr);
    assert!(stderr.contains("glab auth status"), "{stderr}");
    assert!(!stderr.contains("panicked"), "{stderr}");
}

#[test]
fn gitlab_is_detected_from_the_origin_remote() {
    let h = gitlab_drifted();
    h.git(&["init", "-q"]);
    h.git(&["remote", "add", "origin", "git@gitlab.com:o/r.git"]);
    let out = h.run(&["setup", "platform"]);
    assert_eq!(out.status.code(), Some(0), "stderr: {}", text(&out.stderr));
    assert!(text(&out.stdout).starts_with("Platform: gitlab"));
    assert!(h.log().starts_with("glab "), "{}", h.log());
}

#[test]
fn unreadable_github_rulesets_fail_check_unless_allowed() {
    let h = matching();
    h.forbid("repos/{owner}/{repo}/rulesets?per_page=100");
    let out = h.run(&["setup", "platform", "check", "--ci", "github"]);
    let stdout = text(&out.stdout);
    assert_eq!(out.status.code(), Some(1), "{stdout}");
    assert!(stdout.contains("UNVERIFIED ruleset default-branch: HTTP 403"), "{stdout}");
    assert!(!stdout.contains("Host matches the spec."), "{stdout}");

    let out = h.run(&["setup", "platform", "check", "--ci", "github", "--allow-unverified"]);
    assert_eq!(out.status.code(), Some(0), "{}", text(&out.stdout));
}

#[test]
fn gitlab_a_403_on_write_explains_the_maintainer_role() {
    let h = gitlab_drifted();
    h.flag("fail_writes");
    let out = h.run(&["setup", "platform", "--ci", "gitlab", "--apply"]);
    assert_eq!(out.status.code(), Some(1));
    let stderr = text(&out.stderr);
    assert!(stderr.contains("update project settings"), "{stderr}");
    assert!(stderr.contains("Maintainer role"), "{stderr}");
    assert!(!stderr.contains("panicked"), "{stderr}");
}
