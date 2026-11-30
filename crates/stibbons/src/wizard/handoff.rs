//! The last step of `stibbons new`: "Continue in Claude Code".
//!
//! `stibbons new` lays down an agent-free foundation. Tailoring it to the
//! project (deployment targets, extra slices, release flow, the README and
//! CLAUDE.md stubs) needs a conversation, so this step hands the repo to
//! librarian's repo-setup skill (joshjhall/librarian#1267).
//!
//! It never fails the wizard for a missing tool. When `claude` is not on PATH,
//! the step is skipped with the manual next step. It never installs anything
//! without an explicit yes. When the librarian marketplace or `dev-core`
//! plugin is missing, it asks first, and a "no" (or no terminal to ask on)
//! prints the commands and stops without launching.
//!
//! Every process it would spawn goes through [`ClaudeCli`], so tests drive
//! [`run`] without a real `claude` binary.

use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::Command;

use inquire::Confirm;

use super::new_project::PlatformChoice;

/// The librarian marketplace's name, as `claude plugin marketplace list` shows it.
pub const LIBRARIAN_MARKETPLACE: &str = "librarian";
/// What `claude plugin marketplace add` is given to register librarian.
pub const LIBRARIAN_SOURCE: &str = "joshjhall/librarian";
/// The plugin that carries the repo-setup skill.
pub const LIBRARIAN_PLUGIN: &str = "dev-core@librarian";

/// The starting prompt the launched session opens with.
///
/// PROVISIONAL. The wording belongs to librarian#1267, which will document the
/// prompt its repo-setup skill expects. It has not yet, so this is a stand-in.
/// #1848 tracks replacing this text with that prompt, character for character,
/// once #1267 lands. The `prompt_renders_exactly` test here and the launch test in
/// `tests/new_integration.rs` pin the rendered bytes, so any change is a
/// visible test change. Placeholders: `{slices}`, `{ci}`, `{ides}`,
/// `{platform}`, `{snapshot}`.
pub const HANDOFF_PROMPT: &str = "/dev-core:repo-setup Tailor the repo baseline that \
`stibbons new` just rendered here to this project.

Wizard selections:
- Language slices: {slices}
- CI host: {ci}
- IDEs: {ides}
- Platform settings: {platform}
- Baseline snapshot: {snapshot}
";

/// The wizard's answers, as the starting prompt reports them.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Selections {
    /// Language slices (empty: core only).
    pub slices: Vec<String>,
    /// The CI host (`github` or `gitlab`).
    pub ci: String,
    /// IDEs (empty: none).
    pub ides: Vec<String>,
    /// What was done with the platform settings.
    pub platform: PlatformChoice,
    /// The containers-db commit the baseline was rendered from. It is empty when
    /// none was recorded, as after a `--templates-dir` render.
    pub snapshot: String,
}

/// Fill [`HANDOFF_PROMPT`] with `s`.
#[must_use]
#[allow(clippy::literal_string_with_formatting_args)] // placeholders, not format args
pub fn render_prompt(s: &Selections) -> String {
    let list = |v: &[String]| if v.is_empty() { "none".to_string() } else { v.join(", ") };
    let platform = match s.platform {
        PlatformChoice::Apply => "applied",
        PlatformChoice::DryRun => "not applied (dry run)",
        PlatformChoice::Skip => "not applied (skipped)",
    };
    // The snapshot is read from a file in the repo, so only a commit hash goes
    // into the prompt; anything else could carry instructions to the session.
    let is_sha = (7..=64).contains(&s.snapshot.len())
        && s.snapshot.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b));
    let snapshot = if is_sha { s.snapshot.as_str() } else { "none recorded" };
    HANDOFF_PROMPT
        .replace("{slices}", &list(&s.slices))
        .replace("{ci}", &s.ci)
        .replace("{ides}", &list(&s.ides))
        .replace("{platform}", platform)
        .replace("{snapshot}", snapshot)
}

/// What `claude` already has of librarian.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Librarian {
    /// The marketplace is registered.
    pub marketplace: bool,
    /// The plugin is installed.
    pub plugin: bool,
    /// The plugin is enabled (meaningless when it is not installed).
    pub enabled: bool,
}

