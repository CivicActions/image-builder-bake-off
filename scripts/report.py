#!/usr/bin/env python3
"""Collect bake-off metrics from GitLab and write results/results.csv and results/summary.md.

Usage: scripts/report.py PIPELINE_ID [PIPELINE_ID ...]
Uses `glab api` (must be authenticated to the GitLab host). Raw job artifacts are cached under
results/raw/ (gitignored).
"""
import csv
import json
import os
import statistics
import subprocess
import sys
import zipfile
from collections import defaultdict

HOST = os.environ.get("GITLAB_HOST", "gitlab.example.com")
PROJECT = os.environ.get("PROJECT", "group%2Fimage-bakeoff")
OUT = os.path.join(os.path.dirname(__file__), "..", "results")
RAW = os.path.join(OUT, "raw")
TOOLS = ["kaniko", "buildah", "buildkit-dl", "buildx"]
IMAGES = ["small", "large"]
SCENARIOS = ["cold", "warm-nochange", "warm-codechange", "warm-depchange"]


def api(path, binary=False):
    out = subprocess.run(["glab", "api", "--hostname", HOST, path], capture_output=True, check=True).stdout
    return out if binary else json.loads(out)


def jobs(pipeline):
    page, res = 1, []
    while True:
        batch = api(f"projects/{PROJECT}/pipelines/{pipeline}/jobs?per_page=100&page={page}&include_retried=false")
        res += batch
        if len(batch) < 100:
            return res
        page += 1


def artifacts(job):
    path = os.path.join(RAW, f"{job['id']}.zip")
    if not os.path.exists(path):
        try:
            data = api(f"projects/{PROJECT}/jobs/{job['id']}/artifacts", binary=True)
        except subprocess.CalledProcessError:
            return {}
        os.makedirs(RAW, exist_ok=True)
        with open(path, "wb") as f:
            f.write(data)
    files = {}
    try:
        with zipfile.ZipFile(path) as z:
            for n in z.namelist():
                if n.startswith("metrics/") and not n.endswith("/"):
                    files[n] = z.read(n).decode()
    except zipfile.BadZipFile:
        pass
    return files


def collect(pipelines):
    rows, inspect = [], {}
    for pid in pipelines:
        for job in jobs(pid):
            files = artifacts(job) if job.get("artifacts_file") else {}
            for name, text in files.items():
                if name.endswith("inspect.jsonl"):
                    for line in text.splitlines():
                        if line.strip():
                            d = json.loads(line)
                            inspect[d["image_ref"]] = d
                elif name.endswith(".json"):
                    m = json.loads(text)
                    if m.get("variant", "default") != "default":
                        m["tool"] = f"{m['tool']} ({m['variant']})"
                    m.update(pipeline=pid, job_name=job["name"], job_status=job["status"],
                             job_duration=job.get("duration"), job_queued=job.get("queued_duration"))
                    rows.append(m)
    for r in rows:
        i = inspect.get(r.get("image_ref"), {})
        r["layers"] = i.get("layers")
        r["compressed_mb"] = round(i["compressed_bytes"] / 1e6, 1) if i.get("compressed_bytes") else None
        if r.get("mem_peak_bytes") not in (None, "null"):
            r["mem_peak_gb"] = round(int(r["mem_peak_bytes"]) / 2**30, 2)
    return rows


def med(vals):
    vals = [float(v) for v in vals if v not in (None, "null", "")]
    return statistics.median(vals) if vals else None


def fmt(v, unit=""):
    return "–" if v is None else (f"{v:.0f}{unit}" if v >= 10 else f"{v:.1f}{unit}")


