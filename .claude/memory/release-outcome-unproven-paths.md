---
name: release-outcome-unproven-paths
description: "Two release paths had not run live as of 2027-01-01: the retry after a macOS runner shortage, and the signed polyglot SBOM; check both at the next v* tag"
type: project
metadata:
  node_type: memory
  type: project
  modified: 2027-01-01T06:30:00Z
---

Two release paths have only tests behind them so far:

- **The automatic retry after a runner shortage** (`release-outcome.yml`, #2089).
  It re-runs the tag's CI with a token from the CI App, which has Actions: write.
  Both macOS builds of v4.24.2 got a runner, so no retry was needed.
- **`polyglot`'s SBOM attestation** (#2115). Its request was 29.0 MB and public
  Rekor rejects anything over 24 MiB, so a smaller copy is attested now. That
  worked for all 18 base images on 2026-12-31, but `polyglot` is only signed by a
  release. Releases up to v4.24.2 have no SBOM attestation for it.

Proven by v4.24.2 (2026-12-31): `Sign Images` hands its files to
`Create Release`, `cosign verify` works by tag, the release is announced only
after it is published, and the CI App can do every step from patch branch to tag.

**Why:** a tag runs the workflow files it contains, and `workflow_run` only uses
the copy on main, so neither path could be tried from a PR.

**How to apply:** after the next `v*` tag, check that `image-digests.txt` says
"provenance + SBOM" for `polyglot`, and that the release has 21 assets (12
stibbons files, 4 SBOMs, 4 provenance files, `image-digests.txt`). After the next
macOS shortage, check that a second run attempt started by itself. Delete this
memory once both have worked. macOS shortages can outlast the 10 attempts: the
one on 2026-12-23 lasted over 8 hours. Related:
[[ci-stays-on-github-hosted-runners]], [[zero-checks-is-not-green]].
