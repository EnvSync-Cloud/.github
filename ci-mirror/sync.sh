#!/usr/bin/env bash
# Mirror catalog rows onto r.envsync.cloud.
#
# Each selected row:
#   1. Compare source and dest digests. Skip the copy when they match and
#      anonymous pull plus the platform check already pass.
#   2. Otherwise crane-copy the source index onto <tag>__ci-mirror-staging.
#   3. Promote that staging tag with `crane tag` (a manifest tag, not a second
#      blob copy). On a failed post-promote check, point the public tag back
#      at the previous digest the same way. Never delete public tags.
#
# Crane already retries individual HTTP calls. This script adds at most a few
# whole-command attempts with exponential backoff and a per-command timeout so
# one stuck image cannot burn the 180-minute job. Wharf bearer tokens last
# about 15 minutes; a fresh `crane auth login` runs before each attempt.
#
# Never print tokens or passwords.
set -euo pipefail
set +x

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CATALOG="${CATALOG:-$ROOT/ci-mirror/images.txt}"
REGISTRY="${REGISTRY:-r.envsync.cloud}"
export REGISTRY
export PYTHONUNBUFFERED=1

COPY_DECISION="copy"

trim() {
  local value="$1"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  printf '%s' "$value"
}

is_force() {
  local value="${MIRROR_FORCE:-}"
  value="${value,,}"
  [[ "$value" == "true" || "$value" == "1" || "$value" == "yes" ]]
}

is_valid_digest() {
  [[ "$1" =~ ^sha256:[a-f0-9]{64}$ ]]
}

normalize_digest() {
  local value="$1"
  value="${value//$'\r'/}"
  value="${value//$'\n'/}"
  value="$(trim "$value")"
  printf '%s' "$value"
}

clamp_int() {
  local value="$1"
  local default="$2"
  local min="$3"
  local max="$4"
  local name="$5"
  if [[ ! "$value" =~ ^[0-9]+$ ]]; then
    echo "WARN: ${name}='${value}' is not an integer; using ${default}" >&2
    printf '%s' "$default"
    return 0
  fi
  if [[ "$value" -lt "$min" ]]; then
    echo "WARN: ${name}=${value} clamped to ${min}" >&2
    printf '%s' "$min"
    return 0
  fi
  if [[ "$value" -gt "$max" ]]; then
    echo "WARN: ${name}=${value} clamped to ${max}" >&2
    printf '%s' "$max"
    return 0
  fi
  printf '%s' "$value"
}

apply_limits() {
  # Test mode may use a 1s timeout. Production clamps are what keep one image
  # inside the 180-minute job and under Wharf's ~15 minute bearer window.
  if [[ "${MIRROR_TEST_MODE:-}" != "1" ]]; then
    MIRROR_MAX_ATTEMPTS="$(clamp_int "${MIRROR_MAX_ATTEMPTS:-3}" 3 1 5 MIRROR_MAX_ATTEMPTS)"
    MIRROR_IMAGE_TIMEOUT_SECONDS="$(clamp_int "${MIRROR_IMAGE_TIMEOUT_SECONDS:-840}" 840 60 1200 MIRROR_IMAGE_TIMEOUT_SECONDS)"
    MIRROR_DIGEST_TIMEOUT_SECONDS="$(clamp_int "${MIRROR_DIGEST_TIMEOUT_SECONDS:-90}" 90 10 180 MIRROR_DIGEST_TIMEOUT_SECONDS)"
    MIRROR_TAG_TIMEOUT_SECONDS="$(clamp_int "${MIRROR_TAG_TIMEOUT_SECONDS:-120}" 120 10 300 MIRROR_TAG_TIMEOUT_SECONDS)"
    MIRROR_BACKOFF_BASE_SECONDS="$(clamp_int "${MIRROR_BACKOFF_BASE_SECONDS:-10}" 10 1 60 MIRROR_BACKOFF_BASE_SECONDS)"
    MIRROR_BACKOFF_CAP_SECONDS="$(clamp_int "${MIRROR_BACKOFF_CAP_SECONDS:-60}" 60 1 120 MIRROR_BACKOFF_CAP_SECONDS)"
    MIRROR_CRANE_JOBS="$(clamp_int "${MIRROR_CRANE_JOBS:-4}" 4 1 8 MIRROR_CRANE_JOBS)"
  else
    : "${MIRROR_MAX_ATTEMPTS:=3}"
    : "${MIRROR_IMAGE_TIMEOUT_SECONDS:=840}"
    : "${MIRROR_DIGEST_TIMEOUT_SECONDS:=90}"
    : "${MIRROR_TAG_TIMEOUT_SECONDS:=120}"
    : "${MIRROR_BACKOFF_BASE_SECONDS:=10}"
    : "${MIRROR_BACKOFF_CAP_SECONDS:=60}"
    : "${MIRROR_CRANE_JOBS:=4}"
  fi
  MIRROR_FILTER="$(trim "${MIRROR_FILTER:-}")"
  if [[ "${#MIRROR_FILTER}" -gt 200 ]]; then
    echo "ERROR: filter is longer than 200 characters" >&2
    exit 1
  fi
  if [[ "$MIRROR_FILTER" == *::* || "$MIRROR_FILTER" == *$'\n'* ]]; then
    echo "ERROR: filter contains unsupported characters" >&2
    exit 1
  fi
}

