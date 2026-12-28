//! Installing a gem through the whole [`Installer`] pipeline, with only its
//! external effects faked: HTTP via [`MockHttpClient`] and `gem` via
//! [`RecordingRunner`]. The validate probe really runs, as a shell shim.

#![cfg(unix)]

use std::collections::BTreeMap;
use std::fs;
use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use containers_common::tooldb::Invoke;
use luggage::installer::download::MockHttpClient;
use luggage::installer::methods::{CommandOutcome, ProcessRunner, RecordingRunner};
use luggage::installer::verify::sha::digest_hex;
use luggage::{
    Catalog, CatalogSource, ErrorClass, InstallReport, Installer, InstallerOptions, LuggageError,
    Platform, ResolutionPolicy, ResolvedInstall, VersionSpec,
};
use tempfile::TempDir;

const GEM_URL: &str = "https://rubygems.org/downloads/rubocop-1.93.0.gem";
const GEM: &[u8] = b"gem bytes";

/// The fixture catalog's rubocop, pinned to the digest of [`GEM`].
fn rubocop() -> ResolvedInstall {
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("testdata/fixtures-catalog");
    let platform =
        Platform { os: "debian".into(), os_version: Some("13".into()), arch: "amd64".into() };
    let mut resolved = Catalog::load(CatalogSource::LocalPath(root))
        .unwrap()
        .resolve_for_language(
            "rubocop",
            &VersionSpec::Latest,
            &platform,
            &ResolutionPolicy::default(),
            "ruby",
            "4.0.10",
        )
        .unwrap();
    resolved.verification.pinned_checksum = Some(digest_hex(Some("sha256"), GEM).unwrap());
    resolved
}

struct Host {
    root: TempDir,
    runner: Arc<RecordingRunner>,
    served: Option<&'static [u8]>,
    options: InstallerOptions,
}

impl Host {
    fn new() -> Self {
        let root = TempDir::new().unwrap();
        let bin_root = root.path().join("bin");
        fs::create_dir_all(&bin_root).unwrap();
        // What the validate stage runs once `gem` has supposedly installed it.
        let shim = bin_root.join("rubocop");
        fs::write(&shim, "#!/bin/sh\necho 1.93.0\n").unwrap();
        fs::set_permissions(&shim, fs::Permissions::from_mode(0o755)).unwrap();
        let options = InstallerOptions {
            bin_root,
            cache_root: root.path().join("cache"),
            log_dir: root.path().join("log"),
            tmp_root: root.path().join("tmp"),
            user_override: Some("root".into()),
            // Otherwise the shim makes the install look already done.
            force: true,
            install_system_packages: false,
            ..InstallerOptions::default()
        };
        Self { root, runner: Arc::new(RecordingRunner::new()), served: Some(GEM), options }
    }

    fn bin(&self, name: &str) -> String {
        self.root.path().join("bin").join(name).display().to_string()
    }

    fn install(&self, resolved: &ResolvedInstall) -> (InstallReport, luggage::Result<()>) {
        let http = MockHttpClient::new();
        if let Some(body) = self.served {
            http.insert(GEM_URL, body.to_vec());
        }
        Installer::with_runners(self.options.clone(), Arc::new(http), self.runner.clone())
            .unwrap()
            .run_with_report(resolved)
    }

    /// Install, expecting a refusal that ran no command at all.
    fn refused(&self, resolved: &ResolvedInstall) -> LuggageError {
        let err = self.install(resolved).1.unwrap_err();
        assert_eq!(self.runner.calls(), [], "nothing may run after a refusal");
        err
    }
}

