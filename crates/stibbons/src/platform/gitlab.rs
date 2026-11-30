//! GitLab: project merge settings, the protected default branch, and the
//! approval rule.
//!
//! Approval rules and push rules are paid-tier features: a 403/404 reading them
//! is a warning ("unavailable on this GitLab tier"), not drift.

use std::fmt::Write as _;

use serde_json::{Map, Value, json};

use super::api::HostApi;
use super::spec::SpecFile;
use super::{Action, HostWrite, Plan, Restore, Status, covers, diff_flat, encode_segment, show};

const PROJECT: &str = "projects/:id";
const PROTECTED: &str = "projects/:id/protected_branches";
const APPROVAL_RULES: &str = "projects/:id/approval_rules";
const PUSH_RULE: &str = "projects/:id/push_rule";

/// GitLab access-level names → numbers.
const LEVELS: &[(&str, u64)] =
    &[("no_access", 0), ("developer", 30), ("maintainer", 40), ("admin", 60)];

fn level(spec: &SpecFile, key: &str, v: Option<&Value>) -> Result<u64, String> {
    let name = v.and_then(Value::as_str).unwrap_or_default();
    LEVELS.iter().find(|(n, _)| *n == name).map(|(_, l)| *l).ok_or_else(|| {
        format!(
            "platform spec `{}`: `protected_branch.{key}` `{name}` is not a known access level",
            spec.name
        )
    })
}

fn level_name(l: u64) -> String {
    LEVELS
        .iter()
        .find(|(_, n)| *n == l)
        .map_or_else(|| l.to_string(), |(name, _)| (*name).to_string())
}

/// Plan the GitLab settings.
///
/// # Errors
///
/// Returns an error when a host read fails or the spec is malformed.
pub fn plan(
    spec: &SpecFile,
    api: &dyn HostApi,
    plan: &mut Plan,
) -> Result<(), Box<dyn std::error::Error>> {
    let project = api.get(PROJECT)?.ok_or_else(|| {
        format!(
            "`{} api {PROJECT}` returned 404: is the origin remote a GitLab project?",
            api.program()
        )
    })?;
    let fix = diff_flat(spec, spec.section("project")?, &project, "project", &[], plan);
    if !fix.is_empty() {
        let keys = fix.keys().cloned().collect::<Vec<_>>().join(", ");
        plan.write(
            "PUT",
            PROJECT.to_string(),
            Some(Value::Object(fix)),
            format!("update project settings ({keys})"),
        );
    }

    plan_protected_branch(spec, &project, api, plan)?;
    plan_approval_rule(spec, api, plan)
}

