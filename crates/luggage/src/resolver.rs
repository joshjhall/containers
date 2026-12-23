//! Version selection and platform resolution.
//!
//! This module implements the core algorithm: given a [`crate::ToolEntry`],
//! a [`VersionSpec`], and a [`Platform`], produce a [`ResolvedInstall`].
//!
//! The algorithm is:
//! 1. Pick a candidate `(Version, &ToolVersion)` from the entry's parsed
//!    `versions` map per the spec rules below.
//! 2. Walk the version's `support_matrix`. If a row matches the platform
//!    with status `unsupported`, return [`LuggageError::UnsupportedPlatform`].
//!    `supported` rows pass; missing rows are non-blocking.
//! 3. Walk `install_methods[]` in array order; the first whose
//!    [`PlatformPredicate`] matches wins. None matching →
//!    [`LuggageError::NoMatchingInstallMethod`].
//!
//! Spec selection:
//! - [`VersionSpec::Latest`] → the tool's `default_version` if set; else the
//!   highest parsed key.
//! - [`VersionSpec::Channel`] → the highest version whose `channel` matches.
//! - [`VersionSpec::Exact`] → the version literal must be a key.
//! - [`VersionSpec::Partial`] → synthesizes a constraint (`>=X, <X+1` for
//!   major-only, `>=X.Y, <X.Y+1` for major.minor) and picks the highest
//!   matching key. Anything with two or more dots is treated as `Exact`.
//!
//! With a selected language version ([`LanguageSelection`]) the spec only
//! narrows the candidates, and [`newest_compatible`] picks among them.
//! `default_version` is not consulted: it knows nothing about the language.

use std::collections::BTreeMap;
use std::fmt;

use containers_common::tooldb::{
    ActivityScore, BuildStep, Dependency, InstallMethod, InstallMethodKind, Invoke, PostInstall,
    SupportStatus, ToolVersion, Verification, newest_compatible,
};
use containers_common::version::{Constraint, Version, VersionStyle};
use serde::Serialize;

use crate::catalog::ToolEntry;
use crate::error::{LuggageError, Result};
use crate::platform::{self, Platform};
use crate::policy::ResolutionPolicy;

/// What version of a tool to resolve.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum VersionSpec {
    /// Pick the tool's default; fall back to highest parsed version.
    Latest,
    /// Pick the highest version belonging to this named channel.
    Channel(String),
    /// Pick this exact version literal (must already be in the catalog).
    Exact(String),
    /// Pick the highest version whose major (or major.minor) prefix matches.
    Partial(String),
}

impl fmt::Display for VersionSpec {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Latest => f.write_str("latest"),
            Self::Channel(c) => write!(f, "channel:{c}"),
            Self::Exact(v) => write!(f, "exact:{v}"),
            Self::Partial(v) => write!(f, "partial:{v}"),
        }
    }
}

/// A language version to pick a compatible tool release for.
#[derive(Debug, Clone)]
pub struct LanguageSelection {
    /// Catalog id of the language (e.g. `ruby`).
    pub tool: String,
    /// The selected version, parsed under [`Self::style`].
    pub version: Version,
    /// The language's version style, which constraints on it are written in.
    pub style: VersionStyle,
}

/// The language version a tool was resolved for.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ResolvedLanguage {
    /// Catalog id of the language.
    pub tool: String,
    /// The selected language version.
    pub version: String,
    /// The tool's config setting for that version. `None` when the tool has
    /// no `language_target` on this language.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub config: Option<ResolvedConfig>,
}

/// A config setting with its value rendered for the selected language.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ResolvedConfig {
    /// Config file, relative to the project root (e.g. `.rubocop.yml`).
    pub file: String,
    /// Dotted path of the setting (e.g. `AllCops.TargetRubyVersion`).
    pub key: String,
    /// Rendered value (e.g. `4.0`).
    pub value: String,
}

/// The output of [`crate::Catalog::resolve`] — a concrete install plan.
///
/// `verification_tier` is flattened to a top-level `u8` so JSON consumers
/// can branch on it without descending into the `verification` object.
#[derive(Debug, Clone, Serialize)]
pub struct ResolvedInstall {
    /// Tool id.
    pub tool: String,
    /// Concrete version chosen.
    pub version: String,
    /// `install_methods[].name` of the chosen method — a human-readable
    /// label for logs and error messages, not a dispatch key.
    pub method_name: String,
    /// `install_methods[].method_kind` of the chosen method — the
    /// discriminant [`crate::installer::methods::dispatch`] switches on.
    ///
    /// `None` when the catalog entry predates the field; dispatch turns
    /// that into a clear error rather than guessing from `method_name`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub method_kind: Option<InstallMethodKind>,
    /// Language whose package manager installs the tool, for a
    /// `language-package-manager` method (e.g. `ruby` for a gem).
    ///
    /// `None` for every other kind, and when the catalog does not name
    /// exactly one language, which the installer refuses.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub package_manager_language: Option<String>,
    /// The language version the tool was picked for, when one was given.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub language: Option<ResolvedLanguage>,
    /// Convenience copy of `verification.tier`.
    pub verification_tier: u8,
    /// Full verification block as it appeared in the catalog.
    pub verification: Verification,
    /// `source_url_template` for the chosen method, if any.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source_url_template: Option<String>,
    /// Installer invocation arguments, if any.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub invoke: Option<Invoke>,
    /// Post-install steps, if any.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub post_install: Option<Vec<PostInstall>>,
    /// Method-level dependencies, if any.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub dependencies: Option<Vec<Dependency>>,
    /// [`Self::dependencies`] resolved to host packages for [`Self::platform`]
    /// from the catalog's `system_package` maps (see [`crate::sysdeps`]).
    /// Filled by [`crate::Catalog::resolve`]; empty from the bare resolver,
    /// which sees only one tool's entry and cannot look its deps up.
    pub system_deps: crate::sysdeps::ResolvedSystemDeps,
    /// Binary the idempotency check and post-install validation invoke, from
    /// the tool index's `primary_binary`, falling back to the tool id.
    ///
    /// Resolved here rather than at the check sites so both agree by
    /// construction — they used to derive it independently through a
    /// `match tool` table that only knew about rust.
    pub primary_binary: String,
    /// Arguments [`Self::primary_binary`] is invoked with for those same two
    /// probes, from the tool index's `version_args`, falling back to
    /// `["--version"]`. Resolved here for the same agree-by-construction
    /// reason as `primary_binary`.
    pub version_args: Vec<String>,
    /// `binaries` for the chosen method — names to surface in `bin_root`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub binaries: Option<Vec<String>>,
    /// `bin_source_dir` for the chosen method — cache-root-relative dir the
    /// symlink targets live in.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bin_source_dir: Option<String>,
    /// `cache_dirs` for the chosen method — env-var name to cache-root-relative
    /// path, created + chowned + exported.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cache_dirs: Option<BTreeMap<String, String>>,
    /// `prefix` for the chosen method — absolute directory a `binary-tarball`
    /// extracts into. `None` leaves the method's default.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub prefix: Option<String>,
    /// `strip_components` for the chosen method — leading path components
    /// dropped from each archive entry. `None` means `0`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub strip_components: Option<u32>,
    /// `build_steps` for the chosen method — the ordered commands a
    /// `source-build` runs in the extracted source tree. `None` for every
    /// other kind.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub build_steps: Option<Vec<BuildStep>>,
    /// The platform that produced this resolution.
    pub platform: Platform,
    /// Non-fatal warnings raised by the policy gate.
    ///
    /// Empty by default. JSON consumers can branch on the `kind` discriminant.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub warnings: Vec<ResolutionWarning>,
}