#[test]
fn installs_the_verified_file_by_path() {
    let host = Host::new();
    let (report, result) = host.install(&rubocop());
    result.unwrap();

    let calls = host.runner.streaming_calls();
    assert_eq!(calls.len(), 1, "{calls:?}");
    let call = &calls[0];
    assert_eq!(call.program, "gem");
    let (artifact, flags) = call.args.split_last().unwrap();
    let bin = host.bin("");
    let bin = bin.trim_end_matches('/');
    assert_eq!(flags, ["install", "--no-document", "--minimal-deps", "--bindir", bin]);
    let artifact = Path::new(artifact);
    assert!(artifact.is_absolute(), "a bare name would be fetched: {artifact:?}");
    assert_eq!(artifact.file_name().unwrap(), "rubocop-1.93.0.gem");
    assert_eq!(artifact.parent().unwrap(), call.cwd);

    assert_eq!(report.version_output.as_deref(), Some("1.93.0"));
    assert_eq!(report.verification_tier, Some(2));
}

#[test]
fn the_report_and_log_say_the_runtime_dependencies_are_unverified() {
    let host = Host::new();
    let (report, result) = host.install(&rubocop());
    result.unwrap();
    assert_eq!(report.warnings.len(), 1, "{:?}", report.warnings);
    let warning = &report.warnings[0];
    assert_eq!((warning.tier, warning.tool.as_str()), (2, "rubocop"));
    assert_eq!(warning.digest, digest_hex(Some("sha256"), GEM).unwrap());
    assert!(warning.message.contains("runtime dependencies"), "{}", warning.message);
    let log = fs::read_to_string(report.log_path.unwrap()).unwrap();
    assert!(log.contains(&format!("WARNING: {}", warning.message)), "{log}");
}

#[test]
fn what_gem_prints_reaches_the_feature_log() {
    let host = Host::new();
    let stdout = b"Successfully installed rubocop-1.93.0\n".to_vec();
    let stderr = b"WARN: a gem warning\n".to_vec();
    host.runner.set_outcome("gem", CommandOutcome { status: Some(0), stdout, stderr });
    let (report, result) = host.install(&rubocop());
    result.unwrap();
    let log = fs::read_to_string(report.log_path.unwrap()).unwrap();
    for line in ["Successfully installed rubocop-1.93.0", "WARN: a gem warning"] {
        assert!(log.lines().any(|l| l == line), "{line:?} not in:\n{log}");
    }
}

#[test]
fn a_checksum_mismatch_stops_before_gem_runs() {
    let mut host = Host::new();
    host.served = Some(b"tampered bytes");
    let err = host.refused(&rubocop());
    assert!(matches!(err, LuggageError::VerificationFailed { tier: 2, .. }), "{err:?}");
}

/// Nothing is served, so reaching the download would fail differently.
#[test]
fn requiring_verified_downloads_refuses_before_the_download() {
    let mut host = Host::new();
    host.served = None;
    host.options.require_verified_downloads = true;
    let err = host.refused(&rubocop());
    assert!(matches!(err, LuggageError::VerificationFailed { .. }), "{err:?}");
    assert!(err.to_string().contains("runtime dependencies"), "{err}");

    host.options.dry_run = true;
    let err = host.refused(&rubocop());
    assert!(matches!(err, LuggageError::VerificationFailed { .. }), "dry run: {err:?}");
}

#[test]
fn an_artifact_gem_would_read_as_a_name_is_refused_before_the_download() {
    let mut host = Host::new();
    host.served = None;
    for url in [
        Some("https://rubygems.org/downloads/rubocop"),
        Some("https://rubygems.org/downloads/rubocop-1.93.0"),
        Some("https://x.test/a.gem/"),
        None,
    ] {
        let mut resolved = rubocop();
        resolved.source_url_template = url.map(str::to_owned);
        let err = host.refused(&resolved);
        assert!(matches!(&err, LuggageError::Catalog(m) if m.contains(".gem")), "{url:?}: {err:?}");
    }
}

