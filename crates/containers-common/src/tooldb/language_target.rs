//! Language-dependent tool data: which release of a tool suits a selected
//! language version, and what that tool's config should target.
//!
//! The two halves are independent. [`newest_compatible`] answers "given
//! Ruby 4.0.10, which rubocop?" from `requires[]`; [`ConfigTarget::render`]
//! answers "and what goes in `TargetRubyVersion`?" from the tool index.

use serde::{Deserialize, Serialize};

use super::{Dependency, ToolVersion};
use crate::version::{Constraint, Version, VersionError, VersionStyle};

/// The language a tool targets, and where its config records that version.
///
/// Mirrors `language_target` in `tool.schema.json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct LanguageTarget {
    /// Catalog id of the targeted language (e.g., `ruby`).
    pub tool: String,
    /// Config setting that carries the targeted version.
    pub config: ConfigTarget,
}

/// A config-file setting whose value is derived from a language version.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ConfigTarget {
    /// Config file, relative to the project root (e.g., `.rubocop.yml`).
    pub file: String,
    /// Dotted path of the setting (e.g., `AllCops.TargetRubyVersion`).
    pub key: String,
    /// Value template. Placeholders: `{major}`, `{minor}`, `{version}`.
    pub format: String,
}

/// Failure to render a [`ConfigTarget`] value.
#[derive(Debug, PartialEq, Eq, thiserror::Error)]
pub enum RenderError {
    /// The template names a placeholder outside the supported set, or has an
    /// unbalanced brace.
    #[error("config target format `{format}` has an unknown placeholder or unbalanced brace")]
    BadFormat {
        /// The offending template.
        format: String,
    },
    /// The template needs a component the version does not have.
    #[error("version `{version}` has no {component} component")]
    MissingComponent {
        /// The version being rendered.
        version: String,
        /// `major` or `minor`.
        component: &'static str,
    },
    /// `{version}` would expand to text that is not safe to write unescaped
    /// into a config file.
    #[error("version {version:?} is empty or has a character outside [A-Za-z0-9._+-]")]
    UnsafeVersion {
        /// The version being rendered. Displayed escaped, since it may hold
        /// newlines.
        version: String,
    },
}

/// Why [`newest_compatible`] could not pick a version.
#[derive(Debug, thiserror::Error)]
pub enum CompatibilityError {
    /// A version document holds a version or constraint that does not parse.
    #[error("{tool} {version}: {source}")]
    Malformed {
        /// Tool the document belongs to.
        tool: String,
        /// Version of the document, as written.
        version: String,
        /// What failed to parse.
        #[source]
        source: VersionError,
    },
    /// Several versions are compatible, but the tool's version style is
    /// opaque, so none of them is newest.
    #[error(
        "{tool} has several compatible versions, and its opaque version style cannot order them"
    )]
    Unordered {
        /// Tool whose versions cannot be ordered.
        tool: String,
    },
}

impl ConfigTarget {
    /// Renders the config value for a language version.
    ///
    /// `{major}.{minor}` against Ruby 4.0.10 gives `4.0`.
    ///
    /// Components are numbers, so a calver version loses its zero padding:
    /// `2026.04` renders `{minor}` as `4` and `{version}` as `2026.4`.
    ///
    /// Callers write the result into config files as is, and an opaque version
    /// can hold any text, so `{version}` accepts only `[A-Za-z0-9._+-]`.
    ///
    /// # Errors
    ///
    /// [`RenderError::BadFormat`] for an unsupported placeholder, and
    /// [`RenderError::MissingComponent`] when the version lacks a component
    /// the template asks for (an opaque version, or a one-part calver).
    /// [`RenderError::UnsafeVersion`] when the template uses `{version}` and
    /// the version is empty or has a character outside that set.
    pub fn render(&self, version: &Version) -> Result<String, RenderError> {
        let bad_format = || RenderError::BadFormat { format: self.format.clone() };
        let (major, minor) = match version {
            Version::Semver(v) => (Some(v.major), Some(v.minor)),
            Version::Calver(parts) => (parts.first().copied(), parts.get(1).copied()),
            Version::Opaque(_) => (None, None),
        };
        let component = |value: Option<u64>, component| {
            value.map(|n| n.to_string()).ok_or_else(|| RenderError::MissingComponent {
                version: version.to_string(),
                component,
            })
        };

        let mut out = String::new();
        let mut rest = self.format.as_str();
        while let Some(brace) = rest.find(['{', '}']) {
            out.push_str(&rest[..brace]);
            let (name, tail) = rest[brace..]
                .strip_prefix('{')
                .and_then(|inner| inner.split_once('}'))
                .ok_or_else(bad_format)?;
            out.push_str(&match name {
                "major" => component(major, "major")?,
                "minor" => component(minor, "minor")?,
                "version" => safe_version(version)?,
                _ => return Err(bad_format()),
            });
            rest = tail;
        }
        out.push_str(rest);
        Ok(out)
    }
}

