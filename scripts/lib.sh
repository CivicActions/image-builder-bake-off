# shellcheck shell=sh
# Shared helpers for bake-off build jobs. POSIX sh only: these run under busybox (kaniko,
# buildkit, docker:cli) and bash (buildah). Source from the repo root after setting TOOL.
set -eu

: "${TOOL:?TOOL is required}" "${SCENARIO:?SCENARIO is required}"
IMAGE=${IMAGE:-all}
VARIANT=${VARIANT:-default}
RUN_ID=${RUN_ID:-${CI_PIPELINE_ID:-local}}
REP=${REP:-0}
REMOTE_CACHE=${REMOTE_CACHE:-true}
BASE_PREFIX=${BASE_PREFIX:-mirror.gcr.io/library}
REPO_DIR=${CI_PROJECT_DIR:-$(pwd)}
# Kept under the builds volume: kaniko wipes the container root filesystem between stages,
# and the cloned repo may be read-only for non-root build users.
WORK=${CI_BUILDS_DIR:-/tmp}/bakeoff-work
CTX=$WORK/ctx/$IMAGE
METRICS_DIR=$REPO_DIR/metrics
REGISTRY_IMAGE=${CI_REGISTRY_IMAGE:-registry.example.com/group/image-bakeoff}
DEST="$REGISTRY_IMAGE/$IMAGE:$TOOL-$VARIANT-$RUN_ID-$SCENARIO"
# One cache namespace per tool/variant/image/run, so every rep's cold build really is cold.
CACHE_REPO="$REGISTRY_IMAGE/cache/$TOOL-$VARIANT-$IMAGE-$RUN_ID"
CACHE_REF="$REGISTRY_IMAGE/cache/$TOOL-$VARIANT-$IMAGE:$RUN_ID"

STARTUP_SECONDS=null
BUILD_SECONDS=null
CPU_SECONDS=null
MEM_PEAK_BYTES=null
RES_SOURCE=cgroup
DIGEST=
SCRIPT_START_EPOCH=$(date +%s)
_METRICS_WRITTEN=

mkdir -p "$WORK" "$METRICS_DIR"

log() { printf '\n\033[1;34m[bakeoff] %s\033[0m\n' "$*"; }

# The "reset" scenario runs once per rep, before "cold", and wipes the tool's local caches. The small and
# large images share each tool's cache, so per-build wipes would destroy the other image's warm cache.
is_reset() { [ "$SCENARIO" = reset ]; }

finish_reset() {
  collect_cgroup_resources
  write_metrics ok
  exit 0
}

# Centiseconds since boot; /proc/uptime always has two decimals. Pure shell, no awk/bc.
now_cs() {
  read -r _up _ </proc/uptime
  echo "${_up%.*}${_up#*.}" | sed 's/^0*//;s/^$/0/'
}

cs_to_s() { printf '%d.%02d' $(($1 / 100)) $(($1 % 100)); }

cgroup_cpu_usec() {
  if [ -r /sys/fs/cgroup/cpu.stat ]; then
    sed -n 's/^usage_usec //p' /sys/fs/cgroup/cpu.stat
  else
    echo ""
  fi
}

cgroup_mem_peak() {
  if [ -r /sys/fs/cgroup/memory.peak ]; then cat /sys/fs/cgroup/memory.peak; else echo null; fi
}

b64() { printf '%s' "$1" | base64 | tr -d '\n'; }

# Docker-style auth for the GitLab registry (images and registry layer caches).
write_auth() {
  _f=$1
  mkdir -p "$(dirname "$_f")"
  _reg=$(b64 "${CI_REGISTRY_USER:-}:${CI_REGISTRY_PASSWORD:-}")
  printf '{"auths":{"%s":{"auth":"%s"}}}\n' "${CI_REGISTRY:-registry.example.com}" "$_reg" >"$_f"
  chmod 600 "$_f"
}

# Scenario mutations are cumulative and keyed on RUN_ID, so within one rep:
#   warm-codechange differs from warm-nochange only in app source, and
#   warm-depchange differs from warm-codechange only in dependencies.
code_change() {
  case $IMAGE in
    small) printf 'BUILD_MARKER = "%s"\n' "$RUN_ID" >"$CTX/app/version.py" ;;
    large) printf '\n// bakeoff code change %s\n' "$RUN_ID" \
      >>"$CTX/src/main/java/org/springframework/samples/petclinic/PetClinicApplication.java" ;;
  esac
}

