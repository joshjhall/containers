//! In-memory stand-ins for the host API and the label backend.
//!
//! [`FakeApi`] models just enough REST behavior (create, merge-update,
//! replace, delete) that applying a plan to it converges: a second plan
//! against the same fake must come back clean.

use std::cell::RefCell;
use std::collections::{BTreeMap, VecDeque};

use serde_json::{Value, json};

use super::api::{ApiError, HostApi};
use super::encode_segment;
use crate::labels::LabelDef;
use crate::labels::backend::LabelBackend;

const RULESETS: &str = "repos/{owner}/{repo}/rulesets";
const RULESET_LIST: &str = "repos/{owner}/{repo}/rulesets?per_page=100";

/// A scripted outcome for the next `left` sends of one `(method, path)`.
/// Outcomes queued for the same key run in the order they were queued.
#[derive(Clone, Copy)]
struct FailSend {
    /// `None` is a CLI failure that reported no HTTP status.
    status: Option<u16>,
    /// For a `None` status: a timeout (retryable) rather than a CLI error.
    timed_out: bool,
    left: usize,
    /// Apply the write, then report the failure (the response was lost).
    /// Whether that failure is retryable is `status`/`timed_out`'s call.
    landed: bool,
    /// Report success without applying the write (`status` is ignored).
    dropped: bool,
}

/// A fake REST host.
#[derive(Default)]
pub struct FakeApi {
    program: &'static str,
    state: RefCell<BTreeMap<String, Value>>,
    writes: RefCell<Vec<(String, String)>>,
    fail_writes: RefCell<Option<u16>>,
    fail_gets: RefCell<BTreeMap<String, u16>>,
    fail_sends: RefCell<BTreeMap<(String, String), VecDeque<FailSend>>>,
}

impl FakeApi {
    fn with(program: &'static str, entries: &[(&str, Value)]) -> Self {
        let api = Self { program, ..Self::default() };
        for (k, v) in entries {
            api.state.borrow_mut().insert((*k).to_string(), v.clone());
        }
        api
    }

    /// A GitHub repo with permissive merge settings and no rulesets.
    pub fn github_empty() -> Self {
        Self::with(
            "gh",
            &[
                (
                    "repos/{owner}/{repo}",
                    json!({"allow_squash_merge": true, "allow_merge_commit": true,
                           "allow_rebase_merge": true, "delete_branch_on_merge": false}),
                ),
                (RULESET_LIST, json!([])),
            ],
        )
    }

    /// A GitLab project with a `main` default branch, nothing protected and no
    /// approval rules.
    pub fn gitlab_empty() -> Self {
        Self::with(
            "glab",
            &[
                ("projects/:id", json!({"default_branch": "main", "merge_method": "merge"})),
                ("projects/:id/approval_rules", json!([])),
            ],
        )
    }

    fn converge(self, host: crate::labels::Platform) -> Self {
        let (settings, _) = super::load_specs(host).unwrap();
        let mut plan = super::Plan::default();
        match host {
            crate::labels::Platform::GitHub => {
                super::github::plan(&settings, &self, std::path::Path::new("/x"), &mut plan)
                    .unwrap();
            }
            crate::labels::Platform::GitLab => {
                super::gitlab::plan(&settings, &self, &mut plan).unwrap();
            }
        }
        for action in plan.actions {
            if let super::Action::Api(w) = action {
                self.send(w.method, &w.path, w.body.as_ref()).unwrap();
            }
        }
        self.clear_writes();
        self
    }

    /// [`Self::github_empty`] with the spec applied.
    pub fn github_converged() -> Self {
        Self::github_empty().converge(crate::labels::Platform::GitHub)
    }

    /// [`Self::gitlab_empty`] with the spec applied.
    pub fn gitlab_converged() -> Self {
        Self::gitlab_empty().converge(crate::labels::Platform::GitLab)
    }

    /// Mutate the stored resource at `path`.
    pub fn edit(&self, path: &str, f: impl FnOnce(&mut Value)) {
        f(self.state.borrow_mut().get_mut(path).unwrap_or_else(|| panic!("no {path}")));
    }

    /// Store `value` at `path`.
    pub fn set(&self, path: &str, value: Value) {
        self.state.borrow_mut().insert(path.to_string(), value);
    }

