#!/bin/sh
# Buildah, rootless (UID 1000) in the job pod. Native kernel overlay (no fuse-overlayfs,
# since Autopilot has no /dev/fuse) with chroot isolation (OCI isolation can't mount procfs on
# Autopilot). Container storage, and therefore the --layers cache, lives on the runner PVC at
# /bakeoff-cache/storage. Optionally adds a GitLab registry layer cache.
TOOL=buildah
. "$(dirname "$0")/lib.sh"

STORAGE_ROOT=${BUILDAH_STORAGE_ROOT:-/bakeoff-cache/storage}
# CI sets HOME=/tmp for the runner helper; use the image's build user home.
export HOME=/home/build
export BUILDAH_ISOLATION=${BUILDAH_ISOLATION:-chroot}
export CONTAINERS_STORAGE_CONF=$WORK/storage.conf
export REGISTRY_AUTH_FILE=$WORK/auth.json
# The image's /etc/containers/storage.conf enables fuse-overlayfs, so replace it.
cat >"$CONTAINERS_STORAGE_CONF" <<EOF
[storage]
driver = "${BUILDAH_STORAGE_DRIVER:-overlay}"
graphroot = "$STORAGE_ROOT"
runroot = "$WORK/runroot"
[storage.options.overlay]
mountopt = "nodev"
EOF
mkdir -p "$STORAGE_ROOT" "$WORK/runroot"
write_auth "$REGISTRY_AUTH_FILE"
buildah info --format '{{.store.GraphDriverName}} {{.store.GraphRoot}} rootless={{.host.rootless}}' || true

if is_reset; then
  log "reset: removing all local buildah images/containers/cache"
  buildah rm --all >/dev/null 2>&1 || true
  buildah rmi --all --force >/dev/null 2>&1 || true
  buildah prune --all --force >/dev/null 2>&1 || true
  finish_reset
fi

prepare_context

set --
if [ "$REMOTE_CACHE" = true ]; then
  set -- --cache-from="$CACHE_REPO" --cache-to="$CACHE_REPO"
fi

timed build buildah build --layers --jobs=4 --pull=missing \
  --build-arg="BASE_PREFIX=$BASE_PREFIX" "$@" \
  -f "$CTX/Dockerfile" -t "$DEST" "$CTX"
timed build buildah push --retry=2 --digestfile="$WORK/digest" "$DEST"

DIGEST=$(cat "$WORK/digest" 2>/dev/null || true)
collect_cgroup_resources
write_metrics ok
