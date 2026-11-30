# stibbons setup platform

Some baseline settings live only on the host: no file in the repository can
carry them. `stibbons setup platform` shows, applies and checks those settings
from containers-db's platform spec (`baseline/platform/`):

| Host   | Settings                                                                                                                                             |
| ------ | ---------------------------------------------------------------------------------------------------------------------------------------------------- |
| GitHub | repository merge settings (squash only, delete branch on merge); a `default-branch` ruleset that requires the `merge-gate` check; the label set      |
| GitLab | project merge settings (pipeline must succeed, discussions resolved); a protected default branch (`push: no_access`); a `default` approval rule; the label set |

The spec compiles into stibbons through the `repo-baseline` crate at the
`Cargo.toml` rev, the same pin `setup standards` renders its templates from.
That is why the GitHub ruleset and the CI template's `merge-gate` job always
come from one containers-db commit.

## Commands

```bash
stibbons setup platform                    # print the per-setting diff; never writes (exit 0)
stibbons setup platform --apply            # write the diff to the host
stibbons setup platform check              # exit 1 on drift (CI-usable)
stibbons setup platform check --allow-unverified  # ...but pass on sections the host hides
stibbons setup platform --ci gitlab        # pick the host instead of reading `origin`
```

The host is taken from `--ci`. Without it, stibbons uses the host of the
`origin` remote, as `setup standards` does to pick CI. If neither works, the
command stops and asks for `--ci`.

All host access goes through `gh api` / `glab api` and `gh label` /
`glab label`, using whatever account those CLIs are logged in as. If the CLI is
missing or not logged in, the command fails with a clear error before it
changes anything.

## Output

Each setting gets one row:

```text
Platform: github (spec: containers-db baseline/platform)
  DRIFT     repository: allow_merge_commit: true -> false
  OK        repository: allow_squash_merge
  MISSING   ruleset default-branch (will be created)
  PER-REPO  ruleset default-branch: rules.pull_request.required_approving_review_count = 2 (per-repo; not managed)
  DRIFT     label status/blocked: color: B60205 -> E99695
```

An `UNVERIFIED` row is a section the host would not show (HTTP 403 or 404):
GitHub rulesets on a plan without them, GitLab approval or push rules on a tier
without them, or a token that cannot read them. It is not drift, but it is not
verified either. `check` fails on it unless you pass `--allow-unverified`, and
no summary line claims the host matches the spec while a section is unread.

`DRIFT` and `MISSING` rows are drift. `check` exits 1 when there is any, and
`--apply` closes it. A second `--apply` prints `Host matches the spec. Nothing
to apply.` and makes no writes.

## Per-repo settings

A spec line with a trailing `# per-repo` comment is a per-repo choice:

- GitHub `required_approving_review_count`
- GitLab `merge_method` and `approvals_required`

stibbons shows these as `PER-REPO` rows and never reports them as drift. On an
existing resource it never overwrites them. It writes the spec value only when
it creates the ruleset or approval rule.

## What `--apply` changes

- **GitHub repository**: a `PATCH` with only the drifted keys.
- **GitHub ruleset**: created if absent. stibbons reads one page of 100
  rulesets; a repository with 100 or more is an error rather than a guess,
  since a missed `default-branch` would be created twice. An existing one is updated in place, and
  rules the spec does not name stay as they are. Under the spec's `rules:`,
  `true` means the rule must be present, a mapping means it must be present
  with at least those parameters, and `false` means it must be absent.
  `required_signatures: required` adds the `required_signatures` rule;
  `optional` leaves signing alone.
- **GitLab project**: a `PUT` with only the drifted keys.
- **GitLab protected branch** (`DEFAULT_BRANCH` is the project's default
  branch): created if absent. GitLab Free cannot edit access levels in place,
  so a push or merge access-level change unprotects the branch and then
  protects it again. If the second step fails with a 429 or 5xx, it is
  retried once. A 409 on that retry means the first attempt landed, but only
  if the branch now shows exactly the spec's push and merge role levels; then
  apply carries on. If it still fails, stibbons restores the protection it read
  while planning (role levels, `allow_force_push`, code-owner approval, the
  unprotect role). Changes made on the host since then are not kept. The error
  lists what it restored and what it could not: user, group or deploy-key
  grants; extra role levels (only one per list can be sent, so the most
  restrictive is restored: `no_access` if present, else the highest; unprotect
  never gets `no_access`, which GitLab rejects there); and an unprotect list
  with no role level, where GitLab's default applies.
  A push or merge list with no role level is restored as `no_access`, so it
  fails closed instead of taking GitLab's broader default. If the restore gets
  a 409 while the branch shows the spec's levels, an earlier attempt had
  landed, and apply carries on with a warning. It then re-reads the branch,
  because a failed call may still have landed: the error says the branch is
  unprotected only when the host shows it unprotected, or when the restore
  failed and the branch cannot be read. A restore the host accepted but does
  not show is reported as not restored. A change to `allow_force_push` alone
  is a plain `PATCH`.
  Every grant counts, not just the role level: a user, group or deploy-key
  grant beside `no_access` is drift. The access-level reset removes it, and
  the apply log says how many grants it removed, and how many extra
  unprotect role levels it dropped (only the highest is sent back). Settings the spec does not
  manage (code-owner approval, the role allowed to unprotect) are carried
  across the reset. Every mode warns before that
  reset that the branch is briefly unprotected.
- **GitLab approval rule / push rule**: these are paid-tier features. If
  reading them returns 403 or 404, the section is `UNVERIFIED` and nothing is
  written to it.
- **Labels**: created or updated, never deleted.

A 403 on a write means the token cannot change repository settings. GitHub
needs Administration: write, and GitLab needs the Maintainer role. The error
message says which one is missing.

## The merge-gate guard

The GitHub ruleset requires a status check named `merge-gate`. stibbons looks
for it as a job id or job `name:` in `.github/workflows/*.yml`. If no job
provides it, every mode prints a warning before it applies anything, because
that ruleset would block every merge. Run `stibbons setup standards init` first
to render the CI that defines the job.

## Labels

`labels.yml` is the platform label vocabulary: `type/*`, `severity/*`,
`effort/*` and `status/*`. `setup platform` writes only these labels, through
the same `gh label` / `glab label` backend as `stibbons labels sync`.

When `labels.yml` and a skill `metadata.yml` define the same label name,
**`labels.yml` wins**. `labels sync` uses the spec's color and description for
that label, so neither command undoes the other. Labels that only skills
define are still synced by `labels sync`. Labels that only `labels.yml` defines
are created by `setup platform`, not by `labels sync`.

## Spec versions

Each spec file carries `version: 1`. If stibbons finds a version it does not
know, it refuses before making any host call and names the file and the
version. Upgrade stibbons to read a newer spec.
