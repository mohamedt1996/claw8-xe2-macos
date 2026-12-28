#!/usr/bin/env python3
"""ibt_dsbr.py: the Bluetooth radio link's drive strength (DSBR) for IntelBluetoothFirmware, as Linux's btintel sets it.

  ibt_dsbr.py read                      the board's UEFI variables, raw, and what Linux would send (for the report)
  ibt_dsbr.py apply <driver binary>     the drive's copy of the driver: DSBR set from the board's variable, or left alone
  ibt_dsbr.py patch <driver> <en> <val> the patch alone (CI); en 0 or 1, val 0-15
  ibt_dsbr.py state <driver>            "default", "patched en val", or "unknown" (bytes not the expected ones)

The Wujie build of IntelBluetoothFirmware 2.5.5 always sends Intel's DSBR command (0xFC0A) with enable 0, value 0.
Linux (drivers/bluetooth/btintel.c, btintel_set_dsbr) reads UefiCnvCommonDSBR (GUID E65D8884-D4AF-4B20-8D03-
772ECC3DA531; 5 bytes packed: a 1-byte header, then a 32-bit value) and sends enable = bit 0, value = bits 4-7. The
board sets it when its Bluetooth radio interface (BRI) resistor needs another drive strength (0xF1: 33 ohm), or the link
between the CNVi and the radio gets errors. Linux trusts the variable only when the board says its Intel UEFI variables
are locked (UefiCnvCommonGLUI, GUID 6C5BED75-0EE8-4D45-980B-4D8131BA84B5: revision 0, status 1 locked or 2 test mode;
else ACPI GLAI on the port, read here from ClawPad.kext's ClawBluetoothAcpi). Linux tests an unknown status by
rewriting the variable; nothing here writes NVRAM, so an unknown status leaves the driver as it is.

The patch changes two immediates in IntelBluetoothOpsGen3::setDSBR (the command buffer 0a fc 02 <enable>, then
<value>) and the log line's text, only where all three are exactly the expected bytes, each found once. The update
patches a fresh copy of the driver every time, so a later update redoes or drops it cleanly.
"""
import os
import plistlib
import subprocess
import sys

DSBR_VAR = "E65D8884-D4AF-4B20-8D03-772ECC3DA531:UefiCnvCommonDSBR"
GLUI_VAR = "6C5BED75-0EE8-4D45-980B-4D8131BA84B5:UefiCnvCommonGLUI"
# movl $0x0002fc0a, -0x120(%rbp); movb $<value>, -0x11c(%rbp): bytes 9 (enable) and 16 (value) of this
CODE = bytes.fromhex("c785e0feffff0afc02") + b"\x00" + bytes.fromhex("c685e4feffff") + b"\x00"
EN_AT, VAL_AT = 9, 16
TEXT = b"Sending DSBR command (0x%04x) enable=0x00 value=0x00"
LOCKS = {0: "unlocked", 1: "locked", 2: "test mode", 3: "unknown"}


def nvram(name):
    """the variable's bytes, or None (missing, or macOS won't show it)"""
    try:
        out = subprocess.run(["/usr/sbin/nvram", "-x", name], capture_output=True, timeout=10).stdout
        v = plistlib.loads(out).get(name) if out else None
    except Exception:
        return None
    return bytes(v) if isinstance(v, (bytes, bytearray)) else (v.encode() if isinstance(v, str) else None)


def glai():
    """ACPI GLAI's Bluetooth-domain status from ClawPad.kext (Linux's btintel_acpi_get_sar_lock_status), or None"""
    try:
        out = subprocess.run(["/usr/sbin/ioreg", "-a", "-r", "-c", "ClawCharge"], capture_output=True, timeout=10).stdout
        d = plistlib.loads(out)[0].get("ClawBluetoothAcpi", {}).get("HS06 GLAI")
    except Exception:
        return None
    if not isinstance(d, list) or not d or d[0] != 0:
        return None
    for dom in d[1:]:
        if isinstance(dom, list) and len(dom) >= 2 and dom[0] == 0x12 and isinstance(dom[1], int) and dom[1] <= 2:
            return dom[1]   # BTINTEL_BT_DOMAIN
    return None


