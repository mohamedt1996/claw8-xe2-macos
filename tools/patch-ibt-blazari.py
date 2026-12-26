#!/usr/bin/env python3
"""patch-ibt-blazari.py <IntelBluetoothFirmware.kext> <firmware dir> <out kext>

The MSI Claw 8 AI+'s Bluetooth is Intel BlazarI (BE201, USB 8087:0037). It needs firmware set ibt-0190-0291
(-iml.sfi, then -usb.sfi, -usb.ddc; linux-firmware intel/), and IntelBluetoothFirmware 2.5.5 (the Wujie 14 EFI's,
which has the two-stage IML loader for Blazar) carries only ibt-0190-0041 (BlazarU, BE200). Its firmware table
_fwList is {char *name, void *zlib data, uint32 size} entries in __DATA,__const pointing into __TEXT,__const.

This swaps the three 0190-0041 entries for 0190-0291: the names are renamed in place (same length) and each
zlib blob is replaced, in the space the old one used, by the new file compressed at level 9; the size field is
updated. Nothing else in the binary changes. Exits 3 (no output written) when a new blob does not fit.
"""
import os
import shutil
import struct
import sys
import zlib

OLD, NEW = b"0190-0041", b"0190-0291"
FILES = ("iml.sfi", "usb.ddc", "usb.sfi")


def segs(d):
    ncmds = struct.unpack_from("<I", d, 16)[0]
    o, out = 32, {}
    for _ in range(ncmds):
        cmd, sz = struct.unpack_from("<II", d, o)
        if cmd == 0x19:
            nsect = struct.unpack_from("<I", d, o + 64)[0]
            for k in range(nsect):
                so = o + 72 + k * 80
                sect = d[so:so + 16].rstrip(b"\0").decode()
                seg = d[so + 16:so + 32].rstrip(b"\0").decode()
                addr, size, off = struct.unpack_from("<QQI", d, so + 32)
                out[(seg, sect)] = (addr, size, off)
        o += sz
    return out


def main():
    kext, fwdir, out = sys.argv[1:4]
    exe = os.path.join(kext, "Contents", "MacOS", "IntelBluetoothFirmware")
    d = bytearray(open(exe, "rb").read())
    s = segs(d)
    taddr, tsize, toff = s[("__TEXT", "__const")]
    daddr, dsize, doff = s[("__DATA", "__const")]
    assert taddr == toff and daddr == doff, "vmaddr != file offset: not the layout this was written for"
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
    # space each old blob may use: up to the next blob (or the end of __TEXT,__const)
    starts = sorted(e[2] for e in entries.values()) + [taddr + tsize]
    room = {f: starts[starts.index(e[2]) + 1] - e[2] for f, e in entries.items()}
    for f, (off, name_p, data_p, size) in entries.items():
        zlib.decompress(bytes(d[data_p:data_p + size]))            # the old one is plain zlib
        raw = open(os.path.join(fwdir, "ibt-0190-0291-" + f), "rb").read()
        blob = zlib.compress(raw, 9)
        print("%s: %d bytes, zlib %d, room %d (was %d)" % (f, len(raw), len(blob), room[f], size))
        if len(blob) > room[f]:
            print("does not fit: %s" % f)
            sys.exit(3)
        d[data_p:data_p + room[f]] = blob + b"\0" * (room[f] - len(blob))
        struct.pack_into("<I", d, off + 16, len(blob))
        d[name_p:name_p + len(b"ibt-") + len(OLD)] = b"ibt-" + NEW
        assert zlib.decompress(bytes(d[data_p:data_p + len(blob)])) == raw
    if os.path.exists(out):
        shutil.rmtree(out)
    shutil.copytree(kext, out)
    open(os.path.join(out, "Contents", "MacOS", "IntelBluetoothFirmware"), "wb").write(d)
    print("patched: ibt-0190-0291 (BlazarI) in place of ibt-0190-0041 ->", out)


if __name__ == "__main__":
    main()
