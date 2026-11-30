//! `stibbons setup standards` — apply and check the repo baseline.
//!
//! The baseline (hooks, linter configs, justfile, test runner, tool installer,
//! GitHub/GitLab CI, docs and platform stubs) is containers-db's repo-baseline
//! scaffold (`baseline/templates/`). It is compiled in through the
//! `repo-baseline` git dependency, pinned to a full containers-db commit SHA in
//! the workspace `Cargo.toml` (#1649), so this works on a host with no
//! checkout; `--templates-dir` points at another copy.
//!
//! - [`init`] renders the manifest for the selected slices/CI and writes it,
//!   never clobbering a user-edited file without `--force`. Create-only
//!   targets (`once`, `link`) are written only when absent and never
//!   overwritten, even with `--force`.
//! - [`check`] re-renders and reports drift: a missing file, a locally modified
//!   one, or an unedited one the current templates would change (stale).
//!   Create-only targets are never drift, and a snapshot change since `init`
//!   is reported on its own line.
//! - [`accept()`] records a reviewed local edit (the templates' `# per-repo:`
//!   lines exist to be edited) so `check` stops flagging it.
//!
//! State lives in [`state::STATE_FILE`], independent of `.igor.yml`.

mod accept;
pub mod detect;
mod fsutil;
pub mod manifest;
pub mod state;
mod templates;
mod write;

use std::collections::BTreeSet;
use std::io::Write;
use std::path::{Path, PathBuf};

use containers_common::generate::hash_bytes;

pub use accept::accept;
use accept::classify_all;
use fsutil::{ensure_no_symlink, exists_no_follow, read_if_exists};
use manifest::{Ci, Ide, Manifest, Mode, RenderedFile, Targets};
use state::{STATE_FILE, StandardsState};
pub use templates::Templates;
pub use write::error_chain;
use write::{StateSaveAfterWrite, report_targets, write_targets};

/// Inputs to [`init`].
#[derive(Debug, Clone)]
pub struct InitOptions {
    /// Repository root.
    pub root: PathBuf,
    /// Explicit language slices (`--lang`); `None` = stored, then detected.
    pub langs: Option<Vec<String>>,
    /// Explicit CI platforms (`--ci`); `None` = stored, then `origin_ci`.
    pub ci: Option<Vec<String>>,
    /// CI platform inferred from the `origin` remote, used when neither `--ci`
    /// nor a stored selection exists. GitHub when `None`.
    pub origin_ci: Option<Ci>,
    /// Explicit IDEs (`--ide`; `none` selects none); `None` = stored, then
    /// every IDE.
    pub ide: Option<Vec<String>>,
    /// Overwrite locally modified (or accepted) files.
    pub force: bool,
    /// Report the plan without writing anything.
    pub dry_run: bool,
    /// Template source.
    pub templates: Templates,
}

/// What `init` does (or would do) to one target.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InitAction {
    /// Absent on disk; written.
    Created,
    /// Unedited since stibbons wrote it; rewritten with new template bytes.
    Updated,
    /// Already identical to the rendered bytes.
    Unchanged,
    /// Locally modified (or pre-existing with no record); left alone.
    Skipped,
    /// A user edit recorded by `accept`; left alone.
    Accepted,
    /// Would have been skipped/accepted, but `--force` overwrote it.
    Forced,
    /// A create-only (`once`/`link`) target that already exists: the user's
    /// now, left alone even with `--force`.
    Kept,
    /// A `link` target this platform cannot create (no symlinks off Unix);
    /// left for the user rather than aborting the rest of the render.
    Unsupported,
}

impl InitAction {
    const fn writes(self) -> bool {
        matches!(self, Self::Created | Self::Updated | Self::Forced)
    }

    const fn verb(self) -> &'static str {
        match self {
            Self::Created => "created",
            Self::Updated => "updated",
            Self::Unchanged => "unchanged",
            Self::Skipped => "skipped (locally modified; --force to overwrite)",
            Self::Accepted => "kept (accepted local edit; --force to overwrite)",
            Self::Forced => "overwritten (--force)",
            Self::Kept => "kept (create-only; already exists)",
            Self::Unsupported => {
                "skipped (symlinks are not supported here; create this link yourself)"
            }
        }
    }
}

