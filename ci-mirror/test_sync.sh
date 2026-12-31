#!/usr/bin/env bash
# Exercises ci-mirror/sync.sh without a registry. Crane, curl, and the
# anonymous verifier are stubs. The real catalog parser and platform checker
# still run.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ORIG_PATH="${PATH}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# shellcheck source-path=SCRIPTDIR
# shellcheck source=sync.sh
source "$REPO_ROOT/ci-mirror/sync.sh"

A_DIGEST="sha256:$(python3 -c 'print("a"*64)')"
B_DIGEST="sha256:$(python3 -c 'print("b"*64)')"

fail() {
  echo "FAIL: ${CASE_NAME:-unit}: $*" >&2
  exit 1
}

assert_eq() {
  local got="$1"
  local want="$2"
  local msg="$3"
  if [[ "$got" != "$want" ]]; then
    fail "${msg}: got '${got}' want '${want}'"
  fi
}

dump_case() {
  echo "----- stdout -----" >&2
  cat "$STDOUT" >&2 || true
  echo "----- stderr -----" >&2
  cat "$STDERR" >&2 || true
  echo "----- crane -----" >&2
  cat "$CRANE_LOG" >&2 || true
  echo "----- verify -----" >&2
  cat "$VERIFY_LOG" >&2 || true
}

assert_rc() {
  local want="$1"
  if [[ "${SYNC_RC}" != "$want" ]]; then
    echo "FAIL: ${CASE_NAME}: exit ${SYNC_RC} want ${want}" >&2
    dump_case
    exit 1
  fi
}

assert_out() {
  local needle="$1"
  if ! grep -F -q -- "$needle" "$STDOUT" "$STDERR"; then
    echo "FAIL: ${CASE_NAME}: output missing '${needle}'" >&2
    dump_case
    exit 1
  fi
}

assert_out_absent() {
  local needle="$1"
  if grep -F -q -- "$needle" "$STDOUT" "$STDERR"; then
    echo "FAIL: ${CASE_NAME}: output unexpectedly contains '${needle}'" >&2
    dump_case
    exit 1
  fi
}

assert_no_token() {
  if grep -F -q -- "$WHARF_MIRROR_TOKEN" "$STDOUT" "$STDERR" "$CRANE_LOG"; then
    echo "FAIL: ${CASE_NAME}: mirror token appeared in logs" >&2
    dump_case
    exit 1
  fi
}

count_log() {
  local prefix="$1"
  local n
  n="$(grep -c "^${prefix} " "$CRANE_LOG" || true)"
  printf '%s' "$n"
}

