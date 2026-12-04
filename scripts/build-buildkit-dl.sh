#!/bin/sh
# BuildKit rootless, daemonless in the job pod (buildctl-daemonless.sh). BuildKit state is an
# emptyDir that disappears with the pod, so the GitLab registry cache is the only cache across
# jobs. This isolates the "persistent local cache" effect from the "BuildKit engine" effect,
# compared with buildx-k8s.
TOOL=buildkit-dl
. "$(dirname "$0")/lib.sh"

# Autopilot masks /proc, so BuildKit can't mount a fresh procfs per build step (see
# cluster/probes/results.txt). The runner also sets seccomp/AppArmor to Unconfined.
export BUILDKITD_FLAGS=${BUILDKITD_FLAGS:---oci-worker-no-process-sandbox}
# CI sets HOME=/tmp for the runner helper; BuildKit's state emptyDir is under the image user's home.
export HOME=/home/user
export DOCKER_CONFIG=$WORK/docker

if is_reset; then
  log "reset: nothing to wipe (no persistent local state; registry cache refs are per run)"
  finish_reset
fi

write_auth "$DOCKER_CONFIG/config.json"
prepare_context

set --
if [ "$REMOTE_CACHE" = true ]; then
  set -- --import-cache "type=registry,ref=$CACHE_REF" \
    --export-cache "type=registry,ref=$CACHE_REF,mode=max,image-manifest=true,oci-mediatypes=true"
fi

timed build buildctl-daemonless.sh build \
  --frontend dockerfile.v0 \
  --local context="$CTX" --local dockerfile="$CTX" \
  --opt build-arg:BASE_PREFIX="$BASE_PREFIX" \
  --output "type=image,name=$DEST,push=true,oci-mediatypes=true" \
  --metadata-file "$WORK/meta.json" "$@"

DIGEST=$(grep -o '"containerimage.digest": *"[^"]*"' "$WORK/meta.json" | sed 's/.*"\(sha256:[^"]*\)"/\1/' || true)
collect_cgroup_resources
write_metrics ok
