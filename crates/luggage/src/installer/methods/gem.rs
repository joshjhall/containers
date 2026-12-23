//! `language-package-manager` for ruby: install a verified `.gem` file.
//!
//! The gem has already been downloaded and checked against the catalog's
//! verification tier when [`run`] is called, so a mismatch stops the install
//! before `gem` starts. `gem` is given the path of that file, never the
//! tool's name, which it would fetch again without our check.
//!
//! # Runtime dependencies
//!
//! A gem names its runtime dependencies by version range, and the catalog has
//! no field to pin them, so `gem` resolves and fetches them itself, from the
//! sources the host configures (<https://rubygems.org> by default). They are
//! only as safe as those sources: TLS protects them by default, but not from
//! an `http://` mirror. [`dependency_warning`] reports that they are
//! unverified, and [`preflight`] refuses the install when verified downloads
//! are required.
//!
//! # Downgrades
//!
//! `gem` keeps versions side by side, and the command it installs runs the
//! newest one. Installing an older release than one already present therefore
//! fails validation, which finds the newer version. Luggage does not remove
//! the newer gem, since something else may depend on it.
//!
//! # Who runs it
//!
//! `gem` runs as the luggage process (root during an image build), like a
//! `source-build` step: it writes to ruby's own gem directory and to
//! `bin_root`. It inherits any `GEM_*` variables, which the later validate
//! probe sees too.

use std::path::Path;

use super::layout::{build_env, prepare_cache_dirs};
use super::{MethodContext, StreamingCommand};
use crate::error::{LuggageError, Result};
use crate::installer::verify::VerificationWarning;
use crate::resolver::ResolvedInstall;

/// Refuse a gem install that cannot succeed or is not allowed, before
/// anything is downloaded.
///
/// # Errors
///
/// - [`LuggageError::Catalog`] when `artifact_name` does not end in `.gem`:
///   `gem install` treats any other argument as the name of a gem to fetch.
/// - [`LuggageError::VerificationFailed`] when `require_verified` is set,
///   since the runtime dependencies are not verified.
pub fn preflight(
    resolved: &ResolvedInstall,
    artifact_name: &str,
    require_verified: bool,
) -> Result<()> {
    require_gem_file(Path::new(artifact_name))?;
    if require_verified {
        return Err(LuggageError::VerificationFailed {
            tool: resolved.tool.clone(),
            version: resolved.version.clone(),
            tier: resolved.verification_tier,
            reason: "installing a gem is not allowed while verified downloads are required: the \
                     gem itself is verified, but `gem` fetches its runtime dependencies with no \
                     pinned checksum. To accept the risk, drop the \
                     `--require-verified-downloads` flag and set \
                     REQUIRE_VERIFIED_DOWNLOADS=false"
                .to_owned(),
        });
    }
    Ok(())
}

/// The warning raised for every verified gem: `digest` covers the gem, not what
/// `gem` fetches for it.
#[must_use]
pub fn dependency_warning(resolved: &ResolvedInstall, digest: &str) -> VerificationWarning {
    VerificationWarning {
        tier: resolved.verification_tier,
        tool: resolved.tool.clone(),
        version: resolved.version.clone(),
        algorithm: resolved.verification.algorithm.clone(),
        digest: digest.to_owned(),
        message: format!(
            "{}@{}: the gem was verified, but `gem` fetches any missing runtime dependencies \
             itself, with no pinned version or checksum",
            resolved.tool, resolved.version,
        ),
    }
}

/// Install the verified gem file at `ctx.artifact`.
///
/// # Errors
///
/// - [`LuggageError::Catalog`] when the artifact is not a `.gem` file.
/// - [`LuggageError::Io`] when a path cannot be made absolute or `bin_root`
///   cannot be created.
/// - [`LuggageError::InstallStageFailed`] when `gem` cannot be started or
///   exits non-zero, or a cache-dir `chown` fails.
pub fn run(ctx: &MethodContext<'_>) -> Result<()> {
    require_gem_file(ctx.artifact)?;

    // `gem` runs in the scratch dir, so relative roots are resolved first.
    let absolute = |path: &Path| {
        std::path::absolute(path).map_err(|e| LuggageError::Io { path: path.to_owned(), source: e })
    };
    let artifact = absolute(ctx.artifact)?;
    let bin_root = absolute(ctx.bin_root)?;
    std::fs::create_dir_all(&bin_root)
        .map_err(|e| LuggageError::Io { path: bin_root.clone(), source: e })?;

    let own_gem = bin_root.join("gem");
    let program = if own_gem.is_file() { own_gem.display().to_string() } else { "gem".to_owned() };
    let mut args: Vec<String> =
        ["install", "--no-document", "--minimal-deps", "--bindir"].map(str::to_owned).to_vec();
    args.push(bin_root.display().to_string());
    // `gem` passes everything after `--` to the extension build, so the file
    // goes before it.
    let split = ctx.args.iter().position(|a| a == "--").unwrap_or(ctx.args.len());
    let (gem_args, build_args) = ctx.args.split_at(split);
    args.extend_from_slice(gem_args);
    args.push(artifact.display().to_string());
    args.extend_from_slice(build_args);

    let cmd = StreamingCommand {
        program: &program,
        args: &args,
        cwd: artifact.parent().unwrap_or(&bin_root),
        env: &build_env(ctx),
        env_remove: &[],
    };
    let failed = |message| LuggageError::InstallStageFailed { stage: "gem", message };
    let outcome = ctx
        .runner
        .run_streaming(&cmd, &mut |line| {
            if let Some(l) = ctx.log {
                l.message(line);
            } else {
                tracing::info!("{line}");
            }
        })
        .map_err(|e| failed(format!("could not run `{program}`; is ruby installed? ({e})")))?;

    // After the install, unlike the other methods: `gem` runs as root, so
    // chowning first would leave whatever it wrote there root-owned. A failed
    // install may have written there too, but its own error is the one to report.
    let chowned = prepare_cache_dirs(ctx);
    if !outcome.success() {
        if let Err(e) = chowned {
            tracing::warn!("cache directories may be left root-owned: {e}");
        }
        return Err(failed(format!(
            "`gem install` exited with status {:?}: {}",
            outcome.status,
            String::from_utf8_lossy(&outcome.stderr).trim_end(),
        )));
    }
    chowned
}

/// `gem install` reads its argument as a file only when it ends in `.gem`.
fn require_gem_file(artifact: &Path) -> Result<()> {
    if artifact.extension().is_some_and(|ext| ext == "gem") {
        return Ok(());
    }
    Err(LuggageError::Catalog(format!(
        "a gem's `source_url_template` must end in a `.gem` file name, got `{}`",
        artifact.file_name().unwrap_or(artifact.as_os_str()).display(),
    )))
}