def decide():
    """(enable, value, why) as Linux would send them, or (None, None, why) to leave the driver alone"""
    g = nvram(GLUI_VAR)
    lock = 3
    if g and len(g) == 2 and g[0] == 0 and g[1] <= 2:
        lock = g[1]
    if lock not in (1, 2):
        a = glai()
        if a is not None:
            lock = a
    raw = nvram(DSBR_VAR)
    info = "DSBR %s, lock %s (GLUI %s)" % (raw.hex() if raw is not None else "none", LOCKS[lock],
                                             g.hex() if g is not None else "none")
    if lock not in (1, 2):
        return None, None, info + ": the variable isn't trusted (Linux tests an unknown lock by rewriting it; this doesn't)"
    if raw is None:
        return 0, 0, info + ": no variable, Linux sends enable 0 value 0 as the driver does"
    if len(raw) != 5:
        return 0, 0, info + ": not 5 bytes, Linux ignores it and sends enable 0 value 0"
    v = int.from_bytes(raw[1:5], "little")
    return v & 1, (v >> 4) & 0xF, info + ": Linux sends enable %d value 0x%x" % (v & 1, (v >> 4) & 0xF)


def find(b):
    i = b.find(CODE[:EN_AT])
    hits = []
    while i >= 0:
        seg = b[i:i + len(CODE)]
        if len(seg) == len(CODE) and seg[EN_AT + 1:VAL_AT] == CODE[EN_AT + 1:VAL_AT]:
            hits.append(i)
        i = b.find(CODE[:EN_AT], i + 1)
    return hits


def state(b):
    hits, t = find(b), b.count(TEXT[:38])
    if len(hits) != 1 or t != 1:
        return "unknown", None, None
    en, val = b[hits[0] + EN_AT], b[hits[0] + VAL_AT]
    return ("default" if en == 0 and val == 0 else "patched"), en, val


def patch(path, en, val):
    b = bytearray(open(path, "rb").read())
    st, _, _ = state(bytes(b))
    if st == "unknown":
        return "left alone: the driver's DSBR code isn't the expected bytes"
    i = find(bytes(b))[0]
    b[i + EN_AT], b[i + VAL_AT] = en, val
    t = bytes(b).find(TEXT[:38])
    new = b"Sending DSBR command (0x%04x) enable=0x" + b"%02x" % en + b" value=0x" + b"%02x" % val
    assert len(new) == len(TEXT)
    b[t:t + len(TEXT)] = new
    tmp = path + ".dsbr"
    open(tmp, "wb").write(b)
    os.chmod(tmp, os.stat(path).st_mode)
    os.replace(tmp, path)
    return "set to enable %d value 0x%x" % (en, val)


def main(a):
    if a[:1] == ["read"]:
        en, val, why = decide()
        print("Bluetooth link setting (DSBR): " + why)
        return 0
    if a[:1] == ["state"] and len(a) == 2:
        st, en, val = state(open(a[1], "rb").read())
        print(st if st != "patched" else "patched %d %d" % (en, val))
        return 0 if st != "unknown" else 1
    if a[:1] == ["patch"] and len(a) == 4:
        en, val = int(a[2]), int(a[3])
        if en not in (0, 1) or not 0 <= val <= 15:
            return 2
        r = patch(a[1], en, val)
        print(r)
        return 0 if r.startswith("set") else 1
    if a[:1] == ["apply"] and len(a) == 2:
        en, val, why = decide()
        st, _, _ = state(open(a[1], "rb").read())
        if st == "unknown":
            print("Bluetooth link setting (DSBR): driver left alone (not the expected bytes); " + why)
            return 0
        if en is None or (en == 0 and val == 0):
            back = "set back to the default, " if st == "patched" and patch(a[1], 0, 0).startswith("set") else ""
            print("Bluetooth link setting (DSBR): driver %sdefault (enable 0 value 0); %s" % (back, why))
            return 0
        print("Bluetooth link setting (DSBR): driver " + patch(a[1], en, val) + "; " + why)
        return 0
    print(__doc__.split("\n\n")[0], file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