    /// Writes issued so far, as `(method, path)`.
    pub fn writes(&self) -> Vec<(String, String)> {
        self.writes.borrow().clone()
    }

    /// Forget the write log.
    pub fn clear_writes(&self) {
        self.writes.borrow_mut().clear();
    }

    fn queue(&self, method: &str, path: &str, f: FailSend) {
        assert!(f.left > 0, "queue at least one send for {method} {path}");
        let key = (method.to_string(), path.to_string());
        self.fail_sends.borrow_mut().entry(key).or_default().push_back(f);
    }

    /// Make every write fail with HTTP `status`.
    pub fn fail_writes_with(&self, status: u16) {
        *self.fail_writes.borrow_mut() = Some(status);
    }

    /// Make the next `times` sends of `method path` fail with HTTP `status`.
    pub fn fail_send_times(&self, method: &str, path: &str, status: u16, times: usize) {
        let f = FailSend {
            status: Some(status),
            timed_out: false,
            left: times,
            landed: false,
            dropped: false,
        };
        self.queue(method, path, f);
    }

    /// Like [`Self::fail_send_times`], but each failing send is applied first,
    /// as when a write lands and the response is lost. A `None` status is a
    /// permanent CLI failure that reported none; for a landed timeout use
    /// [`Self::fail_send_timeout`].
    pub fn fail_send_after_landing(
        &self,
        method: &str,
        path: &str,
        status: Option<u16>,
        times: usize,
    ) {
        let f = FailSend { status, timed_out: false, left: times, landed: true, dropped: false };
        self.queue(method, path, f);
    }

    /// Make the next `times` sends of `method path` fail with no HTTP status,
    /// as when the CLI itself errors (not logged in, unparsable output).
    pub fn fail_send_statusless(&self, method: &str, path: &str, times: usize) {
        let f =
            FailSend { status: None, timed_out: false, left: times, landed: false, dropped: false };
        self.queue(method, path, f);
    }

    /// Make the next `times` sends of `method path` time out with no HTTP
    /// status; `landed` applies each write first, as when only the response
    /// was lost.
    pub fn fail_send_timeout(&self, method: &str, path: &str, landed: bool, times: usize) {
        let f = FailSend { status: None, timed_out: true, left: times, landed, dropped: false };
        self.queue(method, path, f);
    }

    /// Make the next `times` sends of `method path` report success without
    /// applying anything, as when a host accepts a write that never lands.
    pub fn succeed_without_landing(&self, method: &str, path: &str, times: usize) {
        let f =
            FailSend { status: None, timed_out: false, left: times, landed: false, dropped: true };
        self.queue(method, path, f);
    }

    /// Make `GET path` fail with HTTP `status`.
    pub fn fail_get_with(&self, path: &str, status: u16) {
        self.fail_gets.borrow_mut().insert(path.to_string(), status);
    }
}

fn merge(into: &mut Value, body: &Value) {
    if let (Some(dst), Some(src)) = (into.as_object_mut(), body.as_object()) {
        for (k, v) in src {
            dst.insert(k.clone(), v.clone());
        }
    }
}

impl HostApi for FakeApi {
    fn program(&self) -> &str {
        self.program
    }

    fn get(&self, path: &str) -> Result<Option<Value>, ApiError> {
        if let Some(status) = self.fail_gets.borrow().get(path) {
            return Err(ApiError::http(*status, format!("HTTP {status}")));
        }
        Ok(self.state.borrow().get(path).cloned())
    }

    fn send(&self, method: &str, path: &str, body: Option<&Value>) -> Result<Value, ApiError> {
        self.writes.borrow_mut().push((method.to_string(), path.to_string()));
        if let Some(status) = *self.fail_writes.borrow() {
            return Err(ApiError::http(status, format!("HTTP {status}")));
        }
        let key = (method.to_string(), path.to_string());
        let fail = self.fail_sends.borrow_mut().get_mut(&key).and_then(|q| {
            let f = *q.front()?;
            if f.left <= 1 {
                q.pop_front();
            } else if let Some(front) = q.front_mut() {
                front.left -= 1;
            }
            (f.left > 0).then_some(f)
        });
        if let Some(f) = fail {
            if f.dropped {
                return Ok(Value::Null);
            }
            if f.landed {
                self.write(method, path, body)?;
            }
            return Err(match f.status {
                Some(s) => ApiError::http(s, format!("HTTP {s}")),
                None if f.timed_out => ApiError::transient("glab timed out"),
                None => ApiError::permanent("glab failed"),
            });
        }
        self.write(method, path, body)
    }
}