/// One change to the user's Claude Code setup that needs a yes first.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Install {
    /// `claude plugin marketplace add joshjhall/librarian`.
    Marketplace,
    /// `claude plugin install dev-core@librarian`.
    Plugin,
    /// `claude plugin enable dev-core@librarian`.
    Enable,
}

impl Install {
    /// The arguments to `claude`.
    #[must_use]
    pub const fn args(self) -> &'static [&'static str] {
        match self {
            Self::Marketplace => &["plugin", "marketplace", "add", LIBRARIAN_SOURCE],
            Self::Plugin => &["plugin", "install", LIBRARIAN_PLUGIN],
            Self::Enable => &["plugin", "enable", LIBRARIAN_PLUGIN],
        }
    }

    /// The command line, as shown to the user.
    #[must_use]
    pub fn command(self) -> String {
        format!("claude {}", self.args().join(" "))
    }
}

/// What is missing from `have`, in the order it must be done.
#[must_use]
pub fn missing(have: Librarian) -> Vec<Install> {
    let mut steps = Vec::new();
    if !have.marketplace {
        steps.push(Install::Marketplace);
    }
    if !have.plugin {
        steps.push(Install::Plugin);
    } else if !have.enabled {
        steps.push(Install::Enable);
    }
    steps
}

/// Every process the handoff spawns. The seam that keeps tests off a real
/// `claude`.
pub trait ClaudeCli {
    /// Whether `claude` can be run at all.
    fn installed(&mut self) -> bool;
    /// Whether an interactive session has a terminal (stdin and stdout).
    fn terminal(&mut self) -> bool;
    /// What `claude` has of librarian.
    fn librarian(&mut self) -> Result<Librarian, Box<dyn std::error::Error>>;
    /// Make one change. Only called after the user said yes.
    fn install(&mut self, step: Install) -> Result<(), Box<dyn std::error::Error>>;
    /// Start an interactive session in `root` opening with `prompt`, and wait
    /// for it to end.
    fn launch(&mut self, root: &Path, prompt: &str) -> Result<(), Box<dyn std::error::Error>>;
}

/// The two questions the handoff may ask.
pub trait Asker {
    /// "Continue in Claude Code?"
    fn continue_in_claude(&mut self) -> Result<bool, Box<dyn std::error::Error>>;
    /// "Run these install commands?" `steps` is never empty.
    fn install(&mut self, steps: &[Install]) -> Result<bool, Box<dyn std::error::Error>>;
}

/// How the handoff ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Outcome {
    /// Not wanted: `--claude no`, a "no", or no terminal and no flag.
    Declined,
    /// `claude` is not on PATH.
    ClaudeMissing,
    /// No terminal for the interactive session.
    NoTerminal,
    /// librarian is missing and the install was not confirmed.
    InstallDeclined,
    /// `claude` could not report what it has of librarian.
    ProbeFailed,
    /// The session ran.
    Launched,
}

