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

#[test]
fn a_bad_claude_value_is_rejected_by_the_parser() {
    let tmp = shell_python_repo();
    let out = new(tmp.path(), &["--lang", "shell", "--ide", "zed", "--claude", "maybe"]);
    assert!(!out.status.success(), "--claude maybe was accepted");
    assert!(
        stderr_of(&out).contains("invalid value 'maybe' for '--claude <YES|NO>'"),
        "{}",
        stderr_of(&out)
    );
    assert!(!tmp.path().join(".stibbons-standards.yml").exists(), "wrote before rejecting");
}

/// "Continue in Claude Code" (#1767) against a stubbed `claude`: a `/bin/sh`
/// script, so Unix only.
#[cfg(unix)]
mod claude_handoff {
    use super::*;

    // --- "Continue in Claude Code" (#1767) against a stubbed `claude` ---------

    /// A PATH holding only `git` (stibbons shells out to it) and, when `stub` is
    /// given, a fake `claude`. The real `claude` is never reachable.
    ///
    /// The stub answers the two `--json` list probes from `marketplaces.json` /
    /// `plugins.json` next to it and logs every other call to `calls.log`, one line
    /// each. A launch (a single argument, the prompt) is logged as `launch` and
    /// its prompt written to `prompt.txt` byte for byte.
    fn claude_path(dir: &Path, stub: Option<(&str, &str)>) -> std::ffi::OsString {
        use std::os::unix::fs::{PermissionsExt, symlink};
        let bin = dir.join("bin");
        fs::create_dir_all(&bin).unwrap();
        let git = std::env::split_paths(&std::env::var_os("PATH").unwrap())
            .map(|d| d.join("git"))
            .find(|p| p.is_file())
            .expect("git on PATH");
        symlink(git, bin.join("git")).unwrap();
        if let Some((marketplaces, plugins)) = stub {
            fs::write(bin.join("marketplaces.json"), marketplaces).unwrap();
            fs::write(bin.join("plugins.json"), plugins).unwrap();
            let d = bin.display();
            let script = format!(
                "#!/bin/sh\n\
                 case \"$*\" in\n\
                 'plugin marketplace list --json') exec /bin/cat '{d}/marketplaces.json' ;;\n\
                 'plugin list --json') exec /bin/cat '{d}/plugins.json' ;;\n\
                 esac\n\
                 if [ \"$#\" -eq 1 ]; then\n\
                 printf '%s' \"$1\" > '{d}/prompt.txt'; echo launch >> '{d}/calls.log'\n\
                 else printf '%s\\n' \"$*\" >> '{d}/calls.log'; fi\n\
                 exit 0\n"
            );
            fs::write(bin.join("claude"), script).unwrap();
            fs::set_permissions(bin.join("claude"), fs::Permissions::from_mode(0o755)).unwrap();
        }
        bin.into_os_string()
    }

    fn new_with_claude(cwd: &Path, path: &std::ffi::OsStr, extra: &[&str]) -> Output {
        common::stibbons_cmd("new", cwd)
            .args([
                "--lang",
                "shell,python",
                "--ci",
                "github",
                "--ide",
                "zed",
                "--platform",
                "skip",
            ])
            .args(extra)
            .env("PATH", path)
            .stdin(Stdio::null())
            .output()
            .expect("failed to spawn stibbons")
    }

    const LIBRARIAN_MARKETPLACE: &str = r#"[{"name":"librarian","source":"github"}]"#;
    const LIBRARIAN_PLUGIN: &str = r#"[{"id":"dev-core@librarian","enabled":true}]"#;

    #[test]
    fn claude_absent_skips_the_handoff_and_exits_zero() {
        let tmp = shell_python_repo();
        let tools = tempfile::tempdir().unwrap();
        let out =
            new_with_claude(tmp.path(), &claude_path(tools.path(), None), &["--claude", "yes"]);
        assert_ok(&out, "new --claude yes without claude");
        let stdout = stdout_of(&out);
        assert!(stdout.contains("`claude`) is not on PATH; skipping the handoff."), "{stdout}");
        assert!(stdout.contains("/dev-core:repo-setup "), "manual prompt missing: {stdout}");
    }

    /// `--claude yes` without a terminal cannot host an interactive session, so
    /// `new` prints the exact prompt, snapshot included, instead of launching. It
    /// never probes, installs or launches, and it exits 0. The stub's probes print
    /// garbage, so a probe would show up as "Could not check librarian".
    #[test]
    fn no_terminal_prints_the_exact_prompt_instead_of_launching() {
        let tmp = shell_python_repo();
        let tools = tempfile::tempdir().unwrap();
        let path = claude_path(tools.path(), Some(("not json", "not json")));
        let out = new_with_claude(tmp.path(), &path, &["--claude", "yes"]);
        assert_ok(&out, "new --claude yes");

        let state = fs::read_to_string(tmp.path().join(".stibbons-standards.yml")).unwrap();
        let snapshot = state
            .lines()
            .find_map(|l| l.strip_prefix("snapshot: "))
            .expect("embedded render records a snapshot")
            .trim_matches(|c| c == '"' || c == '\'');
        let want = format!(
            "No terminal to run Claude Code in; skipping the handoff.\n\
             Run `claude` in this repo from a terminal with this prompt:\n\
             \n\
             /dev-core:repo-setup Tailor the repo baseline that `stibbons new` just rendered here \
             to this project.\n\
             \n\
             Wizard selections:\n\
             - Language slices: python, shell\n\
             - CI host: github\n\
             - IDEs: zed\n\
             - Platform settings: not applied (skipped)\n\
             - Baseline snapshot: {snapshot}\n"
        );
        let stdout = stdout_of(&out);
        assert!(stdout.ends_with(&format!("\n\n{want}")), "{stdout}");
        let bin = Path::new(&path);
        assert!(!bin.join("calls.log").exists(), "installed or launched without a terminal");
        assert!(!bin.join("prompt.txt").exists(), "launched without a terminal");
    }

    /// No `--claude` and no terminal: the handoff never runs, so `claude` is
    /// not even probed.
    #[test]
    fn no_flag_without_a_terminal_leaves_claude_alone() {
        let tmp = shell_python_repo();
        let tools = tempfile::tempdir().unwrap();
        let path = claude_path(tools.path(), Some((LIBRARIAN_MARKETPLACE, LIBRARIAN_PLUGIN)));
        assert_ok(&new_with_claude(tmp.path(), &path, &[]), "new");
        assert!(!Path::new(&path).join("calls.log").exists());
        assert!(!Path::new(&path).join("prompt.txt").exists());
    }

    /// `--claude no` skips the handoff: `claude` is neither probed nor launched.
    #[test]
    fn claude_no_leaves_claude_alone() {
        let tmp = shell_python_repo();
        let tools = tempfile::tempdir().unwrap();
        // A failing probe would print "Could not check librarian"; a launch writes
        // prompt.txt. Neither may happen.
        let path = claude_path(tools.path(), Some(("not json", "not json")));
        let out = new_with_claude(tmp.path(), &path, &["--claude", "no"]);
        assert_ok(&out, "new --claude no");
        let stdout = stdout_of(&out);
        assert!(!stdout.contains("librarian"), "{stdout}");
        assert!(!Path::new(&path).join("calls.log").exists());
        assert!(!Path::new(&path).join("prompt.txt").exists());
    }
}
