//! The host platform settings spec, read from the pinned `repo-baseline` crate.
//!
//! containers-db ships three spec files under `baseline/platform/`
//! (`github.yml`, `gitlab.yml`, `labels.yml`), each carrying `version: 1`. They
//! compile into stibbons through [`repo_baseline::platform`], so the spec is
//! always the one the `Cargo.toml` rev pins.
//!
//! A consumer must refuse a spec `version` it does not know: [`SpecFile::parse`]
//! does so, naming the file and the version, and the caller loads every file it
//! needs before making any host call.
//!
//! A setting whose line carries a trailing `# per-repo` comment is a per-repo
//! choice (e.g. `merge_method`, `approvals_required`): the spec value only seeds
//! a newly created resource and is never reported as drift. YAML parsers drop
//! comments, so [`per_repo_keys`] scans the raw text for them.

use std::collections::BTreeSet;

use serde_json::Value;

use crate::labels::LabelDef;

/// The spec `version` this stibbons understands.
pub const KNOWN_VERSION: u64 = 1;

/// The GitHub settings file.
pub const GITHUB: &str = "github.yml";
/// The GitLab settings file.
pub const GITLAB: &str = "gitlab.yml";
/// The label vocabulary file.
pub const LABELS: &str = "labels.yml";

/// One parsed spec file.
#[derive(Debug, Clone)]
pub struct SpecFile {
    /// The file's platform-relative name, for messages.
    pub name: String,
    /// The parsed document (the `version` key included).
    pub doc: Value,
    /// Keys marked `# per-repo`: never drift, seeded only on create.
    pub per_repo: BTreeSet<String>,
}

impl SpecFile {
    /// Load `name` from the spec embedded in this binary.
    ///
    /// # Errors
    ///
    /// Returns an error when the file is not embedded, is not UTF-8 YAML, or
    /// carries a `version` other than [`KNOWN_VERSION`].
    pub fn embedded(name: &str) -> Result<Self, String> {
        let bytes = repo_baseline::platform::get(name).ok_or_else(|| {
            format!(
                "platform spec `{name}` is not in the repo-baseline snapshot built into stibbons"
            )
        })?;
        let text = std::str::from_utf8(bytes)
            .map_err(|e| format!("platform spec `{name}` is not UTF-8: {e}"))?;
        Self::parse(name, text)
    }

    /// Parse spec text, refusing an unknown or missing `version`.
    ///
    /// # Errors
    ///
    /// Returns an error naming `name` when the text is not a YAML mapping or its
    /// `version` is not [`KNOWN_VERSION`].
    pub fn parse(name: &str, text: &str) -> Result<Self, String> {
        let doc: Value = serde_saphyr::from_str(text)
            .map_err(|e| format!("platform spec `{name}` is not valid YAML: {e}"))?;
        if !doc.is_object() {
            return Err(format!("platform spec `{name}` is not a YAML mapping"));
        }
        match doc.get("version") {
            Some(v) if v.as_u64() == Some(KNOWN_VERSION) => {}
            Some(v) => {
                return Err(format!(
                    "platform spec `{name}` has version {v}, which this stibbons does not know \
                     (it reads version {KNOWN_VERSION}); upgrade stibbons"
                ));
            }
            None => {
                return Err(format!(
                    "platform spec `{name}` has no `version` (expected {KNOWN_VERSION})"
                ));
            }
        }
        Ok(Self { name: name.to_string(), doc, per_repo: per_repo_keys(text) })
    }

    /// The top-level section `key`, or an error naming the file.
    ///
    /// # Errors
    ///
    /// Returns an error when the section is missing or not a mapping.
    pub fn section(&self, key: &str) -> Result<&serde_json::Map<String, Value>, String> {
        self.doc
            .get(key)
            .and_then(Value::as_object)
            .ok_or_else(|| format!("platform spec `{}` has no `{key}:` mapping", self.name))
    }

    /// True when `key` is marked `# per-repo`.
    #[must_use]
    pub fn is_per_repo(&self, key: &str) -> bool {
        self.per_repo.contains(key)
    }

