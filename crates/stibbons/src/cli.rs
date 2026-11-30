//! `clap` argument types for the `stibbons` CLI.
//!
//! This is the parser's surface only. `stibbons` is a binary crate with no
//! `lib.rs`, so every `pub` here is crate-visible at most — the markers exist
//! so `main`'s dispatch and the [`crate::commands`] bodies can name these
//! types, never to expose a public API.
//!
//! The dispatch that consumes these types lives in `main`; the command bodies
//! live under [`crate::commands`].

use std::path::PathBuf;

use clap::{Parser, Subcommand};

use crate::{agent, labels, services};

/// Stibbons - Container build system orchestrator.
///
/// Scaffolds devcontainer configurations and manages container builds.
/// (Successor to igor, rewritten in Rust.)
#[derive(Parser, Debug)]
#[command(name = "stibbons", version = env!("STIBBONS_VERSION"), about, long_about = None)]
pub struct Cli {
    /// Enable verbose output.
    #[arg(short, long, global = true)]
    pub verbose: bool,

    #[command(subcommand)]
    pub command: Option<Commands>,
}

#[derive(Subcommand, Debug)]
pub enum Commands {
    /// Initialize a new project with an interactive wizard.
    Init {
        /// Skip the wizard and read selections from an existing `.igor.yml`.
        #[arg(long)]
        non_interactive: bool,

        /// Path to an `.igor.yml` config file (required with `--non-interactive`).
        #[arg(long)]
        config: Option<PathBuf>,
    },

    /// Bootstrap a new repo's foundation: choose language slices, CI host,
    /// IDEs and the platform settings, then render the repo baseline and show
    /// (or apply) the host settings. Every prompt has a flag; without a
    /// terminal, missing `--lang` / `--ide` (or `--ci` when the `origin`
    /// remote cannot tell) is an error. The devcontainer stays with `init`,
    /// which reuses the IDE answer.
    New {
        /// Language slices (comma-separated, e.g. `shell,python`; `none` for
        /// core only).
        #[arg(long, value_name = "LANGS", value_delimiter = ',')]
        lang: Option<Vec<String>>,

        /// The CI host: `github` or `gitlab`. Default: the `origin` remote's host.
        #[arg(long, value_name = "PLATFORM")]
        ci: Option<String>,

        /// IDEs (comma-separated: `vscode`, `zed`, or `none`).
        #[arg(long, value_name = "IDES", value_delimiter = ',')]
        ide: Option<Vec<String>>,

        /// Platform settings: `dry-run` (show the diff; the default), `apply`
        /// (write them to the host), or `skip` (do not contact the host).
        #[arg(long, value_name = "MODE", value_parser = crate::wizard::new_project::PlatformChoice::parse)]
        platform: Option<crate::wizard::new_project::PlatformChoice>,

        /// Continue in Claude Code afterwards (`yes` or `no`). Default: ask on a
        /// terminal, otherwise `no`. librarian is never installed without a
        /// confirmation on a terminal.
        #[arg(long, value_name = "YES|NO", value_parser = clap::builder::BoolishValueParser::new())]
        claude: Option<bool>,

        /// Never prompt, even on a terminal.
        #[arg(long)]
        non_interactive: bool,

        /// Overwrite locally modified baseline files.
        #[arg(long)]
        force: bool,

        #[command(flatten)]
        templates: TemplatesArg,
    },

    /// Add one or more features to an existing project and re-render.
    Add {
        /// Feature IDs to add (e.g. `python`, `docker`).
        #[arg(required = true, value_name = "FEATURE")]
        features: Vec<String>,

        /// Also add the `<feature>_dev` companion of each feature.
        #[arg(long)]
        dev: bool,

        /// Preview the changes without writing any files.
        #[arg(long)]
        dry_run: bool,

        /// Overwrite generated files even if they were modified locally.
        #[arg(long)]
        force: bool,
    },

