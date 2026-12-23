//! Luggage error type and `Result` alias.
//!
//! The CLI maps each variant to an exit code via [`LuggageError::exit_code`]:
//! `0` on success, `2` for "we will not install on this host"
//! ([`LuggageError::UnsupportedPlatform`] or
//! [`LuggageError::NoMatchingInstallMethod`]), and `1` for everything else.
//! Distinguishing the two lets bash callers gate an "install if possible,
//! skip otherwise" pattern without parsing stderr.

use std::fmt;
use std::path::PathBuf;

use containers_common::tooldb::{ActivityScore, CompatibilityError, RenderError};
use containers_common::version::VersionError;
use serde::{Deserialize, Serialize};
use thiserror::Error;

/// Result alias used throughout the luggage crate.
pub type Result<T> = core::result::Result<T, LuggageError>;

/// Stage-aligned classification of an install failure, suitable for
/// inclusion in an evidence row.
///
/// Values match the `error_class` enum in containers-db's
/// `schema/version.schema.json` exactly, so a serialized `ErrorClass`
/// validates as-is against the schema. The mapping from `LuggageError`
/// keeps categorization mechanical: every install-time failure variant
/// maps to a stage; everything else (pre-install resolver, catalog
/// parse, IO) maps to `Unknown`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ErrorClass {
    /// Artifact download failed after retries.
    Download,
    /// 4-tier verification rejected the downloaded artifact.
    Verify,
    /// Install method (rustup-init, script, etc.) failed mid-run.
    InstallMethod,
    /// A `post_install[]` step failed.
    PostInstall,
    /// Post-install `<bin>/<tool> --version` validation failed.
    Validate,
    /// CI runner / network / registry / host-package-manager failure —
    /// anything that wasn't the tool's own fault.
    Infra,
    /// Pre-install resolver, catalog, parse, IO, or otherwise
    /// unclassified error. Older runs predating this enum also surface
    /// here.
    Unknown,
}

impl From<&LuggageError> for ErrorClass {
    fn from(err: &LuggageError) -> Self {
        match err {
            LuggageError::PackageManagerFailed { .. } => Self::Infra,
            // An oversized response is refused by the download layer, before
            // any verification logic sees a byte — so it classifies with the
            // fetch that produced it, not with the tier that would have
            // parsed it.
            LuggageError::DownloadFailed { .. } | LuggageError::ResponseTooLarge { .. } => {
                Self::Download
            }
            LuggageError::VerificationFailed { .. } => Self::Verify,
            // Build-dep removal runs after the method and its post-install
            // steps and before validation, and the schema's closed enum has
            // no cleanup stage, so it classifies with post-install. A refusal
            // there is a catalog defect, not a CI/network fault (#1668).
            LuggageError::PostInstallFailed { .. } | LuggageError::BuildDepRemovalFailed { .. } => {
                Self::PostInstall
            }
            LuggageError::ValidationFailed { .. } => Self::Validate,
            // `chown` and `spawn` are emitted inside install-method
            // execution; any other stage value from a future method
            // also belongs here. The three archive variants are raised by
            // the `binary-tarball` method as it unpacks, which is that
            // method's equivalent of running the installer — a rejected or
            // corrupt archive is an install-method failure, not a download
            // one (the bytes arrived and verified; unpacking them failed).
            LuggageError::InstallStageFailed { .. }
            | LuggageError::UnsupportedArchiveFormat { .. }
            | LuggageError::UnsafeArchiveEntry { .. }
            | LuggageError::ArchiveTooLarge { .. }
            | LuggageError::ArchiveExtractionFailed { .. }
            | LuggageError::ArchiveMergeFailed(_)
            | LuggageError::BuildStepFailed { .. } => Self::InstallMethod,
            LuggageError::Io { .. }
            | LuggageError::Parse { .. }
            | LuggageError::ToolNotFound(_)
            | LuggageError::VersionNotFound { .. }
            | LuggageError::NoCompatibleVersion { .. }
            | LuggageError::NotLanguageDependent { .. }
            | LuggageError::Compatibility(_)
            | LuggageError::ConfigValue { .. }
            | LuggageError::UnsupportedPlatform(_)
            | LuggageError::NoMatchingInstallMethod { .. }
            | LuggageError::VersionParse(_)
            | LuggageError::ActivityBelowThreshold { .. }
            | LuggageError::BelowMinimumRecommended { .. }
            | LuggageError::PlatformDetectionFailed(_)
            | LuggageError::NotImplemented(_)
            | LuggageError::Catalog(_)
            // A dep id with no `system_package` mapping for the host's
            // manager is a catalog data gap, raised before any shell-out —
            // not a runner/network/registry fault, so not `Infra` (#1549).
            | LuggageError::UnknownDependency { .. }
            | LuggageError::TemplateMissingKey(_) => Self::Unknown,
        }
    }
}

