//! GitLab: project merge settings, the protected default branch, and the
//! approval rule.
//!
//! Approval rules and push rules are paid-tier features: a 403/404 reading them
//! is a warning ("unavailable on this GitLab tier"), not drift.

use serde_json::{Map, Value, json};

use super::api::HostApi;
use super::spec::SpecFile;
use super::{Action, HostWrite, Plan, Status, covers, diff_flat, encode_segment, show};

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
    for (key, field, want) in [
        ("push_access_level", "push_access_levels", push),
        ("merge_access_level", "merge_access_levels", merge),
    ] {
        let roles = role_levels(have.get(field));
        if roles == [want] {
            plan.row(&resource, key, Status::Ok);
        } else {
            levels_drift = true;
            let have_s = if roles.is_empty() {
                "absent".to_string()
            } else {
                roles.iter().map(|l| level_name(*l)).collect::<Vec<_>>().join("+")
            };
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
        // Free-tier GitLab cannot PATCH access levels: unprotect, then protect.
        plan.write(
            "DELETE",
            path,
            None,
            format!("unprotect branch {name} (to reset access levels)"),
        );
        plan.actions.push(Action::Api(HostWrite {
            method: "POST",
            path: PROTECTED.to_string(),
            body: Some(create_body),
            describe: format!("protect branch {name}"),
            on_fail: Some(format!(
                "branch `{name}` is now UNPROTECTED (the previous step removed its protection); \
                 re-run `stibbons setup platform --apply` or protect it by hand"
            )),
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

/// The role-based access levels (no user, group or deploy key) in `entries`.
fn role_levels(entries: Option<&Value>) -> Vec<u64> {
    let mut levels: Vec<u64> = entries
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter(|e| {
            ["user_id", "group_id", "deploy_key_id"]
                .iter()
                .all(|k| e.get(k).is_none_or(Value::is_null))
        })
        .filter_map(|e| e.get("access_level").and_then(Value::as_u64))
        .collect();
    levels.sort_unstable();
    levels.dedup();
    levels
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
        Ok(None | Some(Value::Null)) => {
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
            Status::Drift { have: "maintainer".into(), want: "no_access".into() }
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
    fn role_levels_ignore_user_and_group_entries() {
        let v = json!([{"access_level": 40}, {"access_level": 30, "group_id": 3}]);
        assert_eq!(role_levels(Some(&v)), [40]);
    }
}