#[test]
fn a_language_without_an_installer_is_refused_before_the_download() {
    let mut host = Host::new();
    host.served = None;
    let mut resolved = rubocop();
    resolved.package_manager_language = Some("python".into());
    let err = host.refused(&resolved);
    assert!(matches!(err, LuggageError::NotImplemented(_)), "{err:?}");
    resolved.package_manager_language = None;
    let err = host.refused(&resolved);
    assert!(matches!(err, LuggageError::Catalog(_)), "{err:?}");
}

#[test]
fn a_failed_gem_install_reports_its_stderr() {
    let host = Host::new();
    let stderr = b"ERROR:  Error installing rubocop".to_vec();
    host.runner.set_outcome("gem", CommandOutcome { status: Some(1), stdout: Vec::new(), stderr });
    let (report, result) = host.install(&rubocop());
    let err = result.unwrap_err();
    assert!(matches!(err, LuggageError::InstallStageFailed { stage: "gem", .. }), "{err:?}");
    assert!(err.to_string().contains("Error installing rubocop"), "{err}");
    assert_eq!(report.error_class, Some(ErrorClass::InstallMethod));
}

/// `gem` keeps versions side by side and the command runs the newest one.
#[test]
fn a_downgrade_under_a_newer_gem_fails_validation() {
    let host = Host::new();
    fs::write(host.bin("rubocop"), "#!/bin/sh\necho 1.94.0\n").unwrap();
    let (report, result) = host.install(&rubocop());
    let err = result.unwrap_err();
    assert!(matches!(err, LuggageError::ValidationFailed { .. }), "{err:?}");
    assert_eq!(report.error_class, Some(ErrorClass::Validate));
    assert_eq!(host.runner.streaming_calls().len(), 1);
}

/// The file has no exec bit, so starting it fails whatever the host has.
#[test]
fn a_gem_that_cannot_start_asks_whether_ruby_is_installed() {
    let host = Host::new();
    fs::write(host.bin("gem"), "").unwrap();
    let http = MockHttpClient::new();
    http.insert(GEM_URL, GEM.to_vec());
    let err = Installer::with_runners(host.options, Arc::new(http), Arc::new(ProcessRunner))
        .unwrap()
        .run_with_report(&rubocop())
        .1
        .unwrap_err();
    assert!(matches!(err, LuggageError::InstallStageFailed { stage: "gem", .. }), "{err:?}");
    assert!(err.to_string().contains("is ruby installed?"), "{err}");
}

/// A ruby built into `bin_root` wins over whatever `gem` is on `PATH`.
#[test]
fn prefers_the_gem_in_bin_root() {
    let host = Host::new();
    fs::write(host.bin("gem"), "").unwrap();
    host.install(&rubocop()).1.unwrap();
    assert_eq!(host.runner.streaming_calls()[0].program, host.bin("gem"));
}

/// Validate needs the same `GEM_HOME` as the install, or the installed command
/// cannot find its gem. `gem` runs as root, so the chown has to come after it.
#[test]
fn cache_dirs_are_exported_and_chowned_after_the_install() {
    let mut host = Host::new();
    let shim = "#!/bin/sh\ncase \"$GEM_HOME\" in */cache/gems) echo 1.93.0 ;; *) exit 1 ;; esac\n";
    fs::write(host.bin("rubocop"), shim).unwrap();
    host.options.user_override = Some("nobody".into());
    let mut resolved = rubocop();
    resolved.cache_dirs = Some(BTreeMap::from([("GEM_HOME".into(), "gems".into())]));
    host.install(&resolved).1.unwrap();

    let gem_home = host.root.path().join("cache/gems").display().to_string();
    assert_eq!(host.runner.streaming_calls()[0].env.get("GEM_HOME"), Some(&gem_home));
    let programs = |host: &Host| -> Vec<String> {
        host.runner.calls().into_iter().map(|(program, _)| program).collect()
    };
    assert_eq!(programs(&host), ["gem", "chown"]);

    // A failed install may have written there too. Its error wins over chown's.
    for (failing, reported) in [(vec!["chown"], "chown"), (vec!["gem", "chown"], "gem")] {
        let mut host = Host::new();
        host.options.user_override = Some("nobody".into());
        for program in failing {
            let (stdout, stderr) = (Vec::new(), Vec::new());
            host.runner.set_outcome(program, CommandOutcome { status: Some(1), stdout, stderr });
        }
        let err = host.install(&resolved).1.unwrap_err();
        assert!(
            matches!(err, LuggageError::InstallStageFailed { stage, .. } if stage == reported),
            "{err:?}"
        );
        assert_eq!(programs(&host), ["gem", "chown"]);
    }
}