/// Drift state of one target, as reported by [`check`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FileState {
    /// Matches the rendered templates.
    Ok,
    /// Matches a user edit recorded by `accept`.
    Accepted,
    /// Absent on disk.
    Missing,
    /// Differs from what stibbons wrote, and was not accepted.
    Modified,
    /// Unedited, but the current templates render different bytes.
    Stale,
    /// A create-only (`once`/`link`) target that exists: the user's, whatever
    /// it now holds.
    Kept,
    /// A create-only target that is absent. Not drift — it is the user's to
    /// delete — but `init` would create it again.
    Absent,
}

impl FileState {
    /// Whether this state counts as drift (non-zero exit).
    #[must_use]
    pub const fn is_drift(self) -> bool {
        matches!(self, Self::Missing | Self::Modified | Self::Stale)
    }
}

/// Outcome of [`check`].
#[derive(Debug, Clone)]
pub struct CheckReport {
    /// Per-target state, in manifest order.
    pub files: Vec<(String, FileState)>,
}

impl CheckReport {
    /// Whether any target drifted.
    #[must_use]
    pub fn drift(&self) -> bool {
        self.files.iter().any(|(_, s)| s.is_drift())
    }
}

/// Apply the baseline: render, classify each target against disk and the
/// recorded state, write what is safe to write, and save the state.
///
/// # Errors
///
/// Returns an error on an invalid manifest, an unknown `--lang`/`--ci`, an
/// unreadable state file, a target reached through a symlink, or a write
/// failure. Validation happens before any file is written. A write or chmod
/// failure still saves the state, recording the targets written so far, so a
/// re-run after fixing the cause does not mistake them for user edits. A file
/// left truncated by a failed write is not recorded and reads as modified;
/// `--force` resolves that. The per-target report on `out` is printed after
/// the writes, so on failure it marks the failed target and every later one it
/// never reached instead of claiming them created/updated; the returned
/// [`write::InitWriteError`] keeps the underlying [`std::io::Error`] as its `source()`.
/// A state save that fails after every target was written returns a
/// [`write::StateSaveAfterWrite`] saying so, chained to the save error.
pub fn init(opts: &InitOptions, out: &mut impl Write) -> Result<(), Box<dyn std::error::Error>> {
    let state_path = opts.root.join(STATE_FILE);
    let old = StandardsState::load(&state_path)?;
    let manifest = opts.templates.manifest()?;

    let slices = resolve_slices(opts, old.as_ref(), &manifest)?;
    let ci = resolve_ci(opts.ci.as_deref(), old.as_ref(), opts.origin_ci)?;
    let ide = resolve_ide(opts.ide.as_deref(), old.as_ref())?;
    let targets = Targets { ci, ide };
    let rendered = manifest.render(&slices, &targets, &opts.templates)?;

    let empty = StandardsState::new();
    let prev = old.as_ref().unwrap_or(&empty);
    let mut actions = Vec::with_capacity(rendered.len());
    for file in &rendered {
        actions.push(classify_init(&opts.root, file, prev, opts.force)?);
    }

    // Refuse before touching anything if any write or chmod — or the state
    // file save — would go through a symlink.
    for (file, action) in rendered.iter().zip(&actions) {
        if touches(file, *action) {
            ensure_no_symlink(&opts.root, &file.target)?;
        }
    }
    // `save` re-checks, but refusing here keeps a linked state file from
    // costing a partial write of the baseline first.
    if !opts.dry_run {
        ensure_no_symlink(&opts.root, STATE_FILE)?;
    }

    writeln!(
        out,
        "Repo baseline ({}): slices [{}], ci [{}], ide [{}]{}",
        opts.templates.label(),
        join(slices.iter().map(String::as_str)),
        join(targets.ci.iter().map(|c| c.as_str())),
        join(targets.ide.iter().map(|i| i.as_str())),
        if opts.dry_run { " — dry run, nothing written" } else { "" }
    )?;

    if opts.dry_run {
        return report_targets(out, &rendered, &actions, prev, None);
    }

    let mut new = StandardsState::new();
    new.source = opts.templates.label();
    new.snapshot = opts.templates.snapshot().unwrap_or_default().to_string();
    new.slices = slices.into_iter().collect();
    new.ci = targets.ci.iter().map(|c| c.as_str().to_string()).collect();
    new.ide = Some(targets.ide.iter().map(|i| i.as_str().to_string()).collect());
    seed_state(&mut new, prev, &rendered, &actions);

    // Save on failure too: the state then records exactly what is on disk, so
    // a re-run (after fixing the cause) recognizes the files this run already
    // wrote instead of reporting them as user edits.
    if let Err((stopped_at, mut e)) = write_targets(&opts.root, &rendered, &actions, &mut new) {
        e.save = new.save(&opts.root).err();
        // Best effort: the write error is the one to surface, not a broken pipe.
        let _ = report_targets(out, &rendered, &actions, prev, Some(stopped_at));
        return Err(Box::new(e));
    }
    // Every target is on disk now, so report them even if the save fails.
    let saved = new.save(&opts.root);
    report_targets(out, &rendered, &actions, prev, None)?;
    saved.map_err(StateSaveAfterWrite)?;

    let skipped = actions.iter().filter(|a| matches!(a, InitAction::Skipped)).count();
    writeln!(out, "\nWrote {STATE_FILE}.")?;
    let gone = unrendered(prev, &rendered);
    if !gone.is_empty() {
        writeln!(
            out,
            "No longer selected, left on disk (delete if unwanted): {}",
            join(gone.iter().map(|t| t.as_str()))
        )?;
    }
    if skipped > 0 {
        writeln!(
            out,
            "{skipped} file(s) differ from the baseline and were left alone: review them, then \
             `stibbons setup standards accept` or re-run with --force."
        )?;
    }
    writeln!(
        out,
        "Next: edit every `# per-repo:` line, record those edits with \
         `stibbons setup standards accept`, then `lefthook install`."
    )?;
    Ok(())
}

