#!/usr/bin/env python3
# Prints what an HEVC fMP4 HLS playlist holds that AVPlayer is strict about: the playlist tags, the sample entry and
# hvcC arrays (which parameter sets, SEI, completeness flags), edit lists, and the NAL types each segment starts with.
# Usage: hlsinspect.py <media playlist: path or https URL>   (read only; used to compare ours with Apple's example)
import struct, sys, urllib.request, urllib.parse, os

def get(u):
    if u.startswith("http"):
        with urllib.request.urlopen(u, timeout=30) as r: return r.read()
    return open(u, "rb").read()

def join(base, rel): return urllib.parse.urljoin(base, rel) if base.startswith("http") else os.path.join(os.path.dirname(base), rel)

CONT = {"moov", "trak", "mdia", "minf", "stbl", "moof", "traf", "mvex", "edts"}
def boxes(b, o=0, e=None):
    e = len(b) if e is None else e
    while o + 8 <= e:
        s, t = struct.unpack(">I4s", b[o:o + 8]); t = t.decode("latin1")
        if s == 1: s = struct.unpack(">Q", b[o + 8:o + 16])[0]
        if s < 8: break
        yield o, s, t
        if t in CONT: yield from boxes(b, o + 8, o + s)
        if t == "stsd": yield from boxes(b, o + 16, o + s)
        if t in ("hvc1", "hev1", "avc1", "dvh1", "dvhe"): yield from boxes(b, o + 8 + 78, o + s)
        o += s

def init_info(b):
    out = []
    for o, s, t in boxes(b):
        if t in ("hvc1", "hev1", "avc1", "dvh1", "dvhe", "colr", "elst", "sdtp", "btrt", "pasp", "fiel", "dvcC", "dvvC", "mdcv", "clli"): out.append(f"{t}({s})")
        if t == "hvcC":
            h = b[o + 8:o + s]; arr = []; p = 23
            for _ in range(h[22]):
                ac, typ, c = h[p] >> 7, h[p] & 0x3F, struct.unpack(">H", h[p + 1:p + 3])[0]; p += 3
                for _ in range(c): p += 2 + struct.unpack(">H", h[p:p + 2])[0]
                arr.append(f"nal{typ}x{c}{'' if ac else ' (incomplete)'}")
            out.append(f"hvcC(profile {h[1] & 0x1F}, level {h[12]}, lengthSize {(h[21] & 3) + 1}: {', '.join(arr)})")
        if t == "elst": v = b[o + 8]; n = struct.unpack(">I", b[o + 12:o + 16])[0]; out.append(f"elst v{v} entries {n}")
    return " ".join(out)

def seg_nals(b, n=6):
    i = b.find(b"mdat")
    if i < 0: return "no mdat"
    o, out = i + 4, []
    while o + 5 <= len(b) and len(out) < n:
        l = struct.unpack(">I", b[o:o + 4])[0]; out.append(str((b[o + 4] >> 1) & 0x3F)); o += 4 + l
    return "first NAL types " + " ".join(out) + "  (20/19 IDR, 21 CRA, 8/9 RASL, 6/7 RADL, 32-34 VPS/SPS/PPS, 39 SEI)"

u = sys.argv[1]; pl = get(u).decode("utf-8", "replace")
print("playlist:", " | ".join(l for l in pl.splitlines() if l.startswith("#EXT-X-") and not l.startswith("#EXT-X-BYTERANGE"))[:400])
segs = [l for l in pl.splitlines() if l and not l.startswith("#")]
for l in pl.splitlines():
    if l.startswith("#EXT-X-MAP:"):
        uri = l.split('URI="')[1].split('"')[0]; br = None
        if 'BYTERANGE="' in l: br = l.split('BYTERANGE="')[1].split('"')[0]
        b = get(join(u, uri))
        if br: n, _, off = br.partition("@"); b = b[int(off or 0):int(off or 0) + int(n)]
        print("init:", init_info(b)); break
seen = []
for s in segs[:3]:
    if s in seen: continue
    seen.append(s); b = get(join(u, s))
    print(f"segment {s}: {len(b)} bytes, {seg_nals(b) if s.endswith(('.m4s', '.mp4')) else 'not fMP4'}")
