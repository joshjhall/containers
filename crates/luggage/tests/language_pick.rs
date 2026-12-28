//! Picking a tool release by language version, against the ruby and rubocop
//! entries in `testdata/fixtures-catalog`: rubocop 1.93.0 needs ruby 2.7,
//! 1.50.2 needs 2.6.

use std::fs;
use std::path::PathBuf;

use containers_common::tooldb::{Dependency, InstallMethodKind};
use containers_common::version::{Version, VersionStyle};
use luggage::catalog::ToolEntry;
use luggage::resolver::resolve_for_language;
use luggage::{
    Catalog, CatalogSource, LanguageSelection, LuggageError, Platform, ResolutionPolicy,
    ResolvedInstall, VersionSpec,
};
use serde_json::json;

fn catalog() -> Catalog {
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("testdata/fixtures-catalog");
    Catalog::load(CatalogSource::LocalPath(root)).unwrap()
}

fn platform() -> Platform {
    Platform { os: "debian".into(), os_version: Some("13".into()), arch: "amd64".into() }
}

fn pick(spec: &VersionSpec, language: &str, version: &str) -> luggage::Result<ResolvedInstall> {
    let policy = ResolutionPolicy::default();
    catalog().resolve_for_language("rubocop", spec, &platform(), &policy, language, version)
}

/// Resolve a modified copy of the rubocop entry.
fn pick_edited(
    language: &LanguageSelection,
    edit: impl FnOnce(&mut ToolEntry),
) -> luggage::Result<ResolvedInstall> {
    let mut entry = catalog().tool_entry("rubocop").unwrap().clone();
    edit(&mut entry);
    let policy = ResolutionPolicy::default();
    resolve_for_language(&entry, &VersionSpec::Latest, &platform(), &policy, language)
}

fn ruby(version: &str) -> LanguageSelection {
    let style = VersionStyle::Semver;
    LanguageSelection {
        tool: "ruby".into(),
        version: Version::parse(version, style).unwrap(),
        style,
    }
}

fn edge(tool: &str, required: Option<bool>) -> Dependency {
    serde_json::from_value(json!({ "tool": tool, "required": required })).unwrap()
}

#[test]
fn picks_the_newest_release_the_language_supports_and_renders_its_config() {
    for (ruby, rubocop, target) in [("4.0.10", "1.93.0", "4.0"), ("2.6.10", "1.50.2", "2.6")] {
        let resolved = pick(&VersionSpec::Latest, "ruby", ruby).unwrap();
        assert_eq!(resolved.version, rubocop);
        let language = serde_json::to_value(resolved.language).unwrap();
        let expected = json!({
            "tool": "ruby",
            "version": ruby,
            "config": {
                "file": ".rubocop.yml", "key": "AllCops.TargetRubyVersion", "value": target
            }
        });
        assert_eq!(language, expected);
    }
}

#[test]
fn default_version_is_not_consulted() {
    let resolved =
        pick_edited(&ruby("4.0.10"), |e| e.index.default_version = Some("1.50.2".into())).unwrap();
    assert_eq!(resolved.version, "1.93.0");
}

#[test]
fn nothing_compatible_is_an_error_naming_both_sides() {
    let err = pick(&VersionSpec::Latest, "ruby", "2.0.0").unwrap_err();
    assert!(matches!(err, LuggageError::NoCompatibleVersion { .. }), "{err:?}");
    let text = err.to_string();
    assert_eq!(text, "no version of `rubocop` matching `latest` is compatible with ruby 2.0.0");
}

#[test]
fn the_spec_narrows_the_candidates() {
    let version = |spec, ruby| pick(&spec, "ruby", ruby).map(|r| r.version);
    let partial = || VersionSpec::Partial("1.50".into());
    let exact = |v: &str| VersionSpec::Exact(v.into());
    let channel = |c: &str| VersionSpec::Channel(c.into());

    assert_eq!(version(partial(), "4.0.10").unwrap(), "1.50.2");
    assert_eq!(version(exact("1.50.2"), "4.0.10").unwrap(), "1.50.2");
    assert_eq!(version(channel("stable"), "2.6.10").unwrap(), "1.50.2");

    // In the catalog but too new for this ruby: not silently swapped.
    let err = version(exact("1.93.0"), "2.6.10").unwrap_err();
    assert!(matches!(err, LuggageError::NoCompatibleVersion { .. }), "{err:?}");
    let text = err.to_string();
    assert_eq!(text, "no version of `rubocop` matching `1.93.0` is compatible with ruby 2.6.10");
    // Not in the catalog at all is a different mistake.
    for (spec, label) in [
        (exact("9.9.9"), "9.9.9"),
        (VersionSpec::Partial("9".into()), "partial:9"),
        (channel("nightly"), "channel:nightly"),
    ] {
        let err = version(spec, "4.0.10").unwrap_err();
        assert!(matches!(err, LuggageError::VersionNotFound { .. }), "{err:?}");
        assert_eq!(err.to_string(), format!("no version of `rubocop` matches spec `{label}`"));
    }
}

