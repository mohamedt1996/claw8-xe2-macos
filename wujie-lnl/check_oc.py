#!/usr/bin/env python3
"""check_oc.py <EFI/OC folder>: the files config.plist loads are all there (kexts with their executables and
Info.plist, ACPI tables, UEFI drivers), OpenCore.efi and ClawModes.txt are present. Run on a staged update before it
replaces the OC folder the Claw starts from. Exit 1 with the missing files."""
import os
import plistlib
import sys

oc = sys.argv[1]
miss = []
try:
    with open(os.path.join(oc, "config.plist"), "rb") as f:
        c = plistlib.load(f)
except Exception as e:
    sys.exit("config.plist does not read: %s" % e)
for n in ("OpenCore.efi", "ClawModes.txt"):
    if not os.path.isfile(os.path.join(oc, n)):
        miss.append(n)
for e in c.get("Kernel", {}).get("Add", []):
    if not e.get("Enabled"):
        continue
    b = os.path.join(oc, "Kexts", e["BundlePath"])
    for sub in (e.get("PlistPath") or "Contents/Info.plist", e.get("ExecutablePath") or ""):
        if sub and not os.path.isfile(os.path.join(b, sub)):
            miss.append("Kexts/%s/%s" % (e["BundlePath"], sub))
for e in c.get("ACPI", {}).get("Add", []):
    if e.get("Enabled") and not os.path.isfile(os.path.join(oc, "ACPI", e["Path"])):
        miss.append("ACPI/" + e["Path"])
for e in c.get("UEFI", {}).get("Drivers", []):
    p = e.get("Path") if isinstance(e, dict) else e
    if (not isinstance(e, dict) or e.get("Enabled")) and p and not p.startswith("#") and not os.path.isfile(os.path.join(oc, "Drivers", p)):
        miss.append("Drivers/" + p)
if miss:
    print("missing from the updated EFI: " + ", ".join(miss))
    sys.exit(1)
print("  ok    updated EFI complete: every kext, ACPI table and driver config.plist loads is there")
