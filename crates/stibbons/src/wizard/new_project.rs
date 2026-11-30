//! The `stibbons new` answers: language slices, CI host, IDEs, and what to do
//! with the platform settings.
//!
//! Every answer has a flag. [`resolve`] takes a flag when one was given and
//! otherwise asks the [`Prompter`]; with no prompter (no TTY, or
//! `--non-interactive`) a missing required answer is an error naming its flag,
//! never a prompt that hangs. Both paths produce the same [`NewAnswers`], and
//! `commands::new` acts only on that, so a flag run and a prompted run with the
//! same answers write the same bytes.

use std::collections::BTreeSet;
use std::fmt;

use inquire::{Confirm, MultiSelect, Select};

use crate::labels::Platform;
use crate::standards::manifest::Ide;

/// What to do with the host platform settings after the baseline is written.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PlatformChoice {
    /// Show the diff against the host; write nothing. The default.
    DryRun,
    /// Write the settings to the host.
    Apply,
    /// Do not contact the host at all.
    Skip,
}

impl PlatformChoice {
    /// Parse a `--platform` value.
    ///
    /// # Errors
    ///
    /// Returns an error naming the accepted values.
    pub fn parse(s: &str) -> Result<Self, String> {
        match s.trim() {
            "dry-run" => Ok(Self::DryRun),
            "apply" => Ok(Self::Apply),
            "skip" => Ok(Self::Skip),
            other => Err(format!("unknown --platform '{other}' (known: dry-run apply skip)")),
        }
    }

    /// The flag spelling.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::DryRun => "dry-run",
            Self::Apply => "apply",
            Self::Skip => "skip",
        }
    }
}

impl fmt::Display for PlatformChoice {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

/// The flags `stibbons new` was given; `None` means "not given".
#[derive(Debug, Clone, Default)]
pub struct NewFlags {
    /// `--lang`.
    pub langs: Option<Vec<String>>,
    /// `--ci`.
    pub ci: Option<String>,
    /// `--ide` (`none` selects no IDE).
    pub ide: Option<Vec<String>>,
    /// `--platform`.
    pub platform: Option<PlatformChoice>,
}

/// What the repo already tells us, used as prompt defaults (and, for the CI
/// host, as the non-interactive default).
#[derive(Debug, Clone, Default)]
pub struct Context {
    /// Every language slice the baseline manifest defines.
    pub available_slices: BTreeSet<String>,
    /// The slices detected from the repo's files.
    pub detected_slices: BTreeSet<String>,
    /// The host of the `origin` remote, when it can be told.
    pub origin: Option<Platform>,
}

/// The resolved answers `stibbons new` acts on.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NewAnswers {
    /// Language slices (may be empty: core only).
    pub langs: BTreeSet<String>,
    /// The CI host: drives the CI rows and the platform settings.
    pub host: Platform,
    /// IDEs (empty = none). Drives the baseline `ide=` rows and is stored for
    /// the devcontainer customizations `stibbons init` renders.
    pub ides: BTreeSet<Ide>,
    /// What to do with the platform settings.
    pub platform: PlatformChoice,
}

/// Asks for the answers no flag gave. One method per question so a test can
/// script the run without a terminal.
pub trait Prompter {
    /// Pick language slices from `available`, pre-selecting `detected`.
    fn slices(
        &mut self,
        available: &BTreeSet<String>,
        detected: &BTreeSet<String>,
    ) -> Result<BTreeSet<String>, Box<dyn std::error::Error>>;
    /// Pick the CI host, defaulting to `origin` when known.
    fn host(&mut self, origin: Option<Platform>) -> Result<Platform, Box<dyn std::error::Error>>;
    /// Pick the IDEs (an empty set is "none").
    fn ides(&mut self) -> Result<BTreeSet<Ide>, Box<dyn std::error::Error>>;
    /// Pick what to do with the platform settings for `host`. Returning
    /// [`PlatformChoice::Apply`] must mean the user explicitly confirmed it.
    fn platform(&mut self, host: Platform) -> Result<PlatformChoice, Box<dyn std::error::Error>>;
}