/// Detail payload for [`LuggageError::UnsupportedPlatform`].
///
/// Boxed inside the enum variant so the overall error type stays small.
#[derive(Debug, Clone)]
pub struct UnsupportedPlatformDetails {
    /// Tool id.
    pub tool: String,
    /// Tool version that was selected.
    pub version: String,
    /// Distro id.
    pub os: String,
    /// Distro version (when known).
    pub os_version: Option<String>,
    /// CPU architecture.
    pub arch: String,
    /// Structured reason from `support_matrix[].reason`.
    pub reason: Option<String>,
    /// Optional upstream tracking URL.
    pub tracking_url: Option<String>,
}

/// How many files and links an archive contributes, as reported by
/// [`LuggageError::ArchiveMergeFailed`].
///
/// The total is walked best-effort after a merge has already failed, often
/// because of a permission or I/O problem that also hides part of the staging
/// tree. When some of it could not be read the count is only a lower bound,
/// and it renders as `at least N` so it is not mistaken for an exact figure.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EntryTotal {
    /// Every entry was counted.
    Exact(usize),
    /// Part of the tree was unreadable; the true total is at least this.
    AtLeast(usize),
}

impl fmt::Display for EntryTotal {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Exact(n) => write!(f, "{n}"),
            Self::AtLeast(n) => write!(f, "at least {n}"),
        }
    }
}

/// Detail payload for [`LuggageError::ArchiveMergeFailed`]: moving an
/// already-extracted archive from staging into its prefix failed partway.
///
/// The prefix is shared with other tools, so the merge cannot be rolled
/// back safely; instead this reports how far it got, so whoever has to
/// repair a half-installed toolchain knows where to look. The paths that
/// already landed are also logged at `warn` level when this is raised.
#[derive(Debug, Error)]
#[error(
    "merging `{artifact}` into {prefix} failed after {merged} of {total} entries landed, \
     at {path}: {source}"
)]
pub struct ArchiveMergeFailure {
    /// Artifact being installed.
    pub artifact: String,
    /// Extraction prefix the entries were being merged into.
    pub prefix: PathBuf,
    /// Files and links already moved into the prefix before the failure.
    pub merged: usize,
    /// Files and links the archive contributes in total — a lower bound
    /// ([`EntryTotal::AtLeast`]) when part of staging was unreadable.
    pub total: EntryTotal,
    /// Path the failing operation was acting on. Usually the destination
    /// inside the prefix; when reading the extracted tree itself failed it
    /// is the staging path, which is removed once this error returns.
    pub path: PathBuf,
    /// Underlying I/O error.
    #[source]
    pub source: std::io::Error,
}

/// Errors raised by luggage during catalog load and version resolution.
#[derive(Debug, Error)]
pub enum LuggageError {
    /// Filesystem I/O failed.
    #[error("io error at {path}: {source}")]
    Io {
        /// Path being read or written.
        path: PathBuf,
        /// Underlying I/O error.
        #[source]
        source: std::io::Error,
    },

    /// JSON parsing failed for a catalog file.
    #[error("failed to parse {path}: {source}")]
    Parse {
        /// Path of the file that failed to parse.
        path: PathBuf,
        /// Underlying serde error.
        #[source]
        source: serde_json::Error,
    },

    /// Tool id is not present in the catalog.
    #[error("tool `{0}` not found in catalog")]
    ToolNotFound(String),

    /// No version satisfied the requested spec.
    #[error("no version of `{tool}` matches spec `{spec}`")]
    VersionNotFound {
        /// Tool whose versions were searched.
        tool: String,
        /// Human-readable description of the spec.
        spec: String,
    },

    /// Versions matched the spec, but none of them supports the selected
    /// language version.
    #[error("no version of `{tool}` matching `{spec}` is compatible with {language} {version}")]
    NoCompatibleVersion {
        /// Tool whose versions were searched.
        tool: String,
        /// Human-readable description of the spec.
        spec: String,
        /// Catalog id of the language.
        language: String,
        /// Selected language version.
        version: String,
    },

