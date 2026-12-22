# Secrets & Setup

Detailed reference for 1Password secret loading, container setup commands, and
Claude Code authentication. For a quick overview, see
[CLAUDE.md](../../CLAUDE.md#claude-code-integrations).

## How Secrets Flow Into the Container

There are two independent resolution phases. Both use the same `OP_*_REF`
naming convention but run at different times:

| Phase                    | When                                         | Script                                                                         | What it does                                                                                                                      |
| ------------------------ | -------------------------------------------- | ------------------------------------------------------------------------------ | --------------------------------------------------------------------------------------------------------------------------------- |
| **Host-side** (optional) | `initializeCommand`, before container starts | `host/init-env.sh`                                                             | Reads `.env.init`, resolves `OP_*_REF` via host `op` CLI, writes `.devcontainer/.env` for Docker Compose `env_file`               |
| **Container startup**    | Every container create/start (entrypoint)    | `lib/features/lib/op-cli/45-op-secrets.sh`                                     | Scans env for `OP_*_REF` / `OP_*_FILE_REF`, calls `op read`, writes the resolved values to the 0600 cache `/dev/shm/op-secrets-cache` |
| **Interactive shell**    | Every new bash session                       | `lib/features/lib/bashrc/65-env-secrets.sh` then `70-1password.sh` (op-cli.sh) | Sources `.env.secrets`, then loads the cache's **non-secret** entries (see below; re-fetches on cache miss)                        |

After startup, `05-cleanup-init-env.sh` shreds `.devcontainer/.env` so
resolved secrets don't persist on disk. From that point on, resolved
`OP_*_REF` secrets exist only in `/dev/shm/` (RAM-backed tmpfs) and in the
environment of the specific processes that need them.

## Automatic Secret Loading from 1Password (`OP_*_REF` convention)

When `INCLUDE_OP=true`, any environment variable matching `OP_<NAME>_REF` is
automatically resolved from 1Password into `<NAME>`. The value goes to the
secrets cache; it is **not** exported into shells (see
[Resolved secrets are not exported into shells](op-secrets-consumers.md)).
This is generic: projects can add their own refs with zero changes to the
container build system.

| Variable                     | Resolves              | Example                                  |
| ---------------------------- | --------------------- | ---------------------------------------- |
| `OP_SERVICE_ACCOUNT_TOKEN`   | _(required)_          | `ops_xxx...`                             |
| `OP_GITHUB_TOKEN_REF`        | `GITHUB_TOKEN`        | `op://Vault/GitHub-PAT/credential`       |
| `OP_GITLAB_TOKEN_REF`        | `GITLAB_TOKEN`        | `op://Vault/GitLab-PAT/credential`       |
| `OP_KAGI_API_KEY_REF`        | `KAGI_API_KEY`        | `op://Vault/Kagi-API-Key/credential`     |
| `OP_GIT_USER_NAME_REF`       | `GIT_USER_NAME`       | `op://Vault/Identity/full name`          |
| `OP_GIT_USER_EMAIL_REF`      | `GIT_USER_EMAIL`      | `op://Vault/Identity/email`              |
| `OP_GIT_AUTH_SSH_KEY_REF`    | `GIT_AUTH_SSH_KEY`    | `op://Vault/Git-Auth-Key/private key`    |
| `OP_GIT_SIGNING_SSH_KEY_REF` | `GIT_SIGNING_SSH_KEY` | `op://Vault/Git-Signing-Key/private key` |
| `OP_MY_SECRET_REF`           | `MY_SECRET`           | `op://Vault/Item/field`                  |

**Field names** depend on your 1Password item type: API_CREDENTIAL items use
`credential`, LOGIN items use `password`, SSH_KEY items use `private key`, etc.
Check your item in 1Password to find the correct field name.

**Precedence**: Direct env vars always win — if `<NAME>` is already set, the
`OP_*_REF` is skipped. If an `op read` call fails, that variable is silently
skipped and remaining refs continue to resolve.

### Resolved secrets are not exported into shells

Resolved `OP_*_REF` values reach consumers through `with-op-secrets`, never
through shell exports — see
[Resolved Secrets Are Not Exported Into Shells](op-secrets-consumers.md).

### Troubleshooting: refused secrets cache

Readers refuse `/dev/shm/op-secrets-cache` unless it is a regular file owned
by you at mode `600` (it is sourced, so anything looser could run code). When
the file exists but is refused, they fail closed: `with-op-secrets` injects
nothing and the shell loader exports no git identity. They print one line on
stderr naming the failed check — never any secret material:

```text
op-secrets-cache: refusing /dev/shm/op-secrets-cache: has mode 644 (want 600); ...
```

| Reason                    | Likely cause and fix                                                                     |
| ------------------------- | ---------------------------------------------------------------------------------------- |
| `is a symlink`            | Something replaced the cache with a link; remove it and restart the container.           |
| `is not a regular file`   | A directory or FIFO at the path; remove it and restart.                                  |
| `is not readable`         | Your own file with its read bit cleared; `chmod 600` it.                                 |
| `is owned by uid N, not M` | Written by another user (a root `docker exec`, or a UID remap); remove it and restart.  |
| `has mode NNN (want 600)` | A FUSE/bindfs overlay rewrote modes; `chmod 600` it, or keep `/dev/shm` out of the overlay. |
| `could not be stat-ed`    | `stat` is missing or unusual on this image.                                              |
| `changed while being read` | The file was swapped mid-read; retry.                                                   |

A missing cache is silent (no `OP_*_REF` configured, or not yet written). The
shell loader runs in every shell, so it reports a refusal only in interactive
shells. Scripts and editor env probes stay quiet. Each shell reports at most
once.

## File-Based Secrets (`OP_*_FILE_REF` convention)

Some credentials must be **file paths** rather than string values (e.g.,
`GOOGLE_APPLICATION_CREDENTIALS` must point to a JSON file on disk). The
`_FILE_REF` convention fetches content from 1Password, writes it to a secure
RAM-backed path, and exports the **file path** as the environment variable.

| Variable                                     | Exports                                      | Example                             |
| -------------------------------------------- | -------------------------------------------- | ----------------------------------- |
| `OP_GOOGLE_APPLICATION_CREDENTIALS_FILE_REF` | `GOOGLE_APPLICATION_CREDENTIALS` (file path) | `op://Vault/GCP-SA-Key/sa-key.json` |
| `OP_MY_CERT_FILE_REF`                        | `MY_CERT` (file path)                        | `op://Vault/TLS-Cert/cert.pem`      |

**How it works**:

- Content is fetched via `op read` (same as `_REF`, works with both Document
  items and file attachments on regular items)
- Written to `/dev/shm/` (RAM-backed tmpfs, never touches disk)
- File permissions set to `0600` (owner read/write only)
- Filename derived from the variable name (lowercase, underscores become
  dashes), e.g., `GOOGLE_APPLICATION_CREDENTIALS` -> `google-application-credentials`
- Extension derived from the URI's last path segment (e.g., `sa-key.json` ->
  `.json`; `credential` -> no extension)
