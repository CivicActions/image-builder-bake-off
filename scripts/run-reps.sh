#!/usr/bin/env bash
# Run N bake-off repetitions back to back (they share runners and local caches, so never in
# parallel). Each repetition is one API-triggered pipeline on main.
# Usage: scripts/run-reps.sh [first_rep] [last_rep]    (default 1..3)
# Env: TOOLS (comma list, default all), VARIANT + REMOTE_CACHE (e.g. VARIANT=localonly
# REMOTE_CACHE=false), GITLAB_HOST, PROJECT
set -euo pipefail
FIRST=${1:-1}
LAST=${2:-3}
HOST=${GITLAB_HOST:-gitlab.example.com}
PROJECT=${PROJECT:-group%2Fimage-bakeoff}
TOOLS=${TOOLS:-kaniko,buildah,buildkit-dl,buildx}
VARIANT=${VARIANT:-default}
REMOTE_CACHE=${REMOTE_CACHE:-true}
api() { glab api --hostname "$HOST" "$@"; }

for rep in $(seq "$FIRST" "$LAST"); do
  vars="[{\"key\":\"REP\",\"value\":\"$rep\"},{\"key\":\"TOOLS\",\"value\":\"$TOOLS\"}"
  vars="$vars,{\"key\":\"VARIANT\",\"value\":\"$VARIANT\"},{\"key\":\"REMOTE_CACHE\",\"value\":\"$REMOTE_CACHE\"}]"
  id=$(api -X POST "projects/$PROJECT/pipeline" -f ref=main -F "variables=$vars" |
    python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')
  echo "rep $rep: pipeline $id  https://$HOST/$(echo "$PROJECT" | sed "s/%2F/\//g")/-/pipelines/$id"
  while :; do
    sleep 60
    status=$(api "projects/$PROJECT/pipelines/$id" | python3 -c 'import json,sys; print(json.load(sys.stdin)["status"])')
    case $status in
      success | failed | canceled | skipped) echo "rep $rep: pipeline $id $status"; break ;;
    esac
  done
done