/// Re-render with the recorded selection and classify every target.
///
/// # Errors
///
/// Returns an error when there is no state file (run `init` first), it cannot
/// be parsed, or the templates fail to render.
pub fn check(
    root: &Path,
    templates: &Templates,
    out: &mut impl Write,
) -> Result<CheckReport, Box<dyn std::error::Error>> {
    let (state, rendered) = load_and_render(root, templates)?;
    let report = classify_all(root, &state, &rendered)?;

    // A moved pin is its own fact, apart from any file being edited: the
    // per-file lines below say which targets it changed (stale).
    if let Some(now) = templates.snapshot()
        && !state.snapshot.is_empty()
        && state.snapshot != now
    {
        writeln!(
            out,
            "note: templates moved on since init: containers-db {} -> {}",
            short_sha(&state.snapshot),
            short_sha(now)
        )?;
    } else if state.source != templates.label() {
        writeln!(
            out,
            "note: init used templates from `{}`; checking against `{}`",
            state.source,
            templates.label()
        )?;
    }
    let ide = stored_ide(&state)?;
    writeln!(
        out,
        "Repo baseline: slices [{}], ci [{}], ide [{}]",
        state.slices.join(", "),
        state.ci.join(", "),
        join(ide.iter().map(|i| i.as_str()))
    )?;
    for (target, s) in &report.files {
        let line = match s {
            FileState::Ok => format!("  ✓ {target}"),
            FileState::Accepted => format!("  ✓ {target} (accepted local edit)"),
            FileState::Missing => format!("  ✗ {target} (missing)"),
            FileState::Modified => format!("  ! {target} (modified)"),
            FileState::Stale => format!("  ~ {target} (stale: templates changed; re-run init)"),
            FileState::Kept => format!("  ✓ {target} (create-only; yours to edit)"),
            FileState::Absent => {
                format!("  - {target} (create-only; absent, init would create it)")
            }
        };
        writeln!(out, "{line}")?;
    }
    if report.drift() {
        writeln!(
            out,
            "\nDrift detected. `stibbons setup standards init` restores missing/stale files; \
             `stibbons setup standards accept` records reviewed local edits."
        )?;
    } else {
        writeln!(out, "\nRepo baseline is up to date.")?;
    }
    Ok(report)
}

