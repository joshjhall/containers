//! Unit tests for the `source-build` compiler launcher (#1594).
//!
//! A sibling of `source_build_tests.rs`, split out for size (#1744). Every
//! step still goes through [`RecordingRunner`](crate::installer::methods::RecordingRunner)
//! via the shared [`Fixture`], so nothing is compiled.

use super::tests::{Fixture, python_steps};
use super::*;

use std::collections::BTreeMap;
use std::fs;

use tempfile::tempdir;

use crate::installer::methods::test_reexec::reexec_self;

// ---- compiler launcher (#1594) -----------------------------------------

/// A `PATH` holding exactly `present`, for [`apply_compiler_launcher`].
fn path_with(present: &'static [&'static str]) -> impl Fn(&str) -> bool {
    move |p: &str| present.contains(&p)
}

/// Every probed compiler present — the common full-toolchain image.
const ALL: &[&str] = &["gcc", "cc", "g++", "c++"];

/// Off by default: with no launcher every step's env is exactly what
/// `build_env` produces — no `CC`/`CXX` appears. This is the production
/// path, so it must stay byte-identical to the pre-#1594 behaviour.
#[test]
fn no_launcher_leaves_the_build_env_untouched() {
    let f = Fixture::python();
    let env = BTreeMap::from([("CFLAGS".to_owned(), "-O2".to_owned())]);
    f.run_full(&python_steps(), 1, &[], None, &BTreeMap::new(), &env).unwrap();

    let calls = f.runner.streaming_calls();
    assert_eq!(calls.len(), 3);
    for call in calls {
        assert_eq!(call.env, env, "{}: env must be the catalog's, unchanged", call.program);
        assert!(call.env_remove.is_empty(), "{}: nothing removed", call.program);
    }
}

/// Opted in, every step compiles through the launcher. The catalog names
/// both compilers so the expected values are literals. The fallback when it
/// names none is pinned through the whole flow: the `PATH` probe by
/// `launcher_falls_back_to_a_compiler_on_the_catalog_path` (via `run_with`,
/// which `run()` delegates to) and the inherited reader by
/// `launcher_wraps_a_compiler_inherited_by_the_production_run` (via `run()`).
#[test]
fn launcher_wraps_the_compilers_for_every_step() {
    let mut f = Fixture::python();
    f.launcher = Some("ccache");
    let env =
        BTreeMap::from([("CC".to_owned(), "gcc".to_owned()), ("CXX".to_owned(), "g++".to_owned())]);
    f.run_full(&python_steps(), 1, &[], None, &BTreeMap::new(), &env).unwrap();

    let calls = f.runner.streaming_calls();
    assert_eq!(calls.len(), 3);
    for call in calls {
        assert_eq!(call.env.get("CC").map(String::as_str), Some("ccache gcc"), "{}", call.program);
        assert_eq!(call.env.get("CXX").map(String::as_str), Some("ccache g++"), "{}", call.program);
        assert!(call.env_remove.is_empty(), "{}: compilers resolved", call.program);
    }
}

/// A catalog-chosen compiler is kept and wrapped, not replaced: the cached
/// build must use the same toolchain the uncached one would.
#[test]
fn launcher_wraps_a_catalog_compiler_rather_than_replacing_it() {
    let mut f = Fixture::python();
    f.launcher = Some("ccache");
    let env = BTreeMap::from([("CC".to_owned(), "gcc-13".to_owned())]);
    f.run_full(&python_steps(), 1, &[], None, &BTreeMap::new(), &env).unwrap();

    let call = &f.runner.streaming_calls()[0];
    assert_eq!(call.env.get("CC").map(String::as_str), Some("ccache gcc-13"));
}

/// The same holds for `CXX`, and for both at once: neither variable falls
/// back to its default when the catalog names a compiler.
#[test]
fn launcher_wraps_a_catalog_cxx_and_both_together() {
    for (env, want_cc, want_cxx) in [
        (
            vec![("CC", "cc"), ("CXX", "g++-13")],
            Some("ccache cc".to_owned()),
            Some("ccache g++-13".to_owned()),
        ),
        (
            vec![("CC", "clang"), ("CXX", "clang++")],
            Some("ccache clang".to_owned()),
            Some("ccache clang++".to_owned()),
        ),
    ] {
        let mut f = Fixture::python();
        f.launcher = Some("ccache");
        let env: BTreeMap<String, String> =
            env.into_iter().map(|(k, v)| (k.to_owned(), v.to_owned())).collect();
        f.run_full(&python_steps(), 1, &[], None, &BTreeMap::new(), &env).unwrap();

        let call = &f.runner.streaming_calls()[0];
        assert_eq!(call.env.get("CC"), want_cc.as_ref(), "{env:?}");
        assert_eq!(call.env.get("CXX"), want_cxx.as_ref(), "{env:?}");
    }
}

