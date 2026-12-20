//! Host REST access behind a stubbable trait.
//!
//! [`HostApi`] is the only thing the GitHub/GitLab planners talk to, so unit
//! tests drive them with an in-memory fake. The production [`CliApi`] shells
//! out to `gh api` / `glab api`, which already hold the user's credentials and
//! resolve the current repository (`{owner}/{repo}` for gh, `:id` for glab).

use std::fmt::{self, Write as _};
use std::process::Command;
use std::time::Duration;

use serde_json::Value;

use crate::labels::exec::{self, DEFAULT_CLI_TIMEOUT, ExecError};

/// A failed host call.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ApiError {
    /// The HTTP status, when the CLI reported one.
    pub status: Option<u16>,
    /// Whether the same call could succeed if sent again: a rate limit, a
    /// server error, a timeout. Set where the error is made, because a missing
    /// status alone cannot tell a timeout from an auth failure.
    pub transient: bool,
    /// What failed, ready to print.
    pub message: String,
}

impl ApiError {
    /// An HTTP error status: transient when the host says to try again — a
    /// request timeout (408), too early (425), a rate limit (429) or a 5xx.
    #[must_use]
    pub fn http(status: u16, message: impl Into<String>) -> Self {
        Self {
            status: Some(status),
            transient: matches!(status, 408 | 425 | 429) || status >= 500,
            message: message.into(),
        }
    }

    /// A status-less failure that a retry would not get past (a missing CLI,
    /// an auth error, unreadable output).
    #[must_use]
    pub fn permanent(message: impl Into<String>) -> Self {
        Self { status: None, transient: false, message: message.into() }
    }

    /// A status-less failure that a retry may get past (a timeout, a
    /// transient spawn error, a network failure).
    #[must_use]
    pub fn transient(message: impl Into<String>) -> Self {
        Self { status: None, transient: true, message: message.into() }
    }
}

impl fmt::Display for ApiError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for ApiError {}

/// Read/write access to the host's REST API.
pub trait HostApi {
    /// The CLI name (`gh` / `glab`), for messages.
    fn program(&self) -> &str;

    /// `GET path`. `Ok(None)` on HTTP 404.
    ///
    /// # Errors
    ///
    /// Any other failure (missing CLI, auth, non-404 HTTP error, bad JSON).
    fn get(&self, path: &str) -> Result<Option<Value>, ApiError>;

    /// `method path` with an optional JSON body. A success whose body is not
    /// JSON is `Ok(Value::Null)`: the write landed, only its echo is unreadable.
    ///
    /// # Errors
    ///
    /// Any failure, including HTTP 404.
    fn send(&self, method: &str, path: &str, body: Option<&Value>) -> Result<Value, ApiError>;
}

/// [`HostApi`] over `gh api` or `glab api`.
#[derive(Debug, Clone)]
pub struct CliApi {
    program: &'static str,
    /// Wall-clock limit per call; a field (not the constant inline) so tests
    /// can exercise the timeout branch without waiting out the default.
    timeout: Duration,
}

impl CliApi {
    /// `gh api`.
    #[must_use]
    pub const fn github() -> Self {
        Self { program: "gh", timeout: DEFAULT_CLI_TIMEOUT }
    }

    /// `glab api`.
    #[must_use]
    pub const fn gitlab() -> Self {
        Self { program: "glab", timeout: DEFAULT_CLI_TIMEOUT }
    }

    /// Run the call; `Ok` is the stdout of a successful (2xx) exit.
    fn call(&self, method: &str, path: &str, body: Option<&Value>) -> Result<Vec<u8>, ApiError> {
        let mut cmd = Command::new(self.program);
        cmd.args(["api", "-X", method, path]);
        let input = body.map(|b| b.to_string().into_bytes());
        if input.is_some() {
            cmd.args(["-H", "Content-Type: application/json", "--input", "-"]);
        }
        let output = exec::run_with_input(cmd, input, self.timeout).map_err(|e| match e {
            ExecError::Spawn(io) => spawn_error(self.program, &io),
            ExecError::Timeout(d) => ApiError::transient(format!(
                "`{} api -X {method} {path}` timed out after {}s",
                self.program,
                d.as_secs()
            )),
        })?;
        if !output.status.success() {
            let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
            let status = http_status(&stderr);
            let mut message = format!("`{} api -X {method} {path}` failed: {stderr}", self.program);
            if status == Some(401) || stderr.contains("auth login") {
                let _ = write!(message, " (check `{} auth status`)", self.program);
            }
            // No status: the request never got an HTTP answer. A network
            // failure (reset, refused, DNS, TLS timeout) may clear on a retry;
            // anything else is the CLI failing on its own (not logged in, bad
            // flags) and fails the same way again.
            return Err(match status {
                Some(s) => ApiError::http(s, &message),
                None if network_failure(&stderr) => ApiError::transient(&message),
                None => ApiError::permanent(&message),
            });
        }
        Ok(output.stdout)
    }

