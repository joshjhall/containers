//! The language side of a resolution: the selected language version, and what a
//! tool's catalog entry says about it.

use containers_common::tooldb::ToolVersion;
use containers_common::version::{Version, VersionStyle};
use serde::Serialize;

use crate::catalog::ToolEntry;
use crate::error::{LuggageError, Result};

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

/// The language whose package manager installs `doc`: the one the tool
/// targets, else the only one it requires.
pub(super) fn package_manager_language(entry: &ToolEntry, doc: &ToolVersion) -> Option<String> {
    if let Some(target) = &entry.index.language_target {
        return Some(target.tool.clone());
    }
    let mut required = hard_requirements(doc);
    let first = required.next()?;
    required.all(|tool| tool == first).then(|| first.to_owned())
}

/// Tool ids `doc` requires, leaving out edges marked `required: false`.
pub(super) fn hard_requirements(doc: &ToolVersion) -> impl Iterator<Item = &str> {
    doc.requires.iter().flatten().filter(|d| d.required != Some(false)).map(|d| d.tool.as_str())
}

/// Describe the selected language, with the tool's config value rendered.
pub(super) fn resolved_language(
    entry: &ToolEntry,
    language: &LanguageSelection,
) -> Result<ResolvedLanguage> {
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
