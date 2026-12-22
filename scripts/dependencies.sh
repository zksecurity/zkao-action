#!/usr/bin/env bash
# Report the dependencies a pull request adds, and optionally fail on them.
#
# Never checks out or runs the pull request's code: zkao reads both commits
# itself. That is what makes this safe to run on pull_request_target.
set -euo pipefail

MARKER='<!-- zkao-dependencies -->'

if ! command -v jq >/dev/null 2>&1; then
  echo "::error::jq is required and was not found on this runner."
  exit 1
fi

fail() {
  echo "::error::$1"
  exit 1
}

zkao() {
  npx --yes "@zksecurity/zkao-cli@${INPUT_CLI_VERSION}" "$@"
}

gh_api() {
  curl -sS --fail \
    -H "Authorization: Bearer ${INPUT_GITHUB_TOKEN}" \
    -H "Accept: application/vnd.github+json" \
    "${@:2}" "${GITHUB_API_URL:-https://api.github.com}$1"
}

case "${INPUT_FAIL_ON}" in
  none|direct|any) ;;
  *) fail "Unknown fail-on '${INPUT_FAIL_ON}'. Use none, direct, or any." ;;
esac
on_unknown="${INPUT_ON_UNKNOWN}"
if [ -z "${on_unknown}" ]; then
  if [ "${INPUT_FAIL_ON}" = none ]; then on_unknown=warn; else on_unknown=fail; fi
fi
case "${on_unknown}" in
  warn|fail) ;;
  *) fail "Unknown on-unknown '${on_unknown}'. Use warn or fail." ;;
esac
case "${GITHUB_EVENT_NAME:-}" in
  pull_request|pull_request_target) ;;
  *) fail "This action checks pull requests. Run it on pull_request_target or pull_request." ;;
esac

pr_number="$(jq -r '.pull_request.number // empty' "${GITHUB_EVENT_PATH}")"
head="$(jq -r '.pull_request.head.sha // empty' "${GITHUB_EVENT_PATH}")"
base="$(jq -r '.pull_request.base.sha // empty' "${GITHUB_EVENT_PATH}")"
branch="$(jq -r '.pull_request.base.ref // empty' "${GITHUB_EVENT_PATH}")"

# One comment, edited in place, so a busy pull request is not buried. A clean
# result does not start a comment, but it does correct an earlier one.
comment() {
  local body="$1" start="$2" page existing="" found
  [ "${INPUT_COMMENT}" = "true" ] || return 0
  for page in 1 2 3 4 5; do
    found="$(gh_api "/repos/${GITHUB_REPOSITORY}/issues/${pr_number}/comments?per_page=100&page=${page}")" || {
      echo "::warning::Could not read the comments on #${pr_number}."
      return 0
    }
    existing="$(printf '%s' "${found}" | jq -r --arg marker "${MARKER}" \
      '[.[] | select(.user.type == "Bot" and (.body | startswith($marker)))][0].id // empty')"
    if [ -n "${existing}" ] || [ "$(printf '%s' "${found}" | jq length)" -lt 100 ]; then
      break
    fi
  done
  if [ -z "${existing}" ] && [ "${start}" != "true" ]; then
    return 0
  fi
  local path="/repos/${GITHUB_REPOSITORY}/issues/${pr_number}/comments" method=POST
  if [ -n "${existing}" ]; then
    path="/repos/${GITHUB_REPOSITORY}/issues/comments/${existing}"
    method=PATCH
  fi
  jq -n --arg body "${MARKER}
${body}" '{body: $body}' | gh_api "${path}" -o /dev/null -X "${method}" --data @- \
    || echo "::warning::Could not comment on #${pr_number}. The job needs permissions: pull-requests: write."
}

output() {
  # The value can hold text from the pull request, so it never shares a line
  # with a key and its delimiter cannot be guessed.
  local delimiter
  delimiter="zkao_$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  printf '%s<<%s\n%s\n%s\n' "$1" "${delimiter}" "$2" "${delimiter}" >>"${GITHUB_OUTPUT}"
}

unknown() {
  output outcome unknown
  comment "$1" true
  printf '%s\n' "$1" >>"${GITHUB_STEP_SUMMARY}"
  if [ "${on_unknown}" = fail ]; then
    fail "zkao could not check this pull request's dependencies."
  fi
  echo "::warning::zkao could not check this pull request's dependencies."
  exit 0
}

repository_id="${INPUT_REPOSITORY}"
errors="$(mktemp)"
trap 'rm -f "${errors}"' EXIT
if [ -z "${repository_id}" ]; then
  repos="$(zkao repos 2>"${errors}")" || {
    cat "${errors}" >&2
    unknown "**zkao** could not be reached, so this pull request's dependencies were not checked."
  }
  repository_id="$(printf '%s' "${repos}" | jq -r --arg name "${GITHUB_REPOSITORY}" '
    (if type == "array" then . else .repositories end)[]
    | select(((.owner + "/" + .name) | ascii_downcase) == ($name | ascii_downcase))
    | .id' | head -n 1)"
  [ -n "${repository_id}" ] || fail "No repository named ${GITHUB_REPOSITORY} in zkao project ${ZKAO_PROJECT_ID}. Add it to the project, or pass the zkao repository id as the repository input."
fi

check="$(zkao dependencies check --repo "${repository_id}" --base "${base}" --head "${head}" \
  --branch "${branch}" --timeout "${INPUT_TIMEOUT}" 2>"${errors}")" || {
  cat "${errors}" >&2
  unknown "**zkao** could not check this pull request's dependencies. The job log has the details."
}

field() { printf '%s' "${check}" | jq -r "$1"; }
body="$(field '.result.comment')"
output url "$(field '.url')"
output new-direct "$(field '.result.newDirect')"
output new-transitive "$(field '.result.newTransitive')"
output new-vendored "$(field '.result.newVendored')"
output dependencies "$(printf '%s' "${check}" | jq -c '.result.dependencies')"
outcome="$(field '.result.outcome')"
if [ "${outcome}" != changed ] && [ "${outcome}" != unchanged ]; then
  unknown "${body}"
fi
# Files that also bring in dependencies changed, or zkao cannot rule it out.
doubt="$(field 'if .result.unwatchedFiles == [] then "" else "yes" end')"
output outcome "${outcome}"
start=true
if [ "${outcome}" = unchanged ] && [ -z "${doubt}" ]; then start=false; fi
comment "${body}" "${start}"
printf '%s\n' "${body}" >>"${GITHUB_STEP_SUMMARY}"
echo "Dependencies: ${outcome}."

direct="$(field '.result.newDirect + .result.newVendored')"
transitive="$(field '.result.newTransitive')"
case "${INPUT_FAIL_ON}" in
  direct) blocked="${direct}" ;;
  any) blocked="$((direct + transitive))" ;;
  *) blocked=0 ;;
esac
if [ "${blocked}" -gt 0 ]; then
  fail "This pull request adds ${blocked} new $([ "${blocked}" = 1 ] && echo dependency || echo dependencies)."
fi
if [ -n "${doubt}" ]; then
  message="This pull request changes files that can bring in dependencies and that zkao did not check. The comment and the job summary have the details."
  if [ "${INPUT_FAIL_ON}" != none ] && [ "${on_unknown}" = fail ]; then
    fail "${message}"
  fi
  echo "::warning::${message}"
fi
