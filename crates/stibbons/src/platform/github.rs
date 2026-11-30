//! GitHub: repository merge settings and the default-branch ruleset.
//!
//! The spec's `ruleset.rules` is a map (`rule_type: true | {parameters} |
//! false`); the REST API takes an array of `{type, parameters}`. `true` means
//! the rule must be present, a mapping means present with those parameters
//! (the host may carry more), and `false` means it must be absent. Rules the
//! spec does not name are the repo's own and are kept on update.

use std::path::Path;

use serde_json::{Map, Value, json};

use super::api::HostApi;
use super::spec::SpecFile;
use super::{Plan, Status, ci_job_names, covers, diff_flat, show};

const REPO: &str = "repos/{owner}/{repo}";
const RULESETS: &str = "repos/{owner}/{repo}/rulesets";
/// Rulesets read per request (the API maximum).
const RULESET_PAGE: usize = 100;

/// One spec rule: its type, its parameters (if any), and whether it must exist.
struct SpecRule {
    kind: String,
    params: Option<Map<String, Value>>,
    present: bool,
}

/// Plan the GitHub settings.
///
/// # Errors
///
/// Returns an error when a host read fails or the spec is malformed.
pub fn plan(
    spec: &SpecFile,
    api: &dyn HostApi,
    root: &Path,
    plan: &mut Plan,
) -> Result<(), Box<dyn std::error::Error>> {
    let rs = spec.section("ruleset")?;
    let rules = spec_rules(spec, rs)?;
    merge_gate_guard(&rules, root, plan);

    let repo = api.get(REPO)?.ok_or_else(|| {
        format!(
            "`{} api {REPO}` returned 404: is the origin remote a GitHub repository?",
            api.program()
        )
    })?;
    let fix = diff_flat(spec, spec.section("repository")?, &repo, "repository", &[], plan);
    if !fix.is_empty() {
        let keys = fix.keys().cloned().collect::<Vec<_>>().join(", ");
        plan.write(
            "PATCH",
            REPO.to_string(),
            Some(Value::Object(fix)),
            format!("update repository settings ({keys})"),
        );
    }

    plan_ruleset(spec, rs, &rules, api, plan)
}

/// Warn when the ruleset requires a check no CI job provides: it would block
/// every merge.
fn merge_gate_guard(rules: &[SpecRule], root: &Path, plan: &mut Plan) {
    let Some(params) = rules
        .iter()
        .find(|r| r.kind == "required_status_checks" && r.present)
        .and_then(|r| r.params.as_ref())
    else {
        return;
    };
    let jobs = ci_job_names(root);
    let contexts = params
        .get("required_status_checks")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|c| c.get("context").and_then(Value::as_str));
    for context in contexts {
        if !jobs.contains(context) {
            plan.warnings.push(format!(
                "no CI job named `{context}` in .github/workflows/: the default-branch ruleset \
                 requires it, so the ruleset would block every merge (render the CI with \
                 `stibbons setup standards init` first)"
            ));
        }
    }
}

/// The spec's rules, `required_signatures` included.
fn spec_rules(spec: &SpecFile, rs: &Map<String, Value>) -> Result<Vec<SpecRule>, String> {
    let map = rs.get("rules").and_then(Value::as_object).ok_or_else(|| {
        format!("platform spec `{}`: `ruleset.rules` is not a mapping", spec.name)
    })?;
    let mut rules = Vec::new();
    for (kind, v) in map {
        let (params, present) = match v {
            Value::Bool(b) => (None, *b),
            Value::Object(p) => (Some(p.clone()), true),
            other => {
                return Err(format!(
                    "platform spec `{}`: rule `{kind}` must be true, false or a mapping, got {other}",
                    spec.name
                ));
            }
        };
        rules.push(SpecRule { kind: kind.clone(), params, present });
    }
    match rs.get("required_signatures").and_then(Value::as_str) {
        Some("required") => {
            rules.push(SpecRule {
                kind: "required_signatures".into(),
                params: None,
                present: true,
            });
        }
        Some("optional") | None => {}
        Some(other) => {
            return Err(format!(
                "platform spec `{}`: `required_signatures` must be `required` or `optional`, got `{other}`",
                spec.name
            ));
        }
    }
    Ok(rules)
}