    /// A language version was given for a tool that has no relation to that
    /// language, so it could not have influenced the pick.
    #[error("`{tool}` does not depend on `{language}`, so its version cannot be picked by it")]
    NotLanguageDependent {
        /// Tool being resolved.
        tool: String,
        /// Catalog id of the language.
        language: String,
    },

    /// Catalog data did not allow a pick by language version.
    ///
    /// Boxed to keep the enum small enough for `clippy::result_large_err`.
    #[error("cannot pick a version by language: {0}")]
    Compatibility(#[source] Box<CompatibilityError>),

    /// The tool's config value could not be derived from the language version.
    #[error("cannot derive the config value for `{tool}`: {source}")]
    ConfigValue {
        /// Tool whose `language_target` was rendered.
        tool: String,
        /// Why rendering failed.
        #[source]
        source: RenderError,
    },

    /// The host platform is explicitly unsupported by this tool version.
    ///
    /// Distinct from [`Self::NoMatchingInstallMethod`] in that the catalog
    /// has an `unsupported` row in the support matrix specifically calling
    /// out this combination. The fields are boxed so the [`LuggageError`]
    /// enum stays small enough to satisfy `clippy::result_large_err`.
    #[error("{}", FormatUnsupported(_0))]
    UnsupportedPlatform(Box<UnsupportedPlatformDetails>),

    /// No `install_methods[]` entry's platform predicate matched the host.
    #[error("no install method for {tool}@{version} matches {os}/{arch}")]
    NoMatchingInstallMethod {
        /// Tool id.
        tool: String,
        /// Tool version that was selected.
        version: String,
        /// Distro id.
        os: String,
        /// Distro version (when known).
        os_version: Option<String>,
        /// CPU architecture.
        arch: String,
    },

    /// A version literal in the catalog or a request failed to parse.
    #[error(transparent)]
    VersionParse(#[from] VersionError),

    /// Tool's activity score is below the policy's `min_activity` threshold.
    #[error(
        "tool `{tool}` has activity `{score:?}`, below the policy threshold `{threshold:?}`; \
         pass `--allow-abandoned` or a more permissive `--policy` to override"
    )]
    ActivityBelowThreshold {
        /// Tool id.
        tool: String,
        /// Tool's actual activity tier.
        score: ActivityScore,
        /// Policy's `min_activity` threshold.
        threshold: ActivityScore,
    },

