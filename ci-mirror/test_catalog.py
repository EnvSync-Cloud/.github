#!/usr/bin/env python3
"""Static checks for ci-mirror/images.txt. No network, no secrets."""

from __future__ import annotations

import pathlib
import re
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent
CATALOG = ROOT / "images.txt"

OFFICIAL = {
    "postgres",
    "redis",
    "golang",
    "alpine",
    "node",
    "debian",
}

FLOATING = re.compile(r"^(latest|latest-.*|pg\d+)$", re.IGNORECASE)
RC = re.compile(r"(?:^|[.-])rc(?:[.-]|\d|$)", re.IGNORECASE)

REQUIRED_DESTS = [
    "library/postgres:15-alpine",
    "library/postgres:17",
    "library/postgres:17.12",
    "library/redis:7-alpine",
    "library/redis:7.4.12",
    "library/golang:1.26-alpine",
    "library/golang:1.26.10-bookworm",
    "library/alpine:3.21",
    "library/alpine:3.20",
    "library/node:22-bookworm",
    "library/debian:bookworm-slim",
    "oven/bun:1.3.9-alpine",
    "oven/bun:1.3.13-alpine",
    "paradedb/paradedb:0.28.4",
]


def rows(catalog: pathlib.Path) -> list[tuple[str, str, int]]:
    out: list[tuple[str, str, int]] = []
    for lineno, raw in enumerate(catalog.read_text().splitlines(), 1):
        line = raw.split("#", 1)[0].strip()
        if not line:
            continue
        parts = line.split()
        if len(parts) != 2:
            raise SystemExit(f"{catalog}:{lineno}: expected 2 fields, got {parts!r}")
        out.append((parts[0], parts[1], lineno))
    return out


def check_catalog(catalog: pathlib.Path) -> list[str]:
    seen_src: set[str] = set()
    seen_dst: set[str] = set()
    found_paradedb = False
    catalog_rows = rows(catalog)
    errors: list[str] = []
    if not catalog_rows:
        return ["catalog is empty"]

    for src, dst, lineno in catalog_rows:
        loc = f"{catalog.name}:{lineno}"
        if src in seen_src:
            errors.append(f"{loc}: duplicate source {src}")
        seen_src.add(src)
        if dst in seen_dst:
            errors.append(f"{loc}: duplicate dest {dst}")
        seen_dst.add(dst)

        if not src.startswith("docker.io/"):
            errors.append(f"{loc}: source must start with docker.io/, got {src}")
        if dst.startswith("r.envsync.cloud/") or dst.startswith("docker.io/"):
            errors.append(f"{loc}: dest must be registry-relative, got {dst}")
        if src.count(":") != 1 or dst.count(":") != 1:
            errors.append(f"{loc}: source and dest must be name:tag (one colon)")
            continue

        src_name, src_tag = src.rsplit(":", 1)
        dst_name, dst_tag = dst.rsplit(":", 1)
        if src_tag != dst_tag:
            errors.append(f"{loc}: source tag {src_tag} != dest tag {dst_tag}")
        if FLOATING.match(src_tag) or FLOATING.match(dst_tag):
            errors.append(f"{loc}: floating tag {dst_tag!r} is not allowed")
        if RC.search(src_tag) or RC.search(dst_tag):
            errors.append(f"{loc}: rc tag {dst_tag!r} is not allowed")

        hub = src_name.removeprefix("docker.io/")
        if hub.startswith("library/"):
            official = hub.split("/", 1)[1]
            expected = f"library/{official}"
            if dst_name != expected:
                errors.append(f"{loc}: official {hub} must dest {expected}, got {dst_name}")
            if official not in OFFICIAL:
                errors.append(f"{loc}: unexpected official image {official}")
        else:
            if dst_name.startswith("library/"):
                errors.append(f"{loc}: user/org image {hub} must not use library/")
            if dst_name != hub:
                errors.append(f"{loc}: dest repo {dst_name} must match hub {hub}")

        if hub == "paradedb/paradedb":
            found_paradedb = True
            if dst_tag != "0.28.4":
                errors.append(f"{loc}: paradedb must be pinned to 0.28.4, got {dst_tag}")

    dests = {dst for _, dst, _ in catalog_rows}
    for need in REQUIRED_DESTS:
        if need not in dests:
            errors.append(f"missing required dest {need}")

    if not found_paradedb:
        errors.append("catalog has no paradedb/paradedb pin")
    return errors