/// A non-fatal observation from the policy gate.
///
/// Tagged with `kind` so JSON consumers can match on a stable string and
/// pull the variant-specific fields off the same object.
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum ResolutionWarning {
    /// The tool's activity tier is `Slow` or `Stale`.
    SlowOrStaleActivity {
        /// The actual activity score (always `Slow` or `Stale` here).
        score: ActivityScore,
    },
    /// The chosen version is below the tool's `minimum_recommended` and
    /// the policy chose to allow it rather than refuse outright.
    BelowMinimumRecommended {
        /// Resolved version literal.
        version: String,
        /// The tool's `minimum_recommended` value.
        minimum: String,
    },
}

/// Resolve `(entry, spec, platform)` into an install plan using the
/// [`ResolutionPolicy::default()`] (stibbons-strict) policy.
///
/// # Errors
///
/// See [`resolve_with_policy`] for the full set of possible errors.
pub fn resolve(
    entry: &ToolEntry,
    spec: &VersionSpec,
    platform: &Platform,
) -> Result<ResolvedInstall> {
    resolve_with_policy(entry, spec, platform, &ResolutionPolicy::default())
}

/// Resolve `(entry, spec, platform)` into an install plan, gated by a
/// caller-supplied [`ResolutionPolicy`].
///
/// Order of operations:
///
/// 1. **Activity gate** — refuse outright when the tool's activity score
///    is below `policy.min_activity`.
/// 2. **Version pick** — same logic as the unpoliced path.
/// 3. **`minimum_recommended` gate** — when the chosen version is below
///    the tool's `minimum_recommended`, either refuse (default) or attach
///    a warning (when `policy.allow_below_min_recommended`).
/// 4. **Support matrix gate** — refuse when the platform appears with
///    `unsupported` status.
/// 5. **Install method walk** — first matching predicate wins; refuse
///    when none match.
/// 6. **Slow/stale warning** — when `policy.warn_on_slow_or_stale` and the
///    activity tier is `Slow` or `Stale`, attach a warning.
///
/// # Errors
///
/// - [`LuggageError::ActivityBelowThreshold`] if step 1 fails.
/// - [`LuggageError::VersionNotFound`] if no version satisfied `spec`.
/// - [`LuggageError::BelowMinimumRecommended`] if step 3 refuses.
/// - [`LuggageError::UnsupportedPlatform`] if step 4 refuses.
/// - [`LuggageError::NoMatchingInstallMethod`] if step 5 finds no match.
/// - [`LuggageError::VersionParse`] if a version literal is malformed.
pub fn resolve_with_policy(
    entry: &ToolEntry,
    spec: &VersionSpec,
    platform: &Platform,
    policy: &ResolutionPolicy,
) -> Result<ResolvedInstall> {
    resolve_selected(entry, spec, platform, *policy, None)
}

/// [`resolve_with_policy`], picking the newest release in `spec` that is
/// compatible with `language`. Every gate still applies to that pick.
///
/// # Errors
///
/// Those of [`resolve_with_policy`], plus:
///
/// - [`LuggageError::NotLanguageDependent`] when the tool neither targets nor
///   requires the language.
/// - [`LuggageError::NoCompatibleVersion`] when no version in `spec` supports
///   the language version.
/// - [`LuggageError::Compatibility`] when catalog data does not parse, or
///   several compatible versions cannot be ordered.
/// - [`LuggageError::ConfigValue`] when the config value cannot be rendered.
pub fn resolve_for_language(
    entry: &ToolEntry,
    spec: &VersionSpec,
    platform: &Platform,
    policy: &ResolutionPolicy,
    language: &LanguageSelection,
) -> Result<ResolvedInstall> {
    resolve_selected(entry, spec, platform, *policy, Some(language))
}