/// A compiler inherited from luggage's own environment (an image-level
/// `CC=clang`) reaches an unwrapped build through the streaming runner, so
/// the launcher must wrap it rather than replace it with `cc` — otherwise
/// the cached build would use a different toolchain than the uncached one.
/// The catalog still wins over the inherited value, and an inherited empty
/// value falls back to the default like an unset one.
#[test]
fn launcher_wraps_an_inherited_compiler_and_the_catalog_still_wins() {
    let inherited = |var: &str| match var {
        "CC" => Some("clang".to_owned()),
        "CXX" => Some("clang++".to_owned()),
        _ => None,
    };

    let mut env = BTreeMap::new();
    apply_compiler_launcher(&mut env, "ccache", inherited, path_with(ALL));
    assert_eq!(env["CC"], "ccache clang");
    assert_eq!(env["CXX"], "ccache clang++");

    let mut env = BTreeMap::from([("CC".to_owned(), "gcc-13".to_owned())]);
    apply_compiler_launcher(&mut env, "ccache", inherited, path_with(ALL));
    assert_eq!(env["CC"], "ccache gcc-13", "catalog CC must beat the inherited one");
    assert_eq!(env["CXX"], "ccache clang++");

    let mut env = BTreeMap::new();
    apply_compiler_launcher(
        &mut env,
        "ccache",
        |var: &str| (var == "CC").then(|| "  ".to_owned()),
        path_with(ALL),
    );
    assert_eq!(env["CC"], "ccache gcc", "a blank inherited CC is unset");
    assert_eq!(env["CXX"], "ccache g++");

    // A blank catalog value is unset too: it falls through to the inherited
    // compiler (or the default), never to a bare `ccache ` with no compiler.
    let mut env =
        BTreeMap::from([("CC".to_owned(), String::new()), ("CXX".to_owned(), " ".to_owned())]);
    apply_compiler_launcher(&mut env, "ccache", inherited, path_with(ALL));
    assert_eq!(env["CC"], "ccache clang", "a blank catalog CC defers to the inherited one");
    assert_eq!(env["CXX"], "ccache clang++");
    let mut env = BTreeMap::from([("CC".to_owned(), String::new())]);
    apply_compiler_launcher(&mut env, "ccache", |_: &str| None, path_with(ALL));
    assert_eq!(env["CC"], "ccache gcc", "a blank catalog CC with nothing inherited is probed");
}

/// With nothing named, the default follows autoconf's probe order —
/// `gcc` before `cc`, `g++` before `c++` — so an image whose `cc` is not its
/// `gcc` still caches the compiler `configure` would have picked.
#[test]
fn launcher_default_follows_the_autoconf_probe_order() {
    for (present, want_cc, want_cxx) in [
        (ALL, "ccache gcc", "ccache g++"),
        (&["cc", "c++"][..], "ccache cc", "ccache c++"),
        (&["cc", "gcc", "c++", "g++"][..], "ccache gcc", "ccache g++"),
        (&["gcc", "c++"][..], "ccache gcc", "ccache c++"),
    ] {
        let mut env = BTreeMap::new();
        apply_compiler_launcher(&mut env, "ccache", |_: &str| None, |p: &str| present.contains(&p));
        assert_eq!(env.get("CC").map(String::as_str), Some(want_cc), "{present:?}");
        assert_eq!(env.get("CXX").map(String::as_str), Some(want_cxx), "{present:?}");
    }
}