/// Seed the new state with what is true on disk *before* any write: an
/// unchanged target already holds the rendered bytes; every other target keeps
/// its previous provenance/accepted hash, so a write that never happens leaves
/// the old record intact. [`write_targets`] upgrades each entry it writes.
fn seed_state(
    new: &mut StandardsState,
    prev: &StandardsState,
    rendered: &[RenderedFile],
    actions: &[InitAction],
) {
    for (file, action) in rendered.iter().zip(actions) {
        let t = &file.target;
        // Create-only targets are never compared against a render again, so
        // they carry no provenance or accepted hash.
        if file.mode.create_only() {
            continue;
        }
        if *action == InitAction::Unchanged {
            new.files.insert(t.clone(), hash_bytes(&file.content));
            continue;
        }
        // Skipped/Accepted are never overwritten: keeping the hashes lets a
        // later run still recognize the user's edit as theirs, and keeps an
        // accepted edit accepted.
        if let Some(h) = prev.files.get(t) {
            new.files.insert(t.clone(), h.clone());
        }
        if let Some(h) = prev.accepted.get(t) {
            new.accepted.insert(t.clone(), h.clone());
        }
    }
    // A target the new selection no longer renders (an IDE or CI platform
    // dropped) is left on disk untouched; keep its record, so re-selecting it
    // later still recognizes stibbons' bytes (update, not skip) and an
    // accepted edit stays accepted. `check`/`accept` only walk the render, so
    // the carried entries never read as drift.
    for t in unrendered(prev, rendered) {
        if let Some(h) = prev.files.get(t) {
            new.files.insert(t.clone(), h.clone());
        }
        if let Some(h) = prev.accepted.get(t) {
            new.accepted.insert(t.clone(), h.clone());
        }
    }
}

/// Targets `prev` records that `rendered` no longer includes, sorted.
fn unrendered<'a>(prev: &'a StandardsState, rendered: &[RenderedFile]) -> Vec<&'a String> {
    let now: BTreeSet<&str> = rendered.iter().map(|f| f.target.as_str()).collect();
    let mut gone: Vec<&String> = prev
        .files
        .keys()
        .chain(prev.accepted.keys())
        .filter(|t| !now.contains(t.as_str()))
        .collect();
    gone.sort();
    gone.dedup();
    gone
}

/// Load the required state file and render its recorded selection.
fn load_and_render(
    root: &Path,
    templates: &Templates,
) -> Result<(StandardsState, Vec<RenderedFile>), Box<dyn std::error::Error>> {
    let state = StandardsState::load(&root.join(STATE_FILE))?.ok_or_else(|| {
        format!("no {STATE_FILE} found; run `stibbons setup standards init` first")
    })?;
    let manifest = templates.manifest()?;
    let slices: BTreeSet<String> = state.slices.iter().cloned().collect();
    let targets = Targets { ci: parse_ci(&state.ci)?, ide: stored_ide(&state)? };
    let rendered = manifest.render(&slices, &targets, templates)?;
    Ok((state, rendered))
}

/// Classify one target for `init`. Same semantics as
/// [`containers_common::generate::classify_file`] (missing → create, unedited
/// → update, otherwise skip unless forced), on raw bytes, plus the accepted-edit
/// case.
fn classify_init(
    root: &Path,
    file: &RenderedFile,
    prev: &StandardsState,
    force: bool,
) -> Result<InitAction, Box<dyn std::error::Error>> {
    if file.mode.create_only() {
        let present = exists_no_follow(&root.join(&file.target))?;
        return Ok(classify_create_only(file.mode, present, SYMLINKS_SUPPORTED));
    }
    let Some(disk) = read_if_exists(&root.join(&file.target))? else {
        return Ok(InitAction::Created);
    };
    let disk_hash = hash_bytes(&disk);
    if disk_hash == hash_bytes(&file.content) {
        return Ok(InitAction::Unchanged);
    }
    if prev.accepted.get(&file.target) == Some(&disk_hash) {
        return Ok(if force { InitAction::Forced } else { InitAction::Accepted });
    }
    if prev.files.get(&file.target) == Some(&disk_hash) {
        return Ok(InitAction::Updated);
    }
    Ok(if force { InitAction::Forced } else { InitAction::Skipped })
}

fn resolve_slices(
    opts: &InitOptions,
    old: Option<&StandardsState>,
    manifest: &Manifest,
) -> Result<BTreeSet<String>, Box<dyn std::error::Error>> {
    let known = manifest.language_slices();
    let chosen: BTreeSet<String> = match (&opts.langs, old) {
        (Some(langs), _) => {
            langs.iter().map(|s| s.trim().to_string()).filter(|s| !s.is_empty()).collect()
        }
        (None, Some(s)) => s.slices.iter().cloned().collect(),
        (None, None) => detect::detect_slices(&opts.root, &known),
    };
    if let Some(bad) = chosen.iter().find(|s| !known.contains(*s)) {
        return Err(format!(
            "unknown language '{bad}' (known: {})",
            join(known.iter().map(String::as_str))
        )
        .into());
    }
    Ok(chosen)
}

