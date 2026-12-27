#!/usr/bin/env python3
"""Anonymous pull check for one Wharf dest (repo:tag).

Prints HTTP status and Docker-Content-Digest only. Never prints token
JSON, Authorization headers, or WWW-Authenticate bearer material.

Exit codes:
  0  anonymous token + manifest both HTTP 200
  2  token HTTP 401 → repo needs Publish in the Wharf dashboard
  1  any other failure
"""

from __future__ import annotations

import json
import os
import sys
import urllib.error
import urllib.request

REGISTRY = os.environ.get("REGISTRY", "r.envsync.cloud")
STAGING_SUFFIX = "__ci-mirror-staging"
ACCEPT = (
    "application/vnd.oci.image.index.v1+json,"
    "application/vnd.docker.distribution.manifest.list.v2+json,"
    "application/vnd.oci.image.manifest.v1+json,"
    "application/vnd.docker.distribution.manifest.v2+json"
)


def split_dest(dest: str) -> tuple[str, str]:
    if dest.count(":") != 1 or dest.startswith(":") or dest.endswith(":"):
        raise SystemExit(f"dest must be repo:tag with exactly one colon, got {dest!r}")
    repo, tag = dest.split(":")
    if not repo or "/" in tag or tag.lower() == "latest":
        raise SystemExit(f"refusing dest {dest!r}")
    return repo, tag


def staging_dest(dest: str) -> str:
    repo, tag = split_dest(dest)
    if tag.endswith(STAGING_SUFFIX):
        raise SystemExit(f"dest is already a staging tag: {dest!r}")
    return f"{repo}:{tag}{STAGING_SUFFIX}"


def http_get(url: str, headers: dict[str, str], timeout: int = 60):
    req = urllib.request.Request(url, headers=headers, method="GET")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            body = resp.read()
            return resp.status, dict(resp.headers), body
    except urllib.error.HTTPError as exc:
        body = exc.read() if exc.fp is not None else b""
        return exc.code, dict(exc.headers or {}), body
    except urllib.error.URLError as exc:
        print(f"request failed: {exc.reason.__class__.__name__}", file=sys.stderr)
        return 0, {}, b""


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: verify_anonymous.py <repo:tag>", file=sys.stderr)
        return 1
    dest = sys.argv[1].strip()
    repo, tag = split_dest(dest)

    # Slash in repo must stay a slash (Wharf + Docker token scope).
    token_url = (
        f"https://{REGISTRY}/token"
        f"?service=registry.docker.io&scope=repository:{repo}:pull"
    )
    status, _hdrs, body = http_get(
        token_url,
        {"Accept": "application/json", "User-Agent": "envsync-ci-mirror"},
    )
    print(f"anonymous token: HTTP {status} repo={repo}")
    if status == 0:
        print(f"anonymous token request failed for {repo}")
        return 1
    if status == 401:
        print(
            f"repo not published; Publish '{repo}' from the dashboard. "
            "Service accounts cannot Publish."
        )
        return 2
    if status != 200:
        print(f"anonymous token failed for {repo} (HTTP {status})")
        return 1

    token = None
    try:
        payload = json.loads(body.decode("utf-8"))
        if isinstance(payload, dict):
            raw = payload.get("token") or payload.get("access_token")
            if isinstance(raw, str) and raw:
                token = raw
    except (UnicodeDecodeError, json.JSONDecodeError):
        token = None
    if not token:
        print(f"anonymous token HTTP 200 but no token field for {repo}")
        return 1

    manifest_url = f"https://{REGISTRY}/v2/{repo}/manifests/{tag}"
    status, hdrs, _body = http_get(
        manifest_url,
        {
            "Accept": ACCEPT,
            "Authorization": f"Bearer {token}",
            "User-Agent": "envsync-ci-mirror",
        },
    )
    digest = hdrs.get("Docker-Content-Digest") or hdrs.get("docker-content-digest") or ""
    digest_note = f" Docker-Content-Digest: {digest}" if digest else " Docker-Content-Digest: (missing)"
    print(f"manifest: HTTP {status} {repo}:{tag}{digest_note}")
    if status != 200:
        print(f"anonymous manifest pull failed for {repo}:{tag} (HTTP {status})")
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
