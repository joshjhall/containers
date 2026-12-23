//! The installer's outputs: the [`InstallPlan`] a run starts from and the
//! [`InstallReport`] it ends with, plus the builders for each exit path.

use std::path::PathBuf;

use containers_common::tooldb::InstalledDependency;
use serde::{Deserialize, Serialize};

use crate::error::{ErrorClass, LuggageError, Result};
use crate::resolver::ResolvedInstall;

use super::{Installer, StageOutcome, StageRun, logging, verify};

/// A fully substituted install plan ready to execute.
///
/// Returned by [`Installer::plan`]. With `--dry-run` this is what the CLI
/// prints; otherwise it is consumed internally by [`Installer::run`].
#[derive(Debug, Clone, Serialize)]
pub struct InstallPlan {
    /// Tool id.
    pub tool: String,
    /// Concrete version chosen.
    pub version: String,
    /// `install_methods[].name` of the chosen method.
    pub method_name: String,
    /// Verification tier (`1`–`4`).
    pub verification_tier: u8,
    /// Fully substituted source URL (no `{rustup_target}` placeholders).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source_url: Option<String>,
    /// Fully substituted checksum URL when applicable (tier 3).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub checksum_url: Option<String>,
    /// Installer argv (from `Invoke::args`).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub invoke_args: Option<Vec<String>>,
    /// Catalog `Dependency.tool` ids that will be installed via the host
    /// package manager, translated to per-distro names.
    pub system_packages: Vec<String>,
    /// Catalog `Dependency.tool` ids that had no system-package mapping in
    /// this build of luggage. Under strict mode these abort the install;
    /// under `--allow-unknown-deps` they are skipped and surfaced here.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub skipped_dependencies: Vec<String>,
    /// Number of post-install steps to run.
    pub post_install_steps: usize,
    /// User the install will run as.
    pub user: String,
}

/// Outcome of an install run — emitted on success, skip, dry-run, and
/// failure paths alike when callers use [`Installer::run_with_report`].
///
/// Evidence-run CI ([containers#473]) feeds this struct (via the CLI's
/// `--json-report` flag) to the `record-evidence` wrapper, which combines
/// it with runner-supplied metadata (image digest, `ci_run`, tuple coords)
/// into a `tested[]` row for containers-db.
///
/// [containers#473]: https://github.com/joshjhall/containers/issues/473
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct InstallReport {
    /// Tool id.
    pub tool: String,
    /// Concrete version installed.
    pub version: String,
    /// `true` if the idempotency check skipped the install.
    pub already_installed: bool,
    /// Path to the per-feature log file.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub log_path: Option<PathBuf>,
    /// Wallclock duration of [`Installer::run_with_report`] from entry
    /// to return — covers idempotency check + all stages.
    pub duration_seconds: f64,
    /// Trimmed output captured from the validate stage's
    /// `<bin>/<tool> --version` invocation. Populated on success;
    /// `None` on skip, dry-run, and failure paths.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version_output: Option<String>,
    /// Stage-aligned failure category. `Some` iff the run failed.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error_class: Option<ErrorClass>,
    /// System dependencies resolved to their concrete installed versions.
    /// Populated on the success path only when
    /// [`InstallerOptions::record_dependency_versions`] is set (the CLI ties
    /// this to `--json-report`); `None` on skip, dry-run, and failure paths
    /// and whenever recording is disabled. Best-effort per dep.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dependencies: Option<Vec<InstalledDependency>>,
    /// Catalog dependency ids that had no system-package mapping and were
    /// skipped. Only populated when the installer ran in non-strict mode
    /// (`--allow-unknown-deps`); strict mode turns the same condition into a
    /// failure. `skip_serializing_if` keeps the wire shape byte-identical to
    /// the pre-#644 report when empty, so existing evidence rows are
    /// unaffected.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub skipped_dependencies: Vec<String>,
    /// Verifications that succeeded on weaker grounds than the tier name
    /// alone suggests: tier-4 TOFU acceptances, and gems, whose runtime
    /// dependencies are not verified. Only set on success; a failed install
    /// leaves its warnings in the build log.
    ///
    /// This is the field that keeps a TOFU acceptance from being a
    /// console-only event: without it, an artifact accepted with no publisher
    /// checksum would look identical to a properly verified one in every
    /// downstream consumer of this report. Like `skipped_dependencies`,
    /// `skip_serializing_if` keeps the wire shape byte-identical to the
    /// pre-#810 report when empty, so existing evidence rows are unaffected.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub warnings: Vec<verify::VerificationWarning>,
    /// Tier (`1`–`4`) the artifact was verified at. `Some` only when the
    /// verify stage actually ran and passed; `None` on skip, dry-run, and
    /// failure paths, so a consumer can never read a tier off an install
    /// that was not verified.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub verification_tier: Option<u8>,
    /// `purpose: build` system packages this run installed and then removed
    /// once the method finished (#1524). Set on success and on a failed
    /// method alike. `skip_serializing_if` keeps the wire shape byte-identical
    /// to the pre-#1524 report when nothing was removed.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub removed_build_dependencies: Vec<String>,
}