fn resolve_ci(
    flag: Option<&[String]>,
    old: Option<&StandardsState>,
    origin: Option<Ci>,
) -> Result<BTreeSet<Ci>, Box<dyn std::error::Error>> {
    if let Some(values) = flag {
        let ci = parse_ci(values)?;
        if ci.is_empty() {
            return Err("--ci needs at least one of: github gitlab".into());
        }
        return Ok(ci);
    }
    if let Some(s) = old
        && !s.ci.is_empty()
    {
        return parse_ci(&s.ci);
    }
    Ok(BTreeSet::from([origin.unwrap_or(Ci::GitHub)]))
}

fn parse_ci(values: &[String]) -> Result<BTreeSet<Ci>, Box<dyn std::error::Error>> {
    values
        .iter()
        .map(|v| v.trim())
        .filter(|v| !v.is_empty())
        .map(|v| {
            Ci::parse(v)
                .ok_or_else(|| format!("unknown CI platform '{v}' (known: github gitlab)").into())
        })
        .collect()
}

/// `--ide`, else the stored selection, else every IDE (`render.sh`'s default).
fn resolve_ide(
    flag: Option<&[String]>,
    old: Option<&StandardsState>,
) -> Result<BTreeSet<Ide>, Box<dyn std::error::Error>> {
    match (flag, old) {
        (Some(values), _) => {
            // An empty `--ide` (an unset shell variable) must not silently
            // turn editor configs off for every later run: say `none`.
            if values.iter().all(|v| v.trim().is_empty()) {
                return Err("--ide needs at least one of: vscode zed none".into());
            }
            parse_ide(values)
        }
        (None, Some(s)) => stored_ide(s),
        (None, None) => Ok(Ide::ALL.into_iter().collect()),
    }
}

/// The IDEs a state file selects. A state file with no `ide` key predates
/// IDE support (#1764) and gets the default, every IDE.
fn stored_ide(state: &StandardsState) -> Result<BTreeSet<Ide>, Box<dyn std::error::Error>> {
    state.ide.as_deref().map_or_else(|| Ok(Ide::ALL.into_iter().collect()), parse_ide)
}

/// Parse `--ide` values. `none` names no IDE (so `--ide none` selects none),
/// as in `render.sh`; an empty list also selects none.
fn parse_ide(values: &[String]) -> Result<BTreeSet<Ide>, Box<dyn std::error::Error>> {
    let mut ide = BTreeSet::new();
    for v in values.iter().map(|v| v.trim()).filter(|v| !v.is_empty() && *v != "none") {
        ide.insert(
            Ide::parse(v).ok_or_else(|| format!("unknown IDE '{v}' (known: vscode zed none)"))?,
        );
    }
    Ok(ide)
}

/// Whether `init` will modify `file` on disk: write its bytes, or (for an
/// unchanged script) re-apply the executable bit a checkout can drop. The
/// symlink guard and the chmod both key on this, so they cannot diverge.
fn touches(file: &RenderedFile, action: InitAction) -> bool {
    action.writes() || (file.executable && action == InitAction::Unchanged)
}

/// Whether this platform can create the symlinks `link` targets need:
/// unprivileged symlinks are a Unix feature (Windows needs Developer Mode).
const SYMLINKS_SUPPORTED: bool = cfg!(unix);

/// `init`'s action for a create-only (`once`/`link`) target. Anything at the
/// path — even a dangling symlink — makes it the user's ([`InitAction::Kept`]);
/// an absent link where symlinks are unsupported is
/// [`InitAction::Unsupported`], so the rest of the render still runs.
/// Pure, so every platform's branch is unit-tested on any host.
const fn classify_create_only(mode: Mode, present: bool, symlinks: bool) -> InitAction {
    if present {
        InitAction::Kept
    } else if matches!(mode, Mode::Link) && !symlinks {
        InitAction::Unsupported
    } else {
        InitAction::Created
    }
}