unit_tests() {
  CASE_NAME="unit"
  MIRROR_BACKOFF_JITTER=0
  MIRROR_BACKOFF_BASE_SECONDS=10
  MIRROR_BACKOFF_CAP_SECONDS=60
  assert_eq "$(backoff_seconds 1)" "10" "backoff attempt 1"
  assert_eq "$(backoff_seconds 2)" "20" "backoff attempt 2"
  assert_eq "$(backoff_seconds 3)" "40" "backoff attempt 3"
  assert_eq "$(backoff_seconds 8)" "60" "backoff is capped"

  assert_eq "$(clamp_int 99 3 1 5 TEST_ATTEMPTS 2>/dev/null)" "5" "clamp high"
  assert_eq "$(clamp_int 0 3 1 5 TEST_ATTEMPTS 2>/dev/null)" "1" "clamp low"
  assert_eq "$(clamp_int abc 3 1 5 TEST_ATTEMPTS 2>/dev/null)" "3" "clamp junk"
  assert_eq "$(clamp_int 4 3 1 5 TEST_ATTEMPTS 2>/dev/null)" "4" "clamp in range"

  assert_eq "$(classify_match true yes 0 0)" "copy" "force copies"
  assert_eq "$(classify_match 1 yes 0 0)" "copy" "force=1 copies"
  assert_eq "$(classify_match false no 0 0)" "copy" "digest mismatch copies"
  assert_eq "$(classify_match false yes 0 0)" "skip" "match and verified skips"
  assert_eq "$(classify_match false yes 2 0)" "skip-unpublished" "match + unpublished skips copy"
  assert_eq "$(classify_match false yes 1 0)" "copy" "match + verify error copies"
  assert_eq "$(classify_match false yes 0 1)" "copy" "match + platform error copies"

  if ! is_valid_digest "$A_DIGEST"; then
    fail "A_DIGEST should be valid"
  fi
  if is_valid_digest "sha256:abc"; then
    fail "short digest should be invalid"
  fi
  assert_eq "$(normalize_digest $'sha256:abc\n')" "sha256:abc" "normalize digest"

  MIRROR_FILTER=""
  row_matches "docker.io/library/alpine:3.21" "library/alpine:3.21" || fail "empty filter should match"
  MIRROR_FILTER="library/alpine:3.21"
  row_matches "docker.io/library/alpine:3.21" "library/alpine:3.21" || fail "exact alpine filter"
  if row_matches "docker.io/library/alpine:3.20" "library/alpine:3.20"; then
    fail "filter library/alpine:3.21 matched 3.20"
  fi
  MIRROR_FILTER="a*b"
  if row_matches "axb" "axb"; then
    fail "filter glob star matched axb"
  fi
  row_matches "a*b" "a*b" || fail "literal star filter should match literal star"

  MIRROR_FORCE="true"
  is_force || fail "force true"
  MIRROR_FORCE="TRUE"
  is_force || fail "force TRUE"
  MIRROR_FORCE="1"
  is_force || fail "force 1"
  MIRROR_FORCE="yes"
  is_force || fail "force yes"
  MIRROR_FORCE="false"
  if is_force; then
    fail "force false"
  fi
  MIRROR_FORCE=""
  if is_force; then
    fail "force empty"
  fi
  echo "ok: unit"
}

init_stubs() {
  mkdir -p "$TMP/bin"
  cat >"$TMP/bin/crane" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "${CRANE_LOG:?}"
cmd="${1:-}"
shift || true
case "$cmd" in
  auth)
    cat >/dev/null || true
    exit 0
    ;;
  digest)
    ref="${1:-}"
    if [[ "$ref" != "${REGISTRY}/"* ]]; then
      cat "$STATE/src_digest"
      exit 0
    fi
    if [[ "$ref" == *"__ci-mirror-staging"* ]]; then
      if [[ -s "$STATE/staging_digest" ]]; then
        cat "$STATE/staging_digest"
        exit 0
      fi
      exit 1
    fi
    if [[ -s "$STATE/dest_digest" ]]; then
      cat "$STATE/dest_digest"
      exit 0
    fi
    exit 1
    ;;
  copy)
    if [[ "${STUB_COPY_SLEEP:-0}" != "0" ]]; then
      sleep "$STUB_COPY_SLEEP"
    fi
    if [[ -f "$STATE/copy_fails_remaining" ]]; then
      fails="$(cat "$STATE/copy_fails_remaining")"
      if [[ "$fails" -gt 0 ]]; then
        printf '%s\n' "$((fails - 1))" > "$STATE/copy_fails_remaining"
        exit 1
      fi
    fi
    if [[ -n "${STUB_COPY_RC:-}" && "$STUB_COPY_RC" != "0" ]]; then
      exit "$STUB_COPY_RC"
    fi
    cp "$STATE/src_digest" "$STATE/staging_digest"
    exit 0
    ;;
  tag)
    img="${1:-}"
    if [[ "$img" == *@* ]]; then
      printf '%s\n' "${img##*@}" > "$STATE/dest_digest"
    elif [[ -s "$STATE/staging_digest" ]]; then
      cp "$STATE/staging_digest" "$STATE/dest_digest"
    fi
    exit 0
    ;;
  manifest)
    printf '%s\n' '{"manifests":[{"platform":{"os":"linux","architecture":"amd64"}},{"platform":{"os":"linux","architecture":"arm64"}}]}'
    exit 0
    ;;
  *)
    echo "unexpected crane command: ${cmd}" >&2
    exit 99
    ;;
esac
EOF
  cat >"$TMP/bin/curl" <<'EOF'