- The path is exported **only once the file holds the secret**. The content is
  written to a `mktemp` temp (0600 from creation) and renamed over the final
  path with `mv -fT`, which replaces a planted symlink without following it and
  refuses a planted directory. If any step fails, the temp is removed, the
  variable is **left unset**, and a one-line warning naming the variable and
  path (never the value) goes to stderr:
  `op-secrets: could not write GCP_CREDS to /dev/shm/gcp-creds.json; not exported`.
  A failed write of `/dev/shm/op-secrets-cache` warns the same way and leaves
  any existing cache untouched.
- An `INT`/`TERM` that arrives mid-write removes the in-flight temp, so an
  interrupted startup or shell init never leaves secret content in `/dev/shm`.
  A signal that lands inside `mktemp` itself can, at worst, leave an empty
  0600 file, because content is written only after the temp is named.
- `mv -T` is GNU coreutils. op-cli installs only on apt-based (Debian/Ubuntu)
  images today, and `lib/features/op-cli.sh` fails the build on an image whose
  `mv` lacks `-T`.
- Same precedence rules: direct env var always wins

**URI format**: Point the URI at the **filename** (for Document items) or
**file attachment name** (for regular items), not a text field:

```bash
# Document item -- use the filename
OP_GOOGLE_APPLICATION_CREDENTIALS_FILE_REF=op://Development/GCP Service Account/sa-key.json

# File attachment on API_CREDENTIAL item -- use the attachment name
OP_GOOGLE_APPLICATION_CREDENTIALS_FILE_REF=op://Development/GCP Credentials/sa-key.json
```

