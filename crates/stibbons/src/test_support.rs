//! Crate-wide test helpers.
//!
//! Home of the **single** process-CWD guard. Several code paths under test read
//! *relative* paths ([`crate::render::plan_render`] classifies generated files
//! by relative path; [`crate::commands::shared::detect_containers_dir`] probes
//! `containers/Dockerfile` and friends), so their tests must point the process
//! CWD at a temp dir.
//!
//! All `src/` unit tests compile into one test binary that cargo runs
//! multi-threaded, and the CWD is process-global. Two independently-locked CWD
//! test surfaces would race intermittently — so every such test serializes on
//! the one [`with_cwd`] here rather than on a per-module mutex.

use std::path::{Path, PathBuf};
use std::sync::Mutex;

/// Serializes tests that mutate the process-global current directory.
static CWD_LOCK: Mutex<()> = Mutex::new(());

/// Restores the process CWD to its captured value when dropped.
struct RestoreCwd(PathBuf);

impl Drop for RestoreCwd {
    fn drop(&mut self) {
        let _ = std::env::set_current_dir(&self.0);
    }
}

/// Runs `f` with the process CWD set to `dir`, restoring the previous CWD (and
/// releasing the lock) even if `f` panics.
///
/// The lock is recovered from poisoning: a panic inside one `f` leaves the CWD
/// restored by [`RestoreCwd`], so the guarded state is still sound for the next
/// caller and poisoning would only cascade one test failure into many.
pub fn with_cwd<T>(dir: &Path, f: impl FnOnce() -> T) -> T {
    let _guard = CWD_LOCK.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    let _restore = RestoreCwd(std::env::current_dir().unwrap());
    std::env::set_current_dir(dir).unwrap();
    f()
}

/// Sole argument that turns a [`write_exec_stub`] script into a no-op, so its
/// readiness probe has no side effects.
///
/// An argv sentinel, not an env var: a stub inherits the test process's
/// environment, so an env signal left set in a developer or CI shell would
/// silently no-op every stub body. argv is never inherited.
#[cfg(unix)]
const STUB_PROBE_ARG: &str = "__stibbons_stub_probe__";

/// Writes a `/bin/sh` script at `path` running `body` (args in `$@`), sets
/// `mode`, and returns only once the script can be exec'd without `ETXTBSY`.
///
/// Every stub a test execs must come through here. While one test has its
/// stub open for writing, a parallel test's `fork()` copies that write fd, and
/// until the child execs, the stub has a writer: exec'ing it then fails with
/// "Text file busy" (Linux only — macOS lets the exec through; see the memory
/// `etxtbsy-held-fd-linux-only`). So after writing, this probes the stub with
/// [`STUB_PROBE_ARG`] as its only argument — which makes it exit before
/// `body` — retrying on `ExecutableFileBusy`. Our own fd is already closed,
/// so once a probe execs no writer remains and none can appear: the test's
/// own execs cannot hit `ETXTBSY`. Any other probe error (e.g. a deliberately
/// non-executable `mode`) ends the probe; the test then meets that error
/// itself.
#[cfg(unix)]
pub fn write_exec_stub(path: &Path, body: &str, mode: u32) {
    use std::os::unix::fs::PermissionsExt;

    // `if`, not `[ ] && exit 0`: the latter leaves `$?` at 1 when not probing,
    // so a stub with an empty body would exit 1. `$# = 1` keeps a real call
    // that passes the sentinel alongside other args running the body.
    let script = format!(
        "#!/bin/sh\nif [ \"$#\" = 1 ] && [ \"$1\" = {STUB_PROBE_ARG} ]; then exit 0; fi\n{body}\n"
    );
    std::fs::write(path, script).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode)).unwrap();
    wait_exec_ready(path);
}

/// Probes `path` (with [`STUB_PROBE_ARG`]) until it execs, retrying on
/// `ExecutableFileBusy`; any other spawn error ends the probe. Panics if the
/// stub stays busy for 5s.
#[cfg(unix)]
fn wait_exec_ready(path: &Path) {
    use std::io::ErrorKind;
    use std::process::{Command, Stdio};
    use std::time::Duration;

    for _ in 0..500 {
        let spawned = Command::new(path)
            .arg(STUB_PROBE_ARG)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn();
        match spawned {
            Ok(mut child) => {
                child.wait().unwrap();
                return;
            }
            Err(e) if e.kind() == ErrorKind::ExecutableFileBusy => {
                std::thread::sleep(Duration::from_millis(10));
            }
            Err(_) => return,
        }
    }
    panic!("stub {} stayed busy (ETXTBSY) for 5s", path.display());
}

