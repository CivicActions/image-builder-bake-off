#!/usr/bin/env bash
# Deploy all persistent bake-off resources into the imagebakeoff namespace.
# Prereqs: kubectl context for the target Autopilot cluster, helm, and .env with RUNNER_KANIKO, RUNNER_BUILDAH,
# RUNNER_BUILDKIT_DL and RUNNER_BUILDX (glrt- tokens of the 4 project runners).
set -euo pipefail
cd "$(dirname "$0")/.."
NS=imagebakeoff
CHART_VERSION=0.95.1

# shellcheck disable=SC1091
source .env
: "${RUNNER_KANIKO:?}" "${RUNNER_BUILDAH:?}" "${RUNNER_BUILDKIT_DL:?}" "${RUNNER_BUILDX:?}"

token_for() {
  case $1 in
    kaniko) printf '%s' "$RUNNER_KANIKO" ;;
    buildah) printf '%s' "$RUNNER_BUILDAH" ;;
    buildkit-dl) printf '%s' "$RUNNER_BUILDKIT_DL" ;;
    buildx) printf '%s' "$RUNNER_BUILDX" ;;
  esac
}

kubectl apply -f cluster/pvcs.yaml -f cluster/buildx-rbac.yaml -f cluster/buildx-builder.yaml

helm repo add gitlab https://charts.gitlab.io >/dev/null 2>&1 || true
helm repo update gitlab >/dev/null

for profile in ${PROFILES:-kaniko buildah buildkit-dl buildx}; do
  # Token goes straight from .env to the Secret; it is never printed.
  kubectl -n "$NS" create secret generic "bakeoff-runner-$profile" \
    --from-literal=runner-token="$(token_for "$profile")" \
    --from-literal=runner-registration-token="" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  helm upgrade --install "bakeoff-$profile" gitlab/gitlab-runner \
    --version "$CHART_VERSION" --namespace "$NS" \
    -f runners/common.yaml -f "runners/$profile.yaml" --wait --timeout 10m
done

kubectl -n "$NS" get pods,pvc,sts