**Note**: `OP_*_FILE_REF` is only supported inside the container (container-side
resolution). It is **not** supported in `.env.init` (host-side resolution) —
`init-env.sh` will warn and skip any `FILE_REF` entries.

**Git identity fallback**: If `OP_GIT_USER_NAME_REF` points to a 1Password
Identity item (which has separate `first name`/`last name` fields instead of
`full name`), the system automatically combines them. If nothing resolves,
defaults to `Devcontainer` / `devcontainer@localhost`.

### Example docker-compose.yml

```yaml
services:
  dev:
    environment:
      - OP_GITHUB_TOKEN_REF=op://Development/GitHub-PAT/credential
      - OP_GOOGLE_APPLICATION_CREDENTIALS_FILE_REF=op://Development/GCP Service Account/sa-key.json
      - OP_GIT_USER_NAME_REF=op://Development/Git-Config/full name
      - OP_GIT_USER_EMAIL_REF=op://Development/Git-Config/email
      - OP_GIT_AUTH_SSH_KEY_REF=op://Development/Git-Auth-Key/private key
      - OP_GIT_SIGNING_SSH_KEY_REF=op://Development/Git-Signing-Key/private key
    # OP_SERVICE_ACCOUNT_TOKEN loaded from .env.secrets at runtime (see below)
```

### Caching

Two caches work together. Both keep resolved secrets in tmpfs — secrets
resolved from 1Password are **never written to persistent disk**.

**Interactive-shell cache** (`/dev/shm/op-secrets-cache`)

A single file containing all resolved exports, sourced by interactive shells
and setup commands so they don't need to re-run `op read`. Cleared on container
restart (tmpfs). `chmod 600`, ownership-checked before sourcing. Manual
invalidation: `rm /dev/shm/op-secrets-cache`.

**Per-ref persistent cache** (`/cache/1password/secrets/`, tmpfs-backed volume)

Upstream `op read` calls for `OP_*_REF` / `OP_*_FILE_REF` vars short-circuit
through a TTL-gated cache at `/cache/1password/secrets/<sha256-of-ref>`. This
is what prevents 1Password service-account rate-throttling across container
restarts, parallel agents, and frequent worktree recreation.

**The cache must be tmpfs-backed.** Resolved secrets should never land on
persistent storage. Mount a tmpfs-backed docker volume at the cache path:

```yaml
volumes:
  op-secret-cache:
    driver_opts:
      type: tmpfs
      device: tmpfs
      o: "size=16m,mode=700"

services:
  dev:
    volumes:
      - op-secret-cache:/cache/1password/secrets
```

This gives you: secrets live in host kernel memory only, survive
`docker restart` and `docker-compose down && up` (the named volume
persists across container recreate), and are wiped on host reboot. 16 MiB
is plenty for hundreds of cached refs; `mode=700` matches the script's
permissioning.

On container startup `45-op-secrets.sh` verifies the cache directory is
tmpfs-backed (`stat -f -c %T`). If it isn't, the script **falls back to
`/dev/shm/op-secrets-persistent/`** (still tmpfs, still off disk) and emits a
one-shot warning on stderr explaining the downgrade. In degraded mode the cache
is cleared on container restart, so the rate-throttle benefit is lost but no
secrets are written to disk.

**Tunables** (all optional):

