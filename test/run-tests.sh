#!/usr/bin/env bash
# Tests for entrypoint.sh, using the mock kusari CLI in test/mock. No network,
# no real tenant. The component-mapping logic itself lives in kusari-cli
# (--map-components) and is tested there; these tests cover the action's
# argument plumbing and validation.
#
#   bash test/run-tests.sh
set -uo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
MOCK_DIR="$REPO_DIR/test/mock"
ENTRYPOINT="$REPO_DIR/entrypoint.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0

fail() {
  echo "FAIL: $1"
  FAIL=$((FAIL + 1))
}

pass() {
  echo "ok:   $1"
  PASS=$((PASS + 1))
}

assert_eq() {
  local test_name="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    pass "$test_name"
  else
    fail "$test_name (expected: $expected, actual: $actual)"
  fi
}

assert_contains() {
  local test_name="$1" needle="$2" haystack="$3"
  if grep -qF -- "$needle" <<<"$haystack"; then
    pass "$test_name"
  else
    fail "$test_name (output missing: $needle)"
  fi
}

assert_not_contains() {
  local test_name="$1" needle="$2" haystack="$3"
  if grep -qF -- "$needle" <<<"$haystack"; then
    fail "$test_name (output unexpectedly contains: $needle)"
  else
    pass "$test_name"
  fi
}

# bash, not sh: match how action.yaml invokes entrypoint.sh
run_entrypoint() {
  bash "$ENTRYPOINT" "$@" 2>&1
}

echo "=== entrypoint.sh validation ==="

out=$(run_entrypoint --file-path=x.json --client-id=a --client-secret=b --tenant-endpoint=t --results-file=r.json --wait=false)
assert_eq "results-file + wait=false rejected" "1" "$?"
assert_contains "results-file + wait=false message" "results-file requires wait" "$out"

out=$(run_entrypoint --file-path=x.json --client-id=a --client-secret=b --tenant-endpoint=t --map-components=true --wait=false)
assert_eq "map-components + wait=false rejected" "1" "$?"
assert_contains "map-components + wait=false message" "map-components requires wait" "$out"

out=$(run_entrypoint --file-path=x.json --client-id=a --client-secret=b --tenant-endpoint=t --waybill-args="--output foo")
assert_eq "waybill-args --output rejected" "1" "$?"
assert_contains "waybill-args --output message" "waybill-args must not contain --output" "$out"

out=$(run_entrypoint --file-path=x.json --client-id=a --client-secret=b --tenant-endpoint=t --mikebom-args="--output foo")
assert_eq "deprecated mikebom-args --output rejected" "1" "$?"
assert_contains "mikebom-args --output message names deprecated input" "mikebom-args must not contain --output" "$out"
assert_contains "mikebom-args deprecation warning" "'mikebom-args' input is deprecated" "$out"

echo "=== entrypoint.sh flag plumbing (mock CLI) ==="

cat > "$WORK/upload-results.json" <<'EOF'
{"sboms": [{"sbom_id": 9, "sbom_subject": "e2eapp", "software_id": 90, "software_name": "e2eapp", "component_id": null, "component_name": null}]}
EOF
cat > "$WORK/mapped-results.json" <<'EOF'
{"sboms": [{"sbom_id": 9, "sbom_subject": "e2eapp", "software_id": 90, "software_name": "e2eapp", "component_id": 200, "component_name": "e2eapp"}]}
EOF
echo '{"bomFormat": "CycloneDX"}' > "$WORK/e2e-sbom.json"

run_e2e() {
  (cd "$WORK" && PATH="$MOCK_DIR:$PATH" \
    MOCK_UPLOAD_RESULTS="$WORK/upload-results.json" MOCK_MAPPED_RESULTS="$WORK/mapped-results.json" \
    GITHUB_SERVER_URL=https://github.com GITHUB_REPOSITORY_OWNER=kusaridev GITHUB_REPOSITORY=kusaridev/e2e \
    bash "$ENTRYPOINT" \
      --file-path=e2e-sbom.json --client-id=a --client-secret=b \
      --tenant-endpoint=https://demo.api.us.kusari.cloud \
      "$@" 2>&1)
}

