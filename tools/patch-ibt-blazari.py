#!/usr/bin/env python3
"""patch-ibt-blazari.py <IntelBluetoothFirmware.kext> <firmware dir> <out kext>

The MSI Claw 8 AI+'s Bluetooth is Intel BlazarI on a Lunar Lake CNVi with the BE201 radio (USB 8087:0037). It
needs firmware set ibt-0190-0291 (-iml.sfi, then -usb.sfi, -usb.ddc; linux-firmware intel/). IntelBluetoothFirmware
2.5.5 (the Wujie 14 EFI's: Lunar Lake CNVi with the AX211 radio, so the same two-stage IML loader) carries only
ibt-0190-0041. Its firmware table _fwList is {char *name, void *zlib data, uint32 size} entries in __DATA,__const
pointing into __TEXT,__const; each pointer has a local relocation, so pointing it elsewhere in the image is safe.

The three 0190-0041 entries become 0190-0291: names renamed in place (same length); each file is compressed
(zopfli if installed, else zlib level 9; the kext inflates plain zlib) and placed in the space the old blobs used
(up to the end of __TEXT); what does not fit goes in new room at the end of __DATA (the segment grows by whole
pages and __LINKEDIT moves up; no code or data address changes). Exits 3 (no output) when even that cannot work.
"""
import os
import shutil
import struct
import sys
import zlib

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

OLD, NEW = b"0190-0041", b"0190-0291"
FILES = ("iml.sfi", "usb.ddc", "usb.sfi")
PAGE = 0x1000


def compress(raw):
    try:
        import zopfli.zlib
        blob = zopfli.zlib.compress(raw, numiterations=15)
    except ImportError:
        blob = zlib.compress(raw, 9)
    assert zlib.decompress(blob) == raw
    return blob


def cmds(d):
    ncmds = struct.unpack_from("<I", d, 16)[0]
    o = 32
    for _ in range(ncmds):
        cmd, sz = struct.unpack_from("<II", d, o)
        yield cmd, o
        o += sz


def segments(d):
    out = {}
    for cmd, o in cmds(d):
        if cmd == 0x19:
            name = d[o + 8:o + 24].rstrip(b"\0").decode()
            out[name] = o
    return out


def sections(d):
    out = {}
    for cmd, o in cmds(d):
        if cmd == 0x19:
            nsect = struct.unpack_from("<I", d, o + 64)[0]
            for k in range(nsect):
                so = o + 72 + k * 80
                key = (d[so + 16:so + 32].rstrip(b"\0").decode(), d[so:so + 16].rstrip(b"\0").decode())
                out[key] = so
    return out


def sect(d, so):
    return struct.unpack_from("<QQI", d, so + 32)          # addr, size, offset


def seg(d, o):
    return struct.unpack_from("<QQQQ", d, o + 24)          # vmaddr, vmsize, fileoff, filesize


def grow_data(d, n):
    """Grow __DATA by n bytes (whole pages) at its end; move __LINKEDIT and every file offset into it up by n."""
    sg = segments(d)
    assert list(sg)[-1] == "__LINKEDIT" and list(sg)[-2] == "__DATA", list(sg)
    dv, dvs, dfo, dfs = seg(d, sg["__DATA"])
    lv, lvs, lfo, lfs = seg(d, sg["__LINKEDIT"])
    assert dv + dvs == lv and dfo + dfs == lfo and dvs == dfs, "unexpected __DATA/__LINKEDIT layout"
    struct.pack_into("<QQQQ", d, sg["__DATA"] + 24, dv, dvs + n, dfo, dfs + n)
    struct.pack_into("<QQQQ", d, sg["__LINKEDIT"] + 24, lv + n, lvs, lfo + n, lfs)
    for cmd, o in cmds(d):
        if cmd == 0x2:                                     # LC_SYMTAB: symoff, nsyms, stroff, strsize
            fields = [(o + 8, True), (o + 16, True)]
        elif cmd == 0xB:                                   # LC_DYSYMTAB: offsets at 32, 40, 48, 56, 64, 72
            fields = [(o + x, True) for x in (32, 40, 48, 56, 64, 72)]
        elif cmd in (0x19, 0x1B, 0x2A):                    # segments (done), UUID, source version
            continue
        else:
            sys.exit("load command 0x%x is not handled" % cmd)
        for f, _ in fields:
            v = struct.unpack_from("<I", d, f)[0]
            if v:
                assert v >= lfo
                struct.pack_into("<I", d, f, v + n)
    return d[:lfo] + bytearray(n) + d[lfo:], dv + dvs     # new room starts at the old end of __DATA