fn plan_protected_branch(
    spec: &SpecFile,
    project: &Value,
    api: &dyn HostApi,
    plan: &mut Plan,
) -> Result<(), Box<dyn std::error::Error>> {
    let pb = spec.section("protected_branch")?;
    let mut name = pb.get("name").and_then(Value::as_str).unwrap_or("DEFAULT_BRANCH").to_string();
    if name == "DEFAULT_BRANCH" {
        match project.get("default_branch").and_then(Value::as_str) {
            Some(b) if !b.is_empty() => name = b.to_string(),
            _ => {
                plan.warnings.push(
                    "the project has no default branch yet (no commits?): skipping the protected branch"
                        .to_string(),
                );
                return Ok(());
            }
        }
    }
    let push = level(spec, "push_access_level", pb.get("push_access_level"))?;
    let merge = level(spec, "merge_access_level", pb.get("merge_access_level"))?;
    let force = pb.get("allow_force_push").cloned().unwrap_or(Value::Bool(false));
    let resource = format!("protected branch {name}");
    let path = format!("{PROTECTED}/{}", encode_segment(&name));
    let create_body = json!({
        "name": name,
        "push_access_level": push,
        "merge_access_level": merge,
        "allow_force_push": force,
    });

    let Some(have) = api.get(&path)? else {
        plan.row(&resource, "", Status::Missing);
        plan.write(
            "POST",
            PROTECTED.to_string(),
            Some(create_body),
            format!("protect branch {name}"),
        );
        return Ok(());
    };

    let mut levels_drift = false;
    let mut extra_grants = 0;
    for (key, field, want) in [
        ("push_access_level", "push_access_levels", push),
        ("merge_access_level", "merge_access_levels", merge),
    ] {
        // Every entry counts: a user, group or deploy-key grant beside the
        // role level is access the spec does not give, so it is drift too.
        let grants = access_grants(have.get(field));
        extra_grants += grants.iter().filter(|g| g.contains(' ')).count();
        if grants == [level_name(want)] {
            plan.row(&resource, key, Status::Ok);
        } else {
            levels_drift = true;
            let have_s = if grants.is_empty() { "absent".to_string() } else { grants.join(" + ") };
            plan.row(&resource, key, Status::Drift { have: have_s, want: level_name(want) });
        }
    }
    let force_ok = have.get("allow_force_push").is_some_and(|h| covers(&force, h));
    if force_ok {
        plan.row(&resource, "allow_force_push", Status::Ok);
    } else {
        plan.row(
            &resource,
            "allow_force_push",
            Status::Drift { have: show(have.get("allow_force_push")), want: show(Some(&force)) },
        );
    }

    if levels_drift {
        // Free-tier GitLab cannot PATCH access levels, and POST on a protected
        // branch is a conflict: unprotect, then protect.
        plan.warnings.push(format!(
            "resetting the access levels of `{name}` unprotects it and then protects it \
             again; the branch is unprotected between those two calls"
        ));
        let restore = restore_body(&name, &path, &have, [push, merge]);
        let (reprotect, dropped_unprotect, dropped_roles) = reprotect_body(create_body, &have);
        let dropped = removal_note(extra_grants + dropped_unprotect, dropped_roles);
        plan.write(
            "DELETE",
            path,
            None,
            format!("unprotect branch {name} (to reset access levels{dropped})"),
        );
        plan.actions.push(Action::Api(HostWrite {
            method: "POST",
            path: PROTECTED.to_string(),
            body: Some(reprotect),
            describe: format!("protect branch {name}"),
            on_fail: Some(format!(
                "branch `{name}` is now UNPROTECTED (the previous step removed its protection); \
                 re-run `stibbons setup platform --apply` or protect it by hand"
            )),
            restore: Some(restore),
        }));
    } else if !force_ok {
        plan.write(
            "PATCH",
            path,
            Some(json!({"allow_force_push": force})),
            format!("update {resource}"),
        );
    }
    Ok(())
}

/// What the access-level reset removes, for the unprotect step's description.
fn removal_note(grants: usize, roles: usize) -> String {
    let mut note = String::new();
    if grants > 0 {
        let _ = write!(note, "; removes {grants} user/group/deploy-key grant(s)");
    }
    if roles > 0 {
        let _ = write!(note, "; drops {roles} unprotect role level(s) it cannot send back");
    }
    note
}

/// The re-protect body after an access-level reset: the spec's settings plus
/// the ones it does not manage (code-owner approval, the role allowed to
/// unprotect), so the reset changes only what drifted. Only one unprotect role
/// level can be sent, and no per-principal grant on Free: also returns how many
/// grants, and how many other unprotect role levels, the reset removes.
fn reprotect_body(mut body: Value, have: &Value) -> (Value, usize, usize) {
    if let Some(v) = have.get("code_owner_approval_required").filter(|v| v.is_boolean()) {
        body["code_owner_approval_required"] = v.clone();
    }
    let (roles, principals): (Vec<&Value>, Vec<&Value>) = have
        .get("unprotect_access_levels")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .partition(|e| is_role_entry(e));
    // The raw level, not a name: any level the host reported is sent back
    // unchanged; with several role entries the most restrictive (highest) wins.
    // Same rule as the restore, so the two bodies agree.
    let mut levels: Vec<u64> =
        roles.iter().filter_map(|e| e.get("access_level")?.as_u64()).collect();
    levels.sort_unstable();
    levels.dedup();
    let chosen = unprotect_level(&levels);
    if let Some(level) = chosen {
        body["unprotect_access_level"] = json!(level);
    }
    (body, principals.len(), levels.len() - usize::from(chosen.is_some()))
}