fn resolve_selected(
    entry: &ToolEntry,
    spec: &VersionSpec,
    platform: &Platform,
    policy: ResolutionPolicy,
    language: Option<&LanguageSelection>,
) -> Result<ResolvedInstall> {
    let mut warnings = Vec::new();

    // Step 1 — activity gate.
    let score = entry.index.activity.score;
    if !score.is_at_least(policy.min_activity) {
        return Err(LuggageError::ActivityBelowThreshold {
            tool: entry.index.id.clone(),
            score,
            threshold: policy.min_activity,
        });
    }

    let style = entry.index.version_style.unwrap_or(VersionStyle::Semver);
    let chosen_doc = match language {
        Some(language) => pick_for_language(entry, spec, style, language)?,
        None => pick_version(entry, spec, style)?,
    };

    // Step 3 — minimum_recommended gate.
    if let Some(min_str) = entry.index.minimum_recommended.as_deref() {
        let parsed_min = Version::parse(min_str, style)?;
        if Version::parse(&chosen_doc.version, style)? < parsed_min {
            if policy.allow_below_min_recommended {
                warnings.push(ResolutionWarning::BelowMinimumRecommended {
                    version: chosen_doc.version.clone(),
                    minimum: min_str.to_owned(),
                });
            } else {
                return Err(LuggageError::BelowMinimumRecommended {
                    tool: entry.index.id.clone(),
                    version: chosen_doc.version.clone(),
                    minimum: min_str.to_owned(),
                });
            }
        }
    }

    // Step 4 — support matrix gate.
    for row in &chosen_doc.support_matrix {
        if platform::matches_support(platform, row) && row.status == SupportStatus::Unsupported {
            return Err(LuggageError::UnsupportedPlatform(Box::new(
                crate::error::UnsupportedPlatformDetails {
                    tool: entry.index.id.clone(),
                    version: chosen_doc.version.clone(),
                    os: platform.os.clone(),
                    os_version: platform.os_version.clone(),
                    arch: platform.arch.clone(),
                    reason: row.reason.clone(),
                    tracking_url: row.tracking_url.clone(),
                },
            )));
        }
    }

    // Step 5 — install method walk.
    let method = chosen_doc
        .install_methods
        .iter()
        .find(|m| platform::matches_predicate(platform, m.platform.as_ref()))
        .ok_or_else(|| LuggageError::NoMatchingInstallMethod {
            tool: entry.index.id.clone(),
            version: chosen_doc.version.clone(),
            os: platform.os.clone(),
            os_version: platform.os_version.clone(),
            arch: platform.arch.clone(),
        })?;

    // Step 6 — slow/stale warning.
    if policy.warn_on_slow_or_stale && matches!(score, ActivityScore::Slow | ActivityScore::Stale) {
        warnings.push(ResolutionWarning::SlowOrStaleActivity { score });
    }

    let mut resolved = build_resolved(
        &entry.index.id,
        entry.index.primary_binary.as_deref(),
        entry.index.version_args.as_deref(),
        &chosen_doc.version,
        method,
        platform.clone(),
        warnings,
    );
    if method.method_kind == Some(InstallMethodKind::LanguagePackageManager) {
        resolved.package_manager_language = package_manager_language(entry, chosen_doc);
    }
    resolved.language = language.map(|l| resolved_language(entry, l)).transpose()?;
    Ok(resolved)
}

/// The language whose package manager installs `doc`: the one the tool
/// targets, else the only one it requires.
fn package_manager_language(entry: &ToolEntry, doc: &ToolVersion) -> Option<String> {
    if let Some(target) = &entry.index.language_target {
        return Some(target.tool.clone());
    }
    let mut required = hard_requirements(doc);
    let first = required.next()?;
    required.all(|tool| tool == first).then(|| first.to_owned())
}

/// Tool ids `doc` requires, leaving out edges marked `required: false`.
fn hard_requirements(doc: &ToolVersion) -> impl Iterator<Item = &str> {
    doc.requires.iter().flatten().filter(|d| d.required != Some(false)).map(|d| d.tool.as_str())
}

/// Describe the selected language, with the tool's config value rendered.
fn resolved_language(entry: &ToolEntry, language: &LanguageSelection) -> Result<ResolvedLanguage> {
    let target = entry.index.language_target.as_ref().filter(|t| t.tool == language.tool);
    let config = target
        .map(|t| {
            let value = t.config.render(&language.version).map_err(|source| {
                LuggageError::ConfigValue { tool: entry.index.id.clone(), source }
            })?;
            Ok::<_, LuggageError>(ResolvedConfig {
                file: t.config.file.clone(),
                key: t.config.key.clone(),
                value,
            })
        })
        .transpose()?;
    Ok(ResolvedLanguage {
        tool: language.tool.clone(),
        version: language.version.to_string(),
        config,
    })
}

/// Pick the newest release within `spec` that supports `language`.
fn pick_for_language<'a>(
    entry: &'a ToolEntry,
    spec: &VersionSpec,
    style: VersionStyle,
    language: &LanguageSelection,
) -> Result<&'a ToolVersion> {
    // Checked over every version, not just the candidates: a release that
    // dropped its constraint is still a release of a tool that has one.
    // Optional edges do not count, since they never exclude a version.
    let related = entry.index.language_target.as_ref().is_some_and(|t| t.tool == language.tool)
        || entry
            .versions
            .values()
            .any(|doc| hard_requirements(doc).any(|tool| tool == language.tool));
    if !related {
        return Err(LuggageError::NotLanguageDependent {
            tool: entry.index.id.clone(),
            language: language.tool.clone(),
        });
    }
    let candidates = candidates(entry, spec, style)?;
    if candidates.is_empty() {
        return Err(version_not_found(entry, spec_label(spec)));
    }
    newest_compatible(candidates, style, &language.tool, &language.version, language.style)
        .map_err(|e| LuggageError::Compatibility(Box::new(e)))?
        .ok_or_else(|| LuggageError::NoCompatibleVersion {
            tool: entry.index.id.clone(),
            spec: spec_label(spec),
            language: language.tool.clone(),
            version: language.version.to_string(),
        })
}

/// Pick by `spec` alone: the default version for [`VersionSpec::Latest`] when
/// the tool names one, else the highest candidate.
fn pick_version<'a>(
    entry: &'a ToolEntry,
    spec: &VersionSpec,
    style: VersionStyle,
) -> Result<&'a ToolVersion> {
    if *spec == VersionSpec::Latest
        && let Some(default) = &entry.index.default_version
    {
        let parsed = Version::parse(default, style)?;
        return entry
            .versions
            .get(&parsed)
            .ok_or_else(|| version_not_found(entry, format!("default {default}")));
    }
    candidates(entry, spec, style)?.pop().ok_or_else(|| version_not_found(entry, spec_label(spec)))
}