    /// Parse a successful call's stdout; blank output is `Null`.
    fn parse(&self, path: &str, stdout: &[u8]) -> Result<Value, ApiError> {
        if stdout.iter().all(u8::is_ascii_whitespace) {
            return Ok(Value::Null);
        }
        serde_json::from_slice(stdout).map_err(|e| {
            ApiError::permanent(format!("`{} api {path}` returned invalid JSON: {e}", self.program))
        })
    }
}

impl HostApi for CliApi {
    fn program(&self) -> &str {
        self.program
    }

    fn get(&self, path: &str) -> Result<Option<Value>, ApiError> {
        match self.call("GET", path, None) {
            Ok(out) => self.parse(path, &out).map(Some),
            Err(e) if e.status == Some(404) => Ok(None),
            Err(e) => Err(e),
        }
    }

    fn send(&self, method: &str, path: &str, body: Option<&Value>) -> Result<Value, ApiError> {
        let out = self.call(method, path, body)?;
        // The host accepted the write; an unreadable echo does not undo it.
        Ok(self.parse(path, &out).unwrap_or(Value::Null))
    }
}

/// A failure to start `program`. A missing, non-executable or malformed
/// program fails the same way on every attempt; anything else (out of
/// processes, file descriptors, a busy executable) may clear. The default is
/// transient because EMFILE/ENFILE have no stable `ErrorKind` to match.
fn spawn_error(program: &str, io: &std::io::Error) -> ApiError {
    use std::io::ErrorKind as K;
    match io.kind() {
        K::NotFound => {
            ApiError::permanent(format!("`{program}` not found on PATH — install it, or pass --ci"))
        }
        K::PermissionDenied
        | K::InvalidInput
        | K::ArgumentListTooLong
        | K::NotADirectory
        | K::Unsupported => ApiError::permanent(format!("failed to run `{program}`: {io}")),
        _ => ApiError::transient(format!("failed to run `{program}`: {io}")),
    }
}

/// Stable phrases from Go's `net`/`tls`/`http` packages (both CLIs are Go) and
/// gh's own connection wrapper, for a request that never got an HTTP answer.
const NETWORK_FAILURES: &[&str] = &[
    "error connecting to",
    "connection reset",
    "connection refused",
    "i/o timeout",
    "tls handshake timeout",
    "no such host",
    "temporary failure in name resolution",
    "network is unreachable",
    "unexpected eof",
    "broken pipe",
];

/// True when a status-less `gh`/`glab` failure reads as a network failure —
/// a reset, a refused connection, a DNS or TLS timeout — rather than the CLI
/// failing on its own. A false positive costs one extra attempt.
fn network_failure(stderr: &str) -> bool {
    let stderr = stderr.to_ascii_lowercase();
    NETWORK_FAILURES.iter().any(|p| stderr.contains(p))
}

/// The HTTP status in a `gh`/`glab` error, e.g. `gh: Not Found (HTTP 404)` or
/// `glab: 404 Not Found`.
#[must_use]
pub fn http_status(stderr: &str) -> Option<u16> {
    let three_digits = |s: &str| -> Option<u16> {
        let digits: String = s.chars().take_while(char::is_ascii_digit).collect();
        (digits.len() == 3).then(|| digits.parse().ok()).flatten()
    };
    if let Some(code) = stderr.find("HTTP ").and_then(|i| three_digits(&stderr[i + 5..])) {
        return Some(code);
    }
    // glab's form puts the status first: `glab: 404 Not Found`. Only that
    // position counts — a number elsewhere (a project id, a path) is not a status.
    stderr
        .lines()
        .filter_map(|line| line.split_once(": ").map(|(_, rest)| rest))
        .filter_map(|rest| three_digits(rest).filter(|_| rest.as_bytes().get(3) == Some(&b' ')))
        .find(|c| (400..600).contains(c))
}

/// A `CliApi` over a shell script that runs `body` (args in `$@`). The
/// script lives in the returned directory, so it can keep files beside itself
/// (`$(dirname "$0")`).
#[cfg(all(test, unix))]
pub fn stub_cli(body: &str) -> (tempfile::TempDir, CliApi) {
    cli_tests::stub_with_mode(body, 0o755)
}

#[cfg(all(test, unix))]
mod cli_tests {
    use serde_json::json;

    use super::*;

    fn stub(body: &str) -> (tempfile::TempDir, CliApi) {
        stub_cli(body)
    }