fn plan_ruleset(
    spec: &SpecFile,
    rs: &Map<String, Value>,
    rules: &[SpecRule],
    api: &dyn HostApi,
    plan: &mut Plan,
) -> Result<(), Box<dyn std::error::Error>> {
    let name = rs
        .get("name")
        .and_then(Value::as_str)
        .ok_or_else(|| format!("platform spec `{}`: `ruleset.name` is missing", spec.name))?;
    let resource = format!("ruleset {name}");
    let list = match api.get(&format!("{RULESETS}?per_page={RULESET_PAGE}")) {
        Ok(list) => list.unwrap_or_else(|| json!([])),
        // Rulesets are plan-gated on private repos; a token may also lack read.
        Err(e) if e.status == Some(403) => {
            plan.row(
                &resource,
                "",
                Status::Unverified {
                    reason: "HTTP 403: rulesets are not available on this plan, or not \
                             readable with this token"
                        .to_string(),
                },
            );
            return Ok(());
        }
        Err(e) => return Err(e.into()),
    };
    if list.as_array().is_some_and(|l| l.len() >= RULESET_PAGE) {
        // A full page may hide the managed ruleset on page 2; creating a
        // second `default-branch` would be worse than stopping.
        return Err(format!(
            "the repository has {RULESET_PAGE} or more rulesets; stibbons reads one page and \
             cannot tell whether `{name}` exists"
        )
        .into());
    }
    let existing = list.as_array().into_iter().flatten().find(|r| {
        r.get("name").and_then(Value::as_str) == Some(name)
            && r.get("source_type").and_then(Value::as_str).is_none_or(|s| s == "Repository")
    });

    let Some(id) = existing.and_then(|r| r.get("id")).and_then(Value::as_u64) else {
        plan.row(&resource, "", Status::Missing);
        let body = ruleset_body(rs, rules, &[], spec);
        plan.write("POST", RULESETS.to_string(), Some(body), format!("create {resource}"));
        return Ok(());
    };

    let path = format!("{RULESETS}/{id}");
    let have = api.get(&path)?.ok_or_else(|| format!("{resource} vanished while reading it"))?;
    let before = plan.drift_count();
    for key in ["target", "enforcement", "bypass_actors", "conditions"] {
        let Some(want) = rs.get(key) else { continue };
        let host = have.get(key);
        if host.is_some_and(|h| covers(want, h)) {
            plan.row(&resource, key, Status::Ok);
        } else {
            plan.row(&resource, key, Status::Drift { have: show(host), want: show(Some(want)) });
        }
    }
    let host_rules = have.get("rules").and_then(Value::as_array).cloned().unwrap_or_default();
    for rule in rules {
        diff_rule(spec, rule, &host_rules, &resource, plan);
    }
    if plan.drift_count() > before {
        let body = ruleset_body(rs, rules, &host_rules, spec);
        plan.write("PUT", path, Some(body), format!("update {resource}"));
    }
    Ok(())
}

fn find_rule<'a>(host_rules: &'a [Value], kind: &str) -> Option<&'a Value> {
    host_rules.iter().find(|r| r.get("type").and_then(Value::as_str) == Some(kind))
}

fn diff_rule(
    spec: &SpecFile,
    rule: &SpecRule,
    host_rules: &[Value],
    resource: &str,
    plan: &mut Plan,
) {
    let setting = format!("rules.{}", rule.kind);
    let host = find_rule(host_rules, &rule.kind);
    match (rule.present, host) {
        (false, None) | (true, Some(_)) if rule.params.is_none() => {
            plan.row(resource, &setting, Status::Ok);
        }
        (false, Some(_)) => {
            plan.row(
                resource,
                &setting,
                Status::Drift { have: "present".into(), want: "absent".into() },
            );
        }
        (true, None) => {
            plan.row(
                resource,
                &setting,
                Status::Drift { have: "absent".into(), want: "present".into() },
            );
        }
        (true, Some(h)) => {
            let host_params = h.get("parameters").cloned().unwrap_or(Value::Null);
            for (key, want) in rule.params.iter().flatten() {
                let s = format!("{setting}.{key}");
                let hv = host_params.get(key);
                if spec.is_per_repo(key) {
                    plan.row(resource, &s, Status::PerRepo { have: show(hv) });
                } else if hv.is_some_and(|h| covers(want, h)) {
                    plan.row(resource, &s, Status::Ok);
                } else {
                    plan.row(
                        resource,
                        &s,
                        Status::Drift { have: show(hv), want: show(Some(want)) },
                    );
                }
            }
        }
        (false, None) => plan.row(resource, &setting, Status::Ok),
    }
}

