# setup-docker-mirror

Composite action for **step-time** classic dockerd jobs: `docker pull`, `docker compose`, and `docker build` using the default daemon builder.

It merges `"registry-mirrors": ["https://r.envsync.cloud"]` into `/etc/docker/daemon.json` with `jq` (other keys kept), restarts Docker, and checks:

```
docker info --format '{{.RegistryConfig.Mirrors}}'
```

includes `https://r.envsync.cloud`.

## Do not use with GitHub Actions `services:`

Restarting Docker **kills** service containers that GHA already started in “Initialize containers”. Jobs that declare `services:` (minikms `e2e`, cline `e2e`, envsync-enterprise `test-mock`) must **not** `uses:` this action. Point those `image:` fields at explicit `r.envsync.cloud/...` refs after the mirrored repos are Published.

## Use

Run this **before** `docker/setup-buildx-action` if the job also creates a Buildx builder (restarting Docker drops Buildx builders). Linux GitHub-hosted runners only.

```yaml
jobs:
  build:
    runs-on: ubuntu-latest
    # no services:
    steps:
      - uses: actions/checkout@v4
      - uses: EnvSync-Cloud/.github/actions/setup-docker-mirror@main
      # Buildx docker-container builders do not use this dockerd mirror (see below).
      - uses: docker/setup-buildx-action@v3
      - run: docker pull alpine:3.21
```

`alpine:3.21` stays the Hub name. The daemon rewrites the pull to `r.envsync.cloud/library/alpine:3.21` when that library repo is Published. Rollback is removing this `uses:` line.

## Buildx / BuildKit

This action only updates **host dockerd** `registry-mirrors`. It does not configure BuildKit.

`docker/setup-buildx-action` defaults to the `docker-container` driver. That BuildKit daemon runs in a separate container and **does not** use host dockerd `registry-mirrors`. `docker buildx build` and `docker/build-push-action` therefore still pull `docker.io` bases from Docker Hub unless the Buildx step sets a BuildKit registry mirror (`buildkitd-config-inline`) and you have confirmed `library/<name>` resolution on Wharf.

The `docker pull` example above exercises the daemon, not BuildKit. The classic daemon builder (`docker pull`, `docker compose`, `docker build` without a `docker-container` Buildx builder) uses this mirror.

Linux GitHub-hosted runners only (`/etc/docker/daemon.json` + `systemctl restart docker`). Do not use on `jobs.*.container` either: that job already started a container before steps run.