/// Resolve every answer: the flag when given, else the prompter, else (no
/// prompter) the non-interactive default or an error naming the flag.
///
/// Non-interactive defaults: the CI host falls back to the `origin` remote, and
/// the platform choice to [`PlatformChoice::DryRun`]. `--lang` and `--ide` have
/// no silent default; they must be given.
///
/// # Errors
///
/// Returns an error for a bad flag value, a missing required flag without a
/// prompter, or a failed prompt.
pub fn resolve(
    flags: &NewFlags,
    ctx: &Context,
    mut prompter: Option<&mut dyn Prompter>,
) -> Result<NewAnswers, Box<dyn std::error::Error>> {
    let langs = match (&flags.langs, prompter.as_deref_mut()) {
        (Some(values), _) => parse_langs(values, &ctx.available_slices)?,
        (None, Some(p)) => p.slices(&ctx.available_slices, &ctx.detected_slices)?,
        (None, None) => return Err(missing("--lang", "the language slices, e.g. shell,python")),
    };

    let host = match (&flags.ci, prompter.as_deref_mut(), ctx.origin) {
        (Some(v), _, _) => crate::labels::parse_platform_flag(v.trim())?,
        (None, Some(p), origin) => p.host(origin)?,
        (None, None, Some(origin)) => origin,
        (None, None, None) => {
            return Err(missing("--ci", "github or gitlab (the origin remote did not say)"));
        }
    };

    let ides = match (&flags.ide, prompter.as_deref_mut()) {
        (Some(values), _) => parse_ides(values)?,
        (None, Some(p)) => p.ides()?,
        (None, None) => return Err(missing("--ide", "vscode, zed, vscode,zed or none")),
    };

    let platform = match (flags.platform, prompter) {
        (Some(choice), _) => choice,
        (None, Some(p)) => p.platform(host)?,
        (None, None) => PlatformChoice::DryRun,
    };

    Ok(NewAnswers { langs, host, ides, platform })
}

fn missing(flag: &str, what: &str) -> Box<dyn std::error::Error> {
    format!("no terminal to ask on and {flag} was not given; pass {flag} ({what})").into()
}

/// Parse `--lang`, rejecting unknown slices up front (before anything is
/// written). `none` or an explicit empty value selects core only.
fn parse_langs(
    values: &[String],
    available: &BTreeSet<String>,
) -> Result<BTreeSet<String>, Box<dyn std::error::Error>> {
    let mut out = BTreeSet::new();
    for v in values.iter().map(|v| v.trim()).filter(|v| !v.is_empty() && *v != "none") {
        if !available.contains(v) {
            let known: Vec<&str> = available.iter().map(String::as_str).collect();
            return Err(format!("unknown language slice '{v}' (known: {})", known.join(" ")).into());
        }
        out.insert(v.to_string());
    }
    Ok(out)
}

/// Parse `--ide`; `none` names no IDE. An all-blank value (an unset shell
/// variable) is an error, as in `setup standards init`.
fn parse_ides(values: &[String]) -> Result<BTreeSet<Ide>, Box<dyn std::error::Error>> {
    if values.iter().all(|v| v.trim().is_empty()) {
        return Err("--ide needs at least one of: vscode zed none".into());
    }
    let mut out = BTreeSet::new();
    for v in values.iter().map(|v| v.trim()).filter(|v| !v.is_empty() && *v != "none") {
        out.insert(
            Ide::parse(v).ok_or_else(|| format!("unknown IDE '{v}' (known: vscode zed none)"))?,
        );
    }
    Ok(out)
}

/// The terminal [`Prompter`], built on `inquire` like the `init` wizard.
pub struct InquirePrompter;

