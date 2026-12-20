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
use super::gitlab::is_role_entry;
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
/// A 409 on the retry or on the restore, with the host showing the write's own
/// levels, means an earlier attempt landed: that is a success.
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
    // A 4xx (a missing permission, a rejected body) or a CLI/auth error fails
    // the same way again, and the restore below is a second attempt of its
    // own. A rate limit, 5xx or timeout may clear, so it is retried once.
    if is_transient(&last) {
        // Best-effort: a broken stderr must not skip the restore below.
        let _ = writeln!(err, "warning: {} failed ({last}); retrying once", w.describe);
        match send() {
            Ok(_) => return Ok(()),
            // A conflict on the retry means the first attempt landed after
            // all, if the host shows the write's own levels: nothing to undo.
            Err(e) if e.status == Some(409) && landed(&api.get(&restore.check), restore) => {
                let _ = writeln!(
                    err,
                    "warning: the retry was refused ({e}): the first attempt had landed and \
                     {} is protected at the planned access levels; run `stibbons setup platform --check` to confirm",
                    restore.subject
                );
                return Ok(());
            }
            Err(e) => (last, failed) = (e, "failed twice"),
        }
    }
    let mut msg = format!("{} {failed}: {last}", w.describe);
    let restored = api.send(w.method, &w.path, Some(&restore.body));
    // A failed call may still have landed (a timeout, a 5xx after the write),
    // so report what the host shows, not what the calls implied. One read
    // serves both the landed verdict and the report, so they cannot disagree.
    let reread = api.get(&restore.check);
    // The same rule after the restore: a status-less failure, or a 5xx, may
    // have landed, and the restore then conflicts with it.
    if let Err(e) = &restored
        && e.status == Some(409)
        && landed(&reread, restore)
    {
        let _ = writeln!(
            err,
            "warning: {msg}\nwarning: the restore was refused ({e}): an earlier attempt had \
             landed and {} is protected at the planned access levels; run `stibbons setup platform --check` to \
             confirm",
            restore.subject
        );
        return Ok(());
    }
    // Only now: a write that landed had the permission the hint says it lacks.
    push_403_hint(&mut msg, api.program(), &last);
    match (&restored, &reread) {
        // Accepted, yet absent: do not claim it was restored.
        (Ok(_), Ok(None)) => {
            let _ = write!(
                msg,
                "\n  the restore of {} was accepted, but the host does not show it",
                restore.restores
            );
        }
        (Ok(_), read) => {
            // Unreadable afterwards: accepted, but not confirmed.
            let lead = if read.is_ok() {
                "restored"
            } else {
                "the restore was accepted but not confirmed:"
            };
            let _ = write!(
                msg,
                "\n  {lead} {} as read while planning (changes made on the host since then \
                 are not kept)",
                restore.restores
            );
            if !restore.lost.is_empty() {
                let _ = write!(msg, "; not restored: {}", restore.lost.join(", "));
            }
        }
        (Err(e), _) => {
            let _ = write!(msg, "\n  the restore also failed: {e}");
        }
    }
    let unprotected = match reread {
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
            // After a restore that succeeded, or one refused with a 409 (the
            // host only refuses to protect a branch that is already
            // protected), the branch is most likely protected: say it is
            // unconfirmed rather than that it is not.
            let conflict = matches!(&restored, Err(e) if e.status == Some(409));
            if restored.is_ok() || conflict {
                msg.push_str("; run `stibbons setup platform --check` to confirm its protection");
            }
            restored.is_err() && !conflict
        }
    };
    if unprotected && let Some(note) = &w.on_fail {
        let _ = write!(msg, "\n  {note}");
    }
    Err(msg.into())
}

/// True when `read` (of `restore.check`) shows each of `restore.landed`'s
/// lists as exactly that one role level: the failed write is what is there.
/// An unreadable or absent resource, or an empty `landed`, is not proof.
fn landed(read: &Result<Option<serde_json::Value>, ApiError>, restore: &super::Restore) -> bool {
    let Ok(Some(have)) = read else {
        return false;
    };
    !restore.landed.is_empty()
        && restore.landed.iter().all(|(field, level)| {
            have.get(field).and_then(serde_json::Value::as_array).is_some_and(|entries| {
                matches!(entries.as_slice(), [e] if is_role_entry(e)
                    && e.get("access_level").and_then(serde_json::Value::as_u64) == Some(*level))
            })
        })
}

