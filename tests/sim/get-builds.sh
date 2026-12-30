#!/bin/bash
# get-builds.sh ARTIFACT JOB FOLDER
# For CI: puts the fx of this pull request and of main into FOLDER, as pr.gz
# and main.gz. JOB of pr.yml builds both and keeps them as ARTIFACT. Waits for
# the pull request's build, and sets the output `ready` to false when there is
# none, because pr.yml skips a build that the change cannot affect.
set -euo pipefail
artifact=$1 job=$2 folder=$3
api() { gh api "repos/$GITHUB_REPOSITORY/actions/$1" --jq "$2"; }
# The run of pr.yml for one commit, and the ID of its ARTIFACT.
run_of() { api "workflows/pr.yml/runs?head_sha=$1&event=pull_request&per_page=1" '.workflow_runs[0].id // empty'; }
artifact_of() { api "runs/$1/artifacts?name=$artifact&per_page=1" '.artifacts[] | select(.expired | not) | .id'; }
fetch() {
  gh api "repos/$GITHUB_REPOSITORY/actions/artifacts/$2/zip" >"$RUNNER_TEMP/$1.zip"
  mkdir -p "$folder"
  unzip -p "$RUNNER_TEMP/$1.zip" fx | gzip -1 >"$folder/$1.gz"
}
none() {
  echo "::notice title=Simulator::$1"
  echo "ready=false" >>"$GITHUB_OUTPUT"
  exit 0
}
job_result() {
  local page
  for page in 1 2 3 4 5; do
    api "runs/$1/jobs?per_page=100&page=$page" ".jobs[] | select(.name == \"$job\") | .conclusion // empty"
  done | sed -n 1p
}

# main's newest build. Runs on main are often cancelled, so it can be some runs
# back. The event is push, because a fork's branch can be named main too.
main=""
for run in $(api "workflows/pr.yml/runs?branch=main&event=push&per_page=30" '.workflow_runs[].id'); do
  main=$(artifact_of "$run")
  [ -z "$main" ] || break
done
[ -n "$main" ] || none "main has no saved $artifact to compare with"

pr="" late=0
while [ -z "$pr" ]; do
  run=$(run_of "$HEAD_SHA")
  [ -z "$run" ] || pr=$(artifact_of "$run")
  [ -z "$pr" ] || break
  case "$([ -z "$run" ] || job_result "$run")" in
    "") ;;
    success) late=$((late + 1)); [ "$late" -lt 5 ] || none "the $artifact of this pull request is gone" ;;
    *) none "pr.yml made no $artifact for this pull request" ;;
  esac
  sleep 30
done
fetch main "$main"
fetch pr "$pr"
echo "ready=true" >>"$GITHUB_OUTPUT"
