//! `stibbons new` — bootstrap a new repo's foundation with no agent.
//!
//! Resolves the answers (language slices, CI host, IDEs, platform choice) from
//! flags or prompts ([`crate::wizard::new_project`]), renders the repo baseline
//! (`setup standards init`), then shows or applies the host platform settings
//! (`setup platform`), and prints what was written and what was skipped.
//!
//! The devcontainer stays with `stibbons init`. The IDE answer is recorded in
//! `.stibbons-standards.yml`, and `init` reuses it for the devcontainer
//! customizations instead of asking again.

use std::io::{IsTerminal, Write};
use std::path::{Path, PathBuf};

use crate::labels::{self, Platform};
use crate::platform::{self, Mode};
use crate::standards::manifest::Ci;
use crate::standards::{self, InitOptions, Templates, detect};
use crate::wizard::handoff::{self, Asker, InquireAsker, Selections, SystemClaude};
use crate::wizard::new_project::{
    self, Context, InquirePrompter, NewAnswers, NewFlags, PlatformChoice, Prompter,
};

/// Everything `stibbons new` was given on the command line.
#[derive(Debug, Clone, Default)]
pub struct NewArgs {
    /// Answers given as flags.
    pub flags: NewFlags,
    /// `--claude`: continue in Claude Code (`None`: ask on a terminal).
    pub claude: Option<bool>,
    /// Never prompt, even on a terminal.
    pub non_interactive: bool,
    /// Overwrite locally modified baseline files.
    pub force: bool,
    /// `--templates-dir`.
    pub templates_dir: Option<PathBuf>,
}

/// Runs a platform-settings pass; returns whether the host drifted from the
/// spec. A seam so tests drive [`execute`] against a fake host.
pub type PlatformRunner<'a> = dyn FnMut(
        &platform::Options,
        &mut dyn Write,
        &mut dyn Write,
    ) -> Result<bool, Box<dyn std::error::Error>>
    + 'a;

/// Runs `stibbons new` in the current directory.
///
/// # Errors
///
/// Returns an error for a bad or (without a terminal) missing answer, a failed
/// prompt, or a failed baseline render or platform pass.
pub fn run(args: NewArgs) -> Result<(), Box<dyn std::error::Error>> {
    let root = std::env::current_dir()?;
    let templates = Templates::from_flag(args.templates_dir);
    let ctx = context(&root, &templates)?;

    let interactive = !args.non_interactive && std::io::stdin().is_terminal();
    let mut prompter = InquirePrompter;
    let prompter: Option<&mut dyn Prompter> = if interactive { Some(&mut prompter) } else { None };
    let answers = new_project::resolve(&args.flags, &ctx, prompter)?;

    let mut out = std::io::stdout();
    execute(
        &root,
        &answers,
        args.force,
        &templates,
        &mut super::setup::run_platform_live,
        &mut out,
        &mut std::io::stderr(),
    )?;

    let mut asker = InquireAsker;
    let asker: Option<&mut dyn Asker> = if interactive { Some(&mut asker) } else { None };
    let selections = selections(&root, &answers);
    handoff::run(&mut SystemClaude::default(), asker, args.claude, &root, &selections, &mut out)?;
    Ok(())
}

/// The starting prompt's view of the answers, plus the snapshot the baseline
/// was just rendered from. An unreadable state file only costs the snapshot:
/// the handoff is optional and must not fail a wizard whose baseline is
/// already written.
fn selections(root: &Path, a: &NewAnswers) -> Selections {
    let state = standards::state::StandardsState::load(&root.join(standards::state::STATE_FILE))
        .ok()
        .flatten();
    Selections {
        slices: a.langs.iter().cloned().collect(),
        ci: a.host.to_string(),
        ides: a.ides.iter().map(|i| i.as_str().to_string()).collect(),
        platform: a.platform,
        snapshot: state.map_or_else(String::new, |s| s.snapshot),
    }
}