/// A compiler that is not on `PATH` is not invented: a C-only image keeps
/// `CXX` unset (as the unwrapped build would), and with no compiler at all
/// neither variable is touched.
#[test]
fn launcher_leaves_a_missing_compiler_unset() {
    let mut env = BTreeMap::new();
    apply_compiler_launcher(&mut env, "ccache", |_: &str| None, path_with(&["gcc", "cc"]));
    assert_eq!(env.get("CC").map(String::as_str), Some("ccache gcc"));
    assert!(!env.contains_key("CXX"), "C-only image must not get a CXX: {env:?}");

    let mut env = BTreeMap::from([("CFLAGS".to_owned(), "-O2".to_owned())]);
    let before = env.clone();
    apply_compiler_launcher(&mut env, "ccache", |_: &str| None, path_with(&[]));
    assert_eq!(env, before, "no compiler anywhere: env must be untouched");

    // An explicit compiler still wins over an empty PATH.
    let mut env = BTreeMap::new();
    apply_compiler_launcher(
        &mut env,
        "ccache",
        |var: &str| (var == "CXX").then(|| "clang++".to_owned()),
        path_with(&[]),
    );
    assert!(!env.contains_key("CC"), "{env:?}");
    assert_eq!(env["CXX"], "ccache clang++");
}

/// The compiler probe searches the `PATH` the steps run with: a catalog
/// `PATH` replaces luggage's, so a compiler only there is found and one only
/// on luggage's `PATH` is not.
#[cfg(unix)]
#[test]
fn launcher_probes_the_step_path_when_the_catalog_sets_one() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempdir().unwrap();
    let gcc = dir.path().join("gcc-luggage-probe");
    fs::write(&gcc, "#!/bin/sh\n").unwrap();
    fs::set_permissions(&gcc, fs::Permissions::from_mode(0o755)).unwrap();
    fs::write(dir.path().join("not-executable"), "").unwrap();

    let env = BTreeMap::from([("PATH".to_owned(), dir.path().display().to_string())]);
    let probe = step_on_path(&env);
    assert!(probe("gcc-luggage-probe"), "a compiler on the catalog PATH is found");
    assert!(!probe("not-executable"), "a non-executable file is not a compiler");
    assert!(!probe("sh"), "luggage's own PATH is not searched when the catalog sets one");

    // Empty and relative entries resolve against the steps' cwd (the scratch
    // tree), not luggage's, so they are never probed. `rel` reaches the probe
    // directory from luggage's own cwd (`../` up to `/`, then down), so a
    // probe that honoured relative entries would wrongly find the compiler.
    let cwd = std::env::current_dir().unwrap();
    let up = "../".repeat(cwd.components().count() - 1);
    let rel = format!("{up}{}", dir.path().strip_prefix("/").unwrap().display());
    assert!(
        std::path::Path::new(&rel).join("gcc-luggage-probe").is_file(),
        "{rel} must reach the probe dir from the cwd, or this test proves nothing",
    );
    for path in [String::new(), ":".to_owned(), rel.clone(), format!(":{rel}:")] {
        let env = BTreeMap::from([("PATH".to_owned(), path.clone())]);
        assert!(!step_on_path(&env)("gcc-luggage-probe"), "PATH={path:?}");
    }
    let env = BTreeMap::from([("PATH".to_owned(), format!("{rel}:{}", dir.path().display()))]);
    assert!(step_on_path(&env)("gcc-luggage-probe"), "the absolute entry still counts");

    // No catalog PATH: luggage's own is searched.
    assert!(step_on_path(&BTreeMap::new())("sh"), "sh is on luggage's PATH");
    assert!(!step_on_path(&BTreeMap::new())("gcc-luggage-probe"));
}

/// A catalog `PATH` the probe can see, holding exactly `names` as executables.
#[cfg(unix)]
fn path_dir_with(names: &[&str]) -> tempfile::TempDir {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempdir().unwrap();
    for name in names {
        let shim = dir.path().join(name);
        fs::write(&shim, "#!/bin/sh\n").unwrap();
        fs::set_permissions(&shim, fs::Permissions::from_mode(0o755)).unwrap();
    }
    dir
}