/// The protect body that puts back the protection `have` described, for when
/// the re-protect after an access-level reset fails. Only one role level per
/// list can be sent on Free: the most restrictive is restored and any other
/// role level is reported as not restored, as are per-principal grants. A push
/// or merge list with no role level is restored as `no_access` (fail closed)
/// rather than left to GitLab's default, which may be broader. `planned` is
/// the re-protect's `[push, merge]` levels, for [`Restore::landed`].
fn restore_body(name: &str, path: &str, have: &Value, planned: [u64; 2]) -> Restore {
    let mut body = json!({ "name": name });
    let mut restores = Vec::new();
    let mut lost = Vec::new();
    for (key, field, label) in [
        ("push_access_level", "push_access_levels", "push"),
        ("merge_access_level", "merge_access_levels", "merge"),
        ("unprotect_access_level", "unprotect_access_levels", "unprotect"),
    ] {
        let (roles, principals): (Vec<&Value>, Vec<&Value>) = have
            .get(field)
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
            .partition(|e| is_role_entry(e));
        let mut levels: Vec<u64> =
            roles.iter().filter_map(|e| e.get("access_level")?.as_u64()).collect();
        levels.sort_unstable();
        levels.dedup();
        let chosen = if key == "unprotect_access_level" {
            unprotect_level(&levels)
        } else {
            most_restrictive(&levels)
        };
        match chosen {
            Some(l) => {
                body[key] = json!(l);
                restores.push(format!("{label} {}", level_name(l)));
                for other in levels.iter().filter(|o| **o != l) {
                    lost.push(format!(
                        "{label} {} role level (only one role level can be restored; {} was)",
                        level_name(*other),
                        level_name(l)
                    ));
                }
            }
            // Fail closed: GitLab's default for an omitted level is maintainer,
            // which may be broader than the per-principal grants it replaces.
            None if key != "unprotect_access_level" => {
                body[key] = json!(0);
                restores.push(format!("{label} no_access instead of GitLab's default"));
            }
            // An absent unprotect list is GitLab's own default, not a loss;
            // `no_access` is not a valid unprotect level, so there is no
            // fail-closed value to send (and a lone `no_access` is a loss).
            None if !principals.is_empty() || !levels.is_empty() => {
                lost.push(format!(
                    "{label} role level (none to restore; GitLab's default applies, \
                     which may be broader)"
                ));
            }
            None => {}
        }
        if !principals.is_empty() {
            lost.push(format!("{} {label} user/group/deploy-key grant(s)", principals.len()));
        }
    }
    for key in ["allow_force_push", "code_owner_approval_required"] {
        if let Some(v) = have.get(key).filter(|v| v.is_boolean()) {
            body[key] = v.clone();
            restores.push(format!("{key} {v}"));
        }
    }
    // Never empty: push and merge always contribute.
    let restores = format!("the previous protection of `{name}` ({})", restores.join(", "));
    Restore {
        body,
        restores,
        lost,
        check: path.to_string(),
        subject: format!("branch `{name}`"),
        landed: vec![
            ("push_access_levels".into(), planned[0]),
            ("merge_access_levels".into(), planned[1]),
        ],
    }
}

/// The unprotect level to send for these role levels: the highest, skipping
/// `no_access`, which GitLab rejects as an unprotect level.
fn unprotect_level(levels: &[u64]) -> Option<u64> {
    levels.iter().copied().filter(|l| *l != 0).max()
}

/// The most restrictive of these role levels: `no_access` if present, else
/// the highest.
fn most_restrictive(levels: &[u64]) -> Option<u64> {
    if levels.contains(&0) { Some(0) } else { levels.iter().max().copied() }
}

/// True for an access entry that grants a role, not a user, group or key.
pub(super) fn is_role_entry(e: &Value) -> bool {
    ["user_id", "group_id", "deploy_key_id"].iter().all(|k| e.get(k).is_none_or(Value::is_null))
}

