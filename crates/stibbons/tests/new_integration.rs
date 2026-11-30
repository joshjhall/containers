//! `stibbons new` (#1766) through the binary, without a terminal: the flag path
//! bootstraps a shell+python repo for each host and `setup standards check`
//! then reports no drift; a missing required flag fails fast, naming it; and
//! `init` afterwards reuses the IDE answer. Prompted-vs-flag byte parity and
//! the platform apply/dry-run/skip behavior against a fake host are unit tests
//! in `src/commands/new.rs`.

mod standards_common;

use std::fs;
use std::path::Path;
use std::process::{Output, Stdio};
use std::time::{Duration, Instant};

use standards_common::{assert_ok, common, shell_python_repo, standards, stdout_of, tree};

/// `stibbons new <args>` in `cwd` with stdin closed: never a TTY.
fn new(cwd: &Path, args: &[&str]) -> Output {
    common::stibbons_cmd("new", cwd)
        .args(args)
        .stdin(Stdio::null())
        .output()
        .expect("failed to spawn stibbons")
}

fn stderr_of(out: &Output) -> String {
    String::from_utf8_lossy(&out.stderr).into_owned()
}

#[test]
fn flags_bootstrap_each_host_and_check_is_clean() {
    for (ci, ci_marker) in [("github", ".github/workflows"), ("gitlab", ".gitlab-ci.yml")] {
        let tmp = shell_python_repo();
        let out = new(
            tmp.path(),
            &["--lang", "shell,python", "--ci", ci, "--ide", "vscode,zed", "--platform", "skip"],
        );
        assert_ok(&out, &format!("new --ci {ci}"));
        let stdout = stdout_of(&out);
        assert!(stdout.contains(&format!("ci [{ci}]")), "{ci}: {stdout}");
        assert!(stdout.contains("skipped  platform settings (--platform skip)"), "{stdout}");

        assert!(tmp.path().join(ci_marker).exists(), "{ci}: no {ci_marker}");
        assert!(tmp.path().join(".vscode/settings.json").exists(), "{ci}: no vscode config");
        assert!(tmp.path().join(".zed/settings.json").exists(), "{ci}: no zed config");

        let check = standards(tmp.path(), &["check"]);
        assert_ok(&check, &format!("standards check after new --ci {ci}"));
    }
}

/// The same answers spelled differently (order, spacing) write the same tree.
#[test]
fn same_answers_write_byte_identical_trees() {
    let a = shell_python_repo();
    let b = shell_python_repo();
    assert_ok(
        &new(
            a.path(),
            &["--lang", "shell,python", "--ci", "gitlab", "--ide", "zed", "--platform", "skip"],
        ),
        "new a",
    );
    assert_ok(
        &new(
            b.path(),
            &[
                "--non-interactive",
                "--lang=python,shell",
                "--ci=gitlab",
                "--ide=zed",
                "--platform=skip",
            ],
        ),
        "new b",
    );
    assert_eq!(tree(a.path()), tree(b.path()));
    assert!(!a.path().join(".vscode").exists(), "--ide zed wrote .vscode");
}

/// No terminal and a required flag missing: exit 1 naming the flag, promptly,
/// with nothing written.
#[test]
fn missing_required_flag_fails_fast_naming_it() {
    let cases: [(&[&str], &str); 3] = [
        (&["--ci", "github", "--ide", "none", "--platform", "skip"], "--lang"),
        (&["--lang", "shell", "--ci", "github", "--platform", "skip"], "--ide"),
        // No git repo, so the origin remote cannot supply the host.
        (&["--lang", "shell", "--ide", "none", "--platform", "skip"], "--ci"),
    ];
    for (args, flag) in cases {
        let tmp = shell_python_repo();
        let start = Instant::now();
        let out = new(tmp.path(), args);
        assert!(start.elapsed() < Duration::from_secs(30), "{flag}: took too long (hung?)");
        assert_eq!(out.status.code(), Some(1), "{flag}: {}", stderr_of(&out));
        let err = stderr_of(&out);
        assert!(err.contains(&format!("{flag} was not given")), "{flag}: {err}");
        let mut entries: Vec<String> = fs::read_dir(tmp.path())
            .unwrap()
            .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        entries.sort();
        assert_eq!(entries, ["app.py", "hello.sh"], "{flag}: wrote files before failing");
    }
}

#[test]
fn bad_platform_value_is_rejected_by_the_parser() {
    let tmp = shell_python_repo();
    let out = new(tmp.path(), &["--platform", "yes-please"]);
    assert_eq!(out.status.code(), Some(2), "{}", stderr_of(&out));
    assert!(stderr_of(&out).contains("dry-run apply skip"), "{}", stderr_of(&out));
}

/// The IDE answer given to `new` drives `init`'s devcontainer customizations;
/// `init` does not ask again.
#[test]
fn init_after_new_reuses_the_ide_answer() {
    let tmp = shell_python_repo();
    assert_ok(
        &new(
            tmp.path(),
            &["--lang", "shell", "--ci", "github", "--ide", "zed", "--platform", "skip"],
        ),
        "new",
    );
    let cfg = tmp.path().join("cfg.igor.yml");
    fs::write(&cfg, "project:\n  name: app\nfeatures:\n  - terraform\n").unwrap();
    let out = common::stibbons_cmd("init", tmp.path())
        .args(["--non-interactive", "--config"])
        .arg(&cfg)
        .stdin(Stdio::null())
        .output()
        .unwrap();
    assert_ok(&out, "init");
    let dc = fs::read_to_string(tmp.path().join(".devcontainer/devcontainer.json")).unwrap();
    assert!(!dc.contains("\"vscode\""), "ide=zed must drop the vscode block:\n{dc}");
    assert!(dc.contains("\"zed\": {"), "zed block missing:\n{dc}");
}
