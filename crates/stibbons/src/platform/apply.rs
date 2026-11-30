//! Executing a [`Plan`](super::Plan)'s writes: REST calls through
//! [`HostApi`], label changes through the labels backend.
//!
//! A write that removes host state before re-adding it (a GitLab protected
//! branch reset) carries a [`Restore`](super::Restore); [`apply_write`] retries it once on a
//! transient failure, then restores what planning read and re-reads the host so
//! the error reports what is actually there.

use std::fmt::Write as _;
use std::io::Write;

use super::api::{ApiError, HostApi};
use super::{Action, HostWrite};
use crate::labels::backend::LabelBackend;
use crate::labels::plan::LabelChange;

/// One line for the apply log.
pub(super) fn describe(action: &Action) -> String {
    match action {
        Action::Api(w) => w.describe.clone(),
        Action::Label(LabelChange::Create(l)) => format!("create label {}", l.name),
        Action::Label(LabelChange::Update { desired, .. }) => {
            format!("update label {}", desired.name)
        }
        Action::Label(LabelChange::Ok(l)) => format!("label {} unchanged", l.name),
    }
}

/// Send one planned write.
pub(super) fn apply(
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

/// Send one write. A write that carries a [`Restore`](super::Restore) is retried once on a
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

#[cfg(test)]
mod tests {
    use std::path::Path;

    use serde_json::{Value, json};

    use super::*;
    use crate::labels::{LabelDef, Platform};
    use crate::platform::test_fakes::{FakeApi, FakeLabels};
    use crate::platform::{Mode, Options, Restore, build_plan, load_specs, run};

    #[test]
    fn describe_names_each_action() {
        let label = |name: &str| LabelDef {
            name: name.into(),
            color: "0E8A16".into(),
            description: String::new(),
        };
        let api = Action::Api(HostWrite {
            method: "PATCH",
            path: "repos/{owner}/{repo}".into(),
            body: None,
            describe: "update repository settings".into(),
            on_fail: None,
            restore: None,
        });
        let update = Action::Label(LabelChange::Update {
            desired: label("type/bug"),
            color_changed: true,
            desc_changed: false,
        });
        assert_eq!(describe(&api), "update repository settings");
        assert_eq!(
            describe(&Action::Label(LabelChange::Create(label("type/feature")))),
            "create label type/feature"
        );
        assert_eq!(describe(&update), "update label type/bug");
        assert_eq!(
            describe(&Action::Label(LabelChange::Ok(label("effort/small")))),
            "label effort/small unchanged"
        );
    }

    fn opts(host: Platform) -> Options {
        Options {
            root: std::path::PathBuf::from("/nonexistent"),
            host,
            mode: Mode::Apply,
            allow_unverified: false,
        }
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
        let o = opts(Platform::GitLab);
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
        let o = opts(Platform::GitLab);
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
        let e = run(
            &opts(Platform::GitHub),
            &api,
            &FakeLabels::with(&[]),
            &mut Vec::new(),
            &mut Vec::new(),
        )
        .unwrap_err();
        assert!(e.to_string().contains("failed: HTTP 502"), "{e}");
        assert_eq!(api.writes().iter().filter(|(m, _)| m == "PATCH").count(), 1);
    }

    #[test]
    fn a_failed_write_403_is_a_clear_error() {
        let api = FakeApi::github_empty();
        api.fail_writes_with(403);
        let labels = FakeLabels::with(&[]);
        let e = run(&opts(Platform::GitHub), &api, &labels, &mut Vec::new(), &mut Vec::new())
            .unwrap_err();
        assert!(e.to_string().contains("Administration: write"), "{e}");
    }
}
