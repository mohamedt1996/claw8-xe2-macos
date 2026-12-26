#!/usr/bin/env python3
"""drive-diff.py [--loose-mode] <drive A> <drive B> [allowed path ...]: every difference between two made drives.

--loose-mode: the two drives may be in different EFI modes (config.plist boot-args and kernel extension switches,
ClawModes.txt accel/ladder lines are not compared).

Files compared by SHA-256; config.plist compared entry by entry without PlatformInfo (each drive gets its own SMBIOS);
text files listed with their differing lines. Exit 1 when a difference is not in the allowed list."""
import hashlib
import os
import plistlib
import sys

args = sys.argv[1:]
loose = "--loose-mode" in args
args = [x for x in args if x != "--loose-mode"]
a, b, allowed = args[0], args[1], set(args[2:])
MODE_LINES = ("accel=", "accelbase=", "ladder=", "laddergen=")


def unmode(c):
    for g in c.get("NVRAM", {}).get("Add", {}).values():
        g.pop("boot-args", None)
    for e in c.get("Kernel", {}).get("Add", []):
        e.pop("Enabled", None)
    return c


def files(root):
    out = {}
    for d, _, fs in os.walk(root):
        for f in fs:
            p = os.path.join(d, f)
            out[os.path.relpath(p, root).replace("\\", "/")] = p
    return out


def h(p):
    return hashlib.sha256(open(p, "rb").read()).hexdigest()


def walk(x, y, path, out):
    if isinstance(x, dict) and isinstance(y, dict):
        for k in sorted(set(x) | set(y)):
            if k not in x or k not in y:
                out.append("%s/%s only in %s" % (path, k, "A" if k in x else "B"))
            else:
                walk(x[k], y[k], path + "/" + k, out)
    elif isinstance(x, list) and isinstance(y, list):
        if len(x) != len(y):
            ix = [e.get("Path") or e.get("BundlePath") or e.get("Comment") for e in x if isinstance(e, dict)]
            iy = [e.get("Path") or e.get("BundlePath") or e.get("Comment") for e in y if isinstance(e, dict)]
            out.append("%s: %d vs %d entries; only A: %s; only B: %s" % (path, len(x), len(y),
                       [i for i in ix if i not in iy], [i for i in iy if i not in ix]))
        else:
            for i, (p, q) in enumerate(zip(x, y)):
                walk(p, q, "%s[%d]" % (path, i), out)
    elif x != y:
        out.append("%s: %r vs %r" % (path, x if not isinstance(x, bytes) else x.hex()[:40], y if not isinstance(y, bytes) else y.hex()[:40]))


fa, fb = files(a), files(b)
bad = 0
for r in sorted(set(fa) | set(fb)):
    if r not in fa or r not in fb:
        msg = "only in %s: %s" % ("A (upgraded)" if r in fa else "B (fresh)", r)
    elif h(fa[r]) == h(fb[r]):
        continue
    elif r.endswith("config.plist"):
        ca, cb = plistlib.load(open(fa[r], "rb")), plistlib.load(open(fb[r], "rb"))
        ca.pop("PlatformInfo", None); cb.pop("PlatformInfo", None)
        if loose:
            ca, cb = unmode(ca), unmode(cb)
        out = []
        walk(ca, cb, "", out)
        if not out:
            continue
        msg = "differs: %s\n      " % r + "\n      ".join(out[:40])
    elif loose and r.endswith("ClawModes.txt") and sorted(l for l in open(fa[r]).read().replace("\r", "").splitlines() if l.strip() and not l.startswith(MODE_LINES)) == \
            sorted(l for l in open(fb[r]).read().replace("\r", "").splitlines() if l.strip() and not l.startswith(MODE_LINES)):
        continue   # key=value lines: their order doesn't matter (an update adds new kext lines at the end)
    else:
        msg = "differs: %s" % r
        try:
            la = open(fa[r], encoding="utf-8").read().replace("\r", "").splitlines()
            lb = open(fb[r], encoding="utf-8").read().replace("\r", "").splitlines()
            msg += "".join("\n      A: " + l for l in la if l not in lb)[:1500] + "".join("\n      B: " + l for l in lb if l not in la)[:1500]
        except (UnicodeDecodeError, OSError):
            msg += " (binary)"
    ok = r in allowed or any(r.startswith(p.rstrip("*")) for p in allowed if p.endswith("*"))
    print(("allowed  " if ok else "DIFF     ") + msg)
    bad += 0 if ok else 1
print("%d unexplained difference(s)" % bad)
sys.exit(1 if bad else 0)
