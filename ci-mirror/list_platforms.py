#!/usr/bin/env python3
"""Read a crane-manifest JSON document on stdin; print unique os/arch lines.

Skips attestation / unknown platforms. Single-arch image manifests print
nothing (caller then treats dest as opaque single-platform).
"""

from __future__ import annotations

import json
import sys


def platforms(doc: dict) -> list[str]:
    manifests = doc.get("manifests")
    if not isinstance(manifests, list):
        return []
    found: set[str] = set()
    for entry in manifests:
        if not isinstance(entry, dict):
            continue
        plat = entry.get("platform") or {}
        if not isinstance(plat, dict):
            continue
        os_name = plat.get("os") or ""
        arch = plat.get("architecture") or ""
        if not os_name or os_name == "unknown" or not arch or arch == "unknown":
            continue
        variant = plat.get("variant") or ""
        name = f"{os_name}/{arch}"
        if variant:
            name = f"{name}/{variant}"
        found.add(name)
    return sorted(found)


def has_os_arch(plats: list[str], want: str) -> bool:
    """True if plats contains want, or want plus a variant suffix (linux/arm64/v8)."""
    return any(p == want or p.startswith(want + "/") for p in plats)


def main() -> int:
    doc = json.load(sys.stdin)
    if not isinstance(doc, dict):
        print("manifest is not an object", file=sys.stderr)
        return 1
    for name in platforms(doc):
        print(name)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