impl Prompter for InquirePrompter {
    fn slices(
        &mut self,
        available: &BTreeSet<String>,
        detected: &BTreeSet<String>,
    ) -> Result<BTreeSet<String>, Box<dyn std::error::Error>> {
        let options: Vec<String> = available.iter().cloned().collect();
        let defaults: Vec<usize> = options
            .iter()
            .enumerate()
            .filter(|(_, s)| detected.contains(*s))
            .map(|(i, _)| i)
            .collect();
        let picked = MultiSelect::new("Language slices:", options)
            .with_default(&defaults)
            .with_help_message("space to toggle, enter to confirm (pre-selected: detected)")
            .prompt()?;
        Ok(picked.into_iter().collect())
    }

    fn host(&mut self, origin: Option<Platform>) -> Result<Platform, Box<dyn std::error::Error>> {
        let options = vec!["github", "gitlab"];
        let start = usize::from(origin == Some(Platform::GitLab));
        let picked = Select::new("CI host:", options)
            .with_starting_cursor(start)
            .with_help_message("drives the CI files and the platform settings")
            .prompt()?;
        crate::labels::parse_platform_flag(picked)
    }

    fn ides(&mut self) -> Result<BTreeSet<Ide>, Box<dyn std::error::Error>> {
        let picked = Select::new("IDEs:", IDE_OPTIONS.to_vec())
            .with_help_message("editor configs now; devcontainer customizations in `stibbons init`")
            .prompt()?;
        Ok(ide_answer(picked))
    }

    fn platform(&mut self, host: Platform) -> Result<PlatformChoice, Box<dyn std::error::Error>> {
        let picked =
            Select::new(&format!("Platform settings on {host}:"), PLATFORM_OPTIONS.to_vec())
                .prompt()?;
        platform_answer(picked, || {
            Ok(Confirm::new(&format!("Apply the platform settings to {host} now?"))
                .with_default(false)
                .prompt()?)
        })
    }
}

/// The IDE question's options, in display order; [`ide_answer`] maps each.
const IDE_OPTIONS: [&str; 4] = ["vscode + zed", "vscode", "zed", "none"];

/// The platform question's options, in display order; [`platform_answer`]
/// maps each by its first word.
const PLATFORM_OPTIONS: [&str; 3] = [
    "dry run — show the diff only",
    "apply — write the settings to the host",
    "skip — do not contact the host",
];

/// Maps a picked [`IDE_OPTIONS`] entry to the IDE set (`vscode + zed` is both).
fn ide_answer(picked: &str) -> BTreeSet<Ide> {
    match picked {
        "vscode" => [Ide::VsCode].into(),
        "zed" => [Ide::Zed].into(),
        "none" => BTreeSet::new(),
        _ => Ide::ALL.into(),
    }
}

/// Maps a picked [`PLATFORM_OPTIONS`] entry to a [`PlatformChoice`]. `confirm`
/// is asked only for `apply`, and a "no" falls back to a dry run, so
/// [`PlatformChoice::Apply`] always means an explicit confirmation.
fn platform_answer(
    picked: &str,
    confirm: impl FnOnce() -> Result<bool, Box<dyn std::error::Error>>,
) -> Result<PlatformChoice, Box<dyn std::error::Error>> {
    Ok(match picked.split_whitespace().next() {
        Some("apply") => {
            if confirm()? {
                PlatformChoice::Apply
            } else {
                PlatformChoice::DryRun
            }
        }
        Some("skip") => PlatformChoice::Skip,
        _ => PlatformChoice::DryRun,
    })
}

/// A [`Prompter`] that replays fixed answers and records which questions were
/// asked, for tests.
#[cfg(test)]
pub struct ScriptedPrompter {
    pub slices: BTreeSet<String>,
    pub host: Platform,
    pub ides: BTreeSet<Ide>,
    pub platform: PlatformChoice,
    pub asked: Vec<&'static str>,
}

