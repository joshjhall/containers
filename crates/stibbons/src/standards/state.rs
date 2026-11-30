//! `.stibbons-standards.yml` — what `setup standards init` applied.
//!
//! Kept separate from `.igor.yml` so the baseline works on any repo, with or
//! without a devcontainer. Two hash maps, deliberately distinct:
//!
//! - `files` — the hash of the bytes stibbons last **wrote** for each target.
//!   This is the provenance `init` classifies against: a file whose on-disk
//!   hash still matches is unedited and safe to update.
//! - `accepted` — the hash of a **user edit** recorded by `setup standards
//!   accept`. `check` treats a file matching its accepted hash as clean, and
//!   `init` never overwrites it without `--force`. Folding these into one map
//!   would make an accepted edit look "unedited" to `init`, which would then
//!   silently clobber it.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

/// File name of the standards state, at the repo root.
pub const STATE_FILE: &str = ".stibbons-standards.yml";

/// Schema version written by this build.
const STATE_VERSION: u32 = 1;

/// Persisted standards state.
#[derive(Debug, Clone, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct StandardsState {
    /// Schema version.
    #[serde(default)]
    pub version: u32,
    /// Where the templates came from (e.g. `containers-db <sha>` or
    /// `dir <path>`).
    #[serde(default)]
    pub source: String,
    /// The containers-db commit SHA of the embedded templates `init` rendered,
    /// so `check` can say the templates moved on, apart from a file being
    /// edited. Empty for a `--templates-dir` render, and in a state file
    /// written before #1649 — additive, so the schema version is unchanged.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub snapshot: String,
    /// Selected language slices.
    #[serde(default)]
    pub slices: Vec<String>,
    /// Selected CI platforms.
    #[serde(default)]
    pub ci: Vec<String>,
    /// Selected IDEs (`vscode`, `zed`); `Some([])` is an explicit `--ide none`.
    /// `None` — a state file written before #1764, when the baseline had no
    /// editor files — means the default, every IDE, exactly as a fresh `init`
    /// without `--ide` would pick. Additive, so the schema version is
    /// unchanged; `init` always writes it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ide: Option<Vec<String>>,
    /// Target → SHA-256 of the bytes stibbons last wrote.
    #[serde(default)]
    pub files: BTreeMap<String, String>,
    /// Target → SHA-256 of a user edit accepted via `setup standards accept`.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub accepted: BTreeMap<String, String>,
}

impl StandardsState {
    /// A fresh state stamped with the current schema version.
    #[must_use]
    pub fn new() -> Self {
        Self { version: STATE_VERSION, ..Self::default() }
    }

    /// Load the state from `path`, or `None` when it does not exist.
    ///
    /// # Errors
    ///
    /// Returns an error when the file exists but cannot be read or parsed, or
    /// was written by a newer stibbons (unknown schema version).
    pub fn load(path: &Path) -> Result<Option<Self>, Box<dyn std::error::Error>> {
        let text = match std::fs::read_to_string(path) {
            Ok(t) => t,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(format!("failed to read {}: {e}", path.display()).into()),
        };
        let state: Self = serde_saphyr::from_str(&text)
            .map_err(|e| format!("failed to parse {}: {e}", path.display()))?;
        if state.version > STATE_VERSION {
            return Err(format!(
                "{} has schema version {}, newer than this stibbons supports ({STATE_VERSION}); \
                 upgrade stibbons",
                path.display(),
                state.version
            )
            .into());
        }
        Ok(Some(state))
    }

    /// Write the state to [`STATE_FILE`] under `root`.
    ///
    /// Refuses when the state file (or a directory above it, under `root`) is a
    /// symlink: a hostile checkout could otherwise point it at any file the user
    /// can write. The guard lives here, not at call sites, so no caller can
    /// skip it.
    ///
    /// # Errors
    ///
    /// Returns an error for a symlinked state path or a failed serialization,
    /// or a [`StateSaveError`] (with the [`std::io::Error`] as its source) when
    /// the write fails.
    pub fn save(&self, root: &Path) -> Result<(), Box<dyn std::error::Error>> {
        super::fsutil::ensure_no_symlink(root, STATE_FILE)?;
        let path = root.join(STATE_FILE);
        let body = serde_saphyr::to_string(self)?;
        let text = format!(
            "# Managed by `stibbons setup standards`. Records which repo-baseline\n\
             # files were applied and their hashes, for drift detection.\n{body}"
        );
        std::fs::write(&path, text).map_err(|source| StateSaveError { path, source })?;
        Ok(())
    }
}