# --- without map-components: flag absent, ingestion-time results ---
out=$(run_e2e --results-file="$WORK/plain-results.json")
assert_eq "plain run exits 0" "0" "$?"
assert_contains "results-file passed to upload" "--results-file=$WORK/plain-results.json" "$out"
assert_not_contains "map-components flag absent by default" "--map-components" "$out"
assert_eq "plain results reflect ingestion state" "null" \
  "$(jq -r '.sboms[0].component_id' "$WORK/plain-results.json")"

# --- with map-components: flag passed through, results reflect mapping ---
out=$(run_e2e --results-file="$WORK/mapped-run-results.json" --map-components=true)
assert_eq "map-components run exits 0" "0" "$?"
assert_contains "map-components passed to upload" "--map-components" "$out"
assert_eq "results reflect post-mapping state" "200" \
  "$(jq -r '.sboms[0].component_id' "$WORK/mapped-run-results.json")"

# --- generate mode: waybill-args / deprecated mikebom-args passthrough ---
run_gen() {
  (cd "$WORK" && PATH="$MOCK_DIR:$PATH" \
    GITHUB_SERVER_URL=https://github.com GITHUB_REPOSITORY_OWNER=kusaridev GITHUB_REPOSITORY=kusaridev/e2e \
    bash "$ENTRYPOINT" \
      --generate=true --source-path=. --client-id=a --client-secret=b \
      --tenant-endpoint=https://demo.api.us.kusari.cloud \
      "$@" 2>&1)
}

out=$(run_gen --waybill-args="--quiet --verbose")
assert_eq "generate with waybill-args exits 0" "0" "$?"
assert_contains "waybill-args passed to generate" "--quiet --verbose" "$out"

out=$(run_gen --mikebom-args="--quiet")
assert_eq "generate with deprecated mikebom-args exits 0" "0" "$?"
assert_contains "mikebom-args passed to generate" "--quiet" "$out"
assert_contains "mikebom-args generate deprecation warning" "'mikebom-args' input is deprecated" "$out"

out=$(run_gen --waybill-args="--waybill-wins" --mikebom-args="--mikebom-loses")
assert_eq "both args inputs exits 0" "0" "$?"
assert_contains "waybill-args wins when both set" "--waybill-wins" "$out"
assert_not_contains "mikebom-args ignored when both set" "--mikebom-loses" "$out"
assert_contains "both-set warning printed" "using waybill-args and ignoring mikebom-args" "$out"

echo "=== tag-deployment/entrypoint.sh (mock CLI and curl) ==="

cat > "$WORK/tagged.json" <<'EOF'
{"label": "environment", "value": "prod",
 "image": {"sbom_id": 42, "version_id": 99, "result": "created", "ended_version_ids": [98]},
 "source": {"sbom_id": 7, "name": "app-src", "version_id": 70, "version_found_by": "commit", "result": "created", "ended_version_ids": []}}
EOF
cat > "$WORK/not-tagged.json" <<'EOF'
{"label": "environment", "value": "prod",
 "image": {"sbom_id": 42, "version_id": 99, "result": "created", "ended_version_ids": []},
 "source": {"sbom_id": 7, "name": "app-src", "result": "not_tagged", "ended_version_ids": [], "message": "no version before the commit time"}}
EOF
cat > "$WORK/by-time.json" <<'EOF'
{"label": "environment", "value": "prod",
 "image": {"sbom_id": 42, "version_id": 99, "result": "created", "ended_version_ids": []},
 "source": {"sbom_id": 7, "name": "app-src", "version_id": 69, "version_found_by": "newest_before_commit", "result": "created", "ended_version_ids": []}}
EOF
cat > "$WORK/image-only.json" <<'EOF'
{"label": "environment", "value": "prod",
 "image": {"sbom_id": 42, "version_id": 99, "result": "created", "ended_version_ids": []}}
EOF
echo '{"label": "environment", "value": "prod"}' > "$WORK/nothing.json"
echo '{"committer": {"date": "2026-10-01T12:00:00Z"}}' > "$WORK/commit.json"