/// The defaults the repo itself offers: the manifest's slices, the detected
/// ones, and the `origin` remote's host.
fn context(root: &Path, templates: &Templates) -> Result<Context, Box<dyn std::error::Error>> {
    let available = templates.manifest()?.language_slices();
    let detected = detect::detect_slices(root, &available);
    Ok(Context {
        available_slices: available,
        detected_slices: detected,
        origin: labels::detect_origin_platform(),
    })
}

/// Acts on resolved answers: render the baseline, then the platform pass, then
/// the summary. Shared by the prompted and the flag paths, so the same answers
/// always write the same bytes.
///
/// # Errors
///
/// Returns the baseline render's error (nothing after it runs), or the platform
/// pass's error (after the summary, which says the baseline was written).
pub fn execute(
    root: &Path,
    answers: &NewAnswers,
    force: bool,
    templates: &Templates,
    run_platform: &mut PlatformRunner<'_>,
    out: &mut dyn Write,
    err: &mut dyn Write,
) -> Result<(), Box<dyn std::error::Error>> {
    let ci = match answers.host {
        Platform::GitHub => Ci::GitHub,
        Platform::GitLab => Ci::GitLab,
    };
    let opts = InitOptions {
        root: root.to_path_buf(),
        langs: Some(answers.langs.iter().cloned().collect()),
        ci: Some(vec![ci.as_str().to_string()]),
        origin_ci: None,
        ide: Some(ide_flag(answers)),
        force,
        dry_run: false,
        templates: templates.clone(),
    };
    // `init` takes a sized writer; a `&mut dyn Write` is one.
    let mut sink: &mut dyn Write = &mut *out;
    standards::init(&opts, &mut sink)?;

    let platform_result = match answers.platform {
        PlatformChoice::Skip => Ok(()),
        choice => {
            writeln!(out)?;
            let mode = if choice == PlatformChoice::Apply { Mode::Apply } else { Mode::DryRun };
            let popts = platform::Options {
                root: root.to_path_buf(),
                host: answers.host,
                mode,
                allow_unverified: false,
            };
            // Drift is the expected state of a new repo, not a failure here.
            run_platform(&popts, out, err).map(|_drift| ())
        }
    };

    summary(out, answers, platform_result.as_ref().err().map(ToString::to_string))?;
    platform_result
}

/// `--ide` spelling of the IDE answer (`none` for an empty selection).
fn ide_flag(answers: &NewAnswers) -> Vec<String> {
    if answers.ides.is_empty() {
        vec!["none".into()]
    } else {
        answers.ides.iter().map(|i| i.as_str().to_string()).collect()
    }
}

fn summary(
    out: &mut dyn Write,
    a: &NewAnswers,
    platform_error: Option<String>,
) -> std::io::Result<()> {
    let ides = if a.ides.is_empty() {
        "none".to_string()
    } else {
        a.ides.iter().map(|i| i.as_str()).collect::<Vec<_>>().join(", ")
    };
    let host = a.host;
    writeln!(out, "\nSummary:")?;
    writeln!(
        out,
        "  wrote    repo baseline for {host}; verify with `stibbons setup standards check`"
    )?;
    let line = match (a.platform, platform_error) {
        (_, Some(e)) => format!("  failed   platform settings on {host}: {e}"),
        (PlatformChoice::Skip, None) => "  skipped  platform settings (--platform skip)".into(),
        (PlatformChoice::DryRun, None) => format!(
            "  skipped  applying platform settings on {host} (dry run); \
             write them with `stibbons setup platform --apply`"
        ),
        (PlatformChoice::Apply, None) => format!("  applied  platform settings on {host}"),
    };
    writeln!(out, "{line}")?;
    writeln!(
        out,
        "  next     `stibbons init` for the devcontainer; it reuses ide [{ides}] for its \
         customizations"
    )
}

/// Unit tests for the execution half; the answer resolution is tested in
/// [`crate::wizard::new_project`], and the binary's flag path in
/// `tests/new_integration.rs`.
#[cfg(test)]
mod tests {
    use std::collections::BTreeSet;

    use super::*;
    use crate::platform::test_fakes::{FakeApi, FakeLabels};
    use crate::standards::manifest::Ide;
    use crate::wizard::new_project::{ScriptedPrompter, resolve};