    /// Resolved version is below the tool's `minimum_recommended` and the
    /// policy does not allow it.
    #[error(
        "tool `{tool}` resolved to version `{version}`, below `minimum_recommended` `{minimum}`; \
         pass `--allow-below-min-recommended` to override"
    )]
    BelowMinimumRecommended {
        /// Tool id.
        tool: String,
        /// Resolved version literal.
        version: String,
        /// Tool's `minimum_recommended` value.
        minimum: String,
    },

    /// Auto-detection of the host platform failed (e.g. `/etc/os-release` missing).
    #[error("could not auto-detect platform: {0}")]
    PlatformDetectionFailed(String),

    /// The requested feature is not yet implemented in this build.
    #[error("not implemented: {0}")]
    NotImplemented(&'static str),

    /// Catalog content failed an internal cross-check (e.g. duplicate version).
    #[error("catalog error: {0}")]
    Catalog(String),

    /// An install pipeline stage failed in a way that doesn't map to one of
    /// the more specific variants below.
    #[error("install stage `{stage}` failed: {message}")]
    InstallStageFailed {
        /// Stage identifier (e.g. `"download"`, `"chmod"`).
        stage: &'static str,
        /// Human-readable detail.
        message: String,
    },

    /// 4-tier verification rejected a downloaded artifact.
    #[error("verification (tier {tier}) failed for {tool}@{version}: {reason}")]
    VerificationFailed {
        /// Tool id.
        tool: String,
        /// Tool version.
        version: String,
        /// Verification tier (`1`–`4`).
        tier: u8,
        /// Human-readable detail.
        reason: String,
    },

    /// HTTP fetch failed after the configured retry budget was exhausted.
    #[error("download from {url} failed after {attempts} attempts: {message}")]
    DownloadFailed {
        /// URL being fetched.
        url: String,
        /// Number of attempts before giving up.
        attempts: u32,
        /// Underlying error message.
        message: String,
    },

    /// A buffered HTTP response exceeded the in-memory ceiling.
    ///
    /// Distinct from [`Self::DownloadFailed`] on purpose. A download failure is
    /// transient and worth retrying; an oversized body is deterministic — the
    /// endpoint will serve the same bytes next time — so the two call for
    /// different reactions from both the retry loop and whoever reads the
    /// message. Same split as [`Self::ArchiveTooLarge`] versus
    /// [`Self::ArchiveExtractionFailed`].
    #[error(
        "response from {url} exceeds the {limit}-byte buffered-response ceiling; \
         this endpoint should serve a small checksum document"
    )]
    ResponseTooLarge {
        /// URL that served the oversized body.
        url: String,
        /// Ceiling in force, in bytes.
        limit: u64,
    },

    /// Host package manager (apt/apk/dnf) refused to install one or more
    /// dependency packages.
    #[error("package manager failed: {message}")]
    PackageManagerFailed {
        /// Human-readable detail.
        message: String,
    },

    /// Removing the `purpose: build` system packages after the install
    /// failed (#1524). The package manager itself worked: it refused a
    /// package because something installed still depends on it, or refused
    /// an option-like name before running anything. That points at the
    /// catalog (a runtime need declared as `purpose: build`), not at the
    /// host, so this is kept apart from [`Self::PackageManagerFailed`] and
    /// does not classify as infra (#1668).
    #[error("could not remove build dependencies: {message}")]
    BuildDepRemovalFailed {
        /// Each refused package with the manager's stderr.
        message: String,
    },

    /// A `post_install[]` step failed.
    #[error("post-install step `{step}` failed: {message}")]
    PostInstallFailed {
        /// Step identifier (e.g. `"component_add:rust-src"`).
        step: String,
        /// Human-readable detail.
        message: String,
    },

    /// Post-install validation could not confirm the tool is installed.
    #[error("validation failed for {tool}@{version}: {message}")]
    ValidationFailed {
        /// Tool id.
        tool: String,
        /// Tool version.
        version: String,
        /// Human-readable detail.
        message: String,
    },

    /// A URL template referenced a placeholder we don't have a value for.
    #[error("template substitution: missing key `{0}`")]
    TemplateMissingKey(String),

    /// A downloaded archive's compression could not be determined from its
    /// filename, or is one this build cannot decompress.
    ///
    /// Deliberately an error rather than a skip: a `binary-tarball` method
    /// whose artifact we cannot open has nothing to fall back to, and
    /// silently installing nothing would surface much later as a missing
    /// binary with no explanation.
    #[error("unsupported archive format for `{artifact}`: {message}")]
    UnsupportedArchiveFormat {
        /// Artifact filename the format was inferred from.
        artifact: String,
        /// What was expected (e.g. the recognised extensions).
        message: String,
    },

    /// An archive entry is unsafe to extract: its path or symlink target
    /// would escape the extraction prefix, or its type is outside the
    /// regular-file / directory / symlink allowlist.
    ///
    /// Extraction runs as root during the image build, so an entry with a
    /// `..` component, an absolute path, or a link target pointing outside
    /// the prefix could write anywhere on the filesystem. A device node,
    /// fifo, or hard link is refused by type even when its path is safe —
    /// a hard link because its source is resolved outside our control
    /// (issue #862). Such an archive is rejected outright — never partially
    /// extracted, never skipped entry-by-entry.
    #[error("unsafe archive entry `{entry}` in `{artifact}`: {reason}")]
    UnsafeArchiveEntry {
        /// Artifact the entry came from.
        artifact: String,
        /// The offending entry path, as recorded in the archive.
        entry: String,
        /// Why it was rejected (traversal, absolute path, escaping link,
        /// disallowed entry type).
        reason: String,
    },

    /// An archive's decompressed size exceeded the configured ceiling.
    ///
    /// Distinct from [`Self::ArchiveExtractionFailed`] on purpose: a
    /// decompression bomb and a truncated archive both stop the read early,
    /// and conflating them would tell whoever has to act on it the wrong
    /// thing. Raised on real bytes moved, never on the archive's own
    /// (attacker-controlled) size headers.
    #[error(
        "archive `{artifact}` exceeds the {limit}-byte extraction ceiling; \
         raise LUGGAGE_MAX_EXTRACT_BYTES if this artifact is legitimately larger"
    )]
    ArchiveTooLarge {
        /// Artifact that blew the budget.
        artifact: String,
        /// Ceiling in force, in bytes.
        limit: u64,
    },

    /// Reading or unpacking an archive failed (truncated, corrupt, or an I/O
    /// error while writing an entry).
    #[error("failed to extract `{artifact}`: {message}")]
    ArchiveExtractionFailed {
        /// Artifact being extracted.
        artifact: String,
        /// Underlying error detail.
        message: String,
    },

    /// Moving an already-extracted archive from staging into its prefix
    /// failed partway. See [`ArchiveMergeFailure`] for the fields.
    ///
    /// Boxed so the [`LuggageError`] enum stays small enough to satisfy
    /// `clippy::result_large_err` — two `PathBuf`s, a `String`, an
    /// `io::Error`, and the [`EntryTotal`] tag push it past the threshold on
    /// Windows, where `PathBuf` is wider than on Unix.
    #[error(transparent)]
    ArchiveMergeFailed(Box<ArchiveMergeFailure>),

    /// A `source-build` step exited non-zero.
    ///
    /// Names the step by position and argv rather than dumping the build's
    /// output: a PGO python build emits tens of thousands of lines, and the
    /// actionable part is which step died plus the last few lines of its
    /// stderr. The full output is already in the per-feature log, streamed
    /// as it ran.
    #[error(
        "build step {step}/{total} `{argv}` failed (exit {status}): {stderr_tail}",
        status = status.map_or_else(|| "signal".to_owned(), |c| c.to_string()),
    )]
    BuildStepFailed {
        /// 1-based index of the failing step.
        step: usize,
        /// Number of steps the method declares.
        total: usize,
        /// The step's argv after placeholder substitution, shell-quoted.
        argv: String,
        /// Exit code, or `None` when the process was killed by a signal.
        status: Option<i32>,
        /// Last lines of the step's stderr.
        stderr_tail: String,
    },

    /// One or more catalog dependency ids had no system-package mapping in
    /// this build of luggage, and strict mode (the default) refused to
    /// proceed. Pass `--allow-unknown-deps` to downgrade to a warn-and-skip.
    #[error("unknown dependency id(s) for {manager}: {ids}")]
    UnknownDependency {
        /// Host package manager the lookup was performed against
        /// (e.g. `Apt`, `Apk`, `Dnf`).
        manager: String,
        /// Comma-separated list of the unrecognized dependency ids.
        ids: String,
    },
}

