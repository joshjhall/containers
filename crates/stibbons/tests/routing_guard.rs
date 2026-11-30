//! Static routing guard for every stibbons spawn the integration tests make
//! (#1793, #1819, #1820).
//!
//! Decision (#1793): **every** test binary spawns stibbons through
//! `common::hermetic_stibbons` / `common::stibbons_cmd`; none keeps a private
//! spawn helper. So the binary path may appear only in `common::stibbons_bin`,
//! and every `run_*` helper in `common/mod.rs` must call `stibbons_cmd`.
//! `every_test_source_routes_through_common` scans every `tests/**/*.rs` at the
//! token level, so comments and string literals can neither satisfy nor trip
//! it. The other tests pin the scanner against synthetic sources.
//!
//! The runtime half (the builders' env and a real identity-less sync) lives in
//! `spawn_hermeticity.rs`. This binary only reads `common/mod.rs` as text, so it
//! doesn't declare `mod common`.

use std::path::{Path, PathBuf};

use proc_macro2::{Delimiter, Literal, TokenStream, TokenTree};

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
        "routing_guard.rs",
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
