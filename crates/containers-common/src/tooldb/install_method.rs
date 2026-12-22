//! `InstallMethod` — how to install a specific tool version.
//!
//! Mirrors the `install_methods[]` items in `version.schema.json`.

use std::collections::BTreeMap;

use serde::de::{Deserializer, Error as _, SeqAccess, Visitor};
use serde::{Deserialize, Serialize};

use super::Dependency;

/// One install strategy for a [`super::ToolVersion`].
///
/// luggage walks `install_methods[]` in array order and picks the first whose
/// [`PlatformPredicate`] matches the target host.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct InstallMethod {
    /// Human-readable label (e.g., `rustup-init`, `nodejs-tarball`).
    ///
    /// Diagnostics only — logs, error messages, and the `--dry-run` plan.
    /// [`Self::method_kind`] is what luggage dispatches on.
    pub name: String,
    /// Which installer implementation runs this method.
    ///
    /// `Option` because the containers-db schema ships the field optional
    /// while the vendored catalog copy is backfilled; a `None` here is a
    /// catalog defect that luggage reports rather than dispatching blindly.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub method_kind: Option<InstallMethodKind>,
    /// Predicate restricting which hosts this method applies to.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub platform: Option<PlatformPredicate>,
    /// Download-verification configuration (4-tier model).
    pub verification: Verification,
    /// URL template for the artifact to download.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_url_template: Option<String>,
    /// How to invoke the installer artifact.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub invoke: Option<Invoke>,
    /// Steps run after primary install.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub post_install: Option<Vec<PostInstall>>,
    /// Method-level install chain (typically `system_package` deps).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dependencies: Option<Vec<Dependency>>,
    /// Binary names this method surfaces in the install `bin_root`, by
    /// symlinking them out of [`Self::bin_source_dir`].
    ///
    /// Names only — the symlink takes the same name, so this cannot express
    /// a rename (a `python3` → `python` alias stays the installing script's
    /// job). `None` means the method surfaces nothing; luggage links exactly
    /// what is listed and never falls back to a per-tool default.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub binaries: Option<Vec<String>>,
    /// Directory holding the [`Self::binaries`] symlink targets, relative to
    /// the installer's cache root (rust: `cargo/bin`).
    ///
    /// Relative because the cache root is chosen by the installer at run
    /// time, not by the catalog. Only meaningful alongside `binaries`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bin_source_dir: Option<String>,
    /// Persistent cache/state directories this method needs, keyed by the
    /// environment variable that should point at each one, valued by a path
    /// relative to the installer's cache root (rust: `CARGO_HOME` → `cargo`).
    ///
    /// Each entry is created, chowned to the install user, and exported to
    /// the installer, its post-install steps, and validation. Distinct from
    /// `Invoke::env`, which carries literal values needing no directory; an
    /// `Invoke::env` entry for the same variable takes precedence.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cache_dirs: Option<BTreeMap<String, String>>,
    /// Absolute directory a `binary-tarball` method extracts into
    /// (go/node: `/usr/local`).
    ///
    /// Absolute, unlike [`Self::bin_source_dir`] and [`Self::cache_dirs`]:
    /// those are cache-root-relative because the cache root is an installer
    /// run-time choice, whereas an extraction prefix is a system location the
    /// catalog names outright. `None` means the installer's default
    /// (`/usr/local`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prefix: Option<String>,
    /// Leading path components to strip from each archive entry, matching
    /// `tar --strip-components`.
    ///
    /// `0`/absent keeps the archive's own top-level directory (go's tarball
    /// carries `go/`, which becomes `<prefix>/go`); `1` flattens a versioned
    /// root directly into the prefix (node's `node-v22.../bin/node` becomes
    /// `<prefix>/bin/node`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub strip_components: Option<u32>,
    /// Ordered build commands a `source-build` method runs inside the
    /// extracted source tree (python: `./configure …`, `make -j{nproc}`,
    /// `make install`).
    ///
    /// Each step runs with its working directory set to the extracted source
    /// root; the first non-zero exit aborts the install. Args accept the
    /// `{nproc}` placeholder (host CPU count), so build parallelism is the
    /// catalog's call rather than luggage's; any other placeholder is an
    /// error. There is no brace escape, so an arg containing a literal
    /// `{name}` cannot be expressed. Only meaningful for
    /// `method_kind: source-build`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub build_steps: Option<Vec<BuildStep>>,
}

