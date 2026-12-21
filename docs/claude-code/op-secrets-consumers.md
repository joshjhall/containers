# Resolved Secrets Are Not Exported Into Shells

Companion to [Secrets & Setup](secrets-and-setup.md), which covers the
`OP_*_REF` / `OP_*_FILE_REF` conventions this page builds on.

**Rule:** a resolved `OP_<NAME>_REF` value is never exported into a shell's
environment. Shells (`~/.bashrc` and `BASH_ENV=/etc/bash_env`) export only the
cache's non-secret entries:

- `GIT_USER_NAME` and `GIT_USER_EMAIL`
- each `OP_<NAME>_FILE_REF` target, whose value is a `/dev/shm` path rather
  than the secret itself

Consumers read the secret at the point of use instead:

| Consumer                                                    | How it gets the secret                                                                                           |
| ----------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------- |
| `setup-git`, `setup-gh`, `setup-glab`                       | Source the cache in their own process via `_wait-for-op-cache`                                                   |
| Registry MCPs (`kagi`, `github`, `gitlab`, `brave-search`, …) | Command wrapped in `with-op-secrets`, which injects the named secret into that one server process               |
| Claude Code / Zed ACP (`ANTHROPIC_AUTH_TOKEN`)              | `claude()` wrapper and `claude-acp-launch` re-resolve the ref via `claude-auth-refresh`, then read `/dev/shm/anthropic-auth-token` per process |
| Your own commands                                           | `with-op-secrets NAME -- cmd` or `with-op-secrets DEST=SRC -- cmd`                                               |

**Why:** editors attach to a devcontainer by first probing a login shell's
environment. They then pass **every** variable they found as a `-e NAME=value`
flag on each `docker exec` they run. Both Zed and VS Code do this through the
devcontainers CLI's `userEnvProbe`, which defaults to `loginInteractiveShell`
(devcontainers/cli#1317).

Those command lines are readable by any user on the host who runs `ps`. Process
monitors and agent transcripts capture them too. An exported secret therefore
leaks off the container as soon as an editor attaches (#1870).

```bash
# Run a tool that expects KAGI_API_KEY in its environment
with-op-secrets KAGI_API_KEY -- my-kagi-script

# Map a cached secret to the name the tool expects
with-op-secrets GITHUB_PERSONAL_ACCESS_TOKEN=GITHUB_TOKEN -- some-github-tool
```

`with-op-secrets` resolves each name in this order:

1. an already-set `$DEST`
2. `$SRC` from the environment
3. the `SRC` entry in `/dev/shm/op-secrets-cache`

It exports only the requested names, and only into the command it execs.

**Legacy opt-in:** setting `OP_SECRETS_EXPORT=true` restores the old behaviour,
where every cached secret is exported into each shell. Only use it when no
editor or tool forwards the shell environment off the container. Under Zed or VS
Code it puts every secret on the host's process list.

**Extra hardening:** setting `"userEnvProbe": "none"` in `devcontainer.json`
stops the probe entirely. That only treats the symptom, since any other tool that
forwards the environment would still leak. The rule above is the actual fix.

**Checking from the host.** This check is from #1870. It looks only at
variable **names**, so it never prints a value:

```sh
for p in $(pgrep -f 'docker exec'); do
  ps -o args= -p $p | grep -oE -- '-e [A-Za-z0-9_]+=' | grep -E 'TOKEN|_KEY|SECRET|PASSW'
done
```

Variables you set directly (`env_file`, `.env.secrets`, compose `environment:`)
are plain container environment and are not covered by this rule. Prefer
`OP_*_REF` for anything sensitive.
