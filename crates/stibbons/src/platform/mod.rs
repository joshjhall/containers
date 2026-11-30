//! `stibbons setup platform` — apply and check the host platform settings spec.
//!
//! Some baseline settings live only on the host (merge settings, the
//! default-branch ruleset or protected branch, the label vocabulary); no repo
//! file carries them. containers-db specifies them under `baseline/platform/`,
//! and [`spec`] reads that spec from the pinned `repo-baseline` crate.
//!
//! The pipeline: load and version-check every spec file the run needs (before
//! any host call) → read the host's current state through [`api::HostApi`] →
//! build a [`Plan`] of per-setting rows and the writes that would close the
//! drift → print it → then, by [`Mode`], stop (dry run), report drift (check),
//! or apply the writes.
//!
//! Labels go through the existing `labels` backend (`gh label` / `glab label`)
//! rather than a second writer. Only the platform `labels.yml` vocabulary is
//! written here; `labels sync` keeps its skill-metadata set but takes color and
//! description from `labels.yml` for any name both define.

pub mod api;
mod github;
mod gitlab;
pub mod spec;

use std::collections::BTreeSet;
use std::fmt::Write as _;
use std::io::Write;
use std::path::{Path, PathBuf};

use serde_json::Value;

use crate::labels::backend::LabelBackend;
use crate::labels::plan::{LabelChange, compute_plan};
use crate::labels::{LabelDef, Platform};
use api::{ApiError, HostApi};
use spec::SpecFile;

/// What the run does with the plan.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Mode {
    /// Print the diff; never write. The default.
    DryRun,
    /// Print the diff, then write it to the host.
    Apply,
    /// Print the diff; drift is a failure (exit 1).
    Check,
}

/// Options for one run.
#[derive(Debug, Clone)]
pub struct Options {
    /// The repository root (for the CI `merge-gate` scan).
    pub root: PathBuf,
    /// The host to configure.
    pub host: Platform,
    /// What to do with the plan.
    pub mode: Mode,
    /// `check` passes even when a section could not be read (e.g. a GitLab
    /// tier without approval rules). Off by default: an unread section is
    /// not a verified one.
    pub allow_unverified: bool,
}

/// The state of one setting.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Status {
    /// Host matches the spec.
    Ok,
    /// Host differs from the spec.
    Drift {
        /// The host's value (`absent` when unset).
        have: String,
        /// The spec's value.
        want: String,
    },
    /// The whole resource is missing and will be created.
    Missing,
    /// A per-repo setting: shown, never drift, never overwritten.
    PerRepo {
        /// The host's value.
        have: String,
    },
    /// The host refused to show this section (HTTP 403/404: a plan or tier
    /// without the feature, or a token without access). Not drift, but not
    /// verified either: `check` fails on it unless `--allow-unverified`.
    Unverified {
        /// Why it could not be read.
        reason: String,
    },
}

/// One line of the diff.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Row {
    /// e.g. `repository`, `ruleset default-branch`, `label type/bug`.
    pub resource: String,
    /// The setting within the resource; empty for a whole resource.
    pub setting: String,
    /// Its state.
    pub status: Status,
}

impl Row {
    fn new(resource: &str, setting: &str, status: Status) -> Self {
        Self { resource: resource.to_string(), setting: setting.to_string(), status }
    }

    /// True for a row `check` fails on.
    #[must_use]
    pub const fn is_drift(&self) -> bool {
        matches!(self.status, Status::Drift { .. } | Status::Missing)
    }
}

/// One host write.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HostWrite {
    /// HTTP method.
    pub method: &'static str,
    /// API path (with the CLI's repo placeholders).
    pub path: String,
    /// JSON body.
    pub body: Option<Value>,
    /// What it does, for the apply log.
    pub describe: String,
    /// Extra context appended when this write fails.
    pub on_fail: Option<String>,
    /// How to put back what an earlier write in the plan removed, should this
    /// write fail. A write that carries one is retried once on a transient
    /// failure before restoring.
    pub restore: Option<Restore>,
}

/// A fallback write that restores the host state read during planning.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Restore {
    /// Body for the same method and path as the failed write.
    pub body: Value,
    /// What the body restores, for the error message.
    pub restores: String,
    /// What it cannot restore (empty when the restore is complete).
    pub lost: Vec<String>,
    /// Path to re-read afterwards: present means the resource is in place.
    pub check: String,
    /// The resource, for the error message (e.g. "branch `main`").
    pub subject: String,
}

/// One write in apply order.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Action {
    /// A REST call.
    Api(HostWrite),
    /// A label create/update through the labels backend.
    Label(LabelChange),
}

/// The diff, the writes that close it, and warnings.
#[derive(Debug, Default)]
pub struct Plan {
    /// Per-setting rows, in print order.
    pub rows: Vec<Row>,
    /// Writes, in apply order.
    pub actions: Vec<Action>,
    /// Non-fatal notes, printed to stderr before anything is applied.
    pub warnings: Vec<String>,
}

impl Plan {
    fn row(&mut self, resource: &str, setting: &str, status: Status) {
        self.rows.push(Row::new(resource, setting, status));
    }

