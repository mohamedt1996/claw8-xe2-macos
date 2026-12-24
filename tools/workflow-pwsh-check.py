#!/usr/bin/env python3
"""Parse every `shell: pwsh` run block of a workflow with PowerShell's parser (a broken quote fails here, not at the end of a 40-minute run)."""
import os, subprocess, sys, tempfile
import yaml
bad = 0
for wf in sys.argv[1:]:
    for jn, j in yaml.safe_load(open(wf))["jobs"].items():
        for st in j.get("steps", []):
            if st.get("shell") == "pwsh" and "run" in st:
                fd, f = tempfile.mkstemp(suffix=".ps1"); os.write(fd, st["run"].encode()); os.close(fd)
                r = subprocess.run(["pwsh", "-NoProfile", "-Command", f"$e=$null; [System.Management.Automation.Language.Parser]::ParseFile('{f}', [ref]$null, [ref]$e) | Out-Null; $e | ForEach-Object {{ $_.Message }}"], capture_output=True, text=True)
                if r.stdout.strip() or r.returncode:
                    print(f"{wf}: {jn} / {st.get('name')}: {r.stdout.strip() or r.stderr.strip()}"); bad += 1
sys.exit(1 if bad else 0)