    /// Remove one or more features from an existing project and re-render.
    Remove {
        /// Feature IDs to remove (e.g. `python`, `docker`).
        #[arg(required = true, value_name = "FEATURE")]
        features: Vec<String>,

        /// Also remove features that transitively depend on the target(s).
        #[arg(long)]
        cascade: bool,

        /// Remove only the `<feature>_dev` companion, keeping the runtime feature.
        #[arg(long)]
        dev_only: bool,

        /// Preview the changes without writing any files.
        #[arg(long)]
        dry_run: bool,

        /// Overwrite generated files even if they were modified locally.
        #[arg(long)]
        force: bool,
    },

    /// Re-generate devcontainer files from `.igor.yml` after a containers
    /// version bump or config change.
    ///
    /// Re-renders every generated file using the current templates and the
    /// selections stored in `.igor.yml`. Files modified locally are skipped
    /// unless `--force` is given.
    Update {
        /// Overwrite generated files even if they were modified locally.
        #[arg(long)]
        force: bool,
    },

    /// Manage agent containers (build, start, stop, connect).
    Agent {
        #[command(subcommand)]
        command: agent::AgentCommands,
    },

    /// Manage per-agent git worktrees (create, remove, list, sync) with compose
    /// mounts.
    Worktree {
        #[command(subcommand)]
        command: agent::worktree::WorktreeCommands,
    },

    /// Manage service containers (start, stop, status, reset).
    Services {
        #[command(subcommand)]
        command: services::ServicesCommands,
    },

    /// Manage issue-tracker labels defined in skill `metadata.yml` files.
    Labels {
        #[command(subcommand)]
        command: LabelsCommand,
    },

    /// Configure the repository: bare `setup` syncs issue-tracker labels;
    /// `setup standards` applies/checks the repo baseline.
    ///
    /// An umbrella for repo setup. Bare `stibbons setup` runs `labels sync`
    /// (its original behavior); further steps hang off it as subcommands.
    Setup(SetupArgs),

    /// Print the stibbons version (and containers version, when detectable).
    Version,

    /// List all available container features.
    Features {
        /// Output format: `table` (default) or `markdown`.
        #[arg(long, default_value = "table")]
        format: String,
    },

    /// Show enabled features and generated-file health (exit 1 on drift).
    Status,
}

/// `labels` subcommands.
#[derive(Subcommand, Debug)]
pub enum LabelsCommand {
    /// Create/update the tracker's labels to match skill metadata (never deletes).
    Sync(SyncArgs),
}

/// `stibbons setup [SUBCOMMAND]`. With no subcommand, the flattened
/// [`SyncArgs`] drive a label sync, so `stibbons setup --dry-run` keeps working.
#[derive(clap::Args, Debug)]
#[command(args_conflicts_with_subcommands = true)]
pub struct SetupArgs {
    #[command(subcommand)]
    pub command: Option<SetupCommand>,

    #[command(flatten)]
    pub sync: SyncArgs,
}

/// `setup` subcommands.
#[derive(Subcommand, Debug)]
pub enum SetupCommand {
    /// Apply or check the repo baseline (lint, hooks, tests, CI) from the
    /// librarian `repo-baseline` templates.
    Standards {
        #[command(subcommand)]
        command: StandardsCommand,
    },

    /// Show, apply or check the host settings no repo file carries (merge
    /// settings, default-branch ruleset or protected branch, labels), from the
    /// containers-db platform spec. Prints the diff only unless `--apply`.
    Platform(PlatformArgs),
}

/// `stibbons setup platform [check] [--ci github|gitlab] [--apply]`.
#[derive(clap::Args, Debug)]
#[command(args_conflicts_with_subcommands = true)]
pub struct PlatformArgs {
    #[command(subcommand)]
    pub command: Option<PlatformCommand>,

    #[command(flatten)]
    pub ci: CiArg,

