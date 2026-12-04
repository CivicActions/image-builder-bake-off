#!/usr/bin/env python3
"""Generate one-shot feasibility probe pods for each builder/security variant.

Usage: probes.py > probes.yaml ; kubectl apply -f probes.yaml ; probes.py --report
"""
import json
import subprocess
import sys

NS = "imagebakeoff"
KANIKO = "ghcr.io/osscontainertools/kaniko:v1.29.2-debug"
BUILDAH = "quay.io/buildah/stable:v1.46.1"
BUILDKIT = "moby/buildkit:v0.35.1-rootless"

UNCONFINED = {"seccompProfile": {"type": "Unconfined"}, "appArmorProfile": {"type": "Unconfined"}}
SECCOMP_ONLY = {"seccompProfile": {"type": "Unconfined"}}

KANIKO_CMD = "/kaniko/executor --context=dir:///ctx --dockerfile=/ctx/Dockerfile --no-push --destination=probe"
BUILDAH_CMD = "buildah --storage-driver={drv} build --isolation={iso} --layers -t probe -f /ctx/Dockerfile /ctx"
BUILDKIT_CMD = ("buildctl-daemonless.sh build --frontend dockerfile.v0 --local context=/ctx "
                "--local dockerfile=/ctx --output type=oci,dest=/tmp/out.tar")

# name, image, command, container securityContext, pod extras, env, writable storage mount
PROBES = [
    ("kaniko-root-default", KANIKO, KANIKO_CMD, {}, {}, {}, None),
    ("kaniko-root-userns", KANIKO, KANIKO_CMD, {}, {"hostUsers": False}, {}, None),

    ("buildah-root-vfs-chroot-default", BUILDAH, BUILDAH_CMD.format(drv="vfs", iso="chroot"), {}, {}, {}, "/var/lib/containers"),
    ("buildah-root-overlay-chroot-default", BUILDAH, BUILDAH_CMD.format(drv="overlay", iso="chroot"), {}, {}, {}, "/var/lib/containers"),
    ("buildah-rootless-overlay-chroot-default", BUILDAH, BUILDAH_CMD.format(drv="overlay", iso="chroot"),
     {"runAsUser": 1000, "runAsGroup": 1000}, {}, {}, "/home/build/.local/share/containers"),
    ("buildah-rootless-overlay-chroot-unconfined", BUILDAH, BUILDAH_CMD.format(drv="overlay", iso="chroot"),
     {"runAsUser": 1000, "runAsGroup": 1000, **UNCONFINED}, {}, {}, "/home/build/.local/share/containers"),
    ("buildah-rootless-overlay-chroot-seccomponly", BUILDAH, BUILDAH_CMD.format(drv="overlay", iso="chroot"),
     {"runAsUser": 1000, "runAsGroup": 1000, **SECCOMP_ONLY}, {}, {}, "/home/build/.local/share/containers"),
    ("buildah-rootless-overlay-oci-unconfined", BUILDAH, BUILDAH_CMD.format(drv="overlay", iso="oci"),
     {"runAsUser": 1000, "runAsGroup": 1000, **UNCONFINED}, {}, {}, "/home/build/.local/share/containers"),
    ("buildah-root-overlay-chroot-userns", BUILDAH, BUILDAH_CMD.format(drv="overlay", iso="chroot"),
     {}, {"hostUsers": False}, {}, "/var/lib/containers"),
    ("buildah-root-overlay-chroot-userns-unconfined", BUILDAH, BUILDAH_CMD.format(drv="overlay", iso="chroot"),
     UNCONFINED, {"hostUsers": False}, {}, "/var/lib/containers"),
    ("buildah-root-vfs-chroot-userns", BUILDAH, BUILDAH_CMD.format(drv="vfs", iso="chroot"),
     {}, {"hostUsers": False}, {}, "/var/lib/containers"),

    ("buildkit-rootless-nosandbox-default", BUILDKIT, BUILDKIT_CMD, {}, {},
     {"BUILDKITD_FLAGS": "--oci-worker-no-process-sandbox"}, "/home/user/.local/share/buildkit"),
    ("buildkit-rootless-nosandbox-unconfined", BUILDKIT, BUILDKIT_CMD, UNCONFINED, {},
     {"BUILDKITD_FLAGS": "--oci-worker-no-process-sandbox"}, "/home/user/.local/share/buildkit"),
    ("buildkit-rootless-nosandbox-seccomponly", BUILDKIT, BUILDKIT_CMD, SECCOMP_ONLY, {},
     {"BUILDKITD_FLAGS": "--oci-worker-no-process-sandbox"}, "/home/user/.local/share/buildkit"),
    ("buildkit-rootless-sandbox-unconfined", BUILDKIT, BUILDKIT_CMD, UNCONFINED, {}, {},
     "/home/user/.local/share/buildkit"),
    ("buildkit-rootless-nosandbox-userns", BUILDKIT, BUILDKIT_CMD, {}, {"hostUsers": False},
     {"BUILDKITD_FLAGS": "--oci-worker-no-process-sandbox"}, "/home/user/.local/share/buildkit"),
    ("buildkit-rootless-sandbox-userns-unconfined", BUILDKIT, BUILDKIT_CMD, UNCONFINED, {"hostUsers": False}, {},
     "/home/user/.local/share/buildkit"),
]