/// The versions `spec` allows, lowest first.
fn candidates<'a>(
    entry: &'a ToolEntry,
    spec: &VersionSpec,
    style: VersionStyle,
) -> Result<Vec<&'a ToolVersion>> {
    Ok(match spec {
        VersionSpec::Latest => entry.versions.values().collect(),
        VersionSpec::Channel(name) => {
            entry.versions.values().filter(|doc| doc.channel.as_ref() == Some(name)).collect()
        }
        VersionSpec::Exact(literal) => {
            entry.versions.get(&Version::parse(literal, style)?).into_iter().collect()
        }
        VersionSpec::Partial(literal) => {
            let constraint = Constraint::parse(&build_partial_constraint(literal)?, style)?;
            let matching = entry.versions.iter().filter(|(v, _)| constraint.matches(v));
            matching.map(|(_, doc)| doc).collect()
        }
    })
}

/// `spec` as error messages name it: an exact version is shown bare.
fn spec_label(spec: &VersionSpec) -> String {
    match spec {
        VersionSpec::Exact(literal) => literal.clone(),
        other => other.to_string(),
    }
}

fn version_not_found(entry: &ToolEntry, spec: String) -> LuggageError {
    LuggageError::VersionNotFound { tool: entry.index.id.clone(), spec }
}

/// Build a `>=X, <X+1` (major-only) or `>=X.Y, <X.Y+1` (major.minor) constraint.
///
/// Inputs with two or more dots are not "partial" by this definition and
/// are rejected so callers can use [`VersionSpec::Exact`] instead.
fn build_partial_constraint(literal: &str) -> Result<String> {
    let trimmed = literal.trim();
    let parts: Vec<&str> = trimmed.split('.').collect();
    match parts.as_slice() {
        [major] => {
            let n: u64 = major.parse().map_err(|_| {
                LuggageError::Catalog(format!("partial version `{literal}` is not numeric"))
            })?;
            Ok(format!(">={n}, <{}", n + 1))
        }
        [major, minor] => {
            let m: u64 = major.parse().map_err(|_| {
                LuggageError::Catalog(format!("partial version `{literal}` major is not numeric"))
            })?;
            let n: u64 = minor.parse().map_err(|_| {
                LuggageError::Catalog(format!("partial version `{literal}` minor is not numeric"))
            })?;
            Ok(format!(">={m}.{n}, <{m}.{}", n + 1))
        }
        _ => Err(LuggageError::Catalog(format!(
            "`{literal}` is not a partial version (expected major or major.minor)",
        ))),
    }
}

fn build_resolved(
    tool: &str,
    primary_binary: Option<&str>,
    version_args: Option<&[String]>,
    version: &str,
    method: &InstallMethod,
    platform: Platform,
    warnings: Vec<ResolutionWarning>,
) -> ResolvedInstall {
    ResolvedInstall {
        tool: tool.to_owned(),
        version: version.to_owned(),
        method_name: method.name.clone(),
        method_kind: method.method_kind,
        package_manager_language: None,
        language: None,
        verification_tier: method.verification.tier,
        verification: method.verification.clone(),
        source_url_template: method.source_url_template.clone(),
        invoke: method.invoke.clone(),
        post_install: method.post_install.clone(),
        dependencies: method.dependencies.clone(),
        system_deps: crate::sysdeps::ResolvedSystemDeps::default(),
        // The tool id is the fallback: correct wherever the binary shares the
        // catalog id, and the only sane default for an entry that says nothing.
        primary_binary: primary_binary.unwrap_or(tool).to_owned(),
        // An empty array is treated as absent: probing a bare binary with no
        // argv can start a REPL or block on stdin rather than print a version.
        version_args: version_args
            .filter(|a| !a.is_empty())
            .map_or_else(|| vec!["--version".to_owned()], <[String]>::to_vec),
        binaries: method.binaries.clone(),
        bin_source_dir: method.bin_source_dir.clone(),
        cache_dirs: method.cache_dirs.clone(),
        prefix: method.prefix.clone(),
        strip_components: method.strip_components,
        build_steps: method.build_steps.clone(),
        platform,
        warnings,
    }
}

