//! `setup standards init --ide` (#1764): which editor configs are rendered, how
//! the selection round-trips through `.stibbons-standards.yml`, and how a state
//! file written before IDE support (no `ide` key) is read. Byte parity of each
//! selection with `render.sh` lives in `standards_templates.rs`.

mod standards_common;

use std::fs;
use std::path::Path;

use standards_common::{assert_ok, shell_python_repo, standards, stdout_of};

const STATE: &str = ".stibbons-standards.yml";

/// The editor-config files under `root`, sorted.
fn editor_files(root: &Path) -> Vec<String> {
    let mut out = Vec::new();
    for dir in [".vscode", ".zed"] {
        let Ok(entries) = fs::read_dir(root.join(dir)) else { continue };
        for e in entries {
            out.push(format!("{dir}/{}", e.unwrap().file_name().to_string_lossy()));
        }
    }
    out.sort();
    out
}

const BOTH: [&str; 3] = [".vscode/extensions.json", ".vscode/settings.json", ".zed/settings.json"];

/// `init` with `args`, then `check` (must be clean), then a flagless re-`init`
/// (must keep the selection, changing nothing). Returns the editor files.
fn init_round_trip(args: &[&str], header: &str) -> Vec<String> {
    let tmp = shell_python_repo();
    let mut init = vec!["init"];
    init.extend(args);
    let out = standards(tmp.path(), &init);
    assert_ok(&out, "init");
    assert!(stdout_of(&out).contains(header), "{args:?}: {}", stdout_of(&out));
    let files = editor_files(tmp.path());

    let out = standards(tmp.path(), &["check"]);
    assert_ok(&out, "check");
    let s = stdout_of(&out);
    assert!(s.contains(header), "{args:?}: check header: {s}");
    assert!(s.contains("Repo baseline is up to date."), "{args:?}: {s}");

    let out = standards(tmp.path(), &["init"]);
    assert_ok(&out, "re-init");
    let s = stdout_of(&out);
    assert!(s.contains(header), "{args:?}: re-init lost the selection: {s}");
    assert!(!s.contains("create "), "{args:?}: re-init created files: {s}");
    assert_eq!(editor_files(tmp.path()), files, "{args:?}: re-init changed editor files");
    files
}

#[test]
fn default_renders_both_ides() {
    assert_eq!(init_round_trip(&[], "ci [github], ide [vscode, zed]"), BOTH);
}

#[test]
fn ide_none_renders_neither() {
    assert_eq!(init_round_trip(&["--ide", "none"], "ide [none]"), Vec::<String>::new());
}

#[test]
fn ide_zed_renders_only_zed() {
    assert_eq!(init_round_trip(&["--ide", "zed"], "ide [zed]"), [".zed/settings.json"]);
}

#[test]
fn ide_vscode_renders_only_vscode() {
    assert_eq!(
        init_round_trip(&["--ide", "vscode"], "ide [vscode]"),
        [".vscode/extensions.json", ".vscode/settings.json"]
    );
}

#[test]
fn ide_selection_holds_on_gitlab_too() {
    assert_eq!(
        init_round_trip(&["--ci", "gitlab", "--ide", "zed"], "ci [gitlab], ide [zed]"),
        [".zed/settings.json"]
    );
}

#[test]
fn explicit_flag_replaces_stored_selection() {
    let tmp = shell_python_repo();
    assert_ok(&standards(tmp.path(), &["init", "--ide", "none"]), "init --ide none");
    assert_eq!(editor_files(tmp.path()), Vec::<String>::new());
    let out = standards(tmp.path(), &["init", "--ide", "vscode,zed"]);
    assert_ok(&out, "init --ide vscode,zed");
    assert!(stdout_of(&out).contains("ide [vscode, zed]"), "{}", stdout_of(&out));
    assert_eq!(editor_files(tmp.path()), BOTH);
    assert_ok(&standards(tmp.path(), &["check"]), "check");
}

#[test]
fn unknown_ide_is_rejected_before_writing() {
    let tmp = shell_python_repo();
    let out = standards(tmp.path(), &["init", "--ide", "zed,emacs"]);
    assert_eq!(out.status.code(), Some(1));
    let err = String::from_utf8_lossy(&out.stderr);
    assert!(err.contains("unknown IDE 'emacs' (known: vscode zed none)"), "{err}");
    assert!(!tmp.path().join("lefthook.yml").exists(), "a rejected run wrote files");
    assert!(!tmp.path().join(STATE).exists());
}

/// A state file with no `ide` key (written before #1764, when the baseline had
/// no editor files) reads as the default — every IDE: `check` reports the
/// editor files as missing, like any file the baseline gained since `init`,
/// and a flagless `init` creates them.
#[test]
fn state_without_ide_key_defaults_to_every_ide() {
    let tmp = shell_python_repo();
    assert_ok(&standards(tmp.path(), &["init", "--ide", "none"]), "init --ide none");
    let state = fs::read_to_string(tmp.path().join(STATE)).unwrap();
    assert!(state.contains("\nide: []\n"), "{state}");
    fs::write(tmp.path().join(STATE), state.replace("\nide: []\n", "\n")).unwrap();

    let out = standards(tmp.path(), &["check"]);
    assert_eq!(out.status.code(), Some(1), "{}", stdout_of(&out));
    let s = stdout_of(&out);
    assert!(s.contains("ide [vscode, zed]"), "{s}");
    for f in BOTH {
        assert!(s.contains(&format!("✗ {f} (missing)")), "{f}: {s}");
    }

    let out = standards(tmp.path(), &["init"]);
    assert_ok(&out, "init");
    assert_eq!(editor_files(tmp.path()), BOTH);
    assert!(
        fs::read_to_string(tmp.path().join(STATE)).unwrap().contains("\nide:\n- vscode\n- zed\n")
    );
    assert_ok(&standards(tmp.path(), &["check"]), "check");
}