#[cfg(test)]
impl Prompter for ScriptedPrompter {
    fn slices(
        &mut self,
        _: &BTreeSet<String>,
        _: &BTreeSet<String>,
    ) -> Result<BTreeSet<String>, Box<dyn std::error::Error>> {
        self.asked.push("slices");
        Ok(self.slices.clone())
    }
    fn host(&mut self, _: Option<Platform>) -> Result<Platform, Box<dyn std::error::Error>> {
        self.asked.push("host");
        Ok(self.host)
    }
    fn ides(&mut self) -> Result<BTreeSet<Ide>, Box<dyn std::error::Error>> {
        self.asked.push("ides");
        Ok(self.ides.clone())
    }
    fn platform(&mut self, _: Platform) -> Result<PlatformChoice, Box<dyn std::error::Error>> {
        self.asked.push("platform");
        Ok(self.platform)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ctx(origin: Option<Platform>) -> Context {
        Context {
            available_slices: ["python", "rust", "shell"].map(String::from).into(),
            detected_slices: ["shell"].map(String::from).into(),
            origin,
        }
    }

    fn strings(v: &[&str]) -> Vec<String> {
        v.iter().map(|s| (*s).to_string()).collect()
    }

    fn scripted() -> ScriptedPrompter {
        ScriptedPrompter {
            slices: ["python"].map(String::from).into(),
            host: Platform::GitLab,
            ides: [Ide::Zed].into(),
            platform: PlatformChoice::Skip,
            asked: Vec::new(),
        }
    }

    fn all_flags() -> NewFlags {
        NewFlags {
            langs: Some(strings(&["shell", "python"])),
            ci: Some("github".into()),
            ide: Some(strings(&["vscode"])),
            platform: Some(PlatformChoice::Apply),
        }
    }

    #[test]
    fn flags_win_and_no_question_is_asked() {
        let mut p = scripted();
        let a = resolve(&all_flags(), &ctx(None), Some(&mut p)).unwrap();
        assert!(p.asked.is_empty(), "asked {:?}", p.asked);
        assert_eq!(a.langs, ["python", "shell"].map(String::from).into());
        assert_eq!(a.host, Platform::GitHub);
        assert_eq!(a.ides, [Ide::VsCode].into());
        assert_eq!(a.platform, PlatformChoice::Apply);
    }

    #[test]
    fn missing_flags_are_asked_once_each() {
        let mut p = scripted();
        let a = resolve(&NewFlags::default(), &ctx(Some(Platform::GitHub)), Some(&mut p)).unwrap();
        assert_eq!(p.asked, ["slices", "host", "ides", "platform"]);
        // The prompter's answers, not the origin remote or any default.
        assert_eq!(a.host, Platform::GitLab);
        assert_eq!(a.ides, [Ide::Zed].into());
        assert_eq!(a.platform, PlatformChoice::Skip);
    }

    #[test]
    fn prompted_and_flagged_answers_are_equal() {
        let flags = NewFlags {
            langs: Some(strings(&["python"])),
            ci: Some("gitlab".into()),
            ide: Some(strings(&["zed"])),
            platform: Some(PlatformChoice::Skip),
        };
        let from_flags = resolve(&flags, &ctx(None), None).unwrap();
        let mut p = scripted();
        let from_prompts = resolve(&NewFlags::default(), &ctx(None), Some(&mut p)).unwrap();
        assert_eq!(from_flags, from_prompts);
    }

    #[test]
    fn without_a_prompter_each_missing_required_flag_is_named() {
        for (drop, flag) in [("lang", "--lang"), ("ide", "--ide"), ("ci", "--ci")] {
            let mut f = all_flags();
            match drop {
                "lang" => f.langs = None,
                "ide" => f.ide = None,
                _ => f.ci = None,
            }
            let err = resolve(&f, &ctx(None), None).unwrap_err().to_string();
            assert!(err.contains(&format!("{flag} was not given")), "{drop}: {err}");
        }
    }

    #[test]
    fn without_a_prompter_ci_falls_back_to_origin_and_platform_to_dry_run() {
        let mut f = all_flags();
        f.ci = None;
        f.platform = None;
        let a = resolve(&f, &ctx(Some(Platform::GitLab)), None).unwrap();
        assert_eq!(a.host, Platform::GitLab);
        assert_eq!(a.platform, PlatformChoice::DryRun);
    }

    #[test]
    fn bad_values_are_rejected() {
        let mut f = all_flags();
        f.langs = Some(strings(&["cobol"]));
        let err = resolve(&f, &ctx(None), None).unwrap_err().to_string();
        assert!(err.contains("unknown language slice 'cobol'"), "{err}");

        let mut f = all_flags();
        f.ide = Some(strings(&["emacs"]));
        let err = resolve(&f, &ctx(None), None).unwrap_err().to_string();
        assert!(err.contains("unknown IDE 'emacs'"), "{err}");

        let mut f = all_flags();
        f.ide = Some(strings(&[""]));
        let err = resolve(&f, &ctx(None), None).unwrap_err().to_string();
        assert!(err.contains("--ide needs at least one"), "{err}");

        let mut f = all_flags();
        f.ci = Some("bitbucket".into());
        assert!(resolve(&f, &ctx(None), None).is_err());

        assert!(PlatformChoice::parse("yolo").unwrap_err().contains("dry-run apply skip"));
    }

    #[test]
    fn none_selects_no_ide_and_no_slice() {
        let mut f = all_flags();
        f.ide = Some(strings(&["none"]));
        f.langs = Some(strings(&["none"]));
        let a = resolve(&f, &ctx(None), None).unwrap();
        assert!(a.ides.is_empty());
        assert!(a.langs.is_empty());
    }

    /// Every real IDE option maps to the set its label names.
    #[test]
    fn ide_options_map_to_their_ide_sets() {
        let got: Vec<BTreeSet<Ide>> = IDE_OPTIONS.iter().map(|o| ide_answer(o)).collect();
        assert_eq!(
            got,
            vec![Ide::ALL.into(), [Ide::VsCode].into(), [Ide::Zed].into(), BTreeSet::new()]
        );
    }

    /// Each platform option maps to its choice; only `apply` asks to confirm,
    /// and declining it is a dry run, never an apply.
    #[test]
    fn platform_options_map_and_only_apply_confirms() {
        let ask = |picked: &str, yes: bool| {
            let mut asked = false;
            let c = platform_answer(picked, || {
                asked = true;
                Ok(yes)
            })
            .unwrap();
            (c, asked)
        };
        let [dry, apply, skip] = PLATFORM_OPTIONS;
        assert_eq!(ask(dry, true), (PlatformChoice::DryRun, false));
        assert_eq!(ask(skip, true), (PlatformChoice::Skip, false));
        assert_eq!(ask(apply, true), (PlatformChoice::Apply, true));
        assert_eq!(ask(apply, false), (PlatformChoice::DryRun, true));
    }

    /// Input outside the option lists takes the conservative fallback: every
    /// IDE (the `vscode + zed` default) and a dry run, never an apply.
    #[test]
    fn unknown_picks_fall_back_to_all_ides_and_dry_run() {
        assert_eq!(ide_answer("emacs"), BTreeSet::from(Ide::ALL));
        let c = platform_answer("yolo", || panic!("must not confirm")).unwrap();
        assert_eq!(c, PlatformChoice::DryRun);
    }

    /// A failed confirmation prompt (e.g. Ctrl-C) is an error, not a choice.
    #[test]
    fn platform_confirm_error_propagates() {
        let r = platform_answer(PLATFORM_OPTIONS[1], || Err("interrupted".into()));
        assert_eq!(r.unwrap_err().to_string(), "interrupted");
    }

    #[test]
    fn platform_choice_round_trips() {
        for c in [PlatformChoice::DryRun, PlatformChoice::Apply, PlatformChoice::Skip] {
            assert_eq!(PlatformChoice::parse(c.as_str()).unwrap(), c);
        }
    }
}