impl FakeApi {
    fn write(&self, method: &str, path: &str, body: Option<&Value>) -> Result<Value, ApiError> {
        let body = body.cloned().unwrap_or(Value::Null);
        let mut state = self.state.borrow_mut();
        match (method, path) {
            ("POST", RULESETS) => {
                let mut rs = body;
                rs["id"] = json!(1);
                let summary = json!({"id": 1, "name": rs["name"], "source_type": "Repository"});
                state.insert(format!("{RULESETS}/1"), rs);
                state.get_mut(RULESET_LIST).unwrap().as_array_mut().unwrap().push(summary);
            }
            ("PUT", p) if p.starts_with(RULESETS) => {
                let mut rs = body;
                rs["id"] = json!(1);
                state.insert(p.to_string(), rs);
            }
            ("POST", "projects/:id/protected_branches") => {
                let name = body["name"].as_str().unwrap().to_string();
                let at = format!("projects/:id/protected_branches/{}", encode_segment(&name));
                // GitLab refuses to protect a branch twice.
                if state.contains_key(&at) {
                    return Err(ApiError::http(409, "HTTP 409"));
                }
                let mut branch = json!({
                    "name": name,
                    "push_access_levels": [{"access_level": body["push_access_level"]}],
                    "merge_access_levels": [{"access_level": body["merge_access_level"]}],
                    "allow_force_push": body["allow_force_push"],
                });
                // Stored only when sent, as GitLab reports its defaults.
                if let Some(l) = body.get("unprotect_access_level") {
                    branch["unprotect_access_levels"] = json!([{"access_level": l}]);
                }
                if let Some(v) = body.get("code_owner_approval_required") {
                    branch["code_owner_approval_required"] = v.clone();
                }
                state.insert(at, branch);
            }
            ("POST", "projects/:id/approval_rules") => {
                let mut rule = body;
                rule["id"] = json!(7);
                state.get_mut(path).unwrap().as_array_mut().unwrap().push(rule);
            }
            ("PUT", p) if p.starts_with("projects/:id/approval_rules/") => {
                let list = state.get_mut("projects/:id/approval_rules").unwrap();
                merge(&mut list[0], &body);
            }
            ("DELETE", p) => {
                state.remove(p);
            }
            (_, p) => {
                let entry = state.entry(p.to_string()).or_insert_with(|| json!({}));
                merge(entry, &body);
            }
        }
        Ok(Value::Null)
    }
}

/// A fake label backend.
#[derive(Default)]
pub struct FakeLabels {
    remote: RefCell<BTreeMap<String, (String, String)>>,
    writes: RefCell<Vec<String>>,
}

impl FakeLabels {
    /// Start with these `(name, color, description)` labels.
    pub fn with(labels: &[(&str, &str, &str)]) -> Self {
        let f = Self::default();
        for (n, c, d) in labels {
            f.remote.borrow_mut().insert((*n).to_string(), ((*c).to_string(), (*d).to_string()));
        }
        f
    }

    /// Label names written so far.
    pub fn writes(&self) -> Vec<String> {
        self.writes.borrow().clone()
    }

    /// Forget the write log.
    pub fn clear_writes(&self) {
        self.writes.borrow_mut().clear();
    }

    fn put(&self, label: &LabelDef) {
        self.writes.borrow_mut().push(label.name.clone());
        self.remote
            .borrow_mut()
            .insert(label.name.clone(), (label.color.clone(), label.description.clone()));
    }
}

impl LabelBackend for FakeLabels {
    fn list(&self) -> Result<BTreeMap<String, (String, String)>, Box<dyn std::error::Error>> {
        Ok(self.remote.borrow().clone())
    }

    fn create(&self, label: &LabelDef) -> Result<(), Box<dyn std::error::Error>> {
        self.put(label);
        Ok(())
    }

    fn update(&self, label: &LabelDef) -> Result<(), Box<dyn std::error::Error>> {
        self.put(label);
        Ok(())
    }
}