    fn write(&mut self, method: &'static str, path: String, body: Option<Value>, describe: String) {
        self.actions.push(Action::Api(HostWrite {
            method,
            path,
            body,
            describe,
            on_fail: None,
            restore: None,
        }));
    }

    /// Number of drifted rows.
    #[must_use]
    pub fn drift_count(&self) -> usize {
        self.rows.iter().filter(|r| r.is_drift()).count()
    }

    /// Number of sections the host would not show.
    #[must_use]
    pub fn unverified_count(&self) -> usize {
        self.rows.iter().filter(|r| matches!(r.status, Status::Unverified { .. })).count()
    }

    /// The closing line for a plan with no drift.
    fn clean_summary(&self) -> String {
        match self.unverified_count() {
            0 => "Host matches the spec.".to_string(),
            n => format!(
                "No drift in the sections that could be read, but {n} section(s) are \
                 UNVERIFIED (see above)."
            ),
        }
    }
}

/// Load and version-check the spec files `host` needs, before any host call.
///
/// # Errors
///
/// Returns the first spec error (unknown `version`, bad YAML), naming the file.
pub fn load_specs(host: Platform) -> Result<(SpecFile, SpecFile), String> {
    let settings = SpecFile::embedded(match host {
        Platform::GitHub => spec::GITHUB,
        Platform::GitLab => spec::GITLAB,
    })?;
    let labels = SpecFile::embedded(spec::LABELS)?;
    Ok((settings, labels))
}

/// Build the plan for `host` against the given specs.
///
/// # Errors
///
/// Returns an error when a host read fails or the spec is malformed. The only
/// tolerated read failures are a 403/404 on an optional section (GitHub
/// rulesets, GitLab approval/push rules), which become [`Status::Unverified`]
/// rows.
pub fn build_plan(
    host: Platform,
    settings: &SpecFile,
    label_spec: &SpecFile,
    root: &Path,
    api: &dyn HostApi,
    labels: &dyn LabelBackend,
) -> Result<Plan, Box<dyn std::error::Error>> {
    let mut plan = Plan::default();
    match host {
        Platform::GitHub => github::plan(settings, api, root, &mut plan)?,
        Platform::GitLab => gitlab::plan(settings, api, &mut plan)?,
    }
    plan_labels(&label_spec.labels()?, labels, &mut plan)?;
    Ok(plan)
}

/// Run `setup platform`. Returns `true` when `check` fails: drift, or an
/// unverified section without `allow_unverified`.
///
/// # Errors
///
/// Returns an error on a refused spec, a failed host read, or a failed write.
pub fn run(
    opts: &Options,
    api: &dyn HostApi,
    labels: &dyn LabelBackend,
    out: &mut dyn Write,
    err: &mut dyn Write,
) -> Result<bool, Box<dyn std::error::Error>> {
    let (settings, label_spec) = load_specs(opts.host)?;
    let plan = build_plan(opts.host, &settings, &label_spec, &opts.root, api, labels)?;

    writeln!(out, "Platform: {} (spec: containers-db baseline/platform)", opts.host)?;
    for row in &plan.rows {
        writeln!(out, "{}", format_row(row))?;
    }
    for warning in &plan.warnings {
        writeln!(err, "warning: {warning}")?;
    }
    let drift = plan.drift_count();

    match opts.mode {
        Mode::DryRun => {
            if drift == 0 {
                writeln!(out, "\n{}", plan.clean_summary())?;
            } else {
                writeln!(
                    out,
                    "\nDry run: {drift} drifted setting(s), {} write(s) planned. \
                     Run with --apply to write them.",
                    plan.actions.len()
                )?;
            }
            Ok(false)
        }
        Mode::Check => {
            let unverified = plan.unverified_count();
            if drift == 0 {
                writeln!(out, "\n{}", plan.clean_summary())?;
            } else {
                writeln!(out, "\n{drift} drifted setting(s).")?;
            }
            if unverified > 0 && !opts.allow_unverified {
                writeln!(
                    out,
                    "check fails on unverified sections; pass --allow-unverified if the \
                     host cannot provide them (e.g. a GitLab tier without approval rules)."
                )?;
            }
            Ok(drift > 0 || (unverified > 0 && !opts.allow_unverified))
        }
        Mode::Apply => {
            if plan.actions.is_empty() {
                writeln!(out, "\n{} Nothing to apply.", plan.clean_summary())?;
                return Ok(false);
            }
            writeln!(out)?;
            for action in &plan.actions {
                apply(action, api, labels, err)?;
                writeln!(out, "  applied: {}", describe(action))?;
            }
            writeln!(out, "\nApplied {} write(s).", plan.actions.len())?;
            Ok(false)
        }
    }
}

fn describe(action: &Action) -> String {
    match action {
        Action::Api(w) => w.describe.clone(),
        Action::Label(LabelChange::Create(l)) => format!("create label {}", l.name),
        Action::Label(LabelChange::Update { desired, .. }) => {
            format!("update label {}", desired.name)
        }
        Action::Label(LabelChange::Ok(l)) => format!("label {} unchanged", l.name),
    }
}

