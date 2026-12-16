#!/usr/bin/env bash
# Runs `kusari platform sboms tag-deployment` for tag-deployment/action.yaml, once per input
# given until one tags the image SBOM version, unless INPUT_FALLBACK isn't "true".
# Inputs arrive as INPUT_* environment variables. A failed tag warns unless
# INPUT_FAIL_ON_ERROR is "true"; a failed commit time lookup only ever warns.

# Escapes a value for a workflow command, so a multi-line message stays in one annotation.
escape() {
  local s="$1"
  s="${s//'%'/%25}"
  s="${s//$'\r'/%0D}"
  s="${s//$'\n'/%0A}"
  printf '%s' "$s"
}

tag_failed() {
  if [ "${INPUT_FAIL_ON_ERROR}" = "true" ]; then
    echo "::error title=Deployment tag failed::$(escape "$1")"
    exit 1
  fi
  echo "::warning title=Deployment tag failed::$(escape "$1")"
  exit 0
}

# The last error cobra printed: its "Error: " line and the indented lines after it,
# such as the image SBOMs the --commit-sha pick lists. Falls back to naming the exit status.
cli_error() {
  local msg
  msg="$(awk '/^Error: / { msg = substr($0, 8); in_err = 1; next }
    in_err && /^[ \t]/ { msg = msg "\n" $0; next }
    { in_err = 0 }
    END { printf "%s", msg }' "$1")"
  printf '%s' "${msg:-$2 exited with status $3}"
}

# The inputs to tag by, in the order tried: a digest names the deployed image itself, the IDs
# name the uploaded version, and a commit SHA can match several image SBOMs.
inputs=()
[ -n "${INPUT_IMAGE_DIGEST}" ] && inputs+=("image-digest")
[ -n "${INPUT_SBOM_ID}" ] && [ -n "${INPUT_SBOM_VERSION_ID}" ] && inputs+=("sbom-id and sbom-version-id")
[ -n "${INPUT_COMMIT_SHA}" ] && inputs+=("commit-sha")
if [ "${#inputs[@]}" -eq 0 ]; then
  if [ -n "${INPUT_NAME}" ]; then
    tag_failed "name picks an image SBOM at commit-sha or image-digest, so it needs one of them. Pass commit-sha or image-digest, or drop name."
  fi
  tag_failed "Pass sbom-id and sbom-version-id, commit-sha, or image-digest. The root kusari-ingest action sets the sbom-id and sbom-version-id outputs only when results-file or map-components is set."
fi
[ "${INPUT_FALLBACK}" = "true" ] || inputs=("${inputs[0]}")

if ! command -v kusari >/dev/null; then
  tag_failed "The kusari CLI is not installed. See the Install kusari CLI step's log."
fi

commit_time="${INPUT_COMMIT_TIME}"
# Set when the lookup fails. Warned only after the CLI runs, if the commit time would have mattered.
lookup_failed=""
lookup_commit_time() {
  local lookup_sha="${INPUT_COMMIT_SHA:-${GITHUB_SHA}}" body http_status
  body="$(mktemp)"
  http_status="$(curl -sS --max-time 30 -o "${body}" -w '%{http_code}' \
    -H "Authorization: Bearer ${INPUT_GITHUB_TOKEN}" \
    -H "Accept: application/vnd.github+json" \
    "${GITHUB_API_URL}/repos/${GITHUB_REPOSITORY}/git/commits/${lookup_sha}")"
  if [ "${http_status}" = "200" ]; then
    commit_time="$(jq -r '.committer.date // empty' "${body}")"
  fi
  if [ -z "${commit_time}" ]; then
    lookup_failed="Could not read the committer date of ${lookup_sha} in ${GITHUB_REPOSITORY} (HTTP ${http_status}), and the source SBOM has no version at the image's commit, so its version was picked by the image version's upload time instead. Pass commit-time to pick it by the commit time."
  fi
}

# Same auth endpoint derivation as the root action's entrypoint.sh: the CLI
# appends "oauth2/token", so the endpoint keeps its trailing slash.
if [ -n "${INPUT_TOKEN_ENDPOINT}" ] && [ "${INPUT_TOKEN_ENDPOINT}" != "https://auth.us.kusari.cloud/oauth2/token" ]; then
  auth_endpoint="${INPUT_TOKEN_ENDPOINT%oauth2/token}"
  case "${auth_endpoint}" in
    */) ;;
    *) auth_endpoint="${auth_endpoint}/" ;;
  esac
else
  auth_endpoint="https://auth.us.kusari.cloud/"