/// The ruleset create/update body. On update (`host_rules` non-empty), rules
/// the spec does not name are kept, and per-repo parameters keep the host's
/// value; on create they are seeded from the spec.
fn ruleset_body(
    rs: &Map<String, Value>,
    rules: &[SpecRule],
    host_rules: &[Value],
    spec: &SpecFile,
) -> Value {
    let mut out: Vec<Value> = host_rules
        .iter()
        .filter(|h| {
            let kind = h.get("type").and_then(Value::as_str).unwrap_or_default();
            !rules.iter().any(|r| r.kind == kind)
        })
        .cloned()
        .collect();
    for rule in rules.iter().filter(|r| r.present) {
        let mut entry = Map::new();
        entry.insert("type".into(), Value::String(rule.kind.clone()));
        if let Some(params) = &rule.params {
            let host_params = find_rule(host_rules, &rule.kind)
                .and_then(|h| h.get("parameters"))
                .and_then(Value::as_object)
                .cloned()
                .unwrap_or_default();
            let mut merged = host_params.clone();
            for (k, v) in params {
                if !(spec.is_per_repo(k) && host_params.contains_key(k)) {
                    merged.insert(k.clone(), v.clone());
                }
            }
            if rule.kind == "pull_request" {
                // Required by the API; the spec leaves it to the default.
                merged.entry("require_last_push_approval").or_insert(Value::Bool(false));
            }
            entry.insert("parameters".into(), Value::Object(merged));
        }
        out.push(Value::Object(entry));
    }
    let mut body = Map::new();
    for key in ["name", "target", "enforcement", "bypass_actors", "conditions"] {
        if let Some(v) = rs.get(key) {
            body.insert(key.into(), v.clone());
        }
    }
    body.insert("rules".into(), Value::Array(out));
    Value::Object(body)
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::super::test_fakes::FakeApi;
    use super::*;

    fn spec() -> SpecFile {
        SpecFile::embedded(super::super::spec::GITHUB).unwrap()
    }

    fn plan_for(api: &FakeApi) -> Plan {
        let mut p = Plan::default();
        plan(&spec(), api, Path::new("/nonexistent"), &mut p).unwrap();
        p
    }

    #[test]
    fn missing_ruleset_is_created_with_per_repo_seeded() {
        let api = FakeApi::github_empty();
        let p = plan_for(&api);
        assert!(
            p.rows
                .iter()
                .any(|r| r.resource == "ruleset default-branch" && r.status == Status::Missing)
        );
        let post = p.actions.iter().find_map(|a| match a {
            super::super::Action::Api(w) if w.method == "POST" => Some(w),
            _ => None,
        });
        let body = post.unwrap().body.as_ref().unwrap();
        let pr =
            body["rules"].as_array().unwrap().iter().find(|r| r["type"] == "pull_request").unwrap();
        assert_eq!(pr["parameters"]["required_approving_review_count"], 0);
        assert_eq!(pr["parameters"]["require_last_push_approval"], false);
        assert!(
            body["rules"].as_array().unwrap().iter().all(|r| r["type"] != "required_signatures")
        );
    }

    #[test]
    fn merge_gate_warning_when_ci_lacks_the_job() {
        let p = plan_for(&FakeApi::github_empty());
        assert!(
            p.warnings
                .iter()
                .any(|w| w.contains("`merge-gate`") && w.contains("block every merge"))
        );
    }

    #[test]
    fn per_repo_review_count_is_not_drift_and_is_kept() {
        let api = FakeApi::github_converged();
        // Raise the per-repo review count and add a host-only rule.
        api.edit("repos/{owner}/{repo}/rulesets/1", |rs| {
            let rules = rs["rules"].as_array_mut().unwrap();
            for r in rules.iter_mut() {
                if r["type"] == "pull_request" {
                    r["parameters"]["required_approving_review_count"] = json!(2);
                }
            }
            rules.push(json!({"type": "creation"}));
        });
        let p = plan_for(&api);
        assert_eq!(p.drift_count(), 0, "{:?}", p.rows);
        assert!(
            p.rows.iter().any(|r| matches!(&r.status, Status::PerRepo { have } if have == "2"))
        );

        // Now drift a managed parameter: the PUT keeps count=2 and `creation`.
        api.edit("repos/{owner}/{repo}/rulesets/1", |rs| {
            for r in rs["rules"].as_array_mut().unwrap() {
                if r["type"] == "pull_request" {
                    r["parameters"]["dismiss_stale_reviews_on_push"] = json!(false);
                }
            }
        });
        let p = plan_for(&api);
        assert_eq!(p.drift_count(), 1);
        let row = p.rows.iter().find(|r| r.is_drift()).unwrap();
        assert_eq!(row.setting, "rules.pull_request.dismiss_stale_reviews_on_push");
        let super::super::Action::Api(put) = &p.actions[0] else { panic!() };
        assert_eq!(put.method, "PUT");
        let rules = put.body.as_ref().unwrap()["rules"].as_array().unwrap().clone();
        let pr = rules.iter().find(|r| r["type"] == "pull_request").unwrap();
        assert_eq!(pr["parameters"]["required_approving_review_count"], 2);
        assert_eq!(pr["parameters"]["dismiss_stale_reviews_on_push"], true);
        assert!(rules.iter().any(|r| r["type"] == "creation"));
    }

    #[test]
    fn ruleset_list_403_is_unverified() {
        let api = FakeApi::github_converged();
        api.fail_get_with("repos/{owner}/{repo}/rulesets?per_page=100", 403);
        let p = plan_for(&api);
        assert_eq!((p.drift_count(), p.unverified_count()), (0, 1));
    }

    #[test]
    fn a_full_ruleset_page_is_an_error_not_a_duplicate_create() {
        let api = FakeApi::github_empty();
        let many: Vec<_> =
            (0..100).map(|i| json!({"id": i + 10, "name": format!("r{i}")})).collect();
        api.edit("repos/{owner}/{repo}/rulesets?per_page=100", |l| *l = json!(many));
        let mut p = Plan::default();
        let e = plan(&spec(), &api, Path::new("/x"), &mut p).unwrap_err();
        assert!(e.to_string().contains("100 or more rulesets"), "{e}");
    }

    #[test]
    fn repository_drift_patches_only_drifted_keys() {
        let api = FakeApi::github_converged();
        api.edit("repos/{owner}/{repo}", |r| r["allow_merge_commit"] = json!(true));
        let p = plan_for(&api);
        let super::super::Action::Api(w) = &p.actions[0] else { panic!() };
        assert_eq!(
            (w.method, w.body.clone().unwrap()),
            ("PATCH", json!({"allow_merge_commit": false}))
        );
    }

    #[test]
    fn false_rule_must_be_absent() {
        let rs = json!({"rules": {"creation": false}});
        let rules = spec_rules(&spec(), rs.as_object().unwrap()).unwrap();
        let mut p = Plan::default();
        diff_rule(&spec(), &rules[0], &[json!({"type": "creation"})], "r", &mut p);
        assert!(p.rows[0].is_drift());
        let body =
            ruleset_body(rs.as_object().unwrap(), &rules, &[json!({"type": "creation"})], &spec());
        assert_eq!(body["rules"], json!([]));
    }

    #[test]
    fn required_signatures_adds_the_rule() {
        let rs = json!({"rules": {}, "required_signatures": "required"});
        let rules = spec_rules(&spec(), rs.as_object().unwrap()).unwrap();
        assert_eq!(rules[0].kind, "required_signatures");
        let bad = json!({"rules": {}, "required_signatures": "sometimes"});
        assert!(spec_rules(&spec(), bad.as_object().unwrap()).is_err());
    }
}