fn apply(
    action: &Action,
    api: &dyn HostApi,
    labels: &dyn LabelBackend,
    err: &mut dyn Write,
) -> Result<(), Box<dyn std::error::Error>> {
    match action {
        Action::Api(w) => apply_write(w, api, err)?,
        Action::Label(LabelChange::Create(l)) => labels.create(l)?,
        Action::Label(LabelChange::Update { desired, .. }) => labels.update(desired)?,
        Action::Label(LabelChange::Ok(_)) => {}
    }
    Ok(())
}

/// Send one write. A write that carries a [`Restore`] is retried once on a
/// transient failure; if it still fails, the restore is sent, the host is
/// re-read, and the error says what was restored and what the host now shows.
fn apply_write(
    w: &HostWrite,
    api: &dyn HostApi,
    err: &mut dyn Write,
) -> Result<(), Box<dyn std::error::Error>> {
    let send = || api.send(w.method, &w.path, w.body.as_ref());
    let Err(mut last) = send() else {
        return Ok(());
    };
    let Some(restore) = &w.restore else {
        return Err(write_error(api.program(), w, &last).into());
    };
    let mut failed = "failed";
    // A 4xx (a missing permission, a rejected body) fails the same way again;
    // a status-less failure may be a CLI or auth error, or a write that landed.
    // Either way the restore below is a second attempt of its own.
    if is_transient(&last) {
        // Best-effort: a broken stderr must not skip the restore below.
        let _ = writeln!(err, "warning: {} failed ({last}); retrying once", w.describe);
        match send() {
            Ok(_) => return Ok(()),
            // A conflict on the retry means the first attempt landed after
            // all: if the host shows the resource, there is nothing to undo.
            Err(e) if e.status == Some(409) && matches!(api.get(&restore.check), Ok(Some(_))) => {
                let _ = writeln!(
                    err,
                    "warning: the retry was refused ({e}): the first attempt had landed and \
                     {} is protected; run `stibbons setup platform --check` to confirm",
                    restore.subject
                );
                return Ok(());
            }
            Err(e) => (last, failed) = (e, "failed twice"),
        }
    }
    let mut msg = format!("{} {failed}: {last}", w.describe);
    push_403_hint(&mut msg, api.program(), &last);
    let restored = api.send(w.method, &w.path, Some(&restore.body));
    match &restored {
        Ok(_) => {
            let _ = write!(msg, "\n  restored {}", restore.restores);
            if !restore.lost.is_empty() {
                let _ = write!(msg, "; not restored: {}", restore.lost.join(", "));
            }
        }
        Err(e) => {
            let _ = write!(msg, "\n  the restore also failed: {e}");
        }
    }
    // A failed call may still have landed (a timeout, a 5xx after the write),
    // so report what the host shows, not what the calls implied.
    let unprotected = match api.get(&restore.check) {
        Ok(Some(_)) => {
            let _ = write!(
                msg,
                "\n  {} is protected on the host now; run `stibbons setup platform --check` \
                 to see its settings",
                restore.subject
            );
            false
        }
        Ok(None) => true,
        Err(e) => {
            let _ = write!(msg, "\n  could not re-read {}: {e}", restore.subject);
            // After a restore that succeeded, the branch is most likely
            // protected: say it is unconfirmed rather than that it is not.
            if restored.is_ok() {
                msg.push_str("; run `stibbons setup platform --check` to confirm its protection");
            }
            restored.is_err()
        }
    };
    if unprotected && let Some(note) = &w.on_fail {
        let _ = write!(msg, "\n  {note}");
    }
    Err(msg.into())
}

/// True for a failure a retry could get past: a rate limit or a server error.
fn is_transient(e: &ApiError) -> bool {
    e.status.is_some_and(|s| s == 429 || s >= 500)
}

/// A failed write as a message that says what to do about it.
fn write_error(program: &str, w: &HostWrite, e: &ApiError) -> String {
    let mut msg = format!("{} failed: {e}", w.describe);
    push_403_hint(&mut msg, program, e);
    if let Some(note) = &w.on_fail {
        let _ = write!(msg, "\n  {note}");
    }
    msg
}

/// Append what a 403 means for this host's token.
fn push_403_hint(msg: &mut String, program: &str, e: &ApiError) {
    if e.status == Some(403) {
        msg.push_str(match program {
            "gh" => {
                "\n  the token lacks permission for this write: repository settings and \
                 rulesets need a token with Administration: write (a classic token with \
                 `repo` scope, or a fine-grained token granted Administration)"
            }
            _ => {
                "\n  the token lacks permission for this write: project settings need the \
                  Maintainer role (and an `api`-scoped token)"
            }
        });
    }
}

/// Diff the platform label vocabulary against the host's labels.
fn plan_labels(
    desired: &[LabelDef],
    backend: &dyn LabelBackend,
    plan: &mut Plan,
) -> Result<(), Box<dyn std::error::Error>> {
    let remote = backend.list()?;
    for change in compute_plan(desired, &remote) {
        match &change {
            LabelChange::Ok(l) => plan.row(&format!("label {}", l.name), "", Status::Ok),
            LabelChange::Create(l) => {
                plan.row(&format!("label {}", l.name), "", Status::Missing);
                plan.actions.push(Action::Label(change.clone()));
            }
            LabelChange::Update { desired, color_changed, desc_changed } => {
                let (have_color, have_desc) = &remote[&desired.name];
                let resource = format!("label {}", desired.name);
                if *color_changed {
                    plan.row(
                        &resource,
                        "color",
                        Status::Drift { have: have_color.clone(), want: desired.color.clone() },
                    );
                }
                if *desc_changed {
                    plan.row(
                        &resource,
                        "description",
                        Status::Drift {
                            have: have_desc.clone(),
                            want: desired.description.clone(),
                        },
                    );
                }
                plan.actions.push(Action::Label(change.clone()));
            }
        }
    }
    Ok(())
}