/// The version as text, if it can go into a config file unescaped.
fn safe_version(version: &Version) -> Result<String, RenderError> {
    let text = version.to_string();
    let safe = |c: char| c.is_ascii_alphanumeric() || "._+-".contains(c);
    if text.is_empty() || !text.chars().all(safe) {
        return Err(RenderError::UnsafeVersion { version: text });
    }
    Ok(text)
}

/// Picks the newest of a tool's `versions` whose `requires[]` admits the
/// selected `language_version`, or `None` when none does.
///
/// `tool_style` orders the tool's own versions; `language_style` parses the
/// constraints, which are written in the language's version style.
/// `language_version` must have been parsed under that same style: versions
/// of different styles never match, so a mismatch excludes every version that
/// constrains the language.
///
/// A version with no `requires` edge on `language` is unconstrained, so it
/// is compatible. Edges marked `required: false` never exclude a version.
/// An edge narrowed by `platforms` counts on every platform, because no host
/// is known here.
///
/// A prerelease language version follows [`Constraint::matches`]: a semver
/// comparator admits it only when the constraint names a prerelease of the
/// same `major.minor.patch`, while `*`, `any` and a missing edge admit it.
///
/// A prerelease of the tool itself is picked only when no stable version is
/// compatible, so a catalogued `2.0.0-rc.1` never displaces `1.93.0`.
///
/// # Errors
///
/// [`CompatibilityError::Malformed`], naming the document, when a version or
/// constraint does not parse. It is reported rather than skipped, since
/// skipping it would silently select an older release.
/// [`CompatibilityError::Unordered`] when an opaque-style tool has more than
/// one compatible version.
pub fn newest_compatible<'a>(
    versions: impl IntoIterator<Item = &'a ToolVersion>,
    tool_style: VersionStyle,
    language: &str,
    language_version: &Version,
    language_style: VersionStyle,
) -> Result<Option<&'a ToolVersion>, CompatibilityError> {
    // Keyed on stability first, so any stable version outranks a prerelease.
    let mut newest: Option<((bool, Version), &ToolVersion)> = None;
    for candidate in versions {
        let malformed = |source| CompatibilityError::Malformed {
            tool: candidate.tool.clone(),
            version: candidate.version.clone(),
            source,
        };
        let version = Version::parse(&candidate.version, tool_style).map_err(malformed)?;
        let mut compatible = true;
        for dep in candidate.requires.iter().flatten() {
            if dep.tool == language && dep.required != Some(false) {
                compatible &= admits(dep, language_version, language_style).map_err(malformed)?;
            }
        }
        if !compatible {
            continue;
        }
        if newest.is_some() && matches!(version, Version::Opaque(_)) {
            return Err(CompatibilityError::Unordered { tool: candidate.tool.clone() });
        }
        let stable = !matches!(&version, Version::Semver(v) if !v.pre.is_empty());
        let rank = (stable, version);
        if newest.as_ref().is_none_or(|(best, _)| rank > *best) {
            newest = Some((rank, candidate));
        }
    }
    Ok(newest.map(|(_, candidate)| candidate))
}

