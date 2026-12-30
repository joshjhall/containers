# Releasing

This document describes the release process for the Container Build System.

## Overview

Releases are managed through the `bin/release.sh` script, which automates:

- Version bumping (semantic versioning)
- CHANGELOG.md generation (using git-cliff)
- Updating version references across the codebase
- Providing git commands for tagging and publishing

## Quick Start

```bash
# Patch release (4.0.0 -> 4.0.1)
./bin/release.sh patch

# Minor release (4.0.0 -> 4.1.0)
./bin/release.sh minor

# Major release (4.0.0 -> 5.0.0)
./bin/release.sh major

# Specific version
./bin/release.sh 4.1.0
```

## Release Script Options

```bash
./bin/release.sh [OPTIONS] [major|minor|patch|VERSION]

Options:
  --force                Force version update even if same
  --skip-changelog       Skip CHANGELOG.md generation
  --non-interactive      Skip confirmation prompts (for CI/CD)
  --auto-commit          Automatically commit changes
  --auto-tag             Automatically create git tag
  --auto-push            Automatically push to remote
  --auto-github-release  No effect: CI publishes the release for the tag
  --full-auto            Enable all auto flags (commit, tag, push)

Examples:
  ./bin/release.sh patch                    # Bump patch version
  ./bin/release.sh --non-interactive minor  # Run without prompts
  ./bin/release.sh --skip-changelog 4.1.0   # Manual changelog
  ./bin/release.sh --full-auto minor        # Complete automated release
```

## What Gets Updated

The release script automatically updates:

1. **VERSION** - The version file read by CI/CD
1. **Dockerfile** - Version comment at the top
1. **tests/framework.sh** - Test framework version constant
1. **CHANGELOG.md** - Generated from git commits (unless `--skip-changelog`)

## CHANGELOG Generation