/// With no compiler named, the steps' `PATH` is probed for one (#1706). This
/// drives `run_with` — where `run()` delegates and the probe is wired — with
/// nothing inherited, so `ccache gcc` can only come from that `on_path`
/// probe: a probe that finds nothing leaves both compilers
/// unset. The control — the same run over an empty catalog `PATH` — must
/// resolve nothing. Between them the two halves pin the probe to the catalog
/// `PATH` rather than luggage's own on any host: with a host `gcc` a probe of
/// luggage's `PATH` fails the control, and without one it fails the positive
/// case. The injected `apply_compiler_launcher` tests above cannot see this
/// wiring.
#[cfg(unix)]
#[test]
fn launcher_falls_back_to_a_compiler_on_the_catalog_path() {
    let run_over = |dir: &tempfile::TempDir| {
        let mut f = Fixture::python();
        f.launcher = Some("ccache");
        f.inherited = Some(|_| None);
        let env = BTreeMap::from([("PATH".to_owned(), dir.path().display().to_string())]);
        f.run_full(&python_steps(), 1, &[], None, &BTreeMap::new(), &env).unwrap();
        let calls = f.runner.streaming_calls();
        assert_eq!(calls.len(), 3);
        calls
    };

    for call in run_over(&path_dir_with(&["gcc", "g++"])) {
        assert_eq!(call.env.get("CC").map(String::as_str), Some("ccache gcc"), "{}", call.program);
        assert_eq!(call.env.get("CXX").map(String::as_str), Some("ccache g++"), "{}", call.program);
        assert!(call.env_remove.is_empty(), "{}: compilers resolved", call.program);
    }
    for call in run_over(&path_dir_with(&[])) {
        assert_eq!(call.env.get("CC"), None, "{}: only the catalog PATH is probed", call.program);
        assert_eq!(call.env.get("CXX"), None, "{}: only the catalog PATH is probed", call.program);
    }
}

/// The production [`run`] reads luggage's own environment for an unnamed
/// compiler (#1706): an inherited `CC`/`CXX` reaches the steps wrapped.
///
/// The compilers are inherited by construction — the test re-execs its own
/// binary with them set on that `Command` (no `std::env::set_var`), and the
/// checks run in that child through [`run`], not [`run_with`]. The catalog
/// `PATH` is an empty directory, so the probe finds nothing: dropping the
/// inherited reader from `run()` leaves both compilers unset and fails here.
#[cfg(unix)]
#[test]
fn launcher_wraps_a_compiler_inherited_by_the_production_run() {
    const MARKER: &str = "LUGGAGE_INHERITED_CC_MARKER";
    const SENTINEL: &str = "inherited-compiler checks ran";
    const CC: &str = "clang-luggage-1706";
    const CXX: &str = "clang++-luggage-1706";

    if std::env::var_os(MARKER).is_none() {
        reexec_self(
            module_path!(),
            "launcher_wraps_a_compiler_inherited_by_the_production_run",
            &[(MARKER, "1"), ("CC", CC), ("CXX", CXX)],
            SENTINEL,
        );
        return;
    }
    assert_eq!(std::env::var("CC").as_deref(), Ok(CC), "the child must inherit CC");

    let empty = path_dir_with(&[]);
    let mut f = Fixture::python();
    f.launcher = Some("ccache");
    assert!(f.inherited.is_none(), "must drive the production run(), not run_with");
    let env = BTreeMap::from([("PATH".to_owned(), empty.path().display().to_string())]);
    f.run_full(&python_steps(), 1, &[], None, &BTreeMap::new(), &env).unwrap();

    let calls = f.runner.streaming_calls();
    assert_eq!(calls.len(), 3);
    for call in calls {
        assert_eq!(call.env.get("CC"), Some(&format!("ccache {CC}")), "{}", call.program);
        assert_eq!(call.env.get("CXX"), Some(&format!("ccache {CXX}")), "{}", call.program);
    }
    println!("{SENTINEL}");
}

/// The log note survives a compiler left unset (indexing `env["CXX"]` used
/// to panic on a C-only image) and names exactly what each step receives.
#[test]
fn launcher_note_shows_an_unset_compiler() {
    let mut env = BTreeMap::new();
    apply_compiler_launcher(&mut env, "ccache", |_: &str| None, path_with(&["gcc"]));
    assert_eq!(
        launcher_note("ccache", &env, &[]),
        "compiler launcher: ccache (CC=`ccache gcc`, CXX=`unset`)"
    );
    assert_eq!(
        launcher_note("ccache", &BTreeMap::new(), &[]),
        "compiler launcher: ccache (CC=`unset`, CXX=`unset`)",
    );
    // A stripped inherited bare launcher is named, not shown as plain unset.
    assert_eq!(
        launcher_note("ccache", &env, &["CXX".to_owned()]),
        "compiler launcher: ccache (CC=`ccache gcc`, CXX=`unset (inherited bare `ccache` removed)`)",
    );
}