#[cfg(all(test, unix))]
mod tests {
    use std::process::Command;
    use std::time::{Duration, Instant};

    use super::*;

    #[test]
    fn the_probe_skips_the_body_but_a_real_run_executes_it() {
        let dir = tempfile::tempdir().unwrap();
        let (stub, mark) = (dir.path().join("stub"), dir.path().join("ran"));
        write_exec_stub(&stub, &format!("echo x >> '{}'", mark.display()), 0o755);
        assert!(!mark.exists(), "the readiness probe ran the body");
        let st = Command::new(&stub).status().unwrap();
        assert!(st.success(), "{st:?}");
        assert_eq!(std::fs::read_to_string(&mark).unwrap(), "x\n", "body must run exactly once");
    }

    /// Regression for #1909: the probe signal used to be the env var
    /// `STIBBONS_STUB_PROBE`, which a stub inherits — so a value left set in
    /// the shell no-op'd every stub body. Neither that env var nor the sentinel
    /// mixed in with other args (in either position) may skip the body.
    #[test]
    fn only_the_bare_probe_arg_skips_the_body() {
        let dir = tempfile::tempdir().unwrap();
        let (stub, mark) = (dir.path().join("stub"), dir.path().join("ran"));
        write_exec_stub(&stub, &format!("echo \"$#\" >> '{}'", mark.display()), 0o755);
        let run = |args: &[&str]| {
            let st = Command::new(&stub).args(args).env("STIBBONS_STUB_PROBE", "1").status();
            assert!(st.unwrap().success());
        };
        run(&[]);
        run(&[STUB_PROBE_ARG, "x"]);
        run(&["x", STUB_PROBE_ARG]);
        let expected = "0\n2\n2\n";
        assert_eq!(std::fs::read_to_string(&mark).unwrap(), expected, "a body was skipped");
        run(&[STUB_PROBE_ARG]);
        assert_eq!(std::fs::read_to_string(&mark).unwrap(), expected, "the probe ran the body");
    }

    #[test]
    fn an_empty_body_exits_zero() {
        let dir = tempfile::tempdir().unwrap();
        let stub = dir.path().join("stub");
        write_exec_stub(&stub, "", 0o755);
        assert_eq!(Command::new(&stub).status().unwrap().code(), Some(0));
    }

    #[test]
    fn a_non_executable_stub_returns_without_waiting() {
        let dir = tempfile::tempdir().unwrap();
        let stub = dir.path().join("stub");
        let t = Instant::now();
        write_exec_stub(&stub, "true", 0o644);
        assert!(t.elapsed() < Duration::from_secs(1), "retried a non-ETXTBSY error");
        let e = Command::new(&stub).status().unwrap_err();
        assert_eq!(e.kind(), std::io::ErrorKind::PermissionDenied, "{e}");
    }

    /// A held write fd forces ETXTBSY only on Linux (macOS lets the exec
    /// through), so this is the one deterministic check of the retry loop.
    #[cfg(target_os = "linux")]
    #[test]
    fn a_held_write_fd_is_waited_out() {
        let dir = tempfile::tempdir().unwrap();
        let stub = dir.path().join("stub");
        write_exec_stub(&stub, "true", 0o755);
        let held = std::fs::OpenOptions::new().append(true).open(&stub).unwrap();
        let e = Command::new(&stub).status().unwrap_err();
        assert_eq!(e.kind(), std::io::ErrorKind::ExecutableFileBusy, "control: {e}");
        let release = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(200));
            drop(held);
        });
        let t = Instant::now();
        wait_exec_ready(&stub);
        assert!(t.elapsed() >= Duration::from_millis(150), "returned while still busy");
        release.join().unwrap();
        assert!(Command::new(&stub).status().unwrap().success());
    }
}