// (Doc-link target re-export removed — the doc comment now references the
// type directly via its containers_common path.)

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeMap;

    use containers_common::tooldb::{
        Activity, ActivityScore, AvailableEntry, Channel, InstallMethod, Kind, PlatformPredicate,
        StringOrVec, SupportEntry, Tool, ToolVersion, Verification, VersionMetadata,
    };

    fn make_tool() -> Tool {
        Tool {
            schema_version: 1,
            id: "rust".into(),
            display_name: "Rust".into(),
            kind: Kind::Language,
            homepage: None,
            source_repo: None,
            license: None,
            activity: Activity {
                score: ActivityScore::VeryActive,
                signals: None,
                scan_cadence_days: None,
                scanned_at: "2026-01-01T00:00:00Z".into(),
            },
            validation_tiers: None,
            // Deliberately absent: the fallback-to-tool-id path is what most
            // catalog entries take, and `resolves_primary_binary_*` below
            // covers both halves explicitly.
            primary_binary: None,
            version_args: None,
            version_style: Some(VersionStyle::Semver),
            tag_prefix: None,
            default_version: Some("1.95.0".into()),
            minimum_recommended: None,
            channels: Some(
                std::iter::once((
                    "stable".to_string(),
                    Channel { description: "stable".into(), default: Some(true) },
                ))
                .collect(),
            ),
            ordering: None,
            language_target: None,
            alternatives: None,
            system_package: None,
            available: Some(vec![
                AvailableEntry { version: "1.84.0".into(), last_known_good_for: None },
                AvailableEntry { version: "1.84.1".into(), last_known_good_for: None },
                AvailableEntry { version: "1.95.0".into(), last_known_good_for: None },
            ]),
        }
    }

    fn make_method(os: Vec<&str>) -> InstallMethod {
        InstallMethod {
            name: "rustup-init".into(),
            method_kind: Some(InstallMethodKind::ScriptInstaller),
            platform: Some(PlatformPredicate {
                os: Some(StringOrVec(os.into_iter().map(Into::into).collect())),
                os_version: None,
                arch: Some(StringOrVec(vec!["amd64".into()])),
            }),
            verification: Verification {
                tier: 3,
                algorithm: Some("sha256".into()),
                pinned_checksum: None,
                checksum_url_template: Some("https://example.test/{version}".into()),
                checksum_manifest: None,
                gpg_key_url: None,
                gpg_keyring: None,
                signature_url_template: None,
                sigstore_identity: None,
                sigstore_issuer: None,
                tofu: None,
            },
            source_url_template: Some("https://example.test/init".into()),
            invoke: None,
            post_install: None,
            dependencies: None,
            binaries: None,
            bin_source_dir: None,
            cache_dirs: None,
            prefix: None,
            strip_components: None,
            build_steps: None,
        }
    }

    fn make_version(
        literal: &str,
        support: Vec<SupportEntry>,
        methods: Vec<InstallMethod>,
    ) -> ToolVersion {
        ToolVersion {
            schema_version: 1,
            tool: "rust".into(),
            version: literal.into(),
            released: None,
            channel: Some("stable".into()),
            support_matrix: support,
            tested: vec![],
            requires: None,
            install_methods: methods,
            uninstall: None,
            metadata: VersionMetadata {
                added_at: "2026-01-01T00:00:00Z".into(),
                updated_at: None,
                schema_version: 1,
            },
        }
    }

    fn entry_with(versions: Vec<(&str, ToolVersion)>) -> ToolEntry {
        let mut map = BTreeMap::new();
        for (literal, doc) in versions {
            let parsed = Version::parse(literal, VersionStyle::Semver).unwrap();
            map.insert(parsed, doc);
        }
        ToolEntry { index: make_tool(), versions: map }
    }

    fn debian_amd64() -> Platform {
        Platform { os: "debian".into(), os_version: Some("13".into()), arch: "amd64".into() }
    }

    #[test]
    fn latest_picks_default_version() {
        let entry = entry_with(vec![
            ("1.84.0", make_version("1.84.0", vec![], vec![make_method(vec!["debian"])])),
            ("1.95.0", make_version("1.95.0", vec![], vec![make_method(vec!["debian"])])),
        ]);
        let r = resolve(&entry, &VersionSpec::Latest, &debian_amd64()).unwrap();
        assert_eq!(r.version, "1.95.0");
        assert_eq!(r.method_name, "rustup-init");
        assert_eq!(r.method_kind, Some(InstallMethodKind::ScriptInstaller));
        assert_eq!(r.verification_tier, 3);
    }

    #[test]
    fn latest_uses_the_default_version_not_the_highest() {
        let mut entry = entry_with(vec![
            ("1.84.0", make_version("1.84.0", vec![], vec![make_method(vec!["debian"])])),
            ("1.95.0", make_version("1.95.0", vec![], vec![make_method(vec!["debian"])])),
        ]);
        entry.index.default_version = Some("1.84.0".into());
        let r = resolve(&entry, &VersionSpec::Latest, &debian_amd64()).unwrap();
        assert_eq!(r.version, "1.84.0");

        entry.index.default_version = Some("1.90.0".into());
        let err = resolve(&entry, &VersionSpec::Latest, &debian_amd64()).unwrap_err();
        assert!(
            matches!(&err, LuggageError::VersionNotFound { spec, .. } if spec == "default 1.90.0"),
            "{err:?}"
        );
    }

    /// `build_resolved` must carry the chosen method's `method_kind` through
    /// verbatim — including a `None` from a catalog entry predating the
    /// field. Dispatch turns that `None` into a clear error, so silently
    /// substituting a default here would defeat the check.
    #[test]
    fn resolve_propagates_method_kind_including_absent() {
        let mut method = make_method(vec!["debian"]);
        method.method_kind = None;
        let entry = entry_with(vec![("1.95.0", make_version("1.95.0", vec![], vec![method]))]);

        let r = resolve(&entry, &VersionSpec::Latest, &debian_amd64()).unwrap();
        assert_eq!(r.method_kind, None);
        assert_eq!(r.method_name, "rustup-init", "name must survive independently of kind");
    }

    /// `build_steps` must come from the *chosen* method (#809). A first
    /// method that loses on platform carries different steps, so taking the
    /// array head instead would surface here as the wrong argv.
    #[test]
    fn resolve_carries_the_chosen_methods_build_steps() {
        let mut alpine_only = make_method(vec!["alpine"]);
        alpine_only.build_steps = Some(vec![BuildStep { command: "wrong".into(), args: None }]);
        let mut debian_source = make_method(vec!["debian"]);
        debian_source.method_kind = Some(InstallMethodKind::SourceBuild);
        let steps = vec![
            BuildStep {
                command: "./configure".into(),
                args: Some(vec!["--prefix=/usr/local".into()]),
            },
            BuildStep { command: "make".into(), args: Some(vec!["-j{nproc}".into()]) },
        ];
        debian_source.build_steps = Some(steps.clone());
        let entry = entry_with(vec![(
            "1.95.0",
            make_version("1.95.0", vec![], vec![alpine_only, debian_source]),
        )]);

        let r = resolve(&entry, &VersionSpec::Latest, &debian_amd64()).unwrap();
        assert_eq!(r.method_kind, Some(InstallMethodKind::SourceBuild));
        assert_eq!(r.build_steps, Some(steps));
    }

    /// The resolver picks the method, so the kind it reports must be the
    /// chosen one — not the first in the array.
    #[test]
    fn resolve_reports_the_chosen_methods_kind() {
        let mut alpine_only = make_method(vec!["alpine"]);
        alpine_only.method_kind = Some(InstallMethodKind::BinaryTarball);
        let mut debian_method = make_method(vec!["debian"]);
        debian_method.method_kind = Some(InstallMethodKind::ScriptInstaller);

        let entry = entry_with(vec![(
            "1.95.0",
            make_version("1.95.0", vec![], vec![alpine_only, debian_method]),
        )]);

        let r = resolve(&entry, &VersionSpec::Latest, &debian_amd64()).unwrap();
        assert_eq!(
            r.method_kind,
            Some(InstallMethodKind::ScriptInstaller),
            "must report the debian method's kind, not the skipped alpine one"
        );
    }

    #[test]
    fn partial_major_minor_picks_highest_patch() {
        let entry = entry_with(vec![
            ("1.84.0", make_version("1.84.0", vec![], vec![make_method(vec!["debian"])])),
            ("1.84.1", make_version("1.84.1", vec![], vec![make_method(vec!["debian"])])),
            ("1.95.0", make_version("1.95.0", vec![], vec![make_method(vec!["debian"])])),
        ]);
        let r = resolve(&entry, &VersionSpec::Partial("1.84".into()), &debian_amd64()).unwrap();
        assert_eq!(r.version, "1.84.1");
    }

    #[test]
    fn partial_major_only_picks_highest() {
        let entry = entry_with(vec![
            ("1.84.0", make_version("1.84.0", vec![], vec![make_method(vec!["debian"])])),
            ("1.95.0", make_version("1.95.0", vec![], vec![make_method(vec!["debian"])])),
            ("2.0.0", make_version("2.0.0", vec![], vec![make_method(vec!["debian"])])),
        ]);
        let r = resolve(&entry, &VersionSpec::Partial("1".into()), &debian_amd64()).unwrap();
        assert_eq!(r.version, "1.95.0");
    }

    #[test]
    fn exact_missing_returns_version_not_found() {
        let entry = entry_with(vec![(
            "1.84.0",
            make_version("1.84.0", vec![], vec![make_method(vec!["debian"])]),
        )]);
        let err =
            resolve(&entry, &VersionSpec::Exact("9.9.9".into()), &debian_amd64()).unwrap_err();
        assert!(matches!(err, LuggageError::VersionNotFound { .. }));
    }

    #[test]
    fn channel_picks_highest_in_channel() {
        let mut a = make_version("1.84.0", vec![], vec![make_method(vec!["debian"])]);
        a.channel = Some("stable".into());
        let mut b = make_version("1.95.0", vec![], vec![make_method(vec!["debian"])]);
        b.channel = Some("nightly".into());
        let entry = entry_with(vec![("1.84.0", a), ("1.95.0", b)]);
        let r = resolve(&entry, &VersionSpec::Channel("stable".into()), &debian_amd64()).unwrap();
        assert_eq!(r.version, "1.84.0");
    }

    #[test]
    fn unsupported_platform_returns_error_with_reason() {
        let unsupported_row = SupportEntry {
            os: "windows".into(),
            os_version: None,
            arch: "amd64".into(),
            status: SupportStatus::Unsupported,
            notes: None,
            reason: Some("no upstream rustup target".into()),
            tracking_url: Some("https://example.test/issue".into()),
            recheck_at: None,
        };
        let entry = entry_with(vec![(
            "1.95.0",
            make_version("1.95.0", vec![unsupported_row], vec![make_method(vec!["debian"])]),
        )]);
        let windows = Platform { os: "windows".into(), os_version: None, arch: "amd64".into() };
        let err = resolve(&entry, &VersionSpec::Latest, &windows).unwrap_err();
        match err {
            LuggageError::UnsupportedPlatform(details) => {
                assert_eq!(details.reason.as_deref(), Some("no upstream rustup target"));
                assert!(details.tracking_url.is_some());
            }
            other => panic!("expected UnsupportedPlatform, got {other:?}"),
        }
    }

    #[test]
    fn no_install_method_match_returns_error_exit_two() {
        let entry = entry_with(vec![(
            "1.95.0",
            make_version("1.95.0", vec![], vec![make_method(vec!["debian"])]),
        )]);
        let alpine =
            Platform { os: "alpine".into(), os_version: Some("3.21".into()), arch: "amd64".into() };
        let err = resolve(&entry, &VersionSpec::Latest, &alpine).unwrap_err();
        assert!(matches!(err, LuggageError::NoMatchingInstallMethod { .. }));
        assert_eq!(err.exit_code(), 2);
    }

    #[test]
    fn install_method_walk_picks_first_matching() {
        // First method covers debian/ubuntu/rhel, second covers alpine — alpine host should pick second.
        let methods = vec![
            make_method(vec!["debian", "ubuntu", "rhel"]),
            InstallMethod { name: "rustup-init-musl".into(), ..make_method(vec!["alpine"]) },
        ];
        let entry = entry_with(vec![("1.95.0", make_version("1.95.0", vec![], methods))]);
        let alpine =
            Platform { os: "alpine".into(), os_version: Some("3.21".into()), arch: "amd64".into() };
        let r = resolve(&entry, &VersionSpec::Latest, &alpine).unwrap();
        assert_eq!(r.method_name, "rustup-init-musl");
    }

    #[test]
    fn build_partial_constraint_rejects_non_numeric() {
        let err = build_partial_constraint("abc").unwrap_err();
        assert!(matches!(err, LuggageError::Catalog(_)));
    }

    #[test]
    fn build_partial_constraint_rejects_three_dots() {
        let err = build_partial_constraint("1.2.3").unwrap_err();
        assert!(matches!(err, LuggageError::Catalog(_)));
    }

    fn entry_with_score(score: ActivityScore) -> ToolEntry {
        let mut tool = make_tool();
        tool.activity.score = score;
        tool.minimum_recommended = None;
        let mut map = BTreeMap::new();
        let parsed = Version::parse("1.95.0", VersionStyle::Semver).unwrap();
        map.insert(parsed, make_version("1.95.0", vec![], vec![make_method(vec!["debian"])]));
        ToolEntry { index: tool, versions: map }
    }

    #[test]
    fn default_policy_accepts_maintained_or_better() {
        for score in [ActivityScore::VeryActive, ActivityScore::Active, ActivityScore::Maintained] {
            let entry = entry_with_score(score);
            let r = resolve_with_policy(
                &entry,
                &VersionSpec::Latest,
                &debian_amd64(),
                &ResolutionPolicy::default(),
            )
            .unwrap();
            assert!(r.warnings.is_empty(), "tier {score:?} should produce no warnings");
        }
    }

    #[test]
    fn warn_on_slow_or_stale_fires_only_when_admitted() {
        // Build a policy that admits Slow/Stale and asks for warnings —
        // this is the only configuration in which the warning is reachable
        // (the default policy refuses Slow/Stale before they get this far).
        let policy = ResolutionPolicy {
            min_activity: ActivityScore::Stale,
            warn_on_slow_or_stale: true,
            allow_below_min_recommended: false,
        };
        for score in [ActivityScore::Slow, ActivityScore::Stale] {
            let entry = entry_with_score(score);
            let r = resolve_with_policy(&entry, &VersionSpec::Latest, &debian_amd64(), &policy)
                .unwrap();
            assert_eq!(r.warnings.len(), 1, "tier {score:?} should emit one warning");
            match &r.warnings[0] {
                ResolutionWarning::SlowOrStaleActivity { score: actual } => {
                    assert_eq!(*actual, score);
                }
                ResolutionWarning::BelowMinimumRecommended { .. } => {
                    panic!("expected SlowOrStaleActivity, got BelowMinimumRecommended");
                }
            }
        }
    }

    #[test]
    fn default_policy_refuses_below_maintained() {
        for score in [
            ActivityScore::Slow,
            ActivityScore::Stale,
            ActivityScore::Dormant,
            ActivityScore::Abandoned,
            ActivityScore::Unknown,
        ] {
            let entry = entry_with_score(score);
            let err = resolve_with_policy(
                &entry,
                &VersionSpec::Latest,
                &debian_amd64(),
                &ResolutionPolicy::default(),
            )
            .unwrap_err();
            match err {
                LuggageError::ActivityBelowThreshold { score: actual, threshold, .. } => {
                    assert_eq!(actual, score);
                    assert_eq!(threshold, ActivityScore::Maintained);
                }
                other => panic!("expected ActivityBelowThreshold for {score:?}, got {other:?}"),
            }
        }
    }

    #[test]
    fn permissive_policy_accepts_all_tiers() {
        let policy = ResolutionPolicy::permissive();
        for score in [
            ActivityScore::VeryActive,
            ActivityScore::Active,
            ActivityScore::Maintained,
            ActivityScore::Slow,
            ActivityScore::Stale,
            ActivityScore::Dormant,
            ActivityScore::Abandoned,
        ] {
            let entry = entry_with_score(score);
            let r = resolve_with_policy(&entry, &VersionSpec::Latest, &debian_amd64(), &policy)
                .unwrap();
            assert!(r.warnings.is_empty(), "permissive policy should suppress warnings");
        }
    }

    #[test]
    fn igor_policy_accepts_down_to_stale() {
        let policy = ResolutionPolicy::igor();
        for score in [ActivityScore::Maintained, ActivityScore::Slow, ActivityScore::Stale] {
            let entry = entry_with_score(score);
            assert!(
                resolve_with_policy(&entry, &VersionSpec::Latest, &debian_amd64(), &policy).is_ok(),
                "igor should accept {score:?}",
            );
        }
        let entry = entry_with_score(ActivityScore::Dormant);
        assert!(
            resolve_with_policy(&entry, &VersionSpec::Latest, &debian_amd64(), &policy).is_err(),
            "igor should still refuse Dormant",
        );
    }

    #[test]
    fn below_minimum_recommended_refuses_by_default() {
        let mut entry = entry_with_score(ActivityScore::VeryActive);
        entry.index.minimum_recommended = Some("2.0.0".into());
        // Tool only has 1.95.0 in versions; latest will pick that, which is below 2.0.0.
        let err = resolve_with_policy(
            &entry,
            &VersionSpec::Latest,
            &debian_amd64(),
            &ResolutionPolicy::default(),
        )
        .unwrap_err();
        match err {
            LuggageError::BelowMinimumRecommended { version, minimum, .. } => {
                assert_eq!(version, "1.95.0");
                assert_eq!(minimum, "2.0.0");
            }
            other => panic!("expected BelowMinimumRecommended, got {other:?}"),
        }
    }

    #[test]
    fn below_minimum_recommended_warns_when_allowed() {
        let mut entry = entry_with_score(ActivityScore::VeryActive);
        entry.index.minimum_recommended = Some("2.0.0".into());
        let policy = ResolutionPolicy { allow_below_min_recommended: true, ..Default::default() };
        let r =
            resolve_with_policy(&entry, &VersionSpec::Latest, &debian_amd64(), &policy).unwrap();
        assert_eq!(r.warnings.len(), 1);
        match &r.warnings[0] {
            ResolutionWarning::BelowMinimumRecommended { version, minimum } => {
                assert_eq!(version, "1.95.0");
                assert_eq!(minimum, "2.0.0");
            }
            ResolutionWarning::SlowOrStaleActivity { .. } => {
                panic!("expected BelowMinimumRecommended, got SlowOrStaleActivity");
            }
        }
    }

    #[test]
    fn above_minimum_recommended_emits_no_warning() {
        let mut entry = entry_with_score(ActivityScore::VeryActive);
        entry.index.minimum_recommended = Some("1.0.0".into());
        let r = resolve_with_policy(
            &entry,
            &VersionSpec::Latest,
            &debian_amd64(),
            &ResolutionPolicy::default(),
        )
        .unwrap();
        assert!(r.warnings.is_empty(), "expected empty, got {:?}", r.warnings);
    }

    #[test]
    fn slow_or_stale_warning_suppressed_when_policy_disables() {
        let entry = entry_with_score(ActivityScore::Slow);
        let policy =
            ResolutionPolicy { warn_on_slow_or_stale: false, ..ResolutionPolicy::permissive() };
        let r =
            resolve_with_policy(&entry, &VersionSpec::Latest, &debian_amd64(), &policy).unwrap();
        assert!(r.warnings.is_empty(), "expected empty, got {:?}", r.warnings);
    }

    // ---- catalog-driven fields (issue #806) -------------------------------

    /// Absent `primary_binary` falls back to the tool id. Correct for go and
    /// node, whose binaries match their ids; it is also the only defensible
    /// default for an entry that declares nothing.
    #[test]
    fn primary_binary_falls_back_to_tool_id() {
        let entry = entry_with_score(ActivityScore::VeryActive);
        assert!(entry.index.primary_binary.is_none(), "fixture must exercise the absent case");
        let r = resolve(&entry, &VersionSpec::Latest, &debian_amd64()).unwrap();
        assert_eq!(r.primary_binary, "rust", "absent primary_binary resolves to the tool id");
    }

    /// A declared `primary_binary` overrides the id. This is what replaced
    /// the `match tool { "rust" => "rustc" }` table, and what python's entry
    /// will use for `python3` when it lands (#813).
    #[test]
    fn primary_binary_uses_the_catalog_value_when_present() {
        let mut entry = entry_with_score(ActivityScore::VeryActive);
        entry.index.primary_binary = Some("rustc".into());
        let r = resolve(&entry, &VersionSpec::Latest, &debian_amd64()).unwrap();
        assert_eq!(r.primary_binary, "rustc");
    }

    /// Absent `version_args` resolves to `["--version"]` — what every probe
    /// ran before the field existed, so existing entries are unaffected.
    #[test]
    fn version_args_default_to_dash_dash_version() {
        let entry = entry_with_score(ActivityScore::VeryActive);
        assert!(entry.index.version_args.is_none(), "fixture must exercise the absent case");
        let r = resolve(&entry, &VersionSpec::Latest, &debian_amd64()).unwrap();
        assert_eq!(r.version_args, ["--version"]);
    }

    /// A declared `version_args` replaces the default wholesale (#811): go
    /// declares `["version"]` because `go --version` exits 2.
    #[test]
    fn version_args_use_the_catalog_value_when_present() {
        let mut entry = entry_with_score(ActivityScore::VeryActive);
        entry.index.version_args = Some(vec!["version".into()]);
        let r = resolve(&entry, &VersionSpec::Latest, &debian_amd64()).unwrap();
        assert_eq!(r.version_args, ["version"]);
    }

    /// A declared-but-empty `version_args` falls back to the default rather
    /// than exec'ing the bare binary, which can start a REPL or block on stdin.
    #[test]
    fn empty_version_args_fall_back_to_the_default() {
        let mut entry = entry_with_score(ActivityScore::VeryActive);
        entry.index.version_args = Some(Vec::new());
        let r = resolve(&entry, &VersionSpec::Latest, &debian_amd64()).unwrap();
        assert_eq!(r.version_args, ["--version"]);
    }

    /// The method-level fields ride through resolution untouched, and stay
    /// `None` when the entry omits them (no per-tool default is invented).
    #[test]
    fn method_fields_pass_through_and_default_to_none() {
        let entry = entry_with_score(ActivityScore::VeryActive);
        let r = resolve(&entry, &VersionSpec::Latest, &debian_amd64()).unwrap();
        assert!(r.binaries.is_none(), "absent binaries must not default to the rust set");
        assert!(r.bin_source_dir.is_none());
        assert!(r.cache_dirs.is_none(), "absent cache_dirs must not default to cargo/rustup");

        let mut tool = make_tool();
        tool.minimum_recommended = None;
        let mut method = make_method(vec!["debian"]);
        method.binaries = Some(vec!["rustc".into(), "cargo".into()]);
        method.bin_source_dir = Some("cargo/bin".into());
        method.cache_dirs = Some(BTreeMap::from([("CARGO_HOME".to_owned(), "cargo".to_owned())]));
        let mut map = BTreeMap::new();
        let parsed = Version::parse("1.95.0", VersionStyle::Semver).unwrap();
        map.insert(parsed, make_version("1.95.0", vec![], vec![method]));
        let entry = ToolEntry { index: tool, versions: map };

        let r = resolve(&entry, &VersionSpec::Latest, &debian_amd64()).unwrap();
        assert_eq!(r.binaries.as_deref(), Some(&["rustc".to_owned(), "cargo".to_owned()][..]));
        assert_eq!(r.bin_source_dir.as_deref(), Some("cargo/bin"));
        assert_eq!(r.cache_dirs.unwrap().get("CARGO_HOME").map(String::as_str), Some("cargo"));
    }

    /// The fields come from the SELECTED method, not pooled across methods.
    /// The resolver picks exactly one at install time, so a platform-specific
    /// binary set must not leak from the arm that did not win.
    #[test]
    fn method_fields_come_from_the_selected_method() {
        let mut tool = make_tool();
        tool.minimum_recommended = None;

        let mut debian = make_method(vec!["debian"]);
        debian.binaries = Some(vec!["rustc".into()]);
        debian.bin_source_dir = Some("cargo/bin".into());

        let mut alpine = make_method(vec!["alpine"]);
        alpine.binaries = Some(vec!["rustc-musl".into()]);
        alpine.bin_source_dir = Some("musl/bin".into());

        let mut map = BTreeMap::new();
        let parsed = Version::parse("1.95.0", VersionStyle::Semver).unwrap();
        map.insert(parsed, make_version("1.95.0", vec![], vec![debian, alpine]));
        let entry = ToolEntry { index: tool, versions: map };

        let r = resolve(&entry, &VersionSpec::Latest, &debian_amd64()).unwrap();
        assert_eq!(
            r.binaries.as_deref(),
            Some(&["rustc".to_owned()][..]),
            "the debian arm won; the alpine binary set must not leak in",
        );
        assert_eq!(r.bin_source_dir.as_deref(), Some("cargo/bin"));
    }
}
