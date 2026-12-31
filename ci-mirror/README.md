# CI image mirror (`r.envsync.cloud`)

Weekly (Sunday 03:00 UTC) plus `workflow_dispatch` job that mirrors the pinned Docker Hub catalog into Wharf and **fails closed** until each dest repo is **Published**.

Unchanged images are skipped when the source and dest digests match and anonymous pull already works. New bytes are copied once, onto a staging tag, then published with `crane tag` (not a second blob copy).

This does **not** rewrite consumer `services:` (minikms / cline / envsync-enterprise). Those change only after the mirrored repos exist and are Published.

## Org secrets (keys only)

Set on `EnvSync-Cloud` and grant to this repo:

- `WHARF_MIRROR_USERNAME` — Wharf service account name (e.g. `ci-mirror`)
- `WHARF_MIRROR_TOKEN` — one-time `wharf_` token from **Accounts** (password for `crane auth login`)

Do not reuse a human dashboard password. Do not put the token in git, PR text, or logs.

## First-run Publish

1. Create the service account and org secrets.
2. Run **Mirror CI images** → `workflow_dispatch`. Leave `filter` empty on the first run. Set `filter` (for example `library/alpine:3.21` or `paradedb`) to repeat one image, and set `force` to copy again even when the digests already match.
3. The first run **copies** then **fails** on unpublished names (expected). The job emits a warning annotation and a step summary that name every repo that needs Publish.
4. Sign in to `https://r.envsync.cloud/dashboard/` as a human admin and Publish each new name (`library/postgres`, `library/redis`, `library/golang`, `library/alpine`, `library/node`, `library/debian`, `oven/bun`, `paradedb/paradedb`). Already-public refresh tags do not need this.
5. Re-run dispatch until the job is green.

Service accounts cannot Publish.

## D2 layout

Official Hub images → `r.envsync.cloud/library/<name>:<tag>` (required for Docker `registry-mirrors`). User/org images keep `<user>/<name>:<tag>`. Live short-path `postgres:17.12` and `redis:7.4.12` stay published.

## ParadeDB pin

`paradedb/paradedb:0.28.4` — newest stable non-`:latest` tag on Docker Hub on 2026-12-27 (`0.29.0-rc.0` skipped). Multi-arch `linux/amd64` + `linux/arm64`.

## Crane pin

Installed from the GitHub Release tarball (no Hub pull of a crane image):

- version `v0.22.1` (`google/go-containerregistry`)
- `go-containerregistry_Linux_x86_64.tar.gz` sha256 `0ab7a1d6932a213aed964ce97666c3077fe691c8606413674a8b3e0b9ec4cda0`
- `go-containerregistry_Linux_arm64.tar.gz` sha256 `898c0cff975f898a33e8c4580bdafb0e7c02c7faa33374e946762f97c4ab7110`

`crane copy` copies the source index as-is (no `--platform` subset). `--jobs` defaults to 4.

## Dispatch one image

`workflow_dispatch` inputs:

- `filter` — substring of the catalog source or dest (`library/alpine:3.21`, `paradedb`). Empty mirrors the whole catalog. The required-row count applies only to a full run.
- `force` — copy again even when `crane digest` of the source and the dest tag already match.

## Skip unchanged images

Before `crane copy`, the job compares `crane digest` of the Docker Hub source with the dest tag.

- Digests match, anonymous pull is HTTP 200, and the platform check passes → skip.
- Digests match but the repo is still unpublished (anonymous token HTTP 401) and platforms already match → skip the copy. Pushing again does not Publish the repo. The job still fails closed and names that repository.
- `force` always copies.

## Retries and bearer tokens

Wharf bearer tokens last about 15 minutes. A `crane copy` that runs longer than that can fail with HTTP 401 mid-upload. Crane already retries each HTTP call (3 steps, about 1s then 3s). This job does not wrap those in a long outer loop.

Each command gets at most 3 attempts (hard cap 5). Backoff is exponential with jitter, capped at 60s. Each copy attempt is killed after 840s, each digest after 90s, and each tag after 120s, so one stuck image cannot consume the 180-minute job. The next attempt runs `crane auth login` again (new bearer token) and crane skips blobs the registry already stored.

## Staging then promote

Each changed row is copied to `<tag>__ci-mirror-staging` first. Anonymous pull and platform checks run against that staging tag. The public dest tag is updated with `crane tag` (same repository, no second blob copy) only after those checks pass.

If the dest tag already existed and post-promote verification fails, the job points the dest tag back at the previous digest with `crane tag`. It does not delete the public tag. Staging tags are left in place.

Unpublished repos still get the dest tag written after a successful staging platform check, via `crane tag`, so a later dashboard Publish exposes the catalog name. The failure names each unpublished repository and links to `https://r.envsync.cloud/dashboard/`. A human admin has to Publish; the ci-mirror service account cannot. Already-public refresh tags are not overwritten until staging verification succeeds.

## AC-1 fixture (2026-12-27, GET not HEAD)

HEAD on `/token`, `/healthz`, `/readyz` is HTTP 405 (`Allow: GET`). The job uses GET.

| Request | Result (headers/status only) |
| --- | --- |
| `GET https://r.envsync.cloud/v2/` | `401` `WWW-Authenticate: Bearer realm="https://r.envsync.cloud/token",service="registry.docker.io",scope=""` |
| `GET /token?service=registry.docker.io&scope=repository:postgres:pull` | `200` (JSON has a `token` field; body omitted) |
| `GET /token?service=registry.other&scope=repository:postgres:pull` | `400` `{"error":"unknown service"}` |
| `GET /healthz` | `200` `ok` |
| `GET /readyz` | `200` `ok` |
| `GET /token?service=registry.docker.io&scope=repository:library/redis:pull` | `401` until `library/redis` is Published |

## Fail-closed anonymous check

For every dest `repo:tag`:

1. `GET https://r.envsync.cloud/token?service=registry.docker.io&scope=repository:<repo>:pull` must be 200
2. `GET https://r.envsync.cloud/v2/<repo>/manifests/<tag>` with that bearer must be 200
3. Logs print HTTP status + `Docker-Content-Digest` only

401 on the token → “repo not published; Publish `<repo>` from the dashboard”. No admin-password retry. The mirror summary repeats the repository name and the dashboard URL.

## Rollback

Disable this workflow. Docker Hub stays upstream. Mirrored repos can stay Published.