/// `gem` hands everything after `--` to the extension build, so a gem path
/// placed there would not be installed.
#[test]
fn catalog_args_go_around_the_gem_file() {
    for (extra, before, after) in [
        (vec!["--force"], vec!["--force"], vec![]),
        (
            vec!["--force", "--", "--with-foo", "--"],
            vec!["--force"],
            vec!["--", "--with-foo", "--"],
        ),
    ] {
        let host = Host::new();
        let mut resolved = rubocop();
        let args = extra.into_iter().map(str::to_owned).collect();
        resolved.invoke = Some(Invoke { args: Some(args), env: None });
        host.install(&resolved).1.unwrap();

        let args = host.runner.streaming_calls()[0].args.clone();
        let file = args.iter().position(|a| a.ends_with("/rubocop-1.93.0.gem")).unwrap();
        // After `install --no-document --minimal-deps --bindir <dir>`.
        assert_eq!(args[5..file], before);
        assert_eq!(args[file + 1..], after);
    }
}

/// Validation then fails, since no real `gem` put a command there.
#[test]
fn a_missing_bin_root_is_created() {
    let mut host = Host::new();
    host.options.bin_root = host.root.path().join("new/bin");
    let err = host.install(&rubocop()).1.unwrap_err();
    assert!(matches!(err, LuggageError::ValidationFailed { .. }), "{err:?}");
    assert!(host.options.bin_root.is_dir());
}

/// `gem` runs in the scratch dir, where a relative root would mean another
/// directory. Validate runs elsewhere and has to get the same `GEM_HOME`.
#[test]
fn relative_roots_reach_gem_as_absolute_paths() {
    let mut host = Host::new();
    let cwd = std::env::current_dir().unwrap().canonicalize().unwrap();
    let up: PathBuf = cwd.ancestors().skip(1).map(|_| "..").collect();
    let root = host.root.path().canonicalize().unwrap();
    let relative = up.join(root.strip_prefix("/").unwrap());
    host.options.bin_root = relative.join("bin");
    host.options.tmp_root = relative.join("tmp");
    host.options.cache_root = relative.join("cache");
    let seen = root.join("validate-gem-home");
    let shim = format!("#!/bin/sh\nprintf %s \"$GEM_HOME\" > '{}'\necho 1.93.0\n", seen.display());
    fs::write(host.bin("rubocop"), shim).unwrap();
    let mut resolved = rubocop();
    resolved.cache_dirs = Some(BTreeMap::from([("GEM_HOME".into(), "gems".into())]));
    host.install(&resolved).1.unwrap();

    let call = &host.runner.streaming_calls()[0];
    let bin = Path::new(&call.args[4]);
    assert!(bin.is_absolute(), "{bin:?}");
    assert_eq!(bin.canonicalize().unwrap(), root.join("bin"));
    let artifact = Path::new(call.args.last().unwrap());
    assert!(artifact.is_absolute(), "{artifact:?}");
    assert_eq!(artifact.parent().unwrap(), call.cwd);
    let gem_home = Path::new(&call.env["GEM_HOME"]);
    assert!(gem_home.is_absolute(), "{gem_home:?}");
    assert_eq!(gem_home.canonicalize().unwrap(), root.join("cache/gems"));
    assert_eq!(fs::read_to_string(seen).unwrap(), call.env["GEM_HOME"]);
}