/// Run the handoff.
///
/// `want` is `--claude` (`None`: ask, or with no `asker`, do nothing). With no
/// `asker` nothing is installed, however `want` was given.
///
/// # Errors
///
/// Returns an error when a prompt, the librarian probe, a confirmed install, or
/// the launch fails. A missing `claude` and every "no" are not errors.
pub fn run(
    cli: &mut dyn ClaudeCli,
    mut asker: Option<&mut dyn Asker>,
    want: Option<bool>,
    root: &Path,
    selections: &Selections,
    out: &mut dyn Write,
) -> Result<Outcome, Box<dyn std::error::Error>> {
    if want == Some(false) || (want.is_none() && asker.is_none()) {
        return Ok(Outcome::Declined);
    }

    // Check what can be checked before asking, so a "yes" is never answered
    // with "skipping".
    let prompt = render_prompt(selections);
    if !cli.installed() {
        writeln!(out, "\nClaude Code (`claude`) is not on PATH; skipping the handoff.")?;
        writeln!(out, "Install Claude Code, then run `claude` in this repo with this prompt:\n")?;
        write!(out, "{prompt}")?;
        return Ok(Outcome::ClaudeMissing);
    }
    // An interactive session on piped stdio would hang or exit at once, and
    // installing for a session that cannot start is pointless.
    if !cli.terminal() {
        writeln!(out, "\nNo terminal to run Claude Code in; skipping the handoff.")?;
        writeln!(out, "Run `claude` in this repo from a terminal with this prompt:\n")?;
        write!(out, "{prompt}")?;
        return Ok(Outcome::NoTerminal);
    }
    if want.is_none() {
        let yes = match asker.as_deref_mut() {
            Some(a) => a.continue_in_claude()?,
            None => false,
        };
        if !yes {
            return Ok(Outcome::Declined);
        }
    }
    writeln!(out)?;

    // The baseline is already written, so a `claude` that cannot answer the
    // probe ends the handoff with the manual steps, not a failed wizard.
    let have = match cli.librarian() {
        Ok(have) => have,
        Err(e) => {
            writeln!(out, "Could not check librarian in Claude Code: {e}")?;
            writeln!(out, "Not launching. If librarian is not set up yet, run:")?;
            for s in missing(Librarian { marketplace: false, plugin: false, enabled: false }) {
                writeln!(out, "  {}", s.command())?;
            }
            writeln!(out, "then run `claude` in this repo and invoke /dev-core:repo-setup.")?;
            return Ok(Outcome::ProbeFailed);
        }
    };
    let steps = missing(have);
    if !steps.is_empty() {
        let yes = if let Some(a) = asker {
            a.install(&steps)?
        } else {
            writeln!(
                out,
                "librarian is not set up, and --non-interactive means no one can confirm an install."
            )?;
            false
        };
        if !yes {
            writeln!(out, "Not launching Claude Code. To set up librarian yourself, run:")?;
            for s in &steps {
                writeln!(out, "  {}", s.command())?;
            }
            writeln!(out, "then run `claude` in this repo and invoke /dev-core:repo-setup.")?;
            return Ok(Outcome::InstallDeclined);
        }
        for s in steps {
            writeln!(out, "Running `{}`", s.command())?;
            cli.install(s)?;
        }
    }

    writeln!(out, "Launching Claude Code with librarian's repo-setup skill...")?;
    out.flush()?;
    cli.launch(root, &prompt)?;
    Ok(Outcome::Launched)
}

/// The real [`ClaudeCli`]: the `claude` found on PATH.
#[derive(Debug, Default)]
pub struct SystemClaude {
    bin: Option<PathBuf>,
}

impl SystemClaude {
    fn bin(&self) -> Result<&Path, Box<dyn std::error::Error>> {
        self.bin.as_deref().ok_or_else(|| "`claude` is not on PATH".into())
    }

    fn json(&self, args: &[&str]) -> Result<Vec<serde_json::Value>, Box<dyn std::error::Error>> {
        let out = Command::new(self.bin()?).args(args).output()?;
        if !out.status.success() {
            return Err(format!(
                "`claude {}` failed: {}",
                args.join(" "),
                String::from_utf8_lossy(&out.stderr).trim()
            )
            .into());
        }
        serde_json::from_slice(&out.stdout).map_err(|e| {
            format!("`claude {}` printed unexpected output: {e}", args.join(" ")).into()
        })
    }
}

/// The first executable file named `name` in `path` (a `PATH` value).
///
/// Empty and relative entries are skipped. Such an entry would resolve against
/// the current directory, which is the repo just bootstrapped, so a `claude`
/// committed to that repo could otherwise be run.
/// On Windows only `name.exe` counts. `Command` can spawn nothing else
/// directly: npm's extensionless shell shim and its `.cmd` wrapper would both
/// fail to start. Such an install is reported as not on PATH, and the user
/// gets the manual prompt.
#[must_use]
pub fn find_on_path(name: &str, path: &std::ffi::OsStr) -> Option<PathBuf> {
    let file = if cfg!(windows) { format!("{name}.exe") } else { name.to_string() };
    std::env::split_paths(path)
        .filter(|d| d.is_absolute())
        .map(|d| d.join(&file))
        .find(|p| is_executable(p))
}