    pub(super) fn stub_with_mode(body: &str, mode: u32) -> (tempfile::TempDir, CliApi) {
        let dir = tempfile::TempDir::new().unwrap();
        let path = dir.path().join("fakecli");
        crate::test_support::write_exec_stub(&path, body, mode);
        let program: &'static str = Box::leak(path.to_string_lossy().into_owned().into_boxed_str());
        (dir, CliApi { program, timeout: DEFAULT_CLI_TIMEOUT })
    }

    #[test]
    fn get_maps_404_to_none_and_parses_json() {
        let (_d, api) = stub(
            r#"case "$4" in ok) echo '{"a":1}';; *) echo 'x: 404 Not Found' >&2; exit 1;; esac"#,
        );
        assert_eq!(api.get("ok").unwrap(), Some(json!({"a": 1})));
        assert_eq!(api.get("missing").unwrap(), None);
    }

    #[test]
    fn a_403_keeps_its_status_and_is_not_none() {
        let (_d, api) = stub("echo 'gh: Forbidden (HTTP 403)' >&2; exit 1");
        let e = api.get("x").unwrap_err();
        assert_eq!(e.status, Some(403));
        assert!(!e.transient, "a 403 fails the same way again");
        assert!(e.message.contains("Forbidden"), "{e}");
    }

    #[test]
    fn a_server_error_or_rate_limit_is_transient() {
        for (stderr, code) in [
            ("gh: Bad Gateway (HTTP 502)", 502),
            ("glab: 429 Too Many Requests", 429),
            ("gh: Request Timeout (HTTP 408)", 408),
        ] {
            let (_d, api) = stub(&format!("echo '{stderr}' >&2; exit 1"));
            let e = api.send("POST", "x", None).unwrap_err();
            assert_eq!(e.status, Some(code));
            assert!(e.transient, "{e}");
        }
    }

    #[test]
    fn a_status_less_network_failure_is_transient() {
        for stderr in [
            "error connecting to api.github.com",
            "Post \"https://gitlab.com/api/v4/x\": read tcp 10.0.0.2:5->1.2.3.4:443: read: connection reset by peer",
        ] {
            let (_d, api) = stub(&format!("printf '%s\\n' '{stderr}' >&2; exit 1"));
            let e = api.send("POST", "x", None).unwrap_err();
            assert_eq!(e.status, None, "{e}");
            assert!(e.transient, "a network failure may clear on a retry: {e}");
            assert!(e.message.contains(stderr), "{e}");
        }
    }

    #[test]
    fn unauthenticated_cli_points_at_auth_status() {
        let (_d, api) = stub("echo 'please run:  gh auth login' >&2; exit 4");
        let e = api.get("x").unwrap_err();
        assert!(e.message.contains("auth status"), "{e}");
        // Status-less, yet permanent: a retry would hit the same login wall.
        assert_eq!(e.status, None);
        assert!(!e.transient, "{e}");
        let (_d, api) = stub("echo 'glab: 401 Unauthorized' >&2; exit 1");
        let e = api.get("x").unwrap_err();
        assert_eq!(e.status, Some(401));
        assert!(!e.transient, "{e}");
        assert!(e.message.contains("auth status"), "{e}");
    }

    #[test]
    fn missing_binary_is_a_clear_error() {
        let api = CliApi { program: "stibbons-no-such-cli-xyz", timeout: DEFAULT_CLI_TIMEOUT };
        let e = api.get("x").unwrap_err();
        assert!(e.message.contains("not found on PATH"), "{e}");
        assert_eq!(e.status, None);
        assert!(!e.transient, "{e}");
    }

    #[test]
    fn send_keeps_a_404_as_an_error() {
        // Only `get` maps 404 to `None`; `send` must surface it with its status.
        let (_d, api) = stub("echo 'gh: Not Found (HTTP 404)' >&2; exit 1");
        let e = api.send("GET", "x", None).unwrap_err();
        assert_eq!(e.status, Some(404));
        assert!(e.message.contains("api -X GET x` failed"), "{e}");
    }

    #[test]
    fn non_executable_cli_is_a_failed_to_run_error() {
        // Present on disk but not executable: a spawn error that is not
        // NotFound, so it must not claim the CLI is missing from PATH.
        let (_d, api) = stub_with_mode("true", 0o644);
        let e = api.get("x").unwrap_err();
        assert!(e.message.starts_with(&format!("failed to run `{}`: ", api.program)), "{e}");
        assert!(!e.message.contains("not found on PATH"), "{e}");
        assert_eq!(e.status, None);
        assert!(!e.transient, "a permission error recurs on every attempt: {e}");
    }