    /// Write the changes to the host. Without it, only the diff is printed.
    #[arg(long)]
    pub apply: bool,
}

/// `setup platform` subcommands.
#[derive(Subcommand, Debug)]
pub enum PlatformCommand {
    /// Report host settings that differ from the spec (exit 1 on drift).
    Check {
        #[command(flatten)]
        ci: CiArg,

        /// Pass even when a section cannot be read (HTTP 403/404, e.g. a
        /// GitLab tier without approval rules). By default it fails.
        #[arg(long)]
        allow_unverified: bool,
    },
}

/// Shared `--ci` flag for `setup platform`.
#[derive(clap::Args, Debug)]
pub struct CiArg {
    /// The host: `github` or `gitlab`. Default: the `origin` remote's host.
    #[arg(long, value_name = "PLATFORM")]
    pub ci: Option<String>,
}

/// `setup standards` subcommands.
#[derive(Subcommand, Debug)]
pub enum StandardsCommand {
    /// Write the baseline files; never overwrites a locally edited file
    /// without `--force`.
    Init {
        /// Language slices to apply (comma-separated, e.g. `shell,python`).
        /// Default: the previous selection, else detected from the repo.
        #[arg(long, value_name = "LANGS", value_delimiter = ',')]
        lang: Option<Vec<String>>,

        /// CI platforms to generate (comma-separated: `github`, `gitlab`).
        /// Default: the previous selection, else the `origin` remote's host.
        #[arg(long, value_name = "PLATFORMS", value_delimiter = ',')]
        ci: Option<Vec<String>>,

        /// Editor configs to generate (comma-separated: `vscode`, `zed`, or
        /// `none` for neither). Default: the previous selection, else both.
        #[arg(long, value_name = "IDES", value_delimiter = ',')]
        ide: Option<Vec<String>>,

        /// Overwrite locally modified or accepted files.
        #[arg(long)]
        force: bool,

        /// Show what would be written without writing anything.
        #[arg(long)]
        dry_run: bool,

        #[command(flatten)]
        templates: TemplatesArg,
    },

    /// Report missing, modified, or stale baseline files (exit 1 on drift).
    Check {
        #[command(flatten)]
        templates: TemplatesArg,
    },

    /// Record reviewed local edits so `check` stops flagging them.
    Accept {
        /// Baseline files to accept. Default: every modified one.
        paths: Vec<String>,

        #[command(flatten)]
        templates: TemplatesArg,
    },
}

/// Shared `--templates-dir` flag for `setup standards`.
#[derive(clap::Args, Debug)]
pub struct TemplatesArg {
    /// Read templates from this `repo-baseline/templates` directory instead of
    /// the copy built into stibbons.
    #[arg(long, value_name = "DIR")]
    pub templates_dir: Option<PathBuf>,
}

/// Shared flags for `labels sync` and `setup`.
#[derive(clap::Args, Debug)]
pub struct SyncArgs {
    /// Show the planned changes without applying them.
    #[arg(long)]
    pub dry_run: bool,

    /// Override platform auto-detection (`github` or `gitlab`).
    #[arg(long, value_name = "PLATFORM")]
    pub platform: Option<String>,

    /// Skill directory to scan for `metadata.yml` (repeatable). When omitted,
    /// the in-repo template skills and `/opt/librarian/plugins` are scanned.
    #[arg(long, value_name = "DIR")]
    pub skills_dir: Vec<PathBuf>,
}