#!/usr/bin/env bash
printf '200\n'
EOF
  cat >"$TMP/verify" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "${1:-}" >> "${VERIFY_LOG:?}"
if [[ -s "${STATE}/verify_rcs" ]]; then
  rc="$(head -n 1 "$STATE/verify_rcs")"
  tail -n +2 "$STATE/verify_rcs" > "$STATE/verify_rcs.next"
  mv "$STATE/verify_rcs.next" "$STATE/verify_rcs"
  exit "$rc"
fi
exit "${STUB_VERIFY_RC:-0}"
EOF
  chmod +x "$TMP/bin/crane" "$TMP/bin/curl" "$TMP/verify"
  export PATH="$TMP/bin:${ORIG_PATH}"
  export MIRROR_TEST_MODE=1
  export MIRROR_SKIP_SLEEP=1
  export MIRROR_BACKOFF_JITTER=0
  export MIRROR_BACKOFF_BASE_SECONDS=1
  export MIRROR_BACKOFF_CAP_SECONDS=60
  export MIRROR_VERIFY_STUB="$TMP/verify"
  export CATALOG="$REPO_ROOT/ci-mirror/images.txt"
  export REGISTRY="r.envsync.cloud"
  export WHARF_MIRROR_USERNAME="ci-mirror"
  export WHARF_MIRROR_TOKEN="super-secret-token-value"
  export GITHUB_STEP_SUMMARY="$TMP/step-summary.md"
}

setup_case() {
  local n="$1"
  STATE="$TMP/case-${n}"
  mkdir -p "$STATE"
  CRANE_LOG="$STATE/crane.log"
  VERIFY_LOG="$STATE/verify.log"
  STDOUT="$STATE/stdout.txt"
  STDERR="$STATE/stderr.txt"
  : >"$CRANE_LOG"
  : >"$VERIFY_LOG"
  : >"$GITHUB_STEP_SUMMARY"
  printf '%s\n' "$A_DIGEST" >"$STATE/src_digest"
  rm -f "$STATE/dest_digest" "$STATE/staging_digest" "$STATE/copy_fails_remaining" "$STATE/verify_rcs"
  export STATE CRANE_LOG VERIFY_LOG
  export MIRROR_FILTER=""
  export MIRROR_FORCE="false"
  export MIRROR_MAX_ATTEMPTS=3
  export MIRROR_IMAGE_TIMEOUT_SECONDS=30
  export MIRROR_DIGEST_TIMEOUT_SECONDS=30
  export MIRROR_TAG_TIMEOUT_SECONDS=30
  export MIRROR_CRANE_JOBS=4
  export STUB_COPY_RC=0
  export STUB_COPY_SLEEP=0
  export STUB_VERIFY_RC=0
}

seed_match() {
  cp "$STATE/src_digest" "$STATE/dest_digest"
}

run_sync() {
  set +e
  bash "$REPO_ROOT/ci-mirror/sync.sh" >"$STDOUT" 2>"$STDERR"
  SYNC_RC=$?
  set -e
  assert_no_token
}

unit_tests
init_stubs

CASE_NAME="skip when digest matches and verification passes"
setup_case 1
seed_match
export MIRROR_FILTER="library/alpine:3.21"
run_sync
assert_rc 0
assert_eq "$(count_log copy)" "0" "skip should not crane copy"
assert_eq "$(count_log tag)" "0" "skip should not crane tag"
assert_out "SKIP library/alpine:3.21"
assert_out "PASS:"
echo "ok: ${CASE_NAME}"

CASE_NAME="full catalog skip still satisfies the required-row check"
setup_case 2
seed_match
export MIRROR_FILTER=""
run_sync
assert_rc 0
assert_eq "$(count_log copy)" "0" "full skip copy count"
assert_eq "$(count_log tag)" "0" "full skip tag count"
assert_out "PASS:"
assert_out_absent "filter '"
echo "ok: ${CASE_NAME}"

