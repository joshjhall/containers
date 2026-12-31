# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [4.24.2] - 2026-12-31

### CI/CD

- Pin every GitHub Action to a commit and check hook tools in CI (#2105)
- Add a proof workflow for the CI App's key (#2108)
- Mint a one-hour App token per job instead of AUTO_PATCH_TOKEN (#2109)

### Changed

- Split the resolver and its CLI tests (#2101)

### Documentation

- Note release paths that have not run live yet (#2090)

### Fixed

- Announce a release only once it is published (#2089)
- Make release images verifiable by tag (#2093)
- Make a relative cache root absolute (#2095)
- Publish a release only from the commit CI built (#2097)
- Carry auto-patch hold flags in one marker line (#2104)

### Miscellaneous

- Update compatibility matrix for v4.24.1 (#2088)

### Testing

- Cover gem installs without a language (#2092)
- Stop a reconcile test from calling GitHub (#2091)
- Cover the MSRV guard and ALL fallback (#2099)

## [4.24.1] - 2026-12-27

### Miscellaneous

- Automated version updates to v4.24.1

## [4.24.0] - 2026-12-25

### Added

- Report why an existing secrets cache is refused (#1970)
- Re-resolve the Bifrost key per start and ship the dk leaked rule (#2013)
- Throttle claude-auth-refresh with fresh-skip and failure back-off (#2017)
- Warn on quote-wrapped MCP header values and document they are literal (#2020)
- Derive tool versions from a language version (#2042)
- Install gems and pick by language version (#2068)

### Changed

- Share forge rc-migration tests between setup-gh and setup-glab (#1967)
- Split fs-health discovery and worktree repair into sourced fragments (#1973)
- Split MCP and build-bound skill config out of claude-setup (#1979)
- Share one list parser across the claude scripts and drop xargs trims (#2022)
- Move trim-lib and list-loop tests into test_claude_trim_lib.sh (#2034)
- Split list and autodetect tests out of the MCP lib suite (#2036)

### Documentation

- Move the with-op-secrets consumer section to its own page (#1961)
- Record probe-shell PAT leak and command-prefix fixer lesson (#2037)
- Record the Write-hook type drop and tracked-only bundle scan (#2038)
- Record dropped commit signing and FUSE descriptor exhaustion (#2054)
- Record lessons from the December release run (#2073)

### Fixed

- Require the gitdir back-pointer when pinning a linked worktree (#1939)
- Print the vetted physical path from the scripts-dir resolver (#1937)
- Reject a symlinked or non-0600 secrets cache before sourcing (#1940)
- Make the stub readiness probe signal uninheritable (#1947)
- Persist relative PROJECT_ROOT as absolute in fs-health snapshot (#1946)
- Vendor node 21.5.0-21.6.2 alpine-3.22 amd64 simdjson floor (#1950)
- Pin fs-health git dirs through getcwd, not git's realpath (#1951)
- Source the secrets cache from the fd that was checked (#1949)
- Warn on secret-write failures and clean up in-flight temps (#1956)
- Cap and neutralize the git reason in fs-health refusals (#1958)
- Warn on leftover token blocks with edited header lines (#1963)
- Finish fs-health cd -- hardening, cover relative-root bail-out (#1966)
- Stop rc migration after a copy-back failure; strip glab hint token (#1971)
- Print every fs-health %q refusal under the C locale (#1989)
- Escape mount-derived paths in fs-health report lines (#2005)
- Skip colonless MCP header segments and keep quoted values (#2007)
- Strip quotes wrapping the whole CLAUDE_MCPS value (#2012)
- Honour ANTHROPIC_AUTH_TOKEN_FILE in the auth-check and Zed token readers (#2021)
- Stop a stray | from truncating multi-line deny-lists (#2027)
- Refuse the tail of an MCP header value split at a comma (#2029)
- Back off claude-auth-refresh after a failed token write (#2032)
- Re-mirror the vendored make index from containers-db (#2050)
- Make intersect agree with semver's matching (#2051)
- Install pinned golangci-lint v2 with a v2 config (#2052)
- Target the installed Ruby in the rubocop template (#2047)
- Fail the build on a pinned-checksum mismatch (#2056)
- Keep the tightest repeated calver bound (#2055)
- Recognize the fs-health fragment loader in runtime-lib-scan (#2060)
- Fail closed on unexpected checksum tier statuses (#2062)
- Pin golang-dev's Go tools and fail on install errors (#2064)
- Reject a Tier 4 download when its hash can't be computed (#2071)
- Verify tools against differently named checksum files (#2070)
- Run main image builds without the macOS runner (#2077)
- Publish releases once, with everything attached (#2078)

### Miscellaneous

- Update all pinned versions, librarian v0.24.0 (#2083)

### Testing

- Assert with-op-secrets + op-secrets-cache lib are wired into the image (#1931)
- Mark unpinnable symlinks_contained guards as defense in depth (#1945)
- Extend fs-health pinning coverage to non-config paths and nested shapes (#1954)
- Close fs-health refusal-report test gaps (#1962)
- Cover respelled git dirs for fs-health linked worktrees (#1968)
- Assert real cache writer output passes the reader guard (#1974)
- Split fs-health refusal-report tests into a sibling file (#1976)
- Exercise the -O cache guard when the suite runs as root (#1977)
- Harden leftover-header warning tests (#1975)
- Split cache hardening tests out of with-op-secrets.sh (#1978)
- Cover signal cleanup on the remaining background paths (#1982)
- Split fs-health pinning suite and tighten swap guards (#1984)
- Map op-secrets-cache lib to the launcher suites too (#1985)
- Split bashrc signal tests and cover the background git-identity path (#1988)
- Map op-cli-bashrc-fixtures.sh to the bashrc op-cli suites at push time (#1991)
- Split git-dir spelling tests out of fs-health pinning suite (#1993)
- Pin C-locale sort in run-changed-tests.sh mapping pins (#1994)
- Drive configure_mcp_list and _install_default_mcp behaviourally (#1995)
- Drop run_test_with_setup double-setup wrapper repo-wide (#2001)
- Count trust-gate stub descriptors without a pipeline (#2003)
- Pin negative fixtures for the run_test wrapper shape scan (#2004)
- Pin the loopback host-boundary anchor in the MCP http:// guard (#2006)
- Drive forge MCP auto-detection over scratch git repos (#2016)
- Make the MCP auto-auth token file overridable and pin the no-token path (#2018)
- Pin the inner trim in _unquote_list with a padded JSON array (#2033)
- Split token-consumer tests out of the auth-refresh suite (#2035)
- Give the claude-plugins-repair suite its own lock (#2074)

## [4.23.4] - 2026-12-20

### Changed

- Split the root-gated ownership block out of workflow-scripts-dir.sh (#1930)

### Fixed

- Bump serde to 1.0.230 (1.0.229 yanked) (#1889)
- Require the r-base-core row in the R CRAN-origin guard (#1890)
- Vendor node libatomic-on-amd64 and alpine 3.23 GCC 15 floor (#1895)
- End-anchor the CRAN suffix match in r_packages_all_cran (#1898)
- Make end-of-file-fixer portable to the macOS host (#1892)
- Also require the r-recommended row in the R CRAN-origin guard (#1902)
- Stop exporting resolved OP_*_REF secrets into shells (#1899)
- Refuse scripts-dir symlinks that leave the candidate at any hop (#1905)
- Retry status-less gh/glab network failures once (#1912)
- Pin the validated git dir through every fs-health repair (#1915)
- Create the secrets cache and FILE_REF files 0600 from creation (#1916)
- Harden end-of-file-fixer error handling and edge cases (#1923)
- Stop setup-gh/setup-glab exporting the forge token by default (#1925)
- Report unopenable git dirs and scan under a symlinked workspace root (#1924)

### Miscellaneous

- Update compatibility matrix for v4.23.3 (#1885)
- Automated version updates to v4.23.4

### Testing

- Probe script stubs past ETXTBSY before tests exec them (#1908)
- Assert R packages are CRAN builds in the r-dev integration test (#1910)
- Cover foreign-owned nested and symlinked entries in the scripts-dir gate (#1911)
- Line-anchor the fetch-release-asset gh-call assertions (#1914)
- Close coverage gaps in fix-end-of-file hook tests (#1926)

## [4.23.3] - 2026-12-13

### Added

- Support the ide= manifest condition and move the repo-baseline pin (#1801)
- Forward dev-tool *_VERSION build args so consumers can pin from compose (#1802)
- Add setup platform to apply and check the platform settings spec (#1827)
- Add `stibbons new` to bootstrap a repo's baseline and platform (#1841)
- Restore GitLab branch protection when re-protect fails (#1842)
- Hand `stibbons new` off to Claude Code with librarian's repo-setup skill (#1849)

### Build

- Cache-mount /usr/local/cargo/git in the luggage-builder stage (#1812)

### CI/CD

- Ignore RUSTSEC-2026-0620 (curve25519-dalek 4.1.3) (#1803)

### Changed

- Split source-build launcher tests into a sibling module (#1809)
- Share rc-snippet removal reporting between setup-gh and setup-glab (#1810)
- Split cran-checks unit tests out of r.sh tests (#1862)
- Split the platform apply path into platform/apply.rs (#1861)

### Documentation

- Record BASH_ENV leaks, cross-repo review rule and solo pr-attempt naming

### Fixed

- Pin R to CRAN builds only, never Debian main (#1833)
- Pin r-recommended's r-cran-* deps to the CRAN origin (#1850)
- Fail closed when r-base-dev/r-recommended lack r-base-core's version (#1856)
- Purge r-base-dev deliberately in r.sh production cleanup (#1860)
- Tighten the GitLab protection-restore edge cases (#1865)
- Tell transient status-less ApiErrors from permanent ones (#1866)
- Clear shellcheck 0.12.0 findings blocking auto-patch (#1875)
- Install pipx tools under umask 022 for pipx 1.19.3 (#1878)

### Miscellaneous

- Update compatibility matrix for v4.23.2 (#1797)
- Drop the stale GHSA-qwgh-2vcv-g2f7 suppression (#1816)
- Migrate .osv-scanner.toml ignoreUntil to effectiveUntil (#1818)
- Automated version updates to v4.23.3

### Testing

- Bound the re-exec child wait in launcher and streaming tests (#1805)
- Keep git signing off after fs-health fixture env clear (#1804)
- Isolate fuse-cleanup suite from the host-wide sweep lock (#1811)
- Cover base-URL ref and op-absent cases of the claude op gate (#1813)
- Widen spawn-hermeticity guard beyond tests/common (#1817)
- Pin multi-aside cleanup in scripts-dir install (#1821)
- Extend floating-tag gate mutation coverage (#1822)
- Catch byte- and C-string spawn shapes in the routing guard (#1825)
- Unit-test r.sh keyring and pin-availability fail-closed paths (#1823)
- Move the token-scan routing guard into its own test binary (#1826)
- Split the op-gate tests out of startup-scripts.sh (#1829)
- Reap fuse-cleanup lock holders when a lock case aborts (#1828)
- Run fuse-cleanup lock probes without a shell (#1847)
- Harden fuse-cleanup holder reap and split lock cases (#1855)
- Cover CliApi send-404, spawn and timeout error mapping (#1858)
- Skip dpkg-dependent cran-checks tests on hosts without dpkg (#1863)
- Close the new-project wizard's test gaps (#1864)

## [4.23.2] - 2026-11-29

### Build

- Document luggage-builder's containers-db git fetch (#1786)

### Fixed

- Honour RC_SNIPPET_LIB only under TEST_MODE=1 (#1779)
- Resolve check-author-identity helper through symlinks (#1781)
- Fail closed on non-NotFound stat in ensure_no_symlink (#1780)
- Fail closed when R_VERSION isn't published on CRAN (#1784)
- Disable commit signing for test scratch repos (#1790)

### Miscellaneous

- Update compatibility matrix for v4.23.1 (#1777)
- Automated version updates to v4.23.2

### Testing

- Cover setup-gh/glab default rc-snippet helper lookup (#1782)
- Cover rc_remove_block mktemp-failure path (#1785)
- Split #1533 identity cases out of setup-git suite (#1788)
- Behavioural check that stibbons test spawns stay hermetic (#1792)

## [4.23.1] - 2026-11-25

### Documentation

- Add MD076 list-item spacing for rumdl 0.3.5 (#1774)

### Fixed

- Layer a tracked override placeholder into compose (#1775)

### Miscellaneous

- Automated version updates to v4.23.1

## [4.23.0] - 2026-11-18

### Added

- Restrict binary-tarball entry types to an allowlist (#1701)
- Work with an externally authenticated op (#1718)
- Warn when a repo-local git identity shadows the global one (#1732)

### Changed

- Extract removal/presence block into installer/sysremove.rs (#1690)
- Split installer mod.rs tests and type report_from_stages inputs (#1693)
- Split scripts_dir.rs install machinery into a module dir (#1703)
- Split agent/commands.rs into per-subcommand modules (#1708)
- Share legacy rc-snippet removal between setup-gh and setup-glab (#1747)
- Vendor repo-baseline from a pinned containers-db commit (#1753)
- Check render.sh parity against containers-db at the SOURCE pin (#1756)
- Read repo-baseline from a pinned containers-db snapshot (#1759)

### Documentation

- Split External Credential Providers into its own page (#1741)

### Fixed

- Satisfy clippy map_unwrap_or in labels exec drain join (#1660)
- Bump rhel-9 base images to ubi-minimal:9.9 (#1671)
- Keep util-linux on rhel and classify refused build-dep removal (#1676)
- Name the package in single-package build-dep removal failures (#1681)
- Bare-launcher CC and direct absolute-PATH probe test (#1677)
- Report merge progress when a binary-tarball merge fails (#1687)
- Refuse writes through extracted symlinks in binary-tarball (#1702)
- Strip an inherited bare-launcher CC/CXX when no compiler is found (#1714)
- Mark binary-tarball merge-failure total as a lower bound (#1713)
- Keep setup-git running when ssh-add fails (#1724)
- Gate base-image floating tags behind the Trivy scan (#1727)
- Skip Rust tests on PRs that touch no Rust input (#1738)
- Re-mirror vendored catalog for upstream go/node/rust versions (#1758)
- Drop type=local buildx cache from the compose build

### Miscellaneous

- Update compatibility matrix for v4.22.2 (#1663)
- Note pgp 0.21 as sole block-buffer 0.10 path (#1674)
- Record review-gate and merge lessons from 2026-11-16 sessions (#1731)
- Record closing-keyword, solo-review and yq lessons

### Testing

- Unit-test build-dep gone-list and multi-refusal aggregate (#1682)
- Pin each is_toplevel branch directly (#1675)
- Cover the late-pid cleanup branch of the capture-fds test (#1685)
- Assert install reports carry removed build deps on success and failure (#1683)
- Pin the git path for a linked-worktree (gitfile) root (#1686)
- Close #749 coverage + 7z PATH-trust gaps (#1689)
- Cover worktree sync/list edge cases end-to-end (#1691)
- Unit-test build-dep removal orchestration in run_stages (#1696)
- Cover apt and rpm build-dep removal in containers (#1699)
- Pin scripts-dir moved-aside cleanup failure behavior (#1692)
- Close compiler launcher test gaps (#1705)
- Cover UreqClient's ureq adapter wiring (#1709)
- Own the env_remove test's inherited variable via re-exec (#1725)
- Behavioural tests for op-cli bashrc op gating (#1726)
- Cover per-tuple Trivy ignore selection and waiver exp: (#1737)
- Drive merge_into_prefix to an AtLeast total end-to-end (#1729)
- Behavioural tests for claude-setup op gate and helper-absent fallback (#1735)
- Pin source-build launcher fallback wiring in run() (#1742)
- Make stibbons test spawns hermetic against git env leaks (#1745)

## [4.22.2] - 2026-11-15

### Added

- Remove purpose: build dependencies after a method installs (#1621)
- Record removed_build_dependencies in evidence rows (#1647)

### CI/CD

- Pin runner images, pin shellcheck, retry and cache tool downloads (#1622)

### Changed

- Chain standards init errors and split write helpers (#1626)
- Split luggage catalog-failure tests out of update-versions.sh (#1637)

### Fixed

- Fail evidence ingest when auto-merge can't be enabled (#1619)
- Stop git_files answering a nested root from an ancestor repo (#1609)
- Make agent scripts-dir prepare atomic against concurrent start (#1644)
- Compiler launcher default and recursion edge cases (#1642)

### Miscellaneous

- Update compatibility matrix for v4.22.1 (#1618)
- Register static ccache pin with check-versions and auto-patch (#1628)
- Save evidence ccache only on main runs, not PR dry runs (#1636)
- Tier PR CI to cut runner load on PRs (#1639)
- Record orchestrator run lessons and rebalance MEMORY.md (#1652)
- Remove octarine and bump Cargo dependencies (#1658)
- Automated version updates to v4.22.2

### Testing

- Harden read-librarian-pin.sh against multi-key ARG and tighten its CI-wiring guard (#1623)
- Unit-cover init's load, guard, and write paths (#1634)
- Cover the success path of luggage-backed update_version arms (#1638)
- Unit-cover print_render_plan via a writer sink (#1640)

## [4.22.1] - 2026-11-09

### Added

- Add setup standards init/check/accept (#1539)
- Commit evidence and auto-patch changes via the GitHub API (#1582)
- Re-vendor stibbons repo-baseline on LIBRARIAN_REF bump (#1585)
- Ccache source-build evidence cells via an opt-in compiler launcher (#1596)

### CI/CD

- Cancel superseded PR pipeline runs with a concurrency group (#1570)
- Require exactly one ARG LIBRARIAN_REF match in librarian pin reads (#1581)
- Cancel superseded and merged-PR evidence runs (#1595)
- Mirror accepted RUSTSEC ignores into cargo audit (#1606)

### Changed

- Split installer/verify/tier1.rs into a module directory (#1544)
- Move standards accept path into accept.rs (#1572)

### Documentation

- Fix 9 pre-existing rustdoc link warnings (#1587)

### Fixed

- Stop counting crate names and WARN lines as build errors (#1538)
- Disable repo-local git config in standards detection (#1545)
- Mirror missing system_package entries into vendored catalog (#1547)
- Classify UnknownDependency as unknown and annotate fail cells (#1567)
- Recover from partial standards init and guard accept (#1562)
- Vendor node 24.22.2 and 26.13.0 from containers-db (#1579)
- Report only what a failed standards init wrote (#1577)
- Per-cell evidence timeout and a clear all-cancelled ingest (#1571)
- Survive bash 5.3's null-directory cd on ubuntu-26.04 (#1598)
- Drop sudo-wrapped command builtin flagged by shellcheck 0.11 (#1599)
- Stop luggage-stub bodies running real node/go via backticks (#1600)
- Escape rejected values in validate_issue_inputs stderr messages (#1603)
- Retry only transient GitHub API failures and surface GraphQL errors (#1601)
- Leave no evidence branch on API commit failure; test matrix PR (#1616)

### Miscellaneous

- Record staged harness blocking worktree teardown
- Automated version updates to v4.22.1

### Testing

- Make tier-1's pre-epoch clock guard testable (#1551)
- Serde back-compat tests for TestEntry.verification_tier (#1557)
- Cover standards git-path detection and make parity loud (#1552)
- Cover dependency_gaps' unreadable-index.json fail-loud branch (#1559)
- Reject non-array deps in dependency guard and split it out (#1561)
- Cover standards init/accept error branches (#1586)
- Prove git_files ignores a hostile inherited git env (#1590)
- Cover underscore error classes in annotate_fail_verdict and fix its reject message (#1588)
- Pin the standards walk cap on nested trees (#1605)
- Trap-clean guard-test scratch dirs and check fixture preconditions (#1608)

## [4.22.0] - 2026-10-28

### Added

- Implement the source-build install method (configure/make/make install) (#1435)
- Validate InstallerOptions at the Installer constructors (#1461)
- Tier-1 GPG verification against pinned catalog keyrings (#1517)
- Vendor the node/go tier-1 catalog flip and its keyrings (#1527)
- Refuse commits with placeholder author emails (#1525)

### Changed

- Extract the keyring swap transaction into a helper (#1448)
- Extract the streaming command runner into methods/streaming.rs (#1465)
- Port node.sh to luggage (binary-tarball + SHASUMS256 manifest) (#1511)

### Fixed

- Restore readable Node.js GPG keyring and fail closed on bad ones (#1425)
- Check mktemp in the python/hashicorp/golang GPG key updaters (#1437)
- Keep the exec bit when enforce-command-prefix rewrites a file (#1438)
- Move the Node.js keyring aside into a fresh mktemp dir (#1442)
- Count only rows an open evidence PR adds; skip closed and landed PRs (#1444)
- Prefix the bare cat in regen-triage-lock.sh (#1447)
- Kill live version-probe groups on SIGINT/SIGTERM (#1441)
- Test and retry the evidence-run open-PR collection step (#1451)
- Group-kill descendants left when the version probe exits normally (#1455)
- Name the malformed file when published evidence fails to parse (#1462)
- Run setup-gh login with GITHUB_TOKEN cleared (#1469)
- Keep setup-gh/setup-glab tokens out of xtrace end to end (#1476)
- Warn and return non-zero when glab auth login fails (#1479)
- Make enforce-command-prefix write-back atomic and skip symlinks (#1477)
- Harden evidence_db_sources retries and pre-extraction checks (#1481)
- Report v-leading non-version latest as unknown in compare_version (#1483)
- Let enforce-command-prefix fix read-only files again (#1485)
- Check before creating a tmpfile so clean files pass in unwritable dirs (#1491)
- Install the keyring swap traps before its mktemp calls (#1486)
- Name the real cause for unopenable or unparsable evidence files (#1489)
- Drop dead severity=info from .shellcheckrc (#1499)
- Unblock main — suppress GHSA-qwgh-2vcv-g2f7, re-mirror go catalog (#1523)

### Improved

- Run enforce-command-prefix as one awk process per file (#1428)

### Miscellaneous

- Record review-fix scope, git-cliff worktree, PR-tier label race findings
- Record golem relaunch, review artifact, prComments id, keyboxd findings
- Record tier-1 rollout lessons (#1529)
- Split MEMORY.md into topic sub-indexes and gate it (#1531)
- Bump librarian to v0.18.0 and weekly tool versions (#1535)

### Testing

- Pin enforce-command-prefix heredoc-on-alias/marker, empty file, portable stat (#1445)
- Cover compare_version v-stripping against sentinels and empty current (#1450)
- Build the empty-keyring fixture keyboxd-safe (#1453)
- Assert check-installed-versions.sh is on PATH in a built image (#1454)
- Harden teardown/post-create follow-ups from #1072 review (#1460)
- Keep network out of the merge-tier mise and setup-gh tests (#1458)
- Derive evidence-run trigger coverage from the sourced files (#1466)
- Cover 13-digit and zero-padded EVIDENCE_NOW in evidence_matrix (#1471)
- Split evidence-run trigger-paths helpers into a sibling suite (#1472)
- Pin merge_evidence_row's set-but-empty EVIDENCE_NOW as unset (#1474)
- Map sourced evidence scripts to the trigger-paths suite at push time (#1478)
- Split evidence-run mapping tests out of run-changed-tests.sh (#1487)
- Move the streaming runner tests next to methods/streaming.rs (#1488)
- Surface mise install output when the retry loop exhausts (#1492)
- Split enforce-command-prefix write-path tests into a sibling suite (#1496)
- Share the gpg keyring fixtures across the keyring suites (#1498)
- Pin first-culprit precedence and the $out.err sidecar collision (#1500)
- Move the capture-fds grandchild out of the probe's group (#1502)
- Split the keyring-swap INT/TERM signal tests into a sibling suite (#1504)
- Split the published-evidence failure tests into their own suite (#1505)
- Split the evidence-sources extraction/retry tests into a sibling suite (#1507)
- Kill a late grandchild pid before failing the capture-fds test (#1506)

## [4.21.3] - 2026-10-25

### Added

- Add {arch} URL placeholder and catalog-declared version_args (#1345)
- Make the version-probe timeout overridable and name both timeout causes (#1397)

### CI/CD

- Build the evidence matrix for every luggage tool, not just rust (#1364)
- Trigger evidence-run on the evidence libs it sources (#1389)

### Changed

- Refuse a malformed tier-2 pin before download (#1310)
- Refuse a wrong-length tier-2 pin before download (#1317)
- Port golang.sh to luggage (binary-tarball) (#1347)
- Share one tested_at epoch parse across evidence matrix and ingest (#1385)
- Move idempotency.rs's inline test module into idempotency_tests.rs (#1406)

### Fixed

- Flag upstream-only catalog versions as drift (#1321)
- Judge evidence-matrix pending-ness against published containers-db (#1325)
- Make CLAUDE_*=none opt out of defaults; empty means unset (#1330) [**BREAKING**]
- Log codegraph startup sync as skipped when the daemon owns the index (#1340)
- Bump webpki crates for RUSTSEC-2026-0381/0382/0383 (#1343)
- Cool down failing evidence cells and retry them after untested ones (#1348)
- Parse numeric-offset tested_at in the evidence fail cooldown (#1351)
- Bound the version-probe exec with a timeout (#1350)
- Exclude cfg-all-test modules from production LOC (#874) (#1362)
- Bump ctutils 0.4.3 -> 0.4.5 for RUSTSEC-2026-0385 (#1368)
- Cargo update to clear RUSTSEC-2026-0386 (tokio 1.53.2) (#1376)
- Kill the version-probe's whole process group on timeout (#1369)
- Cap captured version-probe output (#1379)
- Read a future-dated evidence tested_at as stale (#1390)
- Make check-installed-versions.sh runnable and accurate (#1413)
- Strip v prefix from displayed latest version in check-installed-versions (#1418)
- Repair the failed 2026-10-25 auto-patch and re-cut v4.21.3 (#1423)

### Testing

- Close grep -q pipefail guard scanner gaps (#1313)
- Assert persist_feature_flags output behaviorally (#1315)
- Flag grep -q behind prefix words and group openers (#1324)
- Close remaining tier-2 pin-guard test gaps (#1332)
- Track quotes and piped-group depth in grep -q pipefail guard (#1333)
- Cover upstream-only drift with no vendored versions dir (#1336)
- See grep -q inside a piped while/until/for/select body (#1337)
- Pin override-resolver edge cases deferred from #1330 (#1339)
- Flag grep -q in a piped if; fix order-dependent librarian symlink prune (#1338)
- Pin ratchet message parsing and cfg_test limits on fixtures (#1366)
- Run golang.sh's real config and version code in its tests (#1367)
- Drop golang tests that only grep golang.sh's source text (#1377)
- Harden evidence-matrix multi-tool assertions (#1380)
- Assert golang.sh forwards a non-default USERNAME to luggage --user (#1382)
- Drive the try_wait-error reap branch in run_version_check_within (#1383)
- Name the right decoy in golang's top-level version assertion (#1384)
- Fail the golang version-block extractor when its end fi is missing (#1387)
- Treat only ESRCH as gone in assert_probe_child_gone (#1394)
- Drive the paths: parser's fail-closed rules with fixtures (#1395)
- Report unreadable paths: shapes as UNPARSED, not empty (#1400)
- Pin that a version probe returns while an fd-inheriting grandchild lives (#1402)
- Cover vendored future-fail retry and EVIDENCE_NOW edges (#1401)
- Pin the capture-file error context in run_version_check_within (#1405)
- Harden version-probe timeout tests (#1407)
- Give bin/lib/evidence-merge.sh its own suite (#1412)
- Split evidence-matrix multi-tool tests into a sibling suite (#1417)
- Count spawn attempts in the non-ETXTBSY no-retry test (#1420)
- Cover no-v and failed-lookup tags in the latest-version strip (#1421)
- Make the null-stdin probe test discriminate when the runner's stdin is /dev/null (#1422)

## [4.21.2] - 2026-10-18

### Added

- Vendor rust 1.82+ on the 18-tuple matrix; derive evidence matrix from the catalog (#1115)
- Decouple Rust MSRV from the container toolchain (#1111) (#1112)
- Add Ubuntu 24.04/26.04, Alpine 3.22-3.24, RHEL 10; fix luggage os_version detection (#1113)
- Batch evidence into one auto-merged PR per run (#1249)

### CI/CD

- Bound vendored-only versions in check-catalog-drift.sh (#1283)

### Documentation

- Attribute index.lock contention to Zed host/container git ping-pong (#1259)

### Fixed

- Evidence matrix only uses published base images (#1163)
- Install rust on RHEL; read system package names from the catalog (#1164)
- Put the tool's bin dir on PATH for post-install (#1165) (#1250)
- Run stage_fixed pre-commit hooks sequentially (#1251)
- Stop concurrent bindfs setup stacking two overlays (#1253)
- Bump rustls 0.23.45 -> 0.23.46 for RUSTSEC-2026-0346..0349 (#1256)
- Hard-fail Node.js checksum mismatch and fix arm64 lookup (#1257)
- Probe healthcheck at its installed path in compliance check (#1266)
- Trigger the PR tier when ci/full-build is added to an open PR (#1270)
- Run the verification guard at plan time (#1292)
- Reject whitespace-only extra_data objects in build_json_entry (#1296)
- Run every extra_suites rider before failing the step (#1297)

### Miscellaneous

- Record evidence batching, catalog deps, virtiofs lock findings (#1254)
- Record /tmp-clone workaround for persistent index.lock (#1258)
- Remove dead CLAUDE_AGENTS plumbing (#1307)
- Automated version updates to v4.21.2
- Update compatibility matrix with passing test results

### Testing

- Assert every installed runtime-lib reference resolves (#1261)
- Guard against pipe-into-grep-q and fix high-risk sites (#1260)
- Convert tests/unit/base pipe-into-grep-q sites (#1267)
- Convert tests/unit/bin pipe-into-grep-q sites (#1268)
- Convert tests/unit/features pipe-into-grep-q sites (#1272)
- Convert tests/unit/runtime pipe-into-grep-q sites (#1274)
- Harden pr-tier mirror coverage and split required-checks.sh (#1273)
- Convert remaining pipe-into-grep-q sites (phase 6) (#1277)
- Make grep-q pipefail guard strict (phase 7) (#1280)
- Make conform-scopes yq reads diagnosable (#1278)
- Drive conform-scopes per-check yq-failure and empty-scopes branches (#1281)
- Drive conform-scopes content-failure branches (#1285)
- Harden check-catalog-drift.sh live-pin coverage (#1286)
- Refuse path-shaped drift-vendored-only .version (#1289)
- Share vendored-only staging routing via bin/lib (#1290)
- Make check-versions env and JSON tests able to fail (#1291)
- Exercise version-resolution skip/fail classifier (#1293)
- Test build_json_entry extra_data guard by behavior (#1295)
- Check the extra_suites step preamble defines IMAGE and MINIMAL (#1299)
- Flag egrep/fgrep and backslash-continued pipes in grep -q guard (#1300)
- Exercise the production /cache predicate, not a hand copy (#1302)
- Cover run_start abort when scripts dir cannot be prepared (#1303)
- Commit a regression fixture for the runtime-lib reference scan (#1304)
- Pin runtime-lib-scan guard message and bash -c shape (#1306)

## [4.21.1] - 2026-10-12

### Added

- Reconcile judges against published evidence (#1108)

### Fixed

- Unblock Rust 1.99 auto-patch and the release-day mise test (#1104)
- One evidence PR per tuple; re-mirror rust catalog from db (#1105)
- Drift gate ignores tested[] evidence (#1107)
- Mirror containers-db's catalog entry on a bump (#1106)
- Replace serde_yaml (RUSTSEC-2024-0449); update Rust deps (#1109)

### Miscellaneous

- Automated version updates to v4.21.1
- Update compatibility matrix with passing test results

## [4.21.0] - 2026-10-08

### CI/CD

- Skip golang-dev on PR tier and fix stale coverage claim (#1012)
- Run mise and setup_commands in the merge tier on published images (#1080)

### Changed

- Ignore HEALTHCHECK_RUNTIME_LIB when the healthcheck runs as root (#999)
- Fail fast on a tier-2 entry with no pinned_checksum (#1040)
- Revoke the /opt/librarian additionalDirectories grant (#1058)
- Split setup into post-create.sh / post-start.sh, add image-drift check (#1073)
- Extract repo-tree checks into a sourced fragment (#1091)

### Documentation

- Correct published image tags and variant list
- Record the #986-#993 release-cycle lessons
- Record the cargo target/ FUSE and worktree-rm lessons
- Document the ENOENT phantom-entry worktree wedge (#1013)
- Per-checkout build-artifact dirs under /cache + artifact-dir helper (#1005) (#1014)
- Record the mutation-checks-on-scratch-copies lesson
- Record the empty-review-dimension and golem-prompt lessons
- Drop stale skill count and dead CLAUDE_AGENTS knob (#1052)
- Drop the deregistered-worktree misreport fixed upstream (#1053)
- Scope needs-triage hand-creation to GitLab (#1056)

### Fixed

- Probe sudo per-command and stop pinning the container UID (#997)
- Install Node for python-dev so pyright stops fetching its own (#1007)
- Count a verdict-less non-zero test return as a failure (#1009)
- Install the test-* scripts that feature summaries advertise (#1003)
- Verify the corepack npm install and harden its tests (#1022)
- Trust root-owned librarian scripts dirs and strip group-write at build (#1025)
- Pin require_cosign to the base-installed cosign (#1028)
- Install cron on bindfs images and test the real fuse-cleanup sweep (#1030)
- Prune librarian symlinks escaping the tree and assert it is read-only (#1034)
- Sync Rust X.Y pins in auto-patch and hold MSRV moves for review (#1039)
- Trust-gate the entries inside a workflow scripts dir, not just the dir (#1043)
- Bind cosign callers to the pinned path and cover PATH-order shadowing (#1044)
- Pin gitleaks-action to dev-tools.sh's GITLEAKS_VERSION (#1054)
- Report an exported-but-empty PROJECT_ROOT instead of exiting silently (#1071)
- Checksum-verify the gitleaks scanner instead of gitleaks-action (#1068)
- Run test_bindfs.sh in merge tier, record suite CI disposition (#1047)
- Refuse sed metacharacters in validate_version (#1085)
- Stop honoring FUSE_CLEANUP_BIN in the root-run GC callers (#1087)
- Report stale git index.lock left by virtiofs rename (#1089)
- Report failures in every write, label pin-shape refusals (#1088)
- Stop grep -q SIGPIPE flake in integration-ci-coverage (#1096)

### Miscellaneous

- Bump LIBRARIAN_REF v0.15.0 → v0.16.0 (#1065)
- Surface a missing Rust toolchain as a stale-image error (#1074)

### Testing

- Cover mixed-suite backstop and bare-pin updater form (#1011)
- Cover every ARG the python-dev Node condition reads (#1017)
- Guard drift between docs and emitted #977 workaround (#1016)
- Cover the just worktree-rm artifact-dir prune tail (#1018)
- Exercise worktree-rm prune wiring behaviorally (#1023)
- Split check-versions checker mocks, fix push-time sibling-suite collection (#1032)
- Pin the fuse-cleanup unset set, not one seam at a time (#1033)
- Cover the require_cosign failure path in the feature scripts (#1036)
- Share the fuse-cleanup cleans-none assertion in test_bindfs (#1038)
- Cover tier-2 failures through dispatch, co-locate is_hex_digest test (#1048)
- Harden the cosign guard harness scan and cover uid-0/env -i (#1055)
- Scope bin sibling fanout and pin the runner main block (#1066)
- Run lefthook policy suites when lefthook.yml changes (#1079)
- Sandbox post-create.sh tests and cover remaining branches (#1078)
- Map .devcontainer/*.sh to tests/unit/.devcontainer/<base> (#1084)
- Pin runtime lib fragments installed at /opt/container-runtime/lib (#1094)

## [4.20.3] - 2026-09-29

### Changed

- Share the gitlab-triage pin extraction (#990)

### Documentation

- Record the mawk NUL and virtiofs xattr ELOOP lessons
- Record the Node 25+ install deps and PR-tier label rerun lessons
- Record the Opus fallback for the review harness provider error

### Fixed

- Pass --xattr-none to bindfs so symlinks stop returning ELOOP (#977)
- Install corepack from npm when Node >= 25 omits it (#984)
- Keep auto-patch releases from failing on Gemfile.lock drift and hangs (#988)
- Track cargo-binstall and fail loudly on never-checked tools (#992)

### Miscellaneous

- Bump 17 pinned tool versions and refresh checksums (#993)

### Testing

- Split the xattr ELOOP suite out of workspace-fs-health.sh (#980) (#982)

## [4.20.2] - 2026-09-17

### Documentation

- Record the mock-fidelity-gates-assertions lesson
- Record the placeholder-review and ambient-injection lessons

### Fixed

- Sweep .fuse_hidden files at any depth via one shared GC (#949)
- Sweep stale status/* labels off closed issues (#955)
- Retract the bogus needs-triage nudge comments (#957)
- Guard fuse-cleanup against overlapping sweeps (#959)
- Report a missing fuse-cleanup GC instead of skipping silently (#961)
- Drop the fuse-cleanup walk-redirecting seams in production (#969)
- Grant the Workflow tool access to /opt/librarian (#967) (#971)

### Miscellaneous

- Refresh Cargo lockfile (49 packages) (#962)
- Drop the two resolved httparty suppressions (#964)
- Bump 13 pinned tool versions and refresh checksums (#978)

### Testing

- Close four coverage gaps in stale-status-labels retry logic (#958)
- Pin fuse-cleanup boot delegation, multi-root sweep, -type f (#965)
- Pin the ungated fuse-cleanup install with a discriminating test (#974)

## [4.20.1] - 2026-09-13

### Fixed

- Verify component discovery on the boot path (#944) (#945)

### Miscellaneous

- Clean up three deferred #777 review findings (#946)
- Automated version updates to v4.20.1
- Update compatibility matrix with passing test results

## [4.20.0] - 2026-09-08

### Added

- Implement tier-2 pinned-checksum verification (#890)
- Make TOFU acceptances queryable in the evidence schema (#896)
- Add unwedge-worktree to free virtiofs-wedged worktree paths
- Add on-demand librarian plugin repair (#777) (#942)

### Build

- Upgrade octarine v0.3.0-beta.3 -> v0.3.0-beta.7 (#928)

### CI/CD

- Add required-checks manifest and never-reports guard (#904) (#908)

### Changed

- Remove the dead second cosign install path (#938)

### Documentation

- Add clap env-attr note; extend worktree + symlink entries
- Correct FUSE-residue diagnosis; note fs-health misses worktrees
- Note Workflow scriptPath and worktree-guard refusals
- Record the Debian 11 git-flag floor; close out #882 (#889)
- Record PAT admin-grant trap and the discriminate-rule loop
- Record the loader-validation trap and the degraded review gate
- Record the octarine-core rename and embedded-only suppressions
- Record symbol-table unreachability proof and trailing-newline guard gap
- Correct the second-cosign example after #935
- Refresh the stale versions in the software allowlist
- Add the grep-pin coverage lesson and trim the index
- Sync docs and metadata with the Debian 11 drop
- Record the report-I/O-decides-suite-exit lesson

### Fixed

- Stop skipping .devcontainer JSON in the dprint-json hook
- Bump chacha20 to 0.10.2 to clear yanked-crate advisory
- Drop container-only LSP binary paths from committed Zed settings
- Decide issue triage from effective severity/effort labels (#883)
- Scan linked worktrees in fs-health (#882) (#884)
- Harden the fs-health linked-worktree pass (#886) (#893)
- Clear the git config-redirect env family in fs-health (#894) (#895)
- Drop hookify from DEFAULT_PLUGINS (#899)
- Treat zero PR checks as not passing (#854) (#901)
- Gate pr-tier on detect-changes result and guard check-name drift (#912)
- Scan every repo under the workspace root, not just $PWD (#914)
- Bound what fs-health workspace discovery will repair (#921)
- Put agent scripts in a user-private 0700 dir (#924) (#925)
- Stop EPIPE warning from corrupting --json output
- Suppress unreachable CVE-2026-56854 in cosign (#932) (#934)
- Drop Debian 11 (bullseye) after LTS EOL (#936)
- Restore silently-dropped Poetry/uv tracking, unstick dua
- Stop report I/O from setting a suite's exit status

### Miscellaneous

- Retire Debian 11 remnants left by the EOL drop (#939)
- Bump 23 pinned tool versions
- Bump librarian to v0.13.0 and mise to 2026.9.2

### Testing

- Cover require_docker's daemon-down branch (#879)
- Cover load_project_config error and parse paths (#878)
- Guard DEFAULT_PLUGINS cardinality against doc drift (#902)
- Drive the doc-drift guard's failure branches from a fixture (#906)
- Harden the doc-drift fixture and drive its helper's branches (#911)
- Collapse the DEFAULT_PLUGINS guard cluster and state a depth limit (#915)
- Compress the doc-drift prose and de-duplicate the fixtures (#920)
- Fail loud on yq errors in required-checks (#919) (#929)

## [4.19.27] - 2026-08-29

### Added

- Stream large downloads to disk + verify multi-entry checksum manifests (#833)
- Implement tier-4 TOFU verification with loud warnings + strict-mode refusal (#847)
- Implement the binary-tarball install method (gzip/xz, strip-components, traversal-safe) (#858)
- Cap the tier-3 checksum/manifest response size before buffering (#865)

### Changed

- Split workspace-fs-health suite, add file-size ratchet (#848)
- Extract install stages into installer/stages.rs (#859)
- Split bin/luggage.rs into a directory binary (#860)
- Split main.rs into cli + per-command modules (#866)
- Decline the resolver.rs split, record the assessment (#845) (#868)
- Split worktree.rs into git + worktree/sync modules (#843) (#872)

### Documentation

- Document tier-4 TOFU posture; fix gitleaks full-history scan (#876)

### Fixed

- Repair symlinks and ignorecase inside submodules (#829)
- Skip compose validation without Docker, ungate unit tests (#834)
- Bound decompressed size of binary-tarball extractions (#861)
- Measure the file-size ceiling in production LOC, not total lines (#873) (#875)

### Miscellaneous

- Update tool versions and refresh checksums

### Testing

- Cover get_to_writer retry/reset orchestration (#855)
- Unit-cover the command modules extracted from main.rs (#869)

## [4.19.26] - 2026-08-25

### Added

- Dispatch install methods on method_kind, not the name string (#820)

### CI/CD

- Install triage gem via bundler and execute its policy logic (#803)
- Validate the vendored catalog against the containers-db schemas (#819)

### Changed

- Drive primary binary, symlink set, and cache layout from the catalog (#822)

### Documentation

- Record Zed postStart/entrypoint race (#785)
- Record worktree-rm blocked by held build artifacts
- Record luggage decomposition, cron, and test-flake findings
- Record FUSE scratch write-then-read coherency finding

### Fixed

- Surface tools missing an updater case (#782)
- Serialize concurrent runs and repair disabled plugins (#786)
- Warn instead of silently skipping unresolved secrets (#790)
- Let dry runs see missing cases, gate auto-merge on skips (#791)
- Harden and simplify worktree ops (#705, #706, #712, #713) (#795)
- Configure git identity from an every-boot startup script (#785)
- Stop DL3064 false positives from blocking Dockerfile lint
- Add an AGENT_ID resolution arm to golem-notify.sh (#796)
- Re-run workspace fs-health repair hourly, not only at boot (#798)
- Resolve the fs-health cron user at run time, not build time (#801)
- Move unit-test scratch off the FUSE mount (#825)

### Miscellaneous

- Ignore local _notes.md scratch file
- Verify agnix package signature at the npm install site (#816)

### Testing

- Functionally exercise plugin paths, retry enable, add kill-switch (#793)
- Cover golem-notify AGENT_ID ladder branches (#799)
- Close agnix signature-verification coverage gaps (#823)
- Isolate project-health-check scratch dirs off the FUSE mount (#824)

## [4.19.25] - 2026-08-18

### Fixed

- Repair case-insensitive mount damage at startup

### Miscellaneous

- Bump librarian to v0.10.0
- Update dependencies and silence cargo-deny warnings
- Update tool versions and refresh checksums (#780)

## [4.19.24] - 2026-08-16

### Miscellaneous

- Automated version updates to v4.19.24
- Update compatibility matrix with passing test results

## [4.19.23] - 2026-08-09

### Documentation

- Note fetch-before-release; auto-patch bot owns main

### Miscellaneous

- Automated version updates to v4.19.23
- Update compatibility matrix with passing test results

## [4.19.22] - 2026-08-02

### Miscellaneous

- Bump librarian to v0.8.4 (#776)

## [4.19.21] - 2026-08-02

### Miscellaneous

- Automated version updates to v4.19.21

## [4.19.20] - 2026-07-26

### Miscellaneous

- Automated version updates to v4.19.20

## [4.19.19] - 2026-07-24

### Documentation

- Note UBI arm64 mirror depsolve flake (v4.19.18 release)

### Miscellaneous

- Bump 9 tool versions to latest (#772)

## [4.19.18] - 2026-07-22

### Added

- Show golem pipeline phase on host monitor activity line (#753)
- Classify orchestrator sessions on the host monitor (#754)
- Stamp GOLEM_ID for container golem feed attribution (#761)

### CI/CD

- Harden GitLab triage scheduled job (#763)

### Changed

- JSONC-aware merge for Zed settings.json (#762)

### Documentation

- Reframe stale check-migration-status doc (#755)
- Migrate getting-started/templates to stibbons; wire #286 host-build AC (#760)

### Fixed

- Name primary/orchestrator sessions instead of golem-? (#747)
- Co-locate golem status cache with the host-visible feed (#757)

### Miscellaneous

- Update toolchain, CI, and devcontainer to Rust 1.97.1 (#737)
- Remove librarian-extracted script strays (#752)
- Pin agnix + install-stibbons trust-model/arg-parse coverage (#769, #749) (#770)
- Bump librarian to v0.8.0 + wire GOLEM_EVENT_SINKS (#759) (#771)

### Testing

- Cover cross-compilation binary distribution (#748)
- Close orchestrator-classification test-parity gaps (#750 follow-up) (#765)
- Exercise gitlab-triage regexes on template Triage blocks (#767)

## [4.19.17] - 2026-07-19

### Changed

- Single build-time INCLUDE_HOST_EVENTS knob (+ rust/devcontainer PATH fixes) (#745)

## [4.19.16] - 2026-07-19

### Miscellaneous

- Bump librarian marketplace pin to v0.7.0

## [4.19.15] - 2026-07-19

### Added

- Add container 'golem attach <N>' shell shortcut (#733)
- Seed workflow-plugin tmux launch permissions (#734)
- Forward Claude Code agent state to host monitors
- Harden pinned-toolchain reconciliation with --profile default (#741)
- Wire host event forwarder for worktree golems (#742)

### Documentation

- Record Zed every-boot startup replay lesson
- Record host-monitor forwarding design + shellcheck policy

### Fixed

- Run every-boot startup scripts on each Zed start (#732)

### Miscellaneous

- Automated version updates to v4.19.15
- Update compatibility matrix with passing test results

## [4.19.14] - 2026-07-15

### Documentation

- Record native-arm64 release build lesson (#724/#725)

### Fixed

- Build aarch64 release binary natively and guard empty conform range (#726)
- Make check-versions resilient — crates.io UA + redirect follow (#727)
- Add updater cases for cargo-nextest, cargo-llvm-cov, cargo-machete (#728)

### Miscellaneous

- Bump pinned librarian marketplace to v0.6.1 (#723)
- Update 24 tool versions to latest (#729)

## [4.19.13] - 2026-07-12

### Added

- Add labels sync command for GitHub/GitLab (#693)
- Port agent container commands (#310) (#692)
- Cross-compilation and binary distribution (#690)
- Port update command to stibbons (#702)
- Port version, features, and status commands (#703)
- Port worktree management from Go to Rust (#704)
- Port service commands to stibbons (#707)
- Add debian/12/arm64 evidence-runs tuple (#710)
- Add issue templates and label automation workflow (#709)
- Add worktree list and sync commands (#711)
- Add debian/13/amd64 evidence-runs tuple (#715)
- Add GitLab issue templates and label-automation triage job (#718)

### Changed

- Extract pure AgentContext::from_config constructor (#708)
- Scope size tuning to a dedicated dist profile (#720)

### Documentation

- Capture v5 migration session learnings

### Fixed

- Retry Docker Buildx setup once on transient provision flake (#688)
- Harden labels sync arg handling and subprocess safety (#721)

### Miscellaneous

- Automated version updates to v4.19.13
- Update compatibility matrix with passing test results

## [4.19.12] - 2026-07-03

### Added

- Port add and remove feature commands (#687)

### Miscellaneous

- Symlink .codegraph to /cache/codegraph
- Bump librarian marketplace pin to v0.5.0

## [4.19.11] - 2026-07-03

### Added

- Pin third-party GitHub Actions to commit SHAs (#677)
- Scope devcontainer sudo to a command allowlist (#681)

### CI/CD

- Cut PR-tier feature builds + slim merge tier during v5 transition (#680)

### Changed

- Trust-gate workflow-scripts-dir.sh before exec (#685)

### Documentation

- Add session memories on golem/ETXTBSY/ship-review learnings

### Fixed

- Enforce 2-space YAML indent in Zed + lint hook
- Reconcile Docker socket ownership on every boot (#674) (#679)
- Sweep sibling cargo checkouts via CARGO_SWEEP_ROOTS (#683)
- Make version check/update SHA-pin-aware for actions

### Miscellaneous

- Route event_name/base_ref through env in lint-ai-templates (#686)
- Update pinned tool versions

### Testing

- Cover ETXTBSY retry-exhaustion + stderr-under-parallel paths (#676)
- Cover run_version_check retry + validate::check ETXTBSY paths (#684)

## [4.19.10] - 2026-07-02

### Added

- Verify librarian marketplace signature at build (#671) (#673)

### Documentation

- Record ship-review harness provider-error degradation

### Fixed

- Sync librarian fallback + enforce drift

## [4.19.9] - 2026-07-01

### Added

- Reconcile support_matrix claims against tested[] coverage (#646)
- Re-run evidence when a base image is rebuilt to a new digest (#647)
- Arch-aware evidence build so arm64 rows are producible (#649)
- Open a tracking issue when an evidence run records a fail row (#652)
- Capture installed dependency versions in evidence rows (#651)
- Add debian/13/arm64 evidence-runs tuple (#654)
- Map bash dependency id to the bash package (#656)
- Dispatch evidence across the full supported matrix on a bump (#658)
- Add alpine/3.21/amd64 tuple + alpine hardening lib (#655)
- Add alpine/3.21/arm64 evidence-runs tuple (#659)
- Add rhel/9/amd64 tuple + rhel hardening lib (#660)
- Add rhel/9/arm64 evidence-runs tuple (#662)
- Port feature add/remove validation from Go (#670)

### Changed

- Delegate golem/worktree just recipes to librarian bundled scripts (#666)
- Install Claude artifacts from pinned librarian local-marketplace (#668)

### Documentation

- Capture base-image + luggage CI lessons from the arm64 batch
- Disable MD013 line-length for the MEMORY.md index
- Point Claude Code docs at librarian marketplace (#665)
- Record librarian consume-chain completion (#607)
- Mark anyhow osv advisory resolved; keep the general pattern

### Fixed

- Fail closed on unknown catalog dependency ids (#657)
- Scan the matrix arch in Trivy for arm64 base images (#663)
- Pass --platform to syft for arm64 base-image SBOMs (#664)
- Update Rust deps to clear RUSTSEC-2026-0190 (anyhow)

### Miscellaneous

- Remove migrated skills/agents/hook now that librarian is live (#669)
- Pin librarian marketplace to v0.3.0
- Ignore hadolint DL3059 for per-feature RUN layers

### Testing

- Unit-test evidence fail-row verdict + tracking-issue logic (#661)

## [4.19.8] - 2026-06-28

### Added

- Harness rebase-agent as a per-file classify→resolve pipeline (#543)
- Wire provision-agent to launch the autonomous golem pipeline (#545)
- Set CLAUDE_CODE_CONNECT_TIMEOUT_MS default in generated settings.json (#547)
- Add adversarial-review skill + workflow-authoring + harness-logic lens (#554)
- Add worktree + supervised golem just recipes (#569, #570) (#578)
- Structure build logs for diagnosable feature-build failures (#590)
- Gate plan-mode skipping by effort/severity in autonomous golems (#595)
- Union complementary same-region edits in orchestrate merge protocol (#616)
- Sync-host refreshes bare-host runtime copies from origin/main (#619)
- Autonomous integration train for orchestrate batch landing (#620)
- Fixed-size golem worker pool with stop/drain control (#624)
- Proactive gate-watch for golem permission gates (#631)

### CI/CD

- Add java-dev to the merge-tier CI matrix (#571)

### Changed

- Add /next-issue --ship fast-path + document the pipeline (#566)

### Documentation

- Record worktree push hook vs gitignore gotcha
- Add issue filing conventions guide (#573)
- Record jdtls, golem auto-mode, and stamp lessons
- Capture pre-push/ship-review/BASH_ENV lessons from the golem batch

### Fixed

- Stop typos pre-push hook from executing changed files (#549)
- Harden next-issue review harness against silent failures (#550)
- Harden orchestrate + provision-agent golem drivers (#555)
- Harden rebase-agent auto-resolution against unsafe guesses (#552)
- Harden code-reviewer harness against silent failures (#553)
- Bump quinn-proto 0.11.14 -> 0.11.15 (RUSTSEC-2026-0185) (#556)
- Add .claude/worktrees/ to default ignore set (#557)
- Apply rust toolchain components to pinned toolchains + harden binstall (#558)
- Make .env optional so compose validates from worktrees (#560)
- Collapse workflow.js meta.description to a pure literal (#563)
- Correct orchestrate REBASE_RESULT schema + harden meta/ship lint (#568)
- Retry --version exec on transient ETXTBSY (#575)
- Make autonomous /next-issue --auto chain into /next-issue-ship (#579)
- Re-sync bundled ~/.claude skills/agents on template change (#580)
- Resolve deferred review findings from #572/#574 (#581)
- Install jdtls from snapshots/ instead of retired milestones/ (#582)
- Launch golems with explicit --permission-mode auto (#593)
- Resolve golem id cwd-independently in golem-notify.sh (#594)
- Bare-repo-safe repo root resolution for worktree/golem recipes (#604) (#605)
- Stop dprint excluding .devcontainer so YAML stays 2-space (#612)
- Classify golem feed events so just golems clears stale blocks (#613)
- Unset inherited GIT_DIR/GIT_INDEX_FILE for hermetic fixture tests (#614)
- Skip network-bound version checks in the pre-push gate (#623)
- Harden golem gate-watch against zero-golem window + plan-gate miss (#633)

### Miscellaneous

- Mount librarian repo in dev container + record golem memory (#622)
- Update tool versions + add dua updater case (#632)

### Testing

- Cover already_installed stderr fallback + harden shim quoting (#588)

## [4.19.7] - 2026-06-21

### Added

- Add host-side teardown.sh for Zed rebuilds (#520)
- Register codegraph as a default MCP with volume-backed index (#528)
- Auto-wire Zed ACP agent to existing Anthropic credentials (#530)
- Autonomous mode for next-issue + next-issue-ship (#538)
- Code-reviewer Workflow harness with judge-panel rescore (#539)
- Adversarial pre-PR review + multi-cycle review loop for ship (#540)
- PR-per-golem orchestrate topology with monitor + cross-PR rebase (#541)

### Changed

- Install rust cargo tools via cargo binstall (#517) (#532)
- Install R packages from PPM binaries, rebudget CI heavy cells (#537)

### Documentation

- Commit accumulated long-term memories and sync index (#535)

### Fixed

- Resolve container user by shape, not hardcoded UID (#521)
- Seed system known_hosts with github.com/gitlab.com keys (#533)
- Reconcile /run and 1Password tmpfs ownership by resolved user (#534)

### Miscellaneous

- Version refresh, drop unmaintained proc-macro-error2, add codegraph (#516)
- Automated version updates to v4.19.7

## [4.19.6] - 2026-06-14

### Fixed

- Guard auto-merge job against already-merged auto-patch branch (#513)
- Refresh inline cosign/zoxide checksums in auto-patch (#514)

### Miscellaneous

- Automated version updates to v4.19.6
- Update compatibility matrix with passing test results

## [4.19.5] - 2026-06-07

### Miscellaneous

- Automated version updates to v4.19.5
- Update compatibility matrix with passing test results

## [4.19.4] - 2026-06-02

### Added

- Matrix + PR/push triggers for evidence-run workflow (#495)
- Ci-fixer Workflow harness for parse→fix→verify loop (#504)
- Catalog-aware version bump via `catalog add-version` (#507)
- Dispatch luggage evidence runs for bumped tools (#506 Phase 2) (#509)

### Fixed

- Build evidence-run binaries as static musl (#489)
- Mount containers-db catalog into evidence-run container (#490)
- Run luggage as root inside hardened base image (#491)
- Fall back to root install user when resolved user is absent (#493)
- Make evidence ingestion idempotent on no-op re-runs (#496)

### Miscellaneous

- Automated version updates to v4.19.4
- Update compatibility matrix with passing test results

## [4.19.3] - 2026-05-24

### Added

- Add evidence-runs ingestion handoff for containers-db (#486)

### Miscellaneous

- Automated version updates to v4.19.3
- Update compatibility matrix with passing test results

## [4.19.2] - 2026-05-17

### Added

- Add --json-report and TestEntry recorder for evidence runs (#479)

### Fixed

- Serialize shim-writing validate tests to close fork/exec race (#481)
- Make changed_features.sh exit 0 on no-feature-match input (#485)
- Skip SARIF upload on ephemeral auto-patch branches (#484)
- Move auto-patch matrix update from pre-merge to post-merge (#483)
- Apt-get upgrade to pick up Debian security advisories (#482)

## [4.19.1] - 2026-05-17

### Fixed

- Switch db-validate to validate-catalog Rust binary (#475)

### Miscellaneous

- Automated version updates to v4.19.1
- Update compatibility matrix with passing test results

## [4.19.0] - 2026-05-13

### Added

- Add zed_extensions field to Feature registry (#448)
- Emit customizations.zed.extensions in devcontainer template (#449)
- Add zed customizations to repo .devcontainer/devcontainer.json (#450)
- Mount zed-extensions volume in docker-compose template (#451)
- Broaden Zed extensions on dev_tools and docker (#453)
- Add PR-tier workflow with per-feature change detection (#467)
- Add TaggedVersion for round-trip prefix preservation (#470)

### Changed

- Delegate toolchain install to luggage CLI shim (#461)

### Documentation

- Document Zed forwardPorts limitation and workaround (#455)
- Add Zed onboarding sections and IDE parity README notes (#458)

### Fixed

- Replay entrypoint under Zed via recover-entrypoint (#452)
- Pre-clone advisory-db so cargo audit can fast-forward (#460)
- Serialize shim-writing idempotency tests to close fork/exec race (#459)
- Point Zed dprint/taplo extensions at system binaries (#454)
- Prevent SIGABRT in mise --version build verification (#469)
- Chown new cache subdirs to install user (#471)
- Propagate env map to validate subprocess (#472)

### Miscellaneous

- Record skip-all-files-lint feedback for scoped changes
- Bump tool versions

## [4.18.3] - 2026-05-10

### Added

- Minimal hardened base images for v5 evidence runs (#429)

### CI/CD

- Retry gh pr merge --auto to absorb post-create races

### Fixed

- Suppress false-positive missing-test findings (#424) (#437)

### Miscellaneous

- Automated version updates to v4.18.3
- Update compatibility matrix with passing test results

## [4.18.2] - 2026-05-03

### Added

- Centralized version parser & constraint comparator (#417)
- Add just db-* recipes for containers-db schema validation (#420)
- Bootstrap crates/luggage with catalog loader and resolve CLI (#421)
- Activity-aware version selection and recommendation gating (#423)
- Install execution engine with tier 3 verification (#405) (#425)

### CI/CD

- Lint only changed files on PRs in Run Tests job (#419)

### Documentation

- Refactor good/bad examples so rumdl stops eating heading prefixes

### Fixed

- Break auto-patch retry loop and quiet shellcheck
- Make release uploads idempotent and security scan submodule-safe (#414)
- Align /cache ownership across UID/GID divergence (#426)

### Miscellaneous

- Mount containers-db sibling and refresh tooldb design memo
- Bump octarine to v0.3.0-beta.3 and drop SSH-rewrite workaround (#415)
- Add prefer-just-recipes feedback note
- Adopt MIT + Apache-2.0 dual license
- Automated version updates to v4.18.2

## [4.18.1] - 2026-04-27

### Fixed

- Expand conform allowed scopes from empty list
- Pin trivy-action with v-prefix and harden version round-trip

### Miscellaneous

- Automated version updates to v4.18.1

## [4.18.0] - 2026-04-25

### Added

- Wire stibbons init file generation after wizard
- Add generate module for 3-way file merge in containers-common
- Add hadolint for Dockerfile linting
- Add actionlint for GitHub Actions workflow linting
- Harden dependency security scanning
- Publish SBOMs as release assets
- Add quarterly review meta-recipe and tracking issue cron
- Lint .env files for drift against .env.example siblings
- Add INCLUDE_MISE feature for per-project runtime version management
- Add cargo-nextest, cargo-llvm-cov, and mold to INCLUDE_RUST_DEV

### Documentation

- Tighten markdown rule set and fix existing violations
- Rewrite README to reflect v4 reality with v5 as future work
- Record luggage tool catalog design decisions in memory

### Fixed

- Strip outer quotes from .env.init values before op read
- Install just and taplo in CI lint toolchain
- Handle just, rumdl, and conform in version scripts

### Miscellaneous

- Replace mado + dprint-markdown with rumdl
- Switch active spell-check from cspell to typos
- Swap cSpell editor extension for typos-vscode
- Update version number from v5 to v4 in README
- Exclude .devcontainer and .vscode from dprint-yaml hook
- Add tmpfs mounts for /run and 1password secrets cache
- Gitignore mktemp leftovers from enforce-command-prefix hook
- Add just clean-stale for orphan file cleanup
- Scoped just lint/test recipes + use them in lefthook hooks (#396)
- Wire taplo for TOML formatting
- Bump rustls-webpki to 0.103.13 for RUSTSEC-2026-0104
- Update dependency versions
- Update dependency versions
- Release version 4.18.0

### Style

- Drop trailing comma from single-line assert_eq! args

## [4.17.2] - 2026-04-20

### Changed

- Replace yamllint with dprint + pretty_yaml in lefthook
- Replace biome with dprint for JSON formatting in CI/lint

### Fixed

- Portable in-place sed across GNU and BSD
- Harden cargo install policy against crates.io drift
- Install build-essential in rust.sh before cargo installs
- Reword rust.sh log line to avoid cargo-install-policy false positive
- Harden cargo-install-policy test against prose false positives
- Ship non-root-safe supervisord.conf from dev-tools
- Scope conform validation to PR head, not synthetic merge commit

### Miscellaneous

- Release version 4.17.2

## [4.17.1] - 2026-04-19

### Added

- Add shfmt shell script formatter (Go static binary)
- Enforce shfmt and add conform commit linter

### Miscellaneous

- Automated version updates to v4.17.1
- Update compatibility matrix with passing test results
- Update compatibility matrix with passing test results
- Update compatibility matrix with passing test results
- Update compatibility matrix with passing test results
- Update compatibility matrix with passing test results

### Style

- Quote associative-array keys and relax source-shape tests
- Mechanical shfmt -w -i 4 -ci across all shell scripts

## [4.17.0] - 2026-04-18

### Added

- Add Cargo workspace with stibbons and containers-common crates
- Port feature registry and dependency resolution from Go to Rust
- Port .igor.yml config parsing from Go to Rust
- Port template rendering and golden file tests from Go to Rust
- Port TUI wizard from charmbracelet/huh to Rust with inquire
- Wire up stibbons init file generation and remove Go codebase
- Update octarine to v0.3.0-beta.1 and require Windows CI
- Add lefthook + gitleaks, migrate git hooks from pre-commit (#366)
- Add cspell spell checker
- Add typos spell checker (Rust static binary)

### CI/CD

- Add Rust CI job, pre-commit hooks, and editor integration
- Add v5 branch to CI triggers
- Remove Go test job and fix Rust CI for octarine dependency
- Fix octarine fetch in test job and allow Windows failure
- Install mado and dprint so lefthook lint step passes in CI

### Changed

- Migrate markdown hooks to mado + dprint (#377)
- Replace pre-commit-hooks uvx shims with native equivalents (#382)

### Documentation

- Rewrite README and CLAUDE.md for v5 architecture
- Add claude memory files for v5 architecture decisions

### Fixed

- Use HTTPS URL for octarine git dependency
- Widen curl retry window for tool downloads
- Gunzip install path produced gzipped binaries; add nmap (#378)

### Miscellaneous

- Add Rust tooling config and update ignore files
- Fix cspell dictionary ordering and add ratatui
- Skip Go tests when cmd/igor/ no longer exists
- Update Trivy image ref and add memory entries
- Refresh Cargo lockfile and bump inquire 0.7 → 0.9
- Fix manual_assert and single-item into_iter lints

## [4.16.1] - 2026-04-12

### Miscellaneous

- Automated version updates to v4.16.1
- Update compatibility matrix with passing test results
- Update compatibility matrix with passing test results
- Update compatibility matrix with passing test results
- Update compatibility matrix with passing test results
- Update compatibility matrix with passing test results
- Update compatibility matrix with passing test results
- Update compatibility matrix with passing test results

## [4.16.0] - 2026-04-09

### Added

- Upgrade authoring skills with agentsys best practices and create authoring agents
- Add agnix AI config linter to INCLUDE_DEV_TOOLS
- Install agentsys deslop plugin for AI slop detection
- Add unified check-* skill architecture with checker agent
- Add loop-* implementation loops and context-* pipeline skills
- Add JSON state files with checkpoint and context reset points
- Add two-tier worktree system with execution mode selection
- Add certainty grading to all audit findings
- Add workflow-level safety assertions for agent pipelines
- Add drift-detect skill for plan vs implementation comparison
- Adopt 3-tier model assignment (opus/sonnet/haiku)
- Parallelize code-reviewer into specialized sub-agents
- Add deterministic pre-scan layer to audit pipeline
- Add pre-review gates to next-issue-ship workflow
- Add CI remediation capability to ship workflow
- Add check-ai-config skill with deterministic pre-scan
- Add structural lint and fix doc count discrepancies
- Add JSON schemas and contract validation tests
- Add patterns.sh coverage analysis and model tier rationale
- Pre-allow Read permissions for skills, agents, and memory

### Changed

- Standardize frontmatter and section structure
- Add error boundaries for failure scenarios across 7 agents
- Structured JSON output and acknowledgment handling for code-reviewer
- Add idempotency and batch scoping to test-writer
- Deduplicate guardrails/restrictions and add scoping in refactorer
- Replace vague Pass 3 criteria with measurable triggers

### Documentation

- Add agentsys evaluation report with follow-up issues
- Add check-* migration status and file remaining migration issues
- Fix incorrect model tier claim in SKILL.md

### Fixed

- Set git identity before creating annotated tag in auto-patch
- Guard against duplicate PR creation in auto-patch workflow
- Skip failure notification when auto-patch branch is already deleted
- Default SKIP_LSP_INSTALL in dev feature scripts
- Fix ERE regex in check-docs-deadlinks patterns.sh
- Use cp -r for template installation to handle subdirectories
- Add duplicate detection and JSON output to issue-filer
- Remove phantom skill references and add denied tool docs in rebase-agent
- Update cosign SHA256 checksums for v3.0.6

### Miscellaneous

- Add dedicated lint job for agent/skill template integrity
- Bump 13 tool versions to latest

### Testing

- Add golden fixture tests for patterns.sh and pre-review-gates
- Add integration workflow tests for checker agent

## [4.15.13] - 2026-03-29

### Added

- Auto-discover project-level audit agents in codebase-audit
- Add /file-issue skill for structured issue creation

### Documentation

- Document [1m] suffix for 1M context window model selection

### Fixed

- Set core.sshCommand globally so VS Code git GUI works with provisioned SSH keys
- Stop ignoring examples/env/ directory
- Expand trap variables at definition time to avoid unbound errors

### Miscellaneous

- Automated version updates to v4.15.13
- Update compatibility matrix with passing test results
- Update compatibility matrix with passing test results

## [4.15.12] - 2026-03-26

### Added

- Add metadata.yml schema for skill directories
- Install just command runner via pre-built binary

## [4.15.11] - 2026-03-25

### Fixed

- Add MEMORY_FILE_PATH env var and fix comment indentation
- Skip issues with status/on-hold label
- Measure production code only for file-length thresholds
- Exclude git submodules from codebase-audit scans

### Improved

- Parallelize op read calls and background claude-setup

## [4.15.10] - 2026-03-23

### Added

- Support file-based JSON config for skills, agents, plugins, and MCPs
- Per-agent database isolation
- Add --clean flag to services stop
- Agent connect spinner and init/start lifecycle scripts
- Auto-update compose file with worktree volume mounts
- Support parallel agents with per-issue state files

### Changed

- Create shared colors module and standardize log_warning naming
- Move build-time scripts from lib/runtime/ to lib/base/
- Deduplicate 3 boilerplate patterns across feature scripts

### Documentation

- Fix stale PIXI_VERSION in versions.md

### Fixed

- Replace stale version stubs with live API calls and remove amd64 gate
- Correct uppercase /cache/R/ paths in feature summaries and docs
- Fix whitespace trimming and add edge case tests
- Use tab-delimited jq output to prevent truncating values with '='
- Ensure R_LIBS_USER is set for package verification
- Add ops_/glpat- scrub patterns and restrict metrics dir perms
- Add cmake dependency for R fs package 2.0.0
- Add denylist to prevent env var overwrites of PATH/LD_PRELOAD
- Pin Tier 2 checksums for ktlint, detekt, and KLS

### Testing

- Add whitespace version, URL regex metachar, and version_matches boundary tests
- Add unit tests and improve entrypoint test sourcing
- Rewrite 3 false-coverage tests to exercise actual source code

### Debug

- Add diagnostic logging for R library path resolution

## [4.15.9] - 2026-03-22

### Added

- MVP Go TUI wizard for scaffolding devcontainer configs
- Map cmd/igor Go files to go test in changed-test runner
- Show build timestamp in dev version output
- Extend update-checksums.sh to handle tool checksums
- Arch-aware checksum lookup and full tool registry
- Add `igor update` subcommand
- Add `igor features` subcommand
- Add `igor status` subcommand
- Add `igor add <feature>` subcommand
- Add `/orchestrate` skill for multi-agent coordination
- Add `igor remove <feature>` subcommand
- Add agent configuration schema to .igor.yml (#269)
- Add `igor worktree create` subcommand
- Install uv/uvx with INCLUDE_DEV_TOOLS
- Add `igor agent` container lifecycle commands
- Group and annotate docker-compose build args (#227)
- Default to major.minor versions, omit patch
- Persist auto memory to project directory
- Add review and sync phases to orchestration skill

### CI/CD

- Add Go test job for vet, fmt, test, and build
- Add macOS and Windows to Go test matrix

### Changed

- Consolidate wizard into single form with back navigation
- Deduplicate downloads, remove phantom JMH, fix dead refs
- Extract Tier 4 TOFU into checksum-tier4.sh, lazy-load signature-verify
- Replace eval with associative arrays in install-github-release.sh
- Decompose feature-header.sh into sub-modules
- Decompose apt-utils.sh into sub-modules
- Deduplicate check-container-versions.sh with check_tool helper
- Replace unverified wget downloads with install_github_release
- Extract modules from 3 oversized scripts to under 500 lines
- Extract pinned checksums and tool registry from god-module
- Decouple feature-header.sh into bootstrap + full layers
- Extract magic sigma thresholds and rate-window constant

### Documentation

- Add documentation and usage guides for igor
- Add checksum architecture doc and expand contributor guides
- Fix stale versions, paths, and examples across 6 files
- Document path conventions and auto-init side effect
- Reduce CLAUDE.md bloat and fix symlink direction
- Fix skills count and stale version entries

### Fixed

- Install skills/agents before plugins to avoid auth blocking
- Add missing config files for devcontainer example
- Switch entr download to HTTPS and add pinned checksum
- Use bash shell for gofmt check on Windows
- Disable CRLF conversion for Windows Go tests
- Override working-directory for pre-checkout CRLF step
- Fix build-igor pre-push hook working directory
- Fix Windows "Access is denied" in worktree create
- Scrub credentials from vault/audit log output
- Suppress cosign CVE-2026-33186 in Trivy blocking scan
- Replace eval with direct grep -q in feature detection
- Validate key names and use null-delimited jq in AWS/Vault
- Guard template-loader calls against missing templates
- Remove build-time path probes from runtime scripts
- Validate write permissions on custom rules files
- Replace eval xtrace restore with boolean flag

### Miscellaneous

- Ignore .lock files in .claude directory
- Add Go extension to devcontainer and VS Code recommendations
- Add baseline SHA-256 checksums for 10 tools
- Build and commit igor binary via pre-push hook
- Update dependency versions
- Release patch version with dependency updates

### Testing

- Add comprehensive tests and fix feature list ordering
- Add functional tests for 4 untested error-recovery paths
- Add tests for 9 public APIs with zero coverage
- Add CloudWatch log_group_name assertion to shippers tests
- Add unit tests for supply-chain security scripts
- Add tests for version-api.sh and cosign-install.sh
- Add functional tests for safe_eval() blocklist
- Replace boilerplate tests with content-based assertions
- Add unit tests for 4 untested runtime lib/ scripts

### Style

- Apply gofmt formatting to Go source files

## [4.15.8] - 2026-03-15

### Added

- Add Alertmanager routing, runbooks, and SLO tracking
- Add SLSA provenance and SBOM attestation to CI pipeline
- Add configurable component installation via override env vars
- Unify component config pattern with EXTRA_SKILLS/EXTRA_AGENTS
- Add two-tier memory system (long-term + short-term)
- Add Go dev tools for igor development

### Changed

- Extract shared cosign install helper
- Fix inconsistent variable naming in runtime and base scripts
- Extract modules from oversized files

### Documentation

- Add component override vars to dev-tools.env example
- Move overrides to docker-compose, unify CLAUDE_EXTRA_* in .env
- Update secrets-and-setup reference with full resolution flow
- Add missing runner scripts to test-framework-reference

### Fixed

- Add --fail flag to curl commands to detect HTTP errors
- Add TOFU download tracking and build summary
- Sync stale feature script fallbacks and prevent drift
- Improve retry resilience for mirror sync failures
- Recover dpkg state between install retries
- Fall back to Debian R packages when CRAN mirror is broken
- Ensure CRAN fallback triggers despite set -e
- Disable set -e around CRAN install to enable fallback
- Make CRAN fallback survive set -e and avoid mixed-source state
- Purge all R packages atomically with --force-depends
- Resolve_override_list return code kills script under set -e
- Lowercase audit issue title prefix for consistency
- Background 1Password loading for non-interactive shells
- PRODUCTION_MODE=true now correctly blocks TOFU downloads
- Pass only predicate body to cosign attest
- Fix auto-patch biome linting and add cosign retry logic
- Make SBOM attestation best-effort for large images

### Testing

- Add functional integration tests
- Remove permanently skipped tests, fix timeout
- Add comprehensive tests and API docs for high fan-in modules

## [4.15.7] - 2026-03-09

### Added

- Add OP secrets cache loader for non-interactive shells
- Auto-source OP secrets cache for postStartCommand compatibility

### Changed

- Move setup-dev-environment.sh to .devcontainer/bin/
- Extract shared utilities from build-time modules
- Consolidate retry logic into apt_retry with hook support

### Documentation

- Fix broken markdown rendering from mismatched fences
- Trim CLAUDE.md/AGENTS.md bloat below 400-line threshold
- Fix broken tables, stale defaults, and add missing variables

### Fixed

- Prefer container-local agent over VS Code forwarded agent
- Search /workspace for .env.secrets when $PWD misses it
- Enforce SSH key permissions on every invocation
- Add input validation for env vars in setup-git/gh/glab
- Replace direct merge with PR-based flow
- Auto-source .env.secrets in non-interactive shells
- Mask secrets in audit log and build summary output
- Handle stale signing keys when GIT_SIGNING_SSH_KEY unset
- Copy helpers to /usr/local/bin and wait for OP cache
- Run biome format after GPG key updates to fix CI
- Eliminate eval injection in init-env.sh secret loading
- Add checksum verification to setup.sh downloads
- Guard safe_eval export for missing shared module
- Add protected_export utility to guard all export -f calls
- Consolidate duplicated safe_eval implementations
- Source shared/logging.sh before temp-dir logging copy

### Miscellaneous

- Organize .gitignore and .dockerignore, remove duplicates
- Add new terms to cspell project dictionary
- Add new terms to cspell project dictionary
- Update 7 outdated tool versions

### Testing

- Add unit tests for checksum verification modules
- Replace placeholder tests with skip annotations

## [4.15.6] - 2026-03-03

### Added

- Add host-side .env.init resolution and container-side cleanup

### Miscellaneous

- Add yamllint to dev env, remove redundant YAML tests

## [4.15.5] - 2026-03-02

### Added

- Add runtime .env.secrets loader for secure token delivery
- Cache 1Password secret resolution to /dev/shm

### Documentation

- Document .env.secrets loading and ENV_SECRETS_FILE variable

### Fixed

- Update health check tests for recursive .env glob patterns

### Miscellaneous

- Add .env.secrets to gitignore and update example files
- Remove githistory extension, update dockerignore exclusions
- Simplify .env gitignore patterns to use recursive globs

### Testing

- Add unit tests for .env.secrets loader

## [4.15.4] - 2026-03-02

### Added

- Add post-start gitignore and project config health check

### Documentation

- Complete Phase 4-5 documentation and config tests

## [4.15.3] - 2026-03-01

### Added

- Wire audit-logger.sh into container startup and fix env var mismatch (#109)
- Add secret scrubbing in logs and CI/CD security testing (#130)
- Add enforce-command-prefix pre-commit hook and fix 454 bare commands
- Split next-issue into planning and shipping skills

### Changed

- Split 3 oversized shell scripts into focused sub-modules (#111)
- Replace duplicated arch detection with map_arch helpers (#110)
- Extract entrypoint.sh god module into focused sub-scripts (#108)
- Deduplicate apt-key blocks across feature scripts
- Migrate all feature scripts to 4-tier verify_download

### Documentation

- Update AGENTS.md next-issue skill description
- Split 4 large documentation files into focused sub-documents (#124)
- Fix stale versions, progress trackers, and broken references
- Fix placeholder date for v4.0.0 in migration guide
- Add git-cliff, biome, taplo to version inventory
- Add missing codebase-audit to skill count and table
- Fix misleading examples and feature descriptions

### Fixed

- Prevent secret value exposure in 1Password integration logs
- Improve next-issue workflow with auto plan mode, stale state detection, and commit enforcement
- Harden custom validation rules path sourcing
- Update stale references from dev-tools.sh refactor and doc reorganization
- Harden secret loader against env var injection (#106)
- Remove SHA-1 support from download verification (#105)
- Remove TOFU self-checksum for Claude Code and Helm (#104)
- Prefix bare commands with `command` to prevent alias hijacking
- Guard arithmetic increments against set -e in security tests
- Escape $(pwd) in su -l privilege-drop to prevent command injection
- Resolve inconsistent patterns in sub-modules
- Rename camelCase var, remove dead code, extract helpers
- Replace magic numbers with named constants
- Remove deprecated wrp alias and replace exa with eza
- Harden zoxide download and fix security test stdout pollution
- Verify Docker GPG key fingerprint after import
- Fix remaining security test assertions for listening services and tmp files
- Run version checks as developer user for correct PATH
- Fix check-versions.sh set -e crash and update outdated deps
- Fix signed-by stripping and apt_install exit code on Debian 11/12
- Fix apt_update exit code, python3-distutils on Debian 13, remove unused dep
- Fix VERSION_CODENAME expansion in CRAN repository URL
- Switch Trivy install from GitHub releases to APT repository
- Install Trivy via APT in security scan workflow
- Handle unmapped files in changed-test runner

### Miscellaneous

- Add .claude/memory to .gitignore

### Testing

- Add unit tests for generate-release-notes.sh and fix-shell-permissions.sh (#117)
- Add unit tests for compliance-validation.sh (#116)
- Add functional tests to 7 static-only test files

## [4.15.2] - 2026-02-27

### Added

- Add audit-ai-config scanner and audit:acknowledge inline suppression (#80, #99)
- Add batch sub-agents for scanners, issue-writer agent, and fix CI benchmark timeout (#79, #98)
- Add ai-file-bloat and doc-file-bloat categories to audit-ai-config scanner
- Add /next-issue skill for issue-driven development workflow

### Changed

- Remove dead _check_command code and add map_arch helper (#84)
- Extract bashrc heredocs from oversized feature scripts (#81)
- Split oversized files into focused modules (#81)
- Extract 37 write_bashrc_content heredocs to lib/bashrc/ files (#100)
- Extract write_bashrc_content heredocs to external bashrc files
- Extract heredocs and large functions to sub-modules (#82)
- Split dev-tools.sh and validate-config.sh into focused sub-modules (#92)

### Documentation

- Slim CLAUDE.md from 952 to 397 lines by migrating reference content

### Fixed

- Speed up slow unit tests that caused 70s+ of unnecessary wait
- Resolve critical audit findings from codebase audit
- Resolve remaining #85 dead code and naming drift items
- Skip untracked .env files in security scanner (#77)
- Replace SHA1 with SHA256 for Maven artifacts and gate TOFU downloads (#87)
- Reduce function complexity in 4 high-branch functions (#83)
- Repair broken links, stale versions, and hard-coded test counts (#97)
- Add include guard to feature-header.sh and defensive check to install-github-release.sh (#93)
- Python build on Debian 13 and add curl retry for transient failures
- Add include guards to lib/base modules and deduplicate safe_eval (#94)
- Unbound ARCH variable in docker.sh for dive and cosign installs
- Use primary ghcr.io source for Trivy vulnerability DB

### Miscellaneous

- Sync AGENTS.md with CLAUDE.md

### Testing

- Add error path and edge case tests for checksum, retry, and version resolution (#90)
- Add unit tests for install-github-release.sh and Claude startup scripts (#89)
- Replace grep-only tests with functional tests (#91)

## [4.15.1] - 2026-02-25

### Added

- Add uv package manager to base Python feature
- Add OP_*_FILE_REF convention for file-based secrets
- Add feature script for FUSE overlay installation
- Add entrypoint auto-detection and FUSE overlay logic
- Add Dockerfile build arg with DEV_TOOLS auto-trigger
- Add SYS_ADMIN and /dev/fuse to docker-compose configs
- Update channel default to latest and add token auth
- Add FUSE hidden file garbage collection via cron
- Add CLAUDE_USER_MCPS with registry lookup and passthrough
- Auto-detect GitHub/GitLab MCP from git remotes
- Add HTTP MCP authentication header support
- Add codebase-audit skill with 5 scanner agents

### Changed

- Remove deprecated INCLUDE_MCP_SERVERS build arg
- Deduplicate privileged helpers and startup loops (#67)
- Deduplicate logging and normalization in secrets subsystem (#68)
- Remove dead code and reduce complexity in logging, download-verify, and entrypoint (#70)
- Deduplicate binary installations with install_github_release helper (#65)
- Deduplicate resolve functions with shared helper (#69)
- Promote checksum-fetch.sh from features/lib/ to base/ layer (#71)
- Reduce duplication in 6 files exceeding 500-line threshold (#66)
- Extract 6 heredocs from claude-code-setup.sh into standalone files (#64)

### Documentation

- Mention uv in README and python.sh header
- Document bindfs feature across all references
- Document FUSE cleanup cron and auto-triggers

### Fixed

- Install pyright for Claude Code LSP plugin support
- Rename test aliases to avoid shadowing shell builtin
- Use /tmp for setup-git tests to avoid bindfs overlay
- Run biome format after jq in auto-patch workflow
- Register marketplace before plugin installation
- Normalize HTTP MCP URLs with trailing slash to prevent auth header loss
- Prevent command injection in entrypoint docker group paths (#58)
- Validate HTTP MCP server names and URL schemes (#61)
- Validate CLAUDE_CHANNEL against allowlist to prevent command injection (#73)
- Prevent eval injection in MCP and 1Password integrations (#59)
- Prevent benchmark job from blocking CI on runner failures
- Fix broken links, wrong defaults, and stale versions (#76)
- Remove dead build-path fallback and relocate orphaned observability files (#72)
- Source OP token from host env instead of .env file
- Stop exporting ANTHROPIC_AUTH_TOKEN to shell environment (#62)
- Return exit code 2 for TOFU checksum fallback (#60)
- Close input validation gaps in secrets and eval paths (#63)
- Remove redundant OP_SERVICE_ACCOUNT_TOKEN from docker-compose
- Remove `local` keyword used outside function in claude-setup
- Run only changed-file tests in pre-push hook to prevent SSH timeout

### Miscellaneous

- Add INCLUDE_CRON and INCLUDE_BINDFS to build-args schema
- Update tool versions
- Bump pixi 0.63.2 → 0.64.0 and uv 0.10.4 → 0.10.5

### Testing

- Add unit, integration, and feature tests
- Add FUSE cleanup cron tests
- Add missing version resolution and checksum fetch tests (#74)
- Add functional tests for MCP headers, secrets, and entrypoint guard (#75)

## [4.15.0] - 2026-02-18

### Added

- Add MCP server registry with CLAUDE_EXTRA_MCPS support
- Add skill and agent template files
- Pass cloud/docker flags to enabled-features.conf
- Install skills and agents at build/runtime
- Add Kagi MCP and package type support
- Handle non-npm MCP packages at build time
- Generic OP_*_REF secret loading convention
- Add setup-git, setup-gh, setup-glab container commands
- Update setup commands and add unit tests
- Update and add Claude skills, agents, and templates
- Add project-specific skills for feature scripts and test framework

### Changed

- Move figma from core plugins to optional
- Delete legacy setup scripts and CI exclusions
- Move GitHub/GitLab MCPs to registry and harden startup
- Use pre-commit for linting instead of duplicated checks

### Documentation

- Document pre-installed skills and agents
- Document generic OP_*_REF secret loading convention
- Document container setup commands and git OP_*_REF vars

### Fixed

- Remove double setup/teardown in ollama unit tests
- Exclude claude templates from PyMarkdown linting
- Pin biome version and fix missing trailing newline
- Update dev-tools feature script
- Enable PyMarkdown front-matter extension instead of excluding files
- Use empty PATH for CLI-missing tests to fix CI failures
- Resolve all PyMarkdown violations in template files
- Restore executable permission on tests/framework.sh
- Rewrite shell permission hook to fix git index, not just filesystem

### Miscellaneous

- Update dependency versions and sync biome schema automatically
- Ignore CVE-2025-68121 in cosign until upstream fix
- Update config, IDE settings, and biome schema

### Testing

- Add tests for MCP registry and extra MCPs
- Add integration tests for skills and agents
- Add Kagi MCP tests and documentation
- Add OP_*_REF tests and clean up docker-compose env vars
- Add unit tests for secrets management (167 tests)
- Add unit tests for checksum and version validation (114 tests)
- Add unit tests for error messages, cache utils, JSON logging (79 tests)
- Add unit tests for bin scripts, jdtls installer, metrics exporter (139 tests)
- Expand coverage for 6 existing test suites (+77 tests)

### Style

- Apply biome formatting to version-compatibility-matrix

## [4.14.5] - 2026-02-08

### Added

- Accept flexible version formats for Python, Rust, Ruby
- Add auto-setup watcher and improve git platform detection

### Documentation

- Update documentation for new features and improvements

### Fixed

- Improve plugin install reliability and MCP detection
- Sync feature documentation with actual installations
- Load .env file into container environment
- Replace deprecated tfsec with Trivy (CVE-2025-21613)

### Miscellaneous

- Reorganize build args with comments
- Update project dictionary
- Automated version updates to v4.14.5
- Update compatibility matrix with passing test results

### Testing

- Add unit tests for pattern matching functions
- Update system tools list to match actual installations

## [4.14.4] - 2026-02-04

### Added

- Add release channel selection
- Auto-load MCP tokens from 1Password

### Fixed

- Configure VS Code to add words to project-words.txt
- Restore executable permissions on shell scripts

### Miscellaneous

- Migrate config to Biome 2.x schema
- Update dependency versions
- Release patch version with dependency updates

## [4.14.3] - 2026-02-01

### Changed

- Split Claude Code setup into separate feature script

### Documentation

- Update Claude Code documentation for claude-code-setup.sh
- Document Claude Code authentication workflow

### Fixed

- Update kubectl to v1.33 for Debian 13 GPG compatibility
- Update biome and kubectl version detection
- Update biome to 2.3.13 with new download URL

### Miscellaneous

- Add env_file support to docker-compose examples
- Update tool versions

### Style

- Fix YAML array formatting

## [4.14.2] - 2026-01-30

### Added

- Consolidate Claude Code plugin and MCP setup

## [4.14.1] - 2026-01-25

### Added

- Add shared jdtls installation library
- Install jdtls in Java, Kotlin, and Android dev features
- Add jdtls to Claude Code LSP plugin detection
- Add jdtls version checking and updates

### Documentation

- Add jdtls to LSP documentation
- Remove stale roadmap references

### Fixed

- Dynamically fetch download filename from Eclipse servers
- Remove cargo-release toml_edit workaround

### Miscellaneous

- Remove obsolete roadmap migration script
- Remove toml_edit version tracking
- Remove cargo-release/toml_edit update notifications

## [4.14.0] - 2026-01-25

### Added

- Add Kotlin language support
- Add Android SDK support
- Add Android and Kotlin build stages
- Add Kotlin and Android version management
- Add Kotlin language server integration

### Documentation

- Add Android/Kotlin examples and architecture guide
- Add Kotlin and Android to feature documentation

### Fixed

- Inline Java version display in startup script

### Testing

- Add Kotlin and Android test suites

## [4.13.4] - 2026-01-25

### Miscellaneous

- Automated version updates to v4.13.4
- Update compatibility matrix with passing test results

## [4.13.3] - 2026-01-18

### Miscellaneous

- Automated version updates to v4.13.3
- Update compatibility matrix with passing test results

## [4.13.2] - 2026-01-11

### Miscellaneous

- Automated version updates to v4.13.2
- Update compatibility matrix with passing test results

## [4.13.1] - 2026-01-04

### Added

- Auto-configure LSP plugins for Claude Code

### Miscellaneous

- Automated version updates to v4.13.1
- Update compatibility matrix with passing test results

## [4.13.0] - 2026-01-03

### Added

- Add Claude Code LSP and MCP server integrations
- Smart MCP config with git platform detection
- Add cargo-sweep with automatic cleanup
- Add cron feature with cargo-sweep migration

### Changed

- Move LSP servers to language dev features
- Rename CLAUDE.md to AGENTS.md with symlink
- Start daemon in entrypoint before user drop

### Fixed

- Use first-startup script for MCP config creation
- Cache permissions and MCP config using CLI
- Use sudo for daemon startup when available

## [4.12.8] - 2025-12-28

### Fixed

- Ignore devcontainer.json and remove invalid linter key

### Miscellaneous

- Sync extension recommendations across configs
- Automated version updates to v4.12.8
- Update compatibility matrix with passing test results

## [4.12.7] - 2025-12-21

### Fixed

- Filter out Go pre-release versions

### Miscellaneous

- Automated version updates to v4.12.7
- Update compatibility matrix with passing test results

## [4.12.6] - 2025-12-14

### Added

- Add cargo-modules for crate visibility analysis

### Fixed

- Add libclang-dev for bindgen support
- Correct ll and la listing behavior

### Miscellaneous

- Automated version updates to v4.12.6
- Update compatibility matrix with passing test results

## [4.12.5] - 2025-12-09

### Added

- Add INCLUDE_KEYBINDINGS feature for terminal shortcuts
- Add Shift+Return for soft line continuation
- Add tini for proper zombie process reaping

### CI/CD

- Exclude polyglot from security scans

### Fixed

- Set correct permissions on shell scripts
- Remove Shift+Return binding

### Miscellaneous

- Update la alias to show . and .. entries
- Fix formatting from pre-commit hooks

## [4.12.4] - 2025-12-07

### Added

- Add cargo-release and taplo-cli
- Track cargo-release and notify on updates
- Track toml_edit and notify on updates

### Fixed

- Ignore whitespace-only GPG key changes
- Pin cargo-release to 0.25.21
- Pin cargo-release to 0.25.18
- Build cargo-release from source with pinned toml_edit
- Fix permissions for cargo-release build temp directory
- Correct toml_edit git tag format
- Use latest cargo-release with pinned toml_edit

### Miscellaneous

- Automated version updates to v4.12.4
- Update compatibility matrix with passing test results

## [4.12.3] - 2025-12-06

### Added

- Add Biome linter/formatter
- Add Biome to automated version management

### Changed

- Replace Node tooling with pre-commit framework
- Migrate from custom .githooks to pre-commit framework
- Replace markdownlint-cli with pymarkdown

### Fixed

- Resolve shellcheck warnings across lib/ and bin/ scripts
- Remove cargo-edit dependency (superseded by cargo add/remove)
- Install pre-commit in postCreateCommand
- Correct healthcheck syntax and remove obsolete version
- Only alert on actual GPG key file changes

### Miscellaneous

- Exclude pre-commit config from line-length check
- Automated version updates to v4.12.3
- Update compatibility matrix with passing test results

### Testing

- Add Biome to unit tests

### Style

- Apply pre-commit linting and formatting fixes

## [4.12.2] - 2025-11-30

### Documentation

- Update documentation for recent Docker socket and base image changes
- Additional updates for Debian trixie default and rbenv removal
- Update examples and tests to use Debian 13 (trixie) as default

### Fixed

- Restore full changelog and fix auto-patch shallow clone
- Prevent double-counting in test framework pass/fail/skip
- Migrate template tests to main framework and fix flaky CI

## [4.12.1] - 2025-11-30

### Fixed

- Strip trailing blank lines from generated CHANGELOG
- Add execute permission to test framework script
- Handle timeout gracefully in JSON output validation test

### Miscellaneous

- Automated version updates to v4.12.1
- Update compatibility matrix with passing test results

## [4.12.0] - 2025-11-26

### Fixed

- Restore file and directory permissions
- Docker socket permissions via root entrypoint
- Run container as non-root with sudo for Docker socket

## [4.11.0] - 2025-11-25

### Added

- Add fixuid for runtime UID/GID remapping
- Add fixuid to version check and update scripts

### Changed

- Use parameter expansion for version overrides

### Fixed

- Add Docker socket permission fix in entrypoint
- Support parameter expansion in version check/update scripts

### Miscellaneous

- Remove host-side Docker socket setup
- Update tool versions

### Testing

- Add tests for Docker socket fix and fixuid
- Add tests for parameter expansion version extraction

## [4.10.1] - 2025-11-23

### Fixed

- Fix sed syntax errors in check-versions.sh
- Fix Dockerfile ARG pattern matching in update-versions.sh
- Fix spacing bugs in check-versions.sh commands

### Miscellaneous

- Update dependency versions

### Testing

- Add tests to catch syntax errors in check-versions.sh

## [4.10.0] - 2025-11-20

### Added

- Add standalone Docker socket permission fix script
- Add VS Code devcontainer configuration
- Add comprehensive version tracking for all hardcoded tools
- Migrate key feature scripts to use centralized apt-utils
- Migrate more feature scripts to use apt-utils
- Migrate -dev scripts to use apt-utils
- Update remaining -dev scripts and AWS to use apt-utils
- Complete migration of all feature scripts to apt-utils
- Migrate to Debian Trixie and GitHub (v4.0.0)
- Add Trivy container security scanning to CI/CD
- Add Gitleaks secret scanning to CI/CD
- Add shellcheck enforcement to CI with comprehensive fixes
- Add Trivy GitHub Action version tracking
- Pin Poetry version and update version tracking documentation
- Add Debian version detection and conditional package installation
- Add arm64 support to Maven Daemon installation
- Automated patch release system with Pushover notifications
- Automate CHANGELOG generation with git-cliff
- Add git-cliff to dev-tools feature
- Add eza support for modern ls replacement with Debian version detection
- Add failure notification to version-check job
- Add .dockerignore to prevent secrets in build context
- Add checksum verification utilities for supply chain security
- Add checksum verification to kubernetes.sh
- Add automated checksum updater system
- Integrate krew tracking and checksum updates in version system
- Add dev-tools checksum updater script
- Add checksum verification to dev-tools.sh
- Add SHA256 checksum verification to golang.sh
- Add checksum verification to terraform.sh (Phase 5)
- Complete terraform.sh checksum integration (Phase 5)
- Complete rust.sh checksum integration (Phase 6 partial)
- Complete mojo.sh checksum integration (Phase 6 complete)
- Fix node.sh CRITICAL curl | bash vulnerability (Phase 7 - 1/2)
- Fix cloudflare.sh CRITICAL curl | bash vulnerability (Phase 7 complete)
- Add SHA256 verification to ruby.sh (Phase 8 - 1/4)
- Add partial version resolution support to Ruby
- Add partial version resolution support to Go
- Add GPG signature verification to AWS CLI v2 installation
- Add checksum verification to java-dev.sh tools
- Add checksum verification for dive .deb package (Phase 9 complete)
- Add checksum verification for terragrunt (Phase 10 started)
- Add checksum verification for duf and glab (Phase 10 complete)
- Secure install scripts - Ollama direct download, Claude verified safe (Phase 11 complete)
- Add calculated checksum verification for tools without published checksums (Phase 12 complete)
- Add checksum verification for JBang (Phase 13 - 1/4)
- Add JBang checksum verification and fix heredoc bug in java-dev
- Add checksum verification for all remaining downloads (Phase 13 complete)
- Add retry logic with exponential backoff for external API calls
- Add tidyverse to r-dev for modern R data science workflows
- Automate GitHub release creation in release script and auto-patch workflow
- Add comprehensive container healthcheck system
- Add list-features.sh script with JSON output and filtering
- Add standardized feature configuration summaries
- Add feature summaries to all 26 remaining feature scripts
- Add filtering and help to check-installed-versions.sh
- Add timeout configuration to all checksum fetch operations
- Add environment variable validation schema and validator
- Add download progress indicators and fix schema patterns
- Add centralized cleanup handling for interrupted builds
- Add comparison mode and fix bugs in check-installed-versions.sh
- Add comprehensive build metrics tracking system
- Add comprehensive version compatibility testing system
- Add production container examples and fix logging initialization
- Replace Docker socket auto-fix with secure group-based access [**BREAKING**]
- Add 4-tier checksum verification system with version resolution
- Add unified signature verification system with GPG + Sigstore support
- Integrate GPG/Sigstore signature verification into 4-tier checksum system
- Add pinned checksums database (lib/checksums.json) with Tier 2 verification
- Add automated checksum database maintenance script
- Complete automated checksum maintenance with workflow integration and documentation
- Add pre-push git hook with shellcheck and unit test validation
- Extract Node.js project templates to external files
- Extract R project templates from embedded code
- Extract Rust project templates from embedded code
- Extract Mojo project templates from embedded code
- Extract Java templates from embedded code
- Add configuration validation framework for runtime validation
- Add case-sensitivity detection for cross-platform development
- Add production-ready Kubernetes deployment templates
- Add production-ready CI/CD pipeline templates
- Add comprehensive code quality checks and formatters
- Install quality check tools automatically
- Add comprehensive secret management integrations
- Add Docker Secrets and GCP Secret Manager integrations
- Add YAML validation to pre-push hook
- Add comprehensive observability stack
- Add GitHub CLI authentication via 1Password
- Add script to migrate roadmap to GitHub Issues
- Add pip-audit for vulnerability scanning
- Add cargo-audit and cargo-deny for security scanning
- Add go-security-check function for vulnerability scanning
- Add cargo-geiger for unsafe code detection
- Implement resource limits to prevent exhaustion (Fixes #6)
- Add container startup time metrics
- Add graceful shutdown handlers to entrypoint
- Implement Sigstore verification for Python 3.11.0+
- Install cosign for Sigstore verification
- Add cosign to version check/update scripts
- Add secure PATH validation (Issue #3)
- Add secure PATH validation (Issue #3)
- Add build dependency cleanup for production images (Issue #23)
- Add GPG verification for Node.js and Python
- Add GPG verification for Terraform/HashiCorp
- Complete Terraform GPG verification implementation
- Add cosign for Sigstore image/binary verification
- Add Sigstore verification for kubectl binaries
- Add Go (Golang) GPG signature verification
- Add automated GPG key updates with critical security notifications
- Add compliance documentation, logging levels, and security improvements
- Add custom health checks, shell completion tests, and benchmarks
- Enhance CI with markdown linting, Trivy scanning, and benchmarks
- Add JSON logging build arg and compliance documentation
- Add security testing automation and component inventory
- Add TLS/mTLS encryption in transit examples
- Add MFA integration documentation
- Add compliance validation mode to config validator
- Add security context, backup validation, and log analysis
- Add shell hardening for production environments
- Add mandatory audit logging system
- Add immutable storage configurations for audit logs
- Add Falco runtime security monitoring for compliance
- Add OPA Gatekeeper policy enforcement for compliance
- Add automated backup and disaster recovery with Velero
- Add runtime anomaly detection baseline and tuning
- Add retry logic to all GPG key downloads
- Add file permissions check to pre-commit and pre-push

### CI/CD

- Add integration tests to workflow and status badges to README
- Switch testing from minimal to python-dev variant
- Switch testing from node-dev to cloud-ops variant
- Enable all integration test variants

### Changed

- Replace skipped tests with meaningful minimal image validation
- Extract shared utilities to bin/lib/
- Implement dynamic checksum fetching for flexible version support
- Remove redundant fallback checksums from golang.sh
- Migrate kubernetes.sh to dynamic checksum fetching
- Migrate dev-tools.sh to dynamic checksum fetching
- Migrate docker.sh to dynamic checksum fetching for lazydocker
- Deduplicate checksum fetching code
- Extract cache-utils.sh shared utility to eliminate duplication
- Extract path-utils.sh shared utility to eliminate PATH manipulation duplication
- Extract Go project templates from go-new function (Item #23 WIP)
- Replace heredocs with Go template loader in golang.sh
- Standardize project scaffolding to {lang}-init naming convention
- Extract Ruby config templates to dedicated files
- Use 'command find' consistently to avoid alias interference
- Add command prefix to avoid alias interference
- Add command prefix to sed, cat, rm, mv, cp, curl, wget
- Reorganize layer ordering for optimal caching
- Use shared retry-utils for component install

### Documentation

- Add unit test documentation to README
- Update CI push authentication to reflect current implementation
- Add comprehensive security scanning and project initialization design
- Update documentation for GitHub Actions migration
- Update version tracking documentation
- Add comprehensive troubleshooting guide
- Update ANALYSIS.md to reflect completed improvements
- Restructure README for better navigation
- Update README with improved test coverage
- Update ANALYSIS.md to reflect completed testing work
- Update CHANGELOG for post-4.0.0 improvements and fixes
- Remove completed file permissions issue from ANALYSIS.md
- Enhance troubleshooting guide with Debian compatibility and recent fixes
- Update ANALYSIS.md to reflect completed troubleshooting documentation
- Update CHANGELOG with integration test PROJECT_PATH fix
- Add comprehensive Debian version compatibility guide
- Update CHANGELOG with recent fixes and features
- Update README with accurate feature counts and Debian support
- Update README with complete test count including integration tests
- Update .env.example to focus on 1Password integration
- Add SECURITY.md with vulnerability reporting procedures
- Add Docker socket security guidance to README
- Update checksum verification inventory
- Add Docker build testing guidance to CLAUDE.md
- Update checksum verification inventory with Phase 1 & 2 completion
- Document version update script behavior for golang
- Update checksum verification inventory with test completion
- Update checksum verification inventory with Phase 4 completion
- Update inventory with comprehensive security audit findings
- Update inventory - Phase 7 complete (node.sh + cloudflare.sh)
- Add partial version resolution analysis
- Update inventory for Phase 8 completion
- Remove outdated guide and add implementation section to inventory
- Rename checksum-verification-inventory.md to checksum-verification.md
- Add comprehensive security hardening roadmap
- Add container image security to hardening roadmap
- Comprehensive documentation cleanup and reorganization
- Update security hardening progress - Phases 1 & 2 complete
- Document secrets exposure risks in build arguments (Issue #11)
- Update security hardening status - Phases 3 & 4 complete
- Update SECURITY.md version and timestamp
- Mark issue #12 (Docker socket security) as complete
- Update security hardening status - Phase 5 complete
- Update README with security hardening improvements
- Update SECURITY.md with comprehensive security hardening details
- Remove outdated ANALYSIS.md file
- Move security-hardening.md to main docs directory
- Add comprehensive codebase review and improvements roadmap
- Update roadmap with completed credential protection work
- Add comprehensive emergency rollback procedures
- Add comprehensive environment variables reference
- Expand troubleshooting guide with comprehensive build-time issues
- Add comprehensive production deployment guide
- Add comprehensive feature dependencies documentation
- Update roadmap with completed improvements
- Add comprehensive version migration guide
- Add comprehensive cache strategy documentation
- Update roadmap with Option A Quick Wins completion
- Add comprehensive contributing guidelines
- Update roadmap with Option B Code Quality completion
- Verify comment formatting already standardized
- Update roadmap with Option C: Reliability completion
- Update roadmap with Option D: Usability completion
- Add CHANGELOG format documentation
- Document exit code conventions in CONTRIBUTING.md
- Update roadmap with Option F: Minor Issues completion
- Add HIGH priority item for pre-push git hook
- Update pre-push hook item to include unit tests
- Update roadmap with Ruby checksum fixes and flexible version resolution
- Mark roadmap item #2 (passwordless sudo) as complete
- Mark roadmap item #3 (Docker socket auto-fix) as complete
- Add case-sensitive filesystem roadmap item and renumber
- Mark roadmap Item #4 as COMPLETE - flexible version resolution for all 6 languages
- Mark roadmap item #32 (Pre-Push Git Hook) as complete
- Mark roadmap Items #20 and #21 as complete
- Update roadmap to mark Item #23 complete for all languages
- Update roadmap to mark Item #15 complete
- Add configuration validation framework documentation
- Streamline roadmap by removing completed item details
- Update progress summary with completed items
- Add pragmatic testing strategy
- Add Docker for Mac case-sensitivity guide
- Reorganize documentation into categorized structure
- Archive improvements roadmap after GitHub Issues migration
- Consolidate security scanning design and remove docs/planned
- Update security-checksums.md with completed signature verification
- Add encryption-at-rest docs, operational runbooks, and Trivy ignore
- Add incident response, data classification, and software allowlist
- Update build-args schema with all current build arguments

### Fixed

- Add Docker socket permission handling in docker.sh
- Add flexible authentication for CI push operations
- Add complete version checking and updating for Java dev tools
- Fix Node.js installation and add version pinning support
- Resolve CI branch switching conflict with version-updates.json
- Resolve CI push conflicts in version update job
- Fix Node.js installation script logging initialization order
- Add version validation to prevent null values and fix GitLab CI schedule
- Handle full kubectl version format in kubernetes.sh
- Add retry mechanism for apt operations to handle network issues
- Complete R feature migration to apt-utils
- Update base setup and unit tests to use apt-utils
- Export apt_retry function for use in other scripts
- Add missing apt_retry function definition
- Fix apt-utils test patterns to match actual function definitions
- Add executable permissions to feature and base scripts
- Configure Gitleaks to scan files instead of git history
- Remove invalid args parameter from gitleaks action
- Fetch full git history for Gitleaks scanning
- Only upload Trivy results if scan succeeds
- Correct image tag format in security scan
- Use simple branch-variant tag for security scanning
- Add backwards compatibility for apt-key deprecation
- Add PROJECT_PATH=. to all integration tests for standalone builds
- Resolve shellcheck warnings in apt-utils.sh
- Remove Debian 12+ requirement to support Debian 11
- CRITICAL - Fix CI build args format preventing feature installation
- Use dynamic Debian codename in R repository URL
- CRITICAL - Integration tests now use pre-built images from registry
- CRITICAL - Correct YAML multiline interpolation in build args
- Add rust-golang variant to build job to match integration tests
- CI integration tests and add incremental testing support
- Minimal test workspace path for CI-built images
- Skip custom build tests when testing pre-built minimal image
- Prevent double-counting skipped tests in test framework
- Test for actual utilities in minimal image, not vim
- Prevent double-counting failed tests in test framework
- Integration test runner exits with code 1 even when tests pass
- Use valid Python code in ruff test
- Node-dev tests - ts-node and dev tools
- Simplify ts-node test to avoid output capture issues
- Add --validate=false to kubectl test to work without API server
- Use KUBECONFIG=/dev/null for kubectl test without cluster
- Replace kubectl manifest test with output format test
- TypeScript test uses file-based compilation instead of stdin
- Add build-essential to golang-dev for CGO compilation
- Add build-essential to rust-dev and node-dev for native compilation
- Explicitly add binutils to golang-dev for ld linker
- Install binutils-gold for Go external linking on ARM64
- Update Go compilation test for Go 1.24+ module requirements
- Include rust-golang variant in security scanning
- Add automation guidance to release script cancellation message
- Separate variable declaration and assignment in release script
- Disable SHA-based Docker tags to prevent invalid tag format
- Prevent double-commit in auto-patch workflow
- Use fine-grained PAT to trigger CI on auto-patch branches
- Sanitize branch names in Docker tags for auto-patch branches
- Add version bump step and fix version extraction in auto-patch workflow
- Handle pnpm corepack signature verification failures gracefully
- Handle pnpm/yarn cache clean failures in node-deep-clean
- Add header guards to prevent multiple sourcing
- Isolate require_command test in subshell
- Fix intermittent entrypoint error handling test
- Fix dynamic Go checksum fetching and enhance test script
- Resolve R version checker hanging and output issues
- Update-versions.sh now syncs ruby.sh default with Dockerfile
- Make AWS CLI GPG fingerprint verification case-insensitive
- Handle GPG fingerprint format with variable spaces in AWS CLI verification
- Export JMH_VERSION for runtime shell functions
- Remove stray 'n' characters causing shellcheck errors
- Quote variables to resolve SC2086 shellcheck warnings
- Remove stray 'n' character in rust.sh (SC2288)
- Quote all variables to resolve SC2086 shellcheck warnings
- Disable SC2016 in shellcheckrc and fix remaining info-level issues
- Critical bug in apt_install - unquote package list for word splitting
- Remove incorrect secure-temp.sh source references
- Redirect log_message to stderr in create_secure_temp_dir
- Remove EXIT trap from create_secure_temp_dir to prevent premature cleanup
- Change secure temp directory permissions from 700 to 755
- Prevent 'Argument list too long' error in tests by not exporting TEST_OUTPUT
- Add explicit cleanup for build temp directories in feature scripts
- Make Go dev tool installations non-fatal to handle transient network errors
- Resolve test framework double-counting bug and /cache/go ownership issue
- Add missing parent cache directory creation in R and Mojo features
- Resolve test framework multi-assertion counting bug and R test package errors
- Update expected Rscript version output in R integration test
- Fix Cosign signing digest extraction in CI release job
- Remove incorrect backslash escapes in single-quoted heredocs
- Fix healthcheck script installation and set -e interaction
- Prevent alias invasion in scripts and fix Cosign signing permissions
- Add trap handlers for interrupted download cleanup
- Use install command for atomic sudo file creation
- Improve entrypoint path traversal validation
- Fix shellcheck SC2181 warnings in check-installed-versions.sh
- Replace tilde with $HOME in log_feature_summary paths
- Replace example values with placeholders in .env.example
- Export all variables before log_feature_summary calls
- Allow release script flags in any position
- Separate declaration and assignment in test-version-compatibility.sh
- Remove quotes from command in apt_retry to allow word splitting
- Export DEV_TOOLS_CACHE, CAROOT, DIRENV_ALLOW_DIR variables
- Export missing variables for log_feature_summary (batch 1)
- Export missing variables for log_feature_summary (batch 2 - final)
- Fix Ruby checksum fetching and parameter order + add production tests to CI
- Add production variant to build matrix
- Update unit tests for 4-tier verification system
- Set BUILD_LOG_DIR early to avoid permission errors in CI
- Implement proper fallback strategy for BUILD_LOG_DIR in rootless environments
- Fix shellcheck warnings in signature-verify.sh
- Fix shellcheck warnings in update-checksums.sh
- Align CI and pre-push hook to respect .gitignore
- Resolve shellcheck warnings across test suite
- Resolve remaining shellcheck warnings in test framework
- Make setup-bashrc.d unit test executable
- Eliminate command injection vectors in apt-utils.sh
- Handle grep -v edge case in path-utils when no PATH exists
- Add command prefix to remaining sed/cat/rm/mv/cp/curl instances
- Add command prefix to all test files for consistency
- Push branch before creating tag to validate commits
- Fix setup script, permissions, and linting support
- Add shellcheck disables to setup-git-ssh.sh
- Exclude setup-git-ssh.sh from pre-push shellcheck
- Exclude setup-git-ssh.sh from CI shellcheck
- Allow yamllint warnings, fail only on errors
- Skip Docker Compose validation if not installed
- Resolve shellcheck SC2155 in json-logging.sh
- Resolve shellcheck SC2155 in metrics-exporter.sh
- Remove unused variable in test_json_logging.sh
- Make library scripts executable
- Fix token handling and invalid Authorization header error
- Add run_tests helper and compatibility functions for observability tests
- Add package name validation and improve Debian version detection
- Allow version specifications in package name validation
- Fix apt_install_conditional to pass packages as separate args
- Use /tmp/container-metrics instead of /var/run
- Use separate .sig and .crt files for Python verification
- Ensure shell scripts are executable
- Complete PATH validation coverage
- Use graceful fallback for pipx PATH during build
- Add graceful fallback for Poetry installation PATH
- Add defensive WORKING_DIR checks in first-startup scripts
- Add graceful fallback for PATH validation in wrangler install
- Remove build-essential from base image
- Add build dependencies for development environments
- Preserve runtime libraries during production cleanup
- Remove build tools check from minimal integration test
- Add missing export for kubectl verification function
- Resolve SC2155 warnings in update-gpg-keys.sh
- Resolve markdown linting errors
- Resolve shellcheck warnings in inventory-components.sh
- Replace hard tabs with spaces in security-testing.md
- Update cosign to 3.0.2 and fix benchmark JSON output
- Fix benchmark JSON output breaking on empty lines
- Ignore non-exploitable mkcert CVEs in Trivy scan
- Restore execute permissions on shell scripts
- Update version compatibility matrix during auto-patch process
- Suppress PATH notices by default and add unit tests
- Disable MD060 table column alignment rule
- Fix benchmark JSON output and YAML lint warnings
- Handle bc decimal output without leading zero
- Use clearer placeholder names in GCP example
- Use awk instead of bc for benchmark calculations
- Add retry logic for gcloud components install
- Add robust numeric validation in benchmark script
- Remove duplicate YAML validation in pre-push hook
- Output valid JSON even when benchmark builds fail
- Redirect benchmark progress messages to stderr
- Break long lines in OPA Gatekeeper constraint templates
- Fix remaining long lines in OPA Gatekeeper constraint templates
- Only scan for vulnerabilities in blocking Trivy check
- Ignore npm dev tool transitive dependency CVEs
- Free up disk space before security scans
- Reduce security scan to representative variant subset

### Miscellaneous

- Bump version to 1.0.1
- Add results/ directory to .gitignore
- Fix Python feature script permissions
- Add cspell configuration for spell checking
- Complete version tracking and update to 2.2.8
- Remove unused env_manager.sh and buildkit dependency
- Update cspell dictionary with project-specific terms
- Update dependency versions
- Release patch version with dependency updates
- Apply automated formatting
- Update dependency versions
- Release patch version with dependency updates
- Update dependency versions
- Release patch version with dependency updates
- Update cspell dictionary with new project words
- Update cspell dictionary with new project words
- Add executable permissions to shell scripts
- Bump version correctly
- Use correct github action version
- Remove GitLab CI/CD configuration files
- Update GitHub Actions to latest versions
- Migrate base image from Debian Bookworm to Trixie
- Update language and tool versions
- Update tool versions in feature scripts
- Simplify VS Code workspace settings
- Make setup-git-ssh.sh executable
- Fix inconsistent version pinning for Helm
- Clean up outdated pyenv/rbenv references
- Add example names to cSpell dictionary
- Update Trivy action to v0.30.0
- Update dependency versions
- Update cspell dictionary with binutils
- Automated version updates
- Roll back Rust to 1.90.0 to test auto-patch workflow
- Automated version updates to v4.3.2
- Add cat to auto-approved bash commands for Claude Code
- Fix shellcheck warnings and add R to CI test matrix
- Remove .claude directory from version control
- Exclude checksum database backup files from git
- Update cspell dictionary with new technical terms
- Make Mojo template test script executable
- Automated version updates to v4.9.1
- Remove TODO comment and track in GitHub issue #22

### Security

- Remove deprecated npm packages from Node.js dev tools
- Add Docker socket security warnings (Issue #12)
- Change ENABLE_PASSWORDLESS_SUDO default to false
- Fix remaining linting issues for clean pre-commit

### Testing

- Add comprehensive unit test framework
- Add comprehensive tests for new version tracking features
- Add tests for release cancellation message and auto-confirmation
- Fix release tests to prevent modifying actual VERSION file
- Fix release auto-confirmation test to avoid version bumps
- Add comprehensive integration test suite
- Add Debian version compatibility matrix to CI
- Add comprehensive python-dev integration tests
- Add comprehensive node-dev tests and enable in CI
- Enhance cloud-ops, polyglot, and rust-golang integration tests
- Make pnpm integration test non-fatal for corepack issues
- Add comprehensive unit tests for refactored code
- Add comprehensive unit tests for dev-tools checksum verification
- Add quick feature test script for isolated feature testing
- Simplify dev-tools checksum tests to use pattern matching
- Remove obsolete kubernetes-checksums updater test
- Add checksum verification tests to kubernetes feature
- Add checksum verification tests to golang feature
- Add integration test for R development environment
- Add comprehensive error message verification tests
- Add production helper unit tests and multi-runtime integration test
- Add unit tests for Go template system

### Improve

- Add helpful error message when release is cancelled
- Add VS Code workspace settings and improve gitignore

### Security

- Fix CRITICAL command injection vulnerability in version checking
- Add container image digests and Cosign signing
- Add optional passwordless sudo control
- Add safe_eval wrapper for tool initialization
- Add path validation for startup scripts
- Add checksum verification for Claude Code installer
- Add version validation to prevent shell injection
- Add safer 1Password credential handling (Issue #6)
- Implement atomic cache directory creation (#8)
- Validate completion outputs before sourcing (#9)
- Sanitize user function inputs to prevent injection (#10)
- Add secure temp directory pattern - Batch 1 (#13)
- Secure temp directories - Batch 2 (#13)
- Secure temp directories - Batch 3 Final (#13)
- Add comprehensive credential leak prevention system

### Style

- Apply prettier formatting to all files
- Fix markdownlint issues across all markdown files
- Fix prettier formatting in Node.js GPG keys README
- Fix markdownlint issue - add language to code fence
- Fix prettier and markdownlint formatting in README
- Format TLS documentation files

[4.24.2]: https://github.com/joshjhall/containers/compare/v4.24.1...v4.24.2
[4.24.1]: https://github.com/joshjhall/containers/compare/v4.24.0...v4.24.1
[4.24.0]: https://github.com/joshjhall/containers/compare/v4.23.4...v4.24.0
[4.23.4]: https://github.com/joshjhall/containers/compare/v4.23.3...v4.23.4
[4.23.3]: https://github.com/joshjhall/containers/compare/v4.23.2...v4.23.3
[4.23.2]: https://github.com/joshjhall/containers/compare/v4.23.1...v4.23.2
[4.23.1]: https://github.com/joshjhall/containers/compare/v4.23.0...v4.23.1
[4.23.0]: https://github.com/joshjhall/containers/compare/v4.22.2...v4.23.0
[4.22.2]: https://github.com/joshjhall/containers/compare/v4.22.1...v4.22.2
[4.22.1]: https://github.com/joshjhall/containers/compare/v4.22.0...v4.22.1
[4.22.0]: https://github.com/joshjhall/containers/compare/v4.21.3...v4.22.0
[4.21.3]: https://github.com/joshjhall/containers/compare/v4.21.2...v4.21.3
[4.21.2]: https://github.com/joshjhall/containers/compare/v4.21.1...v4.21.2
[4.21.1]: https://github.com/joshjhall/containers/compare/v4.21.0...v4.21.1
[4.21.0]: https://github.com/joshjhall/containers/compare/v4.20.3...v4.21.0
[4.20.3]: https://github.com/joshjhall/containers/compare/v4.20.2...v4.20.3
[4.20.2]: https://github.com/joshjhall/containers/compare/v4.20.1...v4.20.2
[4.20.1]: https://github.com/joshjhall/containers/compare/v4.20.0...v4.20.1
[4.20.0]: https://github.com/joshjhall/containers/compare/v4.19.27...v4.20.0
[4.19.27]: https://github.com/joshjhall/containers/compare/v4.19.26...v4.19.27
[4.19.26]: https://github.com/joshjhall/containers/compare/v4.19.25...v4.19.26
[4.19.25]: https://github.com/joshjhall/containers/compare/v4.19.24...v4.19.25
[4.19.24]: https://github.com/joshjhall/containers/compare/v4.19.23...v4.19.24
[4.19.23]: https://github.com/joshjhall/containers/compare/v4.19.22...v4.19.23
[4.19.22]: https://github.com/joshjhall/containers/compare/v4.19.21...v4.19.22
[4.19.21]: https://github.com/joshjhall/containers/compare/v4.19.20...v4.19.21
[4.19.20]: https://github.com/joshjhall/containers/compare/v4.19.19...v4.19.20
[4.19.19]: https://github.com/joshjhall/containers/compare/v4.19.18...v4.19.19
[4.19.18]: https://github.com/joshjhall/containers/compare/v4.19.17...v4.19.18
[4.19.17]: https://github.com/joshjhall/containers/compare/v4.19.16...v4.19.17
[4.19.16]: https://github.com/joshjhall/containers/compare/v4.19.15...v4.19.16
[4.19.15]: https://github.com/joshjhall/containers/compare/v4.19.14...v4.19.15
[4.19.14]: https://github.com/joshjhall/containers/compare/v4.19.13...v4.19.14
[4.19.13]: https://github.com/joshjhall/containers/compare/v4.19.12...v4.19.13
[4.19.12]: https://github.com/joshjhall/containers/compare/v4.19.11...v4.19.12
[4.19.11]: https://github.com/joshjhall/containers/compare/v4.19.10...v4.19.11
[4.19.10]: https://github.com/joshjhall/containers/compare/v4.19.9...v4.19.10
[4.19.9]: https://github.com/joshjhall/containers/compare/v4.19.8...v4.19.9
[4.19.8]: https://github.com/joshjhall/containers/compare/v4.19.7...v4.19.8
[4.19.7]: https://github.com/joshjhall/containers/compare/v4.19.6...v4.19.7
[4.19.6]: https://github.com/joshjhall/containers/compare/v4.19.5...v4.19.6
[4.19.5]: https://github.com/joshjhall/containers/compare/v4.19.4...v4.19.5
[4.19.4]: https://github.com/joshjhall/containers/compare/v4.19.3...v4.19.4
[4.19.3]: https://github.com/joshjhall/containers/compare/v4.19.2...v4.19.3
[4.19.2]: https://github.com/joshjhall/containers/compare/v4.19.1...v4.19.2
[4.19.1]: https://github.com/joshjhall/containers/compare/v4.19.0...v4.19.1
[4.19.0]: https://github.com/joshjhall/containers/compare/v4.18.3...v4.19.0
[4.18.3]: https://github.com/joshjhall/containers/compare/v4.18.2...v4.18.3
[4.18.2]: https://github.com/joshjhall/containers/compare/v4.18.1...v4.18.2
[4.18.1]: https://github.com/joshjhall/containers/compare/v4.18.0...v4.18.1
[4.18.0]: https://github.com/joshjhall/containers/compare/v4.17.2...v4.18.0
[4.17.2]: https://github.com/joshjhall/containers/compare/v4.17.1...v4.17.2
[4.17.1]: https://github.com/joshjhall/containers/compare/v4.17.0...v4.17.1
[4.17.0]: https://github.com/joshjhall/containers/compare/v4.16.1...v4.17.0
[4.16.1]: https://github.com/joshjhall/containers/compare/v4.16.0...v4.16.1
[4.16.0]: https://github.com/joshjhall/containers/compare/v4.15.13...v4.16.0
[4.15.13]: https://github.com/joshjhall/containers/compare/v4.15.12...v4.15.13
[4.15.12]: https://github.com/joshjhall/containers/compare/v4.15.11...v4.15.12
[4.15.11]: https://github.com/joshjhall/containers/compare/v4.15.10...v4.15.11
[4.15.10]: https://github.com/joshjhall/containers/compare/v4.15.9...v4.15.10
[4.15.9]: https://github.com/joshjhall/containers/compare/v4.15.8...v4.15.9
[4.15.8]: https://github.com/joshjhall/containers/compare/v4.15.7...v4.15.8
[4.15.7]: https://github.com/joshjhall/containers/compare/v4.15.6...v4.15.7
[4.15.6]: https://github.com/joshjhall/containers/compare/v4.15.5...v4.15.6
[4.15.5]: https://github.com/joshjhall/containers/compare/v4.15.4...v4.15.5
[4.15.4]: https://github.com/joshjhall/containers/compare/v4.15.3...v4.15.4
[4.15.3]: https://github.com/joshjhall/containers/compare/v4.15.2...v4.15.3
[4.15.2]: https://github.com/joshjhall/containers/compare/v4.15.1...v4.15.2
[4.15.1]: https://github.com/joshjhall/containers/compare/v4.15.0...v4.15.1
[4.15.0]: https://github.com/joshjhall/containers/compare/v4.14.5...v4.15.0
[4.14.5]: https://github.com/joshjhall/containers/compare/v4.14.4...v4.14.5
[4.14.4]: https://github.com/joshjhall/containers/compare/v4.14.3...v4.14.4
[4.14.3]: https://github.com/joshjhall/containers/compare/v4.14.2...v4.14.3
[4.14.2]: https://github.com/joshjhall/containers/compare/v4.14.1...v4.14.2
[4.14.1]: https://github.com/joshjhall/containers/compare/v4.14.0...v4.14.1
[4.14.0]: https://github.com/joshjhall/containers/compare/v4.13.4...v4.14.0
[4.13.4]: https://github.com/joshjhall/containers/compare/v4.13.3...v4.13.4
[4.13.3]: https://github.com/joshjhall/containers/compare/v4.13.2...v4.13.3
[4.13.2]: https://github.com/joshjhall/containers/compare/v4.13.1...v4.13.2
[4.13.1]: https://github.com/joshjhall/containers/compare/v4.13.0...v4.13.1
[4.13.0]: https://github.com/joshjhall/containers/compare/v4.12.8...v4.13.0
[4.12.8]: https://github.com/joshjhall/containers/compare/v4.12.7...v4.12.8
[4.12.7]: https://github.com/joshjhall/containers/compare/v4.12.6...v4.12.7
[4.12.6]: https://github.com/joshjhall/containers/compare/v4.12.5...v4.12.6
[4.12.5]: https://github.com/joshjhall/containers/compare/v4.12.4...v4.12.5
[4.12.4]: https://github.com/joshjhall/containers/compare/v4.12.3...v4.12.4
[4.12.3]: https://github.com/joshjhall/containers/compare/v4.12.2...v4.12.3
[4.12.2]: https://github.com/joshjhall/containers/compare/v4.12.1...v4.12.2
[4.12.1]: https://github.com/joshjhall/containers/compare/v4.12.0...v4.12.1
[4.12.0]: https://github.com/joshjhall/containers/compare/v4.11.0...v4.12.0
[4.11.0]: https://github.com/joshjhall/containers/compare/v4.10.1...v4.11.0
[4.10.1]: https://github.com/joshjhall/containers/compare/v4.10.0...v4.10.1
[4.10.0]: https://github.com/joshjhall/containers/compare/v4.9.2...v4.10.0
