# stibbons new

`stibbons new` lays down a new repository's foundation in one run, with no
agent. It asks four questions, renders the repo baseline
([`setup standards init`](stibbons-setup-standards.md)), then shows or applies
the host settings ([`setup platform`](stibbons-setup-platform.md)), and
summarizes what it wrote and what it skipped. Last, it offers to
[continue in Claude Code](#continue-in-claude-code).

The devcontainer is still `stibbons init`'s job. `new` records your IDE answer,
and `init` reuses it, so a bootstrap asks the IDE question only once.

## Commands

```bash
stibbons new                                   # ask every question (needs a terminal)
stibbons new --lang shell,python --ci github --ide vscode,zed
stibbons new --lang python --ci gitlab --ide none --platform apply
stibbons new --non-interactive --lang shell --ide zed   # never prompt
stibbons new --lang python --ci github --ide zed --claude no   # no handoff
```

## Questions and flags

Each question has a flag. When you pass a flag, `new` does not ask that
question.

| Question           | Flag                        | Without a terminal                    |
| ------------------ | --------------------------- | ------------------------------------- |
| Language slices    | `--lang shell,python`       | required (`none` for core only)       |
| CI host            | `--ci github\|gitlab`       | the `origin` remote's host, else required |
| IDEs               | `--ide vscode,zed\|none`    | required                              |
| Platform settings  | `--platform dry-run\|apply\|skip` | `dry-run`                       |
| Continue in Claude Code | `--claude yes\|no`     | `no` (`yes` prints the prompt)        |

- **Language slices**: the prompt lists every slice in the baseline manifest,
  with the slices detected from the repo's files already selected.
- **CI host**: picks the CI files and the host for the platform settings. The
  prompt starts on the `origin` remote's host.
- **IDEs**: picks the `ide=` rows of the baseline (`.vscode/`, `.zed/`). The
  answer is saved as `ide:` in `.stibbons-standards.yml`, and `stibbons init`
  later uses it for the `customizations` blocks in `devcontainer.json`.
- **Platform settings**: `dry-run` (the default) prints the diff against the
  host and writes nothing. `apply` writes the settings to the host. You get
  `apply` only by passing `--platform apply`, or by choosing it in the prompt
  and then confirming. `skip` does not contact the host at all.

`new` prompts only when stdin is a terminal and `--non-interactive` is not set.
In any other case, if a required answer is missing, `new` stops before writing
anything, with an error that names the missing flag:

```text
Error: no terminal to ask on and --ide was not given; pass --ide (vscode, zed, vscode,zed or none)
```

The prompted path and the flag path produce the same answers, and `new` runs
the same code on them. Given the same answers, both write identical files.

## Continue in Claude Code

The baseline is generic. Tailoring it to the project (deployment targets,
extra slices, release flow, the README and `CLAUDE.md` stubs) takes a
conversation, so `new` can hand the repo to librarian's repo-setup skill. If
the platform pass failed, `new` exits with that error and skips this step.

1. If `claude` is not on `PATH`, `new` says so, prints the starting prompt to
   use by hand, and exits 0. A missing `claude` is not an error. On Windows
   only `claude.exe` counts. An npm shim cannot be launched directly, so it is
   treated as missing.
1. If stdin and stdout are not both a terminal (even with `--claude yes`),
   `new` prints the starting prompt instead of launching an interactive
   session, and exits 0. It checks and installs nothing.
1. If the librarian marketplace or the `dev-core@librarian` plugin is missing,
   `new` asks before it runs `claude plugin marketplace add joshjhall/librarian`
   or `claude plugin install dev-core@librarian`. If the plugin is installed
   but disabled, it asks before it runs `claude plugin enable
   dev-core@librarian`. If you answer no, or `--non-interactive` rules out
   asking, `new` installs nothing, prints those commands, and exits 0 without
   launching.
1. Otherwise `new` runs `claude` in the repo root. The session opens with
   `/dev-core:repo-setup` and your answers: the slices, CI host, IDEs, what
   happened to the platform settings, and the containers-db snapshot the
   baseline was rendered from.

If `claude` cannot report its plugins, `new` prints the install commands and
exits 0 without launching. `new` recognizes an existing librarian marketplace
by its name, `librarian`, so a marketplace you registered from a local checkout
or a pinned ref is used as-is. The starting prompt's wording is provisional
until librarian's repo-setup skill documents its own (joshjhall/librarian#1267).
That sync is tracked in #1848.

## Afterwards

```bash
stibbons setup standards check   # the baseline new wrote: no drift
stibbons setup platform --apply  # if you ran the default dry run
stibbons init                    # the devcontainer; reuses the IDE answer
```

`stibbons init` takes the IDE answer from `project.ides` in `.igor.yml` if it is
set there. If not, it uses the `ide:` answer `new` saved. If neither exists,
the `init` wizard asks the question, and `init --non-interactive` renders both
blocks, as it did before this answer was shared.
