//! Hermeticity of every stibbons spawn the integration tests make (#1694,
//! #1746, #1793).
//!
//! Three layers:
//! - `stibbons_cmd_is_hermetic`: the builders' env config (scrubbed git vars,
//!   pinned identity).
//! - `sync_replay_uses_injected_identity`: behavioural. A real
//!   commit-replaying `worktree sync` runs under a git env with **no** identity
//!   source except the one `stibbons_cmd` injects. A negative control proves
//!   that env really is identity-less.
//! - `every_test_source_routes_through_common`: structural. Decision (#1793):
//!   **every** test binary spawns stibbons through `common::hermetic_stibbons`
//!   / `common::stibbons_cmd`; none keeps a private spawn helper. So the binary
//!   path may appear only in `common::stibbons_bin`, and every `run_*` helper
//!   in `common/mod.rs` must call `stibbons_cmd`. It scans every
//!   `tests/**/*.rs` at the token level, so comments and string literals can
//!   neither satisfy nor trip it.

mod common;

use std::path::{Path, PathBuf};
use std::process::{Command, Output};

use proc_macro2::{Delimiter, Literal, TokenStream, TokenTree};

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

/// Source of the shared helpers; the base the bypass fixtures extend.
const COMMON_SRC: &str = include_str!("common/mod.rs");

/// The cargo-provided env var holding the stibbons binary path. Split so this
/// file, which the guard also scans, holds no literal equal to it.
///
/// The guard catches drift, not deliberate evasion. Known shapes it does
/// **not** recognise (#1819):
/// - this same `concat!` split (or any literal built at compile time);
/// - `assert_cmd`'s `Command::cargo_bin("stibbons")` (not a dependency here);
/// - a path assembled from `target/` (e.g. `CARGO_TARGET_DIR` + `debug/stibbons`).
///
/// Plain, raw, byte, C-string and their raw-form literals equal to it are all
/// caught.
const BIN_ENV: &str = concat!("CARGO_BIN_EXE_", "stibbons");
/// The one function allowed to reference `stibbons_bin`.
const BUILDER: &str = "hermetic_stibbons";
/// Pseudo-scope for tokens outside any `fn` body (consts, statics, attributes).
const FILE_SCOPE: &str = "<file scope>";

/// What one `fn` body (or [`FILE_SCOPE`]) does with the stibbons binary.
#[derive(Default)]
struct Scope {
    name: String,
    /// Calls `stibbons_cmd(...)` (an identifier followed by a `(...)` group).
    calls_cmd: bool,
    /// Mentions the identifier `stibbons_bin` other than in its own definition.
    refs_bin: bool,
    /// Holds a string literal that *is* [`BIN_ENV`], e.g. in `env!(..)`.
    names_bin_path: bool,
}

/// Is `lit` the string literal `"CARGO_BIN_EXE_stibbons"` (plain, raw, byte,
/// C, or their raw forms)? A longer literal that merely contains it (a test
/// fixture) is not.
fn is_bin_path_literal(lit: &Literal) -> bool {
    let repr = lit.to_string();
    let repr = repr.strip_prefix(['b', 'c']).unwrap_or(&repr);
    let repr = repr.strip_prefix('r').unwrap_or(repr);
    repr.trim_matches('#').trim_matches('"') == BIN_ENV
}

/// Every `fn` in `src` (nested and in `impl`/`mod` blocks too) as a
/// [`Scope`], plus [`FILE_SCOPE`]. Works on tokens, not text: comments are
/// gone and a string literal is a single token, so neither can fake or hide a
/// call. Macro bodies (`vec![..]`, `assert!(..)`) are token groups and are
/// scanned like any other.
fn scan_scopes(src: &str) -> Result<Vec<Scope>, String> {
    let tokens: TokenStream = src.parse().map_err(|e| format!("tokenize failed: {e:?}"))?;
    let mut scopes = vec![Scope { name: FILE_SCOPE.into(), ..Scope::default() }];
    walk(tokens, 0, &mut scopes);
    Ok(scopes)
}