# Runs the tagging script as its action.yaml step does. Extra VAR=value
# arguments override the inputs below.
run_tag() {
  : > "$WORK/tag-output" ; : > "$WORK/tag-summary"
  (cd "$WORK" && env PATH="$MOCK_DIR:$PATH" \
    GITHUB_OUTPUT="$WORK/tag-output" GITHUB_STEP_SUMMARY="$WORK/tag-summary" \
    GITHUB_API_URL=https://api.github.com GITHUB_REPOSITORY=kusaridev/e2e GITHUB_SHA=abc123 \
    MOCK_TAG_OUTPUT="$WORK/tagged.json" MOCK_CURL_BODY="$WORK/commit.json" \
    INPUT_SBOM_ID=42 INPUT_SBOM_VERSION_ID=99 INPUT_COMMIT_SHA= INPUT_IMAGE_DIGEST= INPUT_NAME= INPUT_VALUE=prod INPUT_LABEL=environment \
    INPUT_COMMIT_TIME= INPUT_GITHUB_TOKEN=gh-token \
    INPUT_TENANT_ENDPOINT=https://demo.api.us.kusari.cloud INPUT_CLIENT_ID=a INPUT_CLIENT_SECRET=b \
    INPUT_TOKEN_ENDPOINT=https://auth.us.kusari.cloud/oauth2/token INPUT_CONSOLE_URL= INPUT_PLATFORM_URL= \
    INPUT_FAIL_ON_ERROR=false INPUT_FALLBACK=true \
    "$@" bash "$REPO_DIR/tag-deployment/entrypoint.sh" 2>&1)
}

# --- happy path: commit time looked up, tagged, result output set; name unused with the IDs ---
out=$(run_tag INPUT_NAME=acme/api)
assert_eq "tag happy path exits 0" "0" "$?"
assert_contains "commit lookup hits the git commits API for github.sha" \
  "https://api.github.com/repos/kusaridev/e2e/git/commits/abc123" "$out"
assert_contains "commit lookup authenticates with github-token" "Authorization: Bearer gh-token" "$out"
assert_contains "tag-deployment gets IDs, label, tenant and looked-up commit time, not name" \
  "tag-deployment 42 99 prod --label=environment --tenant-endpoint=https://demo.api.us.kusari.cloud --commit-time=2026-10-01T12:00:00Z" "$out"
assert_eq "result output holds the CLI's JSON" "created" \
  "$(sed '1d;$d' "$WORK/tag-output" | jq -r '.source.result')"
assert_contains "log names the input that tagged" "Deployment tagged by sbom-id and sbom-version-id." "$out"
assert_not_contains "no annotations on success" "title=" "$out"

# --- commit-sha and name, with only sbom-id: lookup and CLI use the SHA, not github.sha
#     (wrong code: trying the IDs when only one is set, or looking up github.sha) ---
SHA=0123456789abcdef0123456789abcdef01234567
out=$(run_tag INPUT_SBOM_VERSION_ID= INPUT_COMMIT_SHA=$SHA INPUT_NAME=acme/api)
assert_eq "commit-sha run exits 0" "0" "$?"
assert_contains "commit lookup reads commit-sha" "https://api.github.com/repos/kusaridev/e2e/git/commits/$SHA" "$out"
assert_eq "tag-deployment gets commit-sha and name instead of IDs" \
  "mock tag-deployment: platform sboms tag-deployment --commit-sha=$SHA --name=acme/api prod --label=environment --tenant-endpoint=https://demo.api.us.kusari.cloud --commit-time=2026-10-01T12:00:00Z" \
  "$(grep 'mock tag-deployment' <<<"$out")"

# --- image-digest and name with the IDs, digest tags, source picked by time: only the digest tried, no commit time lookup or warning
#     (wrong code: also trying the IDs, looking up github.sha up front, warning "Commit time not found", or dropping name) ---
DIGEST=ghcr.io/acme/api@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
out=$(run_tag INPUT_IMAGE_DIGEST=$DIGEST INPUT_NAME=acme/api MOCK_TAG_OUTPUT="$WORK/by-time.json")
assert_eq "image-digest run exits 0" "0" "$?"
assert_eq "tag-deployment gets image-digest and name, no commit time" \
  "mock tag-deployment: platform sboms tag-deployment --image-digest=$DIGEST --name=acme/api prod --label=environment --tenant-endpoint=https://demo.api.us.kusari.cloud" \
  "$(grep 'mock tag-deployment' <<<"$out")"
assert_not_contains "image-digest skips the commit lookup" "mock curl" "$out"
assert_not_contains "no annotations with image-digest" "title=" "$out"