    fn repo() -> tempfile::TempDir {
        let tmp = tempfile::tempdir().unwrap();
        std::fs::write(tmp.path().join("hello.sh"), "#!/bin/bash\necho hi\n").unwrap();
        std::fs::write(tmp.path().join("app.py"), "print(1)\n").unwrap();
        tmp
    }

    fn answers(host: Platform, platform: PlatformChoice) -> NewAnswers {
        NewAnswers {
            langs: ["python", "shell"].map(String::from).into(),
            host,
            ides: Ide::ALL.into(),
            platform,
        }
    }

    /// Run [`execute`] against fake hosts, returning stdout and the writes each
    /// fake saw.
    fn run_new(root: &Path, a: &NewAnswers) -> (String, Vec<(String, String)>, Vec<String>, bool) {
        let api = match a.host {
            Platform::GitHub => FakeApi::github_empty(),
            Platform::GitLab => FakeApi::gitlab_empty(),
        };
        let labels = FakeLabels::with(&[]);
        let mut called = false;
        let mut runner = |o: &platform::Options, out: &mut dyn Write, err: &mut dyn Write| {
            called = true;
            platform::run(o, &api, &labels, out, err)
        };
        let mut out = Vec::new();
        execute(root, a, false, &Templates::Embedded, &mut runner, &mut out, &mut Vec::new())
            .unwrap();
        (String::from_utf8(out).unwrap(), api.writes(), labels.writes(), called)
    }

    #[test]
    fn dry_run_and_skip_never_write_to_the_host() {
        for host in [Platform::GitHub, Platform::GitLab] {
            let tmp = repo();
            let (out, api, labels, called) =
                run_new(tmp.path(), &answers(host, PlatformChoice::DryRun));
            assert!(called, "dry run must still show the diff");
            assert!(api.is_empty() && labels.is_empty(), "{host}: {api:?} {labels:?}");
            assert!(out.contains("(dry run)"), "{out}");

            let tmp = repo();
            let (out, api, labels, called) =
                run_new(tmp.path(), &answers(host, PlatformChoice::Skip));
            assert!(!called, "skip must not contact the host");
            assert!(api.is_empty() && labels.is_empty());
            assert!(out.contains("skipped  platform settings (--platform skip)"), "{out}");
        }
    }

    #[test]
    fn apply_writes_to_the_host() {
        for host in [Platform::GitHub, Platform::GitLab] {
            let tmp = repo();
            let (out, api, labels, _) = run_new(tmp.path(), &answers(host, PlatformChoice::Apply));
            assert!(!api.is_empty() || !labels.is_empty(), "{host}: apply wrote nothing");
            assert!(out.contains(&format!("applied  platform settings on {host}")), "{out}");
        }
    }

    #[test]
    fn baseline_is_written_and_check_is_clean_on_both_hosts() {
        for (host, ci_file) in
            [(Platform::GitHub, ".github/workflows"), (Platform::GitLab, ".gitlab-ci.yml")]
        {
            let tmp = repo();
            run_new(tmp.path(), &answers(host, PlatformChoice::Skip));
            assert!(tmp.path().join(ci_file).exists(), "{host}: no {ci_file}");
            assert!(tmp.path().join(".vscode/settings.json").exists());
            assert!(tmp.path().join(".zed/settings.json").exists());
            let mut sink = Vec::new();
            let report = standards::check(tmp.path(), &Templates::Embedded, &mut sink).unwrap();
            assert!(!report.drift(), "{host}: {}", String::from_utf8_lossy(&sink));
        }
    }

