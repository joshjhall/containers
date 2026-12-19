# Load the non-secret part of the OP secrets cache into every shell
# The 45-op-secrets.sh startup script resolves OP_*_REF variables and writes
# the results to /dev/shm/op-secrets-cache. This script runs in ALL shell
# contexts (via ~/.bashrc and BASH_ENV=/etc/bash_env).
#
# Resolved secret VALUES are deliberately NOT exported here (#1870): editor env
# probes (Zed / devcontainers CLI userEnvProbe) copy a shell's env onto the
# host-visible `docker exec -e NAME=value` argv. Only GIT_USER_NAME/EMAIL and
# OP_*_FILE_REF paths are exported. Consumers read secrets at point of use:
# setup-gh/glab/git via _wait-for-op-cache, MCP servers via with-op-secrets.
# OP_SECRETS_EXPORT=true restores the legacy export-everything behaviour.

set +u
set +e

if [ -f /opt/container-runtime/lib/op-secrets-cache.sh ]; then
    . /opt/container-runtime/lib/op-secrets-cache.sh
    op_secrets_cache_load "/dev/shm/op-secrets-cache"
fi