impl LuggageError {
    /// Process exit code the CLI should use for this error.
    ///
    /// `2` — host is unsupported or no install method matched. Callers can
    /// branch on this to skip silently in shim scripts.
    /// `1` — everything else (bug, malformed catalog, missing tool, etc.).
    #[must_use]
    pub const fn exit_code(&self) -> i32 {
        match self {
            Self::UnsupportedPlatform { .. } | Self::NoMatchingInstallMethod { .. } => 2,
            _ => 1,
        }
    }
}

/// Renders [`LuggageError::UnsupportedPlatform`] including the optional
/// `os_version`, `reason`, and `tracking_url` tail. Kept as a separate type
/// so the `#[error(...)]` template can stay terse.
struct FormatUnsupported<'a>(&'a UnsupportedPlatformDetails);

impl fmt::Display for FormatUnsupported<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let UnsupportedPlatformDetails {
            tool,
            version,
            os,
            os_version,
            arch,
            reason,
            tracking_url,
        } = self.0;
        let osv = os_version.as_deref().unwrap_or("any");
        write!(f, "platform {os}/{osv}/{arch} is unsupported for {tool}@{version}")?;
        if let Some(r) = reason {
            write!(f, ": {r}")?;
        }
        if let Some(url) = tracking_url {
            write!(f, " ({url})")?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn entry_total_renders_a_lower_bound_distinctly() {
        assert_eq!(EntryTotal::Exact(3).to_string(), "3");
        assert_eq!(EntryTotal::AtLeast(3).to_string(), "at least 3");
    }

    /// An incomplete count changes only how the total reads: the progress,
    /// failing path, and original I/O error all still come through.
    #[test]
    fn archive_merge_failed_marks_an_incomplete_total() {
        let err = LuggageError::ArchiveMergeFailed(Box::new(ArchiveMergeFailure {
            artifact: "node.tar.xz".into(),
            prefix: PathBuf::from("/usr/local"),
            merged: 2,
            total: EntryTotal::AtLeast(3),
            path: PathBuf::from("/usr/local/lib"),
            source: std::io::Error::new(std::io::ErrorKind::PermissionDenied, "denied"),
        }));
        let message = err.to_string();
        assert!(message.contains("after 2 of at least 3 entries"), "{message}");
        assert!(message.contains("/usr/local/lib: denied"), "{message}");
        let source = std::error::Error::source(&err).expect("source preserved");
        assert_eq!(source.to_string(), "denied");
    }

    #[test]
    fn unsupported_platform_exit_code_is_two() {
        let err = LuggageError::UnsupportedPlatform(Box::new(UnsupportedPlatformDetails {
            tool: "rust".into(),
            version: "1.95.0".into(),
            os: "windows".into(),
            os_version: None,
            arch: "amd64".into(),
            reason: Some("no upstream rustup target".into()),
            tracking_url: None,
        }));
        assert_eq!(err.exit_code(), 2);
    }

    #[test]
    fn no_matching_install_method_exit_code_is_two() {
        let err = LuggageError::NoMatchingInstallMethod {
            tool: "rust".into(),
            version: "1.95.0".into(),
            os: "windows".into(),
            os_version: None,
            arch: "amd64".into(),
        };
        assert_eq!(err.exit_code(), 2);
    }

    #[test]
    fn tool_not_found_exit_code_is_one() {
        let err = LuggageError::ToolNotFound("ghost".into());
        assert_eq!(err.exit_code(), 1);
    }

    #[test]
    fn version_not_found_exit_code_is_one() {
        let err = LuggageError::VersionNotFound { tool: "rust".into(), spec: "9.9.9".into() };
        assert_eq!(err.exit_code(), 1);
    }

    #[test]
    fn activity_below_threshold_exit_code_is_one() {
        let err = LuggageError::ActivityBelowThreshold {
            tool: "ghost".into(),
            score: ActivityScore::Abandoned,
            threshold: ActivityScore::Maintained,
        };
        assert_eq!(err.exit_code(), 1);
        let msg = format!("{err}");
        assert!(msg.contains("ghost"));
        assert!(msg.contains("Abandoned"));
        assert!(msg.contains("Maintained"));
    }

    #[test]
    fn below_minimum_recommended_exit_code_is_one() {
        let err = LuggageError::BelowMinimumRecommended {
            tool: "rust".into(),
            version: "1.50.0".into(),
            minimum: "1.84.0".into(),
        };
        assert_eq!(err.exit_code(), 1);
        let msg = format!("{err}");
        assert!(msg.contains("1.50.0"));
        assert!(msg.contains("1.84.0"));
    }

    #[test]
    fn unsupported_display_includes_reason_and_url() {
        let err = LuggageError::UnsupportedPlatform(Box::new(UnsupportedPlatformDetails {
            tool: "rust".into(),
            version: "1.95.0".into(),
            os: "windows".into(),
            os_version: Some("11".into()),
            arch: "amd64".into(),
            reason: Some("no upstream rustup target".into()),
            tracking_url: Some("https://example.test/123".into()),
        }));
        let msg = format!("{err}");
        assert!(msg.contains("windows/11/amd64"));
        assert!(msg.contains("rust@1.95.0"));
        assert!(msg.contains("no upstream rustup target"));
        assert!(msg.contains("https://example.test/123"));
    }

    #[test]
    fn unsupported_display_handles_missing_os_version() {
        let err = LuggageError::UnsupportedPlatform(Box::new(UnsupportedPlatformDetails {
            tool: "rust".into(),
            version: "1.95.0".into(),
            os: "windows".into(),
            os_version: None,
            arch: "amd64".into(),
            reason: None,
            tracking_url: None,
        }));
        let msg = format!("{err}");
        assert!(msg.contains("windows/any/amd64"));
    }

    #[test]
    fn install_stage_failed_exit_code_is_one() {
        let err = LuggageError::InstallStageFailed {
            stage: "download",
            message: "connection refused".into(),
        };
        assert_eq!(err.exit_code(), 1);
        assert!(format!("{err}").contains("download"));
    }

    #[test]
    fn verification_failed_exit_code_is_one() {
        let err = LuggageError::VerificationFailed {
            tool: "rust".into(),
            version: "1.95.0".into(),
            tier: 3,
            reason: "sha256 mismatch".into(),
        };
        assert_eq!(err.exit_code(), 1);
        let msg = format!("{err}");
        assert!(msg.contains("tier 3"));
        assert!(msg.contains("rust@1.95.0"));
        assert!(msg.contains("sha256 mismatch"));
    }

    #[test]
    fn download_failed_exit_code_is_one() {
        let err = LuggageError::DownloadFailed {
            url: "https://example.test/x".into(),
            attempts: 8,
            message: "timeout".into(),
        };
        assert_eq!(err.exit_code(), 1);
        let msg = format!("{err}");
        assert!(msg.contains("8 attempts"));
    }

    #[test]
    fn package_manager_failed_exit_code_is_one() {
        let err = LuggageError::PackageManagerFailed { message: "apt-get returned 100".into() };
        assert_eq!(err.exit_code(), 1);
    }

    #[test]
    fn post_install_failed_exit_code_is_one() {
        let err = LuggageError::PostInstallFailed {
            step: "component_add:rust-src".into(),
            message: "rustup component add failed".into(),
        };
        assert_eq!(err.exit_code(), 1);
        assert!(format!("{err}").contains("component_add:rust-src"));
    }

    #[test]
    fn validation_failed_exit_code_is_one() {
        let err = LuggageError::ValidationFailed {
            tool: "rust".into(),
            version: "1.95.0".into(),
            message: "rustc --version mismatch".into(),
        };
        assert_eq!(err.exit_code(), 1);
    }

    #[test]
    fn unknown_dependency_exit_code_is_one() {
        let err =
            LuggageError::UnknownDependency { manager: "Apt".into(), ids: "frobnicator".into() };
        assert_eq!(err.exit_code(), 1);
        let msg = format!("{err}");
        assert!(msg.contains("Apt"));
        assert!(msg.contains("frobnicator"));
    }

    #[test]
    fn build_step_failed_names_step_argv_and_tail() {
        let err = LuggageError::BuildStepFailed {
            step: 2,
            total: 3,
            argv: "make -j8".into(),
            status: Some(2),
            stderr_tail: "Error 1".into(),
        };
        assert_eq!(err.exit_code(), 1);
        let msg = format!("{err}");
        assert!(msg.contains("build step 2/3"), "{msg}");
        assert!(msg.contains("`make -j8`"), "{msg}");
        assert!(msg.contains("exit 2"), "{msg}");
        assert!(msg.contains("Error 1"), "{msg}");

        let killed = LuggageError::BuildStepFailed {
            step: 1,
            total: 1,
            argv: "make".into(),
            status: None,
            stderr_tail: String::new(),
        };
        assert!(format!("{killed}").contains("exit signal"));
    }

    #[test]
    fn template_missing_key_exit_code_is_one() {
        let err = LuggageError::TemplateMissingKey("rustup_target".into());
        assert_eq!(err.exit_code(), 1);
        assert!(format!("{err}").contains("rustup_target"));
    }

    #[test]
    fn error_class_maps_runtime_variants_to_their_stage() {
        let cases: &[(LuggageError, ErrorClass)] = &[
            (LuggageError::PackageManagerFailed { message: "apt".into() }, ErrorClass::Infra),
            // A refused build-dep removal is a catalog defect surfacing at the
            // cleanup stage, not infra (#1668).
            (
                LuggageError::BuildDepRemovalFailed { message: "util-linux".into() },
                ErrorClass::PostInstall,
            ),
            (
                LuggageError::DownloadFailed {
                    url: "https://x".into(),
                    attempts: 1,
                    message: "x".into(),
                },
                ErrorClass::Download,
            ),
            // Refused by the download layer before verification sees a byte,
            // so it classifies with the fetch, not with the tier.
            (
                LuggageError::ResponseTooLarge { url: "https://x".into(), limit: 1024 },
                ErrorClass::Download,
            ),
            (
                LuggageError::VerificationFailed {
                    tool: "rust".into(),
                    version: "1.0".into(),
                    tier: 3,
                    reason: "x".into(),
                },
                ErrorClass::Verify,
            ),
            (
                LuggageError::InstallStageFailed { stage: "spawn", message: "x".into() },
                ErrorClass::InstallMethod,
            ),
            (
                LuggageError::PostInstallFailed { step: "x".into(), message: "x".into() },
                ErrorClass::PostInstall,
            ),
            // A failing source-build step is that method running its
            // installer, not a post-install step.
            (
                LuggageError::BuildStepFailed {
                    step: 1,
                    total: 1,
                    argv: "make".into(),
                    status: Some(2),
                    stderr_tail: String::new(),
                },
                ErrorClass::InstallMethod,
            ),
            (
                LuggageError::ValidationFailed {
                    tool: "rust".into(),
                    version: "1.0".into(),
                    message: "x".into(),
                },
                ErrorClass::Validate,
            ),
            // The three archive variants are raised while the binary-tarball
            // method unpacks, which is that method's equivalent of running an
            // installer — so they classify as InstallMethod, not Download.
            // The bytes arrived and verified; turning them into an install is
            // what failed.
            (
                LuggageError::UnsupportedArchiveFormat {
                    artifact: "payload.zip".into(),
                    message: "x".into(),
                },
                ErrorClass::InstallMethod,
            ),
            (
                LuggageError::UnsafeArchiveEntry {
                    artifact: "evil.tar.gz".into(),
                    entry: "../../etc/passwd".into(),
                    reason: "x".into(),
                },
                ErrorClass::InstallMethod,
            ),
            (
                LuggageError::ArchiveExtractionFailed {
                    artifact: "broken.tar.gz".into(),
                    message: "x".into(),
                },
                ErrorClass::InstallMethod,
            ),
            (
                LuggageError::ArchiveMergeFailed(Box::new(ArchiveMergeFailure {
                    artifact: "node.tar.xz".into(),
                    prefix: PathBuf::from("/usr/local"),
                    merged: 1,
                    total: EntryTotal::Exact(2),
                    path: PathBuf::from("/usr/local/bin"),
                    source: std::io::Error::other("x"),
                })),
                ErrorClass::InstallMethod,
            ),
            (
                LuggageError::ArchiveTooLarge {
                    artifact: "bomb.tar.xz".into(),
                    limit: 2 * 1024 * 1024 * 1024,
                },
                ErrorClass::InstallMethod,
            ),
        ];
        for (err, expected) in cases {
            assert_eq!(ErrorClass::from(err), *expected, "{err}");
        }
    }

    #[test]
    fn error_class_maps_pre_install_variants_to_unknown() {
        let cases: Vec<LuggageError> = vec![
            LuggageError::Io { path: PathBuf::from("/x"), source: std::io::Error::other("x") },
            LuggageError::ToolNotFound("ghost".into()),
            LuggageError::VersionNotFound { tool: "rust".into(), spec: "9.9.9".into() },
            LuggageError::NoMatchingInstallMethod {
                tool: "rust".into(),
                version: "1.0".into(),
                os: "darwin".into(),
                os_version: None,
                arch: "amd64".into(),
            },
            LuggageError::ActivityBelowThreshold {
                tool: "ghost".into(),
                score: ActivityScore::Abandoned,
                threshold: ActivityScore::Maintained,
            },
            LuggageError::BelowMinimumRecommended {
                tool: "rust".into(),
                version: "1.0".into(),
                minimum: "1.84.0".into(),
            },
            LuggageError::PlatformDetectionFailed("missing /etc/os-release".into()),
            LuggageError::NotImplemented("x"),
            LuggageError::Catalog("x".into()),
            LuggageError::UnknownDependency { manager: "Apt".into(), ids: "frobnicator".into() },
            LuggageError::TemplateMissingKey("x".into()),
            LuggageError::NoCompatibleVersion {
                tool: "rubocop".into(),
                spec: "latest".into(),
                language: "ruby".into(),
                version: "2.0.0".into(),
            },
            LuggageError::NotLanguageDependent { tool: "rubocop".into(), language: "go".into() },
            LuggageError::Compatibility(Box::new(CompatibilityError::Unordered {
                tool: "rubocop".into(),
            })),
            LuggageError::ConfigValue {
                tool: "rubocop".into(),
                source: RenderError::BadFormat { format: "{".into() },
            },
        ];
        for err in &cases {
            assert_eq!(ErrorClass::from(err), ErrorClass::Unknown, "{err}");
        }
    }

    #[test]
    fn error_class_wire_format_matches_containers_db_schema() {
        // Pin the wire format to the containers-db enum exactly. If the
        // schema changes, this test forces a coordinated update.
        let pairs = [
            (ErrorClass::Download, "\"download\""),
            (ErrorClass::Verify, "\"verify\""),
            (ErrorClass::InstallMethod, "\"install_method\""),
            (ErrorClass::PostInstall, "\"post_install\""),
            (ErrorClass::Validate, "\"validate\""),
            (ErrorClass::Infra, "\"infra\""),
            (ErrorClass::Unknown, "\"unknown\""),
        ];
        for (c, expected) in pairs {
            let got = serde_json::to_string(&c).unwrap();
            assert_eq!(got, expected);
            let back: ErrorClass = serde_json::from_str(expected).unwrap();
            assert_eq!(back, c);
        }
    }
}