#[test]
fn a_language_that_cannot_affect_the_pick_is_refused() {
    let err = pick(&VersionSpec::Latest, "rust", "1.95.0").unwrap_err();
    assert!(matches!(err, LuggageError::NotLanguageDependent { .. }), "{err:?}");
    let err = pick(&VersionSpec::Latest, "cobol", "1.0.0").unwrap_err();
    assert!(matches!(&err, LuggageError::ToolNotFound(id) if id == "cobol"), "{err:?}");
    let err = pick(&VersionSpec::Latest, "ruby", "four").unwrap_err();
    assert!(matches!(err, LuggageError::VersionParse(_)), "{err:?}");
}

/// An optional edge never excludes a release, so it cannot steer the pick.
#[test]
fn an_optional_edge_alone_does_not_relate_a_tool_to_the_language() {
    let err = pick_edited(&ruby("4.0.10"), |e| {
        e.index.language_target = None;
        for doc in e.versions.values_mut() {
            doc.requires = Some(vec![edge("ruby", Some(false))]);
        }
    })
    .unwrap_err();
    assert!(matches!(err, LuggageError::NotLanguageDependent { .. }), "{err:?}");
}

/// Only the older release requires ruby, and the spec leaves it out.
#[test]
fn a_release_that_dropped_its_constraint_can_still_be_picked() {
    let mut entry = catalog().tool_entry("rubocop").unwrap().clone();
    entry.index.language_target = None;
    entry.versions.values_mut().find(|doc| doc.version == "1.93.0").unwrap().requires = None;
    let spec = VersionSpec::Exact("1.93.0".into());
    let policy = ResolutionPolicy::default();
    let resolved =
        resolve_for_language(&entry, &spec, &platform(), &policy, &ruby("4.0.10")).unwrap();
    assert_eq!(resolved.version, "1.93.0");
}

#[test]
fn policy_still_applies_to_the_pick() {
    let floor = |e: &mut ToolEntry| e.index.minimum_recommended = Some("1.60.0".into());
    let err = pick_edited(&ruby("2.6.10"), floor).unwrap_err();
    assert!(matches!(err, LuggageError::BelowMinimumRecommended { .. }), "{err:?}");
    assert_eq!(pick_edited(&ruby("4.0.10"), floor).unwrap().version, "1.93.0");
}

/// Skipping the malformed release would silently select an older one.
#[test]
fn a_malformed_constraint_is_an_error() {
    let err = pick_edited(&ruby("4.0.10"), |e| {
        let newest = e.versions.values_mut().next_back().unwrap();
        newest.requires.as_mut().unwrap()[0].version_constraint = Some("~> 2.7".into());
    })
    .unwrap_err();
    assert!(matches!(err, LuggageError::Compatibility(_)), "{err:?}");
    assert!(err.to_string().contains("rubocop 1.93.0"), "{err}");
}

/// A ruby version must not end up in the setting for another language.
#[test]
fn the_config_is_only_rendered_for_the_targeted_language() {
    let resolved = pick_edited(&ruby("4.0.10"), |e| {
        e.index.language_target.as_mut().unwrap().tool = "node".into();
    })
    .unwrap();
    assert_eq!(resolved.version, "1.93.0");
    // The target, not the `requires` edge on ruby, names the package manager.
    assert_eq!(resolved.package_manager_language.as_deref(), Some("node"));
    let language = resolved.language.unwrap();
    assert_eq!((language.tool.as_str(), language.version.as_str()), ("ruby", "4.0.10"));
    assert!(language.config.is_none(), "{:?}", language.config);
}

/// The value goes into a config file as is, so it must not carry new lines.
#[test]
fn a_version_unsafe_for_a_config_file_is_refused() {
    let resolve = |version: &str| {
        let style = VersionStyle::Opaque;
        let version = Version::parse(version, style).unwrap();
        pick_edited(&LanguageSelection { tool: "ruby".into(), version, style }, |e| {
            e.index.language_target.as_mut().unwrap().config.format = "{version}".into();
            for doc in e.versions.values_mut() {
                doc.requires = None;
            }
        })
    };
    let config = resolve("head-1").unwrap().language.unwrap().config.unwrap();
    assert_eq!(config.value, "head-1");
    for version in ["4.0\nEvil: true", "4.0\""] {
        let err = resolve(version).unwrap_err();
        assert!(matches!(err, LuggageError::ConfigValue { .. }), "{err:?}");
    }
}

