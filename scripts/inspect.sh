#!/bin/sh
# Records compressed size and layer count of every image pushed in this pipeline, using the
# metrics/*.json artifacts from earlier stages. Runs in alpine with skopeo + jq.
set -eu
apk add --no-cache skopeo jq >/dev/null
OUT=metrics/inspect.jsonl
: >"$OUT"
for f in metrics/*.json; do
  ref=$(jq -r 'select(.status == "ok" and .scenario != "reset") | .image_ref' "$f")
  [ -n "$ref" ] || continue
  raw=$(skopeo inspect --raw --creds "$CI_REGISTRY_USER:$CI_REGISTRY_PASSWORD" "docker://$ref")
  if printf '%s' "$raw" | jq -e '.manifests' >/dev/null; then
    digest=$(printf '%s' "$raw" | jq -r '[.manifests[] | select(.platform.architecture == "amd64")][0].digest')
    raw=$(skopeo inspect --raw --creds "$CI_REGISTRY_USER:$CI_REGISTRY_PASSWORD" "docker://${ref%:*}@$digest")
  fi
  printf '%s' "$raw" | jq -c --arg ref "$ref" \
    '{image_ref: $ref, layers: (.layers | length), compressed_bytes: ([.layers[].size] | add)}' >>"$OUT"
done
cat "$OUT"
