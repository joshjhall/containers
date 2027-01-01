# Automated Patch Release System

The automated patch release system handles version updates for dependencies with
zero manual intervention when tests pass.

## How It Works

### 1. Weekly Version Check (Scheduled)

Every Sunday at 2am UTC, the system:

- Checks for outdated versions of all tools (Python, Node, Rust, etc.)
- If updates are found:
  - Creates a new branch: `auto-patch/YYYYMMDD-HHMMSS`
  - Applies version updates to feature scripts
  - Bumps the patch version in Dockerfile and CHANGELOG
  - Commits and pushes the branch

### 2. Automatic CI Validation

The push to `auto-patch/*` triggers the full CI pipeline:

- Unit tests
- Shellcheck
- Secret scanning
- Docker image builds (all variants)
- Integration tests (all variants)
- Security scanning

### 3. Auto-Merge or Notify

**If CI passes** and nothing below calls for review:

- Auto-merges the branch to `main`
- Creates and pushes a version tag (e.g., `v1.2.3`)
- Sends a silent Pushover message that the tag exists and the release is building
- Deletes the auto-patch branch

**Held for review** (`hold/review-required` label, auto-merge disabled, a
comment explaining why). Review the PR, then merge it by hand with a merge
commit, as auto-patch does: `gh pr merge <number> --merge`. The tag and cleanup
then run as usual. Removing the label does not merge the PR, because no workflow
reacts to it. A PR is held when:

- **GPG key files changed**: an actual `.asc`/`.kbx`/`.gpg` file under
  `lib/gpg-keys/` changed. Metadata and date-stamp churn in those directories
  is ignored and does not hold.
- **Updates were skipped**: a detected update was not applied (no updater
  case, a refused pin shape, a failed rewrite). The PR body is built before
  updates run, so it would otherwise list a bump that never happened.