/// One command in a `source-build` method's [`InstallMethod::build_steps`].
///
/// An argv rather than a shell line: nothing is word-split or globbed, so a
/// configure flag carrying spaces (`LDFLAGS=-Wl,-rpath /usr/local/lib`) is a
/// single arg exactly as written.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct BuildStep {
    /// Program to run. A relative path containing `/` (`./configure`) is
    /// resolved against the extracted source root; a bare name (`make`) is
    /// looked up on `PATH`.
    pub command: String,
    /// Argument vector, after placeholder substitution.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub args: Option<Vec<String>>,
}

/// The install *shape* of an [`InstallMethod`] — which installer
/// implementation executes it.
///
/// Distinct from the tool-level `kind` in `tool.schema.json`, which is a
/// coarse category (`language`, `cli`, ...). This is the dispatch
/// discriminant: luggage matches on it so a catalog entry using an
/// already-implemented shape needs no luggage code change.
///
/// An `Unknown` fallback absorbs kinds added by a newer containers-db
/// schema without breaking deserialization of older luggage builds —
/// same rationale as [`PostInstall::Unknown`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum InstallMethodKind {
    /// Run a downloaded executable installer (rustup-init, nvm).
    ScriptInstaller,
    /// Unpack a prebuilt binary archive.
    BinaryTarball,
    /// Defer to the host package manager (apt/apk/dnf).
    PackageManager,
    /// Defer to a language's own package manager (gem, pip, npm, cargo). The
    /// language is the one the version's `requires[]` names.
    LanguagePackageManager,
    /// Compile from source.
    SourceBuild,
    /// Forward-compatibility fallback for a kind this build doesn't know.
    #[serde(other)]
    Unknown,
}

impl InstallMethodKind {
    /// The catalog spelling of this kind, for logs and error messages.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::ScriptInstaller => "script-installer",
            Self::BinaryTarball => "binary-tarball",
            Self::PackageManager => "package-manager",
            Self::LanguagePackageManager => "language-package-manager",
            Self::SourceBuild => "source-build",
            Self::Unknown => "unknown",
        }
    }
}

impl std::fmt::Display for InstallMethodKind {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.as_str())
    }
}

/// AND-combined predicate restricting an [`InstallMethod`] to specific hosts.
///
/// Each field, when present, is matched against the target host. String values
/// match exactly; arrays match if the host's value is in the array. Missing
/// fields match any host.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PlatformPredicate {
    /// Distro id or array of ids.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub os: Option<StringOrVec>,
    /// Distro version or array of versions.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub os_version: Option<StringOrVec>,
    /// CPU architecture or array of architectures.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub arch: Option<StringOrVec>,
}

/// Either a single string or a list of strings.
///
/// Mirrors the schema's `oneOf: [string, array of string]` shape used by
/// [`PlatformPredicate`] fields. Always materializes as `Vec<String>`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(transparent)]
pub struct StringOrVec(pub Vec<String>);

impl StringOrVec {
    /// True when `value` matches any element.
    #[must_use]
    pub fn contains(&self, value: &str) -> bool {
        self.0.iter().any(|v| v == value)
    }

    /// Iterate over the underlying entries.
    pub fn iter(&self) -> std::slice::Iter<'_, String> {
        self.0.iter()
    }
}

impl<'a> IntoIterator for &'a StringOrVec {
    type Item = &'a String;
    type IntoIter = std::slice::Iter<'a, String>;

    fn into_iter(self) -> Self::IntoIter {
        self.0.iter()
    }
}

impl<'de> Deserialize<'de> for StringOrVec {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        struct StringOrVecVisitor;

        impl<'de> Visitor<'de> for StringOrVecVisitor {
            type Value = StringOrVec;

            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("a string or array of strings")
            }

            fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Self::Value, E> {
                Ok(StringOrVec(vec![v.to_owned()]))
            }