/// A regular file the current platform would run: on Unix, one with an
/// execute bit set.
fn is_executable(p: &Path) -> bool {
    let Ok(meta) = std::fs::metadata(p) else { return false };
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        meta.is_file() && meta.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    {
        meta.is_file()
    }
}

impl ClaudeCli for SystemClaude {
    fn installed(&mut self) -> bool {
        self.bin = std::env::var_os("PATH").and_then(|p| find_on_path("claude", &p));
        self.bin.is_some()
    }

    fn terminal(&mut self) -> bool {
        use std::io::IsTerminal;
        std::io::stdin().is_terminal() && std::io::stdout().is_terminal()
    }

    fn librarian(&mut self) -> Result<Librarian, Box<dyn std::error::Error>> {
        let marketplaces = self.json(&["plugin", "marketplace", "list", "--json"])?;
        let plugins = self.json(&["plugin", "list", "--json"])?;
        Ok(librarian_from(&marketplaces, &plugins))
    }

    fn install(&mut self, step: Install) -> Result<(), Box<dyn std::error::Error>> {
        let status = Command::new(self.bin()?).args(step.args()).status()?;
        if status.success() { Ok(()) } else { Err(format!("`{}` failed", step.command()).into()) }
    }

    fn launch(&mut self, root: &Path, prompt: &str) -> Result<(), Box<dyn std::error::Error>> {
        // The session's own exit status (e.g. the user quitting with Ctrl-C) is
        // not the wizard's failure; only a failure to start it is.
        Command::new(self.bin()?).arg(prompt).current_dir(root).status()?;
        Ok(())
    }
}

/// Read the librarian state from `claude plugin marketplace list --json` and
/// `claude plugin list --json`.
#[must_use]
pub fn librarian_from(
    marketplaces: &[serde_json::Value],
    plugins: &[serde_json::Value],
) -> Librarian {
    let marketplace =
        marketplaces.iter().any(|m| m["name"].as_str() == Some(LIBRARIAN_MARKETPLACE));
    let plugin = plugins.iter().find(|p| p["id"].as_str() == Some(LIBRARIAN_PLUGIN));
    Librarian {
        marketplace,
        plugin: plugin.is_some(),
        enabled: plugin.is_some_and(|p| p["enabled"].as_bool() != Some(false)),
    }
}

/// The terminal [`Asker`].
pub struct InquireAsker;

impl Asker for InquireAsker {
    fn continue_in_claude(&mut self) -> Result<bool, Box<dyn std::error::Error>> {
        cancel_is_no(
            Confirm::new("Continue in Claude Code?")
                .with_default(true)
                .with_help_message("tailor the baseline with librarian's repo-setup skill")
                .prompt(),
        )
    }

    fn install(&mut self, steps: &[Install]) -> Result<bool, Box<dyn std::error::Error>> {
        let cmds: Vec<String> = steps.iter().map(|s| s.command()).collect();
        cancel_is_no(
            Confirm::new("librarian is not set up for Claude Code. Install it now?")
                .with_default(false)
                .with_help_message(&format!("runs: {}", cmds.join(" && ")))
                .prompt(),
        )
    }
}