/// A compiler already routed through the launcher is kept verbatim, never
/// `ccache ccache gcc` — whether it came from the catalog or the env, and
/// whether the launcher was named bare or by path. A program that merely
/// shares a prefix with the launcher is still wrapped.
#[test]
fn launcher_does_not_wrap_an_already_launched_compiler() {
    let inherited = |var: &str| match var {
        "CC" => Some("ccache gcc".to_owned()),
        "CXX" => Some("/opt/evidence-ccache/ccache g++".to_owned()),
        _ => None,
    };
    for launcher in ["ccache", "/opt/evidence-ccache/ccache"] {
        let mut env = BTreeMap::new();
        apply_compiler_launcher(&mut env, launcher, inherited, path_with(ALL));
        assert_eq!(env["CC"], "ccache gcc", "{launcher}");
        assert_eq!(env["CXX"], "/opt/evidence-ccache/ccache g++", "{launcher}");

        let mut env = BTreeMap::from([("CC".to_owned(), "ccache clang".to_owned())]);
        apply_compiler_launcher(&mut env, launcher, |_: &str| None, path_with(&[]));
        assert_eq!(env["CC"], "ccache clang", "catalog value, {launcher}");
    }

    let mut env = BTreeMap::from([("CC".to_owned(), "ccache-wrapper gcc".to_owned())]);
    apply_compiler_launcher(&mut env, "ccache", |_: &str| None, path_with(&[]));
    assert_eq!(env["CC"], "ccache ccache-wrapper gcc", "a prefix match is not the launcher");
}

/// An inherited bare launcher with no compiler behind it cannot be dropped
/// from `env` — the steps inherit it regardless — so it is returned for
/// spawn-time removal (#1678). Only that case: a compiler found, a real
/// inherited compiler, or a catalog-only bare launcher removes nothing.
#[test]
fn launcher_returns_an_unreplaced_inherited_bare_launcher_for_removal() {
    let bare = |var: &str| matches!(var, "CC" | "CXX").then(|| "ccache".to_owned());

    // No compiler anywhere: both inherited bare launchers are removed.
    let mut env = BTreeMap::new();
    let remove = apply_compiler_launcher(&mut env, "ccache", bare, path_with(&[]));
    assert_eq!(remove, ["CC", "CXX"]);
    assert!(env.is_empty(), "{env:?}");

    // A catalog bare launcher on top: it is dropped from `env` AND the
    // inherited one is still removed, so neither reaches a step.
    let mut env = BTreeMap::from([("CC".to_owned(), "ccache".to_owned())]);
    let remove = apply_compiler_launcher(&mut env, "ccache", bare, path_with(&[]));
    assert_eq!(remove, ["CC", "CXX"]);
    assert!(env.is_empty(), "{env:?}");

    // A catalog compiler replaces the inherited bare `CC` (env wins at
    // spawn), so only the unresolved `CXX` is stripped.
    let mut env = BTreeMap::from([("CC".to_owned(), "gcc-13".to_owned())]);
    let remove = apply_compiler_launcher(&mut env, "ccache", bare, path_with(&[]));
    assert_eq!(remove, ["CXX"]);
    assert_eq!(env["CC"], "ccache gcc-13");

    // By path, and only for the variable left unresolved.
    let by_path = |var: &str| (var == "CXX").then(|| "/opt/x/ccache".to_owned());
    let mut env = BTreeMap::new();
    let remove = apply_compiler_launcher(&mut env, "ccache", by_path, path_with(&["gcc"]));
    assert_eq!(remove, ["CXX"]);
    assert_eq!(env.get("CC").map(String::as_str), Some("ccache gcc"));

    // A compiler found: the step env overrides the inherited value, so
    // nothing is removed.
    let mut env = BTreeMap::new();
    let remove = apply_compiler_launcher(&mut env, "ccache", bare, path_with(ALL));
    assert!(remove.is_empty(), "{remove:?}");
    assert_eq!(env["CC"], "ccache gcc");
    assert_eq!(env["CXX"], "ccache g++");

    // An inherited real compiler is never removed, even with no probe hit.
    let real = |var: &str| (var == "CC").then(|| "clang".to_owned());
    let mut env = BTreeMap::new();
    let remove = apply_compiler_launcher(&mut env, "ccache", real, path_with(&[]));
    assert!(remove.is_empty(), "{remove:?}");
    assert_eq!(env["CC"], "ccache clang");

    // An inherited `ccache gcc` is a compiler, not a bare launcher.
    let launched = |var: &str| (var == "CC").then(|| "ccache gcc".to_owned());
    let mut env = BTreeMap::new();
    let remove = apply_compiler_launcher(&mut env, "ccache", launched, path_with(&[]));
    assert!(remove.is_empty(), "{remove:?}");
}