# force, digests_match (yes/no), anonymous-verify rc, platform rc → stdout token.
# skip: content and anonymous pull already good.
# skip-unpublished: bytes already match; Publish is the only remaining step.
# copy: need a staging copy.
classify_match() {
  local force="$1"
  local match="$2"
  local verify_rc="$3"
  local platform_rc="$4"
  if [[ "$force" == "true" || "$force" == "1" || "$force" == "yes" ]]; then
    printf 'copy'
    return 0
  fi
  if [[ "$match" != "yes" || "$platform_rc" -ne 0 ]]; then
    printf 'copy'
    return 0
  fi
  if [[ "$verify_rc" -eq 0 ]]; then
    printf 'skip'
    return 0
  fi
  if [[ "$verify_rc" -eq 2 ]]; then
    printf 'skip-unpublished'
    return 0
  fi
  printf 'copy'
}

row_matches() {
  local src="$1"
  local dest="$2"
  local filter="${MIRROR_FILTER:-}"
  [[ -z "$filter" ]] && return 0
  # Quoted filter is literal, so '*' in the input is not a glob.
  case "$src" in
    *"$filter"*) return 0 ;;
  esac
  case "$dest" in
    *"$filter"*) return 0 ;;
  esac
  return 1
}

backoff_seconds() {
  local attempt="$1"
  local base="${MIRROR_BACKOFF_BASE_SECONDS:-10}"
  local cap="${MIRROR_BACKOFF_CAP_SECONDS:-60}"
  local shift=$((attempt - 1))
  if [[ "$shift" -lt 0 ]]; then
    shift=0
  fi
  if [[ "$shift" -gt 10 ]]; then
    shift=10
  fi
  local exp=$((base * (1 << shift)))
  local jitter=0
  if [[ "${MIRROR_BACKOFF_JITTER:-1}" != "0" ]]; then
    local span=$((exp / 5))
    if [[ "$span" -lt 1 ]]; then
      span=1
    fi
    jitter=$((RANDOM % (span + 1)))
  fi
  local delay=$((exp + jitter))
  if [[ "$delay" -gt "$cap" ]]; then
    delay=$cap
  fi
  if [[ "$delay" -lt 0 ]]; then
    delay=0
  fi
  printf '%s' "$delay"
}

mirror_sleep() {
  local seconds="$1"
  if [[ "${MIRROR_TEST_MODE:-}" == "1" && "${MIRROR_SKIP_SLEEP:-}" == "1" ]]; then
    echo "sleep skipped: ${seconds}s" >&2
    return 0
  fi
  sleep "$seconds"
}

run_with_timeout() {
  local seconds="$1"
  shift
  local rc=0
  if [[ "${MIRROR_TEST_MODE:-}" == "1" && "${MIRROR_DISABLE_TIMEOUT:-}" == "1" ]]; then
    "$@" || rc=$?
    return "$rc"
  fi
  if command -v timeout >/dev/null 2>&1; then
    timeout --signal=TERM --kill-after=20s "$seconds" "$@" || rc=$?
    return "$rc"
  fi
  python3 -c 'import subprocess, sys
seconds = float(sys.argv[1])
cmd = sys.argv[2:]
try:
    completed = subprocess.run(cmd, timeout=seconds)
except subprocess.TimeoutExpired:
    sys.exit(124)
raise SystemExit(completed.returncode)
' "$seconds" "$@" || rc=$?
  return "$rc"
}

