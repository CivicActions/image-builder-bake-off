# Image builder bake-off on GKE Autopilot

This repo compares four ways to build container images from GitLab CI on a GKE Autopilot
cluster. Every build pushes to the GitLab project's container registry. All cluster resources live
in a single namespace (`imagebakeoff`).

**Test environment:**
- A regional, private GKE Autopilot cluster: GKE 1.35, Stable release channel, us-central1.
- A self-managed GitLab instance (19.6). Jobs ran on temporary project runners (the
  `gitlab-runner` Helm chart) installed in the bake-off namespace.

The report below is written for people deciding which builder to offer as the standard
for service pipelines. The detailed numbers are in [results/summary.md](results/summary.md) and
[results/results.csv](results/results.csv).

## Contents

- [Summary](#summary)
- [What was tested](#what-was-tested)
- [1. Performance](#1-performance)
- [2. Security](#2-security)
- [3. Autopilot configuration needed, and how long it will keep working](#3-autopilot-configuration-needed-and-how-long-it-will-keep-working)
- [4. Using each builder from a service's `.gitlab-ci.yml`](#4-using-each-builder-from-a-services-gitlab-ciyml)
- [5. Dockerfile feature support](#5-dockerfile-feature-support)
- [6. Other considerations](#6-other-considerations)
- [Recommendations](#recommendations)
- [Caveats](#caveats)
- [Running the bake-off](#running-the-bake-off)

## Summary

| | buildx (k8s driver) | BuildKit daemonless | Kaniko | Buildah |
|---|---|---|---|---|
| Speed: cold build | same as others | same as others | same as others | slowest with a registry cache, fastest without one |
| Speed: rebuild after a code change | **fastest** (9s / 30s) | 26s / 47s | 22s / 47s | 72s / 138s (26s / 38s with only its local cache) |
| Security changes needed on Autopilot | 3 on the builder (seccomp, AppArmor, process sandbox off) | 3, on every build pod | **none** | 2, on every build pod |
| Isolation between the Dockerfile and the builder | weak (shares a process space with the daemon) | weak (same) | **none** (same container) | partial (chroot) |
| Shared long-running component | yes (a builder per trust domain) | no | no | no |
| Platform effort | highest | low | **lowest** | medium |
| Dockerfile features | **most complete** | most complete | good (no `--mount=type=ssh`) | good |
| Verdict | best for speed | good all-rounder | **simplest, safest on Autopilot** | not recommended |

Times are small / large image. In short:

- **Kaniko** is the default to adopt if you want something simple that fits Autopilot as it is.
- **buildx** gives the fastest feedback, but costs more to run and needs more care to keep secure.
- **BuildKit daemonless** sits between the two.
- **Buildah** has no advantage here worth its costs.

The best gain for any choice is reducing CI job start-up time, which on warm builds is often larger
than the build itself.

A common GitLab setup is Docker-in-Docker on runners that run **privileged** pods. Every option
tested here is a large security improvement on that, because none of them needs privileged mode,
host access or extra Linux capabilities.

## What was tested

| Tool | Version | Where the build runs | Local cache |
|---|---|---|---|
| **Kaniko** ([osscontainertools fork](https://github.com/osscontainertools/kaniko)) | v1.29.2 | in the CI job pod | PVC: base images and an OCI layer cache |
| **Buildah** ([podman-container-tools/buildah](https://github.com/podman-container-tools/buildah)), rootless | v1.46.1 | in the CI job pod | PVC: container storage (`--layers`) |
| **BuildKit daemonless** (`buildctl-daemonless.sh`), rootless | v0.35.1 | in the CI job pod | none; the job pod's state is thrown away |
| **buildx** with the [kubernetes driver](https://docs.docker.com/build/builders/drivers/kubernetes/), rootless BuildKit | buildx v0.39 / BuildKit v0.35.1 | a long-running builder pod (StatefulSet); the CI job only sends it the build | PVC: BuildKit state |

**Registry cache.** Every tool also read and wrote a layer cache in the GitLab registry. A
second Buildah run without the registry cache (`localonly`) is included, because the registry
cache turned out to slow Buildah down a lot.

**Tools left out:**
- Docker-in-Docker, Sysbox and img: need privileged mode, or aren't maintained.
- Podman: the same engine as Buildah.
- Jib and Cloud Build: out of scope.

**Base images** were pulled through `mirror.gcr.io`, Google's public Docker Hub mirror, because the GitLab
Dependency Proxy wasn't enabled for the test group.

**Test images:**
- **small**: a Python 3.12 API, about 8 Dockerfile instructions. It installs OS build packages and
  compiles Python wheels.
- **large**: [spring-petclinic](images/large/UPSTREAM.md), a two-stage Maven build of about 15
  instructions with a JRE runtime image.

**Scenarios.** Each repetition ran these scenarios in order, for both images and all tools:

| Scenario | What changes | What it represents |
|---|---|---|
| cold | local cache wiped, new registry cache name | first build of a new project, or after a cache loss |
| no change | nothing | re-running a pipeline |
| code change | one application source file | the common developer push |
| dependency change | `requirements.txt` / `pom.xml` | a dependency bump, which invalidates the expensive install layers |

**Repetitions.** 3 for the four main tools and 3 for Buildah `localonly`, one pipeline each.

**Resources.** Each builder got 4 vCPU and 16 GiB on the Autopilot Balanced compute class.

## 1. Performance

### Build time

This is the median time from the start of the build to the image being pushed, in seconds,
measured inside the job.

| Tool | small: cold | small: no change | small: code change | small: dep change | large: cold | large: no change | large: code change | large: dep change |
|---|---|---|---|---|---|---|---|---|
| **buildx** | 76 | **4** | **9** | **55** | 87 | **5** | **30** | 79 |
| **BuildKit daemonless** | 76 | 7 | 26 | 68 | 87 | 8 | 47 | 92 |
| **Kaniko** | 75 | 17 | 22 | 62 | 96 | 10 | 47 | 85 |
| **Buildah** (local + registry cache) | 121 | 62 | 72 | 111 | 181 | 102 | 138 | 179 |
| Buildah (local cache only) | **72** | 20 | 26 | 58 | **76** | 18 | 38 | **75** |

What this shows:

- **Cold builds are about the same for every tool** (72–96s), except Buildah with a registry cache.
  When nothing is cached, the time goes into downloading packages and compiling, which no builder
  can speed up.
- **The tools differ most on rebuilds after a code change.**
  - buildx keeps its cache on a disk next to the build engine. It only rebuilds the changed step
    and doesn't download the layers it builds on.
  - BuildKit daemonless and Kaniko must first download the cached layers from the registry.
  - The result: buildx is about 2.5× faster on the small image (9s vs 22–26s) and about 1.5× faster
    on the large one (30s vs 47s).
- **Persistent local cache vs registry cache.** BuildKit daemonless runs the same engine as buildx
  but has no persistent disk, so comparing the two shows the value of the persistent cache. It is
  worth little when nothing changed (7s vs 4s) and a lot when something did (26s vs 9s).
- **Dependency changes are dominated by the install step itself** (pip / Maven), so every tool
  lands within about 15% of the others.
- **Buildah's registry cache is a net loss.** Buildah re-uploads each cached layer to the registry
  on every build, even when nothing changed, which adds about 5 seconds per Dockerfile instruction.
  With only its local disk cache, Buildah has the fastest cold builds, but it is still 2–4× slower
  than buildx on rebuilds.

### What a developer actually waits for

The GitLab job takes longer than the build. It also waits for a pod and possibly a new node, pulls
the job image, clones the repo and uploads artifacts.

| Tool | Median job overhead (job time minus build time) | 90th percentile | Median total job time, warm scenarios |
|---|---|---|---|
| buildx | 47s | 165s | 123s |
| BuildKit daemonless | 40s | 103s | 96s |
| Kaniko | 51s | 114s | 107s |
| Buildah (local + registry) | 72s | 124s | 195s |
| Buildah (local only) | 52s | 76s | 96s |

- **For warm builds, job start-up is usually longer than the build.** When Autopilot has to add a
  node for the job pod, start-up takes 2–4 minutes. That swamps the differences between builders.
  - The large buildx overhead tail comes from three things: the job installs kubectl, it connects to
    the builder, and the builder sometimes needed a new node itself.
  - All three are avoidable in a production setup (see [Recommendations](#recommendations)).
- **buildx builder start-up.** When scaled to zero, the builder took 13s to start on an existing node
  and 123s when Autopilot had to provision one. A production builder should stay running.

### Resource use (cold build) and output images

| Tool | CPU-seconds small / large | Peak memory incl. file cache, small / large | Layers small / large | Compressed size small / large |
|---|---|---|---|---|
| buildx | 67 / 121 | 1.1 / 3.3 GB | 10 / 12 | 211 / 163 MB |
| BuildKit daemonless | 62 / 107 | 1.1 / 2.4 GB | 10 / 12 | 211 / 163 MB |
| Kaniko | 64 / 122 | 2.4 / **4.8 GB** | 14 / 16 | **245** / 165 MB |
| Buildah | 66 / 142 | 1.8 / 2.4 GB | 9 / 11 | 220 / 169 MB |

- CPU use is similar across tools, so cost is driven by how long pods run and by always-on
  components, not by efficiency.
- Kaniko needs the most memory, because it unpacks the whole image into its own container.
- Kaniko's small image came out about 15% larger with more layers: it adds layers for steps such
  as `WORKDIR`.
- BuildKit's images were the smallest.
- Peak memory for buildx covers the builder's whole life, not just one build.

**Most of that peak memory is file cache, not memory the build actually needs.** The peak figures
above come from the cgroup's `memory.peak`, which counts the kernel's file cache. The kernel
reclaims that cache when memory runs short, so it doesn't drive sizing. Cloud Monitoring separates
the two:
- **Working set**: memory that can't be reclaimed (`kubernetes.io/container/memory/used_bytes`,
  `memory_type=non-evictable`). This is what sizing should be based on.
- **File cache**: `memory_type=evictable`.

Cold builds, median of 3 (largest sample in brackets):

| Tool | Working set small / large | File cache small / large |
|---|---|---|
| buildx (builder pod during the job) | 0.34 (0.84) / 0.93 (1.03) GB | 0.84 / 1.94 GB |
| BuildKit daemonless | 0.41 / 0.55 (0.60) GB | 0.66 / 1.93 GB |
| Kaniko | 0.97 (1.10) / 2.89 (3.10) GB | 0.84 / 1.39 GB |
| Buildah | 0.46 (0.52) / 0.65 (0.67) GB | 0.92 / 1.71 GB |
| Buildah (local cache only) | 0.26 (0.30) / 0.66 (0.69) GB | 1.14 / 1.46 GB |

**How exact these are.** Monitoring samples once a minute, so a 2–3 minute build gets only 2–4
samples, and short spikes can be missed. Treat the working-set figures as lower bounds. For
example, one Kaniko large build sampled 0.87 GB while the other two caught a spike of about 3 GB.

**What this means:**
- Every tool used well under 16 GiB. Only Kaniko's large build came close to 4 GB of real use,
  because it holds unpacked layers in memory.
- The 4 vCPU / 16 GiB used here is generous. 4 vCPU / 8 GiB should be ample for these images.
  Autopilot bills on requests, so this cuts cost, and it is within Autopilot's 1–6.5 GiB per vCPU
  range.
- Exact peaks would need a per-second sampler of the cgroup's `memory.stat` inside the job. That
  wasn't part of this run.

### Consistency

- In any one cell, the widest spread across the 3 repetitions was 67% (Kaniko large no-change:
  6–10s). Most cells were within about 10%.
- Builders on the Balanced compute class can land on different CPU generations, which adds some
  noise.
- One Kaniko job failed on a transient image pull of the runner helper. It was an infrastructure
  failure, not a Kaniko one, and the pipeline now retries those.

## 2. Security

### The starting point: what Autopilot already enforces

GKE Autopilot is locked down compared with a normal Kubernetes cluster. According to the
[Autopilot security docs](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/autopilot-security):

- **No privileged containers, host namespaces or writable host paths, and no SSH to nodes.** The
  privileged restriction is what rules out Docker-in-Docker.
- **A limited set of Linux capabilities**, with `NET_RAW` and `NET_ADMIN` dropped.
- **A default seccomp profile (`RuntimeDefault`) on every pod.** It blocks risky kernel calls. Pods
  are allowed to set it to `Unconfined`.
- **The AppArmor `docker-default` profile** on Container-Optimized OS nodes.
- **`/proc` is always masked.** Pods asking for an unmasked `/proc` are rejected from GKE 1.33.
- **Workload Identity**, so pods can't read the node's cloud credentials.

Google states that **the node VM is the security boundary**. Pods on the same node share one
kernel, so a container escape exposes every pod on that node, including other CI jobs and anything
else scheduled there. For high-risk or untrusted workloads, Google recommends GKE Sandbox (gVisor).

So the security question is: **how much does each builder have to loosen these defaults, and what
could a malicious or compromised Dockerfile do as a result?**

The Kubernetes [Pod Security Standards](https://kubernetes.io/docs/concepts/security/pod-security-standards/)
give a common yardstick. Setting seccomp or AppArmor to `Unconfined` fails even the lowest level
of those standards ("Baseline"). Expect the cluster's Security Posture workload audit to flag those
pods.

### Breakdown by security area

| Area | Kaniko | Buildah (rootless) | BuildKit daemonless (rootless) | buildx (rootless builder) |
|---|---|---|---|---|
| **User the build runs as** | root (UID 0), but unprivileged and with Autopilot's default restrictions | UID 1000; root only inside a user namespace | UID 1000; root only inside a user namespace | builder: UID 1000; CI client: default |
| **Kernel filtering (seccomp)** | Autopilot default | **off** (`Unconfined`) | **off** | **off** on the builder |
| **AppArmor** | Autopilot default | **off** (`Unconfined`) | **off** | **off** on the builder |
| **Meets Pod Security Standards "Baseline"** | yes | no | no | client yes, builder no |
| **Isolation between a `RUN` step and the builder itself** | **none.** `RUN` commands execute in the builder's own container and filesystem | partial: chroot plus its own mount namespace, but shares processes, network and IPC with the job container | partial: own filesystem and namespaces, but no process sandbox, so a `RUN` step can signal or trace the daemon's processes | as daemonless, but the "daemon" is shared by everyone using that builder |
| **Can a Dockerfile read the registry credentials?** | yes: they're in the same filesystem (`/kaniko/.docker`) | not directly (outside the chroot), but not a hard boundary | possibly, by tracing the client/daemon processes | possibly, and for **other** users' in-flight builds too |
| **Does tampering survive the job?** | only through the cache PVC/registry cache | only through the cache PVC/registry cache | no (registry cache only) | **yes**: a compromised daemon or poisoned cache persists until it's rebuilt |
| **Kubernetes API access needed by the CI job** | none | none | none | `pods/exec` on the builder; anyone who can run a job on that runner can open a shell in the builder |
| **Recent security advisories** | High: layer digests not verified, fixed in 1.29.2 (Nov 2026) | High: Containerfile build breakouts in 2024 and 2025; moderate breakout via fetched git/tar in Jun 2026 | High: cache poisoning and malicious frontend file escape in 2026, all fixed by 0.35.1 | same as BuildKit |

### Plain-language explanation of each area

**Running as root (Kaniko).** Kaniko runs as UID 0 inside its container. On Autopilot that root
user is still boxed in: it isn't privileged, it has a limited set of capabilities, and it keeps the
default seccomp and AppArmor profiles.

The real weakness is different. Kaniko runs the Dockerfile's `RUN` commands inside its own
container, with no separation, so a Dockerfile can:
- read the registry token used to push;
- change the Kaniko program while it's running;
- write into the shared cache.

The Kaniko README says this plainly: Kaniko "does not make it safe to run untrusted builds". In
practice this limits the damage to that one job and to whatever the cache and token can reach:
- The GitLab job token only works for the life of the job.
- The kernel defenses are untouched, so a breakout needs an unpatched kernel bug that is reachable
  under the default profile.

**Turning off seccomp and AppArmor (Buildah, BuildKit, buildx builder).** Rootless builders create
a user namespace to act as root inside it, and then mount filesystems. Autopilot's default seccomp
profile blocks creating user namespaces, and its default AppArmor profile blocks the mounts
(confirmed by our probes in [cluster/probes/results.txt](cluster/probes/results.txt) and by the
[BuildKit rootless docs](https://github.com/moby/buildkit/blob/master/docs/rootless.md)). So both
profiles have to be switched off for the build container.

The builder still has no privileges on the node. But code inside the build can now reach kernel
features that are a common source of container-escape bugs:
- user namespaces;
- the `mount` and `unshare` system calls;
- overlayfs and nftables code in the kernel.

GKE has published security bulletins for this class of bug, for example CVE-2022-0492, which is
exploitable through unprivileged user namespaces. Keeping nodes patched (Autopilot does this
automatically) is the main mitigation.

**Process sandbox off (BuildKit, buildx).** Because Autopilot masks `/proc` and rejects
`procMount: Unmasked`, BuildKit can't give each `RUN` step its own process space, so it runs with
`--oci-worker-no-process-sandbox`. BuildKit's documentation describes this mode as "discouraged":
- `RUN` steps can kill, and potentially trace, any process in the daemon's container;
- the daemon can't clean up processes that a step leaves behind.

BuildKit's own Kubernetes examples use the same mode, because Kubernetes offers no alternative.

- **BuildKit daemonless:** the daemon serves only the one job, so the risk is limited to that job.
- **buildx:** the daemon is shared, so a malicious build could interfere with, or read data from,
  other builds running at the same time.

**Shared state and cache poisoning.** Any cache that more than one pipeline can write to is a trust
boundary. If one pipeline can write a malicious layer under the right cache key, another pipeline
will reuse it. BuildKit fixed two such cache-poisoning bugs in 2026. This applies to:
- the buildx builder's disk;
- the Kaniko and Buildah cache PVCs;
- every tool's registry cache.

Mitigation: one cache per trust domain. For example, one per group, with protected branches never
sharing a cache with merge request pipelines from forks.

**Kubernetes permissions (buildx).** The buildx client drives the builder through the Kubernetes
API, so the CI job's service account needs `pods/exec` on the builder pod. Anyone who can run a job
on that runner can therefore open a shell in the builder, read every cached layer, and plant files
that future builds will pick up. The runner and the builder have to be treated as one trust domain.
None of the other tools give CI jobs any Kubernetes API access.

**User namespaces (`hostUsers: false`).** These would map the builder's root user to an
unprivileged user on the node, which would reduce the impact of a breakout for every tool. Today on
the test cluster (GKE 1.35), Autopilot accepts such pods, but no container can start. Kubernetes makes the
feature generally available in 1.36. GKE 1.36 has been available in the Stable channel since
2026-10-27, and automatic upgrades are expected around February 2027. GKE hasn't documented
support, so the [probes](cluster/probes/) should be re-run after the upgrade.

**Stronger option for untrusted builds: GKE Sandbox (gVisor).** It is enabled by default on
Autopilot and runs the pod against a user-space kernel. The Kaniko README documents running under
gVisor. We didn't test it here; it would be worth a probe if you ever need to build untrusted
Dockerfiles, for example from forks.

### Security ranking for Autopilot

1. **Kaniko.** It needs no changes to Autopilot's defaults, has no Kubernetes API access and no
   long-running component. Its weakness, no separation between the build and the builder, is
   contained to one short-lived job.
2. **BuildKit daemonless.** It needs seccomp and AppArmor off, but everything is thrown away
   after each job.
3. **Buildah.** It needs the same relaxation as BuildKit, plus a persistent PVC cache, and it has
   had more build-breakout advisories recently.
4. **buildx.** It needs the same relaxation as BuildKit, on a long-running daemon shared between
   builds, plus `pods/exec` access for CI jobs. This is acceptable when each trust domain gets its
   own builder, and risky as a single cluster-wide service.

## 3. Autopilot configuration needed, and how long it will keep working

### Configuration every builder needed (runner level)

These apply to any build job on Autopilot, not to a particular tool:

| Setting | Why |
|---|---|
| Ephemeral storage: 8 GiB build + 1 GiB helper | Autopilot caps a pod at 10 GiB of local scratch disk in total. Larger builds need a PVC or generic ephemeral volume. |
| `terminationGracePeriodSeconds: 600` on the runner | Autopilot's maximum; it silently lowers the GitLab chart's default of 3600. |
| `HOME: /tmp` for jobs running as UID 1000 | The runner helper image has no home directory for UID 1000, so `git` fails. |
| `cluster-autoscaler.kubernetes.io/safe-to-evict: "false"` | Stops Autopilot evicting a running build to consolidate nodes. |
| Base images from `mirror.gcr.io` (or the Dependency Proxy) | Avoids Docker Hub rate limits from the cluster's shared outbound IP. Not Autopilot-specific. |

### Tool-specific changes

| Tool | Changes | Count | Who has to care |
|---|---|---|---|
| **Kaniko** | none. Optional: cache PVC | **0** | platform team only (runner) |
| **Buildah** | run as UID 1000 + fsGroup; seccomp `Unconfined`; AppArmor `Unconfined` (needs the runner's advanced pod-spec patching feature flag); `--isolation=chroot`; a replacement `storage.conf` (the image defaults to fuse-overlayfs, and Autopilot has no `/dev/fuse`); `HOME` reset in the script; cache PVC | **6–7** | platform team, plus small script details in each job |
| **BuildKit daemonless** | run as UID 1000; seccomp `Unconfined`; AppArmor `Unconfined` (pod-spec patch); `--oci-worker-no-process-sandbox`; an explicit emptyDir for BuildKit state (the image's own volume is mounted `nosuid,nodev` on Container-Optimized OS); `HOME` reset in the script | **6** | platform team, plus one environment variable and `HOME` in each job |
| **buildx** | builder: the same three security settings as BuildKit; a pre-created StatefulSet for the pd-ssd storage class and `fsGroup` (the driver can't set them); a ServiceAccount + Role with `pods/exec`; a strategy for scaling/keeping it warm. Client: none | **6** + an always-on component | platform team only; the job just runs `docker buildx` |

**How hard each tool was to get working.** Kaniko worked with its first probe. Buildah and BuildKit
each needed several probe rounds to find the right combination. Each failure surfaced as a
generic "permission denied" from seccomp, then from AppArmor, then from `/proc`. The full matrix is
in [cluster/probes/results.txt](cluster/probes/results.txt).

### Long-term support outlook

| Setting this depends on | Status | Risk |
|---|---|---|
| seccomp `Unconfined` | [Explicitly documented](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/autopilot-security) as an allowed override on Autopilot | **Low** |
| AppArmor `Unconfined` | Works today. The Autopilot security page only describes the default profile, though, and doesn't explicitly promise the override. GKE has changed AppArmor admission before (a 1.30 issue where partner workloads setting AppArmor profiles were rejected). | **Medium.** The one setting most likely to break Buildah, BuildKit and buildx without warning. |
| `/proc` masked, `procMount: Unmasked` rejected | Already tightened in GKE 1.33 (it used to be silently overridden) | **Low** for the current setup, which already works with it. It shows the direction of travel: tighter, not looser. |
| BuildKit `--oci-worker-no-process-sandbox` | Documented and used in BuildKit's own Kubernetes examples for years; "discouraged" but not deprecated | **Low** |
| Buildah `--isolation=chroot` | A long-standing, documented isolation mode | **Low** |
| User namespaces (`hostUsers: false`) | Not usable on GKE 1.35. Kubernetes GA in 1.36; Stable-channel clusters auto-upgrade around Feb 2027. GKE support isn't documented. | An **opportunity**, not a risk. If it works, it would harden every option, but wouldn't remove the need for `Unconfined`. |
| Kaniko's design (no relaxation at all) | Unaffected by any of the above | **Lowest platform risk.** The risk is in the project instead (below). |

**Project health (as of Dec 2026):**

- **Kaniko.**
  - Google archived the original project in June 2025.
  - The [osscontainertools fork](https://github.com/osscontainertools/kaniko) is active, with a
    release about every 2 weeks (v1.28.0 Jun → v1.29.2 Nov 2026). It ships signed images,
    publishes security advisories, and provides GitLab CI components.
  - It has effectively one lead maintainer, which is the main long-term risk.
  - Chainguard maintains a second, source-only fork as a fallback.
- **BuildKit / buildx.** Maintained by Docker under the Moby project, with releases every few weeks
  (BuildKit v0.35.1 and buildx v0.39.1, both Nov 2026). The kubernetes driver ships with buildx.
  This is the lowest project risk.
- **Buildah.** Red Hat-backed and now in the `podman-container-tools` organization. It releases
  monthly and patches older branches. Low project risk.

## 4. Using each builder from a service's `.gitlab-ci.yml`

The examples below assume the platform team has already installed:
- a runner for that tool, with its security settings, tag and cache;
- for buildx, the builder itself.

Each example builds `./Dockerfile` and pushes `$CI_REGISTRY_IMAGE:$CI_COMMIT_SHORT_SHA` with a
registry cache.

In practice, the platform team would put each of these in a shared CI template (`include:`), so a
service only writes something like:

```yaml
include:
  - project: platform/ci-templates
    file: build-image.yml
```

With templates, **simplicity for service teams is about equal for all four tools**. The
differences below are mostly how much the template has to hide, and how easy it is to debug when
it fails.

### Kaniko: one command, nothing to set up

```yaml
build-image:
  tags: [kaniko]
  image:
    name: ghcr.io/osscontainertools/kaniko:v1.29.2-debug
    entrypoint: [""]
  script:
    - echo "{\"auths\":{\"$CI_REGISTRY\":{\"auth\":\"$(printf '%s:%s' "$CI_REGISTRY_USER" "$CI_REGISTRY_PASSWORD" | base64 | tr -d '\n')\"}}}" > /kaniko/.docker/config.json
    - /kaniko/executor
        --context "$CI_PROJECT_DIR"
        --dockerfile "$CI_PROJECT_DIR/Dockerfile"
        --destination "$CI_REGISTRY_IMAGE:$CI_COMMIT_SHORT_SHA"
        --cache=true --cache-repo "$CI_REGISTRY_IMAGE/cache"
```

The fork also publishes [GitLab CI components](https://gitlab.com/explore/catalog/osscontainertools/components/kaniko)
that reduce this to an `include:` line, with no credentials to write. They're hosted on gitlab.com,
so a self-managed GitLab instance would need to mirror them. It's the only tool with ready-made GitLab
components.

**Gotcha.** It must run in the official Kaniko image: you can't add Kaniko to your own job image.
Kaniko also wipes its container's filesystem as it builds, so later `script` lines can't rely on
files outside the project directory.

### Buildah: familiar Docker-like commands, but more environment setup

```yaml
build-image:
  tags: [buildah]   # runner: UID 1000, seccomp/AppArmor Unconfined, cache PVC at /cache
  image:
    name: quay.io/buildah/stable:v1.46.1
    entrypoint: [""]
  variables:
    HOME: /tmp
    BUILDAH_ISOLATION: chroot
    IMAGE: $CI_REGISTRY_IMAGE:$CI_COMMIT_SHORT_SHA
  script:
    # The image's default storage config uses fuse-overlayfs, which Autopilot can't provide.
    - export CONTAINERS_STORAGE_CONF=/tmp/storage.conf
    - printf '[storage]\ndriver = "overlay"\ngraphroot = "/cache/storage"\nrunroot = "/tmp/run"\n' > "$CONTAINERS_STORAGE_CONF"
    - echo "$CI_REGISTRY_PASSWORD" | buildah login -u "$CI_REGISTRY_USER" --password-stdin "$CI_REGISTRY"
    - buildah build --layers -t "$IMAGE" .
    - buildah push "$IMAGE"
```

This is the local-cache-only setup, the faster of the two we tested. **Gotcha.** Failures caused by
Autopilot restrictions show up as low-level "permission denied" errors from mount or unshare, which
are hard for service teams to diagnose.

### BuildKit daemonless: one long command

```yaml
build-image:
  tags: [buildkit]   # runner: UID 1000, seccomp/AppArmor Unconfined, emptyDir at ~/.local/share/buildkit
  image:
    name: moby/buildkit:v0.35.1-rootless
    entrypoint: [""]
  variables:
    HOME: /tmp
    BUILDKITD_FLAGS: --oci-worker-no-process-sandbox
    CACHE: $CI_REGISTRY_IMAGE/cache:buildkit
  script:
    - export HOME=/home/user   # BuildKit's state volume lives under the image user's home
    - mkdir -p ~/.docker
    - echo "{\"auths\":{\"$CI_REGISTRY\":{\"auth\":\"$(printf '%s:%s' "$CI_REGISTRY_USER" "$CI_REGISTRY_PASSWORD" | base64 | tr -d '\n')\"}}}" > ~/.docker/config.json
    - buildctl-daemonless.sh build
        --frontend dockerfile.v0 --local context=. --local dockerfile=.
        --output "type=image,name=$CI_REGISTRY_IMAGE:$CI_COMMIT_SHORT_SHA,push=true"
        --import-cache "type=registry,ref=$CACHE"
        --export-cache "type=registry,ref=$CACHE,mode=max,image-manifest=true,oci-mediatypes=true"
```

**Gotcha.** `buildctl` options are unlike `docker build` (for example, build args are
`--opt build-arg:FOO=bar`), so most teams would want this hidden in a template.

### buildx: the familiar `docker buildx build`

```yaml
build-image:
  tags: [buildx]   # runner pods use the ServiceAccount allowed to reach the builder
  image: docker:29-cli
  variables:
    CACHE: $CI_REGISTRY_IMAGE/cache:buildx
  script:
    - mkdir -p ~/.docker
    - echo "{\"auths\":{\"$CI_REGISTRY\":{\"auth\":\"$(printf '%s:%s' "$CI_REGISTRY_USER" "$CI_REGISTRY_PASSWORD" | base64 | tr -d '\n')\"}}}" > ~/.docker/config.json
    - docker buildx create --name k8s --driver kubernetes --node builder0
        --driver-opt namespace=buildkit,rootless=true --use
    - docker buildx build --push -t "$CI_REGISTRY_IMAGE:$CI_COMMIT_SHORT_SHA"
        --cache-from "type=registry,ref=$CACHE"
        --cache-to "type=registry,ref=$CACHE,mode=max,image-manifest=true"
        .
```

This is the same command developers run on their laptops, and it gives the fullest Dockerfile
support. `buildx create` only connects to the existing builder pod; it doesn't start one. If the
builder is scaled to zero, the job needs `kubectl scale` permission too, as in
[scripts/build-buildx.sh](scripts/build-buildx.sh).

**Gotcha.** When something goes wrong in the builder (out of disk, restarted, a different zone),
the service team sees it only as a failed build. Diagnosing it needs access to the builder
namespace.

## 5. Dockerfile feature support

BuildKit is the reference implementation of the Dockerfile language (it is what `docker build`
uses), so buildx and BuildKit daemonless support everything. The question is how close the other
two get.

| Feature | BuildKit (buildx and daemonless) | Kaniko (fork) | Buildah |
|---|---|---|---|
| Multi-stage builds | yes | yes | yes |
| Independent stages built in parallel | yes (automatic) | no: stages run one after another | yes (`--jobs`) |
| Unused stages skipped | yes | yes (default in the fork) | yes |
| Heredocs (`RUN <<EOF`) | yes | yes (added by the fork) | yes |
| `RUN --mount=type=secret` | yes | yes (added by the fork) | yes |
| `RUN --mount=type=ssh` (private git over SSH) | yes | **no** | yes |
| `RUN --mount=type=cache` (pip/Maven/npm caches) | yes. **Persists between builds only on buildx**; daemonless loses it with the pod | yes (added by the fork). Persistence between jobs not tested | yes; persists in the local storage PVC |
| `RUN --mount=type=bind` / `tmpfs` | yes | yes (fork; `tmpfs` behind a feature flag) | yes |
| `COPY --link`, `COPY --chmod` | yes | yes (`--link` behind a feature flag) | yes |
| `ADD --checksum`, `ADD` from git | yes | `--checksum` (feature flag); git not documented | yes |
| `# syntax=` custom frontends | yes | no | no |
| `RUN --network=none` | yes | not documented | no: with chroot isolation, `RUN` always uses the job's network |
| Multi-arch images | buildx: one builder per architecture (Autopilot offers Arm nodes), or cross-compile with `FROM --platform=$BUILDPLATFORM`. No QEMU emulation on Autopilot | one job per architecture, then merge (the fork's component does this) | one job per architecture, then `buildah manifest` |
| SBOM / provenance attestations | both built in (`--sbom`, `--provenance`) | provenance built in (`--provenance`). SBOM: none from the executor; the GitLab component adds a separate SBOM job using syft and cosign | SBOM via `--sbom`; no built-in provenance |
| Output matches `docker build` | exactly | close; more layers and a slightly larger image in this test | close |

**Takeaways:**

- Plain Dockerfiles, like both test images here, work identically on all four tools.
- The differences only matter for Dockerfiles that use newer BuildKit features. The most useful of
  those is `RUN --mount=type=cache`: it gives the biggest speed-up for dependency installs, and it
  only keeps its contents between builds on buildx (and Buildah with a PVC).
- Teams who rely on `--mount=type=ssh` for private dependencies can't use Kaniko.

## 6. Other considerations

**Running cost.**
- Autopilot bills for what pods request while they run.
- Kaniko, Buildah and BuildKit daemonless cost nothing when idle; each job pays for its 4 vCPU /
  16 GiB only while it runs.
- buildx needs an always-on builder for good performance (4 vCPU / 16 GiB here, around the clock or
  during working hours) and its 50 GiB SSD disk. You need one per trust domain, and more replicas
  for heavy concurrency.
- The cache PVCs cost about the same for any tool that uses them.

**Scaling and concurrency.**
- **Not measured.** All tests ran one build at a time per tool.
- **Kaniko and BuildKit daemonless** scale the most simply: every job is independent, and the
  registry cache is shared.
- **Local caches on PVCs (Kaniko, Buildah)** are single-writer: only one pod can mount the disk at
  a time. So you get either one job at a time per cache, or one disk per runner pod, which gives
  lower hit rates.
- **buildx** handles many builds in one daemon and spreads load across replicas with "sticky"
  routing that keeps cache hits high. It still needs capacity planning so a busy builder doesn't
  become a queue.

**Cache resilience.** Always also export a registry cache:
- PVCs are tied to a single zone, and a builder disk can be lost or wiped.
- A rescheduled or recreated builder then stays warm instead of falling back to a cold build.

That is the setup tested here, except for Buildah, where it slowed every build.

**Debuggability.**
- Kaniko and Buildah logs are all in the job log.
- BuildKit's logs are clear, but rootless and sandbox errors are cryptic.
- With buildx, builder-side problems are invisible to the job: you need `kubectl` access to the
  builder namespace.

**Portability.**
- All four work on GitLab.com SaaS runners and on Standard GKE clusters. On a less restricted
  cluster, Buildah and BuildKit could keep seccomp and AppArmor on by using user namespaces instead.
- Kaniko's setup is identical everywhere, which makes it the easiest to move between clusters.

**Migrating from today's privileged runners.**
- Builds that call `docker build` via Docker-in-Docker map most directly to buildx, which keeps the
  `docker` command line.
- Kaniko and BuildKit daemonless need the build line rewritten, which a shared template hides.

## Recommendations

1. **Standard choice: Kaniko (osscontainertools fork) with a registry cache.**
   - It needs no security exceptions on Autopilot and no long-running parts.
   - It costs nothing when idle, is easy to template, and has ready-made GitLab components.
   - It is 5–20s slower than buildx on rebuilds, which is small next to job start-up time.
   - Pin ≥ v1.29.2 (security fix) and track the fork's releases.
   - Accept that it has one main maintainer; Chainguard's fork is the fallback.
2. **Where build speed matters most: buildx with the kubernetes driver.**
   - Use one rootless builder per trust domain, kept running during working hours, with a PVC
     cache and a registry cache as a fallback.
   - Restrict its `pods/exec` access to the runners of that trust domain.
   - Bake `docker`, `buildx` and `kubectl` into one client image instead of downloading kubectl in
     every job.
3. **Middle ground: BuildKit daemonless.**
   - Full Dockerfile support and nothing long-running, at the cost of disabling seccomp and
     AppArmor on build pods.
   - A good fit if teams need BuildKit-only features (`--mount=type=ssh`, `# syntax=`) without
     running a shared daemon.
4. **Don't adopt Buildah here.** It needs the same security exceptions as BuildKit, is slower than
   BuildKit and buildx on rebuilds, and its registry cache made every build slower.
5. **Cut job start-up time; it matters more than the builder choice for warm builds.** Options:
   - keep a little spare runner capacity warm (for example, a low-priority placeholder pod);
   - use small job images;
   - avoid per-job downloads.
6. **Enable the GitLab Dependency Proxy**, or keep using `mirror.gcr.io`, to avoid Docker
   Hub rate limits from the cluster's shared outbound IP.
7. **Re-test user namespaces after the cluster upgrades to GKE 1.36** (expected around Feb 2027). Watch
   GKE release notes for any change to AppArmor `Unconfined` admission, which is the main platform
   risk for the BuildKit-based options.

## Caveats

- **Repetitions.** 3 per cell. One Kaniko small no-change result has 2 because of an infrastructure
  failure.
- **Concurrency.** Builds within each tool ran one at a time. Many teams building at once wasn't
  tested, and that is where buildx's shared daemon and the single-writer PVCs would behave
  differently.
- **Hardware.** The Balanced compute class doesn't pin a CPU generation, so per-CPU speed varies
  between runs.
- **What "build time" includes.** It includes Kaniko's base-image warm-up and the push for all
  tools, and excludes the buildx builder's start-up, which is reported separately.
- **Dockerfile features.** The feature table comes from each project's documentation and
  changelog. Only the features used by the two test images were exercised.
- **Security sources.** The security assessment uses the GKE, Kubernetes, BuildKit, Buildah and
  Kaniko documentation and published security advisories as of December 2026, plus the probes in
  this repo. No penetration testing was done.

## Running the bake-off

### Layout

```
images/small/        Python 3.12 API: apt build deps + compiled wheels (~8 instructions)
images/large/        spring-petclinic (vendored, Apache-2.0) multi-stage Maven build (~15 instructions)
cluster/probes/      Autopilot feasibility probes and results.txt
cluster/*.yaml       cache PVCs, buildx ServiceAccount/RBAC, buildx BuildKit StatefulSet
runners/             Helm values for the 4 temporary project runners (common.yaml + one per tool)
scripts/             build-<tool>.sh, lib.sh, inspect.sh, deploy.sh, run-reps.sh, report.py, teardown.sh
results/             results.csv (raw per-job data) and summary.md (all median tables)
.gitlab-ci.yml       one pipeline = one repetition (reset → cold → 3 warm scenarios → inspect)
```

### Pipeline flow

Each pipeline is one repetition. It runs these stages for both images and every tool. Tools run in
parallel; each tool's runner runs one job at a time.

1. `reset`: wipe each tool's local cache. For buildx, also scale the builder 0 → 1 (its cold start).
2. `cold`: empty local cache and a new registry cache ref (`RUN_ID` = pipeline id).
3. `warm-nochange`: identical rebuild.
4. `warm-codechange`: app source edited (late layer).
5. `warm-depchange`: dependency manifest edited (`requirements.txt` / `pom.xml`, early/mid layer).
6. `inspect`: size and layer count of every pushed image. `.post` scales the buildx builder back to 0.

### Commands

**Prerequisites:**
- a `kubectl` context for the target Autopilot cluster;
- `helm`;
- `glab` authenticated to your GitLab instance;
- `gitlabUrl` in [runners/common.yaml](runners/common.yaml) set to your GitLab instance, and
  `GITLAB_HOST` / `PROJECT` (URL-encoded path) exported for the scripts;
- a gitignored `.env` that exports `RUNNER_KANIKO`, `RUNNER_BUILDAH`, `RUNNER_BUILDKIT_DL` and
  `RUNNER_BUILDX`. These are the `glrt-` tokens of the 4 project runners tagged `bakeoff-<tool>`.

```sh
scripts/deploy.sh                             # PVCs, RBAC, buildx StatefulSet (replicas 0), 4 runners
TOOLS=kaniko,buildx scripts/run-reps.sh 0 0   # optional smoke run of a subset
scripts/run-reps.sh 1 3                       # 3 repetitions, sequential
TOOLS=buildah VARIANT=localonly REMOTE_CACHE=false scripts/run-reps.sh 1 3   # variant without registry cache
scripts/status.py <pipeline id>               # job status overview
scripts/report.py <pipeline ids...>           # writes results/results.csv and results/summary.md
scripts/teardown.sh                           # remove everything from imagebakeoff
```

**External dependencies:**
- the GitLab registry;
- `mirror.gcr.io` (public, no account needed);
- `premium-rwo` (pd-ssd) PVCs at 50 GiB per cached builder.

GCS, Artifact Registry and the GitLab agent are not needed.
