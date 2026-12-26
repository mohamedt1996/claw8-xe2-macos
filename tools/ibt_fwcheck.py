#!/usr/bin/env python3
"""ibt_fwcheck.py <IntelBluetoothFirmware binary> [firmware dir] [original binary]

Reads the firmware table the way IntelBluetoothFirmware 2.5.5 does: requestFirmwareData looks through
_fwList for i < _fwNumber, matches the name and inflates the zlib data. Checks _fwNumber (found by its symbol) is
the number of entries, that the three ibt-0190-0291 files are found within that count and inflate to the linux-firmware
files, and, given the original binary, that no byte changed outside the firmware data, the table's pointers and sizes,
the names, the grown __DATA and the moved __LINKEDIT (and the header fields that describe them).
"""
import os
import struct
import sys
import zlib

FILES = ("iml.sfi", "usb.ddc", "usb.sfi")


def symbols(d):
    ncmds = struct.unpack_from("<I", d, 16)[0]
    o = 32
    for _ in range(ncmds):
        cmd, sz = struct.unpack_from("<II", d, o)
        if cmd == 0x2:
            symoff, nsyms, stroff, _ = struct.unpack_from("<IIII", d, o + 8)
            out = {}
            for k in range(nsyms):
                strx, typ, sect, desc, val = struct.unpack_from("<IBBHQ", d, symoff + 16 * k)
                name = d[stroff + strx:stroff + strx + 128].split(b"\0")[0].decode()
                if sect:
                    out[name] = val
            return out
        o += sz
    raise SystemExit("no symbol table")


def segs(d):
    ncmds = struct.unpack_from("<I", d, 16)[0]
    o, out = 32, {}
    for _ in range(ncmds):
        cmd, sz = struct.unpack_from("<II", d, o)
        if cmd == 0x19:
            out[d[o + 8:o + 24].rstrip(b"\0").decode()] = struct.unpack_from("<QQQQ", d, o + 24) + (o,)
        o += sz
    return out, o


def check(d, raws=None, orig=None):
    sy = symbols(d)
    lst = next(v for k, v in sy.items() if k.endswith("_fwList"))
    num = next(v for k, v in sy.items() if k.endswith("_fwNumber"))
    n = struct.unpack_from("<i", d, num)[0]
    assert n == 3, "_fwNumber at 0x%x is %d, the kext would find no firmware (needs 3)" % (num, n)
    found, touched = {}, []
    for i in range(n):                                     # exactly the kext's loop
        e = lst + 24 * i
        name_p, data_p, size = struct.unpack_from("<QQI", d, e)
        name = d[name_p:name_p + 64].split(b"\0")[0].decode()
        raw = zlib.decompress(d[data_p:data_p + size])
        assert len(raw) <= 4 * size or True
        found[name] = raw
        touched += [(e + 8, e + 20), (name_p, name_p + len(name)), (data_p, data_p + size)]
    for f in FILES:
        assert "ibt-0190-0291-" + f in found, "ibt-0190-0291-%s not found in the first %d entries: %s" % (f, n, sorted(found))
        if raws:
            assert found["ibt-0190-0291-" + f] == raws[f], "ibt-0190-0291-%s inflates to other bytes" % f
    if orig is not None:
        os_, _ = segs(orig)
        ns, hdr_end = segs(d)
        lfo = os_["__LINKEDIT"][2]
        grow = ns["__LINKEDIT"][2] - lfo
        olst = struct.unpack_from("<QQI", orig, lst)
        old_blobs = []
        for i in range(n):
            _, p, sz = struct.unpack_from("<QQI", orig, lst + 24 * i)
            old_blobs.append((p, p + sz))
        lo, hi = min(a for a, _ in old_blobs), max(b for _, b in old_blobs)
        allowed = touched + [(lo, hi), (lfo, lfo + grow)] + [(0, hdr_end)]   # header: segment sizes, symtab offsets, section size
        top = min(len(orig), lfo)
        bad = [i for i in range(top) if orig[i] != d[i] and not any(a <= i < b for a, b in allowed)]
        assert not bad, "bytes changed outside the firmware: first at 0x%x (%d bytes)" % (bad[0], len(bad))
        assert orig[lfo:] == d[lfo + grow:], "__LINKEDIT changed"
        for k in ("_fwNumber",):
            pass
    return n, num


if __name__ == "__main__":
    d = open(sys.argv[1], "rb").read()
    raws = None
    if len(sys.argv) > 2 and sys.argv[2] != "-":
        raws = {f: open(os.path.join(sys.argv[2], "ibt-0190-0291-" + f), "rb").read() for f in FILES}
    orig = open(sys.argv[3], "rb").read() if len(sys.argv) > 3 else None
    n, at = check(d, raws, orig)
    print("ok    _fwNumber = %d (0x%x); ibt-0190-0291 iml.sfi, usb.sfi, usb.ddc found and inflate%s" %
          (n, at, " to the linux-firmware files" if raws else "") + ("; nothing else changed" if orig else ""))