refresh_registry_auth() {
  if [[ -z "${WHARF_MIRROR_USERNAME:-}" || -z "${WHARF_MIRROR_TOKEN:-}" ]]; then
    return 0
  fi
  # stdout → stderr so a digest captured from with_retries stays a single token.
  # The password is only on stdin. Do not echo it.
  printf '%s' "$WHARF_MIRROR_TOKEN" | crane auth login "$REGISTRY" -u "$WHARF_MIRROR_USERNAME" --password-stdin >&2
}

attempt_failure_reason() {
  local rc="$1"
  local seconds="$2"
  if [[ "$rc" -eq 124 || "$rc" -eq 137 || "$rc" -eq 143 ]]; then
    printf 'timed out after %ss (rc=%s). Wharf bearer tokens expire about 15 minutes after issue; this attempt was capped so one image cannot consume the 180-minute job. The next attempt logs in again and crane skips blobs the registry already stored.' "$seconds" "$rc"
    return 0
  fi
  printf 'exit %s' "$rc"
}

# with_retries LABEL SECONDS CHECK_READY CMD...
# CHECK_READY=1 runs the Wharf readyz gate in this shell before each attempt.
# Digest lookups pass 0: they run inside a command substitution, where an
# `exit` would not stop the job. Logs go to stderr. CMD stdout is preserved.
with_retries() {
  local label="$1"
  local seconds="$2"
  local check_ready="$3"
  shift 3
  local max="${MIRROR_MAX_ATTEMPTS:-3}"
  local attempt=1
  local rc=0
  local auth_rc=0
  local delay=0
  local reason=""
  while [[ "$attempt" -le "$max" ]]; do
    rc=0
    auth_rc=0
    if [[ "$check_ready" == "1" ]]; then
      wait_readyz
    fi
    refresh_registry_auth || auth_rc=$?
    if [[ "$auth_rc" -ne 0 ]]; then
      rc=$auth_rc
      echo "WARN: ${label}: registry login failed (attempt ${attempt}/${max}, rc=${auth_rc})" >&2
    else
      run_with_timeout "$seconds" "$@" || rc=$?
    fi
    if [[ "$rc" -eq 0 ]]; then
      return 0
    fi
    reason="$(attempt_failure_reason "$rc" "$seconds")"
    if [[ "$attempt" -ge "$max" ]]; then
      echo "ERROR: ${label} failed after ${attempt} attempts: ${reason}" >&2
      return "$rc"
    fi
    delay="$(backoff_seconds "$attempt")"
    echo "WARN: ${label} failed on attempt ${attempt}/${max}: ${reason}; retrying in ${delay}s" >&2
    mirror_sleep "$delay"
    attempt=$((attempt + 1))
  done
  return "$rc"
}

wait_readyz() {
  local code
  code="$(curl -sS -o /tmp/wharf-readyz.body -w "%{http_code}" "https://${REGISTRY}/readyz" || true)"
  if [[ "$code" == "200" ]]; then
    return 0
  fi
  if [[ "$code" == "503" ]]; then
    echo "readyz HTTP 503 (GC in progress); waiting 60s and retrying once" >&2
    mirror_sleep 60
    code="$(curl -sS -o /tmp/wharf-readyz.body -w "%{http_code}" "https://${REGISTRY}/readyz" || true)"
    if [[ "$code" == "200" ]]; then
      return 0
    fi
    echo "ERROR: readyz still HTTP ${code}; refusing to push during GC" >&2
    exit 1
  fi
  echo "readyz HTTP ${code:-curl-failed}; continuing (only 503 blocks push)" >&2
}

