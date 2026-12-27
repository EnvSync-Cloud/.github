#!/usr/bin/env python3
"""Fail closed unless dest keeps Hub linux/amd64 + linux/arm64 (and other source plats)."""

from __future__ import annotations

import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(ROOT))
import list_platforms  # noqa: E402


def load(path: str) -> list[str]:
    return [ln.strip() for ln in pathlib.Path(path).read_text().splitlines() if ln.strip()]


def missing_dest_platforms(src: list[str], dst: list[str], src_ok: bool) -> list[str]:
    errors: list[str] = []
    if not dst:
        if src_ok and not src:
            return []
        return ["dest is not a multi-arch index (need linux/amd64 and linux/arm64)"]

    required = ["linux/amd64", "linux/arm64"]
    if src_ok and src:
        required = [want for want in required if list_platforms.has_os_arch(src, want)]
    elif not src_ok:
        required = ["linux/amd64", "linux/arm64"]

    for want in required:
        if not list_platforms.has_os_arch(dst, want):
            errors.append(f"dest missing {want}")

    if src_ok:
        for plat in src:
            if plat in dst or any(d == plat or d.startswith(plat + "/") for d in dst):
                continue
            errors.append(f"dest missing source platform {plat}")
    return errors


def main() -> int:
    if len(sys.argv) != 4:
        print("usage: check_platforms.py <src-plats-file> <dst-plats-file> <src-inspect-exit>", file=sys.stderr)
        return 1
    src = load(sys.argv[1])
    dst = load(sys.argv[2])
    src_ok = sys.argv[3] == "0"
    errors = missing_dest_platforms(src, dst, src_ok)
    if errors:
        print("\n".join(errors))
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
