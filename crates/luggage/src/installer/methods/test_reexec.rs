//! Bounded re-exec of the running test binary (#1743).
//!
//! A few tests need a variable *inherited* by the process under test rather
//! than set with `std::env::set_var`, so they re-exec their own test binary
//! with that variable on the child `Command` and run the checks there.
//! `Command::output()` would wait for that child forever: a hang in the child
//! would hang the parent too, and CI would only fail when the job-level
//! timeout fired. [`reexec_self`] waits against a deadline instead, kills the
//! child when it passes, and fails with a message naming the timeout plus
//! whatever output the child produced.

use std::io::Read;
use std::process::{Command, ExitStatus, Stdio};
use std::sync::mpsc::{self, Receiver};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

/// How long a re-exec'd test may run before it is killed. The children run a
/// single hermetic test, so this is far above any honest run time.
pub const REEXEC_DEADLINE: Duration = Duration::from_secs(60);

/// Interval between `try_wait` polls.
const POLL: Duration = Duration::from_millis(20);

/// How long to wait for a pipe to reach EOF once the child is gone. A
/// grandchild that inherited the pipe can hold it open past the child's
/// exit; the output read so far is reported rather than waiting on it.
const DRAIN_GRACE: Duration = Duration::from_secs(5);

/// Re-exec the current test binary to run only `test`, with `envs` set on
/// the child, and assert that the child passed and printed `sentinel`.
///
/// `module` is the caller's `module_path!()`; its leading crate name is
/// dropped, because libtest names tests by their path inside the crate.
pub fn reexec_self(module: &str, test: &str, envs: &[(&str, &str)], sentinel: &str) {
    let module = module.split_once("::").map_or(module, |(_, rest)| rest);
    let name = format!("{module}::{test}");
    let mut cmd = Command::new(std::env::current_exe().unwrap());
    cmd.args(["--exact", &name, "--test-threads=1", "--nocapture"]);
    for (key, value) in envs {
        cmd.env(key, value);
    }
    let out = output_within(cmd, REEXEC_DEADLINE);
    let (stdout, stderr) =
        (String::from_utf8_lossy(&out.stdout), String::from_utf8_lossy(&out.stderr));
    assert!(out.status.success(), "child run failed ({}):\n{stdout}\n{stderr}", out.status);
    assert!(stdout.contains(sentinel), "child never ran the checks:\n{stdout}\n{stderr}");
}

/// What a child left behind: the `Command::output()` fields.
#[derive(Debug)]
pub struct ChildOutput {
    pub status: ExitStatus,
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
}

/// Run `cmd` to completion like `Command::output()`, but panic if it is still
/// running after `deadline`: the child is killed and reaped first, and the
/// message names the timeout and carries the output captured so far.
///
/// Both pipes are drained on their own threads while the child runs, so a
/// child that fills a pipe buffer keeps running instead of blocking on a
/// write and reading as a hang.
pub fn output_within(mut cmd: Command, deadline: Duration) -> ChildOutput {
    let mut child = cmd
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap_or_else(|e| panic!("spawning {cmd:?}: {e}"));
    let stdout = Drain::start(child.stdout.take().unwrap());
    let stderr = Drain::start(child.stderr.take().unwrap());

    let start = Instant::now();
    let status = loop {
        if let Some(status) = child.try_wait().expect("polling the re-exec child") {
            break status;
        }
        if start.elapsed() >= deadline {
            // A kill can only fail if the child already exited; either way
            // `wait` reaps it, so no zombie outlives the test.
            let _ = child.kill();
            let _ = child.wait();
            let (stdout, stderr) = (stdout.finish(), stderr.finish());
            panic!(
                "re-exec child timed out after {deadline:?} and was killed:\n{}\n{}",
                String::from_utf8_lossy(&stdout),
                String::from_utf8_lossy(&stderr),
            );
        }
        thread::sleep(POLL);
    };
    ChildOutput { status, stdout: stdout.finish(), stderr: stderr.finish() }
}

