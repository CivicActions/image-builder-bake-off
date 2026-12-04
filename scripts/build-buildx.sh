#!/bin/sh
# docker buildx with the kubernetes driver. The CI job pod is only a thin client. Builds run
# in a persistent rootless BuildKit StatefulSet ("bakeoff0", see cluster/buildx-builder.yaml)
# whose state (the local cache) lives on a 50Gi PVC. The builder is scaled to 0 when idle: the
# reset job (first in each pipeline) scales it up and records that as startup time, and the
# .post job scales it back down. A GitLab registry cache is also exported as a durable fallback.
TOOL=buildx
. "$(dirname "$0")/lib.sh"

NS=${BUILDX_NAMESPACE:-imagebakeoff}
STS=${BUILDX_STATEFULSET:-bakeoff0}
BUILDKIT_IMAGE=${BUILDKIT_IMAGE:-moby/buildkit:v0.35.1-rootless}
KUBECTL_VERSION=${KUBECTL_VERSION:-v1.35.0}
export DOCKER_CONFIG=$WORK/docker
RES_SOURCE=builder-pod

install_kubectl() {
  command -v kubectl >/dev/null && return
  wget -qO /usr/local/bin/kubectl "https://dl.k8s.io/release/$KUBECTL_VERSION/bin/linux/amd64/kubectl"
  chmod +x /usr/local/bin/kubectl
}

scale_up() {
  kubectl -n "$NS" scale statefulset "$STS" --replicas=1
  kubectl -n "$NS" rollout status statefulset "$STS" --timeout=15m
  kubectl -n "$NS" wait --for=condition=Ready "pod/$STS-0" --timeout=10m
}

builder_cpu_usec() {
  kubectl -n "$NS" exec "$STS-0" -c buildkitd -- sed -n 's/^usage_usec //p' /sys/fs/cgroup/cpu.stat
}

# Uses the job pod's ServiceAccount (bakeoff-buildx) through in-cluster config. The builder
# already exists, so buildx only connects. The driver opts mirror the StatefulSet so that, if it
# were ever missing, buildx would recreate an equivalent one.
create_builder() {
  docker buildx rm bakeoff >/dev/null 2>&1 || true
  docker buildx create --name bakeoff --node "$STS" --driver kubernetes --use \
    --driver-opt "namespace=$NS,rootless=true,image=$BUILDKIT_IMAGE,replicas=1,timeout=900s" \
    --driver-opt "persistent-volume-claim.requests.storage=50Gi,nodeselector=cloud.google.com/compute-class=Balanced" \
    --driver-opt "requests.cpu=4,requests.memory=16Gi,limits.cpu=4,limits.memory=16Gi"
  docker buildx inspect --bootstrap bakeoff
}

install_kubectl
write_auth "$DOCKER_CONFIG/config.json"
timed startup scale_up
create_builder

if is_reset; then
  log "reset: pruning all BuildKit cache in the persistent builder"
  docker buildx prune --builder bakeoff --all --force
  docker buildx du --builder bakeoff | tail -1 || true
  finish_reset
fi

prepare_context

set --
if [ "$REMOTE_CACHE" = true ]; then
  set -- --cache-from "type=registry,ref=$CACHE_REF" \
    --cache-to "type=registry,ref=$CACHE_REF,mode=max,image-manifest=true,oci-mediatypes=true"
fi

_bcpu0=$(builder_cpu_usec || true)
timed build docker buildx build --builder bakeoff --progress=plain \
  --provenance=false --sbom=false \
  --build-arg BASE_PREFIX="$BASE_PREFIX" "$@" \
  --output "type=image,name=$DEST,push=true,oci-mediatypes=true" \
  --metadata-file "$WORK/meta.json" \
  -f "$CTX/Dockerfile" "$CTX"
_bcpu1=$(builder_cpu_usec || true)

DIGEST=$(grep -o '"containerimage.digest": *"[^"]*"' "$WORK/meta.json" | sed 's/.*"\(sha256:[^"]*\)"/\1/' || true)
if [ -n "$_bcpu0" ] && [ -n "$_bcpu1" ]; then
  _du=$((_bcpu1 - _bcpu0))
  CPU_SECONDS=$(printf '%d.%02d' $((_du / 1000000)) $(((_du % 1000000) / 10000)))
fi
# memory.peak covers the builder's lifetime (all builds since scale-up), not just this build.
MEM_PEAK_BYTES=$(kubectl -n "$NS" exec "$STS-0" -c buildkitd -- cat /sys/fs/cgroup/memory.peak 2>/dev/null || echo null)
write_metrics ok