/// Record the facts in `stream` against `scopes[cur]`. A `fn <name>` opens a
/// new scope at its first `{..}` group; a `;` first means a bodiless decl.
fn walk(stream: TokenStream, cur: usize, scopes: &mut Vec<Scope>) {
    let tokens: Vec<TokenTree> = stream.into_iter().collect();
    let mut pending_fn: Option<String> = None;
    for (i, tt) in tokens.iter().enumerate() {
        match tt {
            TokenTree::Ident(id) => {
                let after_fn = matches!(i.checked_sub(1).map(|j| &tokens[j]), Some(TokenTree::Ident(p)) if p == "fn");
                let next = tokens.get(i + 1);
                if id == "fn" {
                    if let Some(TokenTree::Ident(name)) = next {
                        pending_fn = Some(name.to_string());
                    }
                } else if after_fn {
                    // A definition's own name is neither a call nor a reference.
                } else if id == "stibbons_bin" {
                    scopes[cur].refs_bin = true;
                } else if id == "stibbons_cmd"
                    && matches!(next, Some(TokenTree::Group(g)) if g.delimiter() == Delimiter::Parenthesis)
                {
                    scopes[cur].calls_cmd = true;
                }
            }
            TokenTree::Literal(lit) => {
                if is_bin_path_literal(lit) {
                    scopes[cur].names_bin_path = true;
                }
            }
            TokenTree::Punct(p) => {
                if p.as_char() == ';' {
                    pending_fn = None;
                }
            }
            TokenTree::Group(g) => {
                let body_of =
                    if g.delimiter() == Delimiter::Brace { pending_fn.take() } else { None };
                if let Some(name) = body_of {
                    scopes.push(Scope { name, ..Scope::default() });
                    let idx = scopes.len() - 1;
                    walk(g.stream(), idx, scopes);
                } else {
                    walk(g.stream(), cur, scopes);
                }
            }
        }
    }
}

/// Every stibbons spawn in one test source must go through the shared builder:
/// - The binary path (`CARGO_BIN_EXE_stibbons`) appears only in
///   `common::stibbons_bin`.
/// - `stibbons_bin` is referenced only from `common::hermetic_stibbons`.
/// - In `common/mod.rs`, every `run_*` helper calls `stibbons_cmd(`.
fn check_routing(src: &str, is_common: bool) -> Result<(), String> {
    let scopes = scan_scopes(src)?;
    if is_common {
        let names: Vec<&str> = scopes.iter().map(|s| s.name.as_str()).collect();
        for want in ["stibbons_bin", BUILDER, "stibbons_cmd"] {
            if !names.contains(&want) {
                return Err(format!("`{want}` not found; scanned fns: {names:?}"));
            }
        }
    }
    let mut run_helpers = 0;
    for s in &scopes {
        let name = s.name.as_str();
        if s.names_bin_path && !(is_common && name == "stibbons_bin") {
            return Err(format!("`{name}` names the stibbons binary ({BIN_ENV}) directly"));
        }
        if s.refs_bin && !(is_common && name == BUILDER) {
            return Err(format!("`{name}` uses stibbons_bin outside common::{BUILDER}"));
        }
        if is_common && name.starts_with("run_") {
            run_helpers += 1;
            if !s.calls_cmd {
                return Err(format!("`{name}` does not route through stibbons_cmd"));
            }
        }
    }
    if is_common && run_helpers == 0 {
        return Err("no run_* helpers found — the scanner or the layout drifted".into());
    }
    Ok(())
}

/// Every `.rs` file under `dir`, recursively, sorted.
fn rust_sources(dir: &Path) -> Vec<PathBuf> {
    let mut out = Vec::new();
    for entry in std::fs::read_dir(dir).expect("read tests dir") {
        let path = entry.expect("dir entry").path();
        if path.is_dir() {
            out.extend(rust_sources(&path));
        } else if path.extension().is_some_and(|e| e == "rs") {
            out.push(path);
        }
    }
    out.sort();
    out
}

