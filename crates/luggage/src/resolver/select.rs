//! Picking a release: which versions a [`VersionSpec`] allows, and which of
//! them wins with or without a selected language version.

use containers_common::tooldb::{ToolVersion, newest_compatible};
use containers_common::version::{Constraint, Version, VersionStyle};

use super::VersionSpec;
use super::language::{LanguageSelection, hard_requirements};
use crate::catalog::ToolEntry;
use crate::error::{LuggageError, Result};

/// Pick the newest release within `spec` that supports `language`.
pub(super) fn pick_for_language<'a>(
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
pub(super) fn pick_version<'a>(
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

#[cfg(test)]
mod tests {
    use super::*;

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
}