fi

HOME="$(mktemp -d)"
export HOME
stderr_file="$(mktemp)"
stdout_file="$(mktemp)"

login=(kusari auth login --client-id="${INPUT_CLIENT_ID}" --client-secret="${INPUT_CLIENT_SECRET}" --auth-endpoint="${auth_endpoint}")
[ -n "${INPUT_CONSOLE_URL}" ] && login+=(--console-url="${INPUT_CONSOLE_URL}")
[ -n "${INPUT_PLATFORM_URL}" ] && login+=(--platform-url="${INPUT_PLATFORM_URL}")
"${login[@]}" 2>"${stderr_file}"
status=$?
cat "${stderr_file}" >&2
if [ "${status}" -ne 0 ]; then
  tag_failed "$(cli_error "${stderr_file}" "kusari auth login" "${status}")"
fi

# "<input>: <CLI error>" for each input that failed, in the order tried.
errors=()
for input in "${inputs[@]}"; do
  tag_cmd=(kusari platform sboms tag-deployment)
  case "${input}" in
    image-digest) tag_cmd+=(--image-digest="${INPUT_IMAGE_DIGEST}") ;;
    commit-sha) tag_cmd+=(--commit-sha="${INPUT_COMMIT_SHA}") ;;
    *) tag_cmd+=("${INPUT_SBOM_ID}" "${INPUT_SBOM_VERSION_ID}") ;;
  esac
  echo "Tagging by ${input}"
  # Not for image-digest: that deploy usually runs apart from the build, so github.sha is not the
  # image's commit; the CLI falls back to the image version's own commit and upload time instead.
  if [ "${input}" != "image-digest" ] && [ -z "${commit_time}" ] && [ -z "${lookup_failed}" ]; then
    lookup_commit_time
  fi
  # The IDs name one version already, so name only picks among the image SBOMs a digest or commit finds.
  [ -n "${INPUT_NAME}" ] && [ "${input}" != "sbom-id and sbom-version-id" ] && tag_cmd+=(--name="${INPUT_NAME}")
  tag_cmd+=("${INPUT_VALUE}" --label="${INPUT_LABEL}" --tenant-endpoint="${INPUT_TENANT_ENDPOINT}")
  [ -n "${commit_time}" ] && tag_cmd+=(--commit-time="${commit_time}")
  "${tag_cmd[@]}" >"${stdout_file}" 2>"${stderr_file}"
  status=$?
  cat "${stderr_file}" >&2
  cat "${stdout_file}"
  [ "${status}" -eq 0 ] && break
  errors+=("${input}: $(cli_error "${stderr_file}" "kusari platform sboms tag-deployment" "${status}")")
  # An image object means the image SBOM version was tagged and a later step failed. Another
  # input could tag a second image SBOM version, so stop and report the failure.
  jq -e '.image | type == "object"' "${stdout_file}" >/dev/null 2>&1 && break
done

# Random heredoc delimiter, as in the root action: the JSON holds SBOM names.
delim="KUSARI_$(od -An -tx8 -N16 /dev/urandom | tr -d ' \n')"
{
  echo "result<<${delim}"
  cat "${stdout_file}"
  echo "${delim}"
} >> "${GITHUB_OUTPUT}"

not_tagged="$(jq -r 'select(.source.result? == "not_tagged")
  | "Source SBOM \(.source.sbom_id) (\(.source.name)) was not tagged \(.label)=\(.value): \(.source.message)."' \
  "${stdout_file}")"
if [ -n "${not_tagged}" ]; then
  echo "::warning title=Source SBOM not tagged::$(escape "${not_tagged}")"
  echo "${not_tagged}" >> "${GITHUB_STEP_SUMMARY}"
fi

if [ -n "${lookup_failed}" ] && [ "$(jq -r '.source.version_found_by? // empty' "${stdout_file}")" = "newest_before_commit" ]; then
  echo "::warning title=Commit time not found::$(escape "${lookup_failed}")"
fi

if [ "${status}" -ne 0 ]; then
  tag_failed "$(printf '%s\n' "${errors[@]}")"
fi
echo "Deployment tagged by ${input}."
if [ "${#errors[@]}" -gt 0 ]; then
  fell_back="Deployment tagged by ${input} after these inputs tagged nothing:"$'\n'"$(printf '%s\n' "${errors[@]}")"
  echo "::notice title=Deployment tagged by ${input}::$(escape "${fell_back}")"
  echo "${fell_back}" >> "${GITHUB_STEP_SUMMARY}"
fi
