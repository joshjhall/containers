# GitHub Actions Pinning Policy

Every GitHub Action this repo uses is pinned to a full commit SHA. This is
defense-in-depth against supply-chain tampering: a mutable tag (`@v3`,
`@v0.36.0`, `@stable`) can be force-pushed to point at a different commit —
accidentally, or via an upstream account/repo compromise — so a workflow starts
executing different code **with no diff in this repository**. The
`evidence-run.yml` workflow is the sharpest case, because its runs have access
to `secrets.CONTAINERS_DB_PAT`.

Filed as issue #650, surfaced by the adversarial pre-PR review on #641 (PR #649).
Until #2081, GitHub's own actions (`actions/*`, `github/*`) were exempt.

## Policy

| Reference                                 | Requirement                                |
| ----------------------------------------- | ------------------------------------------ |
| Any action, GitHub's own included         | Full 40-hex commit SHA + `# vX.Y.Z` comment |
| `dtolnay/rust-toolchain`                  | Full 40-hex commit SHA + `# stable branch` |
| Local (`./.github/…`)                     | None: it is this repo's own code           |

This applies to `.github/workflows/` and `.github/actions/`.

## Format

Pin to the full 40-character commit SHA with a trailing human-readable version
comment:

```yaml
uses: docker/setup-qemu-action@c7c53464625b32c7a7e944ae62b3e17d2b600130 # v3.7.0
```

The comment is not decorative — it is the only human-readable record of which
version the SHA corresponds to, and the CI guard (below) requires it. `dprint`
normalizes the spacing before `#` to a single space, so write it that way.

### Notes on specific pins

- **`dtolnay/rust-toolchain@<sha> # stable branch`** — the one exception to the
  version comment. This action publishes no `vX.Y.Z` release and selects the Rust
  channel from a *branch* (`stable`). The pinned SHA is
  the tip of the `stable` branch at pin time; its `action.yml` keeps
  `default: stable`, so input-less usages still install live stable at runtime.
  Only the action's own code is frozen — the toolchain it installs is not.
- **`pascalgn/automerge-action`** — the workflow previously referenced
  `pascalgn/merge-action`, a GitHub rename that survives only as a redirect. The
  pin uses the canonical `pascalgn/automerge-action` name so the SHA resolves
  without relying on the redirect.
- **Floating majors → real releases** — where a repo's `@v2`/`@v3` major tag
  pointed *ahead* of its latest semver release (e.g. `Swatinem/rust-cache@v2`),
  the pin targets the last tagged release commit (`v2.9.1`), not the moving
  major-tag head.

## Updating a pin

Pins are bumped by hand for now, except `aquasecurity/trivy-action`, which the
weekly auto-patch updates. How to keep the rest current is an open decision:
[#2100](https://github.com/joshjhall/containers/issues/2100).

To bump an action:

1. Resolve the new SHA for the desired tag:

   ```bash
   gh api repos/<owner>/<repo>/commits/<tag> --jq '.sha'
   ```

1. Replace the SHA in the `uses:` line and update the `# version` comment to
   match the tag.

1. Run `just test` (the guard test below runs under `./tests/run_unit_tests.sh`).

## CI guard

`tests/unit/action-pinning.sh` enforces this policy on every CI run (via
`./tests/run_unit_tests.sh`, invoked from `.github/workflows/ci.yml`). It fails
if any `uses:` line lacks the SHA or its version comment, or is written in a
form the guard does not recognise (quoted, inline map, `docker://`). A new
unpinned action therefore cannot land silently.
