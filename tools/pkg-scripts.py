#!/usr/bin/env python3
"""pkg-scripts.py <url> <outdir>: fetch only the xar TOC, Scripts and PackageInfo of a remote .pkg (HTTP Range), plus its tail."""
import os, re, struct, sys, urllib.request, zlib
url, out = sys.argv[1], sys.argv[2]
os.makedirs(out, exist_ok=True)
def rng(a, b):
    with urllib.request.urlopen(urllib.request.Request(url, headers={"Range": f"bytes={a}-{b}"}), timeout=120) as r:
        return r.read()
h = rng(0, 27)
magic, hs, ver, tc, tu, ck = struct.unpack(">4sHHQQI", h)
assert magic == b"xar!", magic
toc = zlib.decompress(rng(hs, hs + tc - 1)).decode()
open(os.path.join(out, "toc.xml"), "w").write(toc)
heap = hs + tc
import xml.etree.ElementTree as ET
for f in ET.fromstring(toc).iter("file"):
    name = f.findtext("name"); d = f.find("data")
    if d is None:
        print("toc:", name, "(dir)"); continue
    off, ln, sz = int(d.findtext("offset")), int(d.findtext("length")), int(d.findtext("size"))
    enc = d.find("encoding").get("style")
    print("toc:", name, "offset", off, "length", ln, "size", sz, enc)
    if name in ("Scripts", "PackageInfo", "Bom", "Distribution") and ln < 50_000_000:
        data = rng(heap + off, heap + off + ln - 1)
        if "x-gzip" in enc: data = zlib.decompress(data)
        open(os.path.join(out, name), "wb").write(data)
size = int(urllib.request.urlopen(urllib.request.Request(url, method="HEAD"), timeout=60).headers["Content-Length"])
tail = rng(size - 512, size - 1)
print("size", size, "tail starts with koly (a disk image trailer):", tail[:4] == b"koly")
sig, kver, khs, kfl, rfp, dfo, dfl = struct.unpack(">4sIIIQQQ", tail[:40])
print("koly version", kver, "DataForkOffset", dfo, "DataForkLength", dfl)
print("xar heap starts at", heap)
