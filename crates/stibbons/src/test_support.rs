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

/// Env var that turns a [`write_exec_stub`] script into a no-op, so its
/// readiness probe has no side effects.
#[cfg(unix)]
const STUB_PROBE_ENV: &str = "STIBBONS_STUB_PROBE";

/// Writes a `/bin/sh` script at `path` running `body` (args in `$@`), sets
/// `mode`, and returns only once the script can be exec'd without `ETXTBSY`.
///
/// Every stub a test execs must come through here. While one test has its
/// stub open for writing, a parallel test's `fork()` copies that write fd, and
/// until the child execs, the stub has a writer: exec'ing it then fails with
/// "Text file busy" (Linux only — macOS lets the exec through; see the memory
/// `etxtbsy-held-fd-linux-only`). So after writing, this probes the stub with
/// [`STUB_PROBE_ENV`] set — which makes it exit before `body` — retrying on
/// `ExecutableFileBusy`. Our own fd is already closed, so once a probe execs
/// no writer remains and none can appear: the test's own execs cannot hit
/// `ETXTBSY`. Any other probe error (e.g. a deliberately non-executable
/// `mode`) ends the probe; the test then meets that error itself.
#[cfg(unix)]
pub fn write_exec_stub(path: &Path, body: &str, mode: u32) {
    use std::io::ErrorKind;
    use std::os::unix::fs::PermissionsExt;
    use std::process::{Command, Stdio};
    use std::time::Duration;

    std::fs::write(path, format!("#!/bin/sh\n[ -n \"${STUB_PROBE_ENV}\" ] && exit 0\n{body}\n"))
        .unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode)).unwrap();
    for _ in 0..500 {
        let spawned = Command::new(path)
            .env(STUB_PROBE_ENV, "1")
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