/// Every grant in an access-level list, sorted: a role level by name
/// (`maintainer`), anything else with its principal (`user 7: developer`).
fn access_grants(entries: Option<&Value>) -> Vec<String> {
    let mut grants: Vec<String> = entries
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .map(|e| {
            let level = e
                .get("access_level")
                .and_then(Value::as_u64)
                .map_or_else(|| "unknown".to_string(), level_name);
            let principal =
                [("user_id", "user"), ("group_id", "group"), ("deploy_key_id", "deploy key")]
                    .iter()
                    .find_map(|(k, label)| {
                        e.get(*k)
                            .filter(|v| !v.is_null())
                            .map(|v| format!("{label} {}", show(Some(v))))
                    });
            principal.map_or_else(|| level.clone(), |p| format!("{p}: {level}"))
        })
        .collect();
    grants.sort();
    grants.dedup();
    grants
}

/// The row for a section the host would not show.
fn unverified(status: Option<u16>) -> Status {
    let code = status.map_or_else(|| "404".to_string(), |s| s.to_string());
    Status::Unverified {
        reason: format!(
            "HTTP {code}: not available on this GitLab tier, or not readable with this token"
        ),
    }
}

fn plan_approval_rule(
    spec: &SpecFile,
    api: &dyn HostApi,
    plan: &mut Plan,
) -> Result<(), Box<dyn std::error::Error>> {
    let ar = spec.section("approval_rule")?;
    let name = ar.get("name").and_then(Value::as_str).unwrap_or("default");
    let resource = format!("approval rule {name}");
    let settings: Map<String, Value> = ar
        .iter()
        .filter(|(k, _)| !matches!(k.as_str(), "name" | "reject_unsigned_commits"))
        .map(|(k, v)| (k.clone(), v.clone()))
        .collect();

    match api.get(APPROVAL_RULES) {
        Err(e) if e.status == Some(403) => plan.row(&resource, "", unverified(e.status)),
        Err(e) => return Err(e.into()),
        Ok(None) => plan.row(&resource, "", unverified(None)),
        Ok(Some(list)) => {
            let found = list
                .as_array()
                .into_iter()
                .flatten()
                .find(|r| r.get("name").and_then(Value::as_str) == Some(name));
            match found {
                None => {
                    plan.row(&resource, "", Status::Missing);
                    let mut body = settings;
                    body.insert("name".into(), Value::String(name.to_string()));
                    plan.write(
                        "POST",
                        APPROVAL_RULES.to_string(),
                        Some(Value::Object(body)),
                        format!("create {resource}"),
                    );
                }
                Some(rule) => {
                    let fix = diff_flat(spec, &settings, rule, &resource, &[], plan);
                    if !fix.is_empty() {
                        let id = rule
                            .get("id")
                            .and_then(Value::as_u64)
                            .ok_or("approval rule has no id")?;
                        plan.write(
                            "PUT",
                            format!("{APPROVAL_RULES}/{id}"),
                            Some(Value::Object(fix)),
                            format!("update {resource}"),
                        );
                    }
                }
            }
        }
    }

    match ar.get("reject_unsigned_commits").and_then(Value::as_str) {
        Some("optional") | None => Ok(()),
        Some("required") => plan_push_rule(api, plan),
        Some(other) => Err(format!(
            "platform spec `{}`: `reject_unsigned_commits` must be `required` or `optional`, got `{other}`",
            spec.name
        )
        .into()),
    }
}