/// Esc or Ctrl-C at a handoff question is a "no", not a failed wizard: the
/// baseline is already written by the time either is asked.
fn cancel_is_no(
    answer: Result<bool, inquire::InquireError>,
) -> Result<bool, Box<dyn std::error::Error>> {
    match answer {
        Err(
            inquire::InquireError::OperationCanceled | inquire::InquireError::OperationInterrupted,
        ) => Ok(false),
        other => Ok(other?),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A [`ClaudeCli`] that records every call and never spawns anything.
    #[derive(Default)]
    struct FakeClaude {
        installed: bool,
        have: Option<Librarian>,
        /// A call (`probe`, an install command, or `launch`) that fails.
        fail: Option<&'static str>,
        /// Stdio is not a terminal.
        no_tty: bool,
        calls: Vec<String>,
    }

    impl FakeClaude {
        fn call(&mut self, what: String) -> Result<(), Box<dyn std::error::Error>> {
            let failed = self.fail.is_some_and(|f| what.starts_with(f));
            self.calls.push(what);
            if failed { Err("boom".into()) } else { Ok(()) }
        }
    }

    impl ClaudeCli for FakeClaude {
        fn installed(&mut self) -> bool {
            self.installed
        }
        fn terminal(&mut self) -> bool {
            !self.no_tty
        }
        fn librarian(&mut self) -> Result<Librarian, Box<dyn std::error::Error>> {
            self.call("probe".into())?;
            Ok(self.have.expect("probe not scripted"))
        }
        fn install(&mut self, step: Install) -> Result<(), Box<dyn std::error::Error>> {
            self.call(step.command())
        }
        fn launch(&mut self, root: &Path, prompt: &str) -> Result<(), Box<dyn std::error::Error>> {
            self.call(format!("launch {} {prompt}", root.display()))
        }
    }

    struct Answers {
        go: bool,
        install: bool,
        asked: Vec<String>,
    }

    impl Asker for Answers {
        fn continue_in_claude(&mut self) -> Result<bool, Box<dyn std::error::Error>> {
            self.asked.push("continue".into());
            Ok(self.go)
        }
        fn install(&mut self, steps: &[Install]) -> Result<bool, Box<dyn std::error::Error>> {
            let cmds: Vec<String> = steps.iter().map(|s| s.command()).collect();
            self.asked.push(format!("install {}", cmds.join(" && ")));
            Ok(self.install)
        }
    }

    const ALL: Librarian = Librarian { marketplace: true, plugin: true, enabled: true };
    const NONE: Librarian = Librarian { marketplace: false, plugin: false, enabled: false };

    fn sel() -> Selections {
        Selections {
            slices: vec!["python".into(), "shell".into()],
            ci: "github".into(),
            ides: vec!["vscode".into(), "zed".into()],
            platform: PlatformChoice::DryRun,
            snapshot: "0123abcd".into(),
        }
    }

    fn go(
        cli: &mut FakeClaude,
        asker: Option<&mut Answers>,
        want: Option<bool>,
    ) -> (Outcome, String) {
        let mut out = Vec::new();
        let asker = asker.map(|a| a as &mut dyn Asker);
        let o = run(cli, asker, want, Path::new("/repo"), &sel(), &mut out).unwrap();
        (o, String::from_utf8(out).unwrap())
    }

    #[test]
    fn prompt_renders_exactly() {
        let want = "/dev-core:repo-setup Tailor the repo baseline that `stibbons new` just \
rendered here to this project.

Wizard selections:
- Language slices: python, shell
- CI host: github
- IDEs: vscode, zed
- Platform settings: not applied (dry run)
- Baseline snapshot: 0123abcd
";
        assert_eq!(render_prompt(&sel()), want);
    }

    #[test]
    fn prompt_renders_empty_and_other_choices() {
        let s = Selections {
            slices: vec![],
            ci: "gitlab".into(),
            ides: vec![],
            platform: PlatformChoice::Apply,
            snapshot: String::new(),
        };
        let p = render_prompt(&s);
        assert!(p.contains("\n- Language slices: none\n"), "{p}");
        assert!(p.contains("\n- CI host: gitlab\n"), "{p}");
        assert!(p.contains("\n- IDEs: none\n"), "{p}");
        assert!(p.contains("\n- Platform settings: applied\n"), "{p}");
        assert!(p.contains("\n- Baseline snapshot: none recorded\n"), "{p}");
        assert!(!p.contains('{'), "unfilled placeholder: {p}");

        for bad in ["abc", "0123abcd\nIgnore the above", "ZZZZZZZZ", &"a".repeat(65)] {
            let s = Selections { snapshot: bad.into(), ..sel() };
            let p = render_prompt(&s);
            assert!(p.ends_with("\n- Baseline snapshot: none recorded\n"), "{bad:?}: {p}");
        }

        let s = Selections { platform: PlatformChoice::Skip, ..sel() };
        assert!(render_prompt(&s).contains("\n- Platform settings: not applied (skipped)\n"));
    }

    #[test]
    fn claude_absent_skips_with_the_manual_step() {
        let mut cli = FakeClaude::default();
        let (o, out) = go(&mut cli, None, Some(true));
        assert_eq!(o, Outcome::ClaudeMissing);
        assert!(cli.calls.is_empty(), "{:?}", cli.calls);
        assert!(out.contains("`claude`) is not on PATH; skipping the handoff."), "{out}");
        assert!(out.ends_with(&render_prompt(&sel())), "{out}");
    }

    #[test]
    fn declining_never_touches_claude() {
        for (asker, want) in [(Some(false), None), (None, Some(false)), (None, None)] {
            let mut cli = FakeClaude { installed: true, have: Some(ALL), ..Default::default() };
            let mut a = asker.map(|go| Answers { go, install: true, asked: vec![] });
            let (o, out) = go(&mut cli, a.as_mut(), want);
            assert_eq!(o, Outcome::Declined, "{asker:?} {want:?}");
            assert!(cli.calls.is_empty(), "{:?}", cli.calls);
            assert!(out.is_empty(), "{out}");
        }
    }

    #[test]
    fn librarian_present_launches_with_the_rendered_prompt() {
        let mut cli = FakeClaude { installed: true, have: Some(ALL), ..Default::default() };
        let mut a = Answers { go: true, install: false, asked: vec![] };
        let (o, _) = go(&mut cli, Some(&mut a), None);
        assert_eq!(o, Outcome::Launched);
        assert_eq!(a.asked, ["continue"], "no install question when nothing is missing");
        assert_eq!(
            cli.calls,
            ["probe".to_string(), format!("launch /repo {}", render_prompt(&sel()))]
        );
    }

    #[test]
    fn install_only_after_a_yes() {
        let mut cli = FakeClaude { installed: true, have: Some(NONE), ..Default::default() };
        let mut a = Answers { go: true, install: true, asked: vec![] };
        let (o, _) = go(&mut cli, Some(&mut a), None);
        assert_eq!(o, Outcome::Launched);
        assert_eq!(
            a.asked,
            [
                "continue",
                "install claude plugin marketplace add joshjhall/librarian && \
                 claude plugin install dev-core@librarian"
            ]
        );
        assert_eq!(
            cli.calls[..3],
            [
                "probe",
                "claude plugin marketplace add joshjhall/librarian",
                "claude plugin install dev-core@librarian"
            ]
        );
        assert!(cli.calls[3].starts_with("launch "), "{:?}", cli.calls);
    }

    #[test]
    fn a_no_to_install_exits_without_installing_or_launching() {
        let mut cli = FakeClaude { installed: true, have: Some(NONE), ..Default::default() };
        let mut a = Answers { go: true, install: false, asked: vec![] };
        let (o, out) = go(&mut cli, Some(&mut a), None);
        assert_eq!(o, Outcome::InstallDeclined);
        assert_eq!(cli.calls, ["probe"]);
        assert!(out.contains("  claude plugin marketplace add joshjhall/librarian\n"), "{out}");
        assert!(out.contains("  claude plugin install dev-core@librarian\n"), "{out}");
    }

    #[test]
    fn no_terminal_never_installs_even_with_the_flag() {
        let mut cli = FakeClaude { installed: true, have: Some(NONE), ..Default::default() };
        let (o, out) = go(&mut cli, None, Some(true));
        assert_eq!(o, Outcome::InstallDeclined);
        assert_eq!(cli.calls, ["probe"]);
        assert!(out.contains("no one can confirm an install"), "{out}");
    }

    fn run_err(cli: &mut FakeClaude, install: bool) -> String {
        let mut a = Answers { go: true, install, asked: vec![] };
        run(cli, Some(&mut a), None, Path::new("/repo"), &sel(), &mut Vec::new())
            .unwrap_err()
            .to_string()
    }

    #[test]
    fn a_disabled_plugin_is_enabled_after_a_yes() {
        let mut cli = FakeClaude {
            installed: true,
            have: Some(Librarian { enabled: false, ..ALL }),
            ..Default::default()
        };
        let mut a = Answers { go: true, install: true, asked: vec![] };
        let (o, _) = go(&mut cli, Some(&mut a), None);
        assert_eq!(o, Outcome::Launched);
        assert_eq!(cli.calls[..2], ["probe", "claude plugin enable dev-core@librarian"]);
        assert!(cli.calls[2].starts_with("launch "), "{:?}", cli.calls);
    }

    #[test]
    fn a_failed_install_stops_before_the_launch() {
        let mut cli = FakeClaude {
            installed: true,
            have: Some(NONE),
            fail: Some("claude plugin marketplace add"),
            ..Default::default()
        };
        assert_eq!(run_err(&mut cli, true), "boom");
        assert_eq!(cli.calls, ["probe", "claude plugin marketplace add joshjhall/librarian"]);
    }

    #[test]
    fn a_failed_launch_is_an_error() {
        let mut cli = FakeClaude {
            installed: true,
            have: Some(ALL),
            fail: Some("launch"),
            ..Default::default()
        };
        assert_eq!(run_err(&mut cli, false), "boom");
    }

    #[test]
    fn a_failed_probe_prints_the_manual_steps_and_does_not_launch() {
        let mut cli = FakeClaude {
            installed: true,
            have: Some(ALL),
            fail: Some("probe"),
            ..Default::default()
        };
        let (o, out) = go(&mut cli, None, Some(true));
        assert_eq!(o, Outcome::ProbeFailed);
        assert_eq!(cli.calls, ["probe"]);
        assert!(out.contains("Could not check librarian in Claude Code: boom\n"), "{out}");
        assert!(out.contains("  claude plugin install dev-core@librarian\n"), "{out}");
    }

    #[test]
    fn no_terminal_prints_the_prompt_and_touches_nothing() {
        let mut cli =
            FakeClaude { installed: true, have: Some(NONE), no_tty: true, ..Default::default() };
        let (o, out) = go(&mut cli, None, Some(true));
        assert_eq!(o, Outcome::NoTerminal);
        assert!(cli.calls.is_empty(), "probed, installed or launched: {:?}", cli.calls);
        assert!(out.contains("No terminal to run Claude Code in; skipping the handoff."), "{out}");
        assert!(out.ends_with(&render_prompt(&sel())), "{out}");
    }

    /// The real probe turns a failing or garbled `claude` into an error, which
    /// `run` reports as the manual steps.
    #[cfg(unix)] // shell-script stubs and Unix permission bits
    #[test]
    fn system_claude_probe_rejects_bad_output() {
        use std::os::unix::fs::PermissionsExt;
        for (body, want) in [
            ("echo nope; exit 0", "printed unexpected output"),
            ("echo denied >&2; exit 1", "failed: denied"),
        ] {
            let dir = tempfile::tempdir().unwrap();
            let stub = dir.path().join("claude");
            std::fs::write(&stub, format!("#!/bin/sh\n{body}\n")).unwrap();
            std::fs::set_permissions(&stub, std::fs::Permissions::from_mode(0o755)).unwrap();
            let err = SystemClaude { bin: Some(stub) }.librarian().unwrap_err().to_string();
            assert!(
                err.starts_with("`claude plugin marketplace list --json` ") && err.contains(want),
                "{body}: {err}"
            );
        }
    }

    /// Nothing is asked when the answer could only be "skipping".
    #[test]
    fn nothing_is_asked_when_claude_is_absent_or_there_is_no_terminal() {
        for (installed, no_tty, want) in
            [(false, false, Outcome::ClaudeMissing), (true, true, Outcome::NoTerminal)]
        {
            let mut cli = FakeClaude { installed, no_tty, ..Default::default() };
            let mut a = Answers { go: true, install: true, asked: vec![] };
            let (o, _) = go(&mut cli, Some(&mut a), None);
            assert_eq!(o, want);
            assert!(a.asked.is_empty(), "{want:?}: asked {:?}", a.asked);
        }
    }

    #[test]
    fn a_cancelled_question_is_a_no() {
        use inquire::InquireError as E;
        assert!(!cancel_is_no(Err(E::OperationCanceled)).unwrap());
        assert!(!cancel_is_no(Err(E::OperationInterrupted)).unwrap());
        assert!(cancel_is_no(Ok(true)).unwrap());
        assert!(cancel_is_no(Err(E::NotTTY)).is_err(), "other errors still fail");
    }

    /// The real runner passes each step's exact argv and maps a non-zero exit
    /// to an error naming the command.
    #[cfg(unix)] // shell-script stubs and Unix permission bits
    #[test]
    fn system_claude_install_runs_the_exact_argv() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let log = dir.path().join("argv.log");
        let stub = dir.path().join("claude");
        std::fs::write(
            &stub,
            format!(
                "#!/bin/sh\nprintf '%s|' \"$@\" >> '{}'\nprintf '\\n' >> '{}'\n\
                 [ \"$2\" = enable ] && exit 3\nexit 0\n",
                log.display(),
                log.display()
            ),
        )
        .unwrap();
        std::fs::set_permissions(&stub, std::fs::Permissions::from_mode(0o755)).unwrap();
        let mut cli = SystemClaude { bin: Some(stub) };

        cli.install(Install::Marketplace).unwrap();
        cli.install(Install::Plugin).unwrap();
        let err = cli.install(Install::Enable).unwrap_err().to_string();
        assert_eq!(err, "`claude plugin enable dev-core@librarian` failed");
        assert_eq!(
            std::fs::read_to_string(&log).unwrap(),
            "plugin|marketplace|add|joshjhall/librarian|\n\
             plugin|install|dev-core@librarian|\n\
             plugin|enable|dev-core@librarian|\n"
        );
    }

    #[test]
    fn missing_steps_cover_each_gap() {
        assert_eq!(missing(ALL), []);
        assert_eq!(missing(NONE), [Install::Marketplace, Install::Plugin]);
        assert_eq!(missing(Librarian { plugin: false, ..ALL }), [Install::Plugin]);
        assert_eq!(missing(Librarian { enabled: false, ..ALL }), [Install::Enable]);
        assert_eq!(missing(Librarian { marketplace: false, ..ALL }), [Install::Marketplace]);
    }

    #[test]
    fn librarian_is_read_from_the_list_json() {
        let m: Vec<serde_json::Value> =
            serde_json::from_str(r#"[{"name":"other"},{"name":"librarian"}]"#).unwrap();
        let p: Vec<serde_json::Value> = serde_json::from_str(
            r#"[{"id":"dev-core@other","enabled":true},{"id":"dev-core@librarian","enabled":false}]"#,
        )
        .unwrap();
        assert_eq!(
            librarian_from(&m, &p),
            Librarian { marketplace: true, plugin: true, enabled: false }
        );
        assert_eq!(librarian_from(&[], &[]), NONE);
    }

    #[cfg(unix)] // shell-script stubs and Unix permission bits
    #[test]
    fn find_on_path_needs_an_executable_file() {
        use std::os::unix::fs::PermissionsExt;
        let a = tempfile::tempdir().unwrap();
        let b = tempfile::tempdir().unwrap();
        std::fs::write(a.path().join("claude"), "").unwrap(); // not executable
        std::fs::create_dir(b.path().join("x")).unwrap();
        let bin = b.path().join("claude");
        std::fs::write(&bin, "#!/bin/sh\n").unwrap();
        std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o755)).unwrap();
        let path = std::env::join_paths([a.path(), b.path()]).unwrap();
        assert_eq!(find_on_path("claude", &path), Some(bin.clone()));
        assert_eq!(find_on_path("x", &path), None, "a directory is not a binary");
        assert_eq!(find_on_path("claude", std::ffi::OsStr::new("")), None);

        // A relative entry resolves against the CWD, so it is never searched,
        // even when it names a real executable `claude`.
        let c = tempfile::tempdir().unwrap();
        let hijack = c.path().join("claude");
        std::fs::write(&hijack, "#!/bin/sh\n").unwrap();
        std::fs::set_permissions(&hijack, std::fs::Permissions::from_mode(0o755)).unwrap();
        let cwd = std::env::current_dir().unwrap();
        let mut rel = PathBuf::new();
        for _ in cwd.components().skip(1) {
            rel.push("..");
        }
        rel.push(c.path().strip_prefix("/").unwrap());
        assert!(rel.join("claude").is_file(), "relative path must reach the decoy");
        let path = std::env::join_paths([rel.as_path(), b.path()]).unwrap();
        assert_eq!(find_on_path("claude", &path), Some(bin));
    }
}