| Variable                         | Default                          | Purpose                                           |
| -------------------------------- | -------------------------------- | ------------------------------------------------- |
| `OP_SECRET_CACHE_DIR`            | `/cache/1password/secrets`       | Primary cache path (must be tmpfs-backed)         |
| `OP_SECRET_CACHE_FALLBACK_DIR`   | `/dev/shm/op-secrets-persistent` | Fallback when primary isn't tmpfs                 |
| `OP_SECRET_CACHE_TTL`            | `1800` (30 min)                  | Cache freshness in seconds; `0` disables caching  |
| `OP_SECRET_CACHE_MAX_CONCURRENT` | `4`                              | Concurrent `op read` cap (protects against burst) |
| `OP_READ_MAX_ATTEMPTS`           | `3`                              | Retries per ref on detected throttle              |
| `OP_READ_RETRY_DELAY`            | `1`                              | Initial backoff in seconds (doubles per retry)    |

#### Invalidation

- **Per-ref**: `rm /cache/1password/secrets/<hash>` — next fetch re-reads from
  1Password. The hash is `sha256` of the exact ref URL.
- **Whole cache**: `rm -rf /cache/1password/secrets/*` — same effect, all refs.
- **Disable**: `OP_SECRET_CACHE_TTL=0` in the container env.
- **Automatic**: TTL expiry (mtime-based) re-fetches on next startup.

#### Trust model

The cache is a container-local tmpfs volume — not shared across developer
machines, not backed up, not written to disk. A threat actor who already has
code-execution inside the container can read the cache, process environment,
and anything else the user has access to; the cache doesn't change that. A
threat actor with disk/backup access cannot read the cache because it never
touches disk.

### 1Password CLI Configuration

The interactive shell loader sets these environment variables for the `op` CLI:

| Variable                      | Value                     | Purpose                 |
| ----------------------------- | ------------------------- | ----------------------- |
| `OP_CACHE_DIR`                | `/cache/1password`        | CLI cache directory     |
| `OP_CONFIG_DIR`               | `/cache/1password/config` | CLI config directory    |
| `OP_BIOMETRIC_UNLOCK_ENABLED` | `true`                    | Enable biometric unlock |

## Host-Side Resolution (`.env.init`)

For values needed by Docker Compose _before_ the container starts (e.g.,
`POSTGRES_PASSWORD` for the postgres service), use `.env.init` with
`host/init-env.sh`:

1. Copy `.env.init.example` to `.env.init` at the project root
1. `init-env.sh` runs during `initializeCommand` (before container starts)
1. It resolves `OP_*_REF` entries using the host's `op` CLI and writes the
   result to `.devcontainer/.env` (chmod 600)
1. Docker Compose picks up `.devcontainer/.env` via `env_file`
1. On container boot, `05-cleanup-init-env.sh` shreds `.devcontainer/.env`

```bash
# .env.init — host-side resolution only
OP_POSTGRES_PASSWORD_REF=op://Vault/Postgres/password  # → POSTGRES_PASSWORD in .devcontainer/.env
POSTGRES_DB=assembli_dev                                # → passed through as-is
```

**Limitations**: `OP_*_FILE_REF` is not supported in `.env.init` (no `/dev/shm`
on the host). `OP_SERVICE_ACCOUNT_TOKEN` must be in `.env.secrets` or the
host environment — not in `.env.init` itself.

## Runtime `.env.secrets` Loading

`OP_SERVICE_ACCOUNT_TOKEN` (and any other sensitive values) can be kept out of
docker-compose `env_file` blocks to prevent `docker compose config` from
exposing them in plaintext. Instead, place them in a `.env.secrets` file that
is sourced at runtime by the container's shell initialization.

### How it works

The container sources the **first** `.env.secrets` file it finds, in this order:

| Priority | Location                    | Use case                                                |
| -------- | --------------------------- | ------------------------------------------------------- |
| 1        | `$ENV_SECRETS_FILE`         | Explicit path override                                  |
| 2        | `$HOME/.env.secrets`        | User-level secrets, shared across projects              |
| 3        | `$PWD/.env.secrets`         | Project-level secrets (container WORKDIR)               |
| 4        | `/workspace/*/.env.secrets` | Workspace mount fallback (first match under /workspace) |

Only the first match is sourced (no stacking). All variables in the file are
auto-exported (`set -a`), so you don't need `export` in the file itself.

### Loading paths