/// The first 12 hex digits of a commit SHA, for display.
fn short_sha(sha: &str) -> &str {
    sha.get(..12).unwrap_or(sha)
}

fn join<'a>(items: impl Iterator<Item = &'a str>) -> String {
    let v: Vec<&str> = items.collect();
    if v.is_empty() { "none".to_string() } else { v.join(", ") }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn create_only_classification_covers_every_platform() {
        use InitAction::{Created, Kept, Unsupported};
        for (mode, present, symlinks, want) in [
            (Mode::Once, false, true, Created),
            (Mode::Once, false, false, Created),
            (Mode::Once, true, true, Kept),
            (Mode::Link, false, true, Created),
            (Mode::Link, false, false, Unsupported),
            (Mode::Link, true, false, Kept),
            (Mode::Link, true, true, Kept),
        ] {
            assert_eq!(
                classify_create_only(mode, present, symlinks),
                want,
                "{mode:?} present={present} symlinks={symlinks}"
            );
        }
    }

    fn strings(items: &[&str]) -> Vec<String> {
        items.iter().map(|s| (*s).to_string()).collect()
    }

    #[test]
    fn parse_ide_matches_render_sh_shapes() {
        let ide = |v: &[&str]| parse_ide(&strings(v)).unwrap();
        assert_eq!(ide(&["none"]), BTreeSet::new());
        assert_eq!(ide(&[]), BTreeSet::new());
        // `render.sh` skips `none` inside a list, so `none,zed` is zed.
        assert_eq!(ide(&["none", "zed"]), BTreeSet::from([Ide::Zed]));
        assert_eq!(ide(&[" zed ", ""]), BTreeSet::from([Ide::Zed]));
        assert_eq!(ide(&["zed", "vscode", "zed"]), BTreeSet::from(Ide::ALL));
        let err = parse_ide(&strings(&["zed", "emacs"])).unwrap_err().to_string();
        assert_eq!(err, "unknown IDE 'emacs' (known: vscode zed none)");
    }

    #[test]
    fn resolve_ide_precedence_and_empty_flag() {
        let mut stored = StandardsState::new();
        stored.ide = Some(strings(&["zed"]));
        let legacy = StandardsState::new();
        let all: BTreeSet<Ide> = Ide::ALL.into_iter().collect();
        assert_eq!(resolve_ide(None, None).unwrap(), all);
        assert_eq!(resolve_ide(None, Some(&legacy)).unwrap(), all);
        assert_eq!(resolve_ide(None, Some(&stored)).unwrap(), BTreeSet::from([Ide::Zed]));
        let flag = strings(&["vscode"]);
        assert_eq!(resolve_ide(Some(&flag), Some(&stored)).unwrap(), BTreeSet::from([Ide::VsCode]));
        for empty in [strings(&[""]), strings(&[" ", ""]), Vec::new()] {
            let err = resolve_ide(Some(&empty), Some(&stored)).unwrap_err().to_string();
            assert_eq!(err, "--ide needs at least one of: vscode zed none", "{empty:?}");
        }
    }

    #[test]
    fn unrendered_targets_keep_their_records() {
        let mut prev = StandardsState::new();
        prev.files.insert("kept".into(), "h1".into());
        prev.files.insert(".vscode/settings.json".into(), "h2".into());
        prev.accepted.insert(".vscode/extensions.json".into(), "h3".into());
        let rendered = vec![RenderedFile {
            target: "kept".into(),
            content: b"x".to_vec(),
            executable: false,
            mode: Mode::Tracked,
        }];
        assert_eq!(
            unrendered(&prev, &rendered),
            [".vscode/extensions.json", ".vscode/settings.json"]
        );
        let mut new = StandardsState::new();
        seed_state(&mut new, &prev, &rendered, &[InitAction::Created]);
        assert_eq!(new.files.get(".vscode/settings.json").map(String::as_str), Some("h2"));
        assert_eq!(new.accepted.get(".vscode/extensions.json").map(String::as_str), Some("h3"));
    }

    #[test]
    fn unsupported_link_is_reported_not_written() {
        assert!(!InitAction::Unsupported.writes());
        assert_eq!(
            InitAction::Unsupported.verb(),
            "skipped (symlinks are not supported here; create this link yourself)"
        );
    }
}