def main():
    kext, fwdir, out = sys.argv[1:4]
    exe = os.path.join(kext, "Contents", "MacOS", "IntelBluetoothFirmware")
    d = bytearray(open(exe, "rb").read())
    assert struct.unpack_from("<I", d, 0)[0] == 0xFEEDFACF
    se = sections(d)
    taddr, tsize, toff = sect(d, se[("__TEXT", "__const")])
    daddr, dsize, doff = sect(d, se[("__DATA", "__const")])
    tv, tvs, tfo, tfs = seg(d, segments(d)["__TEXT"])
    assert taddr == toff and daddr == doff and tv == tfo == 0, "vmaddr != file offset: not the layout this was written for"
    entries = {}
    for off in range(doff, doff + dsize - 23, 8):
        name_p, data_p, size = struct.unpack_from("<QQI", d, off)
        if not (0 < name_p < len(d) and taddr <= data_p < taddr + tsize):
            continue
        name = bytes(d[name_p:name_p + 40]).split(b"\0")[0]
        for f in FILES:
            if name == b"ibt-" + OLD + b"-" + f.encode():
                entries[f] = (off, name_p, data_p, size)
    if sorted(entries) != sorted(FILES):
        sys.exit("firmware table entries for ibt-0190-0041 not found: %s" % sorted(entries))
    # every blob in __TEXT,__const must be one of these three, and they must be the end of the section
    starts = sorted(e[2] for e in entries.values())
    last = max(entries.values(), key=lambda e: e[2])
    assert last[2] + last[3] <= taddr + tsize and taddr + tsize - (last[2] + last[3]) < 16
    for f, (off, name_p, data_p, size) in entries.items():
        zlib.decompress(bytes(d[data_p:data_p + size]))   # the old ones are plain zlib
    # Reuse only the old blobs' own bytes: what follows the last one (_fwNumber, the table's count, at 0xa37f8 in
    # 2.5.5) must stay. The c8719ac/f753461 patch cleared up to the end of __TEXT, zeroed _fwNumber, and the kext
    # then looked through no entries and reported ibt-0190-0291-iml.sfi missing (his ioreg, Dec 26).
    room_lo, room_hi = starts[0], last[2] + last[3]
    ends = sorted((e[2], e[2] + e[3]) for e in entries.values())
    for (a0, e0), (a1, e1) in zip(ends, ends[1:]):         # the three blobs sit together, only alignment between
        assert 0 <= a1 - e0 < 16 and not any(d[e0:a1]), "something lies between the old firmware blobs"
    blobs = {}
    for f in FILES:
        raw = open(os.path.join(fwdir, "ibt-0190-0291-" + f), "rb").read()
        blobs[f] = (raw, compress(raw))
    place, cur, spill = {}, room_lo, []
    for f in sorted(FILES, key=lambda f: -len(blobs[f][1])):   # biggest first into the old space
        b = blobs[f][1]
        if cur + len(b) <= room_hi:
            place[f] = cur
            cur = (cur + len(b) + 15) & ~15
        else:
            spill.append(f)
    d[room_lo:room_hi] = bytearray(room_hi - room_lo)
    for f, a in place.items():
        d[a:a + len(blobs[f][1])] = blobs[f][1]
    # __TEXT,__const now reaches as far as the last placed blob (never past the end of __TEXT)
    end = max([a + len(blobs[f][1]) for f, a in place.items()] + [taddr + tsize])
    struct.pack_into("<Q", d, se[("__TEXT", "__const")] + 40, end - taddr)
    if spill:
        need = 0
        for f in spill:
            need = ((need + 15) & ~15) + len(blobs[f][1])
        grow = (need + PAGE - 1) & ~(PAGE - 1)
        d, a = grow_data(d, grow)
        for f in spill:
            place[f] = a
            d[a:a + len(blobs[f][1])] = blobs[f][1]
            a = (a + len(blobs[f][1]) + 15) & ~15
    for f, (off, name_p, data_p, size) in entries.items():
        b = blobs[f][1]
        struct.pack_into("<QI", d, off + 8, place[f], len(b))
        d[name_p:name_p + len(b"ibt-") + len(OLD)] = b"ibt-" + NEW
        where = "__TEXT" if place[f] < tv + tvs else "__DATA (new room)"
        print("%s: %d bytes, compressed %d, at 0x%x in %s (was %d)" % (f, len(blobs[f][0]), len(b), place[f], where, size))
    # read back through the table, as the kext will
    for f, (off, name_p, *_x) in entries.items():
        n, p, sz = struct.unpack_from("<QQI", d, off)
        assert bytes(d[n:n + 32]).split(b"\0")[0] == b"ibt-0190-0291-" + f.encode()
        assert zlib.decompress(bytes(d[p:p + sz])) == blobs[f][0]
    import ibt_fwcheck
    ibt_fwcheck.check(bytes(d), {f: blobs[f][0] for f in FILES}, orig=open(exe, "rb").read())
    if os.path.exists(out):
        shutil.rmtree(out)
    shutil.copytree(kext, out)
    open(os.path.join(out, "Contents", "MacOS", "IntelBluetoothFirmware"), "wb").write(d)
    print("patched: ibt-0190-0291 (BlazarI) in place of ibt-0190-0041 ->", out)


if __name__ == "__main__":
    main()