Both the container startup script and the interactive shell loader source
`.env.secrets` before checking for `OP_SERVICE_ACCOUNT_TOKEN`:

- **Container startup** (`45-op-secrets.sh`): ensures background processes and
  non-interactive shells have access
- **Interactive shell** (`65-env-secrets.sh`): runs in `/etc/bashrc.d/` before
  `70-1password.sh` (the OP secret loader), with an idempotency guard
  (`_ENV_SECRETS_LOADED`) to prevent double-sourcing in nested shells

### Security

- `xtrace` is disabled during sourcing to prevent tokens from appearing in
  debug output (`set -x` logs).
- An idempotency guard (`_ENV_SECRETS_LOADED`) prevents double-sourcing in
  nested shells.

### Example usage

```bash
# .env.secrets (gitignored, never committed)
OP_SERVICE_ACCOUNT_TOKEN=ops_your_token_here
```

```yaml
# docker-compose.yml — no OP_SERVICE_ACCOUNT_TOKEN here
services:
  dev:
    environment:
      - OP_GITHUB_TOKEN_REF=op://Development/GitHub-PAT/credential
    # The token is loaded from .env.secrets at container startup
```

To use a custom path, set `ENV_SECRETS_FILE` in your docker-compose environment:

```yaml
services:
  dev:
    environment:
      - ENV_SECRETS_FILE=/run/secrets/env-secrets
```

## Container Setup Commands

Three setup commands are installed to `/usr/local/bin/` and available in PATH:

| Command      | Purpose                                                        |
| ------------ | -------------------------------------------------------------- |
| `setup-git`  | Git identity, SSH agent, SSH keep-alive, auth key, signing key |
| `setup-gh`   | Authenticate GitHub CLI (`gh`) and persist token               |
| `setup-glab` | Authenticate GitLab CLI (`glab`) and persist token             |

All commands are idempotent (safe to run multiple times), OP-aware (they
auto-source `/dev/shm/op-secrets-cache` if present, so OP-resolved secrets are
available even when `BASH_ENV` is not honored), and graceful (missing tools or
tokens result in a skip, not an error).

This means `postStartCommand` in devcontainers needs no manual cache sourcing:

```json
"postStartCommand": "setup-git && setup-gh"
```

### `setup-git` Details

Runs five steps in order:

1. **Git identity**: Sets `user.name` and `user.email` from `GIT_USER_NAME` /
   `GIT_USER_EMAIL` (falls back to `Devcontainer` / `devcontainer@localhost`),
   then **warns** (never fixes) about identities that will misattribute
   commits: a placeholder global email (including the `devcontainer@localhost`
   fallback, which the pre-commit author check refuses), and any repo under
   `WORKSPACE_ROOT` (default `/workspace`, its child repos, and their
   `.worktrees/*`) whose repo-local `user.email` overrides the global one. A
   local identity lives in the bind-mounted `.git/config`, so it survives
   rebuilds; the warning names the file and prints the `--unset` remedy.
   Placeholder rules are shared with `bin/check-author-identity.sh` via
   `_git-email-placeholder`.
1. **SSH agent**: Starts `ssh-agent` if not running, persists socket info to
   `~/.ssh/agent.env` for future shells
1. **SSH keep-alive**: Adds `ServerAliveInterval 60` / `ServerAliveCountMax 10`
   to `~/.ssh/config` for `github.com` and `gitlab.com` (prevents timeout on
   long pushes)
1. **Auth SSH key**: Writes `GIT_AUTH_SSH_KEY` to `~/.ssh/git_auth_key` and
   adds it to the agent
1. **Signing SSH key**: Writes `GIT_SIGNING_SSH_KEY` to
   `~/.ssh/git_signing_key`, derives the public key, configures
   `gpg.format=ssh` / `commit.gpgsign=true` / `tag.gpgsign=true`, and creates
   `~/.ssh/allowed_signers`

If ssh or signing is already provided externally, steps 2, 4 and 5 are skipped
instead of overriding the provider — see
[External Credential Providers](external-credential-providers.md).

### `setup-gh` / `setup-glab` Details

- Authenticate via `gh auth login --with-token` / `glab auth login --stdin`
  (token piped via stdin to avoid process listing exposure)