# --- CLI fails with a multi-line error, fail-on-error at its default: warning with the whole error, step passes
#     (wrong code: failing the deploy, or keeping only the "Error: " line and losing the image list) ---
out=$(run_tag INPUT_SBOM_ID= INPUT_SBOM_VERSION_ID= INPUT_COMMIT_SHA=$SHA INPUT_COMMIT_TIME=2026-09-30T08:00:00Z \
  MOCK_TAG_ERROR=$'2 image SBOMs at commit abc, so nothing was tagged; pass --name to pick one:\n  ghcr.io/acme/api (SBOM 42)\n  ghcr.io/acme/web (SBOM 43)')
assert_eq "failed tag passes by default" "0" "$?"
assert_contains "failed tag warns with the CLI's whole error" \
  "::warning title=Deployment tag failed::commit-sha: 2 image SBOMs at commit abc, so nothing was tagged; pass --name to pick one:%0A  ghcr.io/acme/api (SBOM 42)%0A  ghcr.io/acme/web (SBOM 43)" "$out"
assert_contains "commit-time input passed as is" "--commit-time=2026-09-30T08:00:00Z" "$out"
assert_not_contains "commit-time input skips the API lookup" "mock curl" "$out"

# --- all three and name, digest and IDs tag nothing, commit lookup 403: digest, then one lookup and IDs without name, then commit-sha;
#     notice and summary list the earlier errors; result is the tagging run's JSON
#     (wrong code: refusing the mix, another order, passing name to the IDs, looking up before the digest or again after it failed,
#     or appending every run's JSON to result) ---
out=$(run_tag INPUT_IMAGE_DIGEST=$DIGEST INPUT_COMMIT_SHA=$SHA INPUT_NAME=acme/api MOCK_CURL_STATUS=403 \
  MOCK_TAG_OUTPUT_DIGEST="$WORK/nothing.json" MOCK_TAG_ERROR_DIGEST="no image SBOM version has digest sha256:0123" \
  MOCK_TAG_OUTPUT_IDS="$WORK/nothing.json" MOCK_TAG_ERROR_IDS="SBOM 42 not found")
assert_eq "fallback run exits 0" "0" "$?"
assert_eq "inputs tried in order, commit time looked up once before the IDs" \
"mock tag-deployment: platform sboms tag-deployment --image-digest=$DIGEST --name=acme/api prod --label=environment --tenant-endpoint=https://demo.api.us.kusari.cloud
mock curl
mock tag-deployment: platform sboms tag-deployment 42 99 prod --label=environment --tenant-endpoint=https://demo.api.us.kusari.cloud
mock tag-deployment: platform sboms tag-deployment --commit-sha=$SHA --name=acme/api prod --label=environment --tenant-endpoint=https://demo.api.us.kusari.cloud" \
  "$(grep -E '^mock (curl|tag-deployment)' <<<"$out" | sed 's/^mock curl: .*/mock curl/')"
FELL_BACK="Deployment tagged by commit-sha after these inputs tagged nothing:
image-digest: no image SBOM version has digest sha256:0123
sbom-id and sbom-version-id: SBOM 42 not found"
assert_contains "fallback notice lists each earlier input's error" \
  "::notice title=Deployment tagged by commit-sha::${FELL_BACK//$'\n'/%0A}" "$out"
assert_eq "fallback notice in step summary" "$FELL_BACK" "$(cat "$WORK/tag-summary")"
assert_eq "result output holds only the tagging run's JSON" "42" \
  "$(sed '1d;$d' "$WORK/tag-output" | jq -r '.image.sbom_id')"

# --- digest tags the image, then the source fails: stops there (wrong code: falling back on any non-zero exit,
#     which could tag a second image SBOM version) ---
out=$(run_tag INPUT_IMAGE_DIGEST=$DIGEST \
  MOCK_TAG_OUTPUT_DIGEST="$WORK/image-only.json" MOCK_TAG_ERROR_DIGEST="tagging source SBOM 7: 503 Service Unavailable")
assert_contains "image tagged then failed: failed tag with that error" \
  "::warning title=Deployment tag failed::image-digest: tagging source SBOM 7: 503 Service Unavailable" "$out"
