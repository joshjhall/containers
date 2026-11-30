//! Hermeticity of every stibbons spawn the integration tests make (#1694,
//! #1746, #1793).
//!
//! Two runtime layers:
//! - `stibbons_cmd_is_hermetic`: the builders' env config (scrubbed git vars,
//!   pinned identity).
//! - `sync_replay_uses_injected_identity`: behavioural. A real
//!   commit-replaying `worktree sync` runs under a git env with **no** identity
//!   source except the one `stibbons_cmd` injects. A negative control proves
//!   that env really is identity-less.
//!
//! The structural half, which checks that every test binary routes its spawns
//! through these builders, lives in `routing_guard.rs` (#1820).

mod common;

use std::path::Path;
use std::process::{Command, Output};

use common::{commit_file, init_repo, rev_parse_head, run_worktree, write_igor_yml};

/// #1694: every stibbons spawn must strip the enclosing git env and carry a
/// fixed identity, so stibbons' own git children (`worktree add`, `rebase`)
/// can neither retarget the outer repo nor fail on a host with no gitconfig.
/// Checked on both builders: the bare one and the subcommand one built on it.
#[test]
fn stibbons_cmd_is_hermetic() {
    // Pin the list itself too, so trimming it is a visible test failure.
    for must in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR"] {
        assert!(common::LEAKY_GIT_VARS.contains(&must), "{must} missing from LEAKY_GIT_VARS");
    }
    let dir = tempfile::tempdir().expect("tempdir");
    for (label, cmd) in [
        ("hermetic_stibbons", common::hermetic_stibbons(dir.path())),
        ("stibbons_cmd", common::stibbons_cmd("worktree", dir.path())),
    ] {
        let envs: std::collections::HashMap<_, _> = cmd
            .get_envs()
            .map(|(k, v)| {
                (k.to_string_lossy().into_owned(), v.map(|v| v.to_string_lossy().into_owned()))
            })
            .collect();
        for &removed in common::LEAKY_GIT_VARS {
            assert_eq!(envs.get(removed), Some(&None), "{label}: {removed} must be removed");
        }
        for (key, want) in [
            ("GIT_AUTHOR_NAME", common::TEST_GIT_NAME),
            ("GIT_AUTHOR_EMAIL", common::TEST_GIT_EMAIL),
            ("GIT_COMMITTER_NAME", common::TEST_GIT_NAME),
            ("GIT_COMMITTER_EMAIL", common::TEST_GIT_EMAIL),
        ] {
            assert_eq!(
                envs.get(key),
                Some(&Some(want.to_owned())),
                "{label}: {key} must be pinned"
            );
        }
    }
}

/// The identity env vars `stibbons_cmd` injects.
const IDENTITY_VARS: &[&str] =
    &["GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL"];

/// Builds a project whose agent01 branch carries its own commit while `main`
/// advanced on a different file, so `sync 1` must **replay** a commit (and so
/// needs a committer identity). A fast-forward needs no identity at all and
/// would make the test pass vacuously. Returns `(project, agent worktree)`.
fn replay_fixture(base: &Path) -> (std::path::PathBuf, std::path::PathBuf) {
    let project = base.join("myapp");
    init_repo(&project);
    write_igor_yml(&project, &[], None);
    let out = run_worktree(&project, &["create", "1"]);
    assert!(out.status.success(), "create failed: {}", String::from_utf8_lossy(&out.stderr));

    let worktree = base.join("myapp-agent01");
    commit_file(&worktree, "agent.txt", "agent work\n", "agent change");
    commit_file(&project, "CHANGELOG.md", "v1\n", "advance main");
    (project, worktree)
}