The generated commit's message carries the reasons as one line,
`Auto-Patch-Holds:`, listing the flags or `none`. `bin/lib/ci-gates.sh` writes
and reads it; the warning text around it is for people and can be reworded
freely. Commits pushed on top of the branch do not affect it. If the line is
missing, repeated or malformed, the job stops with a failure notification and
opens no PR (#792).

A minor Rust release is **not** a hold: auto-patch moves only the container's
default Rust, never the MSRV or the build toolchain. See the
[Rust version policy](../reference/rust-version-policy.md) (#1111).

**If CI fails:**

- Sends Pushover failure notification with details
- Preserves the branch for manual review
- Includes links to the failed workflow and branch

### 4. Luggage Catalog + Evidence (luggage-managed tools)

Some tools (currently Rust) are installed at build time by `luggage` against
the **vendored catalog** snapshot (`crates/luggage/testdata/catalog`). Two hooks
keep that catalog in step with version bumps:

- **Catalog update (branch creation):** when the patch bumps a luggage-managed
  tool, `update-versions.sh` calls `luggage catalog add-version <tool>@<version>`
  so the new version is resolvable in the same commit. Without this the image
  build fails with `no version of <tool> matches spec <version>`.
- **Evidence dispatch (post-merge):** after the patch merges, the post-merge job
  runs `bin/dispatch-evidence.sh`, which starts one `evidence-run.yml` run for the
  bumped luggage tools' new versions ([evidence-dispatch.md](evidence-dispatch.md)).

`evidence-run.yml` reads the **sibling `containers-db`** catalog and requires the
version to be published there. If it isn't yet (the hourly containers-db scanner
adds new versions independently), the dispatcher logs `evidence deferred …` and
exits cleanly — it never blocks the release. Evidence is then recorded on a later
run once the sibling catalog catches up.

## Pushover Notifications

The system sends notifications via Pushover for:

### Progress Notifications

- Title: "🏷️ v1.2.3 tagged, not released yet" or "⏳ v1.2.3 delayed, not released yet"
- Details: The release is still building, or is waiting for a GitHub runner
- Priority: Low (no sound)

### Success Notifications

- Title: "✅ v1.2.3 released"
- Details: Link to the published GitHub Release. Sent only once it exists
- Priority: Normal
- Sound: Default

### Failure Notifications

- Before the tag: "❌ Patch Release v1.2.3 … Failed" or "⚠️ … CI Failed", with
  what failed and links. The branch is preserved
- After the tag: "❌ v1.2.3 was NOT released", with the jobs that failed and the
  command to retry. See [Releasing](../development/releasing.md#finding-out-how-it-ended)
- Priority: High
- Sound: Persistent (requires acknowledgment)

## Setup

### Required GitHub Secrets

Add these secrets to your repository settings:

1. **PUSHOVER_TOKEN**

   - Your Pushover application API token
   - Get it from: `https://pushover.net/apps/build`
   - Example: `azGDORePK8gMaC0QOYAMyEEuzJnyUi`

1. **PUSHOVER_USER**

   - Your Pushover user key
   - Get it from: `https://pushover.net/`
   - Example: `uQiRzpo4DXghDmr9QzzfQu27cmVRsG`

1. **CI_APP_PRIVATE_KEY**

   - Private key of the GitHub App "Josh J. Hall - CI", which these workflows act
     as (`josh-j-hall-ci[bot]`). Each job mints its own one-hour token from it
     (`actions/create-github-app-token`) with only the permissions that job needs,
     and the token is revoked when the job ends. No personal access token is stored
   - Not `GITHUB_TOKEN`: what that pushes or merges starts no other workflow
   - The App needs Actions, Contents, Issues, Pull requests and Workflows: write.
     Workflows is for updaters that rewrite `.github/workflows/*.yml` (the
     trivy-action SHA pin, the Rust toolchain pins from #1039, the static ccache
     version + per-arch digests in `evidence-run.yml` from #1611): GitHub rejects
     those pushes without it
   - gitleaks bumps do **not** touch workflow files: CI reads the version from
     `lib/features/dev-tools.sh` and verifies it against `lib/checksums.json`
     (#1064)
   - Never set it by hand: it's written from 1Password and replaced every 90 days.
     `ci-app-proof.yml` proves a new key

### Setting Up Pushover

1. Create a Pushover account at `https://pushover.net`
1. Install the Pushover app on your phone/desktop
1. Create a new application for this repository:
   - Go to: `https://pushover.net/apps/build`
   - Name: "Container Build System" (or similar)
   - Description: "Automated patch release notifications"
   - Get your API Token
1. Add both secrets to GitHub:
   - Go to: Repository Settings → Secrets and variables → Actions
   - Add `PUSHOVER_TOKEN` with your API token
   - Add `PUSHOVER_USER` with your user key

## Manual Triggers

You can manually trigger a version check:

```bash
# Via GitHub CLI
gh workflow run auto-patch.yml

# Via GitHub UI
Actions → Automated Patch Releases → Run workflow
```

## Monitoring

### Successful Releases

Check your Pushover notifications for success messages. You can also:

- View tags: `git tag -l "v*"`
- Check releases: `https://github.com/your-org/containers/releases`

### Failed Releases

If a release fails:

1. You'll receive a Pushover notification with details
1. The `auto-patch/*` branch is preserved
1. Review the branch and failed workflow
1. Fix issues manually or delete the branch
1. The next scheduled run will try again

### Viewing Auto-Patch Branches

```bash
# List all auto-patch branches
git branch -r | grep auto-patch

# Checkout a specific branch for review
git fetch origin
git checkout auto-patch/20251026-020000
```

## Customization

### Changing Schedule

Edit `.github/workflows/auto-patch.yml`:

```yaml
schedule:
  - cron: "0 2 * * 0" # Sundays at 2am UTC
```

Common schedules:

- Daily: `0 2 * * *`
- Mondays only: `0 2 * * 1`
- First of month: `0 2 1 * *`

### Notification Priorities

In the workflow file, adjust priority levels:

- `0` = Normal priority
- `1` = High priority (bypasses quiet hours)
- `2` = Emergency (requires acknowledgment)

## Workflow Files

- `.github/workflows/auto-patch.yml` - Automated patch release system
- `.github/workflows/ci.yml` - Main CI/CD pipeline (runs on auto-patch branches and release tags)
- `.github/workflows/release-outcome.yml` - Reports whether a tag was really released, and retries when GitHub had no runner

## Benefits

1. **Zero-touch version updates** - No manual PR reviews needed
1. **Automatic validation** - Full CI runs before merge
1. **Fast notifications** - Know immediately if something breaks
1. **Preserved branches** - Failed patches kept for review
1. **Audit trail** - Version tags and commit history maintained

## Troubleshooting

### No Notifications Received

1. Check Pushover app is installed and logged in
1. Verify secrets are set correctly in GitHub
1. Check workflow runs for errors
1. Test Pushover manually: `https://pushover.net/`

### Branch Not Auto-Merging

1. Check the workflow run logs

1. Verify all CI jobs passed

1. Check repository permissions for GitHub Actions

1. Check branch protection on `main`. Protection is **decided but not yet
   applied** (#904); once it is, `main` will require the `Run Tests` and
   `PR Tier` contexts. `gh pr merge --auto` is designed to work with this: it
   waits for the required contexts, then merges. A patch PR that sits unmerged
   is normally waiting on a context, not blocked by protection —
   `just check-pr-checks <N>` says which.

   The agreed settings deliberately **do not** break this flow:
   `enforce_admins` is `false`, so `post-merge`'s `v*` tag push still lands;
   and no review is required, so the bot's own PRs are not waiting on a human
   approver. No bot commit reaches `main` unsigned or outside a PR (#1573):
   the `auto-patch/*` branch commit and the compatibility-matrix update are
   both created through the GitHub API (`bin/lib/github-api-commit.sh`,
   GraphQL `createCommitOnBranch`), which GitHub signs, so `main` can add
   `required_signatures`. The matrix update is its own auto-merging PR from
   `chore/compat-matrix-v<version>` rather than a direct push. Tags are still
   created with `git tag` and are not covered by a branch ruleset.
   Whoever applies protection should watch the next scheduled release run to
   confirm, and re-verify this flow first if either setting is tightened later.
   See
   [ci-cd-issues.md](../troubleshooting/ci-cd-issues.md) § *GitHub Actions: PR
   shows zero checks* for the applied settings and the recovery command.

### Version Check Not Running

1. Check the schedule cron expression
1. Verify workflow is enabled in GitHub Actions
1. Manually trigger to test: `gh workflow run auto-patch.yml`