assert_not_contains "image tagged then failed: IDs not tried" "tag-deployment 42 99" "$out"

# --- fallback: false, digest tags nothing: failed tag with its error (wrong code: ignoring fallback) ---
out=$(run_tag INPUT_IMAGE_DIGEST=$DIGEST INPUT_FALLBACK=false \
  MOCK_TAG_OUTPUT_DIGEST="$WORK/nothing.json" MOCK_TAG_ERROR_DIGEST="no image SBOM version has digest sha256:0123")
assert_contains "fallback off: failed tag with the first input's error" \
  "::warning title=Deployment tag failed::image-digest: no image SBOM version has digest sha256:0123" "$out"
assert_not_contains "fallback off: IDs not tried" "tag-deployment 42 99" "$out"

# --- every input tags nothing, fail-on-error: true: the error lists each input's error in order
#     (wrong code: reporting only the last error, or ignoring fail-on-error) ---
out=$(run_tag INPUT_IMAGE_DIGEST=$DIGEST INPUT_FAIL_ON_ERROR=true MOCK_TAG_OUTPUT="$WORK/nothing.json" \
  MOCK_TAG_ERROR_DIGEST="no image SBOM version has digest sha256:0123" MOCK_TAG_ERROR_IDS="SBOM 42 not found")
assert_eq "all inputs failed fails with fail-on-error" "1" "$?"
assert_contains "all inputs failed: error lists each one" \
  "::error title=Deployment tag failed::image-digest: no image SBOM version has digest sha256:0123%0Asbom-id and sbom-version-id: SBOM 42 not found" "$out"

# --- nothing to tag by: failed tag naming the inputs, CLI not run (wrong code: running the CLI with an empty ID) ---
check_rejected() {
  local case_name="$1" message="$2"; shift 2
  out=$(run_tag "$@")
  assert_contains "$case_name: failed tag says which inputs to pass" "::warning title=Deployment tag failed::$message" "$out"
  assert_not_contains "$case_name: CLI not run" "mock tag-deployment" "$out"
}
check_rejected "name with only one ID" "name picks an image SBOM at commit-sha or image-digest, so it needs one of them." INPUT_SBOM_VERSION_ID= INPUT_NAME=acme/api
check_rejected "only one ID" "Pass sbom-id and sbom-version-id, commit-sha, or image-digest." INPUT_SBOM_VERSION_ID=

# --- source not tagged after a failed lookup: only the not-tagged warning and summary line
#     (wrong code: missing it on exit 0, or warning about the commit time whenever the source didn't match the commit) ---
out=$(run_tag MOCK_TAG_OUTPUT="$WORK/not-tagged.json" MOCK_CURL_STATUS=403)
assert_eq "not tagged source passes" "0" "$?"
assert_contains "not tagged source warns" \
  "::warning title=Source SBOM not tagged::Source SBOM 7 (app-src) was not tagged environment=prod: no version before the commit time." "$out"
assert_eq "not tagged source in step summary" \
  "Source SBOM 7 (app-src) was not tagged environment=prod: no version before the commit time." "$(cat "$WORK/tag-summary")"
assert_not_contains "no commit time warning when the source was not tagged" "Commit time not found" "$out"

# --- commit lookup 403, source matched the commit: tags without --commit-time, no warning
#     (wrong code: passing an empty --commit-time, which the CLI rejects, or warning when the commit time was never used) ---
out=$(run_tag MOCK_CURL_STATUS=403)
assert_eq "commit lookup failure passes" "0" "$?"
assert_not_contains "no commit time warning when the source matched the commit" "title=" "$out"
assert_eq "tags without --commit-time after failed lookup" \
  "mock tag-deployment: platform sboms tag-deployment 42 99 prod --label=environment --tenant-endpoint=https://demo.api.us.kusari.cloud" \
  "$(grep 'mock tag-deployment' <<<"$out")"

# --- commit lookup 403, source picked by time: warning naming the commit, repo and status
#     (wrong code: dropping the warning altogether) ---
out=$(run_tag MOCK_CURL_STATUS=403 MOCK_TAG_OUTPUT="$WORK/by-time.json")
assert_contains "commit time warning when the source was picked by time" \
  "::warning title=Commit time not found::Could not read the committer date of abc123 in kusaridev/e2e (HTTP 403)" "$out"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