fn plan_push_rule(api: &dyn HostApi, plan: &mut Plan) -> Result<(), Box<dyn std::error::Error>> {
    let resource = "push rule";
    match api.get(PUSH_RULE) {
        Err(e) if e.status == Some(403) => plan.row(resource, "", unverified(e.status)),
        Err(e) => return Err(e.into()),
        // 404: push rules are not available here. A project without one
        // answers 200 with `null`.
        Ok(None) => plan.row(resource, "", unverified(None)),
        Ok(Some(Value::Null)) => {
            plan.row(resource, "", Status::Missing);
            plan.write(
                "POST",
                PUSH_RULE.to_string(),
                Some(json!({"reject_unsigned_commits": true})),
                "create push rule".into(),
            );
        }
        Ok(Some(rule)) => {
            if rule.get("reject_unsigned_commits") == Some(&Value::Bool(true)) {
                plan.row(resource, "reject_unsigned_commits", Status::Ok);
            } else {
                plan.row(
                    resource,
                    "reject_unsigned_commits",
                    Status::Drift {
                        have: show(rule.get("reject_unsigned_commits")),
                        want: "true".into(),
                    },
                );
                plan.write(
                    "PUT",
                    PUSH_RULE.to_string(),
                    Some(json!({"reject_unsigned_commits": true})),
                    "update push rule".into(),
                );
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::super::test_fakes::FakeApi;
    use super::*;

    fn spec() -> SpecFile {
        SpecFile::embedded(super::super::spec::GITLAB).unwrap()
    }

    fn plan_for(api: &FakeApi) -> Plan {
        let mut p = Plan::default();
        plan(&spec(), api, &mut p).unwrap();
        p
    }

    #[test]
    fn merge_method_is_per_repo() {
        let api = FakeApi::gitlab_empty();
        api.edit(PROJECT, |p| p["merge_method"] = json!("ff"));
        let p = plan_for(&api);
        let row = p.rows.iter().find(|r| r.setting == "merge_method").unwrap();
        assert_eq!(row.status, Status::PerRepo { have: "ff".into() });
        let put = p.actions.iter().find_map(|a| match a {
            Action::Api(w) if w.path == PROJECT => w.body.clone(),
            _ => None,
        });
        assert!(put.unwrap().get("merge_method").is_none());
    }

    #[test]
    fn missing_protected_branch_is_created_from_default_branch() {
        let p = plan_for(&FakeApi::gitlab_empty());
        assert!(
            p.rows
                .iter()
                .any(|r| r.resource == "protected branch main" && r.status == Status::Missing)
        );
    }

    #[test]
    fn access_level_drift_unprotects_then_protects_with_a_warning_note() {
        let api = FakeApi::gitlab_converged();
        api.edit("projects/:id/protected_branches/main", |b| {
            b["push_access_levels"] =
                json!([{"access_level": 40, "user_id": null}, {"access_level": 30, "user_id": 7}]);
        });
        let p = plan_for(&api);
        let row = p.rows.iter().find(|r| r.setting == "push_access_level").unwrap();
        assert_eq!(
            row.status,
            Status::Drift {
                have: "maintainer + user 7: developer".into(),
                want: "no_access".into()
            }
        );
        let methods: Vec<_> = p
            .actions
            .iter()
            .filter_map(|a| match a {
                Action::Api(w) => Some(w.method),
                Action::Label(_) => None,
            })
            .collect();
        assert_eq!(methods, ["DELETE", "POST"]);
        let Action::Api(post) = &p.actions[1] else { panic!() };
        assert!(post.on_fail.as_deref().unwrap().contains("UNPROTECTED"));
    }

    #[test]
    fn force_push_drift_alone_patches() {
        let api = FakeApi::gitlab_converged();
        api.edit("projects/:id/protected_branches/main", |b| b["allow_force_push"] = json!(true));
        let p = plan_for(&api);
        let Action::Api(w) = &p.actions[0] else { panic!() };
        assert_eq!(w.method, "PATCH");
    }

    #[test]
    fn approval_rules_403_is_unverified_not_drift() {
        let api = FakeApi::gitlab_converged();
        api.fail_get_with("projects/:id/approval_rules", 403);
        let p = plan_for(&api);
        assert_eq!(p.drift_count(), 0);
        assert_eq!(p.unverified_count(), 1);
        let row = p.rows.iter().find(|r| r.resource == "approval rule default").unwrap();
        assert!(
            matches!(&row.status, Status::Unverified { reason } if reason.contains("HTTP 403"))
        );
    }

    #[test]
    fn existing_approval_rule_count_is_per_repo() {
        let api = FakeApi::gitlab_converged();
        api.edit(APPROVAL_RULES, |l| l[0]["approvals_required"] = json!(2));
        let p = plan_for(&api);
        assert_eq!(p.drift_count(), 0);
        assert_eq!(p.actions, Vec::<Action>::new());
    }

    #[test]
    fn access_grants_name_every_principal() {
        let v = json!([{"access_level": 40}, {"access_level": 30, "group_id": 3, "user_id": null}]);
        assert_eq!(access_grants(Some(&v)), ["group 3: developer", "maintainer"]);
    }

    #[test]
    fn a_user_push_grant_beside_no_access_is_drift_and_is_reported_dropped() {
        let api = FakeApi::gitlab_converged();
        api.edit("projects/:id/protected_branches/main", |b| {
            b["push_access_levels"] =
                json!([{"access_level": 0, "user_id": null}, {"access_level": 30, "user_id": 7}]);
        });
        let p = plan_for(&api);
        let row = p.rows.iter().find(|r| r.setting == "push_access_level").unwrap();
        assert_eq!(
            row.status,
            Status::Drift {
                have: "no_access + user 7: developer".into(),
                want: "no_access".into()
            }
        );
        let Action::Api(del) = &p.actions[0] else { panic!() };
        assert!(
            del.describe.contains("removes 1 user/group/deploy-key grant(s)"),
            "{}",
            del.describe
        );
        assert!(p.warnings.iter().any(|w| w.contains("unprotected between")));
    }

    #[test]
    fn reset_keeps_code_owner_approval_and_unprotect_role() {
        let api = FakeApi::gitlab_converged();
        api.edit("projects/:id/protected_branches/main", |b| {
            b["push_access_levels"] = json!([{"access_level": 40}]);
            b["code_owner_approval_required"] = json!(true);
            b["unprotect_access_levels"] =
                json!([{"access_level": 60}, {"access_level": 40, "group_id": 9}]);
        });
        let p = plan_for(&api);
        let Action::Api(post) = &p.actions[1] else { panic!() };
        let body = post.body.as_ref().unwrap();
        assert_eq!(body["code_owner_approval_required"], true);
        assert_eq!(body["unprotect_access_level"], 60);
        assert_eq!(body["push_access_level"], 0);
        let Action::Api(del) = &p.actions[0] else { panic!() };
        assert!(
            del.describe.contains("removes 1 user/group/deploy-key grant(s)"),
            "{}",
            del.describe
        );
        assert!(!del.describe.contains("drops"), "{}", del.describe);
    }

    #[test]
    fn the_unprotect_step_names_the_unprotect_role_levels_it_drops() {
        let api = FakeApi::gitlab_converged();
        api.edit("projects/:id/protected_branches/main", |b| {
            b["push_access_levels"] = json!([{"access_level": 40}]);
            b["unprotect_access_levels"] = json!([{"access_level": 40}, {"access_level": 60}]);
        });
        let p = plan_for(&api);
        let Action::Api(post) = &p.actions[1] else { panic!() };
        assert_eq!(post.body.as_ref().unwrap()["unprotect_access_level"], 60);
        let Action::Api(del) = &p.actions[0] else { panic!() };
        assert_eq!(
            del.describe,
            "unprotect branch main (to reset access levels; \
             drops 1 unprotect role level(s) it cannot send back)"
        );
        assert_eq!(
            removal_note(2, 1),
            "; removes 2 user/group/deploy-key grant(s); drops 1 unprotect role level(s) it cannot send back"
        );
        assert_eq!(removal_note(0, 0), "");
    }

    const MAIN: &str = "projects/:id/protected_branches/main";

    #[test]
    fn restore_body_puts_back_roles_and_flags_and_names_what_it_cannot() {
        let have = json!({
            "push_access_levels": [{"access_level": 30}, {"access_level": 40, "user_id": 7}],
            "merge_access_levels": [{"access_level": 40, "group_id": 9}],
            "unprotect_access_levels": [{"access_level": 60}],
            "allow_force_push": true,
            "code_owner_approval_required": false,
        });
        let r = restore_body("main", MAIN, &have, [0, 40]);
        // Merge had only a group grant: fail closed rather than omit the key.
        assert_eq!(
            r.body,
            json!({"name": "main", "push_access_level": 30, "merge_access_level": 0,
                   "unprotect_access_level": 60,
                   "allow_force_push": true, "code_owner_approval_required": false})
        );
        assert_eq!(
            r.restores,
            "the previous protection of `main` (push developer, \
             merge no_access instead of GitLab's default, unprotect admin, \
             allow_force_push true, code_owner_approval_required false)"
        );
        assert_eq!(
            r.lost,
            ["1 push user/group/deploy-key grant(s)", "1 merge user/group/deploy-key grant(s)"]
        );
        // The re-protect's own levels, not the ones being restored.
        assert_eq!(
            r.landed,
            [("push_access_levels".to_string(), 0), ("merge_access_levels".to_string(), 40)]
        );

        // No unprotect list at all is GitLab's default, not a loss.
        let roles_only = json!({
            "push_access_levels": [{"access_level": 40}],
            "merge_access_levels": [{"access_level": 40}],
        });
        let r = restore_body("main", MAIN, &roles_only, [0, 40]);
        assert!(r.lost.is_empty(), "{:?}", r.lost);
        assert!(r.body.get("unprotect_access_level").is_none());
        assert_eq!((r.check.as_str(), r.subject.as_str()), (MAIN, "branch `main`"));

        // Only a principal may push, merge or unprotect: push and merge fail
        // closed; unprotect has no fail-closed level, so its role is a loss.
        let principal_only = json!({
            "push_access_levels": [{"access_level": 30, "user_id": 3}],
            "unprotect_access_levels": [{"access_level": 40, "user_id": 3}],
        });
        let r = restore_body("main", MAIN, &principal_only, [0, 40]);
        assert_eq!(r.body["push_access_level"], 0);
        assert_eq!(r.body["merge_access_level"], 0);
        assert!(r.body.get("unprotect_access_level").is_none());
        assert_eq!(
            r.lost,
            [
                "1 push user/group/deploy-key grant(s)",
                "unprotect role level (none to restore; GitLab's default applies, which may be broader)",
                "1 unprotect user/group/deploy-key grant(s)",
            ]
        );
        assert_eq!(
            r.restores,
            "the previous protection of `main` (push no_access instead of GitLab's default, \
             merge no_access instead of GitLab's default)"
        );
    }

    #[test]
    fn restore_body_keeps_no_access_and_names_the_role_levels_it_drops() {
        // `no_access` beside maintainer is restored as `no_access`, not as the
        // looser maintainer, and the dropped maintainer level is named.
        let have = json!({
            "push_access_levels": [{"access_level": 40}, {"access_level": 0}],
            "merge_access_levels": [{"access_level": 30}, {"access_level": 40},
                                    {"access_level": 40}],
        });
        let r = restore_body("main", MAIN, &have, [0, 40]);
        assert_eq!(r.body["push_access_level"], 0);
        // Without a `no_access`, the highest level is the most restrictive.
        assert_eq!(r.body["merge_access_level"], 40);
        assert_eq!(
            r.lost,
            [
                "push maintainer role level (only one role level can be restored; no_access was)",
                "merge developer role level (only one role level can be restored; maintainer was)",
            ]
        );
        assert_eq!(most_restrictive(&[]), None);

        // Unprotect: the highest of two roles is kept and the other named; a
        // `no_access` there is never sent, since GitLab rejects it.
        let unprotect = |entries: Value| {
            restore_body("main", MAIN, &json!({"unprotect_access_levels": entries}), [0, 40])
        };
        let r = unprotect(json!([{"access_level": 40}, {"access_level": 60}]));
        assert_eq!(r.body["unprotect_access_level"], 60);
        assert_eq!(
            r.lost,
            ["unprotect maintainer role level (only one role level can be restored; admin was)"]
        );
        let r = unprotect(json!([{"access_level": 0}, {"access_level": 40}]));
        assert_eq!(r.body["unprotect_access_level"], 40);
        assert_eq!(
            r.lost,
            [
                "unprotect no_access role level (only one role level can be restored; maintainer was)"
            ]
        );
        let r = unprotect(json!([{"access_level": 0}]));
        assert!(r.body.get("unprotect_access_level").is_none(), "{}", r.body);
        assert_eq!(
            r.lost,
            [
                "unprotect role level (none to restore; GitLab's default applies, which may be broader)"
            ]
        );
        assert_eq!(most_restrictive(&[30, 60]), Some(60));
    }

    #[test]
    fn the_reprotect_post_carries_a_restore_of_the_planned_state() {
        let api = FakeApi::gitlab_converged();
        api.edit("projects/:id/protected_branches/main", |b| {
            b["push_access_levels"] = json!([{"access_level": 40}]);
        });
        let p = plan_for(&api);
        let Action::Api(post) = &p.actions[1] else { panic!() };
        let restore = post.restore.as_ref().expect("re-protect carries a restore");
        assert_eq!(restore.body["push_access_level"], 40);
        assert_eq!(restore.body["merge_access_level"], 40);
        // The spec's levels, which a conflicting retry must show to count as landed.
        assert_eq!(
            restore.landed,
            [("push_access_levels".to_string(), 0), ("merge_access_levels".to_string(), 40)]
        );
        let Action::Api(del) = &p.actions[0] else { panic!() };
        assert!(del.restore.is_none());
    }

    #[test]
    fn reprotect_body_cases() {
        let base = json!({"name": "main", "push_access_level": 0});
        // (have, expected code_owner, expected unprotect level, expected dropped)
        let cases = [
            (json!({}), None, None, 0),
            (json!({"code_owner_approval_required": false}), Some(false), None, 0),
            (json!({"code_owner_approval_required": "yes"}), None, None, 0),
            (json!({"unprotect_access_levels": [{"access_level": 50}]}), None, Some(50), 0),
            (
                json!({"unprotect_access_levels": [{"access_level": 40}, {"access_level": 60}]}),
                None,
                Some(60),
                0,
            ),
            // `no_access` is never sent as an unprotect level, alone or not.
            (json!({"unprotect_access_levels": [{"access_level": 0}]}), None, None, 0),
            (
                json!({"unprotect_access_levels": [{"access_level": 0}, {"access_level": 40}]}),
                None,
                Some(40),
                0,
            ),
            (
                json!({"unprotect_access_levels": [{"access_level": 40, "user_id": 3},
                                                   {"access_level": 40, "group_id": 4}]}),
                None,
                None,
                2,
            ),
        ];
        for (have, owner, level, dropped) in cases {
            let (body, n, roles) = reprotect_body(base.clone(), &have);
            assert_eq!(
                body.get("code_owner_approval_required").and_then(Value::as_bool),
                owner,
                "{have}"
            );
            assert_eq!(body.get("unprotect_access_level").and_then(Value::as_u64), level, "{have}");
            assert_eq!(n, dropped, "{have}");
            // Every role level but the one sent is dropped.
            let sent = usize::from(level.is_some());
            let listed = have["unprotect_access_levels"]
                .as_array()
                .map_or(0, |a| a.iter().filter(|e| is_role_entry(e)).count());
            assert_eq!(roles, listed - sent, "{have}");
            assert_eq!(body["push_access_level"], 0, "spec fields survive: {have}");
        }
    }

    #[test]
    fn push_rule_404_is_unverified_and_null_is_missing() {
        let spec = SpecFile::parse(
            "gitlab.yml",
            &String::from_utf8_lossy(repo_baseline::platform::get("gitlab.yml").unwrap())
                .replace("reject_unsigned_commits: optional", "reject_unsigned_commits: required"),
        )
        .unwrap();
        let api = FakeApi::gitlab_converged();
        let mut p = Plan::default();
        plan(&spec, &api, &mut p).unwrap();
        let row = p.rows.iter().find(|r| r.resource == "push rule").unwrap();
        assert!(matches!(row.status, Status::Unverified { .. }), "{row:?}");

        api.set("projects/:id/push_rule", Value::Null);
        let mut p = Plan::default();
        plan(&spec, &api, &mut p).unwrap();
        let row = p.rows.iter().find(|r| r.resource == "push rule").unwrap();
        assert_eq!(row.status, Status::Missing);
    }
}