/// Whether one dependency edge accepts `version`.
fn admits(dep: &Dependency, version: &Version, style: VersionStyle) -> Result<bool, VersionError> {
    if let Some(pin) = &dep.version
        && Version::parse(pin, style)? != *version
    {
        return Ok(false);
    }
    dep.version_constraint
        .as_ref()
        .map_or(Ok(true), |c| Ok(Constraint::parse(c, style)?.matches(version)))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const SEMVER: VersionStyle = VersionStyle::Semver;

    fn semver(s: &str) -> Version {
        Version::parse(s, SEMVER).unwrap()
    }

    fn tool_version(version: &str, requires: &serde_json::Value) -> ToolVersion {
        serde_json::from_value(json!({
            "schemaVersion": 1,
            "tool": "rubocop",
            "version": version,
            "requires": requires,
            "install_methods": [],
            "metadata": { "added_at": "2026-01-01T00:00:00Z", "schema_version": 1 }
        }))
        .unwrap()
    }

    fn needs_ruby(version: &str, constraint: &str) -> ToolVersion {
        tool_version(version, &json!([{ "tool": "ruby", "version_constraint": constraint }]))
    }

    fn pick(versions: &[ToolVersion], ruby: &str) -> Option<String> {
        newest_compatible(versions, SEMVER, "ruby", &semver(ruby), SEMVER)
            .unwrap()
            .map(|v| v.version.clone())
    }

    fn render(format: &str, version: &Version) -> Result<String, RenderError> {
        ConfigTarget { file: "f".into(), key: "k".into(), format: format.into() }.render(version)
    }

    #[test]
    fn picks_newest_and_falls_back_for_an_older_language() {
        // Oldest first and last, so input order cannot produce the answer.
        let versions = [
            needs_ruby("1.28.2", ">=2.5.0"),
            needs_ruby("1.93.0", ">=2.7.0"),
            needs_ruby("1.50.2", ">=2.6.0"),
        ];
        assert_eq!(pick(&versions, "4.0.10").as_deref(), Some("1.93.0"));
        assert_eq!(pick(&versions, "2.6.10").as_deref(), Some("1.50.2"));
        assert_eq!(pick(&versions, "2.4.0"), None);
    }

    #[test]
    fn orders_versions_numerically() {
        let versions = [needs_ruby("1.100.0", ">=2.7.0"), needs_ruby("1.93.0", ">=2.7.0")];
        assert_eq!(pick(&versions, "4.0.10").as_deref(), Some("1.100.0"));
    }

    #[test]
    fn upper_bound_excludes_a_newer_language() {
        assert_eq!(pick(&[needs_ruby("1.50.2", ">=2.6.0, <3.4")], "4.0.10"), None);
    }

    #[test]
    fn every_edge_on_the_language_must_admit_it() {
        let v = tool_version(
            "1.0.0",
            &json!([
                { "tool": "ruby", "version_constraint": ">=2.7.0" },
                { "tool": "ruby", "version_constraint": "<4.0.0" }
            ]),
        );
        assert_eq!(pick(std::slice::from_ref(&v), "3.4.0").as_deref(), Some("1.0.0"));
        // Each edge rejects alone once, so neither can be ignored.
        assert_eq!(pick(std::slice::from_ref(&v), "2.6.0"), None);
        assert_eq!(pick(&[v], "4.0.10"), None);
    }

    #[test]
    fn exact_pin_admits_only_that_version() {
        let v = tool_version("1.0.0", &json!([{ "tool": "ruby", "version": "3.4.1" }]));
        assert_eq!(pick(std::slice::from_ref(&v), "3.4.1").as_deref(), Some("1.0.0"));
        assert_eq!(pick(&[v], "3.4.2"), None);
    }

    #[test]
    fn soft_and_unrelated_edges_do_not_exclude() {
        let v = tool_version(
            "1.0.0",
            &json!([
                { "tool": "ruby", "version_constraint": ">=9", "required": false },
                { "tool": "node", "version_constraint": ">=99" }
            ]),
        );
        assert_eq!(pick(&[v], "4.0.10").as_deref(), Some("1.0.0"));
    }

    #[test]
    fn required_and_platform_scoped_edges_exclude() {
        let v = tool_version(
            "1.0.0",
            &json!([{
                "tool": "ruby",
                "version_constraint": "<4.0.0",
                "required": true,
                "platforms": ["alpine"]
            }]),
        );
        assert_eq!(pick(std::slice::from_ref(&v), "3.4.0").as_deref(), Some("1.0.0"));
        assert_eq!(pick(&[v], "4.0.10"), None);
    }

    #[test]
    fn prerelease_is_picked_only_without_a_stable_candidate() {
        let rc = needs_ruby("2.0.0-rc.1", ">=2.7.0");
        let stable = needs_ruby("1.93.0", ">=2.7.0");
        assert_eq!(pick(&[stable, rc.clone()], "4.0.10").as_deref(), Some("1.93.0"));
        assert_eq!(pick(&[rc], "4.0.10").as_deref(), Some("2.0.0-rc.1"));
    }

    /// The tool and the language may use different version styles. Neither
    /// input parses under the other's style, so swapping the two errors.
    #[test]
    fn each_style_applies_to_its_own_side() {
        let versions = [needs_ruby("2026.4.1.7", "^2.7.0"), needs_ruby("2026.10.0.1", "^4.0.0")];
        let picked =
            newest_compatible(&versions, VersionStyle::Calver, "ruby", &semver("4.0.10"), SEMVER)
                .unwrap();
        assert_eq!(picked.map(|v| v.version.as_str()), Some("2026.10.0.1"));
    }

    #[test]
    fn malformed_entry_is_an_error_naming_it_not_a_skip() {
        // `~>` is gemspec syntax, the likeliest mistake when copying one in.
        let cases = [
            ("1.93.0", json!({ "tool": "ruby", "version_constraint": "~> 2.7" })),
            ("1.94.0", json!({ "tool": "ruby", "version": "~> 3.4" })),
            ("not-a-version", json!({ "tool": "ruby", "version_constraint": ">=2.7.0" })),
        ];
        for (version, edge) in cases {
            let versions = [tool_version(version, &json!([edge])), needs_ruby("1.50.2", ">=2.6.0")];
            let err = newest_compatible(&versions, SEMVER, "ruby", &semver("4.0.10"), SEMVER)
                .unwrap_err();
            assert!(
                matches!(
                    &err,
                    CompatibilityError::Malformed {
                        tool,
                        version: named,
                        source: VersionError::Semver { .. },
                    } if tool == "rubocop" && named == version
                ),
                "{err:?}"
            );
        }
    }

    /// As strings, `1.93.0` sorts above `1.100.0`.
    #[test]
    fn opaque_tool_versions_are_not_ranked() {
        let pick = |versions: &[ToolVersion]| {
            newest_compatible(versions, VersionStyle::Opaque, "ruby", &semver("4.0.10"), SEMVER)
                .map(|picked| picked.map(|v| v.version.clone()))
        };
        let usable = needs_ruby("1.93.0", ">=2.7.0");
        let too_new = needs_ruby("1.100.0", ">=5.0.0");
        assert_eq!(pick(&[usable.clone(), too_new]).unwrap().as_deref(), Some("1.93.0"));

        let also_usable = needs_ruby("1.100.0", ">=2.7.0");
        let err = pick(&[usable, also_usable]).unwrap_err();
        assert!(
            matches!(&err, CompatibilityError::Unordered { tool } if tool == "rubocop"),
            "{err:?}"
        );
    }

    #[test]
    fn an_edge_with_a_pin_and_a_constraint_must_meet_both() {
        let edge = |constraint: &str| {
            let edge =
                json!({ "tool": "ruby", "version": "3.4.1", "version_constraint": constraint });
            [tool_version("1.0.0", &json!([edge]))]
        };
        assert_eq!(pick(&edge("<3.5.0"), "3.4.1").as_deref(), Some("1.0.0"));
        assert_eq!(pick(&edge("<3.4.0"), "3.4.1"), None);
    }

    #[test]
    fn prerelease_language_needs_a_constraint_naming_one() {
        assert_eq!(pick(&[needs_ruby("1.0.0", ">=2.7.0")], "4.1.0-rc.1"), None);
        let named = [needs_ruby("1.0.0", ">=4.1.0-rc.0")];
        assert_eq!(pick(&named, "4.1.0-rc.1").as_deref(), Some("1.0.0"));
    }

    #[test]
    fn prerelease_language_is_admitted_by_wildcards_and_a_missing_edge() {
        let unconstrained = tool_version("1.0.0", &json!([]));
        for v in [needs_ruby("1.0.0", "*"), needs_ruby("1.0.0", "any"), unconstrained] {
            let picked = pick(std::slice::from_ref(&v), "4.1.0-rc.1");
            assert_eq!(picked.as_deref(), Some("1.0.0"), "{:?}", v.requires);
        }
    }

    #[test]
    fn renders_an_opaque_version() {
        let head = Version::Opaque("edge-2026.a".into());
        assert_eq!(render("{version}", &head).unwrap(), "edge-2026.a");
    }

    #[test]
    fn rejects_a_version_unsafe_to_write_to_a_config_file() {
        for text in ["", "4.0\nEvil: true", "4.0\r", "4.0\"", "4.0'", "4 0", "4.0#", "４.0"] {
            let err = render("{version}", &Version::Opaque(text.into())).unwrap_err();
            assert_eq!(err, RenderError::UnsafeVersion { version: text.into() });
            assert!(!err.to_string().contains(['\n', '\r']), "must print escaped: {err}");
        }
    }

    #[test]
    fn renders_each_placeholder() {
        let ruby = semver("4.0.10");
        assert_eq!(render("{major}.{minor}", &ruby).unwrap(), "4.0");
        assert_eq!(render("{version}", &ruby).unwrap(), "4.0.10");
        assert_eq!(render("py{major}{minor}", &semver("3.14.2")).unwrap(), "py314");
        assert_eq!(render(">= {major}.{minor}.0", &ruby).unwrap(), ">= 4.0.0");
        // Zero padding is lost in parsing, as the docs say.
        let padded = Version::parse("2026.04", VersionStyle::Calver).unwrap();
        assert_eq!(render("{major}.{minor}", &padded).unwrap(), "2026.4");
        assert_eq!(render("{version}", &padded).unwrap(), "2026.4");
    }

    #[test]
    fn rejects_bad_formats() {
        for format in ["{patch}", "{major", "major}", "{}", "{{major}}"] {
            assert_eq!(
                render(format, &semver("4.0.10")),
                Err(RenderError::BadFormat { format: format.into() }),
            );
        }
    }

    #[test]
    fn rejects_a_version_without_the_component() {
        for (version, component) in
            [(Version::Opaque("edge".into()), "major"), (Version::Calver(vec![2026]), "minor")]
        {
            let expected =
                RenderError::MissingComponent { version: version.to_string(), component };
            assert_eq!(render("{major}.{minor}", &version), Err(expected));
        }
    }
}