/// Writing [`STATE_FILE`] failed. Chained like the other standards errors:
/// `Display` names the path, and the [`std::io::Error`] is the
/// [`source`](std::error::Error::source).
#[derive(Debug)]
pub struct StateSaveError {
    path: PathBuf,
    source: std::io::Error,
}

impl std::fmt::Display for StateSaveError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "failed to write {}", self.path.display())
    }
}

impl std::error::Error for StateSaveError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        Some(&self.source)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn missing_file_loads_as_none() {
        let tmp = tempfile::tempdir().unwrap();
        assert!(StandardsState::load(&tmp.path().join(STATE_FILE)).unwrap().is_none());
    }

    #[test]
    fn round_trips() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join(STATE_FILE);
        let mut s = StandardsState::new();
        s.source = "containers-db a2c04c8c22c71a73ba8e9b206db1c3ba1e712e24".into();
        s.snapshot = "a2c04c8c22c71a73ba8e9b206db1c3ba1e712e24".into();
        s.slices = vec!["python".into(), "shell".into()];
        s.ci = vec!["github".into()];
        s.ide = Some(vec!["zed".into()]);
        s.files.insert("justfile".into(), "abc".into());
        s.accepted.insert("ruff.toml".into(), "def".into());
        s.save(tmp.path()).unwrap();
        assert_eq!(StandardsState::load(&path).unwrap().unwrap(), s);
    }

    #[cfg(unix)]
    #[test]
    fn save_refuses_symlinked_state_file() {
        let tmp = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        let ext = outside.path().join("victim");
        std::fs::write(&ext, "keep\n").unwrap();
        std::os::unix::fs::symlink(&ext, tmp.path().join(STATE_FILE)).unwrap();
        let err = StandardsState::new().save(tmp.path()).unwrap_err().to_string();
        assert!(err.contains("is a symlink"), "{err}");
        assert_eq!(std::fs::read_to_string(&ext).unwrap(), "keep\n");
    }

    #[test]
    fn failed_save_keeps_io_error_as_source() {
        use std::error::Error as _;
        let tmp = tempfile::tempdir().unwrap();
        // A directory where the state file goes fails the write, for root too.
        std::fs::create_dir(tmp.path().join(STATE_FILE)).unwrap();
        let err = StandardsState::new().save(tmp.path()).unwrap_err();
        let save = err.downcast_ref::<StateSaveError>().expect("typed save error");
        assert_eq!(
            save.to_string(),
            format!("failed to write {}", tmp.path().join(STATE_FILE).display())
        );
        assert!(save.source().expect("source").is::<std::io::Error>(), "{save}");
    }

    /// A state file written before #1649 has no `snapshot`; it still loads,
    /// and an empty snapshot is not written back.
    #[test]
    fn snapshot_is_optional_and_omitted_when_empty() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join(STATE_FILE);
        std::fs::write(&path, "version: 1\nsource: librarian 0.18.0\nslices: [shell]\n").unwrap();
        let s = StandardsState::load(&path).unwrap().unwrap();
        assert_eq!(s.snapshot, "");
        assert_eq!(s.source, "librarian 0.18.0");
        s.save(tmp.path()).unwrap();
        let text = std::fs::read_to_string(&path).unwrap();
        assert!(!text.contains("snapshot"), "{text}");
    }

    /// `--ide none` (an empty list) survives a save/load as `Some([])`, distinct
    /// from a missing key.
    #[test]
    fn empty_ide_selection_round_trips_distinct_from_absent() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join(STATE_FILE);
        let mut s = StandardsState::new();
        s.ide = Some(Vec::new());
        s.save(tmp.path()).unwrap();
        assert_eq!(StandardsState::load(&path).unwrap().unwrap().ide, Some(Vec::new()));

        std::fs::write(&path, "version: 1\nslices: [shell]\nci: [github]\n").unwrap();
        assert_eq!(StandardsState::load(&path).unwrap().unwrap().ide, None);
    }

    #[test]
    fn rejects_newer_schema() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join(STATE_FILE);
        std::fs::write(&path, "version: 99\n").unwrap();
        let err = StandardsState::load(&path).unwrap_err().to_string();
        assert!(err.contains("newer than this stibbons supports"), "{err}");
    }

    #[test]
    fn malformed_file_errors() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join(STATE_FILE);
        std::fs::write(&path, "files: [not, a, map\n").unwrap();
        assert!(StandardsState::load(&path).is_err());
    }
}
