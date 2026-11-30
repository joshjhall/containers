//! `setup standards init --ide` (#1764): which editor configs are rendered, how
//! the selection round-trips through `.stibbons-standards.yml`, and how a state
//! file written before IDE support (no `ide` key) is read. Byte parity of each
//! selection with `render.sh` lives in `standards_templates.rs`.

mod standards_common;

use std::fs;
use std::path::Path;

use standards_common::{
    assert_ok, baseline_templates, copy_dir, shell_python_repo, standards, stdout_of,
};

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

/// The targets `init` reported with `mark` (`  {mark:<10} {target}` lines).
fn marked(stdout: &str, mark: &str) -> Vec<String> {
    stdout
        .lines()
        .filter_map(|l| {
            let rest = l.strip_prefix("  ")?;
            let (m, target) = rest.split_once(' ')?;
            (m == mark).then(|| target.trim_start().to_string())
        })
        .collect()
}

/// `skip` targets other than `AGENTS.md` where symlinks are unsupported: that
/// link is skipped on every Windows run, which is not a user edit.
fn user_edits(stdout: &str) -> Vec<String> {
    let mut skipped = marked(stdout, "skip");
    if !cfg!(unix) {
        skipped.retain(|t| t != "AGENTS.md");
    }
    skipped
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
    assert_eq!(marked(&s, "create"), Vec::<String>::new(), "{args:?}: re-init created files: {s}");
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

/// Dropping an IDE leaves its files on disk (said so) and keeps their record,
/// so re-selecting it after the templates moved updates them in place rather
/// than mistaking stibbons' own bytes for a user edit.
#[test]
fn reselecting_a_dropped_ide_updates_its_files() {
    let tmp = shell_python_repo();
    let tpl = tempfile::tempdir().unwrap();
    copy_dir(&baseline_templates(), tpl.path());
    let t = tpl.path().to_str().unwrap();

    assert_ok(&standards(tmp.path(), &["init", "--templates-dir", t]), "init");
    let out = standards(tmp.path(), &["init", "--ide", "zed", "--templates-dir", t]);
    assert_ok(&out, "init --ide zed");
    let s = stdout_of(&out);
    assert!(
        s.contains(
            "No longer selected, left on disk (delete if unwanted): \
             .vscode/extensions.json, .vscode/settings.json"
        ),
        "{s}"
    );
    assert_eq!(editor_files(tmp.path()), BOTH, "dropping an IDE must not delete its files");
    assert_ok(&standards(tmp.path(), &["check", "--templates-dir", t]), "check after drop");

    let frag = tpl.path().join("core/editor/vscode-settings-head.json.tmpl");
    fs::write(&frag, format!("{}\n", fs::read_to_string(&frag).unwrap())).unwrap();

    let out = standards(tmp.path(), &["init", "--ide", "vscode,zed", "--templates-dir", t]);
    assert_ok(&out, "re-select vscode");
    let s = stdout_of(&out);
    assert_eq!(marked(&s, "update"), [".vscode/settings.json"], "{s}");
    assert_eq!(
        user_edits(&s),
        Vec::<String>::new(),
        "stibbons' own bytes read as a user edit: {s}"
    );
    assert!(!s.contains("No longer selected"), "{s}");
    assert_ok(&standards(tmp.path(), &["check", "--templates-dir", t]), "check");
}

#[test]
fn bad_stored_ide_fails_check_and_init() {
    let tmp = shell_python_repo();
    assert_ok(&standards(tmp.path(), &["init", "--ide", "zed"]), "init");
    let state = fs::read_to_string(tmp.path().join(STATE)).unwrap();
    assert!(state.contains("\nide:\n- zed\n"), "{state}");
    fs::write(tmp.path().join(STATE), state.replace("\nide:\n- zed\n", "\nide:\n- emacs\n"))
        .unwrap();
    for cmd in ["check", "init"] {
        let out = standards(tmp.path(), &[cmd]);
        assert_eq!(out.status.code(), Some(1), "{cmd}");
        let err = String::from_utf8_lossy(&out.stderr);
        assert!(err.contains("unknown IDE 'emacs' (known: vscode zed none)"), "{cmd}: {err}");
    }
}

#[test]
fn empty_ide_flag_is_rejected() {
    let tmp = shell_python_repo();
    let out = standards(tmp.path(), &["init", "--ide="]);
    assert_eq!(out.status.code(), Some(1));
    let err = String::from_utf8_lossy(&out.stderr);
    assert!(err.contains("--ide needs at least one of: vscode zed none"), "{err}");
    assert!(!tmp.path().join(STATE).exists());
}

#[test]
fn dry_run_reports_the_ide_and_writes_nothing() {
    let tmp = shell_python_repo();
    let out = standards(tmp.path(), &["init", "--dry-run", "--ide", "zed"]);
    assert_ok(&out, "dry run");
    let s = stdout_of(&out);
    assert!(s.contains("ide [zed] — dry run, nothing written"), "{s}");
    assert!(s.contains(".zed/settings.json") && !s.contains(".vscode/"), "{s}");
    assert!(!tmp.path().join(STATE).exists());
    assert_eq!(editor_files(tmp.path()), Vec::<String>::new());
}