/// `stibbons worktree sync 1` via `stibbons_cmd`, with every ambient identity
/// source cut off so only what the builder injects can reach git:
/// - `HOME`/`XDG_CONFIG_HOME` point at an empty dir, so there's no global gitconfig.
/// - `GIT_CONFIG_NOSYSTEM`, so there's no system gitconfig.
/// - `GIT_CONFIG_COUNT=1` replaces any inherited `GIT_CONFIG_KEY_n` entries.
///   A devcontainer injects `user.name`/`user.email`/`commit.gpgsign` this way.
///   The replacement sets `user.useConfigOnly`, so git can't guess an identity
///   from the hostname.
/// - `EMAIL`, `GIT_CONFIG_GLOBAL` and `GIT_CONFIG_PARAMETERS` are removed.
/// - `LC_ALL=C`, so the control's stderr match sees git's untranslated messages.
fn identityless_sync(project: &Path, home: &Path) -> Command {
    let mut cmd = common::stibbons_cmd("worktree", project);
    cmd.args(["sync", "1"])
        .env("HOME", home)
        .env("XDG_CONFIG_HOME", home)
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_COUNT", "1")
        .env("GIT_CONFIG_KEY_0", "user.useConfigOnly")
        .env("GIT_CONFIG_VALUE_0", "true")
        .env_remove("EMAIL")
        .env_remove("GIT_CONFIG_GLOBAL")
        .env_remove("GIT_CONFIG_PARAMETERS")
        .env("LC_ALL", "C");
    cmd
}

fn spawn(cmd: &mut Command) -> Output {
    cmd.output().expect("failed to spawn stibbons")
}

/// `git log -1 --format=<fmt>` in `dir`, trimmed.
fn log_format(dir: &Path, fmt: &str) -> String {
    let out = common::scrub_git_env(&mut Command::new("git"))
        .current_dir(dir)
        .args(["log", "-1", &format!("--format={fmt}")])
        .output()
        .expect("failed to spawn git");
    assert!(out.status.success(), "git log failed: {}", String::from_utf8_lossy(&out.stderr));
    String::from_utf8_lossy(&out.stdout).trim().to_string()
}

/// #1746 AC1: a real stibbons git child depends on the identity `stibbons_cmd`
/// injects. Under an otherwise identity-less env, the replaying sync succeeds
/// and stamps the injected committer. With the injected vars removed, the same
/// sync fails, which shows nothing else supplied the identity.
#[test]
fn sync_replay_uses_injected_identity() {
    let home = tempfile::tempdir().expect("tempdir");

    // Negative control first: same env minus the injected identity must fail.
    let tmp = tempfile::tempdir().expect("tempdir");
    let (project, _) = replay_fixture(tmp.path());
    let mut cmd = identityless_sync(&project, home.path());
    for var in IDENTITY_VARS {
        cmd.env_remove(var);
    }
    let out = spawn(&mut cmd);
    let err = String::from_utf8_lossy(&out.stderr);
    assert!(!out.status.success(), "control: sync must fail with no identity source:\n{err}");
    assert!(
        err.contains("auto-detection is disabled") || err.contains("tell me who you are"),
        "control must fail for lack of an identity, not something else:\n{err}"
    );

    // Positive: identical env, injected identity left in place.
    let tmp = tempfile::tempdir().expect("tempdir");
    let (project, worktree) = replay_fixture(tmp.path());
    let tip_before_ok = rev_parse_head(&worktree);
    let out = spawn(&mut identityless_sync(&project, home.path()));
    assert!(
        out.status.success(),
        "identity-less sync failed — stibbons_cmd's identity did not reach git:\nstdout: {}\nstderr: {}",
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr),
    );
    assert_ne!(rev_parse_head(&worktree), tip_before_ok, "sync must have replayed the commit");
    let main_tip = rev_parse_head(&project);
    assert_eq!(log_format(&worktree, "%P"), main_tip, "agent commit must now sit on main's tip");
    assert_eq!(
        log_format(&worktree, "%cn <%ce>"),
        format!("{} <{}>", common::TEST_GIT_NAME, common::TEST_GIT_EMAIL),
        "the replayed commit's committer must be the injected identity"
    );
    // stibbons persisted no identity behind our back (e.g. `git config --global`).
    for cfg in [".gitconfig", "git/config", ".config/git/config"] {
        assert!(!home.path().join(cfg).exists(), "stibbons must not write {cfg} into HOME");
    }
}