CASE_NAME="force recopies a matching digest via staging copy and crane tag"
setup_case 3
seed_match
export MIRROR_FILTER="library/alpine:3.21"
export MIRROR_FORCE="true"
run_sync
assert_rc 0
assert_eq "$(count_log copy)" "1" "force copy count"
assert_eq "$(count_log tag)" "1" "force tag count"
assert_out "promoted library/alpine:3.21 via crane tag"
if grep '^copy ' "$CRANE_LOG" | grep -v '__ci-mirror-staging$' | grep -q .; then
  dump_case
  fail "crane copy destination was not the staging tag"
fi
if ! grep -F -q -- "tag ${REGISTRY}/library/alpine:3.21__ci-mirror-staging 3.21" "$CRANE_LOG"; then
  dump_case
  fail "crane tag did not promote the staging tag to 3.21"
fi
echo "ok: ${CASE_NAME}"

CASE_NAME="missing dest is copied once and promoted with crane tag"
setup_case 4
export MIRROR_FILTER="paradedb/paradedb:0.28.4"
run_sync
assert_rc 0
assert_eq "$(count_log copy)" "1" "missing-dest copy count"
assert_eq "$(count_log tag)" "1" "missing-dest tag count"
assert_out "promoted paradedb/paradedb:0.28.4 via crane tag"
if grep '^copy ' "$CRANE_LOG" | grep -v '__ci-mirror-staging$' | grep -q .; then
  dump_case
  fail "promotion used crane copy"
fi
echo "ok: ${CASE_NAME}"

CASE_NAME="retry then succeed within the attempt cap"
setup_case 5
export MIRROR_FILTER="library/redis:7-alpine"
printf '%s\n' "1" >"$STATE/copy_fails_remaining"
run_sync
assert_rc 0
assert_eq "$(count_log copy)" "2" "one failure then one success"
assert_eq "$(count_log tag)" "1" "tag after retry"
assert_out "retrying in"
assert_out "promoted library/redis:7-alpine via crane tag"
echo "ok: ${CASE_NAME}"

CASE_NAME="exhausted retries name the image and stop"
setup_case 6
export MIRROR_FILTER="library/node:22-bookworm"
export MIRROR_MAX_ATTEMPTS=2
export STUB_COPY_RC=1
run_sync
assert_rc 1
assert_eq "$(count_log copy)" "2" "attempt cap"
assert_eq "$(count_log tag)" "0" "no promote after copy failure"
assert_out "library/node:22-bookworm"
assert_out "failed after 2 attempts"
assert_out "FAIL closed"
echo "ok: ${CASE_NAME}"

CASE_NAME="timeout rc names the image and does not keep retrying past the cap"
setup_case 7
export MIRROR_FILTER="oven/bun:1.3.13-alpine"
export MIRROR_MAX_ATTEMPTS=2
export STUB_COPY_RC=124
run_sync
assert_rc 1
assert_eq "$(count_log copy)" "2" "timeout attempts"
assert_out "timed out"
assert_out "oven/bun:1.3.13-alpine"
assert_out "failed after 2 attempts"
echo "ok: ${CASE_NAME}"

CASE_NAME="per-image timeout kills a stuck copy"
setup_case 8
export MIRROR_FILTER="library/debian:bookworm-slim"
export MIRROR_MAX_ATTEMPTS=1
export MIRROR_IMAGE_TIMEOUT_SECONDS=1
export STUB_COPY_SLEEP=30
start_s="$(date +%s)"
run_sync
end_s="$(date +%s)"
elapsed=$((end_s - start_s))
assert_rc 1
assert_out "timed out"
assert_out "library/debian:bookworm-slim"
if [[ "$elapsed" -ge 15 ]]; then
  dump_case
  fail "stuck copy ran for ${elapsed}s; timeout did not fire"
fi
echo "ok: ${CASE_NAME} (${elapsed}s)"

CASE_NAME="filter selects two alpine rows and ignores the rest"
setup_case 9
seed_match
export MIRROR_FILTER="library/alpine:"
run_sync
assert_rc 0
assert_eq "$(count_log copy)" "0" "filtered skip copy count"
assert_out "filter 'library/alpine:' selected 2 catalog row(s)"
assert_out "SKIP library/alpine:3.21"
assert_out "SKIP library/alpine:3.20"
echo "ok: ${CASE_NAME}"

