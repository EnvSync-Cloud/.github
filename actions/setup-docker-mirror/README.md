# setup-docker-mirror

Composite action for **step-time** `docker build` / `docker compose` / `docker pull` jobs.

It merges `"registry-mirrors": ["https://r.envsync.cloud"]` into `/etc/docker/daemon.json` with `jq` (other keys kept), restarts Docker, and checks:

```
docker info --format '{{.RegistryConfig.Mirrors}}'
```

includes `https://r.envsync.cloud`.

## Do not use with GitHub Actions `services:`

Restarting Docker **kills** service containers that GHA already started in “Initialize containers”. Jobs that declare `services:` (minikms `e2e`, cline `e2e`, envsync-enterprise `test-mock`) must **not** `uses:` this action. Point those `image:` fields at explicit `r.envsync.cloud/...` refs after the mirrored repos are Published.

## Use

Run this **before** `docker/setup-buildx-action` (restarting Docker drops Buildx builders). Linux GitHub-hosted runners only.

```yaml
jobs:
  build:
    runs-on: ubuntu-latest
    # no services:
    steps:
      - uses: actions/checkout@v4
      - uses: EnvSync-Cloud/.github/actions/setup-docker-mirror@main
      - uses: docker/setup-buildx-action@v3
      - run: docker pull alpine:3.21
```

`alpine:3.21` stays the Hub name. The daemon rewrites the pull to `r.envsync.cloud/library/alpine:3.21` when that library repo is Published. Rollback is removing this `uses:` line.

Linux GitHub-hosted runners only (`/etc/docker/daemon.json` + `systemctl restart docker`). Do not use on `jobs.*.container` either: that job already started a container before steps run.