def check_helpers() -> list[str]:
    errors: list[str] = []
    sys.path.insert(0, str(ROOT))
    import list_platforms
    import verify_anonymous

    repo, tag = verify_anonymous.split_dest("library/postgres:15-alpine")
    if repo != "library/postgres" or tag != "15-alpine":
        errors.append(f"split_dest mismatch: {repo}:{tag}")
    staged = verify_anonymous.staging_dest("library/postgres:15-alpine")
    if staged != "library/postgres:15-alpine__ci-mirror-staging":
        errors.append(f"staging_dest mismatch: {staged}")
    srepo, stag = verify_anonymous.split_dest(staged)
    if srepo != "library/postgres" or stag != "15-alpine__ci-mirror-staging":
        errors.append(f"split_dest rejected staging tag: {srepo}:{stag}")
    try:
        verify_anonymous.staging_dest(staged)
    except SystemExit:
        pass
    else:
        errors.append("staging_dest accepted an already-staging dest")

    for bad in ("paradedb/paradedb:latest", "foo", "a:b:c", ":tag", "repo:"):
        try:
            verify_anonymous.split_dest(bad)
        except SystemExit:
            pass
        else:
            errors.append(f"split_dest accepted {bad!r}")

    index = {
        "manifests": [
            {"platform": {"os": "linux", "architecture": "amd64"}},
            {"platform": {"os": "linux", "architecture": "arm64"}},
            {"platform": {"os": "unknown", "architecture": "unknown"}},
        ]
    }
    plats = list_platforms.platforms(index)
    if plats != ["linux/amd64", "linux/arm64"]:
        errors.append(f"platforms mismatch: {plats}")
    if list_platforms.platforms({"schemaVersion": 2}) != []:
        errors.append("single-arch manifest should yield no platform lines")
    if not list_platforms.has_os_arch(["linux/amd64", "linux/arm64/v8"], "linux/amd64"):
        errors.append("has_os_arch missed linux/amd64")
    if not list_platforms.has_os_arch(["linux/amd64", "linux/arm64/v8"], "linux/arm64"):
        errors.append("has_os_arch missed linux/arm64 via variant")
    if list_platforms.has_os_arch(["linux/amd64"], "linux/arm64"):
        errors.append("has_os_arch false positive for linux/arm64")

    import check_platforms
    miss = check_platforms.missing_dest_platforms(
        ["linux/amd64", "linux/arm64/v8"],
        ["linux/amd64"],
        True,
    )
    if "dest missing linux/arm64" not in miss:
        errors.append(f"check_platforms missed dest arm64 gap: {miss}")
    miss = check_platforms.missing_dest_platforms(
        [],
        ["linux/amd64", "linux/arm64"],
        False,
    )
    if miss:
        errors.append(f"check_platforms failed dest-only amd64+arm64: {miss}")
    miss = check_platforms.missing_dest_platforms([], [], False)
    if not miss:
        errors.append("check_platforms allowed empty dest when source inspect failed")
    miss = check_platforms.missing_dest_platforms([], [], True)
    if not miss:
        errors.append(
            "check_platforms allowed empty dest when source inspect succeeded with empty list"
        )
    miss = check_platforms.missing_dest_platforms(
        ["linux/amd64"],
        ["linux/amd64"],
        True,
    )
    if "dest missing linux/arm64" not in miss:
        errors.append(
            f"check_platforms allowed dest without arm64 when source lacked it: {miss}"
        )
    miss = check_platforms.missing_dest_platforms(
        ["linux/amd64", "linux/arm64", "linux/s390x"],
        ["linux/amd64", "linux/arm64"],
        True,
    )
    if "dest missing source platform linux/s390x" not in miss:
        errors.append(f"check_platforms dropped source preservation: {miss}")
    miss = check_platforms.missing_dest_platforms(
        [],
        ["linux/amd64", "linux/arm64"],
        True,
    )
    if miss:
        errors.append(
            f"check_platforms rejected dest amd64+arm64 when source list was empty: {miss}"
        )

    with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False) as fh:
        fh.write("docker.io/library/alpine:3.21 library/alpine:3.21\n")
        override = pathlib.Path(fh.name)
    try:
        parsed = catalog_from_argv(["test_catalog.py", str(override)])
        if parsed != override:
            errors.append(f"catalog_from_argv ignored path argument: {parsed}")
        override_errors = check_catalog(override)
        if not any("missing required dest" in e for e in override_errors):
            errors.append("check_catalog did not validate the given catalog path")
        if catalog_from_argv(["test_catalog.py"]) != CATALOG:
            errors.append("catalog_from_argv did not default to images.txt")
    finally:
        override.unlink(missing_ok=True)
    return errors


def catalog_from_argv(argv: list[str]) -> pathlib.Path:
    if len(argv) > 2:
        raise SystemExit("usage: test_catalog.py [catalog]")
    if len(argv) == 2:
        return pathlib.Path(argv[1])
    return CATALOG


def main() -> int:
    catalog = catalog_from_argv(sys.argv)
    if not catalog.is_file():
        print(f"catalog not found: {catalog}", file=sys.stderr)
        return 1
    errors = check_catalog(catalog)
    errors.extend(check_helpers())
    if errors:
        print("\n".join(errors), file=sys.stderr)
        return 1
    print(
        f"ok: {len(rows(catalog))} catalog rows, paradedb/paradedb:0.28.4 pinned, helpers pass"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
