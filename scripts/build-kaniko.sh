#!/bin/sh
# Kaniko (osscontainertools fork). Runs as UID 0 in the job pod (not privileged).
# Local caches on the runner PVC at /bakeoff-cache:
#   /bakeoff-cache/base    base images, populated by the bundled warmer
#   /bakeoff-cache/layers  OCI-layout layer cache (--cache-from/--cache-to oci:)
# plus an optional GitLab registry layer cache as a shared, durable fallback.
TOOL=kaniko
. "$(dirname "$0")/lib.sh"

# The preview profile: performance flags (parallel gunzip/hash, deferred cache push, ...)
# that become the default in kaniko v1.30.
set -a
. "$(dirname "$0")/kaniko-preview.env"
set +a

CACHE_ROOT=${KANIKO_CACHE_ROOT:-/bakeoff-cache}
# oci: caches are written as one OCI layout per cache key, as siblings named "<path>:<key>",
# so keep them under a dedicated directory: $LAYER_DIR/cache:<key>.
LAYER_DIR=$CACHE_ROOT/layers
if is_reset; then
  log "reset: wiping local kaniko caches"
  rm -rf "$CACHE_ROOT/base" "$CACHE_ROOT"/layers*
  finish_reset
fi
mkdir -p "$CACHE_ROOT/base" "$LAYER_DIR"

write_auth /kaniko/.docker/config.json
prepare_context

set -- --cache-from="oci:$LAYER_DIR/cache" --cache-to="oci:$LAYER_DIR/cache"
if [ "$REMOTE_CACHE" = true ]; then
  set -- "$@" --cache-from="$CACHE_REPO" --cache-to="$CACHE_REPO"
fi

timed build /kaniko/warmer --cache-dir="$CACHE_ROOT/base" \
  --dockerfile="$CTX/Dockerfile" --build-arg="BASE_PREFIX=$BASE_PREFIX"

timed build /kaniko/executor \
  --context="dir://$CTX" --dockerfile="$CTX/Dockerfile" \
  --destination="$DEST" --build-arg="BASE_PREFIX=$BASE_PREFIX" \
  --cache=true --cache-dir="$CACHE_ROOT/base" --cache-run-layers --cache-copy-layers "$@" \
  --snapshot-mode=redo --push-retry=2 --digest-file="$WORK/digest"

DIGEST=$(cat "$WORK/digest" 2>/dev/null || true)
collect_cgroup_resources
write_metrics ok
