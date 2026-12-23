---
name: container-from-wrong-repo-image
description: "docker and cargo missing although docker-compose.yml enables them: the container was started from another repo's image; restore the tools through the mounted Docker socket"
type: project
---

On 2026-12-23 the devcontainer came up without `docker` or `cargo`, with an old
librarian version. `docker-compose.yml` was right, and the correct image had
been built. The container was running the sibling librarian repo's image
(`librar-…-features` instead of `contai-…-features`). Zed has no rebuild
command, so waiting for a rebuild can block work for a long time.

**Why:** I first told the user nothing could run until they rebuilt. The Docker
socket was mounted the whole time, so everything needed was reachable.

**How to apply:**

1. Compare `/etc/container/config/enabled-features.conf` with the compose file.
   Confirm the image with `curl --unix-socket /var/run/docker.sock
   http://localhost/containers/$(hostname)/json`.
2. Create, but don't start, a container from the correct image. Copy
   `/usr/bin/docker` to `~/.local/bin`, the CLI plugins
   (`/usr/libexec/docker/cli-plugins`) to `~/.docker/cli-plugins`, and
   `/cache/cargo/bin` to the same path. The toolchains are already on the
   `/cache/rustup` volume. Remove the container.
3. `/opt/librarian` is root-owned, so its version stays old. Tell the user.
4. The copies are lost when the container is recreated.

A suite that hangs only in this container can be run in a throwaway one:
`git ls-files -z | tar --null -T - -cf - | docker run --rm -i …`.

Related: [[zed-every-boot-startup-replay]], [[cargo-path-missing-luggage-rust]].