The changelog is automatically generated using
[git-cliff](https://git-cliff.org/), which:

- Parses conventional commit messages
- Groups changes by type (Added, Fixed, Changed, etc.)
- Generates links to compare releases
- Preserves manual edits in the "Unreleased" section

### Commit Message Format

For best changelog results, use conventional commit format:

```text
feat: Add new feature
fix: Fix bug in golang-dev
docs: Update README
ci: Enable all test variants
chore: Update dependencies
```

Scoped commits (`chore(release):`, `docs(memory):`, `feat(igor):`, …) are
validated against an allowlist in `.conform.yaml`, enforced by the
lefthook `commit-msg` hook. The release script emits `chore(release):` —
already in the allowlist. To add a new scope, open a PR editing
`.conform.yaml`; entries are anchored regexes (`^name$`), and the comment
block above the `scopes:` list explains the curation principle and an
upstream gotcha to avoid.

### Manual CHANGELOG Edits

The "Unreleased" section can be manually edited. When you run the release
script, git-cliff will:

- Generate new sections from git history
- Preserve your manual additions
- Create proper version sections and links

## Complete Release Process

### 1. Prepare the Release

```bash
# Run the release script
./bin/release.sh patch

# Review the changes
git diff
```

### 2. Commit and Tag

```bash
# Commit all changes
git add -A
git commit -m "chore(release): Release version 4.0.1"

# Create annotated tag
git tag -a v4.0.1 -m "Release version 4.0.1"
```

### 3. Push to GitHub

```bash
# Push commits
git push origin main

# Push tag (triggers CI/CD release workflow)
git push origin v4.0.1
```

### 4. CI/CD Automation

When you push a tag (e.g., `v4.0.1`), GitHub Actions will:

1. **Run the Rust tests on Linux, macOS and Windows.** Nothing below happens
   until all three pass (#2075). If GitHub had no free macOS runner, the run
   fails without publishing anything and is
   [retried automatically](#finding-out-how-it-ended).

1. **Build the published container variants** (the `build` job matrix in
   `.github/workflows/ci.yml`):

   - minimal
   - python-dev
   - node-dev
   - polyglot

   The heavier variants (cloud-ops, rust-golang, r-dev, java-dev, production)
   are parked during the v5 transition (#508) and are not published. The
   comment on that matrix explains how to re-enable one.

1. **Push images to GitHub Container Registry**, tagged `<git-tag>-<variant>`:

   - `ghcr.io/joshjhall/containers:v4.0.1-minimal`
   - `ghcr.io/joshjhall/containers:v4.0.1-python-dev`
   - `ghcr.io/joshjhall/containers:v4.0.1-node-dev`
   - `ghcr.io/joshjhall/containers:v4.0.1-polyglot`

   Pushes to `main` also update the rolling `<variant>-latest` tags, for
   example `ghcr.io/joshjhall/containers:minimal-latest`.

1. **Build the stibbons binaries** (`release-binaries.yml`, called by `ci.yml`),
   once every image is pushed.

1. **Sign and attest the images** with Cosign (the `Sign Images` job), and
   generate the SBOMs, digests and provenance files. This doesn't wait for the
   binaries, so images are signed even if those failed.

1. **Publish the GitHub Release** (`bin/publish-github-release.sh`), only if the
   binaries and the signing both succeeded; otherwise `Create Release` is
   skipped. A published release can't be changed, so the script
   fills a draft, checks that it has the notes and every file, and publishes it
   last.

#### Finding out how it ended

A pushed tag is not a release. When the tag's CI run ends,
`release-outcome.yml` checks whether the GitHub Release exists and sends a
Pushover message:

| Message | Meaning |
| ------- | ------- |
| ✅ released | Published, and CI passed |
| ⏳ delayed, not released yet | GitHub had no free runner; it retries by itself |
| ⚠️ released, but CI failed | The release is public, but another job failed |
| ❌ was NOT released | Needs you: a real failure, or no runner in 10 attempts |
| ⚠️ release status unknown | The check itself failed; look at the run |

It retries only when a missing runner is the sole cause, about every 45 minutes
for up to 10 attempts. A failing test or build is never retried. The re-run uses
a token minted from the CI App, which needs permission to write Actions.

#### If the release step fails

Nothing was published; at most a draft is left. Retry with
`gh run rerun <run-id> --failed`, which finishes that draft. Re-running a
finished release is safe: the script only checks it.

If the script says the tag is **already published and can't be amended**, the
release is missing the files it lists, or has files CI didn't make. That can't
be repaired; cut a new patch release.

If it says the tag **points at** another commit than **the files were built
from**, the tag was moved after the run started. Don't retry that run: delete
the draft if there is one, and cut a new patch release.

#### Rehearsing a release

After changing the publish script or either workflow, rehearse on your branch:

```bash
gh workflow run release-binaries.yml --ref <branch> -f rehearse=true
```

This builds the real binaries, attaches them and stand-in SBOM, digest and
provenance files to a draft named `rehearsal-<run-id>-<attempt>`, checks it, and
deletes it. It never publishes and creates no tag. Afterwards, confirm that this
prints nothing:

```bash
gh api --paginate 'repos/joshjhall/containers/releases?per_page=100' \
  --jq '.[] | select(.draft) | .tag_name'
```

Publishing itself can't be rehearsed here, because the result would be public
and permanent. To try it, run the script with `GH_REPO` set to a scratch
repository that has immutable releases enabled, and `RELEASE_SHA` to the commit
its tag points at.

## Versioning Strategy

We follow [Semantic Versioning 2.0.0](https://semver.org/):

- **MAJOR** (X.0.0): Breaking changes, incompatible API changes
- **MINOR** (x.X.0): New features, backwards-compatible
- **PATCH** (x.x.X): Bug fixes, backwards-compatible

### Examples

- **Patch** (4.0.0 → 4.0.1): Fix golang-dev linker issue
- **Minor** (4.0.0 → 4.1.0): Add Java language support
- **Major** (4.0.0 → 5.0.0): Change base image to Ubuntu

## Installing git-cliff

The release script will automatically install git-cliff if not found. You can
also install it manually:

```bash
# Using cargo (recommended)
cargo install git-cliff

# Using pre-built binary (Linux/macOS)
curl -sL https://github.com/orhun/git-cliff/releases/download/v2.8.0/git-cliff-2.8.0-x86_64-unknown-linux-gnu.tar.gz | tar xz
sudo mv git-cliff-*/git-cliff /usr/local/bin/

# Using Homebrew (macOS)
brew install git-cliff
```

## Manual CHANGELOG Updates

If you prefer to update the changelog manually:

```bash
# Skip automatic generation
./bin/release.sh --skip-changelog patch

# Edit CHANGELOG.md manually
vim CHANGELOG.md

# Then commit and tag as usual
```

## CI/CD Integration

For automated releases from CI/CD:

```bash
# Non-interactive mode (no prompts)
./bin/release.sh --non-interactive patch
```

This is useful for:

- Automated version bumps
- Scheduled releases
- Integration with other automation tools

## Hotfix Releases

For urgent fixes:

```bash
# Create hotfix branch
git checkout -b hotfix/critical-fix

# Make your fix and commit
git commit -am "fix: Critical security issue"

# Create patch release
./bin/release.sh patch

# Commit and tag
git add -A
git commit -m "chore(release): Hotfix version 4.0.1"
git tag -a v4.0.1 -m "Hotfix version 4.0.1"

# Push to trigger release
git push origin main
git push origin v4.0.1
```

## Security Releases

For releases focused on security improvements, follow these guidelines:

### When to Create a Security Release

Create a security-focused release when:

- Adding checksum verification to downloads
- Implementing GPG signature verification
- Fixing security vulnerabilities
- Adding security scanning (Trivy, Gitleaks)
- Hardening container configurations
- Addressing supply chain security

### Security Release Process

```bash
# For minor security improvements (patch)
./bin/release.sh patch

# For significant security features (minor)
./bin/release.sh minor

# Example: v4.5.0 added comprehensive checksum verification
./bin/release.sh minor
```

### Document Security Work

When creating a security release:

1. **Reference security documentation**:

   - Link to `docs/security-hardening.md` for roadmap items
   - Update `docs/reference/security-checksums.md` if adding verification
   - Document in CHANGELOG.md under "Security" or "Added" sections

1. **Example CHANGELOG entry** (from v4.5.0):

   ```markdown
   ### Added

   - Add checksum verification utilities for supply chain security
   - Add SHA256 checksum verification to golang.sh
   - Add GPG signature verification to AWS CLI v2 installation

   ### Documentation

   - Add SECURITY.md with vulnerability reporting procedures
   - Update checksum verification inventory
   ```

1. **Security release commit message**:

   ```bash
   git commit -m "chore(release): Release version 4.5.0

   Security improvements:
   - Complete checksum verification for all downloads (Phases 10-13)
   - Add GPG signature verification for AWS CLI
   - Document supply chain security measures

   See CHANGELOG.md for full details."
   ```

### Checklist for Security Releases

Before releasing security improvements:

- [ ] All security features tested in CI/CD
- [ ] Security documentation updated (SECURITY.md, security-hardening.md)
- [ ] CHANGELOG.md includes security improvements
- [ ] Related issues in security-hardening.md marked complete
- [ ] Tests cover new security features
- [ ] No security secrets in git history

### Example: v4.5.0 Security Release

Version 4.5.0 demonstrates a comprehensive security release:

**What was included**:

- Phases 10-13 of checksum verification (all downloads now verified)
- Dynamic checksum fetching for version flexibility
- GPG signature verification for AWS CLI
- Security documentation updates

**How it was released**:

```bash
# After completing all security work
./bin/release.sh minor  # 4.4.0 -> 4.5.0

# Review changes
git diff

# Commit with security context
git add -A
git commit -m "chore(release): Release version 4.5.0"

# Tag and push
git tag -a v4.5.0 -m "Release version 4.5.0 - Complete supply chain security"
git push origin main
git push origin v4.5.0
```

**CHANGELOG.md automatically captured**:

- 39 security-related commits
- References to docs/reference/security-checksums.md
- Links to security-hardening.md roadmap

### Security Hotfixes

For urgent security fixes:

```bash
# Create security hotfix branch
git checkout -b hotfix/security-CVE-2024-XXXX

# Make the fix
git commit -am "fix: Address CVE-2024-XXXX in tool installation"

# Patch release (highest priority)
./bin/release.sh patch

# Commit and tag
git add -A
git commit -m "chore(release): Security hotfix version 4.5.1

Fixes CVE-2024-XXXX by updating tool verification.

Security advisory: [link if public]"

git tag -a v4.5.1 -m "Security hotfix version 4.5.1"

# Push immediately
git push origin main
git push origin v4.5.1
```

### Related Security Documentation

- [Security Policy](../SECURITY.md) - Vulnerability reporting
- [Security Hardening Roadmap](../security-hardening.md) - Planned improvements
- [Checksum Verification](../reference/security-checksums.md) - Implementation guide
- [Troubleshooting: Security Issues](../troubleshooting/network-issues.md)

## Troubleshooting

### git-cliff Installation Fails

If automatic installation fails:

```bash
# Install manually
cargo install git-cliff

# Or skip changelog generation
./bin/release.sh --skip-changelog patch
```

### Version Already Exists

```bash
# Force update (use with caution)
./bin/release.sh --force 4.0.1
```

### Uncommitted Changes

The script warns about uncommitted changes but doesn't block. Best practice:

```bash
# Stash changes before releasing
git stash

# Run release
./bin/release.sh patch

# Apply stash after
git stash pop
```

## Related Documentation

- [Automated Patch Releases](../operations/automated-releases.md) - Weekly automation
- [CI/CD Pipeline](../.github/workflows/ci.yml) - GitHub Actions configuration
- [Keep a Changelog](https://keepachangelog.com/) - Changelog format
- [Semantic Versioning](https://semver.org/) - Version numbering
- [git-cliff Documentation](https://git-cliff.org/) - Changelog generation tool