            fn visit_string<E: serde::de::Error>(self, v: String) -> Result<Self::Value, E> {
                Ok(StringOrVec(vec![v]))
            }

            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                let mut out = Vec::new();
                while let Some(item) = seq.next_element::<String>()? {
                    out.push(item);
                }
                if out.is_empty() {
                    return Err(A::Error::invalid_length(0, &"at least one string"));
                }
                Ok(StringOrVec(out))
            }
        }

        deserializer.deserialize_any(StringOrVecVisitor)
    }
}

/// Download-verification configuration carrying the 4-tier model.
///
/// `tier` selects the strategy; tier-specific fields land in the matching
/// optional positions. Unrecognised fields land in [`Self::extra`] so a
/// schema bump in containers-db doesn't immediately break luggage.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Verification {
    /// 1 = signature, 2 = pinned checksum, 3 = published checksum, 4 = TOFU.
    pub tier: u8,
    /// Verification algorithm (`sha256`/`sha512`/`gpg`/`sigstore`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub algorithm: Option<String>,
    /// Tier 2 — hex-encoded checksum baked into the file.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pinned_checksum: Option<String>,
    /// Tier 3 — URL template the publisher serves the checksum at.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub checksum_url_template: Option<String>,
    /// Tier 3 — the checksum URL serves a multi-entry manifest
    /// (`<digest>  <filename>` per line, e.g. Node's `SHASUMS256.txt`) rather
    /// than a single checksum. When `true`, the line matching the resolved
    /// artifact filename is selected. Absent or `false` keeps the
    /// single-checksum behaviour.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub checksum_manifest: Option<bool>,
    /// Tier 1 (GPG) — publisher public key URL.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub gpg_key_url: Option<String>,
    /// Tier 1 (GPG) — ASCII-armored public keyring committed to the catalog,
    /// as a path relative to the catalog root (e.g. `keyrings/nodejs.asc`).
    ///
    /// Preferred over [`Self::gpg_key_url`]: a key pinned through code review
    /// cannot be swapped by whoever controls the publisher's origin, which is
    /// the whole reason to check a signature at all. luggage refuses a tier-1
    /// entry that carries only the URL.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub gpg_keyring: Option<String>,
    /// Tier 1 (GPG) — detached signature URL template. Covers the artifact,
    /// or in signed-manifest mode (`checksum_manifest: true`) the manifest at
    /// `checksum_url_template`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub signature_url_template: Option<String>,
    /// Tier 1 (sigstore) — expected cosign identity.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sigstore_identity: Option<String>,
    /// Tier 1 (sigstore) — expected OIDC issuer.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sigstore_issuer: Option<String>,
    /// Tier 4 — explicit TOFU acknowledgment.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tofu: Option<bool>,
}

/// Installer-invocation arguments.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Invoke {
    /// Argument vector passed to the installer.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub args: Option<Vec<String>>,
    /// Environment variables exported for the installer process.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub env: Option<BTreeMap<String, String>>,
}