impl SyncArgs {
    /// Build [`labels::SyncOptions`] from the parsed flags, validating
    /// `--platform`.
    pub fn into_options(self) -> Result<labels::SyncOptions, Box<dyn std::error::Error>> {
        let platform = self.platform.as_deref().map(labels::parse_platform_flag).transpose()?;
        Ok(labels::SyncOptions { dry_run: self.dry_run, platform, skills_dirs: self.skills_dir })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn verify_cli() {
        use clap::CommandFactory;
        Cli::command().debug_assert();
    }

    #[test]
    fn verify_init_subcommand() {
        use clap::CommandFactory;
        let cmd = Cli::command();
        let init = cmd.get_subcommands().find(|s| s.get_name() == "init");
        assert!(init.is_some(), "init subcommand should exist");
    }

    #[test]
    fn verify_add_subcommand() {
        use clap::CommandFactory;
        let cmd = Cli::command();
        let add = cmd.get_subcommands().find(|s| s.get_name() == "add");
        assert!(add.is_some(), "add subcommand should exist");
    }

    #[test]
    fn verify_remove_subcommand() {
        use clap::CommandFactory;
        let cmd = Cli::command();
        let remove = cmd.get_subcommands().find(|s| s.get_name() == "remove");
        assert!(remove.is_some(), "remove subcommand should exist");
    }

    #[test]
    fn verify_update_subcommand() {
        use clap::CommandFactory;
        let cmd = Cli::command();
        let update = cmd.get_subcommands().find(|s| s.get_name() == "update");
        assert!(update.is_some(), "update subcommand should exist");
    }

    #[test]
    fn verify_update_force_flag() {
        use clap::CommandFactory;
        let cmd = Cli::command();
        let update = cmd
            .get_subcommands()
            .find(|s| s.get_name() == "update")
            .expect("update subcommand should exist");
        let has_force = update.get_arguments().any(|a| a.get_id() == "force");
        assert!(has_force, "update should expose a --force flag");
    }

    #[test]
    fn verify_agent_subcommand() {
        use clap::CommandFactory;
        let cmd = Cli::command();
        let agent = cmd
            .get_subcommands()
            .find(|s| s.get_name() == "agent")
            .expect("agent subcommand should exist");
        // Every ported agent subcommand should be wired up.
        let names: Vec<&str> = agent.get_subcommands().map(clap::Command::get_name).collect();
        for want in ["build", "start", "stop", "restart", "status", "logs", "connect"] {
            assert!(names.contains(&want), "agent should expose `{want}` (have {names:?})");
        }
    }

    #[test]
    fn verify_introspection_subcommands() {
        use clap::CommandFactory;
        let cmd = Cli::command();
        let names: Vec<&str> = cmd.get_subcommands().map(clap::Command::get_name).collect();
        for want in ["version", "features", "status"] {
            assert!(names.contains(&want), "should expose `{want}` (have {names:?})");
        }
    }

    #[test]
    fn features_format_defaults_to_table() {
        use clap::CommandFactory;
        let cmd = Cli::command();
        let features = cmd
            .get_subcommands()
            .find(|s| s.get_name() == "features")
            .expect("features subcommand should exist");
        let format = features
            .get_arguments()
            .find(|a| a.get_id() == "format")
            .expect("--format arg should exist");
        let default = format.get_default_values().first().and_then(|v| v.to_str());
        assert_eq!(default, Some("table"), "--format should default to table");
    }

    #[test]
    fn verify_services_subcommand() {
        use clap::CommandFactory;
        let cmd = Cli::command();
        let services = cmd
            .get_subcommands()
            .find(|s| s.get_name() == "services")
            .expect("services subcommand should exist");
        let names: Vec<&str> = services.get_subcommands().map(clap::Command::get_name).collect();
        for want in ["start", "stop", "status", "reset"] {
            assert!(names.contains(&want), "services should expose `{want}` (have {names:?})");
        }
    }

    #[test]
    fn verify_services_stop_clean_flag() {
        use clap::CommandFactory;
        let cmd = Cli::command();
        let stop = cmd
            .get_subcommands()
            .find(|s| s.get_name() == "services")
            .and_then(|s| s.get_subcommands().find(|c| c.get_name() == "stop").cloned())
            .expect("services stop subcommand should exist");
        assert!(
            stop.get_arguments().any(|a| a.get_id() == "clean"),
            "services stop should expose a --clean flag"
        );
    }
}
