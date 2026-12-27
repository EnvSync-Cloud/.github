#!/usr/bin/env bash
# Copy every catalog row with crane (full index), then fail closed unless
# each dest supports anonymous pull. Never print tokens or crane passwords.
set -euo pipefail
set +x

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CATALOG="${CATALOG:-$ROOT/ci-mirror/images.txt}"
REGISTRY="${REGISTRY:-r.envsync.cloud}"
export REGISTRY
export PYTHONUNBUFFERED=1

python3 "$ROOT/ci-mirror/test_catalog.py"

if ! command -v crane >/dev/null 2>&1; then
  echo "crane is not on PATH" >&2
  exit 1
fi

wait_readyz() {
  local code
  code="$(curl -sS -o /tmp/wharf-readyz.body -w "%{http_code}" "https://${REGISTRY}/readyz" || true)"
  if [[ "$code" == "200" ]]; then
    return 0
  fi
  if [[ "$code" == "503" ]]; then
    echo "readyz HTTP 503 (GC in progress); waiting 60s and retrying once"
    sleep 60
    code="$(curl -sS -o /tmp/wharf-readyz.body -w "%{http_code}" "https://${REGISTRY}/readyz" || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    echo "readyz still HTTP ${code}; refusing to push during GC" >&2
    exit 1
  fi
  echo "readyz HTTP ${code:-curl-failed}; continuing (only 503 blocks push)"
}

copy_one() {
  local src="$1" dest="$2"
  local attempt=1
  local max=4
  while true; do
    if crane copy "$src" "${REGISTRY}/${dest}"; then
      return 0
    fi
    if [[ "$attempt" -ge "$max" ]]; then
      return 1
    fi
    echo "crane copy failed for ${dest} (attempt ${attempt}/${max}); backing off, then retry"
    sleep $((30 * attempt))
    wait_readyz
    attempt=$((attempt + 1))
  done
}

platform_lines() {
  crane manifest "$1" | python3 "$ROOT/ci-mirror/list_platforms.py"
}

wait_readyz

copy_failures=()
unpublished=()
verify_failures=()
platform_failures=()
processed=0

while read -r src dest; do
  [[ -z "${src:-}" || -z "${dest:-}" ]] && continue
  processed=$((processed + 1))
  echo "::group::${src} -> ${REGISTRY}/${dest}"

  if ! copy_one "$src" "$dest"; then
    echo "COPY FAILED ${src} -> ${REGISTRY}/${dest}"
    copy_failures+=("$dest")
    echo "::endgroup::"
    continue
  fi

  set +e
  python3 "$ROOT/ci-mirror/verify_anonymous.py" "$dest"
  vrc=$?
  set -e
  if [[ "$vrc" -eq 2 ]]; then
    unpublished+=("${dest%%:*}")
  elif [[ "$vrc" -ne 0 ]]; then
    verify_failures+=("$dest")
  fi

  set +e
  src_plats="$(platform_lines "$src")"
  src_rc=$?
  dst_plats="$(platform_lines "${REGISTRY}/${dest}")"
  dst_rc=$?
  set -e
  echo "source platforms:"
  echo "${src_plats:-"(inspect failed or single-arch)"}"
  echo "dest platforms:"
  echo "${dst_plats:-"(inspect failed or single-arch)"}"
  if [[ "$dst_rc" -ne 0 ]]; then
    echo "dest platform inspect failed (dest_rc=${dst_rc})"
    platform_failures+=("$dest")
  else
    src_file="$(mktemp)"
    dst_file="$(mktemp)"
    printf '%s\n' "$src_plats" > "$src_file"
    printf '%s\n' "$dst_plats" > "$dst_file"
    set +e
    python3 "$ROOT/ci-mirror/check_platforms.py" "$src_file" "$dst_file" "$src_rc"
    plat_check=$?
    set -e
    rm -f "$src_file" "$dst_file"
    if [[ "$plat_check" -ne 0 ]]; then
      platform_failures+=("$dest")
    fi
  fi

  echo "::endgroup::"
done < <(python3 -c '
import pathlib, sys
path = pathlib.Path(sys.argv[1])
for raw in path.read_text().splitlines():
    line = raw.split("#", 1)[0].strip()
    if not line:
        continue
    parts = line.split()
    if len(parts) != 2:
        raise SystemExit(f"bad catalog line: {raw!r}")
    print(f"{parts[0]} {parts[1]}")
' "$CATALOG")

uniq_unpublished=()
if ((${#unpublished[@]})); then
  while IFS= read -r name; do
    [[ -n "$name" ]] && uniq_unpublished+=("$name")
  done < <(printf '%s\n' "${unpublished[@]}" | sort -u)
fi

required_n="$(python3 -c 'import sys; from pathlib import Path; sys.path.insert(0, str(Path(sys.argv[1]))); import test_catalog; print(len(test_catalog.REQUIRED_DESTS))' "$ROOT/ci-mirror")"
if [[ "$processed" -lt "$required_n" ]]; then
  echo "catalog produced ${processed} rows; expected at least ${required_n} required CI tags" >&2
  exit 1
fi

echo
echo "==== mirror summary ===="
if ((${#copy_failures[@]})); then
  echo "crane copy failed:"
  printf '  - %s\n' "${copy_failures[@]}"
fi
if ((${#uniq_unpublished[@]})); then
  echo "repos that still need an admin to click Publish in the Wharf dashboard:"
  printf '  - %s\n' "${uniq_unpublished[@]}"
  echo "Open https://${REGISTRY}/dashboard/ as a human account (not the ci-mirror service account) and Publish each name above."
fi
if ((${#verify_failures[@]})); then
  echo "anonymous manifest check failed:"
  printf '  - %s\n' "${verify_failures[@]}"
fi
if ((${#platform_failures[@]})); then
  echo "platform mismatch or inspect failed:"
  printf '  - %s\n' "${platform_failures[@]}"
fi

if ((${#copy_failures[@]} || ${#uniq_unpublished[@]} || ${#verify_failures[@]} || ${#platform_failures[@]})); then
  echo "FAIL closed: mirrored tags are not anonymously pullable or copy/platform checks failed."
  exit 1
fi

echo "PASS: every catalog dest copied and anonymous pull returned HTTP 200."
