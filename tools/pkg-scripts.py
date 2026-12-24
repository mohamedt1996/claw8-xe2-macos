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
for name in ("Scripts", "PackageInfo", "Bom"):
    m = re.search(r"<file id=\"\d+\">\s*<data>(.*?)</data>.*?<name>" + name + r"</name>", toc, re.S) or \
        re.search(r"<name>" + name + r"</name>.*?<data>(.*?)</data>", toc, re.S)
    if not m:
        print("no", name); continue
    d = m.group(1)
    off = int(re.search(r"<offset>(\d+)</offset>", d).group(1)); ln = int(re.search(r"<length>(\d+)</length>", d).group(1))
    enc = re.search(r'<encoding style="([^"]+)"', d).group(1)
    print(name, off, ln, enc)
    data = rng(heap + off, heap + off + ln - 1)
    if "x-gzip" in enc: data = zlib.decompress(data)
    open(os.path.join(out, name), "wb").write(data)
for m in re.finditer(r"<name>([^<]+)</name>", toc): print("toc:", m.group(1))
size = int(urllib.request.urlopen(urllib.request.Request(url, method="HEAD"), timeout=60).headers["Content-Length"])
tail = rng(size - 512, size - 1)
print("size", size, "tail starts with koly (a disk image trailer):", tail[:4] == b"koly")
