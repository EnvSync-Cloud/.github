#!/usr/bin/env bash
# Copy every catalog row with crane (full index) onto a staging tag, verify
# anonymous pull + platforms, then promote to the public dest tag.
# If dest already existed and post-promote verification fails, restore the
# previous digest. Never delete public tags. Never print tokens or passwords.
set -euo pipefail
set +x

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CATALOG="${CATALOG:-$ROOT/ci-mirror/images.txt}"
REGISTRY="${REGISTRY:-r.envsync.cloud}"
export REGISTRY
export PYTHONUNBUFFERED=1

python3 "$ROOT/ci-mirror/test_catalog.py" "$CATALOG"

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

lookup_digest() {
  local ref="$1"
  local out
  out="$(crane digest "${REGISTRY}/${ref}" 2>/dev/null || true)"
  printf '%s' "${out%%$'\n'*}"
}

staging_ref() {
  python3 -c '
import sys
from pathlib import Path
sys.path.insert(0, str(Path(sys.argv[1])))
import verify_anonymous
print(verify_anonymous.staging_dest(sys.argv[2]))
' "$ROOT/ci-mirror" "$1"
}

check_platforms_pair() {
  local src_ref="$1"
  local dst_ref="$2"
  local src_plats src_rc dst_plats dst_rc src_file dst_file plat_check
  set +e
  src_plats="$(platform_lines "$src_ref")"
  src_rc=$?
  dst_plats="$(platform_lines "$dst_ref")"
  dst_rc=$?
  set -e
  echo "source platforms:"
  echo "${src_plats:-"(inspect failed or single-arch)"}"
  echo "checked platforms (${dst_ref}):"
  echo "${dst_plats:-"(inspect failed or single-arch)"}"
  if [[ "$dst_rc" -ne 0 ]]; then
    echo "platform inspect failed for ${dst_ref} (rc=${dst_rc})"
    return 1
  fi
  src_file="$(mktemp)"
  dst_file="$(mktemp)"
  printf '%s\n' "$src_plats" > "$src_file"
  printf '%s\n' "$dst_plats" > "$dst_file"
  set +e
  python3 "$ROOT/ci-mirror/check_platforms.py" "$src_file" "$dst_file" "$src_rc"
  plat_check=$?
  set -e
  rm -f "$src_file" "$dst_file"
  return "$plat_check"
}

restore_dest() {
  local dest="$1"
  local digest="$2"
  local repo="${dest%%:*}"
  if [[ -z "$digest" ]]; then
    echo "no previous digest for ${dest}; public tag not restored"
    return 1
  fi
  echo "restoring ${dest} to previous digest ${digest}"
  copy_one "${REGISTRY}/${repo}@${digest}" "$dest"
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
  staging="$(staging_ref "$dest")"
  echo "::group::${src} -> ${REGISTRY}/${dest} (via ${staging})"

  prev_digest="$(lookup_digest "$dest")"
  if [[ -n "$prev_digest" ]]; then
    echo "existing dest digest ${prev_digest}"
  else
    echo "no existing dest tag (first copy or inspect failed)"
  fi

  if ! copy_one "$src" "$staging"; then
    echo "COPY FAILED ${src} -> ${REGISTRY}/${staging}"
    copy_failures+=("$dest")
    echo "::endgroup::"
    continue
  fi

  staging_digest="$(lookup_digest "$staging")"
  if [[ -z "$staging_digest" ]]; then
    echo "staging digest missing after copy for ${staging}"
    copy_failures+=("$dest")
    echo "::endgroup::"
    continue
  fi
  echo "staging digest ${staging_digest}"

  set +e
  python3 "$ROOT/ci-mirror/verify_anonymous.py" "$staging"
  vrc=$?
  set -e
  unpublished_repo=0
  staging_anon_ok=0
  if [[ "$vrc" -eq 2 ]]; then
    unpublished+=("${dest%%:*}")
    unpublished_repo=1
  elif [[ "$vrc" -ne 0 ]]; then
    verify_failures+=("$dest")
  else
    staging_anon_ok=1
  fi

  set +e
  check_platforms_pair "$src" "${REGISTRY}/${staging}"
  plat_rc=$?
  set -e
  staging_plat_ok=0
  if [[ "$plat_rc" -ne 0 ]]; then
    platform_failures+=("$dest")
  else
    staging_plat_ok=1
  fi

  if [[ "$staging_plat_ok" -ne 1 ]]; then
    echo "skipping promote of ${dest}: staging platform check failed (existing dest left unchanged)"
    echo "::endgroup::"
    continue
  fi

  if [[ "$unpublished_repo" -eq 1 ]]; then
    echo "repo unpublished; copying staging to dest so the catalog tag exists after Publish"
    if ! copy_one "${REGISTRY}/${staging}" "$dest"; then
      echo "COPY FAILED ${staging} -> ${REGISTRY}/${dest}"
      copy_failures+=("$dest")
    fi
    echo "::endgroup::"
    continue
  fi

  if [[ "$staging_anon_ok" -ne 1 ]]; then
    echo "skipping promote of ${dest}: staging anonymous check failed (existing dest left unchanged)"
    echo "::endgroup::"
    continue
  fi

  if ! copy_one "${REGISTRY}/${staging}" "$dest"; then
    echo "PROMOTE FAILED ${staging} -> ${REGISTRY}/${dest}"
    copy_failures+=("$dest")
    echo "::endgroup::"
    continue
  fi

  dest_digest="$(lookup_digest "$dest")"
  promote_ok=1
  if [[ "$dest_digest" != "$staging_digest" ]]; then
    echo "promote digest mismatch dest=${dest_digest:-missing} staging=${staging_digest}"
    promote_ok=0
  fi

  set +e
  python3 "$ROOT/ci-mirror/verify_anonymous.py" "$dest"
  dest_vrc=$?
  set -e
  if [[ "$dest_vrc" -ne 0 ]]; then
    echo "post-promote anonymous check failed for ${dest} (rc=${dest_vrc})"
    promote_ok=0
    if [[ "$dest_vrc" -eq 2 ]]; then
      unpublished+=("${dest%%:*}")
    else
      verify_failures+=("$dest")
    fi
  elif [[ "$dest_digest" != "$staging_digest" ]]; then
    verify_failures+=("$dest")
  fi

  if [[ "$promote_ok" -ne 1 ]]; then
    if [[ -n "$prev_digest" ]]; then
      if restore_dest "$dest" "$prev_digest"; then
        echo "restored ${dest} after failed verification"
      else
        echo "restore failed for ${dest}"
      fi
    else
      echo "no previous digest for ${dest}; dest not restored"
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