def summary(rows):
    ok = [r for r in rows if r["status"] == "ok"]
    present = {r["tool"] for r in rows}
    tools = [t for t in TOOLS if t in present] + sorted(present - set(TOOLS))
    by = defaultdict(list)
    for r in ok:
        by[(r["tool"], r["image"], r["scenario"])].append(r)
    fails = [r for r in rows if r["status"] != "ok"]
    reps = sorted({r["rep"] for r in rows})
    out = [f"# Bake-off results\n\nPipelines: {', '.join(sorted({str(r['pipeline']) for r in rows}))} "
           f"(reps {', '.join(reps)}). Values are medians across reps.\n"]
    for image in IMAGES:
        out.append(f"\n## {image} image: build time (s)\n")
        out.append("Time from build start to image pushed, measured inside the job "
                   "(excludes pod scheduling, clone and buildx builder scale-up).\n")
        out.append("| tool | " + " | ".join(SCENARIOS) + " | n |")
        out.append("|---" * (len(SCENARIOS) + 2) + "|")
        for t in tools:
            cells = [fmt(med(r["build_seconds"] for r in by[(t, image, s)])) for s in SCENARIOS]
            n = min((len(by[(t, image, s)]) for s in SCENARIOS), default=0)
            out.append(f"| {t} | " + " | ".join(cells) + f" | {n} |")
        out.append(f"\n## {image} image: total job duration (s, GitLab)\n")
        out.append("| tool | " + " | ".join(SCENARIOS) + " |")
        out.append("|---" * (len(SCENARIOS) + 1) + "|")
        for t in tools:
            cells = [fmt(med(r["job_duration"] for r in by[(t, image, s)])) for s in SCENARIOS]
            out.append(f"| {t} | " + " | ".join(cells) + " |")
        out.append(f"\n## {image} image: resources and output (cold build)\n")
        out.append("| tool | CPU s | peak mem GB | layers | compressed MB |")
        out.append("|---|---|---|---|---|")
        for t in tools:
            rs = by[(t, image, "cold")]
            out.append(f"| {t} | {fmt(med(r['cpu_seconds'] for r in rs))} | "
                       f"{fmt(med(r.get('mem_peak_gb') for r in rs))} | "
                       f"{fmt(med(r['layers'] for r in rs))} | {fmt(med(r['compressed_mb'] for r in rs))} |")
    startup = [r for r in ok if r["tool"] == "buildx" and r["scenario"] == "reset"]
    if startup:
        out.append("\n## buildx builder cold start (scale 0 → ready)\n")
        out.append(f"Median {fmt(med(r['startup_seconds'] for r in startup))} s over {len(startup)} reps "
                   f"(values: {', '.join(str(r['startup_seconds']) for r in startup)}).\n")
    queued = defaultdict(list)
    for r in ok:
        queued[r["tool"]].append(r["job_queued"])
    out.append("\n## Job queue time (s, GitLab; mostly Autopilot pod/node provisioning)\n")
    out.append("| tool | median | max |\n|---|---|---|")
    for t in tools:
        vals = [v for v in queued[t] if v is not None]
        out.append(f"| {t} | {fmt(med(vals))} | {fmt(max(vals) if vals else None)} |")
    if fails:
        out.append("\n## Failed jobs\n")
        for r in fails:
            out.append(f"- pipeline {r['pipeline']} {r['job_name']} ({r['tool']} {r['image']} {r['scenario']})")
    return "\n".join(out) + "\n"


def main():
    pipelines = sys.argv[1:]
    if not pipelines:
        sys.exit(__doc__)
    rows = collect(pipelines)
    os.makedirs(OUT, exist_ok=True)
    cols = ["pipeline", "rep", "tool", "variant", "image", "scenario", "status", "build_seconds",
            "startup_seconds", "job_duration", "job_queued", "cpu_seconds", "mem_peak_gb", "resource_source",
            "layers", "compressed_mb", "image_ref", "digest", "job_name", "job_id"]
    with open(os.path.join(OUT, "results.csv"), "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=cols, extrasaction="ignore")
        w.writeheader()
        for r in sorted(rows, key=lambda r: (str(r["pipeline"]), r["tool"], r["image"], r["scenario"])):
            w.writerow(r)
    md = summary(rows)
    with open(os.path.join(OUT, "summary.md"), "w") as f:
        f.write(md)
    print(md)


if __name__ == "__main__":
    main()