/// `ruby` is a catalog tool, not a host package: left in, it would fail every
/// strict install as an unknown dependency.
#[test]
fn the_package_managers_language_is_not_a_system_dependency() {
    let newest = pick(&VersionSpec::Latest, "ruby", "4.0.10").unwrap();
    assert_eq!(newest.package_manager_language.as_deref(), Some("ruby"));
    assert!(newest.system_deps.packages.is_empty(), "{:?}", newest.system_deps);
    assert!(newest.system_deps.unmapped.is_empty(), "{:?}", newest.system_deps);

    // The older release also needs bash, which is a host package.
    let older = pick(&VersionSpec::Latest, "ruby", "2.6.10").unwrap();
    let packages: Vec<_> = older.system_deps.packages.iter().map(|p| p.package.as_str()).collect();
    assert_eq!(packages, ["bash"]);
    assert!(older.system_deps.unmapped.is_empty(), "{:?}", older.system_deps);
}

/// `luggage install rubocop` names no language, but still needs `gem`.
#[test]
fn the_package_managers_language_is_set_without_a_selected_language() {
    let resolved = catalog().resolve("rubocop", &VersionSpec::Latest, &platform()).unwrap();
    assert_eq!(resolved.version, "1.93.0");
    assert!(resolved.language.is_none(), "{:?}", resolved.language);
    assert_eq!(resolved.package_manager_language.as_deref(), Some("ruby"));
    assert!(resolved.system_deps.packages.is_empty(), "{:?}", resolved.system_deps);
    assert!(resolved.system_deps.unmapped.is_empty(), "{:?}", resolved.system_deps);
}

#[test]
fn the_package_managers_language_falls_back_to_a_single_requirement() {
    let language = |edges: Vec<Dependency>| {
        pick_edited(&ruby("4.0.10"), |e| {
            e.index.language_target = None;
            for doc in e.versions.values_mut() {
                doc.requires = Some(edges.clone());
            }
        })
        .unwrap()
        .package_manager_language
    };
    let hard = |tool| edge(tool, None);
    assert_eq!(language(vec![hard("ruby")]).as_deref(), Some("ruby"));
    assert_eq!(language(vec![hard("ruby"), hard("ruby")]).as_deref(), Some("ruby"));
    assert_eq!(language(vec![edge("node", Some(false)), hard("ruby")]).as_deref(), Some("ruby"));
    assert_eq!(language(vec![hard("ruby"), hard("node")]), None);
}

/// A missing patch reads as zero; a bare major would claim `X.0`.
#[test]
fn a_partial_language_version_needs_a_minor() {
    let resolved = pick(&VersionSpec::Latest, "ruby", "2.7").unwrap();
    assert_eq!(resolved.version, "1.93.0");
    assert_eq!(resolved.language.unwrap().version, "2.7.0");

    // The dot in a suffix is not a minor.
    for major in ["3", "4-rc.1", "4+build.1"] {
        let err = pick(&VersionSpec::Latest, "ruby", major).unwrap_err();
        assert!(matches!(err, LuggageError::Catalog(_)), "{major}: {err:?}");
    }
}

/// Only semver pads: a one-part calver version is already complete.
#[test]
fn a_dotless_version_is_accepted_for_a_calver_language() {
    let root = tempfile::TempDir::new().unwrap();
    let fixtures = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("testdata/fixtures-catalog");
    for tool in ["ruby", "rubocop"] {
        let from = fixtures.join("tools").join(tool);
        let to = root.path().join("tools").join(tool);
        fs::create_dir_all(to.join("versions")).unwrap();
        let mut index: serde_json::Value =
            serde_json::from_slice(&fs::read(from.join("index.json")).unwrap()).unwrap();
        if tool == "ruby" {
            index["version_style"] = json!("calver");
        }
        fs::write(to.join("index.json"), index.to_string()).unwrap();
        for file in fs::read_dir(from.join("versions")).unwrap() {
            let file = file.unwrap();
            fs::copy(file.path(), to.join("versions").join(file.file_name())).unwrap();
        }
    }
    let catalog = Catalog::load(CatalogSource::LocalPath(root.path().to_owned())).unwrap();
    let resolve = |version| {
        let policy = ResolutionPolicy::default();
        let latest = VersionSpec::Latest;
        catalog.resolve_for_language("rubocop", &latest, &platform(), &policy, "ruby", version)
    };
    // The config template needs a minor, so getting that far means the version
    // was accepted and matched as calver.
    let err = resolve("2026").unwrap_err();
    assert!(matches!(err, LuggageError::ConfigValue { .. }), "{err:?}");
    let config = resolve("2026.04").unwrap().language.unwrap().config.unwrap();
    assert_eq!(config.value, "2026.4");
}

/// Set for another method kind, it would drop that dependency from the plan.
#[test]
fn other_method_kinds_have_no_package_manager_language() {
    let resolved = pick_edited(&ruby("4.0.10"), |e| {
        for method in e.versions.values_mut().flat_map(|doc| &mut doc.install_methods) {
            method.method_kind = Some(InstallMethodKind::ScriptInstaller);
        }
    })
    .unwrap();
    assert_eq!(resolved.package_manager_language, None);
}