/// A pipe read to EOF on a background thread into a shared buffer, so the
/// bytes read so far stay reachable even if EOF never arrives.
struct Drain {
    buf: Arc<Mutex<Vec<u8>>>,
    done: Receiver<()>,
}

impl Drain {
    fn start(mut pipe: impl Read + Send + 'static) -> Self {
        let buf = Arc::new(Mutex::new(Vec::new()));
        let (tx, done) = mpsc::channel();
        let shared = Arc::clone(&buf);
        thread::spawn(move || {
            let mut chunk = [0u8; 8192];
            // Retry an interrupted read as `read_to_end` does; stopping early
            // would leave the child to block on a full pipe.
            loop {
                match pipe.read(&mut chunk) {
                    Ok(0) => break,
                    Ok(n) => shared.lock().unwrap().extend_from_slice(&chunk[..n]),
                    Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {}
                    Err(_) => break,
                }
            }
            let _ = tx.send(());
        });
        Self { buf, done }
    }

    /// The bytes read, after waiting up to [`DRAIN_GRACE`] for EOF.
    fn finish(self) -> Vec<u8> {
        let _ = self.done.recv_timeout(DRAIN_GRACE);
        std::mem::take(&mut *self.buf.lock().unwrap())
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    /// A child that outlives the deadline fails the caller promptly, with a
    /// message naming the timeout and carrying the output it had written.
    #[test]
    fn a_hung_child_fails_within_the_deadline_naming_the_timeout() {
        let mut cmd = Command::new("sh");
        // `exec` so the kill lands on `sleep` itself and nothing else holds
        // the pipes open.
        cmd.args(["-c", "echo before-the-hang; exec sleep 30"]);
        let start = Instant::now();
        // `Command` holds boxed `pre_exec` hooks, so it is not `UnwindSafe`;
        // it is moved in and never observed after the unwind.
        // Two seconds, not less: the `echo` must land before the kill even on
        // a loaded runner, and it still leaves `sleep 30` far from finishing.
        let run = std::panic::AssertUnwindSafe(|| output_within(cmd, Duration::from_secs(2)));
        let panic = std::panic::catch_unwind(run).expect_err("a hung child must fail the caller");
        let elapsed = start.elapsed();
        let message = panic.downcast_ref::<String>().expect("panic message is a String");
        assert!(message.contains("timed out after 2s"), "{message}");
        assert!(message.contains("before-the-hang"), "output captured so far: {message}");
        assert!(elapsed < Duration::from_secs(10), "must not wait for the child: {elapsed:?}");
    }

    /// A child that exits in time reports its status and both streams, and
    /// output larger than a pipe buffer does not wedge it.
    #[test]
    fn a_child_that_exits_in_time_returns_its_output() {
        let mut cmd = Command::new("sh");
        cmd.args(["-c", "head -c 200000 /dev/zero | tr '\\0' x; echo err >&2; exit 3"]);
        let out = output_within(cmd, Duration::from_secs(30));
        assert_eq!(out.status.code(), Some(3));
        assert_eq!(out.stdout.len(), 200_000);
        assert!(out.stdout.iter().all(|&b| b == b'x'));
        assert_eq!(out.stderr, b"err\n");
    }

    /// A test name that matches nothing makes libtest run zero tests and exit
    /// 0, so success alone would pass; the sentinel check is what fails it.
    #[test]
    fn reexec_self_fails_a_child_that_never_ran_the_checks() {
        let run = || reexec_self(module_path!(), "no_such_test", &[], "never printed");
        let panic = std::panic::catch_unwind(run).expect_err("a missing test must fail");
        let message = panic.downcast_ref::<String>().expect("panic message is a String");
        assert!(message.starts_with("child never ran the checks"), "{message}");
        assert!(message.contains("0 passed"), "the child ran libtest with no match: {message}");
    }
}