/// True for a failure a retry could get past: a rate limit, a server error,
/// or a status-less timeout or spawn hiccup, as [`ApiError`] records it.
const fn is_transient(e: &ApiError) -> bool {
    e.transient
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
        let e = ApiError::http(403, "HTTP 403");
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
    fn a_timed_out_reprotect_is_retried() {
        let api = gitlab_push_drift();
        api.fail_send_timeout("POST", GL_PROTECT, false, 1);
        let (r, err) = gitlab_apply(&api);
        assert_eq!(r, Ok(false));
        assert!(err.contains("failed (glab timed out); retrying once"), "{err}");
        assert_eq!(protect_posts(&api), 2);
        assert_eq!(api.get(GL_MAIN).unwrap().unwrap()["push_access_levels"][0]["access_level"], 0);
    }

    #[test]
    fn a_timed_out_reprotect_that_landed_is_a_success_not_a_failure() {
        // The first POST lands but times out; the retry conflicts with it.
        let api = gitlab_push_drift();
        api.fail_send_timeout("POST", GL_PROTECT, true, 1);
        let (r, err) = gitlab_apply(&api);
        assert_eq!(r, Ok(false));
        assert!(
            err.contains("the retry was refused (HTTP 409): the first attempt had landed"),
            "{err}"
        );
        assert_eq!(protect_posts(&api), 2);
        // The first POST's protection stands: the spec's levels, not the old ones.
        let main = api.get(GL_MAIN).unwrap().unwrap();
        assert_eq!(main["push_access_levels"], json!([{"access_level": 0}]));
        assert_eq!(main["merge_access_levels"], json!([{"access_level": 40}]));
    }

    #[test]
    fn a_reprotect_that_times_out_twice_is_restored() {
        let api = gitlab_push_drift();
        api.fail_send_timeout("POST", GL_PROTECT, false, 2);
        let (r, err) = gitlab_apply(&api);
        let e = r.unwrap_err();
        assert!(err.contains("failed (glab timed out); retrying once"), "{err}");
        assert!(e.contains("protect branch main failed twice: glab timed out"), "{e}");
        assert!(e.contains("restored the previous protection of `main`"), "{e}");
        assert_eq!(protect_posts(&api), 3);
        assert_eq!(api.get(GL_MAIN).unwrap().unwrap()["push_access_levels"][0]["access_level"], 40);
    }

    #[test]
    fn a_reprotect_the_host_timed_out_is_retried() {
        // HTTP 408 is the host's form of the timeout `CliApi` reports locally.
        let api = gitlab_push_drift();
        api.fail_send_times("POST", GL_PROTECT, 408, 1);
        let (r, err) = gitlab_apply(&api);
        assert_eq!(r, Ok(false));
        assert!(err.contains("failed (HTTP 408); retrying once"), "{err}");
        assert_eq!(protect_posts(&api), 2);
        assert_eq!(api.get(GL_MAIN).unwrap().unwrap()["push_access_levels"][0]["access_level"], 0);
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
        api.fail_send_after_landing("POST", GL_PROTECT, Some(504), 1);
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

    #[cfg(unix)]
    #[test]
    fn a_landed_send_with_an_unreadable_echo_is_a_success() {
        // A real `CliApi`: the host accepts the write (exit 0) but echoes
        // something that is not JSON. That is a landed write — no warning, no
        // retry, no restore — so the CLI is run exactly once.
        let (dir, api) = crate::platform::api::stub_cli(
            r#"echo call >> "$(dirname "$0")/calls"; echo 'not json'; exit 0"#,
        );
        let mut err = Vec::new();
        let r = apply_write(&reprotect_main(), &api, &mut err).map_err(|e| e.to_string());
        assert_eq!(r, Ok(()));
        assert_eq!(String::from_utf8(err).unwrap(), "", "no warning");
        let calls = std::fs::read_to_string(dir.path().join("calls")).unwrap();
        assert_eq!(calls.lines().count(), 1, "one send, no retry or restore: {calls:?}");
    }

    /// A host that answers sends from a script, and every read with `read`.
    struct Scripted {
        sends: std::cell::RefCell<Vec<Result<Value, ApiError>>>,
        read: Result<Option<Value>, ApiError>,
        reads: std::cell::Cell<usize>,
    }

    impl Scripted {
        fn new(sends: Vec<Result<Value, ApiError>>, read: Result<Option<Value>, ApiError>) -> Self {
            Self { sends: std::cell::RefCell::new(sends), read, reads: std::cell::Cell::new(0) }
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
            self.reads.set(self.reads.get() + 1);
            self.read.clone()
        }
        fn send(&self, _: &str, _: &str, _: Option<&Value>) -> Result<Value, ApiError> {
            self.sends.borrow_mut().remove(0)
        }
    }

    fn http(s: u16) -> ApiError {
        ApiError::http(s, format!("HTTP {s}"))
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
                landed: vec![("push_access_levels".into(), 0), ("merge_access_levels".into(), 40)],
            }),
        }
    }

    /// `main` as the host shows it, with these push and merge entries.
    fn main_with(push: &Value, merge: &Value) -> Value {
        json!({"name": "main", "push_access_levels": push, "merge_access_levels": merge})
    }

    #[test]
    fn a_retry_conflict_at_other_levels_is_not_taken_as_landed() {
        // Re-protect 502, retry 409: the branch is protected, but not at the
        // planned levels, so something else protected it. The restore is sent
        // (and conflicts too), and the run fails.
        let api = Scripted::new(
            vec![Err(http(502)), Err(http(409)), Err(http(409))],
            Ok(Some(main_with(&json!([{"access_level": 40}]), &json!([{"access_level": 40}])))),
        );
        let mut err = Vec::new();
        let e = apply_write(&reprotect_main(), &api, &mut err).unwrap_err().to_string();
        assert!(api.all_sent(), "the restore was sent");
        assert!(e.contains("failed twice: HTTP 409"), "{e}");
        assert!(e.contains("the restore also failed: HTTP 409"), "{e}");
        assert!(e.contains("branch `main` is protected on the host now"), "{e}");
        let err = String::from_utf8(err).unwrap();
        assert!(!err.contains("had landed"), "{err}");
    }

    #[test]
    fn landed_needs_exactly_the_planned_role_level_in_every_list() {
        let restore = reprotect_main().restore.unwrap();
        let at = |push: &Value, merge: &Value| landed(&Ok(Some(main_with(push, merge))), &restore);
        let planned = json!([{"access_level": 0}]);
        let maint = json!([{"access_level": 40}]);
        assert!(at(&planned, &maint));
        // Wrong push level; a principal beside the planned role; a second role;
        // a missing list.
        assert!(!at(&maint, &maint));
        assert!(!at(&json!([{"access_level": 0}, {"access_level": 0, "user_id": 7}]), &maint));
        assert!(!at(&planned, &json!([{"access_level": 40}, {"access_level": 30}])));
        assert!(!at(&planned, &Value::Null));
        // Absent, unreadable, or nothing to compare: never proof.
        assert!(!landed(&Ok(None), &restore));
        assert!(!landed(&Err(http(502)), &restore));
        let mut empty = restore.clone();
        empty.landed.clear();
        assert!(!landed(&Ok(Some(main_with(&planned, &maint))), &empty));
    }

    #[test]
    fn a_status_less_reprotect_that_landed_is_a_success_not_a_failure() {
        // The re-protect lands but the CLI reports no status, so there is no
        // retry; the restore then conflicts with the spec's own protection.
        let api = gitlab_push_drift();
        api.fail_send_after_landing("POST", GL_PROTECT, None, 1);
        let (r, err) = gitlab_apply(&api);
        assert_eq!(r, Ok(false));
        assert!(!err.contains("retrying"), "{err}");
        assert!(err.contains("protect branch main failed: glab failed"), "{err}");
        assert!(
            err.contains("the restore was refused (HTTP 409): an earlier attempt had landed"),
            "{err}"
        );
        assert_eq!(protect_posts(&api), 2);
        assert!(err.contains("branch `main` is protected at the planned access levels"), "{err}");
        // The spec's protection stands; the restore did not replace it.
        let main = api.get(GL_MAIN).unwrap().unwrap();
        assert_eq!(main["push_access_levels"], json!([{"access_level": 0}]));
        assert_eq!(main["merge_access_levels"], json!([{"access_level": 40}]));
    }

    #[test]
    fn a_landed_403_carries_no_permission_hint() {
        // A 403 whose write landed anyway: the restore conflicts with it.
        let api = Scripted::new(
            vec![Err(http(403)), Err(http(409))],
            Ok(Some(main_with(&json!([{"access_level": 0}]), &json!([{"access_level": 40}])))),
        );
        let mut err = Vec::new();
        apply_write(&reprotect_main(), &api, &mut err).unwrap();
        let err = String::from_utf8(err).unwrap();
        assert!(err.contains("an earlier attempt had landed"), "{err}");
        assert!(!err.contains("lacks permission"), "{err}");
        // One read decides the verdict; no second read to disagree with it.
        assert_eq!(api.reads.get(), 1);
    }

    #[test]
    fn a_restore_conflict_on_an_unreadable_host_is_not_reported_unprotected() {
        // Re-protect 502, retry 409, restore 409, and every read fails: the
        // 409s say the branch is protected, so it must not be called
        // UNPROTECTED, nor taken as landed (its levels are unknown).
        let api =
            Scripted::new(vec![Err(http(502)), Err(http(409)), Err(http(409))], Err(http(502)));
        let e = apply_write(&reprotect_main(), &api, &mut Vec::new()).unwrap_err().to_string();
        assert!(api.all_sent());
        assert!(e.contains("the restore also failed: HTTP 409"), "{e}");
        assert!(
            e.contains(
                "could not re-read branch `main`: HTTP 502; run `stibbons setup platform \
                 --check` to confirm its protection"
            ),
            "{e}"
        );
        assert!(!e.contains("UNPROTECTED"), "{e}");
    }

    #[test]
    fn a_restore_conflict_at_other_levels_is_still_a_failure() {
        // A 403 that had landed with other levels than the plan's (scripted
        // here): the restore's 409 is not proof the plan was applied.
        let api = Scripted::new(
            vec![Err(http(403)), Err(http(409))],
            Ok(Some(main_with(&json!([{"access_level": 30}]), &json!([{"access_level": 40}])))),
        );
        let e = apply_write(&reprotect_main(), &api, &mut Vec::new()).unwrap_err().to_string();
        assert!(e.contains("the restore also failed: HTTP 409"), "{e}");
        assert!(e.contains("is protected on the host now"), "{e}");
        // The report and the landed verdict come from the same read.
        assert_eq!(api.reads.get(), 1);
    }

    #[test]
    fn an_accepted_restore_that_did_not_land_is_not_reported_restored() {
        let api = gitlab_push_drift();
        // The re-protect is refused, then the restore is accepted but never lands.
        api.fail_send_times("POST", GL_PROTECT, 403, 1);
        api.succeed_without_landing("POST", GL_PROTECT, 1);
        let (r, _) = gitlab_apply(&api);
        let e = r.unwrap_err();
        assert_eq!(protect_posts(&api), 2);
        assert!(
            e.contains(
                "the restore of the previous protection of `main` (push maintainer, \
                 merge maintainer"
            ) && e.contains("was accepted, but the host does not show it"),
            "{e}"
        );
        assert!(!e.contains("restored the previous"), "{e}");
        // Nothing landed, so there is no partial restore to qualify.
        assert!(!e.contains("not restored:"), "{e}");
        assert!(e.contains("branch `main` is now UNPROTECTED"), "{e}");
        assert_eq!(api.get(GL_MAIN).unwrap(), None);
    }

    #[test]
    fn the_restore_message_says_it_put_back_the_planning_time_state() {
        let api = gitlab_push_drift();
        api.fail_send_times("POST", GL_PROTECT, 403, 1);
        let e = gitlab_apply(&api).0.unwrap_err();
        assert!(
            e.contains("as read while planning (changes made on the host since then are not kept)"),
            "{e}"
        );
    }

    #[test]
    fn settings_the_spec_does_not_manage_reach_the_host() {
        // Through the re-protect, and through the restore: the fake stores
        // both fields, so this proves the bodies carry them.
        for restore in [false, true] {
            let api = gitlab_push_drift();
            api.edit(GL_MAIN, |b| {
                b["unprotect_access_levels"] = json!([{"access_level": 60}]);
                b["code_owner_approval_required"] = json!(true);
            });
            if restore {
                api.fail_send_times("POST", GL_PROTECT, 403, 1);
            }
            let (r, _) = gitlab_apply(&api);
            assert_eq!(r.is_err(), restore, "{r:?}");
            let main = api.get(GL_MAIN).unwrap().expect("main is protected");
            assert_eq!(main["unprotect_access_levels"], json!([{"access_level": 60}]), "{restore}");
            assert_eq!(main["code_owner_approval_required"], true, "{restore}");
        }
    }

    #[test]
    fn the_fake_runs_queued_outcomes_in_order() {
        let api = FakeApi::gitlab_empty();
        api.fail_send_times("POST", GL_PROTECT, 502, 2);
        api.succeed_without_landing("POST", GL_PROTECT, 1);
        let body = json!({"name": "main", "push_access_level": 40, "merge_access_level": 40});
        let status = || api.send("POST", GL_PROTECT, Some(&body)).map_err(|e| e.status);
        assert_eq!(status(), Err(Some(502)));
        assert_eq!(status(), Err(Some(502)));
        assert_eq!(api.get(GL_MAIN).unwrap(), None);
        // Accepted, but not landed.
        assert_eq!(status(), Ok(Value::Null));
        assert_eq!(api.get(GL_MAIN).unwrap(), None);
        // The queue is used up: this one lands.
        assert_eq!(status(), Ok(Value::Null));
        assert!(api.get(GL_MAIN).unwrap().is_some());
    }

    #[test]
    fn a_reprotect_accepted_without_landing_leaves_the_branch_unprotected() {
        // The hook on its own: a send that reports success but changes nothing.
        let api = gitlab_push_drift();
        api.succeed_without_landing("POST", GL_PROTECT, 1);
        assert_eq!(gitlab_apply(&api).0, Ok(false));
        assert_eq!(api.get(GL_MAIN).unwrap(), None);
        // Queued outcomes are used up: the next send lands.
        api.send("POST", GL_PROTECT, Some(&json!({"name": "main"}))).unwrap();
        assert!(api.get(GL_MAIN).unwrap().is_some());
    }

    #[test]
    fn a_retry_conflict_with_nothing_on_the_host_still_restores() {
        // Re-protect 502, retry 409 (but the branch is absent), restore OK.
        let api = Scripted::new(vec![Err(http(502)), Err(http(409)), Ok(Value::Null)], Ok(None));
        let e = apply_write(&reprotect_main(), &api, &mut Vec::new()).unwrap_err().to_string();
        assert!(api.all_sent(), "all three sends were made");
        assert!(e.contains("failed twice: HTTP 409"), "{e}");
        // The restore was accepted, but the host shows nothing: not "restored".
        assert!(e.contains("was accepted, but the host does not show it"), "{e}");
        assert!(!e.contains("restored the previous"), "{e}");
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
        assert!(
            e.contains(
                "the restore was accepted but not confirmed: the previous protection of `main`"
            ),
            "{e}"
        );
        assert!(!e.contains("restored the previous"), "{e}");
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
        assert!(
            e.contains(
                "the restore was accepted but not confirmed: the previous protection of `main`"
            ),
            "{e}"
        );
        assert!(!e.contains("restored the previous"), "{e}");
        assert!(e.contains("could not re-read branch `main`: HTTP 502"), "{e}");
        assert!(e.contains("--check` to confirm its protection"), "{e}");
        assert!(
            e.contains("are not kept); not restored: 1 push user/group/deploy-key grant(s)"),
            "{e}"
        );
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
    fn rate_limits_server_errors_and_transient_status_less_failures_are_transient() {
        for s in [408, 425, 429, 500, 502, 503] {
            assert!(is_transient(&ApiError::http(s, "")), "{s}");
        }
        for s in [400, 403, 409, 422, 499] {
            assert!(!is_transient(&ApiError::http(s, "")), "{s}");
        }
        assert!(is_transient(&ApiError::transient("timed out")));
        assert!(!is_transient(&ApiError::permanent("not logged in")));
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