    /// The `labels:` list as label definitions.
    ///
    /// # Errors
    ///
    /// Returns an error when `labels:` is missing, or an entry lacks a name or
    /// has an invalid color.
    pub fn labels(&self) -> Result<Vec<LabelDef>, String> {
        let list = self
            .doc
            .get("labels")
            .and_then(Value::as_array)
            .ok_or_else(|| format!("platform spec `{}` has no `labels:` list", self.name))?;
        list.iter()
            .map(|entry| {
                let label: LabelDef = serde_json::from_value(entry.clone()).map_err(|e| {
                    format!("platform spec `{}`: bad label {entry}: {e}", self.name)
                })?;
                label.validate().map_err(|e| format!("platform spec `{}`: {e}", self.name))?;
                Ok(label)
            })
            .collect()
    }
}

/// Keys whose line carries a trailing `# per-repo` comment.
///
/// `  merge_method: merge # per-repo: ...` yields `merge_method`.
#[must_use]
pub fn per_repo_keys(text: &str) -> BTreeSet<String> {
    text.lines()
        .filter_map(|line| {
            let (code, comment) = line.split_once('#')?;
            if !comment.trim_start().starts_with("per-repo") {
                return None;
            }
            let (key, _) = code.split_once(':')?;
            let key = key.trim().trim_start_matches("- ").trim();
            (!key.is_empty()).then(|| key.to_string())
        })
        .collect()
}

/// The labels the platform spec defines, for `labels sync` precedence.
///
/// # Errors
///
/// As [`SpecFile::embedded`] and [`SpecFile::labels`].
pub fn platform_labels() -> Result<Vec<LabelDef>, String> {
    SpecFile::embedded(LABELS)?.labels()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn embedded_files_parse_at_the_known_version() {
        for name in [GITHUB, GITLAB, LABELS] {
            let spec = SpecFile::embedded(name).unwrap();
            assert_eq!(spec.doc["version"], KNOWN_VERSION, "{name}");
        }
    }

    #[test]
    fn per_repo_keys_match_the_embedded_spec() {
        // Pins the exact per-repo set: a new `# per-repo` key in a future spec
        // must be a deliberate decision here, not silently unmanaged.
        let gh = SpecFile::embedded(GITHUB).unwrap();
        assert_eq!(
            gh.per_repo.iter().map(String::as_str).collect::<Vec<_>>(),
            ["required_approving_review_count"]
        );
        let gl = SpecFile::embedded(GITLAB).unwrap();
        assert_eq!(
            gl.per_repo.iter().map(String::as_str).collect::<Vec<_>>(),
            ["approvals_required", "merge_method"]
        );
        assert!(SpecFile::embedded(LABELS).unwrap().per_repo.is_empty());
    }

    #[test]
    fn unknown_version_is_refused_naming_file_and_version() {
        let err = SpecFile::parse("github.yml", "version: 2\nrepository: {}\n").unwrap_err();
        assert!(err.contains("`github.yml`"), "{err}");
        assert!(err.contains("version 2"), "{err}");
    }

    #[test]
    fn missing_version_is_refused() {
        let err = SpecFile::parse("gitlab.yml", "project: {}\n").unwrap_err();
        assert!(err.contains("`gitlab.yml`") && err.contains("no `version`"), "{err}");
    }

    #[test]
    fn string_version_is_refused() {
        let err = SpecFile::parse("labels.yml", "version: \"1\"\nlabels: []\n").unwrap_err();
        assert!(err.contains("does not know"), "{err}");
    }

    #[test]
    fn per_repo_scan_ignores_other_comments() {
        let text = "a: 1 # per-repo: raise later\nb: 2 # not per-repo\nc: 3\n# per-repo\n";
        assert_eq!(per_repo_keys(text).into_iter().collect::<Vec<_>>(), ["a"]);
    }

    #[test]
    fn labels_parse_with_valid_colors() {
        let labels = platform_labels().unwrap();
        assert!(labels.iter().any(|l| l.name == "status/blocked"));
        assert!(labels.iter().all(|l| l.validate().is_ok()));
    }

    #[test]
    fn a_bad_label_color_is_an_error() {
        let spec = SpecFile::parse(
            "labels.yml",
            "version: 1\nlabels:\n  - { name: x, color: nothex, description: d }\n",
        )
        .unwrap();
        assert!(spec.labels().unwrap_err().contains("invalid color"));
    }
}
