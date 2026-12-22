#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
test_dir="$(mktemp -d)"
trap 'rm -rf "$test_dir"' EXIT
mkdir "$test_dir/bin"

cat >"$test_dir/bin/npx" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$TEST_RUN/cli.log"
if [ "$3" = repos ]; then
  echo '[{"id":"other","owner":"owner","name":"x"},{"id":"repo-1","owner":"Owner","name":"Repo"}]'
  exit 0
fi
[ "$TEST_CHECK" != error ] || { echo "Error 403 (forbidden): off" >&2; exit 1; }
printf '%s' "$TEST_CHECK"
MOCK
cat >"$test_dir/bin/curl" <<'MOCK'
#!/usr/bin/env bash
case " $* " in
  *" -X "*) printf '%s\n' "$*" >>"$TEST_RUN/writes.log"; cat >>"$TEST_RUN/bodies.jsonl" ;;
  *) printf '%s' "$TEST_COMMENTS" ;;
esac
MOCK
chmod +x "$test_dir/bin/npx" "$test_dir/bin/curl"
echo '{"pull_request":{"number":7,"head":{"sha":"headsha","ref":"topic"},"base":{"sha":"basesha","ref":"main"}}}' >"$test_dir/event.json"

check() { # outcome direct transitive vendored [unwatched]
  jq -nc --argjson unwatched "${5-[]}" --arg outcome "$1" --argjson direct "$2" --argjson transitive "$3" --argjson vendored "$4" '
    {url: "https://zkao.example/d", result: {outcome: $outcome, comment: "text for \($outcome)",
     newDirect: $direct, newTransitive: $transitive, newVendored: $vendored,
     unwatchedFiles: $unwatched, dependencies: [{name: "a\noutcome=unchanged"}]}}'
}
runs=0
run() { # expected-exit fail-on on-unknown check comments
  runs=$((runs + 1))
  TEST_RUN="$test_dir/run-$runs"
  mkdir "$TEST_RUN"
  local code=0
  env PATH="$test_dir/bin:$PATH" TEST_RUN="$TEST_RUN" TEST_CHECK="$4" TEST_COMMENTS="${5:-[]}" \
    INPUT_FAIL_ON="$2" INPUT_ON_UNKNOWN="$3" INPUT_COMMENT=true INPUT_REPOSITORY="" \
    INPUT_TIMEOUT=1 INPUT_GITHUB_TOKEN=fake INPUT_CLI_VERSION=test ZKAO_PROJECT_ID=project \
    GITHUB_EVENT_NAME="${TEST_EVENT:-pull_request_target}" GITHUB_EVENT_PATH="$test_dir/event.json" \
    GITHUB_REPOSITORY=owner/repo GITHUB_OUTPUT="$TEST_RUN/output" GITHUB_STEP_SUMMARY="$TEST_RUN/summary" \
    bash "$script_dir/dependencies.sh" >"$TEST_RUN/stdout" 2>&1 || code=$?
  if [ "$code" != "$1" ]; then
    echo "FAIL run $runs ($2 '$3'): exit $code, expected $1"
    cat "$TEST_RUN/stdout"
    exit 1
  fi
}

run 0 none "" "$(check changed 2 5 0)"
grep -q -- '--repo repo-1 --base basesha --head headsha --branch main' "$TEST_RUN/cli.log"
grep -q -- '-X POST' "$TEST_RUN/writes.log"
jq -e '.body | startswith("<!-- zkao-dependencies -->") and contains("text for changed")' "$TEST_RUN/bodies.jsonl" >/dev/null
# A name holding a newline cannot set another output.
if grep -qx 'outcome=unchanged' "$TEST_RUN/output"; then
  echo "FAIL a dependency name set an output"
  exit 1
fi
run 1 direct "" "$(check changed 1 0 0)"
run 1 direct "" "$(check changed 0 0 1)"
run 0 direct "" "$(check changed 0 9 0)"
run 1 any "" "$(check changed 0 9 0)"
run 0 any "" "$(check unchanged 0 0 0)"
[ ! -e "$TEST_RUN/writes.log" ]
echo "PASS what fails the job"

# A broken answer is never a pass for a project that blocks new dependencies.
run 0 none "" "$(check unknown 0 0 0)"
grep -q '^::warning::' "$TEST_RUN/stdout"
run 1 direct "" "$(check unknown 0 0 0)"
run 1 any "" error
run 0 direct warn error
run 1 none fail error
run 1 direct "" '{"result":{}}'
echo "PASS unknown answers"

# Neither is one that skipped a file, or could not list them all.
for skipped in '["Dockerfile"]' null; do
  run 1 direct "" "$(check unchanged 0 0 0 "$skipped")"
  grep -q -- '-X POST' "$TEST_RUN/writes.log"
  run 0 direct warn "$(check unchanged 0 0 0 "$skipped")"
  run 0 none "" "$(check changed 1 0 0 "$skipped")"
  grep -q '^::warning::' "$TEST_RUN/stdout"
done
echo "PASS files zkao did not check"

mine='[{"id":1,"user":{"type":"User"},"body":"<!-- zkao-dependencies --> fake"},{"id":2,"user":{"type":"Bot"},"body":"<!-- zkao-dependencies -->\nold"}]'
run 0 none "" "$(check unchanged 0 0 0)" "$mine"
grep -q -- '-X PATCH' "$TEST_RUN/writes.log"
grep -q 'comments/2' "$TEST_RUN/writes.log"
echo "PASS one comment, edited in place"

TEST_EVENT=push run 1 none "" "$(check changed 1 0 0)"
run 1 everything "" "$(check changed 1 0 0)"
echo "PASS refuses what it cannot do"