/// One diff line.
#[must_use]
pub fn format_row(row: &Row) -> String {
    let target = if row.setting.is_empty() {
        row.resource.clone()
    } else {
        format!("{}: {}", row.resource, row.setting)
    };
    match &row.status {
        Status::Ok => format!("  OK        {target}"),
        Status::Drift { have, want } => format!("  DRIFT     {target}: {have} -> {want}"),
        Status::Missing => format!("  MISSING   {target} (will be created)"),
        Status::PerRepo { have } => {
            format!("  PER-REPO  {target} = {have} (per-repo; not managed)")
        }
        Status::Unverified { reason } => format!("  UNVERIFIED {target}: {reason}"),
    }
}

/// A JSON value for display: strings bare, `absent` for none.
#[must_use]
pub fn show(v: Option<&Value>) -> String {
    match v {
        None | Some(Value::Null) => "absent".to_string(),
        Some(Value::String(s)) => s.clone(),
        Some(other) => other.to_string(),
    }
}

/// True when `have` carries everything `want` states.
///
/// Objects: every key of `want` is in `have` and matches (the host may add
/// fields). Arrays: same length, element-wise match. Scalars: equal.
#[must_use]
pub fn covers(want: &Value, have: &Value) -> bool {
    match (want, have) {
        (Value::Object(w), Value::Object(h)) => {
            w.iter().all(|(k, wv)| h.get(k).is_some_and(|hv| covers(wv, hv)))
        }
        (Value::Array(w), Value::Array(h)) => {
            w.len() == h.len() && w.iter().zip(h).all(|(wv, hv)| covers(wv, hv))
        }
        (Value::Number(w), Value::Number(h)) => w.as_f64() == h.as_f64(),
        _ => want == have,
    }
}

/// Compare the flat settings `section` against host object `have`: one row
/// per key, per-repo keys reported but never drift. Returns the drifted keys
/// with their spec values (the body of the write that fixes them).
fn diff_flat(
    spec: &SpecFile,
    section: &serde_json::Map<String, Value>,
    have: &Value,
    resource: &str,
    skip: &[&str],
    plan: &mut Plan,
) -> serde_json::Map<String, Value> {
    let mut fix = serde_json::Map::new();
    for (key, want) in section {
        if skip.contains(&key.as_str()) {
            continue;
        }
        let host = have.get(key);
        if spec.is_per_repo(key) {
            plan.row(resource, key, Status::PerRepo { have: show(host) });
        } else if host.is_some_and(|h| covers(want, h)) {
            plan.row(resource, key, Status::Ok);
        } else {
            plan.row(resource, key, Status::Drift { have: show(host), want: show(Some(want)) });
            fix.insert(key.clone(), want.clone());
        }
    }
    fix
}

/// Job ids and job `name:`s across `<root>/.github/workflows/*.y{a,}ml`.
#[must_use]
pub fn ci_job_names(root: &Path) -> BTreeSet<String> {
    #[derive(serde::Deserialize)]
    struct Workflow {
        #[serde(default)]
        jobs: std::collections::BTreeMap<String, Job>,
    }
    #[derive(serde::Deserialize)]
    struct Job {
        name: Option<String>,
    }

    let mut names = BTreeSet::new();
    let Ok(entries) = std::fs::read_dir(root.join(".github/workflows")) else {
        return names;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let is_yaml = path.extension().is_some_and(|e| e == "yml" || e == "yaml");
        let Some(text) = is_yaml.then(|| std::fs::read_to_string(&path).ok()).flatten() else {
            continue;
        };
        if let Ok(wf) = serde_saphyr::from_str::<Workflow>(&text) {
            for (id, job) in wf.jobs {
                names.extend(job.name);
                names.insert(id);
            }
        }
    }
    names
}

/// Percent-encode a path segment (GitLab branch names in URLs).
#[must_use]
pub fn encode_segment(s: &str) -> String {
    let mut out = String::new();
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(char::from(b));
        } else {
            let _ = write!(out, "%{b:02X}");
        }
    }
    out
}