dep_change() {
  case $IMAGE in
    small) echo 'humanize==4.11.0' >>"$CTX/requirements.txt" ;;
    large)
      # Only the project's top-level </dependencies> is indented by exactly two spaces.
      sed -i 's#^  </dependencies>$#    <dependency><groupId>org.apache.commons</groupId><artifactId>commons-lang3</artifactId></dependency>\n  </dependencies>#' \
        "$CTX/pom.xml"
      grep -q commons-lang3 "$CTX/pom.xml" || { echo "dep_change failed for large" >&2; exit 1; }
      ;;
  esac
}

prepare_context() {
  rm -rf "$CTX"
  mkdir -p "$CTX"
  cp -R "$REPO_DIR/images/$IMAGE/." "$CTX/"
  case $SCENARIO in
    cold | warm-nochange) ;;
    warm-codechange) code_change ;;
    warm-depchange) code_change; dep_change ;;
    *) echo "unknown SCENARIO=$SCENARIO" >&2; exit 2 ;;
  esac
  log "context ready: $CTX (scenario=$SCENARIO)"
}

# timed build|startup CMD...: runs CMD and adds its duration to BUILD_SECONDS or STARTUP_SECONDS.
# "build" = everything a developer waits for to get an image pushed (incl. base-image warming).
# "startup" = waiting for a persistent builder to be scaled up (buildx only).
_CPU0=
timed() {
  _kind=$1; shift
  [ -n "$_CPU0" ] || _CPU0=$(cgroup_cpu_usec)
  _t0=$(now_cs)
  "$@"
  _d=$(($(now_cs) - _t0))
  if [ "$_kind" = startup ]; then
    _prev=${_STARTUP_CS:-0}; _STARTUP_CS=$((_prev + _d)); STARTUP_SECONDS=$(cs_to_s "$_STARTUP_CS")
  else
    _prev=${_BUILD_CS:-0}; _BUILD_CS=$((_prev + _d)); BUILD_SECONDS=$(cs_to_s "$_BUILD_CS")
  fi
  log "$_kind step took $(cs_to_s "$_d")s: $1"
}

collect_cgroup_resources() {
  _cpu1=$(cgroup_cpu_usec)
  if [ -n "$_CPU0" ] && [ -n "$_cpu1" ]; then
    _du=$((_cpu1 - _CPU0))
    CPU_SECONDS=$(printf '%d.%02d' $((_du / 1000000)) $(((_du % 1000000) / 10000)))
  fi
  MEM_PEAK_BYTES=$(cgroup_mem_peak)
}

json_str() { if [ -n "$1" ]; then printf '"%s"' "$1"; else printf null; fi; }

write_metrics() {
  _status=$1
  _f="$METRICS_DIR/$TOOL-$VARIANT-$IMAGE-$SCENARIO.json"
  cat >"$_f" <<EOF
{"tool": "$TOOL", "variant": "$VARIANT", "image": "$IMAGE", "scenario": "$SCENARIO",
 "rep": "$REP", "run_id": "$RUN_ID", "remote_cache": "$REMOTE_CACHE",
 "pipeline_id": $(json_str "${CI_PIPELINE_ID:-}"), "job_id": $(json_str "${CI_JOB_ID:-}"),
 "job_started_at": $(json_str "${CI_JOB_STARTED_AT:-}"),
 "script_start_epoch": $SCRIPT_START_EPOCH, "script_end_epoch": $(date +%s),
 "startup_seconds": $STARTUP_SECONDS, "build_seconds": $BUILD_SECONDS,
 "cpu_seconds": $CPU_SECONDS, "mem_peak_bytes": $MEM_PEAK_BYTES, "resource_source": "$RES_SOURCE",
 "image_ref": "$DEST", "digest": $(json_str "$DIGEST"), "status": "$_status"}
EOF
  _METRICS_WRITTEN=1
  log "metrics: $(cat "$_f")"
}

_on_exit() {
  _rc=$?
  if [ -z "$_METRICS_WRITTEN" ]; then write_metrics failed || true; fi
  exit $_rc
}
trap _on_exit EXIT