impl Installer {
    /// Turn the outcome of [`Self::run_stages`] into the install report.
    ///
    /// Split out of [`Self::run_with_report`] so the wiring — notably that
    /// the removed build-dependency list reaches the report on success and on
    /// failure alike — is unit-testable without running any stage (#1635).
    pub(super) fn report_from_stages(
        resolved: &ResolvedInstall,
        stages: StageRun,
        skipped_dependencies: Vec<String>,
        logger: Option<logging::FeatureLogger>,
        duration_seconds: f64,
    ) -> (InstallReport, Result<()>) {
        let StageRun { removed_build_dependencies, result } = stages;
        match result {
            Ok(StageOutcome { version_output, warnings, dependencies }) => {
                if let Some(l) = &logger {
                    l.feature_end();
                }
                let report = InstallReport {
                    tool: resolved.tool.clone(),
                    version: resolved.version.clone(),
                    already_installed: false,
                    log_path: logger.map(|l| l.path().to_owned()),
                    duration_seconds,
                    version_output: Some(version_output),
                    error_class: None,
                    dependencies,
                    skipped_dependencies,
                    warnings,
                    verification_tier: Some(resolved.verification_tier),
                    removed_build_dependencies,
                };
                (report, Ok(()))
            }
            Err(e) => {
                let mut report = Self::report_failure(resolved, &e, logger, duration_seconds);
                report.removed_build_dependencies = removed_build_dependencies;
                (report, Err(e))
            }
        }
    }

    pub(super) fn report_skipped(
        resolved: &ResolvedInstall,
        logger: Option<logging::FeatureLogger>,
        duration_seconds: f64,
    ) -> InstallReport {
        if let Some(l) = &logger {
            l.message(&format!(
                "{}@{} already installed; skipping",
                resolved.tool, resolved.version
            ));
            l.feature_end();
        }
        InstallReport {
            tool: resolved.tool.clone(),
            version: resolved.version.clone(),
            already_installed: true,
            log_path: logger.map(|l| l.path().to_owned()),
            duration_seconds,
            version_output: None,
            error_class: None,
            dependencies: None,
            skipped_dependencies: Vec::new(),
            warnings: Vec::new(),
            verification_tier: None,
            removed_build_dependencies: Vec::new(),
        }
    }

    pub(super) fn report_dry_run(
        plan: InstallPlan,
        logger: Option<logging::FeatureLogger>,
        duration_seconds: f64,
    ) -> InstallReport {
        if let Some(l) = &logger {
            l.message("dry-run: stopping after plan");
            l.feature_end();
        }
        InstallReport {
            tool: plan.tool,
            version: plan.version,
            already_installed: false,
            log_path: logger.map(|l| l.path().to_owned()),
            duration_seconds,
            version_output: None,
            error_class: None,
            dependencies: None,
            skipped_dependencies: plan.skipped_dependencies,
            warnings: Vec::new(),
            verification_tier: None,
            removed_build_dependencies: Vec::new(),
        }
    }

    pub(super) fn report_failure(
        resolved: &ResolvedInstall,
        err: &LuggageError,
        logger: Option<logging::FeatureLogger>,
        duration_seconds: f64,
    ) -> InstallReport {
        if let Some(l) = &logger {
            l.message(&format!("install failed: {err}"));
            l.feature_end();
        }
        InstallReport {
            tool: resolved.tool.clone(),
            version: resolved.version.clone(),
            already_installed: false,
            log_path: logger.map(|l| l.path().to_owned()),
            duration_seconds,
            version_output: None,
            error_class: Some(ErrorClass::from(err)),
            dependencies: None,
            skipped_dependencies: Vec::new(),
            warnings: Vec::new(),
            verification_tier: None,
            removed_build_dependencies: Vec::new(),
        }
    }
}