#[cfg(test)]
pub mod test_fakes;

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::test_fakes::{FakeApi, FakeLabels};
    use super::*;

    #[test]
    fn covers_allows_host_extras_but_not_missing_keys() {
        assert!(covers(&json!({"a": 1}), &json!({"a": 1, "b": 2})));
        assert!(!covers(&json!({"a": 1, "c": 3}), &json!({"a": 1})));
        assert!(!covers(&json!([]), &json!([{"actor_id": 1}])));
        assert!(covers(&json!([{"context": "x"}]), &json!([{"context": "x", "id": 9}])));
        assert!(covers(&json!(15368), &json!(15368.0)));
    }

    #[test]
    fn encode_segment_escapes_slashes() {
        assert_eq!(encode_segment("release/1.0"), "release%2F1.0");
        assert_eq!(encode_segment("main"), "main");
    }

    #[test]
    fn rows_format_by_status() {
        let drift = Row::new(
            "repository",
            "x",
            Status::Drift { have: "true".into(), want: "false".into() },
        );
        assert_eq!(format_row(&drift), "  DRIFT     repository: x: true -> false");
        assert!(
            format_row(&Row::new("label a", "", Status::Missing)).contains("MISSING   label a")
        );
    }

    #[test]
    fn ci_job_names_reads_ids_and_names() {
        let tmp = tempfile::TempDir::new().unwrap();
        let dir = tmp.path().join(".github/workflows");
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(
            dir.join("ci.yml"),
            "on: [push]\njobs:\n  lint:\n    runs-on: x\n  gate:\n    name: merge-gate\n",
        )
        .unwrap();
        std::fs::write(dir.join("notes.txt"), "jobs:\n  hidden: {}\n").unwrap();
        let names = ci_job_names(tmp.path());
        assert!(names.contains("merge-gate") && names.contains("lint"));
        assert!(!names.contains("hidden"));
    }

    #[test]
    fn this_repos_ci_parses() {
        // The scan must read a real-world workflow (with `on:` keys etc.).
        let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
        assert!(ci_job_names(&root).contains("test"), "ci.yml has a `test` job");
    }

    #[test]
    fn label_plan_creates_missing_and_updates_drifted() {
        let mut plan = Plan::default();
        let labels =
            FakeLabels::with(&[("type/bug", "000000", "Something broken that worked before")]);
        let desired = vec![
            LabelDef {
                name: "type/bug".into(),
                color: "D73A4A".into(),
                description: "Something broken that worked before".into(),
            },
            LabelDef {
                name: "type/docs".into(),
                color: "0075CA".into(),
                description: "Docs".into(),
            },
        ];
        plan_labels(&desired, &labels, &mut plan).unwrap();
        assert_eq!(plan.drift_count(), 2);
        assert!(plan.rows.iter().any(|r| r.resource == "label type/bug" && r.setting == "color"));
        assert_eq!(plan.actions.len(), 2);
    }

    #[test]
    fn write_error_explains_a_403() {
        let w = HostWrite {
            method: "PATCH",
            path: "repos/{owner}/{repo}".into(),
            body: None,
            describe: "update repository settings".into(),
            on_fail: Some("note".into()),
            restore: None,
        };
        let e = ApiError { status: Some(403), message: "HTTP 403".into() };
        let msg = write_error("gh", &w, &e);
        assert!(msg.contains("Administration: write") && msg.ends_with("note"), "{msg}");
    }

    fn opts(mode: Mode) -> Options {
        Options {
            root: PathBuf::from("/nonexistent"),
            host: Platform::GitHub,
            mode,
            allow_unverified: false,
        }
    }

    #[test]
    fn dry_run_never_writes_and_check_reports_drift() {
        let api = FakeApi::github_empty();
        let labels = FakeLabels::with(&[]);
        let (mut out, mut err) = (Vec::new(), Vec::new());
        let drift = run(&opts(Mode::DryRun), &api, &labels, &mut out, &mut err).unwrap();
        assert!(!drift);
        assert_eq!(api.writes(), Vec::<(String, String)>::new());
        assert_eq!(labels.writes(), Vec::<String>::new());
        let text = String::from_utf8(out).unwrap();
        assert!(text.contains("Run with --apply"), "{text}");

        let drift =
            run(&opts(Mode::Check), &api, &labels, &mut Vec::new(), &mut Vec::new()).unwrap();
        assert!(drift);
        assert_eq!(api.writes(), Vec::<(String, String)>::new());
    }

    #[test]
    fn apply_converges_and_second_apply_is_a_noop() {
        let api = FakeApi::github_empty();
        let labels = FakeLabels::with(&[]);
        run(&opts(Mode::Apply), &api, &labels, &mut Vec::new(), &mut Vec::new()).unwrap();
        assert_ne!(api.writes(), Vec::<(String, String)>::new());
        assert_ne!(labels.writes(), Vec::<String>::new());

        api.clear_writes();
        labels.clear_writes();
        let mut out = Vec::new();
        run(&opts(Mode::Apply), &api, &labels, &mut out, &mut Vec::new()).unwrap();
        assert_eq!(api.writes(), Vec::<(String, String)>::new());
        assert_eq!(labels.writes(), Vec::<String>::new());
        assert!(
            String::from_utf8(out).unwrap().contains("Host matches the spec. Nothing to apply.")
        );
        let drift =
            run(&opts(Mode::Check), &api, &labels, &mut Vec::new(), &mut Vec::new()).unwrap();
        assert!(!drift);
    }

    #[test]
    fn gitlab_apply_converges_too() {
        let api = FakeApi::gitlab_empty();
        let labels = FakeLabels::with(&[]);
        let o = Options { host: Platform::GitLab, ..opts(Mode::Apply) };
        run(&o, &api, &labels, &mut Vec::new(), &mut Vec::new()).unwrap();
        assert_ne!(api.writes(), Vec::<(String, String)>::new());
        api.clear_writes();
        let check = Options { mode: Mode::Check, ..o.clone() };
        assert!(!run(&check, &api, &labels, &mut Vec::new(), &mut Vec::new()).unwrap());
        run(&o, &api, &labels, &mut Vec::new(), &mut Vec::new()).unwrap();
        assert_eq!(api.writes(), Vec::<(String, String)>::new());
    }

    #[test]
    fn check_fails_on_unverified_unless_allowed() {
        let api = FakeApi::gitlab_converged();
        api.fail_get_with("projects/:id/approval_rules", 403);
        let labels = FakeLabels::with(&[]);
        run(
            &Options { host: Platform::GitLab, ..opts(Mode::Apply) },
            &api,
            &labels,
            &mut Vec::new(),
            &mut Vec::new(),
        )
        .unwrap();
        let check = Options { host: Platform::GitLab, ..opts(Mode::Check) };
        let mut out = Vec::new();
        assert!(run(&check, &api, &labels, &mut out, &mut Vec::new()).unwrap());
        let text = String::from_utf8(out).unwrap();
        assert!(
            text.contains("UNVERIFIED approval rule default") && !text.contains("Host matches"),
            "{text}"
        );
        let allowed = Options { allow_unverified: true, ..check };
        assert!(!run(&allowed, &api, &labels, &mut Vec::new(), &mut Vec::new()).unwrap());
    }

    /// A GitLab project whose `main` protection lets maintainers push, beside a
    /// user grant, so `--apply` must unprotect and re-protect it.
    fn gitlab_push_drift() -> FakeApi {
        let api = FakeApi::gitlab_converged();
        api.edit(GL_MAIN, |b| {
            b["push_access_levels"] =
                json!([{"access_level": 40}, {"access_level": 30, "user_id": 7}]);
        });
        api
    }

    const GL_MAIN: &str = "projects/:id/protected_branches/main";
    const GL_PROTECT: &str = "projects/:id/protected_branches";

    fn gitlab_apply(api: &FakeApi) -> (Result<bool, String>, String) {
        let o = Options { host: Platform::GitLab, ..opts(Mode::Apply) };
        let mut err = Vec::new();
        let r = run(&o, api, &FakeLabels::with(&[]), &mut Vec::new(), &mut err)
            .map_err(|e| e.to_string());
        (r, String::from_utf8(err).unwrap())
    }

    fn protect_posts(api: &FakeApi) -> usize {
        api.writes().iter().filter(|(m, p)| m == "POST" && p == GL_PROTECT).count()
    }

    #[test]
    fn a_failed_reprotect_is_retried_once() {
        let api = gitlab_push_drift();
        api.fail_send_times("POST", GL_PROTECT, 502, 1);
        let (r, err) = gitlab_apply(&api);
        assert_eq!(r, Ok(false));
        assert!(err.contains("protect branch main failed (HTTP 502); retrying once"), "{err}");
        assert_eq!(protect_posts(&api), 2);
        // The retry applied the spec: no access, so the branch converged.
        assert_eq!(api.get(GL_MAIN).unwrap().unwrap()["push_access_levels"][0]["access_level"], 0);
    }

    #[test]
    fn a_reprotect_failing_twice_restores_the_previous_protection() {
        let api = gitlab_push_drift();
        api.fail_send_times("POST", GL_PROTECT, 502, 2);
        let (r, err) = gitlab_apply(&api);
        let e = r.unwrap_err();
        assert!(err.contains("retrying once"), "{err}");
        assert_eq!(protect_posts(&api), 3);
        assert!(e.contains("protect branch main failed twice: HTTP 502"), "{e}");
        assert!(
            e.contains(
                "restored the previous protection of `main` (push maintainer, merge maintainer"
            ),
            "{e}"
        );
        assert!(e.contains("not restored: 1 push user/group/deploy-key grant(s)"), "{e}");
        assert!(e.contains("branch `main` is protected on the host now"), "{e}");
        assert!(!e.contains("UNPROTECTED"), "{e}");
        // The branch is protected again, at the levels read before the reset.
        let main = api.get(GL_MAIN).unwrap().expect("main is protected");
        assert_eq!(main["push_access_levels"][0]["access_level"], 40);
        assert_eq!(main["merge_access_levels"][0]["access_level"], 40);
    }

    #[test]
    fn a_permanent_failure_restores_without_a_retry() {
        let api = gitlab_push_drift();
        api.fail_send_times("POST", GL_PROTECT, 403, 1);
        let (r, err) = gitlab_apply(&api);
        let e = r.unwrap_err();
        assert!(!err.contains("retrying"), "{err}");
        // The re-protect, then the restore: no retry in between.
        assert_eq!(protect_posts(&api), 2);
        assert!(e.contains("protect branch main failed: HTTP 403"), "{e}");
        assert!(e.contains("Maintainer role"), "{e}");
        assert!(e.contains("restored the previous protection of `main`"), "{e}");
        assert_eq!(api.get(GL_MAIN).unwrap().unwrap()["push_access_levels"][0]["access_level"], 40);
    }

    #[test]
    fn a_status_less_failure_restores_without_a_retry() {
        let api = gitlab_push_drift();
        api.fail_send_statusless("POST", GL_PROTECT, 1);
        let (r, err) = gitlab_apply(&api);
        let e = r.unwrap_err();
        assert!(!err.contains("retrying"), "{err}");
        assert_eq!(protect_posts(&api), 2);
        assert!(e.contains("protect branch main failed: glab failed"), "{e}");
        assert!(e.contains("restored the previous protection of `main`"), "{e}");
    }

    #[test]
    fn a_rate_limited_reprotect_is_retried() {
        let api = gitlab_push_drift();
        api.fail_send_times("POST", GL_PROTECT, 429, 1);
        let (r, err) = gitlab_apply(&api);
        assert_eq!(r, Ok(false));
        assert!(err.contains("failed (HTTP 429); retrying once"), "{err}");
        assert_eq!(protect_posts(&api), 2);
    }

    #[test]
    fn a_failed_restore_keeps_the_unprotected_note() {
        let api = gitlab_push_drift();
        api.fail_send_times("POST", GL_PROTECT, 500, 3);
        let (r, _) = gitlab_apply(&api);
        let e = r.unwrap_err();
        assert_eq!(protect_posts(&api), 3);
        assert!(e.contains("the restore also failed: HTTP 500"), "{e}");
        assert!(e.contains("branch `main` is now UNPROTECTED"), "{e}");
        assert!(!e.contains("restored the previous") && !e.contains("on the host now"), "{e}");
        assert_eq!(api.get(GL_MAIN).unwrap(), None);
    }

    #[test]
    fn a_reprotect_that_landed_is_a_success_not_a_failure() {
        // The first POST protects the branch but its response is lost; the
        // retry then conflicts with the protection it created.
        let api = gitlab_push_drift();
        api.fail_send_after_landing("POST", GL_PROTECT, 504, 1);
        let (r, err) = gitlab_apply(&api);
        assert_eq!(r, Ok(false));
        assert!(
            err.contains("the retry was refused (HTTP 409): the first attempt had landed"),
            "{err}"
        );
        // No restore: the retry was the last protect call.
        assert_eq!(protect_posts(&api), 2);
        // At the spec's levels: the first POST is the one that landed.
        assert_eq!(api.get(GL_MAIN).unwrap().unwrap()["push_access_levels"][0]["access_level"], 0);
    }

    /// A host that answers sends from a script, and every read with `read`.
    struct Scripted {
        sends: std::cell::RefCell<Vec<Result<Value, ApiError>>>,
        read: Result<Option<Value>, ApiError>,
    }

    impl Scripted {
        fn new(sends: Vec<Result<Value, ApiError>>, read: Result<Option<Value>, ApiError>) -> Self {
            Self { sends: std::cell::RefCell::new(sends), read }
        }

        fn all_sent(&self) -> bool {
            self.sends.borrow().is_empty()
        }
    }

    impl HostApi for Scripted {
        fn program(&self) -> &'static str {
            "glab"
        }
        fn get(&self, _: &str) -> Result<Option<Value>, ApiError> {
            self.read.clone()
        }
        fn send(&self, _: &str, _: &str, _: Option<&Value>) -> Result<Value, ApiError> {
            self.sends.borrow_mut().remove(0)
        }
    }

    fn http(s: u16) -> ApiError {
        ApiError { status: Some(s), message: format!("HTTP {s}") }
    }

    /// The re-protect write of a `main` access-level reset.
    fn reprotect_main() -> HostWrite {
        HostWrite {
            method: "POST",
            path: GL_PROTECT.into(),
            body: Some(json!({"name": "main"})),
            describe: "protect branch main".into(),
            on_fail: Some("branch `main` is now UNPROTECTED".into()),
            restore: Some(Restore {
                body: json!({"name": "main"}),
                restores: "the previous protection of `main` (push maintainer)".into(),
                lost: Vec::new(),
                check: GL_MAIN.into(),
                subject: "branch `main`".into(),
            }),
        }
    }

    #[test]
    fn a_retry_conflict_with_nothing_on_the_host_still_restores() {
        // Re-protect 502, retry 409 (but the branch is absent), restore OK.
        let api = Scripted::new(vec![Err(http(502)), Err(http(409)), Ok(Value::Null)], Ok(None));
        let e = apply_write(&reprotect_main(), &api, &mut Vec::new()).unwrap_err().to_string();
        assert!(api.all_sent(), "all three sends were made");
        assert!(e.contains("failed twice: HTTP 409"), "{e}");
        assert!(e.contains("restored the previous protection of `main`"), "{e}");
        assert!(e.contains("is now UNPROTECTED"), "{e}");
    }

    #[test]
    fn a_retry_conflict_on_an_unreadable_host_is_not_taken_as_landed() {
        // Re-protect 502, retry 409, but the branch cannot be read: the state
        // is unknown, so the restore must still be sent.
        let api =
            Scripted::new(vec![Err(http(502)), Err(http(409)), Ok(Value::Null)], Err(http(502)));
        let e = apply_write(&reprotect_main(), &api, &mut Vec::new()).unwrap_err().to_string();
        assert!(api.all_sent(), "the restore was sent");
        assert!(e.contains("failed twice: HTTP 409"), "{e}");
        assert!(e.contains("restored the previous protection of `main`"), "{e}");
        assert!(e.contains("could not re-read branch `main`: HTTP 502"), "{e}");
    }

    #[test]
    fn a_failed_restore_on_a_protected_branch_is_not_reported_unprotected() {
        // Every protect call errors, yet one of them landed: the host shows
        // the branch protected, so the UNPROTECTED note must not appear.
        let api = Scripted::new(
            vec![Err(http(502)), Err(http(502)), Err(http(500))],
            Ok(Some(json!({"name": "main"}))),
        );
        let e = apply_write(&reprotect_main(), &api, &mut Vec::new()).unwrap_err().to_string();
        assert!(api.all_sent());
        assert!(e.contains("the restore also failed: HTTP 500"), "{e}");
        assert!(e.contains("branch `main` is protected on the host now"), "{e}");
        assert!(!e.contains("UNPROTECTED"), "{e}");
    }

    #[test]
    fn an_unreadable_branch_after_a_failed_restore_keeps_the_note() {
        let api = gitlab_push_drift();
        api.fail_send_times("POST", GL_PROTECT, 500, 3);
        let o = Options { host: Platform::GitLab, ..opts(Mode::Apply) };
        let labels = FakeLabels::with(&[]);
        // Plan against the readable host, then lose the read before apply's re-read.
        let (settings, label_spec) = load_specs(Platform::GitLab).unwrap();
        let plan = build_plan(o.host, &settings, &label_spec, &o.root, &api, &labels).unwrap();
        api.fail_get_with(GL_MAIN, 502);
        let mut first_err = None;
        for action in &plan.actions {
            if let Err(e) = apply(action, &api, &labels, &mut Vec::new()) {
                first_err = Some(e.to_string());
                break;
            }
        }
        let e = first_err.expect("apply fails");
        assert!(e.contains("could not re-read branch `main`: HTTP 502"), "{e}");
        assert!(e.contains("is now UNPROTECTED"), "{e}");
    }

    #[test]
    fn a_restored_branch_that_cannot_be_re_read_is_unconfirmed_not_unprotected() {
        let api = gitlab_push_drift();
        api.fail_send_times("POST", GL_PROTECT, 403, 1);
        let labels = FakeLabels::with(&[]);
        let (settings, label_spec) = load_specs(Platform::GitLab).unwrap();
        let plan =
            build_plan(Platform::GitLab, &settings, &label_spec, Path::new("/x"), &api, &labels)
                .unwrap();
        api.fail_get_with(GL_MAIN, 502);
        let e = plan
            .actions
            .iter()
            .find_map(|a| apply(a, &api, &labels, &mut Vec::new()).err())
            .expect("apply fails")
            .to_string();
        assert!(e.contains("restored the previous protection of `main`"), "{e}");
        assert!(e.contains("could not re-read branch `main`: HTTP 502"), "{e}");
        assert!(e.contains("--check` to confirm its protection"), "{e}");
        assert!(!e.contains("UNPROTECTED"), "{e}");
    }

    #[test]
    fn a_broken_stderr_does_not_skip_the_restore() {
        struct Broken;
        impl Write for Broken {
            fn write(&mut self, _: &[u8]) -> std::io::Result<usize> {
                Err(std::io::ErrorKind::BrokenPipe.into())
            }
            fn flush(&mut self) -> std::io::Result<()> {
                Ok(())
            }
        }
        let api = gitlab_push_drift();
        api.fail_send_times("POST", GL_PROTECT, 502, 2);
        let labels = FakeLabels::with(&[]);
        let (settings, label_spec) = load_specs(Platform::GitLab).unwrap();
        let plan =
            build_plan(Platform::GitLab, &settings, &label_spec, Path::new("/x"), &api, &labels)
                .unwrap();
        let e = plan
            .actions
            .iter()
            .find_map(|a| apply(a, &api, &labels, &mut Broken).err())
            .expect("apply fails")
            .to_string();
        assert!(e.contains("restored the previous protection of `main`"), "{e}");
        assert_eq!(protect_posts(&api), 3);
    }

    #[test]
    fn only_rate_limits_and_server_errors_are_transient() {
        let e = |status| ApiError { status, message: String::new() };
        for s in [429, 500, 502, 503] {
            assert!(is_transient(&e(Some(s))), "{s}");
        }
        for s in [None, Some(400), Some(403), Some(409), Some(422), Some(499)] {
            assert!(!is_transient(&e(s)), "{s:?}");
        }
    }

    #[test]
    fn a_failed_write_without_a_restore_is_not_retried() {
        let api = FakeApi::github_empty();
        api.fail_send_times("PATCH", "repos/{owner}/{repo}", 502, 1);
        let e =
            run(&opts(Mode::Apply), &api, &FakeLabels::with(&[]), &mut Vec::new(), &mut Vec::new())
                .unwrap_err();
        assert!(e.to_string().contains("failed: HTTP 502"), "{e}");
        assert_eq!(api.writes().iter().filter(|(m, _)| m == "PATCH").count(), 1);
    }

    #[test]
    fn a_failed_write_403_is_a_clear_error() {
        let api = FakeApi::github_empty();
        api.fail_writes_with(403);
        let labels = FakeLabels::with(&[]);
        let e =
            run(&opts(Mode::Apply), &api, &labels, &mut Vec::new(), &mut Vec::new()).unwrap_err();
        assert!(e.to_string().contains("Administration: write"), "{e}");
    }
}
