#!/usr/bin/env python3
"""Runs the shell steps of another project's GitHub workflow job as they are written, in order, in the current folder:
used to build yuanshuai2017/intel-gpu-macos-driver's Lunar Lake branch with its own build steps (gfx-next.yml).
Steps with "uses:" (checkouts, uploads) are skipped: the calling workflow does those. ${{ inputs.X }} takes the
input's default; GITHUB_ENV lines a step writes are passed to the next steps, as on GitHub.
usage: run-workflow-steps.py WORKFLOW.yml JOB [--skip "step name"]..."""
import os, re, subprocess, sys, tempfile
import yaml

wf = yaml.safe_load(open(sys.argv[1]))
job = wf["jobs"][sys.argv[2]]
skip = [sys.argv[i + 1] for i, a in enumerate(sys.argv) if a == "--skip"]
on = wf.get(True) or wf.get("on") or {}
inputs = ((on.get("workflow_dispatch") or {}).get("inputs") or {}) if isinstance(on, dict) else {}
env = dict(os.environ)
for step in job["steps"]:
    name = step.get("name", step.get("uses", "?"))
    if "uses" in step or "run" not in step or any(s in name for s in skip):
        print(f"--- skip: {name}", flush=True)
        continue
    script = step["run"]
    def sub(m):
        expr = m.group(1).strip()
        k = re.fullmatch(r"inputs\.(\w+)", expr)
        if k:
            return str((inputs.get(k.group(1)) or {}).get("default", "")).lower()
        if expr.startswith("github."):
            return env.get("GITHUB_" + expr[7:].upper(), "")
        sys.exit(f"unhandled expression in step {name!r}: {expr}")
    script = re.sub(r"\$\{\{(.*?)\}\}", sub, script)
    with tempfile.NamedTemporaryFile("w+", delete=False) as ge:
        envfile = ge.name
    env["GITHUB_ENV"] = envfile
    for k, v in (step.get("env") or {}).items():
        env[k] = re.sub(r"\$\{\{(.*?)\}\}", sub, str(v))
    print(f"=== {name}", flush=True)
    r = subprocess.run(["bash", "-e", "-o", "pipefail", "-c", script], env=env)
    if r.returncode:
        sys.exit(f"step failed: {name} ({r.returncode})")
    for line in open(envfile):
        if "=" in line:
            k, v = line.rstrip("\n").split("=", 1)
            env[k] = v
    os.unlink(envfile)