/// End to end through `run()` (#1678): an inherited bare `CC`/`CXX` with no
/// compiler on the steps' `PATH` reaches every step as an `env_remove`, not
/// as an `env` entry. The control — same inherited values, a compiler on
/// `PATH` — removes nothing, so the assertion cannot pass on a list that is
/// always empty or always full.
#[test]
fn run_strips_an_unreplaced_inherited_bare_launcher_from_every_step() {
    fn bare(var: &str) -> Option<String> {
        matches!(var, "CC" | "CXX").then(|| "ccache".to_owned())
    }
    // The catalog's `PATH` is what `step_on_path` searches, so pointing it
    // at a dir with or without a `gcc` decides the probe deterministically.
    let path_dir = tempdir().unwrap();
    let path = path_dir.path().display().to_string();
    let env = BTreeMap::from([("PATH".to_owned(), path)]);

    // The launcher note must name what was stripped (read back from the
    // per-feature log, which is what an operator sees).
    let log_dir = tempdir().unwrap();
    let open_log = || {
        crate::installer::logging::FeatureLogger::open(log_dir.path(), "python", "3.13.1").unwrap()
    };
    let removed = "unset (inherited bare `ccache` removed)";

    let mut f = Fixture::python();
    f.launcher = Some("ccache");
    f.inherited = Some(bare);
    f.log = Some(open_log());
    f.run_full(&python_steps(), 1, &[], None, &BTreeMap::new(), &env).unwrap();
    let log = fs::read_to_string(f.log.as_ref().unwrap().path()).unwrap();
    assert!(log.contains(&format!("CC=`{removed}`, CXX=`{removed}`")), "{log}");
    let calls = f.runner.streaming_calls();
    assert_eq!(calls.len(), 3);
    for call in &calls {
        assert_eq!(call.env_remove, ["CC", "CXX"], "{}", call.program);
        assert!(!call.env.contains_key("CC") && !call.env.contains_key("CXX"), "{:?}", call.env);
    }

    // Control: a `gcc` on the steps' PATH replaces the inherited `CC`.
    let gcc = path_dir.path().join("gcc");
    fs::write(&gcc, b"#!/bin/sh\n").unwrap();
    fs::set_permissions(&gcc, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
    let mut f = Fixture::python();
    f.launcher = Some("ccache");
    f.inherited = Some(bare);
    f.log = Some(open_log());
    f.run_full(&python_steps(), 1, &[], None, &BTreeMap::new(), &env).unwrap();
    let log = fs::read_to_string(f.log.as_ref().unwrap().path()).unwrap();
    assert!(log.contains(&format!("CC=`ccache gcc`, CXX=`{removed}`")), "{log}");
    let calls = f.runner.streaming_calls();
    assert_eq!(calls.len(), 3, "the control must actually run every step");
    for call in calls {
        assert_eq!(call.env_remove, ["CXX"], "only the unresolved CXX: {}", call.program);
        assert_eq!(call.env.get("CC").map(String::as_str), Some("ccache gcc"));
    }
}

/// A `CC`/`CXX` that is only the launcher names no compiler (#1648). It is
/// neither kept verbatim (`ccache`, a launcher with nothing to launch) nor
/// doubled (`ccache ccache`): it is skipped like an empty value, so the next
/// source — inherited, then the PATH probe — supplies the compiler.
#[test]
fn launcher_ignores_a_bare_launcher_compiler() {
    // Catalog bare launcher, bare or by path → the probe.
    for bare in ["ccache", "/opt/x/ccache", "  ccache  "] {
        let mut env = BTreeMap::from([("CC".to_owned(), bare.to_owned())]);
        apply_compiler_launcher(&mut env, "ccache", |_: &str| None, path_with(ALL));
        assert_eq!(env["CC"], "ccache gcc", "catalog CC={bare:?}");
    }

    // CXX takes the same path, independently of CC.
    let mut env = BTreeMap::from([("CXX".to_owned(), "ccache".to_owned())]);
    apply_compiler_launcher(&mut env, "ccache", |_: &str| None, path_with(&["g++"]));
    assert_eq!(env.get("CXX").map(String::as_str), Some("ccache g++"));
    assert!(!env.contains_key("CC"), "{env:?}");

    // Inherited bare launcher, launcher named by path → the probe.
    let mut env = BTreeMap::new();
    let inherited = |var: &str| (var == "CC").then(|| "ccache".to_owned());
    apply_compiler_launcher(&mut env, "/opt/x/ccache", inherited, path_with(ALL));
    assert_eq!(env["CC"], "/opt/x/ccache gcc");

    // Catalog bare launcher falls to the inherited compiler before the probe.
    let mut env = BTreeMap::from([("CC".to_owned(), "ccache".to_owned())]);
    let inherited = |var: &str| (var == "CC").then(|| "clang".to_owned());
    apply_compiler_launcher(&mut env, "ccache", inherited, path_with(ALL));
    assert_eq!(env["CC"], "ccache clang");

    // Nothing behind it: CC is left unset, as with no compiler at all — not
    // the bare launcher verbatim and not `ccache ccache`. Nothing inherited,
    // so nothing to remove either.
    let mut env = BTreeMap::from([("CC".to_owned(), "ccache".to_owned())]);
    let remove = apply_compiler_launcher(&mut env, "ccache", |_: &str| None, path_with(&[]));
    assert!(env.is_empty(), "{env:?}");
    assert!(remove.is_empty(), "{remove:?}");

    // The predicates directly: the filter above keeps a bare launcher from
    // ever reaching `already_launched`, so pin that it would not count anyway.
    for launcher in ["ccache", "/opt/x/ccache"] {
        assert!(!already_launched("ccache", launcher), "{launcher}");
        assert!(bare_launcher("/opt/x/ccache", launcher), "{launcher}");
        assert!(!bare_launcher("ccache gcc", launcher), "{launcher}");
        assert!(!bare_launcher("gcc", launcher), "{launcher}");
    }
}

#[test]
fn launcher_env_unset_is_off() {
    assert_eq!(parse_compiler_launcher(None).unwrap(), None);
}

#[test]
fn launcher_env_names_the_program() {
    assert_eq!(parse_compiler_launcher(Some("ccache")).unwrap().as_deref(), Some("ccache"));
    assert_eq!(
        parse_compiler_launcher(Some("/usr/bin/sccache")).unwrap().as_deref(),
        Some("/usr/bin/sccache"),
    );
    for ok in [".ccache", "ccache-4.10", "/opt/evidence-ccache/ccache"] {
        assert_eq!(parse_compiler_launcher(Some(ok)).unwrap().as_deref(), Some(ok));
    }
}

/// Empty, multi-word, shell-metacharacter, and directory values are refused
/// by name rather than silently treated as "off" (a silent two-hour cold
/// build), word-split by `make`, run as shell code by `configure` as root, or
/// handed to `make` as a "launcher" that is really a directory or a path that
/// resolves differently in every sub-make.
#[test]
fn launcher_env_rejects_empty_and_whitespace() {
    for bad in [
        "",
        " ",
        "ccache --foo",
        "ccache\t",
        "ccache;id",
        "$(id)",
        "`id`",
        "cc&&id",
        "-x",
        "--foo",
        // Directories, not programs.
        "/",
        ".",
        "..",
        "bin/",
        "/usr/..",
        "/usr/bin/.",
        "//",
        // Relative paths: each step and sub-make resolves them from a
        // different cwd.
        "./ccache",
        "../bin/ccache",
        "bin/ccache",
    ] {
        match parse_compiler_launcher(Some(bad)).unwrap_err() {
            LuggageError::Catalog(msg) => {
                assert!(msg.contains(COMPILER_LAUNCHER_ENV), "{bad:?}: {msg}");
            }
            other => panic!("{bad:?}: expected Catalog, got {other:?}"),
        }
    }
}
