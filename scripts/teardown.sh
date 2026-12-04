#!/usr/bin/env bash
# Remove everything the bake-off created in the imagebakeoff namespace (runners, builder, PVCs,
# RBAC, secrets). The namespace itself and the GitLab project/registry are left alone; delete the
# bake-off registry repositories from the GitLab UI or API if they're no longer needed.
set -euo pipefail
NS=imagebakeoff
for profile in kaniko buildah buildkit-dl buildx; do
  helm uninstall "bakeoff-$profile" --namespace "$NS" 2>/dev/null || true
  kubectl -n "$NS" delete secret "bakeoff-runner-$profile" --ignore-not-found
done
kubectl -n "$NS" delete statefulset bakeoff0 --ignore-not-found
kubectl -n "$NS" delete pvc buildkitd-bakeoff0-0 bakeoff-kaniko-cache bakeoff-buildah-cache --ignore-not-found
kubectl -n "$NS" delete rolebinding,role,serviceaccount bakeoff-buildx --ignore-not-found
kubectl -n "$NS" get all,pvc