lookup_digest() {
  local ref="$1"
  local out=""
  local rc=0
  out="$(crane digest "${REGISTRY}/${ref}" 2>/dev/null)" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    printf ''
    return 0
  fi
  normalize_digest "$out"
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

verify_ref() {
  local ref="$1"
  if [[ "${MIRROR_TEST_MODE:-}" == "1" && -n "${MIRROR_VERIFY_STUB:-}" ]]; then
    "$MIRROR_VERIFY_STUB" "$ref"
  else
    python3 "$ROOT/ci-mirror/verify_anonymous.py" "$ref"
  fi
}

platform_lines() {
  crane manifest "$1" | python3 "$ROOT/ci-mirror/list_platforms.py"
}

check_platforms_pair() {
  local src_ref="$1"
  local dst_ref="$2"
  local src_plats=""
  local dst_plats=""
  local src_rc=0
  local dst_rc=0
  local src_file=""
  local dst_file=""
  local plat_check=0
  src_plats="$(platform_lines "$src_ref")" || src_rc=$?
  dst_plats="$(platform_lines "$dst_ref")" || dst_rc=$?
  echo "source platforms:"
  echo "${src_plats:-"(inspect failed or single-arch)"}"
  echo "checked platforms (${dst_ref}):"
  echo "${dst_plats:-"(inspect failed or single-arch)"}"
  if [[ "$dst_rc" -ne 0 ]]; then
    echo "platform inspect failed for ${dst_ref} (rc=${dst_rc})" >&2
    return 1
  fi
  src_file="$(mktemp)"
  dst_file="$(mktemp)"
  printf '%s\n' "$src_plats" >"$src_file"
  printf '%s\n' "$dst_plats" >"$dst_file"
  python3 "$ROOT/ci-mirror/check_platforms.py" "$src_file" "$dst_file" "$src_rc" || plat_check=$?
  rm -f "$src_file" "$dst_file"
  return "$plat_check"
}

record_unpublished() {
  local repo="$1"
  unpublished+=("$repo")
  echo "UNPUBLISHED ${repo}: anonymous pull returned HTTP 401. A human admin must Publish repository '${repo}' at https://${REGISTRY}/dashboard/ . The ci-mirror service account cannot Publish. Re-run this workflow after Publish."
}

read_catalog() {
  python3 -c '
import pathlib, sys
path = pathlib.Path(sys.argv[1])
for raw in path.read_text().splitlines():
    line = raw.split("#", 1)[0].strip()
    if not line:
        continue
    parts = line.split()
    if len(parts) != 2:
        raise SystemExit("bad catalog line: %r" % (raw,))
    print("%s %s" % (parts[0], parts[1]))
' "$1"
}

evaluate_skip() {
  local src="$1"
  local dest="$2"
  local src_digest="$3"
  local dest_digest="$4"
  local vrc=0
  local prc=0
  COPY_DECISION="copy"
  if is_force; then
    if [[ "$src_digest" == "$dest_digest" ]] && is_valid_digest "$src_digest"; then
      echo "force set; copying ${dest} even though the dest digest matches the source"
    fi
    return 0
  fi
  if [[ "$src_digest" != "$dest_digest" ]] || ! is_valid_digest "$src_digest"; then
    return 0
  fi
  echo "dest digest matches source ${src_digest}; checking anonymous pull and platforms before skip"
  verify_ref "$dest" || vrc=$?
  check_platforms_pair "$src" "${REGISTRY}/${dest}" || prc=$?
  COPY_DECISION="$(classify_match "false" "yes" "$vrc" "$prc")"
  if [[ "$COPY_DECISION" == "copy" ]]; then
    echo "digest matches but verification did not pass (anonymous rc=${vrc}, platform rc=${prc}); copying again"
  fi
}

promote_tag() {
  local staging="$1"
  local dest="$2"
  local tag="${dest##*:}"
  with_retries "promote ${dest} via crane tag" "$MIRROR_TAG_TIMEOUT_SECONDS" 1 \
    crane tag "${REGISTRY}/${staging}" "$tag"
}

restore_dest() {
  local dest="$1"
  local digest="$2"
  local repo="${dest%%:*}"
  local tag="${dest##*:}"
  if [[ -z "$digest" ]]; then
    echo "no previous digest for ${dest}; public tag not restored" >&2
    return 1
  fi
  if ! is_valid_digest "$digest"; then
    echo "ERROR: refusing to restore ${dest}; previous digest is not sha256" >&2
    return 1
  fi
  echo "restoring ${dest} to previous digest ${digest} via crane tag"
  with_retries "restore ${dest}" "$MIRROR_TAG_TIMEOUT_SECONDS" 1 \
    crane tag "${REGISTRY}/${repo}@${digest}" "$tag"
}

process_one() {
  local src="$1"
  local dest="$2"
  local staging=""
  local src_digest=""
  local dest_digest=""
  local prev_digest=""
  local src_rc=0
  local staging_digest=""
  local vrc=0
  local plat_rc=0
  local promoted_digest=""
  local promote_ok=1
  local dest_vrc=0

  staging="$(staging_ref "$dest")"
  echo "::group::${src} -> ${REGISTRY}/${dest} (via ${staging})"
  echo "budget: ${MIRROR_MAX_ATTEMPTS} attempts, copy timeout ${MIRROR_IMAGE_TIMEOUT_SECONDS}s, tag timeout ${MIRROR_TAG_TIMEOUT_SECONDS}s"

  src_digest="$(with_retries "source digest ${src}" "$MIRROR_DIGEST_TIMEOUT_SECONDS" 0 crane digest "$src")" || src_rc=$?
  src_digest="$(normalize_digest "$src_digest")"
  if [[ "$src_rc" -ne 0 || -z "$src_digest" ]]; then
    echo "ERROR: could not resolve source digest for ${src} (rc=${src_rc})" >&2
    copy_failures+=("${dest} (source digest failed)")
    echo "::error title=Mirror digest failed::${dest}: could not resolve source digest for ${src} (rc=${src_rc})"
    echo "::endgroup::"
    return 0
  fi
  echo "source digest ${src_digest}"

  dest_digest="$(lookup_digest "$dest")"
  if [[ -n "$dest_digest" ]]; then
    echo "existing dest digest ${dest_digest}"
  else
    echo "no existing dest tag (first copy or inspect failed)"
  fi
  prev_digest="$dest_digest"

  evaluate_skip "$src" "$dest" "$src_digest" "$dest_digest"
  case "$COPY_DECISION" in
    skip)
      echo "SKIP ${dest}: dest digest matches source and anonymous verification passed"
      skipped+=("$dest")
      echo "::endgroup::"
      return 0
      ;;
    skip-unpublished)
      record_unpublished "${dest%%:*}"
      echo "SKIP copy ${dest}: dest digest matches source; copying again would not Publish the repository"
      echo "::endgroup::"
      return 0
      ;;
    copy) ;;
    *)
      echo "ERROR: bad copy decision '${COPY_DECISION}' for ${dest}" >&2
      copy_failures+=("${dest} (internal decision)")
      echo "::endgroup::"
      return 0
      ;;
  esac

  if ! with_retries "crane copy ${src} -> ${REGISTRY}/${staging}" "$MIRROR_IMAGE_TIMEOUT_SECONDS" 1 \
    crane copy --jobs "$MIRROR_CRANE_JOBS" "$src" "${REGISTRY}/${staging}"; then
    echo "ERROR: COPY FAILED ${src} -> ${REGISTRY}/${staging}" >&2
    copy_failures+=("${dest} (staging copy failed)")
    echo "::error title=Mirror copy failed::${dest}: crane copy ${src} -> ${REGISTRY}/${staging} failed"
    echo "::endgroup::"
    return 0
  fi

  staging_digest="$(lookup_digest "$staging")"
  if [[ -z "$staging_digest" ]]; then
    echo "ERROR: staging digest missing after copy for ${staging}" >&2
    copy_failures+=("${dest} (staging digest missing)")
    echo "::error title=Mirror copy failed::${dest}: staging digest missing after copy"
    echo "::endgroup::"
    return 0
  fi
  echo "staging digest ${staging_digest}"

  verify_ref "$staging" || vrc=$?
  check_platforms_pair "$src" "${REGISTRY}/${staging}" || plat_rc=$?

  if [[ "$plat_rc" -ne 0 ]]; then
    platform_failures+=("$dest")
    echo "ERROR: skipping promote of ${dest}: staging platform check failed (existing dest left unchanged)" >&2
    echo "::error title=Mirror platform check failed::${dest}: staging platform check failed; public tag left unchanged"
    echo "::endgroup::"
    return 0
  fi

  if [[ "$vrc" -eq 2 ]]; then
    record_unpublished "${dest%%:*}"
    echo "repo unpublished; tagging ${dest} from ${staging} so the catalog tag exists after Publish"
    if ! promote_tag "$staging" "$dest"; then
      echo "ERROR: PROMOTE FAILED ${staging} -> ${dest}" >&2
      copy_failures+=("${dest} (promote tag failed)")
      echo "::error title=Mirror promote failed::${dest}: crane tag from ${staging} failed"
    else
      copied+=("$dest")
      echo "tagged ${dest} from ${staging} (no second blob copy)"
    fi
    echo "::endgroup::"
    return 0
  fi

  if [[ "$vrc" -ne 0 ]]; then
    verify_failures+=("${dest} (staging anonymous rc=${vrc})")
    echo "ERROR: skipping promote of ${dest}: staging anonymous check failed (rc=${vrc}); existing dest left unchanged" >&2
    echo "::error title=Mirror verify failed::${dest}: staging anonymous check failed (rc=${vrc}); public tag left unchanged"
    echo "::endgroup::"
    return 0
  fi

  if ! promote_tag "$staging" "$dest"; then
    echo "ERROR: PROMOTE FAILED ${staging} -> ${dest}" >&2
    copy_failures+=("${dest} (promote tag failed)")
    echo "::error title=Mirror promote failed::${dest}: crane tag from ${staging} failed"
    echo "::endgroup::"
    return 0
  fi

  promoted_digest="$(lookup_digest "$dest")"
  if [[ "$promoted_digest" != "$staging_digest" ]]; then
    echo "ERROR: promote digest mismatch dest=${promoted_digest:-missing} staging=${staging_digest}" >&2
    promote_ok=0
    verify_failures+=("${dest} (promote digest mismatch)")
  fi

  verify_ref "$dest" || dest_vrc=$?
  if [[ "$dest_vrc" -eq 2 ]]; then
    echo "ERROR: post-promote anonymous check says ${dest%%:*} is unpublished (rc=2)" >&2
    record_unpublished "${dest%%:*}"
    promote_ok=0
  elif [[ "$dest_vrc" -ne 0 ]]; then
    echo "ERROR: post-promote anonymous check failed for ${dest} (rc=${dest_vrc})" >&2
    verify_failures+=("${dest} (dest anonymous rc=${dest_vrc})")
    echo "::error title=Mirror verify failed::${dest}: post-promote anonymous check failed (rc=${dest_vrc})"
    promote_ok=0
  fi

  if [[ "$promote_ok" -ne 1 ]]; then
    if [[ -n "$prev_digest" ]]; then
      if restore_dest "$dest" "$prev_digest"; then
        echo "restored ${dest} after failed verification"
      else
        echo "ERROR: restore failed for ${dest}" >&2
        copy_failures+=("${dest} (restore failed)")
      fi
    else
      echo "no previous digest for ${dest}; public tag not deleted"
    fi
  else
    copied+=("$dest")
    echo "promoted ${dest} via crane tag; digest ${promoted_digest}"
  fi
  echo "::endgroup::"
}