/// Step run after the primary install.
///
/// Tagged on `kind` per the schema. An `Unknown` fallback variant absorbs
/// future kinds without breaking deserialization of older luggage builds.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum PostInstall {
    /// Run a single binary with args.
    Command {
        /// Binary to run.
        command: String,
        /// Argument vector.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        args: Option<Vec<String>>,
    },
    /// Install a crate via `cargo install`.
    CargoInstall {
        /// Crate name.
        package: String,
        /// Crate version (must be exact per the cargo-install policy).
        version: String,
    },
    /// Install a rustup component via `rustup component add`.
    ComponentAdd {
        /// rustup component name.
        component: String,
    },
    /// Forward-compatibility fallback — captures the raw object for unknown kinds.
    #[serde(other)]
    Unknown,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_install_method_string_os() {
        let json = r#"{
            "name": "rustup-init",
            "platform": { "os": "alpine", "arch": ["amd64", "arm64"] },
            "verification": { "tier": 4, "tofu": true }
        }"#;
        let m: InstallMethod = serde_json::from_str(json).unwrap();
        let pred = m.platform.unwrap();
        assert_eq!(pred.os.unwrap().0, vec!["alpine"]);
        assert_eq!(pred.arch.unwrap().0, vec!["amd64", "arm64"]);
    }

    #[test]
    fn parses_install_method_array_os() {
        let json = r#"{
            "name": "rustup-init",
            "platform": { "os": ["debian", "ubuntu", "rhel"] },
            "verification": { "tier": 3, "algorithm": "sha256", "checksum_url_template": "https://example.test/{version}.sha256" }
        }"#;
        let m: InstallMethod = serde_json::from_str(json).unwrap();
        let pred = m.platform.unwrap();
        assert_eq!(pred.os.unwrap().0, vec!["debian", "ubuntu", "rhel"]);
        assert_eq!(m.verification.tier, 3);
    }

    #[test]
    fn parses_all_method_kinds() {
        let json = r#"[
            "script-installer",
            "binary-tarball",
            "package-manager",
            "language-package-manager",
            "source-build"
        ]"#;
        let kinds: Vec<InstallMethodKind> = serde_json::from_str(json).unwrap();
        assert_eq!(
            kinds,
            vec![
                InstallMethodKind::ScriptInstaller,
                InstallMethodKind::BinaryTarball,
                InstallMethodKind::PackageManager,
                InstallMethodKind::LanguagePackageManager,
                InstallMethodKind::SourceBuild,
            ]
        );
    }

    #[test]
    fn unknown_method_kind_falls_back() {
        let kind: InstallMethodKind = serde_json::from_str(r#""future-installer""#).unwrap();
        assert_eq!(kind, InstallMethodKind::Unknown);
    }

    #[test]
    fn method_kind_round_trips_through_catalog_spelling() {
        for kind in [
            InstallMethodKind::ScriptInstaller,
            InstallMethodKind::BinaryTarball,
            InstallMethodKind::PackageManager,
            InstallMethodKind::LanguagePackageManager,
            InstallMethodKind::SourceBuild,
        ] {
            let json = serde_json::to_string(&kind).unwrap();
            assert_eq!(json, format!("\"{}\"", kind.as_str()));
            assert_eq!(serde_json::from_str::<InstallMethodKind>(&json).unwrap(), kind);
        }
    }

    #[test]
    fn parses_install_method_kind_field() {
        let json = r#"{
            "name": "rustup-init",
            "method_kind": "script-installer",
            "verification": { "tier": 4, "tofu": true }
        }"#;
        let m: InstallMethod = serde_json::from_str(json).unwrap();
        assert_eq!(m.method_kind, Some(InstallMethodKind::ScriptInstaller));
    }

    /// The python shape (#809): ordered steps, `args` optional per step,
    /// and an arg carrying spaces kept as one element.
    #[test]
    fn parses_source_build_steps() {
        let json = r#"{
            "name": "python-source",
            "method_kind": "source-build",
            "verification": { "tier": 4, "tofu": true },
            "build_steps": [
                { "command": "./configure", "args": ["LDFLAGS=-Wl,-rpath /usr/local/lib"] },
                { "command": "make", "args": ["-j{nproc}"] },
                { "command": "make" }
            ]
        }"#;
        let m: InstallMethod = serde_json::from_str(json).unwrap();
        assert_eq!(m.method_kind, Some(InstallMethodKind::SourceBuild));
        let steps = m.build_steps.unwrap();
        assert_eq!(
            steps,
            vec![
                BuildStep {
                    command: "./configure".into(),
                    args: Some(vec!["LDFLAGS=-Wl,-rpath /usr/local/lib".into()]),
                },
                BuildStep { command: "make".into(), args: Some(vec!["-j{nproc}".into()]) },
                BuildStep { command: "make".into(), args: None },
            ]
        );
    }

    /// Every other kind omits the field, and it stays out of the emitted
    /// JSON — a round-tripped non-source entry must not grow a
    /// `"build_steps": null` the closed schema would reject.
    #[test]
    fn absent_build_steps_is_none_and_not_serialized() {
        let json = r#"{
            "name": "rustup-init",
            "method_kind": "script-installer",
            "verification": { "tier": 4, "tofu": true }
        }"#;
        let m: InstallMethod = serde_json::from_str(json).unwrap();
        assert!(m.build_steps.is_none());
        let out = serde_json::to_string(&m).unwrap();
        assert!(!out.contains("build_steps"), "{out}");

        let step = BuildStep { command: "make".into(), args: None };
        assert_eq!(serde_json::to_string(&step).unwrap(), r#"{"command":"make"}"#);
    }

    /// `deny_unknown_fields` on a step mirrors the schema's
    /// `additionalProperties: false`: a misspelt key (`arg`) must fail
    /// rather than silently drop the step's arguments.
    #[test]
    fn build_step_rejects_unknown_keys() {
        let err = serde_json::from_str::<BuildStep>(r#"{ "command": "make", "arg": ["x"] }"#)
            .unwrap_err();
        assert!(err.to_string().contains("arg"), "{err}");
    }

    /// The containers-db schema ships `method_kind` optional while the
    /// vendored catalog is backfilled, so an entry without it must still
    /// deserialize — luggage reports the gap at dispatch instead.
    #[test]
    fn absent_method_kind_is_none() {
        let json = r#"{
            "name": "rustup-init",
            "verification": { "tier": 4, "tofu": true }
        }"#;
        let m: InstallMethod = serde_json::from_str(json).unwrap();
        assert_eq!(m.method_kind, None);
    }

    /// `skip_serializing_if` keeps a `None` out of the emitted JSON, so a
    /// round-tripped entry stays valid against the closed schema.
    #[test]
    fn absent_method_kind_is_omitted_on_serialize() {
        let json = r#"{
            "name": "rustup-init",
            "verification": { "tier": 4, "tofu": true }
        }"#;
        let m: InstallMethod = serde_json::from_str(json).unwrap();
        let out = serde_json::to_value(&m).unwrap();
        assert!(out.get("method_kind").is_none());
    }

    #[test]
    fn string_or_vec_membership() {
        let s = StringOrVec(vec!["debian".into(), "ubuntu".into()]);
        assert!(s.contains("debian"));
        assert!(!s.contains("alpine"));
    }

    #[test]
    fn parses_post_install_variants() {
        let json = r#"[
            { "kind": "component_add", "component": "rustfmt" },
            { "kind": "cargo_install", "package": "ripgrep", "version": "14.0.0" },
            { "kind": "command", "command": "true" }
        ]"#;
        let steps: Vec<PostInstall> = serde_json::from_str(json).unwrap();
        assert_eq!(steps.len(), 3);
        assert!(matches!(steps[0], PostInstall::ComponentAdd { .. }));
        assert!(matches!(steps[1], PostInstall::CargoInstall { .. }));
        assert!(matches!(steps[2], PostInstall::Command { .. }));
    }

    #[test]
    fn unknown_post_install_kind_falls_back() {
        let json = r#"{ "kind": "future_step", "package": "x" }"#;
        let step: PostInstall = serde_json::from_str(json).unwrap();
        assert!(matches!(step, PostInstall::Unknown));
    }

    #[test]
    fn parses_tier1_gpg_verification() {
        let json = r#"{
            "tier": 1,
            "algorithm": "gpg",
            "gpg_key_url": "https://example.test/key",
            "signature_url_template": "https://example.test/{version}.asc"
        }"#;
        let v: Verification = serde_json::from_str(json).unwrap();
        assert_eq!(v.tier, 1);
        assert_eq!(v.algorithm.as_deref(), Some("gpg"));
        assert!(v.gpg_key_url.is_some());
    }

    #[test]
    fn checksum_manifest_deserializes_when_present() {
        let json = r#"{
            "tier": 3,
            "algorithm": "sha256",
            "checksum_url_template": "https://example.test/v{version}/SHASUMS256.txt",
            "checksum_manifest": true
        }"#;
        let v: Verification = serde_json::from_str(json).unwrap();
        assert_eq!(v.checksum_manifest, Some(true));
    }

    /// Absence must mean `None` (single-checksum behaviour), not a default of
    /// `false` that would be serialized back out — every pre-existing tier-3
    /// entry omits the key.
    #[test]
    fn checksum_manifest_absent_is_none_and_round_trips_omitted() {
        let json = r#"{
            "tier": 3,
            "algorithm": "sha256",
            "checksum_url_template": "https://example.test/{version}.sha256"
        }"#;
        let v: Verification = serde_json::from_str(json).unwrap();
        assert_eq!(v.checksum_manifest, None);
        let out = serde_json::to_string(&v).unwrap();
        assert!(!out.contains("checksum_manifest"), "None must not serialize: {out}");
    }
}
