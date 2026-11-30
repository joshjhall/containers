//! Host REST access behind a stubbable trait.
//!
//! [`HostApi`] is the only thing the GitHub/GitLab planners talk to, so unit
//! tests drive them with an in-memory fake. The production [`CliApi`] shells
//! out to `gh api` / `glab api`, which already hold the user's credentials and
//! resolve the current repository (`{owner}/{repo}` for gh, `:id` for glab).

use std::fmt::{self, Write as _};
use std::process::Command;

use serde_json::Value;

use crate::labels::exec::{self, DEFAULT_CLI_TIMEOUT, ExecError};

/// A failed host call.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ApiError {
    /// The HTTP status, when the CLI reported one.
    pub status: Option<u16>,
    /// What failed, ready to print.
    pub message: String,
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

    /// `method path` with an optional JSON body.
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
}

impl CliApi {
    /// `gh api`.
    #[must_use]
    pub const fn github() -> Self {
        Self { program: "gh" }
    }

    /// `glab api`.
    #[must_use]
    pub const fn gitlab() -> Self {
        Self { program: "glab" }
    }

    fn call(&self, method: &str, path: &str, body: Option<&Value>) -> Result<Value, ApiError> {
        let mut cmd = Command::new(self.program);
        cmd.args(["api", "-X", method, path]);
        let input = body.map(|b| b.to_string().into_bytes());
        if input.is_some() {
            cmd.args(["-H", "Content-Type: application/json", "--input", "-"]);
        }
        let output = exec::run_with_input(cmd, input, DEFAULT_CLI_TIMEOUT).map_err(|e| {
            let message = match e {
                ExecError::Spawn(io) if io.kind() == std::io::ErrorKind::NotFound => {
                    format!("`{}` not found on PATH — install it, or pass --ci", self.program)
                }
                ExecError::Spawn(io) => format!("failed to run `{}`: {io}", self.program),
                ExecError::Timeout(d) => format!(
                    "`{} api -X {method} {path}` timed out after {}s",
                    self.program,
                    d.as_secs()
                ),
            };
            ApiError { status: None, message }
        })?;
        if !output.status.success() {
            let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
            let status = http_status(&stderr);
            let mut message = format!("`{} api -X {method} {path}` failed: {stderr}", self.program);
            if status == Some(401) || stderr.contains("auth login") {
                let _ = write!(message, " (check `{} auth status`)", self.program);
            }
            return Err(ApiError { status, message });
        }
        if output.stdout.iter().all(u8::is_ascii_whitespace) {
            return Ok(Value::Null);
        }
        serde_json::from_slice(&output.stdout).map_err(|e| ApiError {
            status: None,
            message: format!("`{} api {path}` returned invalid JSON: {e}", self.program),
        })
    }
}

impl HostApi for CliApi {
    fn program(&self) -> &str {
        self.program
    }

    fn get(&self, path: &str) -> Result<Option<Value>, ApiError> {
        match self.call("GET", path, None) {
            Ok(v) => Ok(Some(v)),
            Err(e) if e.status == Some(404) => Ok(None),
            Err(e) => Err(e),
        }
    }

    fn send(&self, method: &str, path: &str, body: Option<&Value>) -> Result<Value, ApiError> {
        self.call(method, path, body)
    }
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

#[cfg(test)]
mod tests {
    use super::*;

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
