#!/usr/bin/env python3
"""Print job status for a bake-off pipeline: scripts/status.py PIPELINE_ID"""
import json
import os
import subprocess
import sys

HOST = os.environ.get("GITLAB_HOST", "gitlab.example.com")
PROJECT = os.environ.get("PROJECT", "group%2Fimage-bakeoff")

pid = sys.argv[1]
out = subprocess.run(["glab", "api", "--hostname", HOST,
                      f"projects/{PROJECT}/pipelines/{pid}/jobs?per_page=100"],
                     capture_output=True, text=True, check=True).stdout
for j in sorted(json.loads(out), key=lambda j: j["id"]):
    reason = j.get("failure_reason") or ""
    print(f"{j['id']} {j['name']:40} {j['status']:9} {reason:28} {round(j.get('duration') or 0)}s")