CASE_NAME="filter with no match fails before copying"
setup_case 10
export MIRROR_FILTER="no-such-image-zz"
run_sync
assert_rc 1
assert_eq "$(count_log copy)" "0" "unmatched filter copy count"
assert_eq "$(count_log tag)" "0" "unmatched filter tag count"
assert_out "no-such-image-zz"
assert_out "matched no catalog rows"
echo "ok: ${CASE_NAME}"

CASE_NAME="matching unpublished repo skips copy and names the repo to Publish"
setup_case 11
seed_match
export MIRROR_FILTER="library/alpine:3.21"
export STUB_VERIFY_RC=2
run_sync
assert_rc 1
assert_eq "$(count_log copy)" "0" "unpublished match should not copy"
assert_eq "$(count_log tag)" "0" "unpublished match should not tag"
assert_out "library/alpine"
assert_out "https://r.envsync.cloud/dashboard/"
assert_out "service account cannot Publish"
assert_out "FAIL closed: Publish these Wharf repositories, then re-run: library/alpine"
if ! grep -F -q -- "Publish library/alpine in Wharf" "$STDOUT"; then
  dump_case
  fail "missing GitHub warning annotation for library/alpine"
fi
if ! grep -F -q -- "library/alpine" "$GITHUB_STEP_SUMMARY"; then
  dump_case
  fail "step summary did not name library/alpine"
fi
echo "ok: ${CASE_NAME}"

CASE_NAME="unpublished new image is promoted with crane tag and names the repo"
setup_case 12
export MIRROR_FILTER="oven/bun:1.3.9-alpine"
export STUB_VERIFY_RC=2
run_sync
assert_rc 1
assert_eq "$(count_log copy)" "1" "unpublished copy count"
assert_eq "$(count_log tag)" "1" "unpublished promote uses tag"
assert_out "oven/bun"
assert_out "Publish repository 'oven/bun'"
assert_out "tagging oven/bun:1.3.9-alpine"
assert_out "FAIL closed: Publish these Wharf repositories, then re-run: oven/bun"
if grep '^copy ' "$CRANE_LOG" | grep -v '__ci-mirror-staging$' | grep -q .; then
  dump_case
  fail "unpublished promote used a second crane copy"
fi
echo "ok: ${CASE_NAME}"

CASE_NAME="failed post-promote check restores the previous digest with crane tag"
setup_case 13
printf '%s\n' "$B_DIGEST" >"$STATE/dest_digest"
printf '%s\n' "0" >"$STATE/verify_rcs"
printf '%s\n' "1" >>"$STATE/verify_rcs"
export MIRROR_FILTER="curlimages/curl:8.10.1"
export STUB_VERIFY_RC=99
run_sync
assert_rc 1
assert_eq "$(count_log copy)" "1" "restore path copy count"
if ! grep -F -q -- "tag ${REGISTRY}/curlimages/curl@${B_DIGEST} 8.10.1" "$CRANE_LOG"; then
  dump_case
  fail "restore did not crane-tag the previous digest"
fi
assert_out "restored curlimages/curl:8.10.1"
assert_out "curlimages/curl:8.10.1"
echo "ok: ${CASE_NAME}"

CASE_NAME="workflow exposes filter and force inputs"
setup_case 14
wf="$REPO_ROOT/.github/workflows/mirror-ci-images.yml"
for needle in "filter:" "force:" "MIRROR_FILTER:" "MIRROR_FORCE:" "MIRROR_MAX_ATTEMPTS:" "MIRROR_IMAGE_TIMEOUT_SECONDS:"; do
  if ! grep -q -- "$needle" "$wf"; then
    fail "workflow missing ${needle}"
  fi
done
if ! grep -q 'crane tag' "$REPO_ROOT/ci-mirror/sync.sh"; then
  fail "sync.sh does not mention crane tag"
fi
echo "ok: ${CASE_NAME}"

echo "ok: all sync tests"