unique_lines() {
  if [[ "$#" -eq 0 ]]; then
    return 0
  fi
  printf '%s\n' "$@" | sort -u
}

write_step_summary() {
  local repo
  local force_text="false"
  [[ -n "${GITHUB_STEP_SUMMARY:-}" ]] || return 0
  if is_force; then
    force_text="true"
  fi
  {
    echo "## CI image mirror"
    echo
    echo "Filter: \`${MIRROR_FILTER:-<all>}\`. Force: \`${force_text}\`."
    echo
    echo "Selected ${processed}, skipped ${#skipped[@]}, promoted ${#copied[@]}."
    echo
    if [[ "$#" -gt 0 ]]; then
      echo "Publish these repositories at https://${REGISTRY}/dashboard/ as a human admin. The ci-mirror service account cannot Publish:"
      echo
      for repo in "$@"; do
        echo "- \`${repo}\`"
      done
      echo
    fi
  } >>"$GITHUB_STEP_SUMMARY"
}

emit_unpublished_annotations() {
  local repo
  for repo in "$@"; do
    echo "::warning title=Publish ${repo} in Wharf::Anonymous pull of ${repo} returned HTTP 401. Open https://${REGISTRY}/dashboard/ as a human admin, Publish repository ${repo}, then re-run Mirror CI images. The ci-mirror service account cannot Publish."
  done
}