/// #1793 AC1: no test binary keeps its own stibbons spawn helper. Every file
/// under `tests/` is checked, so a new binary that names the executable
/// itself fails here.
#[test]
fn every_test_source_routes_through_common() {
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests");
    let files = rust_sources(&root);
    let rels: Vec<PathBuf> =
        files.iter().map(|p| p.strip_prefix(&root).expect("under tests/").to_path_buf()).collect();
    // Sanity floor: the walk must reach the files that once spawned on their own.
    for known in [
        "common/mod.rs",
        "standards_common/mod.rs",
        "labels_integration.rs",
        "version_stamp.rs",
        "spawn_hermeticity.rs",
    ] {
        assert!(rels.iter().any(|r| r == Path::new(known)), "walk missed {known}; got {rels:?}");
    }
    let failures: Vec<String> = files
        .iter()
        .zip(&rels)
        .filter_map(|(path, rel)| {
            let src = std::fs::read_to_string(path).expect("read test source");
            let is_common = rel == Path::new("common/mod.rs");
            check_routing(&src, is_common).err().map(|e| format!("tests/{}: {e}", rel.display()))
        })
        .collect();
    assert!(
        failures.is_empty(),
        "stibbons spawns bypassing tests/common:\n{}",
        failures.join("\n")
    );
}

/// The scanner sees the helpers we know exist in `common/mod.rs`.
#[test]
fn scanner_finds_common_helpers() {
    let scopes = scan_scopes(COMMON_SRC).expect("scan common");
    let names: Vec<&str> = scopes.iter().map(|s| s.name.as_str()).collect();
    for known in ["run_worktree", "run_status", "run_init_noninteractive", "stibbons_cmd", BUILDER]
    {
        assert!(names.contains(&known), "scanner missed `{known}`; got {names:?}");
    }
}

/// The guard rejects each bypass shape, on synthetic sources (never by
/// editing a tracked file). `(label, src, is_common, expected rejection)`;
/// each expectation names both the scope and the rule, so a case cannot pass
/// because a different rule happened to fire.
#[test]
fn routing_guard_rejects_bypasses() {
    let common_with = |extra: &str| format!("{COMMON_SRC}\n{extra}\n");
    let cases = [
        (
            "run_* spawning stibbons_bin()",
            common_with(
                "pub fn run_foo(cwd: &Path) -> Output {\n    \
                 Command::new(stibbons_bin()).current_dir(cwd).output().unwrap()\n}",
            ),
            true,
            "`run_foo` uses stibbons_bin outside",
        ),
        (
            "bare CARGO_BIN_EXE spawn",
            common_with(
                "pub fn sneaky(cwd: &Path) -> Output {\n    \
                 Command::new(env!(\"CARGO_BIN_EXE_stibbons\")).current_dir(cwd).output().unwrap()\n}",
            ),
            true,
            "`sneaky` names the stibbons binary",
        ),
        (
            "run_* not calling stibbons_cmd",
            common_with(
                "pub fn run_bar(cwd: &Path) -> Output {\n    \
                 // stibbons_cmd( mentioned only in a comment\n    sneaky(cwd)\n}",
            ),
            true,
            "`run_bar` does not route through stibbons_cmd",
        ),
        (
            "stibbons_cmd( only in a trailing comment",
            common_with(
                "pub fn run_baz(cwd: &Path) -> Output {\n    \
                 sneaky(cwd) // was stibbons_cmd(\"baz\", cwd)\n}",
            ),
            true,
            "`run_baz` does not route through stibbons_cmd",
        ),
        (
            "stibbons_cmd( only in a string literal",
            common_with(
                "pub fn run_qux(cwd: &Path) -> Output {\n    \
                 let _ = \"stibbons_cmd(\\\"qux\\\", cwd)\";\n    sneaky(cwd)\n}",
            ),
            true,
            "`run_qux` does not route through stibbons_cmd",
        ),
        (
            "stibbons_cmd( only in a raw string literal",
            common_with(
                "pub fn run_raw(cwd: &Path) -> Output {\n    \
                 let _ = r#\"stibbons_cmd(\"raw\", cwd)\"#;\n    sneaky(cwd)\n}",
            ),
            true,
            "`run_raw` does not route through stibbons_cmd",
        ),
        (
            "non-common binary with its own stibbons_bin",
            "const fn stibbons_bin() -> &'static str {\n    env!(\"CARGO_BIN_EXE_stibbons\")\n}\n\
             fn run(cwd: &Path) -> Output {\n    \
             Command::new(stibbons_bin()).current_dir(cwd).output().unwrap()\n}\n"
                .to_owned(),
            false,
            "`stibbons_bin` names the stibbons binary",
        ),
        (
            "non-common binary calling a stibbons_bin it imported",
            "fn run(cwd: &Path) -> Output {\n    \
             Command::new(stibbons_bin()).current_dir(cwd).output().unwrap()\n}\n"
                .to_owned(),
            false,
            "`run` uses stibbons_bin outside",
        ),
        (
            "non-common binary path nested in a macro",
            "fn bins() -> Vec<&'static str> {\n    vec![env!(\"CARGO_BIN_EXE_stibbons\")]\n}\n"
                .to_owned(),
            false,
            "`bins` names the stibbons binary",
        ),
        (
            "non-common binary path in a const",
            "const BIN: &str = env!(r\"CARGO_BIN_EXE_stibbons\");\n".to_owned(),
            false,
            "`<file scope>` names the stibbons binary",
        ),
    ];
    for (label, src, is_common, want) in cases {
        match check_routing(&src, is_common) {
            Ok(()) => panic!("guard accepted a bypass: {label}"),
            Err(e) => assert!(e.contains(want), "{label}: wrong rejection: {e}"),
        }
    }
}

