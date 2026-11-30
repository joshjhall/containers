//! `setup standards` against a `--templates-dir` on disk, and byte parity of
//! the embedded templates with containers-db's reference `render.sh` at the
//! pinned snapshot they were compiled from.

mod standards_common;

use std::fs;

use standards_common::{
    assert_ok, baseline_templates, copy_dir, shell_python_repo, standards, stdout_of,
};

#[test]
fn check_flags_stale_file_when_templates_change() {
    // Init from a copy of the templates, then change a fragment: the unedited
    // file is now stale, and re-init updates it in place.
    let tmp = shell_python_repo();
    let tpl = tempfile::tempdir().unwrap();
    copy_dir(&baseline_templates(), tpl.path());
    let tpl_arg = tpl.path().to_str().unwrap();

    assert_ok(&standards(tmp.path(), &["init", "--templates-dir", tpl_arg]), "init");
    let frag = tpl.path().join("core/dprint.json.tmpl");
    fs::write(&frag, format!("{}\n", fs::read_to_string(&frag).unwrap())).unwrap();

    let out = standards(tmp.path(), &["check", "--templates-dir", tpl_arg]);
    assert_eq!(out.status.code(), Some(1));
    assert!(stdout_of(&out).contains("dprint.json (stale"), "{}", stdout_of(&out));

    let out = standards(tmp.path(), &["init", "--templates-dir", tpl_arg]);
    assert_ok(&out, "re-init");
    assert!(stdout_of(&out).contains("update     dprint.json"), "{}", stdout_of(&out));
    assert_ok(&standards(tmp.path(), &["check", "--templates-dir", tpl_arg]), "check");
}

#[test]
fn templates_dir_without_manifest_errors() {
    let tmp = shell_python_repo();
    let tpl = tempfile::tempdir().unwrap();
    let out = standards(tmp.path(), &["init", "--templates-dir", tpl.path().to_str().unwrap()]);
    assert_eq!(out.status.code(), Some(1));
    let err = String::from_utf8_lossy(&out.stderr);
    let want = format!("manifest.tsv not found in {}", tpl.path().display());
    assert!(err.contains(&want), "{err}");
    assert!(!tmp.path().join(".stibbons-standards.yml").exists());
}

#[test]
fn templates_dir_manifest_with_missing_source_errors() {
    let tmp = shell_python_repo();
    let tpl = tempfile::tempdir().unwrap();
    copy_dir(&baseline_templates(), tpl.path());
    fs::remove_file(tpl.path().join("core/dprint.json.tmpl")).unwrap();
    let out = standards(tmp.path(), &["init", "--templates-dir", tpl.path().to_str().unwrap()]);
    assert_eq!(out.status.code(), Some(1));
    let err = String::from_utf8_lossy(&out.stderr);
    assert!(err.contains("source not found: core/dprint.json.tmpl"), "{err}");
    assert!(!tmp.path().join("dprint.json").exists());
}

/// Byte parity with containers-db's reference renderer at the pinned snapshot.
///
/// `render.sh` and `manifest.tsv` come from `repo_baseline::TEMPLATES_DIR`: the
/// cargo git checkout of the exact rev the embedded templates were compiled
/// from, so there is no checkout to resolve and nothing to skip. `render.sh`
/// runs from a copy with one upstream race patched out ([`race_free_render_sh`]).
/// Covers every
/// mode — tracked files, `once` stubs, and the `AGENTS.md` symlink — and every
/// `--ide` shape (default, both, one, none) on both CI hosts; `None` passes no
/// `--ide` to either side, so their defaults are compared too.
// Unix only: `render.sh` makes `AGENTS.md` with `ln -s`, which Windows shells
// emulate (often as a copy) while stibbons leaves the link to the user there.
#[cfg(unix)]
#[test]
fn matches_baseline_render_sh() {
    use standards_common::tree;
    use std::process::Command;

    let reference = race_free_render_sh();
    let render = reference.path().join("render.sh");
    for (slices, ci, ide, editors) in [
        ("shell,python", "github", None, &[".vscode", ".zed"][..]),
        ("shell", "gitlab", None, &[".vscode", ".zed"]),
        ("python", "github,gitlab", Some("none"), &[]),
        ("shell", "gitlab", Some("none"), &[]),
        ("shell,python", "github", Some("zed"), &[".zed"]),
        ("shell,python", "gitlab", Some("vscode"), &[".vscode"]),
        ("python", "github", Some("vscode,zed"), &[".vscode", ".zed"]),
        ("shell", "gitlab", Some("zed,vscode"), &[".vscode", ".zed"]),
    ] {
        let what = format!("--lang {slices} --ci {ci} --ide {}", ide.unwrap_or("(default)"));
        let ide_args: Vec<&str> = ide.map_or_else(Vec::new, |i| vec!["--ide", i]);

        let ours = tempfile::tempdir().unwrap();
        let mut args = vec!["init", "--lang", slices, "--ci", ci];
        args.extend(&ide_args);
        let out = standards(ours.path(), &args);
        assert_ok(&out, "init");
        fs::remove_file(ours.path().join(".stibbons-standards.yml")).unwrap();

        let theirs = tempfile::tempdir().unwrap();
        let status = Command::new("bash")
            .arg(&render)
            .args(["--slices", slices, "--ci", ci])
            .args(&ide_args)
            .arg("--out")
            .arg(theirs.path())
            .output()
            .unwrap();
        assert_ok(&status, "render.sh");

        let want = tree(theirs.path());
        assert!(
            want.iter().any(|(p, _, _)| p == "AGENTS.md"),
            "render.sh wrote no AGENTS.md link; parity would not cover link mode"
        );
        // The IDE selection must actually change the render, or parity would
        // pass with the `ide=` rows ignored on both sides.
        for dir in [".vscode", ".zed"] {
            let has = want.iter().any(|(p, _, _)| p.starts_with(&format!("{dir}/")));
            assert_eq!(has, editors.contains(&dir), "render.sh {dir}/ for {what}");
        }
        assert_eq!(tree(ours.path()), want, "stibbons and render.sh disagree for {what}");
    }
}

/// A copy of the pinned `render.sh` with its `printf | grep -q` race removed.
///
/// Upstream runs `set -o pipefail`, and `grep -q` exits at its first match. If
/// that happens before the `printf` finishes writing, `printf` dies of SIGPIPE,
/// the pipeline fails, and `|| continue` drops the row: the script exits 0 but
/// leaves a tracked target empty. That only happens under load, such as this
/// test binary running beside the others, so parity failed intermittently
/// (#1764, upstream joshjhall/containers-db#658). Replacing `grep -q` with `grep >/dev/null` makes grep read all
/// of its input and changes nothing else. Remove this once the pin moves past
/// the upstream fix. Until then the exact-count assert fails loudly when
/// upstream rewrites those lines.
#[cfg(unix)]
fn race_free_render_sh() -> tempfile::TempDir {
    const RACY: &str = "| grep -qxF ";
    const FIXED: &str = "| grep -xF >/dev/null ";
    let dir = tempfile::tempdir().unwrap();
    copy_dir(&baseline_templates(), dir.path());
    let script = dir.path().join("render.sh");
    let text = fs::read_to_string(&script).unwrap();
    assert_eq!(
        text.matches(RACY).count(),
        3,
        "render.sh's `printf | grep -q` pipelines changed upstream; if the race is \
         fixed, drop race_free_render_sh and run the pinned script directly"
    );
    fs::write(&script, text.replace(RACY, FIXED)).unwrap();
    dir
}