print_summary() {
  local repo
  echo
  echo "==== mirror summary ===="
  echo "selected=${processed} skipped=${#skipped[@]} copied=${#copied[@]} filter=${MIRROR_FILTER:-<all>} force=$(is_force && printf true || printf false) attempts=${MIRROR_MAX_ATTEMPTS} copy_timeout=${MIRROR_IMAGE_TIMEOUT_SECONDS}s"
  if ((${#skipped[@]})); then
    echo "skipped (digest unchanged and anonymous pull verified):"
    printf '  - %s\n' "${skipped[@]}"
  fi
  if ((${#copied[@]})); then
    echo "promoted via crane tag:"
    printf '  - %s\n' "${copied[@]}"
  fi
  if ((${#copy_failures[@]})); then
    echo "crane copy/tag failed:"
    printf '  - %s\n' "${copy_failures[@]}"
  fi
  if [[ "$#" -gt 0 ]]; then
    echo "repos that still need a human admin to Publish in the Wharf dashboard:"
    for repo in "$@"; do
      echo "  - ${repo}"
    done
    echo "Open https://${REGISTRY}/dashboard/ as a human account (not the ci-mirror service account) and Publish each repository named above. Service accounts cannot Publish. Then re-run this workflow."
  fi
  if ((${#verify_failures[@]})); then
    echo "anonymous manifest check failed:"
    printf '  - %s\n' "${verify_failures[@]}"
  fi
  if ((${#platform_failures[@]})); then
    echo "platform mismatch or inspect failed:"
    printf '  - %s\n' "${platform_failures[@]}"
  fi
}

main() {
  local required_n=0
  local src=""
  local dest=""
  local force_text="false"
  local -a uniq_unpublished=()
  local -a summary_repos=()
  # processed/skipped/copied are global so the step summary can read them.
  processed=0

  apply_limits
  if is_force; then
    force_text="true"
  fi
  echo "mirror registry=${REGISTRY} filter=${MIRROR_FILTER:-<all>} force=${force_text} attempts=${MIRROR_MAX_ATTEMPTS} copy_timeout=${MIRROR_IMAGE_TIMEOUT_SECONDS}s digest_timeout=${MIRROR_DIGEST_TIMEOUT_SECONDS}s tag_timeout=${MIRROR_TAG_TIMEOUT_SECONDS}s backoff_base=${MIRROR_BACKOFF_BASE_SECONDS}s"

  python3 "$ROOT/ci-mirror/test_catalog.py" "$CATALOG"

  if ! command -v crane >/dev/null 2>&1; then
    echo "ERROR: crane is not on PATH" >&2
    exit 1
  fi

  if ! refresh_registry_auth; then
    echo "ERROR: crane auth login to ${REGISTRY} failed" >&2
    exit 1
  fi
  wait_readyz

  copy_failures=()
  unpublished=()
  verify_failures=()
  platform_failures=()
  skipped=()
  copied=()

  while read -r src dest; do
    [[ -z "${src:-}" || -z "${dest:-}" ]] && continue
    if ! row_matches "$src" "$dest"; then
      continue
    fi
    processed=$((processed + 1))
    process_one "$src" "$dest"
  done < <(read_catalog "$CATALOG")

  if ((${#unpublished[@]})); then
    while IFS= read -r src; do
      [[ -n "$src" ]] && uniq_unpublished+=("$src")
    done < <(unique_lines "${unpublished[@]}")
  fi

  required_n="$(python3 -c 'import sys; from pathlib import Path; sys.path.insert(0, str(Path(sys.argv[1]))); import test_catalog; print(len(test_catalog.REQUIRED_DESTS))' "$ROOT/ci-mirror")"

  if ((${#uniq_unpublished[@]})); then
    summary_repos=("${uniq_unpublished[@]}")
    emit_unpublished_annotations "${summary_repos[@]}"
  fi
  print_summary "${summary_repos[@]}"
  write_step_summary "${summary_repos[@]}"

  if [[ -n "$MIRROR_FILTER" && "$processed" -eq 0 ]]; then
    echo "ERROR: filter '${MIRROR_FILTER}' matched no catalog rows. Use a source or dest substring such as library/alpine:3.21." >&2
    exit 1
  fi
  if [[ -z "$MIRROR_FILTER" && "$processed" -lt "$required_n" ]]; then
    echo "ERROR: catalog produced ${processed} rows; expected at least ${required_n} required CI tags" >&2
    exit 1
  fi
  if [[ -n "$MIRROR_FILTER" ]]; then
    echo "filter '${MIRROR_FILTER}' selected ${processed} catalog row(s)"
  fi

  if ((${#copy_failures[@]} || ${#uniq_unpublished[@]} || ${#verify_failures[@]} || ${#platform_failures[@]})); then
    if ((${#uniq_unpublished[@]})); then
      echo "FAIL closed: Publish these Wharf repositories, then re-run: ${uniq_unpublished[*]}"
    else
      echo "FAIL closed: mirrored tags are not anonymously pullable or copy/platform checks failed."
    fi
    exit 1
  fi

  echo "PASS: ${#skipped[@]} skipped with a matching verified digest, ${#copied[@]} promoted via crane tag, anonymous pull returned HTTP 200."
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
