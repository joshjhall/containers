# Evidence dispatch

Companion to [evidence-runs.md](evidence-runs.md): what starts an evidence run
besides a push, a PR and the nightly schedule.

Two scripts do, and each starts **one run for all its cells** (#2110). They pass
`evidence-run.yml` a `cells` input, a JSON list of `{tool, version, tuple}`,
which becomes that run's matrix and one containers-db PR. They used to start a
run per cell. Those runs share a concurrency group, so most of an 18-tuple
rebuild was cancelled unnoticed. By hand, either fill in the single-cell inputs
or pass a list:

```bash
gh workflow run evidence-run.yml -f dry_run=true -f cells='[
  {"tool":"rust","version":"1.95.0","tuple":"debian-13-amd64"},
  {"tool":"rust","version":"1.95.0","tuple":"alpine-3.24-arm64"}]'
```

## Dispatching evidence on a version bump

When the auto-patch pipeline bumps a luggage-managed tool's `ARG <TOOL>_VERSION`
on `main`, the post-merge job runs
[`bin/dispatch-evidence.sh`](../../bin/dispatch-evidence.sh). Rather than firing
one hardcoded tuple, the dispatcher **enumerates the matrix**: it reads the new
version's `support_matrix` from containers-db and dispatches one
`evidence-run.yml` run holding every cell in

```text
support_matrix `supported` cells  ∩  available published base tuples
```

so a bump evidences every cell the version actually claims — never silently
shipping unverified `supported` claims (#645).

**Available-tuples source of truth.** The "available" half of the intersection
is the local `base-images/<os>/<os_version>/<arch>/Dockerfile` tree — the same
canonical set [`base-images/README.md`](../../base-images/README.md) defines and
[`build-base-images.yml`](../../.github/workflows/build-base-images.yml) builds
from. A `support_matrix` row with no `os_version` (a wildcard claim) is realized
through whichever concrete available tuples it covers; a claim for a tuple with
no published base image simply drops out of the intersection.

**Only runnable cells fire.** A claimed tuple with no base image drops out of
the intersection, so the dispatcher fires exactly the cells that can actually
run. An empty intersection logs `no supported tuples available` and dispatches
nothing, exiting cleanly rather than erroring.

**Cross-repo deferral + idempotency still apply.** If containers-db has not yet
published `tools/<slug>/versions/<version>.json`, the dispatcher logs a clean
defer and skips the tool (the hourly containers-db scanner adds the version
independently, and the next trigger picks it up). The ingest layer's
`(os, os_version, arch, image_digest)` dedup key keeps re-runs idempotent end to
end — see [Merge policy](evidence-runs.md#merge-policy).

**`EVIDENCE_TUPLE` is a manual single-tuple override.** Left unset (the
post-merge default), the dispatcher enumerates the intersection above. Set to a
single `<os>-<os_version>-<arch>` slug, it bypasses the intersection and
dispatches only that tuple — for operators driving a one-off evidence run by
hand.

## Re-running evidence on a rebuilt base image

[Merge policy](evidence-runs.md#merge-policy) asserts that freshness rides on
the digest — a patched base image is content-addressed to a new digest, yielding
a new appended row. This section is the mechanism that makes that true.

**Trigger.** [`build-base-images.yml`](../../.github/workflows/build-base-images.yml),
after it publishes and signs new images, runs
[`bin/dispatch-evidence-for-tuple.sh`](../../bin/dispatch-evidence-for-tuple.sh)
once, in a job of its own, with the digest of every published tuple. The helper
starts one [`evidence-run.yml`](../../.github/workflows/evidence-run.yml) run
(via `workflow_dispatch`) for every luggage-managed tool that claims a rebuilt
tuple `supported` in its `support_matrix`. This is **build-time dispatch**,
chosen over a scheduled reconciler because the build job hands over
the freshly published digest; a cron job would have to re-discover it by
polling the registry. A refused dispatch fails the job, and so turns the run
red; the images are already published by then (#2110). `GITHUB_TOKEN`
is enough: `workflow_dispatch` is one of the two kinds of event it may
start a workflow with (the other is `repository_dispatch`). Only this job
has the `actions: write` that takes, not the build.

**Ordering.** Dispatch fires only on a publish (`steps.gate.outputs.publish == 'true'`),
i.e. after the image is pushed and signed; PR builds never push a digest
and never dispatch. Evidence-run then re-pulls the tag and re-resolves
the digest with `docker inspect`, so it always records the digest of the
artifact actually exercised — the dispatch-time digest is never
forwarded.

**Two-layer idempotency.** A rebuild that produces a byte-identical
image (same digest) must fire nothing; a CVE-patch rebuild (new digest)
must be tested exactly once:

- *Dispatch layer.* The helper reads the newest **passing** `tested[]`
  digest for the cell and skips the tool when it already equals the new
  digest. So an identical rebuild — or a no-op re-run of the build job —
  dispatches no workflow at all. A tool with no prior evidence
  (`tested[]` empty, as the pilot catalog ships) always dispatches.
- *Ingest layer.* Even a redundant dispatch no-ops on the
  `(os, os_version, arch, image_digest)` dedup key in
  `bin/ingest-evidence-batch.sh` — no commit, branch, or PR. Belt and
  suspenders for a race where evidence landed via another path between
  dispatch and ingest.

**Deferral.** Ingest drops a row when the sibling containers-db lacks
`tools/<tool>/versions/<version>.json`. The helper checks first and logs
a clean defer rather than dispatching a doomed run; the sibling scanner
publishes the version independently, and the next rebuild picks it up. Only an
HTTP 404 is a deferral, if the catalog itself is readable. Any other read error fails the job.

**Scope.** Only luggage-managed tools (the helper's `LUGGAGE_TOOLS`
table) that claim a rebuilt tuple `supported` get a cell in the run.