    /// Prompted answers and flag answers that agree write byte-identical trees
    /// and print byte-identical output, on both hosts.
    #[test]
    fn prompted_and_flag_runs_are_byte_identical() {
        for (host, ci) in [(Platform::GitHub, "github"), (Platform::GitLab, "gitlab")] {
            let flags = NewFlags {
                langs: Some(vec!["shell".into(), "python".into()]),
                ci: Some(ci.into()),
                ide: Some(vec!["zed".into()]),
                platform: Some(PlatformChoice::DryRun),
            };
            let flag_repo = repo();
            let ctx = context(flag_repo.path(), &Templates::Embedded).unwrap();
            let from_flags = resolve(&flags, &ctx, None).unwrap();

            let mut p = ScriptedPrompter {
                slices: ["python", "shell"].map(String::from).into(),
                host,
                ides: [Ide::Zed].into(),
                platform: PlatformChoice::DryRun,
                asked: Vec::new(),
            };
            let prompt_repo = repo();
            let from_prompts = resolve(&NewFlags::default(), &ctx, Some(&mut p)).unwrap();
            assert_eq!(p.asked.len(), 4);

            let (out_f, ..) = run_new(flag_repo.path(), &from_flags);
            let (out_p, ..) = run_new(prompt_repo.path(), &from_prompts);
            assert_eq!(out_f, out_p, "{host}: stdout differs");
            assert_eq!(tree(flag_repo.path()), tree(prompt_repo.path()), "{host}: trees differ");
            assert!(!prompt_repo.path().join(".vscode").exists(), "ide=zed wrote .vscode");
        }
    }

    #[test]
    fn platform_failure_still_reports_the_baseline_and_errors() {
        let tmp = repo();
        let mut runner = |_: &platform::Options, _: &mut dyn Write, _: &mut dyn Write| {
            Err::<bool, Box<dyn std::error::Error>>("gh: not logged in".into())
        };
        let mut out = Vec::new();
        let err = execute(
            tmp.path(),
            &answers(Platform::GitHub, PlatformChoice::DryRun),
            false,
            &Templates::Embedded,
            &mut runner,
            &mut out,
            &mut Vec::new(),
        )
        .unwrap_err();
        assert_eq!(err.to_string(), "gh: not logged in");
        let out = String::from_utf8(out).unwrap();
        assert!(out.contains("wrote    repo baseline"), "{out}");
        assert!(out.contains("failed   platform settings on github: gh: not logged in"), "{out}");
    }

    #[test]
    fn ide_answer_is_recorded_for_init() {
        let tmp = repo();
        let mut a = answers(Platform::GitHub, PlatformChoice::Skip);
        a.ides = BTreeSet::new();
        run_new(tmp.path(), &a);
        let state =
            standards::state::StandardsState::load(&tmp.path().join(standards::state::STATE_FILE))
                .unwrap()
                .unwrap();
        assert_eq!(state.ide, Some(Vec::new()));
    }

    /// The handoff is optional, so an unreadable state file costs only the
    /// snapshot line and never an error.
    #[test]
    fn selections_survive_a_corrupt_state_file() {
        let tmp = repo();
        let a = answers(Platform::GitLab, PlatformChoice::Apply);
        std::fs::write(tmp.path().join(standards::state::STATE_FILE), "{ not: [yaml").unwrap();
        let s = selections(tmp.path(), &a);
        assert_eq!(s.snapshot, "");
        assert_eq!(s.ci, "gitlab");
        assert_eq!(s.slices, ["python", "shell"]);
        assert_eq!(s.ides, ["vscode", "zed"]);

        let fresh = repo();
        run_new(fresh.path(), &answers(Platform::GitHub, PlatformChoice::Skip));
        let s = selections(fresh.path(), &a);
        assert!(!s.snapshot.is_empty(), "a rendered baseline records its snapshot");
    }

    fn tree(root: &Path) -> Vec<(String, Vec<u8>)> {
        let mut out = Vec::new();
        let mut stack = vec![root.to_path_buf()];
        while let Some(dir) = stack.pop() {
            for e in std::fs::read_dir(&dir).unwrap() {
                let p = e.unwrap().path();
                let rel = p.strip_prefix(root).unwrap().to_string_lossy().into_owned();
                let meta = std::fs::symlink_metadata(&p).unwrap();
                if meta.is_symlink() {
                    out.push((
                        rel,
                        std::fs::read_link(&p).unwrap().into_os_string().into_encoded_bytes(),
                    ));
                } else if meta.is_dir() {
                    stack.push(p);
                } else {
                    out.push((rel, std::fs::read(&p).unwrap()));
                }
            }
        }
        out.sort();
        out
    }
}