def pod(name, image, cmd, sc, extra, env, storage):
    mounts = [{"name": "ctx", "mountPath": "/ctx"}]
    vols = [{"name": "ctx", "configMap": {"name": "probe-ctx"}}]
    if storage:
        mounts.append({"name": "storage", "mountPath": storage})
        vols.append({"name": "storage", "emptyDir": {}})
    script = (f"set -x; start=$(date +%s); {cmd}; rc=$?; "
              "echo PROBE_RESULT rc=$rc secs=$(( $(date +%s) - start )); sleep 600")
    spec = {
        "restartPolicy": "Never",
        "nodeSelector": {"cloud.google.com/compute-class": "Balanced"},
        "containers": [{
            "name": "probe",
            "image": image,
            "command": ["/busybox/sh" if "kaniko" in image else "/bin/sh", "-c", script],
            "env": [{"name": k, "value": v} for k, v in env.items()],
            "securityContext": sc,
            "resources": {"requests": {"cpu": "2", "memory": "4Gi", "ephemeral-storage": "5Gi"}},
            "volumeMounts": mounts,
        }],
        "volumes": vols,
        **extra,
    }
    if "runAsUser" in sc:
        spec["securityContext"] = {"fsGroup": sc["runAsGroup"]}
    return {"apiVersion": "v1", "kind": "Pod",
            "metadata": {"name": f"probe-{name}", "namespace": NS, "labels": {"app": "bakeoff-probe"},
                         "annotations": {"cluster-autoscaler.kubernetes.io/safe-to-evict": "false"}},
            "spec": spec}


def report():
    out = subprocess.run(["kubectl", "-n", NS, "get", "pods", "-l", "app=bakeoff-probe", "-o", "json"],
                         capture_output=True, text=True, check=True).stdout
    pods = {p["metadata"]["name"]: p for p in json.loads(out)["items"]}
    print(f"{'probe':55} {'admitted':9} {'phase':10} result")
    for name, *_ in PROBES:
        p = pods.get(f"probe-{name}")
        if not p:
            print(f"{name:55} {'NO':9}")
            continue
        phase = p["status"].get("phase")
        logs = subprocess.run(["kubectl", "-n", NS, "logs", f"probe-{name}", "--tail=400"],
                              capture_output=True, text=True).stdout
        res = [l for l in logs.splitlines() if l.startswith("PROBE_RESULT")]
        print(f"{name:55} {'yes':9} {phase:10} {res[-1] if res else ''}")


if __name__ == "__main__":
    if "--report" in sys.argv:
        report()
    else:
        only = [a for a in sys.argv[1:] if not a.startswith("-")]
        print(json.dumps({"apiVersion": "v1", "kind": "List",
                          "items": [pod(*p) for p in PROBES if not only or p[0] in only]}, indent=1))