/// #1819: byte- and C-string spellings of the binary path are caught like
/// plain and raw ones, and a source the tokenizer can't parse is an error,
/// never a pass.
#[test]
fn routing_guard_rejects_prefixed_strings_and_unscannable_source() {
    let cases = [
        (
            "byte string",
            "fn bytes() -> &'static [u8] {\n    b\"CARGO_BIN_EXE_stibbons\"\n}\n",
            "`bytes` names the stibbons binary",
        ),
        (
            "raw byte string",
            "const RAW: &[u8] = br#\"CARGO_BIN_EXE_stibbons\"#;\n",
            "`<file scope>` names the stibbons binary",
        ),
        (
            "C string",
            "fn cstr() -> &'static CStr {\n    c\"CARGO_BIN_EXE_stibbons\"\n}\n",
            "`cstr` names the stibbons binary",
        ),
        (
            "raw C string",
            "const RAW_C: &CStr = cr#\"CARGO_BIN_EXE_stibbons\"#;\n",
            "`<file scope>` names the stibbons binary",
        ),
        (
            "unbalanced delimiter",
            "fn broken() {\n    Command::new(stibbons_bin(\n}\n",
            "tokenize failed",
        ),
    ];
    for (label, src, want) in cases {
        match check_routing(src, false) {
            Ok(()) => panic!("guard accepted a bypass: {label}"),
            Err(e) => assert!(e.contains(want), "{label}: wrong rejection: {e}"),
        }
    }
}

/// Positive controls: the guard must not reject legitimate shapes.
#[test]
fn routing_guard_accepts_routed_spawns() {
    assert_eq!(check_routing(COMMON_SRC, true), Ok(()));
    let routed = "fn run(cwd: &Path) -> Output {\n    \
                  common::hermetic_stibbons(cwd).arg(\"--version\").output().unwrap()\n}\n\
                  fn fixture() -> &'static str {\n    \
                  \"Command::new(env!(\\\"CARGO_BIN_EXE_stibbons\\\"))\"\n}\n";
    assert_eq!(check_routing(routed, false), Ok(()));
}