    #[test]
    fn a_hung_cli_times_out_with_the_command_in_the_message() {
        // `exec` so the killed process is `sleep` itself, not a shell parent
        // whose orphaned child would hold the output pipes open.
        let (_d, mut api) = stub("exec sleep 30");
        api.timeout = Duration::from_secs(1);
        let e = api.send("GET", "x", None).unwrap_err();
        assert_eq!(e.message, format!("`{} api -X GET x` timed out after 1s", api.program));
        assert_eq!(e.status, None);
        assert!(e.transient, "a timeout may clear on a retry: {e}");
    }

    #[test]
    fn invalid_json_fails_a_get_but_not_a_landed_send_and_empty_output_is_null() {
        let (_d, api) = stub("echo 'not json'");
        let e = api.get("x").unwrap_err();
        assert!(e.message.contains("invalid JSON"), "{e}");
        assert!(!e.transient, "{e}");
        // The CLI exited 0: the write landed, only its echo is unreadable.
        assert_eq!(api.send("POST", "x", Some(&json!({}))).unwrap(), Value::Null);
        let (_d, api) = stub("true");
        assert_eq!(api.send("DELETE", "x", None).unwrap(), Value::Null);
    }

    #[test]
    fn send_pipes_the_body_on_stdin_with_method_and_path() {
        let (_d, api) = stub(r#"printf '{"argv":"%s","body":%s}' "$*" "$(cat)""#);
        let out = api.send("PATCH", "repos/{owner}/{repo}", Some(&json!({"k": true}))).unwrap();
        assert_eq!(out["body"], json!({"k": true}));
        let argv = out["argv"].as_str().unwrap();
        assert!(argv.starts_with("api -X PATCH repos/{owner}/{repo}"), "{argv}");
        assert!(argv.ends_with("--input -"), "{argv}");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_spawn_error_is_transient_unless_the_cli_cannot_ever_start() {
        use std::io::{Error, ErrorKind};
        for kind in [
            ErrorKind::WouldBlock,
            ErrorKind::OutOfMemory,
            ErrorKind::ExecutableFileBusy,
            ErrorKind::Other,
        ] {
            let e = spawn_error("gh", &Error::from(kind));
            assert!(e.transient, "{kind:?}: {e}");
            assert_eq!(e.status, None);
            assert!(e.message.starts_with("failed to run `gh`: "), "{e}");
        }
        for kind in [
            ErrorKind::NotFound,
            ErrorKind::PermissionDenied,
            ErrorKind::InvalidInput,
            ErrorKind::ArgumentListTooLong,
            ErrorKind::NotADirectory,
            ErrorKind::Unsupported,
        ] {
            let e = spawn_error("gh", &Error::from(kind));
            assert!(!e.transient, "{kind:?}: {e}");
            assert_eq!(e.status, None);
            if kind == ErrorKind::NotFound {
                assert!(e.message.contains("not found on PATH"), "{e}");
            } else {
                assert!(e.message.starts_with("failed to run `gh`: "), "{kind:?}: {e}");
                assert!(!e.message.contains("not found on PATH"), "{kind:?}: {e}");
            }
        }
    }

    #[test]
    fn http_errors_are_transient_only_when_the_host_says_try_again() {
        for s in [408, 425, 429, 500, 503, 599] {
            assert!(ApiError::http(s, "").transient, "{s}");
        }
        // The neighbours of each transient code stay permanent.
        for s in [400, 401, 403, 404, 407, 409, 422, 424, 426, 428, 430, 499] {
            assert!(!ApiError::http(s, "").transient, "{s}");
        }
    }

    #[test]
    fn network_failures_are_told_from_the_cli_failing_on_its_own() {
        for p in NETWORK_FAILURES {
            assert!(network_failure(&format!("gh: {}", p.to_ascii_uppercase())), "{p}");
        }
        assert!(network_failure("dial tcp: lookup gitlab.example.com: no such host"));
        assert!(network_failure("net/http: TLS handshake timeout"));
        for s in [
            "",
            "To get started with GitHub CLI, please run:  gh auth login",
            "glab: not logged in",
            "unknown flag: --bogus",
            "gh: Not Found (HTTP 404)",
        ] {
            assert!(!network_failure(s), "{s}");
        }
    }

    #[test]
    fn http_status_from_gh_and_glab_errors() {
        assert_eq!(http_status("gh: Not Found (HTTP 404)"), Some(404));
        assert_eq!(http_status("glab: 404 Not Found"), Some(404));
        assert_eq!(http_status("gh: Resource not accessible (HTTP 403)"), Some(403));
        assert_eq!(http_status("error connecting to api.github.com"), None);
        assert_eq!(http_status("took 1234 ms"), None);
        // A stray 3-digit number is not a status.
        assert_eq!(http_status("glab: could not reach project 404 times"), None);
        assert_eq!(http_status("error: project 503 not found at /api/v4/projects/412"), None);
    }
}