- `setup-gh` runs the login with `GITHUB_TOKEN` / `GH_TOKEN` cleared from
  `gh`'s environment (gh refuses to store credentials while either is set). A
  rejected login prints a warning and exits non-zero
- The CLI stores the token in its own auth store (`~/.config/gh/hosts.yml` /
  glab's config when no system keyring is available) — the one place an
  OP-resolved token is written to disk, by design, so `gh` / `glab` in later
  shells authenticate without any env var
- **Do not export the token into shells by default.** `gh` and `glab` read
  their own auth store, so `GITHUB_TOKEN` / `GITLAB_TOKEN` stay out of the
  shell environment. That matters because Zed and VS Code attach through the
  devcontainers CLI, whose env probe (`bash -lic env`) captures every
  exported variable and replays it as `docker exec -e NAME=value` on the
  host, where any `ps` can read it. This is the same leak class as the
  `OP_*_REF` fix (#1870). A command that needs the env var should get it at
  the point of use: `with-op-secrets GITHUB_TOKEN -- cmd` when the token comes
  from an `OP_*_REF`, otherwise `GITHUB_TOKEN="$(gh auth token)" cmd` (or
  `GITLAB_TOKEN="$(glab config get token --host <host> | tr -d '[:space:]')" cmd`)
  for a CLI-stored token (glab keeps any padding inside a quoted config value)
- The persisted bashrc snippet exports the token only when you opt in with
  `FORGE_TOKEN_EXPORT=true`. `auto` (the default) and `false` export
  nothing. Opting in puts the token back into every shell, and from there
  into the editor's host-visible probe argv. Re-running `setup-gh` /
  `setup-glab` replaces an older snippet automatically. That covers both the
  pre-#1711 unconditional one and the #1711 "v2" one, which exported whenever
  the CLI held a stored token (#1893). Only an exact block is removed. A
  hand-edited older block is left in place, and setup prints a `WARN:` naming
  it, because that block still exports the token by default. Remove it by hand
- `setup-glab` supports `GITLAB_HOST` for self-hosted GitLab instances
  (default: `gitlab.com`)

### Direct Environment Variables (for non-OP users)

| Variable              | Purpose                                 |
| --------------------- | --------------------------------------- |
| `GIT_USER_NAME`       | Git user.name                           |
| `GIT_USER_EMAIL`      | Git user.email                          |
| `GIT_AUTH_SSH_KEY`    | SSH auth private key (PEM)              |
| `GIT_SIGNING_SSH_KEY` | SSH signing private key (PEM)           |
| `GITHUB_TOKEN`        | GitHub PAT                              |
| `GITLAB_TOKEN`        | GitLab PAT                              |
| `GITLAB_HOST`         | GitLab hostname (default: `gitlab.com`) |

Source: `lib/runtime/commands/setup-git`, `lib/runtime/commands/setup-gh`,
`lib/runtime/commands/setup-glab`.

## External Credential Providers

An external credential provider makes `op` (and often `gh`, `glab`, and git's
ssh/signing) work without a token in the container's environment. None is
required: with only `OP_SERVICE_ACCOUNT_TOKEN` set, behaviour is unchanged.
When one is present, the image uses it instead of overriding it.

See [External Credential Providers](external-credential-providers.md) for
[how `op` is detected](external-credential-providers.md#how-op-is-detected),
the [pre-secrets hook](external-credential-providers.md#pre-secrets-hook),
[git and forge CLIs](external-credential-providers.md#git-and-forge-clis),
[`BASH_ENV`](external-credential-providers.md#bash_env), and
[this repo's devcontainer](external-credential-providers.md#this-repos-devcontainer).

## Interactive 1Password Helper Functions

Available in interactive shells when `INCLUDE_OP=true`:

### `op-env-safe` (recommended)

Load all concealed/notes fields from a 1Password item as environment variables:

```bash
op-env-safe Development/API-Keys
echo "$API_KEY"  # now available
```

Exports variables directly without `eval`. Disables xtrace during execution.

### `op-exec`

Execute a command with secrets loaded from a 1Password item:

```bash
op-exec Development/API-Keys npm run deploy
```

Uses `op-env-safe` internally.

### `op-env` (use with caution)

```bash
eval $(op-env Development/API-Keys)
```

Uses `eval` — secrets may appear in command history and process listings.
Prefer `op-env-safe` instead.

### Shell Aliases

| Alias | Expands to      |
| ----- | --------------- |
| `ops` | `op signin`     |
| `opl` | `op vault list` |
| `opg` | `op item get`   |
| `opi` | `op inject`     |

## Security Summary

- **Secrets never touch disk** — stored in `/dev/shm/` (tmpfs) and in the
  environment of the specific process that needs them
- **Resolved secrets are never exported into shells** — editor env probes
  would copy them onto host-visible `docker exec` argv; consumers use
  `with-op-secrets` / `_wait-for-op-cache` instead
  ([details](op-secrets-consumers.md))
- **Re-fetched on every container start** — values stay current with the vault
- **`.devcontainer/.env` shredded on boot** — host-side resolved file removed
  by `05-cleanup-init-env.sh` after Docker Compose injects it
- **xtrace disabled** during all secret operations to prevent exposure in
  `set -x` debug output
- **Cache file ownership-checked** — `/dev/shm/op-secrets-cache` is skipped if
  not owned by the current user
- **Token piped via stdin** — `setup-gh` / `setup-glab` avoid exposing tokens
  in process listings

## Claude Code Authentication

Plugin installation requires interactive authentication.

**Automatic setup (recommended)**: After running `claude` and authenticating,
plugins and MCP servers are configured automatically within 30-60 seconds by
the background `claude-auth-watcher` process. A marker file
(`~/.claude/.container-setup-complete`) prevents repeated setup runs.

**Manual workflow** (if auto-setup doesn't run):

```bash
# 1. Inside container, run Claude and authenticate when prompted
claude

# 2. Close the Claude client (Ctrl+C or exit)

# 3. Run setup to install plugins
claude-setup

# 4. Restart Claude if needed
```

**Note**: Claude Code CLI supports two authentication methods:

- **Interactive OAuth**: Run `claude` and authenticate via browser
- **Token-based**: Set `ANTHROPIC_AUTH_TOKEN` environment variable (for proxy
  setups like LiteLLM)

Both methods work with plugin installation and MCP server configuration.

Verify configuration with:

- `claude plugin list` - See installed plugins
- `claude mcp list` - See configured MCP servers
- `pgrep -f claude-auth-watcher` - Check if watcher is running

### Key rotation (`claude-auth-refresh`)

When `OP_ANTHROPIC_AUTH_TOKEN_REF` is set, every `claude` start (the shell
wrapper) and every Zed ACP start (`claude-acp-launch`) first runs
`/usr/local/bin/claude-auth-refresh`. It re-reads the ref with `op read` and
atomically replaces `/dev/shm/anthropic-auth-token`. A key rotated in the vault
(for example, bent rotating the Bifrost key behind a drumknott holder) therefore
reaches the next Claude process without a rebuild or restart. A session that is
already running keeps the key it started with.

The refresh never prints the value. If `op` is missing, locked, or times out, or
returns nothing, it keeps the existing file, so an `op` outage falls back to the
boot-time key instead of logging you out. Without a ref (a plain
`ANTHROPIC_AUTH_TOKEN`), it does nothing.

With a ref set, `claude-acp-launch` prefers the refreshed file over an
`ANTHROPIC_AUTH_TOKEN` the editor may have inherited, because that copy may predate
the rotation. Without a ref, an explicit env token still wins.

The refresh is throttled, so a slow or locked `op` does not stall every start:

- **Fresh-skip.** A successful refresh writes a value-free, mode 0600 marker
  (`<token file>.refreshed`). While that marker is younger than
  `CLAUDE_AUTH_REFRESH_MIN_AGE` seconds, `op` is not called — unless the token
  file was rewritten after it (for example by a shell capturing an inherited,
  possibly stale `ANTHROPIC_AUTH_TOKEN`), in which case the refresh runs.
- **Failure back-off.** A failed or empty `op read`, or a failure to write the
  token file afterwards, writes a value-free, mode 0600 stamp next to the token
  file (`<token file>.backoff`). While that stamp is younger than
  `CLAUDE_AUTH_REFRESH_BACKOFF` seconds, the refresh is skipped and the existing
  token is used. A successful refresh deletes the stamp.
- **Unwritable directory.** If the token file's directory is not writable, `op`
  is not called, because its result could not be stored. The next start after the
  directory becomes writable refreshes normally.
- The fresh-skip and the back-off need a non-empty token file to fall back on;
  without one, neither applies. A marker or stamp that is a symlink or owned by another user is
  ignored.
- A timestamp in the future (clock skew) counts as stale, so neither skip can
  get stuck on. Set either variable to `0` to disable that check.
- The `claude()` wrapper skips the refresh entirely for a lone `--version`,
  `-v`, `--help`, or `-h`.

A rotated key therefore reaches new processes within `MIN_AGE` seconds, or
within `BACKOFF` seconds after an `op` outage or write failure clears.

| Variable                      | Default                         | Purpose                                        |
| ----------------------------- | ------------------------------- | ---------------------------------------------- |
| `ANTHROPIC_AUTH_TOKEN_FILE`   | `/dev/shm/anthropic-auth-token` | Token file (refresh and every reader)          |
| `CLAUDE_AUTH_REFRESH_TIMEOUT` | `10`                            | Seconds to wait for `op read`                  |
| `CLAUDE_AUTH_REFRESH_MIN_AGE` | `60`                            | Skip `op` within this long of a refresh (`0` = off) |
| `CLAUDE_AUTH_REFRESH_BACKOFF` | `300`                           | Skip `op` this long after a failure (`0` = off) |
| `CLAUDE_AUTH_REFRESH_VERBOSE` | unset                           | `1` prints a one-line status (stderr)          |

### Leaked credentials (`dk leaked` rule)

Under drumknott (`dk` on `PATH` or `DRUMKNOTT_IN_CONTAINER=1`), `claude-setup`
installs `~/.claude/rules/drumknott-leaked-credentials.md`, which Claude Code
loads in every project. It tells agents that if a credential appears in their
context, they must pipe it on stdin to `dk leaked` (never pass it as an
argument), tell the user, and never repeat the value. It installs only if absent;
`claude-setup --refresh` rewrites it. The rule is interim and will be replaced
by the generated memory baseline context.

### Zed AI panel (ACP agent)

Zed's "AI panel" runs Claude Code as an external ACP agent, launched directly
rather than through the interactive `claude` shell wrapper. Because
`95-claude-env.sh` strips `ANTHROPIC_AUTH_TOKEN` from the environment (keeping
the rotated token out of `/proc/*/environ`) and re-injects it only into the
interactive CLI, a directly-launched agent would otherwise see no token and
prompt for sign-in.

When the `dev-tools` feature is installed, this is wired up automatically:

- A provider-neutral wrapper, `/usr/local/bin/claude-acp-launch`, forwards
  whatever Anthropic credentials the container holds — `ANTHROPIC_AUTH_TOKEN`
  (from the `/dev/shm` token file), `ANTHROPIC_BASE_URL`, and `ANTHROPIC_MODEL`
  (from env or the resolved secrets cache) — to the ACP agent as one-shot
  assignments on exec. `ANTHROPIC_API_KEY`, which is never stripped, is
  inherited as-is. No secret is exported into the broad environment, and none is
  written to Zed's `settings.json`.
- A first-startup hook adds a `"Claude Code (container)"` entry under
  `agent_servers` in `~/.config/zed/settings.json`, pointing at that wrapper.

This is **provider-agnostic** (direct Anthropic API key, or a token + base-URL
proxy such as LiteLLM, or any subset) and **conditional**: if the container has
no Anthropic credentials at all (no token, no API key, no `OP_ANTHROPIC_*_REF`),
nothing is wired and the agent's own sign-in remains in effect. To use it,
select the **Claude Code (container)** agent in Zed's Agent panel. VS Code and
JetBrains ignore `~/.config/zed/`, so this is a no-op there.
